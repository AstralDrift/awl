const std = @import("std");
const Buf = @import("buf.zig").Buf;
const look = @import("look.zig");
const ledger = @import("ledger.zig");
const fit = @import("fit.zig");

pub const Item = enum { done, skipped, doing, open };
pub const widest_part = 12;

pub fn itemOf(line: []const u8) ?Item {
    if (line.len < 4) return null;
    return switch (line[1]) {
        'x' => .done,
        '-' => .skipped,
        '>' => .doing,
        else => .open,
    };
}

const Paint = struct {
    b: *Buf,
    color: bool,
    role: ?look.Role = null,

    fn cells(p: *Paint, i: Item, n: usize) void {
        const role: look.Role = switch (i) {
            .done => .ok,
            .skipped => .quiet,
            .doing => .live,
            .open => .faint,
        };
        if (p.color and p.role != role) {
            p.b.add("\x1b[0m");
            p.b.add(look.on(role, .none, .{}));
        }
        p.role = role;
        for (0..n) |_| p.b.add(if (i == .open) "─" else "━");
    }
};

pub fn bar(b: *Buf, items: []const Item, cols: usize, color: bool) void {
    if (items.len == 0 or cols == 0) return;
    var p = Paint{ .b = b, .color = color };
    const one_cell_each = 2 * items.len - 1;
    if (cols >= one_cell_each) {
        const part = @min((cols + 1) / items.len - 1, widest_part);
        for (items, 0..) |i, n| {
            if (n > 0) b.byte(' ');
            p.cells(i, part);
        }
    } else {
        var finished: usize = 0;
        var doing: usize = 0;
        for (items) |i| switch (i) {
            .done, .skipped => finished += 1,
            .doing => doing += 1,
            .open => {},
        };
        const full = finished * cols / items.len;
        const now = @min(@max(doing * cols / items.len, @intFromBool(doing > 0)), cols - full);
        p.cells(.done, full);
        p.cells(.doing, now);
        p.cells(.open, cols - full - now);
    }
    if (color) b.add("\x1b[0m");
}

pub fn row(b: *Buf, mark: []const u8, i: Item, text: []const u8, time: []const u8, w: usize, color: bool) void {
    const indent = ledger.quote + 2;
    const whole = indent + fit.cols(text) + 1 + ledger.time_cols;
    const m = if (whole <= ledger.near) @min(w, ledger.near) else ledger.measure(w + 1);
    const timed = time.len > 0 and m >= indent + 20 + ledger.time_cols;
    const doing = i == .doing;
    const on = if (color) look.on(if (doing) .live else .quiet, .none, .{}) else "";
    const said = if (color) look.on(if (doing) .strong else .text, .none, .{}) else "";
    b.print("     {s}{s} {s}", .{ on, mark, said });
    var col = indent + fit.addRow(b, text, (if (timed) m - ledger.time_cols - 1 else w) -| indent);
    if (timed) {
        if (color) b.add(look.on(.quiet, .none, .{}));
        while (col + time.len < m) : (col += 1) b.byte(' ');
        b.add(time);
    }
    if (color) b.add("\x1b[0m");
}
