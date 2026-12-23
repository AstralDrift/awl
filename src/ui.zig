//! Inline terminal output. No alternate screen: the terminal keeps scrollback.
//! One-shot mode (-p) writes the answer to stdout and everything else to stderr.
const std = @import("std");
const sys = @import("sys.zig");

pub var quiet = false; // tests
pub var color = false; // stdout is a terminal
pub var no_color = false; // NO_COLOR is set: bold and dim stay, hues go
pub var oneshot = false;
pub var json_out = false; // -p --output-format json: the reply goes into the result object, not out as text

// Theme: SGR sequences built from Omarchy's colors.toml.
const Sgr = struct { b: [24]u8 = undefined, n: usize = 0 };
var th = struct { accent: Sgr = .{}, fg: Sgr = .{}, muted: Sgr = .{}, red: Sgr = .{}, green: Sgr = .{}, yellow: Sgr = .{} }{};

fn sgr(s: *const Sgr) []const u8 {
    if (!color or no_color) return "";
    return s.b[0..s.n];
}
fn reset() []const u8 {
    return if (color) "\x1b[0m" else "";
}

fn setColor(s: *Sgr, hex: []const u8) void {
    const h = std.mem.trimStart(u8, hex, "#");
    if (h.len != 6) return;
    const v = std.fmt.parseInt(u24, h, 16) catch return;
    const out = std.fmt.bufPrint(&s.b, "\x1b[38;2;{d};{d};{d}m", .{ v >> 16, (v >> 8) & 0xff, v & 0xff }) catch return;
    s.n = out.len;
}

var theme_stamp: i64 = 0; // mtime (ns) of the colors.toml loaded last

fn themePath(pb: []u8) ?[]const u8 {
    const home = sys.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(pb, "{s}/.local/state/omarchy/current/theme/colors.toml", .{home}) catch null;
}

fn themeStamp(path: []const u8) i64 {
    var zb: [520]u8 = undefined;
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(std.os.linux.AT.FDCWD, sys.z(&zb, path), 0, .{ .MTIME = true }, &st);
    if (std.os.linux.errno(rc) != .SUCCESS) return 0;
    return st.mtime.sec * std.time.ns_per_s + st.mtime.nsec;
}

/// Reload the colors if Omarchy switched themes since the last load (one statx).
pub fn themeTick() void {
    var pb: [512]u8 = undefined;
    const p = themePath(&pb) orelse return;
    if (themeStamp(p) == theme_stamp) return;
    loadTheme();
    askColors(); // the terminal's have changed with it
}

/// Ask the terminal for its colours; the answer comes among the keys (look.take).
pub fn askColors() void {
    if (color and !oneshot and !quiet and capture == null) sys.writeAll(sys.stdout, look.question()) catch {};
}

/// Load the active Omarchy theme. Missing file → terminal default colors.
pub fn loadTheme() void {
    const fallback = .{ .{ &th.accent, "\x1b[34m" }, .{ &th.fg, "\x1b[39m" }, .{ &th.muted, "\x1b[90m" }, .{ &th.red, "\x1b[31m" }, .{ &th.green, "\x1b[32m" }, .{ &th.yellow, "\x1b[33m" } };
    inline for (fallback) |f| {
        @memcpy(f[0].b[0..f[1].len], f[1]);
        f[0].n = f[1].len;
    }
    var pb: [512]u8 = undefined;
    const path = themePath(&pb) orelse return;
    theme_stamp = themeStamp(path);
    var fb: [8192]u8 = undefined;
    const text = sys.readFile(path, &fb) catch return;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const k = std.mem.trim(u8, line[0..eq], " \t");
        const v = std.mem.trim(u8, line[eq + 1 ..], " \t\"");
        if (std.mem.eql(u8, k, "accent")) setColor(&th.accent, v);
        if (std.mem.eql(u8, k, "foreground")) setColor(&th.fg, v);
        if (std.mem.eql(u8, k, "muted")) setColor(&th.muted, v);
        if (std.mem.eql(u8, k, "dark_foreground")) setColor(&th.muted, v);
        if (std.mem.eql(u8, k, "red")) setColor(&th.red, v);
        if (std.mem.eql(u8, k, "green")) setColor(&th.green, v);
        if (std.mem.eql(u8, k, "yellow")) setColor(&th.yellow, v);
        const h = std.mem.trimStart(u8, v, "#");
        if (h.len == 6) if (std.fmt.parseInt(u24, h, 16) catch null) |x| look.theme(k, .{ @intCast(x >> 16), @intCast((x >> 8) & 0xff), @intCast(x & 0xff) });
    }
}

pub fn accent() []const u8 {
    return sgr(&th.accent);
}
pub fn muted() []const u8 {
    return sgr(&th.muted);
}
pub fn yellow() []const u8 {
    return sgr(&th.yellow);
}
pub fn red() []const u8 {
    return sgr(&th.red);
}
pub fn green() []const u8 {
    return sgr(&th.green);
}
pub fn fg() []const u8 {
    return sgr(&th.fg);
}
pub fn plain() []const u8 {
    return reset();
}

// Output is staged in a small buffer and flushed once per call.
var ob: [8192]u8 = undefined;
var on: usize = 0;
pub var capture: ?*Buf = null; // tests: collect output here instead
/// The line of prose under way, broken between words (off in full screen, which does that when it draws).
var prose_line = @import("wrap.zig").Wrap{ .out = &emit };
fn put(s: []const u8) void {
    const k = if (prose_line.on) prose_line.feed(s) else 0;
    if (k < s.len) emit(s[k..]);
}
fn emit(s: []const u8) void {
    if (live and live_below) { // the live area is under a line (reply or reasoning) still being written
        live = false;
        live_below = false;
        live_rows = 0;
        emit("\x1b[J");
    } else if (live) { // the live area is on screen: clear it before real output
        live = false;
        const up = liveUp(sys.termCols());
        var cb: [32]u8 = undefined; // never ESC[J from the top left corner: tmux saves such a clear in its history
        emit(if (up > 0) std.fmt.bufPrint(&cb, "\x1b[{d}A\r\x1b[K\r\n\x1b[J\x1b[A", .{up}) catch "\r\x1b[K" else "\r\x1b[K");
        live_rows = 0;
    }
    var rest = s;
    while (rest.len > ob.len - on) { // in buffer-sized pieces: each goes where flushTo sends output (held, the screen)
        const k = ob.len - on;
        @memcpy(ob[on..], rest[0..k]);
        on = ob.len;
        rest = rest[k..];
        flushTo(if (oneshot) sys.stderr else sys.stdout);
    }
    @memcpy(ob[on .. on + rest.len], rest);
    on += rest.len;
}
var last_out: u64 = 0;

// The display column the output stopped at (a wide character two): drawLive() must not draw under a
// line that just filled the last column, where the terminal holds a pending wrap that moving the
// cursor away and back loses (the next character then overwrote the last one).
var out_col: usize = 0;
var out_esc: enum { none, esc, csi, osc } = .none;
var out_cp: [4]u8 = undefined;
var out_cp_n: usize = 0;
var out_cp_len: usize = 1;
fn trackCol(s: []const u8) void {
    for (s) |c| switch (out_esc) {
        .none => switch (c) {
            0x1b => out_esc = .esc,
            '\r', '\n' => {
                if (c == '\n') if (row_log) |l| l.add(out_col);
                out_col = 0;
                out_cp_n = 0;
            },
            '\t' => out_col = (out_col / 8 + 1) * 8,
            0x80...0xff => {
                if ((c & 0xC0) != 0x80) { // a lead byte starts a new character
                    out_cp_len = std.unicode.utf8ByteSequenceLength(c) catch 1;
                    out_cp_n = 0;
                } else if (out_cp_n == 0) continue; // a stray continuation byte
                out_cp[out_cp_n] = c;
                out_cp_n += 1;
                if (out_cp_n == out_cp_len) {
                    out_col += screen.cells(out_cp[0..out_cp_n]);
                    out_cp_n = 0;
                }
            },
            else => if (c >= 0x20 and c != 0x7f) {
                out_col += 1;
            },
        },
        .esc => out_esc = if (c == '[') .csi else if (c == ']') .osc else .none,
        .csi => if (c >= 0x40 and c <= 0x7e) {
            out_esc = .none;
        },
        .osc => if (c == 0x07 or c == '\\') {
            out_esc = .none;
        },
    };
}

/// The widths of the rows printed while `row_log` is set.
pub const RowLog = struct {
    cols: [32]usize = undefined,
    n: usize = 0,
    fn add(l: *RowLog, c: usize) void {
        if (l.n < l.cols.len) l.cols[l.n] = c;
        l.n += 1;
    }
};
pub var row_log: ?*RowLog = null;

/// Set while something above the prompt is still being drawn (the welcome's owl): called once, before
/// any output that moves the cursor or scrolls, to finish it.
pub var scene: ?*const fn () void = null;
pub fn sceneEnd() void {
    const f = scene orelse return;
    scene = null;
    f();
}

fn flushTo(fd: sys.fd_t) void {
    if (on > 0) sceneEnd();
    if (on > 0) last_out = sys.nowNs();
    trackCol(ob[0..on]);
    if (capture) |c| c.add(ob[0..on]) else if (screen.on) {
        screen.feed(ob[0..on]);
        on = 0;
        return requestDraw();
    } else if (holding) held_out.add(ob[0..on]) else if (!quiet) sys.writeAll(fd, ob[0..on]) catch {};
    on = 0;
}

/// The agents view is up while a turn runs: output waits here and is printed when the view
/// closes (full screen keeps feeding its own screen, drawn then); the live area is not drawn.
pub var holding = false;
var held_out = Held{};

/// What was printed while held: the first and the newest part of it, ~1 MB in all. A turn
/// that printed more shows a line for what was left out, cut at line ends (no escape
/// sequence split; colors and links are reset before the note).
const Held = struct {
    const half = 512 << 10;
    head: Buf = Buf.init(half),
    tail: Buf = Buf.init(half),
    total: usize = 0,
    cut: bool = false, // the tail lost its oldest bytes

    fn add(h: *Held, s0: []const u8) void {
        h.total += s0.len;
        var s = s0;
        if (h.tail.len == 0 and !h.cut) {
            const k = @min(s.len, half - h.head.len);
            h.head.add(s[0..k]);
            s = s[k..];
        }
        if (s.len == 0) return;
        if (h.tail.len + s.len > half) { // keep the newest half
            const keep = @min(h.tail.len, (half / 2) -| @min(s.len, half / 2));
            const t = h.tail.items();
            std.mem.copyForwards(u8, t[0..keep], t[t.len - keep ..]);
            h.tail.truncate(keep);
            if (s.len > half / 2) s = s[s.len - half / 2 ..];
            h.cut = true;
        }
        h.tail.add(s);
    }

    /// Everything in order, or the head to its last line end, the note, the tail from its first.
    fn out(h: *Held, o: *Buf) void {
        if (!h.cut) {
            o.add(h.head.items());
            o.add(h.tail.items());
        } else {
            const hd = h.head.items();
            const a = hd[0..if (std.mem.lastIndexOfScalar(u8, hd, '\n')) |i| i + 1 else 0];
            const tl = h.tail.items();
            const b = tl[if (std.mem.indexOfScalar(u8, tl, '\n')) |i| i + 1 else 0..]; // no line end at all: keep it whole
            o.add(a);
            o.print("\x1b[0m\x1b]8;;\x1b\\{s}\u{2026} {d} KB not shown (/expand / the session view){s}\r\n", .{ muted(), (h.total - a.len - b.len + 1023) / 1024, reset() });
            o.add(b);
        }
        h.head.free();
        h.tail.free();
        h.* = .{};
    }
};

pub fn hold(on_: bool) void {
    if (on_ == holding) return;
    if (on_) {
        if (live) put(""); // take the live area off the screen first
        flush();
        holding = true;
        return;
    }
    holding = false;
    var o = Buf.init(1200 << 10);
    defer o.free();
    held_out.out(&o);
    write(o.items());
    if (screen.on) drawNow();
}

/// Bytes for the terminal, held while the agents view is up.
pub fn write(s: []const u8) void {
    sceneEnd();
    if (holding and !screen.on) held_out.add(s) else if (!quiet) sys.writeAll(sys.stdout, s) catch {};
}

const screen = @import("screen.zig");
const fit = @import("fit.zig");
const look = @import("look.zig");
const ledger = @import("ledger.zig");
const Buf = @import("buf.zig").Buf;

/// The colour of a role; "" where the output has none.
pub fn sty(r: look.Role) []const u8 {
    return if (color) look.on(r, .none, .{}) else "";
}
fn styBold(r: look.Role) []const u8 {
    return if (color) look.on(r, .none, .{ .bold = true }) else "";
}

/// What stands above the place where the next entry goes: one blank row is around a message, an answer and an
/// entry that shows more than its row, and never two.
const Entry = enum { blank, row, open };
var above: Entry = .blank;
fn sep(next: Entry) void {
    if (above != .blank and !(above == .row and next == .row)) put("\n");
    above = next;
}

/// The blank row before the prompt.
pub fn gap() void {
    if (oneshot or above == .blank) return;
    endMessage();
    put("\n");
    above = .blank;
    flush();
}

fn width() usize {
    return @as(usize, sys.termCols()) -| 1;
}

fn printRow(r: ledger.Row) void {
    row_buf.truncate(0);
    var x = r;
    x.color = color;
    ledger.row(&row_buf, x, sys.termCols());
    put(row_buf.items());
    put("\n");
}
var row_buf = Buf.init(64 << 10);
/// Full-screen mode: draws the whole screen (set by tui).
pub var redraw: ?*const fn () void = null;
pub var busy = false; // a turn is running: full-screen mode shows the live area
var last_draw: u64 = 0;
var draw_pending = false;

/// Redraw now, or at the next tick when the last frame was under 30 ms ago.
fn requestDraw() void {
    const now = sys.nowNs();
    if (now -| last_draw < 30 * std.time.ns_per_ms) {
        draw_pending = true;
        return;
    }
    drawNow();
}

pub fn drawNow() void {
    const f = redraw orelse return;
    if (holding) {
        draw_pending = true;
        return;
    }
    last_draw = sys.nowNs();
    draw_pending = false;
    f();
}

/// Full-screen mode: the live area as rows (separated by '\n'): the checklist and the
/// timer line with the reasoning tail and queue counts (the draft is in the input box).
pub fn liveRows(b: *Buf, w: usize) void {
    var pb: [4096]u8 = undefined;
    const p = panel(&pb, w);
    var it = std.mem.splitSequence(u8, p, "\r\n");
    while (it.next()) |r| if (r.len > 0) {
        b.add(r);
        b.byte('\n');
    };
    var tb: [24 << 10]u8 = undefined;
    var tr = std.mem.splitSequence(u8, thoughtRows(&tb, w), "\r\n");
    while (tr.next()) |r| if (r.len > 0) {
        b.add(r);
        b.byte('\n');
    };
    const cr = liveCall(&tb, w);
    if (cr.len > 0) {
        b.add(cr[0 .. cr.len - 2]);
        b.byte('\n');
    }
    var pr = std.mem.splitSequence(u8, previewRows(&tb, w), "\r\n");
    while (pr.next()) |r| if (r.len > 0) {
        b.add(r);
        b.byte('\n');
    };
    b.add(kidArea(w, "\n"));
    const secs = (sys.nowNs() - live_t0) / std.time.ns_per_s;
    b.print("{s}{s} {d}s", .{ muted(), if (thinking) "∴" else "⋯", secs });
    var cols: usize = 4 + std.fmt.count("{d}", .{secs});
    var fb: [96]u8 = undefined;
    b.add(thoughtLabel(&fb));
    b.add(outputLabel(&fb));
    b.add(formingLabel(&fb));
    b.add(tableLabel(&fb));
    b.add(tasksLabel(&fb));
    b.add(subsLabel(&fb));
    b.add(viewLabel(&fb));
    if (queued > 0) {
        b.print(" · {d} queued", .{queued});
        cols += 11;
    }
    if (held.len > 0) {
        b.print(" · then {s}", .{held[0..@min(held.len, 40)]});
        cols += 8 + @min(held.len, 40);
    }
    b.add(reset());
}
fn flush() void {
    flushTo(if (oneshot) sys.stderr else sys.stdout);
}
var print_buf = Buf.init(1 << 20);
fn print(comptime f: []const u8, a: anytype) void {
    print_buf.truncate(0); // keeps its pages: no syscall per line
    print_buf.print(f, a);
    put(print_buf.items());
}

