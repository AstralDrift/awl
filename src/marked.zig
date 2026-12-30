const std = @import("std");
const Buf = @import("buf.zig").Buf;

const item: u8 = 0xFC;
const at_sign: u8 = 0xFD;
const bang: u8 = 0xFE;
const slash: u8 = 0xFF;
const message_end: u8 = 0;
const first_reserved = item;
const not_utf8: u8 = 0xF8;
const in_file = 0xE0;

pub const blanks: []const u8 = &.{ ' ', '\t', '\n', message_end, item };

const max_lines = 10;
const max_characters = 1000;

pub const Source = enum { typed, pasted };

pub fn enter(text: []u8, source: Source) Text {
    for (text) |*c| {
        if (c.* == message_end or c.* >= first_reserved) {
            c.* = not_utf8;
        } else if (source == .pasted) c.* = switch (c.*) {
            '/' => slash,
            '!' => bang,
            '@' => at_sign,
            else => c.*,
        };
    }
    return .{ .bytes = text };
}

pub fn shown(c: u8) ?[]const u8 {
    return switch (c) {
        slash => "/",
        bang => "!",
        at_sign => "@",
        item => "",
        else => null,
    };
}

pub fn isSlash(c: u8) bool {
    return c == '/' or c == slash;
}

pub fn sourceOf(mark: u8) Source {
    return if (isPastedMark(mark)) .pasted else .typed;
}

pub fn isPastedSlash(c: u8) bool {
    return c == slash;
}

pub fn takes(text: []const u8) bool {
    for (text) |c| if (c == message_end or c >= first_reserved) return false;
    return true;
}

pub fn fromFile(text: []u8) void {
    for (text) |*c| {
        if (c.* >= first_reserved) {
            c.* = not_utf8;
        } else if (c.* >= item - in_file and c.* <= slash - in_file) c.* += in_file;
    }
}

pub const item_in_json = "\\u001c";
pub const in_json_len = item_in_json.len;

pub fn inJson(text: []const u8) ?[]const u8 {
    if (text.len < in_json_len or !std.mem.startsWith(u8, text, "\\u00")) return null;
    const c = std.fmt.parseInt(u8, text[4..in_json_len], 16) catch return null;
    return if (c >= item - in_file and c <= slash - in_file) shown(c + in_file) else null;
}

pub const Text = struct {
    bytes: []const u8,

    pub fn addPlain(self: Text, out: *Buf) void {
        for (self.bytes) |c| {
            if (c == message_end) out.add("\n\n") else if (shown(c)) |as| out.add(as) else out.byte(c);
        }
    }

    pub fn addForFile(self: Text, out: *Buf) void {
        for (self.bytes) |c| switch (c) {
            item - in_file...slash - in_file => out.byte('?'),
            first_reserved...slash => out.byte(c - in_file),
            else => out.byte(c),
        };
    }

    pub fn addEdited(self: Text, new: []const u8, out: *Buf) void {
        if (!self.hasPasted()) return addEntered(new, .typed, out);
        const old = self.bytes;
        const start_of_new = out.len;
        var held = Buf.init(old.len);
        defer held.free();
        var from: usize = 0;
        var at: usize = 0;
        while (std.mem.indexOfScalarPos(u8, old, at, item)) |start| {
            at = after(old, start);
            held.reset();
            (Text{ .bytes = old[start..at] }).addPlain(&held);
            const again = std.mem.indexOfPos(u8, new, from, held.items()) orelse
                if (isBlank(old[at..])) endWithout(new[from..], held.items(), from) orelse continue else continue;
            addEntered(new[from..again], .pasted, out);
            out.byte(item);
            addEntered(held.items(), .pasted, out);
            out.byte(item);
            from = @min(again + held.len, new.len);
        }
        addEntered(new[from..], .pasted, out);
        const word = old[0 .. std.mem.indexOfAny(u8, old, blanks) orelse old.len];
        if (word.len == 0 or isPastedMark(word[0]) or !sameWord(word, new) or holdsPasted(old, word)) return;
        const first = &out.items()[start_of_new];
        if (first.* != item) first.* = word[0];
    }

    pub fn hasItem(self: Text) bool {
        return std.mem.indexOfScalar(u8, self.bytes, item) != null;
    }

    pub fn addFolded(self: Text, cursor: usize, out: *Buf) usize {
        const text = self.bytes;
        var at: ?usize = null;
        var from: usize = 0;
        var number: usize = 1;
        while (std.mem.indexOfScalarPos(u8, text, from, item)) |start| {
            if (cursor <= start and at == null) at = out.len + cursor - from;
            out.add(text[from..start]);
            const close = std.mem.indexOfScalarPos(u8, text, start + 1, item) orelse text.len;
            const open = cursor > start and cursor <= close;
            const held = text[start + 1 .. if (open) cursor else close];
            if (!open or isLong(held)) {
                addLabel(held, number, out);
                number += 1;
            } else out.add(held);
            from = if (open) cursor else @min(close + 1, text.len);
        }
        out.add(text[from..]);
        return at orelse out.len - (text.len - cursor);
    }

    pub fn hasPasted(self: Text) bool {
        return std.mem.indexOfAny(u8, self.bytes, &.{ item, at_sign, bang, slash }) != null;
    }

    pub fn isPlain(self: Text) bool {
        return !self.hasPasted() and std.mem.indexOfScalar(u8, self.bytes, message_end) == null;
    }

    pub fn messages(self: Text) std.mem.SplitIterator(u8, .scalar) {
        return std.mem.splitScalar(u8, self.bytes, message_end);
    }
};

