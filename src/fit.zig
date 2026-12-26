//! Text from elsewhere on one screen row: tabs opened, wide characters two columns, and "…" where it was
//! cut. Escape sequences go whole from an output (`add`); in a command or a title (`row`, `addRow`)
//! what they hold stays readable, so none can hide a part of what is about to run.
const std = @import("std");
const screen = @import("screen.zig");
const marked = @import("marked.zig");
const Buf = @import("buf.zig").Buf;

/// One piece of `s` at `i`: how many bytes, how many columns, and what to show for it (null: as it is).
pub const Piece = struct { len: usize, cols: usize, show: ?[]const u8 = null };

pub fn piece(s: []const u8, i: usize, col: usize, drop: bool) Piece {
    const c = s[i];
    const n = if (drop) escape(s, i) else 0;
    if (n > 0) return .{ .len = n, .cols = 0, .show = "" };
    if (c == '\t') {
        const k = 8 - col % 8;
        return .{ .len = 1, .cols = k, .show = "        "[0..k] };
    }
    if (c == '\n' or c == '\r') return .{ .len = 1, .cols = 1, .show = " " };
    if (c < 0x20 or c == 0x7f) return if (drop) .{ .len = 1, .cols = 0, .show = "" } else .{ .len = 1, .cols = 1, .show = " " };
    if (c < 0x80) return .{ .len = 1, .cols = 1 };
    const len = std.unicode.utf8ByteSequenceLength(c) catch return .{ .len = 1, .cols = 1, .show = "?" };
    if (i + len > s.len) return .{ .len = s.len - i, .cols = 0, .show = "" }; // a character cut in two
    const cp = std.unicode.utf8Decode(s[i .. i + len]) catch return .{ .len = 1, .cols = 1, .show = "?" };
    return switch (cp) {
        0x300...0x36f, 0x1ab0...0x1aff, 0x20d0...0x20ff, 0xfe20...0xfe2f => .{ .len = len, .cols = 0 }, // accents over the character before
        0xa0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f => .{ .len = len, .cols = 1, .show = " " },
        0x3000 => .{ .len = len, .cols = 2, .show = "  " },
        // C1 controls some terminals obey, and what shows nothing or turns the text around it
        else => if (@import("ui.zig").invisible(cp)) (if (drop) .{ .len = len, .cols = 0, .show = "" } else .{ .len = len, .cols = 1, .show = " " }) else .{ .len = len, .cols = screen.cells(s[i .. i + len]) },
    };
}

var typed_calls: usize = 0;

pub fn typed(s: []const u8, i: usize) Piece {
    if (@import("builtin").is_test) typed_calls += 1;
    const c = s[i];
    if (marked.shown(c)) |as| return .{ .len = 1, .cols = as.len, .show = as };
    if (c == '\t') return .{ .len = 1, .cols = 1, .show = " " };
    if (c >= 0x20 and c < 0x7f) return .{ .len = 1, .cols = 1 };
    const len = std.unicode.utf8ByteSequenceLength(c) catch s.len + 1;
    const cp = if (i + len > s.len) 0 else std.unicode.utf8Decode(s[i .. i + len]) catch 0;
    return switch (cp) {
        0 => .{ .len = 1, .cols = 1, .show = "?" },
        1...0x1f, 0x7f...0x9f, 0x202a...0x202e, 0x2066...0x2069 => .{ .len = len, .cols = 1, .show = "?" },
        else => .{ .len = len, .cols = screen.cells(s[i .. i + len]) },
    };
}

pub fn addTyped(b: *Buf, s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const p = typed(s, i);
        b.add(p.show orelse s[i .. i + p.len]);
        n += p.cols;
        i += p.len;
    }
    return n;
}

pub fn typedCols(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const p = typed(s, i);
        n += p.cols;
        i += p.len;
    }
    return n;
}

pub fn typedTail(s: []const u8, from: usize, w: usize) struct { start: usize, cols: usize } {
    var i = from;
    while (i < s.len and (s[i] & 0xC0) == 0x80) i += 1;
    var n = typedCols(s[i..]);
    while (n > w or (i < s.len and (s[i] & 0xC0) == 0x80)) {
        const p = typed(s, i);
        n -= p.cols;
        i += p.len;
    }
    return .{ .start = i, .cols = n };
}

