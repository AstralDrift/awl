//! Thin layer over raw Linux syscalls. No libc, no std.Io.
const std = @import("std");
const linux = std.os.linux;
const fake = @import("fake.zig");

// Every call below is a Linux syscall number. For another OS the build went through and
// produced a binary that could not run (aarch64-macos: 755,680 B, no error).
comptime {
    if (@import("builtin").os.tag != .linux) @compileError("awl is Linux only: it makes raw Linux syscalls and links no libc");
}

pub const fd_t = i32;
pub const stdin: fd_t = 0;
pub const stdout: fd_t = 1;
pub const stderr: fd_t = 2;

pub const Error = error{ Sys, Interrupted, NotFound, Exists, Access, Timeout };

/// Convert a raw syscall return into a value or an error. Last errno kept for messages.
pub var last_errno: linux.E = .SUCCESS;
pub fn check(rc: usize) Error!usize {
    const e = linux.errno(rc);
    if (e == .SUCCESS) return rc;
    last_errno = e;
    return switch (e) {
        .INTR => error.Interrupted,
        .NOENT => error.NotFound,
        .EXIST => error.Exists,
        .ACCES, .PERM => error.Access,
        else => error.Sys,
    };
}

pub fn dupHigh(fd: fd_t) fd_t {
    const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 3);
    return if (linux.errno(rc) == .SUCCESS) @intCast(rc) else -1;
}

pub fn show(terminal: fd_t, bytes: []const u8) void {
    writeAll(terminal, bytes) catch {};
}

pub fn writeAll(fd: fd_t, bytes: []const u8) Error!void {
    if (written(fd, bytes) < bytes.len) return if (last_errno == .ACCES or last_errno == .PERM) error.Access else error.Sys;
}

pub var screen_lost: std.atomic.Value(bool) = .init(true);

pub fn written(fd: fd_t, bytes: []const u8) usize {
    if (fd == stdout or fd == stderr) screen_lost.store(true, .monotonic);
    if (fd == stderr and stderr_can_be_given_up) return progress(bytes);
    return putFrame(fd, bytes);
}

const taken_whole_by_a_pipe_with_room = 4096;

fn aPiece(bytes: []const u8) []const u8 {
    return bytes[0..@min(bytes.len, taken_whole_by_a_pipe_with_room)];
}

const Room = enum { yes, late, interrupted };
pub var interrupt_taken = false;

fn waitForRoom(fd: fd_t) Room {
    while (true) {
        var fds = [_]linux.pollfd{
            .{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 },
            .{ .fd = sigfd, .events = linux.POLL.IN, .revents = 0 },
        };
        const ready = linux.poll(&fds, 2, 1000);
        if (linux.errno(ready) != .SUCCESS) continue;
        if (fd == stderr and fds[1].revents != 0 and fds[0].revents == 0) _ = linux.poll(&fds, 1, 1000);
        if (fds[0].revents != 0) return .yes;
        if (fds[1].revents != 0 or interrupt_taken) return .interrupted;
        if (answer_by != 0 and nowNs() >= answer_by) return .late;
    }
}

pub var stderr_can_be_given_up = false;
var stderr_gone = false;

fn progress(bytes: []const u8) usize {
    var n: usize = 0;
    while (!stderr_gone and n < bytes.len) {
        if (waitForRoom(stderr) != .yes) {
            stderr_gone = true;
            break;
        }
        const piece = aPiece(bytes[n..]);
        const took = putFrame(stderr, piece);
        n += took;
        if (took < piece.len and last_errno != .AGAIN) break;
    }
    return n;
}

pub fn putFrame(fd: fd_t, bytes: []const u8) usize {
    var n: usize = 0;
    while (n < bytes.len) n += check(linux.write(fd, bytes[n..].ptr, bytes.len - n)) catch |e| {
        if (e == error.Interrupted) continue;
        break;
    };
    return n;
}

