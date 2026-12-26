const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const http = @import("http.zig");
const tls = @import("tls.zig");
const llm = @import("llm.zig");
const ui = @import("ui.zig");

const first_message_waits_ms = 3000;

const Answer = struct {
    info: ?llm.ModelInfo,
    tls_failed: bool,
    detail_n: usize,
    detail: [200]u8,
    kept: llm.Kept,
    tls: tls.State,
};
var answer: *Answer = undefined;
var pid: linux.pid_t = 0;
var epoch_at_fork: u32 = 0;
var waited = false;
var asked_model: []const u8 = "";
var told: *const fn (Said) void = undefined;
pub const Said = union(enum) { info: struct { model: []const u8, ctx: u64, vision: ?bool }, tls: []const u8 };

pub fn ask(cfg: llm.Cfg, want: []const u8, tell: *const fn (Said) void) bool {
    const mem = linux.mmap(null, @sizeOf(Answer), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(mem) != .SUCCESS) return false;
    answer = @ptrFromInt(mem);
    var ends: [2]i32 = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &ends)) != .SUCCESS) {
        unmap();
        return false;
    }
    const parent = linux.getpid();
    const rc = linux.fork();
    if (rc == 0) askAndHandOver(cfg, want, parent, ends[1]);
    sys.close(ends[1]);
    if (linux.errno(rc) != .SUCCESS) {
        sys.close(ends[0]);
        unmap();
        return false;
    }
    pid = @intCast(rc);
    epoch_at_fork = tls.epoch;
    asked_model = want;
    told = tell;
    sys.late_fd = ends[0];
    sys.on_late = &takeAnswer;
    return true;
}

fn askAndHandOver(cfg: llm.Cfg, want: []const u8, parent: linux.pid_t, to: sys.fd_t) noreturn {
    _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
    if (linux.getppid() != parent) linux.exit_group(0);
    const nul = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(nul) != .SUCCESS) linux.exit_group(0);
    for (0..3) |f| _ = linux.dup2(@intCast(nul), @intCast(f));
    sys.sigfd = -1;
    sys.settle_at = 0;
    var out: [1]u8 = undefined;
    if (llm.pickModel(cfg, want, &out)) |m| {
        answer.info = .{ .id = "", .ctx = m.ctx, .vision = m.vision };
    } else |e| if (e == error.Tls) {
        answer.tls_failed = true;
        answer.detail_n = @min(tls.detail.len, answer.detail.len);
        @memcpy(answer.detail[0..answer.detail_n], tls.detail[0..answer.detail_n]);
    }
    const s = llm.lend(&answer.kept);
    if (s != null and answer.kept.tls) tls.save(&answer.tls);
    sendDescriptor(to, s);
    linux.exit_group(0);
}

pub fn waitForAnswer() void {
    waitOrCancel() catch |e| if (e == error.Cancel) leaveTheCancelToTheTurn();
}

fn leaveTheCancelToTheTurn() void {
    _ = linux.kill(linux.getpid(), .INT);
}

pub fn waitOrCancel() http.Error!void {
    if (sys.late_fd < 0) return;
    const ms: i32 = if (waited) 0 else first_message_waits_ms;
    waited = true;
    if (try http.wait(sys.late_fd, @min(ms, 1000)) or ms == 0) return;
    ui.note("waiting for the model server's list of models", .{});
    _ = try http.wait(sys.late_fd, ms - 1000);
}

fn takeAnswer() void {
    const s = receiveDescriptor(sys.late_fd);
    sys.close(sys.late_fd);
    sys.late_fd = -1;
    var st: u32 = 0;
    while (linux.errno(linux.wait4(pid, &st, 0, null)) == .INTR) {}
    defer unmap();
    const nothing_in_use = !llm.connected_here and (!answer.kept.tls or tls.epoch == epoch_at_fork);
    if (s) |fd| if (nothing_in_use) llm.adopt(fd, &answer.kept, &answer.tls) else sys.close(fd);
    if (answer.tls_failed and !llm.connected_here) return told(.{ .tls = answer.detail[0..answer.detail_n] });
    if (answer.info) |m| told(.{ .info = .{ .model = asked_model, .ctx = m.ctx, .vision = m.vision } });
}

fn unmap() void {
    _ = linux.munmap(@ptrCast(answer), @sizeOf(Answer));
}

const Pass = extern struct { h: linux.cmsghdr, fd: i32, pad: i32 = 0 };
const pass_len = @sizeOf(linux.cmsghdr) + @sizeOf(i32);

fn sendDescriptor(to: sys.fd_t, fd: ?sys.fd_t) void {
    const byte = [1]u8{0};
    const iov = [1]std.posix.iovec_const{.{ .base = &byte, .len = 1 }};
    const c = Pass{ .h = .{ .len = pass_len, .level = linux.SOL.SOCKET, .type = 1 }, .fd = fd orelse -1 };
    _ = linux.sendmsg(to, &.{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = if (fd != null) &c else null, .controllen = if (fd != null) @sizeOf(Pass) else 0, .flags = 0 }, linux.MSG.NOSIGNAL);
}

fn receiveDescriptor(from: sys.fd_t) ?sys.fd_t {
    var byte: [1]u8 = undefined;
    var iov = [1]std.posix.iovec{.{ .base = &byte, .len = 1 }};
    var c: Pass = undefined;
    var m = linux.msghdr{ .name = null, .namelen = 0, .iov = &iov, .iovlen = 1, .control = &c, .controllen = @sizeOf(Pass), .flags = 0 };
    const rc = linux.recvmsg(from, &m, linux.MSG.DONTWAIT | linux.MSG.CMSG_CLOEXEC);
    if (linux.errno(rc) != .SUCCESS or rc == 0 or m.controllen < pass_len or c.h.type != 1) return null;
    return c.fd;
}

test "a descriptor passed to another process's end is the same open file; none is none; none from an end that is gone" {
    var ends: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &ends)));
    defer sys.close(ends[0]);
    var p: [2]i32 = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })));
    defer sys.close(p[0]);
    sendDescriptor(ends[1], p[1]);
    sys.close(p[1]);
    const got = receiveDescriptor(ends[0]).?;
    try sys.writeAll(got, "x");
    sys.close(got);
    var b: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), try sys.read(p[0], &b));
    try std.testing.expectEqual(@as(usize, 0), try sys.read(p[0], &b));
    sendDescriptor(ends[1], null);
    try std.testing.expectEqual(@as(?sys.fd_t, null), receiveDescriptor(ends[0]));
    sys.close(ends[1]);
    try std.testing.expectEqual(@as(?sys.fd_t, null), receiveDescriptor(ends[0]));
}