test "typedTail: the same start as measuring every tail anew, in a number of steps that grows with the width and not its square" {
    const bits = [_][]const u8{ "a", "Ж", "漢", "\u{1f468}\u{200d}\u{1f4bb}", "e\u{301}", "\t", "\x1b", "\x00", "\xff", "\x80\x80", "\xf0\x9f", "\xe0\x80", "\u{202e}", "\n" };
    var rnd = std.Random.DefaultPrng.init(7);
    var b = Buf.init(4096);
    defer b.free();
    for (0..4000) |_| {
        b.reset();
        for (0..rnd.random().uintLessThan(usize, 60)) |_| b.add(bits[rnd.random().uintLessThan(usize, bits.len)]);
        const s = b.items();
        const w = rnd.random().uintLessThan(usize, 30);
        const from = s.len -| (w * 4);
        var i = from;
        while (i < s.len and ((s[i] & 0xC0) == 0x80 or typedCols(s[i..]) > w)) i += 1;
        const got = typedTail(s, from, w);
        try t.expectEqual(i, got.start);
        try t.expectEqual(typedCols(s[i..]), got.cols);
    }
    for ([_][]const u8{ "a" ** 4000, "Ж" ** 4000, "漢" ** 4000 }) |s| {
        typed_calls = 0;
        try t.expect(typedTail(s, s.len - 800, 200).cols == 200);
        try t.expect(typed_calls > 200 and typed_calls <= 2 * 800);
    }
}

test "typed: what is in the prompt keeps its characters, a control or a broken byte is one ?" {
    var b = Buf.init(4096);
    defer b.free();
    try t.expectEqual(@as(usize, 23), addTyped(&b, "a\xffb\t\x1b]52\x07\u{9b}m\u{202e}\xe6\xbc 漢\u{1f468}\u{200d}\u{1f4bb} \xf8"));
    try t.expectEqualStrings("a/b ?]52??m??? 漢\u{1f468}\u{200d}\u{1f4bb} ?", b.items());
    try t.expectEqual(typedCols("漢\x1b\xf0\x9f"), 5);
}

pub fn spelled(s: []const u8, i: usize, b: *[16]u8) ?Piece {
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch s.len + 1;
    const cp: ?u21 = if (i + n > s.len) null else std.unicode.utf8Decode(s[i .. i + n]) catch null;
    if (cp) |c| if (!@import("ui.zig").invisible(c)) return null;
    const t_ = (if (cp) |c| std.fmt.bufPrint(b, "\\u{{{x}}}", .{c}) else std.fmt.bufPrint(b, "\\x{{{x}}}", .{s[i]})) catch unreachable;
    return .{ .len = if (cp == null) 1 else n, .cols = t_.len, .show = t_ };
}

/// Bytes of the escape sequence at s[i] (CSI to its final byte; OSC and its like to BEL or ST; else ESC
/// and the character it changes), one cut off by the end of `s` included. 0: there is none.
pub fn escape(s: []const u8, i: usize) usize {
    if (s[i] != 0x1b) return 0;
    if (i + 1 >= s.len) return 1;
    var j = i + 2;
    switch (s[i + 1]) {
        '[' => while (j < s.len) : (j += 1) {
            if (s[j] >= 0x40 and s[j] <= 0x7e) return j + 1 - i;
            if (s[j] < 0x20 or s[j] > 0x7e) return j - i; // not a sequence after all
        },
        ']', 'P', '_', '^', 'X' => while (j < s.len) : (j += 1) {
            if (s[j] == 0x07) return j + 1 - i;
            if (s[j] == '\n') return j - i; // never closed: the rest of the text is not part of it
            if (s[j] == 0x1b) return (if (j + 1 < s.len and s[j + 1] == '\\') j + 2 else j) - i;
        },
        ' '...'/' => while (j < s.len) : (j += 1) if (s[j] >= 0x30) return j + 1 - i, // ESC ( B
        0x30...0x4f, 0x51...0x57, 0x59...0x5a, 0x5c, 0x60...0x7e => return 2,
        else => return 1,
    }
    return s.len - i;
}