// Stream state for one assistant turn.
var bol = true;
var fence = false;
var ticks: u8 = 0;
var thinking = false;
var think_start: u64 = 0;
pub var think_rows: ?usize = null; // AWL_THINK_ROWS: reasoning rows at most in `peek`; null: from the window's height
var thought_rows: usize = 0; // rows the last thoughtRows() wrote
var thought_high: usize = 0; // the most rows this thought took: the area does not shrink while it goes on

/// `peek`: whole sentences of the reasoning, one more at most every `step_ns`, under the ones before
/// it. Models think some twenty times faster than people read, so most sentences are passed over; the
/// ones shown stay long enough to read. /think last has them all.
const Gist = struct {
    const step_ns = 2 * std.time.ns_per_s;
    const Line = struct { b: [240]u8 = undefined, n: usize = 0 };
    part: Line = .{}, // the sentence being written
    next: Line = .{}, // the newest whole one, not shown yet
    said: [64]Line = undefined, // those shown, in a ring
    said_n: usize = 0,
    at: u64 = 0, // when the last one was shown

    fn start(g: *Gist) void {
        g.part.n = 0;
        g.next.n = 0;
        g.said_n = 0;
    }

    fn feed(g: *Gist, s: []const u8) void {
        for (s) |c| g.char(c);
    }

    fn char(g: *Gist, c0: u8) void {
        const p = &g.part;
        if (c0 == '\n') return g.end(p.n);
        var c = if (c0 < 0x20 or c0 == 0x7f) ' ' else c0; // no control codes on the live rows
        if (c >= 0x80 and c <= 0x9F and p.n > 0 and p.b[p.n - 1] == 0xC2) { // nor C1 controls
            p.n -= 1;
            c = ' ';
        }
        if (c == ' ') {
            if (p.n == 0 or p.b[p.n - 1] == ' ') return;
            if (sentenceEnd(p.b[0..p.n])) return g.end(p.n);
        }
        if (p.n == p.b.len) { // no end in sight: cut after a word, else after a character
            var k = p.n;
            while (k > p.b.len / 2 and p.b[k - 1] != ' ') k -= 1;
            if (p.b[k - 1] != ' ') {
                k = p.n;
                while (k > 0 and (p.b[k - 1] & 0xC0) == 0x80) k -= 1;
                k -|= 1;
            }
            g.end(k);
        }
        p.b[p.n] = c;
        p.n += 1;
        if (c == 0x82 or c == 0x81 or c == 0x9F) for ([_][]const u8{ "。", "！", "？" }) |e| if (std.mem.endsWith(u8, p.b[0..p.n], e)) return g.end(p.n);
    }

    /// The first `k` bytes of the part are whole: next in turn, over one that was still waiting.
    fn end(g: *Gist, k: usize) void {
        const p = &g.part;
        var t = std.mem.trim(u8, p.b[0..k], " ");
        while (t.len > 0 and (t[0] == '#' or t[0] == '>' or t[0] == ' ' or std.mem.startsWith(u8, t, "- ") or std.mem.startsWith(u8, t, "* "))) t = t[1..];
        var n: usize = 0;
        var words: usize = 0;
        var b: [240]u8 = undefined;
        var i: usize = 0;
        while (i < t.len) : (i += 1) {
            if (std.mem.startsWith(u8, t[i..], "**")) {
                i += 1;
                continue;
            }
            b[n] = t[i];
            n += 1;
            words += @intFromBool(std.ascii.isAlphanumeric(t[i]) or t[i] >= 0x80);
        }
        if (words > 2) { // not a lone bracket or a list number
            @memcpy(g.next.b[0..n], b[0..n]);
            g.next.n = n;
        }
        std.mem.copyForwards(u8, p.b[0 .. p.n - k], p.b[k..p.n]);
        p.n -= k;
    }

    /// The newest whole sentence.
    fn newest(g: *const Gist) []const u8 {
        const l = if (g.next.n > 0) &g.next else if (g.said_n > 0) &g.said[(g.said_n - 1) % g.said.len] else &g.part;
        return l.b[0..l.n];
    }

    /// Show the waiting sentence if the last one has had its time. True: the rows changed.
    fn step(g: *Gist, now: u64) bool {
        if (g.next.n == 0 or (g.said_n > 0 and now -| g.at < step_ns)) return false;
        g.said[g.said_n % g.said.len] = g.next;
        g.said_n += 1;
        g.next.n = 0;
        g.at = now;
        return true;
    }
};
var gist: Gist = .{};

/// `s` ends a sentence if a space follows: ". ! ?" (a quote or bracket may close after it), but not
/// "e.g." or "1.".
fn sentenceEnd(s0: []const u8) bool {
    const s = std.mem.trimEnd(u8, s0, "\"')*`");
    if (s.len < 16) return false;
    return switch (s[s.len - 1]) {
        '!', '?' => true,
        '.' => s[s.len - 3] != '.' and s[s.len - 3] != ' ',
        else => false,
    };
}

/// How much of the model's reasoning shows (AWL_THINK_VIEW, /think, Ctrl-O). A view
/// only: what the model is sent and its token budget do not change.
pub const ThinkView = enum { off, peek, full };
pub var think_view: ThinkView = .peek;

/// How much of the work shows, one setting for all of it (AWL_VIEW, /view, Ctrl-O): one line a step; the
/// default; everything in full; that and what each request and call cost. A view only, as think_view is.
pub const View = enum { compact, normal, detailed, behind };
pub var view: View = .normal;

pub fn viewName(v: View) []const u8 {
    return if (v == .behind) "behind the scenes" else @tagName(v);
}

/// Each view has its own thinking view; AWL_THINK_VIEW and /think set another until the view changes.
pub fn viewThink(v: View) ThinkView {
    return switch (v) {
        .compact => .off,
        .normal => if (think_rows == 0) .off else .peek,
        .detailed, .behind => .full,
    };
}

pub fn setView(v: View) void {
    view = v;
    setThink(viewThink(v));
    draft_changed = true;
}

fn inFull() bool {
    return view == .detailed or view == .behind;
}

/// Ctrl-O, at the prompt or while the model works: compact → normal → detailed → behind the scenes. Rows already
/// printed belong to the terminal and stay as they are.
pub fn cycleView() void {
    setView(switch (view) {
        .compact => .normal,
        .normal => .detailed,
        .detailed => .behind,
        .behind => .compact,
    });
    thought_hinted = true; // Ctrl-O found: no hint needed
    view_label_until = sys.nowNs() + 3 * std.time.ns_per_s;
}
var view_label_until: u64 = 0;

// This turn's reasoning, every thought in order, for /think last.
var thoughts = Buf.init(4 << 20);
var thought_ends: [128]struct { end: usize, ms: u64 } = undefined;
var thought_n: usize = 0;
var thought_open = false;
var thought_at: usize = 0; // where the open thought starts in `thoughts`
var thought_t0: u64 = 0;
var thought_hinted = false; // the first folded thought says how to read it
pub var think_chosen = false; // the view was set (AWL_THINK_VIEW, /think): no hint
var thought_shown: usize = 0; // `full` has printed `thoughts` up to here
var think_c2 = false; // `full`: a 0xC2 lead byte waiting to see whether it starts a C1 control

/// A new turn: forget the last one's thoughts.
pub fn newTurn() void {
    thoughts.reset();
    thought_n = 0;
    thought_open = false;
    calls = 0;
    turn_plus = 0;
    turn_minus = 0;
}

pub fn reasoning(s0: []const u8) void {
    if (oneshot) return;
    const s = if (thought_open) s0 else std.mem.trimStart(u8, s0, " \t\r\n");
    if (s.len == 0) return;
    if (!thought_open) {
        thought_open = true;
        thought_at = thoughts.len;
        thought_shown = thought_at;
        thought_t0 = sys.nowNs();
    }
    thoughts.add(s);
    if (!color) return;
    if (!thinking) {
        thinking = true;
        think_start = thought_t0;
        gist.start();
        thought_high = 0;
        if (think_view == .full) {
            if (started) breakLine(); // a thought after reply text starts on its own line
            sep(.open);
        }
    }
    defer if (screen.on) requestDraw();
    gist.feed(s);
    if (think_view == .full) printThought(s);
    if (screen.on) return;
    const now = sys.nowNs();
    const same = !gist.step(now) and !draft_changed and (now - live_t0) / std.time.ns_per_s == live_secs;
    if (live and same) return; // what is on screen is still right
    if (now -| last_live < 33 * std.time.ns_per_ms) return; // ~30 frames/s at most; tick() catches up
    last_live = now;
    flush();
    drawLive();
}
var last_live: u64 = 0;
var live_secs: u64 = 0; // the seconds the live area shows

/// `full`: reasoning goes into the scrollback, dim, as it streams.
/// Control bytes, DEL and C1 controls (even one split across two chunks) are left out; a tab is a space.
fn printThought(s: []const u8) void {
    thought_shown = thoughts.len;
    if (s.len == 0) return;
    put(thoughtStyle());
    var b: [256]u8 = undefined;
    var n: usize = 0;
    for (s) |c| {
        if (bol and c != '\n') {
            put(b[0..n]);
            n = 0;
            prose("   ");
            put(thoughtStyle());
            bol = false;
        }
        if (n + 2 > b.len) { // each byte below writes at most two
            put(b[0..n]);
            n = 0;
        }
        if (think_c2) {
            think_c2 = false;
            if (c >= 0x80 and c <= 0x9F) continue;
            b[n] = 0xC2;
            n += 1;
        }
        if (c == 0xC2) {
            think_c2 = true;
            continue;
        }
        if ((c < 0x20 and c != '\n' and c != '\t') or c == 0x7f) continue;
        b[n] = if (c == '\t') ' ' else c;
        n += 1;
        bol = c == '\n';
    }
    put(b[0..n]);
    put(reset());
    flush();
}

test "printThought: a run of 0xC2 bytes stays inside its buffer; wide characters take two columns" {
    const run = [_]u8{0xC2} ** 300;
    out_col = 0;
    think_c2 = false;
    const out = try render(printThought, .{&run});
    try tt.expectEqual(@as(usize, 299), std.mem.count(u8, out, "\xc2"));
    think_c2 = false;
    out_col = 0;
    _ = try render(printThought, .{"a漢😀b"});
    try tt.expectEqual(@as(usize, 6), out_col);
    out_col = 0;
}

fn thoughtStyle() []const u8 {
    return if (color) look.on(.quiet, .none, .{ .italic = true }) else "";
}

/// Close the reply line in progress (markdown held back included) so what follows starts on its own.
fn breakLine() void {
    if (tline) {
        tbl.byte('\n');
        tline = false;
    }
    flushTable();
    flushCode(true);
    if (lead and pend_n > 0) flushPend();
    endLine();
    lead = true;
    if (!bol) put("\n");
    bol = true;
    flush();
}

/// Going to `full` mid-thought prints what came so far; leaving it ends the line so the live rows start on their own.
pub fn setThink(v: ThinkView) void {
    if (v == think_view) return;
    const was = think_view;
    think_view = v;
    draft_changed = true;
    if (!thinking) return;
    if (v == .full) {
        thought_rows = 0;
        sep(.open);
        printThought(thoughts.items()[thought_shown..]); // only what no earlier `full` printed
    } else if (was == .full and !bol) {
        put("\n");
        bol = true;
        flush();
    }
}

/// " · view detailed · Ctrl-O" on the timer line for a few seconds after Ctrl-O.
fn viewLabel(b: []u8) []const u8 {
    if (sys.nowNs() > view_label_until) return b[0..0];
    return std.fmt.bufPrint(b, " · view {s} · Ctrl-O", .{viewName(view)}) catch b[0..0];
}

/// /think last: every thought of the last turn in full, in order.
pub fn showThoughts() void {
    if (thoughts.len == 0) return note("no thoughts this turn", .{});
    endMessage();
    const all = thoughts.items();
    const n = thought_n + @intFromBool(thought_n == 0 or thought_ends[thought_n - 1].end < all.len);
    var at: usize = 0;
    var tb: [32]u8 = undefined;
    for (0..n) |i| {
        const end = if (i < thought_n) thought_ends[i].end else all.len;
        sep(.open);
        printRow(.{ .verb = "thought", .text = std.fmt.bufPrint(&tb, "{d} of {d}", .{ i + 1, n }) catch "", .text_role = .quiet, .ms = if (i < thought_n) thought_ends[i].ms else null });
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, all[at..end], " \t\r\n"), '\n');
        while (it.next()) |l| {
            if (l.len > 0) {
                prose("     ");
                put(sty(.text));
                putSafe(l);
                put(reset());
            }
            put("\n");
        }
        at = end;
    }
    if (thoughts.len == thoughts.cap) note("… cut: only the first {d} MB of a turn's thoughts are kept", .{thoughts.cap >> 20});
    note("end of the thoughts", .{});
}

/// Rows for the reasoning in `peek`: AWL_THINK_ROWS, or a sixth of the window (3 to 8).
fn thinkRoom() usize {
    const h: usize = sys.termRows();
    return @min(think_rows orelse std.math.clamp(h / 6, 3, 8), h -| (panel_rows + 4));
}

/// The sentences shown so far, the newest last, as many as fit ("\r\n" after each row). One takes at
/// most two rows, and no more than 120 columns however wide the window is.
fn thoughtRows(b: []u8, w: usize) []const u8 {
    thought_rows = 0;
    const room = if (think_view == .peek) thinkRoom() else 0;
    if (!thinking or room == 0 or w < 12) return b[0..0];
    _ = gist.step(sys.nowNs());
    const ww = @min(w, 120) - 4;
    var used: usize = 0;
    var first = gist.said_n;
    while (first > gist.said_n -| gist.said.len) : (first -= 1) {
        const l = &gist.said[(first - 1) % gist.said.len];
        const k: usize = if (cellsOf(l.b[0..l.n]) > ww) 2 else 1;
        if (used + k > room and used > 0) break;
        used += @min(k, room);
    }
    thought_high = @min(@max(thought_high, used), room);
    var n: usize = 0;
    for (used..thought_high) |_| n += (std.fmt.bufPrint(b[n..], " \r\n", .{}) catch return b[0..0]).len;
    for (first..gist.said_n) |i| {
        const l = &gist.said[i % gist.said.len];
        var t: []const u8 = l.b[0..l.n];
        var row: usize = 0;
        while (t.len > 0 and row < @min(room, 2)) : (row += 1) {
            const last = row + 1 == @min(room, 2);
            const cut_ = last and cellsOf(t) > ww;
            const k = if (cut_) clipCells(t, ww - 1) else rowEnd(t, ww);
            n += (std.fmt.bufPrint(b[n..], "{s}  {s} {s}{s}{s}\r\n", .{ muted(), if (row == 0) "·" else " ", t[0..k], if (cut_) "…" else "", reset() }) catch return b[0..0]).len;
            t = std.mem.trimStart(u8, t[k..], " ");
        }
    }
    thought_rows = std.mem.count(u8, b[0..n], "\r\n");
    return b[0..n];
}

var preview_rows: usize = 0; // rows the last previewRows() wrote
var preview_high: usize = 0; // the most this command took

/// The running command's last lines, once it has run for a second ("\r\n" after each).
fn previewRows(b: []u8, w: usize) []const u8 {
    preview_rows = 0;
    const p = &@import("tools.zig").running;
    const now = sys.nowNs();
    const h: usize = sys.termRows();
    const room = @min(if (inFull()) std.math.clamp(h / 4, 4, 16) else std.math.clamp(h / 8, 3, 6), h -| (panel_rows + 4));
    if (view == .compact or !p.on or p.last == 0 or thinking or room == 0 or w < 12 or now - live_t0 < std.time.ns_per_s) return b[0..0];
    const t = std.mem.trimEnd(u8, p.text(now), "\n");
    if (t.len == 0) return b[0..0];
    var at = t.len; // where the last `room` lines start
    var k: usize = 0;
    while (k < room and at > 0) : (k += 1) at = if (std.mem.lastIndexOfScalar(u8, t[0..at -| @intFromBool(k > 0)], '\n')) |i| i + 1 else 0;
    preview_high = @min(@max(preview_high, k), room);
    var n: usize = 0;
    for (k..preview_high) |_| n += (std.fmt.bufPrint(b[n..], " \r\n", .{}) catch return b[0..0]).len;
    var it = std.mem.splitScalar(u8, t[at..], '\n');
    while (it.next()) |l| {
        const long = cellsOf(l) > w - 4;
        n += (std.fmt.bufPrint(b[n..], "{s}  │ {s}{s}{s}\r\n", .{ muted(), l[0..if (long) clipCells(l, w - 5) else l.len], if (long) "…" else "", reset() }) catch return b[0..0]).len;
    }
    preview_rows = std.mem.count(u8, b[0..n], "\r\n");
    return b[0..n];
}

