//! The welcome emblem: an owl whose beak is an awl point and whose eyes are two punched
//! holes, shaded in the ramp " .:-=+*#%@". tui.welcome draws it once on a fresh start in a
//! terminal with room for it. It climbs the ramp and a shimmer runs down it (~1.6 s) above a prompt
//! that is already in use (tui.owlTick); then it is text like any other and scrolls away.
const std = @import("std");
const ui = @import("ui.zig");
const Buf = @import("buf.zig").Buf;

const ramp = " .:-=+*#%@";
const art = [_][]const u8{
    ".#                     #.",
    ":@*                   *@:",
    "=@@#=:.           .:=#@@=",
    "+@@@@%#*+=-:::-=+*#%@@@@+",
    "*@@%+-:..:-=*=-:..:-+%@@*",
    "#@%-       :@:       -%@#",
    "#@#.       .@.       .#@#",
    "#@%-       :@:       -%@#",
    "*@@%+-:..:-=@=-:..:-+%@@*",
    "=@@@@%#*+=-.@.-=+*#%@@@@=",
    " *@@@@@%%#=.@.=#%%@@@@@*",
    "  =%@@@@%#- % -#%@@@@%=",
    "   .-+*#%#: * :#%#*+-.",
    "            -",
    "            .",
};
pub const h = art.len;
pub const w = 25;
const mid = w / 2;
const indent = "  ";

/// The art is symmetric, so only its left half and the centre column are stored, two cells
/// to a byte (a level 0-9 in each nibble). Only these bytes are in the binary; `art` is read
/// at compile time.
const half = mid + 1;
const packed_cells = blk: {
    @setEvalBranchQuota(20000);
    var out: [(h * half + 1) / 2]u8 = @splat(0);
    for (art, 0..) |row, r| for (0..half) |c| {
        const ch = if (c < row.len) row[c] else ' ';
        const lv: u8 = std.mem.indexOfScalar(u8, ramp, ch) orelse @compileError("not in the ramp");
        const i = r * half + c;
        out[i / 2] |= lv << @intCast(i % 2 * 4);
    };
    break :blk out;
};

fn levels() [h][w]u8 {
    var g: [h][w]u8 = undefined;
    for (0..h) |r| for (0..half) |c| {
        const i = r * half + c;
        const lv = packed_cells[i / 2] >> @intCast(i % 2 * 4) & 15;
        g[r][c] = lv;
        g[r][w - 1 - c] = lv;
    };
    return g;
}

pub const frames = 40; // 40 ms each
const reveal = 24; // frames of the climb; the shimmer runs in the rest

/// Room for the emblem, the text under it, the prompt and some of the conversation.
pub fn fits(rows: usize, cols: usize) bool {
    return rows >= h + 13 and cols >= w + indent.len + 2;
}

/// Row `r` of frame `t` (0 ≤ t < frames; `frames` or more is the finished emblem). A cell climbs the ramp from
/// blank to its level, the top centre first; then a bright band runs down the owl.
fn rowAt(b: *Buf, row: *const [w]u8, r: usize, t: usize) void {
    b.add(indent);
    var cur: u8 = 0; // 0 none, 1 muted, 2 accent, 3 bright
    for (row, 0..) |l, c| {
        const dx = if (c > mid) c - mid else mid - c;
        const delay = (r * 2 + dx) / 3;
        const shown = if (t >= frames) l else @min(l, t -| delay);
        const band = r + dx / 2; // the shimmer's diagonal: a V down from the top
        const pos = (t -| reveal) * 2;
        const lit = t >= reveal and t < frames and band + 2 >= pos and band <= pos;
        const want: u8 = if (shown == 0) cur else if (lit) 3 else if (l <= 3) 1 else 2;
        if (want != cur) {
            b.add(switch (want) {
                1 => ui.muted(),
                2 => ui.accent(),
                else => ui.fg(),
            });
            cur = want;
        }
        b.byte(ramp[shown]);
    }
    b.add(ui.plain());
}

/// The finished emblem as lines of output.
pub fn print() void {
    const g = levels();
    var b = Buf.init(4 << 10);
    defer b.free();
    for (&g, 0..) |*row, r| {
        b.truncate(0);
        rowAt(&b, row, r, frames);
        ui.raw(b.items());
    }
}

