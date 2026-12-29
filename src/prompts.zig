//! Prompt commands: `/NAME args` sends a saved prompt. Files `NAME.md` in
//! `<project>/.agents/prompts/` (a trusted folder only) and `~/.config/awl/prompts/` (the project's win); `$ARGUMENTS`
//! takes everything after the name, `$1`..`$9` its words; with no placeholder the arguments
//! are added at the end. An optional front matter (`---` … `description: …` … `---`) is not
//! sent; its description shows in /help and the command picker. /review and /init are built in
//! (a file with the same name replaces one). `/skill:NAME args` sends a skill (skills.zig) byte for
//! byte without its front matter, in a `<skill>` block, the arguments after it; so a skill marked
//! disable-model-invocation is reachable, and no skill name can clash with a TUI command.
const std = @import("std");
const sys = @import("sys.zig");
const Buf = @import("buf.zig").Buf;
const skills = @import("skills.zig");
const sandbox = @import("sandbox.zig");
const marked = @import("marked.zig");
const fit = @import("fit.zig");

const builtin = [_]struct { name: []const u8, body: []const u8 }{
    .{ .name = "review", .body =
    \\---
    \\description: review the uncommitted changes (reads only)
    \\---
    \\Review the changes in this repository that are not committed yet: run git status and git diff (and git diff --cached), and read new files whole (read with limit 2000). Look for bugs, security problems, broken behavior for existing callers and missing tests. Report what you find ordered by severity, each with file:line and a one-line fix; say plainly if you find nothing. Do not change any files.
    \\$ARGUMENTS
    },
    .{ .name = "init", .body =
    \\---
    \\description: write AGENTS.md, the project notes agents read at the start of every session
    \\---
    \\Write AGENTS.md at the project root for coding agents: how to build, test and run the project, the source layout, conventions you can see in the code, and anything surprising. Facts only, each checked against the files; a new file stays under 60 lines. If AGENTS.md exists, edit it, don't rewrite it: keep its rules and wording, add what is missing, fix only what the files contradict. End with a few lines on what you wrote or changed.
    \\$ARGUMENTS
    },
};

/// The folders searched, project first. `root`: the project root.
fn dirs(root: []const u8, b1: []u8, b2: []u8) [2][]const u8 {
    // A repository's prompt files are text a stranger wrote, and one can replace /review: they
    // load only in a trusted folder, as its skills do (main.zig decides).
    const p = if (skills.project_trusted) (std.fmt.bufPrint(b1, "{s}/.agents/prompts", .{root}) catch "") else "";
    const u = sys.configPath(b2, "awl/prompts");
    return .{ p, u };
}

/// How many prompt commands the files in `dir` give (count() of an untrusted folder's prompts).
pub fn count(dir: []const u8) usize {
    var n: usize = 0;
    const dfd = sys.open(dir, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return 0;
    defer sys.close(dfd);
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const linux = std.os.linux;
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch break;
        if (got == 0) break;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            off += e.reclen;
            const nm = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off - e.reclen + @offsetOf(linux.dirent64, "name")])), 0);
            if (std.mem.endsWith(u8, nm, ".md") and usable(nm[0 .. nm.len - 3])) n += 1;
        }
    }
    return n;
}

/// Whether `name` can be a prompt command (load() takes it).
fn usable(name: []const u8) bool {
    return name.len > 0 and name.len <= 64 and std.mem.indexOfAny(u8, name, "/.") == null;
}

/// Append file `p` whole to `out`; false when it cannot be opened.
fn readAll(p: []const u8, whose: sandbox.Whose, out: *Buf) bool {
    if (sandbox.userHidden(p)) return false; // AWL_SANDBOX_HIDE: never into a message
    const f = sandbox.openInstructions(p, whose) catch return false;
    defer sys.close(f);
    while (true) {
        const dst = out.extend(1 << 16);
        const got = sys.read(f, dst) catch 0;
        out.truncate(out.len - (dst.len - got));
        if (got == 0) return true;
    }
}

/// The text of prompt `name` (file or built in) in `out`; false when there is none.
pub fn load(root: []const u8, name: []const u8, out: *Buf) bool {
    if (!usable(name)) return false;
    var b1: [4200]u8 = undefined;
    var b2: [4200]u8 = undefined;
    for (dirs(root, &b1, &b2), [_]sandbox.Whose{ .projects, .users }) |d, whose| {
        if (d.len == 0) continue;
        var pb: [4400]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}.md", .{ d, name }) catch continue;
        if (readAll(p, whose, out)) return true;
    }
    for (builtin) |bi| if (std.mem.eql(u8, bi.name, name)) {
        out.add(bi.body);
        return true;
    };
    return false;
}

pub const Kind = enum { prompt, builtin, skill };

pub var skill_refusal = Buf.init(4096);
pub var skills_used = Buf.init(1 << 16);

pub var writer: enum { person, argument, model, sent } = .person;

const blank = " \t\r\n";
const closing = ".,;:!?)";

pub const Mention = struct { start: usize, end: usize, skill: ?usize };

pub fn isBlank(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\r', '\n' => true,
        else => false,
    };
}

fn hasSlash(name: []const u8) bool {
    for (name) |c| if (marked.isSlash(c)) return true;
    return false;
}

pub fn mentionAt(text: []const u8, slash: usize) ?Mention {
    var word_end = slash + 1;
    while (word_end < text.len and !isBlank(text[word_end])) word_end += 1;
    const prefixed = std.mem.startsWith(u8, text[slash + 1 .. word_end], "skill:");
    const name = slash + 1 + if (prefixed) "skill:".len else 0;
    var end = word_end;
    while (end > name) : (end -= 1) {
        for (skills.all(), 0..) |sk, k| if (std.mem.eql(u8, sk.name, text[name..end])) return .{ .start = slash, .end = end, .skill = k };
        if (std.mem.indexOfScalar(u8, closing, text[end - 1]) == null) break;
    }
    if (!prefixed or end == name or hasSlash(text[name..end])) return null;
    return .{ .start = slash, .end = end, .skill = null };
}

fn ticksEnd(text: []const u8, from: usize) usize {
    var i = from;
    while (i < text.len and text[i] == '`') i += 1;
    return i;
}

