//! What the model read in this context with `read`: per file, a stat and a hash of what it held. The files
//! are checked before and after a tool runs, and one changed by something other than awl's own write and
//! edit is named once in the next tool result: "[changed since you read it: src/a.py]". Cleared whenever
//! messages leave the context (agent.zig: a reset, trimming, a rewind, a new conversation).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const session = @import("session.zig");
const Buf = @import("buf.zig").Buf;

/// A file as stat sees it. `settled`: it was not written in the last 20 ms. File times move in ticks
/// (10 ms on some kernels), so a file written just now can be written again with the same size and times.
pub const Sig = struct {
    ino: u64,
    dev: u64,
    size: u64,
    mtime: i128,
    ctime: i128,
    settled: bool,
    mode: u16 = 0,

    pub fn isFile(s: Sig) bool {
        return linux.S.ISREG(s.mode);
    }
    pub fn isDir(s: Sig) bool {
        return linux.S.ISDIR(s.mode);
    }
    pub fn eql(a: Sig, b: Sig) bool {
        return a.ino == b.ino and a.dev == b.dev and a.size == b.size and a.mtime == b.mtime and a.ctime == b.ctime;
    }
};

const File = struct {
    show_b: [512]u8 = undefined, // the path as the model wrote it
    show_n: usize = 0,
    real_b: [1024]u8 = undefined, // the same with links followed: a file under two names is one record
    real_n: usize = 0,
    seq: u64 = 0, // when it was last read, written or edited; 0: a free place
    size: u64 = 0,
    hash: ?u64 = null, // null: over hash_max, where a new stat alone counts as a change
    sig: ?Sig = null, // null: not settled, so the next check reads the file
    state: enum { same, changed, told } = .same, // told: nothing more to say until the model reads, writes or edits it

    fn show(f: *const File) []const u8 {
        return f.show_b[0..f.show_n];
    }

    fn holds(f: *File, size: u64, hash: ?u64, sig: ?Sig) void {
        f.size = size;
        f.hash = hash;
        f.sig = if (sig) |s| (if (s.settled or hash == null) s else null) else null;
    }
};
var files: [64]File = [_]File{.{}} ** 64;
var clock: u64 = 0;
var cur: ?*File = null; // the file this call read, wrote or edited
pub const hash_max = 64 << 20;
const listed_max = 20; // paths in one note; the rest are counted

pub fn clear() void {
    for (&files) |*f| f.seq = 0;
    cur = null;
}

pub fn sign(path: []const u8) ?Sig {
    var zb: [4096]u8 = undefined;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, path), 0, linux.STATX.BASIC_STATS, &st)) != .SUCCESS) return null;
    const ns = struct {
        fn f(ts: anytype) i128 {
            return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
        }
    }.f;
    var now: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &now);
    const last = @max(ns(st.mtime), ns(st.ctime));
    return .{ .ino = st.ino, .dev = @as(u64, st.dev_major) << 32 | st.dev_minor, .size = st.size, .mtime = ns(st.mtime), .ctime = ns(st.ctime), .settled = ns(now) - last > 20 * std.time.ns_per_ms, .mode = st.mode };
}

fn hashOf(b: []const u8) ?u64 {
    return if (b.len > hash_max) null else std.hash.Wyhash.hash(0, b);
}

/// hashOf a file on disk, read in pieces: another program may cut it short meanwhile, and a mapped page
/// past its end would be a SIGBUS.
fn hashFile(path: []const u8) ?u64 {
    var h = std.hash.Wyhash.init(0);
    return if (feed(path, &h)) h.final() else null;
}

const Sha256 = std.crypto.hash.sha2.Sha256;
pub const Digest = [Sha256.digest_length]u8;
pub fn digest(path: []const u8) ?Digest {
    var h = Sha256.init(.{});
    return if (feed(path, &h)) h.finalResult() else null;
}

fn feed(path: []const u8, h: anytype) bool {
    const S = struct {
        var b: [64 << 10]u8 = undefined;
    };
    const fd = sys.open(path, .{ .CLOEXEC = true, .NONBLOCK = true }, 0) catch return false;
    defer sys.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS or !linux.S.ISREG(st.mode)) return false;
    var total: usize = 0;
    while (total <= hash_max) {
        const n = sys.read(fd, &S.b) catch return false;
        if (n == 0) return true;
        h.update(S.b[0..n]);
        total += n;
    }
    return false;
}

fn find(real: []const u8) ?*File {
    for (&files) |*f| if (f.seq > 0 and std.mem.eql(u8, f.real_b[0..f.real_n], real)) return f;
    return null;
}

