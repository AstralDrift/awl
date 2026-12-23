//! Prose printed inline, broken between words. The terminal would break a line in the middle of a word; here
//! the line gets its breaks as it streams, with the later rows of a list item or a quote under its text.
//! A word waits until it is whole. One wider than a row (a URL) starts on a row of its own and is left to
//! the terminal, so it still copies as one. In full screen screen.zig does this when it draws a frame.
const std = @import("std");
const cells = @import("screen.zig").cells;

pub const Mark = enum { none, item, bar };

/// What a line's first word makes of its later rows: under a list item's text, behind a quote's bar.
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
    on: bool = false,
    w: usize = 0, // columns a row of ours takes at most
    term: usize = 0, // where the terminal breaks what we leave to it
    bar: []const u8 = "", // a quote's bar with its colors and the space after it
    col: usize = 0,
    gap: usize = 0, // spaces before the word; none where the row breaks
    hang: usize = 0,
    quote: bool = false,
    first: bool = true, // the line's first word is not out yet
    long: bool = false, // this word is wider than a row
    word: [1024]u8 = undefined,
    n: usize = 0,
    cols: usize = 0,
    wide: bool = false, // the word's newest character takes two columns
    char: usize = 0, // bytes of the character under way, and how many it has
    char_len: usize = 0,
    esc: enum { none, esc, csi, osc } = .none,
    style: [96]u8 = undefined, // colors set since the last reset: set again after a break
    style_n: usize = 0,

    /// A line of prose begins.
    pub fn start(x: *Wrap, w: usize, term: usize, bar: []const u8) void {
        x.* = .{ .out = x.out, .on = w >= 20, .w = w, .term = term, .bar = bar };
    }

    /// Text and colors of the line. Returns the bytes taken: up to and with a line end, after which `on` is false.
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
        if (x.n == x.word.len) x.flush();
        if (x.esc == .none and c >= 0x20 and c < 0x80 and x.wide and std.ascii.isAlphanumeric(c)) x.flush(); // 中|a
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
        } else if (x.char == 0) return; // a stray byte
        x.char += 1;
        if (x.char < x.char_len) return;
        const k = @min(x.char_len, x.n);
        x.char = 0;
        const at = x.n - k;
        const cp = std.unicode.utf8Decode(x.word[at..x.n]) catch 0;
        const w = cells(x.word[at..x.n]);
        if (w == 2 and x.cols > 0 and !sticks(cp) and !std.mem.endsWith(u8, x.word[0..at], "\u{200d}")) { // a row may break before it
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

    /// Closing marks of Chinese and Japanese text, which do not start a row.
    fn sticks(cp: u21) bool {
        return switch (cp) {
            0x3001, 0x3002, 0x3009, 0x300B, 0x300D, 0x300F, 0x3011, 0xFF01, 0xFF09, 0xFF0C, 0xFF0E, 0xFF1A, 0xFF1B, 0xFF1F => true,
            else => false,
        };
    }

    /// The word grew by a character of `w` columns.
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
            x.first = x.col == 0 and std.mem.indexOf(u8, x.word[0..x.n], "●") != null; // the reply's mark: a list item may follow it
            const at = x.col + x.gap + (if (m == .none) 0 else x.cols + 1);
            if ((x.col == 0 or m != .none) and at * 2 < x.w) {
                x.hang = at;
                x.quote = m == .bar;
            }
        }
        x.flush();
        x.long = false;
        x.gap += 1;
    }

    fn rowEnd(x: *Wrap) void {
        if (x.style_n > 0) x.out("\x1b[0m");
        x.out("\n");
        const pad = " " ** 64;
        if (x.quote) x.out(x.bar) else x.out(pad[0..@min(x.hang, pad.len)]);
        x.out(x.style[0..x.style_n]);
        x.col = x.hang;
        x.gap = 0;
    }

    /// The word, as far as it goes, to the terminal.
    pub fn flush(x: *Wrap) void {
        const s = x.word[0..x.n];
        if (x.cols > 0) { // colors alone go out before the spaces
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
            if (x.style_n + c.len > x.style.len) x.style_n = 0; // more than a line of prose ever sets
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
        // list items, numbers, quotes and indented text: later rows under the text
        try t.expectEqualStrings("  \u{2022} one two three\n    four five\n", Test.wrapped("  \u{2022} one two three four five", 20, p));
        try t.expectEqualStrings("12. one two three\n    four five\n", Test.wrapped("12. one two three four five", 20, p));
        try t.expectEqualStrings("\x1b[2m│\x1b[0m one two three four\n| five\n", Test.wrapped("\x1b[2m│\x1b[0m one two three four five", 20, p));
        try t.expectEqualStrings("  one two three four\n  five\n", Test.wrapped("  one two three four five", 20, p));
        // colors take no room and are set again after a break, not on the indent
        try t.expectEqualStrings("- one \x1b[1mtwo three four\x1b[0m\n  \x1b[1mfive\x1b[22m six\n", Test.wrapped("- one \x1b[1mtwo three four five\x1b[22m six", 20, p));
        // a word wider than a row starts on its own and is not cut
        try t.expectEqualStrings("see\nhttps://example.com/a/b/c/d for more\n", Test.wrapped("see https://example.com/a/b/c/d for more", 20, p));
        // Chinese breaks between characters, not before a closing mark
        try t.expectEqualStrings("中文段落测试中文段落\n测试 end\n", Test.wrapped("中文段落测试中文段落测试 end", 20, p));
        try t.expectEqualStrings("中文段落测试中文段\n落。测试\n", Test.wrapped("中文段落测试中文段落。测试", 20, p));
    }
}
