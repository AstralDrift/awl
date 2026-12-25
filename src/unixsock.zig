const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");

pub fn dead(dfd: i32, name: [:0]const u8, older_s: i64) bool {
    const f = sys.check(linux.openat(dfd, name, .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true }, 0)) catch return false;
    defer sys.close(@intCast(f));
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(@intCast(f), "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .CTIME = true }, &st)) != .SUCCESS) return false;
    if (!st.mask.CTIME or !linux.S.ISSOCK(st.mode) or sys.wallSec() - st.ctime.sec < older_s) return false;
    var to: linux.sockaddr.un = .{ .path = @splat(0) };
    _ = std.fmt.bufPrintZ(&to.path, "/proc/self/fd/{d}", .{f}) catch return false;
    for ([_]u32{ linux.SOCK.DGRAM, linux.SOCK.STREAM, linux.SOCK.SEQPACKET }) |kind| {
        const s = sys.check(linux.socket(linux.AF.UNIX, kind | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0)) catch return false;
        defer sys.close(@intCast(s));
        if (linux.errno(linux.connect(@intCast(s), @ptrCast(&to), @sizeOf(linux.sockaddr.un))) != .CONNREFUSED) return false;
    }
    return true;
}

test "only a socket that no process holds is dead, and not in its first seconds" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dfd = tmp.dir.handle;
    var fds: [4]i32 = undefined;
    for (&fds, [_]u32{ linux.SOCK.STREAM, linux.SOCK.STREAM, linux.SOCK.DGRAM, linux.SOCK.SEQPACKET }, 0..) |*fd, kind, i| {
        fd.* = @intCast(try sys.check(linux.socket(linux.AF.UNIX, kind | linux.SOCK.CLOEXEC, 0)));
        var sa: linux.sockaddr.un = .{ .path = @splat(0) };
        _ = try std.fmt.bufPrintZ(&sa.path, "/proc/self/fd/{d}/{d}", .{ dfd, i });
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(fd.*, @ptrCast(&sa), @sizeOf(linux.sockaddr.un))));
    }
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.listen(fds[0], 1)));
    for ([_][:0]const u8{ "0", "1", "2", "3" }, fds) |name, fd| {
        try std.testing.expect(!dead(dfd, name, 0));
        sys.close(fd);
        try std.testing.expect(dead(dfd, name, 0));
        try std.testing.expect(!dead(dfd, name, 1000));
    }
    try std.testing.expect(!dead(dfd, "none", 0));
}