/// Files awl writes itself: the session view changes with every message, a command's log as it runs.
fn awlsOwn(real: []const u8) bool {
    var pb: [40]u8 = undefined;
    const logs = std.fmt.bufPrint(&pb, "/tmp/awl-{d}-", .{linux.getpid()}) catch return false;
    if (std.mem.startsWith(u8, real, logs)) return true;
    return session.view_path.len > 0 and std.mem.eql(u8, std.fs.path.basename(real), std.fs.path.basename(session.view_path));
}

/// `read` opened `path` (`real`: links followed) and found `b` in it; `sig` is from before it was opened.
/// The 64 files read last are kept.
pub fn saw(path: []const u8, real: []const u8, sig: ?Sig, b: []const u8) void {
    if (path.len > 512 or real.len > 1024 or awlsOwn(real)) return;
    const f = find(real) orelse blk: {
        var old = &files[0];
        for (&files) |*x| if (x.seq < old.seq) {
            old = x;
        };
        old.state = .same;
        break :blk old;
    };
    @memcpy(f.show_b[0..path.len], path);
    f.show_n = path.len;
    @memcpy(f.real_b[0..real.len], real);
    f.real_n = real.len;
    touch(f);
    f.holds(b.len, hashOf(b), sig);
}

/// awl's own write or edit put `parts` in the file `real`: that is no change to tell. The next check reads
/// it once, so a program that wrote over it at the same moment is still seen.
pub fn wrote(real: []const u8, parts: []const []const u8) void {
    const f = find(real) orelse return;
    var h = std.hash.Wyhash.init(0);
    var n: usize = 0;
    for (parts) |p| {
        h.update(p);
        n += p.len;
    }
    touch(f);
    f.holds(n, if (n > hash_max) null else h.final(), if (n > hash_max) sign(f.show()) else null);
}

fn touch(f: *File) void {
    clock += 1;
    f.seq = clock;
    if (f.state == .told) f.state = .same; // .changed stays: it is said with this call's result
    cur = f;
}

/// Compare the files with what the model knows of them. `known`: texts the model wrote or gets with this
/// result (a command, a list of changed files); a change to a file one of them names is no news. null: none is.
pub fn check(known: ?[]const []const u8) void {
    for (&files) |*f| {
        if (f.seq == 0 or f.state != .same) continue;
        const now = sign(f.show());
        if (now != null and f.sig != null and now.?.eql(f.sig.?)) continue;
        const told = if (known) |ks| for (ks) |k| {
            if (names(k, f.show())) break true;
        } else false else true;
        const s = now orelse {
            f.state = if (told) .told else .changed; // gone
            continue;
        };
        if (!told and s.size != f.size) { // no need to read it
            f.state = .changed;
            continue;
        }
        const h = hashFile(f.show());
        if (told or (h != null and h == f.hash and s.size == f.size)) f.holds(s.size, h, s) else f.state = .changed;
    }
}

/// A call's JSON arguments as `check` matches them: each string decoded (a name after a line break, or
/// written \u00e9, is a word there), on lines of their own. As they are when they are no JSON.
pub fn words(a: std.mem.Allocator, args: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, args, '\\') == null) return args;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var sc = std.json.Scanner.initCompleteInput(a, args);
    while (true) switch (sc.nextAlloc(a, .alloc_if_needed) catch return args) {
        .string, .allocated_string => |s| {
            out.appendSlice(a, s) catch return args;
            out.append(a, '\n') catch return args;
        },
        .end_of_document => return out.items,
        else => {},
    };
}

/// `text` has the file's name as a word of its own, or a pattern for its kind (*.py).
fn names(text: []const u8, path: []const u8) bool {
    const name = std.fs.path.basename(path);
    const ext = std.fs.path.extension(name);
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, name)) |i| : (from = i + 1) {
        const after = text[i + name.len ..];
        const more = after.len > 0 and (word(after[0]) or (after[0] == '.' and after.len > 1 and word(after[1])));
        if (!more and (i == 0 or !(word(text[i - 1]) or text[i - 1] == '.'))) return true;
    }
    from = 0;
    if (ext.len > 1) while (std.mem.indexOfPos(u8, text, from, ext)) |i| : (from = i + 1) {
        if (i > 0 and text[i - 1] == '*' and (i + ext.len == text.len or !word(text[i + ext.len]))) return true;
    };
    return false;
}

fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c >= 0x80;
}

/// Before a tool runs: what changed since the last one (the user's editor, a background job).
pub fn begin() void {
    cur = null;
    check(&.{});
}

