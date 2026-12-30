const std = @import("std");
const cells = @import("screen.zig").cells;
const rewrap = @import("rewrap.zig");

pub const Mark = enum { none, item, bar };

pub fn marker(word: []const u8) Mark {
    var b: [8]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < word.len) : (i += 1) {
        if (word[i] == 0x1b) {
            i = std.mem.indexOfScalarPos(u8, word, i, 'm') orelse return .none;
            continue;
        }
        if (n == b.len) return .none;
        b[n] = word[i];
        n += 1;
    }
    const w = b[0..n];
    if (std.mem.eql(u8, w, "│")) return .bar;
    for ([_][]const u8{ "•", "○", "✓", "·", "›", "●", "✗", "!", "-", "*", "+" }) |m| if (std.mem.eql(u8, w, m)) return .item;
    if (n < 2 or n > 4 or (w[n - 1] != '.' and w[n - 1] != ')')) return .none;
    for (w[0 .. n - 1]) |c| if (!std.ascii.isDigit(c)) return .none;
    return .item;
}

pub const Wrap = struct {
    out: *const fn ([]const u8) void,
    marks: bool = false,
    on: bool = false,
    w: usize = 0,
    term: usize = 0,
    bar: []const u8 = "",
    col: usize = 0,
    gap: usize = 0,
    hang: usize = 0,
    quote: bool = false,
    first: bool = true,
    long: bool = false,
    word: [1024]u8 = undefined,
    n: usize = 0,
    cols: usize = 0,
    wide: bool = false,
    char: usize = 0,
    char_len: usize = 0,
    esc: enum { none, esc, csi, osc } = .none,
    style: [96]u8 = undefined,
    style_n: usize = 0,

    pub fn start(x: *Wrap, w: usize, term: usize, bar: []const u8) void {
        x.* = .{ .out = x.out, .marks = x.marks, .on = w >= 20, .w = w, .term = term, .bar = bar };
    }

    pub fn resize(x: *Wrap, w: usize, term: usize) void {
        if (w < 20 or x.hang * 2 >= w) return;
        x.w = w;
        x.term = term;
    }

    pub fn feed(x: *Wrap, s: []const u8) usize {
        for (s, 0..) |c, i| {
            if (c == '\n' or c == '\r') {
                x.flush();
                x.on = false;
                if (c == '\r') return i;
                x.out("\n");
                return i + 1;
            }
            x.byte(c);
        }
        return s.len;
    }

    fn byte(x: *Wrap, c: u8) void {
        if (x.esc == .none and (c == ' ' or c == '\t')) {
            x.space();
            if (c == '\t') while ((x.col + x.gap) % 8 != 0) : (x.gap += 1) {};
            return;
        }
        if (x.n == x.word.len or (x.esc == .none and c >= 0xC0 and x.n + 4 > x.word.len)) x.flush();
        if (x.esc == .none and c >= 0x20 and c < 0x80 and x.wide and std.ascii.isAlphanumeric(c)) x.flush();
        x.word[x.n] = c;
        x.n += 1;
        switch (x.esc) {
            .none => {},
            .esc => {
                x.esc = if (c == '[') .csi else if (c == ']') .osc else .none;
                return;
            },
            .csi => {
                if (c >= 0x40 and c <= 0x7e) x.esc = .none;
                return;
            },
            .osc => {
                if (c == 0x07) x.esc = .none else if (c == 0x1b) x.esc = .esc;
                return;
            },
        }
        if (c == 0x1b) {
            x.esc = .esc;
            return;
        }
        if (c < 0x80) {
            x.char = 0;
            return x.add(1);
        }
        if ((c & 0xC0) != 0x80) {
            x.char_len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            x.char = 0;
        } else if (x.char == 0) return;
        x.char += 1;
        if (x.char < x.char_len) return;
        const k = @min(x.char_len, x.n);
        x.char = 0;
        const at = x.n - k;
        const cp = std.unicode.utf8Decode(x.word[at..x.n]) catch 0;
        const w = cells(x.word[at..x.n]);
        if (w == 2 and x.cols > 0 and !sticks(cp) and !std.mem.endsWith(u8, x.word[0..at], "\u{200d}")) {
            var b: [4]u8 = undefined;
            @memcpy(b[0..k], x.word[at..x.n]);
            x.n = at;
            x.flush();
            @memcpy(x.word[0..k], b[0..k]);
            x.n = k;
        }
        x.add(w);
        x.wide = w == 2 or (w == 0 and x.wide);
    }

    fn sticks(cp: u21) bool {
        return switch (cp) {
            0x3001, 0x3002, 0x3009, 0x300B, 0x300D, 0x300F, 0x3011, 0xFF01, 0xFF09, 0xFF0C, 0xFF0E, 0xFF1A, 0xFF1B, 0xFF1F => true,
            else => false,
        };
    }

    fn add(x: *Wrap, w: usize) void {
        x.wide = false;
        x.cols += w;
        if (!x.long and x.col + x.gap + x.cols > x.w) {
            if (x.col + x.gap > x.hang) x.rowEnd();
            x.long = x.hang + x.cols > x.w;
        }
        if (x.long) x.flush();
    }

    fn space(x: *Wrap) void {
        if (x.first and x.cols > 0) {
            const m = marker(x.word[0..x.n]);
            x.first = x.col == 0 and std.mem.indexOf(u8, x.word[0..x.n], "●") != null;
            const at = x.col + x.gap + (if (m == .none) 0 else x.cols + 1);
            if (at * 2 < x.w) {
                if (x.col == 0 or m != .none) {
                    x.hang = at;
                    x.quote = m == .bar;
                }
            } else if (x.col == 0) x.hang = @min(at, 5);
        }
        x.flush();
        if (x.long) x.col = x.w;
        x.long = false;
        x.gap += 1;
    }

    fn rowEnd(x: *Wrap) void {
        var mb: [32]u8 = undefined;
        if (x.marks) x.out(rewrap.breakMark(&mb, x.gap));
        if (x.style_n > 0) x.out("\x1b[0m");
        x.out("\n");
        const pad = " " ** 64;
        if (x.quote) x.out(x.bar) else x.out(pad[0..@min(x.hang, pad.len)]);
        x.out(x.style[0..x.style_n]);
        if (x.marks) x.out(rewrap.break_end);
        x.col = x.hang;
        x.gap = 0;
    }

    pub fn flush(x: *Wrap) void {
        const s = x.word[0..x.n];
        if (x.cols > 0) {
            const pad = " " ** 64;
            while (x.gap > 0) {
                const k = @min(x.gap, pad.len);
                x.out(pad[0..k]);
                x.gap -= k;
                x.col += k;
            }
            x.col += x.cols;
            if (x.col > x.term) x.col = (x.col - 1) % x.term + 1;
        }
        x.out(s);
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, s, i, "\x1b[")) |a| {
            const e = std.mem.indexOfScalarPos(u8, s, a, 'm') orelse break;
            i = e + 1;
            const c = s[a..i];
            if (c.len <= 3 or std.mem.eql(u8, c, "\x1b[0m")) {
                x.style_n = 0;
                continue;
            }
            if (c.len > x.style.len) continue;
            if (x.style_n + c.len > x.style.len) x.style_n = 0;
            @memcpy(x.style[x.style_n .. x.style_n + c.len], c);
            x.style_n += c.len;
        }
        x.n = 0;
        x.cols = 0;
        x.wide = false;
    }
};

