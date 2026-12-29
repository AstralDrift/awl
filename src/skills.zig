//! Agent Skills: list each SKILL.md's name and description in the system prompt.
//! The model reads the full file with the read tool only when a task matches,
//! so a skill costs ~40 tokens until it is used. Same folders as pi:
//! ~/.agents/skills/<name>/SKILL.md and <project>/.agents/skills/<name>/SKILL.md.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const sandbox = @import("sandbox.zig");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;

const max_skills = 32;
pub const max_desc = 160;

pub const Meta = struct { name: []const u8, desc: []const u8, model: bool };

/// Every skill found at startup, the project's first: a name the project has hides the home one.
/// `/skill:NAME` (prompts.zig) and the command picker read this, not the disk.
/// `id`: the SKILL.md's (device, inode), so one file reached by two links is one skill.
pub const Skill = struct { name: []const u8, desc: []const u8, path: []const u8, id: [2]u64 };
pub const capacity = 512;
var table: [capacity]Skill = undefined; // 32 KB of .bss: untouched pages cost no memory
var in_prompt: [capacity]bool = undefined;
var known: usize = 0;
var store: [1 << 20]u8 = undefined; // the table's strings
var stored: usize = 0;

pub fn all() []const Skill {
    return table[0..known];
}

pub fn inPrompt(i: usize) bool {
    return in_prompt[i];
}

pub fn find(name: []const u8) ?Skill {
    for (table[0..known]) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

fn keep(s: []const u8) ?[]const u8 {
    if (stored + s.len > store.len) return null;
    @memcpy(store[stored .. stored + s.len], s);
    stored += s.len;
    return store[stored - s.len .. stored];
}

/// Parse `name` ("" when absent) and `description` from YAML frontmatter. `model` is false for a skill marked
/// `disable-model-invocation: true`: only the user invokes it (/skill:NAME, prompts.zig). Handles inline values (quoted or
/// not) and folded/literal blocks (`>`, `>-`, `|`) whose lines are indented. The folded
/// description is joined into `out` with single spaces.
pub fn parse(text: []const u8, out: []u8) ?Meta {
    if (!std.mem.startsWith(u8, text, "---")) return null;
    var it = std.mem.splitScalar(u8, text[3..], '\n');
    _ = it.next(); // rest of the opening --- line
    var name: []const u8 = "";
    var n: usize = 0;
    var in_block = false;
    var model = true;
    while (it.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \t\r");
        if (std.mem.eql(u8, line, "---")) break;
        if (in_block) {
            if (line.len > 0 and (line[0] == ' ' or line[0] == '\t')) {
                n = join(out, n, std.mem.trim(u8, line, " \t"));
                continue;
            }
            in_block = false;
        }
        if (std.mem.startsWith(u8, line, "disable-model-invocation:")) {
            if (std.mem.eql(u8, std.mem.trim(u8, line[25..], " \t\"'"), "true")) model = false;
        } else if (std.mem.startsWith(u8, line, "name:")) {
            name = unquote(std.mem.trim(u8, line[5..], " \t"));
        } else if (std.mem.startsWith(u8, line, "description:")) {
            const v = std.mem.trim(u8, line[12..], " \t");
            if (v.len == 0 or v[0] == '>' or v[0] == '|') {
                in_block = true;
            } else n = join(out, n, unquote(v));
        }
    }
    if (n == 0) return null; // no name: the caller takes the folder's
    return .{ .name = name, .desc = out[0..n], .model = model };
}

fn unquote(v: []const u8) []const u8 {
    if (v.len >= 2 and (v[0] == '"' or v[0] == '\'') and v[v.len - 1] == v[0]) return v[1 .. v.len - 1];
    return v;
}

fn join(out: []u8, n0: usize, s: []const u8) usize {
    var n = n0;
    if (n > 0 and n < out.len) {
        out[n] = ' ';
        n += 1;
    }
    const k = @min(s.len, out.len - n);
    @memcpy(out[n .. n + k], s[0..k]);
    return n + k;
}

/// Whether `name` is an Agent Skills name: 1-64 of a-z 0-9 and inner single hyphens.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or name[0] == '-' or name[name.len - 1] == '-') return false;
    for (name, 0..) |c, i| switch (c) {
        'a'...'z', '0'...'9' => {},
        '-' => if (name[i - 1] == '-') return false,
        else => return false,
    };
    return true;
}

