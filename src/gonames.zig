const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const Buf = @import("buf.zig").Buf;
const image = @import("image.zig");
const sandbox = @import("sandbox.zig");
const tools = @import("tools.zig");

const ask = "Before this is finished, one thing about the test files you added: in Go every top-level name in a package's tests is shared by all its files, and another change that adds one of the same name breaks the build of all of them. Keep the tests, and rename these the usual Go way, then run them once. A test is called TestSubject_Case, where Subject comes from its file's name and Case is what it checks: in retry_queue_test.go, TestRetryQueueStopsOnCancel becomes TestRetryQueue_StopsOnCancel. A helper, type or variable starts with the subject in lower case: retryQueueFixture. Do not say the same word twice in a name.";
const answer_again = "\nAfter that give your final answer again, all of it.";
const suffix = "_test.go";
const systems = "aix android darwin dragonfly freebsd hurd illumos ios js linux nacl netbsd openbsd plan9 solaris wasip1 windows zos";
const processors = "386 amd64 amd64p32 arm arm64 arm64be armbe loong64 mips mips64 mips64le mips64p32 mips64p32le mipsle ppc ppc64 ppc64le riscv riscv64 s390 s390x sparc sparc64 wasm";
pub const most_names = 60;

pub const Message = struct {
    out: *Buf,
    named: usize = 0,
    left_out: usize = 0,

    pub fn file(m: *Message, path: []const u8, text: []const u8) void {
        if (std.mem.eql(u8, std.fs.path.basename(path), "export_test.go")) return;
        var names = Names{ .text = text };
        const stem = stemOf(path);
        var first = true;
        while (names.next()) |n| {
            if (usual(n, stem)) continue;
            if (m.named == most_names) {
                m.left_out += 1;
                continue;
            }
            if (m.named == 0) m.out.add(ask);
            if (first) {
                m.out.add("\n- ");
                for (path) |c| m.out.byte(if (c < ' ') ' ' else c);
                m.out.add(": ");
            } else m.out.add(", ");
            m.out.add(n.name);
            first = false;
            m.named += 1;
        }
    }

    pub fn end(m: *Message) void {
        if (m.left_out > 0) m.out.print("\n(the list is cut here: {d} more names in the test files you added need the same)", .{m.left_out});
        if (m.named > 0) m.out.add(answer_again);
    }
};

fn stemOf(path: []const u8) []const u8 {
    const name = std.fs.path.basename(path);
    const whole = if (std.mem.endsWith(u8, name, suffix)) name[0 .. name.len - suffix.len] else name;
    return withoutLast(withoutLast(whole, processors), systems);
}

fn withoutLast(stem: []const u8, any_of: []const u8) []const u8 {
    const at = std.mem.lastIndexOfScalar(u8, stem, '_') orelse return stem;
    var it = std.mem.splitScalar(u8, any_of, ' ');
    while (it.next()) |w| if (at > 0 and std.mem.eql(u8, stem[at + 1 ..], w)) return stem[0..at];
    return stem;
}

fn usual(n: Name, stem: []const u8) bool {
    for ([_][]const u8{ "_", "TestMain", "init", "main" }) |keeps| if (std.mem.eql(u8, n.name, keeps)) return true;
    if (n.func and isTest(n.name)) return std.mem.startsWith(u8, n.name, "Example") or std.mem.indexOfScalar(u8, n.name, '_') != null;
    return startsWithSubject(n.name, stem);
}

fn isTest(name: []const u8) bool {
    return for ([_][]const u8{ "Test", "Benchmark", "Fuzz", "Example" }) |p| {
        if (std.mem.startsWith(u8, name, p) and (name.len == p.len or !std.ascii.isLower(name[p.len]))) break true;
    } else false;
}

fn startsWithSubject(name: []const u8, stem: []const u8) bool {
    var at: usize = 0;
    for (stem) |c| {
        if (c < 0x80 and !std.ascii.isAlphanumeric(c)) continue;
        if (at == 0 and std.ascii.isDigit(c)) return true;
        if (at == name.len or std.ascii.toLower(name[at]) != std.ascii.toLower(c)) return false;
        at += 1;
    }
    return at == 0 or !std.ascii.isUpper(name[0]);
}

const Name = struct { name: []const u8, func: bool };

