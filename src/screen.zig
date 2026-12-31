//! Full-screen mode (awl --full, /full): the alternate screen holds the conversation in
//! a view that scrolls (PgUp/PgDn, mouse wheel), with the live area, the input and the
//! status line pinned at the bottom. ui's output stream (text, SGR colors, "\n", and
//! "\r\x1b[K" line rewrites) is kept as a transcript of lines and drawn from there.
//! Leaving the mode prints the transcript to the normal screen, so nothing is lost.
//! A drag selects text in the view (copied on release, by tui); Shift-drag is the terminal's own.
const std = @import("std");
const sys = @import("sys.zig");
const Buf = @import("buf.zig").Buf;
const source = @import("source.zig");

pub var on = false;

/// Full-screen mouse reports: buttons, drags (copy on select), SGR encoding. One list for every
/// place that turns them on or off.
pub const mouse_on = "\x1b[?1000h\x1b[?1002h\x1b[?1006h";
pub const mouse_off = "\x1b[?1000l\x1b[?1002l\x1b[?1006l";

var text = Buf.init(1 << 30); // the transcript: lines separated by '\n', SGR codes kept
var starts = Buf.init(64 << 20); // u32 offset of each line's start
var owners = Buf.init(64 << 20);
var owner: u32 = 0;
var esc: enum { none, esc, csi, osc } = .none;
var seq: [96]u8 = undefined;
var seq_n: usize = 0;
var long = Buf.init(4096);
const Drawn = struct { line: u32, lines: u32, from: u32, to: u32 };
var drawn = Buf.init(32 << 20);
var payloads = Buf.init(1 << 30);
var drawn_open: ?Drawn = null;
var drawn_w: usize = 0;

fn drawnItems() []align(1) Drawn {
    return std.mem.bytesAsSlice(Drawn, drawn.items());
}

fn startDrawn(nibbles: []const u8) void {
    const from: u32 = @intCast(payloads.len);
    drawn_open = .{ .line = @intCast(lineCount() - 1), .lines = 0, .from = from, .to = from };
    source.decode(nibbles, &payloads);
}

fn endDrawn() void {
    var d = drawn_open orelse return;
    drawn_open = null;
    if (drawn.len + @sizeOf(Drawn) > drawn.cap or payloads.len == payloads.cap) return;
    d.lines = @intCast(lineCount() - d.line);
    d.to = @intCast(payloads.len);
    drawn.add(std.mem.asBytes(&d));
}

fn cutDrawn(first: usize, after: usize, more_lines: usize) void {
    const all_ = drawnItems();
    var n: usize = 0;
    for (all_) |d| {
        if (d.line < after and d.line + d.lines > first) continue;
        all_[n] = d;
        if (d.line >= after) all_[n].line = @truncate(d.line +% more_lines);
        n += 1;
    }
    drawn.truncate(n * @sizeOf(Drawn));
}

fn isDrawn(l: usize) bool {
    for (drawnItems()) |d| if (d.line <= l and l < d.line + d.lines) return true;
    return false;
}

fn drawAgain(w: usize) void {
    if (drawn_w == w) return;
    const first_time = drawn_w == 0;
    drawn_w = w;
    if (first_time or drawn.len == 0 or drawn_open != null) return;
    const count = lineCount();
    var t = Buf.init(text.cap);
    defer t.free();
    var s = Buf.init(starts.cap);
    defer s.free();
    var o = Buf.init(owners.cap);
    defer o.free();
    var now_at = Buf.init(4 * count + 4);
    defer now_at.free();
    var rows = Buf.init(1 << 20);
    defer rows.free();
    const all_ = drawnItems();
    var k: usize = 0;
    var i: usize = 0;
    while (i < count) {
        const place: u32 = @intCast(s.len / 4);
        if (k < all_.len and all_[k].line == i) {
            const d = &all_[k];
            k += 1;
            rows.truncate(0);
            source.addPayload(&rows, payloads.items()[d.from..d.to], w, false);
            const id = ownerOf(i);
            var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, rows.items(), "\n"), '\n');
            var n: u32 = 0;
            while (it.next()) |l| : (n += 1) {
                const is_prose = std.mem.startsWith(u8, l, prose_mark);
                s.add(std.mem.asBytes(&(@as(u32, @intCast(t.len)) | @as(u32, if (is_prose) prose_bit else 0))));
                o.add(std.mem.asBytes(&id));
                t.add(if (is_prose) l[prose_mark.len..] else l);
                t.byte('\n');
            }
            for (0..d.lines) |j| now_at.add(std.mem.asBytes(&(place + @min(@as(u32, @intCast(j)), n - 1))));
            i += d.lines;
            d.line = place;
            d.lines = n;
            continue;
        }
        const raw = std.mem.readInt(u32, starts.items()[i * 4 ..][0..4], .little);
        s.add(std.mem.asBytes(&(@as(u32, @intCast(t.len)) | (raw & prose_bit))));
        o.add(std.mem.asBytes(&ownerOf(i)));
        now_at.add(std.mem.asBytes(&place));
        t.add(line(i));
        t.byte('\n');
        i += 1;
    }
    t.truncate(t.len - 1);
    if (t.len + 1 >= t.cap or s.len >= s.cap) return;
    const to = struct {
        fn f(m: *const Buf, l: usize) usize {
            return std.mem.bytesToValue(u32, m.items()[4 * @min(l, m.len / 4 - 1) ..][0..4]);
        }
    }.f;
    if (hold) |*h| {
        h[0] = to(&now_at, h[0]);
        if (isDrawn(h[0])) h[1] = 0;
    }
    if (anchor) |*p| {
        p.l = to(&now_at, p.l);
        head.l = to(&now_at, head.l);
        if (isDrawn(p.l) or isDrawn(head.l)) anchor = null;
    }
    for (folds[0..folds_n]) |*f| {
        const first = to(&now_at, f.line - f.above);
        const last = to(&now_at, f.line + f.below);
        f.line = to(&now_at, f.line);
        f.above = f.line - first;
        f.below = last - f.line;
    }
    line_that_moves_with_the_text = to(&now_at, line_that_moves_with_the_text);
    for ([_]*Buf{ &text, &starts, &owners }, [_]*const Buf{ &t, &s, &o }) |x, y| {
        x.truncate(0);
        x.add(y.items());
    }
    row_counts.truncate(0);
}

var cr = false; // a bare '\r': what follows rewrites the line

var scroll: usize = 0; // rows the view is moved up from the bottom
const Point = struct { l: usize, a: usize, b: usize }; // a cell: its line, and its bytes [a, b) in that line
var anchor: ?Point = null; // where the drag started
var head: Point = undefined; // where the pointer is now
var pressed_cell = [2]usize{ 0, 0 };
var moved_by_hand = false;
var unseen: usize = 0; // lines added while scrolled up
/// Scrolled up: the text at the top of the last frame (line, byte), which stays there whatever is added
/// below it or however the lines wrap now. `moved`: rows scrolled since that frame.
var hold: ?[2]usize = null;
var moved: isize = 0;
var scrolled_up = false;

/// The colors in force where the text goes on. A terminal keeps them over a line end; here each line stands alone,
/// so a new line starts with them.
var color: [128]u8 = undefined;
var color_n: usize = 0;

fn setColor(m: []const u8) void { // the parameters and the "m"
    if (m[0] == 'm' or m[0] == '0') color_n = 0;
    if (m[0] == 'm' or std.mem.eql(u8, m, "0m")) return;
    if (color_n + 2 + m.len > color.len) color_n = 0; // the newest one counts most
    @memcpy(color[color_n..][0..2], "\x1b[");
    @memcpy(color[color_n + 2 ..][0..m.len], m);
    color_n += 2 + m.len;
}

pub fn lineCount() usize {
    return starts.len / 4;
}

/// Prose is wrapped at 100 columns at most, however wide the window is; other lines at its width.
/// ui writes the mark at the start of such a line, and the line's start has the top bit set.
pub const prose_cols = 103;
pub const prose_mark = "\x1b[=p";
const prose_bit = 1 << 31;
pub const owner_mark = "\x1b[={d}o";

pub const fold_mark = "\x1b[={d};{d}f";
const Fold = struct { no: usize, line: usize, above: usize, below: usize = 0, open: bool = false, steps: bool = false };
pub const max_folds = 1024;
var folds: [max_folds]Fold = undefined;
var folds_n: usize = 0;
pub var line_that_moves_with_the_text: usize = 0;

fn markFold(m: []const u8) void {
    var it = std.mem.splitScalar(u8, m, ';');
    const no = std.fmt.parseInt(usize, it.first(), 10) catch return;
    const above = std.fmt.parseInt(usize, it.rest(), 10) catch return;
    const l = lineCount() - 1;
    if (above > l) return;
    if (folds_n == folds.len) dropFold(for (folds[0..folds_n], 0..) |f, i| {
        if (!f.steps) break i;
    } else return);
    folds[folds_n] = .{ .no = no, .line = l, .above = above };
    folds_n += 1;
}

fn dropFold(i: usize) void {
    std.mem.copyForwards(Fold, folds[i .. folds_n - 1], folds[i + 1 .. folds_n]);
    folds_n -= 1;
}

