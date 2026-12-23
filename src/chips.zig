const std = @import("std");
const Buf = @import("buf.zig").Buf;
const fit = @import("fit.zig");
const prompts = @import("prompts.zig");

pub const chip_file: u8 = 0xFC;
pub const chip_paste: u8 = 0xFD;
pub const chip_end: u8 = 0xFE;
const starts = [_]u8{ chip_file, chip_paste };

pub const max_lines = 10;
pub const max_bytes = 1000;

pub fn isStart(c: u8) bool {
    return c == chip_file or c == chip_paste;
}

pub fn endOf(text: []const u8, start: usize) usize {
    return if (std.mem.indexOfScalarPos(u8, text, start, chip_end)) |i| i + 1 else text.len;
}

fn startOf(text: []const u8, end: usize) usize {
    return std.mem.lastIndexOfAny(u8, text[0..end], &starts) orelse end - 1;
}

pub const Chip = struct {
    start: usize,
    end: usize,
    file: bool,

    pub fn held(self: Chip, text: []const u8) []const u8 {
        return text[self.start + 1 .. self.end - 1];
    }
};

pub const Chips = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(self: *Chips) ?Chip {
        const start = std.mem.indexOfAnyPos(u8, self.text, self.at, &starts) orelse return null;
        self.at = endOf(self.text, start);
        return .{ .start = start, .end = self.at, .file = self.text[start] == chip_file };
    }
};

pub fn isOneLine(text: []const u8) bool {
    var at: usize = 0;
    var it = Chips{ .text = text };
    while (it.next()) |c| {
        if (std.mem.indexOfScalar(u8, text[at..c.start], '\n') != null) return false;
        at = c.end;
    }
    return std.mem.indexOfScalar(u8, text[at..], '\n') == null;
}

pub fn count(text: []const u8, file: bool) usize {
    var n: usize = 0;
    var it = Chips{ .text = text };
    while (it.next()) |c| n += @intFromBool(c.file == file);
    return n;
}

pub fn isLong(text: []const u8) bool {
    return text.len > max_bytes or lineCount(text) > max_lines;
}

fn lineCount(text: []const u8) usize {
    return std.mem.countScalar(u8, text, '\n') + @intFromBool(!std.mem.endsWith(u8, text, "\n"));
}

pub fn addSize(out: *Buf, bytes: usize) void {
    if (bytes < 1000) return out.print("{d} B", .{bytes});
    const mega = bytes >= 1_000_000;
    const tenths = bytes / @as(usize, if (mega) 100_000 else 100);
    out.print("{d}.{d} {s}", .{ tenths / 10, tenths % 10, if (mega) "MB" else "KB" });
}

fn addLines(out: *Buf, text: []const u8) void {
    const lines = lineCount(text);
    out.print("{d} line{s}", .{ lines, if (lines == 1) "" else "s" });
}

pub fn addMeasure(out: *Buf, text: []const u8) void {
    addLines(out, text);
    out.add(" · ");
    addSize(out, text.len);
}

pub fn isImagePath(path: []const u8) bool {
    for ([_][]const u8{ ".png", ".jpg", ".jpeg", ".webp", ".gif" }) |e| {
        if (path.len > e.len and std.ascii.endsWithIgnoreCase(path, e)) return true;
    }
    return false;
}

fn addLabel(out: *Buf, held: []const u8, number: ?usize, width: usize) void {
    const from = out.len;
    if (number) |n| {
        var size = Buf.init(64);
        defer size.free();
        addMeasure(&size, held);
        out.print("[paste {d}", .{n});
        if (fit.cols(out.items()[from..]) + fit.cols(size.items()) + " · ]".len - 1 > width) {
            size.reset();
            addLines(&size, held);
        }
        const room = @min(width -| (fit.cols(out.items()[from..]) + fit.cols(size.items()) + ": ".len + " · ]".len), 30);
        var head: [200]u8 = undefined;
        const words = std.mem.trim(u8, held[0..@min(held.len, 4000)], " \t\n");
        const k = @min(words.len, head.len);
        @memcpy(head[0..k], words[0..k]);
        if (room >= 8 and k > 0) out.print(": {s}", .{fit.row(prompts.plain(head[0..k]), room)});
        out.print(" · {s}]", .{size.items()});
    } else {
        out.add(if (isImagePath(held)) "[image " else "[file ");
        out.print("{s}]", .{fit.row(std.fs.path.basename(held), @max(width -| "[image ]".len, 8))});
    }
    std.mem.replaceScalar(u8, out.items()[from..], '/', prompts.pasted_slash);
}