pub fn addMessage(joined: *Buf, message: Text) void {
    if (joined.len > 0) joined.byte(message_end);
    joined.add(message.bytes);
}

fn isPastedMark(c: u8) bool {
    return c >= at_sign;
}

fn sameWord(word: []const u8, text: []const u8) bool {
    if (word.len > text.len) return false;
    for (word, text[0..word.len]) |x, y| if (!std.mem.eql(u8, shown(x) orelse &.{x}, shown(y) orelse &.{y})) return false;
    return word.len == text.len or std.mem.indexOfScalar(u8, blanks, text[word.len]) != null;
}

fn holdsPasted(text: []const u8, word: []const u8) bool {
    for (text, 0..) |c, i| if (isPastedMark(c) and sameWord(word, text[i..])) return true;
    return false;
}

fn isBlank(text: []const u8) bool {
    return std.mem.indexOfNone(u8, text, " \n") == null;
}

fn endWithout(new: []const u8, held: []const u8, from: usize) ?usize {
    const left = std.mem.trimEnd(u8, held, " \n");
    return if (left.len > 0 and std.mem.endsWith(u8, new, left)) from + new.len - left.len else null;
}

fn addEntered(text: []const u8, source: Source, out: *Buf) void {
    const from = out.len;
    out.add(text);
    _ = enter(out.items()[from..], source);
}

const Size = struct { lines: usize, characters: usize };

fn sizeOf(text: []const u8) Size {
    const wide = 64;
    const V = @Vector(wide, u8);
    var breaks: usize = 0;
    var inside: usize = 0;
    var i: usize = 0;
    while (i + wide <= text.len) : (i += wide) {
        const v: V = text[i..][0..wide].*;
        breaks += @popCount(@as(u64, @bitCast(v == @as(V, @splat('\n')))));
        inside += @popCount(@as(u64, @bitCast(v & @as(V, @splat(0xC0)) == @as(V, @splat(0x80)))));
    }
    for (text[i..]) |c| {
        breaks += @intFromBool(c == '\n');
        inside += @intFromBool(c & 0xC0 == 0x80);
    }
    return .{ .lines = breaks + @intFromBool(!std.mem.endsWith(u8, text, "\n")), .characters = text.len - inside };
}

fn isLong(text: []const u8) bool {
    const size = sizeOf(text);
    return size.lines > max_lines or size.characters > max_characters;
}