pub fn setFold(no: usize, rows: []const u8, as: enum { folded, open, whole }) void {
    const i = for (folds[0..folds_n], 0..) |f, i| {
        if (f.no == no) break i;
    } else return;
    const f = folds[i];
    const first = f.line - f.above;
    if (!replace(first, f.line + f.below + 1, rows, &.{})) return;
    if (as == .whole) return dropFold(i);
    const n = std.mem.count(u8, rows, "\n");
    folds[i] = .{ .no = no, .line = first + n - 1, .above = n - 1, .open = as == .open };
}

pub fn setSteps(no: usize, rows: []const u8, of: []const u8, open: bool) void {
    const f = for (folds[0..folds_n]) |*f| {
        if (f.no == no and f.steps) break f;
    } else return;
    if (!replace(f.line, f.line + f.below + 1, rows, of)) return;
    f.below = std.mem.count(u8, rows, "\n") - 1;
    f.open = open;
}

pub fn foldLast(ids: []const u32, no: usize, row: []const u8) bool {
    const end = lineCount() -| 1;
    if (folds_n == folds.len or ids.len == 0 or ids.len > end or line(end).len > color_n) return false;
    const first = end - ids.len;
    for (ids, first..) |id, i| if (ownerOf(i) != id) return false;
    if (!replace(first, end, row, &.{})) return false;
    folds[folds_n] = .{ .no = no, .line = first, .above = 0, .steps = true };
    folds_n += 1;
    return true;
}

fn replace(first: usize, after: usize, rows: []const u8, of: []const u8) bool {
    const n = std.mem.count(u8, rows, "\n");
    const more_lines = n -% (after - first);
    if (n == 0 or after >= lineCount()) return false;
    const from = lineStart(first);
    const to = lineStart(after);
    const more_bytes = rows.len -% (to - from);
    const full = text.len +% more_bytes > text.cap or starts.len + n * 4 > starts.cap;
    if (full) return false;
    keepTopRow(after, first + n, more_lines);
    if (line_that_moves_with_the_text >= after) line_that_moves_with_the_text +%= more_lines;
    anchor = null;
    cutDrawn(first, after, more_lines);
    splice(&text, from, to, rows);
    var new = Buf.init(n * 4);
    defer new.free();
    var at_ = from;
    while (at_ < from + rows.len) : (at_ = std.mem.indexOfScalarPos(u8, text.items(), at_, '\n').? + 1) {
        std.mem.writeInt(u32, new.extend(4)[0..4], @intCast(at_), .little);
    }
    splice(&starts, first * 4, after * 4, new.items());
    @memset(new.items(), 0);
    if (of.len == new.len) @memcpy(new.items(), of);
    splice(&owners, first * 4, after * 4, new.items());
    for (first + n..lineCount()) |l| {
        const s = starts.items()[l * 4 ..][0..4];
        std.mem.writeInt(u32, s, std.mem.readInt(u32, s, .little) +% @as(u32, @truncate(more_bytes)), .little);
    }
    row_counts.truncate(@min(row_counts.len, first * 2));
    for (folds[0..folds_n]) |*x| {
        if (x.line >= after) x.line +%= more_lines;
    }
    return true;
}

fn keepTopRow(old_end: usize, new_end: usize, more_lines: usize) void {
    if (scroll == 0 and moved == 0 and shown_fill > 0 and new_end > old_end) hold = .{ shown[shown_fill - 1].l, shown[shown_fill - 1].r.a };
    const top = if (hold) |*h| h else return;
    if (top[0] >= old_end) top[0] +%= more_lines else if (top[0] >= new_end) top.* = .{ new_end - 1, 0 };
}

fn splice(b: *Buf, from: usize, to: usize, new: []const u8) void {
    const old = b.len;
    if (new.len > to - from) _ = b.extend(new.len - (to - from));
    const all_ = b.items();
    @memmove(all_[from + new.len ..][0 .. old - to], all_[to..old]);
    @memcpy(all_[from..][0..new.len], new);
    b.truncate(old - (to - from) + new.len);
}

pub fn isOpen(no: usize) bool {
    for (folds[0..folds_n]) |f| if (f.no == no) return f.open;
    return false;
}

pub fn openAfter(no: usize) ?usize {
    for (folds[0..folds_n]) |f| if (f.open and !f.steps and f.no > no) return f.no;
    return null;
}

pub fn clicked() ?usize {
    const p = anchor orelse return null;
    if (range() != null or head.l != p.l) return null;
    return foldOn(p.l);
}

pub fn foldOn(l: usize) ?usize {
    for (folds[0..folds_n]) |f| if (f.line == l) return f.no;
    return null;
}

fn lineStart(i: usize) usize {
    return std.mem.readInt(u32, starts.items()[i * 4 ..][0..4], .little) & (prose_bit - 1);
}

fn line(i: usize) []const u8 {
    const a = lineStart(i);
    const b = if (i + 1 < lineCount()) lineStart(i + 1) - 1 else text.len;
    return text.items()[a..b];
}

fn newLine() void {
    if (lineCount() > 0) text.byte('\n');
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, @intCast(text.len), .little);
    starts.add(&b);
    owners.add(std.mem.asBytes(&owner));
    text.add(color[0..color_n]);
    if (scroll > 0) unseen += 1;
}

fn markProse() void {
    const at_ = starts.items()[starts.len - 4 ..][0..4];
    std.mem.writeInt(u32, at_, std.mem.readInt(u32, at_, .little) | prose_bit, .little);
}

fn markOwner(id: u32) void {
    owner = id;
    @memcpy(owners.items()[owners.len - 4 ..], std.mem.asBytes(&owner));
}

pub fn ownerOf(i: usize) u32 {
    return std.mem.bytesToValue(u32, owners.items()[i * 4 ..][0..4]);
}

/// The rows of line `i` in a window `w` wide.
fn rowsOf(i: usize, w: usize, out: []Row) []Row {
    if (@import("builtin").is_test) wraps_in_tests += 1;
    return if (isProse(i)) wrap(line(i), @min(w, prose_cols), hangOf(line(i), w).cols, out) else wrap(line(i), w, indentOf(i, w), out);
}

var wraps_in_tests: usize = 0;

var row_counts = Buf.init(32 << 20);
var row_counts_w: usize = 0;

fn rowCountOf(i: usize, w: usize, wr: []Row) usize {
    const may_still_change = i + 1 >= lineCount();
    if (may_still_change) return rowsOf(i, w, wr).len;
    if (row_counts_w != w) row_counts.truncate(0);
    row_counts_w = w;
    if (row_counts.len < (i + 1) * 2) @memset(row_counts.extend((lineCount() - 1) * 2 - row_counts.len), 0);
    const full = row_counts.len < (i + 1) * 2;
    if (full) return rowsOf(i, w, wr).len;
    const kept = row_counts.items()[i * 2 ..][0..2];
    const not_counted = std.mem.readInt(u16, kept, .little) == 0;
    if (not_counted) std.mem.writeInt(u16, kept, @intCast(rowsOf(i, w, wr).len), .little);
    return std.mem.readInt(u16, kept, .little);
}

fn isProse(i: usize) bool {
    return std.mem.readInt(u32, starts.items()[i * 4 ..][0..4], .little) & prose_bit != 0;
}

const Hang = struct { cols: usize = 0, bar: bool = false };
fn hangOf(l: []const u8, w: usize) Hang {
    var n: usize = 0;
    var i: usize = 0;
    var word: ?usize = null;
    var indent: usize = 0;
    while (i < l.len) {
        if (l[i] == 27) {
            i = escEnd(l, i);
            continue;
        }
        if (l[i] == ' ' and word != null) break;
        if (l[i] != ' ' and word == null) {
            word = i;
            indent = n;
        }
        if (word != null and i - word.? > 16) break;
        n += @intFromBool((l[i] & 0xC0) != 0x80);
        i += 1;
    }
    const m = if (word) |a| @import("wrap.zig").marker(l[a..i]) else .none;
    const cols = if (m == .none) indent else n + 1;
    return if (cols * 2 < @min(w, prose_cols)) .{ .cols = cols, .bar = m == .bar } else .{ .cols = if (w < 20) 0 else @min(cols, 5) };
}

fn before(s: Slot) Hang {
    if (s.r.a == 0) return .{};
    if (isProse(s.l)) return hangOf(line(s.l), sys.termCols());
    return .{ .cols = indentOf(s.l, sys.termCols()) };
}

fn indentOf(i: usize, w: usize) usize {
    if (w < 20) return 0;
    const l = line(i);
    var n: usize = 0;
    var k: usize = 0;
    while (k < l.len) if (l[k] == 27) {
        k = escEnd(l, k);
    } else if (l[k] == ' ') {
        n += 1;
        k += 1;
    } else break;
    return if (n < 5) n else @max(5, hangOf(l, w).cols);
}

/// Empty the current line (a "\r\x1b[K" rewrite).
fn clearLine() void {
    if (anchor) |p| if (p.l + 1 >= lineCount() or head.l + 1 >= lineCount()) {
        anchor = null; // its offsets would point into the new text
    };
    text.truncate(lineStart(lineCount() - 1));
    text.add(color[0..color_n]);
}

