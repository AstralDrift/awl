//! Integers for std.json structs without its float fallback. std.json parses an int
//! field through parseFloat(f128) when the text is not a plain integer, which links
//! ~19 KB of soft-float code. Int(T) accepts 12, "12" and 12.0 / 12.00 (models write
//! all three) with integer code only.
const std = @import("std");

pub fn Int(comptime T: type) type {
    return struct {
        v: T,

        pub fn jsonParse(a: std.mem.Allocator, source: anytype, o: std.json.ParseOptions) !@This() {
            const tok = try source.nextAllocMax(a, .alloc_if_needed, o.max_value_len.?);
            const s = switch (tok) {
                inline .number, .allocated_number, .string, .allocated_string => |s| s,
                else => return error.UnexpectedToken,
            };
            return .{ .v = parse(s) orelse return error.InvalidNumber };
        }

        pub fn parse(s0: []const u8) ?T {
            var s = std.mem.trim(u8, s0, " ");
            if (std.mem.indexOfScalar(u8, s, '.')) |dot| { // 12.0 -> 12; 12.5 is not an integer
                for (s[dot + 1 ..]) |c| if (c != '0') return null;
                s = s[0..dot];
            }
            return std.fmt.parseInt(T, s, 10) catch null;
        }
    };
}

/// A JSON string field. std.json would also accept an array of byte numbers for a
/// []const u8, which instantiates its integer parser and with it the f128 fallback.
pub const Str = struct {
    v: []const u8,

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, o: std.json.ParseOptions) !Str {
        if (@TypeOf(source) == *std.json.Scanner) if (try plainString(a, source, o.max_value_len.?)) |s| return .{ .v = s };
        const tok = try source.nextAllocMax(a, .alloc_if_needed, o.max_value_len.?);
        return switch (tok) {
            inline .string, .allocated_string => |s| .{ .v = s },
            else => error.UnexpectedToken,
        };
    }
};

fn plainString(a: std.mem.Allocator, source: *std.json.Scanner, max: usize) !?[]const u8 {
    if (try source.peekNextTokenType() != .string or source.state != .value) return null;
    const s = source.input[source.cursor + 1 ..];
    var escapes: usize = 0;
    var i = quoteOrEscape(s, 0);
    while (i < s.len and s[i] == '\\') : (i = quoteOrEscape(s, i + 2)) {
        if (i + 1 >= s.len or unescaped(s[i + 1]) == 0) return null;
        escapes += 1;
    }
    if (i >= s.len or s[i] != '"' or i > max or !std.unicode.utf8ValidateSlice(s[0..i])) return null;
    const text = s[0..i];
    source.cursor += i + 2;
    source.state = .post_value;
    if (escapes == 0) return text;
    const out = try a.alloc(u8, i - escapes);
    var from: usize = 0;
    var w: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, from, '\\')) |e| {
        @memcpy(out[w..][0 .. e - from], text[from..e]);
        w += e - from;
        out[w] = unescaped(text[e + 1]);
        w += 1;
        from = e + 2;
    }
    @memcpy(out[w..], text[from..]);
    return out;
}
fn unescaped(c: u8) u8 {
    return switch (c) {
        '"', '\\', '/' => c,
        'b' => 8,
        'f' => 12,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        else => 0,
    };
}
fn quoteOrEscape(s: []const u8, from: usize) usize {
    const V = @Vector(16, u8);
    var i = from;
    while (i + 16 <= s.len) : (i += 16) {
        const v: V = s[i..][0..16].*;
        const hit: u16 = @as(u16, @bitCast(v == @as(V, @splat('"')))) | @as(u16, @bitCast(v == @as(V, @splat('\\')))) | @as(u16, @bitCast(v < @as(V, @splat(0x20))));
        if (hit != 0) return i + @ctz(hit);
    }
    while (i < s.len and s[i] != '"' and s[i] != '\\' and s[i] >= 0x20) i += 1;
    return i;
}

