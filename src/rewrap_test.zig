const std = @import("std");
const t = std.testing;
const Buf = @import("buf.zig").Buf;
const Wrap = @import("wrap.zig").Wrap;
const rewrap = @import("rewrap.zig");

const S = struct {
    var b = Buf.init(1 << 20);
    fn out(s: []const u8) void {
        b.add(s);
    }
};

fn prose(text: []const u8, cols: usize) []const u8 {
    S.b.truncate(0);
    var mb: [80]u8 = undefined;
    var p = rewrap.Prose{ .indent = 1, .full = true };
    p.w = p.width(cols);
    S.out(rewrap.proseMark(&mb, p));
    var x = Wrap{ .out = &S.out, .marks = true };
    x.start(p.w, cols, " │ ");
    const k = x.feed(text);
    S.out(text[k..]);
    if (x.on) _ = x.feed("\n") else S.out("\n");
    return S.b.items();
}

fn expectAgain(want: ?[]const u8, rows: usize, cols: usize, room: usize) !void {
    var o = Buf.init(1 << 20);
    defer o.free();
    var seen = Buf.init(1 << 20);
    defer seen.free();
    const p = rewrap.part(cols, room) orelse return t.expectEqual(want, null);
    rewrap.again(&o, p, cols);
    rewrap.shown(&seen, o.items());
    try t.expectEqualStrings(want orelse return error.LaidOutAgain, seen.items());
    try t.expectEqual(rows, p.rows);
}

test "a paragraph is laid out for the new width, and the terminal's rows of it are counted" {
    rewrap.forget();
    rewrap.printed(prose("one two three four five six seven", 30));
    try expectAgain("one two three four\nfive six seven\n", 3, 20, 24);
    try expectAgain(null, 0, 20, 24);
    try expectAgain("one two three four five six\nseven\n", 2, 30, 24);
    rewrap.forget();
    try expectAgain(null, 0, 20, 24);
}

test "of a line that starts over the window the rows in sight are laid out again, and rows that are no prose are printed as they were" {
    rewrap.forget();
    rewrap.printed(prose("- one two three  four five six seven", 30));
    rewrap.printed("a row of code\n");
    try expectAgain("- one two three  four\n  five six seven\na row of code\n", 4, 22, 4);
    try expectAgain("- one two three  four five six\n  seven\na row of code\n", 3, 30, 4);
}

test "a line cut by the window's top: its rows over it stay, its indent, quote bar and color go on" {
    rewrap.forget();
    rewrap.printed(prose("- one \x1b[1mtwo three four five six seven eight nine ten eleven twelve\x1b[0m", 30));
    try expectAgain("  \x1b[1mseven eight nine ten\x1b[0m\n  \x1b[1meleven twelve\x1b[0m\n", 3, 24, 4);
    try expectAgain("  \x1b[1mseven eight nine ten eleven twelve\x1b[0m\n", 2, 40, 2);
    rewrap.forget();
    rewrap.printed(prose(" │ one two three four five six seven eight nine ten eleven", 30));
    try expectAgain(" │ seven eight nine ten\n │ eleven\n", 2, 24, 2);
}

test "a line without its end stays as it is, and so does what stands over a row that ends in cut spaces" {
    rewrap.forget();
    const p = prose("one two three four five six seven", 30);
    rewrap.printed(p[0 .. p.len - 1]);
    try expectAgain(null, 0, 20, 24);
    rewrap.printed("\n");
    rewrap.printed("a" ++ " " ** 25 ++ "\n");
    try expectAgain(null, 0, 20, 24);
}

test "what is kept has a bound, and starts at a line" {
    rewrap.forget();
    for (0..9000) |_| rewrap.printed(prose("one two three four five six seven eight nine ten eleven twelve thirteen", 30));
    const p = rewrap.part(20, 1 << 20).?;
    try t.expectEqual(0, p.from);
    var o = Buf.init(4 << 20);
    defer o.free();
    rewrap.again(&o, p, 20);
    try t.expect(o.len > 100 << 10 and o.len < 1 << 20);
    try t.expect(std.mem.startsWith(u8, o.items(), rewrap.mark));
}

test "tmux keeps a wrapped wide row and only the paragraphs below it are redrawn" {
    const sys = @import("sys.zig");
    const saved = sys.envp;
    defer sys.envp = saved;
    sys.envp = &.{"TERM=tmux-256color"};
    rewrap.forget();
    defer rewrap.forget();
    rewrap.printed(prose("汉" ** 14, 30));
    try expectAgain(null, 0, 20, 24);
    rewrap.printed(prose("one two three four five", 30));
    try expectAgain("one two three four\nfive\n", 2, 20, 24);
}