pub fn feed(s: []const u8) void {
    if (lineCount() == 0) newLine();
    for (s) |c| switch (esc) {
        .none => switch (c) {
            27 => {
                esc = .esc;
                seq_n = 0;
            },
            '\n' => {
                cr = false;
                newLine();
            },
            '\r' => cr = true,
            else => {
                if (cr) clearLine();
                cr = false;
                if (c == '\t') {
                    text.add("        "[lineCols(line(lineCount() - 1)) % 8 ..]);
                } else text.byte(c);
            },
        },
        .esc => esc = switch (c) {
            '[' => .csi,
            ']' => .osc,
            else => .none, // includes the '\\' that ends an OSC

        },
        .csi => {
            if (seq_n < seq.len) seq[seq_n] = c;
            if (seq_n == 0) long.truncate(0);
            if (seq[0] == '=') long.byte(c);
            seq_n += 1;
            if (c < 0x40 or c > 0x7e) continue;
            esc = .none;
            switch (c) {
                'm' => { // color: kept
                    if (cr) clearLine();
                    cr = false;
                    text.add("\x1b[");
                    text.add(seq[0..@min(seq_n, seq.len)]);
                    if (seq_n <= seq.len) setColor(seq[0..seq_n]);
                },
                'p' => if (seq_n == 2 and seq[0] == '=') markProse(),
                'o' => if (seq_n > 2 and seq_n <= seq.len and seq[0] == '=') markOwner(std.fmt.parseInt(u32, seq[1 .. seq_n - 1], 10) catch 0),
                's' => if (seq[0] == '=') startDrawn(long.items()[1 .. long.len - 1]),
                't' => if (seq[0] == '=' and drawn_open != null) source.decode(long.items()[1 .. long.len - 1], &payloads),
                'z' => if (seq[0] == '=') endDrawn(),
                'f' => if (seq_n <= seq.len and seq[0] == '=') markFold(seq[1 .. seq_n - 1]),
                'K', 'J' => if (cr) {
                    clearLine();
                    cr = false;
                },
                else => {}, // cursor moves belong to the inline layout
            }
        },
        .osc => if (c == 7) { // ends with BEL, or ESC \\ (handled as .esc)
            esc = .none;
        } else if (c == 27) {
            esc = .esc;
        },
    };
}

pub fn cutTo(n: usize) void {
    if (n >= lineCount()) return;
    if (anchor) |p| if (p.l >= n or head.l >= n) {
        anchor = null;
    };
    text.truncate(lineStart(n));
    starts.truncate(n * 4);
    owners.truncate(n * 4);
    row_counts.truncate(@min(row_counts.len, n * 2));
    if (drawn_open) |d| if (d.line >= n) {
        drawn_open = null;
    };
    while (drawn.len > 0 and drawnItems()[drawn.len / @sizeOf(Drawn) - 1].line + drawnItems()[drawn.len / @sizeOf(Drawn) - 1].lines > n) drawn.truncate(drawn.len - @sizeOf(Drawn));
    while (folds_n > 0 and folds[folds_n - 1].line >= n) folds_n -= 1;
    cr = false;
    if (n > 0) {
        text.truncate(text.len -| 1);
        newLine();
    }
}

fn lineCols(l: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < l.len) {
        if (l[i] == 27) {
            i = escEnd(l, i);
            continue;
        }
        const k = @min(std.unicode.utf8ByteSequenceLength(l[i]) catch 1, l.len - i);
        n += cells(l[i .. i + k]);
        i += k;
    }
    return n;
}

/// Forget everything (leaving the mode).
pub fn reset() void {
    text.reset();
    starts.reset();
    owners.reset();
    owner = 0;
    for (&frames) |*f| f.clear();
    toEnd();
    cr = false;
    esc = .none;
    color_n = 0;
    anchor = null;
    shown_fill = 0;
    row_counts.reset();
    folds_n = 0;
    drawn.reset();
    payloads.reset();
    drawn_open = null;
    drawn_w = 0;
}

/// The whole transcript, for printing on the normal screen.
pub fn all() []const u8 {
    return text.items();
}

pub fn scrollBy(rows: isize) void {
    moved_by_hand = true;
    if (rows > 0) scrolled_up = true;
    if (hold != null) { // `scroll` is as old as the last frame: collect() moves from the text itself
        moved += rows;
        return;
    }
    if (rows < 0) {
        scroll -|= @intCast(-rows);
    } else scroll += @intCast(rows);
    if (scroll == 0) unseen = 0;
}

/// Back to the newest output, which the view follows again.
pub fn toEnd() void {
    scroll = 0;
    unseen = 0;
    hold = null;
    moved = 0;
    scrolled_up = false;
}

pub fn follows() bool {
    return scroll == 0 and !scrolled_up;
}

pub fn cells(c: []const u8) usize {
    if (c.len != std.unicode.utf8ByteSequenceLength(c[0]) catch 1) return 1;
    const cp = std.unicode.utf8Decode(c) catch return 1;
    if (cp < 0x300) return 1;
    const greek_to_georgian = cp >= 0x370 and cp < 0x1100;
    const kana_or_cjk = cp >= 0x3041 and cp <= 0xA4CF;
    const hangul = cp >= 0xAC00 and cp <= 0xD7A3;
    if (greek_to_georgian) return 1;
    if (kana_or_cjk or hangul) return 2;
    const joins = [_][2]u21{
        .{ 0x300, 0x36F },   .{ 0x1AB0, 0x1AFF }, .{ 0x200B, 0x200F },   .{ 0x2060, 0x2060 }, .{ 0x20D0, 0x20FF },
        .{ 0xFE00, 0xFE0E }, .{ 0xFE20, 0xFE2F }, .{ 0x1F3FB, 0x1F3FF },
    };
    for (joins) |r| if (cp >= r[0] and cp <= r[1]) return 0;
    const wide = [_][2]u21{
        .{ 0x1100, 0x115F },   .{ 0x231A, 0x231B },   .{ 0x23E9, 0x23EC },   .{ 0x23F0, 0x23F0 },   .{ 0x23F3, 0x23F3 },
        .{ 0x25FD, 0x25FE },   .{ 0x2614, 0x2615 },   .{ 0x2648, 0x2653 },   .{ 0x267F, 0x267F },   .{ 0x2693, 0x2693 },
        .{ 0x26A1, 0x26A1 },   .{ 0x26AA, 0x26AB },   .{ 0x26BD, 0x26BE },   .{ 0x26C4, 0x26C5 },   .{ 0x26CE, 0x26CE },
        .{ 0x26D4, 0x26D4 },   .{ 0x26EA, 0x26EA },   .{ 0x26F2, 0x26F3 },   .{ 0x26F5, 0x26F5 },   .{ 0x26FA, 0x26FA },
        .{ 0x26FD, 0x26FD },   .{ 0x2705, 0x2705 },   .{ 0x270A, 0x270B },   .{ 0x2728, 0x2728 },   .{ 0x274C, 0x274C },
        .{ 0x274E, 0x274E },   .{ 0x2753, 0x2755 },   .{ 0x2757, 0x2757 },   .{ 0x2795, 0x2797 },   .{ 0x27B0, 0x27B0 },
        .{ 0x27BF, 0x27BF },   .{ 0x2B1B, 0x2B1C },   .{ 0x2B50, 0x2B50 },   .{ 0x2B55, 0x2B55 },   .{ 0x2E80, 0x303E },
        .{ 0x3041, 0xA4CF },   .{ 0xA960, 0xA97F },   .{ 0xAC00, 0xD7A3 },   .{ 0xF900, 0xFAFF },   .{ 0xFE30, 0xFE6F },
        .{ 0xFF00, 0xFF60 },   .{ 0xFFE0, 0xFFE6 },   .{ 0x1F004, 0x1F004 }, .{ 0x1F0CF, 0x1F0CF }, .{ 0x1F18E, 0x1F18E },
        .{ 0x1F191, 0x1F19A }, .{ 0x1F200, 0x1F320 }, .{ 0x1F32D, 0x1F335 }, .{ 0x1F337, 0x1F37C }, .{ 0x1F37E, 0x1F393 },
        .{ 0x1F3A0, 0x1F3CA }, .{ 0x1F3CF, 0x1F3D3 }, .{ 0x1F3E0, 0x1F3F0 }, .{ 0x1F3F4, 0x1F3F4 }, .{ 0x1F3F8, 0x1F43E },
        .{ 0x1F440, 0x1F440 }, .{ 0x1F442, 0x1F4FC }, .{ 0x1F4FF, 0x1F53D }, .{ 0x1F54B, 0x1F54E }, .{ 0x1F550, 0x1F567 },
        .{ 0x1F57A, 0x1F57A }, .{ 0x1F595, 0x1F596 }, .{ 0x1F5A4, 0x1F5A4 }, .{ 0x1F5FB, 0x1F64F }, .{ 0x1F680, 0x1F6C5 },
        .{ 0x1F6CC, 0x1F6CC }, .{ 0x1F6D0, 0x1F6D2 }, .{ 0x1F6D5, 0x1F6D7 }, .{ 0x1F6DC, 0x1F6DF }, .{ 0x1F6EB, 0x1F6EC },
        .{ 0x1F6F4, 0x1F6FC }, .{ 0x1F7E0, 0x1F7EB }, .{ 0x1F7F0, 0x1F7F0 }, .{ 0x1F90C, 0x1F93A }, .{ 0x1F93C, 0x1F945 },
        .{ 0x1F947, 0x1F9FF }, .{ 0x1FA70, 0x1FAFF }, .{ 0x20000, 0x3FFFD },
    };
    for (wide) |r| if (cp >= r[0] and cp <= r[1]) return 2;
    return 1;
}

