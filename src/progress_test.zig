const std = @import("std");
const t = std.testing;
const Buf = @import("buf.zig").Buf;
const fit = @import("fit.zig");
const look = @import("look.zig");
const progress = @import("progress.zig");

fn expectBar(want: []const u8, items: []const progress.Item, cols: usize) !void {
    var b = Buf.init(1 << 14);
    defer b.free();
    progress.bar(&b, items, cols, false);
    try t.expectEqualStrings(want, b.items());
}

fn expectRow(want: []const u8, text: []const u8, time: ?[]const u8, w: usize) !void {
    var b = Buf.init(1 << 14);
    defer b.free();
    progress.row(&b, "►", .doing, text, time, w, false);
    try t.expectEqualStrings(want, b.items());
    try t.expect(fit.cols(b.items()) <= w);
}

test "bar: a part for each item in its place, what is done or in progress is thick" {
    try expectBar("━━━ ━━━ ───", &.{ .done, .doing, .open }, 11);
    try expectBar("─── ─── ───", &.{ .open, .open, .open }, 13);
    try expectBar("━━━ ━━━", &.{ .skipped, .done }, 7);
    try expectBar("━ ─ ━", &.{ .done, .open, .done }, 5);
    try expectBar("━" ** 12 ++ " " ++ "─" ** 12, &.{ .doing, .open }, 70);
    try expectBar("", &.{}, 20);
}

test "bar: more items than parts fit is one line, and an item in progress always shows on it" {
    const some = [_]progress.Item{.done} ** 10 ++ [_]progress.Item{.doing} ++ [_]progress.Item{.open} ** 29;
    try expectBar("━━━" ++ "─" ** 7, &some, 10);
    const all = [_]progress.Item{.done} ** 40;
    try expectBar("━" ** 10, &all, 10);
    const none = [_]progress.Item{.open} ** 40;
    try expectBar("─" ** 10, &none, 10);
}

test "bar: colors change the bytes, never the width" {
    var b = Buf.init(1 << 14);
    defer b.free();
    progress.bar(&b, &.{ .done, .doing, .open, .skipped }, 30, true);
    try t.expect(std.mem.startsWith(u8, b.items(), "\x1b[") and std.mem.endsWith(u8, b.items(), "\x1b[0m"));
    var cells: usize = 0;
    for (0..b.len) |i| {
        const at = b.items()[i..];
        cells += @intFromBool(std.mem.startsWith(u8, at, "━") or std.mem.startsWith(u8, at, "─"));
    }
    try t.expectEqual(@as(usize, 6 * 4), cells);
}

test "row: the time stands at the right; a narrow window leaves it out, a long item is cut before it" {
    try expectRow("     ► fix it" ++ " " ** 22 ++ "1m20s", "fix it", "1m20s", 40);
    try expectRow("     ► fix it", "fix it", "", 40);
    try expectRow("     ► " ++ "a" ** 24 ++ "…", "a" ** 60, "", 40);
    try expectRow("     ► " ++ "a" ** 32 ++ "…", "a" ** 60, null, 40);
    try expectRow("     ► " ++ "a" ** 90 ++ "   " ++ "1m20s", "a" ** 90, "1m20s", 150);
    try expectRow("     ► fix it", "fix it", "1m20s", 30);
    try expectRow("     ► " ++ "a" ** 24 ++ "…" ++ " " ** 3 ++ "1m20s", "a" ** 60, "1m20s", 40);
}

test "a line of the checklist as an item" {
    try t.expectEqual(progress.Item.done, progress.itemOf("[x] a").?);
    try t.expectEqual(progress.Item.doing, progress.itemOf("[>] a").?);
    try t.expectEqual(progress.Item.skipped, progress.itemOf("[-] a").?);
    try t.expectEqual(progress.Item.open, progress.itemOf("[ ] a").?);
    for ([_][]const u8{ "", "[x]", "[?] a", "(1/2 done)", "a longer line", "[a] b" }) |l| try t.expect(progress.itemOf(l) == null);
}

fn expectList(want: []const u8, result: []const u8) !void {
    var b = Buf.init(1 << 14);
    defer b.free();
    progress.list(&b, result);
    try t.expectEqualStrings(want, b.items());
}

test "list: a line for each item, however many lines its text has, and none for the count" {
    try expectList("[x] a\n[>] b", "\n[x] a\n[>] b\n(1/2 done)");
    try expectList("[x] a second line (1) more\n[ ] b", "\n[x] a\nsecond line\n\n(1) more\n[ ] b\n(1/2 done)");
    try expectList("", "\n(0/0 done)");
    const long = "\n[x] " ++ "a" ** 200;
    try expectList((long ** 50)[1..], long ** 50 ++ "\n(50/50 done)");
}

test "the step in progress is another one when its place or its text changes" {
    const same = progress.sameStep;
    try t.expect(same("[ ] a\n[>] b\n[ ] c", "[x] a\n[>] b\n[ ] d"));
    try t.expect(!same("[>] run tests\n[ ] run tests", "[x] run tests\n[>] run tests"));
    try t.expect(!same("[>] a", "[>] b"));
    try t.expect(!same("[x] a", "[x] a") and !same("", "[>] a"));
}

test "a mark moves with the time, and stands still when told to" {
    const was = look.animate;
    defer look.animate = was;
    look.animate = true;
    try t.expect(!std.mem.eql(u8, "►", look.moving("►")));
    look.animate = false;
    try t.expectEqualStrings("►", look.moving("►"));
}
