const std = @import("std");
const calls = @import("calls.zig");
const tt = std.testing;

test "calls: each keeps its own input, diff and output; the oldest go first, and a number finds its call or none" {
    calls.clear();
    defer calls.clear();
    var out: [40 << 10]u8 = undefined;
    @memset(&out, 'x');
    var ids: [300]u32 = undefined;
    for (&ids, 0..) |*id, i| {
        id.* = calls.nextId();
        out[0] = @intCast('a' + i % 26);
        var ib: [16]u8 = undefined;
        const input = try std.fmt.bufPrint(&ib, "cmd {d}", .{i});
        try tt.expectEqual(i / 3 + 1, calls.add(.{ .id = id.*, .input = input, .diff = if (i % 2 == 0) "+d" else "", .output = &out }, i % 3 == 0));
    }
    try tt.expect(calls.count() < 110 and calls.count() > 50);
    try tt.expectEqual(null, calls.index(ids[0]));
    try tt.expect(calls.numbered(1) == null);
    for (300 - calls.count()..300) |i| {
        const c = calls.get(calls.index(ids[i]).?);
        var ib: [16]u8 = undefined;
        try tt.expectEqualStrings(try std.fmt.bufPrint(&ib, "cmd {d}", .{i}), c.input);
        try tt.expectEqualStrings(if (i % 2 == 0) "+d" else "", c.diff);
        try tt.expectEqual(out.len, c.output.len);
        try tt.expectEqual(@as(u8, @intCast('a' + i % 26)), c.output[0]);
        if (i % 3 == 0) try tt.expectEqual(c.id, calls.numbered(i / 3 + 1).?.id);
    }
}

test "calls: many small ones stay under the count, and what is too large for the cap loses its diff, then its input" {
    calls.clear();
    defer calls.clear();
    for (0..calls.most + 1) |_| _ = calls.add(.{ .id = calls.nextId(), .output = "o" }, false);
    try tt.expect(calls.count() <= calls.most and calls.count() >= calls.most / 2);
    const big = try tt.allocator.alloc(u8, calls.cap);
    defer tt.allocator.free(big);
    @memset(big, 'b');
    _ = calls.add(.{ .id = calls.nextId(), .input = "in", .diff = big, .cut_diff = "cut", .output = "out" }, true);
    var c = calls.get(calls.count() - 1);
    try tt.expectEqualStrings("in", c.input);
    try tt.expectEqualStrings("out", c.output);
    try tt.expect(c.diff.len == 0 and std.mem.eql(u8, c.cut_diff, "cut") and std.mem.eql(u8, c.output, "out"));
    _ = calls.add(.{ .id = calls.nextId(), .input = "in", .output = big }, false);
    c = calls.get(calls.count() - 1);
    try tt.expect(c.input.len == 0 and c.output.len == big.len and calls.count() == 1);
}

test "calls: a step to the one before or after passes over what is no call" {
    calls.clear();
    defer calls.clear();
    const a = calls.nextId();
    _ = calls.add(.{ .id = a }, false);
    _ = calls.add(.{ .output = "a prompt" }, false);
    const b = calls.nextId();
    _ = calls.add(.{ .id = b }, false);
    try tt.expectEqual(calls.index(b), calls.beside(calls.index(a).?, .after));
    try tt.expectEqual(calls.index(a), calls.beside(calls.index(b).?, .before));
    try tt.expectEqual(null, calls.beside(0, .before));
    try tt.expectEqual(null, calls.beside(2, .after));
    try tt.expectEqual(null, calls.index(0));
}

test "a short text ends at a whole character" {
    const S = calls.Short(4);
    try tt.expectEqualStrings("ab", S.of("ab漢").get());
    try tt.expectEqualStrings("a漢", S.of("a漢b").get());
}