const Test = struct {
    var b: [4096]u8 = undefined;
    var n: usize = 0;
    fn out(s: []const u8) void {
        @memcpy(b[n .. n + s.len], s);
        n += s.len;
    }
    fn wrapped(s: []const u8, w: usize, piece: usize) []const u8 {
        n = 0;
        var x = Wrap{ .out = out };
        x.start(w, w + 1, "| ");
        var i: usize = 0;
        while (i < s.len) : (i += piece) _ = x.feed(s[i..@min(i + piece, s.len)]);
        _ = x.feed("\n");
        return b[0..n];
    }
};

test "Wrap: rows end between words, in whatever pieces the line comes" {
    const t = std.testing;
    for ([_]usize{ 1, 3, 7, 1000 }) |p| {
        try t.expectEqualStrings("the quick brown fox\njumps over the lazy\ndog\n", Test.wrapped("the quick brown fox jumps over the lazy dog", 20, p));
        try t.expectEqualStrings("exactly twenty cols.\nnext\n", Test.wrapped("exactly twenty cols. next", 20, p));
        try t.expectEqualStrings("  \u{2022} one two three\n    four five\n", Test.wrapped("  \u{2022} one two three four five", 20, p));
        try t.expectEqualStrings("12. one two three\n    four five\n", Test.wrapped("12. one two three four five", 20, p));
        try t.expectEqualStrings("\x1b[2m│\x1b[0m one two three four\n| five\n", Test.wrapped("\x1b[2m│\x1b[0m one two three four five", 20, p));
        try t.expectEqualStrings("  one two three four\n  five\n", Test.wrapped("  one two three four five", 20, p));
        try t.expectEqualStrings("- one \x1b[1mtwo three four\x1b[0m\n  \x1b[1mfive\x1b[22m six\n", Test.wrapped("- one \x1b[1mtwo three four five\x1b[22m six", 20, p));
        try t.expectEqualStrings(" " ** 12 ++ "one two\n     three\n", Test.wrapped(" " ** 12 ++ "one two three", 20, p));
        try t.expectEqualStrings("see\nhttps://example.com/a/b/c/d\nfor more\n", Test.wrapped("see https://example.com/a/b/c/d for more", 20, p));
        try t.expectEqualStrings("中文段落测试中文段落\n测试 end\n", Test.wrapped("中文段落测试中文段落测试 end", 20, p));
        try t.expectEqualStrings("中文段落测试中文段\n落。测试\n", Test.wrapped("中文段落测试中文段落。测试", 20, p));
    }
}