/// `s` in `dst` (at least as long) with every control byte as `?`: C0 (tab too), DEL and the
/// UTF-8 C1 controls U+0080..U+009F. What a repository wrote reaches the terminal only so.
pub fn clean(dst: []u8, s: []const u8) []u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch s.len + 1;
        const cp: ?u21 = if (i + len > s.len) null else std.unicode.utf8Decode(s[i .. i + len]) catch null;
        const k = if (cp == null) 1 else len;
        if (cp == null or cp.? < 0x20 or (cp.? >= 0x7f and cp.? < 0xA0)) {
            dst[n] = '?';
            n += 1;
        } else {
            std.mem.copyForwards(u8, dst[n .. n + k], s[i .. i + k]);
            n += k;
        }
        i += k;
    }
    return dst[0..n];
}

/// Problems found while loading (an invalid name, a hidden duplicate), one line each, control
/// bytes made visible. The TUI notes them at start; -p writes them to stderr.
var note_b: [4096]u8 = undefined;
var note_n: usize = 0;
var note_lost: usize = 0; // notes past the buffer: counted, and the count is the last line
const note_room = note_b.len - 64;
pub fn notes() []const u8 {
    if (note_lost == 0) return note_b[0..note_n];
    const tail = std.fmt.bufPrint(note_b[note_n..], "skills: {d} more note{s} not shown\n", .{ note_lost, if (note_lost == 1) "" else "s" }) catch "";
    return note_b[0 .. note_n + tail.len];
}

fn note(comptime f: []const u8, a: anytype) void {
    var lb: [1200]u8 = undefined;
    const l = std.fmt.bufPrint(&lb, f ++ "\n", a) catch return;
    if (note_n + l.len > note_room) {
        note_lost += 1;
        return;
    }
    note_n += clean(note_b[note_n..], l).len;
    note_b[note_n - 1] = '\n';
}

/// Project skills, prompt files and AGENTS.md come from whoever wrote the repository: they load
/// only when the folder is trusted (--trust, a line in ~/.config/awl/trusted, or a yes to the
/// TUI's question).
pub var project_trusted = false;
/// Project skills, project prompt files (prompts.zig) and the project's AGENTS.md (or GEMINI.md)
/// files (agent.zig), found but not loaded because the folder is not trusted.
pub var untrusted: usize = 0;
pub var untrusted_prompts: usize = 0;
pub var untrusted_agents: usize = 0;

/// "2 skills, 1 prompt file and 1 AGENTS.md file": what an untrusted folder holds, for the
/// question and the notices. Only the kinds it has are named.
pub fn offText(buf: []u8, n: usize, np: usize, na: usize) []const u8 {
    const counts = [3]usize{ n, np, na };
    const names = [3][]const u8{ "skill", "prompt file", "AGENTS.md file" };
    const kinds = @as(usize, @intFromBool(n > 0)) + @intFromBool(np > 0) + @intFromBool(na > 0);
    var len: usize = 0;
    var seen: usize = 0;
    for (counts, names) |c, name| {
        if (c == 0) continue;
        seen += 1;
        const between: []const u8 = if (seen == 1) "" else if (seen == kinds) " and " else ", ";
        len += (std.fmt.bufPrint(buf[len..], "{s}{d} {s}{s}", .{ between, c, name, if (c == 1) "" else "s" }) catch return buf[0..len]).len;
    }
    return buf[0..len];
}

/// Whether `trust_file` (one project root per line) names `root`.
pub fn trusts(trust_file: []const u8, root: []const u8) bool {
    var it = std.mem.splitScalar(u8, trust_file, '\n');
    while (it.next()) |l| if (std.mem.eql(u8, std.mem.trimEnd(u8, l, "\r"), root)) return true;
    return false;
}