pub fn answer(bytes: []const u8) usize {
    var n: usize = 0;
    while (!stdout_gone and n < bytes.len) {
        switch (waitForRoom(stdout)) {
            .yes => {},
            .late, .interrupted => |why| {
                unsent = if (why == .late) "nobody read it before the deadline" else "interrupted";
                stdout_gone = true;
                break;
            },
        }
        const piece = aPiece(bytes[n..]);
        const took = written(stdout, piece);
        n += took;
        if (took == piece.len or last_errno == .AGAIN) continue;
        unsent = @tagName(last_errno);
        stdout_gone = last_errno == .PIPE;
        return n;
    }
    if (!stdout_gone) unsent = null;
    return n;
}
var stdout_gone = false;
pub var unsent: ?[]const u8 = null;
pub var unsent_before: ?[]const u8 = null;
pub var answer_by: u64 = 0;

pub fn read(fd: fd_t, buf: []u8) Error!usize {
    while (true) return check(linux.read(fd, buf.ptr, buf.len)) catch |e| {
        if (e == error.Interrupted) continue;
        return e;
    };
}

pub const no_random = "the kernel gave no random bytes";

pub fn random(buf: []u8) error{NoRandom}!void {
    var b = buf;
    var interrupted: usize = 0;
    while (b.len > 0) {
        const n = check(linux.getrandom(b.ptr, b.len, 0)) catch |e| {
            interrupted += 1;
            if (e == error.Interrupted and interrupted < 1000) continue;
            return error.NoRandom;
        };
        if (n == 0) return error.NoRandom;
        b = b[n..];
    }
}

/// ACK what arrives on socket `fd` at once. A server without TCP_NODELAY that writes a response in
/// pieces (Python's socket: tests/fake_sse.py) holds its second write until the first is ACKed, and
/// Linux delays that ACK up to 40 ms on a kept connection. llama-server (cpp-httplib 0.64, measured
/// 2026-12-13) never stalls: it closes the connection after each streamed reply, and its other
/// replies came back in 5 ms either way. The kernel clears the flag again: set before each read.
pub fn quickAck(fd: fd_t) void {
    const one: i32 = 1;
    _ = linux.setsockopt(fd, linux.IPPROTO.TCP, linux.TCP.QUICKACK, std.mem.asBytes(&one), @sizeOf(i32));
}

pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

pub fn fillClosedStandard() void {
    for ([_]fd_t{ stdin, stdout, stderr }) |f| {
        if (linux.errno(linux.fcntl(f, linux.F.GETFD, 0)) == .BADF) _ = linux.open("/dev/null", .{}, 0);
    }
}

pub fn keepInherited() void {
    const CLOSE_RANGE_CLOEXEC_that_std_has_one_bit_too_low = 1 << 2;
    if (linux.errno(linux.syscall3(.close_range, 3, std.math.maxInt(u32), CLOSE_RANGE_CLOEXEC_that_std_has_one_bit_too_low)) != .SUCCESS) keepEach();
}

fn keepEach() void {
    const dir = open("/proc/self/fd", .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch {
        for (3..1024) |f| _ = linux.fcntl(@intCast(f), linux.F.SETFD, linux.FD_CLOEXEC);
        return;
    };
    defer close(dir);
    var b: [2048]u8 align(8) = undefined;
    while (true) {
        const got = check(linux.getdents64(dir, &b, b.len)) catch return;
        if (got == 0) return;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")])), 0);
            off += e.reclen;
            const f = std.fmt.parseInt(fd_t, name, 10) catch continue;
            if (f > 2) _ = linux.fcntl(f, linux.F.SETFD, linux.FD_CLOEXEC);
        }
    }
}

