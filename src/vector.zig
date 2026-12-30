const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const look = @import("look.zig");
const Buf = @import("buf.zig").Buf;

const data = @embedFile("vector.frames");
pub const frames = 18;
const mark = frames;
pub const step = 50 * std.time.ns_per_ms;
pub const rows = 7;
pub const answer_ns = 250 * std.time.ns_per_ms;
const id = 6387564;

fn number() u32 {
    return 0x61000000 + @as(u32, @intCast(linux.getpid())) * 2;
}

pub const question = std.fmt.comptimePrint("\x1b_Gi={d},s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\", .{id});

pub const Mode = enum { auto, vector, ascii, text, off };
pub fn mode() Mode {
    return std.meta.stringToEnum(Mode, sys.getenv("AWL_WELCOME") orelse "") orelse .auto;
}

pub fn wanted() bool {
    const m = mode();
    if (m != .auto and m != .vector or look.mono) return false;
    const term = sys.getenv("TERM") orelse "";
    for ([_][]const u8{ "tmux", "screen", "linux", "dumb" }) |x| if (std.mem.startsWith(u8, term, x)) return false;
    if (sys.getenv("TMUX") != null or sys.getenv("STY") != null) return false;
    return m == .vector or sys.getenv("SSH_CONNECTION") == null;
}

const Palette = [14]look.Rgb;
const alpha = [_]u8{0} ++ [_]u8{255} ** 9 ++ [_]u8{128} ** 4;
fn palette() Palette {
    const c = look.ground();
    const white = look.Rgb{ 255, 255, 255 };
    const light = !look.dark();
    const brow = if (light) c.fg else mix(c.fg, white, 25);
    const cheek = mix(brow, c.bg, 28);
    const shade = mix(brow, c.bg, if (light) 51 else 57);
    const amber = look.Rgb{ 0xff, 0xb4, 0x2e };
    return .{
        .{ 0, 0, 0 },
        brow,
        cheek,
        shade,
        if (light) .{ 0x1b, 0x21, 0x30 } else mix(c.bg, .{ 0, 0, 0 }, 46),
        amber,
        .{ 0x10, 0x15, 0x1f },
        .{ 0xff, 0xcf, 0x79 },
        mix(brow, white, 45),
        if (light) .{ 0xb9, 0x74, 0x12 } else amber,
        brow,
        cheek,
        shade,
        amber,
    };
}

fn mix(a: look.Rgb, b: look.Rgb, weight: u32) look.Rgb {
    var c: look.Rgb = undefined;
    for (&c, a, b) |*x, p, q| x.* = @intCast((@as(u32, p) * (100 - weight) + @as(u32, q) * weight + 50) / 100);
    return c;
}

fn image(index: usize) []const u8 {
    var at: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        const n = std.mem.readInt(u16, data[at..][0..2], .little);
        if (i == index) return data[at + 2 ..][0..n];
        at += 2 + n;
    }
}

fn chunk(b: *Buf, name: *const [4]u8, body: []const u8) void {
    var n: [4]u8 = undefined;
    std.mem.writeInt(u32, &n, @intCast(body.len), .big);
    b.add(&n);
    const at = b.len;
    b.add(name);
    b.add(body);
    std.mem.writeInt(u32, &n, std.hash.Crc32.hash(b.items()[at..]), .big);
    b.add(&n);
}

fn png(b: *Buf, index: usize, colors: Palette) void {
    b.add("\x89PNG\r\n\x1a\n");
    chunk(b, "IHDR", &.{ 0, 0, 0, 160, 0, 0, 0, 108, 8, 3, 0, 0, 0 });
    chunk(b, "PLTE", @ptrCast(&colors));
    chunk(b, "tRNS", &alpha);
    chunk(b, "IDAT", image(index));
    chunk(b, "IEND", "");
}

fn send(b: *Buf, index: usize, colors: Palette, name: u32, quiet: u8, high: usize) void {
    var p = Buf.init(4096);
    defer p.free();
    png(&p, index, colors);
    b.print("\x1b_Ga=T,f=100,q={d},i={d},p=1,C=1,c={d},r={d};", .{ quiet, name, width(high), high });
    const n = std.base64.standard.Encoder.calcSize(p.len);
    _ = std.base64.standard.Encoder.encode(b.extend(n), p.items());
    b.add("\x1b\\");
}

fn width(high: usize) usize {
    var ws: std.posix.winsize = undefined;
    const known = linux.errno(linux.ioctl(sys.stdout, linux.T.IOCGWINSZ, @intFromPtr(&ws))) == .SUCCESS and ws.xpixel >= ws.col and ws.ypixel >= ws.row and ws.col > 0 and ws.row > 0;
    const cell = if (known) [2]usize{ ws.xpixel / ws.col, ws.ypixel / ws.row } else [2]usize{ 1, 2 };
    return std.math.clamp((high * cell[1] * 160 + cell[0] * 54) / (cell[0] * 108), high, high * 4);
}