/// " · 214 lines · last output 12s ago" on the timer line while a command runs: slow, or stuck.
fn outputLabel(b: []u8) []const u8 {
    const p = &@import("tools.zig").running;
    const now = sys.nowNs();
    if (!p.on or now - live_t0 < std.time.ns_per_s) return b[0..0];
    if (p.last == 0) return std.fmt.bufPrint(b, " · no output yet", .{}) catch b[0..0];
    const ago = (now - p.last) / std.time.ns_per_s;
    _ = p.text(now); // the count goes with the rows
    const k = p.shown;
    const s = if (k == 1) "" else "s";
    return (if (ago < 2) std.fmt.bufPrint(b, " · {d} line{s} · last output now", .{ k, s }) else std.fmt.bufPrint(b, " · {d} line{s} · last output {d}s ago", .{ k, s, ago })) catch b[0..0];
}

/// The bytes of `s` for one row of `w` columns, broken after a word when it has one.
fn rowEnd(s: []const u8, w: usize) usize {
    const k = clipCells(s, w);
    if (k == s.len or s[k] == ' ') return k;
    return if (std.mem.lastIndexOfScalar(u8, s[0..k], ' ')) |i| (if (i > 0) i else k) else k;
}

test "Gist: whole sentences in turn, held, markers and controls dropped" {
    var g = Gist{};
    const S = struct {
        fn last(x: *Gist) []const u8 {
            const l = &x.said[(x.said_n - 1) % x.said.len];
            return l.b[0..l.n];
        }
    };
    const s = std.time.ns_per_s;
    g.feed("# Plan for the fix\nFirst, e.g. the header, is \x1b[31mread. ");
    try tt.expect(g.step(10 * s)); // the heading was passed over: a newer sentence was whole
    try tt.expectEqualStrings("First, e.g. the header, is [31mread.", S.last(&g));
    g.feed("Then the **length** is checked");
    try tt.expect(!g.step(20 * s)); // not whole yet
    g.feed("! And");
    try tt.expect(!g.step(11 * s)); // whole, but the last one still has its time
    try tt.expect(g.step(12 * s));
    try tt.expectEqualStrings("Then the length is checked!", S.last(&g));
    g.feed(" \xc2\x9bmore\n}\n  - 1.\n");
    try tt.expect(g.step(20 * s));
    try tt.expectEqualStrings("And more", S.last(&g)); // a lone bracket or number is no sentence
    g.feed("word " ** 100); // no end: cut after a word
    try tt.expect(g.step(30 * s));
    try tt.expect(S.last(&g).len <= 240 and std.mem.endsWith(u8, S.last(&g), "word"));
    g.start();
    g.feed("漢" ** 100 ++ "。次");
    try tt.expect(g.step(40 * s));
    try tt.expect(std.unicode.utf8ValidateSlice(S.last(&g)) and std.mem.endsWith(u8, S.last(&g), "。"));
}

test "thoughtRows: two rows a sentence at most, never wider than asked, the height does not shrink" {
    const was = think_rows;
    defer {
        think_rows = was;
        thinking = false;
        gist.start();
        thought_high = 0;
        thought_rows = 0;
    }
    think_rows = 4;
    thinking = true;
    gist.start();
    thought_high = 0;
    var b: [8192]u8 = undefined;
    for ([_][]const u8{ "one is short and fits. ", "two " ** 45 ++ ". ", "three is short and fits. " }, 0..) |x, i| {
        gist.feed(x);
        gist.at = 0;
        const rows = thoughtRows(&b, 60);
        try tt.expectEqual(([_]usize{ 1, 3, 4 })[i], thought_rows);
        var it = std.mem.splitSequence(u8, rows, "\r\n");
        while (it.next()) |r| try tt.expect(cellsOf(r) <= 60);
    }
    try tt.expect(std.mem.indexOf(u8, thoughtRows(&b, 60), "…") != null);
    gist.feed("four is a short sentence too. ");
    gist.at = 0;
    _ = thoughtRows(&b, 60);
    try tt.expectEqual(@as(usize, 4), thought_rows); // two + three + four
    gist.feed("five is a short sentence too. ");
    gist.at = 0;
    try tt.expect(std.mem.startsWith(u8, thoughtRows(&b, 60), " \r\n")); // three rows of text: padded above
    try tt.expectEqual(@as(usize, 4), thought_rows);
}

/// " · ~1.2k tokens" while the model thinks: how far it is, as the rows skip most of it.
fn thoughtLabel(b: []u8) []const u8 {
    const hundreds = (thoughts.len -| thought_at) / 400; // about four bytes a token
    if (!thinking or hundreds == 0) return b[0..0];
    return (if (hundreds < 10) std.fmt.bufPrint(b, " · ~{d} tokens", .{hundreds * 100}) else std.fmt.bufPrint(b, " · ~{d}.{d}k tokens", .{ hundreds / 10, hundreds % 10 })) catch b[0..0];
}

// Live area: while the model or a tool works and nothing else is printing, the
// model's checklist (if it keeps one) and one dim line with the elapsed time and
// whatever the user is typing (sent at the next step).
var live = false;
var live_rows: usize = 0; // rows the live area was drawn as (the cursor is on the last)
var live_cells: [128]u16 = undefined; // the columns each of them has text in
var live_below = false; // drawn under a line (reply or `full` reasoning) still being written; the cursor waits at its end
var live_t0: u64 = 0;
pub var draft: []const u8 = ""; // text typed while the agent works (owned by tui)
pub var queued: usize = 0; // messages waiting for the next step
pub var draft_changed = false;
pub var held: []const u8 = ""; // a /command waiting for the turn to end

/// Rows from the live area's top to the cursor as the window is now, `cols` wide: a terminal wraps
/// the rows again when it gets narrower (xterm and the Linux console cut them), and one above its top
/// edge is out of reach.
fn liveUp(cols: usize) usize {
    var n: usize = 0;
    for (live_cells[0..@min(live_rows, live_cells.len)]) |c| n += rowsNow(c, cols);
    return @min(if (rewraps.?) n else live_rows, sys.termRows()) -| 1;
}

/// The rows a row printed with `c` columns takes in a window `cols` wide.
pub fn rowsNow(c: usize, cols: usize) usize {
    if (rewraps == null) rewraps = sys.getenv("TMUX") != null or (sys.getenv("XTERM_VERSION") == null and !std.mem.eql(u8, sys.getenv("TERM") orelse "", "linux"));
    if (!rewraps.?) return 1;
    return @max(std.math.divCeil(usize, c, @max(cols, 1)) catch 1, 1);
}

var rewraps: ?bool = null;

test "liveUp: a row wider than the window now takes several" {
    defer {
        live_rows = 0;
        rewraps = null;
    }
    rewraps = true;
    live_rows = 3;
    live_cells[0..3].* = .{ 99, 0, 10 };
    try tt.expectEqual(@as(usize, 2), liveUp(100));
    try tt.expectEqual(@as(usize, 3), liveUp(60));
    try tt.expectEqual(@as(usize, 4), liveUp(40));
    try tt.expectEqual(@as(usize, 23), liveUp(1)); // not above the top of the window
    rewraps = false;
    try tt.expectEqual(@as(usize, 2), liveUp(40));
}

/// A new wait starts (model request or tool): restart the timer.
pub fn liveStart() void {
    preview_high = 0;
    live_t0 = sys.nowNs();
}

/// What copy on select did ("copied 3 lines"): the status line says it until `sel_until` (ns).
pub var sel_b: [48]u8 = undefined;
pub var sel_hint: []const u8 = "";
pub var sel_until: u64 = 0;

/// Called every ~200 ms while waiting, and at once for a key. Mid-line only a key redraws (under the line).
pub fn tick() void {
    if (!color or oneshot or quiet or capture != null or holding) return;
    if (screen.on) return drawNow(); // the timer, the draft, any output held back
    if (thinking) return drawLive(); // the timer runs on while the reasoning stands still
    if (on > 0 and draft_changed) { // a key: the held-back text and the draft now, and the next chunk draws too
        draft_changed = false;
        frame();
        last_frame = 0; // (frame() waits out a pending wrap)
        return;
    }
    if (on > 0 or (!bol and !tline and !cline and !draft_changed)) return; // mid-line: only a key draws, under the line
    const now = sys.nowNs();
    const changed = draft_changed;
    draft_changed = false;
    // Streaming text: stay out of the way unless the user is typing.
    if (!changed and now -| last_out < 700 * std.time.ns_per_ms) return;
    if (!changed and (now - live_t0) < std.time.ns_per_s and queued == 0 and held.len == 0) return;
    if (changed) last_frame = 0; // a key: the next chunk draws too (this draw waits out a pending wrap)
    drawLive();
}

fn drawLive() void {
    if (holding) return;
    const kid_max = 24 << 10; // room for kidArea's rows
    var b: [(40 << 10) + kid_max]u8 = undefined;
    var n: usize = 0;
    const secs = (sys.nowNs() - live_t0) / std.time.ns_per_s;
    live_secs = secs;
    const w = @as(usize, sys.termCols()) -| 1;
    const below = !bol and !tline and !cline; // a reply or `full` reasoning line is half written: draw under it and come back to its end
    const rows = panel(b[n .. b.len - kid_max - (32 << 10)], w);
    n += rows.len;
    const trows = thoughtRows(b[n .. b.len - kid_max - 1024], w);
    n += trows.len;
    const call = liveCall(b[n .. b.len - kid_max - 1024], w);
    n += call.len;
    n += previewRows(b[n .. b.len - kid_max - 1024], w).len;
    const krows = kidArea(w, "\r\n");
    if (krows.len <= kid_max) {
        @memcpy(b[n .. n + krows.len], krows);
        n += krows.len;
    } else kid_rows = 0;
    // The timer line never wraps: the room made under a half-written line is one row for it (a
    // wrapped row scrolled the screen, and the cursor came back to the wrong row).
    const head_at = n;
    const head = std.fmt.bufPrint(b[n..], "{s}{s} {d}s", .{ muted(), if (thinking) "∴" else "⋯", secs }) catch return;
    n += head.len;
    n += thoughtLabel(b[n..]).len;
    if (draft.len == 0 or w > 80) n += outputLabel(b[n..]).len; // a narrow window: what is typed comes first
    n += formingLabel(b[n..]).len;
    n += tableLabel(b[n..]).len;
    n += tasksLabel(b[n..]).len;
    n += subsLabel(b[n..]).len;
    n += viewLabel(b[n..]).len;
    if (queued > 0) n += (std.fmt.bufPrint(b[n..], " · {d} queued", .{queued}) catch b[n..n]).len;
    if (sys.nowNs() < sel_until) n += (std.fmt.bufPrint(b[n..], " · {s}", .{sel_hint}) catch b[n..n]).len;
    if (held.len > 0) n += (std.fmt.bufPrint(b[n..], " · then {s}", .{held[0..@min(held.len, 40)]}) catch b[n..n]).len;
    const cols = cellsOf(b[head_at..n]);
    if (cols > w) { // cut, with "…"
        n = head_at + clipCells(b[head_at..n], w -| 1);
        @memcpy(b[n .. n + "…".len], "…");
        n += "…".len;
    } else if (draft.len > 0 and w > cols + 4) {
        const p = std.fmt.bufPrint(b[n..], "{s}  › {s}", .{ reset(), sgr(&th.fg) }) catch "";
        n += p.len;
        // show the end of the draft, on one line: as much of it as fits
        const room = w - cols - 4;
        var start = draft.len -| @min(room * 4, b.len - n - 1024); // never more bytes than 4 per column
        while (start < draft.len and (draft[start] & 0xC0) == 0x80) start += 1;
        while (start < draft.len and cellsOf(draft[start..]) > room) {
            start += 1;
            while (start < draft.len and (draft[start] & 0xC0) == 0x80) start += 1;
        }
        for (draft[start..]) |c| {
            b[n] = if (c == '\n' or c == '\t') ' ' else c;
            n += 1;
        }
    }
    const r = reset();
    @memcpy(b[n .. n + r.len], r);
    n += r.len;
    const rows_n = panel_rows + thought_rows + @intFromBool(call.len > 0) + preview_rows + kid_rows + 1;
    // One synchronized frame (DEC 2026; ignored where unsupported) over the area drawn last time: each row
    // clears its own line, the last what is under it, and none wraps (DECAWM off) if a character is wider than thought.
    var fb: [(44 << 10) + kid_max]u8 = undefined;
    var f = std.Io.Writer.fixed(&fb);
    f.writeAll("\x1b[?2026h") catch return;
    if (below) {
        // Room under the line first: IND (ESC D) moves down a row, scrolling at the bottom, and keeps the
        // column, unlike "\n"; back up, save the cursor (its column and colors), draw, restore.
        if (rows_n + 1 >= sys.termRows() or rows_n > 400) return; // no room to come back to the line
        if (out_col % (w + 1) == 0) return; // a wrap is pending (or the column is unknown): the next output draws it
        if (live) f.writeAll("\x1b[J") catch return;
        f.splatBytesAll("\x1bD", rows_n) catch return;
        f.print("\x1b[{d}A\x1b7\r\n", .{rows_n}) catch return;
    } else if (live and liveUp(w + 1) > 0) f.print("\x1b[{d}A\r", .{liveUp(w + 1)}) catch return else f.writeAll("\r") catch return;
    var cells: @TypeOf(live_cells) = undefined;
    var k: usize = 0;
    f.writeAll("\x1b[?7l") catch return;
    var it = std.mem.splitSequence(u8, b[0..n], "\r\n");
    while (it.next()) |row| : (k += 1) {
        f.print("{s}{s}\x1b[K", .{ if (k > 0) "\r\n" else "", row }) catch return;
        if (k < cells.len) cells[k] = @intCast(@min(cellsOf(row), std.math.maxInt(u16)));
    }
    f.writeAll(if (below) "\x1b[?7h\x1b8\x1b[?2026l" else "\x1b[J\x1b[?7h\x1b[?2026l") catch return;
    sys.writeAll(sys.stdout, f.buffered()) catch {};
    live_cells = cells;
    live = true;
    live_below = below;
    live_rows = rows_n;
}

/// Display columns of a row: escape sequences take none, a wide character two.
pub fn cellsOf(s: []const u8) usize {
    var c: usize = 0;
    var i: usize = 0;
    while (i < s.len) i += step(s, i, &c);
    return c;
}
/// The bytes of `s` that fit in `max` columns, cut between characters and outside escape sequences.
fn clipCells(s: []const u8, max: usize) usize {
    var c: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        var c2 = c;
        const k = step(s, i, &c2);
        if (c2 > max) break;
        c = c2;
        i += k;
    }
    return i;
}
/// One escape sequence or character at s[i]: its length; `cols` grows by its columns.
fn step(s: []const u8, i: usize, cols: *usize) usize {
    if (s[i] == 0x1b) {
        var j = i + 1;
        if (j < s.len and s[j] == '[') {
            j += 1;
            while (j < s.len and !(s[j] >= 0x40 and s[j] <= 0x7e)) j += 1;
        }
        return @min(j + 1, s.len) - i;
    }
    const len = @min(std.unicode.utf8ByteSequenceLength(s[i]) catch 1, s.len - i);
    cols.* += if (s[i] < 0x20) 0 else if (len == 1) 1 else screen.cells(s[i .. i + len]);
    return len;
}

test "clipCells: a status row cut to the width, escapes kept whole, wide characters two columns" {
    const row = "\x1b[2m⋯ 3s · 漢字 queued\x1b[0m";
    try tt.expectEqual(@as(usize, 18), cellsOf(row));
    try tt.expectEqualStrings("\x1b[2m⋯ 3s · 漢", row[0..clipCells(row, 9)]);
    try tt.expectEqualStrings("\x1b[2m⋯ 3s · ", row[0..clipCells(row, 8)]);
}

// The model's checklist, from its latest todo call: one line per item, "[x] text".
var plan_b: [4096]u8 = undefined;
var plan_n: usize = 0;
var panel_rows: usize = 0; // rows the last panel() wrote
pub var plan_hidden = false; // Ctrl-T: the checklist folds into a count on the timer line

/// Items finished (done or skipped) and in all.
fn planCounts() [2]usize {
    var c = [2]usize{ 0, 0 };
    var it = std.mem.splitScalar(u8, plan_b[0..plan_n], '\n');
    while (it.next()) |l| {
        if (l.len < 4) continue;
        if (l[1] == 'x' or l[1] == '-') c[0] += 1;
        c[1] += 1;
    }
    return c;
}