test "Str: what std.json reads, and refuses, at every length and cut" {
    var prng = std.Random.DefaultPrng.init(5);
    const parts = [_][]const u8{ "abc", "\\n", "\\\"", "\\\\", "é", "\\u00e9", "\xff", "\n", "\\x", "{", "long enough for a block", "\\t", "\"", "\"}", "\\" };
    const Slow = struct { a: []const u8, z: ?bool = null };
    const Quick = struct { a: Str, z: ?bool = null };
    var good: usize = 0;
    for (0..20_000) |_| {
        var b: [1024]u8 = undefined;
        var n: usize = 0;
        for ([_][]const u8{"{\"a\": \""}) |x| {
            @memcpy(b[n..][0..x.len], x);
            n += x.len;
        }
        for (0..prng.random().uintLessThan(usize, 12)) |_| {
            const x = parts[prng.random().uintLessThan(usize, if (prng.random().boolean()) 5 else parts.len)];
            @memcpy(b[n..][0..x.len], x);
            n += x.len;
        }
        const end = if (prng.random().boolean()) "\",\"z\":true}" else "\"}";
        @memcpy(b[n..][0..end.len], end);
        n += end.len;
        var m1: [4096]u8 = undefined;
        var m2: [4096]u8 = undefined;
        var f1 = std.heap.FixedBufferAllocator.init(&m1);
        var f2 = std.heap.FixedBufferAllocator.init(&m2);
        const slow = std.json.parseFromSliceLeaky(Slow, f1.allocator(), b[0..n], .{});
        const fast = std.json.parseFromSliceLeaky(Quick, f2.allocator(), b[0..n], .{});
        if (slow) |x| {
            good += 1;
            try std.testing.expectEqualStrings(x.a, (try fast).a.v);
            try std.testing.expectEqual(x.z, (try fast).z);
        } else |_| try std.testing.expect(std.meta.isError(fast));
    }
    try std.testing.expect(good > 2000);
}

pub const empty = Str{ .v = "" };

test "Int: plain, quoted and .0 numbers; fractions refused" {
    const I = Int(u32);
    try std.testing.expectEqual(@as(?u32, 12), I.parse("12"));
    try std.testing.expectEqual(@as(?u32, 12), I.parse("12.00"));
    try std.testing.expectEqual(@as(?u32, null), I.parse("12.5"));
    try std.testing.expectEqual(@as(?u32, null), I.parse("-1"));
    var b: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&b);
    const S = struct { n: Int(u32), m: ?Int(u8) = null };
    const r = try std.json.parseFromSliceLeaky(S, fba.allocator(), "{\"n\":\"7\",\"m\":3.0}", .{});
    try std.testing.expectEqual(@as(u32, 7), r.n.v);
    try std.testing.expectEqual(@as(u8, 3), r.m.?.v);
}

test "Str: an object's keys read one by one" {
    var b: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&b);
    var src = std.json.Scanner.initCompleteInput(fba.allocator(), "{\"a\\n\":\"x\",\"b\":[\"y\"]}");
    const o = std.json.ParseOptions{ .max_value_len = 100 };
    _ = try src.next();
    try std.testing.expectEqualStrings("a\n", (try Str.jsonParse(fba.allocator(), &src, o)).v);
    try std.testing.expectEqualStrings("x", (try Str.jsonParse(fba.allocator(), &src, o)).v);
    try std.testing.expectEqualStrings("b", (try Str.jsonParse(fba.allocator(), &src, o)).v);
    _ = try src.next();
    try std.testing.expectEqualStrings("y", (try Str.jsonParse(fba.allocator(), &src, o)).v);
    for ([_]std.json.Token{ .array_end, .object_end, .end_of_document }) |t| try std.testing.expectEqual(t, try src.next());
}

test "Str: strings only" {
    var b: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&b);
    const S = struct { a: Str, b: ?Str = null, c: Str = empty };
    const r = try std.json.parseFromSliceLeaky(S, fba.allocator(), "{\"a\":\"x\\ny\"}", .{});
    try std.testing.expectEqualStrings("x\ny", r.a.v);
    try std.testing.expect(r.b == null);
    try std.testing.expectError(error.UnexpectedToken, std.json.parseFromSliceLeaky(S, fba.allocator(), "{\"a\":[1,2]}", .{}));
}
