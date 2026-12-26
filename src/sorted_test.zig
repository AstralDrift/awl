const std = @import("std");
const t = std.testing;
const sorted = @import("sorted.zig");

fn expectRead(reply: []const u8, want: []const u8) !void {
    var b: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&b);
    var r = sorted.Reader.init(reply);
    while (r.next()) |x| switch (x) {
        .question => |q| try w.print("Q{d} {s}\n", .{ q.number, q.text }),
        .under => |id| try w.print("D{d}\n", .{id}),
        .dropped => |d| try w.print("-D{d} {s}\n", .{ d.id, d.why }),
    };
    try t.expectEqualStrings(want, w.buffered());
}

test "the form that was asked for, and with headings, bold, bullets and ranges" {
    try expectRead("Q1: Should it?\nLines: D3, D7\nNow: D9\nOther: D8\nSettled by: D6\nDropped:\n- D4: a comment", "Q1 Should it?\nD3\nD7\n-D4 a comment\n");
    try expectRead("## Q1. Should it?\n- **Lines:** D1-D3, D5\n**Now:** no\n\n**Dropped:**\n- **D4**, D6 to D7 - only a comment", "Q1 Should it?\nD1\nD2\nD3\nD5\n-D4 only a comment\n-D6 only a comment\n-D7 only a comment\n");
    try expectRead("1. Should it? (D1)\n2) Or this?\n   Lines: 2, 3\nDropped: D4 (a comment)", "Q1 Should it?\u{20}(D1)\nD1\nQ2 Or this?\nD2\nD3\n-D4 a comment\n");
    try expectRead("Q1: Should it?\nLines:\n- D1\n2. D8: What if the disk is full?\nDropped:\n1. D2: a comment", "Q1 Should it?\nD1\nD8\n-D2 a comment\n");
}

test "a line that only talks about numbers places none" {
    try expectRead("Q1: Should it?\nLines: D1\nDropped:\n- D4: a comment\nEvery number from D1 to D7 now stands under a question.", "Q1 Should it?\nD1\n-D4 a comment\n");
    try expectRead("Dropped:\n- D7: same as D3\n- D2\nD5 and D6 are placed", "-D7 same as D3\n");
    try expectRead("Q1: Should it?\nLines: D1 (2 spaces, Python 3, like D4)\nSo D5 is done.", "Q1 Should it?\nD1\n");
    try expectRead("I looked at D1 and D2, all is fine.", "");
}

test "a question over two lines, in a table, under a heading, or after thinking" {
    try expectRead("Q1: When a line has only spaces,\nshould it be printed?\nLines: D1", "Q1 When a line has only spaces, should it be printed?\nD1\n");
    try expectRead("### Q2\n\nShould it wait? (D3)", "Q2 Should it wait? (D3)\nD3\n");
    try expectRead("### 1. Spaces\nShould it print them?\nLines: D1\n### 2. Links\nShould it follow one?\nLines: D2\n### 3. Dropped\n- D3: a comment", "Q1 Spaces Should it print them?\nD1\nQ2 Links Should it follow one?\nD2\n-D3 a comment\n");
    try expectRead("| Q1 | Should it follow a link? | D5, D2 | follows | a run |", "Q1 Should it follow a link?\nD5\nD2\n");
    try expectRead("<think>Q1: spaces?\nLines: D1, D2</think>\nQ1: Should it?\nLines: D1", "Q1 Should it?\nD1\n");
    try expectRead("### Q1\nLines: D1", "Q1 \nD1\n");
    try expectRead("Q1 (as above)\nLines: D2", "Q1 (as above)\nD2\n");
}