/// " · ☰ 2/5" on the timer line while the checklist is hidden and unfinished.
fn tasksLabel(b: []u8) []const u8 {
    if (!plan_hidden or plan_n == 0) return b[0..0];
    const c = planCounts();
    if (c[0] == c[1]) return b[0..0];
    return std.fmt.bufPrint(b, " · ☰ {d}/{d}", .{ c[0], c[1] }) catch b[0..0];
}

/// The agent tool's subagents running now (the TUI counts their status files while a turn runs).
pub var subs: usize = 0;

pub var bgs: usize = 0; // background agents of this folder running or waiting now

/// " · ◆ 2 subagents, 1 agent, 1 job running · ←" on the timer line: ← shows them.
fn subsLabel(b: []u8) []const u8 {
    return runLabel(b, " · ◆ ", subs, bgs);
}

/// `start`, then what runs in the background, shell jobs counted here; "" when nothing does.
pub fn runLabel(b: []u8, start: []const u8, n_subs: usize, n_agents: usize) []const u8 {
    var n: usize = 0;
    for ([_]usize{ n_subs, n_agents, @import("tools.zig").shellJobs() }, [_][]const u8{ "subagent", "agent", "job" }) |k, what| if (k > 0) {
        n += (std.fmt.bufPrint(b[n..], "{s}{d} {s}{s}", .{ if (n == 0) start else ", ", k, what, if (k == 1) "" else "s" }) catch return b[0..0]).len;
    };
    if (n > 0) n += (std.fmt.bufPrint(b[n..], " running · ←", .{}) catch return b[0..0]).len;
    return b[0..n];
}

var kid_buf = Buf.init(256 << 10);
var kid_rows: usize = 0; // rows the last kidArea() wrote

/// A row for each subagent and background agent, above the timer line (which holds the draft and the
/// cursor, so it stays last); at most a quarter of the window, less when the rest of the area is tall.
fn kidArea(w: usize, nl: []const u8) []const u8 {
    kid_buf.truncate(0);
    const h: usize = sys.termRows();
    kid_rows = @import("dash.zig").kidRows(&kid_buf, w, @min(@max(h / 4, 2), 12, h -| (panel_rows + thought_rows + preview_rows + 5)), nl);
    return kid_buf.items();
}

/// Ctrl-T. Returns the new state (true: shown).
pub fn togglePlan() bool {
    plan_hidden = !plan_hidden;
    draft_changed = true; // redraw the live area now
    return !plan_hidden;
}

/// The whole checklist, on request (Ctrl-T at the prompt). False when there is none.
pub fn showPlan() bool {
    if (plan_n == 0) return false;
    plan_asked = true;
    defer plan_asked = false;
    checklist();
    return true;
}

var plan_asked = false; // the user asked for the list itself

/// Forget the checklist (a new conversation).
pub fn clearPlan() void {
    plan_n = 0;
}

fn setPlan(text: []const u8) void {
    const body = std.mem.trimStart(u8, text[@import("tools.zig").todo_marker.len..], "\n");
    const end = std.mem.lastIndexOf(u8, body, "\n(") orelse body.len; // drop "(3/7 done)"
    plan_n = @min(end, plan_b.len);
    @memcpy(plan_b[0..plan_n], body[0..plan_n]);
}

/// The whole checklist after a todo call: ✓ done, ▸ in progress, ○ to do, – skipped.
fn checklist() void {
    const c = planCounts();
    var b: [48]u8 = undefined;
    var doing: []const u8 = "";
    var it = std.mem.splitScalar(u8, plan_b[0..plan_n], '\n');
    while (it.next()) |l| if (l.len > 4 and l[1] == '>') {
        doing = l[4..];
        break;
    };
    const whole = plan_asked or (inFull() and !plan_hidden);
    sep(if (whole) .open else .row);
    printRow(.{ .mark = if (c[0] == c[1]) "✓" else "·", .role = if (c[0] == c[1]) .ok else .quiet, .verb = "plan", .text = doing, .result = &.{.{ .s = std.fmt.bufPrint(&b, "{d} of {d} done{s}", .{ c[0], c[1], if (plan_hidden and !whole) " · Ctrl-T" else "" }) catch "" }} });
    if (!whole) return flush();
    it = std.mem.splitScalar(u8, plan_b[0..plan_n], '\n');
    while (it.next()) |l| {
        if (l.len < 4) continue;
        const st: struct { look.Role, []const u8, look.Role } = switch (l[1]) {
            'x' => .{ .ok, "✓", .quiet },
            '>' => .{ .live, "►", .strong },
            '-' => .{ .quiet, "–", .quiet },
            else => .{ .quiet, "○", .text },
        };
        print("     {s}{s} {s}", .{ sty(st[0]), st[1], sty(st[2]) });
        put(fit.row(l[4..], width() -| 7));
        print("{s}\n", .{reset()});
    }
    flush();
}

fn panelRows() usize {
    var b: [4096]u8 = undefined;
    _ = panel(&b, 80);
    return panel_rows;
}

/// The checklist as it stands, compact: finished items folded into one count, then
/// the item in progress and the next few. Nothing once every item is finished.
fn panel(b: []u8, w: usize) []const u8 {
    panel_rows = 0;
    if (plan_n == 0 or !color or oneshot or plan_hidden) return b[0..0];
    var done: usize = 0;
    var open: usize = 0;
    var it = std.mem.splitScalar(u8, plan_b[0..plan_n], '\n');
    while (it.next()) |l| {
        if (l.len < 4) continue;
        if (l[1] == 'x' or l[1] == '-') done += 1 else open += 1;
    }
    if (open == 0) return b[0..0];
    const h: usize = sys.termRows();
    const max_open = @min(std.math.clamp(h / 6, 4, 10), h -| 6);
    var n: usize = 0;
    if (done > 0) {
        const s = std.fmt.bufPrint(b[n..], "{s}  ✓ {d} done{s}\r\n", .{ sgr(&th.green), done, reset() }) catch return b[0..0];
        n += s.len;
        panel_rows += 1;
    }
    var shown: usize = 0;
    it = std.mem.splitScalar(u8, plan_b[0..plan_n], '\n');
    while (it.next()) |l| {
        if (l.len < 4 or l[1] == 'x' or l[1] == '-') continue;
        if (shown == max_open) {
            const s = std.fmt.bufPrint(b[n..], "{s}    … {d} more{s}\r\n", .{ muted(), open - shown, reset() }) catch break;
            n += s.len;
            panel_rows += 1;
            break;
        }
        const doing = l[1] == '>';
        const text = fit.row(l[4..], w -| 4);
        const s = std.fmt.bufPrint(b[n..], "{s}  {s} {s}{s}\r\n", .{ if (doing) sgr(&th.accent) else muted(), if (doing) "▸" else "○", text, reset() }) catch break;
        n += s.len;
        panel_rows += 1;
        shown += 1;
    }
    return b[0..n];
}

fn endThinking() void {
    if (thought_open) {
        thought_open = false;
        if (thought_n < thought_ends.len) {
            thought_ends[thought_n] = .{ .end = thoughts.len, .ms = (sys.nowNs() - thought_t0) / std.time.ns_per_ms };
            thought_n += 1;
        }
    }
    if (!thinking) return;
    thinking = false;
    const ms = (sys.nowNs() - think_start) / std.time.ns_per_ms;
    if (think_view == .full and !bol) {
        put("\n");
    } else if (!screen.on) put(if (live) "" else "\r\x1b[K"); // put() clears a live area of any height
    bol = true;
    think_c2 = false;
    if (view == .compact and think_view == .off) return; // the timer line showed that it thinks
    if (ms < 1000 and think_view != .full) return; // nothing to read in it
    const hint = think_view != .full and !thought_hinted and !think_chosen;
    thought_hinted = thought_hinted or hint;
    if (think_view != .full) sep(.row);
    printRow(.{ .verb = "thought", .text = if (think_view == .peek) gist.newest() else "", .text_role = .quiet, .italic = true, .result = if (hint) &.{.{ .s = "Ctrl-O shows more" }} else &.{}, .ms = ms });
}

pub var started = false; // has this message printed any text yet

// The newest assistant text and tool output, kept for /copy and /expand.
pub var reply = Buf.init(4 << 20);

// What /expand prints: every call's output, and a diff that was cut, the newest ones of the session. One that did
// not show whole has a number, which its row names.
const Kept = struct { no: usize, end: usize, styled: bool };
var kept = Buf.init(4 << 20);
var kept_at: [64]Kept = undefined;
var kept_n: usize = 0;
var kept_no: usize = 0; // the last number given

/// Keep `text` for /expand; `styled`: it has awl's own colours. Returns its number when it is `cut`.
pub fn keepOutput(text: []const u8, styled: bool, cut_: bool) usize {
    while (kept_n > 0 and (kept_n == kept_at.len or kept.len + text.len > kept.cap)) { // the older half goes
        const h = (kept_n + 1) / 2;
        const from = kept_at[h - 1].end;
        const all = kept.items();
        std.mem.copyForwards(u8, all[0 .. all.len - from], all[from..]);
        kept.truncate(all.len - from);
        for (kept_at[h..kept_n], 0..) |k, i| kept_at[i] = .{ .no = k.no, .end = k.end - from, .styled = k.styled };
        kept_n -= h;
    }
    kept.add(text);
    if (cut_) kept_no += 1;
    kept_at[kept_n] = .{ .no = if (cut_) kept_no else 0, .end = kept.len, .styled = styled };
    kept_n += 1;
    return kept_no;
}

pub fn content(s0: []const u8) void {
    // Models often open with blank lines; drop them so replies start flush.
    const s = if (started) s0 else std.mem.trimStart(u8, s0, " \t\r\n");
    if (s.len == 0) return;
    const first = !started;
    if (first) reply.reset();
    reply.add(s);
    started = true;
    endThinking();
    if (first and !oneshot) {
        sep(.open);
        answer = true;
    }
    if (oneshot) {
        // On a terminal the reply is filtered as the TUI filters it, so text from a file the model
        // read cannot drive the terminal (OSC 52, titles); a pipe or a file gets the bytes as sent.
        if (!quiet and !json_out) {
            if (stdoutTty()) writeSafe(sys.stdout, s) else sys.writeAll(sys.stdout, s) catch {};
        }
        bol = s[s.len - 1] == '\n';
        return;
    }
    if (!color) {
        putSafe(s);
        bol = s[s.len - 1] == '\n';
    } else for (s) |c| {
        // Text from the model (or a file it read) is never a terminal command: ESC, other C0 bytes
        // and C1 controls (U+0080-U+009F, which some terminals read as CSI/OSC) are dropped. OSC 52
        // could write the clipboard or, with a permissive terminal, read it back into the prompt.
        if (held_c2) {
            held_c2 = false;
            if (c >= 0x80 and c <= 0x9F) continue;
            md(0xC2);
        }
        if (c == 0xC2) {
            held_c2 = true;
            continue;
        }
        if ((c < 0x20 and c != '\n' and c != '\t') or c == 0x7f) continue;
        md(c);
    }
    // What the user is typing, or has queued, stays on screen under the streaming text (put() cleared it).
    // One frame per frame_ms: the text waits in the buffer and goes out with the redrawn area, in one write.
    if ((draft.len > 0 or queued > 0) and color and !screen.on and !quiet and capture == null and !holding) {
        const due = last_frame + frame_ms * std.time.ns_per_ms;
        if (sys.nowNs() >= due) return frame();
        sys.settle = &frame;
        sys.settle_at = due;
        return;
    }
    flush();
}
const frame_ms = 50;
var last_frame: u64 = 0;

/// The streamed text held back since the last frame, then the live area under it.
fn frame() void {
    sys.settle_at = 0;
    last_frame = sys.nowNs();
    flush();
    if (!holding and !screen.on) drawLive();
}
var held_c2 = false; // a 0xC2 lead byte waiting to see whether it starts a C1 control

/// put() for text the model or a tool produced: control bytes (except newline and tab), DEL and
/// C1 controls are left out, so a README or a command's output cannot drive the terminal.
fn putSafe(s: []const u8) void {
    var i: usize = 0;
    var start: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        const c1 = c == 0xC2 and i + 1 < s.len and s[i + 1] >= 0x80 and s[i + 1] <= 0x9F;
        if ((c < 0x20 and c != '\n' and c != '\t') or c == 0x7f or c1) {
            put(s[start..i]);
            if (c1) i += 1;
            start = i + 1;
        }
    }
    put(s[start..]);
}

/// `s` as plain text into `out` (at least as long): no control characters, whole escape sequences left out (putSafe
/// drops only their first byte), a tab as spaces, a byte that is no UTF-8 as "?". Lines stay. Returns the length.
pub fn plainText(out: []u8, s: []const u8) usize {
    var n: usize = 0;
    var col: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < out.len) {
        const c = s[i];
        if (c == 0x1b) {
            i = escapeEnd(s, i);
            continue;
        }
        if (c == '\n') col = 0;
        if (c == '\t') {
            const k = @min(8 - col % 8, out.len - n);
            @memset(out[n .. n + k], ' ');
            n += k;
            col += k;
        } else if (c >= 0x80) {
            const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
            const cp = if (len > 1 and i + len <= s.len) std.unicode.utf8Decode(s[i .. i + len]) catch null else null;
            if (cp) |x| {
                if (x >= 0xA0) { // not a C1 control
                    if (n + len > out.len) break;
                    @memcpy(out[n .. n + len], s[i .. i + len]);
                    n += len;
                    col += screen.cells(s[i .. i + len]);
                }
                i += len;
                continue;
            }
            out[n] = '?';
            n += 1;
            col += 1;
        } else if (c == '\n' or (c >= 0x20 and c != 0x7f)) {
            out[n] = c;
            n += 1;
            if (c != '\n') col += 1;
        }
        i += 1;
    }
    return n;
}

/// Just past the escape sequence at s[i]: CSI to its final byte; OSC, DCS and the like to their end (BEL or
/// ESC \), at most to the end of the line; else two bytes, with what may come between.
fn escapeEnd(s: []const u8, i: usize) usize {
    var j = i + 1;
    if (j >= s.len) return s.len;
    switch (s[j]) {
        '[' => {
            j += 1;
            while (j < s.len and s[j] >= 0x20 and s[j] <= 0x3f) j += 1;
            return if (j < s.len and s[j] >= 0x40 and s[j] <= 0x7e) j + 1 else j;
        },
        ']', 'P', 'X', '^', '_' => {
            while (j < s.len and s[j] != '\n') : (j += 1) {
                if (s[j] == 7) return j + 1;
                if (s[j] == 0x1b) return if (j + 1 < s.len and s[j + 1] == '\\') j + 2 else j;
            }
            return j;
        },
        else => {
            while (j < s.len and s[j] >= 0x20 and s[j] <= 0x2f) j += 1;
            return if (j < s.len and s[j] >= 0x30 and s[j] <= 0x7e) j + 1 else j;
        },
    }
}

test "plainText: escape sequences whole, controls and bad bytes out, tabs to their stops" {
    var b: [256]u8 = undefined;
    const S = struct {
        fn is(o: []u8, in: []const u8, want: []const u8) !void {
            try tt.expectEqualStrings(want, o[0..plainText(o, in)]);
        }
    };
    try S.is(&b, "\x1b[1;31mred\x1b[0m a\tb\n\tc", "red a   b\n        c");
    try S.is(&b, "x\x1b]52;c;aGk=\x07y\x1b]0;t\x1b\\z\x1bPq1\x1b\\!\x1b(B.\x1b7,\x07\x08\x7f\xc2\x9b;", "xyz!.,;");
    try S.is(&b, "a\x1b]0;no end\nb\x1b[3", "a\nb");
    try S.is(&b, "\xff漢\xe6\xbc", "?漢??");
}

var stdout_tty: ?bool = null;
fn stdoutTty() bool {
    if (stdout_tty == null) stdout_tty = sys.isatty(sys.stdout);
    return stdout_tty.?;
}
var raw_c2 = false; // writeSafe: the last piece ended on a 0xC2 lead byte

/// sys.writeAll for model text: what putSafe leaves out (control bytes but newline and tab, DEL,
/// C1 controls, also split across pieces) is left out here too.
fn writeSafe(fd: sys.fd_t, s: []const u8) void {
    var i: usize = 0;
    var start: usize = 0;
    if (raw_c2) {
        raw_c2 = false;
        if (s.len > 0 and s[0] >= 0x80 and s[0] <= 0x9F) {
            i = 1;
            start = 1;
        } else sys.writeAll(fd, "\xc2") catch {};
    }
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == 0xC2 and i + 1 == s.len) {
            sys.writeAll(fd, s[start..i]) catch {};
            raw_c2 = true;
            return;
        }
        const c1 = c == 0xC2 and s[i + 1] >= 0x80 and s[i + 1] <= 0x9F;
        if ((c < 0x20 and c != '\n' and c != '\t') or c == 0x7f or c1) {
            sys.writeAll(fd, s[start..i]) catch {};
            if (c1) i += 1;
            start = i + 1;
        }
    }
    sys.writeAll(fd, s[start..]) catch {};
}

