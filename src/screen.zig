//! Full-screen mode (awl --full, /full): the alternate screen holds the conversation in
//! a view that scrolls (PgUp/PgDn, mouse wheel), with the live area, the input and the
//! status line pinned at the bottom. ui's output stream (text, SGR colors, "\n", and
//! "\r\x1b[K" line rewrites) is kept as a transcript of lines and drawn from there.
//! Leaving the mode prints the transcript to the normal screen, so nothing is lost.
//! A drag selects text in the view (copied on release, by tui); Shift-drag is the terminal's own.
const std = @import("std");
const sys = @import("sys.zig");
const Buf = @import("buf.zig").Buf;

pub var on = false;

var text = Buf.init(1 << 30); // the transcript: lines separated by '\n', SGR codes kept
var starts = Buf.init(64 << 20); // u32 offset of each line's start
var esc: enum { none, esc, csi, osc } = .none;
var seq: [32]u8 = undefined;
var seq_n: usize = 0;
var cr = false; // a bare '\r': what follows rewrites the line

pub var scroll: usize = 0; // rows the view is moved up from the bottom
const Point = struct { l: usize, a: usize, b: usize }; // a cell: its line, and its bytes [a, b) in that line
var anchor: ?Point = null; // where the drag started
var head: Point = undefined; // where the pointer is now
var unseen: usize = 0; // lines added while scrolled up

fn lineCount() usize {
    return starts.len / 4;
}

fn lineStart(i: usize) usize {
    return std.mem.readInt(u32, starts.items()[i * 4 ..][0..4], .little);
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
    if (scroll > 0) { // scrolled up: keep the view where it is
        scroll += 1;
        unseen += 1;
    }
}

