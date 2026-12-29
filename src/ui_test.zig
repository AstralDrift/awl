const std = @import("std");
const t = std.testing;
const ui = @import("ui.zig");
const Buf = @import("buf.zig").Buf;

fn expectItems(want: []const u8, before: []const u8, by: ui.By, room: usize) !void {
    var b = Buf.init(1 << 12);
    defer b.free();
    b.add(before);
    by.add(&b, room);
    try t.expectEqualStrings(want, b.items());
}

test "who answered and how fast: the mode goes first when the row is short, then the model, the speed never" {
    const by = ui.By{ .model = "nvidia/nemotron-3.5", .mode = "Auto", .rate = 278 };
    const whole = "3 calls · nemotron-3.5 · Auto · 278 tok/s";
    try expectItems(whole, "3 calls", by, 41);
    try expectItems("3 calls · nemotron-3.5 · 278 tok/s", "3 calls", by, 40);
    try expectItems("3 calls · 278 tok/s", "3 calls", by, 33);
    try expectItems("3 calls · 278 tok/s", "3 calls", by, 3);
}

test "who answered and how fast: behind the scenes the context goes before the model, the tokens never" {
    var by = ui.By{ .model = "m1", .mode = "Auto", .rate = 9, .context = "context 4.2k of 32k", .tokens = "↑4k ↓1k" };
    try expectItems("m1 · Auto · 9 tok/s · context 4.2k of 32k · ↑4k ↓1k", "", by, 51);
    try expectItems("m1 · 9 tok/s · context 4.2k of 32k · ↑4k ↓1k", "", by, 50);
    try expectItems("m1 · 9 tok/s · ↑4k ↓1k", "", by, 43);
    try expectItems("9 tok/s · ↑4k ↓1k", "", by, 21);
    by.rate = null;
    try expectItems("↑4k ↓1k", "", by, 2);
}

test "who answered and how fast: what is not known is left out, and a long model name is cut" {
    try expectItems("m · Auto", "", .{ .model = "m", .mode = "Auto" }, 80);
    try expectItems("", "", .{}, 80);
    try expectItems("1 call", "1 call", .{}, 80);
    try expectItems("x" ** 31 ++ "…", "", .{ .model = "org/" ++ "x" ** 40 }, 80);
}
