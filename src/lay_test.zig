const std = @import("std");
const t = std.testing;
const Buf = @import("buf.zig").Buf;
const lay = @import("lay.zig");
const ledger = @import("ledger.zig");
const rewrap = @import("rewrap.zig");
const source = @import("source.zig");

fn expectLaid(want: []const u8, s: []const u8, how: lay.How) !void {
    var b = Buf.init(1 << 16);
    defer b.free();
    _ = lay.lay(&b, s, how);
    try t.expectEqualStrings(want, b.items());
}

test "lay: rows end between words, else after a sign, else at the width; the lead starts each further row" {
    try expectLaid("one two\n  three\n  four", "one two three four", .{ .w = 9, .lead = "  " });
    try expectLaid("tests/integration/\ntest_checkout.py", "tests/integration/test_checkout.py", .{ .w = 20 });
    try expectLaid("abcdefghij\nklm", "abcdefghijklm", .{ .w = 10 });
    try expectLaid("漢字漢字漢\n字", "漢字漢字漢字", .{ .w = 11 });
}

test "lay: at most so many rows, the last with …; a number in front is no word to break after" {
    try expectLaid("one two\nthree fo…", "one two three four five six", .{ .w = 9, .most = 2 });
    try expectLaid("one two six\nseven three …", "one two six seven three seventeen", .{ .w = 13, .most = 2 });
    try expectLaid("  1 - abcdefgh\n      ijklmnop", "  1 - abcdefghijklmnop", .{ .w = 14, .lead = "      ", .head = 6 });
}

test "lay: a color goes on in the next row, a tint is filled to its end" {
    try expectLaid("\x1b[0;31mone two\x1b[0m\n\x1b[0;31mthree\x1b[0m", "\x1b[0;31mone two three\x1b[0m", .{ .w = 8 });
    try expectLaid("one\x1b[41m   \x1b[0m", "one", .{ .w = 9, .fill = 6, .tint = "\x1b[41m", .spaces = true });
    try expectLaid("one\x1b[41m\x1b[3X\x1b[2C \x1b[0m", "one", .{ .w = 9, .fill = 6, .tint = "\x1b[41m" });
}

fn printed(r: ledger.Row, cols: usize) void {
    var p = r.pack();
    defer p.free();
    var b = Buf.init(1 << 16);
    defer b.free();
    source.add(&b, &p, cols, true);
    rewrap.printed(b.items());
}

fn expectAgain(want: []const u8, rows: usize, cols: usize) !void {
    var o = Buf.init(1 << 16);
    defer o.free();
    var seen = Buf.init(1 << 16);
    defer seen.free();
    const p = rewrap.part(cols, 24).?;
    rewrap.again(&o, p, cols);
    rewrap.shown(&seen, o.items());
    try t.expectEqualStrings(want, seen.items());
    try t.expectEqual(rows, p.rows);
}

test "a tool row is laid out from its source: whole words in a narrow window, and nothing lost when it grows again" {
    rewrap.forget();
    const text = "python3 -m pytest tests/integration/test_checkout.py --maxfail=1";
    printed(.{ .mark = "✓", .verb = "run", .text = text, .ms = 500, .color = false, .rows = 2 }, 120);
    const whole = " ✓ run      " ++ text ++ " " ** 23 ++ "0.5s\n";
    try expectAgain(" ✓ run      python3 -m pytest\n     tests/integration/test_checkout.py\n     --maxfail=1                   0.5s\n", 3, 40);
    try expectAgain(whole, 3, 120);
}

test "a payload of any length and any bytes comes back from its marks" {
    var p = source.Pack.of(.table);
    defer p.free();
    var all: [3000]u8 = undefined;
    for (&all, 0..) |*c, i| c.* = @truncate(i);
    p.str(&all);
    var b = Buf.init(1 << 16);
    defer b.free();
    source.addMarks(&b, p.b.items());
    for (b.items()) |c| try t.expect(c != '\n' and (c >= 0x20 or c == 0x1b) and c < 0x7f);
    var seen = Buf.init(1 << 16);
    defer seen.free();
    rewrap.shown(&seen, b.items());
    try t.expectEqual(0, seen.len);
}