test "awl -p on a terminal: the reply's control bytes and C1 controls are left out, also split across pieces" {
    var pb: [64]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&pb, "/tmp/awl-ui-{d}.txt", .{std.os.linux.getpid()});
    const fd = try sys.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
    writeSafe(fd, "a\x1b]52;c;eA==\x07b\xc2");
    writeSafe(fd, "\x9bc \xc2\xa9\t\n");
    sys.close(fd);
    var rb: [64]u8 = undefined;
    const got = try sys.readFile(path, &rb);
    _ = std.os.linux.unlinkat(std.os.linux.AT.FDCWD, path.ptr, 0);
    try std.testing.expectEqualStrings("a]52;c;eA==bc \xc2\xa9\t\n", got);
}

test "held output: whole when small; head, a note and tail when large, cut at line ends" {
    var h = Held{};
    var o = Buf.init(2 << 20);
    defer o.free();
    h.add("one\ntwo\n");
    h.out(&o);
    try std.testing.expectEqualStrings("one\ntwo\n", o.items());
    o.reset();
    var i: usize = 0;
    var line: [32]u8 = undefined;
    while (i < 100000) : (i += 1) h.add(std.fmt.bufPrint(&line, "line {d:0>6}\n", .{i}) catch unreachable);
    h.out(&o);
    const t = o.items();
    try std.testing.expect(t.len < 1100 << 10);
    try std.testing.expect(std.mem.startsWith(u8, t, "line 000000\n"));
    try std.testing.expect(std.mem.endsWith(u8, t, "line 099999\n"));
    try std.testing.expect(std.mem.indexOf(u8, t, "KB not shown") != null);
    var it = std.mem.splitScalar(u8, t[0 .. t.len - 1], '\n');
    while (it.next()) |l| try std.testing.expect((l.len == 11 and std.mem.startsWith(u8, l, "line ")) or std.mem.indexOf(u8, l, "KB not shown") != null);
}

test "putSafe drops control and C1 bytes, keeps text, newline and tab" {
    try std.testing.expectEqualStrings("a]52;c;xxb\tc\nd\xc2\xa9e", try render(putSafe, .{"a\x1b]52;c;xx\x07b\tc\n\xc2\x9bd\xc2\xa9e\x7f"}));
}

// Markdown-lite, one byte at a time so replies still stream: headings, **bold**,
// `code`, bullets and ``` fences. Markers at a line start are held until they are
// known (at most a few bytes); everything else prints at once.
var lead = true; // only indentation or a possible marker so far on this line
var pend: [12]u8 = undefined;
var pend_n: usize = 0;
var star = false; // one '*' held back: maybe the start of "**"
var bold = false;
var code = false; // inside `inline code`
var heading = false;
var fence_bare = false; // this line is a ``` with no language after it

const Lead = enum { wait, heading, bullet, done, todo, fence, quote, table, text };

fn classify(p: []const u8, in_fence: bool) Lead {
    const s = std.mem.trimStart(u8, p, " ");
    if (s.len == 0) return .wait;
    if (std.mem.allEqual(u8, s, '`')) return if (s.len >= 3) .fence else .wait; // ```` fences too
    if (in_fence) return .text;
    if (s[0] == '#') {
        const h = std.mem.indexOfNone(u8, s, "#") orelse return if (s.len <= 6) .wait else .text;
        return if (h <= 6 and s[h] == ' ' and h + 1 == s.len) .heading else .text;
    }
    if (s[0] == '-' or s[0] == '*' or s[0] == '+') {
        if (s.len == 1) return .wait;
        if (std.mem.allEqual(u8, s, s[0])) return .wait; // maybe a rule (---), decided at the line end
        if (s[1] != ' ') return .text;
        // "- [x] " / "- [ ] ": a task item; "- " then anything else: a bullet
        const box = s[2..];
        if (box.len == 0) return .wait;
        if (box[0] != '[') return .bullet;
        if (box.len < 4) return if (box.len == 1 or box[1] == 'x' or box[1] == 'X' or box[1] == ' ') .wait else .bullet;
        if (box[2] == ']' and box[3] == ' ') return if (box[1] == ' ') .todo else if (box[1] == 'x' or box[1] == 'X') .done else .bullet;
        return .bullet;
    }
    if (s[0] == '|') return .table;
    if (s[0] == '>') return if (s.len == 1) .wait else if (s[1] == ' ') .quote else .text;
    return .text;
}

// Tables are held until they end, then printed with aligned columns: a bold header, a thin rule,
// two spaces between columns, inline markers dropped. Too wide for the terminal: printed as sent.
var tbl = Buf.init(1 << 20);
var tline = false; // this line is a table row being collected
var answer = false; // the next line of text begins the message: it has the mark

fn cellWidth(c: []const u8) usize {
    var n = cellsOf(c);
    for (c) |b| n -= @intFromBool(b == '`' or b == '*');
    return n;
}

fn isRule(cell: []const u8) bool {
    const t = std.mem.trim(u8, cell, " :");
    return t.len > 0 and std.mem.allEqual(u8, t, '-');
}

fn flushTable() void {
    if (tbl.len == 0) return;
    defer tbl.reset();
    const text = tbl.items();
    var widths: [16]usize = .{0} ** 16;
    var right: [16]bool = .{false} ** 16; // "---:" under its header
    var ncols: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        var cells = std.mem.splitScalar(u8, std.mem.trim(u8, std.mem.trim(u8, line, " "), "|"), '|');
        var k: usize = 0;
        var rule = true;
        while (cells.next()) |c| : (k += 1) {
            if (k == widths.len) return rawTable(text);
            if (!isRule(c)) rule = false else right[k] = std.mem.endsWith(u8, std.mem.trim(u8, c, " "), "-:") and std.mem.trim(u8, c, " ")[0] != ':';
            if (!isRule(c)) widths[k] = @max(widths[k], cellWidth(std.mem.trim(u8, c, " ")));
        }
        if (line.len > 0 and !rule) ncols = @max(ncols, k);
    }
    if (ncols == 0) return rawTable(text);
    // Fit the terminal: shrink the widest column one step at a time (never below 8); cells wrap at words.
    const avail = @as(usize, sys.termCols()) -| (3 + 2 * (ncols - 1) + 1);
    var sum: usize = 0;
    for (widths[0..ncols]) |w| sum += w;
    while (sum > avail) {
        var wi: usize = 0;
        for (widths[0..ncols], 0..) |w, k| if (w > widths[wi]) {
            wi = k;
        };
        if (widths[wi] <= 8) return tableRecords(text, ncols);
        widths[wi] -= 1;
        sum -= 1;
    }
    var total: usize = 2;
    for (widths[0..ncols]) |w| total += w + 2;
    it = std.mem.splitScalar(u8, text, '\n');
    var row: usize = 0;
    var cb: [8192]u8 = undefined; // this row's cells, markers dropped
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var cells = std.mem.splitScalar(u8, std.mem.trim(u8, std.mem.trim(u8, line, " "), "|"), '|');
        var peek = cells;
        var rule = true;
        while (peek.next()) |c| if (!isRule(c)) {
            rule = false;
        };
        if (rule) continue;
        var cell: [16][]const u8 = .{""} ** 16;
        var n: usize = 0;
        var k: usize = 0;
        while (cells.next()) |c0| : (k += 1) {
            if (k == ncols) break;
            const start_n = n;
            for (std.mem.trim(u8, c0, " ")) |b| if (b != '`' and b != '*' and n < cb.len) {
                cb[n] = b;
                n += 1;
            };
            cell[k] = cb[start_n..n];
        }
        while (true) { // one screen line per pass, each column taking its next wrapped piece
            var any = false;
            for (cell[0..ncols]) |c| if (c.len > 0) {
                any = true;
            };
            if (!any) break;
            put("   ");
            put(if (row == 0) styBold(.strong) else sty(.strong));
            for (cell[0..ncols], 0..) |*c, kk| {
                const piece = wrapPiece(c.*, widths[kk]);
                const room = widths[kk] -| cellsOf(piece);
                if (right[kk] and piece.len > 0) for (0..room) |_| put(" ");
                put(piece);
                c.* = std.mem.trimStart(u8, c.*[piece.len..], " ");
                if (kk + 1 < ncols) for (0..(if (right[kk] and piece.len > 0) 0 else room) + 2) |_| put(" ");
            }
            put(reset());
            put("\n");
        }
        if (row == 0) {
            put("   ");
            put(sty(.faint));
            for (0..total - 4) |_| put("─");
            put(reset());
            put("\n");
        }
        row += 1;
    }
}

/// The longest start of `s` that fits `w` columns, broken after a space when there is one.
fn wrapPiece(s: []const u8, w: usize) []const u8 {
    const end = @max(clipCells(s, w), @min(s.len, 1));
    if (end >= s.len or s[end] == ' ') return s[0..end];
    const sp = std.mem.lastIndexOfScalar(u8, s[0..end], ' ') orelse 0;
    return s[0..if (sp > 0) sp else end];
}

/// A table too wide for the terminal: each row as a record, its first cell bold, then "Header: value" lines
/// that the terminal wraps. Readable at any width, unlike pipes broken across lines.
fn tableRecords(text: []const u8, ncols: usize) void {
    var head: [16][]const u8 = .{""} ** 16; // a ragged row may have more cells than the header
    var it = std.mem.splitScalar(u8, text, '\n');
    var row: usize = 0;
    while (it.next()) |line| {
        if (line.len == 0) continue;
        var cells = std.mem.splitScalar(u8, std.mem.trim(u8, std.mem.trim(u8, line, " "), "|"), '|');
        var peek = cells;
        var rule = true;
        while (peek.next()) |c| if (!isRule(c)) {
            rule = false;
        };
        if (rule) continue;
        var k: usize = 0;
        while (cells.next()) |c0| : (k += 1) {
            if (k == ncols) break;
            const c = std.mem.trim(u8, c0, " ");
            if (row == 0) {
                head[k] = c;
                continue;
            }
            if (k == 0) {
                put("   ");
                put(styBold(.strong));
                plainCell(c);
                put(reset());
                put("\n");
            } else {
                put("     ");
                put(sty(.quiet));
                plainCell(head[k]);
                put(":");
                put(reset());
                put(" ");
                plainCell(c);
                put("\n");
            }
        }
        row += 1;
    }
}

fn plainCell(c: []const u8) void {
    for (c) |b| if (b != '`' and b != '*') put(&[_]u8{b});
}

fn rawTable(text: []const u8) void {
    put(std.mem.trimEnd(u8, text, "\n"));
    put("\n");
}

/// The line that begins is prose, `indent` in: broken between words at a readable width, here or, in full screen,
/// when it is drawn. Code, tables and tool output are not: they have the whole width and copy as they are.
fn prose(indent: []const u8) void {
    if (!color) return;
    if (screen.on) put(screen.prose_mark) else startProse(ledger.measure(sys.termCols()), sys.termCols(), indent);
    put(indent);
}

/// The space before a line of a message; the first one has the answer's mark in it.
fn lineStart() void {
    if (answer) {
        answer = false;
        prose(" ");
        if (!color) return;
        put(sty(.live));
        put("●");
        put(restyled());
        return put(" ");
    }
    prose("   ");
    put(restyled());
}

/// The style of a message's text where nothing marks it.
fn restyled() []const u8 {
    return if (!color) "" else look.on(if (heading) .live else .strong, .none, .{ .bold = heading or bold });
}

fn startProse(w: usize, term: usize, indent: []const u8) void {
    emit(""); // a live area goes before the line begins, not with its first whole word
    const S = struct {
        var bar: [96]u8 = undefined;
    };
    prose_line.start(w, term, std.fmt.bufPrint(&S.bar, "{s}{s}│{s} ", .{ indent, sty(.quiet), reset() }) catch "");
}

/// Lines of awl's own: in the text's column, broken between words at the window's width.
fn putLines(s: []const u8, role: look.Role, mark: ?[]const u8) void {
    var it = std.mem.splitScalar(u8, s, '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) put("\n");
        if (color and !oneshot) {
            if (screen.on) put(screen.prose_mark) else startProse(sys.termCols(), sys.termCols(), "   ");
            if (first and mark != null) {
                put(" ");
                put(styBold(role));
                put(mark.?);
                put(sty(.text));
                put(" ");
            } else {
                put("   ");
                put(sty(if (mark != null) .text else role));
            }
        }
        first = false;
        put(l);
    }
}

fn md(c: u8) void {
    if (tline) { // collecting a table row
        tbl.byte(c);
        if (c == '\n') {
            tline = false;
            lead = true;
            bol = true;
        }
        return;
    }
    if (lead and pend_n == 0 and tbl.len > 0 and c != '|' and c != ' ') flushTable(); // the table ended
    if (cline) {
        if (c != '\n' and cbuf.len < cbuf.cap) return cbuf.byte(c);
        flushCode(c == '\n');
        if (c == '\n') return;
    }
    if (c == '\n') {
        const hp = std.mem.trimStart(u8, pend[0..pend_n], " ");
        if (lead and hp.len >= 3 and (hp[0] == '-' or hp[0] == '*' or hp[0] == '_') and std.mem.allEqual(u8, hp, hp[0])) {
            pend_n = 0; // a rule: ---, ***, ___
            put("   ");
            put(sty(.faint));
            for (0..@min(width() -| 3, 60)) |_| put("─");
            put(reset());
        } else if (lead) flushPend();
        endLine();
        if (!fence_bare) put("\n") else if (fence) { // a fence line takes no row
            const w = std.mem.trim(u8, info[0..info_n], " {.}");
            code_lang = lex.langOf(w[0 .. std.mem.indexOfAny(u8, w, " ,:") orelse w.len]);
        }
        fence_bare = false;
        bol = true;
        lead = true;
        return;
    }
    if (fence_bare) { // the rest of a fence line: its language, up to a space
        if (c != '`' and info_n < info.len) {
            info[info_n] = c;
            info_n += 1;
        }
        return;
    }
    bol = false;
    if (!lead) return inline_(c);
    pend[pend_n] = c;
    pend_n += 1;
    const p = pend[0..pend_n];
    const indent = p[0 .. p.len - std.mem.trimStart(u8, p, " ").len];
    const r = classify(p, fence);
    if (r != .wait and r != .table and r != .fence and !(r == .text and fence)) {
        if (r == .heading) heading = true;
        lineStart();
    }
    switch (r) {
        .wait => if (pend_n < pend.len) return,
        .heading => {
            put(indent);
        },
        .bullet => {
            put(indent);
            put(sty(.quiet));
            put("•");
            put(restyled());
            put(" ");
            const rest = std.mem.trimStart(u8, p, " ")[2..]; // characters held past "- "
            lead = false;
            pend_n = 0;
            for (rest) |b| inline_(b);
            return;
        },
        .done, .todo => {
            put(indent);
            put(sty(if (r == .done) .ok else .quiet));
            put(if (r == .done) "✓" else "○");
            put(restyled());
            put(" ");
        },
        .table => {
            tbl.add(p);
            tline = true;
            lead = false;
            pend_n = 0;
            return;
        },
        .quote => {
            put(indent);
            put(sty(.quiet));
            put("│");
            put(restyled());
            put(" ");
        },
        .fence => { // no ``` on screen and no row for them: the language colours the code
            fence = !fence;
            fence_bare = true;
            code_lang = .{};
            code_state = .{};
            info_n = 0;
            answer = false;
        },
        .text => {
            if (fence) {
                cline = true;
                cbuf.truncate(0);
                cbuf.add(p);
                pend_n = 0;
                lead = false;
                return;
            }
            lead = false;
            flushPend();
            return;
        },
    }
    if (lead and pend_n == pend.len and classify(p, fence) == .wait) {
        flushPend();
        return;
    }
    lead = false;
    pend_n = 0;
}

// A line of a code block, held until it is whole: its colours depend on all of it.
const lex = @import("lex.zig");
var cline = false;
var cbuf = Buf.init(64 << 10);
var code_lang = lex.Lang{};
var code_state = lex.State{};
var info: [24]u8 = undefined;
var info_n: usize = 0;