test "cells: the signs models put in tables, as tmux, kitty, foot and Ghostty draw them" {
    for ([_][]const u8{ "✅", "❌", "🚀", "🟢", "⭐", "⏳", "中", "가", "🎉" }) |c| try std.testing.expectEqual(@as(usize, 2), cells(c));
    for ([_][]const u8{ "a", "é", "ж", "✓", "•", "─", "…", "⚠", "→", "█" }) |c| try std.testing.expectEqual(@as(usize, 1), cells(c));
    for ([_][]const u8{ "\xe6\xbc", "\xf0", "\xf0\x9f\x98", "\xc3", "\xff", "\x80" }) |c| try std.testing.expectEqual(@as(usize, 1), cells(c));
    for ([_][]const u8{ "\u{301}", "\u{200d}", "\u{1f3fd}" }) |c| try std.testing.expectEqual(@as(usize, 0), cells(c));
    for ([_][]const u8{ "\u{370}", "\u{4ff}", "\u{10ff}", "\u{3040}", "\u{a4d0}", "\u{abff}", "\u{d7a4}" }) |c| try std.testing.expectEqual(@as(usize, 1), cells(c));
    for ([_][]const u8{ "\u{1100}", "\u{303e}", "\u{3041}", "\u{a4cf}", "\u{ac00}", "\u{d7a3}" }) |c| try std.testing.expectEqual(@as(usize, 2), cells(c));
    try std.testing.expectEqual(@as(usize, 2), cells("⚠") + cells("\u{fe0f}"));
}

/// One screen row of a line: bytes [a, b) and the last color set before a.
const Row = struct { a: usize, b: usize, sgr: []const u8 };

fn blank(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) i = if (s[i] == 27) escEnd(s, i) else if (s[i] == ' ') i + 1 else return false;
    return true;
}

/// Split `l` into rows of at most `w` columns, after a space where the row has one.
fn wrap(l: []const u8, w: usize, hang: usize, out: []Row) []Row {
    var n: usize = 0;
    var a: usize = 0;
    var cols: usize = 0;
    var sgr: []const u8 = "";
    var row_sgr: []const u8 = "";
    var sp: usize = 0; // just after the last space seen, its column, and the color there
    var sp_cols: usize = 0;
    var sp_sgr: []const u8 = "";
    var words = false;
    var word: usize = 0;
    var i: usize = 0;
    while (i < l.len) {
        if (l[i] == 27) { // CSI ... m
            var j = i + 2;
            while (j < l.len and (l[j] < 0x40 or l[j] > 0x7e)) j += 1;
            j = @min(j + 1, l.len);
            sgr = l[i..j];
            i = j;
            continue;
        }
        const k = @min(std.unicode.utf8ByteSequenceLength(l[i]) catch 1, l.len - i);
        const cw = cells(l[i .. i + k]);
        if (cols + cw > (if (a > 0) w - hang else w) and cols > 0) {
            if (n == out.len) return out[0..n];
            if (l[i] == ' ' and words) {
                out[n] = .{ .a = a, .b = i, .sgr = row_sgr };
                n += 1;
                while (i < l.len and l[i] == ' ') i += 1;
                if (blank(l[i..])) return out[0..n];
                a = i;
                row_sgr = sgr;
                cols = 0;
                words = false;
                continue;
            }
            if (sp > a) { // break after the row's last space, so words stay whole
                out[n] = .{ .a = a, .b = sp, .sgr = row_sgr };
                a = sp;
                row_sgr = sp_sgr;
                cols -= sp_cols;
            } else {
                out[n] = .{ .a = a, .b = i, .sgr = row_sgr };
                a = i;
                row_sgr = sgr;
                cols = 0;
            }
            n += 1;
            continue;
        }
        i += k;
        cols += cw;
        if (l[i - k] != ' ') {
            words = true;
            word += 1;
            continue;
        }
        const comment_sign = word == 1 and sp > a and l[i - k - 1] == '#';
        word = 0;
        if (words and !comment_sign) { // a row may break after this
            sp = i;
            sp_cols = cols;
            sp_sgr = sgr;
        }
    }
    if (n < out.len) {
        out[n] = .{ .a = a, .b = l.len, .sgr = row_sgr };
        n += 1;
    }
    return out[0..n];
}

const Slot = struct { l: usize, r: Row };
var shown: [512]Slot = undefined; // the last frame's view rows, bottom first
var shown_fill: usize = 0;
var shown_view: usize = 0;
var foot_cut: usize = 0;

/// The rows the view shows, bottom first (at most `view`). A scroll past the top is
/// pulled back so the first page shows.
fn collect(view: usize, w: usize, rows: []Slot) usize {
    const room = @min(view, rows.len);
    const held = hold;
    if (hold) |h| {
        const up = @as(isize, @intCast(rowsFrom(h, w) -| room)) + moved;
        const waits_for_text_below = up <= 0 and moved == 0 and scrolled_up;
        if (up > 0) scroll = @intCast(up) else toEnd();
        hold = if (waits_for_text_below) h else null;
        scrolled_up = scrolled_up or waits_for_text_below;
        moved = 0;
    }
    var got: usize = 0; // rows passed so far, from the bottom
    var skip = scroll;
    var fill: usize = 0;
    var li = lineCount();
    if (li > 0 and line(li - 1).len == 0) li -= 1; // the line being written is still empty
    var wr: [1024]Row = undefined; // a line of 30 KB and more, also at prose_cols
    while (li > 0 and fill < room) {
        li -= 1;
        if (skip > 0) {
            const n = rowCountOf(li, w, &wr);
            if (n <= skip) {
                skip -= n;
                got += n;
                continue;
            }
        }
        const rs = rowsOf(li, w, &wr);
        var k = rs.len;
        while (k > 0 and fill < room) {
            k -= 1;
            got += 1;
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            rows[fill] = .{ .l = li, .r = rs[k] };
            fill += 1;
        }
    }
    if (fill < room and scroll > 0) { // ran out of rows above: show the top page
        const top = got -| room;
        if (top < scroll) {
            scroll = top;
            if (scroll == 0) {
                unseen = 0;
                hold = held;
            }
            return collect(view, w, rows);
        }
    }
    if (scroll > 0 and fill > 0) hold = .{ rows[fill - 1].l, rows[fill - 1].r.a };
    if (hold == null) scrolled_up = false;
    return fill;
}

/// Rows from the one that shows byte `p[1]` of line `p[0]` to the last.
fn rowsFrom(p: [2]usize, w: usize) usize {
    var n: usize = 0;
    var li = lineCount();
    if (li > 0 and line(li - 1).len == 0) li -= 1;
    var wr: [1024]Row = undefined; // a line of 30 KB and more, also at prose_cols
    while (li > p[0]) {
        li -= 1;
        if (li > p[0]) {
            n += rowCountOf(li, w, &wr);
            continue;
        }
        const rs = rowsOf(li, w, &wr);
        var k: usize = 0;
        while (k + 1 < rs.len and rs[k + 1].a <= p[1]) k += 1;
        n += rs.len - k;
    }
    return n;
}

const Frame = struct {
    const max_rows = 2048;
    bytes: Buf = Buf.init(1 << 20),
    ends: *[max_rows]u32,
    n: usize = 0,
    w: usize = 0,
    cursor: ?[2]usize = null,

    fn clear(f: *Frame) void {
        f.bytes.reset();
        f.n = 0;
    }

    fn endRow(f: *Frame) void {
        f.ends[f.n] = @intCast(f.bytes.len);
        f.n += 1;
    }

    fn row(f: *const Frame, i: usize) []const u8 {
        return f.bytes.items()[if (i == 0) 0 else f.ends[i - 1]..f.ends[i]];
    }
};
var row_ends: [2][Frame.max_rows]u32 = undefined;
var frames = [2]Frame{ .{ .ends = &row_ends[0] }, .{ .ends = &row_ends[1] } };
var on_terminal: usize = 0;
var last_whole: u64 = 0;
const whole_every_ns = 10 * std.time.ns_per_s;

fn change(o: *Buf, was: ?*const Frame, f: *const Frame, view: usize) void {
    const old = was orelse {
        o.add("\x1b[r");
        for (0..f.n) |i| o.print("\x1b[{d};1H\x1b[0m\x1b[K{s}", .{ i + 1, f.row(i) });
        return;
    };
    const by = movedUp(old, f, view);
    if (by != 0) {
        o.print("\x1b[0m\x1b[1;{d}r\x1b[{d};1H", .{ view, if (by > 0) view else 1 });
        for (0..@abs(by)) |_| o.add(if (by > 0) "\n" else "\x1bM");
        o.add("\x1b[r");
    }
    var above_may_have_wrapped = false;
    for (0..f.n) |i| {
        const from = @as(isize, @intCast(i)) + if (i < view) by else 0;
        const kept = from >= 0 and (i >= view or from < view) and std.mem.eql(u8, f.row(i), old.row(@intCast(from)));
        if (kept and !above_may_have_wrapped) continue;
        o.print("\x1b[{d};1H\x1b[0m\x1b[K{s}", .{ i + 1, f.row(i) });
        above_may_have_wrapped = mayWrap(f.row(i), f.w);
    }
}

fn mayWrap(row: []const u8, w: usize) bool {
    var n: usize = 0;
    var i: usize = 0;
    while (i < row.len) {
        if (row[i] == 27) {
            i = escEnd(row, i);
            continue;
        }
        n += if (row[i] < 0x80) 1 else if (row[i] >= 0xC0) 2 else 0;
        i += 1;
    }
    return n > w;
}