/// The columns `s` takes on a row as `addRow` shows it.
pub fn cols(s: []const u8) usize {
    var c: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const p = piece(s, i, c, false);
        c += p.cols;
        i += p.len;
    }
    return c;
}

/// The bytes of `s` that fit in `w` columns as `addRow` shows it, never none of a text that has some.
pub fn prefix(s: []const u8, w: usize) usize {
    var c: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const p = piece(s, i, c, false);
        if (c + p.cols > w and i > 0) break;
        c += p.cols;
        i += p.len;
    }
    return i;
}

/// Add a line of an output to `b` as at most `w` columns of one row, the last "…" when it was cut. Returns its columns.
pub fn add(b: *Buf, s: []const u8, w: usize) usize {
    return put(b, s, w, true);
}

/// The same for a command or a title: a control character shows as a space, and what follows it as text.
pub fn addRow(b: *Buf, s: []const u8, w: usize) usize {
    return put(b, s, w, false);
}

/// `addRow` as a slice, good until the fourth call after this one.
pub fn row(s: []const u8, w: usize) []const u8 {
    const S = struct {
        var b = [_]Buf{Buf.init(64 << 10)} ** 4;
        var i: usize = 0;
    };
    S.i = (S.i + 1) % S.b.len;
    S.b[S.i].truncate(0);
    _ = addRow(&S.b[S.i], s, w);
    return S.b[S.i].items();
}

pub fn oneRow(b: *Buf, from: usize) void {
    const s = row(b.items()[from..], std.math.maxInt(usize));
    b.truncate(from);
    b.add(s);
}

pub fn addJson(b: *Buf, json: []const u8) void {
    var from: usize = 0;
    for (json, 0..) |c, i| {
        const c1 = c >= 0x80 and c < 0xa0 and i > 0 and json[i - 1] == 0xc2;
        if (!c1 and c != 0x7f) continue;
        b.add(json[from .. i - @intFromBool(c1)]);
        b.print("\\u{x:0>4}", .{c});
        from = i + 1;
    }
    b.add(json[from..]);
}

test "addJson: the same value, with no control character a terminal obeys" {
    var b = Buf.init(4096);
    defer b.free();
    addJson(&b, "{\"a\":\"\u{9b}31m \u{e9}\u{69b}\x7f\u{80}\"}");
    try t.expectEqualStrings("{\"a\":\"\\u009b31m \u{e9}\u{69b}\\u007f\\u0080\"}", b.items());
}

fn put(b: *Buf, s: []const u8, w: usize, drop: bool) usize {
    if (w == 0) return 0;
    var c: usize = 0;
    var i: usize = 0;
    var keep: [2]usize = .{ b.len, 0 }; // where "…" goes if the text turns out too long: bytes, columns
    while (i < s.len) {
        const p = piece(s, i, c, drop);
        if (c + p.cols > w) {
            b.truncate(keep[0]);
            b.add("…");
            return keep[1] + 1;
        }
        b.add(p.show orelse s[i .. i + p.len]);
        c += p.cols;
        i += p.len;
        if (c < w) keep = .{ b.len, c };
    }
    return c;
}

/// A command's output as a terminal leaves it, in place: escape sequences out, and of a line drawn over
/// with \r (a progress bar) the last frame. Returns the new length.
pub fn plain(s: []u8) usize {
    var w: usize = 0;
    var line: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = escape(s, i);
        if (n > 0) {
            i += n;
            continue;
        }
        const c = s[i];
        i += 1;
        if (c == '\r') {
            var j = i; // \r\n (also \r\r\n, and an escape sequence between) ends the line
            while (j < s.len) j += if (s[j] == '\r') 1 else if (s[j] == 0x1b) escape(s, j) else break;
            if (j < s.len and s[j] != '\n') w = line;
            continue;
        }
        s[w] = c;
        w += 1;
        if (c == '\n') line = w;
    }
    return w;
}

