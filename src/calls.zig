const std = @import("std");
const Buf = @import("buf.zig").Buf;
const look = @import("look.zig");

pub const most = 1024;
pub const cap = 4 << 20;
pub const thought_cap = 256 << 10;

pub fn Short(comptime size: usize) type {
    return struct {
        b: [size]u8 = undefined,
        n: usize = 0,
        const Self = @This();
        pub fn of(s: []const u8) Self {
            var x = Self{};
            x.add(s);
            return x;
        }
        pub fn add(x: *Self, s: []const u8) void {
            var k = @min(s.len, size - x.n);
            while (k > 0 and k < s.len and s[k] & 0xC0 == 0x80) k -= 1;
            @memcpy(x.b[x.n..][0..k], s[0..k]);
            x.n += k;
        }
        pub fn get(x: *const Self) []const u8 {
            return x.b[0..x.n];
        }
    };
}

pub const Call = struct {
    id: u32 = 0,
    no: usize = 0,
    name: Short(48) = .{},
    verb: Short(24) = .{},
    mark: Short(4) = .{},
    role: look.Role = .quiet,
    result: Short(96) = .{},
    ms: u64 = 0,
    ok: bool = true,
    answer: bool = false,
    thought: bool = false,
    cut_diff: []const u8 = "",
    input: []const u8 = "",
    diff: []const u8 = "",
    output: []const u8 = "",
    own: [2]usize = .{ 0, 0 },
};

const At = struct { from: usize, input: usize, diff: usize, cut_diff: usize };
var bytes = Buf.init(cap);
var list: [most]Call = undefined;
var at: [most]At = undefined;
var n: usize = 0;
var last_id: u32 = 0;
var last_no: usize = 0;

pub fn nextId() u32 {
    last_id += 1;
    return last_id;
}

pub fn nextNo() usize {
    last_no += 1;
    return last_no;
}

pub fn add(c: Call, cut: bool) usize {
    var x = c;
    if (x.input.len + x.diff.len + x.cut_diff.len + x.output.len > cap) x.diff = "";
    if (x.input.len + x.cut_diff.len + x.output.len > cap) x.cut_diff = "";
    if (x.input.len + x.output.len > cap) x.input = "";
    x.output = x.output[0..@min(x.output.len, cap)];
    const size = x.input.len + x.diff.len + x.cut_diff.len + x.output.len;
    while (n > 0 and (n == most or bytes.len + size > cap)) dropHalf();
    at[n] = .{ .from = bytes.len, .input = x.input.len, .diff = x.diff.len, .cut_diff = x.cut_diff.len };
    for ([_][]const u8{ x.input, x.diff, x.cut_diff, x.output }) |s| bytes.add(s);
    x.no = if (cut) nextNo() else 0;
    list[n] = x;
    n += 1;
    return last_no;
}

fn dropHalf() void {
    const h = (n + 1) / 2;
    const from = if (h < n) at[h].from else bytes.len;
    const all = bytes.items();
    std.mem.copyForwards(u8, all[0 .. all.len - from], all[from..]);
    bytes.truncate(all.len - from);
    for (h..n) |i| {
        list[i - h] = list[i];
        at[i - h] = at[i];
        at[i - h].from -= from;
    }
    n -= h;
}

pub fn count() usize {
    return n;
}

pub fn get(i: usize) Call {
    var x = list[i];
    const a = at[i];
    const end = if (i + 1 < n) at[i + 1].from else bytes.len;
    const s = bytes.items()[a.from..end];
    x.input = s[0..a.input];
    x.diff = s[a.input..][0..a.diff];
    x.cut_diff = s[a.input + a.diff ..][0..a.cut_diff];
    x.output = s[a.input + a.diff + a.cut_diff ..];
    return x;
}

pub fn numbered(no: usize) ?Call {
    var i = n;
    while (i > 0) {
        i -= 1;
        if (list[i].no == no) return get(i);
    }
    return null;
}

pub fn newestCall() ?usize {
    var i = n;
    while (i > 0) {
        i -= 1;
        if (!list[i].thought) return i;
    }
    return null;
}

pub fn index(id: u32) ?usize {
    for (list[0..n], 0..) |*c, i| if (c.id == id and id != 0) return i;
    return null;
}

pub const Side = enum { before, after };
pub fn beside(i: usize, by: Side) ?usize {
    var k = i;
    while (if (by == .before) k > 0 else k + 1 < n) {
        k = if (by == .before) k - 1 else k + 1;
        if (list[k].id != 0) return k;
    }
    return null;
}

pub fn clear() void {
    bytes.reset();
    n = 0;
    last_id = 0;
    last_no = 0;
}
