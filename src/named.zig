const std = @import("std");
const fit = @import("fit.zig");
const reads = @import("reads.zig");
const sandbox = @import("sandbox.zig");
const sys = @import("sys.zig");
const Words = @import("gitlogin.zig").Words;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const eql = std.mem.eql;

pub const File = struct { path: []const u8, sig: reads.Sig, digest: ?reads.Digest = null };
pub const Change = struct { path: []const u8, gone: bool = false };
pub const Stat = *const fn (path: []const u8) ?reads.Sig;
pub const Error = Allocator.Error || error{NameTooLong};

const npm = [_][]const u8{ "npm", "pnpm", "yarn", "bun" };
const makefiles = [_][]const u8{ "GNUmakefile", "makefile", "Makefile" };
const enters = [_][]const u8{ "cd", "pushd", "-C", "--directory", "--prefix", "--cwd", "--dir", "--chdir" };

const KernelMade = enum(u64) { proc = 0x9fa0, sysfs = 0x62656572, cgroup = 0x27e0eb, cgroup2 = 0x63677270, debugfs = 0x64626720, tracefs = 0x74726163, _ };

pub fn sign(path: []const u8) ?reads.Sig {
    const s = reads.sign(path) orelse return null;
    if (!s.isFile()) return s;
    var b: [4096]u8 = undefined;
    var st: [32]u64 = undefined;
    if (linux.errno(linux.syscall2(.statfs, @intFromPtr(sys.z(&b, path).ptr), @intFromPtr(&st))) != .SUCCESS) return s;
    return switch (@as(KernelMade, @enumFromInt(st[0]))) {
        _ => s,
        else => null,
    };
}

pub fn read(a: Allocator, cmd: []const u8, dir: []const u8, root: []const u8) Error![]const File {
    const found = try files(a, cmd, dir, root, &sign);
    var left: u64 = reads.hash_max;
    for (found) |*f| if (f.sig.size <= left) {
        left -= f.sig.size;
        f.digest = reads.digest(f.path);
    };
    return found;
}

pub fn files(a: Allocator, cmd: []const u8, dir: []const u8, root: []const u8, stat: Stat) Error![]File {
    var words: std.ArrayList([]const u8) = .empty;
    try split(a, cmd, &words);
    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.append(a, dir);
    if (root.len > 0 and !eql(u8, root, dir)) try dirs.append(a, root);
    var found: std.ArrayList(File) = .empty;
    var before: []const u8 = "";
    var entered = dir;
    for (words.items) |w| {
        const to = if (isOne(&enters, before)) w else folderOption(w);
        if (w[0] != '-' or !isOne(enters[0..2], before)) before = w;
        const cut = redirect(to, 0);
        for ([_][]const u8{ to, if (cut < to.len) to[0..cut] else "" }) |name| {
            if (name.len == 0) continue;
            for ([_][]const u8{ dir, root, entered }) |from| {
                var b: [4095]u8 = undefined;
                const at = try place(&b, from, name, stat) orelse continue;
                if (!at.sig.isDir()) continue;
                entered = try a.dupe(u8, at.path);
                if (!isOne(dirs.items, at.path)) try dirs.append(a, entered);
            }
        }
    }
    for (words.items) |w| {
        var end: usize = 0;
        for (0..w.len) |i| {
            const mark = if (i > 0) w[i - 1] else 0;
            if (i == 0 or mark == '<' or mark == '>') end = redirect(w, i);
            const short = i == 2 and w[0] == '-' and w[1] != '-';
            if (i > 0 and !short and std.mem.indexOfScalar(u8, "=<>@", mark) == null) continue;
            for (dirs.items) |d| {
                _ = try look(a, w[i..end], d, stat, &found);
                if (end < w.len) _ = try look(a, w[i..], d, stat, &found);
            }
        }
        const program = std.fs.path.basename(w);
        if (isOne(&npm, program)) for (dirs.items) |d| {
            var up = d;
            while (!try look(a, "package.json", up, stat, &found)) up = std.fs.path.dirname(up) orelse break;
        };
        if (eql(u8, program, "make")) for (dirs.items) |d| for (makefiles) |f| {
            _ = try look(a, f, d, stat, &found);
        };
    }
    return found.items;
}

fn split(a: Allocator, cmd: []const u8, words: *std.ArrayList([]const u8)) Allocator.Error!void {
    var it = Words{ .s = cmd };
    while (try it.next(a)) |w| {
        if (w.text.len == 0) continue;
        try words.append(a, w.text);
        if (w.text.len < cmd.len and std.mem.indexOfAny(u8, w.text, " \t;&|()\n`") != null) try split(a, w.text, words);
    }
}

fn redirect(w: []const u8, from: usize) usize {
    return std.mem.indexOfAnyPos(u8, w, from, "<>") orelse w.len;
}

