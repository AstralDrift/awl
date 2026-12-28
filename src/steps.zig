const std = @import("std");
const Buf = @import("buf.zig").Buf;
const ledger = @import("ledger.zig");

pub const Kind = enum { edit, command, read, search, subagent, call, thought };
const kinds = std.enums.values(Kind);

const Counts = struct {
    of: [kinds.len]usize = @splat(0),
    plus: usize = 0,
    minus: usize = 0,
    ms: u64 = 0,

    fn total(c: *const Counts) usize {
        var n: usize = 0;
        for (c.of) |k| n += k;
        return n;
    }
};

pub const Step = struct { kind: Kind, id: u32, row: []const u8, ms: u64, plus: usize = 0, minus: usize = 0, printed: bool = true };

pub const max_steps = 1024;
pub const max_kept = 1024;

var counts = Counts{};
var ids: [max_steps]u32 = undefined;
var printed: [max_steps]u32 = undefined;
var n_ids: usize = 0;
var n_printed: usize = 0;
var rows = Buf.init(1 << 20);

const Kept = struct { no: usize, counts: Counts, rows_end: usize, ids_end: usize };
var kept: [max_kept]Kept = undefined;
var n_kept: usize = 0;
var kept_rows = Buf.init(16 << 20);
var kept_ids = Buf.init(4 << 20);

pub fn add(s: Step) bool {
    if (n_ids == max_steps or rows.len + s.row.len + 1 > rows.cap) return false;
    rows.add(s.row);
    rows.byte('\n');
    ids[n_ids] = s.id;
    n_ids += 1;
    if (s.printed) {
        printed[n_printed] = s.id;
        n_printed += 1;
    }
    counts.of[@intFromEnum(s.kind)] += 1;
    counts.plus += s.plus;
    counts.minus += s.minus;
    counts.ms += s.ms;
    return true;
}

pub fn reset() void {
    counts = .{};
    n_ids = 0;
    n_printed = 0;
    rows.truncate(0);
}

pub fn onScreen() []const u32 {
    return printed[0..n_printed];
}

pub fn worthFolding() bool {
    return n_printed > 0 and counts.total() > 1 and n_kept < max_kept and
        kept_rows.len + rows.len <= kept_rows.cap and kept_ids.len + n_ids * 4 <= kept_ids.cap;
}

pub fn keep(no: usize) void {
    kept_rows.add(rows.items());
    kept_ids.add(std.mem.sliceAsBytes(ids[0..n_ids]));
    kept[n_kept] = .{ .no = no, .counts = counts, .rows_end = kept_rows.len, .ids_end = kept_ids.len };
    n_kept += 1;
}

pub fn dropLast() void {
    n_kept -= 1;
    const before = if (n_kept > 0) kept[n_kept - 1] else Kept{ .no = 0, .counts = .{}, .rows_end = 0, .ids_end = 0 };
    kept_rows.truncate(before.rows_end);
    kept_ids.truncate(before.ids_end);
}

pub fn forget() void {
    reset();
    n_kept = 0;
    kept_rows.reset();
    kept_ids.reset();
}

pub fn numberAt(i: usize) ?usize {
    return if (i < n_kept) kept[i].no else null;
}

pub fn draw(no: usize, open: bool, color: bool, cols: usize, to: *Buf, owners: *Buf) bool {
    const i = for (kept[0..n_kept], 0..) |*k, i| {
        if (k.no == no) break i;
    } else return false;
    const k = &kept[i];
    summary(to, &k.counts, open, color, cols);
    owners.add(std.mem.asBytes(&@as(u32, 0)));
    if (!open) return true;
    to.add(kept_rows.items()[if (i == 0) 0 else kept[i - 1].rows_end..k.rows_end]);
    owners.add(kept_ids.items()[if (i == 0) 0 else kept[i - 1].ids_end..k.ids_end]);
    return true;
}

fn summary(to: *Buf, c: *const Counts, open: bool, color: bool, cols: usize) void {
    var tb: [256]u8 = undefined;
    var n: usize = 0;
    var split: usize = 0;
    for (kinds) |k| {
        const count = c.of[@intFromEnum(k)];
        if (count == 0) continue;
        if (n > 0 and n <= 40) split = n + 1;
        const plural: []const u8 = if (count == 1) "" else if (k == .search) "es" else "s";
        const comma: []const u8 = if (n > 0) ", " else "";
        const item = std.fmt.bufPrint(tb[n..], "{s}{d} {s}{s}", .{ comma, count, @tagName(k), plural }) catch unreachable;
        n += item.len;
    }
    if (n <= 40) split = n;
    var pb: [32]u8 = undefined;
    var mb: [32]u8 = undefined;
    const changed = [_]ledger.Part{
        .{ .s = std.fmt.bufPrint(&pb, "+{d}", .{c.plus}) catch "", .role = .ok },
        .{ .s = std.fmt.bufPrint(&mb, " −{d}", .{c.minus}) catch "", .role = .bad },
    };
    ledger.row(to, .{
        .mark = if (open) "-" else "+",
        .verb = tb[0..split],
        .text = std.mem.trimStart(u8, tb[split..n], " "),
        .text_role = .quiet,
        .result = changed[0..if (c.plus + c.minus > 0) changed.len else 0],
        .ms = c.ms,
        .color = color,
    }, cols);
    to.byte('\n');
}