fn addCount(out: *Buf, n: usize, what: []const u8) void {
    var b: [32]u8 = undefined;
    const digits = std.fmt.bufPrint(&b, "{d}", .{n}) catch unreachable;
    for (digits, 0..) |c, i| {
        if (i > 0 and (digits.len - i) % 3 == 0) out.byte(',');
        out.byte(c);
    }
    out.print(" {s}{s}", .{ what, if (n == 1) "" else "s" });
}

fn addLabel(text: []const u8, number: usize, out: *Buf) void {
    out.print("[pasted text {d} · ", .{number});
    addSize(text, out);
    out.byte(']');
}

pub fn addSize(text: []const u8, out: *Buf) void {
    const size = sizeOf(text);
    addCount(out, size.lines, "line");
    out.add(" · ");
    addCount(out, size.characters, "character");
}

pub fn before(text: []const u8, i: usize) usize {
    if (i > 0 and text[i - 1] == item) return std.mem.lastIndexOfScalar(u8, text[0 .. i - 1], item) orelse i - 1;
    var j = i -| 1;
    while (j > 0 and (text[j] & 0xC0) == 0x80) j -= 1;
    return j;
}

pub fn after(text: []const u8, i: usize) usize {
    if (i >= text.len) return text.len;
    if (text[i] == item) return if (std.mem.indexOfScalarPos(u8, text, i + 1, item)) |end| end + 1 else text.len;
    var j = i + 1;
    while (j < text.len and (text[j] & 0xC0) == 0x80) j += 1;
    return j;
}

pub fn wordStart(text: []const u8, cursor: usize) usize {
    var s = cursor;
    while (s > 0 and std.mem.indexOfScalar(u8, " \n", text[s - 1]) == null and text[s - 1] != item) s -= 1;
    return s;
}

pub const Opened = struct {
    at: usize = 0,
    len: usize = 0,
    hash: u64 = 0,
};

pub const Line = struct {
    text: []u8,
    len: *usize,
    cur: *usize,
    opened: *Opened,

    fn all(self: Line) []u8 {
        return self.text[0..self.len.*];
    }

    pub fn put(self: Line, s: []const u8, source: Source) bool {
        const from = self.cur.*;
        if (!self.splice(s)) return false;
        _ = enter(self.text[from..self.cur.*], source);
        return true;
    }

    fn splice(self: Line, s: []const u8) bool {
        const cur = self.cur.*;
        const len = self.len.*;
        if (s.len > self.text.len - len) return false;
        @memmove(self.text[cur + s.len .. len + s.len], self.text[cur..len]);
        @memcpy(self.text[cur..][0..s.len], s);
        self.len.* += s.len;
        self.cur.* += s.len;
        if (cur <= self.opened.at) self.opened.at += s.len;
        return true;
    }

    pub fn cut(self: Line, a: usize, b: usize) void {
        const len = self.len.*;
        @memmove(self.text[a .. len - (b - a)], self.text[b..len]);
        self.len.* -= b - a;
        self.cur.* = a;
        if (b <= self.opened.at) self.opened.at -= b - a else if (a < self.opened.at) self.opened.* = .{};
    }

    pub fn startPaste(self: Line) bool {
        return self.splice(&.{item});
    }

    pub fn pasteAt(self: Line) usize {
        return std.mem.lastIndexOfScalar(u8, self.text[0..self.cur.*], item) orelse self.cur.*;
    }

    pub fn endPaste(self: Line) void {
        const start = self.pasteAt();
        const end = self.cur.*;
        if (start == end or (isLong(self.text[start + 1 .. end]) and self.splice(&.{item}))) return;
        self.cut(start, start + 1);
        self.cur.* = end - 1;
    }

    pub fn itemBeside(self: Line) ?[2]usize {
        const cur = self.cur.*;
        if (cur > 0 and self.text[cur - 1] == item) return .{ before(self.all(), cur), cur };
        if (cur < self.len.* and self.text[cur] == item) return .{ cur, after(self.all(), cur) };
        return null;
    }

    pub fn openItem(self: Line) bool {
        const at = self.itemBeside() orelse return false;
        self.cut(at[1] - 1, at[1]);
        self.cut(at[0], at[0] + 1);
        self.cur.* = at[1] - 2;
        const held = self.text[at[0]..self.cur.*];
        self.opened.* = .{ .at = at[0], .len = held.len, .hash = std.hash.Wyhash.hash(0, held) };
        return true;
    }

    pub fn canClose(self: Line) bool {
        const o = self.opened.*;
        const cur = self.cur.*;
        if (o.len == 0 or cur < o.at or cur > o.at + o.len or o.at + o.len > self.len.* or self.text.len - self.len.* < 2) return false;
        if (cur == o.at and wordStart(self.all(), cur) != cur) return false;
        return std.hash.Wyhash.hash(0, self.text[o.at..][0..o.len]) == o.hash;
    }

    pub fn closeItem(self: Line) bool {
        if (!self.canClose()) return false;
        const o = self.opened.*;
        self.cur.* = o.at + o.len;
        _ = self.splice(&.{item});
        self.cur.* = o.at;
        _ = self.splice(&.{item});
        self.cur.* = o.at + o.len + 2;
        self.opened.* = .{};
        return true;
    }

    pub fn toggleItem(self: Line) bool {
        return self.closeItem() or self.openItem();
    }
};