/// Name the changed files not named yet at the end of a tool's result. `tool` and `ok`: the call's, for
/// the file it worked on, whose lines in this very result are the new ones.
pub fn note(out: *Buf, tool: []const u8, ok: bool) void {
    var n: usize = 0;
    for (&files) |*f| {
        if (f.seq == 0 or f.state != .changed) continue;
        f.state = .told;
        n += 1;
        if (n > listed_max) continue;
        out.add(if (n == 1) "\n[changed since you read it: " else ", ");
        for (f.show()) |c| out.byte(if (c < 0x20 or c == 0x7f) ' ' else c); // no line of its own from a name
        if (f == cur and ok) {
            f.state = .same; // the model has it as it is now: watch it again
            out.add(if (std.mem.eql(u8, tool, "read")) " (shown here as it is now)" else if (std.mem.eql(u8, tool, "edit")) " (before this edit)" else " (before this write replaced it)");
        } else if (sign(f.show()) == null) out.add(" (gone)");
    }
    if (n > listed_max) out.print(", and {d} more", .{n - listed_max});
    if (n > 0) out.byte(']');
}

const t = std.testing;
const tools = @import("tools.zig");
var tb: [2][160]u8 = undefined;
fn tpath(k: usize, name: []const u8) []const u8 {
    var zb: [160]u8 = undefined;
    const d = std.fmt.bufPrint(&zb, "/tmp/awl-test-{d}", .{linux.getpid()}) catch unreachable;
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, d), 0o755);
    return std.fmt.bufPrint(&tb[k], "/tmp/awl-test-{d}/{s}", .{ linux.getpid(), name }) catch unreachable;
}
fn put(path: []const u8, text: []const u8) !void { // as an editor that writes in place
    const fd = try sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, text);
}
fn call(name: []const u8, comptime f: []const u8, a: anytype) ![]const u8 {
    const S = struct {
        var out = Buf.init(1 << 20);
    };
    var ab: [600]u8 = undefined;
    S.out.reset();
    _ = try tools.run(name, try std.fmt.bufPrint(&ab, f, a), &S.out);
    return S.out.items();
}

test "a file the model read that something else changed is named once, until it is read again" {
    clear();
    defer clear();
    const p = tpath(0, "r1.txt");
    try put(p, "one\n");
    var eb: [300]u8 = undefined;
    const want = try std.fmt.bufPrint(&eb, "\n[changed since you read it: {s}]", .{p});
    try t.expectEqualStrings("1→one\n", try call("read", "{{\"path\":\"{s}\"}}", .{p}));
    try t.expect(std.mem.indexOf(u8, try call("fetch", "{{\"url\":\"x:\"}}", .{}), "changed since") == null);
    try put(p, "two\n"); // the same size, at once: the times alone may not tell
    try t.expect(std.mem.endsWith(u8, try call("fetch", "{{\"url\":\"x:\"}}", .{}), want));
    try put(p, "three\n");
    try t.expect(std.mem.indexOf(u8, try call("fetch", "{{\"url\":\"x:\"}}", .{}), "changed since") == null);
    try t.expectEqualStrings("1→three\n", try call("read", "{{\"path\":\"{s}\"}}", .{p}));
    try put(p, "four\n");
    const got = try call("read", "{{\"path\":\"{s}\"}}", .{p});
    try t.expect(std.mem.startsWith(u8, got, "1→four\n\n[changed since you read it: "));
    try t.expect(std.mem.endsWith(u8, got, "r1.txt (shown here as it is now)]"));
    try put(p, "five\n"); // read again since: watched again
    try t.expect(std.mem.endsWith(u8, try call("fetch", "{{\"url\":\"x:\"}}", .{}), want));
    _ = try call("read", "{{\"path\":\"{s}\"}}", .{p});
    var zb: [200]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, p), 0);
    try t.expect(std.mem.endsWith(u8, try call("fetch", "{{\"url\":\"x:\"}}", .{}), "r1.txt (gone)]"));
}

test "awl's own write and edit are no change to tell; one made before them is" {
    clear();
    defer clear();
    const p = tpath(0, "r2.txt");
    try put(p, "one\ntwo\n");
    _ = try call("read", "{{\"path\":\"{s}\"}}", .{p});
    try t.expect(std.mem.indexOf(u8, try call("edit", "{{\"path\":\"{s}\",\"old_string\":\"one\",\"new_string\":\"1\"}}", .{p}), "changed since") == null);
    try t.expect(std.mem.indexOf(u8, try call("write", "{{\"path\":\"{s}\",\"content\":\"one\\ntwo\\n\"}}", .{p}), "changed since") == null);
    try t.expect(std.mem.indexOf(u8, try call("fetch", "{{\"url\":\"x:\"}}", .{}), "changed since") == null);
    try put(p, "one\n2\n");
    try t.expect(std.mem.endsWith(u8, try call("edit", "{{\"path\":\"{s}\",\"old_string\":\"one\",\"new_string\":\"1\"}}", .{p}), "r2.txt (before this edit)]"));
    try put(p, "x\n");
    try t.expect(std.mem.endsWith(u8, try call("write", "{{\"path\":\"{s}\",\"content\":\"y\"}}", .{p}), "r2.txt (before this write replaced it)]"));
    try put(p, "z\n");
    try t.expect(std.mem.endsWith(u8, try call("edit", "{{\"path\":\"{s}\",\"old_string\":\"y\",\"new_string\":\"1\"}}", .{p}), "r2.txt]")); // the edit failed
}