/// Empty the current line (a "\r\x1b[K" rewrite).
fn clearLine() void {
    if (anchor) |p| if (p.l + 1 >= lineCount() or head.l + 1 >= lineCount()) {
        anchor = null; // its offsets would point into the new text
    };
    text.truncate(lineStart(lineCount() - 1));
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
                text.byte(if (c == '\t') ' ' else c);
            },
        },
        .esc => esc = switch (c) {
            '[' => .csi,
            ']' => .osc,
            else => .none, // includes the '\\' that ends an OSC

        },
        .csi => {
            if (seq_n < seq.len) seq[seq_n] = c;
            seq_n += 1;
            if (c < 0x40 or c > 0x7e) continue;
            esc = .none;
            switch (c) {
                'm' => { // color: kept
                    if (cr) clearLine();
                    cr = false;
                    text.add("\x1b[");
                    text.add(seq[0..@min(seq_n, seq.len)]);
                },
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

/// Forget everything (leaving the mode).
pub fn reset() void {
    text.reset();
    starts.reset();
    scroll = 0;
    unseen = 0;
    cr = false;
    esc = .none;
    anchor = null;
    shown_fill = 0;
}

/// The whole transcript, for printing on the normal screen.
pub fn all() []const u8 {
    return text.items();
}

pub fn scrollBy(rows: isize) void {
    if (rows < 0) {
        scroll -|= @intCast(-rows);
    } else scroll += @intCast(rows);
    if (scroll == 0) unseen = 0;
}

/// Columns a character takes: 2 for East Asian wide and emoji, else 1. The main blocks
/// only; a rarer wide character counts 1.
pub fn cells(c: []const u8) usize {
    const cp = std.unicode.utf8Decode(c) catch return 1;
    const wide = [_][2]u21{
        .{ 0x1100, 0x115F },   .{ 0x2E80, 0x303E },   .{ 0x3041, 0xA4CF },   .{ 0xAC00, 0xD7A3 },
        .{ 0xF900, 0xFAFF },   .{ 0xFE30, 0xFE4F },   .{ 0xFF00, 0xFF60 },   .{ 0xFFE0, 0xFFE6 },
        .{ 0x1F300, 0x1F64F }, .{ 0x1F900, 0x1F9FF }, .{ 0x20000, 0x3FFFD },
    };
    for (wide) |r| if (cp >= r[0] and cp <= r[1]) return 2;
    return 1;
}

/// One screen row of a line: bytes [a, b) and the last color set before a.
const Row = struct { a: usize, b: usize, sgr: []const u8 };

/// Split `l` into rows of at most `w` columns, after a space where the row has one.
/// Escape sequences take no room; a character takes `cells` columns.
fn wrap(l: []const u8, w: usize, out: []Row) []Row {
    var n: usize = 0;
    var a: usize = 0;
    var cols: usize = 0;
    var sgr: []const u8 = "";
    var row_sgr: []const u8 = "";
    var sp: usize = 0; // just after the last space seen, its column, and the color there
    var sp_cols: usize = 0;
    var sp_sgr: []const u8 = "";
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
        if (cols + cw > w and cols > 0) {
            if (n == out.len) return out[0..n];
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
        }
        i += k;
        cols += cw;
        if (l[i - k] == ' ') { // a row may break after this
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

/// The rows the view shows, bottom first (at most `view`). A scroll past the top is
/// pulled back so the first page shows.
fn collect(view: usize, w: usize, rows: []Slot) usize {
    const room = @min(view, rows.len);
    var got: usize = 0; // rows passed so far, from the bottom
    var skip = scroll;
    var fill: usize = 0;
    var li = lineCount();
    if (li > 0 and line(li - 1).len == 0) li -= 1; // the line being written is still empty
    var wr: [256]Row = undefined;
    while (li > 0 and fill < room) {
        li -= 1;
        const rs = wrap(line(li), w, &wr);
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
            if (scroll == 0) unseen = 0;
            return collect(view, w, rows);
        }
    }
    return fill;
}

/// Draw the screen: the transcript in the top rows, then `bottom` (rows already cut to
/// the width, each with its own colors) at the foot. The cursor goes to `cursor`
/// (row within `bottom`, column), or is hidden.
pub fn draw(bottom: []const []const u8, cursor: ?[2]usize) void {
    const h: usize = sys.termRows();
    const w: usize = sys.termCols();
    const foot = @min(bottom.len, h -| 1);
    const view = h - foot;
    var b = Buf.init(1 << 20);
    defer b.free();
    b.add("\x1b[?2026h\x1b[?25l"); // draw in one frame; cursor hidden while drawing
    const fill = collect(view, w, &shown);
    shown_fill = fill;
    shown_view = view;
    const rows = &shown;
    // fill the view top-down: blank rows first when the transcript is short
    var r: usize = 0;
    while (r < view) : (r += 1) {
        b.print("\x1b[{d};1H\x1b[0m", .{r + 1});
        const from_top = view - 1 - r;
        if (from_top < fill) {
            const x = rows[from_top];
            b.add(x.r.sgr);
            drawRow(&b, x.l, x.r.a, x.r.b);
        }
        b.add("\x1b[0m\x1b[K");
    }
    if (scroll > 0 and view > 0) { // where we are, top right
        var tb: [64]u8 = undefined;
        const t = if (unseen > 0) std.fmt.bufPrint(&tb, " ↓ {d} new · PgDn ", .{unseen}) catch "" else std.fmt.bufPrint(&tb, " ↑ {d} rows · PgDn ", .{scroll}) catch "";
        const tw = std.unicode.utf8CountCodepoints(t) catch t.len;
        b.print("\x1b[1;{d}H\x1b[7m{s}\x1b[0m", .{ (w -| tw) + 1, t });
    }
    for (bottom[bottom.len - foot ..], 0..) |row, k| {
        b.print("\x1b[{d};1H\x1b[0m{s}\x1b[0m\x1b[K", .{ view + k + 1, row });
    }
    if (cursor) |c| {
        const cr_row = c[0] -| (bottom.len - foot);
        b.print("\x1b[{d};{d}H\x1b[?25h", .{ view + cr_row + 1, c[1] + 1 });
    }
    b.add("\x1b[?2026l");
    sys.writeAll(sys.stdout, b.items()) catch {};
}

/// The cell at screen row `y`, column `x` (1-based) of the last frame; a column past the text
/// is the row's end. A row below the view (the input, the status line) is null, or the view's
/// last row when `clamp` (a drag that went there). Null over blank rows.
fn at(x: usize, y: usize, clamp: bool) ?Point {
    if (shown_view == 0 or (y > shown_view and !clamp)) return null;
    const from_top = shown_view - @min(@max(y, 1), shown_view);
    if (from_top >= shown_fill) return null;
    const s = shown[from_top];
    const l = line(s.l);
    const end = @min(s.r.b, l.len); // the line may have been rewritten since the frame
    var i = @min(s.r.a, end);
    var col: usize = 1;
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
    if (anchor) |p| head = p;
}

pub fn drag(x: usize, y: usize) void {
    if (anchor != null) head = at(x, y, true) orelse return;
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
    const rs = wrap(l, 4, &wr);
    try tt.expectEqual(@as(usize, 2), rs.len);
    try tt.expectEqualStrings("\x1b[32mabcd", l[rs[0].a..rs[0].b]);
    try tt.expectEqualStrings("ef\x1b[0mgh", l[rs[1].a..rs[1].b]);
    try tt.expectEqualStrings("\x1b[32m", rs[1].sgr);
    try tt.expectEqual(@as(usize, 1), wrap("", 4, &wr).len);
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
    scroll = 1;
    feed("d\n");
    try tt.expectEqual(@as(usize, 2), scroll);
    feed("x\x1b]0;title\x1b\\y\n");
    try tt.expectEqualStrings("xy", line(lineCount() - 2));
    reset();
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
    const rs = wrap("日本語", 4, &wr); // 6 columns: two rows of 4
    try tt.expectEqual(@as(usize, 2), rs.len);
    try tt.expectEqualStrings("日本", "日本語"[rs[0].a..rs[0].b]);
    reset();
}

test "wrap: breaks after a space when the row has one, carrying colors" {
    var wr: [8]Row = undefined;
    const l = "hello \x1b[31mworld foo";
    const rs = wrap(l, 8, &wr);
    try tt.expectEqual(@as(usize, 3), rs.len);
    try tt.expectEqualStrings("hello ", l[rs[0].a..rs[0].b]);
    try tt.expectEqualStrings("\x1b[31mworld ", l[rs[1].a..rs[1].b]);
    try tt.expectEqualStrings("foo", l[rs[2].a..rs[2].b]);
    try tt.expectEqualStrings("\x1b[31m", rs[2].sgr);
}