/// Whether the trust file at `path` names `root`. Read whole, so a line is never cut; a file of
/// 64 MiB or more trusts nothing and says so.
pub fn trustedIn(path: []const u8, root: []const u8) bool {
    if (path.len == 0) return false;
    const fd = sys.open(path, .{ .CLOEXEC = true }, 0) catch return false;
    defer sys.close(fd);
    var b = Buf.init(64 << 20);
    defer b.free();
    while (!b.full()) {
        const dst = b.extend(1 << 16);
        const got = sys.read(fd, dst) catch 0;
        b.truncate(b.len - (dst.len - got));
        if (got == 0) return trusts(b.items(), root);
    }
    note("{s}: 64 MiB or more, not read: no folder is trusted", .{path});
    return false;
}

/// The trust file: $XDG_CONFIG_HOME/awl/trusted, else ~/.config/awl/trusted ("" when neither).
pub fn trustPath(buf: []u8) []const u8 {
    return sys.configPath(buf, "awl/trusted");
}

/// How many skills in `dir` would load: those add() keeps (a usable name, the first of each
/// name). Nothing is noted, shown to the sandbox or kept.
pub fn count(dir: []const u8) usize {
    known = 0;
    stored = 0;
    dropped = 0;
    scan(null, dir, null);
    const n = known + dropped;
    known = 0;
    stored = 0;
    dropped = 0;
    return n;
}

/// Skills found past the table's room: each is noted by path, none is runnable.
var dropped: usize = 0;

/// Append a "# Skills" section for every skill found in `dirs` (missing dirs are skipped), and
/// fill the table all() returns. The first name wins; a later skill of that name is noted, unless
/// it is the same file reached by another link. At most max_skills are listed for the model; the
/// list says how many more there are, and so does a note.
pub fn add(head: *Buf, dirs: []const []const u8, each: ?*const fn (dir: []const u8, bytes: usize, found: []const Skill, listed: usize) void) void {
    known = 0;
    stored = 0;
    dropped = 0;
    var listed = [2]usize{ 0, 0 }; // listed, and left out of the list
    for (dirs) |dir| if (dir.len > 0) {
        const at = .{ head.len, known, listed[0] };
        scan(head, dir, &listed);
        if (each) |f| f(dir, head.len - at[0], table[at[1]..known], listed[0] - at[2]);
    };
    if (listed[1] > 0) {
        var lb: [200]u8 = undefined;
        bufm.escape(head, std.fmt.bufPrint(&lb, "\n({d} more skill{s} not listed here.)", .{ listed[1], if (listed[1] == 1) "" else "s" }) catch "");
        note("skills: {d} of {d} listed for the model (awl lists {d}); /skill:NAME runs any of them", .{ listed[0], listed[0] + listed[1], max_skills });
    }
}

