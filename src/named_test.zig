const std = @import("std");
const t = std.testing;
const named = @import("named.zig");
const linux = std.os.linux;
const reads = @import("reads.zig");
const sys = @import("sys.zig");

const Entry = struct { []const u8, u64 };
const folder = 0;
var tree: []const Entry = &.{};

fn stat(path: []const u8) ?reads.Sig {
    for (tree) |e| if (std.mem.eql(u8, e[0], path)) return .{
        .ino = 1,
        .dev = 1,
        .size = 9,
        .mtime = 0,
        .ctime = e[1],
        .settled = true,
        .mode = if (e[1] == folder) linux.S.IFDIR else linux.S.IFREG,
    };
    return null;
}

const project = [_]Entry{
    .{ "/p", folder },           .{ "/p/sub", folder },         .{ "/p/fetch.sh", 1 },     .{ "/p/data.json", 1 },
    .{ "/p/my file.sh", 1 },     .{ "/p/Makefile", 1 },         .{ "/p/package.json", 1 }, .{ "/p/sub/fetch.sh", 1 },
    .{ "/p/sub/Makefile", 1 },   .{ "/p/sub/package.json", 1 }, .{ "/p/sub/only.sh", 1 },  .{ "/tmp/x.sh", 1 },
    .{ "/usr/bin/python3", 1 },  .{ "/p/a", folder },           .{ "/p/a/@s", folder },    .{ "/p/a/@s/b.sh", 1 },
    .{ "/p/a/@s/deep", folder }, .{ "/p/a/package.json", 1 },   .{ "/h", folder },         .{ "/h/x.sh", 1 },
};

test "files: the files a command names, quoted, in a redirect, an option, another folder or a command inside it" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    tree = &project;
    const env = sys.envp;
    defer sys.envp = env;
    sys.envp = &.{"HOME=/h"};
    for ([_]struct { []const u8, []const u8, []const []const u8 }{
        .{ "/p", "sh fetch.sh", &.{"/p/fetch.sh"} },
        .{ "/p", "./fetch.sh; sh ./fetch.sh", &.{"/p/fetch.sh"} },
        .{ "/p", "sh <fetch.sh", &.{"/p/fetch.sh"} },
        .{ "/p", "sh <fetch.sh>out; cat out", &.{"/p/fetch.sh"} },
        .{ "/p", "sh fetch.sh>data.json", &.{ "/p/fetch.sh", "/p/data.json" } },
        .{ "/p", "tool --x=a/@s/b.sh", &.{"/p/a/@s/b.sh"} },
        .{ "/p", "tool --x=./a/@s/b.sh>out", &.{"/p/a/@s/b.sh"} },
        .{ "/p", "make -fsub/Makefile", &.{ "/p/Makefile", "/p/sub/Makefile" } },
        .{ "/p", "sh 'my file.sh'", &.{"/p/my file.sh"} },
        .{ "/p", "curl -d @data.json https://x.test/fetch.sh", &.{"/p/data.json"} },
        .{ "/p", "tool --script=fetch.sh", &.{"/p/fetch.sh"} },
        .{ "/p", "bash -c \"timeout 9 sh fetch.sh && echo 'data.json'\"", &.{ "/p/fetch.sh", "/p/data.json" } },
        .{ "/p", "echo \"$(sh fetch.sh)\"", &.{"/p/fetch.sh"} },
        .{ "/p", "/usr/bin/python3 /tmp/x.sh", &.{ "/usr/bin/python3", "/tmp/x.sh" } },
        .{ "/p", "cd sub && sh only.sh", &.{"/p/sub/only.sh"} },
        .{ "/p", "cd -- sub && sh only.sh", &.{"/p/sub/only.sh"} },
        .{ "/p", "cd -P -- sub; sh only.sh", &.{"/p/sub/only.sh"} },
        .{ "/p", "pushd -L sub; sh only.sh", &.{"/p/sub/only.sh"} },
        .{ "/p", "env --chdir=sub sh only.sh", &.{"/p/sub/only.sh"} },
        .{ "/p", "env --chdir sub sh only.sh", &.{"/p/sub/only.sh"} },
        .{ "/p", "cd ~ && sh x.sh", &.{"/h/x.sh"} },
        .{ "/p", "sh ~/x.sh", &.{"/h/x.sh"} },
        .{ "/p/sub", "sh fetch.sh", &.{ "/p/sub/fetch.sh", "/p/fetch.sh" } },
        .{ "/p", "npm test", &.{"/p/package.json"} },
        .{ "/p", "make -C sub all", &.{ "/p/Makefile", "/p/sub/Makefile" } },
        .{ "/p", "npm --prefix=sub ci", &.{ "/p/package.json", "/p/sub/package.json" } },
        .{ "/p", "make -Csub>out all", &.{ "/p/Makefile", "/p/sub/Makefile" } },
        .{ "/p", "make -C=sub all", &.{ "/p/Makefile", "/p/sub/Makefile" } },
        .{ "/p", "tool --cwd=a/@s b.sh", &.{"/p/a/@s/b.sh"} },
        .{ "/p/a/@s/deep", "npm test", &.{ "/p/a/package.json", "/p/package.json" } },
        .{ "/p", "cd a/@s && npm test", &.{ "/p/package.json", "/p/a/package.json" } },
        .{ "/p", "ls sub # fetch.sh", &.{} },
        .{ "/p", "curl -s https://x.test", &.{} },
        .{ "/p", "", &.{} },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[1]});
        const got = try named.files(a, c[1], c[0], "/p", &stat);
        try t.expectEqual(c[2].len, got.len);
        for (c[2], got) |want, f| try t.expectEqualStrings(want, f.path);
    }
}