fn codeEnd(text: []const u8, tick: usize) usize {
    const open = ticksEnd(text, tick);
    const run = open - tick;
    const fenced = run >= 3;
    var at = open;
    while (at < text.len) : (at += 1) {
        if (text[at] == '`') {
            const end = ticksEnd(text, at);
            if (end - at == run or (fenced and end - at > run)) return end;
            at = end - 1;
        } else if (!fenced and std.mem.startsWith(u8, text[at..], "\n\n")) break;
    }
    return if (fenced) text.len else open;
}

pub const Mentions = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *Mentions) ?Mention {
        while (self.at < self.text.len) {
            const i = self.at;
            if (self.text[i] == '`') {
                self.at = codeEnd(self.text, i);
                continue;
            }
            self.at += 1;
            if (self.text[i] != '/' or (i > 0 and !isBlank(self.text[i - 1]))) continue;
            if (writer == .model and !(i == 0 and std.mem.startsWith(u8, self.text, "/skill:"))) continue;
            const m = mentionAt(self.text, i) orelse continue;
            if (writer == .argument and i > 0 and m.skill == null) continue;
            self.at = m.end;
            return m;
        }
        return null;
    }
};

pub const Painter = struct {
    names: Mentions,
    now: ?Mention = null,
    accent: []const u8,
    after: []const u8,
    on: bool = false,

    pub fn at(self: *Painter, i: usize, out: *Buf) void {
        if (self.now == null) self.now = self.names.next();
        const m = self.now orelse return;
        if (i == m.start and m.skill != null) {
            out.add("\x1b[1m");
            out.add(self.accent);
            self.on = true;
        }
        if (i < m.end) return;
        if (self.on) {
            out.add("\x1b[0m");
            out.add(self.after);
        }
        self.on = false;
        self.now = null;
        self.at(i, out);
    }
};

pub fn paint(out: *Buf, text: marked.Text, from: usize, accent: []const u8, after: []const u8) void {
    var painter = Painter{ .names = .{ .text = text.bytes }, .accent = accent, .after = after };
    var i = from;
    while (i < text.bytes.len) {
        painter.at(i, out);
        const p = fit.typed(text.bytes, i);
        out.add(if (text.bytes[i] == '\n') "\n" else p.show orelse text.bytes[i .. i + p.len]);
        i += p.len;
    }
    painter.at(text.bytes.len, out);
}

pub fn wordStart(text: []const u8) usize {
    var start = text.len;
    while (start > 0 and !isBlank(text[start - 1])) start -= 1;
    return start;
}

pub fn inCode(text: []const u8, at: usize) bool {
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text[0..at], i, '`')) |tick| {
        i = codeEnd(text, tick);
        if (i > at) return true;
        if (i == ticksEnd(text, tick) and std.mem.indexOfScalar(u8, text[i..at], '\n') == null) return true;
    }
    return false;
}

pub fn skillsStarting(prompt: marked.Text, cursor: usize, only_typed: bool, found: *[skills.capacity]u16) []const u16 {
    const text = prompt.bytes;
    const start = wordStart(text[0..cursor]);
    if (start == 0 or start == cursor or !marked.isSlash(text[start]) or text[0] == '!') return found[0..0];
    if (only_typed and marked.isPastedSlash(text[start])) return found[0..0];
    if (cursor < text.len and !isBlank(text[cursor])) return found[0..0];
    if (inCode(text, start)) return found[0..0];
    const name = text[start + 1 .. cursor];
    var n: usize = 0;
    for (skills.all(), 0..) |sk, k| {
        if (std.mem.eql(u8, sk.name, name)) return found[0..0];
        if (!std.mem.startsWith(u8, sk.name, name)) continue;
        found[n] = @intCast(k);
        n += 1;
    }
    return found[0..n];
}

fn addBlock(sk: skills.Skill, out: *Buf) ?[]const u8 {
    var t = Buf.init(1 << 20);
    defer t.free();
    if (!readAll(sk.path, sandbox.whoseSkill(sk.path), &t)) return ": cannot read its SKILL.md";
    if (t.full()) return ": SKILL.md is 1 MiB or more";
    out.add(block_open);
    xml(out, sk.name);
    out.add("\" location=\"");
    xml(out, sk.path);
    out.add("\">\nReferences are relative to ");
    xml(out, sk.path[0 .. sk.path.len - "/SKILL.md".len]);
    out.add(".\n\n");
    out.add(std.mem.trim(u8, split(lf(t.items()), &.{}).body, blank));
    out.add("\n</skill>\n\n");
    return if (out.full()) ": too much for one message" else null;
}

fn refuse(name: []const u8, reason: []const u8) error{Refused} {
    skill_refusal.reset();
    (marked.Text{ .bytes = name }).addPlain(&skill_refusal);
    skill_refusal.add(reason);
    return error.Refused;
}

fn firstPasted(text: []const u8) ?Mention {
    for (text, 0..) |c, slash| if (marked.isPastedSlash(c) and (slash == 0 or isBlank(text[slash - 1]))) {
        return mentionAt(text, slash) orelse continue;
    };
    return null;
}

fn addBlocks(whole: marked.Text, from: usize, out: *Buf) error{Refused}!void {
    var folded = Buf.init(8 * whole.bytes.len);
    defer folded.free();
    _ = whole.addFolded(whole.bytes.len, &folded);
    const text = marked.Text{ .bytes = folded.items() };
    var sent = [_]bool{false} ** skills.capacity;
    skills_used.reset();
    var messages = text.messages();
    var at = from;
    while (messages.next()) |message| : (at = 0) {
        var it = Mentions{ .text = message, .at = at };
        while (it.next()) |m| {
            const name = message[m.start..m.end];
            const k = m.skill orelse return refuse(name, ": no such skill");
            if (sent[k]) continue;
            sent[k] = true;
            if (addBlock(skills.all()[k], out)) |reason| return refuse(name, reason);
            skills_used.add(if (skills_used.len == 0) "skills used: /" else ", /");
            skills_used.add(skills.all()[k].name);
        }
    }
    messages = text.messages();
    at = from;
    while (messages.next()) |message| : (at = 0) if (firstPasted(message[at..])) |m| {
        if (skills_used.len > 0) skills_used.add("; ");
        skills_used.add("pasted, so left as text: ");
        (marked.Text{ .bytes = message[at..][m.start..m.end] }).addPlain(&skills_used);
        return;
    };
}

fn withoutLeadingName(message: []const u8) []const u8 {
    var it = Mentions{ .text = message };
    const m = it.next() orelse return message;
    if (m.start > 0 or (m.end < message.len and !isBlank(message[m.end]))) return message;
    return std.mem.trim(u8, message[m.end..], " \t\n");
}