test "a descriptor of the caller's is kept and marked, with close_range and without, whatever its number" {
    const pid = linux.fork();
    if (pid == 0) {
        var lim: linux.rlimit = undefined;
        _ = linux.getrlimit(.NOFILE, &lim);
        lim.cur = lim.max;
        _ = linux.setrlimit(.NOFILE, &lim);
        const high = linux.fcntl(0, linux.F.DUPFD, 1500);
        if (linux.errno(high) != .SUCCESS) linux.exit_group(2);
        for ([_]*const fn () void{ keepInherited, keepEach }) |keep| {
            for ([_]fd_t{ 0, @intCast(high) }) |f| _ = linux.fcntl(f, linux.F.SETFD, 0);
            keep();
            if (linux.fcntl(@intCast(high), linux.F.GETFD, 0) != linux.FD_CLOEXEC or linux.fcntl(0, linux.F.GETFD, 0) != 0) linux.exit_group(1);
        }
        linux.exit_group(0);
    }
    var status: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid), &status, 0, null)) == .INTR) {}
    try std.testing.expectEqual(0, status);
}

/// Zero-terminate `s` into `buf` for syscalls that need a C path. `s` may already be in `buf`
/// (formatted there): then it is terminated in place (@memcpy must not copy onto itself).
pub fn z(buf: []u8, s: []const u8) [:0]const u8 {
    const n = @min(s.len, buf.len - 1);
    if (s.ptr != buf.ptr) @memcpy(buf[0..n], s[0..n]);
    buf[n] = 0;
    return buf[0..n :0];
}

pub fn unfilled(comptime n: usize) [n]u8 {
    @setRuntimeSafety(false);
    return undefined;
}

pub fn open(path: []const u8, flags: linux.O, mode: linux.mode_t) Error!fd_t {
    var pb: [4096]u8 = unfilled(4096);
    return @intCast(try check(linux.openat(linux.AT.FDCWD, z(&pb, path), flags, mode)));
}

pub fn exit(code: u8) noreturn {
    linux.exit_group(code);
}

pub fn poll(fds: [*]linux.pollfd, n: linux.nfds_t, ms: i32) usize {
    const until = nowNs() + @as(u64, @intCast(@max(ms, 0))) * std.time.ns_per_ms;
    var left = ms;
    while (true) {
        const rc = linux.poll(fds, n, left);
        if (linux.errno(rc) != .INTR) return rc;
        if (ms > 0) left = @intCast((until -| nowNs() + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
    }
}

test "poll and nap take as long as asked, whatever signals arrive meanwhile" {
    var before: linux.Sigaction = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.IO, &no_op, &before)));
    defer _ = linux.sigaction(.IO, &before, null);
    const parent = linux.getpid();
    const pid = linux.fork();
    if (pid == 0) while (true) {
        _ = linux.kill(parent, .IO);
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 100 * std.time.ns_per_us }, null);
        if (linux.getppid() != parent) linux.exit(0);
    };
    defer {
        var status: u32 = 0;
        _ = linux.kill(@intCast(pid), .KILL);
        while (linux.errno(linux.wait4(@intCast(pid), &status, 0, null)) == .INTR) {}
    }
    var none = [1]linux.pollfd{.{ .fd = -1, .events = linux.POLL.IN, .revents = 0 }};
    const t0 = nowNs();
    try std.testing.expectEqual(@as(usize, 0), poll(&none, 1, 40));
    const t1 = nowNs();
    try std.testing.expect(t1 - t0 >= 40 * std.time.ns_per_ms);
    nap(&.{ .sec = 0, .nsec = 40 * std.time.ns_per_ms });
    try std.testing.expect(nowNs() - t1 >= 40 * std.time.ns_per_ms);
    try std.testing.expectEqual(@as(usize, 0), poll(&none, 1, 0));
}

pub const no_op = linux.Sigaction{ .handler = .{ .handler = &nothing }, .mask = linux.sigemptyset(), .flags = 0 };
fn nothing(_: linux.SIG) callconv(.c) void {}

pub fn nap(time: *const linux.timespec) void {
    var left = time.*;
    while (linux.errno(linux.nanosleep(&left, &left)) == .INTR) {}
}