pub const Stream = struct {
    b: [4]u8 = undefined,
    n: usize = 0,

    pub fn next(x: *Stream, c: u8, out: *[5]u8) []const u8 {
        var k: usize = 0;
        if (x.n > 0 and c & 0xC0 == 0x80) {
            x.b[x.n] = c;
            x.n += 1;
            if (x.n < std.unicode.utf8ByteSequenceLength(x.b[0]) catch unreachable) return "";
            const s = x.b[0..x.n];
            x.n = 0;
            const cp = std.unicode.utf8Decode(s) catch return "?";
            if (cp < 0xA0) return "";
            @memcpy(out[0..s.len], s);
            return out[0..s.len];
        }
        if (x.n > 0) {
            x.n = 0;
            out[0] = '?';
            k = 1;
        }
        if (c >= 0x80) {
            if (std.unicode.utf8ByteSequenceLength(c)) |_| {
                x.b[0] = c;
                x.n = 1;
                return out[0..k];
            } else |_| out[k] = '?';
        } else if ((c < 0x20 and c != '\n' and c != '\t') or c == 0x7f) return out[0..k] else out[k] = c;
        return out[0 .. k + 1];
    }

    pub fn end(x: *Stream) []const u8 {
        defer x.n = 0;
        return if (x.n > 0) "?" else "";
    }
};

const t = std.testing;
fn expectFit(want: []const u8, want_cols: usize, s: []const u8, w: usize) !void {
    var b = Buf.init(4096);
    defer b.free();
    const n = add(&b, s, w);
    try t.expectEqualStrings(want, b.items());
    try t.expectEqual(want_cols, n);
}

test "add: cut at a column with …, whatever the characters are" {
    try expectFit("abcdefgh", 8, "abcdefgh", 8);
    try expectFit("abcd…", 5, "abcdefgh", 5);
    try expectFit("…", 1, "abc", 1);
    try expectFit("", 0, "abc", 0);
    try expectFit("привет", 6, "привет", 6); // two bytes a letter: not cut at half the width
    try expectFit("прив…", 5, "привет", 5);
    try expectFit("漢字", 4, "漢字", 4);
    try expectFit("漢…", 3, "漢字かな", 4); // half a character does not fit beside the …
    try expectFit("a       b", 9, "a\tb", 20);
    try expectFit("a…", 2, "a\tb", 4); // a tab that does not fit
    try expectFit("red text", 8, "\x1b[31mred text\x1b[0m", 8); // colour codes take no room and leave nothing
    try expectFit("ab", 2, "a\x1b]52;c;x\x07b\xc2\x9b\x07", 9);
    try expectFit("a b", 3, "a\nb", 9);
    try expectFit("e\u{301}a", 2, "e\u{301}a", 2);
    try expectFit("ab", 2, "a\u{202e}b", 9);
    try expectFit("a?b", 3, "a\xffb", 9);
    try expectFit("ok", 2, "ok\x1b[3", 9); // a sequence cut in two
    // a command: nothing of it goes unseen
    try t.expectEqualStrings("a ]0;rm -rf b", row("a\x1b]0;rm -rf\x07b", 40));
    try t.expectEqualStrings("a ]0;…", row("a\x1b]0;rm -rf\x07b", 6));
    try t.expectEqual(@as(usize, 10), cols("漢字\tab"));
}

test "plain: what a terminal would show of the output" {
    var b: [128]u8 = undefined;
    for ([_][2][]const u8{
        .{ "10%\r50%\r\x1b[K100%\ndone\r\n", "100%\ndone\n" },
        .{ "\x1b[1;32mPASS\x1b[0m x\n", "PASS x\n" },
        .{ "\x1b]0;title\x07a\x1b]8;;http://x\x1b\\link\x1b]8;;\x1b\\\n", "alink\n" },
        .{ "a\x1b]never closed\nnext\n", "a\nnext\n" },
        .{ "50%\r", "50%" },
    }) |c| {
        @memcpy(b[0..c[0].len], c[0]);
        try t.expectEqualStrings(c[1], b[0..plain(b[0..c[0].len])]);
    }
}
