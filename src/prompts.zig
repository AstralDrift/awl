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
fn readAll(p: []const u8, out: *Buf) bool {
    if (@import("sandbox.zig").userHidden(p)) return false; // AWL_SANDBOX_HIDE: never into a message
    const f = sys.open(p, .{ .CLOEXEC = true }, 0) catch return false;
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
    for (dirs(root, &b1, &b2)) |d| {
        if (d.len == 0) continue;
        var pb: [4400]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}.md", .{ d, name }) catch continue;
        if (readAll(p, out)) return true;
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

pub var writer: enum { person, argument, model } = .person;

pub const pasted_slash: u8 = 0xFF;
pub const chip_file: u8 = 0xFB;
pub const chip_open: u8 = 0xFC;
pub const chip_end: u8 = 0xFD;
pub const chip_shut: u8 = 0xFE;
const chip_starts = [_]u8{ chip_file, chip_open, chip_shut };
const blank = " \t\r\n";
const closing = ".,;:!?)";

pub const Mention = struct { start: usize, end: usize, skill: ?usize };

fn isBlank(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\r', '\n', chip_file...chip_shut => true,
        else => false,
    };
}

fn mentionAt(text: []const u8, slash: usize) ?Mention {
    var word_end = slash + 1;
    while (word_end < text.len and !isBlank(text[word_end])) word_end += 1;
    const prefixed = std.mem.startsWith(u8, text[slash + 1 .. word_end], "skill:");
    const name = slash + 1 + if (prefixed) "skill:".len else 0;
    var end = word_end;
    while (end > name) : (end -= 1) {
        for (skills.all(), 0..) |sk, k| if (std.mem.eql(u8, sk.name, text[name..end])) return .{ .start = slash, .end = end, .skill = k };
        if (std.mem.indexOfScalar(u8, closing, text[end - 1]) == null) break;
    }
    if (!prefixed or end == name or std.mem.indexOfScalar(u8, text[name..end], '/') != null) return null;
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
        if (isChip(text[at])) {
            at = chipEnd(text, at) - 1;
        } else if (text[at] == '`') {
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
            if (isChip(self.text[i])) {
                self.at = chipEnd(self.text, i);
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

pub fn settlePaste(text: []u8) void {
    for (text, 0..) |*c, i| if (c.* == pasted_slash and ((i > 0 and !isBlank(text[i - 1])) or mentionAt(text, i) == null)) {
        c.* = '/';
    };
}

pub fn holdAsPasted(text: []u8, before: []const u8) void {
    var it = Mentions{ .text = text };
    next: while (it.next()) |m| {
        var typed = Mentions{ .text = before };
        while (typed.next()) |b| if (std.mem.eql(u8, before[b.start..b.end], text[m.start..m.end])) continue :next;
        text[m.start] = pasted_slash;
        if (std.mem.indexOf(u8, before, text[m.start..m.end]) == null) text[m.start] = '/';
    }
}

pub fn plain(text: []u8) []u8 {
    var n: usize = 0;
    for (text) |c| {
        if (c >= chip_file and c < pasted_slash) continue;
        text[n] = if (c == pasted_slash) '/' else c;
        n += 1;
    }
    return text[0..n];
}

pub fn addShown(out: *Buf, text: []const u8) void {
    const from = out.len;
    out.add(text);
    out.truncate(from + plain(out.items()[from..]).len);
}

pub fn isChip(c: u8) bool {
    return c == chip_file or c == chip_open or c == chip_shut;
}

pub fn chipEnd(text: []const u8, start: usize) usize {
    return if (std.mem.indexOfScalarPos(u8, text, start, chip_end)) |i| i + 1 else text.len;
}

pub fn chipStart(text: []const u8, end: usize) usize {
    return std.mem.lastIndexOfAny(u8, text[0..end], &chip_starts) orelse end - 1;
}

pub fn isLong(text: []const u8) bool {
    return countLines(text) > 10 or countChars(text) > 1000;
}

fn countLines(text: []const u8) usize {
    return std.mem.count(u8, text, "\n") + @intFromBool(!std.mem.endsWith(u8, text, "\n"));
}

fn countChars(text: []const u8) usize {
    var n: usize = 0;
    for (text) |c| n += @intFromBool(c & 0xC0 != 0x80);
    return n;
}

fn addCount(out: *Buf, n: usize) void {
    if (n < 1000) return out.print("{d}", .{n});
    addCount(out, n / 1000);
    out.byte(',');
    for ([_]usize{ 100, 10, 1 }) |unit| out.byte('0' + @as(u8, @intCast(n / unit % 10)));
}

pub fn addSize(out: *Buf, text: []const u8) void {
    const lines = countLines(text);
    addCount(out, lines);
    out.add(if (lines == 1) " line · " else " lines · ");
    addCount(out, countChars(text));
    out.add(" characters");
}

pub fn isImagePath(w: []const u8) bool {
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".gif" }) |e| {
        if (w.len > e.len and std.ascii.endsWithIgnoreCase(w, e)) return true;
    }
    return false;
}

pub fn folded(text: []const u8, cur: usize, out: *Buf) usize {
    var at: ?usize = null;
    var i: usize = 0;
    var number: usize = 0;
    while (std.mem.indexOfAnyPos(u8, text, i, &chip_starts)) |start| {
        if (cur <= start and at == null) at = out.len + cur - i;
        out.add(text[i..start]);
        i = chipEnd(text, start);
        const held = text[start + 1 .. @max(start + 1, i - @intFromBool(text[i - 1] == chip_end))];
        out.byte(chip_shut);
        if (text[start] == chip_file) {
            out.add(if (isImagePath(held)) "[image " else "[file ");
            out.add(std.fs.path.basename(held));
        } else {
            number += 1;
            out.print("[pasted text {d} · ", .{number});
            addSize(out, held);
        }
        out.add("]\xfd");
        if (text[start] != chip_open) {
            if (cur < i and at == null) at = out.len;
            continue;
        }
        out.add("\n\xfc");
        if (cur < i and at == null) at = out.len + cur - start - 1;
        out.add(held);
        out.print("\xfd\n\xfe[end of pasted text {d}]\xfd", .{number});
    }
    defer out.add(text[i..]);
    return at orelse out.len + cur - i;
}

pub const Line = struct {
    text: []u8,
    len: *usize,
    cur: *usize,

    pub fn splice(self: Line, a: usize, b: usize, with: []const u8) void {
        const end = a + with.len;
        const tail = self.len.* - b;
        if (end + tail > self.text.len) return;
        @memmove(self.text[end .. end + tail], self.text[b..self.len.*]);
        @memcpy(self.text[a..end], with);
        self.len.* = end + tail;
    }

    pub fn pasteStart(self: Line) ?usize {
        const i = std.mem.lastIndexOfAny(u8, self.text[0..self.cur.*], &(chip_starts ++ [_]u8{chip_end})) orelse return null;
        return if (self.text[i] == chip_shut) i else null;
    }

    pub fn settle(self: Line) void {
        if (self.pasteStart()) |start| {
            if (isLong(self.text[start + 1 .. self.cur.*])) {
                self.splice(self.cur.*, self.cur.*, "\xfd");
                self.cur.* += 1;
            } else {
                self.splice(start, start + 1, "");
                self.cur.* -= 1;
            }
        }
        settlePaste(self.text[0..self.len.*]);
    }

    pub fn chip(self: Line) ?[2]usize {
        const text = self.text[0..self.len.*];
        var found: ?[2]usize = null;
        var i: usize = 0;
        while (std.mem.indexOfAnyPos(u8, text, i, &chip_starts)) |start| {
            i = chipEnd(text, start);
            found = .{ start, i };
            if (i >= self.cur.*) break;
        }
        return found;
    }

    pub fn toggle(self: Line) bool {
        const c = self.chip() orelse return false;
        const start = &self.text[c[0]];
        self.cur.* = c[1];
        switch (start.*) {
            chip_shut => {
                start.* = chip_open;
                self.cur.* = c[0] + 1;
            },
            chip_open => start.* = chip_shut,
            else => {
                self.splice(c[1] - 1, c[1], "");
                self.splice(c[0], c[0] + 1, "");
                self.cur.* -= 2;
            },
        }
        return true;
    }
};

pub const Words = struct {
    text: []const u8,
    buf: []u8,
    at: usize = 0,

    pub fn next(self: *Words) ?[]const u8 {
        while (self.at < self.text.len and isBlank(self.text[self.at])) self.at += 1;
        if (self.at == self.text.len) return null;
        var n: usize = 0;
        var quote: u8 = 0;
        while (self.at < self.text.len) : (self.at += 1) {
            var c = self.text[self.at];
            if (quote == 0 and isBlank(c)) break;
            if (c == quote) {
                quote = 0;
                continue;
            }
            if (quote == 0 and (c == '\'' or c == '"')) {
                quote = c;
                continue;
            }
            if (c == '\\' and quote != '\'' and self.at + 1 < self.text.len) {
                self.at += 1;
                c = self.text[self.at];
            }
            if (n < self.buf.len) self.buf[n] = c;
            n += 1;
        }
        return self.buf[0..@min(n, self.buf.len)];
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

pub fn paint(out: *Buf, text: []const u8, from: usize, accent: []const u8, after: []const u8) void {
    var painter = Painter{ .names = .{ .text = text }, .accent = accent, .after = after };
    for (text[from..], from..) |c, i| {
        painter.at(i, out);
        if (c < chip_file) out.byte(c) else if (c == pasted_slash) out.byte('/');
    }
    painter.at(text.len, out);
}

pub fn skillsStarting(text: []const u8, cursor: usize, found: *[skills.capacity]u16) []const u16 {
    var start = cursor;
    while (start > 0 and !isBlank(text[start - 1])) start -= 1;
    if (start == 0 or start == cursor or text[start] != '/' or text[0] == '!') return found[0..0];
    if (cursor < text.len and !isBlank(text[cursor])) return found[0..0];
    var in_code = false;
    for (text[0..start]) |c| in_code = if (c == '`') !in_code else in_code and c != '\n' and c != chip_end;
    if (in_code) return found[0..0];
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
    if (!readAll(sk.path, &t)) return ": cannot read its SKILL.md";
    if (t.full()) return ": SKILL.md is 1 MiB or more";
    out.add(block_open);
    xml(out, sk.name);
    out.add("\" location=\"");
    xml(out, sk.path);
    out.add("\">\nReferences are relative to ");
    xml(out, sk.path[0 .. sk.path.len - "/SKILL.md".len]);
    out.add(".\n\n");
    out.add(std.mem.trim(u8, split(lf(t.items())).body, blank));
    out.add("\n</skill>\n\n");
    return if (out.full()) ": too much for one message" else null;
}

fn refuse(name: []const u8, reason: []const u8) error{Refused} {
    skill_refusal.reset();
    skill_refusal.add(name);
    skill_refusal.add(reason);
    return error.Refused;
}

fn addBlocks(text: []const u8, from: usize, out: *Buf) error{Refused}!void {
    var sent = [_]bool{false} ** skills.capacity;
    skills_used.reset();
    var it = Mentions{ .text = text, .at = from };
    while (it.next()) |m| {
        const name = text[m.start..m.end];
        const k = m.skill orelse return refuse(name, ": no such skill");
        if (sent[k]) continue;
        sent[k] = true;
        if (addBlock(skills.all()[k], out)) |reason| return refuse(name, reason);
        skills_used.add(if (skills_used.len == 0) "skills used: /" else ", /");
        skills_used.add(skills.all()[k].name);
    }
    const slash = std.mem.indexOfScalar(u8, text, pasted_slash) orelse return;
    const m = mentionAt(text, slash) orelse return;
    if (skills_used.len > 0) skills_used.add("; ");
    skills_used.add("pasted, so left as text: /");
    skills_used.add(text[slash + 1 .. m.end]);
}

pub fn withSkills(text: []const u8, out: *Buf) error{Refused}![]const u8 {
    try addBlocks(text, 0, out);
    if (skills_used.len == 0 and std.mem.indexOfAny(u8, text, &(chip_starts ++ [_]u8{pasted_slash})) == null) return text;
    var rest = text;
    var it = Mentions{ .text = text };
    if (it.next()) |m| if (m.start == 0 and (m.end == text.len or isBlank(text[m.end]))) {
        rest = std.mem.trim(u8, text[m.end..], " \t\n");
    };
    addShown(out, rest);
    if (rest.len == 0) out.truncate(out.len -| 2);
    return if (out.full()) refuse("the message", " is too long") else out.items();
}

pub fn refuses(text: []const u8) bool {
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

pub fn asTyped(message: []const u8, out: *Buf) []u8 {
    const close = "\n</skill>";
    var sent = [_]bool{false} ** skills.capacity;
    var rest = message;
    var first: ?[]const u8 = null;
    while (blockName(rest)) |name| {
        const end = std.mem.indexOf(u8, rest, close) orelse break;
        rest = rest[end + close.len ..];
        if (std.mem.startsWith(u8, rest, "\n\n")) rest = rest[2..];
        if (first == null) first = name;
        for (skills.all(), 0..) |sk, k| if (std.mem.eql(u8, sk.name, name)) {
            sent[k] = true;
        };
    }
    if (first) |name| out.print("/skill:{s} ", .{name});
    const start = out.len;
    out.add(rest);
    const typed = out.items()[start..];
    var named = first == null;
    var it = Mentions{ .text = typed };
    while (it.next()) |m| {
        if (m.skill == null or !sent[m.skill.?]) {
            typed[m.start] = pasted_slash;
        } else if (first) |name| named = named or std.mem.eql(u8, skills.all()[m.skill.?].name, name);
    }
    return if (named) typed else out.items();
}

pub fn expandLine(root: []const u8, text: []const u8, out: *Buf, desc: *Buf) error{Refused}!?Kind {
    const end = std.mem.indexOfAny(u8, text, " \t\n") orelse text.len;
    const name = text[1..end];
    const prefixed = std.mem.startsWith(u8, name, "skill:");
    var raw = Buf.init(1 << 20);
    defer raw.free();
    if (!prefixed and load(root, name, &raw)) {
        const s = split(raw.items());
        try addBlocks(text, end, out);
        const at = out.len;
        expand(s.body, std.mem.trim(u8, text[end..], " \t\n"), out);
        out.truncate(at + plain(out.items()[at..]).len);
        desc.add(s.description);
        return if (builtIn(name, raw.items())) .builtin else .prompt;
    }
    var it = Mentions{ .text = text };
    const m = it.next();
    if (m == null or m.?.start > 0) return if (prefixed) refuse(text[0..end], ": no such skill") else null;
    _ = try withSkills(text, out);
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
pub fn split(text: []const u8) struct { body: []const u8, description: []const u8 } {
    if (!std.mem.startsWith(u8, text, "---\n")) return .{ .body = text, .description = "" };
    const end = std.mem.indexOf(u8, text[4..], "\n---") orelse return .{ .body = text, .description = "" };
    const fm = text[4 .. 4 + end];
    var rest = text[4 + end + 4 ..];
    if (std.mem.startsWith(u8, rest, "\n")) rest = rest[1..];
    var desc: []const u8 = "";
    var it = std.mem.splitScalar(u8, fm, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "description:")) {
        desc = std.mem.trim(u8, l[12..], " \"'");
    };
    return .{ .body = rest, .description = desc };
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

fn add(out: *Buf, root: []const u8, name: []const u8) void {
    var lb: [80]u8 = undefined;
    const line = std.fmt.bufPrint(&lb, "\n/{s}\t", .{name}) catch return;
    if (std.mem.startsWith(u8, out.items(), line[1..]) or std.mem.indexOf(u8, out.items(), line) != null) return; // seen
    var t = Buf.init(1 << 20);
    defer t.free();
    if (!load(root, name, &t)) return;
    const d = split(t.items()).description;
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
    const s = split("---\ndescription: \"say hi\"\nx: 1\n---\nhello $ARGUMENTS\n");
    try std.testing.expectEqualStrings("say hi", s.description);
    try std.testing.expectEqualStrings("hello $ARGUMENTS\n", s.body);
    try std.testing.expectEqualStrings("plain", split("plain").body);
}

test "xml attribute escaping" {
    var b = Buf.init(256);
    defer b.free();
    xml(&b, "/a\"b/<c>&d");
    try std.testing.expectEqualStrings("/a&quot;b/&lt;c&gt;&amp;d", b.items());
}

test "a skill's body: CRLF front matter dropped, `$` left alone" {
    var raw = "---\r\nname: x\r\n---\r\nawk '{print $1}' \"$2\" $ARGUMENTS\r\n".*;
    const body = std.mem.trim(u8, split(lf(&raw)).body, " \t\r\n");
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
    _ = skills.add(&head, &.{dir});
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
    _ = skills.add(&head, &.{});
}

test "skills in a prompt: where a name counts, and where it stays text" {
    const t = std.testing;
    const names = [_][]const u8{ "tdd", "b", "review-pr" };
    var db: [100]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-mentions-{d}", .{std.os.linux.getpid()});
    try testSkills(dir, &names);
    defer dropTestSkills(dir, &names);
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
        .{ .typed = "see /etc/hosts", .blocks = &.{}, .rest = "see /etc/hosts", .used = "", .back = "see /etc/hosts" },
    }) |c| {
        var want = Buf.init(4096);
        defer want.free();
        for (c.blocks, 0..) |k, i| want.print("{s}{s}", .{ if (i > 0) "\n\n" else "", block[k] });
        if (c.blocks.len > 0 and c.rest.len > 0) want.add("\n\n");
        want.add(c.rest);
        var out = Buf.init(1 << 16);
        defer out.free();
        const sent = try withSkills(c.typed, &out);
        try t.expectEqualStrings(want.items(), sent);
        try t.expectEqualStrings(c.used, skills_used.items());
        var back = Buf.init(1 << 16);
        defer back.free();
        try t.expectEqualStrings(c.back, asTyped(sent, &back));
    }
    var out = Buf.init(1 << 16);
    defer out.free();
    try t.expectError(error.Refused, withSkills("a /tdd b /skill:nope, c", &out));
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
        try t.expectEqualStrings(c[1], try withSkills(c[0], &out));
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
        try t.expectEqualStrings(c, asTyped(exact, &back));
    }
    var back = Buf.init(1 << 16);
    defer back.free();
    try t.expectEqualStrings("/skill:x <skill name=\"y", asTyped("<skill name=\"x" ++ at ++ "\n\n<skill name=\"y", &back));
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
    try t.expectEqual(Kind.builtin, (try expandLine(dir, "/review the parser /tdd", &out, &desc)).?);
    try t.expectEqualStrings("skills used: /tdd", skills_used.items());
    try t.expect(std.mem.startsWith(u8, out.items(), "<skill name=\"tdd\""));
    try t.expect(std.mem.endsWith(u8, out.items(), "Do not change any files.\nthe parser /tdd"));
    try t.expectEqual(null, try expandLine(dir, "/etc/hosts /tdd", &out, &desc));
    try t.expectError(error.Refused, expandLine(dir, "/skill:a/b x", &out, &desc));
    try t.expectEqualStrings("/skill:a/b: no such skill", skill_refusal.items());
}

test "skills in a prompt: painted, offered while typed, and a paste settled" {
    const t = std.testing;
    const names = [_][]const u8{ "tdd", "tidy", "b" };
    var db: [100]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-offered-{d}", .{std.os.linux.getpid()});
    try testSkills(dir, &names);
    defer dropTestSkills(dir, &names);
    var out = Buf.init(4096);
    defer out.free();
    paint(&out, "x /tdd, \xffb /skill:no", 0, "<", ">");
    try t.expectEqualStrings("x \x1b[1m</tdd\x1b[0m>, /b /skill:no", out.items());
    out.reset();
    paint(&out, "x /tdd /b", 4, "<", ">");
    try t.expectEqualStrings("dd \x1b[1m</b\x1b[0m>", out.items());
    const Offer = struct { text: []const u8, n: usize, cursor: ?usize = null };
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
        .{ .text = "go ", .n = 0 },
    }) |c| {
        var found: [skills.capacity]u16 = undefined;
        try t.expectEqual(c.n, skillsStarting(c.text, c.cursor orelse c.text.len, &found).len);
    }
    var pasted = "\xffetc\xffhosts @src\xfftdd \xfftdd, \xffskill:no \xff".*;
    settlePaste(&pasted);
    var edited = "/tdd and /b".*;
    holdAsPasted(&edited, "x \xfftdd");
    try t.expectEqualStrings("\xfftdd and /b", &edited);
    var both = "log /tdd use /tdd".*;
    holdAsPasted(&both, "log \xfftdd use /tdd");
    try t.expectEqualStrings("log /tdd use /tdd", &both);
    try t.expectEqualStrings("/etc/hosts @src/tdd \xfftdd, \xffskill:no /", &pasted);
}