fn movedUp(old: *const Frame, f: *const Frame, view: usize) isize {
    var a: [Frame.max_rows]u64 = undefined;
    var b: [Frame.max_rows]u64 = undefined;
    var same: usize = 0;
    for (0..view) |i| {
        a[i] = std.hash.Wyhash.hash(0, old.row(i));
        b[i] = std.hash.Wyhash.hash(0, f.row(i));
        same += @intFromBool(a[i] == b[i]);
    }
    if (same == view) return 0;
    var most = same + 2;
    var by: isize = 0;
    for (1..view) |k| {
        if (view - k <= most) break;
        var up: usize = 0;
        var down: usize = 0;
        for (0..view - k) |i| {
            up += @intFromBool(b[i] == a[i + k]);
            down += @intFromBool(b[i + k] == a[i]);
        }
        if (@max(up, down) <= most) continue;
        most = @max(up, down);
        by = if (up >= down) @intCast(k) else -@as(isize, @intCast(k));
    }
    return by;
}

/// Draw the screen: the transcript in the top rows, then `bottom` (rows already cut to
/// the width, each with its own colors) at the foot. The cursor goes to `cursor`
/// (row within `bottom`, column), or is hidden.
pub fn draw(bottom: []const []const u8, cursor: ?[2]usize) void {
    const now = sys.nowNs();
    const lost_before_this_frame = sys.screen_lost.swap(false, .monotonic);
    const h: usize = @min(sys.termRows(), Frame.max_rows);
    const w: usize = sys.termCols();
    const foot = @min(bottom.len, h -| 1);
    const view = h - foot;
    const was = &frames[on_terminal];
    const f = &frames[1 - on_terminal];
    f.bytes.truncate(0);
    f.n = 0;
    f.w = w;
    const b = &f.bytes;
    drawAgain(w);
    const fill = collect(view, w, &shown);
    shown_fill = fill;
    shown_view = view;
    foot_cut = bottom.len - foot;
    const rows = &shown;
    // fill the view top-down: blank rows first when the transcript is short
    var r: usize = 0;
    while (r < view) : (r += 1) {
        const from_top = view - 1 - r;
        if (from_top < fill) {
            const x = rows[from_top];
            const hang = before(x);
            for (0..if (hang.bar) hang.cols -| 2 else hang.cols) |_| b.byte(' ');
            if (hang.bar) b.print("{s}│{s} ", .{ @import("ui.zig").sty(.quiet), "\x1b[0m" });
            b.add(x.r.sgr);
            drawRow(b, x.l, x.r.a, x.r.b);
        }
        b.add("\x1b[0m");
        if (r == 0 and !follows()) { // where we are, top right
            var tb: [64]u8 = undefined;
            const t = if (unseen > 0) std.fmt.bufPrint(&tb, " ↓ {d} new · PgDn ", .{unseen}) catch "" else std.fmt.bufPrint(&tb, " ↑ {d} rows · PgDn ", .{scroll}) catch "";
            const tw = std.unicode.utf8CountCodepoints(t) catch t.len;
            b.print("\x1b[1;{d}H\x1b[7m{s}\x1b[0m", .{ (w -| tw) + 1, t });
        }
        f.endRow();
    }
    for (bottom[bottom.len - foot ..]) |row| {
        b.print("{s}\x1b[0m", .{row});
        f.endRow();
    }
    f.cursor = if (cursor) |c| .{ view + (c[0] -| (bottom.len - foot)) + 1, c[1] + 1 } else null;
    var o = Buf.init(2 << 20);
    defer o.free();
    o.add("\x1b[?2026h\x1b[?25l"); // draw in one frame; cursor hidden while drawing
    const none = o.len;
    const whole = lost_before_this_frame or was.n != f.n or was.w != w or now -| last_whole >= whole_every_ns;
    if (whole) last_whole = now;
    const above_picture = h -| @import("vector.zig").cornerRows();
    change(&o, if (whole) null else was, f, @min(view, above_picture));
    var used: [3]usize = @splat(0);
    if (h > used.len) for (&used, h - 1 - used.len..) |*u, y| {
        if (y >= view) u.* = @import("ui.zig").cellsOf(bottom[bottom.len - foot + y - view]) else if (view - 1 - y < fill) {
            const x = rows[view - 1 - y];
            u.* = before(x).cols + lineCols(line(x.l)[x.r.a..x.r.b]);
        }
    };
    @import("vector.zig").corner(&o, h, w, used);
    on_terminal = 1 - on_terminal;
    if (o.len == none and std.meta.eql(was.cursor, f.cursor)) return;
    if (f.cursor) |c| o.print("\x1b[{d};{d}H\x1b[?25h", .{ c[0], c[1] });
    o.add("\x1b[?2026l");
    if (sys.putFrame(sys.stdout, o.items()) < o.len) sys.screen_lost.store(true, .monotonic);
}

/// The cell at screen row `y`, column `x` (1-based) of the last frame; a column past the text
/// is the row's end. A row below the view (the input, the status line) is null, or the view's
/// last row when `clamp` (a drag that went there). Null over blank rows.
fn at(x: usize, y: usize, clamp: bool) ?Point {
    if (shown_view == 0 or (y > shown_view and !clamp)) return null;
    const from_top = shown_view - @min(@max(y, 1), shown_view);
    if (from_top >= shown_fill) return null;
    const s = shown[from_top];
    if (s.l >= lineCount()) return null;
    const l = line(s.l);
    const end = @min(s.r.b, l.len); // the line may have been rewritten since the frame
    var i = @min(s.r.a, end);
    var col: usize = 1 + before(s).cols;
    while (i < end) {
        if (l[i] == 27) {
            i = escEnd(l, i);
            continue;
        }
        const k = @min(std.unicode.utf8ByteSequenceLength(l[i]) catch 1, end - i);
        const cw = cells(l[i .. i + k]);
        if (x < col + cw) return .{ .l = s.l, .a = i, .b = i + k }; // either half of a wide one
        col += cw;
        i += k;
    }
    return .{ .l = s.l, .a = end, .b = end };
}

/// Just past the CSI sequence that starts at `i`.
fn escEnd(l: []const u8, i: usize) usize {
    var j = i + 2;
    while (j < l.len and (l[j] < 0x40 or l[j] > 0x7e)) j += 1;
    return @min(j + 1, l.len);
}

/// Mouse: a press starts a selection (and clears the last one), a drag moves its end.
pub fn press(x: usize, y: usize) void {
    anchor = at(x, y, false);
    pressed_cell = .{ x, y };
    moved_by_hand = false;
    if (anchor) |p| head = p;
}

pub fn drag(x: usize, y: usize) void {
    const a_click_whatever_moved_under_it = !moved_by_hand and range() == null and x == pressed_cell[0] and y == pressed_cell[1];
    if (a_click_whatever_moved_under_it) return;
    if (anchor != null) head = at(x, y, true) orelse return;
}

pub const Click = union(enum) { none, call: u32, foot: usize };

pub fn clickedCall(x: usize, y: usize) Click {
    if (pressed_cell[0] != x or pressed_cell[1] != y) return .none;
    if (y > shown_view) return .{ .foot = y - shown_view - 1 + foot_cut };
    const p = at(x, y, false) orelse return .none;
    const id = ownerOf(p.l);
    return if (id == 0) .none else .{ .call = id };
}

/// The selection as [start, end) positions (line, byte), or null.
fn range() ?[2][2]usize {
    const p = anchor orelse return null;
    const fwd = p.l < head.l or (p.l == head.l and p.a <= head.a);
    const s = if (fwd) p else head;
    const e = if (fwd) head else p;
    if (p.l == head.l and p.a == head.a) return null; // a click, or a drag back to where it began
    return .{ .{ s.l, s.a }, .{ e.l, e.b } };
}

/// The selected bytes of line `l` within [a, b).
fn part(l: usize, a: usize, b: usize) [2]usize {
    const r = range() orelse return .{ a, a };
    if (l < r[0][0] or l > r[1][0]) return .{ a, a };
    const lo = if (l == r[0][0]) @max(a, r[0][1]) else a;
    const hi = if (l == r[1][0]) @min(b, r[1][1]) else b;
    return if (lo < hi) .{ lo, hi } else .{ a, a };
}

/// Bytes [a, b) of line `l`, the selected part in reverse video (kept through color changes).
fn drawRow(b: *Buf, li: usize, a: usize, e: usize) void {
    const l = line(li);
    const p = part(li, a, @min(e, l.len));
    if (p[0] == p[1]) return b.add(l[a..e]);
    b.add(l[a..p[0]]);
    b.add("\x1b[7m");
    var i = p[0];
    while (i < p[1]) {
        if (l[i] != 27) {
            b.byte(l[i]);
            i += 1;
            continue;
        }
        const j = escEnd(l, i);
        b.add(l[i..j]);
        b.add("\x1b[7m");
        i = j;
    }
    b.add("\x1b[27m");
    b.add(l[p[1]..e]);
}