/// Frame `t` over frame `was`, `up` rows above the cursor, as one update that leaves the cursor where it is.
/// Only rows that differ are written; nothing at all when none does.
pub fn paint(b: *Buf, t: usize, was: usize, up: usize) void {
    const g = levels();
    var x = Buf.init(4 << 10);
    defer x.free();
    var down: usize = 0; // rows passed since the last one written
    var any = false;
    for (&g, 0..) |*row, r| {
        x.truncate(0);
        rowAt(&x, row, r, was);
        const n = x.len;
        rowAt(&x, row, r, t);
        if (std.mem.eql(u8, x.items()[0..n], x.items()[n..])) {
            down += 1;
            continue;
        }
        if (!any) b.print("\x1b[?2026h\x1b7\x1b[?25l\x1b[{d}A\r", .{up - down}) else b.print("\x1b[{d}B\r", .{down});
        any = true;
        b.add(x.items()[n..]);
        down = 1;
    }
    if (any) b.add("\x1b8\x1b[?25h\x1b[?2026l");
}

test "the emblem is symmetric, in the ramp, and packed in half" {
    for (art) |row| {
        var full: [w]u8 = @splat(' ');
        @memcpy(full[0..row.len], row);
        var rev = full;
        std.mem.reverse(u8, &rev);
        try std.testing.expectEqualStrings(&full, &rev);
    }
    try std.testing.expectEqual(98, packed_cells.len); // half the cells, two to a byte
    const g = levels();
    for (art, g) |row, lv| for (lv, 0..) |l, c| // the packing loses nothing
        try std.testing.expectEqual(if (c < row.len) row[c] else ' ', ramp[l]);
    try std.testing.expectEqual(@as(u8, 0), g[6][mid - 2]); // an eye: a hole
    try std.testing.expectEqual(@as(u8, 9), g[9][mid]); // the awl point, darkest...
    try std.testing.expectEqual(@as(u8, 1), g[14][mid]); // ...fading to its tip
}

test "the animation climbs to the art and ends on it; a frame writes only the rows that differ" {
    const saved = ui.color;
    defer ui.color = saved;
    ui.color = false; // no escapes
    const g = levels();
    var b = Buf.init(4 << 10);
    defer b.free();
    for (&g, 0..) |*row, r| {
        var prev: [w + indent.len]u8 = @splat(' ');
        for (0..frames + 1) |t| { // every cell's character only climbs the ramp
            b.truncate(0);
            rowAt(&b, row, r, t);
            if (t == 0) try std.testing.expectEqualStrings(&prev, b.items());
            for (prev, b.items()) |a, c| try std.testing.expect(std.mem.indexOfScalar(u8, ramp, c).? >= std.mem.indexOfScalar(u8, ramp, a).?);
            @memcpy(&prev, b.items());
            if (t >= reveal - 1) try std.testing.expectEqualStrings(art[r], std.mem.trimEnd(u8, prev[indent.len..], " ")); // done before the shimmer
        }
    }
    b.truncate(0);
    paint(&b, 1, 0, 20); // only the top centre has begun
    try std.testing.expectEqual(@as(usize, 0), b.len);
    paint(&b, frames, frames - 1, 20);
    try std.testing.expectEqual(@as(usize, 0), b.len);
    paint(&b, frames, 0, 20);
    try std.testing.expect(std.mem.startsWith(u8, b.items(), "\x1b[?2026h\x1b7\x1b[?25l\x1b[20A\r  .#"));
    try std.testing.expect(std.mem.endsWith(u8, b.items(), ".\x1b8\x1b[?25h\x1b[?2026l") or std.mem.endsWith(u8, b.items(), " \x1b8\x1b[?25h\x1b[?2026l"));
    try std.testing.expectEqual(@as(usize, h - 1), std.mem.count(u8, b.items(), "\x1b[1B\r"));
}

test "fits wants room for the emblem and the text" {
    try std.testing.expect(fits(40, 100));
    try std.testing.expect(!fits(24, 80));
    try std.testing.expect(!fits(40, 26));
}