pub fn folded(text: []const u8, cur: usize, width: usize, out: *Buf) usize {
    var at: ?usize = null;
    var i: usize = 0;
    var pastes: usize = 0;
    var it = Chips{ .text = text };
    while (it.next()) |c| {
        if (cur <= c.start and at == null) at = out.len + cur - i;
        out.add(text[i..c.start]);
        out.byte(text[c.start]);
        pastes += @intFromBool(!c.file);
        addLabel(out, c.held(text), if (c.file) null else pastes, width);
        out.byte(chip_end);
        i = c.end;
    }
    out.add(text[i..]);
    return at orelse out.len - (text.len - cur);
}

pub const Undo = struct {
    const Edit = struct { at: usize, cut: usize, put: usize, cur: usize, step: usize };

    edits: [256]Edit = undefined,
    n: usize = 0,
    cut: Buf = Buf.init(32 << 20),
    step: usize = 0,
    last: u8 = 0,

    pub fn key(self: *Undo, c: u8) void {
        const goes_on = c >= ' ' and c != 127 and self.last >= ' ' and self.last != 127 and (c == ' ' or self.last != ' ');
        if (!goes_on) self.step += 1;
        self.last = c;
    }

    pub fn forget(self: *Undo) void {
        self.drop(self.n);
    }

    fn drop(self: *Undo, k: usize) void {
        var bytes: usize = 0;
        for (self.edits[0..k]) |e| bytes += e.cut;
        const kept = self.cut.items()[bytes..];
        @memmove(self.cut.items()[0..kept.len], kept);
        self.cut.truncate(kept.len);
        @memmove(self.edits[0 .. self.n - k], self.edits[k..self.n]);
        self.n -= k;
    }

    fn record(self: *Undo, at: usize, cut: []const u8, put: usize, cur: usize) void {
        if (self.n > 0) {
            const last = &self.edits[self.n - 1];
            if (last.step == self.step and cut.len == 0 and at == last.at + last.put) {
                last.put += put;
                return;
            }
        }
        if (self.cut.cap - self.cut.len < cut.len) self.forget();
        if (self.n == self.edits.len) self.drop(self.n / 2);
        self.edits[self.n] = .{ .at = at, .cut = cut.len, .put = put, .cur = cur, .step = self.step };
        self.n += 1;
        self.cut.add(cut);
    }
};