/// One folder of add(); with `head` null (count()) nothing is listed, noted or shown.
fn scan(head: ?*Buf, dir: []const u8, listed: ?*[2]usize) void {
    const dfd = sys.open(dir, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return;
    defer sys.close(dfd);
    var names = Buf.init(64 << 20);
    defer names.free();
    folders(dfd, &names);
    var order = Buf.init(8 * names.len);
    defer order.free();
    var listed_dir = false;
    for (byName(names.items(), &order)) |folder| {
        var pb: [1024]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "{s}/{s}/SKILL.md", .{ dir, folder }) catch continue;
        if (sandbox.userHidden(path)) continue; // AWL_SANDBOX_HIDE: not listed, not read
        var fb: [4096]u8 = undefined; // the frontmatter sits at the top
        const fd = sandbox.openInstructions(path, sandbox.whoseSkill(path)) catch |e| {
            if (head != null and e == error.Hidden) note("skill {s}: not loaded, it leads to a file that is hidden from the model", .{path});
            continue;
        };
        var st: linux.Statx = undefined;
        const id: [2]u64 = if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st)) == .SUCCESS) .{ @as(u64, st.dev_major) << 32 | st.dev_minor, st.ino } else .{ 0, 0 };
        const text = fb[0 .. sys.read(fd, &fb) catch 0];
        sys.close(fd);
        if (head != null) sandbox.showSkill(path[0 .. path.len - "/SKILL.md".len]);
        var db: [1024]u8 = undefined;
        var m = parse(text, &db) orelse continue;
        if (m.name.len == 0) m.name = folder; // the Agent Skills layout: the folder names it
        if (!validName(m.name)) {
            // Still usable when it can be typed after /skill: (pi loads such names too).
            const typable = m.name.len <= 64 and for (m.name) |c| (if (c <= ' ' or c >= 0x7f) break false) else true;
            if (head != null) note("skill {s}: {s} is not a valid name (1-64 of a-z, 0-9, single inner hyphens){s}", .{ path, m.name[0..@min(m.name.len, 80)], if (typable) "" else "; not loaded" });
            if (!typable) continue;
        }
        m.desc = clean(&db, m.desc); // in place: never longer
        const won = for (table[0..known], 0..) |sk, i| (if (std.mem.eql(u8, sk.name, m.name)) break i) else null;
        if (won) |i| { // the same file by another link is no clash
            if (head != null and (id[1] == 0 or !std.mem.eql(u64, &table[i].id, &id))) note("skill {s}: {s} is used, {s} is hidden", .{ m.name, table[i].path, path });
            continue;
        }
        const room = known < table.len and stored + m.name.len + m.desc.len + path.len <= store.len;
        if (!room) {
            dropped += 1;
            if (head != null) note("skill {s}: not loaded, awl keeps {d} skills", .{ path, table.len });
            continue;
        }
        table[known] = .{ .name = keep(m.name).?, .desc = keep(m.desc).?, .path = keep(path).?, .id = id };
        in_prompt[known] = false;
        known += 1;
        const h = head orelse continue;
        const l = listed.?;
        if (!m.model) continue;
        if (l[0] == max_skills) {
            l[1] += 1;
            continue;
        }
        if (l[0] == 0) bufm.escape(h, "\n\n# Skills\nWhen a task matches a skill below, read its SKILL.md with the read tool (limit 2000) before you start, then follow it.");
        var lb: [1600]u8 = undefined;
        if (!listed_dir) {
            bufm.escape(h, std.fmt.bufPrint(&lb, "\nIn {s}/<name>/SKILL.md:", .{dir}) catch continue);
            listed_dir = true;
        }
        const desc = cut(m.desc, max_desc);
        // The model reads <dir>/<name>/SKILL.md: a folder named otherwise is given.
        var fb2: [300]u8 = undefined;
        const named = if (std.mem.eql(u8, folder, m.name)) "" else std.fmt.bufPrint(&fb2, " (folder {s})", .{folder}) catch "";
        bufm.escape(h, std.fmt.bufPrint(&lb, "\n- {s}{s}: {s}{s}", .{ m.name, named, desc, if (desc.len < m.desc.len) "…" else "" }) catch continue);
        in_prompt[known - 1] = true;
        l[0] += 1;
    }
}

fn folders(dfd: sys.fd_t, names: *Buf) void {
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch break;
        if (got == 0) break;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            off += e.reclen;
            const folder = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off - e.reclen + @offsetOf(linux.dirent64, "name")])), 0);
            if (folder.len == 0 or folder[0] == '.') continue;
            names.add(folder);
            names.byte(0);
        }
    }
}

