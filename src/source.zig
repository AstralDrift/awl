const std = @import("std");
const Buf = @import("buf.zig").Buf;

pub const Kind = enum(u8) { row, line, table, rule, done, prompt };

pub const mark = "\x1b[=";
pub const end = mark ++ "z";
pub const most = 24 << 10;
const chunk = 1024;

pub const Pack = struct {
    b: Buf = Buf.init(2 * most),

    pub fn of(k: Kind) Pack {
        var p = Pack{};
        p.b.byte(@intFromEnum(k));
        return p;
    }
    pub fn free(p: *Pack) void {
        p.b.free();
    }
    pub fn num(p: *Pack, n: usize) void {
        p.b.add(std.mem.asBytes(&@as(u64, n)));
    }
    pub fn str(p: *Pack, s: []const u8) void {
        p.num(s.len);
        p.b.add(s);
    }
};

pub const Unpack = struct {
    s: []const u8,

    pub fn kind(u: *Unpack) Kind {
        defer u.s = u.s[1..];
        return @enumFromInt(u.s[0]);
    }
    pub fn num(u: *Unpack) usize {
        defer u.s = u.s[8..];
        return @intCast(std.mem.readInt(u64, u.s[0..8], .little));
    }
    pub fn str(u: *Unpack) []const u8 {
        const n = u.num();
        defer u.s = u.s[n..];
        return u.s[0..n];
    }
};

pub fn chunks(payload: []const u8) usize {
    return std.math.divCeil(usize, payload.len, chunk) catch unreachable;
}

pub fn chunkMark(payload: []const u8, i: usize, b: *[2 * chunk + 8]u8) []const u8 {
    const s = payload[i * chunk .. @min(payload.len, (i + 1) * chunk)];
    @memcpy(b[0..mark.len], mark);
    for (s, 0..) |c, k| {
        b[mark.len + 2 * k] = 0x30 + (c >> 4);
        b[mark.len + 2 * k + 1] = 0x30 + (c & 15);
    }
    const n = mark.len + 2 * s.len;
    b[n] = if (i == 0) 's' else 't';
    return b[0 .. n + 1];
}

pub fn addMarks(b: *Buf, payload: []const u8) void {
    var mb: [2 * chunk + 8]u8 = undefined;
    for (0..chunks(payload)) |i| b.add(chunkMark(payload, i, &mb));
}

pub fn decode(nibbles: []const u8, b: *Buf) void {
    var i: usize = 0;
    while (i + 1 < nibbles.len) : (i += 2) b.byte((nibbles[i] & 15) << 4 | (nibbles[i + 1] & 15));
}

pub const Line = struct {
    text: []const u8,
    lead: []const u8 = "",
    head: usize = 0,
    tint: []const u8 = "",
    fill: usize = 0,
    few: bool = true,

    pub fn pack(l: Line) Pack {
        var p = Pack.of(.line);
        p.str(l.text);
        p.str(l.lead);
        p.num(l.head);
        p.str(l.tint);
        p.num(l.fill);
        p.num(@intFromBool(l.few));
        return p;
    }

    pub fn unpack(u: *Unpack) Line {
        return .{ .text = u.str(), .lead = u.str(), .head = u.num(), .tint = u.str(), .fill = u.num(), .few = u.num() == 1 };
    }
};

pub fn add(b: *Buf, p: *const Pack, cols: usize, marked: bool) void {
    addPayload(b, p.b.items(), cols, marked);
}

pub fn addPayload(b: *Buf, payload: []const u8, cols: usize, marked_: bool) void {
    const marked = marked_ and payload.len <= most;
    if (marked) addMarks(b, payload);
    const from = b.len;
    draw(payload, cols, b);
    if (b.len > from and b.items()[b.len - 1] == '\n') b.truncate(b.len - 1);
    if (marked) b.print(end ++ mark ++ "{d}w", .{cols});
    b.byte('\n');
}

const draw = &@import("ui.zig").drawSource;