pub fn nowNs() u64 {
    if (fake.on) if (fake.nowNs()) |t| return t;
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn wallSec() i64 {
    if (fake.on) if (fake.nowNs()) |t| return @intCast(t / std.time.ns_per_s);
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return ts.sec;
}

/// Wall-clock time in milliseconds since 1970 (UTC): the session's record times.
pub fn wallMs() i64 {
    if (fake.on) if (fake.nowNs()) |t| return @intCast(t / std.time.ns_per_ms);
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

pub fn isatty(fd: fd_t) bool {
    var ws: std.posix.winsize = undefined;
    return linux.errno(linux.ioctl(fd, linux.T.IOCGWINSZ, @intFromPtr(&ws))) == .SUCCESS;
}

var held_size: ?[2]u16 = null;

pub fn holdSize() bool {
    if (held_size != null) return false;
    held_size = termSize();
    return true;
}

pub fn letSize(mine: bool) void {
    if (mine) held_size = null;
}

fn termSize() [2]u16 {
    if (held_size) |s| return s;
    var ws: std.posix.winsize = undefined;
    if (linux.errno(linux.ioctl(stdout, linux.T.IOCGWINSZ, @intFromPtr(&ws))) != .SUCCESS) return .{ 24, 80 };
    return .{ if (ws.row == 0) 24 else ws.row, if (ws.col == 0) 80 else ws.col };
}

pub fn termRows() u16 {
    return termSize()[0];
}

pub var cols_as: ?u16 = null;

pub fn termCols() u16 {
    return cols_as orelse termSize()[1];
}

/// Environment, set once from main.
pub var envp: []const [*:0]const u8 = &.{};
pub var argv: []const [*:0]const u8 = &.{};

pub fn rename(name: [:0]const u8) void {
    _ = linux.prctl(@intFromEnum(linux.PR.SET_NAME), @intFromPtr(name.ptr), 0, 0, 0);
    if (argv.len == 0) return;
    const from = @intFromPtr(argv[0]);
    const to = @intFromPtr(argv[argv.len - 1]) + std.mem.len(argv[argv.len - 1]);
    const args = @as([*]u8, @ptrFromInt(from))[0 .. to - from];
    @memset(args, 0);
    const n = @min(name.len, args.len);
    @memcpy(args[0..n], name[0..n]);
}
pub fn getenv(name: []const u8) ?[]const u8 {
    for (envp) |e| {
        const s = std.mem.span(e);
        if (s.len > name.len and s[name.len] == '=' and std.mem.eql(u8, s[0..name.len], name)) return s[name.len + 1 ..];
    }
    return null;
}

/// `sub` in the user's config folder: $XDG_CONFIG_HOME, else ~/.config ("" when there is neither). A
/// relative XDG_CONFIG_HOME is ignored, as its specification says: it would name another folder in
/// every project, one the model's commands write.
pub fn configPath(buf: []u8, sub: []const u8) []const u8 {
    if (getenv("XDG_CONFIG_HOME")) |x| if (x.len > 0 and x[0] == '/') return join(buf, x, "/", sub);
    return homeConfig(buf, sub);
}
/// `sub` in ~/.config, whatever XDG_CONFIG_HOME says.
pub fn homeConfig(buf: []u8, sub: []const u8) []const u8 {
    const h = getenv("HOME") orelse return "";
    return if (h.len > 0 and h[0] == '/') join(buf, h, "/.config/", sub) else "";
}
fn join(buf: []u8, a: []const u8, b: []const u8, c: []const u8) []const u8 {
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ a, b, c }) catch "";
}

test "configPath: a relative or empty XDG_CONFIG_HOME is ignored" {
    const saved = envp;
    defer envp = saved;
    var b: [100]u8 = undefined;
    for ([_][2][*:0]const u8{ .{ "XDG_CONFIG_HOME=/x", "/x/awl/a" }, .{ "XDG_CONFIG_HOME=x", "/h/.config/awl/a" }, .{ "XDG_CONFIG_HOME=./x", "/h/.config/awl/a" }, .{ "XDG_CONFIG_HOME=", "/h/.config/awl/a" }, .{ "A=b", "/h/.config/awl/a" } }) |c| {
        const e = [_][*:0]const u8{ "HOME=/h", c[0] };
        envp = &e;
        try std.testing.expectEqualStrings(std.mem.span(c[1]), configPath(&b, "awl/a"));
    }
    envp = &.{"HOME=h"};
    try std.testing.expectEqualStrings("", configPath(&b, "awl/a"));
}