/// The selected text, without colors; lines joined by '\n'. Empty when nothing is selected
/// (a click with no drag).
pub fn selection(out: *Buf) void {
    const r = range() orelse return;
    var li = r[0][0];
    while (li <= r[1][0] and li < lineCount()) : (li += 1) {
        if (li > r[0][0]) out.byte('\n');
        const l = line(li);
        const p = part(li, 0, l.len);
        var i = p[0];
        while (i < p[1]) {
            if (l[i] == 27) i = escEnd(l, i) else {
                out.byte(l[i]);
                i += 1;
            }
        }
    }
}

const tt = std.testing;

test "a color that spans lines is kept on each of them, until it is reset" {
    reset();
    defer reset();
    feed("\x1b[90m  one\n  two\n\x1b[1mthree\x1b[0m\nplain\n");
    try std.testing.expectEqualStrings("\x1b[90m  one", line(0));
    try std.testing.expectEqualStrings("\x1b[90m  two", line(1));
    try std.testing.expectEqualStrings("\x1b[90m\x1b[1mthree\x1b[0m", line(2));
    try std.testing.expectEqualStrings("plain", line(3));
    feed("\x1b[31mold\r\x1b[Knew");
    try std.testing.expectEqualStrings("\x1b[31mnew", line(4)); // a line written again keeps it too
}

test "transcript: lines, colors kept, \\r\\x1b[K rewrites a line, cursor moves dropped" {
    reset();
    feed("one\n\x1b[90mtwo\x1b[0m\nthinking…");
    feed("\r\x1b[K∴ thought 1.0s\n\x1b[2A\r\x1b[Jdone");
    try tt.expectEqual(@as(usize, 4), lineCount());
    try tt.expectEqualStrings("one", line(0));
    try tt.expectEqualStrings("\x1b[90mtwo\x1b[0m", line(1));
    try tt.expectEqualStrings("∴ thought 1.0s", line(2));
    try tt.expectEqualStrings("done", line(3));
    reset();
}

test "wrap: escape sequences take no room, colors carry to the next row" {
    var wr: [8]Row = undefined;
    const l = "\x1b[32mabcdef\x1b[0mgh";
    const rs = wrap(l, 4, 0, &wr);
    try tt.expectEqual(@as(usize, 2), rs.len);
    try tt.expectEqualStrings("\x1b[32mabcd", l[rs[0].a..rs[0].b]);
    try tt.expectEqualStrings("ef\x1b[0mgh", l[rs[1].a..rs[1].b]);
    try tt.expectEqualStrings("\x1b[32m", rs[1].sgr);
    try tt.expectEqual(@as(usize, 1), wrap("", 4, 0, &wr).len);
}

test "scrolling past the top shows the first page, not a blank view" {
    reset();
    feed("l0\nl1\nl2\nl3\nl4\n");
    var rows: [8]Slot = undefined;
    scroll = 100;
    try tt.expectEqual(@as(usize, 3), collect(3, 80, &rows));
    try tt.expectEqual(@as(usize, 2), scroll);
    try tt.expectEqualStrings("l0", line(rows[2].l));
    // a short transcript has no page above
    scroll = 5;
    try tt.expectEqual(@as(usize, 5), collect(10, 80, &rows));
    try tt.expectEqual(@as(usize, 0), scroll);
    reset();
}

test "new lines while scrolled up keep the view; OSC ended by ESC backslash" {
    reset();
    feed("a\nb\nc\n");
    var rows: [8]Slot = undefined;
    scroll = 1;
    _ = collect(2, 80, &rows);
    feed("d\n");
    _ = collect(2, 80, &rows);
    try tt.expectEqual(@as(usize, 2), scroll);
    feed("x\x1b]0;title\x1b\\y\n");
    try tt.expectEqualStrings("xy", line(lineCount() - 2));
    reset();
}

test "wrap: a row filled to its edge keeps its last word, and indentation alone is no row" {
    var wr: [8]Row = undefined;
    for ([_][3][]const u8{ .{ "ab cdefg hi", "ab cdefg", "hi" }, .{ "  abcdef hi", "  abcdef", "hi" }, .{ "  abcdefghi", "  abcdef", "ghi" }, .{ "abc d # note", "abc d ", "# note" } }) |c| {
        const rs = wrap(c[0], 8, 2, &wr);
        try tt.expectEqual(@as(usize, 2), rs.len);
        for (rs, c[1..]) |x, want| try tt.expectEqualStrings(want, c[0][x.a..x.b]);
    }
    for ([_][]const u8{ "ab cdefg  ", "\x1b[31mab cdefg \x1b[0m", "\x1b[31mab cdefg \x1b[0m \x1b[0m" }) |s| try tt.expectEqual(@as(usize, 1), wrap(s, 8, 2, &wr).len);
}

test "a block of code: a long line's later rows start under its own text" {
    reset();
    defer reset();
    feed("\x1b[0m     \x1b[0m    deep in\n     \x1b[0m- item\n     plain\n   three\n     \n");
    for ([_]usize{ 9, 7, 5, 3 }, 0..) |want, i| try tt.expectEqual(want, indentOf(i, 40));
    try tt.expectEqual(@as(usize, 0), indentOf(0, 19));
}

test "selection: forward, backward, across lines, colors dropped; a click selects nothing" {
    reset();
    feed("ab\x1b[31mcd\x1b[0m\nefgh\n");
    var rows: [8]Slot = undefined;
    shown_fill = collect(4, 80, &rows);
    @memcpy(shown[0..shown_fill], rows[0..shown_fill]);
    shown_view = 4;
    var b = Buf.init(1024);
    defer b.free();
    press(2, 3); // "b" of row 3 ("abcd"); row 4 is "efgh"
    selection(&b);
    try tt.expectEqual(@as(usize, 0), b.len);
    drag(2, 4);
    selection(&b);
    try tt.expectEqualStrings("bcd\nef", b.items());
    b.truncate(0);
    press(3, 4);
    drag(9, 3); // backward, past the end of the row
    selection(&b);
    try tt.expectEqualStrings("\nefg", b.items());
    reset();
}

test "selection: wide characters take two columns; a press below the view selects nothing" {
    reset();
    feed("a日本b\n");
    var rows: [8]Slot = undefined;
    shown_fill = collect(2, 80, &rows);
    @memcpy(shown[0..shown_fill], rows[0..shown_fill]);
    shown_view = 2;
    var b = Buf.init(1024);
    defer b.free();
    press(3, 2); // second half of 日
    drag(6, 2); // b
    selection(&b);
    try tt.expectEqualStrings("日本b", b.items());
    b.truncate(0);
    press(1, 3); // the input row
    drag(4, 3);
    selection(&b);
    try tt.expectEqual(@as(usize, 0), b.len);
    var wr: [8]Row = undefined;
    const rs = wrap("日本語", 4, 0, &wr); // 6 columns: two rows of 4
    try tt.expectEqual(@as(usize, 2), rs.len);
    try tt.expectEqualStrings("日本", "日本語"[rs[0].a..rs[0].b]);
    reset();
}

test "wrap: breaks after a space when the row has one, carrying colors" {
    var wr: [8]Row = undefined;
    const l = "hello \x1b[31mworld foo";
    const rs = wrap(l, 8, 0, &wr);
    try tt.expectEqual(@as(usize, 3), rs.len);
    try tt.expectEqualStrings("hello ", l[rs[0].a..rs[0].b]);
    try tt.expectEqualStrings("\x1b[31mworld ", l[rs[1].a..rs[1].b]);
    try tt.expectEqualStrings("foo", l[rs[2].a..rs[2].b]);
    try tt.expectEqualStrings("\x1b[31m", rs[2].sgr);
}

test "wrap: a word that starts an indented line and is wider than the window fits its rows, no letter lost" {
    var wr: [8]Row = undefined;
    const l = "     " ++ "abcdefghij" ** 12;
    const rs = wrap(l, 40, 5, &wr);
    var at_: usize = 0;
    for (rs, 0..) |r, i| {
        try tt.expectEqual(at_, r.a);
        try tt.expect(lineCols(l[r.a..r.b]) <= @as(usize, if (i == 0) 40 else 35));
        at_ = r.b;
    }
    try tt.expectEqual(l.len, at_);
}

test "lines cut away since the last frame: a press or a drag over them selects nothing" {
    reset();
    defer reset();
    feed("a\nb\nc\nd\n");
    var rows: [8]Slot = undefined;
    shown_fill = collect(4, 80, &rows);
    @memcpy(shown[0..shown_fill], rows[0..shown_fill]);
    shown_view = 4;
    starts.reset();
    owners.reset();
    text.reset();
    feed("e\n");
    press(1, 4);
    try tt.expect(anchor == null);
    press(1, 1);
    drag(2, 4);
    try tt.expectEqual(@as(usize, 0), head.l);
}