test "marked: pasted slashes come out as slashes, and the marks' own bytes never come in" {
    const t = std.testing;
    var out = Buf.init(4096);
    defer out.free();
    var typed = "a/b \xff\x00 ".*;
    var pasted = "/c \xff".*;
    var joined = Buf.init(4096);
    defer joined.free();
    addMessage(&joined, enter(&typed, .typed));
    try t.expect((Text{ .bytes = joined.items() }).isPlain());
    addMessage(&joined, enter(&pasted, .pasted));
    const both = Text{ .bytes = joined.items() };
    try t.expect(both.hasPasted() and !both.isPlain());
    both.addPlain(&out);
    try t.expectEqualStrings("a/b \xf8\xf8 \n\n/c \xf8", out.items());
    var it = both.messages();
    try t.expectEqualStrings(&typed, it.next().?);
    const last = Text{ .bytes = it.next().? };
    try t.expect(it.next() == null and isPastedSlash(last.bytes[0]));
}

const TestLine = struct {
    mem: [8192]u8 = undefined,
    len: usize = 0,
    cur: usize = 0,
    opened: Opened = .{},

    fn line(self: *TestLine) Line {
        return .{ .text = &self.mem, .len = &self.len, .cur = &self.cur, .opened = &self.opened };
    }

    fn paste(self: *TestLine, text: []const u8) !void {
        try std.testing.expect(self.line().startPaste());
        for (text) |c| try std.testing.expect(self.line().put(&.{c}, .pasted));
        self.line().endPaste();
    }

    fn expect(self: *TestLine, folded: []const u8, plain: []const u8) !void {
        var out = Buf.init(16384);
        defer out.free();
        const text = Text{ .bytes = self.line().all() };
        const cursor = text.addFolded(self.cur, &out);
        var both = Buf.init(16384);
        defer both.free();
        (Text{ .bytes = out.items()[0..cursor] }).addPlain(&both);
        both.byte('|');
        (Text{ .bytes = out.items()[cursor..] }).addPlain(&both);
        try std.testing.expectEqualStrings(folded, both.items());
        out.reset();
        text.addPlain(&out);
        try std.testing.expectEqualStrings(plain, out.items());
    }
};

test "a long paste is one item: the cursor steps over it, one cut removes it, and its text is what was pasted" {
    const t = std.testing;
    const log = "/bg @x !y\n" ** 11;
    var a: TestLine = .{};
    try t.expect(a.line().put("see  now", .typed));
    a.cur = 4;
    try a.paste(log);
    const label = "[pasted text 1 · 11 lines · 110 characters]";
    try a.expect("see " ++ label ++ "| now", "see " ++ log ++ " now");
    a.cur = before(a.line().all(), a.cur);
    try a.expect("see |" ++ label ++ " now", "see " ++ log ++ " now");
    try t.expectEqual(a.len - 4, after(a.line().all(), a.cur));
    try a.paste("\u{4e16}" ** 1001);
    try a.expect("see [pasted text 1 · 1 line · 1,001 characters]|[pasted text 2 · 11 lines · 110 characters] now", "see " ++ "\u{4e16}" ** 1001 ++ log ++ " now");
    a.line().cut(before(a.line().all(), a.cur), a.cur);
    try a.expect("see |" ++ label ++ " now", "see " ++ log ++ " now");
    try t.expect(a.line().openItem() and !a.line().openItem());
    try a.expect("see " ++ log ++ "| now", "see " ++ log ++ " now");
    for (a.line().all()) |c| try t.expect(c != '/' and c != '!' and c != '@' and c != item);
}