pub fn childEnvp(src: []const [*:0]const u8, own: []?[*:0]const u8) [*:null]const ?[*:0]const u8 {
    const buf = envInChild(own, src.len + 1);
    var n: usize = 0;
    for (src) |e| {
        if (std.mem.startsWith(u8, std.mem.span(e), "AWL_")) continue;
        buf[n] = e;
        n += 1;
    }
    buf[n] = null;
    return @ptrCast(buf.ptr);
}

const git_quiet = [_][*:0]const u8{ "GIT_TRACE2=0", "GIT_TRACE2_EVENT=0", "GIT_TRACE2_PERF=0" };
pub const git_quiet_sh = "export GIT_TRACE2=0 GIT_TRACE2_EVENT=0 GIT_TRACE2_PERF=0; ";

pub fn gitEnvp(src: []const [*:0]const u8, own: []?[*:0]const u8) [*:null]const ?[*:0]const u8 {
    const buf = envRoom(own, src.len + git_quiet.len + 1) orelse own;
    var n: usize = 0;
    for (git_quiet) |e| {
        buf[n] = e;
        n += 1;
    }
    for (src) |e| {
        const s = std.mem.span(e);
        if (n + 1 >= buf.len) break;
        if (std.mem.startsWith(u8, s, "AWL_") or std.mem.startsWith(u8, s, "GIT_TRACE")) continue;
        buf[n] = e;
        n += 1;
    }
    buf[n] = null;
    return @ptrCast(buf.ptr);
}

test "gitEnvp: git logs nowhere, whatever the environment says, and awl's settings stay out" {
    var b: [16]?[*:0]const u8 = undefined;
    const got = gitEnvp(&.{ "HOME=/h", "GIT_TRACE2=/x", "GIT_TRACE=1", "AWL_KEY=k", "PATH=/p" }, &b);
    const want = git_quiet ++ [_][*:0]const u8{ "HOME=/h", "PATH=/p" };
    for (want, 0..) |w, i| try std.testing.expectEqualStrings(std.mem.span(w), std.mem.span(got[i].?));
    try std.testing.expect(got[want.len] == null);
}

pub fn envRoom(own: []?[*:0]const u8, n: usize) ?[]?[*:0]const u8 {
    return if (n <= own.len) own else std.heap.page_allocator.alloc(?[*:0]const u8, n) catch null;
}

pub fn envInChild(own: []?[*:0]const u8, n: usize) []?[*:0]const u8 {
    return envRoom(own, n) orelse {
        _ = written(stderr, "awl: no memory for the environment: not started\n");
        linux.exit_group(127);
    };
}

test "childEnvp: more variables than the caller has room for all go along" {
    var src: [1200][*:0]const u8 = @splat("X=1");
    src[7] = "AWL_KEY=k";
    src[src.len - 1] = "LAST=1";
    var buf: [1024]?[*:0]const u8 = undefined;
    const got = std.mem.span(childEnvp(&src, &buf));
    try std.testing.expectEqual(src.len - 1, got.len);
    try std.testing.expectEqualStrings("LAST=1", std.mem.span(got[got.len - 1].?));
}

/// A desktop helper awl runs itself, outside the sandbox (notify-send, wl-paste, xclip): from
/// $AWL_TOOL_DIR (set by the user or a test), else /usr/local/bin, /usr/bin, /bin. Never from
/// PATH: it can name folders that sandboxed commands write (a project's .venv/bin).
pub fn systemTool(name: []const u8, buf: []u8) ?[:0]const u8 {
    const dirs = [_][]const u8{ getenv("AWL_TOOL_DIR") orelse "", "/usr/local/bin", "/usr/bin", "/bin" };
    for (dirs) |d| {
        if (d.len == 0 or d[0] != '/') continue;
        const p = std.fmt.bufPrintZ(buf, "{s}/{s}", .{ d, name }) catch continue;
        if (linux.errno(linux.access(p, linux.X_OK)) == .SUCCESS) return p;
    }
    return null;
}