pub const Line = struct {
    text: []u8,
    len: *usize,
    cur: *usize,
    undo: *Undo,

    pub fn all(self: Line) []u8 {
        return self.text[0..self.len.*];
    }

    fn move(self: Line, a: usize, b: usize, with: []const u8) void {
        const tail = self.len.* - b;
        @memmove(self.text[a + with.len ..][0..tail], self.text[b..][0..tail]);
        @memcpy(self.text[a..][0..with.len], with);
        self.len.* = a + with.len + tail;
        self.cur.* = a + with.len;
    }

    pub fn room(self: Line) usize {
        return self.text.len - self.len.*;
    }

    pub fn splice(self: Line, a: usize, b: usize, with: []const u8) bool {
        if (with.len > self.room() + (b - a)) return false;
        if (a == b and with.len == 0) return true;
        self.undo.record(a, self.text[a..b], with.len, self.cur.*);
        self.move(a, b, with);
        return true;
    }

    pub fn insert(self: Line, s: []const u8) bool {
        return self.splice(self.cur.*, self.cur.*, s);
    }

    pub fn takeBack(self: Line) bool {
        const u = self.undo;
        if (u.n == 0) return false;
        const step = u.edits[u.n - 1].step;
        while (u.n > 0 and u.edits[u.n - 1].step == step) {
            u.n -= 1;
            const e = u.edits[u.n];
            const from = u.cut.len - e.cut;
            self.move(e.at, e.at + e.put, u.cut.items()[from..]);
            self.cur.* = e.cur;
            u.cut.truncate(from);
        }
        return true;
    }

    pub fn paste(self: Line, text: []u8) usize {
        const long = isLong(text);
        const marks = @as(usize, @intFromBool(long)) * 2;
        var n = @min(text.len, self.room() -| marks);
        while (n < text.len and n > 0 and (text[n] & 0xC0) == 0x80) n -= 1;
        if (n == 0) return text.len;
        std.mem.replaceScalar(u8, text[0..n], '/', prompts.pasted_slash);
        const fits = (!long or self.insert(&.{chip_paste})) and self.insert(text[0..n]) and (!long or self.insert(&.{chip_end}));
        std.debug.assert(fits);
        prompts.settlePaste(self.all());
        return text.len - n;
    }

    pub fn chip(self: Line) ?Chip {
        var found: ?Chip = null;
        var it = Chips{ .text = self.all() };
        while (it.next()) |c| {
            if (found != null and c.end > self.cur.*) break;
            found = c;
        }
        return found;
    }

    pub fn unfold(self: Line, c: Chip) void {
        const done = self.splice(c.end - 1, c.end, "") and self.splice(c.start, c.start + 1, "");
        std.debug.assert(done);
        self.cur.* = c.start;
    }

    pub fn prev(self: Line, i: usize) usize {
        if (i > 0 and self.text[i - 1] == chip_end) return startOf(self.text, i);
        var j = i -| 1;
        while (j > 0 and (self.text[j] & 0xC0) == 0x80) j -= 1;
        return j;
    }

    pub fn next(self: Line, i: usize) usize {
        if (i >= self.len.*) return self.len.*;
        if (isStart(self.text[i])) return endOf(self.all(), i);
        var j = i + 1;
        while (j < self.len.* and (self.text[j] & 0xC0) == 0x80) j += 1;
        return j;
    }

    pub fn back(self: Line) void {
        const end = self.cur.*;
        var s = self.prev(end);
        if (end > 1 and self.text[s] == ' ' and self.text[s - 1] == chip_end) {
            const start = startOf(self.text, s);
            if (self.text[start] == chip_file) s = start;
        }
        _ = self.splice(s, end, "");
    }
};

pub const Paths = struct {
    text: []const u8,
    buf: []u8,
    at: usize = 0,

    pub fn next(self: *Paths) ?[]const u8 {
        while (self.at < self.text.len and std.ascii.isWhitespace(self.text[self.at])) self.at += 1;
        if (self.at == self.text.len) return null;
        var n: usize = 0;
        var quote: u8 = 0;
        while (self.at < self.text.len) : (self.at += 1) {
            var c = self.text[self.at];
            if (quote == 0 and std.ascii.isWhitespace(c)) break;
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
            if (n == self.buf.len) return "";
            self.buf[n] = c;
            n += 1;
        }
        const word = self.buf[0..n];
        const scheme = "file://";
        return if (std.mem.startsWith(u8, word, scheme)) std.Uri.percentDecodeInPlace(word[scheme.len..]) else word;
    }
};