test "an opened item closes again from anywhere in it, also after changes around it, but not once its text changed" {
    const t = std.testing;
    const log = "/bg @x !y\n" ** 11;
    const label = "[pasted text 1 · 11 lines · 110 characters]";
    var a: TestLine = .{};
    try t.expect(a.line().put("see  now", .typed));
    a.cur = 4;
    try a.paste(log);
    const as_pasted = a;
    try t.expect(!a.line().canClose() and a.line().toggleItem() and a.line().canClose());
    try t.expect(a.line().toggleItem());
    try t.expectEqualStrings(as_pasted.mem[0..as_pasted.len], a.line().all());
    try a.expect("see " ++ label ++ "| now", "see " ++ log ++ " now");

    try t.expect(a.line().toggleItem());
    a.cur = 0;
    try t.expect(!a.line().canClose() and a.line().put("Please ", .typed));
    a.line().cut(0, 2);
    a.cur = a.opened.at + 50;
    try t.expect(a.line().toggleItem());
    try a.expect("ease see " ++ label ++ "| now", "ease see " ++ log ++ " now");

    try t.expect(a.line().toggleItem());
    try t.expect(a.line().put("x", .typed) and !a.line().canClose());
    a.line().cut(a.cur - 1, a.cur);
    try t.expect(a.line().canClose());
    a.cur = a.opened.at;
    try t.expect(a.line().canClose() and a.line().put("@src", .typed) and !a.line().canClose());

    a.cur = a.opened.at + 5;
    try t.expect(a.line().canClose() and a.line().put("z", .typed) and !a.line().canClose());
    a.line().cut(a.cur - 1, a.cur);
    try t.expect(a.line().canClose());
    a.line().cut(a.opened.at - 1, a.opened.at + 1);
    try t.expect(!a.line().canClose() and !a.line().toggleItem());
}

test "an opened item does not close where its marks have no room, or in another text" {
    const t = std.testing;
    var a: TestLine = .{};
    try a.paste("x" ** 1001);
    try t.expect(a.line().toggleItem());
    const o = a.opened;
    try t.expect(a.line().put("y" ** (a.mem.len - 1002), .typed));
    a.cur = 9;
    try t.expect(!a.line().toggleItem());
    a.line().cut(a.len - 1, a.len);
    a.cur = 9;
    try t.expect(a.line().toggleItem());
    a = .{ .opened = o };
    try t.expect(!a.line().canClose() and a.line().put("z" ** 1001, .typed) and !a.line().canClose());
}

test "a short paste stays text, and one still arriving is an item once it is long" {
    const ten = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10";
    var a: TestLine = .{};
    try a.paste(ten);
    try a.expect(ten ++ "|", ten);
    a.cur = 0;
    try a.paste("x" ** 1000);
    try a.expect("x" ** 1000 ++ "|" ++ ten, "x" ** 1000 ++ ten);
    try std.testing.expect(a.line().startPaste());
    try std.testing.expect(a.line().put("ab", .pasted));
    try a.expect("x" ** 1000 ++ "ab|" ++ ten, "x" ** 1000 ++ "ab" ++ ten);
    try std.testing.expect(a.line().put("\n" ** 11, .pasted));
    try a.expect("x" ** 1000 ++ "[pasted text 1 · 11 lines · 13 characters]|" ++ ten, "x" ** 1000 ++ "ab" ++ "\n" ** 11 ++ ten);
}