// --- Per-model profiles (AWL_PROFILE) ---

/// What one model gets on top of the shared prompt: a system-prompt suffix and tool descriptions
/// that replace the built-in ones, for every model whose id contains `match` (case ignored; the
/// longest match wins). Each entry is its own A/B on that model, so the table starts empty.
pub const Profile = struct { match: []const u8, suffix: []const u8 = "", tools: []const ToolDesc = &.{} };
pub const ToolDesc = struct { name: []const u8, description: []const u8 };
pub const profiles = [_]Profile{};

/// The profile for `model` in `table`: the entry with the longest `match` found in the id.
pub fn pick(table: []const Profile, model: []const u8) ?*const Profile {
    var best: ?*const Profile = null;
    for (table) |*p| {
        if (p.match.len == 0 or std.ascii.indexOfIgnoreCase(model, p.match) == null) continue;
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
    try std.testing.expect(pick(&profiles, "any-model") == null); // the built-in table is empty
}

test "profiles: a tool's description is replaced and escaped; the rest is untouched" {
    var j = Buf.init(4096);
    defer j.free();
    j.add("x[{\"type\":\"function\",\"function\":{\"name\":\"read\",\"description\":\"Old \\\"one\\\".\",\"parameters\":{}}},{\"type\":\"function\",\"function\":{\"name\":\"bash\",\"description\":\"Run.\",\"parameters\":{}}}]");
    try std.testing.expect(overrideTool(&j, 1, "read", "New \"two\"\nlines."));
    try std.testing.expectEqualStrings("x[{\"type\":\"function\",\"function\":{\"name\":\"read\",\"description\":\"New \\\"two\\\"\\nlines.\",\"parameters\":{}}},{\"type\":\"function\",\"function\":{\"name\":\"bash\",\"description\":\"Run.\",\"parameters\":{}}}]", j.items());
    try std.testing.expect(!overrideTool(&j, 1, "agent", "x"));
}

test "pasted text: long ones become a chip, and the request holds them exactly" {
    const t = std.testing;
    var mem: [8192]u8 = undefined;
    const ten = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10";
    const x1000 = "\u{e9}" ** 1000;
    const cases = [_]struct { paste: []const u8, shown: []const u8 }{
        .{ .paste = "one line", .shown = "fix one line now" },
        .{ .paste = ten, .shown = "fix " ++ ten ++ " now" },
        .{ .paste = ten ++ "\n11", .shown = "fix \xfe[pasted text 1 · 11 lines · 23 characters]\xfd now" },
        .{ .paste = x1000, .shown = "fix " ++ x1000 ++ " now" },
        .{ .paste = x1000 ++ "y", .shown = "fix \xfe[pasted text 1 · 1 line · 1,001 characters]\xfd now" },
    };
    for (cases) |c| {
        var len: usize = 0;
        var cur: usize = 0;
        const line = Line{ .text = &mem, .len = &len, .cur = &cur };
        line.splice(0, 0, "fix  now");
        cur = 4;
        line.splice(4, 4, "\xfe");
        line.splice(5, 5, c.paste);
        cur = 5 + c.paste.len;
        line.settle();
        var out = Buf.init(16 << 10);
        defer out.free();
        const at = folded(mem[0..len], cur, &out);
        try t.expectEqualStrings(c.shown, out.items());
        try t.expectEqualStrings(" now", out.items()[at..]);
        out.reset();
        addShown(&out, mem[0..len]);
        try t.expect(std.mem.startsWith(u8, out.items(), "fix ") and std.mem.endsWith(u8, out.items(), " now"));
        try t.expectEqualStrings(c.paste, out.items()[4 .. out.len - 4]);
    }
}

test "pasted text: a chip opens and closes in place, a file gives its path back" {
    const t = std.testing;
    var mem: [256]u8 = undefined;
    var len: usize = 0;
    var cur: usize = 0;
    const line = Line{ .text = &mem, .len = &len, .cur = &cur };
    line.splice(0, 0, "a \xfel1\nl2\xfd b \xfb/x/my shot.png\xfd c");
    cur = 9;
    var out = Buf.init(4096);
    defer out.free();
    _ = folded(mem[0..len], cur, &out);
    try t.expectEqualStrings("a \xfe[pasted text 1 · 2 lines · 5 characters]\xfd b \xfe[image my shot.png]\xfd c", out.items());
    try t.expect(line.toggle());
    out.reset();
    const at = folded(mem[0..len], cur, &out);
    try t.expectEqualStrings("a \xfe[pasted text 1 · 2 lines · 5 characters]\xfd\n\xfcl1\nl2\xfd\n\xfe[end of pasted text 1]\xfd b \xfe[image my shot.png]\xfd c", out.items());
    try t.expect(std.mem.startsWith(u8, out.items()[at..], "l1\nl2"));
    try t.expect(line.toggle());
    try t.expectEqualStrings("a \xfel1\nl2\xfd b \xfb/x/my shot.png\xfd c", mem[0..len]);
    cur = len;
    try t.expect(line.toggle());
    try t.expectEqualStrings("a \xfel1\nl2\xfd b /x/my shot.png c", mem[0..len]);
    cur = 0;
    line.splice(0, len, "plain");
    try t.expect(!line.toggle());
}

test "pasted text: a skill's name in a chip is text, one typed after it is not" {
    const t = std.testing;
    var db: [100]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-test-chips-{d}", .{std.os.linux.getpid()});
    const names = [_][]const u8{ "tdd", "b" };
    try testSkills(dir, &names);
    defer dropTestSkills(dir, &names);
    var out = Buf.init(16 << 10);
    defer out.free();
    const text = "see \xfe\xfftdd ` x\xfd/b now";
    const sent = try withSkills(text, &out);
    try t.expect(std.mem.startsWith(u8, sent, "<skill name=\"b\""));
    try t.expect(std.mem.endsWith(u8, sent, "</skill>\n\nsee /tdd ` x/b now"));
    try t.expectEqual(1, std.mem.count(u8, sent, "<skill name="));
}

test "a dropped path: what each terminal writes for it" {
    const t = std.testing;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "/tmp/f/with\\ space.txt\n", .want = "/tmp/f/with space.txt|" },
        .{ .in = "/tmp/f/it\\'s\\ \\\"q\\\"\\ \\$x.txt\n/b\n", .want = "/tmp/f/it's \"q\" $x.txt|/b|" },
        .{ .in = "/tmp/f/plain.txt '/tmp/f/it'\\''s \"q\" $x.txt' ", .want = "/tmp/f/plain.txt|/tmp/f/it's \"q\" $x.txt|" },
        .{ .in = "/a 'open", .want = "/a|open|" },
        .{ .in = "  ", .want = "" },
    };
    for (cases) |c| {
        var b: [256]u8 = undefined;
        var got = Buf.init(4096);
        defer got.free();
        var it = Words{ .text = c.in, .buf = &b };
        while (it.next()) |w| got.print("{s}|", .{w});
        try t.expectEqualStrings(c.want, got.items());
    }
}