test "/undo: the files it puts back are no change to tell, another file's change before it is" {
    clear();
    defer clear();
    const p = tpath(0, "u1.txt");
    const q = tpath(1, "u2.txt");
    try put(p, "one\n");
    try put(q, "one\n");
    _ = try call("read", "{{\"path\":\"{s}\"}}", .{p});
    _ = try call("read", "{{\"path\":\"{s}\"}}", .{q});
    @import("undo.zig").newTurn();
    _ = try call("edit", "{{\"path\":\"{s}\",\"old_string\":\"one\",\"new_string\":\"1\"}}", .{p});
    try put(q, "two\n");
    var o = Buf.init(1 << 16);
    defer o.free();
    try t.expect(tools.undoLast(&o) == 1);
    var eb: [300]u8 = undefined;
    try t.expect(std.mem.endsWith(u8, try call("fetch", "{{\"url\":\"x:\"}}", .{}), try std.fmt.bufPrint(&eb, "\n[changed since you read it: {s}]", .{q})));
}

test "a file written again with what it held, or touched, did not change" {
    clear();
    defer clear();
    const p = tpath(0, "r3.txt");
    try put(p, "same\n");
    _ = try call("read", "{{\"path\":\"{s}\"}}", .{p});
    try put(p, "same\n");
    var zb: [200]u8 = undefined;
    _ = linux.fchmodat(linux.AT.FDCWD, sys.z(&zb, p), 0o600);
    try t.expect(std.mem.indexOf(u8, try call("fetch", "{{\"url\":\"x:\"}}", .{}), "changed since") == null);
}

test "names: a command's own files, by name or by *.ext" {
    try t.expect(names("sed -i s/a/b/ src/a.py", "src/a.py"));
    try t.expect(names("cd src && black a.py;", "/w/src/a.py"));
    try t.expect(names("sed -i s/a/b/ src/*.py", "src/a.py"));
    try t.expect(names("make fmt", "src/a.py") == false);
    try t.expect(names("sed -i x data.py", "src/a.py") == false);
    try t.expect(names("cat a.py.bak a.pyc", "src/a.py") == false);
    try t.expect(names("cat *.pyc", "src/a.py") == false);
    try t.expect(names("cat *", "Makefile") == false);
}

test "the 64 files read last are kept; a note lists 20 and counts the rest; clear forgets" {
    clear();
    defer clear();
    for (0..66) |i| {
        var nb: [16]u8 = undefined;
        const p = tpath(0, try std.fmt.bufPrint(&nb, "m{d}\n", .{i})); // a newline in the name
        try put(p, "a");
        saw(p, p, sign(p), "a");
    }
    for (0..66) |i| {
        var nb: [16]u8 = undefined;
        try put(tpath(0, try std.fmt.bufPrint(&nb, "m{d}\n", .{i})), "bb");
    }
    begin();
    var out = Buf.init(1 << 16);
    defer out.free();
    note(&out, "bash", true);
    try t.expect(std.mem.endsWith(u8, out.items(), ", and 44 more]"));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, out.items(), "\n")); // the note's own line start
    for (0..66) |i| {
        var nb: [16]u8 = undefined;
        var zb: [200]u8 = undefined;
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, tpath(0, try std.fmt.bufPrint(&nb, "m{d}\n", .{i}))), 0);
    }
    clear();
    out.reset();
    begin();
    note(&out, "bash", true);
    try t.expectEqual(@as(usize, 0), out.len);
}

test "a command's names are matched as the shell gets them, not as JSON escapes them" {
    clear();
    defer clear();
    const p = tpath(0, "\u{e9}1.txt");
    const q = tpath(1, "w1.txt");
    try put(p, "one\n");
    try put(q, "one\n");
    _ = try call("read", "{{\"path\":\"{s}\"}}", .{p});
    _ = try call("read", "{{\"path\":\"{s}\"}}", .{q});
    const got = try call("bash", "{{\"command\":\"cd /tmp/awl-test-{d}\\nsed -i s/one/two/ \\\\\\n\\tw1.txt \\u00e91.txt; echo done\"}}", .{linux.getpid()});
    try t.expect(std.mem.indexOf(u8, got, "done") != null);
    try t.expect(std.mem.indexOf(u8, got, "changed since") == null);
    try put(q, "three\n");
    try t.expect(std.mem.endsWith(u8, try call("fetch", "{{\"url\":\"x:\"}}", .{}), "w1.txt]")); // still watched
}