const TestLine = struct {
    mem: [16 << 10]u8 = undefined,
    len: usize = 0,
    cur: usize = 0,
    undo: Undo = .{},

    fn line(self: *TestLine) Line {
        return .{ .text = &self.mem, .len = &self.len, .cur = &self.cur, .undo = &self.undo };
    }

    fn paste(self: *TestLine, text: []const u8) !void {
        var copy: [16 << 10]u8 = undefined;
        @memcpy(copy[0..text.len], text);
        self.undo.key(27);
        try std.testing.expectEqual(0, self.line().paste(copy[0..text.len]));
    }

    fn type_(self: *TestLine, text: []const u8) !void {
        for (text) |c| {
            self.undo.key(c);
            try std.testing.expect(self.line().insert(&.{c}));
        }
    }

    fn shows(self: *TestLine, width: usize, want: []const u8) !void {
        var out = Buf.init(64 << 10);
        defer out.free();
        const at = folded(self.line().all(), self.cur, width, &out);
        out.truncate(at + prompts.plain(out.items()[at..]).len);
        const head = prompts.plain(out.items()[0..at]);
        var both = Buf.init(64 << 10);
        defer both.free();
        both.print("{s}|{s}", .{ head, out.items()[at..] });
        try std.testing.expectEqualStrings(want, both.items());
    }

    fn sends(self: *TestLine, want: []const u8) !void {
        var out = Buf.init(64 << 10);
        defer out.free();
        prompts.addShown(&out, self.line().all());
        try std.testing.expectEqualStrings(want, out.items());
    }
};

test "a long paste is one item, and what is sent is the text itself" {
    const ten = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10";
    const wide = "\u{4e16}" ** 333;
    const cases = [_]struct { text: []const u8, shown: []const u8 }{
        .{ .text = "one line", .shown = "fix one line| now" },
        .{ .text = ten, .shown = "fix " ++ ten ++ "| now" },
        .{ .text = ten ++ "\n", .shown = "fix " ++ ten ++ "\n| now" },
        .{ .text = ten ++ "\n11", .shown = "fix [paste 1: 1 2 3 4 5 6 7 8 9 10 11 · 11 lines · 23 B]| now" },
        .{ .text = wide ++ "x", .shown = "fix " ++ wide ++ "x| now" },
        .{ .text = wide ++ "xy", .shown = "fix [paste 1: " ++ "\u{4e16}" ** 14 ++ "… · 1 line · 1.0 KB]| now" },
        .{ .text = "/a/b \x1b" ** 200 ++ "`", .shown = "fix [paste 1: /a/b  /a/b  /a/b  /a/b  /a/b … · 1 line · 1.2 KB]| now" },
    };
    for (cases) |c| {
        var t: TestLine = .{};
        defer t.undo.cut.free();
        try t.type_("fix  now");
        t.cur = 4;
        try t.paste(c.text);
        try std.testing.expectEqual(isLong(c.text), t.line().chip() != null);
        try t.shows(77, c.shown);
        var want = Buf.init(16 << 10);
        defer want.free();
        want.print("fix {s} now", .{c.text});
        try t.sends(want.items());
    }
}

test "a chip's label keeps its size in a narrow window" {
    var t: TestLine = .{};
    defer t.undo.cut.free();
    try t.paste("log line 00 of the build\n" ** 84);
    try std.testing.expectEqual(84, lineCount(t.line().chip().?.held(t.line().all())));
    try t.shows(77, "[paste 1: log line 00 of the build log … · 84 lines · 2.1 KB]|");
    try t.shows(41, "[paste 1: log line… · 84 lines · 2.1 KB]|");
    try t.shows(29, "[paste 1 · 84 lines · 2.1 KB]|");
    try t.shows(27, "[paste 1 · 84 lines]|");
}

test "several chips: each goes with one key, and undo brings it back" {
    var t: TestLine = .{};
    defer t.undo.cut.free();
    const l = t.line();
    const a = "a\n" ** 11;
    const b = "b\n" ** 12;
    try t.type_("see ");
    try t.paste(a);
    try t.type_(" and ");
    try t.paste(b);
    const both = "see [paste 1: a a a a a a a a a a a · 11 lines · 22 B] and [paste 2: b b b b b b b b b b b b · 12 lines · 24 B]|";
    try t.shows(77, both);
    t.undo.key(127);
    l.back();
    try t.shows(77, "see [paste 1: a a a a a a a a a a a · 11 lines · 22 B] and |");
    t.cur = 4;
    t.undo.key(4);
    try std.testing.expect(l.splice(4, l.next(4), ""));
    try t.shows(77, "see | and ");
    try std.testing.expect(l.takeBack());
    try t.shows(77, "see |[paste 1: a a a a a a a a a a a · 11 lines · 22 B] and ");
    try std.testing.expect(l.takeBack());
    try t.shows(77, both);
    try t.sends("see " ++ a ++ " and " ++ b);
    try std.testing.expect(isOneLine(l.all()));
    try std.testing.expect(!isOneLine("\xfda\xfe \n") and !isOneLine("\n\xfda\xfe"));
    t.undo.key(9);
    l.unfold(l.chip().?);
    try t.shows(77, "see [paste 1: a a a a a a a a a a a · 11 lines · 22 B] and |" ++ b);
    try std.testing.expect(l.takeBack());
    try t.shows(77, both);
    for (0..5) |_| try std.testing.expect(l.takeBack());
    try std.testing.expect(!l.takeBack());
    try t.shows(77, "|");
}