fn flushCode(end: bool) void {
    if (!cline) return;
    cline = false;
    row_buf.truncate(0);
    row_buf.add("     ");
    _ = @import("diff.zig").code(&row_buf, cbuf.items(), wide, code_lang, &code_state, .text, .none, null, false, color);
    put(row_buf.items());
    put(reset());
    if (end) put("\n");
    bol = end;
    lead = end;
}

fn flushPend() void {
    const n = pend_n;
    pend_n = 0;
    if (std.mem.allEqual(u8, pend[0..n], ' ')) return;
    if (fence) put("     ") else if (lead) lineStart();
    lead = false;
    for (pend[0..n]) |b| inline_(b);
}

// [text](url): held until it is known; printed as an OSC 8 hyperlink (clickable in kitty, foot, ghostty,
// alacritty; other terminals show the underlined text). Anything else that started with '[' prints as typed.
var link: [400]u8 = undefined;
var link_n: usize = 0;
var link_mid: usize = 0; // index of "](" in link, 0 while still in the text part

fn linkChar(c: u8) bool {
    if (link_n == link.len or c == '\n') return false;
    link[link_n] = c;
    link_n += 1;
    const l = link[0..link_n];
    if (link_mid == 0) {
        if (c == ']') return true;
        if (l.len >= 2 and l[l.len - 2] == ']') {
            if (c != '(') {
                link_n -= 1; // not part of it: the caller prints it after the held text
                return false;
            }
            link_mid = l.len - 2;
        }
        return true;
    }
    if (c != ')') {
        if (c != ' ') return true;
        link_n -= 1;
        return false;
    }
    const text = l[1..link_mid];
    const url = l[link_mid + 2 .. l.len - 1];
    link_n = 0;
    link_mid = 0;
    if (text.len == 0 or url.len == 0) {
        put(l);
        return true;
    }
    put("\x1b]8;;");
    putSafe(url);
    put("\x1b\\\x1b[4m");
    putSafe(text);
    put("\x1b[24m\x1b]8;;\x1b\\");
    return true;
}

fn flushLink() void {
    const n = link_n;
    link_n = 0;
    link_mid = 0;
    put(link[0..n]);
}

fn inline_(c: u8) void {
    if (link_n > 0) {
        if (linkChar(c)) return;
        flushLink();
        if (c == '\n') return;
    }
    if (c == '[' and !fence and !code) {
        link[0] = c;
        link_n = 1;
        return;
    }
    if (fence) return put(&[_]u8{c});
    if (c == '`') {
        if (star) {
            star = false;
            put("*");
        }
        code = !code;
        put(if (code) sty(.code) else restyled());
        return;
    }
    if (code) return put(&[_]u8{c});
    if (c == '*') {
        if (star) {
            star = false;
            bold = !bold;
            put(if (color) restyled() else if (bold) "\x1b[1m" else "\x1b[22m");
        } else star = true;
        return;
    }
    if (star) {
        star = false;
        put("*");
    }
    put(&[_]u8{c});
}

fn endLine() void {
    if (link_n > 0) flushLink();
    if (star) put("*");
    star = false;
    if (!lead and !fence) put(reset());
    heading = false;
    bold = false;
    code = false;
}

/// A tool call is streaming in: its name and the argument bytes so far, shown on the live line
/// ("⋯ 12s · write 14 KB") so a long write is visibly progressing, not a frozen timer.
pub fn forming(name: []const u8, bytes: usize) void {
    if (!color or oneshot) return;
    if (thinking) endThinking();
    const n = @min(name.len, form_name.len);
    @memcpy(form_name[0..n], name[0..n]);
    form_n = n;
    form_bytes = bytes;
    if (screen.on) return requestDraw();
    const now = sys.nowNs();
    if (now -| last_live < 100 * std.time.ns_per_ms) return;
    last_live = now;
    if (!bol) put("\n");
    bol = true;
    flush();
    drawLive();
}
var form_name: [32]u8 = undefined;
var form_n: usize = 0;
var form_bytes: usize = 0;

fn formingLabel(b: []u8) []const u8 {
    if (form_n == 0) return b[0..0];
    const kb = (form_bytes + 512) / 1024;
    return (if (kb > 0) std.fmt.bufPrint(b, " · {s} {d} KB", .{ form_name[0..form_n], kb }) else std.fmt.bufPrint(b, " · {s}", .{form_name[0..form_n]})) catch b[0..0];
}

/// " · table, 23 rows": a table is printed when it is whole, as its columns depend on every row.
fn tableLabel(b: []u8) []const u8 {
    if (tbl.len == 0) return b[0..0];
    return std.fmt.bufPrint(b, " · table, {d} rows", .{std.mem.count(u8, tbl.items(), "\n") -| 2}) catch b[0..0];
}

/// End of an assistant message: close any open line and color.
pub fn endMessage() void {
    started = false;
    form_n = 0;
    endThinking();
    if (tline) {
        tbl.byte('\n');
        tline = false;
    }
    flushTable();
    flushCode(true);
    if (lead and pend_n > 0) flushPend();
    endLine();
    lead = true;
    if (fence) {
        fence = false;
        fence_bare = false;
        put(reset());
    }
    answer = false;
    raw_c2 = false; // a lone 0xC2 at the reply's end is dropped, not carried into the next one
    if (!bol) {
        if (oneshot) {
            if (!quiet and !json_out) sys.writeAll(sys.stdout, "\n") catch {};
        } else put("\n");
        bol = true;
    }
    flush();
}

// The call under way: its row is printed when it has ended, with what came of it.
var tool_name: [48]u8 = undefined;
var tool_name_n: usize = 0;
var tool_text = Buf.init(1 << 20); // what it is about: the command, the path
var tool_on = false;
var tool_t0: u64 = 0;
var calls: usize = 0; // of this turn, and the lines it changed
var turn_plus: usize = 0;
var turn_minus: usize = 0;

/// A call starts: what the live area shows of it until its row is printed (`text`: the command, the path).
pub fn tool(name: []const u8, text: []const u8) void {
    var sb: [160]u8 = undefined;
    const summary = sb[0..cut(text, sb.len).len];
    for (sb[0..summary.len], text[0..summary.len]) |*o, c| o.* = if (c == '\n') ' ' else c;
    @import("agents.zig").activity(name, summary);
    endMessage();
    if (oneshot) {
        const w = @as(usize, sys.termCols()) -| (name.len + 4);
        print("{s}▸ {s}{s} ", .{ accent(), name, reset() });
        const sm = cut(summary, w);
        putSafe(sm); // the summary is the model's command or path
        put(if (sm.len < summary.len) "…" else "");
        put("\n");
        return flush();
    }
    tool_name_n = @min(name.len, tool_name.len);
    @memcpy(tool_name[0..tool_name_n], name[0..tool_name_n]);
    tool_text.truncate(0);
    tool_text.add(text);
    if (redact.on) tool_text.truncate(redact.scan(tool_text.items()).len);
    tool_on = true;
    change = null;
    tool_t0 = sys.nowNs();
    liveStart();
    if (!color or quiet or capture != null or holding) return;
    if (screen.on) requestDraw() else drawLive();
}
const redact = @import("redact.zig");

/// The verb of the call's row, what it is about, and what the lines of a longer command are.
fn callRow(b: []u8) ledger.Row {
    const name = tool_name[0..tool_name_n];
    const f = ledger.firstLine(tool_text.items());
    var r = ledger.Row{ .verb = name, .text = f[0] };
    if (f[1] > 0) r.more = std.fmt.bufPrint(b, "and {d} more line{s}", .{ f[1], if (f[1] == 1) "" else "s" }) catch "";
    if ((std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit")) and std.mem.endsWith(u8, r.text, ")")) { // "(3 changes)": the result says it
        if (std.mem.lastIndexOf(u8, r.text, " (")) |i| r.text = r.text[0..i];
    } else if (std.mem.eql(u8, name, "bash")) {
        r.verb = if (ledger.isSearch(r.text) and f[1] == 0) "search" else if (r.text.len > 0 and r.text[0] == '&') "job" else "run";
        if (r.verb.len == 3 and r.verb[0] == 'j') r.text = r.text[1..];
    } else if (std.mem.eql(u8, name, "!")) {
        r.verb = "you ran";
    } else if (std.mem.eql(u8, name, "todo")) {
        r.verb = "plan";
    } else if (std.mem.indexOf(u8, name, "__")) |i| r.verb = name[0..i]; // an MCP server's tool
    return r;
}

/// The call under way, in the live area.
fn liveCall(b: []u8, w: usize) []const u8 {
    if (!tool_on) return b[0..0];
    var mb: [32]u8 = undefined;
    var r = callRow(&mb);
    r.mark = "►";
    r.role = .live;
    r.text_role = .strong;
    r.color = color;
    live_buf.truncate(0);
    ledger.row(&live_buf, r, w + 1);
    return std.fmt.bufPrint(b, "{s}\r\n", .{live_buf.items()}) catch b[0..0];
}
var live_buf = Buf.init(64 << 10);

// What a call changed in a file, drawn when the change is known: the text it is drawn from does not stay.
const Change = struct { facts: difft.Facts, new: bool, shown: bool = false, no: usize = 0 };
const difft = @import("diff.zig");
var change: ?Change = null;
var change_rows = Buf.init(8 << 20);

fn maxDiff(new: bool, asked: bool) usize {
    if (inFull()) return wide;
    if (asked) return std.math.clamp(sys.termRows() / 2, 14, 40); // the user decides on it
    return if (view == .compact) 0 else if (new) 8 else 14;
}

/// A file goes from `old` to `new` (`old` null: it is made). Both are copied and go through the credential scan:
/// the lines around a change are not the call's own text. `asked`: a question about it follows.
pub fn diff(path: []const u8, old: ?[]const u8, new: []const u8, asked: bool) void {
    if (oneshot or (change != null and !asked)) return; // (the question before it has shown it)
    const was = old orelse "";
    const full = 1 << 20; // a longer text: what surrounds the change in it
    var from: usize = 0;
    var ends: usize = 0;
    if (was.len > full or new.len > full) {
        const same = std.mem.indexOfDiff(u8, was, new) orelse return;
        from = if (std.mem.lastIndexOfScalar(u8, was[0..same -| (64 << 10)], '\n')) |i| i + 1 else 0;
        while (ends < @min(was.len, new.len) - same and was[was.len - 1 - ends] == new[new.len - 1 - ends]) ends += 1;
        ends -|= 64 << 10;
        if (ends > 0) ends = if (std.mem.indexOfScalar(u8, was[was.len - ends ..], '\n')) |i| ends - i - 1 else 0;
    }
    var a = Buf.init(was.len - from - ends + 16);
    defer a.free();
    var b = Buf.init(new.len - from - ends + 16);
    defer b.free();
    a.add(was[from .. was.len - ends]);
    b.add(new[from .. new.len - ends]);
    if (redact.on) for ([_]*Buf{ &a, &b }) |x| x.truncate(redact.scan(x.items()).len);
    var o = difft.Opts{
        .path = path,
        .context = if (inFull()) 3 else 1,
        .rows = maxDiff(old == null, asked),
        .cols = width(),
        .whole = inFull(),
        .fill = screen.on or capture != null,
        .first = std.mem.count(u8, was[0..from], "\n") + 1,
        .color = color,
    };
    change_rows.truncate(0);
    var c = Change{ .facts = difft.draw(&change_rows, a.items(), b.items(), o), .new = old == null };
    if (c.facts.hidden > 0 and view != .compact) { // all of it for /expand
        o.rows = wide;
        var whole = Buf.init(16 << 20);
        defer whole.free();
        _ = difft.draw(&whole, a.items(), b.items(), o);
        if (whole.len < kept.cap) c.no = keepOutput(whole.items(), true, true);
    }
    change = c;
}

/// The change's rows, and how many more there are.
fn printChange(c: *Change, asked: bool) void {
    if (c.shown or change_rows.len == 0) return;
    c.shown = true;
    put(change_rows.items());
    if (c.facts.hidden == 0) return;
    print("     {s}… {d} more row{s}", .{ sty(.quiet), c.facts.hidden, if (c.facts.hidden == 1) "" else "s" });
    if (asked) put(" not shown here") else print(" · /expand {d}", .{c.no}); // no command can be typed at a question
    print("{s}\n", .{reset()});
}

/// A call has ended after `ms`: its row, and of what came of it as much as the view opens. A call that worked has its
/// row; one that failed the lines that say why; a change its diff. In the detailed views all of it shows.
pub fn toolOutput(text: []const u8, ok: bool, ms: u64) void {
    if (oneshot) return;
    endMessage();
    calls += 1;
    tool_on = false;
    defer {
        tool_name_n = 0;
        tool_text.truncate(0);
        change = null;
        flush();
    }
    const tools = @import("tools.zig");
    const name = tool_name[0..tool_name_n];
    const mine = std.mem.eql(u8, name, "!"); // the user's own command
    const bash = std.mem.eql(u8, name, "bash") or mine;
    var mb: [32]u8 = undefined;
    var r = callRow(&mb);
    r.ms = if (tool_t0 > 0) @min(ms, (sys.nowNs() - tool_t0) / std.time.ns_per_ms) else ms; // without the time a question waited
    if (r.verb.len == 0) r.verb = "call";
    if (ok and std.mem.startsWith(u8, text, tools.todo_marker)) {
        setPlan(text);
        _ = keepOutput(text, false, false);
        if (view == .compact) return; // it is pinned above the timer
        return checklist();
    }
    var body = std.mem.trimEnd(u8, text, "\n");
    var verdict: []const u8 = ""; // "exit 1"
    if (bash) if (std.mem.lastIndexOfScalar(u8, body, '\n')) |i| {
        if (closing(body[i + 1 ..])) |v| {
            verdict = v;
            body = std.mem.trimEnd(u8, body[0..i], "\n");
        }
    } else if (closing(body)) |v| {
        verdict = v;
        body = "";
    };
    if (bash and std.mem.eql(u8, body, "(no output)")) body = "";
    const total = if (body.len == 0) 0 else std.mem.count(u8, body, "\n") + 1;
    var rb: [96]u8 = undefined;
    var res: [4]ledger.Part = undefined;
    var n: usize = 0;
    const refused = tools.verdict.status;
    if (!ok and refused != null and (refused.? == .declined or refused.? == .refused or refused.? == .skipped) and !mine) {
        r.mark = "■";
        r.role = .you;
        res[0] = .{ .s = if (refused.? == .declined) "you said no" else if (refused.? == .skipped) "stopped" else "not run", .role = .you };
        n = 1;
        r.result = res[0..n];
        const said = refused.? != .refused or body.len == 0; // awl's own refusals say why
        sep(if (said) .row else .open);
        printRow(r);
        _ = keepOutput(text, false, false);
        if (refused.? == .refused) if (change) |*c| printChange(c, false); // plan mode: what it wanted to do
        if (!said) outLine(body[0 .. std.mem.indexOfScalar(u8, body, '\n') orelse body.len], .text, false);
        return;
    }
    const none = !ok and body.len == 0 and std.mem.eql(u8, r.verb, "search") and std.mem.eql(u8, verdict, "exit 1");
    if (none) {
        res[0] = .{ .s = "no matches" };
        n = 1;
    } else if (!ok) {
        r.mark = "✗";
        r.role = .bad;
        res[0] = .{ .s = if (verdict.len > 0) verdict else "failed", .role = .bad, .bold = true };
        n = 1;
    } else if (change) |c| {
        r.mark = if (c.new) "+" else "±";
        r.role = if (c.new) .ok else .live;
        if (c.new) {
            res[0] = .{ .s = std.fmt.bufPrint(&rb, "new file, {d} line{s}", .{ c.facts.plus, if (c.facts.plus == 1) "" else "s" }) catch "" };
            n = 1;
        } else {
            var k: usize = 0;
            if (c.facts.places > 1) res[0] = .{ .s = std.fmt.bufPrint(&rb, "{d} places  ", .{c.facts.places}) catch "" } else res[0] = .{ .s = "" };
            k = res[0].s.len;
            res[1] = .{ .s = std.fmt.bufPrint(rb[k..], "+{d}", .{c.facts.plus}) catch "", .role = .ok };
            k += res[1].s.len;
            res[2] = .{ .s = std.fmt.bufPrint(rb[k..], " −{d}", .{c.facts.minus}) catch "", .role = .bad };
            n = 3;
        }
        turn_plus += c.facts.plus;
        turn_minus += c.facts.minus;
    } else {
        const looked = !bash or std.mem.eql(u8, r.verb, "search");
        r.mark = if (looked) "·" else if (std.mem.eql(u8, r.verb, "job")) "►" else "✓";
        r.role = if (looked) .quiet else if (std.mem.eql(u8, r.verb, "job")) .live else .ok;
        if (std.mem.eql(u8, name, "agent")) {
            r.mark = "✓";
            r.role = .ok;
        }
        res[0] = .{ .s = resultOf(name, body, total, &rb) };
        n = @intFromBool(res[0].s.len > 0);
    }
    if (view == .behind) { // what the model gets of it
        const S = struct {
            var b: [48]u8 = undefined;
        };
        res[n] = .{ .s = std.fmt.bufPrint(&S.b, "{s}~{d} tokens", .{ if (n > 0) ", " else "", (text.len + 3) / 4 }) catch "" };
        n += 1;
    }
    r.result = res[0..n];

    const whole = r.more.len > 0 and inFull(); // a command of several lines
    var open = whole or (inFull() and total > 0) or (!ok and !none) or (mine and total > 0);
    if (change) |c| open = whole or (!c.shown and change_rows.len > 0) else if (ok and notices(body) > 0) open = true;
    sep(if (open) .open else .row);
    printRow(r);
    if (whole) {
        var it = std.mem.splitScalar(u8, std.mem.trim(u8, tool_text.items(), "\n"), '\n');
        while (it.next()) |l| outLine(l, .quiet, true);
        if (total > 0 and change == null) put("\n");
    }
    if (ok) if (change) |*c| {
        if (c.no == 0) _ = keepOutput(text, false, false);
        return printChange(c, false);
    };
    if (none or !open) {
        _ = keepOutput(text, false, false);
        return;
    }
    if (inFull()) {
        _ = keepOutput(text, false, false);
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |l| if (total > 0) outLine(l, if (ok) .quiet else .text, false);
        return;
    }
    if (ok and !mine) { // what awl says of background work
        _ = keepOutput(text, false, false);
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |l| if (notice(l)) outLine(l, .quiet, false);
        return;
    }
    var shown: usize = 0;
    if (mine) { // the end of what the user's command printed
        const most = std.math.clamp(sys.termRows() / 3, 8, 20);
        shown = @min(total, most);
        if (total > shown) more(shown, total, keepOutput(text, false, true)) else _ = keepOutput(text, false, false);
        var it = std.mem.splitScalar(u8, body, '\n');
        var i: usize = 0;
        while (it.next()) |l| : (i += 1) if (i + shown >= total) outLine(l, .text, false);
        return;
    }
    var ib: [6]usize = undefined;
    const lines_ = ledger.matter(body, &ib);
    var it = std.mem.splitScalar(u8, body, '\n');
    var i: usize = 0;
    while (it.next()) |l| : (i += 1) if (std.mem.indexOfScalar(usize, lines_, i) != null) outLine(l, .text, false);
    if (total > lines_.len) more(lines_.len, total, keepOutput(text, false, true)) else _ = keepOutput(text, false, false);
}