test "a click finds the call its line is of: also a wrapped, rewritten or cut line, and none on others" {
    reset();
    defer reset();
    feed("said\n\x1b[=7o ✓ run make\n     out words of it\n\x1b[=0oafter\n");
    feed("\x1b[=8o ✓ run ls\n     progress\r\x1b[Kdone\n\x1b[=0o");
    const S = struct {
        fn at_(y: usize, w: usize) Click {
            var rows: [16]Slot = undefined;
            shown_view = 12;
            shown_fill = collect(shown_view, w, &rows);
            @memcpy(shown[0..shown_fill], rows[0..shown_fill]);
            press(2, y);
            return clickedCall(2, y);
        }
    };
    const want = [_]u32{ 0, 7, 7, 0, 8, 8 };
    for (want, 7..) |id, y| try tt.expectEqual(if (id == 0) Click.none else Click{ .call = id }, S.at_(y, 80));
    try tt.expectEqual(Click{ .call = 7 }, S.at_(9, 15));
    try tt.expectEqual(Click{ .call = 7 }, S.at_(8, 15));
    try tt.expectEqual(Click.none, S.at_(1, 80));
    foot_cut = 2;
    defer foot_cut = 0;
    try tt.expectEqual(Click{ .foot = 3 }, S.at_(14, 80));
    press(2, 8);
    try tt.expectEqual(Click.none, clickedCall(3, 8));
    cutTo(5);
    feed("new\n");
    try tt.expectEqual(Click.none, S.at_(12, 80));
    try tt.expectEqual(starts.len, owners.len);
}

/// The text at the top of a view of `view` rows, `w` columns wide.
fn topText(view: usize, w: usize) []const u8 {
    var rows: [16]Slot = undefined;
    const n = collect(view, w, &rows);
    return line(rows[n - 1].l)[rows[n - 1].r.a..rows[n - 1].r.b];
}

fn anyChange(rnd: std.Random) void {
    const bits = [_][]const u8{ "word ", "longerword", "\n", "\n", "\r\x1b[K", "\x1b[31m", "\x1b[0m", "\u{4e2d}\u{6587}", "- item ", "   ", "\t", "\u{1f680}" };
    switch (rnd.uintLessThan(u8, 12)) {
        0 => cutTo(rnd.uintAtMost(usize, lineCount())),
        1 => feed("\n" ++ prose_mark),
        else => for (0..rnd.uintLessThan(usize, 60)) |_| feed(bits[rnd.uintLessThan(usize, bits.len)]),
    }
}

test "the kept row counts are those of wrapping again, whatever is added, cut or resized" {
    reset();
    defer reset();
    var prng = std.Random.DefaultPrng.init(5);
    var wr: [1024]Row = undefined;
    for (0..400) |step| {
        anyChange(prng.random());
        if (step % 100 == 99) reset();
        const w: usize = if (step % 9 < 5) 40 else 120;
        if (step % 10 == 0) {
            feed("\nshort\nshort\n");
            markFold("7;2");
            feed("more\n");
        }
        if (step % 10 == 5) setFold(7, "a long row " ** 9 ++ "\n" ++ "x\n" ** 4 ++ "less\n", .open);
        if (step % 10 == 8) setFold(7, "short\nshort\nmore\n", .folded);
        for (0..lineCount()) |i| try tt.expectEqual(rowsOf(i, w, &wr).len, rowCountOf(i, w, &wr));
        if (step % 10 == 9) while (folds_n > 0) dropFold(0);
    }
}

test "scrolled up, the view is the one that wrapping every line gives, also past the top and inside a line" {
    reset();
    defer reset();
    var prng = std.Random.DefaultPrng.init(9);
    const rnd = prng.random();
    var wr: [1024]Row = undefined;
    var rows: [16]Slot = undefined;
    var all_rows: [8192]Slot = undefined;
    var in_line: usize = 0;
    var past_top: usize = 0;
    for (0..2000) |step| {
        if (step % 250 == 249) reset();
        anyChange(rnd);
        const w: usize = ([_]usize{ 12, 40, 120 })[step / 7 % 3];
        var n: usize = 0;
        var li = lineCount();
        if (li > 0 and line(li - 1).len == 0) li -= 1;
        while (li > 0) {
            li -= 1;
            const rs = rowsOf(li, w, &wr);
            for (0..rs.len) |k| all_rows[n + k] = .{ .l = li, .r = rs[rs.len - 1 - k] };
            n += rs.len;
        }
        toEnd();
        const want = rnd.uintAtMost(usize, n + 5);
        scrollBy(@intCast(want));
        var up = @min(want, n -| rows.len);
        for (0..2) |_| {
            const got = collect(rows.len, w, &rows);
            try tt.expectEqual(up, scroll);
            try tt.expectEqual(@min(rows.len, n), got);
            for (all_rows[up..][0..got], rows[0..got]) |a, b| {
                try tt.expectEqual(a.l, b.l);
                try tt.expectEqual(a.r.a, b.r.a);
                try tt.expectEqual(a.r.b, b.r.b);
                try tt.expectEqualStrings(a.r.sgr, b.r.sgr);
            }
            in_line += @intFromBool(up > 0 and all_rows[up - 1].l == all_rows[up].l);
            past_top += @intFromBool(want > up);
            if (up == 0) break;
            up -= 1;
            scrollBy(-1);
        }
    }
    try tt.expect(in_line > 100 and past_top > 100);
}

test "a frame far up wraps the lines in view, not all those below it again" {
    reset();
    defer reset();
    for (0..3000) |_| feed("some words of a line that takes two rows\n");
    var rows: [16]Slot = undefined;
    scrollBy(5000);
    _ = collect(16, 30, &rows);
    wraps_in_tests = 0;
    scrollBy(1);
    _ = collect(16, 30, &rows);
    feed("more\n");
    _ = collect(16, 30, &rows);
    try tt.expectEqual(@as(usize, 5002), scroll);
    try tt.expect(wraps_in_tests > 16 and wraps_in_tests < 40);
}

test "prose wraps at a readable width in a wide window, other lines at the window's" {
    reset();
    defer reset();
    feed("x" ** 150 ++ "\n" ++ prose_mark ++ "word " ** 30 ++ "\ny" ++ "\n");
    var rows: [512]Slot = undefined;
    try tt.expectEqual(@as(usize, 4), collect(20, 200, &rows)); // 1 + 2 + 1
    try tt.expectEqual(@as(usize, 100), rows[2].r.b);
    try tt.expectEqual(@as(usize, 7), collect(20, 60, &rows)); // narrower than the cap: 3 + 3 + 1
    try tt.expect(std.mem.indexOfScalar(u8, all(), '=') == null); // the mark is not text
}

test "a list item's and a quote's later rows start under their text; a tab goes to its stop" {
    reset();
    defer reset();
    feed(prose_mark ++ "\x1b[90m\u{2022}\x1b[0m one two three four five six\n");
    var wr: [8]Row = undefined;
    const rs = rowsOf(0, 14, &wr);
    try tt.expectEqual(@as(usize, 3), rs.len);
    try tt.expectEqualStrings("three four ", line(0)[rs[1].a..rs[1].b]);
    try tt.expectEqual(Hang{ .cols = 2 }, hangOf(line(0), 80));
    try tt.expectEqual(Hang{ .cols = 2, .bar = true }, hangOf("\x1b[90m│\x1b[0m said", 80));
    try tt.expectEqual(Hang{ .cols = 6 }, hangOf("  10. ten", 80));
    try tt.expectEqual(Hang{}, hangOf("plain words", 80));
    try tt.expectEqual(Hang{ .cols = 3 }, hangOf("\x1b[0m   after a reset", 80));
    try tt.expectEqual(Hang{ .cols = 5 }, hangOf(" " ** 50 ++ "far in", 80));
    feed("  \tx\n");
    try tt.expectEqualStrings("        x", line(1));
}

test "scrolled up, the top row stays put: wrapped new lines, a growing line, a resize, a taller input" {
    reset();
    feed("l0\nl1\nl2\nl3\nl4\nl5\nl6\nl7\n");
    scrollBy(3);
    try tt.expectEqualStrings("l2", topText(3, 10));
    feed("aaaa bbbb cccc dddd eeee\n"); // 3 rows of 10
    try tt.expectEqualStrings("l2", topText(3, 10));
    feed("one two "); // a line still being written grows from 1 row to 3
    try tt.expectEqualStrings("l2", topText(3, 10));
    feed("three four five six");
    try tt.expectEqualStrings("l2", topText(3, 10));
    try tt.expectEqualStrings("l2", topText(3, 5)); // narrower: the lines below take more rows
    try tt.expectEqualStrings("l2", topText(2, 80)); // one row less for the view
    // new output and a key press between two frames: the key moves from where the reader was
    feed("\nm0\nm1\nm2\nm3\nm4\nm5\n");
    scrollBy(-1);
    try tt.expectEqualStrings("l3", topText(2, 80));
    toEnd();
    try tt.expectEqualStrings("m4", topText(2, 80));
    feed("m6\n"); // at the end again: it follows
    try tt.expectEqualStrings("m5", topText(2, 80));
    reset();
}

test "at the end the view follows when rows fold and more comes before the next frame, and stays when a click opens rows" {
    for ([_]isize{ 0, 1, 9 }) |up| {
        for ([_]bool{ true, false }) |last| {
            reset();
            defer reset();
            var b: [16]u8 = undefined;
            for (0..20) |i| feed(try std.fmt.bufPrint(&b, "l{d}\n", .{i}));
            feed("\x1b[=4oone\n\x1b[=5otwo\n\x1b[=6othree\n\x1b[=0o");
            if (!last) markFold("7;2");
            if (!last) feed("four\n");
            scrollBy(up);
            const top = topText(4, 40);
            shown_fill = collect(4, 40, &shown);
            if (last) try tt.expect(foldLast(&.{ 4, 5, 6 }, 7, "folded\n")) else setFold(7, "folded\n", .folded);
            for (0..9) |i| feed(try std.fmt.bufPrint(&b, "new{d}\n", .{i}));
            try tt.expectEqualStrings(if (up == 0) "new5" else top, topText(4, 40));
            if (up > 0) continue;
            shown_fill = collect(4, 40, &shown);
            setFold(7, "one\ntwo\nthree\nfour\nfive\n", .open);
            feed("new9\n");
            try tt.expectEqualStrings("new5", topText(4, 40));
        }
    }
}

