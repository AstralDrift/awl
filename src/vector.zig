const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const ui = @import("ui.zig");

const frames = @embedFile("vector.frames");
const count = 18;
const step = 50 * std.time.ns_per_ms;
pub const reserve = "\r\n" ** 7;
pub var palette = Palette{};

pub const Palette = struct {
    light: bool = false,
    background: u24 = 0x1a1b26,
    foreground: u24 = 0xc0caf5,

    pub fn set(self: *Palette, key: []const u8, value: []const u8) void {
        if (std.mem.eql(u8, key, "mode")) self.light = std.mem.eql(u8, value, "light");
        const h = std.mem.trimStart(u8, value, "#");
        if (h.len != 6) return;
        const rgb = std.fmt.parseInt(u24, h, 16) catch return;
        if (std.mem.eql(u8, key, "background")) self.background = rgb;
        if (std.mem.eql(u8, key, "foreground") or std.mem.eql(u8, key, "bright_foreground")) self.foreground = rgb;
    }

    fn mix(a: u24, b: u24, weight: u32) u24 {
        var result: u24 = 0;
        inline for (.{ 0, 8, 16 }) |shift| {
            const x: u32 = (a >> shift) & 255;
            const y: u32 = (b >> shift) & 255;
            result |= @as(u24, @intCast((x * (100 - weight) + y * weight + 50) / 100)) << shift;
        }
        return result;
    }

    fn tint(self: Palette, png: []u8) void {
        const fg = self.foreground;
        const bg = self.background;
        const colors = [_]u24{ 0, fg, mix(fg, bg, 28), mix(fg, bg, if (self.light) 51 else 57), if (self.light) 0x1b2130 else mix(bg, 0, 46), 0xffb42e, 0x10151f, 0xffcf79, mix(fg, 0xffffff, 45) };
        for (colors, 0..) |c, i| std.mem.writeInt(u24, png[41 + 3 * i ..][0..3], c, .big);
        std.mem.writeInt(u32, png[68..72], std.hash.Crc32.hash(png[37..68]), .big);
    }
};

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn enabled(mode: []const u8) bool {
    if (ui.no_color or !ui.color or sys.termRows() < 18 or sys.termCols() < 40) return false;
    const term = sys.getenv("TERM") orelse "";
    if (eq(term, "dumb")) return false;
    if (eq(mode, "vector")) return true;
    if (!eq(mode, "auto") and !eq(mode, "on")) return false;
    if (sys.getenv("TMUX") != null or sys.getenv("STY") != null or sys.getenv("SSH_CONNECTION") != null) return false;
    return eq(term, "xterm-ghostty") or eq(term, "xterm-kitty");
}

fn decode(index: usize, buf: *[2800]u8) ![]u8 {
    var it = std.mem.tokenizeScalar(u8, frames, '\n');
    var i: usize = 0;
    while (it.next()) |s| : (i += 1) {
        if (i != index) continue;
        const decoder = std.base64.standard.Decoder;
        const n = try decoder.calcSizeForSlice(s);
        if (n > buf.len or n < 72) return error.InvalidFrame;
        try decoder.decode(buf[0..n], s);
        return buf[0..n];
    }
    return error.InvalidFrame;
}

pub const Animation = struct {
    start: u64,
    rows: u16,
    cols: u16,
    id: u32,

    pub fn init() Animation {
        const now = sys.nowNs();
        return .{ .start = now, .rows = sys.termRows(), .cols = sys.termCols(), .id = @as(u32, @truncate(now)) | 1 };
    }

    pub fn timeout(self: Animation) i32 {
        const elapsed = sys.nowNs() -| self.start;
        if (elapsed >= count * step) return 0;
        return @intCast((step - elapsed % step + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
    }

    pub fn draw(self: Animation, finish: bool) bool {
        if (sys.termRows() != self.rows or sys.termCols() != self.cols) return false;
        const n = if (finish) count else @min(count, (sys.nowNs() -| self.start) / step);
        if (n == 0) return true;
        var p = [_]linux.pollfd{.{ .fd = sys.stdout, .events = linux.POLL.OUT, .revents = 0 }};
        if (linux.poll(&p, 1, 0) != 1 or p[0].revents & linux.POLL.OUT == 0) return false;
        var pixels: [2800]u8 = undefined;
        const png = decode(n - 1, &pixels) catch return false;
        palette.tint(png);
        var packet: [4096]u8 = undefined;
        const header = std.fmt.bufPrint(&packet, "\x1b7\x1b[7A\r\x1b[2C\x1b_Ga=T,f=100,q=2,C=1,i={d},p=1,c=20,r=7;", .{self.id}) catch return false;
        const body = std.base64.standard.Encoder.encode(packet[header.len..], png);
        const end = header.len + body.len;
        @memcpy(packet[end..][0..4], "\x1b\\\x1b8");
        ui.write(packet[0 .. end + 4]);
        return n < count;
    }
};

test "Vector frames fit a single Kitty packet and recoloring preserves the PNG" {
    var buf: [2800]u8 = undefined;
    for (0..count) |i| {
        const png = try decode(i, &buf);
        try std.testing.expectEqualStrings("PLTE", png[37..41]);
        try std.testing.expectEqual(27, std.mem.readInt(u32, png[33..37], .big));
        const pal = Palette{ .light = true, .foreground = 0x4c4f69 };
        pal.tint(png);
        try std.testing.expectEqual(pal.foreground, std.mem.readInt(u24, png[44..47], .big));
        try std.testing.expectEqual(0x10151f, std.mem.readInt(u24, png[59..62], .big));
        try std.testing.expectEqual(std.hash.Crc32.hash(png[37..68]), std.mem.readInt(u32, png[68..72], .big));
    }
    try std.testing.expectError(error.InvalidFrame, decode(count, &buf));
}