const Names = struct {
    text: []const u8,
    at: usize = 0,
    depth: usize = 0,
    group: bool = false,
    line_start: bool = true,
    line_can_end: bool = false,
    want: enum { nothing, func, name, comma } = .nothing,

    fn next(s: *Names) ?Name {
        while (s.token()) |t| {
            if (t.kind == .newline) {
                if (s.line_can_end) s.lineEnds();
                continue;
            }
            const starts = s.line_start;
            s.line_start = false;
            s.line_can_end = t.kind != .sign or std.mem.indexOfScalar(u8, ")]}", t.text[0]) != null;
            const want = s.want;
            s.want = .nothing;
            switch (t.kind) {
                .word => {
                    if (want == .func) return .{ .name = t.text, .func = true };
                    if (want == .name or (starts and s.group and s.depth == 1)) {
                        s.want = .comma;
                        return .{ .name = t.text, .func = false };
                    }
                    if (starts and s.depth == 0) s.want = if (std.mem.eql(u8, t.text, "func")) .func else for ([_][]const u8{ "type", "var", "const" }) |k| {
                        if (std.mem.eql(u8, t.text, k)) break .name;
                    } else .nothing;
                },
                .sign => switch (t.text[0]) {
                    '(', '[', '{' => {
                        if (want == .name and s.depth == 0) {
                            s.group = true;
                            s.line_start = true;
                        }
                        s.depth += 1;
                    },
                    ')', ']', '}' => {
                        s.depth -|= 1;
                        if (s.depth == 0) s.group = false;
                    },
                    ',' => if (want == .comma) {
                        s.want = .name;
                    },
                    ';' => s.lineEnds(),
                    else => {},
                },
                .literal, .newline => {},
            }
        }
        return null;
    }

    fn lineEnds(s: *Names) void {
        s.line_start = true;
        s.line_can_end = false;
        s.want = .nothing;
    }

    const Token = struct { kind: enum { word, literal, sign, newline }, text: []const u8 };

    fn token(s: *Names) ?Token {
        while (s.at < s.text.len) {
            const from = s.at;
            const c = s.text[from];
            s.at += 1;
            switch (c) {
                ' ', '\t', '\r' => continue,
                '\n' => return .{ .kind = .newline, .text = "\n" },
                '/' => if (s.at < s.text.len and s.text[s.at] == '/') {
                    s.at = std.mem.indexOfScalarPos(u8, s.text, s.at, '\n') orelse s.text.len;
                    continue;
                } else if (s.at < s.text.len and s.text[s.at] == '*') {
                    const end = std.mem.indexOfPos(u8, s.text, s.at + 1, "*/") orelse s.text.len;
                    s.at = @min(end + 2, s.text.len);
                    if (std.mem.indexOfScalar(u8, s.text[from..s.at], '\n') != null) return .{ .kind = .newline, .text = "\n" };
                    continue;
                },
                '`' => {
                    s.at = if (std.mem.indexOfScalarPos(u8, s.text, s.at, '`')) |end| end + 1 else s.text.len;
                    return .{ .kind = .literal, .text = s.text[from..s.at] };
                },
                '"', '\'' => {
                    while (s.at < s.text.len and s.text[s.at] != c and s.text[s.at] != '\n') s.at += if (s.text[s.at] == '\\') 2 else 1;
                    s.at = @min(s.at, s.text.len);
                    if (s.at < s.text.len and s.text[s.at] == c) s.at += 1;
                    return .{ .kind = .literal, .text = s.text[from..s.at] };
                },
                else => {},
            }
            if (!inWord(c)) return .{ .kind = .sign, .text = s.text[from..s.at] };
            while (s.at < s.text.len and inWord(s.text[s.at])) s.at += 1;
            return .{ .kind = if (std.ascii.isDigit(c)) .literal else .word, .text = s.text[from..s.at] };
        }
        return null;
    }

    fn inWord(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
    }
};

const first_look_ms = 500;
const next_look_ms = 100;
const git_ms = 1000;
const deepest = 64;
const most_text = 1 << 20;