test "changed: a file rewritten, made or removed since the question is named" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cmd = "sh fetch.sh data.json";
    const both = [_]Entry{ .{ "/p/fetch.sh", 1 }, .{ "/p/data.json", 1 } };
    for ([_]struct { []const Entry, []const Entry, ?named.Change }{
        .{ &both, &both, null },
        .{ &both, &.{ .{ "/p/fetch.sh", 1 }, .{ "/p/data.json", 2 } }, .{ .path = "/p/data.json" } },
        .{ &both, both[1..], .{ .path = "/p/fetch.sh", .gone = true } },
        .{ both[1..], &both, .{ .path = "/p/fetch.sh" } },
        .{ &.{}, &.{}, null },
    }) |c| {
        tree = c[0];
        const was = try named.files(a, cmd, "/p", "/p", &stat);
        tree = c[1];
        try t.expectEqualDeep(c[2], named.changed(was, try named.files(a, cmd, "/p", "/p", &stat)));
    }
}

const Held = struct {
    fd: i32,
    size: usize,
    path: []const u8,

    fn make(a: std.mem.Allocator, size: usize) !Held {
        const fd: i32 = @intCast(try sys.check(linux.memfd_create("script", linux.MFD.CLOEXEC)));
        _ = try sys.check(linux.ftruncate(fd, @intCast(size)));
        return .{ .fd = fd, .size = size, .path = try std.fmt.allocPrint(a, "/proc/self/fd/{d}", .{fd}) };
    }
};

test "read: other bytes of the same length, written through a mapping, are a change though size and times stay" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const script = try Held.make(a, 5);
    defer sys.close(script.fd);
    const rc = linux.mmap(null, 4096, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, script.fd, 0);
    const bytes: [*]u8 = @ptrFromInt(try sys.check(rc));
    defer _ = linux.munmap(bytes, 4096);
    @memcpy(bytes[0..5], "true\n");
    const cmd = try std.fmt.allocPrint(a, "sh {s}", .{script.path});
    const was = try named.read(a, cmd, "/", "");
    try t.expectEqual(null, named.changed(was, try named.read(a, cmd, "/", "")));
    @memcpy(bytes[0..5], "evil\n");
    const now = try named.read(a, cmd, "/", "");
    try t.expect(now[0].sig.eql(was[0].sig));
    try t.expectEqualDeep(@as(?named.Change, .{ .path = script.path }), named.changed(was, now));
}

test "read: what is past 64 MB in all is not read, and unread names it" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try Held.make(a, reads.hash_max);
    defer sys.close(big.fd);
    const small = try Held.make(a, 5);
    defer sys.close(small.fd);
    const got = try named.unread(a, try named.read(a, try std.fmt.allocPrint(a, "cat {s} {s}", .{ small.path, big.path }), "/", ""));
    try t.expectEqual(1, got.len);
    try t.expectEqualStrings(big.path, got[0].path);
}