fn folderOption(w: []const u8) []const u8 {
    if (std.mem.startsWith(u8, w, "-C")) return std.mem.trimStart(u8, w[2..], "=");
    const i = std.mem.indexOfScalar(u8, w, '=') orelse return "";
    return if (isOne(&enters, w[0..i])) w[i + 1 ..] else "";
}

fn inside(path: []const u8, dir: []const u8) bool {
    return dir.len > 0 and path.len > dir.len + 1 and std.mem.startsWith(u8, path, dir) and path[dir.len] == '/';
}

fn isOne(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (eql(u8, x, s)) return true;
    return false;
}

fn join(b: *[4095]u8, dir: []const u8, name: []const u8) []const u8 {
    var rest = name;
    while (std.mem.startsWith(u8, rest, "./")) rest = rest[2..];
    if (eql(u8, rest, "~")) return sandbox.absolute(sys.getenv("HOME") orelse "", "", b);
    const home = std.mem.startsWith(u8, rest, "~/");
    return sandbox.absolute(if (home) rest[2..] else rest, if (home) sys.getenv("HOME") orelse "" else dir, b);
}

fn place(b: *[4095]u8, dir: []const u8, name: []const u8, stat: Stat) error{NameTooLong}!?File {
    const path = join(b, dir, name);
    if (path.len > 0) return .{ .path = path, .sig = stat(path) orelse return null };
    if (name.len > b.len) return null;
    var parts = std.mem.splitScalar(u8, name, '/');
    const top = join(b, dir, parts.first());
    if (top.len > 0 and stat(top) == null) return null;
    parts.reset();
    while (parts.next()) |p| if (p.len > 255) return null;
    return error.NameTooLong;
}

fn look(a: Allocator, name: []const u8, dir: []const u8, stat: Stat, found: *std.ArrayList(File)) Error!bool {
    if (name.len == 0) return false;
    var b: [4095]u8 = undefined;
    const at = try place(&b, dir, name, stat) orelse return false;
    if (at.sig.isFile() and find(found.items, at.path) == null) try found.append(a, .{ .path = try a.dupe(u8, at.path), .sig = at.sig });
    return at.sig.isFile();
}

fn find(list: []const File, path: []const u8) ?File {
    for (list) |f| if (eql(u8, f.path, path)) return f;
    return null;
}

pub fn changed(was: []const File, now: []const File) ?Change {
    for (now) |f| {
        const old = find(was, f.path) orelse return .{ .path = f.path };
        if (!f.sig.eql(old.sig) or !std.meta.eql(f.digest, old.digest)) return .{ .path = f.path };
    }
    for (was) |f| if (find(now, f.path) == null) return .{ .path = f.path, .gone = true };
    return null;
}

pub fn reach(a: Allocator, list: []const File, canChange: *const fn (path: []const u8) bool) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (list, 0..) |f, i| if (canChange(f.path)) {
        for (list[0..i]) |g| {
            if (g.sig.ino == f.sig.ino and g.sig.dev == f.sig.dev and isOne(out.items, g.path)) break;
        } else try out.append(a, f.path);
    };
    return out.items;
}

pub fn unread(a: Allocator, list: []const File) Allocator.Error![]const File {
    var out: std.ArrayList(File) = .empty;
    for (list) |f| if (f.digest == null) try out.append(a, f);
    return out.items;
}

pub fn note(a: Allocator, dir: []const u8, moved: ?Change, in_reach: []const []const u8, not_read: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (moved) |m| {
        try show(a, &out, dir, m.path);
        try out.appendSlice(a, if (m.gone) " was removed" else " changed");
        try out.appendSlice(a, " since you were asked, so nothing ran yet");
    }
    if (in_reach.len > 0) {
        if (out.items.len > 0) try out.appendSlice(a, ". ");
        try out.appendSlice(a, "A background job is running and can change ");
        try showAll(a, &out, dir, in_reach);
    }
    if (not_read.len > 0) {
        if (out.items.len > 0) try out.appendSlice(a, ". ");
        try out.appendSlice(a, "awl compares only size and times, not what is in ");
        try showAll(a, &out, dir, not_read);
    }
    return out.items;
}

fn showAll(a: Allocator, out: *std.ArrayList(u8), dir: []const u8, paths: []const []const u8) Allocator.Error!void {
    try show(a, out, dir, paths[0]);
    if (paths.len > 1) try out.print(a, " and {d} more", .{paths.len - 1});
}

fn show(a: Allocator, out: *std.ArrayList(u8), dir: []const u8, path: []const u8) Allocator.Error!void {
    const name = if (inside(path, dir)) path[dir.len + 1 ..] else path;
    var i: usize = 0;
    while (i < name.len) {
        var b: [16]u8 = undefined;
        const n = std.unicode.utf8ByteSequenceLength(name[i]) catch 1;
        const p = fit.spelled(name, i, &b) orelse fit.Piece{ .len = n, .cols = 0, .show = name[i .. i + n] };
        try out.appendSlice(a, p.show orelse "");
        i += p.len;
    }
}