var painted = false;

pub fn paint(b: *Buf, t: usize, up: usize) void {
    painted = true;
    b.print("\x1b[?2026h\x1b7\x1b[{d}A\r", .{up});
    send(b, t - 1, palette(), number(), 0, rows);
    b.add("\x1b8\x1b[?2026l");
}

pub fn takeOff(b: *[48]u8) []const u8 {
    if (!painted) return "";
    painted = false;
    return remove(b, number());
}

fn remove(b: *[48]u8, name: u32) []const u8 {
    return std.fmt.bufPrint(b, "\x1b_Ga=d,d=I,q=2,i={d}\x1b\\", .{name}) catch unreachable;
}

const corner_rows = 3;
const Place = struct { row: usize, col: usize, colors: Palette };
var place: ?Place = null;

pub fn corner(b: *Buf, h: usize, w: usize, used: [corner_rows]usize) void {
    const wide = width(corner_rows);
    const fits = look.graphics and h >= 18 and w >= 60 and std.mem.max(usize, &used) + wide + 4 <= w;
    if (!fits) return b.add(hide());
    const next = Place{ .row = h - corner_rows, .col = w - wide, .colors = palette() };
    if (place) |p| if (std.meta.eql(p, next)) return;
    place = next;
    b.print("\x1b[{d};{d}H", .{ next.row, next.col });
    send(b, mark, next.colors, number() + 1, 2, corner_rows);
}

pub fn cornerRows() usize {
    return if (place == null) 0 else corner_rows + 1;
}

pub fn hide() []const u8 {
    if (place == null) return "";
    place = null;
    const S = struct {
        var b: [48]u8 = undefined;
    };
    return remove(&S.b, number() + 1);
}

test "every picture is a whole PNG in one small packet, with dark pupils on any ground" {
    const t = std.testing;
    defer look.pretend(null, .{ 200, 200, 200 });
    var end: usize = 0;
    for (0..frames + 1) |i| end += 2 + image(i).len;
    try t.expectEqual(data.len, end);
    for ([_][2]look.Rgb{ .{ .{ 0x1a, 0x1b, 0x26 }, .{ 0xa9, 0xb1, 0xd6 } }, .{ .{ 0xef, 0xf1, 0xf5 }, .{ 0x4c, 0x4f, 0x69 } } }) |c| {
        look.pretend(c[0], c[1]);
        const p = palette();
        try t.expectEqual(look.Rgb{ 0x10, 0x15, 0x1f }, p[6]);
        try t.expect(look.contrast(p[1], c[0]) > 4.5);
        try t.expect(look.contrast(p[5], p[6]) > 7);
        try t.expect(look.contrast(p[5], p[4]) > 7);
        try t.expect(look.contrast(p[9], c[0]) > 3);
        var b = Buf.init(16 << 10);
        defer b.free();
        for (0..frames + 1) |i| {
            b.truncate(0);
            png(&b, i, p);
            try t.expectEqualStrings("PLTE", b.items()[37..41]);
            try t.expectEqualSlices(u8, &p[1], b.items()[44..47]);
            try t.expectEqual(std.hash.Crc32.hash(b.items()[37..83]), std.mem.readInt(u32, b.items()[83..87], .big));
            b.truncate(0);
            paint(&b, @max(i, 1), 9);
            try t.expect(b.len < 2048);
        }
    }
}

test "the corner owl is drawn once, taken away when text needs the room, and drawn again" {
    const t = std.testing;
    look.graphics = true;
    defer look.graphics = false;
    var b = Buf.init(16 << 10);
    defer b.free();
    corner(&b, 40, 100, .{ 0, 30, 60 });
    try t.expect(std.mem.startsWith(u8, b.items(), "\x1b[37;"));
    b.truncate(0);
    corner(&b, 40, 100, .{ 0, 40, 60 });
    try t.expectEqual(@as(usize, 0), b.len);
    corner(&b, 40, 100, .{ 0, 95, 60 });
    var name: [48]u8 = undefined;
    try t.expectEqualStrings(try std.fmt.bufPrint(&name, "\x1b_Ga=d,d=I,q=2,i={d}\x1b\\", .{number() + 1}), b.items());
    b.truncate(0);
    corner(&b, 40, 100, .{ 0, 95, 60 });
    try t.expectEqual(@as(usize, 0), b.len);
    corner(&b, 40, 100, .{ 0, 5, 60 });
    try t.expect(b.len > 500 and b.len < 2048);
    try t.expect(hide().len > 0 and hide().len == 0);
}
