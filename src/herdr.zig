const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

pub const State = enum { idle, working, blocked };

var socket_path: []const u8 = "";
var pane: []const u8 = "";
var want: ?State = null;
var arrived = false;
var tries_left: usize = 0;
var try_at: u64 = 0;
var seq: u64 = 0;

pub fn start() void {
    if (!sys.isatty(sys.stdin) or !sys.isatty(sys.stdout)) return;
    pane = paneOf(sys.getenv("HERDR_ENV"), sys.getenv("TERM_PROGRAM"), sys.getenv("HERDR_PANE_ID")) orelse return;
    socket_path = sys.getenv("HERDR_SOCKET_PATH") orelse "";
}

pub fn inPane() bool {
    return pane.len > 0;
}

pub fn report(state: State) void {
    if (want != state) {
        want = state;
        tryNow();
    }
    retry();
}

pub fn repeat() void {
    if (want != null) tryNow();
    retry();
}

pub fn waits() bool {
    return unsent() or socket_path.len > 0 and want == .working;
}

fn unsent() bool {
    return tries_left > 0 and socket_path.len > 0;
}

pub fn retry() void {
    const state = want orelse return;
    if (!unsent() or sys.nowNs() < try_at) return;
    tries_left -= 1;
    try_at = sys.nowNs() + std.time.ns_per_s;
    var b: [32]u8 = undefined;
    const field = std.fmt.bufPrint(&b, ",\"state\":\"{s}\"", .{@tagName(state)}) catch return;
    if (!send("report_agent", field)) return;
    arrived = true;
    tries_left = 0;
}

pub fn release() void {
    if (arrived) _ = send("release_agent", "");
    arrived = false;
    want = null;
    socket_path = "";
}

fn tryNow() void {
    tries_left = 30;
    try_at = 0;
}

fn paneOf(inside: ?[]const u8, terminal: ?[]const u8, id: ?[]const u8) ?[]const u8 {
    if (!std.mem.eql(u8, inside orelse "", "1") or !std.mem.eql(u8, terminal orelse "", "herdr")) return null;
    const p = id orelse return null;
    if (p.len == 0 or p.len > 64) return null;
    for (p) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ":-_.", c) == null) return null;
    return p;
}

fn send(method: []const u8, field: []const u8) bool {
    var to: linux.sockaddr.un = .{ .path = @splat(0) };
    if (socket_path.len == 0 or socket_path.len >= to.path.len) return false;
    @memcpy(to.path[0..socket_path.len], socket_path);
    seq = @max(seq + 1, @as(u64, @intCast(@max(sys.wallMs(), 0))) * 1000);
    var b: [512]u8 = undefined;
    const line = std.fmt.bufPrint(&b, "{{\"id\":\"awl:{d}\",\"method\":\"pane.{s}\",\"params\":{{\"pane_id\":\"{s}\",\"source\":\"awl\",\"agent\":\"awl\",\"seq\":{d}{s}}}}}\n", .{ seq, method, pane, seq, field }) catch return false;
    const s: sys.fd_t = @intCast(sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0)) catch return false);
    defer sys.close(s);
    if (linux.errno(linux.connect(s, @ptrCast(&to), @sizeOf(linux.sockaddr.un))) != .SUCCESS) return false;
    const n = sys.check(linux.sendto(s, line.ptr, line.len, linux.MSG.NOSIGNAL, null, 0)) catch return false;
    return n == line.len;
}

test "herdr: only a pane of Herdr itself, with an id that needs no quoting" {
    const t = std.testing;
    try t.expectEqualStrings("w2:p1", paneOf("1", "herdr", "w2:p1").?);
    for ([_][3]?[]const u8{ .{ null, "herdr", "w2:p1" }, .{ "1", "ghostty", "w2:p1" }, .{ "1", null, "w2:p1" }, .{ "1", "herdr", null }, .{ "1", "herdr", "" }, .{ "1", "herdr", "p\"," }, .{ "1", "herdr", "p" ** 65 } }) |c|
        try t.expectEqual(null, paneOf(c[0], c[1], c[2]));
}

test "herdr: a state is sent once, a lost report again a second later, and release ends it" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var pb: [64]u8 = undefined;
    socket_path = try std.fmt.bufPrint(&pb, "/proc/self/fd/{d}/h", .{tmp.dir.handle});
    pane = "w1:p1";
    defer {
        socket_path = "";
        pane = "";
        want = null;
        arrived = false;
        tries_left = 0;
    }
    report(.working);
    var tries: usize = 1;
    while (unsent()) : (tries += 1) {
        try_at = 0;
        retry();
    }
    try t.expectEqual(30, tries);
    report(.working);
    try t.expect(!unsent());
    report(.idle);
    try t.expect(unsent());
    const l: sys.fd_t = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0)));
    defer sys.close(l);
    var at: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(at.path[0..socket_path.len], socket_path);
    _ = try sys.check(linux.bind(l, @ptrCast(&at), @sizeOf(linux.sockaddr.un)));
    _ = try sys.check(linux.listen(l, 8));
    report(.idle);
    try t.expect(unsent());
    try_at = 0;
    retry();
    try t.expect(!unsent());
    report(.idle);
    report(.blocked);
    repeat();
    release();
    release();
    report(.working);
    var last: u64 = 0;
    for ([_][]const u8{ "pane.report_agent idle", "pane.report_agent blocked", "pane.report_agent blocked", "pane.release_agent " }) |expected| {
        const c: sys.fd_t = @intCast(try sys.check(linux.accept4(l, null, null, linux.SOCK.CLOEXEC)));
        defer sys.close(c);
        var b: [512]u8 = undefined;
        const Got = struct { method: []const u8, params: struct { pane_id: []const u8, source: []const u8, agent: []const u8, seq: u64, state: []const u8 = "" }, id: []const u8 };
        const got = try std.json.parseFromSlice(Got, t.allocator, b[0..try sys.read(c, &b)], .{});
        defer got.deinit();
        var wb: [64]u8 = undefined;
        try t.expectEqualStrings(expected, try std.fmt.bufPrint(&wb, "{s} {s}", .{ got.value.method, got.value.params.state }));
        try t.expectEqualStrings("w1:p1", got.value.params.pane_id);
        try t.expect(got.value.params.seq > last);
        last = got.value.params.seq;
    }
    try t.expectEqual(linux.E.AGAIN, linux.errno(linux.accept4(l, null, null, linux.SOCK.CLOEXEC)));
}