test "scrolled up by fewer rows than a fold takes away: the top row comes back and stays, a row opened at the end does not hold the view" {
    for ([_][]const u8{ "stay", "end", "down", "up", "click" }) |then| {
        reset();
        defer reset();
        var b: [16]u8 = undefined;
        for (0..20) |i| feed(try std.fmt.bufPrint(&b, "l{d}\n", .{i}));
        feed("\x1b[=4oone\n\x1b[=5otwo\n\x1b[=6othree\n\x1b[=0o");
        _ = topText(4, 40);
        const click = std.mem.eql(u8, then, "click");
        if (click) {
            markFold("7;0");
            feed("tail\n");
            shown_fill = collect(4, 40, &shown);
            setFold(7, "a\nb\nc\n", .open);
            _ = topText(4, 40);
            try tt.expect(!follows());
            setFold(7, "folded\n", .folded);
        } else {
            scrollBy(2);
            try tt.expectEqualStrings("l17", topText(4, 40));
            try tt.expect(foldLast(&.{ 4, 5, 6 }, 7, "folded\n"));
        }
        try tt.expectEqualStrings(if (click) "one" else "l17", topText(4, 40));
        try tt.expectEqual(click, follows());
        if (std.mem.eql(u8, then, "end")) toEnd();
        if (std.mem.eql(u8, then, "down")) scrollBy(-1);
        if (std.mem.eql(u8, then, "up")) scrollBy(1);
        _ = topText(4, 40);
        for (0..9) |i| {
            feed(try std.fmt.bufPrint(&b, "new{d}\n", .{i}));
            _ = topText(4, 40);
        }
        const stays = std.mem.eql(u8, then, "stay");
        const up = std.mem.eql(u8, then, "up");
        try tt.expectEqualStrings(if (stays) "l17" else if (up) "l16" else "new5", topText(4, 40));
        try tt.expectEqual(!stays and !up, follows());
    }
}

test "the end of a reply line of 30,000 characters shows in a wide window" {
    reset();
    defer reset();
    feed(prose_mark ++ "word " ** 6000 ++ "END\n");
    var rows: [512]Slot = undefined;
    _ = collect(20, 200, &rows);
    const r = rows[0];
    try tt.expect(std.mem.endsWith(u8, line(r.l)[r.r.a..r.r.b], "END"));
}

const Glass = struct {
    const rows = 12;
    const cols = 24;
    cell: [rows][cols]u8 = @splat(@splat('?')),
    y: usize = 0,
    x: usize = 0,
    end: usize = rows,

    fn take(g: *Glass, s: []const u8) void {
        var i: usize = 0;
        while (i < s.len) {
            const c = s[i];
            if (c == 27 and s[i + 1] == 'M') {
                if (g.y > 0) g.y -= 1 else {
                    std.mem.copyBackwards([cols]u8, g.cell[1..g.end], g.cell[0 .. g.end - 1]);
                    g.cell[0] = @splat(' ');
                }
                i += 2;
            } else if (c == 27) {
                const e = escEnd(s, i);
                var it = std.mem.splitScalar(u8, s[i + 2 .. e - 1], ';');
                const a = std.fmt.parseInt(usize, it.first(), 10) catch 0;
                const b = std.fmt.parseInt(usize, it.next() orelse "", 10) catch 0;
                switch (s[e - 1]) {
                    'H' => {
                        g.y = @max(a, 1) - 1;
                        g.x = @max(b, 1) - 1;
                    },
                    'K' => @memset(g.cell[g.y][@min(g.x, cols - 1)..], ' '),
                    'r' => {
                        g.end = if (b == 0) rows else b;
                        g.y = 0;
                        g.x = 0;
                    },
                    else => {},
                }
                i = e;
            } else if (c == '\n') {
                if (g.y + 1 == g.end) {
                    std.mem.copyForwards([cols]u8, g.cell[0 .. g.end - 1], g.cell[1..g.end]);
                    g.cell[g.end - 1] = @splat(' ');
                } else g.y += 1;
                i += 1;
            } else {
                if (g.x == cols) {
                    g.y += 1;
                    g.x = 0;
                }
                g.cell[g.y][g.x] = c;
                g.x += 1;
                i += 1;
            }
        }
    }
};

test "a frame sent as what changed leaves the same screen as the whole frame, after any move of the view" {
    const t = std.testing;
    var ends: [2][Frame.max_rows]u32 = undefined;
    var fs = [2]Frame{ .{ .ends = &ends[0], .w = Glass.cols }, .{ .ends = &ends[1], .w = Glass.cols } };
    defer for (&fs) |*f| f.bytes.free();
    var o = Buf.init(1 << 20);
    defer o.free();
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    var seen = Glass{};
    var top: usize = 500;
    var sent: usize = 0;
    var all_: usize = 0;
    for (0..3000) |k| {
        const f = &fs[k & 1];
        const view = 5 + r.uintLessThan(usize, Glass.rows - 4);
        top = top + r.uintLessThan(usize, 14) - @min(top, r.uintLessThan(usize, 14));
        f.bytes.truncate(0);
        f.n = 0;
        for (0..Glass.rows) |i| {
            const l = top + i;
            if (i >= 8) f.bytes.print("foot {d}", .{if (r.uintLessThan(u8, 9) == 0) k else 0}) else if (l % 5 != 0) f.bytes.print("line {d} {s}", .{ l, if (r.uintLessThan(u8, 9) == 0) "changed" else "" });
            if (l % 7 == 0) f.bytes.add("=" ** (Glass.cols - 9));
            f.bytes.add("\x1b[0m");
            f.endRow();
        }
        o.truncate(0);
        change(&o, null, f, view);
        all_ += o.len;
        var want = Glass{};
        want.take(o.items());
        if (k > 0) {
            o.truncate(0);
            change(&o, &fs[1 - (k & 1)], f, view);
        }
        sent += o.len;
        seen.take(o.items());
        try t.expectEqualDeep(want.cell, seen.cell);
        try t.expectEqual(Glass.rows, seen.end);
    }
    try t.expect(sent * 5 < all_ * 4);
    o.truncate(0);
    change(&o, &fs[0], &fs[0], 8);
    try t.expectEqual(0, o.len);
}

test "one row further down sends one row; a row that may wrap sends the one under it too" {
    const t = std.testing;
    var ends: [2][Frame.max_rows]u32 = undefined;
    var fs = [2]Frame{ .{ .ends = &ends[0], .w = 10 }, .{ .ends = &ends[1], .w = 10 } };
    defer for (&fs) |*f| f.bytes.free();
    for (&fs, 0..) |*f, k| for (0..10) |i| {
        if (i < 8) f.bytes.print("r{d}", .{i + k}) else f.bytes.add("foot");
        f.endRow();
    };
    var o = Buf.init(1 << 20);
    defer o.free();
    change(&o, &fs[0], &fs[1], 8);
    try t.expectEqualStrings("\x1b[0m\x1b[1;8r\x1b[8;1H\n\x1b[r\x1b[8;1H\x1b[0m\x1b[Kr8", o.items());
    try t.expect(mayWrap("\x1b[1m──────", 10) and !mayWrap("\x1b[38;5;200m0123456789", 10));
    fs[1].w = 1;
    o.truncate(0);
    change(&o, &fs[0], &fs[1], 8);
    try t.expect(std.mem.endsWith(u8, o.items(), "\x1b[9;1H\x1b[0m\x1b[Kfoot\x1b[10;1H\x1b[0m\x1b[Kfoot"));
}

test "a click opens a row in place, also while the view waits for text below a row further down" {
    reset();
    defer reset();
    var b: [16]u8 = undefined;
    for (0..12) |i| feed(try std.fmt.bufPrint(&b, "l{d}\n", .{i}));
    markFold("9;0");
    feed("old fold\n");
    feed("mid\nmid2\n");
    feed("\x1b[=4oone\n\x1b[=5otwo\n\x1b[=6othree\n\x1b[=0o");
    _ = topText(4, 40);
    scrollBy(1);
    try tt.expectEqualStrings("mid", topText(4, 40));
    try tt.expect(foldLast(&.{ 4, 5, 6 }, 7, "folded\n"));
    shown_fill = collect(4, 40, &shown);
    try tt.expectEqualStrings("old fold", topText(4, 40));
    setFold(9, "a\nb\nc\nd\ne\n", .open);
    try tt.expectEqualStrings("a", topText(4, 40));
}

test "scrolling further up while the view waits does not make it follow, where the whole text fits the window too" {
    reset();
    defer reset();
    feed("l0\nl1\n\x1b[=4oone\n\x1b[=5otwo\n\x1b[=6othree\n\x1b[=0o");
    _ = topText(4, 40);
    scrollBy(1);
    try tt.expectEqualStrings("l0", topText(4, 40));
    try tt.expect(foldLast(&.{ 4, 5, 6 }, 7, "folded\n"));
    try tt.expectEqualStrings("l0", topText(4, 40));
    try tt.expect(!follows());
    scrollBy(1);
    _ = topText(4, 40);
    try tt.expect(!follows());
}