pub fn withSkills(text: marked.Text, out: *Buf) error{Refused}![]const u8 {
    skills_used.reset();
    if (writer != .sent) try addBlocks(text, 0, out);
    if (skills_used.len == 0 and text.isPlain()) return text.bytes;
    var messages = text.messages();
    const first = marked.Text{ .bytes = withoutLeadingName(messages.first()) };
    first.addPlain(out);
    if (first.bytes.len == 0) out.truncate(out.len -| 2);
    while (messages.next()) |message| {
        if (out.len > 0) out.add("\n\n");
        (marked.Text{ .bytes = message }).addPlain(out);
    }
    return if (out.full()) refuse("the message", " is too long") else out.items();
}

pub fn refuses(text: marked.Text) bool {
    var full = Buf.init(16 << 20);
    defer full.free();
    _ = withSkills(text, &full) catch return true;
    return false;
}

const block_open = "<skill name=\"";

fn blockName(text: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, text, block_open)) return null;
    const name = text[block_open.len .. std.mem.indexOfAnyPos(u8, text, block_open.len, "\"\n") orelse return null];
    return if (name.len > 0 and std.mem.startsWith(u8, text[block_open.len + name.len ..], "\" location=\"")) name else null;
}

pub const Blocks = struct {
    rest: []const u8,

    pub fn next(self: *Blocks) ?[]const u8 {
        const close = "\n</skill>";
        const name = blockName(self.rest) orelse return null;
        const end = std.mem.indexOf(u8, self.rest, close) orelse return null;
        self.rest = self.rest[end + close.len ..];
        if (std.mem.startsWith(u8, self.rest, "\n\n")) self.rest = self.rest[2..];
        return name;
    }
};

pub fn withoutBlocks(message: []const u8, name_b: *[80]u8) []const u8 {
    var blocks = Blocks{ .rest = message };
    var last: ?[]const u8 = null;
    while (blocks.next()) |name| last = name;
    const name = blockName(blocks.rest) orelse if (blocks.rest.len == 0) last orelse "" else "";
    if (name.len == 0) return blocks.rest;
    return std.fmt.bufPrint(name_b, "/{s}", .{name}) catch blocks.rest;
}

pub fn asPasted(message: []const u8, out: *Buf) marked.Text {
    var blocks = Blocks{ .rest = message };
    const first = blocks.next();
    while (blocks.next()) |_| {}
    var named = first == null;
    var it = Mentions{ .text = blocks.rest };
    while (it.next()) |m| {
        if (m.skill) |k| named = named or std.mem.eql(u8, skills.all()[k].name, first orelse break);
    }
    if (!named) out.print("/skill:{s} ", .{first.?});
    out.add(blocks.rest);
    return marked.enter(out.items(), .pasted);
}

pub fn expandLine(root: []const u8, marked_text: marked.Text, out: *Buf, desc: *Buf) error{Refused}!?Kind {
    const text = marked_text.bytes;
    const end = std.mem.indexOfAny(u8, text, " \t\n") orelse text.len;
    const name = text[1..end];
    const prefixed = std.mem.startsWith(u8, name, "skill:");
    var raw = Buf.init(1 << 20);
    defer raw.free();
    if (!prefixed and load(root, name, &raw)) {
        const saved = lf(raw.items());
        var fb: [1024]u8 = undefined;
        const s = split(saved, &fb);
        try addBlocks(marked_text, end, out);
        var args = Buf.init(text.len);
        defer args.free();
        (marked.Text{ .bytes = std.mem.trim(u8, text[end..], " \t\n") }).addPlain(&args);
        expand(s.body, args.items(), out);
        desc.add(s.description);
        return if (builtIn(name, saved)) .builtin else .prompt;
    }
    var it = Mentions{ .text = text };
    const m = it.next();
    if (m == null or m.?.start > 0) return if (prefixed) refuse(text[0..end], ": no such skill") else null;
    _ = try withSkills(marked_text, out);
    desc.add(skills.all()[m.?.skill.?].desc);
    if (std.mem.indexOfAny(u8, skills_used.items(), ",;") == null) skills_used.reset();
    return .skill;
}

/// `s` for an XML attribute: & < > " as entities.
fn xml(out: *Buf, s: []const u8) void {
    for (s) |c| switch (c) {
        '&' => out.add("&amp;"),
        '<' => out.add("&lt;"),
        '>' => out.add("&gt;"),
        '"' => out.add("&quot;"),
        else => out.byte(c),
    };
}

/// `text` with each CRLF made LF, in place.
fn lf(text: []u8) []u8 {
    var n: usize = 0;
    for (text, 0..) |c, i| {
        if (c == '\r' and i + 1 < text.len and text[i + 1] == '\n') continue;
        text[n] = c;
        n += 1;
    }
    return text[0..n];
}

/// Whether `text` is the built-in prompt `name` (no file replaced it).
pub fn builtIn(name: []const u8, text: []const u8) bool {
    for (builtin) |bi| if (std.mem.eql(u8, bi.name, name)) return std.mem.eql(u8, bi.body, text);
    return false;
}

/// The body without its front matter, and the description from it ("" when none).
pub fn split(text: []const u8, folded: []u8) struct { body: []const u8, description: []const u8 } {
    if (!std.mem.startsWith(u8, text, "---\n")) return .{ .body = text, .description = "" };
    const end = std.mem.indexOf(u8, text[4..], "\n---") orelse return .{ .body = text, .description = "" };
    var rest = text[4 + end + 4 ..];
    if (std.mem.startsWith(u8, rest, "\n")) rest = rest[1..];
    return .{ .body = rest, .description = if (skills.parse(text, folded)) |m| m.desc else "" };
}

/// `body` with $ARGUMENTS and $1..$9 filled from `args`; with neither, the arguments are added
/// at the end. Trailing blank lines are dropped.
pub fn expand(body: []const u8, args: []const u8, out: *Buf) void {
    var words: [9][]const u8 = .{""} ** 9;
    var it = std.mem.tokenizeAny(u8, args, " \t\n");
    var nw: usize = 0;
    while (it.next()) |w| : (nw += 1) if (nw < 9) {
        words[nw] = w;
    };
    var used = false;
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] == '$') {
            if (std.mem.startsWith(u8, body[i..], "$ARGUMENTS")) {
                out.add(args);
                i += 10;
                used = true;
                continue;
            }
            if (i + 1 < body.len and body[i + 1] >= '1' and body[i + 1] <= '9') {
                out.add(words[body[i + 1] - '1']);
                i += 2;
                used = true;
                continue;
            }
        }
        out.byte(body[i]);
        i += 1;
    }
    while (out.len > 0 and (out.items()[out.len - 1] == '\n' or out.items()[out.len - 1] == ' ')) out.truncate(out.len - 1);
    if (!used and args.len > 0) {
        out.add("\n\n");
        out.add(args);
    }
}