test "systemTool: fixed folders, never PATH" {
    const saved = envp;
    defer envp = saved;
    const e = [_][*:0]const u8{ "PATH=/nonexistent", "AWL_TOOL_DIR=/nonexistent2" };
    envp = &e;
    var b: [100]u8 = undefined;
    try std.testing.expectEqualStrings("/usr/bin/env", systemTool("env", &b) orelse "none");
    try std.testing.expect(systemTool("awl-no-such-tool", &b) == null);
}

/// Read a whole small file into `buf`. Returns the filled slice.
pub fn readFile(path: []const u8, buf: []u8) Error![]u8 {
    const fd = try open(path, .{ .CLOEXEC = true }, 0);
    defer close(fd);
    return buf[0..try fill(fd, buf)];
}

pub fn fill(fd: fd_t, buf: []u8) Error!usize {
    var n: usize = 0;
    while (n < buf.len) {
        const r = try read(fd, buf[n..]);
        if (r == 0) break;
        n += r;
    }
    return n;
}

pub fn exists(path: []const u8) bool {
    var pb: [4096]u8 = undefined;
    return linux.errno(linux.faccessat(linux.AT.FDCWD, z(&pb, path), linux.F_OK, 0)) == .SUCCESS;
}

/// Peak resident set size in KB (VmHWM from /proc/self/status).
pub fn peakRssKb() u64 {
    return procStatus("VmHWM:");
}
pub fn rssKb() u64 {
    return procStatus("VmRSS:");
}
fn procStatus(key: []const u8) u64 {
    var buf: [2048]u8 = undefined;
    const s = readFile("/proc/self/status", &buf) catch return 0;
    const i = std.mem.indexOf(u8, s, key) orelse return 0;
    var it = std.mem.tokenizeAny(u8, s[i + key.len ..], " \t");
    const num = it.next() orelse return 0;
    return std.fmt.parseInt(u64, num, 10) catch 0;
}

/// Called about every 200 ms while a wait (model stream, tool) is idle; set by the TUI.
pub var tick: ?*const fn () void = null;
pub const tick_ms = 200;
var last_tick: u64 = 0;
var in_tick = false;
/// Run the tick hook if one is set and tick_ms have passed since the last run.
pub fn maybeTick() void {
    const f = tick orelse return;
    if (in_tick) return; // the hook reads keys through a wait (the agents view)
    const now = nowNs();
    if (now -% last_tick < tick_ms * std.time.ns_per_ms) return;
    last_tick = now;
    in_tick = true;
    defer in_tick = false;
    f();
}

/// One more fd for waits to poll (-1: none), and what to call when it is readable: copy on
/// select (selcopy.zig), set by the TUI. Not called from inside itself. It returns false when
/// keys wait on the terminal and must be read first: that wait then stops polling the fd.
pub var event_fd: fd_t = -1;
pub var event: ?*const fn () bool = null;
var in_event = false;
pub fn runEvent() bool {
    const f = event orelse return true;
    if (in_event) return true;
    in_event = true;
    defer in_event = false;
    return f();
}
/// The pollfd for it (fd -1, which poll skips, when there is none).
pub fn eventPoll() linux.pollfd {
    return .{ .fd = if (event != null and !in_event) event_fd else -1, .events = linux.POLL.IN, .revents = 0 };
}

pub var late_fd: fd_t = -1;
pub var on_late: *const fn () void = undefined;

/// Output held for the next frame: waits wake by `settle_at` (ns, 0: nothing due) and run `settle`.
pub var settle: ?*const fn () void = null;
pub var settle_at: u64 = 0;
pub fn settleDue() void {
    if (settle_at != 0 and nowNs() >= settle_at) if (settle) |f| f();
}
/// ms until the settle is due, capped at `ms` (< 0: no cap).
pub fn settleMs(ms: i32) i32 {
    if (settle_at == 0) return ms;
    const left: i32 = @intCast(@min((settle_at -| nowNs()) / std.time.ns_per_ms + 1, std.math.maxInt(i31)));
    return if (ms < 0) left else @min(ms, left);
}

