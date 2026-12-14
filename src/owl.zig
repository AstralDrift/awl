//! The welcome emblem: an owl whose beak is an awl point and whose eyes are two punched
//! holes, shaded in the ramp " .:-=+*#%@". tui.welcome draws it once on a fresh start in a
//! terminal with room for it; it climbs the ramp and a shimmer runs down it (~1.6 s), and a
//! key press ends that at once, leaving the key for the editor.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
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

/// Frame `t` (0 ≤ t < frames; `frames` or more is the finished emblem) as h rows, each
/// ending in "\x1b[K\n". A cell climbs the ramp from blank to its level, the top centre
/// first; then a bright band runs down the owl.
pub fn frame(b: *Buf, t: usize) void {
    const g = levels();
    for (g, 0..) |row, r| {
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
        b.add("\x1b[K\n");
    }
}

/// Draw the emblem. `animate`: the climb and the shimmer first, cut short by a key press.
/// Without it (NO_COLOR, the full-screen view) only the finished rows, through ui.raw.
/// False when the terminal was resized too small for it mid-animation: the rows drawn so far
/// are cleared and nothing else is drawn.
pub fn show(animate: bool) bool {
    var b = Buf.init(64 << 10);
    defer b.free();
    if (animate) {
        b.add("\n" ** h);
        b.print("\x1b[{d}A", .{h});
        ui.write(b.items());
        const start = sys.nowNs();
        var t: usize = 0;
        while (t < frames) : (t += 1) {
            if (!fits(sys.termRows(), sys.termCols())) { // rows would wrap and the cursor-up count be wrong
                ui.write("\x1b[J");
                return false;
            }
            b.reset();
            frame(&b, t);
            b.print("\x1b[{d}A", .{h});
            ui.write(b.items());
            const next = start + (t + 1) * 40 * std.time.ns_per_ms;
            const left = next -| sys.nowNs();
            var p = [1]linux.pollfd{.{ .fd = sys.stdin, .events = linux.POLL.IN, .revents = 0 }};
            if (linux.poll(&p, 1, @intCast(left / std.time.ns_per_ms)) > 0 and p[0].revents != 0) break; // a key: stop here, the editor reads it
        }
    }
    b.reset();
    frame(&b, frames);
    var it = std.mem.splitScalar(u8, b.items(), '\n');
    while (it.next()) |row| if (row.len > 0) ui.raw(row[0 .. row.len - 3]); // without the "\x1b[K"
    return true;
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

test "the animation climbs to the art and ends on it" {
    const saved = ui.color;
    defer ui.color = saved;
    ui.color = false; // no escapes but the line ends
    var b = Buf.init(64 << 10);
    defer b.free();
    frame(&b, 0);
    try std.testing.expectEqualStrings(("  " ++ " " ** w ++ "\x1b[K\n") ** h, b.items());
    var prev = Buf.init(64 << 10);
    defer prev.free();
    for (1..frames + 1) |t| { // every cell's character only climbs the ramp
        prev.reset();
        prev.add(b.items());
        b.reset();
        frame(&b, t);
        for (prev.items(), b.items()) |a, c| {
            const ia = std.mem.indexOfScalar(u8, ramp, a) orelse continue;
            try std.testing.expect(std.mem.indexOfScalar(u8, ramp, c).? >= ia);
        }
    }
    var it = std.mem.splitScalar(u8, b.items(), '\n');
    for (art) |row| {
        const got = it.next().?;
        try std.testing.expectEqualStrings(row, std.mem.trimEnd(u8, got[2 .. got.len - 3], " "));
    }
    b.reset();
    frame(&b, reveal - 1); // the climb is done before the shimmer starts
    try std.testing.expect(std.mem.indexOf(u8, b.items(), "=@@@@%#*+=-.@.-=+*#%@@@@=") != null);
}

test "fits wants room for the emblem and the text" {
    try std.testing.expect(fits(40, 100));
    try std.testing.expect(!fits(24, 80));
    try std.testing.expect(!fits(40, 26));
}