/// Every prompt command, "/name\tdescription" per line, project first, no repeats, then the skills.
pub fn list(root: []const u8, out: *Buf) void {
    var b1: [4200]u8 = undefined;
    var b2: [4200]u8 = undefined;
    for (dirs(root, &b1, &b2)) |d| {
        if (d.len == 0) continue;
        const dfd = sys.open(d, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch continue;
        defer sys.close(dfd);
        var b: [8192]u8 align(8) = undefined;
        while (true) {
            const linux = std.os.linux;
            const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch break;
            if (got == 0) break;
            var off: usize = 0;
            while (off < got) {
                const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
                off += e.reclen;
                const nm = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off - e.reclen + @offsetOf(linux.dirent64, "name")])), 0);
                if (!std.mem.endsWith(u8, nm, ".md") or nm.len < 4) continue;
                add(out, root, nm[0 .. nm.len - 3]);
            }
        }
    }
    for (builtin) |bi| add(out, root, bi.name);
    for (skills.all()) |sk| out.print("/skill:{s}\t{s}\n", .{ sk.name, skills.cut(sk.desc, 80) }); // made clean at load
}

var cache_root_b: [4200]u8 = undefined;
var cache_root_len: usize = 0;
var cache_trusted: bool = false;
var cache_built: bool = false;
var cache: Buf = Buf.init(1 << 16);

pub fn invalidateCache() void {
    cache_built = false;
}

pub fn cachedList(root: []const u8) []const u8 {
    if (!cache_built or cache_trusted != skills.project_trusted or !std.mem.eql(u8, cache_root_b[0..cache_root_len], root)) {
        cache.reset();
        list(root, &cache);
        cache_built = true;
        cache_trusted = skills.project_trusted;
        const n = @min(root.len, cache_root_b.len);
        @memcpy(cache_root_b[0..n], root[0..n]);
        cache_root_len = n;
    }
    return cache.items();
}

fn add(out: *Buf, root: []const u8, name: []const u8) void {
    var lb: [80]u8 = undefined;
    const line = std.fmt.bufPrint(&lb, "\n/{s}\t", .{name}) catch return;
    if (std.mem.startsWith(u8, out.items(), line[1..]) or std.mem.indexOf(u8, out.items(), line) != null) return; // seen
    var t = Buf.init(1 << 20);
    defer t.free();
    if (!load(root, name, &t)) return;
    var fb: [1024]u8 = undefined;
    const d = split(lf(t.items()), &fb).description;
    // A project's prompt is untrusted: its name and description reach /help, so control bytes show as ?.
    var cb: [80]u8 = undefined;
    var db: [80]u8 = undefined;
    out.print("/{s}\t{s}\n", .{ skills.clean(&cb, name), skills.clean(&db, skills.cut(d, 80)) });
}

test "expand fills arguments" {
    var b = Buf.init(4096);
    defer b.free();
    expand("fix $1 in $2, then $ARGUMENTS\n\n", "parse lib.zig", &b);
    try std.testing.expectEqualStrings("fix parse in lib.zig, then parse lib.zig", b.items());
    b.reset();
    expand("review this\n", "focus on errors", &b);
    try std.testing.expectEqualStrings("review this\n\nfocus on errors", b.items());
    b.reset();
    expand("cost $5\n$ARGUMENTS\n", "", &b);
    try std.testing.expectEqualStrings("cost", b.items()); // a missing word is empty; trailing space dropped
}

test "front matter gives the description" {
    var fb: [64]u8 = undefined;
    const s = split("---\ndescription: \"say hi\"\nx: 1\n---\nhello $ARGUMENTS\n", &fb);
    try std.testing.expectEqualStrings("say hi", s.description);
    try std.testing.expectEqualStrings("hello $ARGUMENTS\n", s.body);
    try std.testing.expectEqualStrings("plain", split("plain", &fb).body);
}

test "a saved prompt's description may be folded text, and its file may have Windows line endings" {
    const t = std.testing;
    for ([_][2][]const u8{
        .{ "---\ndescription: >\n  look at the diff\n  and say what breaks\nx: 1\n---\nbody\n", "look at the diff and say what breaks" },
        .{ "---\r\ndescription: |\r\n  one\r\n  two\r\n---\r\nbody\r\n", "one two" },
        .{ "---\r\ndescription: plain words\r\n---\r\nbody\r\n", "plain words" },
        .{ "---\nx: 1\n---\nbody\n", "" },
    }) |c| {
        var raw: [128]u8 = undefined;
        var fb: [64]u8 = undefined;
        @memcpy(raw[0..c[0].len], c[0]);
        const s = split(lf(raw[0..c[0].len]), &fb);
        try t.expectEqualStrings("body\n", s.body);
        try t.expectEqualStrings(c[1], s.description);
    }
}