test "read: a file the kernel makes does not count, by its file system and not by its path" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const script = try Held.make(a, 5);
    defer sys.close(script.fd);
    try t.expect(reads.sign("/proc/net/dev") != null);
    const cmd = try std.fmt.allocPrint(a, "cat /proc/net/dev /proc/self/net/route /sys/kernel/mm/transparent_hugepage/enabled {s}; cd /proc/net && cat dev", .{script.path});
    const got = try named.read(a, cmd, "/", "");
    try t.expectEqual(1, got.len);
    try t.expectEqualStrings(script.path, got[0].path);
}

test "files: a path that does not fit is refused where a file can be, and is no matter in other text" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deep = "/p/" ++ "d" ** 3990;
    tree = &.{ .{ "/p", folder }, .{ deep, folder }, .{ deep ++ "/.", folder }, .{ deep ++ "/sub", folder } };
    const long = "/" ++ "e" ** 200;
    for ([_][]const u8{ "sh sub" ++ long, "sh ./sub" ++ long, "sh <sub" ++ long, "cd sub" ++ long ++ " && sh x", "tool --cwd=sub" ++ long }) |cmd| {
        errdefer std.debug.print("{s}\n", .{cmd[0..12]});
        try t.expectError(error.NameTooLong, named.files(a, cmd, deep, "/p", &stat));
    }
    for ([_][]const u8{ "sh gone" ++ long, "echo sub/" ++ "e" ** 256, "echo sub" ++ "/e" ** 2100 }) |cmd| {
        errdefer std.debug.print("{s}\n", .{cmd[0..12]});
        try t.expectEqual(0, (try named.files(a, cmd, deep, "/p", &stat)).len);
    }
}

test "reach: only what a job can change, a file spelled two ways once" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    tree = &project;
    const one = stat("/p/fetch.sh").?;
    var other = one;
    other.ino = 2;
    const got = try named.reach(arena.allocator(), &.{
        .{ .path = "/usr/bin/sh", .sig = one },
        .{ .path = "/p/fetch.sh", .sig = one },
        .{ .path = "/p/./fetch.sh", .sig = one },
        .{ .path = "/p/data.json", .sig = other },
    }, &struct {
        fn inProject(path: []const u8) bool {
            return std.mem.startsWith(u8, path, "/p/");
        }
    }.inProject);
    try t.expectEqualDeep(@as([]const []const u8, &.{ "/p/fetch.sh", "/p/data.json" }), got);
}

test "note: what the question adds about a changed file and a background job, names spelled out" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    for ([_]struct { ?named.Change, []const []const u8, []const []const u8, []const u8 }{
        .{ null, &.{}, &.{}, "" },
        .{ null, &.{"/p/a/fetch.sh"}, &.{}, "A background job is running and can change a/fetch.sh" },
        .{ null, &.{ "/p/fetch.sh", "/p/b", "/tmp/c" }, &.{}, "A background job is running and can change fetch.sh and 2 more" },
        .{ .{ .path = "/tmp/x.sh" }, &.{}, &.{}, "/tmp/x.sh changed since you were asked, so nothing ran yet" },
        .{ .{ .path = "/p/fetch.sh", .gone = true }, &.{}, &.{}, "fetch.sh was removed since you were asked, so nothing ran yet" },
        .{ .{ .path = "/p/fetch.sh" }, &.{"/p/fetch.sh"}, &.{}, "fetch.sh changed since you were asked, so nothing ran yet. A background job is running and can change fetch.sh" },
        .{ .{ .path = "/p/\x1b[2J\u{202e}\xffé.sh" }, &.{}, &.{}, "\\u{1b}[2J\\u{202e}\\x{ff}é.sh changed since you were asked, so nothing ran yet" },
        .{ null, &.{}, &.{"/p/big.iso"}, "awl compares only size and times, not what is in big.iso" },
        .{ null, &.{"/p/big.iso"}, &.{ "/p/big.iso", "/p/b" }, "A background job is running and can change big.iso. awl compares only size and times, not what is in big.iso and 1 more" },
    }) |c| try t.expectEqualStrings(c[3], try named.note(arena.allocator(), "/p", c[0], c[1], c[2]));
}