fn more(shown: usize, total: usize, no: usize) void {
    print("     {s}{d} of {d} lines · /expand {d}{s}\n", .{ sty(.quiet), shown, total, no, reset() });
}

/// A line of output under its row; `command`: what it holds stays readable.
fn outLine(l: []const u8, role: look.Role, command: bool) void {
    const w = if (inFull()) wide else width() -| ledger.quote;
    put("     ");
    put(sty(role));
    put(if (command) fit.row(l, w) else outRow(l, w));
    put(reset());
    put("\n");
}

/// What awl adds to an output about background work and the sandbox.
fn notice(l: []const u8) bool {
    for ([_][]const u8{ "[background ", "[still running after", "[a process it started", "[sandbox stopped", "[awl " }) |x| if (std.mem.startsWith(u8, l, x)) return true;
    return false;
}
fn notices(body: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| n += @intFromBool(notice(l));
    return n;
}

/// "[exit 1]" and "[timed out after 9 s; ...]" as a row says them.
fn closing(l: []const u8) ?[]const u8 {
    if (l.len < 3 or l[0] != '[' or l[l.len - 1] != ']') return null;
    if (std.mem.startsWith(u8, l, "[exit ")) return l[1 .. l.len - 1];
    if (std.mem.startsWith(u8, l, "[timed out after ")) return l[1 .. std.mem.indexOfScalar(u8, l, ';') orelse l.len - 1];
    return null;
}

/// What came of a call that worked, in a few words.
fn resultOf(name: []const u8, body: []const u8, total: usize, b: []u8) []const u8 {
    if (total == 0) return "";
    const tail = body[if (std.mem.lastIndexOfScalar(u8, body, '\n')) |i| i + 1 else 0..];
    if (std.mem.eql(u8, name, "agent")) if (subFacts(tail, b)) |s| return s;
    if (std.mem.eql(u8, name, "read")) if (std.mem.startsWith(u8, tail, "[lines ")) return tail[1 .. std.mem.indexOfAny(u8, tail, ";]") orelse tail.len];
    if (std.mem.eql(u8, name, "bash") and !notice(tail) and tail.len > 0 and tail.len <= 64) { // short enough: the last line itself
        const n = plainText(b, tail);
        const s = std.mem.trim(u8, b[0..n], " =-");
        if (s.len > 0 and cellsOf(s) <= 32 and !ledger.isSearch(ledger.firstLine(tool_text.items())[0])) return s;
    }
    return std.fmt.bufPrint(b, "{d} line{s}", .{ total, if (total == 1) "" else "s" }) catch "";
}

/// The last line of a subagent's result is a note for the model; a person sees what it used.
fn subFacts(l: []const u8, b: []u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, l, "[subagent: ")) return null;
    var n: [3]u64 = undefined;
    var it = std.mem.tokenizeAny(u8, l["[subagent: ".len..], " ,;");
    for ([_][]const u8{ "requests", "tokens", "out" }, 0..) |word, i| {
        n[i] = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
        if (!std.mem.eql(u8, it.next() orelse return null, word)) return null;
        if (i == 1) _ = it.next(); // "in"
    }
    var tb: [2][16]u8 = undefined;
    const tokens = @import("agent.zig").fmtTokens;
    return std.fmt.bufPrint(b, "{d} request{s} · ↑{s} ↓{s}", .{ n[0], if (n[0] == 1) "" else "s", tokens(n[1], &tb[0]), tokens(n[2], &tb[1]) }) catch null;
}

const wide = std.math.maxInt(usize); // no cut: the terminal wraps it

/// One line of a command's output as a row (good until the next call).
fn outRow(s: []const u8, w: usize) []const u8 {
    const S = struct {
        var b = Buf.init(64 << 10);
    };
    S.b.truncate(0);
    _ = fit.add(&S.b, s, w);
    return S.b.items();
}

/// Behind the scenes, after a model request: its tokens, the share the server had cached, how full the
/// context is, the time to the first token and in all, and the speed between the first and the last.
pub fn requestFacts(r: struct { purpose: []const u8, in: u64, cached: u64, out: u64, estimated: bool, limit: u64, ms: u64, first_ms: ?u64, last_ms: u64, failed: ?[]const u8 }) void {
    if (view != .behind or oneshot) return;
    endMessage();
    const tokens = @import("agent.zig").fmtTokens;
    var tb: [16]u8 = undefined;
    var o = Buf.init(4096);
    defer o.free();
    const about = if (r.estimated) "~" else "";
    if (r.failed) |e| o.print("failed: {s}  ", .{e});
    if (r.in > 0) o.print("{s}{s} in", .{ about, tokens(r.in, &tb) });
    if (r.cached > 0) o.print(", {d}% cached", .{r.cached * 100 / @max(r.in, 1)});
    if (r.out > 0) o.print("  {s}{s} out", .{ about, tokens(r.out, &tb) });
    if (r.limit > 0 and r.in > 0) o.print("  context {d}%", .{(r.in + r.out) * 100 / r.limit});
    if (r.first_ms) |f| o.print("  first {d:.2}s", .{@as(f64, @floatFromInt(f)) / 1e3});
    if (r.first_ms) |f| if (r.out > 1 and r.last_ms > f) o.print("  {d} tok/s", .{r.out * 1000 / (r.last_ms - f)});
    sep(.row);
    printRow(.{ .role = if (r.failed != null) .you else .quiet, .verb = if (r.purpose.len > 0 and r.purpose.len < 9) r.purpose else "model", .text = o.items(), .text_role = .quiet, .ms = r.ms });
    flush();
}

fn cut(s: []const u8, w: usize) []const u8 {
    if (s.len <= w) return s;
    var n = w;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

pub const End = enum { done, stopped, failed, steps, deadline, budget };

/// The line that closes a turn: how it ended, its calls, what it changed (files), and its time. `extra` (the
/// context, the tokens) shows in the last view.
pub fn status(end: End, secs: f64, files: usize, extra: []const u8) void {
    if (oneshot) return;
    endMessage();
    var b = Buf.init(4096);
    defer b.free();
    const w = ledger.measure(sys.termCols());
    b.print(" {s}── {s}{s}{s}", .{ sty(.faint), styBold(switch (end) {
        .done => .ok,
        .failed => .bad,
        else => .you,
    }), switch (end) {
        .steps => "out of steps",
        .deadline => "out of time",
        .budget => "out of tokens",
        else => @tagName(end),
    }, sty(.quiet) });
    const items = [_]usize{ calls, files };
    for (items, [_][]const u8{ "call", "file" }) |n, what| if (n > 0) b.print(" · {d} {s}{s}", .{ n, what, if (n == 1) "" else "s" });
    if (turn_plus + turn_minus > 0) b.print(" {s}+{d}{s} −{d}{s}", .{ sty(.ok), turn_plus, sty(.bad), turn_minus, sty(.quiet) });
    if (view == .behind and extra.len > 0) b.print(" · {s}", .{extra});
    if (cellsOf(b.items()) + 10 > w) b.truncate(clipCells(b.items(), w -| 10));
    var tb: [16]u8 = undefined;
    const time = if (secs < 9.95) ledger.secs(&tb, @intFromFloat(secs * 1000)) else if (secs < 60) (std.fmt.bufPrint(&tb, "{d}s", .{@as(u64, @intFromFloat(secs + 0.5))}) catch "") else ledger.secs(&tb, @intFromFloat(secs * 1000));
    var col = cellsOf(b.items());
    b.print(" {s}", .{sty(.faint)});
    col += 1;
    while (col + 7 < w) : (col += 1) b.add("─");
    b.add(sty(.quiet));
    while (col + time.len < w) : (col += 1) b.byte(' ');
    b.print("{s}{s}\n", .{ time, reset() });
    sep(.open);
    put(b.items());
    calls = 0;
    turn_plus = 0;
    turn_minus = 0;
    flush();
}

/// Ctrl-C: the closing line says it; `awl -p` has none.
pub fn interrupted() void {
    if (oneshot) note("interrupted", .{});
}

test "NO_COLOR drops hues but keeps resets" {
    color = true;
    no_color = true;
    defer {
        color = false;
        no_color = false;
    }
    try tt.expectEqualStrings("", accent());
    try tt.expectEqualStrings("", red());
    try tt.expectEqualStrings("\x1b[0m", plain());
}

pub fn err(comptime f: []const u8, a: anytype) void {
    @import("summary.zig").noteError(f, a);
    endMessage();
    sep(.open);
    if (oneshot) put(red());
    print_buf.truncate(0);
    print_buf.print(f, a);
    putLines(print_buf.items(), .bad, "✗");
    put(reset());
    put("\n");
    flushTo(sys.stderr);
}

/// Put `text` on the clipboard through the terminal (OSC 52: kitty, foot, ghostty,
/// alacritty; works over ssh). Nothing to spawn.
pub fn clipboard(text: []const u8) void {
    const enc = std.base64.standard.Encoder;
    clipOut("\x1b]52;c;");
    var i: usize = 0;
    var b: [16384]u8 = undefined; // in pieces: no buffer the size of the text
    while (i < text.len) : (i += 12288) {
        const piece = text[i..@min(i + 12288, text.len)];
        clipOut(enc.encode(&b, piece));
    }
    clipOut("\x07");
}
fn clipOut(s: []const u8) void {
    if (capture) |c| c.add(s) else if (!quiet) sys.writeAll(sys.stdout, s) catch {};
}

/// The last ``` fenced block in `s` (without the fence lines), or null.
pub fn lastCodeBlock(s: []const u8) ?[]const u8 {
    var open: ?usize = null; // start of the block's body
    var found: ?[]const u8 = null;
    var i: usize = 0;
    while (i < s.len) {
        const end = std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len;
        const line = std.mem.trimStart(u8, s[i..end], " ");
        if (std.mem.startsWith(u8, line, "```")) {
            if (open) |o| {
                found = s[o..i];
                open = null;
            } else open = @min(end + 1, s.len);
        }
        i = end + 1;
    }
    return found;
}

/// Print output number `no` in full; 0: the newest.
pub fn expand(no: usize) void {
    if (kept_n == 0) return note("no tool output yet", .{});
    var i = kept_n - 1;
    if (no > 0) while (kept_at[i].no != no) : (i -= 1) if (i == 0) return note("no output {d}: it was not cut, or is too old", .{no});
    endMessage();
    const t = kept.items()[if (i == 0) 0 else kept_at[i - 1].end..kept_at[i].end];
    if (t.len == 0) return note("(no output)", .{});
    sep(.open);
    if (kept_at[i].styled) put(t) else {
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, t, "\n"), '\n');
        while (it.next()) |l| {
            put("     ");
            putSafe(l);
            put("\n");
        }
    }
    flush();
}

/// The project directory: shown as relative paths in tool lines and notes.
pub var cwd: []const u8 = "";

/// `s` with every "<cwd>/" removed (and a bare "<cwd>" shown as "."), into `out`.
pub fn shorten(s: []const u8, out: []u8) []const u8 {
    if (cwd.len < 2) return s[0..@min(s.len, out.len)];
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < out.len) {
        if (std.mem.startsWith(u8, s[i..], cwd)) {
            const after = i + cwd.len;
            if (after < s.len and s[after] == '/') {
                i = after + 1;
                continue;
            }
            if (after == s.len or s[after] == ' ' or s[after] == '\n' or s[after] == '"' or s[after] == '\'') {
                out[n] = '.';
                n += 1;
                i = after;
                continue;
            }
        }
        out[n] = s[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}

/// Text that `s` shows as it is, byte for byte, on one line.
pub fn plainAscii(s: []const u8) bool {
    for (s) |c| if (c < 0x20 or c > 0x7e) return false;
    return true;
}

/// Characters a terminal shows as nothing or as a plain space, or that reorder the text around them.
pub fn invisible(c: u21) bool {
    return switch (c) {
        0...0x1f, 0x7f...0xa0, 0xad, 0x34f, 0x61c, 0x115f, 0x1160, 0x1680, 0x17b4, 0x17b5, 0x180b...0x180f => true,
        0x2000...0x200f, 0x2028...0x202f, 0x205f...0x206f, 0x2800, 0x3000, 0x3164, 0xfe00...0xfe0f, 0xfeff, 0xffa0 => true,
        0xfff0...0xfffb, 0x1d173...0x1d17a, 0xe0000...0xe0fff => true,
        else => false,
    };
}

/// `s` in rows of at most `w` columns with nothing left out or disguised, for an approval question.
/// A row starts with "│" where a line of `s` starts and "┊" where a long one goes on. Characters
/// that cannot be seen are written as \u{202e}; a run of spaces or of blank lines that would push
/// the rest away as its length. Returns the number of rows.
pub fn askRows(out: *Buf, s: []const u8, w: usize) usize {
    const R = struct {
        b: *Buf,
        room: usize,
        col: usize = 0,
        n: usize = 1,
        fn put1(r: *@This(), c: []const u8, cols: usize) void {
            if (r.col + cols > r.room) r.next("\n┊ ");
            r.b.add(c);
            r.col += cols;
        }
        fn next(r: *@This(), start: []const u8) void {
            r.b.add(start);
            r.col = 0;
            r.n += 1;
        }
        fn say(r: *@This(), comptime f: []const u8, a: anytype) void {
            var tb: [48]u8 = undefined;
            for (std.fmt.bufPrint(&tb, f, a) catch unreachable) |*c| r.put1(c[0..1], 1);
        }
    };
    var r = R{ .b = out, .room = @max(w, 10) - 2 };
    out.add("│ ");
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == ' ' or c == '\t') {
            const end = std.mem.indexOfNonePos(u8, s, i, " \t") orelse s.len;
            if (end - i > 40) r.say("[{d} spaces]", .{end - i}) else for (s[i..end]) |x| {
                for (0..if (x == '\t') 4 else 1) |_| r.put1(" ", 1);
            }
            i = end;
        } else if (c == '\n') {
            var end = i + 1;
            var blank: usize = 0;
            while (std.mem.indexOfNonePos(u8, s, end, " \t")) |e| : (blank += 1) {
                if (s[e] != '\n') break;
                end = e + 1;
            }
            if (blank > 2) {
                r.next("\n│ ");
                r.say("[{d} blank lines]", .{blank});
                i = end;
            } else i += 1;
            r.next("\n│ ");
        } else {
            const n = std.unicode.utf8ByteSequenceLength(c) catch s.len + 1; // never fits
            const cp = (if (i + n > s.len) error.Cut else std.unicode.utf8Decode(s[i .. i + n])) catch {
                r.say("\\x{{{x}}}", .{c}); // not UTF-8
                i += 1;
                continue;
            };
            if (invisible(cp)) r.say("\\u{{{x}}}", .{cp}) else r.put1(s[i .. i + n], if (cp < 0x300) 1 else 2); // two columns at most
            i += n;
        }
    }
    out.byte('\n');
    return r.n;
}