test "cachedList: built once per root and trust state, list() stays fresh" {
    const t = std.testing;
    const linux = std.os.linux;
    var db: [100]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-cached-{d}", .{std.os.linux.getpid()});
    var pb: [600]u8 = undefined;
    var zb: [600]u8 = undefined;
    const was_trusted = skills.project_trusted;
    defer skills.project_trusted = was_trusted;
    skills.project_trusted = true;
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, dir), 0o700);
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, try std.fmt.bufPrint(&pb, "{s}/.agents", .{dir})), 0o700);
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, try std.fmt.bufPrint(&pb, "{s}/.agents/prompts", .{dir})), 0o700);
    const write = struct {
        fn write(root: []const u8, name: []const u8, body: []const u8) !void {
            var wpb: [600]u8 = undefined;
            const f = try sys.open(try std.fmt.bufPrint(&wpb, "{s}/.agents/prompts/{s}.md", .{ root, name }), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
            defer sys.close(f);
            try sys.writeAll(f, body);
        }
    }.write;
    try write(dir, "alpha", "---\ndescription: first one\n---\nalpha body\n");
    try t.expect(std.mem.indexOf(u8, cachedList(dir), "/alpha\tfirst one\n") != null);
    try t.expect(std.mem.indexOf(u8, cachedList(dir), "/review\t") != null);
    try write(dir, "beta", "---\ndescription: second one\n---\nbeta body\n");
    try t.expect(std.mem.indexOf(u8, cachedList(dir), "/beta") == null);
    invalidateCache();
    try t.expect(std.mem.indexOf(u8, cachedList(dir), "/beta\tsecond one\n") != null);
    var fresh = Buf.init(1 << 16);
    defer fresh.free();
    list(dir, &fresh);
    try t.expect(std.mem.indexOf(u8, fresh.items(), "/beta\tsecond one\n") != null);
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, try std.fmt.bufPrint(&pb, "{s}/.agents/prompts/alpha.md", .{dir})), 0);
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, try std.fmt.bufPrint(&pb, "{s}/.agents/prompts/beta.md", .{dir})), 0);
    _ = linux.rmdir(sys.z(&zb, try std.fmt.bufPrint(&pb, "{s}/.agents/prompts", .{dir})));
    _ = linux.rmdir(sys.z(&zb, try std.fmt.bufPrint(&pb, "{s}/.agents", .{dir})));
    _ = linux.rmdir(sys.z(&zb, dir));
}

test "xml attribute escaping" {
    var b = Buf.init(256);
    defer b.free();
    xml(&b, "/a\"b/<c>&d");
    try std.testing.expectEqualStrings("/a&quot;b/&lt;c&gt;&amp;d", b.items());
}

test "a skill's body: CRLF front matter dropped, `$` left alone" {
    var raw = "---\r\nname: x\r\n---\r\nawk '{print $1}' \"$2\" $ARGUMENTS\r\n".*;
    const body = std.mem.trim(u8, split(lf(&raw), &.{}).body, " \t\r\n");
    try std.testing.expectEqualStrings("awk '{print $1}' \"$2\" $ARGUMENTS", body);
}

fn testSkills(dir: []const u8, names: []const []const u8) !void {
    const linux = std.os.linux;
    var zb: [600]u8 = undefined;
    var pb: [600]u8 = undefined;
    var head = Buf.init(1 << 16);
    defer head.free();
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, dir), 0o700);
    for (names) |n| {
        const folder = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, n });
        _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, folder), 0o700);
        const f = try sys.open(try std.fmt.bufPrint(&pb, "{s}/{s}/SKILL.md", .{ dir, n }), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        defer sys.close(f);
        var tb: [200]u8 = undefined;
        try sys.writeAll(f, try std.fmt.bufPrint(&tb, "---\ndescription: d\n---\nBODY of {s}, not /b\n", .{n}));
    }
    skills.add(&head, &.{dir}, null);
}

fn dropTestSkills(dir: []const u8, names: []const []const u8) void {
    const linux = std.os.linux;
    var zb: [600]u8 = undefined;
    var pb: [600]u8 = undefined;
    var head = Buf.init(1 << 16);
    defer head.free();
    for (names) |n| for ([_][]const u8{ "/SKILL.md", "" }, [_]u32{ 0, linux.AT.REMOVEDIR }) |file, flag| {
        const p = std.fmt.bufPrint(&pb, "{s}/{s}{s}", .{ dir, n, file }) catch unreachable;
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, p), flag);
    };
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, dir), linux.AT.REMOVEDIR);
    skills.add(&head, &.{}, null);
}

test "skills in a prompt: where a name counts, and where it stays text" {
    const t = std.testing;
    const names = [_][]const u8{ "tdd", "b", "review-pr" };
    var db: [100]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-mentions-{d}", .{std.os.linux.getpid()});
    try testSkills(dir, &names);
    defer dropTestSkills(dir, &names);
    try t.expectEqual(3, skills.all().len);
    for ([_][]const u8{ "b", "review-pr", "tdd" }, skills.all()) |name, sk| try t.expectEqualStrings(name, sk.name);
    const cases = [_][2][]const u8{
        .{ "/tdd", "/tdd" },
        .{ "fix this /tdd", "/tdd" },
        .{ "fix /tdd this", "/tdd" },
        .{ "one\n/tdd\ttwo", "/tdd" },
        .{ "fix this (with /tdd), then /b.", "/tdd|/b" },
        .{ "/tdd, /b; /tdd: /b! /tdd? /b)...", "/tdd|/b|/tdd|/b|/tdd|/b" },
        .{ "use /skill:tdd and /skill:nope.", "/skill:tdd|/skill:nope" },
        .{ "/review-pr not /review-p nor /review-prs", "/review-pr" },
        .{ "/etc/hosts /tdd/file src/tdd ./tdd ~/tdd /tdd.md", "" },
        .{ "https://x.dev/tdd http://tdd //tdd /", "" },
        .{ "/nope /TDD /tdd's (/tdd) \"/tdd\" -/tdd @/tdd", "" },
        .{ "/skill: /skill:/etc/x", "" },
        .{ "run `/tdd` and ``a ` /tdd `` now", "" },
        .{ "```\n/tdd\n\n/b\n```\n/b", "/b" },
        .{ "```\n/tdd\n\n/b", "" },
        .{ "a ` alone /tdd\n\n` b", "/tdd" },
        .{ "pasted \xfftdd \xffskill:b", "" },
    };
    for (cases) |c| {
        var got = Buf.init(4096);
        defer got.free();
        var it = Mentions{ .text = c[0] };
        while (it.next()) |m| got.print("{s}{s}", .{ if (got.len > 0) "|" else "", c[0][m.start..m.end] });
        try t.expectEqualStrings(c[1], got.items());
    }
    writer = .argument;
    defer writer = .person;
    var arg = Mentions{ .text = "a /skill:nope b /tdd" };
    try t.expectEqual(16, arg.next().?.start);
    writer = .model;
    var it = Mentions{ .text = "/tdd use /b" };
    try t.expectEqual(null, it.next());
    it = Mentions{ .text = "/skill:tdd use /b" };
    try t.expectEqual(0, it.next().?.start);
    try t.expectEqual(null, it.next());
}