fn byName(names: []const u8, order: *Buf) []const []const u8 {
    const n = std.mem.count(u8, names, &.{0});
    const sorted = @as([*][]const u8, @ptrCast(@alignCast(order.extend(n * @sizeOf([]const u8)).ptr)))[0..n];
    var it = std.mem.splitScalar(u8, names, 0);
    for (sorted) |*name| name.* = it.next().?;
    std.sort.pdq([]const u8, sorted, {}, struct {
        fn before(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.before);
    return sorted;
}

pub fn cut(s: []const u8, w: usize) []const u8 {
    if (s.len <= w) return s;
    var n = w;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

const t = std.testing;

test "skill frontmatter: inline, quoted and folded descriptions" {
    var b: [256]u8 = undefined;
    const a = parse("---\nname: tdd\ndescription: \"Write the failing test first.\"\n---\n# body\n", &b).?;
    try t.expectEqualStrings("tdd", a.name);
    try t.expectEqualStrings("Write the failing test first.", a.desc);
    var b2: [256]u8 = undefined;
    const f = parse("---\nname: omarchy\ndescription: >\n  REQUIRED for desktop config.\n  Use when editing ~/.config/hypr/.\nicon: x\n---\nbody", &b2).?;
    try t.expectEqualStrings("omarchy", f.name);
    try t.expectEqualStrings("REQUIRED for desktop config. Use when editing ~/.config/hypr/.", f.desc);
    var b3: [256]u8 = undefined;
    try t.expect(parse("no frontmatter here", &b3) == null);
    try t.expect(parse("---\nname: x\n---\n", &b3) == null); // no description
    try t.expectEqualStrings("", parse("---\ndescription: d\n---\n", &b3).?.name); // add() takes the folder's
    // user-invoked only (Agent Skills spec): never listed for the model
    try t.expect(!parse("---\nname: tdd\ndescription: x\ndisable-model-invocation: true\n---\n", &b3).?.model);
    try t.expect(parse("---\nname: tdd\ndescription: x\ndisable-model-invocation: false\n---\n", &b3).?.model);
}

test "skill names: the Agent Skills rule" {
    for ([_][]const u8{ "tdd", "a", "pdf-2-text", "x" ** 64 }) |n| try t.expect(validName(n));
    for ([_][]const u8{ "", "-a", "a-", "a--b", "Tdd", "a_b", "a b", "x" ** 65, "a\x1b" }) |n| try t.expect(!validName(n));
}

test "skills are read in the byte order of their folder names" {
    var order = Buf.init(4096);
    defer order.free();
    const sorted = byName("tidy\x00Zed\x00a-b\x00tdd\x00a\x00\xc3\xa9t\x00tdd-2\x00", &order);
    for ([_][]const u8{ "Zed", "a", "a-b", "tdd", "tdd-2", "tidy", "\xc3\xa9t" }, sorted) |want, got| try t.expectEqualStrings(want, got);
    var none = Buf.init(4096);
    defer none.free();
    try t.expectEqual(0, byName("", &none).len);
}

test "clean: control bytes and C1 become ?, text stays" {
    var b: [64]u8 = undefined;
    try t.expectEqualStrings("hi ?]0;T? ?[2J \xc3\xa9 ?2J x?y", clean(&b, "hi \x1b]0;T\x07 \x1b[2J \xc3\xa9 \xc2\x9b2J x\ty"));
    try t.expectEqualStrings("a?b?1m?|\u{1f600}??", clean(&b, "a\xffb\x9b1m\xc3|\u{1f600}\xe6\xbc"));
}

test "offText: what an untrusted folder holds" {
    var b: [80]u8 = undefined;
    try t.expectEqualStrings("1 skill", offText(&b, 1, 0, 0));
    try t.expectEqualStrings("2 prompt files", offText(&b, 0, 2, 0));
    try t.expectEqualStrings("1 AGENTS.md file", offText(&b, 0, 0, 1));
    try t.expectEqualStrings("1 skill and 2 AGENTS.md files", offText(&b, 1, 0, 2));
    try t.expectEqualStrings("2 skills, 1 prompt file and 3 AGENTS.md files", offText(&b, 2, 1, 3));
}

test "trust file: whole lines only" {
    try t.expect(trusts("/a/b\n/c\n", "/c"));
    try t.expect(trusts("/a/b\r\n", "/a/b"));
    try t.expect(!trusts("/a/b\n", "/a"));
    try t.expect(!trusts("/a/bc\n", "/a/b"));
}