/// The terminal while the tick hook is set (-1: none). Waits poll it too: a key runs the hook at
/// once instead of at the next 200 ms tick, so type-ahead is echoed as it is typed.
/// The hook itself reads keys through waits (the agents view): there a key must not run it again.
pub var key_fd: fd_t = -1;
pub fn keyTick() void {
    const f = tick orelse return;
    if (in_tick) return;
    last_tick = nowNs();
    in_tick = true;
    defer in_tick = false;
    f();
}

/// SIGINT and SIGPIPE are blocked; SIGINT is read from this fd instead. The TUI adds SIGTERM,
/// SIGQUIT and SIGHUP (catchQuit): drainSignals then runs `on_quit` (the terminal put back) and
/// exits 128+N, wherever a wait polled the fd.
pub var sigfd: fd_t = -1;
pub var on_quit: ?*const fn () void = null;
pub fn setupSignals() void {
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .INT);
    linux.sigaddset(&set, .PIPE);
    linux.sigaddset(&set, .XFSZ);
    _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
    _ = linux.sigaction(.CHLD, &.{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 }, null);
    var only_int = linux.sigemptyset();
    linux.sigaddset(&only_int, .INT);
    sigfd = @intCast(check(linux.signalfd(-1, &only_int, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC)) catch return);
}
pub fn catchQuit(f: *const fn () void) void {
    var set = linux.sigemptyset();
    for ([_]linux.SIG{ .INT, .TERM, .QUIT, .HUP }) |g| linux.sigaddset(&set, g);
    // the same fd, a wider mask; blocked only once the fd reads them, or they would never arrive
    if (sigfd < 0 or linux.errno(linux.signalfd(sigfd, &set, 0)) != .SUCCESS) return;
    on_quit = f;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
}
pub var winch_fd: fd_t = -1;
pub var resized: ?*const fn () void = null;
pub fn watchResize(f: *const fn () void) void {
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .WINCH);
    winch_fd = @intCast(check(linux.signalfd(-1, &set, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC)) catch return);
    resized = f;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
}
pub fn drainResize() void {
    var info: linux.signalfd_siginfo = undefined;
    while (linux.errno(linux.read(winch_fd, @ptrCast(&info), @sizeOf(@TypeOf(info)))) == .SUCCESS) {}
    if (resized) |f| f();
}

pub fn drainSignals() void {
    var info: [4]linux.signalfd_siginfo = undefined;
    while (true) {
        const rc = linux.read(sigfd, @ptrCast(&info), @sizeOf(@TypeOf(info)));
        if (linux.errno(rc) != .SUCCESS or rc == 0) break;
        for (info[0 .. rc / @sizeOf(linux.signalfd_siginfo)]) |i| if (i.signo != @intFromEnum(linux.SIG.INT)) {
            if (on_quit) |f| f();
            exit(@intCast(128 + (i.signo & 63)));
        };
        interrupt_taken = true;
    }
}
/// Unblock everything; called in a forked child before execve.
pub fn unblockAll() void {
    const empty = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.SETMASK, &empty, null);
    _ = linux.sigaction(.INT, &.{ .handler = .{ .handler = linux.SIG.DFL }, .mask = empty, .flags = 0 }, null);
}

test "childEnvp drops AWL_* but keeps the rest" {
    const src = [_][*:0]const u8{ "AWL_KEY=secret", "PATH=/bin", "AWL_URL=http://x", "HOME=/home/u", "X=AWL_Y" };
    var buf: [8]?[*:0]const u8 = undefined;
    const env = childEnvp(&src, &buf);
    const want = [_][]const u8{ "PATH=/bin", "HOME=/home/u", "X=AWL_Y" };
    var i: usize = 0;
    while (env[i]) |e| : (i += 1) try std.testing.expectEqualStrings(want[i], std.mem.span(e));
    try std.testing.expectEqual(want.len, i);
}