test "skills in a prompt: the message, and the prompt back from it" {
    const t = std.testing;
    const names = [_][]const u8{ "tdd", "b" };
    var db: [100]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-message-{d}", .{std.os.linux.getpid()});
    try testSkills(dir, &names);
    defer dropTestSkills(dir, &names);
    var bb: [2][400]u8 = undefined;
    var block: [2][]const u8 = undefined;
    for (names, 0..) |n, i| block[i] = try std.fmt.bufPrint(&bb[i], "<skill name=\"{s}\" location=\"{s}/{s}/SKILL.md\">\nReferences are relative to {s}/{s}.\n\nBODY of {s}, not /b\n</skill>", .{ n, dir, n, dir, n, n });
    const Case = struct { typed: []const u8, blocks: []const usize, rest: []const u8, used: []const u8, back: []const u8 };
    for ([_]Case{
        .{ .typed = "do it /tdd now", .blocks = &.{0}, .rest = "do it /tdd now", .used = "skills used: /tdd", .back = "do it /tdd now" },
        .{ .typed = "/b x /tdd,\n/b", .blocks = &.{ 1, 0 }, .rest = "x /tdd,\n/b", .used = "skills used: /b, /tdd", .back = "x /tdd,\n/b" },
        .{ .typed = "/skill:tdd  go ", .blocks = &.{0}, .rest = "go", .used = "skills used: /tdd", .back = "/skill:tdd go" },
        .{ .typed = "/tdd", .blocks = &.{0}, .rest = "", .used = "skills used: /tdd", .back = "/skill:tdd " },
        .{ .typed = "/tdd, then go", .blocks = &.{0}, .rest = "/tdd, then go", .used = "skills used: /tdd", .back = "/tdd, then go" },
        .{ .typed = "log: \xfftdd end /b", .blocks = &.{1}, .rest = "log: /tdd end /b", .used = "skills used: /b; pasted, so left as text: /tdd", .back = "log: \xfftdd end /b" },
        .{ .typed = "log: \xfftdd end", .blocks = &.{}, .rest = "log: /tdd end", .used = "pasted, so left as text: /tdd", .back = "log: \xfftdd end" },
        .{ .typed = "\xfe\xfdnote \xffb", .blocks = &.{}, .rest = "!@note /b", .used = "pasted, so left as text: /b", .back = "\xfe\xfdnote \xffb" },
        .{ .typed = "\xffquit", .blocks = &.{}, .rest = "/quit", .used = "", .back = "\xffquit" },
        .{ .typed = "\xfc``` \xffb\xfc /tdd \xfcx\xfc", .blocks = &.{0}, .rest = "``` /b /tdd x", .used = "skills used: /tdd", .back = "/skill:tdd ``` /b /tdd x" },
        .{ .typed = "see /etc/hosts", .blocks = &.{}, .rest = "see /etc/hosts", .used = "", .back = "see /etc/hosts" },
    }) |c| {
        var want = Buf.init(4096);
        defer want.free();
        for (c.blocks, 0..) |k, i| want.print("{s}{s}", .{ if (i > 0) "\n\n" else "", block[k] });
        if (c.blocks.len > 0 and c.rest.len > 0) want.add("\n\n");
        want.add(c.rest);
        var out = Buf.init(1 << 16);
        defer out.free();
        const sent = try withSkills(.{ .bytes = c.typed }, &out);
        try t.expectEqualStrings(want.items(), sent);
        try t.expectEqualStrings(c.used, skills_used.items());
        var back = Buf.init(1 << 16);
        defer back.free();
        try expectText(c.back, asPasted(sent, &back));
    }
    var out = Buf.init(1 << 16);
    defer out.free();
    try t.expectError(error.Refused, withSkills(.{ .bytes = "a /tdd b /skill:nope, c" }, &out));
    try t.expectEqualStrings("/skill:nope: no such skill", skill_refusal.items());
}

test "skills in a prompt: no marker byte leaves withSkills, whatever a pasted name became" {
    const t = std.testing;
    var out = Buf.init(1 << 16);
    defer out.free();
    for ([_][2][]const u8{
        .{ "look in \xfftest/unit.py", "look in /test/unit.py" },
        .{ "\xff", "/" },
        .{ "a\xffb \xffskill:", "a/b /skill:" },
        .{ "none", "none" },
    }) |c| {
        out.reset();
        try t.expectEqualStrings(c[1], try withSkills(.{ .bytes = c[0] }, &out));
    }
}

test "skills in a prompt: a byte 0xFF that nobody typed stays that byte" {
    const t = std.testing;
    const names = [_][]const u8{"raw"};
    var db: [100]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-raw-{d}", .{std.os.linux.getpid()});
    try testSkills(dir, &names);
    defer dropTestSkills(dir, &names);
    var pb: [200]u8 = undefined;
    const f = try sys.open(try std.fmt.bufPrint(&pb, "{s}/raw/SKILL.md", .{dir}), .{ .ACCMODE = .WRONLY, .TRUNC = true }, 0o600);
    try sys.writeAll(f, "---\nname: raw\ndescription: d\n---\nBODY \xffraw\n");
    sys.close(f);
    var out = Buf.init(1 << 16);
    defer out.free();
    var typed = "go \xffx /raw".*;
    const text = marked.enter(&typed, .typed);
    try t.expect(std.mem.endsWith(u8, try withSkills(text, &out), "BODY \xffraw\n</skill>\n\ngo \xf8x /raw"));
    writer = .sent;
    defer writer = .person;
    out.reset();
    try t.expectEqualStrings("go \xf8x /raw", try withSkills(text, &out));
    try t.expectEqual(0, out.len);
}

fn expectText(want: []const u8, got: marked.Text) !void {
    const t = std.testing;
    var plain = Buf.init(1 << 16);
    defer plain.free();
    (marked.Text{ .bytes = want }).addPlain(&plain);
    const shown = plain.len;
    got.addPlain(&plain);
    try t.expectEqualStrings(plain.items()[0..shown], plain.items()[shown..]);
    try t.expect(std.mem.indexOfAny(u8, got.bytes, "/!@") == null);
}

test "a prompt known only from its message is pasted text, whatever stands in it" {
    var back = Buf.init(1 << 16);
    defer back.free();
    for ([_][]const u8{ "!ls", "/quit", "see @a.txt", "@a.txt.bak\n\n<file path=\"a.txt\">\nA\n</file>" }) |c| {
        back.reset();
        try expectText(c, asPasted(c, &back));
    }
}