/// askRows, printed under the call's row. Returns the number of rows.
fn askText(text: []const u8) usize {
    var b = Buf.init(text.len * 16 + 4096); // a byte takes at most a row or an escape
    defer b.free();
    const n = askRows(&b, text, width() -| 5);
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, b.items(), "\n"), '\n');
    while (it.next()) |l| {
        put("     ");
        put(l);
        put("\n");
    }
    return n;
}

/// The next approval question is about this call: its row, the change it makes, and `text` (a command, a path) to its
/// end when the row does not show exactly that, or `always`.
pub fn request(text: []const u8, always: bool) void {
    endMessage();
    var mb: [32]u8 = undefined;
    var r = callRow(&mb);
    r.mark = "?";
    r.role = .you;
    r.text_role = .strong;
    sep(.open);
    printRow(r);
    if (change) |*c| {
        c.shown = false; // asked again: shown again
        printChange(c, true);
    }
    const room = ledger.measure(sys.termCols()) -| 13;
    const on_row = std.mem.trimStart(u8, tool_text.items(), "&");
    const same = text.len <= room and plainAscii(text) and std.mem.eql(u8, on_row, text) and !always;
    if (if (change == null) !same else text.len > room or !plainAscii(text)) { // a path its row had to cut too
        const n = askText(text);
        const foot = if (screen.on) panelRows() else 0; // the checklist under the view
        if (n + foot + 8 > sys.termRows()) print("     {s}↑ {d} rows: scroll up to read it from its start{s}{s}\n", .{ sty(.you), n, if (screen.on) " (PgUp)" else "", reset() });
    }
    flush();
}

/// An approval question; the answer replaces it on the same line.
pub fn ask(q: []const u8) void {
    endMessage();
    put(sty(.you));
    put(q);
    put(reset());
    flush();
}
pub fn answered(word: []const u8) void {
    tool_t0 = sys.nowNs();
    put("\r\x1b[K");
    put(sty(.quiet));
    put("     ");
    put(word);
    put(reset());
    put("\n");
    flush();
}

/// A message of the user's, where the model receives it: behind a bar, on a soft tint as wide as its text. A
/// /command or !command keeps the prompt's own look.
pub fn userEcho(text0: []const u8) void {
    endMessage();
    if (above != .blank) put("\n");
    above = .open;
    const text = std.mem.trimEnd(u8, text0, " \n");
    const cmd = text.len > 0 and (text[0] == '/' or text[0] == '!') and std.mem.indexOfScalar(u8, text, '\n') == null;
    if (cmd or !color) {
        print(" {s}›{s} {s}\n", .{ sty(.live), reset(), text });
        return flush();
    }
    const w = @min(width() -| 4, 100);
    var widest: usize = 0;
    for ([_]bool{ false, true }) |draw| {
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l0| {
            var l = l0;
            while (true) {
                const p = wrapPiece(l, w);
                const n = fit.cols(p);
                widest = @max(widest, n);
                if (draw) {
                    put(look.on(.live, .user, .{}));
                    put("▌");
                    put(look.on(.strong, .user, .{ .bold = true }));
                    put("  ");
                    put(fit.row(p, w));
                    const pad = widest + 2 - n;
                    if (look.tinted(.user)) if (screen.on or capture != null) {
                        for (0..pad) |_| put(" ");
                    } else print("\x1b[{d}X", .{pad});
                    put(reset());
                    put("\n");
                }
                l = std.mem.trimStart(u8, l[p.len..], " ");
                if (l.len == 0) break;
            }
        }
    }
    flush();
}

/// One line printed as given (it carries its own colors).
pub fn raw(s: []const u8) void {
    endMessage();
    above = if (s.len == 0) .blank else .row;
    put(s);
    put(reset());
    put("\n");
    flush();
}

pub fn note(comptime f: []const u8, a: anytype) void {
    noteAs(true, f, a);
}

/// `short`: project paths read as relative (not for the banner, which names the project).
pub fn noteAs(short: bool, comptime f: []const u8, a: anytype) void {
    endMessage();
    if (!oneshot) sep(.row) else put(muted());
    print_buf.truncate(0);
    print_buf.print(f, a);
    var sb = Buf.init(print_buf.len + 16);
    defer sb.free();
    putLines(if (short) shorten(print_buf.items(), sb.extend(print_buf.len)) else print_buf.items(), .quiet, null);
    put(reset());
    put("\n");
    flush();
}

/// Something the user should see happened: a retry, a limit.
pub fn warn(comptime f: []const u8, a: anytype) void {
    endMessage();
    if (oneshot) return note(f, a);
    sep(.row);
    print_buf.truncate(0);
    print_buf.print(f, a);
    putLines(print_buf.items(), .you, "!");
    put(reset());
    put("\n");
    flush();
}

const tt = std.testing;

fn render(f: anytype, args: anytype) ![]const u8 {
    const S = struct {
        var b: Buf = undefined;
    };
    S.b = Buf.init(1 << 16);
    capture = &S.b;
    defer capture = null;
    @call(.auto, f, args);
    if (prose_line.on) prose_line.flush(); // the word under way, which waits for its end
    prose_line.on = false;
    flush();
    return S.b.items();
}

fn mdAll(s: []const u8) void {
    // stream it in small pieces, like the model does
    var i: usize = 0;
    while (i < s.len) : (i += 3) content(s[i..@min(i + 3, s.len)]);
    endMessage();
}

fn expectMd(want: []const u8, text: []const u8) !void {
    color = true;
    defer color = false;
    above = .blank;
    defer above = .blank;
    try tt.expectEqualStrings(want, try stripSgr(try render(mdAll, .{text})));
}

test "a reply: its mark, headings, bullets, code without its fences, tables, quotes" {
    try expectMd(" ● Title\n   • item bold and x\n     const a = 1; // **no**\n   plain * star\n   #include\n", "# Title\n- item **bold** and `x`\n```zig\nconst a = 1; // **no**\n```\nplain * star\n#include\n");
    try expectMd("   a  long name\n   " ++ "─" ** 12 ++ "\n   x  y\n ● after\n   │ q\n     | raw |\n", "| a | long name |\n|---|:---:|\n| `x` | **y** |\nafter\n> q\n```\n| raw |\n```\n");
    try expectMd(" ● -\n   2 * 3 = 6*\n", "-\n2 * 3 = 6*\n");
    try expectMd(" ● a\n\n     x\n\n       y\n   b\n", "a\n\n```\nx\n\n  y\n```\nb\n");
}

test "a table's columns line up under wide characters and signs; ---: aligns right" {
    try expectMd("   Test   OK     Time\n   " ++ "─" ** 18 ++ "\n" ++
        "   解析   ✅        7\n" ++
        "   lexer  ❌ 🚀   120\n", "| Test | OK | Time |\n|---|---|---:|\n| 解析 | ✅ | 7 |\n| lexer | ❌ 🚀 | 120 |\n");
}

test "a reply's rows end between words, a list item's later rows under its text; code keeps its own" {
    try expectMd(" ● • " ++ "alpha beta " ** 6 ++ "alpha\n     beta " ++ "alpha beta " ** 3 ++ "end\n     " ++ "x = 1; " ** 14 ++ "\n", "- " ++ "alpha beta " ** 10 ++ "end\n```\n" ++ "x = 1; " ** 14 ++ "\n```\n");
}

test "markdown-lite: links, rules, task items; brackets that are not links print as typed" {
    color = true;
    defer color = false;
    const got = try render(mdAll, .{"see [docs](https://x.y/z) now\n---\n- [x] done\n- [ ] open\n- plain\n[1] a[i] [a](b c)\n"});
    try tt.expect(std.mem.indexOf(u8, got, "\x1b]8;;https://x.y/z\x1b\\\x1b[4mdocs\x1b[24m\x1b]8;;\x1b\\ now") != null);
    const txt = try stripSgr(got);
    try tt.expect(std.mem.indexOf(u8, txt, "─" ** 20) != null);
    try tt.expect(std.mem.indexOf(u8, txt, "   ✓ done\n   ○ open\n   • plain\n   [1] a[i] [a](b c)\n") != null);
}

test "a wide table wraps its cells to fit; too many columns become records" {
    color = true;
    defer color = false;
    above = .blank;
    const words = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen";
    const got = try stripSgr(try render(mdAll, .{"| n | note |\n|---|---|\n| a | " ++ words ++ " " ++ words ++ " |\n"}));
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, got, "\n"), '\n');
    var rows: usize = 0;
    while (it.next()) |l| : (rows += 1) try tt.expect(cellsOf(l) <= 80);
    try tt.expect(rows >= 4 and std.mem.startsWith(u8, got, "   n  note"));
    const many = "| a | b | c | d | e | f | g | h | i |\n|-|-|-|-|-|-|-|-|-|\n| " ++ ("xxxxxxxxxxxx | " ** 8) ++ "x |\n";
    try tt.expect(std.mem.indexOf(u8, try stripSgr(try render(mdAll, .{many})), "     b: xxxxxxxxxxxx\n") != null);
}

var strip_b: [4096]u8 = undefined;
fn stripSgr(s: []const u8) ![]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == 0x1b and i + 1 < s.len and s[i + 1] == ']') { // OSC ... ESC \
            i += 2;
            while (i + 1 < s.len and !(s[i] == 0x1b and s[i + 1] == '\\')) i += 1;
            i += 1;
            continue;
        }
        if (s[i] == 0x1b) {
            while (i < s.len and s[i] != 'm') i += 1;
            continue;
        }
        if (n == strip_b.len) return error.NoSpaceLeft;
        strip_b[n] = s[i];
        n += 1;
    }
    return strip_b[0..n];
}

fn called(name: []const u8, text: []const u8, out: []const u8, ok: bool) void {
    @import("tools.zig").verdict = .{};
    tool(name, text);
    toolOutput(out, ok, 0);
}

fn calledIs(want: []const u8, name: []const u8, text: []const u8, out: []const u8, ok: bool) !void {
    above = .blank;
    try tt.expectEqualStrings(want, try stripSgr(try render(called, .{ name, text, out, ok })));
}

test "a call is one row with what came of it; a failure has the lines that say why" {
    color = true;
    defer color = false;
    defer above = .blank;
    kept_no = 0;
    try calledIs(" · read     a.zig                                               10 lines\n", "read", "a.zig", "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n", true);
    try calledIs(" · read     a.zig                                         lines 2-3 of 4\n", "read", "a.zig", "2→b\nc\n[lines 2-3 of 4; use offset=4 to continue]", true);
    try calledIs(" ✓ run      make                                                all good\n", "bash", "make", "a\nb\nall good\n", true);
    try calledIs(" ✓ run      make  and 1 more line                                2 lines\n", "bash", "make\nls", "a\n" ++ "long " ** 9 ++ "\n", true);
    try calledIs(" · search   rg x                                              no matches\n", "bash", "rg x", "\n[exit 1]", false);
    try calledIs(" ✗ run      make                                                  exit 2\n     b: error: x\n     done\n     2 of 4 lines · /expand 1\n", "bash", "make", "a\nb: error: x\nc\ndone\n[exit 2]", false);
    try calledIs(" ✓ agent    look                                   1 request · ↑1.2k ↓10\n", "agent", "look", "Found it.\n[subagent: 1 requests, 1234 tokens in, 10 out; session (pass it as session for a follow-up): /tmp/x.jsonl]", true);
    try calledIs(" ✓ run      make                                                    fine\n     [background job 1 (make) exited with code 2; output in /tmp/x]\n", "bash", "make", "[background job 1 (make) exited with code 2; output in /tmp/x]\nfine\n", true);
    try tt.expectEqualStrings("     a\n     b: error: x\n     c\n     done\n     [exit 2]\n", try stripSgr(try render(struct {
        fn f() void {
            above = .blank;
            expand(1);
        }
    }.f, .{})));
}

test "a change is a row and its diff; a planted key shows in neither; compact has the row alone" {
    color = true;
    const was = redact.on;
    redact.on = true;
    defer {
        color = false;
        redact.on = was;
        view = .normal;
        above = .blank;
    }
    const key = "ghp_" ++ "a1B2c3D4e5" ** 3 ++ "f6G7h8";
    const S = struct {
        fn f(asked: bool) void {
            above = .blank;
            tool("edit", "a.py");
            diff("a.py", "token = '" ++ key ++ "'\nx = 1\n", "token = '" ++ key ++ "'\nx = 2\n", asked);
            toolOutput("edited", true, 0);
        }
    };
    const got = try stripSgr(try render(S.f, .{false}));
    try tt.expect(std.mem.indexOf(u8, got, "ghp_a1") == null and std.mem.indexOf(u8, got, "[REDACTED]") != null);
    try tt.expect(std.mem.startsWith(u8, got, " ± edit     a.py ") and std.mem.indexOf(u8, got, "+1 −1\n      1   token") != null);
    try tt.expect(std.mem.endsWith(u8, got, "      2 - x = 1\n      2 + x = 2\n"));
    view = .compact;
    try tt.expectEqual(@as(usize, 1), std.mem.count(u8, try render(S.f, .{false}), "\n"));
}

test "copy: last code block and OSC 52" {
    try tt.expectEqualStrings("b = 2\n", lastCodeBlock("x\n```py\na = 1\n```\ntext\n```\nb = 2\n```\n").?);
    try tt.expect(lastCodeBlock("no code\n```\nunclosed") == null);
    try tt.expectEqualStrings("\x1b]52;c;aGk=\x07", try render(clipboard, .{"hi"}));
}

test "paths under the project are shown relative" {
    cwd = "/home/u/proj";
    defer cwd = "";
    var b: [128]u8 = undefined;
    try tt.expectEqualStrings("src/a.zig and cd . && ls", shorten("/home/u/proj/src/a.zig and cd /home/u/proj && ls", &b));
    try tt.expectEqualStrings("/home/u/project/x", shorten("/home/u/project/x", &b)); // not a prefix match
}

test "a question's rows: nothing hidden, wrapped with a mark" {
    var b = Buf.init(1 << 16);
    defer b.free();
    try tt.expectEqual(@as(usize, 3), askRows(&b, "echo abcdefgh\nls", 12));
    try tt.expectEqualStrings("│ echo abcde\n┊ fgh\n│ ls\n", b.items());
    b.reset();
    _ = askRows(&b, "a\x1b\u{202e}\xffb\u{9b}" ++ " " ** 41 ++ "c\n\n \n\n\nd\te" ++ " " ** 40 ++ "f", 80);
    try tt.expectEqualStrings("│ a\\u{1b}\\u{202e}\\x{ff}b\\u{9b}[41 spaces]c\n│ [4 blank lines]\n│ d    e" ++ " " ** 40 ++ "f\n", b.items());
    b.reset();
    _ = askRows(&b, "\xff", 80);
    try tt.expectEqualStrings("│ \\x{ff}\n", b.items());
    b.reset();
    _ = askRows(&b, "漢漢漢漢漢", 10); // two columns each
    try tt.expectEqualStrings("│ 漢漢漢漢\n┊ 漢\n", b.items());
}

test "long notes are printed whole" {
    const long = "x" ** 3000;
    try tt.expectEqual(@as(usize, 3001), (try render(note, .{ "{s}", .{long} })).len);
}

test "trackCol: escapes and utf-8 continuation bytes take no column, a tab goes to the next stop" {
    out_col = 0;
    out_esc = .none;
    trackCol("xx\r\x1b[1mab\x1b]8;;https://x.y\x1b\\c\xc3\xa9\tx");
    try std.testing.expectEqual(@as(usize, 9), out_col);
    trackCol("\n");
    try std.testing.expectEqual(@as(usize, 0), out_col);
}