test "a paste that fills the line stays text, and a mark with no other end breaks nothing" {
    const t = std.testing;
    var a: TestLine = .{};
    try t.expect(a.line().startPaste());
    try t.expect(a.line().put("x" ** (a.mem.len - 1), .pasted));
    try t.expect(!a.line().put("y", .pasted));
    a.line().endPaste();
    try t.expectEqual(a.mem.len - 1, a.len);
    try t.expectEqual(null, std.mem.indexOfScalar(u8, a.line().all(), item));
    a = .{};
    try t.expect(a.line().put("ab", .typed) and a.line().startPaste() and a.line().put("cd", .typed));
    a.cur = 1;
    try a.expect("a|b[pasted text 1 · 1 line · 2 characters]", "abcd");
    try t.expectEqual(5, after(a.line().all(), 2));
    try t.expectEqual(2, before(a.line().all(), 3));
}

test "the history file keeps what was pasted, with no byte that is not text" {
    const t = std.testing;
    var a: TestLine = .{};
    try t.expect(a.line().put("/bg \x1c", .typed));
    try a.paste("/a !b @c\n" ** 11);
    var file = Buf.init(4096);
    defer file.free();
    (Text{ .bytes = a.line().all() }).addForFile(&file);
    for (file.items()) |c| try t.expect(c < 0x80);
    fromFile(file.items());
    a.mem[4] = '?';
    try t.expectEqualStrings(a.line().all(), file.items());
}

test "sizeOf: lines and characters, long texts as short ones" {
    const t = std.testing;
    try t.expectEqual(Size{ .lines = 84, .characters = 84 * 6 }, sizeOf("caf\u{e9}s\n" ** 84));
    try t.expectEqual(Size{ .lines = 1, .characters = 3 }, sizeOf("a\u{1f600}b"));
}

test "a text back from the editor: a pasted copy of the first word does not count as typed, and an item keeps its line end" {
    const t = std.testing;
    const log = "x the log\n" ** 11;
    const Case = struct { typed: []const u8, pasted: []const u8, new: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .typed = "fix ", .pasted = log ++ "z", .new = "fix the log\n" ++ log[10..] ++ "z", .want = "fi\xfc" ++ log ++ "z\xfc" },
        .{ .typed = "see ", .pasted = log, .new = "SEE " ++ log[0 .. log.len - 1], .want = "SEE \xfc" ++ log ++ "\xfc" },
        .{ .typed = "see ", .pasted = log, .new = "other", .want = "other" },
        .{ .typed = "!ls ", .pasted = "!ls x", .new = "!ls x", .want = "\xfels x" },
        .{ .typed = "!!ls ", .pasted = "!ls x", .new = "!ls x", .want = "\xfels x" },
        .{ .typed = "!ls ", .pasted = "a!b", .new = "!ls a!", .want = "!ls a\xfe" },
    }) |c| {
        var a: TestLine = .{};
        try t.expect(a.line().put(c.typed, .typed));
        try a.paste(c.pasted);
        var out = Buf.init(4096);
        defer out.free();
        (Text{ .bytes = a.line().all() }).addEdited(c.new, &out);
        try t.expectEqualStrings(c.want, out.items());
    }
}

test "a text back from the editor: an item that is still whole stays one, the first word stays typed, the rest is pasted" {
    const t = std.testing;
    const log = "a/b\n" ** 11;
    var a: TestLine = .{};
    try t.expect(a.line().put("/bg do ", .typed));
    try a.paste(log);
    for ([_][2][]const u8{
        .{ "/bg do it: " ++ log ++ " /x", "/bg do it: \xfc" ++ "a\xffb\n" ** 11 ++ "\xfc \xffx" },
        .{ "/bg do it: " ++ log[4..], "/bg do it: " ++ "a\xffb\n" ** 10 },
        .{ "/bgx", "\xffbgx" },
        .{ "", "" },
    }) |c| {
        var out = Buf.init(4096);
        defer out.free();
        (Text{ .bytes = a.line().all() }).addEdited(c[0], &out);
        try t.expectEqualStrings(c[1], out.items());
    }
}