test "skills in a prompt: messages sent together are read each by itself" {
    const t = std.testing;
    const names = [_][]const u8{ "tdd", "b" };
    var db: [100]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-joined-{d}", .{std.os.linux.getpid()});
    try testSkills(dir, &names);
    defer dropTestSkills(dir, &names);
    for ([_]struct { messages: []const []const u8, used: []const u8, rest: []const u8 }{
        .{ .messages = &.{ "a ``` b", "/skill:tdd the fix" }, .used = "skills used: /tdd", .rest = "</skill>\n\na ``` b\n\n/skill:tdd the fix" },
        .{ .messages = &.{ "/tdd", "x /b", "/tdd" }, .used = "skills used: /tdd, /b", .rest = "</skill>\n\nx /b\n\n/tdd" },
        .{ .messages = &.{ "a ` b", "c ` \xfftdd" }, .used = "pasted, so left as text: /tdd", .rest = "a ` b\n\nc ` /tdd" },
        .{ .messages = &.{ "one", "two" }, .used = "", .rest = "one\n\ntwo" },
    }) |c| {
        var joined = Buf.init(4096);
        defer joined.free();
        for (c.messages) |m| marked.addMessage(&joined, .{ .bytes = m });
        var out = Buf.init(1 << 16);
        defer out.free();
        const sent = try withSkills(.{ .bytes = joined.items() }, &out);
        try t.expectEqualStrings(c.used, skills_used.items());
        try t.expect(std.mem.endsWith(u8, sent, c.rest));
        if (std.mem.startsWith(u8, c.used, "skills")) try t.expect(std.mem.startsWith(u8, sent, block_open)) else try t.expectEqualStrings(c.rest, sent);
    }
}

test "skills in a prompt: a message that only looks like a block comes back as it is" {
    const t = std.testing;
    const at = "\" location=\"/x\">\nBODY\n</skill>";
    for ([_][]const u8{
        "<skill name=\"x\n</skill> hi",
        "<skill name=\"",
        "<skill name=\"\n</skill>",
        "<skill name=\"x\"",
        "<skill name=\"x\n</skill>\n\n<skill name=\"",
        "<skill name=\"\" location=\"/x\">\nB\n</skill>\n\ngo",
        "<skill name=\"x\" location=\"/x\">\nno end",
        "<skill name=\"a\nb" ++ at ++ "\n\ngo",
    }) |c| {
        const exact = try t.allocator.dupe(u8, c);
        defer t.allocator.free(exact);
        var back = Buf.init(1 << 16);
        defer back.free();
        try expectText(c, asPasted(exact, &back));
    }
    var back = Buf.init(1 << 16);
    defer back.free();
    try expectText("/skill:x <skill name=\"y", asPasted("<skill name=\"x" ++ at ++ "\n\n<skill name=\"y", &back));
}

test "skills in a prompt: a saved prompt's words name skills, its own text does not" {
    const t = std.testing;
    const names = [_][]const u8{ "tdd", "b", "review" };
    var db: [100]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-saved-{d}", .{std.os.linux.getpid()});
    try testSkills(dir, &names);
    defer dropTestSkills(dir, &names);
    var out = Buf.init(1 << 16);
    defer out.free();
    var desc = Buf.init(4096);
    defer desc.free();
    try t.expectEqual(Kind.builtin, (try expandLine(dir, .{ .bytes = "/review the parser /tdd" }, &out, &desc)).?);
    try t.expectEqualStrings("skills used: /tdd", skills_used.items());
    try t.expect(std.mem.startsWith(u8, out.items(), "<skill name=\"tdd\""));
    try t.expect(std.mem.endsWith(u8, out.items(), "Do not change any files.\nthe parser /tdd"));
    try t.expectEqual(null, try expandLine(dir, .{ .bytes = "/etc/hosts /tdd" }, &out, &desc));
    try t.expectError(error.Refused, expandLine(dir, .{ .bytes = "/skill:a/b x" }, &out, &desc));
    try t.expectEqualStrings("/skill:a/b: no such skill", skill_refusal.items());
}

test "skills in a prompt: painted, and offered while typed" {
    const t = std.testing;
    const names = [_][]const u8{ "tdd", "tidy", "b" };
    var db: [100]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-offered-{d}", .{std.os.linux.getpid()});
    try testSkills(dir, &names);
    defer dropTestSkills(dir, &names);
    var out = Buf.init(4096);
    defer out.free();
    paint(&out, .{ .bytes = "x /tdd, \xffb /skill:no" }, 0, "<", ">");
    try t.expectEqualStrings("x \x1b[1m</tdd\x1b[0m>, /b /skill:no", out.items());
    out.reset();
    paint(&out, .{ .bytes = "x /tdd /b" }, 4, "<", ">");
    try t.expectEqualStrings("dd \x1b[1m</b\x1b[0m>", out.items());
    const Offer = struct { text: []const u8, n: usize, cursor: ?usize = null, only_typed: bool = true };
    for ([_]Offer{
        .{ .text = "go /", .n = 3 },
        .{ .text = "go /t", .n = 2 },
        .{ .text = "go\n/ti", .n = 1 },
        .{ .text = "go /t now", .n = 2, .cursor = 5 },
        .{ .text = "go /tdd", .n = 0 },
        .{ .text = "go /tdd now", .n = 0, .cursor = 5 },
        .{ .text = "go /tmp", .n = 0 },
        .{ .text = "go /t/", .n = 0 },
        .{ .text = "go src/t", .n = 0 },
        .{ .text = "/t", .n = 0 },
        .{ .text = "!ls /t", .n = 0 },
        .{ .text = "go `/t", .n = 0 },
        .{ .text = "go `ls /t", .n = 0 },
        .{ .text = "go ```\n\n/t", .n = 0 },
        .{ .text = "go `a` /t", .n = 2 },
        .{ .text = "go ``a ` /t", .n = 0 },
        .{ .text = "a ` b\n/t", .n = 2 },
        .{ .text = "go \xfft", .n = 0 },
        .{ .text = "go \xfft", .n = 2, .only_typed = false },
        .{ .text = "go ", .n = 0 },
    }) |c| {
        var found: [skills.capacity]u16 = undefined;
        try t.expectEqual(c.n, skillsStarting(.{ .bytes = c.text }, c.cursor orelse c.text.len, c.only_typed, &found).len);
    }
}

// --- Per-model profiles (AWL_PROFILE) ---