pub const Project = struct {
    there: std.AutoHashMapUnmanaged(u64, void) = .empty,
    counted: std.AutoHashMapUnmanaged(u64, void) = .empty,
    since_ms: i64 = 0,
    looked: bool = false,
    known: bool = false,

    pub fn free(p: *Project) void {
        p.there.deinit(std.heap.page_allocator);
        p.counted.deinit(std.heap.page_allocator);
        p.* = .{};
    }

    pub fn remember(p: *Project) void {
        p.free();
        p.looked = true;
        p.since_ms = sys.wallMs() - 12;
        var found = Buf.init(16 << 20);
        defer found.free();
        if (!list(&found, sys.nowNs() + first_look_ms * std.time.ns_per_ms)) return;
        var it = std.mem.tokenizeScalar(u8, found.items(), 0);
        while (it.next()) |path| p.there.put(std.heap.page_allocator, keyOf(path), {}) catch return;
        p.known = true;
    }

    pub fn askAbout(p: *Project, out: *Buf) void {
        out.reset();
        if (!p.known) return;
        p.known = p.look(out) catch false;
        if (!p.known) out.reset();
    }

    fn look(p: *Project, out: *Buf) !bool {
        var found = Buf.init(16 << 20);
        defer found.free();
        if (!list(&found, sys.nowNs() + next_look_ms * std.time.ns_per_ms)) return false;
        var added: std.ArrayListUnmanaged([]const u8) = .empty;
        defer added.deinit(std.heap.page_allocator);
        var it = std.mem.tokenizeScalar(u8, found.items(), 0);
        while (it.next()) |path| if (!p.there.contains(keyOf(path)) and !olderThan(path, p.since_ms)) try added.append(std.heap.page_allocator, path);
        try p.leaveOutIgnored(&added);
        if (added.items.len == 0) return true;
        std.mem.sort([]const u8, added.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.less);
        var text = Buf.init(most_text);
        defer text.free();
        var m = Message{ .out = out };
        const until = sys.nowNs() + next_look_ms * std.time.ns_per_ms;
        for (added.items) |path| {
            if (sys.nowNs() > until) return false;
            const fd = sys.open(path, .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0) catch continue;
            defer sys.close(fd);
            text.reset();
            const n = sys.fill(fd, text.extend(most_text)) catch continue;
            m.file(path, text.items()[0..n]);
        }
        m.end();
        return true;
    }

    fn leaveOutIgnored(p: *Project, added: *std.ArrayListUnmanaged([]const u8)) !void {
        const a = std.heap.page_allocator;
        const all_known = for (added.items) |path| {
            if (!p.counted.contains(keyOf(path))) break false;
        } else true;
        if (all_known) return;
        var shown = Buf.init(16 << 20);
        defer shown.free();
        if (notIgnored(&shown)) {
            var it = std.mem.tokenizeScalar(u8, shown.items(), 0);
            while (it.next()) |path| try p.counted.put(a, keyOf(path), {});
        } else for (added.items) |path| try p.counted.put(a, keyOf(path), {});
        var kept: usize = 0;
        for (added.items) |path| {
            if (p.counted.contains(keyOf(path))) {
                added.items[kept] = path;
                kept += 1;
            } else try p.there.put(a, keyOf(path), {});
        }
        added.shrinkRetainingCapacity(kept);
    }
};

fn notIgnored(out: *Buf) bool {
    var gb: [64]u8 = undefined;
    var zb: [4097]u8 = undefined;
    const git = sys.systemTool("git", &gb) orelse return false;
    if (sandbox.on and sandbox.ready() != null) return false;
    const argv = [_:null]?[*:0]const u8{ git, "-c", "core.fsmonitor=false", "-C", sys.z(&zb, tools.workdir()), "ls-files", "-z", "-c", "-o", "--exclude-standard", "--", "*" ++ suffix };
    return image.capture(&argv, -1, sandbox.on, false, out, out.cap, git_ms) catch false;
}

fn keyOf(path: []const u8) u64 {
    return std.hash.Wyhash.hash(0, path);
}

fn olderThan(path: []const u8, ms: i64) bool {
    var zb: [4096]u8 = undefined;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, path), linux.AT.SYMLINK_NOFOLLOW, .{ .BTIME = true }, &st)) != .SUCCESS) return true;
    return st.mask.BTIME and st.btime.sec * std.time.ms_per_s + st.btime.nsec / std.time.ns_per_ms < ms;
}

fn list(found: *Buf, until: u64) bool {
    const fd = sys.open(".", .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return false;
    var path = Buf.init(4096);
    defer path.free();
    return listIn(fd, &path, found, 0, until) and !found.full();
}

fn listIn(fd: i32, path: *Buf, found: *Buf, depth: usize, until: u64) bool {
    defer sys.close(fd);
    if (depth == deepest or sys.nowNs() > until) return false;
    if (depth > 0 and linux.errno(linux.faccessat(fd, ".git", linux.F_OK, 0)) == .SUCCESS) return true;
    const base = path.len;
    defer path.truncate(base);
    var b: [4096]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(fd, &b, b.len)) catch return false;
        if (got == 0) return true;
        var o: usize = 0;
        while (o < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[o]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[o + @offsetOf(linux.dirent64, "name")])), 0);
            o += e.reclen;
            if (name[0] == '.' or name[0] == '_') continue;
            const named = std.mem.endsWith(u8, name, suffix);
            const kind = if (e.type == linux.DT.UNKNOWN) kindOf(fd, name) else e.type;
            if (kind != linux.DT.DIR and !(kind == linux.DT.REG and named)) continue;
            path.truncate(base);
            if (base > 0) path.byte('/');
            path.add(name);
            if (path.len >= 4096 - 1) return false;
            if (kind == linux.DT.REG) {
                found.add(path.items());
                found.byte(0);
                continue;
            }
            const skipped = for ([_][]const u8{ "testdata", "vendor", "node_modules" }) |s| {
                if (std.mem.eql(u8, name, s)) break true;
            } else false;
            if (skipped) continue;
            const sub = sys.check(linux.openat(fd, name, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0)) catch continue;
            if (!listIn(@intCast(sub), path, found, depth + 1, until)) return false;
        }
    }
}

fn kindOf(fd: i32, name: [:0]const u8) u8 {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) != .SUCCESS) return linux.DT.UNKNOWN;
    return switch (st.mode & linux.S.IFMT) {
        linux.S.IFDIR => linux.DT.DIR,
        linux.S.IFREG => linux.DT.REG,
        else => linux.DT.UNKNOWN,
    };
}