test "undo: a word at a time, and the oldest edits go first" {
    var t: TestLine = .{};
    defer t.undo.cut.free();
    try t.type_("one two");
    try std.testing.expect(t.line().takeBack());
    try t.shows(77, "one |");
    for (0..1000) |_| {
        t.undo.key('x');
        try std.testing.expect(t.line().insert("x"));
        t.undo.key(127);
        t.line().back();
    }
    try std.testing.expect(t.undo.n <= t.undo.edits.len);
    while (t.line().takeBack()) {}
    try std.testing.expect(std.mem.startsWith(u8, t.line().all(), "one "));
}

test "a file's chip goes with the space after it, and unfolds to its path" {
    var t: TestLine = .{};
    defer t.undo.cut.free();
    const l = t.line();
    try t.type_("read ");
    t.undo.step += 1;
    try std.testing.expect(l.insert("\xfc/tmp/my shot.PNG\xfe \xfc/tmp/a.txt\xfe "));
    try t.shows(77, "read [image my shot.PNG] [file a.txt] |");
    try t.sends("read /tmp/my shot.PNG /tmp/a.txt ");
    try std.testing.expectEqual(2, count(l.all(), true));
    t.undo.key(127);
    l.back();
    try t.shows(77, "read [image my shot.PNG] |");
    t.undo.key(9);
    l.unfold(l.chip().?);
    try t.shows(77, "read |/tmp/my shot.PNG ");
    for (0..3) |_| try std.testing.expect(l.takeBack());
    try t.shows(77, "read |");
}

test "a paste larger than the prompt: what did not fit is counted, no character is cut" {
    var t: TestLine = .{};
    defer t.undo.cut.free();
    var big: [t.mem.len + 7]u8 = undefined;
    @memset(&big, 'x');
    @memcpy(big[t.mem.len - 4 ..][0..3], "\u{20AC}");
    try std.testing.expectEqual(11, t.line().paste(&big));
    try std.testing.expectEqual(t.mem.len - 2, t.len);
    try std.testing.expectEqual(1, t.line().paste(big[0..3]));
}

test "a dropped path: what each terminal writes for it" {
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "/tmp/f/with\\ space.txt\n", .want = "/tmp/f/with space.txt|" },
        .{ .in = "/tmp/f/it\\'s\\ \\\"q\\\"\\ \\$x.txt\n/b\n", .want = "/tmp/f/it's \"q\" $x.txt|/b|" },
        .{ .in = "/tmp/f/plain.txt '/tmp/f/it'\\''s \"q\" $x.txt' ", .want = "/tmp/f/plain.txt|/tmp/f/it's \"q\" $x.txt|" },
        .{ .in = "file:///tmp/my%20shot.png\r\n", .want = "/tmp/my shot.png|" },
        .{ .in = "/a 'open", .want = "/a|open|" },
        .{ .in = "  ", .want = "" },
        .{ .in = "/" ++ "x" ** 300, .want = "|" },
    };
    for (cases) |c| {
        var b: [256]u8 = undefined;
        var got = Buf.init(4096);
        defer got.free();
        var it = Paths{ .text = c.in, .buf = &b };
        while (it.next()) |w| {
            got.print("{s}|", .{w});
            if (w.len == 0) break;
        }
        try std.testing.expectEqualStrings(c.want, got.items());
    }
}