pub const Profile = struct {
    match: []const u8,
    prompt: ?[]const u8 = null,
    suffix: []const u8 = "",
    tools: []const ToolDesc = &.{},
    effort: ?[]const u8 = null,
    no_think_effort: ?[]const u8 = null,
    efforts: []const []const u8 = &.{},
    prompt_sets_effort: bool = false,

    pub fn takes(p: *const Profile, effort: []const u8) bool {
        if (p.efforts.len == 0) return true;
        return for (p.efforts) |e| (if (std.mem.eql(u8, e, effort)) break true) else false;
    }
};
pub const ToolDesc = struct { name: []const u8, description: []const u8 };
pub const profiles = [_]Profile{.{
    .match = "muse-glimmer-1.5",
    .effort = "xhigh",
    .no_think_effort = "low",
    .efforts = &.{ "low", "medium", "high", "xhigh" },
    .prompt_sets_effort = true,
}};

pub fn setsEffort(text: []const u8) bool {
    return std.ascii.indexOfIgnoreCase(text, "reasoning strength:") != null or std.ascii.indexOfIgnoreCase(text, "reasoning effort:") != null;
}

fn servesModel(model: []const u8, match: []const u8) bool {
    if (match.len == 0) return false;
    var at: usize = 0;
    while (at + match.len <= model.len) : (at += 1) {
        const rest = model[at + match.len ..];
        const longer = rest.len > 0 and std.ascii.isDigit(rest[0]) and std.ascii.isDigit(match[match.len - 1]);
        if (longer) continue;
        for (model[at..][0..match.len], match) |c, m| {
            if (std.ascii.toLower(c) != std.ascii.toLower(m) and !(m == '-' and (c == '_' or c == ':'))) break;
        } else return true;
    }
    return false;
}

/// The profile for `model` in `table`: the entry with the longest `match` found in the id.
pub fn pick(table: []const Profile, model: []const u8) ?*const Profile {
    var best: ?*const Profile = null;
    for (table) |*p| {
        if (!servesModel(model, p.match)) continue;
        if (best == null or p.match.len > best.?.match.len) best = p;
    }
    return best;
}

/// In the tools JSON from `from` on (tools.schema's), replace tool `name`'s description with
/// `desc`. False when that tool is not there (a subagent has no agent tool).
pub fn overrideTool(j: *Buf, from: usize, name: []const u8, desc: []const u8) bool {
    var kb: [96]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "\"name\":\"{s}\",\"description\":\"", .{name}) catch return false;
    const it = j.items();
    const at = from + (std.mem.indexOf(u8, it[from..], key) orelse return false) + key.len;
    var end = at;
    while (end < it.len and it[end] != '"') end += if (it[end] == '\\') 2 else 1;
    if (end >= it.len) return false;
    var tail = Buf.init(it.len);
    defer tail.free();
    tail.add(it[end..]);
    j.len = at;
    @import("buf.zig").escape(j, desc);
    j.add(tail.items());
    return true;
}

test "profiles: the longest match wins, case ignored; none for another model" {
    const t = [_]Profile{
        .{ .match = "qwen", .suffix = "a" },
        .{ .match = "Qwen4-35B", .suffix = "b" },
        .{ .match = "", .suffix = "never" },
    };
    try std.testing.expectEqualStrings("b", pick(&t, "local/qwen4-35b-a3b").?.suffix);
    try std.testing.expectEqualStrings("a", pick(&t, "qwen3.8-27b").?.suffix);
    try std.testing.expect(pick(&t, "deepseek-v4.1-flash") == null);
    try std.testing.expect(pick(&profiles, "any-model") == null);
}

test "profiles: a match that ends in a digit is a whole number, also at a later place in the id" {
    const t = [_]Profile{.{ .match = "m-1.5", .suffix = "a" }};
    try std.testing.expect(pick(&t, "m-1.50") == null);
    try std.testing.expectEqualStrings("a", pick(&t, "m-1.50/m-1.5").?.suffix);
    try std.testing.expectEqualStrings("a", pick(&t, "M_1.5b").?.suffix);
}

test "profiles: Muse Glimmer 1.5 by the names servers give it, and no other model" {
    for ([_][]const u8{ "muse-glimmer-1.5", "Muse-Glimmer-1.5-30B", "meta/muse-glimmer-1.5", "Muse-Glimmer-1.5-30B-Q4_K_M.gguf", "/models/muse-glimmer-1.5-30b.safetensors", "muse-glimmer:1.5", "muse_glimmer_1.5", "Muse_Glimmer-1.5:30b" }) |id| {
        const p = pick(&profiles, id).?;
        try std.testing.expectEqualStrings("xhigh", p.effort.?);
        try std.testing.expectEqualStrings("low", p.no_think_effort.?);
        for ([_][]const u8{ "low", "medium", "high", "xhigh" }) |e| try std.testing.expect(p.takes(e));
        for ([_][]const u8{ "minimal", "none", "max", "High", "" }) |e| try std.testing.expect(!p.takes(e));
    }
    for ([_][]const u8{ "muse-glimmer-1.0", "Muse-Glimmer-1.0-30B", "muse-glimmer", "Muse-Glimmer-30B-1.5bpw", "muse-glimmer-1.50", "muse-glimmer-1.55-30b", "muse-glimmer1.5", "muse-glimmer-1", "qwen3.8-27b" }) |id| try std.testing.expect(pick(&profiles, id) == null);
}

test "setsEffort: the words Glimmer's template looks for, in any case" {
    for ([_][]const u8{ "Reasoning strength: 32", "x\n- REASONING EFFORT: low", "reasoning effort:high" }) |s| try std.testing.expect(setsEffort(s));
    for ([_][]const u8{ "reasoning effort is high", "strength: 3", "" }) |s| try std.testing.expect(!setsEffort(s));
}

test "profiles: a tool's description is replaced and escaped; the rest is untouched" {
    var j = Buf.init(4096);
    defer j.free();
    j.add("x[{\"type\":\"function\",\"function\":{\"name\":\"read\",\"description\":\"Old \\\"one\\\".\",\"parameters\":{}}},{\"type\":\"function\",\"function\":{\"name\":\"bash\",\"description\":\"Run.\",\"parameters\":{}}}]");
    try std.testing.expect(overrideTool(&j, 1, "read", "New \"two\"\nlines."));
    try std.testing.expectEqualStrings("x[{\"type\":\"function\",\"function\":{\"name\":\"read\",\"description\":\"New \\\"two\\\"\\nlines.\",\"parameters\":{}}},{\"type\":\"function\",\"function\":{\"name\":\"bash\",\"description\":\"Run.\",\"parameters\":{}}}]", j.items());
    try std.testing.expect(!overrideTool(&j, 1, "agent", "x"));
}