test "Wrap: a line goes on at another width, whole words, after a row that is already longer too" {
    const t = std.testing;
    Test.n = 0;
    var x = Wrap{ .out = Test.out };
    x.start(40, 41, "| ");
    _ = x.feed("- one two three four five six seven ");
    x.resize(20, 21);
    _ = x.feed("eight nine ten eleven twelve ");
    x.resize(30, 31);
    x.resize(3, 4);
    _ = x.feed("thirteen fourteen fifteen\n");
    try t.expectEqualStrings("- one two three four five six seven\n  eight nine ten\n  eleven twelve thirteen\n  fourteen fifteen\n", Test.b[0..Test.n]);
}

test "Wrap: a color sequence longer than the kept style stays out of it" {
    const t = std.testing;
    const long = "\x1b[" ++ "3" ** 300 ++ "m";
    for ([_]usize{ 1, 7, 1000 }) |p| {
        try t.expectEqualStrings("a" ++ long ++ "b two three four\nfive\n", Test.wrapped("a" ++ long ++ "b two three four five", 20, p));
        try t.expectEqualStrings("\x1b[1ma" ++ long ++ "b two three four\x1b[0m\n\x1b[1mfive\n", Test.wrapped("\x1b[1ma" ++ long ++ "b two three four five", 20, p));
    }
}

test "Wrap: a word longer than its buffer is cut between characters" {
    for ([_][]const u8{ "", "a", "ab" }) |first| for ([_][]const u8{ "\u{200d}" ** 500, "\u{301}" ** 700 }) |joined| {
        var b: [2048]u8 = undefined;
        const s = try std.fmt.bufPrint(&b, "{s}{s}\u{1f600} end", .{ first, joined });
        const got = Test.wrapped(s, 20, 5);
        try std.testing.expectEqualStrings(s, got[0 .. got.len - 1]);
        try std.testing.expect(std.unicode.utf8ValidateSlice(got));
    };
}
