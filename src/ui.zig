//! Inline terminal output. No alternate screen: the terminal keeps scrollback.
//! One-shot mode (-p) writes the answer to stdout and everything else to stderr.
const std = @import("std");
const sys = @import("sys.zig");
const prompts = @import("prompts.zig");
const marked = @import("marked.zig");

pub var quiet = @import("builtin").is_test; // tests
pub var color = false; // stdout is a terminal
pub var no_color = false; // NO_COLOR is set: bold and dim stay, hues go
pub var oneshot = false;
pub var json_out = false; // -p --output-format json: the reply goes into the result object, not out as text

// Theme: SGR sequences built from Omarchy's colors.toml.
const Sgr = struct { b: [24]u8 = undefined, n: usize = 0 };
var th = struct { accent: Sgr = .{}, fg: Sgr = .{}, red: Sgr = .{}, green: Sgr = .{}, yellow: Sgr = .{} }{};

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
    askColors();
}

pub fn askColors() void {
    if (color and !oneshot and !quiet and capture == null) sys.show(sys.stdout, look.question());
}

/// Load the active Omarchy theme. Missing file → terminal default colors.
pub fn loadTheme() void {
    const fallback = .{ .{ &th.accent, "\x1b[34m" }, .{ &th.fg, "\x1b[39m" }, .{ &th.red, "\x1b[31m" }, .{ &th.green, "\x1b[32m" }, .{ &th.yellow, "\x1b[33m" } };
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
    const S = struct {
        var b: [72]u8 = undefined;
    };
    if (!color) return "";
    const s = look.on(.quiet, .none, .{});
    @memcpy(S.b[0..s.len], s);
    return S.b[0..s.len];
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
var keeps_marks = false;
pub var capture: ?*Buf = null; // tests: collect output here instead
var prose_line = @import("wrap.zig").Wrap{ .out = &emit, .marks = true };
fn put(s: []const u8) void {
    const k = if (prose_line.on) prose_line.feed(s) else 0;
    if (k < s.len) emit(s[k..]);
}
fn emit(s: []const u8) void {
    if (std.mem.startsWith(u8, s, rewrap.mark) and s.len > ob.len - on) stash(if (oneshot) sys.stderr else sys.stdout);
    var rest = s;
    while (rest.len > ob.len - on) {
        const k = ob.len - on;
        @memcpy(ob[on..], rest[0..k]);
        on = ob.len;
        rest = rest[k..];
        stash(if (oneshot) sys.stderr else sys.stdout);
    }
    @memcpy(ob[on .. on + rest.len], rest);
    on += rest.len;
}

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

pub const RowLog = struct {
    cols: [32]usize = undefined,
    n: usize = 0,
    fn add(l: *RowLog, c: usize) void {
        if (l.n < l.cols.len) l.cols[l.n] = c;
        l.n += 1;
    }
};
pub var row_log: ?*RowLog = null;

pub var scene: ?*const fn () void = null;
pub fn sceneEnd() void {
    const f = scene orelse return;
    scene = null;
    f();
}

fn stash(fd: sys.fd_t) void {
    const n = on;
    on = 0;
    if (n == 0) return;
    trackCol(ob[0..n]);
    route(fd, ob[0..n]);
}
fn route(fd: sys.fd_t, s: []const u8) void {
    if (s.len == 0) return;
    if (capture) |c| return if (keeps_marks) c.add(s) else rewrap.shown(c, s);
    if (screen.on) {
        screen.feed(s);
        return requestDraw();
    }
    if (said_on) {
        said.add(s);
        return if (zoned()) later();
    }
    if (zoned()) {
        if (pending.len + s.len > pending.cap) frame();
        pending.add(s);
        return later();
    }
    if (holding) return held_out.add(s);
    if (quiet) return;
    sceneEnd();
    if (step_aside) |f| f();
    floor -|= std.mem.count(u8, s, "\n");
    var b = Buf.init(s.len);
    defer b.free();
    rewrap.shown(&b, s);
    rewrap.printed(s);
    sys.show(fd, b.items());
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
        stash(sys.stdout);
        takeDown();
        holding = true;
        held_out.add(pending.items());
        pending.truncate(0);
        return;
    }
    holding = false;
    var o = Buf.init(1200 << 10);
    defer o.free();
    held_out.out(&o);
    if (screen.on) {
        write(o.items());
        return drawNow();
    }
    route(sys.stdout, o.items());
    if (zoned()) frame();
}

pub fn takenOver(away: bool) void {
    rewrap.forget();
    live = false;
    live_over.truncate(0);
    scrolled_off = 0;
    zone_size = .{ 0, 0 };
    zone_was.truncate(0);
    floor = 0;
    room_above = false;
    cursor_hidden = false;
    if (!away or holding) return;
    stash(sys.stdout);
    holding = true;
    held_out.add(pending.items());
    pending.truncate(0);
}

/// Bytes for the terminal, held while the agents view is up.
pub fn write(s: []const u8) void {
    sceneEnd();
    if (holding and !screen.on) return held_out.add(s);
    if (quiet) return;
    if (!screen.on) rewrap.printed(s);
    sys.writeAll(sys.stdout, s) catch {};
}

const screen = @import("screen.zig");
const fit = @import("fit.zig");
const look = @import("look.zig");
const ledger = @import("ledger.zig");
const rewrap = @import("rewrap.zig");
const lay = @import("lay.zig");
const source = @import("source.zig");
const Buf = @import("buf.zig").Buf;

pub fn sty(r: look.Role) []const u8 {
    return if (color) look.on(r, .none, .{}) else "";
}
fn styBold(r: look.Role) []const u8 {
    return if (color) look.on(r, .none, .{ .bold = true }) else "";
}

pub const Entry = enum { blank, row, open };
pub var above: Entry = .blank;
fn sep(next: Entry) void {
    closeSteps();
    stepsApart(next);
}

fn stepsApart(next: Entry) void {
    if (said_end) settleSaid(.answer);
    if (above != .blank and !(above == .row and next == .row)) put("\n");
    above = next;
}

const steps = @import("steps.zig");

fn foldsSteps() bool {
    return screen.on and view == .compact and color and capture == null and !oneshot;
}

fn closeSteps() void {
    defer steps.reset();
    if (!foldsSteps() or !steps.worthFolding()) return;
    stash(sys.stdout);
    const no = calls_kept.nextNo();
    steps.keep(no);
    var b = Buf.init(64 << 10);
    defer b.free();
    var owners = Buf.init(64);
    defer owners.free();
    if (!steps.draw(no, false, color, sys.termCols(), &b, &owners) or !screen.foldLast(steps.onScreen(), no, b.items())) steps.dropLast();
}

fn toggleSteps(no: usize, open: bool) bool {
    var b = Buf.init(2 << 20);
    defer b.free();
    var owners = Buf.init(4 * steps.max_steps + 4);
    defer owners.free();
    if (!steps.draw(no, open, color, sys.termCols(), &b, &owners)) return false;
    screen.setSteps(no, b.items(), owners.items(), open);
    return true;
}

pub fn openSteps() void {
    stash(sys.stdout);
    var i: usize = 0;
    while (steps.numberAt(i)) |no| : (i += 1) {
        if (!screen.isOpen(no)) _ = toggleSteps(no, true);
    }
    steps.forget();
}

pub fn gap() void {
    if (oneshot) return;
    begin();
    closeSteps();
    if (above == .blank) return;
    put("\n");
    above = .blank;
    flush();
}

fn width() usize {
    return @as(usize, sys.termCols()) -| 1;
}

fn markRows(id: u32) void {
    var b: [16]u8 = undefined;
    if (screen.on) put(std.fmt.bufPrint(&b, screen.owner_mark, .{id}) catch return);
}
fn endRows() void {
    if (row_id != 0) markRows(0);
    row_id = 0;
}

fn printRow(r: ledger.Row) void {
    if (row_id != 0) markRows(row_id);
    row_buf.truncate(0);
    var x = r;
    x.color = color;
    const cols = sys.termCols();
    x.rows = if (view == .compact) 1 else lay.rowsOfOne(cols);
    ledger.row(&row_buf, x, cols);
    x.rows = if (view == .compact) 1 else 2;
    var p = x.pack();
    defer p.free();
    putSource(&p);
}

fn putSource(p: *const source.Pack) void {
    var b = Buf.init(1 << 20);
    defer b.free();
    source.add(&b, p, sys.termCols(), color and !oneshot);
    putMarked(b.items());
}

fn putMarked(s: []const u8) void {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, s, i, source.mark)) |a| {
        put(s[i..a]);
        i = std.mem.indexOfNonePos(u8, s, a + source.mark.len, "0123456789:;<=>?").? + 1;
        emit(s[a..i]);
    }
    put(s[i..]);
}

pub fn drawSource(payload: []const u8, cols: usize, b: *Buf) void {
    var u = source.Unpack{ .s = payload };
    switch (u.kind()) {
        .row => {
            var parts: [ledger.most_parts]ledger.Part = undefined;
            ledger.row(b, ledger.Row.unpack(&u, &parts, cols), cols);
        },
        .line => {
            const l = source.Line.unpack(&u);
            _ = lay.lay(b, l.text, .{
                .w = cols -| 1,
                .lead = l.lead,
                .head = l.head,
                .tint = l.tint,
                .fill = l.fill,
                .most = if (l.few) lay.rowsOfOne(cols) else std.math.maxInt(usize),
                .spaces = spacesFill(),
            });
        },
        .table => aside_(b, true, &tableRows, u.str()),
        .rule => {
            b.print("   {s}", .{sty(.faint)});
            for (0..@min(cols -| 4, 60)) |_| b.add("─");
            b.add(reset());
        },
        .done => ruledAgain(b, &u, cols),
        .prompt => {
            const no = u.num();
            promptRows(b, u.str(), no, no > 0);
        },
    }
}

fn aside_(b: *Buf, marks: bool, f: *const fn ([]const u8) void, text: []const u8) void {
    var staged: [ob.len]u8 = undefined;
    const n = on;
    @memcpy(staged[0..n], ob[0..n]);
    const was = .{ capture, out_col, out_esc, out_cp_n, row_log, prose_line, keeps_marks };
    on = 0;
    capture = b;
    keeps_marks = marks;
    row_log = null;
    prose_line.on = false;
    f(text);
    stash(sys.stdout);
    capture, out_col, out_esc, out_cp_n, row_log, prose_line, keeps_marks = was;
    @memcpy(ob[0..n], staged[0..n]);
    on = n;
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
    if (crashed) return;
    const f = redraw orelse return;
    if (holding) {
        draw_pending = true;
        return;
    }
    last_draw = sys.nowNs();
    draw_pending = false;
    f();
}

fn flush() void {
    stash(if (oneshot) sys.stderr else sys.stdout);
    if (zoned()) frame();
}
fn paint() void {
    stash(sys.stdout);
    if (screen.on) return requestDraw();
    if (!zoned()) return;
    if (sys.nowNs() >= last_frame + frame_ms * std.time.ns_per_ms) frame() else later();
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
    text: fit.Stream = .{},

    fn start(g: *Gist) void {
        g.text = .{};
        g.part.n = 0;
        g.next.n = 0;
        g.said_n = 0;
    }

    fn feed(g: *Gist, s: []const u8) void {
        var o: [5]u8 = undefined;
        for (s) |c| for (g.text.next(c, &o)) |x| g.char(x);
    }

    fn char(g: *Gist, c0: u8) void {
        const p = &g.part;
        if (c0 == '\n') return g.end(p.n);
        const c = if (c0 == '\t') ' ' else c0;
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
    steps.reset();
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
    sel_hint = std.fmt.bufPrint(&sel_b, "view {s}", .{viewName(view)}) catch "";
    sel_until = sys.nowNs() + 3 * std.time.ns_per_s;
}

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
var think_text: fit.Stream = .{};

/// A new turn: forget the last one's thoughts.
pub fn newTurn() void {
    steps.reset();
    thoughts.reset();
    thought_n = 0;
    thought_open = false;
    calls = 0;
    turn_plus = 0;
    turn_minus = 0;
    turn_t0 = sys.nowNs();
    plan_live = false;
    plan_moved = false;
    over = false;
}
var turn_t0: u64 = 0;
var over = false;

pub var aside = false;

pub const Sink = struct {
    text: *const fn (text: []const u8, first: bool) void,
    thought: *const fn (text: []const u8) void,
    call: *const fn (name: []const u8, text: []const u8) void,
    input: *const fn (text: []const u8) void,
    change: *const fn (path: []const u8, old: ?[]const u8, new: []const u8, for_approval: bool) void,
    result: *const fn (text: []const u8, ok: bool) void,
    note: *const fn (text: []const u8) void,
};
pub var sink: ?*const Sink = null;

pub fn reasoning(s0: []const u8) void {
    if (oneshot or aside) return;
    const s = if (thought_open) s0 else std.mem.trimStart(u8, s0, " \t\r\n");
    if (s.len == 0) return;
    if (!thought_open) {
        thought_open = true;
        thought_at = thoughts.len;
        thought_shown = thought_at;
        thought_t0 = sys.nowNs();
    }
    thoughts.add(s);
    if (sink) |k| k.thought(s);
    if (!color) return;
    retryOver(true);
    if (!thinking) {
        thinking = true;
        think_start = thought_t0;
        gist.start();
        if (started) {
            breakLine();
            settleSaid(.remark);
        }
        if (think_view == .full) sep(.open);
    }
    gist.feed(s);
    if (think_view == .full) printThought(s);
    paint();
}

/// `full`: reasoning goes into the scrollback, dim, as it streams.
/// Control bytes, DEL and C1 controls (even one split across two chunks) are left out; a tab is a space.
fn printThought(s: []const u8) void {
    thought_shown = thoughts.len;
    if (s.len == 0) return;
    put(thoughtStyle());
    var o: [5]u8 = undefined;
    for (s) |c0| for (think_text.next(c0, &o)) |c| {
        if (bol and c != '\n') {
            prose("   ");
            put(thoughtStyle());
            bol = false;
        }
        put(&.{if (c == '\t') ' ' else c});
        bol = c == '\n';
    };
    put(reset());
    paint();
}

test "printThought: a run of 0xC2 bytes stays inside its buffer; wide characters take two columns" {
    const run = [_]u8{0xC2} ** 300;
    out_col = 0;
    think_text = .{};
    const out = try render(printThought, .{&run});
    try tt.expectEqual(@as(usize, 299), std.mem.count(u8, out, "?"));
    think_text = .{};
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
    flushCode();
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
        sep(.open);
        printThought(thoughts.items()[thought_shown..]); // only what no earlier `full` printed
    } else if (was == .full and !bol) {
        put("\n");
        bol = true;
        flush();
    }
}

/// /think last: every thought of the last turn in full, in order.
pub fn showThoughts() void {
    if (thoughts.len == 0) return note("no thoughts this turn", .{});
    begin();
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
    return @min(think_rows orelse std.math.clamp(h / 6, 3, 8), h -| 8);
}

fn thoughtRows(b: *Buf, w: usize) void {
    const room = if (think_view == .peek) thinkRoom() else 0;
    if (!thinking or room == 0 or w < 24) return;
    _ = gist.step(sys.nowNs());
    const ww = ledger.measure(w + 1) - 12;
    var used: usize = 0;
    var first = gist.said_n;
    while (first > gist.said_n -| gist.said.len) : (first -= 1) {
        const l = &gist.said[(first - 1) % gist.said.len];
        const k: usize = if (cellsOf(l.b[0..l.n]) > ww) 2 else 1;
        if (used + k > room and used > 0) break;
        used += @min(k, room);
    }
    b.print(" {s}{s} {s}thinking ", .{ sty(.live), look.moving("►"), sty(.quiet) });
    var top = true;
    for (first..gist.said_n) |i| {
        const l = &gist.said[i % gist.said.len];
        var t: []const u8 = l.b[0..l.n];
        var row: usize = 0;
        while (t.len > 0 and row < @min(room, 2)) : (row += 1) {
            const last = row + 1 == @min(room, 2);
            const cut_ = last and cellsOf(t) > ww;
            const k = if (cut_) clipCells(t, ww - 1) else rowEnd(t, ww);
            b.print("{s}{s}{s}{s}{s}\n", .{ if (top) "" else " " ** 12, thoughtStyle(), t[0..k], if (cut_) "…" else "", reset() });
            top = false;
            t = std.mem.trimStart(u8, t[k..], " ");
        }
    }
    if (top) b.print("{s}\n", .{reset()});
}

fn previewRows(b: *Buf, w: usize) void {
    const p = &@import("tools.zig").running;
    const now = sys.nowNs();
    const h: usize = sys.termRows();
    const room = @min(if (inFull()) std.math.clamp(h / 4, 4, 16) else 3, h -| 8);
    if (view == .compact or !p.on or p.last == 0 or room == 0 or w < 12 or now - live_t0 < std.time.ns_per_s) return;
    const t = std.mem.trimEnd(u8, p.text(now), "\n");
    var at = t.len; // where the last `room` lines start
    var k: usize = 0;
    while (k < room and at > 0) : (k += 1) at = if (std.mem.lastIndexOfScalar(u8, t[0..at -| @intFromBool(k > 0)], '\n')) |i| i + 1 else 0;
    if (t.len == 0) return;
    var it = std.mem.splitScalar(u8, t[at..], '\n');
    while (it.next()) |l| {
        const long = cellsOf(l) > w - ledger.quote;
        b.print("     {s}{s}{s}{s}\n", .{ sty(.quiet), l[0..if (long) clipCells(l, w - ledger.quote - 1) else l.len], if (long) "…" else "", reset() });
    }
}

/// The bytes of `s` for one row of `w` columns, broken after a word when it has one.
pub fn rowEnd(s: []const u8, w: usize) usize {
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

test "thoughtRows: two rows a sentence at most, never wider than asked, under the first one's column" {
    const was = think_rows;
    defer {
        think_rows = was;
        thinking = false;
        gist.start();
    }
    think_rows = 4;
    thinking = true;
    gist.start();
    var b = Buf.init(1 << 16);
    defer b.free();
    thoughtRows(&b, 60);
    try tt.expectEqualStrings(" ► thinking \n", b.items());
    for ([_][]const u8{ "one is short and fits. ", "two " ** 45 ++ ". ", "three is short and fits. " }, 0..) |x, i| {
        gist.feed(x);
        gist.at = 0;
        b.truncate(0);
        thoughtRows(&b, 60);
        try tt.expectEqual(([_]usize{ 1, 3, 4 })[i], std.mem.count(u8, b.items(), "\n"));
        var it = std.mem.splitScalar(u8, b.items(), '\n');
        while (it.next()) |r| try tt.expect(cellsOf(r) <= 60);
    }
    try tt.expect(std.mem.startsWith(u8, b.items(), " ► thinking one is short and fits.\n            two two") and std.mem.indexOf(u8, b.items(), "…") != null);
    for ([_][]const u8{ "four is a short sentence too. ", "five is a short sentence too. " }) |x| {
        gist.feed(x);
        gist.at = 0;
        b.truncate(0);
        thoughtRows(&b, 60);
    }
    try tt.expect(std.mem.startsWith(u8, b.items(), " ► thinking three is"));
}

var live = false;
var live_cur: usize = 0;
var live_col: usize = 0;
var live_below: usize = 0;
var live_size = [2]usize{ 0, 0 };
var live_over = Buf.init(1 << 20);
var scrolled_off: usize = 0;
var off_cut = false;
var pending = Buf.init(4 << 20);
pub var floor: usize = 0;
var room_above = false;
var live_t0: u64 = 0;
pub var step_no: usize = 0;
pub var draft: marked.Text = .{ .bytes = "" }; // text typed while the agent works (owned by tui)
pub var queued: usize = 0; // messages waiting for the next step
pub var draft_changed = false;
pub var held: []const u8 = ""; // a /command waiting for the turn to end
pub var prompt_rows: ?*const fn (*Buf, usize) usize = null;
pub var step_aside: ?*const fn () void = null;

fn zoned() bool {
    return !crashed and color and (busy or live) and !oneshot and !quiet and capture == null and !screen.on and !holding;
}

fn liveUp(cols: usize) usize {
    const h: usize = sys.termRows();
    const from = if (std.meta.eql(live_size, .{ h, cols })) scrolled_off else 0;
    return @min(rowsOver(live_over.items()[from..], cols), h -| 1);
}

fn rowsOver(text: []const u8, cols: usize) usize {
    var n: usize = if (terminalRewraps()) live_col / @max(cols, 1) else 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (it.peek() != null) {
        n += rowsOf(l, cols);
    };
    return n;
}

fn cursorRow(h: usize) usize {
    return if (std.meta.eql(window, .{ sys.termRows(), sys.termCols() })) look.cursor_row orelse h -| 1 else h -| 1;
}

fn cutOff() bool {
    const cols: usize = sys.termCols();
    return live and live_size[1] != cols and rowsOver(live_over.items(), cols) > cursorRow(sys.termRows());
}

fn keepScrolledOff(h: usize, cols: usize) void {
    if (!std.meta.eql(live_size, .{ h, cols })) {
        const text = live_over.items();
        var lost = rowsOver(text, cols) -| cursorRow(h);
        scrolled_off = 0;
        off_cut = false;
        while (lost > 0 and scrolled_off < text.len) : (lost -= 1) scrolled_off += rowBytes(text[scrolled_off..], cols);
        if (scrolled_off > 0 and text[scrolled_off - 1] != '\n') {
            live_over.truncate(scrolled_off);
            live_over.byte('\n');
            scrolled_off += 1;
            off_cut = true;
        }
    }
    live_over.truncate(scrolled_off);
}

fn rowBytes(s: []const u8, cols: usize) usize {
    const l = s[0 .. std.mem.indexOfScalar(u8, s, '\n') orelse s.len];
    const k = if (terminalRewraps()) @max(clipCells(l, cols), @min(l.len, 1)) else l.len;
    return if (k == l.len and k < s.len) k + 1 else k;
}

fn terminalRewraps() bool {
    if (rewraps == null) rewraps = sys.getenv("TMUX") != null or (sys.getenv("XTERM_VERSION") == null and !std.mem.eql(u8, sys.getenv("TERM") orelse "", "linux"));
    return rewraps.?;
}

pub fn rowsNow(c: usize, cols: usize) usize {
    if (!terminalRewraps()) return 1;
    return @max(std.math.divCeil(usize, c, @max(cols, 1)) catch 1, 1);
}

pub fn rowsOf(l: []const u8, cols: usize) usize {
    var n: usize = 1;
    var at = rowBytes(l, cols);
    while (at < l.len) : (n += 1) at += rowBytes(l[at..], cols);
    return n;
}

var rewraps: ?bool = null;

test "liveUp: a row wider than the window now takes several; what the terminal scrolled off comes back with a larger window" {
    defer {
        live_col = 0;
        live_size = .{ 0, 0 };
        scrolled_off = 0;
        live_over.truncate(0);
        rewraps = null;
    }
    rewraps = true;
    live_over.truncate(0);
    live_over.add("x" ** 99 ++ "\n\n");
    try tt.expectEqual(@as(usize, 2), liveUp(100));
    try tt.expectEqual(@as(usize, 3), liveUp(60));
    try tt.expectEqual(@as(usize, 4), liveUp(40));
    try tt.expectEqual(@as(usize, 23), liveUp(1));
    live_col = 50;
    try tt.expectEqual(@as(usize, 5), liveUp(40));
    live_col = 0;
    try tt.expectEqual(@as(usize, 3), rowsOf("漢" ** 49, 49));
    try tt.expectEqual(@as(usize, 2), rowsOf("\x1b[1m" ++ "漢" ** 49 ++ "\x1b[0m", 50));
    keepScrolledOff(3, 40);
    try tt.expectEqualStrings("x" ** 80 ++ "\n", live_over.items());
    live_size = .{ 24, 40 };
    live_over.add("new\n");
    try tt.expectEqual(@as(usize, 1), liveUp(40));
    try tt.expectEqual(@as(usize, 2), liveUp(100));
    rewraps = false;
    try tt.expectEqual(@as(usize, 2), liveUp(39));
}

fn upBy(b: *Buf, up: usize) void {
    if (up > 0) b.print("\x1b[{d}A", .{up});
    b.byte('\r');
}

pub fn inTmux() bool {
    return std.mem.eql(u8, sys.getenv("TERM_PROGRAM") orelse "", "tmux") or std.mem.startsWith(u8, sys.getenv("TERM") orelse "", "tmux");
}

fn cutsFrames() bool {
    return inTmux() or sys.getenv("XTERM_VERSION") != null or std.mem.startsWith(u8, sys.getenv("TERM") orelse "", "screen");
}

fn liveTop(b: *Buf, up: usize, cols: usize) void {
    if (!live or !inTmux()) return upBy(b, up);
    b.byte('\r');
    overWraps(b, live_col);
    const same = std.meta.eql(live_size, .{ sys.termRows(), cols });
    if (!same) look.climbStart();
    stepsUp(b, live_over.items()[if (same) scrolled_off else 0..], !same and busy);
}

const narrowest = 20;

fn overWraps(b: *Buf, cells: usize) void {
    for (0..cells / narrowest) |_| b.add("\x08\r");
}

fn stepsUp(b: *Buf, rows: []const u8, asks: bool) void {
    if (asks) b.add(look.climbQuestion());
    var it = std.mem.splitBackwardsScalar(u8, rows, '\n');
    _ = it.next();
    while (it.next()) |l| {
        b.add("\x1b[A");
        overWraps(b, cellsOf(l));
        if (asks) b.add(look.climbQuestion());
    }
}

fn dropDoubtful() void {
    if (!inTmux() or scrolled_off == 0 or std.meta.eql(live_size, .{ sys.termRows(), sys.termCols() })) return;
    const text = live_over.items();
    const whole = std.mem.count(u8, text[0..scrolled_off], "\n") - @intFromBool(off_cut);
    var keep: usize = 0;
    for (0..@min(whole, look.climb.stuck())) |_| keep += std.mem.indexOfScalar(u8, text[keep..], '\n').? + 1;
    std.mem.copyForwards(u8, text[keep..], text[scrolled_off..]);
    live_over.truncate(keep + text.len - scrolled_off);
    scrolled_off = keep;
    off_cut = false;
}

test "liveTop: in tmux every step over a row's second half is one that tmux takes only when it wrapped that row, at any width" {
    const was = .{ sys.envp, busy };
    defer {
        sys.envp = was[0];
        busy = was[1];
        live = false;
        live_col = 0;
        live_size = .{ 0, 0 };
        live_over.truncate(0);
        rewraps = null;
        look.climb = .{};
        look.cursor_asks = 0;
    }
    rewraps = true;
    live = true;
    busy = true;
    live_size = .{ sys.termRows(), 100 };
    live_col = 45;
    live_over.truncate(0);
    live_over.add("x" ** 60 ++ "\nshort\n");
    var b = Buf.init(256);
    defer b.free();
    sys.envp = &.{"TERM=tmux-256color"};
    liveTop(&b, 2, 100);
    try tt.expectEqualStrings("\r" ++ "\x08\r" ** 2 ++ "\x1b[A\x1b[A" ++ "\x08\r" ** 3, b.items());
    b.truncate(0);
    liveTop(&b, 5, 60);
    try tt.expectEqualStrings("\r" ++ "\x08\r" ** 2 ++ "\x1b[6n\x1b[A\x1b[6n\x1b[A" ++ "\x08\r" ** 3 ++ "\x1b[6n", b.items());
    b.truncate(0);
    live = false;
    liveTop(&b, 0, 100);
    try tt.expectEqualStrings("\r", b.items());
    b.truncate(0);
    live = true;
    sys.envp = &.{"TERM=xterm-256color"};
    liveTop(&b, 5, 60);
    try tt.expectEqualStrings("\x1b[5A\r", b.items());
}

test "dropDoubtful: in tmux only rows that a step up proved to be above the window count as scrolled off" {
    const was = sys.envp;
    defer {
        sys.envp = was;
        live_size = .{ 0, 0 };
        scrolled_off = 0;
        off_cut = false;
        live_over.truncate(0);
        look.climb = .{};
    }
    sys.envp = &.{"TERM=tmux-256color"};
    live_size = .{ sys.termRows(), 50 };
    for ([_]struct { climb: look.Climb, cut: bool, left: []const u8 }{
        .{ .climb = .{}, .cut = false, .left = "here\n" },
        .{ .climb = .{ .at_top = 1 }, .cut = false, .left = "here\n" },
        .{ .climb = .{ .at_top = 2 }, .cut = false, .left = "one\nhere\n" },
        .{ .climb = .{ .at_top = 3 }, .cut = false, .left = "one\ntwo\nhere\n" },
        .{ .climb = .{ .at_top = 3, .unanswered = 1 }, .cut = false, .left = "here\n" },
        .{ .climb = .{ .at_top = 3 }, .cut = true, .left = "one\nhere\n" },
        .{ .climb = .{ .at_top = 1 }, .cut = true, .left = "here\n" },
    }) |c| {
        live_over.truncate(0);
        live_over.add("one\ntwo\nhere\n");
        scrolled_off = 8;
        off_cut = c.cut;
        look.climb = c.climb;
        dropDoubtful();
        try tt.expectEqualStrings(c.left, live_over.items());
        try tt.expectEqual(c.left.len - 5, scrolled_off);
    }
}

test "in tmux a window too short for the live rows leaves what is above them as it is; any other size lays it out again" {
    const was = sys.envp;
    defer {
        sys.envp = was;
        live_over.truncate(0);
        live_below = 0;
        live_col = 0;
        rewrap.forget();
    }
    const h: usize = sys.termRows();
    const cols: usize = sys.termCols();
    const narrower = cols / 2;
    live_col = 0;
    for ([_]struct { env: [*:0]const u8, over: usize, below: usize, again: bool }{
        .{ .env = "TERM=tmux-256color", .over = h - 3, .below = 2, .again = true },
        .{ .env = "TERM=tmux-256color", .over = h - 2, .below = 2, .again = false },
        .{ .env = "TERM=tmux-256color", .over = h, .below = 0, .again = false },
        .{ .env = "TERM=xterm-256color", .over = h, .below = 2, .again = true },
    }) |c| {
        sys.envp = &.{c.env};
        var row = source.Pack.of(.prompt);
        defer row.free();
        row.num(0);
        row.str("go on");
        var b = Buf.init(4096);
        defer b.free();
        source.add(&b, &row, cols, true);
        rewrap.forget();
        rewrap.printed(b.items());
        try tt.expect(rewrap.part(narrower, h) != null);
        live_over.truncate(0);
        for (0..c.over) |_| live_over.add("row\n");
        live_below = c.below;
        forgetAbovePushedOff();
        try tt.expectEqual(c.again, rewrap.part(narrower, h) != null);
        rewrap.printed(b.items());
        try tt.expect(rewrap.part(narrower, h) != null);
    }
}

test "addPrinted: in tmux a line end is one sequence, so no resize can come between its two halves" {
    const was = sys.envp;
    defer sys.envp = was;
    var b = Buf.init(64);
    defer b.free();
    sys.envp = &.{"TERM=tmux-256color"};
    addPrinted(&b, "one\n\ntwo\n");
    try tt.expectEqualStrings("one\x1bE\x1bEtwo\x1bE", b.items());
    b.truncate(0);
    sys.envp = &.{"TERM=xterm-256color"};
    addPrinted(&b, "one\n");
    try tt.expectEqualStrings("one\n", b.items());
}

fn clearDown(b: *Buf, up: usize) void {
    b.add(if (up > 0) "\x1b[K\r\n\x1b[J\x1b[A" else "\x1b[J");
}

pub fn clearUp(b: *Buf, up: usize) void {
    upBy(b, up);
    clearDown(b, up);
}

fn addPrinted(b: *Buf, text: []const u8) void {
    rewrap.printed(text);
    addLines(b, text);
}

fn addLines(b: *Buf, text: []const u8) void {
    if (!inTmux()) return rewrap.shown(b, text);
    var bare = Buf.init(text.len);
    defer bare.free();
    rewrap.shown(&bare, text);
    var it = std.mem.splitScalar(u8, bare.items(), '\n');
    while (it.next()) |l| {
        b.add(l);
        if (it.peek() != null) b.add("\x1bE");
    }
}

pub fn layOutAgain(b: *Buf, up: usize, room: usize) bool {
    const cols: usize = sys.termCols();
    const p = rewrap.part(cols, room) orelse return false;
    clearUp(b, up + p.rows);
    var text = Buf.init(4 << 20);
    defer text.free();
    rewrap.again(&text, p, cols);
    addLines(b, text.items());
    return true;
}

pub fn takeDownIn(b: *Buf) void {
    if (!live) return;
    const mine = sys.holdSize();
    defer sys.letSize(mine);
    const cols: usize = sys.termCols();
    dropDoubtful();
    const up = liveUp(cols);
    liveTop(b, up, cols);
    clearDown(b, up);
    live = false;
}
pub fn takeDown() void {
    var b = Buf.init(256);
    defer b.free();
    if (pending.len > 0 and std.mem.endsWith(u8, pending.items(), "\n")) frameNow();
    takeDownIn(&b);
    if (b.len > 0) sys.show(sys.stdout, b.items());
}

pub fn endTurn() void {
    begin();
    retryOver(null);
    tool_on = false;
    flush();
    if (zoned()) frameNow();
    busy = false;
    own_command = false;
    turn_t0 = 0;
    step_no = 0;
}
var own_command = false;
pub fn startCommand() void {
    own_command = true;
    startTurn();
}
pub fn startTurn() void {
    busy = true;
    turn_t0 = sys.nowNs();
    plan_live = false;
    plan_moved = false;
    over = false;
    if (!screen.on) frame();
}

/// A new wait starts (model request or tool): restart the timer.
pub fn liveStart() void {
    live_t0 = sys.nowNs();
}

pub var sel_b: [48]u8 = undefined;
pub var sel_hint: []const u8 = "";
pub var sel_until: u64 = 0;

pub fn tick() void {
    if (screen.on and color and !quiet and !holding) return drawNow(); // the timer, the draft, any output held back
    if (zoned()) frame();
}

const frame_ms = 33;
var last_frame: u64 = 0;
var zone = Buf.init(1 << 20);
var zone_size = [2]usize{ 0, 0 };
var cursor_hidden = false;
var zone_was = Buf.init(1 << 20);
var frame_buf = Buf.init(8 << 20);

fn later() void {
    if (sys.settle_at != 0 and sys.settle == &frame) return;
    sys.settle = &frame;
    sys.settle_at = @max(last_frame + frame_ms * std.time.ns_per_ms, sys.nowNs() + 1);
}

fn forgetAbovePushedOff() void {
    if (inTmux() and rowsOver(live_over.items(), sys.termCols()) + live_below >= sys.termRows()) rewrap.forget();
}
pub fn redrawAll() void {
    if (!live or !zoned()) return;
    forgetAbovePushedOff();
    zone_size = .{ 0, 0 };
    zone_was.truncate(0);
    later();
}

const resize_ns = 300 * std.time.ns_per_ms;
var window = [2]usize{ 0, 0 };
var window_at: u64 = 0;
const answer_ns = 150 * std.time.ns_per_ms;
var cursor_at: ?u64 = null;

pub fn askCursor() void {
    window = .{ sys.termRows(), sys.termCols() };
    cursor_at = sys.nowNs();
    sys.show(sys.stdout, look.cursorQuestion());
}

pub fn cursorDue() bool {
    const at = cursor_at orelse return false;
    return look.cursor_row == null and sys.nowNs() < at + answer_ns;
}

fn frame() void {
    const mine = sys.holdSize();
    defer sys.letSize(mine);
    const now = sys.nowNs();
    const size = [2]usize{ sys.termRows(), sys.termCols() };
    if (window[1] > 0 and !std.meta.eql(size, window)) {
        window_at = now;
        cursor_at = null;
    }
    window = size;
    if (!live or !busy or pending.len > pending.cap / 2) return frameNow();
    const moving = now < window_at + resize_ns;
    if (!moving) {
        if (std.meta.eql(live_size, size)) return frameNow();
        if (cursor_at == null) askCursor() else if (!cursorDue()) return frameNow();
    }
    stash(sys.stdout);
    if (!zoned()) return;
    sys.settle = &frame;
    sys.settle_at = if (moving) window_at + resize_ns else cursor_at.? + answer_ns;
}

fn frameNow() void {
    const mine = sys.holdSize();
    defer sys.letSize(mine);
    stash(sys.stdout);
    if (sys.settle == &frame) sys.settle_at = 0;
    draft_changed = false;
    if (!zoned()) return;
    last_frame = sys.nowNs();
    const h: usize = sys.termRows();
    const w: usize = @as(usize, sys.termCols()) -| 1;
    if (said_on and std.mem.count(u8, said.items(), "\n") > std.math.clamp(h / 3, 4, 14)) settleSaid(.answer);
    proseResized(w + 1);
    const p = pending.items();
    const done = if (std.mem.lastIndexOfScalar(u8, p, '\n')) |i| i + 1 else 0;
    sceneEnd();
    dropDoubtful();
    var it = std.mem.splitScalar(u8, p[0..done], '\n');
    if (live and live_size[1] != w + 1) {
        const cut_off = cutOff();
        room_above = room_above or cut_off;
        floor = if (cut_off) h else if (room_above) liveUp(w + 1) + 2 else 0;
    }
    var printed: usize = 0;
    while (it.next()) |l| printed += rowsOf(l, w + 1);
    floor -|= printed - 1;

    zone.truncate(0);
    var cur = [2]usize{ 0, 0 };
    if (busy) {
        for ([_][]const u8{ p[done..], if (said_on) said.items() else "" }) |x| if (cellsOf(x) > 0) {
            rewrap.shown(&zone, x);
            zone.add(if (x[x.len - 1] == '\n') "\x1b[0m" else "\x1b[0m\n");
        };
        const open = zone.len > 0;
        cur = region(&zone, w, open, floor);
    } else if (done < p.len) {
        rewrap.shown(&zone, p[done..]);
        rewrap.printed(p[done..]);
    }

    var o = &frame_buf;
    o.truncate(0);
    o.add("\x1b[?2026h");
    if (done == 0 and live and std.mem.eql(u8, zone.items(), zone_was.items())) return;
    defer {
        zone_was.truncate(0);
        zone_was.add(zone.items());
    }
    const up = if (live) liveUp(w + 1) else 0;
    const skip = if (busy) (std.mem.count(u8, zone.items(), "\n") + 1) -| @max(h -| 1, 1) else 0;
    const same = busy and done == 0 and up > 0 and skip == 0 and std.meta.eql(zone_size, .{ h, w });
    const whole = same and !cutsFrames();
    const below = if (whole) std.mem.count(u8, zone_was.items(), "\n") -| live_cur else 0;
    if (below > 0) {
        for (0..below) |_| o.byte('\n');
        o.print("\x1b[{d}A", .{below});
    }
    const over_it = if (live and live_size[1] != w + 1 and !inTmux()) (if (look.cursor_row) |r| r -| up else 0) else 0;
    const laid = over_it > 0 and layOutAgain(o, up, over_it);
    if (laid) addPrinted(o, p[0..done]) else if (done > 0 or !busy) {
        liveTop(o, up, w + 1);
        if (live) clearDown(o, up);
        addPrinted(o, p[0..done]);
    } else liveTop(o, up, w + 1);
    if (live and done == 0 and !laid) keepScrolledOff(h, w + 1) else {
        scrolled_off = 0;
        live_over.truncate(0);
    }
    live = busy;
    if (busy) {
        o.add("\x1b[0m\x1b[?7l");
        var rows: usize = 0;
        it = std.mem.splitScalar(u8, zone.items(), '\n');
        var was = std.mem.splitScalar(u8, zone_was.items(), '\n');
        zone_size = if (skip == 0) .{ h, w } else .{ 0, 0 };
        var closed = true;
        var i: usize = 0;
        while (it.next()) |r| : (i += 1) {
            if (i < skip) continue;
            const old = if (same and !inTmux()) was.next() else null;
            if (rows > 0) o.add(if (whole and old != null) "\r\x1b[B" else "\r\n");
            const ends = std.mem.endsWith(u8, r, "0m");
            const own = ends or std.mem.indexOfScalar(u8, r, 0x1b) == null;
            if (!closed or !own or old == null or it.peek() == null or !std.mem.eql(u8, r, old.?)) {
                o.add("\x1b[K");
                o.add(r);
            }
            closed = ends or closed and own;
            rows += 1;
        }
        live_cur = @min(cur[0] -| skip, rows - 1);
        live_below = rows - 1 - live_cur;
        live_col = @min(cur[1], w);
        live_size = .{ h, w + 1 };
        cursor_at = null;
        look.cursor_row = null;
        it = std.mem.splitScalar(u8, zone.items(), '\n');
        for (0..skip) |_| _ = it.next();
        for (0..live_cur) |_| {
            const l = it.next() orelse break;
            live_over.add(l[0..clipCells(l, w + 1)]);
            live_over.byte('\n');
        }
        o.add("\x1b[J\x1b[?7h\r");
        if (inTmux()) {
            const foot = it.rest();
            const last = if (std.mem.lastIndexOfScalar(u8, foot, '\n')) |k| k + 1 else 0;
            overWraps(o, cellsOf(foot[last..]));
            stepsUp(o, foot[0..last], false);
        } else if (rows - 1 > live_cur) upBy(o, rows - 1 - live_cur);
        if (cur[1] > 0) o.print("\x1b[{d}C", .{@min(cur[1], w)});
        floor = rows;
    } else o.add(zone.items());
    const hide = question != null and !typing_question;
    if (cursor_hidden != hide) {
        cursor_hidden = hide;
        o.add(if (cursor_hidden) "\x1b[?25l" else "\x1b[?25h");
    }
    o.add("\x1b[?2026l");
    sys.show(sys.stdout, o.items());
    std.mem.copyForwards(u8, p[0 .. p.len - done], p[done..]);
    pending.truncate(if (busy) p.len - done else 0);
}

pub fn region(b: *Buf, w: usize, open: bool, rows: usize) [2]usize {
    const h: usize = sys.termRows() -| 1;
    const at = b.len;
    const lead_ = if (question) |q| q.form == .roomy else open or above == .open;
    if (lead_) b.byte('\n');
    const top = b.len;
    stage(b, w);
    if (b.len == top) b.truncate(at);
    const have = std.mem.count(u8, b.items(), "\n");
    var foot = Buf.init(1 << 18);
    defer foot.free();
    if (!over) stateLine(&foot, w);
    var col: usize = 0;
    const prompted = prompt_rows != null and (question == null or have + 3 <= h);
    has_prompt = prompted;
    if (prompted) {
        foot.byte('\n');
        col = prompt_rows.?(&foot, w);
    }
    const n = std.mem.count(u8, foot.items(), "\n") + 1;
    const gap_ = @intFromBool(h > 11 and have + n < h and (above != .blank or b.len > 0));
    const spare = @min(rows, h) -| (have + n + gap_);
    room_above = room_above and spare > 0;
    if (room_above) {
        var x = Buf.init(b.len + 16);
        defer x.free();
        x.add(b.items());
        b.truncate(0);
        for (0..spare) |_| b.byte('\n');
        b.add(x.items());
    }
    for (0..gap_ + if (room_above) 0 else spare) |_| b.byte('\n');
    const first = std.mem.count(u8, b.items(), "\n");
    b.add(foot.items());
    return .{ first + @intFromBool(prompted), col };
}

pub var call_rows = [2]usize{ 0, 0 };

fn stage(b: *Buf, w: usize) void {
    call_rows = .{ 0, 0 };
    if (question) |*q| return askBlock(b, q, w);
    if (retry) |*r| {
        ledger.row(b, .{ .mark = "!", .role = .you, .verb = "model", .text = r.why_b[0..r.why_n] }, w + 1);
        b.byte('\n');
    } else if (thinking) {
        thoughtRows(b, w);
    } else if (tool_on) {
        var mb: [32]u8 = undefined;
        var rb: [48]u8 = undefined;
        var r = callRow(&mb);
        r.mark = look.moving("►");
        r.role = .live;
        const ms = (sys.nowNs() -| tool_t0) / std.time.ns_per_ms;
        const p = &@import("tools.zig").running;
        if (p.on and ms >= 1000) {
            _ = p.text(sys.nowNs()); // the count goes with the rows
            r.result = &.{.{ .s = if (p.last == 0) "no output yet" else std.fmt.bufPrint(&rb, "{d} line{s} so far", .{ p.shown, if (p.shown == 1) "" else "s" }) catch "" }};
        }
        r.ms = ms;
        r.clock = true;
        const first = std.mem.count(u8, b.items(), "\n");
        ledger.row(b, r, w + 1);
        b.byte('\n');
        previewRows(b, w);
        call_rows = .{ first, std.mem.count(u8, b.items(), "\n") };
    } else if (form_n > 0) {
        var rb: [32]u8 = undefined;
        const kb = (form_bytes + 512) / 1024;
        const name = form_name[0..form_n];
        ledger.row(b, .{ .mark = look.moving("►"), .role = .live, .verb = if (std.mem.eql(u8, name, "bash")) "run" else name, .verb_role = .live, .text = "…", .text_role = .quiet, .result = if (kb > 0) &.{.{ .s = std.fmt.bufPrint(&rb, "{d} KB", .{kb}) catch "" }} else &.{} }, w + 1);
        b.byte('\n');
    }
    const h: usize = sys.termRows();
    _ = @import("dash.zig").kidRows(b, w, @min(@max(h / 4, 2), 12, h -| (std.mem.count(u8, b.items(), "\n") + 6)), "\n");
    panel(b, w);
}

pub var words_wanted = false;
fn stateLine(b: *Buf, w: usize) void {
    var l = Buf.init(4096);
    defer l.free();
    const now = sys.nowNs();
    var word: []const u8 = "WORKING";
    var role: look.Role = .live;
    var since = turn_t0;
    if (question) |*q| {
        word = "NEEDS YOU";
        role = .you;
        since = q.t0;
        if (q.hint.len > 0) l.print(" · {s}", .{q.hint});
    } else if (words_wanted) {
        word = "NEEDS YOU";
        role = .you;
        l.add(" · type, then Enter");
    } else if (retry) |*r| {
        word = "RETRYING";
        role = .you;
        l.print(" · try {d}", .{r.try_no});
        if (r.of) |of| l.print(" of {d}", .{of});
        if (r.until > now) l.print(" in {d}s{s}", .{ (r.until - now) / std.time.ns_per_s + 1, r.left_b[0..r.left_n] });
    } else {
        if (step_no > 0) l.print(" · step {d}", .{step_no});
        const hundreds = (thoughts.len -| thought_at) / 400; // about four bytes a token
        if (thinking) {
            if (think_view != .peek) l.add(" · thinking");
            if (hundreds > 0) l.print(" · ~{d}{s}{d}{s} tokens", .{ if (hundreds < 10) hundreds else hundreds / 10, if (hundreds < 10) "" else ".", if (hundreds < 10) 0 else hundreds % 10, if (hundreds < 10) "0" else "k" });
        }
        const p = &@import("tools.zig").running;
        if (p.on and p.last > 0 and now -| p.last >= 10 * std.time.ns_per_s) l.print(" · last output {d}s ago", .{(now - p.last) / std.time.ns_per_s});
        if (tbl.len > 0) l.print(" · table, {d} rows", .{std.mem.count(u8, tbl.items(), "\n") -| 2});
    }
    if (plan_hidden and plan.len > 0 and !own_command) {
        const c = planCounts();
        if (c[0] < c[1]) l.print(" · ☰ {d}/{d}", .{ c[0], c[1] });
    }
    var rb: [96]u8 = undefined;
    if (question == null) l.add(runLabel(&rb, " · ◆ ", subs, bgs));
    if (queued > 0) l.print(" · {d} queued", .{queued});
    if (held.len > 0) l.print(" · then {s}", .{held[0..fit.prefix(held, 40)]});
    const s = l.items();
    var tb: [16]u8 = undefined;
    const time = ledger.clock(&tb, (now -| (if (since == 0) tool_t0 else since)) / std.time.ns_per_s);
    ruled(b, @min(ledger.measure(w + 1), @as(usize, if (sys.termRows() > 8) 103 else 40)), word, role, true, if (s.len > 0) s[" · ".len..] else "", time);
}

fn ruledRoom(m: usize) usize {
    return m -| @as(usize, if (m < 24) 1 else 10);
}

fn ruledHead(word: []const u8, chip: bool) usize {
    return word.len + @as(usize, if (chip) 5 else 9);
}

fn ruled(b: *Buf, m: usize, word: []const u8, role: look.Role, chip: bool, about: []const u8, clock: []const u8) void {
    const time = if (m < 24) "" else clock;
    const most = ruledRoom(m);
    var l = Buf.init(4096);
    defer l.free();
    if (chip) l.print("  {s} {s} {s}", .{ look.chip(role), word, reset() }) else l.print("   {s}── {s}{s}", .{ sty(.faint), styBold(role), word });
    l.print("{s}{s}{s}", .{ sty(.quiet), if (about.len > 0) (if (chip) " " else " · ") else "", about });
    l.truncate(clipCells(l.items(), most));
    b.add(l.items());
    var col = cellsOf(l.items()) + 1;
    b.print(" {s}", .{sty(.faint)});
    while (col + 7 < m) : (col += 1) b.add("─");
    b.add(sty(.quiet));
    if (time.len > 0) while (col + time.len < m) : (col += 1) b.byte(' ');
    b.print("{s}{s}", .{ time, reset() });
}

const Retry = struct { why_b: [160]u8 = undefined, why_n: usize = 0, try_no: usize, of: ?usize, until: u64, t0: u64, dropped: bool, left_b: [64]u8 = undefined, left_n: usize = 0 };
var retry: ?Retry = null;

pub fn retrying(why: []const u8, no: usize, of: ?usize, ms: u64, left: []const u8) void {
    const some = started;
    closeMessage();
    const seen = some and !said_on;
    settleSaid(.dropped);
    var r = Retry{ .try_no = no, .of = of, .until = sys.nowNs() + ms * std.time.ns_per_ms, .t0 = if (retry) |x| x.t0 else sys.nowNs(), .dropped = seen or if (retry) |x| x.dropped else false };
    const t = cut(why, r.why_b.len);
    @memcpy(r.why_b[0..t.len], t);
    r.why_n = t.len;
    r.left_n = @min(left.len, r.left_b.len);
    @memcpy(r.left_b[0..r.left_n], left[0..r.left_n]);
    retry = r;
    flush();
}

pub fn retryOver(ok: ?bool) void {
    const r = retry orelse return;
    retry = null;
    const good = ok orelse return;
    var b: [96]u8 = undefined;
    sep(.row);
    const res = if (good) std.fmt.bufPrint(&b, "answered on try {d}{s}", .{ r.try_no, if (r.dropped) ", the reply above is dropped" else "" }) else std.fmt.bufPrint(&b, "{d} tries failed", .{r.try_no});
    printRow(.{ .mark = "!", .role = .you, .verb = "model", .text = r.why_b[0..r.why_n], .result = &.{.{ .s = res catch "" }}, .ms = (sys.nowNs() - r.t0) / std.time.ns_per_ms });
}

var said = Buf.init(1 << 20);
var said_on = false;
var said_end = false;
var said_above: Entry = .blank;

fn settleSaid(as: enum { answer, remark, dropped }) void {
    if (!said_on) return;
    stash(sys.stdout);
    said_on = false;
    const whole = said_end;
    said_end = false;
    if (as == .answer) return if (!screen.on) route(sys.stdout, said.items());
    if (screen.on) screen.cutTo(screen.line_that_moves_with_the_text);
    above = said_above;
    if (as == .dropped) return;
    sep(.open);
    remark = true;
    blank_owed = false;
    reply_text = .{};
    plainMd(reply.items());
    if (whole) closeMessage();
}
var remark = false;

/// Display columns of a row: escape sequences take none, a wide character two.
pub fn cellsOf(s: []const u8) usize {
    var c: usize = 0;
    var i: usize = 0;
    while (i < s.len) i += step(s, i, &c);
    return c;
}
pub fn hasWideCell(s: []const u8) bool {
    var i: usize = 0;
    var c: usize = 0;
    while (i < s.len) {
        const before = c;
        i += step(s, i, &c);
        if (c > before + 1) return true;
    }
    return false;
}

/// The bytes of `s` that fit in `max` columns, cut between characters and outside escape sequences.
pub fn clipCells(s: []const u8, max: usize) usize {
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
var plan = Buf.init(1 << 20);
pub var plan_hidden = false; // Ctrl-T: the checklist folds into a count on the timer line

/// Items finished (done or skipped) and in all.
fn planCounts() [2]usize {
    const c = progress.counts(plan.items());
    return .{ c.finished, c.all };
}
const progress = @import("progress.zig");

var doing_since: u64 = 0;
var plan_live = false;
var plan_moved = false;
fn doingItem() []const u8 {
    return if (progress.current(plan.items())) |c| c.text else "";
}

/// The agent tool's subagents running now (the TUI counts their status files while a turn runs).
pub var subs: usize = 0;

pub var bgs: usize = 0; // background agents of this folder running or waiting now

/// `start`, then what runs in the background, shell jobs counted here; "" when nothing does.
pub fn runLabel(b: []u8, start: []const u8, n_subs: usize, n_agents: usize) []const u8 {
    var n: usize = 0;
    for ([_]usize{ n_subs, n_agents, @import("tools.zig").shellJobs() }, [_][]const u8{ "subagent", "agent", "job" }) |k, what| if (k > 0) {
        n += (std.fmt.bufPrint(b[n..], "{s}{d} {s}{s}", .{ if (n == 0) start else ", ", k, what, if (k == 1) "" else "s" }) catch return b[0..0]).len;
    };
    if (n > 0) n += (std.fmt.bufPrint(b[n..], " running · ←", .{}) catch return b[0..0]).len;
    return b[0..n];
}

/// Ctrl-T. Returns the new state (true: shown).
pub fn togglePlan() bool {
    plan_hidden = !plan_hidden;
    draft_changed = true; // redraw the live area now
    return !plan_hidden;
}

/// The whole checklist, on request (Ctrl-T at the prompt). False when there is none.
pub fn showPlan() bool {
    if (plan.len == 0) return false;
    plan_asked = true;
    defer plan_asked = false;
    checklist();
    return true;
}

var plan_asked = false;

/// Forget the checklist (a new conversation).
pub fn clearPlan() void {
    plan.reset();
    plan_live = false;
    plan_moved = false;
}

fn setPlan(text: []const u8) void {
    var new = Buf.init(plan.cap);
    defer new.free();
    progress.list(&new, text[@import("tools.zig").todo_marker.len..]);
    if (!plan_live or !progress.sameStep(plan.items(), new.items())) doing_since = sys.nowNs();
    plan_live = true;
    plan_moved = plan_moved or !std.mem.eql(u8, plan.items(), new.items());
    plan.reset();
    plan.add(new.items());
}

/// The whole checklist after a todo call: ✓ done, ▸ in progress, ○ to do, – skipped.
fn checklist() void {
    if (plan.len == 0) {
        sep(.row);
        printRow(.{ .verb = "plan", .text = "cleared", .text_role = .quiet });
        return flush();
    }
    const c = planCounts();
    var b: [48]u8 = undefined;
    const whole = plan_asked or (inFull() and !plan_hidden);
    sep(if (whole) .open else .row);
    printRow(.{ .mark = if (c[0] == c[1]) "✓" else "·", .role = if (c[0] == c[1]) .ok else .quiet, .verb = "plan", .verb_role = .live, .text = doingItem(), .text_role = .quiet, .result = &.{.{ .s = std.fmt.bufPrint(&b, "{d} of {d} done{s}", .{ c[0], c[1], if (plan_hidden and !whole) " · Ctrl-T" else "" }) catch "" }} });
    if (!whole) return flush();
    var it = std.mem.splitScalar(u8, plan.items(), '\n');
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

fn panel(b: *Buf, w: usize) void {
    if (plan.len == 0 or !color or oneshot or plan_hidden or own_command) return;
    const c = planCounts();
    const open = c[1] - c[0];
    if (open == 0) return;
    const h: usize = sys.termRows();
    const room = h -| (8 + std.mem.count(u8, b.items(), "\n"));
    const max_open = @min(std.math.clamp(h / 6, 4, 10), room);
    if (max_open == 0) return;
    if (c[1] > 1 and room > @min(open, max_open)) planBar(b, c, w);
    var shown: usize = 0;
    var timed = false;
    var it = std.mem.splitScalar(u8, plan.items(), '\n');
    while (it.next()) |l| {
        const i = progress.itemOf(l) orelse continue;
        if (i == .done or i == .skipped) continue;
        if (shown == max_open) {
            b.print("       {s}… {d} more{s}\n", .{ sty(.quiet), open - shown, reset() });
            break;
        }
        var tb: [16]u8 = undefined;
        const first_doing = i == .doing and !timed;
        timed = timed or first_doing;
        const time: ?[]const u8 = if (first_doing and plan_live) ledger.clock(&tb, (sys.nowNs() -| doing_since) / std.time.ns_per_s) else null;
        progress.row(b, if (i != .doing) "○" else if (plan_live) look.moving("►") else "►", i, l[4..], time, w, true);
        b.byte('\n');
        shown += 1;
    }
}

fn planBar(b: *Buf, c: [2]usize, w: usize) void {
    var items: [64]progress.Item = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, plan.items(), '\n');
    while (it.next()) |l| if (progress.itemOf(l)) |i| {
        if (n == items.len) break;
        items[n] = i;
        n += 1;
    };
    var cb: [48]u8 = undefined;
    const count = std.fmt.bufPrint(&cb, "{d} of {d} done", .{ c[0], c[1] }) catch "";
    if (w < ledger.quote + count.len) return;
    b.add("     ");
    const cols = @min(w, ledger.near) -| (ledger.quote + 2 + count.len);
    if (cols >= 8) {
        progress.bar(b, items[0..n], cols, true);
        b.add("  ");
    }
    b.print("{s}{s}{s}\n", .{ sty(.quiet), count, reset() });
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
    if (think_view == .full and !bol) put("\n");
    bol = true;
    think_text = .{};
    row_id = keepThought(ms);
    defer endRows();
    const shows = (ms >= 1000 or think_view == .full) and !(view == .compact and think_view == .off);
    if (foldsSteps() and !shows) {
        var b = Buf.init(64 << 10);
        defer b.free();
        ledger.row(&b, thoughtRow(ms, false), sys.termCols());
        if (row_id != 0 and !steps.add(.{ .kind = .thought, .id = row_id, .row = b.items(), .ms = ms, .printed = false })) closeSteps();
    }
    if (view == .compact and think_view == .off) return; // the timer line showed that it thinks
    if (ms < 1000 and think_view != .full) return;
    const hint = think_view != .full and !thought_hinted and !think_chosen;
    thought_hinted = thought_hinted or hint;
    if (foldsSteps() and think_view != .full) return printStep(thoughtRow(ms, hint), .thought, 0, 0);
    if (think_view != .full) sep(.row);
    printRow(thoughtRow(ms, hint));
}

fn thoughtRow(ms: u64, hint: bool) ledger.Row {
    const text = if (think_view == .peek or foldsSteps()) gist.newest() else "";
    return .{ .verb = "thought", .text = text, .text_role = .quiet, .italic = true, .result = if (hint) &.{.{ .s = "Ctrl-O shows more" }} else &.{}, .ms = ms, .color = color };
}

fn printStep(r: ledger.Row, kind: steps.Kind, plus: usize, minus: usize) void {
    stepsApart(.row);
    printRow(r);
    const step_ = steps.Step{ .kind = kind, .id = row_id, .row = row_buf.items(), .ms = r.ms orelse 0, .plus = plus, .minus = minus };
    if (steps.add(step_)) return;
    steps.reset();
}

pub var started = false; // has this message printed any text yet

// The newest assistant text and tool output, kept for /copy and /expand.
pub var reply = Buf.init(4 << 20);
pub var texts: usize = 0;

fn KeptUpTo(comptime most: usize) type {
    return struct {
        const Kept = @This();
        const Item = struct { no: usize, end: usize };
        text: Buf = Buf.init(4 << 20),
        at: [most]Item = undefined,
        n: usize = 0,

        fn add(k: *Kept, s: []const u8, no: usize) void {
            while (k.n > 0 and (k.n == k.at.len or k.text.len + s.len > k.text.cap)) {
                const h = (k.n + 1) / 2;
                const from = k.at[h - 1].end;
                const all = k.text.items();
                std.mem.copyForwards(u8, all[0 .. all.len - from], all[from..]);
                k.text.truncate(all.len - from);
                for (k.at[h..k.n], 0..) |x, i| k.at[i] = .{ .no = x.no, .end = x.end - from };
                k.n -= h;
            }
            k.text.add(s);
            k.at[k.n] = .{ .no = no, .end = k.text.len };
            k.n += 1;
        }

        fn find(k: *const Kept, no: usize) ?usize {
            var i = k.n;
            while (i > 0) {
                i -= 1;
                if (k.at[i].no == no) return i;
            }
            return null;
        }

        fn get(k: *const Kept, i: usize) []const u8 {
            return k.text.items()[if (i == 0) 0 else k.at[i - 1].end..k.at[i].end];
        }
    };
}
var long_prompts: KeptUpTo(screen.max_folds) = .{};

const calls_kept = @import("calls.zig");

fn keepThought(ms: u64) u32 {
    const all = std.mem.trimEnd(u8, thoughts.items()[thought_at..], " \t\r\n");
    if (all.len == 0) return 0;
    var b = Buf.init(2 * calls_kept.thought_cap);
    defer b.free();
    b.add(cut(all, calls_kept.thought_cap));
    if (redact.on) b.truncate(redact.scan(b.items()).len);
    const own = b.len;
    if (all.len > calls_kept.thought_cap) b.print("\n[the first {d} KB of {d}; /think last prints all of it until the next turn]", .{ calls_kept.thought_cap >> 10, all.len >> 10 });
    const id = calls_kept.nextId();
    _ = calls_kept.add(.{ .id = id, .name = .of("thought"), .verb = .of("thought"), .mark = .of("·"), .ms = ms, .thought = true, .output = b.items(), .own = .{ 0, own } }, false);
    return id;
}

pub fn keepPrompt(text: []const u8) void {
    _ = calls_kept.add(.{ .output = text }, false);
}

fn keepCall(r: ledger.Row, text: []const u8, body: []const u8, ok: bool, cut_: bool) usize {
    const from = if (body.len == 0) 0 else @intFromPtr(body.ptr) - @intFromPtr(text.ptr);
    var c = calls_kept.Call{
        .id = tool_id,
        .name = .of(if (tool_mine) "!" else tool_name[0..tool_name_n]),
        .verb = .of(r.verb),
        .mark = .of(r.mark),
        .role = r.role,
        .ms = r.ms orelse 0,
        .ok = ok,
        .answer = ok and !tool_mine and std.mem.eql(u8, tool_name[0..tool_name_n], "agent"),
        .cut_diff = if (cut_) cut_diff.items() else "",
        .input = tool_input.items(),
        .diff = whole_diff.items(),
        .output = text,
        .own = .{ from, from + body.len },
    };
    for (r.result) |x| c.result.add(x.s);
    return calls_kept.add(c, cut_);
}

pub fn runningCall() ?calls_kept.Call {
    if (!tool_on) return null;
    var mb: [32]u8 = undefined;
    const r = callRow(&mb);
    const p = &@import("tools.zig").running;
    const now = sys.nowNs();
    var c = calls_kept.Call{
        .id = tool_id,
        .name = .of(if (tool_mine) "!" else tool_name[0..tool_name_n]),
        .verb = .of(r.verb),
        .mark = .of("►"),
        .role = .live,
        .ms = (now -| tool_t0) / std.time.ns_per_ms,
        .input = tool_input.items(),
        .output = if (p.on and p.last != 0) p.text(now) else "",
    };
    c.own = .{ 0, c.output.len };
    return c;
}

pub fn content(s0: []const u8) void {
    if (aside) return;
    // Models often open with blank lines; drop them so replies start flush.
    const s = if (started) s0 else std.mem.trimStart(u8, s0, " \t\r\n");
    if (s.len == 0) return;
    const first = !started;
    if (sink) |k| k.text(s, first);
    if (first) {
        texts += 1;
        reply.reset();
        if (hold_text) held_text.reset() else textStarts();
    }
    reply.add(s);
    started = true;
    retryOver(true);
    endThinking();
    if (first and !oneshot) {
        if (said_on) settleSaid(.answer);
        closeSteps();
        said_above = above;
        if (color and busy and capture == null) {
            stash(sys.stdout);
            said_on = true;
            said.truncate(0);
            screen.line_that_moves_with_the_text = screen.lineCount() -| 1;
        }
        sep(.open);
        answer = true;
        remark = false;
    }
    if (oneshot) {
        // On a terminal the reply is filtered as the TUI filters it, so text from a file the model
        // read cannot drive the terminal (OSC 52, titles); a pipe or a file gets the bytes as sent.
        if (!quiet and !json_out) {
            if (hold_text) held_text.add(s) else textOut(s);
        }
        bol = s[s.len - 1] == '\n';
        return;
    }
    plainMd(s);
    paint();
}

var unsent_text = Buf.init(32 << 20);
var stdout_mid_line = false;
pub var hold_text = false;
var held_text = Buf.init(32 << 20);

fn textStarts() void {
    sys.unsent_before = sys.unsent orelse sys.unsent_before;
    unsent_text.reset();
    if (stdout_mid_line) unsent_text.byte('\n');
}

fn textOut(s: []const u8) void {
    if (stdoutTty()) writeSafe(sys.stdout, s) else answerPart(s);
}

pub fn dropHeld() void {
    if (held_text.len > 0) texts -= 1;
    held_text.reset();
}

pub fn freeText(to: enum { stdout, stderr }) bool {
    hold_text = false;
    if (held_text.len == 0) return false;
    reply_text = .{};
    if (to == .stdout) {
        textStarts();
        textOut(held_text.items());
        if (unsent_text.len > 0) answerPart("");
    } else {
        writeSafe(sys.stderr, held_text.items());
        texts -= 1;
    }
    reply_text = .{};
    held_text.reset();
    return true;
}

fn answerPart(s: []const u8) void {
    const waits = unsent_text.len > 0;
    if (waits) unsent_text.add(s);
    const text = if (waits) unsent_text.items() else s;
    const n = sys.answer(text);
    if (n > 0) stdout_mid_line = text[n - 1] != '\n';
    if (!waits) return unsent_text.add(text[n..]);
    std.mem.copyForwards(u8, unsent_text.items(), text[n..]);
    unsent_text.truncate(text.len - n);
}

fn plainMd(s: []const u8) void {
    if (s.len == 0) return;
    var o: [5]u8 = undefined;
    if (!color) {
        for (s) |c| put(reply_text.next(c, &o));
        bol = s[s.len - 1] == '\n';
    } else {
        // Text from the model (or a file it read) is never a terminal command: ESC, other C0 bytes
        // and C1 controls (U+0080-U+009F, which some terminals read as CSI/OSC) are dropped. OSC 52
        // could write the clipboard or, with a permissive terminal, read it back into the prompt.
        for (s) |c0| for (reply_text.next(c0, &o)) |c| md(c);
    }
}
var reply_text: fit.Stream = .{};

/// put() for text the model or a tool produced: control bytes (except newline and tab), DEL and
/// C1 controls are left out, so a README or a command's output cannot drive the terminal.
fn putSafe(s: []const u8) void {
    var x: fit.Stream = .{};
    var o: [5]u8 = undefined;
    for (s) |c| put(x.next(c, &o));
    put(x.end());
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
pub fn stdoutTty() bool {
    if (stdout_tty == null) stdout_tty = sys.isatty(sys.stdout);
    return stdout_tty.?;
}

/// sys.writeAll for model text: what putSafe leaves out (control bytes but newline and tab, DEL,
/// C1 controls, also split across pieces) is left out here too.
fn writeSafe(fd: sys.fd_t, s: []const u8) void {
    var b: [512]u8 = undefined;
    var n: usize = 0;
    var o: [5]u8 = undefined;
    for (s) |c| {
        const x = reply_text.next(c, &o);
        @memcpy(b[n .. n + x.len], x);
        n += x.len;
        if (n + o.len > b.len) {
            sys.writeAll(fd, b[0..n]) catch {};
            n = 0;
        }
    }
    sys.writeAll(fd, b[0..n]) catch {};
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

test "bytes that are no UTF-8 print as ?, from a reply in any pieces, a thought and an output" {
    color = true;
    defer color = false;
    const in = "a \xffb \xc2\xc2\x9b2J \x9b31m \xe6\xbc| c\xf0\x9f\x98\x80\xe6";
    const want = "a ?b ?2J ?31m ?| c\u{1f600}";
    above = .blank;
    defer above = .blank;
    try tt.expectEqualStrings(" ● " ++ want ++ "\n", try stripSgr(try render(mdAll, .{in})));
    think_text = .{};
    try tt.expectEqualStrings("   " ++ want, try stripSgr(try render(printThought, .{in})));
    think_text = .{};
    bol = true;
    try tt.expectEqualStrings(want ++ "?", try render(putSafe, .{in}));
    color = false;
    above = .blank;
    try tt.expectEqualStrings(want ++ "\n", try render(mdAll, .{in}));
    var g = Gist{};
    g.feed("\x80" ** 700 ++ in ++ " and so on to the end.\n");
    try tt.expect(g.step(1));
    try tt.expect(std.unicode.utf8ValidateSlice(g.said[0].b[0..g.said[0].n]));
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
var fence_bare = false;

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
var answer = false;

fn cellWidth(c: []const u8) usize {
    var n = cellsOf(c);
    for (c) |b| n -= @intFromBool(b == '`' or b == '*');
    return n;
}

fn isRule(cell: []const u8) bool {
    const t = std.mem.trim(u8, cell, " :");
    return t.len > 0 and std.mem.allEqual(u8, t, '-');
}

fn isRuleRow(line: []const u8, no: usize) bool {
    if (no > 1 or line.len == 0) return false;
    var cells = std.mem.splitScalar(u8, std.mem.trim(u8, std.mem.trim(u8, line, " "), "|"), '|');
    while (cells.next()) |c| if (!isRule(c)) return false;
    return true;
}

fn flushTable() void {
    if (tbl.len == 0) return;
    defer tbl.reset();
    if (tbl.len > source.most - 64 or !color or oneshot) return tableRows(tbl.items());
    var p = source.Pack.of(.table);
    defer p.free();
    p.str(tbl.items());
    putSource(&p);
}

fn tableRows(text: []const u8) void {
    var widths: [16]usize = .{0} ** 16;
    var right: [16]bool = .{false} ** 16;
    var ncols: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    var no: usize = 0;
    while (it.next()) |line| : (no += 1) {
        var cells = std.mem.splitScalar(u8, std.mem.trim(u8, std.mem.trim(u8, line, " "), "|"), '|');
        var k: usize = 0;
        const rule = isRuleRow(line, no);
        while (cells.next()) |c| : (k += 1) {
            if (k == widths.len) return rawTable(text);
            if (rule) right[k] = std.mem.endsWith(u8, std.mem.trim(u8, c, " "), "-:") and std.mem.trim(u8, c, " ")[0] != ':';
            if (!rule) widths[k] = @max(widths[k], cellWidth(std.mem.trim(u8, c, " ")));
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
    no = 0;
    while (it.next()) |line| : (no += 1) {
        if (line.len == 0 or isRuleRow(line, no)) continue;
        var cells = std.mem.splitScalar(u8, std.mem.trim(u8, std.mem.trim(u8, line, " "), "|"), '|');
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
    var no: usize = 0;
    while (it.next()) |line| : (no += 1) {
        if (line.len == 0 or isRuleRow(line, no)) continue;
        var cells = std.mem.splitScalar(u8, std.mem.trim(u8, std.mem.trim(u8, line, " "), "|"), '|');
        var k: usize = 0;
        while (cells.next()) |c0| : (k += 1) {
            if (k == ncols) break;
            const c = std.mem.trim(u8, c0, " ");
            if (row == 0) {
                head[k] = c;
                continue;
            }
            if (k == 0) {
                prose("   ");
                put(styBold(.strong));
                plainCell(c);
                put(reset());
                put("\n");
            } else {
                prose("     ");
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
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |l| {
        prose("   ");
        put(l);
        put("\n");
    }
}

fn prose(indent: []const u8) void {
    if (!color) return;
    if (screen.on) put(screen.prose_mark) else startProse(.{ .indent = indent.len, .full = false });
    put(indent);
}

fn lineStart() void {
    payBlank();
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

fn restyled() []const u8 {
    return if (!color) "" else look.on(if (heading) .live else if (remark) .text else .strong, .none, .{ .bold = heading or bold });
}

var prose_as: rewrap.Prose = undefined;
fn proseResized(cols: usize) void {
    if (prose_line.on) prose_line.resize(prose_as.width(cols), cols);
}

fn startProse(as: rewrap.Prose) void {
    const S = struct {
        var bar: [96]u8 = undefined;
    };
    const cols = sys.termCols();
    var p = as;
    p.w = p.width(cols);
    var b: [80]u8 = undefined;
    emit(rewrap.proseMark(&b, p));
    prose_as = p;
    prose_line.start(p.w, cols, p.bar(&S.bar));
}

fn putLines(s: []const u8, role: look.Role, mark: ?[]const u8) void {
    var it = std.mem.splitScalar(u8, s, '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) put("\n");
        if (color and !oneshot) {
            if (screen.on) put(screen.prose_mark) else startProse(.{ .indent = 3, .full = true });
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

var blank_owed = false;
fn payBlank() void {
    if (blank_owed) put("\n");
    blank_owed = false;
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
        if (c != '\n' and (cbuf.len < cbuf.cap - 4 or c & 0xC0 == 0x80 and cbuf.len < cbuf.cap)) return cbuf.byte(c);
        flushCode();
        if (c == '\n') return;
        cline = true;
        bol = false;
        lead = false;
        cbuf.truncate(0);
        return cbuf.byte(c);
    }
    if (c == '\n') {
        const hp = std.mem.trimStart(u8, pend[0..pend_n], " ");
        if (lead and hp.len >= 3 and (hp[0] == '-' or hp[0] == '*' or hp[0] == '_') and std.mem.allEqual(u8, hp, hp[0])) {
            pend_n = 0; // a rule: ---, ***, ___
            payBlank();
            var p = source.Pack.of(.rule);
            defer p.free();
            putSource(&p);
            endLine();
            bol = true;
            lead = true;
            return;
        } else if (lead and !fence and !fence_bare and hp.len == 0) {
            pend_n = 0;
            blank_owed = true;
            return;
        } else if (lead) flushPend();
        endLine();
        if (!fence_bare) put("\n") else if (fence) {
            const w = std.mem.trim(u8, info[0..info_n], " {.}");
            code_lang = lex.langOf(w[0 .. std.mem.indexOfAny(u8, w, " ,:") orelse w.len]);
        }
        fence_bare = false;
        bol = true;
        lead = true;
        return;
    }
    if (fence_bare) {
        if (c != '`' and info_n < info.len) {
            info[info_n] = c;
            info_n += 1;
        }
        return;
    }
    if (c != ' ') payBlank();
    if (c != ' ' or !lead) bol = false;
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
        .fence => {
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

const lex = @import("lex.zig");
var cline = false;
var cbuf = Buf.init(64 << 10);
var code_lang = lex.Lang{};
var code_state = lex.State{};
var info: [24]u8 = undefined;
var info_n: usize = 0;

fn flushCode() void {
    if (!cline) return;
    cline = false;
    bol = true;
    lead = true;
    const line = cbuf.items();
    const terminal_wraps = screen.on;
    const room = @max(@as(usize, sys.termCols()) -| 6, 8);
    const hang = codeHang(line, room);
    var colors = difft.Paint{ .st = code_state };
    row_buf.truncate(0);
    row_buf.add(" " ** ledger.quote);
    _ = difft.code(&row_buf, line, 0, line.len, std.math.maxInt(usize), code_lang, &colors, .text, .none, null, false, color);
    row_buf.add(reset());
    if (terminal_wraps) {
        put(row_buf.items());
        put("\n");
    } else {
        var pad = Buf.init(ledger.quote + hang);
        defer pad.free();
        for (0..ledger.quote + hang) |_| pad.byte(' ');
        var p = (source.Line{ .text = row_buf.items(), .lead = pad.items(), .head = ledger.quote, .few = false }).pack();
        defer p.free();
        putSource(&p);
    }
    lex.skip(line, code_lang, &code_state);
}

fn codeHang(line: []const u8, room: usize) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) : (i += 1) n += if (line[i] == ' ') 1 else 8 - n % 8;
    const w = line[i .. std.mem.indexOfScalarPos(u8, line, i, ' ') orelse line.len];
    const further = if (code_lang.known) 2 else if (@import("wrap.zig").marker(w) == .item) cellsOf(w) + 1 else 0;
    return if ((n + further) * 2 < room) n + further else @min(further, 2);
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

var em: [160]u8 = undefined;
var em_n: usize = 0;
var em_ends = false;
var last_c: u8 = ' ';
var star_in_word = false;

fn wordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

fn emChar(c: u8) bool {
    if (em_ends) {
        if (c != '*' and !wordByte(c)) {
            flushEm();
            return false;
        }
        em_ends = false;
        em_n -= 1;
        flushEm();
        star = true;
        star_in_word = true;
        return false;
    }
    if (em_n == em.len or c == '`' or c == '[' or c == '\n' or (c == '*' and last_c == ' ')) {
        flushEm();
        return false;
    }
    em[em_n] = c;
    em_n += 1;
    em_ends = c == '*';
    last_c = c;
    return true;
}

fn flushEm() void {
    const n = em_n;
    em_n = 0;
    if (!em_ends) return put(em[0..n]);
    em_ends = false;
    put(if (color) look.on(if (heading) .live else if (remark) .text else .strong, .none, .{ .bold = heading or bold, .italic = true }) else "\x1b[3m");
    put(em[1 .. n - 1]);
    put(if (color) restyled() else "\x1b[23m");
}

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
        if (c != ' ' and c != '\t') return true;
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
    if (em_n > 0 and emChar(c)) return;
    defer last_c = c;
    if (link_n > 0) {
        if (linkChar(c)) return;
        flushLink();
        if (c == '\n') return;
    }
    if (c == '[' and !fence and !code) {
        if (star) put("*");
        star = false;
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
        } else {
            star = true;
            star_in_word = wordByte(last_c);
        }
        return;
    }
    if (star) {
        star = false;
        if (wordByte(c) and !star_in_word) {
            em[0..2].* = .{ '*', c };
            em_n = 2;
            return;
        }
        put("*");
    }
    put(&[_]u8{c});
}

fn endLine() void {
    if (link_n > 0) flushLink();
    if (em_n > 0) flushEm();
    last_c = ' ';
    if (star) put("*");
    star = false;
    if (!lead and !fence) put(reset());
    heading = false;
    bold = false;
    code = false;
}

pub fn forming(name: []const u8, bytes: usize) void {
    if (!color or oneshot or aside) return;
    retryOver(true);
    if (thinking) endThinking();
    if (said_on) {
        breakLine();
        settleSaid(.remark);
    }
    if (!bol) put("\n");
    bol = true;
    const n = @min(name.len, form_name.len);
    @memcpy(form_name[0..n], name[0..n]);
    form_n = n;
    form_bytes = bytes;
    paint();
}
var form_name: [32]u8 = undefined;
var form_n: usize = 0;
var form_bytes: usize = 0;

/// End of an assistant message: close any open line and color.
pub fn endMessage() void {
    closeMessage();
    if (zoned()) later();
}
fn begin() void {
    closeMessage();
    settleSaid(.answer);
}
fn closeMessage() void {
    if (said_on) said_end = true;
    started = false;
    form_n = 0;
    blank_owed = false;
    endThinking();
    closeText();
    if (!bol) {
        if (oneshot) {
            if (!quiet and !json_out) if (hold_text) held_text.byte('\n') else answerPart("\n");
        } else put("\n");
        bol = true;
    }
    if (unsent_text.len > 0) answerPart("");
    stash(if (oneshot) sys.stderr else sys.stdout);
}
fn closeText() void {
    if (tline) {
        tbl.byte('\n');
        tline = false;
    }
    flushTable();
    flushCode();
    if (lead and pend_n > 0) flushPend();
    endLine();
    lead = true;
    if (fence) {
        fence = false;
        put(reset());
    }
    if (fence_bare) bol = true;
    fence_bare = false;
    answer = false;
    reply_text = .{};
}

var tool_name: [48]u8 = undefined;
var tool_name_n: usize = 0;
var tool_text = Buf.init(1 << 20);
var tool_input = Buf.init(1 << 20);
pub var tool_id: u32 = 0;
var row_id: u32 = 0;
var tool_on = false;
pub var backgrounded = false;
var tool_back = false;
var tool_mine = false;
var tool_t0: u64 = 0;
var calls: usize = 0;
var turn_plus: usize = 0;
var turn_minus: usize = 0;

pub fn userTool(command: []const u8) void {
    tool("!", command);
    tool_mine = true;
}

pub fn tool(name: []const u8, text: []const u8) void {
    tool_mine = false;
    tool_back = backgrounded;
    backgrounded = false;
    var sb: [160]u8 = undefined;
    const summary = sb[0..cut(text, sb.len).len];
    for (sb[0..summary.len], text[0..summary.len]) |*o, c| o.* = if (c == '\n') ' ' else c;
    @import("agents.zig").activity(name, summary);
    closeMessage();
    settleSaid(.remark);
    if (oneshot) {
        const w = @as(usize, sys.termCols()) -| (name.len + 4);
        print("{s}▸ {s}{s} ", .{ accent(), fit.row(name, tool_name.len), reset() });
        const sm = cut(summary, w);
        putSafe(sm); // the summary is the model's command or path
        put(if (sm.len < summary.len) "…" else "");
        put("\n");
        return flush();
    }
    if (sink) |k| k.call(name, text);
    tool_name_n = @min(name.len, tool_name.len);
    @memcpy(tool_name[0..tool_name_n], name[0..tool_name_n]);
    tool_text.truncate(0);
    tool_text.add(text);
    if (redact.on) tool_text.truncate(redact.scan(tool_text.items()).len);
    toolInput(text);
    tool_id = calls_kept.nextId();
    tool_on = true;
    dropChange();
    tool_t0 = sys.nowNs();
    liveStart();
    paint();
}
const redact = @import("redact.zig");

pub fn toolInput(text: []const u8) void {
    if (oneshot) return;
    if (sink) |k| k.input(text);
    tool_input.truncate(0);
    tool_input.add(text);
    if (redact.on) tool_input.truncate(redact.scan(tool_input.items()).len);
}

fn inBack() bool {
    return tool_back and std.mem.startsWith(u8, tool_text.items(), "&");
}

fn callRow(b: []u8) ledger.Row {
    const name = tool_name[0..tool_name_n];
    var r = rowOf(name, tool_text.items(), b);
    if (tool_mine) {
        r.verb = "you ran";
    } else if (@import("tools.zig").verdict.status == .unknown) {
        r.verb = "call";
        r.text = name;
    }
    if (inBack()) r.text = r.text[1..];
    return r;
}

fn rowOf(name: []const u8, text: []const u8, b: []u8) ledger.Row {
    const f = ledger.firstLine(text);
    var r = ledger.Row{ .verb = name, .verb_role = .live, .text = f[0], .text_role = .code };
    if (f[1] > 0) r.more = std.fmt.bufPrint(b, "and {d} more line{s}", .{ f[1], if (f[1] == 1) "" else "s" }) catch "";
    if (std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit")) {
        if (std.mem.endsWith(u8, r.text, ")")) if (std.mem.lastIndexOf(u8, r.text, " (")) |i| {
            r.text = r.text[0..i];
        };
    } else if (std.mem.eql(u8, name, "bash")) {
        r.verb = if (ledger.isSearch(r.text) and f[1] == 0) "search" else "run";
    } else if (std.mem.eql(u8, name, "todo")) {
        r.verb = "plan";
    } else if (std.mem.eql(u8, name, "propose_plan")) {
        r.verb = "propose";
    } else if (std.mem.eql(u8, name, "question")) {
        r.verb = "ask";
    } else if (std.mem.indexOf(u8, name, "__")) |i| r.verb = name[0..i];
    return r;
}

pub const Past = struct {
    name: []const u8,
    text: []const u8,
    state: enum { open, ok, bad, no } = .open,
    exit: usize = 0,
    ms: ?u64 = null,
    times: usize = 1,
};

pub fn pastCall(b: *Buf, p: Past, cols: usize) void {
    var mb: [32]u8 = undefined;
    var eb: [32]u8 = undefined;
    var tb: [32]u8 = undefined;
    var r = rowOf(p.name, p.text, &mb);
    var res: [2]ledger.Part = undefined;
    var n: usize = 0;
    const none = p.state == .bad and p.exit == 1 and std.mem.eql(u8, r.verb, "search");
    r.mark, r.role = switch (p.state) {
        .open => .{ "▸", .quiet },
        .ok => .{ "✓", .ok },
        .bad => if (none) .{ "✓", .ok } else .{ "✗", .bad },
        .no => .{ "■", .you },
    };
    if (p.state == .no) {
        res[n] = .{ .s = "not run", .role = .you };
        n += 1;
    } else if (p.exit != 0) {
        res[n] = .{ .s = if (none) "no matches" else std.fmt.bufPrint(&eb, "exit {d}", .{p.exit}) catch "", .role = if (none) .quiet else .bad };
        n += 1;
    }
    if (p.times > 1) {
        res[n] = .{ .s = std.fmt.bufPrint(&tb, "{s}×{d}", .{ if (n > 0) " · " else "", p.times }) catch "" };
        n += 1;
    }
    r.result = res[0..n];
    r.ms = p.ms;
    r.color = color;
    r.rows = lay.rowsOfOne(cols);
    ledger.row(b, r, cols);
    b.byte('\n');
}

pub fn pastChange(b: *Buf, path: []const u8, old: []const u8, new: []const u8, cols: usize) void {
    var rows = Buf.init(64 << 20);
    defer rows.free();
    const f = difft.draw(&rows, old, new, .{ .path = path, .rows = if (old.len == 0) 8 else 14, .cols = cols -| 1, .fill = spacesFill(), .color = color, .sources = true, .numbers = false });
    rewrap.shown(b, rows.items());
    if (f.hidden > 0) b.print("     {s}… {d} more row{s}{s}\n", .{ sty(.quiet), f.hidden, if (f.hidden == 1) "" else "s", reset() });
}

const text_state = .{ &bol, &fence, &lead, &pend, &pend_n, &star, &bold, &code, &heading, &fence_bare, &tline, &answer, &remark, &cline, &code_lang, &code_state, &info, &info_n, &link, &link_n, &link_mid, &em, &em_n, &em_ends, &last_c, &star_in_word, &blank_owed, &reply_text, &prose_as, &tbl, &cbuf };

fn Values(comptime of: anytype) type {
    var types: [of.len]type = undefined;
    inline for (of, 0..) |p, i| types[i] = @TypeOf(p.*);
    return @Tuple(&types);
}

pub fn pastReply(b: *Buf, text: []const u8, cols: usize) void {
    const S = struct {
        var tbl_ = Buf.init(1 << 20);
        var cbuf_ = Buf.init(64 << 10);
    };
    const was_screen = screen.on;
    const was_cols = sys.cols_as;
    screen.on = false;
    sys.cols_as = @intCast(@min(cols, std.math.maxInt(u16)));
    defer {
        screen.on = was_screen;
        sys.cols_as = was_cols;
    }
    var was: Values(text_state) = undefined;
    inline for (text_state, 0..) |p, i| was[i] = p.*;
    defer inline for (text_state, 0..) |p, i| {
        p.* = was[i];
    };
    bol, lead, last_c, answer = .{ true, true, ' ', true };
    inline for (.{ &fence, &star, &bold, &code, &heading, &fence_bare, &tline, &remark, &cline, &em_ends, &star_in_word, &blank_owed }) |p| p.* = false;
    inline for (.{ &pend_n, &info_n, &link_n, &link_mid, &em_n }) |p| p.* = 0;
    code_lang = .{};
    code_state = .{};
    reply_text = .{};
    S.tbl_.truncate(0);
    S.cbuf_.truncate(0);
    tbl = S.tbl_;
    cbuf = S.cbuf_;
    aside_(b, false, &wholeReply, text);
    S.tbl_ = tbl;
    S.cbuf_ = cbuf;
}

fn wholeReply(text: []const u8) void {
    plainMd(std.mem.trim(u8, text, " \t\r\n"));
    closeText();
    if (!bol) put("\n");
}

const Change = struct {
    fn cutShort(c: *const Change) bool {
        return c.facts.hidden > 0 and view != .compact and cut_diff.len < calls_kept.cap;
    }

    path: []const u8,
    old: Buf,
    new_text: Buf,
    masked: Buf,
    masked_new: Buf,
    first: usize,
    new: bool,
    asked: bool,
    for_approval: bool,
    facts: difft.Facts = .{},
    no: usize = 0,

    fn draw(c: *const Change, to: *Buf, cols: usize, rows: usize, whole: bool, fill: bool) difft.Facts {
        return c.drawAs(to, cols, rows, whole, fill, false);
    }

    fn drawAs(c: *const Change, to: *Buf, cols: usize, rows: usize, whole: bool, fill: bool, sources: bool) difft.Facts {
        to.truncate(0);
        return difft.draw(to, c.old.items(), c.new_text.items(), .{
            .path = c.path,
            .context = if (inFull()) 3 else 1,
            .rows = rows,
            .cols = cols,
            .whole = whole,
            .fill = fill,
            .first = c.first,
            .color = color,
            .masked_file = if (redact.on) c.masked.items() else null,
            .masked_new = if (redact.on and !c.for_approval) c.masked_new.items() else null,
            .edge = c.for_approval,
            .sources = sources,
        });
    }
};
fn dropChange() void {
    if (change) |*c| for ([_]*Buf{ &c.old, &c.new_text, &c.masked, &c.masked_new }) |x| x.free();
    change = null;
    whole_diff.truncate(0);
    cut_diff.truncate(0);
}
var whole_diff = Buf.init(16 << 20);
var cut_diff = Buf.init(16 << 20);
const difft = @import("diff.zig");
var change: ?Change = null;
var change_rows = Buf.init(1 << 30);

fn maxDiff(new: bool, asked: bool) usize {
    if (inFull()) return wide;
    if (asked) return std.math.clamp(sys.termRows() / 2, 14, 40);
    return if (view == .compact) 0 else if (new) 8 else 14;
}

pub fn diff(path: []const u8, old: ?[]const u8, new: []const u8, asked: bool) void {
    if (oneshot) return;
    const for_approval = asked and (@import("tools.zig").mode == .ask or @import("tools.zig").isGuarded(path));
    if (sink) |k| k.change(path, old, new, for_approval);
    const was = old orelse "";
    const changed = difft.changedPart(was, new) orelse return;
    const from = changed.from;
    const ends = changed.ends;
    dropChange();
    change = .{
        .path = path,
        .old = Buf.init(was.len - from - ends + 16),
        .new_text = Buf.init(new.len - from - ends + 16),
        .masked = Buf.init(if (redact.on) was.len - from - ends + 16 else 16),
        .masked_new = Buf.init(if (redact.on and !for_approval) new.len - from - ends + 16 else 16),
        .first = std.mem.count(u8, was[0..from], "\n") + 1,
        .new = old == null,
        .asked = asked,
        .for_approval = for_approval,
    };
    const c = &change.?;
    c.old.add(was[from .. was.len - ends]);
    c.new_text.add(new[from .. new.len - ends]);
    if (redact.on) for ([_]*Buf{ &c.old, &c.new_text }, [_]*Buf{ &c.masked, &c.masked_new }) |x, m| {
        m.add(x.items());
        m.truncate(redact.scan(m.items()).len);
    };
    if (for_approval) return;
    c.facts = c.drawAs(&change_rows, width(), maxDiff(c.new, asked), inFull(), spacesFill(), true);
    if (c.facts.hidden > 0) _ = c.draw(&cut_diff, width(), wide, inFull(), spacesFill());
    _ = c.draw(&whole_diff, one_row, wide, true, false);
}

fn printChange(c: *Change) void {
    if (c.for_approval or change_rows.len == 0) return;
    putMarked(change_rows.items());
    if (c.facts.hidden > 0) print("     {s}… {d} more row{s} · /expand {d}{s}\n", .{ sty(.quiet), c.facts.hidden, if (c.facts.hidden == 1) "" else "s", c.no, reset() });
}

pub fn toolOutput(text: []const u8, ok: bool, ms: u64) void {
    if (oneshot) return;
    if (sink) |k| k.result(text, ok);
    begin();
    calls += 1;
    tool_on = false;
    const tools = @import("tools.zig");
    defer {
        endRows();
        tool_name_n = 0;
        tool_text.truncate(0);
        tool_input.truncate(0);
        tools.said_to = null;
        dropChange();
        flush();
    }
    const head = if (std.mem.startsWith(u8, text, "[background ")) @min(tools.own_at, text.len) else 0;
    if (head > 0) background(text[0..head]);
    row_id = tool_id;
    const name = tool_name[0..tool_name_n];
    const mine = tool_mine;
    const bash = std.mem.eql(u8, name, "bash") or mine;
    var mb: [32]u8 = undefined;
    var r = callRow(&mb);
    r.ms = if (tool_t0 > 0) @min(ms, (sys.nowNs() - tool_t0) / std.time.ns_per_ms) else ms;
    if (r.verb.len == 0) r.verb = "call";
    if (ok and std.mem.startsWith(u8, text, tools.todo_marker)) {
        setPlan(text);
        _ = keepCall(r, text, text, ok, false);
        if (view == .compact) return; // it is pinned above the timer
        return checklist();
    }
    if (redact.on) tools.notes.truncate(redact.scan(tools.notes.items()).len);
    const own = tools.notes.items();
    const said_to = @max(head, @min(tools.said_to orelse text.len, text.len));
    var body = std.mem.trimEnd(u8, text[head..said_to], "\n");
    const notes_ = text[said_to..];
    if (!ok and std.mem.eql(u8, name, "agent")) if (std.mem.lastIndexOf(u8, body, "\n[subagent: ")) |i| {
        body = std.mem.trimEnd(u8, body[0..i], "\n");
    };
    var verdict: []const u8 = "";
    if (tools.said_to != null) {
        var it = std.mem.splitScalar(u8, notes_, '\n');
        while (it.next()) |l| if (closing(l)) |v| {
            verdict = v;
        };
    } else if (bash and !ok) if (std.mem.lastIndexOfScalar(u8, body, '\n')) |i| {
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
        const silent = refused.? != .refused or body.len == 0;
        sep(if (silent) .row else .open);
        printRow(r);
        if (change) |*c| {
            const cut_ = refused.? == .refused and c.cutShort();
            const no = keepCall(r, text, body, ok, cut_);
            if (cut_) c.no = no;
            if (refused.? == .refused) printChange(c);
        } else _ = keepCall(r, text, body, ok, false);
        if (!silent) outLine(body[0 .. std.mem.indexOfScalar(u8, body, '\n') orelse body.len], .text, false);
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
        const goes_on = inBack() or bash and refused == .timeout;
        r.mark = if (goes_on) "&" else if (looked) "·" else "✓";
        r.role = if (looked or goes_on) .quiet else .ok;
        if (std.mem.eql(u8, name, "agent")) {
            r.mark = if (inBack()) "&" else "✓";
            r.role = if (inBack()) .quiet else .ok;
        }
        res[0] = .{ .s = resultOf(name, body, total, &rb) };
        n = @intFromBool(res[0].s.len > 0);
    }
    if (tools.verdict.by == .safe and !mine) {
        res[n] = .{ .s = if (n > 0) ", ran as safe" else "ran as safe" };
        n += 1;
    }
    if (view == .behind) {
        const S = struct {
            var b: [48]u8 = undefined;
        };
        res[n] = .{ .s = std.fmt.bufPrint(&S.b, "{s}~{d} tokens", .{ if (n > 0) ", " else "", (text.len + 3) / 4 }) catch "" };
        n += 1;
    }
    r.result = res[0..n];
    r.keep = inBack();

    const whole = r.more.len > 0 and inFull();
    var open = whole or (inFull() and (total > 0 or std.mem.trim(u8, notes_, "\n").len > 0)) or (!ok and !none) or (mine and total > 0);
    if (change != null) open = whole or change_rows.len > 0 else if (ok and !mine and notices(own) > 0) open = true;
    if (foldsSteps() and !open and !mine) {
        const c = if (change) |*x| x.facts else difft.Facts{};
        if (stepKind(name, r.verb)) |k| printStep(r, k, c.plus, c.minus) else {
            sep(.row);
            printRow(r);
        }
    } else {
        sep(if (open) .open else .row);
        printRow(r);
    }
    if (whole) {
        var it = std.mem.splitScalar(u8, std.mem.trim(u8, tool_text.items(), "\n"), '\n');
        while (it.next()) |l| outLine(l, .quiet, true);
        if (total > 0 and change == null) put("\n");
    }
    if (ok) if (change) |*c| {
        const no = keepCall(r, text, body, ok, c.cutShort());
        if (c.cutShort()) c.no = no;
        return printChange(c);
    };
    if (none or !open) {
        _ = keepCall(r, text, body, ok, false);
        return;
    }
    if (inFull()) {
        _ = keepCall(r, text, body, ok, false);
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |l| if (total > 0) outLine(l, if (ok) .quiet else .text, false);
        it = std.mem.splitScalar(u8, notes_, '\n');
        while (it.next()) |l| if (l.len > 0 and closing(l) == null) outLine(l, .quiet, false);
        return;
    }
    if (ok and !mine) {
        _ = keepCall(r, text, body, ok, false);
        var it = std.mem.splitScalar(u8, own, '\n');
        while (it.next()) |l| if (notice(l)) {
            const job = " background job ";
            const goes_on = std.mem.startsWith(u8, l, "[still running after") or std.mem.startsWith(u8, l, "[a process it started");
            const at = std.mem.indexOf(u8, l, job) orelse std.mem.indexOf(u8, l, "(background job ");
            var nb: [96]u8 = undefined;
            if (goes_on and at != null) {
                const d = l[at.? + job.len ..];
                outLine(std.fmt.bufPrint(&nb, "now as job {s} in the background, still running", .{d[0 .. std.mem.indexOfNone(u8, d, "0123456789") orelse d.len]}) catch l, .quiet, false);
            } else outLine(l, .quiet, false);
        };
        return;
    }
    var shown: usize = 0;
    if (mine) {
        const most = std.math.clamp(sys.termRows() / 3, 8, 20);
        shown = @min(total, most);
        if (total > shown) more(shown, total, keepCall(r, text, body, ok, true)) else _ = keepCall(r, text, body, ok, false);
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
    if (total > lines_.len) more(lines_.len, total, keepCall(r, text, body, ok, true)) else _ = keepCall(r, text, body, ok, false);
}

fn stepKind(name: []const u8, verb: []const u8) ?steps.Kind {
    const eq = std.mem.eql;
    if (eq(u8, name, "question") or eq(u8, name, "propose_plan")) return null;
    if (eq(u8, name, "edit") or eq(u8, name, "write")) return .edit;
    if (eq(u8, name, "bash")) return if (eq(u8, verb, "search")) .search else .command;
    if (eq(u8, name, "read")) return .read;
    if (eq(u8, name, "agent")) return .subagent;
    return .call;
}

fn more(shown: usize, total: usize, no: usize) void {
    print("     {s}{d} of {d} lines · /expand {d}{s}\n", .{ sty(.quiet), shown, total, no, reset() });
}

fn outLine(l: []const u8, role: look.Role, command: bool) void {
    const w: usize = if (inFull()) wide else 3000;
    const s = if (command) fit.row(l, w) else outRow(l, w);
    if (inFull() and screen.on) return print("     {s}{s}{s}\n", .{ sty(role), s, reset() });
    var b = Buf.init(s.len + 256);
    defer b.free();
    b.print("     {s}{s}{s}", .{ sty(role), s, reset() });
    var p = (source.Line{ .text = b.items(), .lead = " " ** ledger.quote, .head = ledger.quote, .few = !inFull() }).pack();
    defer p.free();
    putSource(&p);
}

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

fn closing(l: []const u8) ?[]const u8 {
    if (l.len < 3 or l[0] != '[' or l[l.len - 1] != ']') return null;
    if (std.mem.startsWith(u8, l, "[exit ")) return l[1 .. l.len - 1];
    if (std.mem.startsWith(u8, l, "[timed out after ")) return l[1 .. std.mem.indexOfScalar(u8, l, ';') orelse l.len - 1];
    return null;
}

fn resultOf(name: []const u8, body: []const u8, total: usize, b: []u8) []const u8 {
    if (total == 0) return "";
    const tail = body[if (std.mem.lastIndexOfScalar(u8, body, '\n')) |i| i + 1 else 0..];
    if (std.mem.eql(u8, name, "agent")) if (subFacts(tail, b)) |s| return s;
    if (std.mem.eql(u8, name, "question")) return std.fmt.bufPrint(b, "{s}", .{fit.row(answerIn(body), 40)}) catch "";
    if (std.mem.eql(u8, name, "propose_plan")) return std.fmt.bufPrint(b, "approved, in {s}", .{@import("tools.zig").modeName(@import("tools.zig").mode)}) catch "";
    for ([_][]const u8{ "job", "agent" }) |k| {
        var hb: [32]u8 = undefined;
        const h = std.fmt.bufPrint(&hb, "started background {s} ", .{k}) catch continue;
        if (inBack() and std.mem.startsWith(u8, body, h))
            return std.fmt.bufPrint(b, "{s} {s}{s}", .{ k, body[h.len..][0 .. std.mem.indexOfAny(u8, body[h.len..], " ;") orelse 0], if (sys.termCols() < 60) "" else " in the background" }) catch "";
    }
    const own = @import("tools.zig").notes.items();
    if (std.mem.eql(u8, name, "read") and std.mem.startsWith(u8, own, "[lines ")) return own[1 .. std.mem.indexOfAny(u8, own, ";]") orelse own.len];
    if (std.mem.eql(u8, name, "bash") and !notice(tail) and tail.len > 0 and tail.len <= 64) {
        const n = plainText(b, tail);
        const s = b[0..n];
        if (std.mem.trim(u8, s, " ").len > 0 and cellsOf(s) <= 32 and !ledger.isSearch(ledger.firstLine(tool_text.items())[0])) return s;
    }
    return std.fmt.bufPrint(b, "{d} line{s}", .{ total, if (total == 1) "" else "s" }) catch "";
}

fn answerIn(body: []const u8) []const u8 {
    const mark = @import("tools.zig").answer_mark;
    const text = if (std.mem.startsWith(u8, body, mark)) body[mark.len..] else body;
    return text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
}

fn subFacts(l: []const u8, b: []u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, l, "[subagent: ")) return null;
    var n: [3]u64 = undefined;
    var it = std.mem.tokenizeAny(u8, l["[subagent: ".len..], " ,;");
    for ([_][]const u8{ "requests", "tokens", "out" }, 0..) |word, i| {
        n[i] = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
        if (!std.mem.eql(u8, it.next() orelse return null, word)) return null;
        if (i == 1) _ = it.next();
    }
    var tb: [2][16]u8 = undefined;
    const tokens = @import("agent.zig").fmtTokens;
    return std.fmt.bufPrint(b, "{d} request{s} · ↑{s} ↓{s}", .{ n[0], if (n[0] == 1) "" else "s", tokens(n[1], &tb[0]), tokens(n[2], &tb[1]) }) catch null;
}

pub fn background(text: []const u8) void {
    if (oneshot) return note("{s}", .{eachLine(text)});
    begin();
    const tools = @import("tools.zig");
    var rest = text;
    while (std.mem.trim(u8, rest, "\n").len > 0) {
        rest = std.mem.trimStart(u8, rest, "\n");
        const e = tools.endAt(rest) orelse {
            const next = std.mem.indexOf(u8, rest, "\n[background ") orelse rest.len;
            note("{s}", .{eachLine(std.mem.trimEnd(u8, rest[0..next], "\n"))});
            rest = rest[next..];
            continue;
        };
        const id = e.id;
        e.id = 0;
        var next: usize = 1;
        while (std.mem.indexOfPos(u8, rest, next, "\n[background ")) |i| {
            next = i + 1;
            if (tools.endAt(rest[next..]) != null) break;
        } else next = rest.len;
        const one = rest[0..next];
        rest = rest[next..];
        const bad = e.how == .failed or e.how == .exited and e.code != 0;
        var vb: [32]u8 = undefined;
        var rb: [32]u8 = undefined;
        sep(.row);
        row_id = if (e.agent) calls_kept.nextId() else 0;
        printRow(.{
            .mark = if (e.how == .stopped) "■" else if (bad) "✗" else "✓",
            .role = if (e.how == .stopped) .you else if (bad) .bad else .ok,
            .verb = std.fmt.bufPrint(&vb, "{s} {d}", .{ if (e.agent) "agent" else "job", id }) catch "job",
            .verb_role = .live,
            .text = ledger.firstLine(e.line[0..e.line_n])[0],
            .text_role = .code,
            .result = &.{.{ .s = switch (e.how) {
                .exited => std.fmt.bufPrint(&rb, "exit {d}", .{e.code}) catch "",
                .stopped => "stopped by you",
                .ended => "ended",
                .done => "done · /expand",
                .failed => "failed · /expand",
            }, .role = if (bad) .bad else .quiet }},
            .ms = e.ms,
        });
        if (e.agent) {
            const text_ = std.mem.trim(u8, one[if (std.mem.indexOf(u8, one, "]\n")) |i| i + 2 else 0..], "\n");
            var asked = Buf.init(calls_kept.cap);
            defer asked.free();
            if (calls_kept.index(e.call)) |i| asked.add(calls_kept.get(i).input);
            _ = calls_kept.add(.{ .id = row_id, .name = .of("agent"), .verb = .of("agent"), .mark = .of(if (bad) "✗" else "✓"), .role = if (bad) .bad else .ok, .ms = e.ms, .ok = !bad, .answer = true, .input = asked.items(), .output = text_, .own = .{ 0, text_.len } }, false);
        }
        endRows();
    }
    flush();
}

const one_row = 1 << 30;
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
pub fn requestFacts(r: struct { purpose: []const u8, in: u64, cached: u64, out: u64, estimated: bool, limit: u64, ms: u64, first_ms: ?u64, last_ms: u64, hidden: bool, failed: ?[]const u8 }) void {
    if (view != .behind or oneshot) return;
    begin();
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
    if (r.first_ms) |f| if (!r.estimated) if (@import("log.zig").tokRate(r.ms, f, r.last_ms, r.out, r.hidden)) |v| o.print("  {d} tok/s", .{v});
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

pub const By = struct {
    model: []const u8 = "",
    mode: []const u8 = "",
    rate: ?u64 = null,
    context: []const u8 = "",
    tokens: []const u8 = "",

    pub fn add(by: By, b: *Buf, room: usize) void {
        var rb: [32]u8 = undefined;
        const rate = if (by.rate) |v| std.fmt.bufPrint(&rb, "{d} tok/s", .{v}) catch "" else "";
        const name = by.model[if (std.mem.lastIndexOfScalar(u8, by.model, '/')) |i| i + 1 else 0..];
        var items = [_][]const u8{ fit.row(name, 32), by.mode, rate, by.context, by.tokens };
        const model, const mode, const context = .{ 0, 1, 3 };
        const start = b.len;
        for ([_]?usize{ mode, context, model, null }) |least| {
            b.truncate(start);
            for (items) |x| if (x.len > 0) b.print("{s}{s}", .{ if (b.len > 0) " · " else "", x });
            if (cellsOf(b.items()) <= room) return;
            items[least orelse return] = "";
        }
    }
};

pub fn status(end: End, secs: f64, files: usize, by: By) void {
    if (oneshot) return;
    begin();
    var b = Buf.init(4096);
    defer b.free();
    const items = [_]usize{ calls, files };
    for (items, [_][]const u8{ "call", "file" }) |n, what| if (n > 0) b.print("{s}{d} {s}{s}", .{ if (b.len > 0) " · " else "", n, what, if (n == 1) "" else "s" });
    if (turn_plus + turn_minus > 0) b.print(" {s}+{d}{s} −{d}{s}", .{ sty(.ok), turn_plus, sty(.bad), turn_minus, sty(.quiet) });
    if (plan_moved and plan.len > 0) {
        const c = planCounts();
        b.print("{s}plan {d} of {d}", .{ if (b.len > 0) " · " else "", c[0], c[1] });
    }
    plan_moved = false;
    const good = end == .done;
    const word = switch (end) {
        .done => "done",
        .stopped => "STOPPED",
        .failed => "FAILED",
        .steps => "OUT OF STEPS",
        .deadline => "OUT OF TIME",
        .budget => "OUT OF TOKENS",
    };
    var tb: [16]u8 = undefined;
    const time = if (secs < 9.95) ledger.secs(&tb, @intFromFloat(secs * 1000)) else ledger.clock(&tb, @intFromFloat(secs + 0.5));
    var p = source.Pack.of(.done);
    defer p.free();
    p.str(word);
    p.num(@intFromEnum(@as(look.Role, if (good) .ok else if (end == .failed) .bad else .you)));
    p.num(@intFromBool(!good));
    p.str(b.items());
    p.str(time);
    p.str(by.model);
    p.str(by.mode);
    p.num(@intFromBool(by.rate != null));
    p.num(@intCast(by.rate orelse 0));
    p.str(if (view == .behind) by.context else "");
    p.str(if (view == .behind) by.tokens else "");
    retryOver(null);
    over = true;
    sep(.open);
    putSource(&p);
    if (end == .failed) print("   {s}↑ and Enter send it again · /model picks another model{s}\n", .{ sty(.quiet), reset() });
    calls = 0;
    turn_plus = 0;
    turn_minus = 0;
    flush();
}

fn ruledAgain(o: *Buf, u: *source.Unpack, cols: usize) void {
    const m = ledger.measure(cols);
    const word = u.str();
    const role: look.Role = @enumFromInt(u.num());
    const chip = u.num() == 1;
    var b = Buf.init(4096);
    defer b.free();
    b.add(u.str());
    const time = u.str();
    var by = By{ .model = u.str(), .mode = u.str() };
    const rated = u.num() == 1;
    const rate = u.num();
    if (rated) by.rate = rate;
    by.context = u.str();
    by.tokens = u.str();
    const room = ruledRoom(m) -| ruledHead(word, chip);
    by.add(&b, room);
    while (cellsOf(b.items()) > room) b.truncate(std.mem.lastIndexOf(u8, b.items(), " · ") orelse 0);
    ruled(o, m, word, role, chip, b.items(), time);
}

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
    const shown = shownArgs(a);
    @import("summary.zig").noteError(f, shown);
    begin();
    retryOver(false);
    sep(.open);
    if (oneshot) put(red());
    print_buf.truncate(0);
    print_buf.print(f, shown);
    putLines(print_buf.items(), .bad, "✗");
    put(reset());
    put("\n");
    stash(sys.stderr);
    if (zoned()) frame();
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

pub fn expand(no: usize) void {
    const last = calls_kept.newestCall();
    if (if (no > 0) long_prompts.find(no) else if (last == null and long_prompts.n > 0) long_prompts.n - 1 else null) |i| return printPrompt(long_prompts.get(i), 0);
    if (no == 0 and last == null) return note("no tool output yet", .{});
    const c = if (no == 0) calls_kept.get(last.?) else calls_kept.numbered(no) orelse return note("no output {d}: it was not cut, or is too old", .{no});
    begin();
    const diff_ = if (no > 0 or c.ok) c.cut_diff else "";
    const t = if (diff_.len > 0) diff_ else c.output;
    if (t.len == 0) return note("(no output)", .{});
    sep(.open);
    if (c.answer and color) {
        const note_at = std.mem.lastIndexOf(u8, t, "\n[subagent: ") orelse t.len;
        remark = true;
        plainMd(t[0..note_at]);
        closeMessage();
    } else if (diff_.len > 0) put(t) else {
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

pub fn homeShort(path: []const u8, out: []u8) []const u8 {
    const home = std.mem.trimEnd(u8, sys.getenv("HOME") orelse "", "/");
    if (home.len < 2 or !std.mem.startsWith(u8, path, home)) return path;
    const rest = path[home.len..];
    if (rest.len > 0 and rest[0] != '/') return path;
    return std.fmt.bufPrint(out, "~{s}", .{rest}) catch path;
}

/// `s` with every "<cwd>/" removed (and a bare "<cwd>" shown as "."), into `out`.
pub fn shorten(s: []const u8, out: []u8) []const u8 {
    if (cwd.len < 2) return s[0..@min(s.len, out.len)];
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < out.len) {
        const inside_a_path = i > 0 and (std.ascii.isAlphanumeric(s[i - 1]) or s[i - 1] >= 0x80 or std.mem.indexOfScalar(u8, "/._-+~", s[i - 1]) != null);
        if (!inside_a_path and std.mem.startsWith(u8, s[i..], cwd)) {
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

pub fn askRows(out: *Buf, s: []const u8, w: usize) usize {
    var spelled = Buf.init(s.len * 16 + 64);
    defer spelled.free();
    spell(&spelled, s);
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, spelled.items(), '\n');
    while (it.next()) |line| n += wrapCommand(out, line, @max(w, 10) - 3);
    return n;
}

pub fn spell(b: *Buf, s: []const u8) void {
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        if (c == ' ' or c == '\t') {
            const end = std.mem.indexOfNonePos(u8, s, i, " \t") orelse s.len;
            if (end - i > 40) b.print("[{d} spaces]", .{end - i}) else for (s[i..end]) |x| b.add(if (x == '\t') "    " else " ");
            i = end;
        } else if (c == '\n') {
            var end = i + 1;
            var blank: usize = 0;
            while (std.mem.indexOfNonePos(u8, s, end, " \t")) |e| : (blank += 1) {
                if (s[e] != '\n') break;
                end = e + 1;
            }
            if (blank > 2) {
                b.print("\n[{d} blank lines]", .{blank});
                i = end;
            } else i += 1;
            b.byte('\n');
        } else {
            var pb: [16]u8 = undefined;
            const p = fit.spelled(s, i, &pb) orelse fit.Piece{ .len = std.unicode.utf8ByteSequenceLength(c) catch 1, .cols = 0 };
            b.add(p.show orelse s[i .. i + p.len]);
            i += p.len;
        }
    }
}

const continued = "↳ ";

fn wrapCommand(out: *Buf, line: []const u8, room: usize) usize {
    const long = cellsAtMost(line) > room;
    var from: usize = 0;
    var space: usize = 0;
    var used: usize = 0;
    var n: usize = 0;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < line.len) {
        const len = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        const cells: usize = if (len == 1 or (len == 2 and line[i] < 0xcc)) 1 else 2;
        const between_commands = long and quote == 0 and i > from and startsCommand(line, i);
        const full = used + cells > room + @intFromBool(line[i] == ' ');
        if (between_commands or full) {
            const to = if (between_commands or space <= from) i else space;
            out.print("{s}{s}\n", .{ if (n == 0) "  " else continued, line[from..to] });
            n += 1;
            used = cellsAtMost(line[to..i]);
            from = to;
        }
        if (line[i] == '\\' and quote != '\'' and i + 1 < line.len and line[i + 1] < 0x80 and used + 2 <= room) {
            used += 2;
            i += 2;
            continue;
        }
        if (quote == 0 and (line[i] == '"' or line[i] == '\'')) quote = line[i] else if (line[i] == quote) quote = 0;
        used += cells;
        i += len;
        if (line[i - 1] == ' ') space = i;
    }
    out.print("{s}{s}\n", .{ if (n == 0) "  " else continued, line[from..] });
    return n + 1;
}

fn cellsAtMost(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        n += if (len == 1 or (len == 2 and s[i] < 0xcc)) 1 else 2;
        i += len;
    }
    return n;
}

fn startsCommand(line: []const u8, i: usize) bool {
    const c = line[i];
    const before = std.mem.trimEnd(u8, line[0..i], " ");
    const last = if (before.len > 0) before[before.len - 1] else 0;
    if (last == ';' and c != ';' and c != ' ' and !std.mem.endsWith(u8, before, "\\;")) return true;
    if (last == '&' and before.len > 1 and std.mem.indexOfScalar(u8, "&<>|", before[before.len - 2]) == null and std.mem.indexOfScalar(u8, "&> ", c) == null) return true;
    if (c == '&') return i + 1 < line.len and line[i + 1] == '&' and line[i - 1] != '&';
    return c == '|' and line[i - 1] != '|' and line[i - 1] != '>';
}

pub const Key = struct { key: []const u8, short: []const u8, long: []const u8 };
const Form = enum { roomy, tight, least, none };
pub const Question = struct {
    text: []const u8,
    head: []const u8 = "",
    listed: bool = false,
    why: []const u8 = "",
    once: []const Key = &.{},
    about: []const Key = &.{},
    wider: []const Key = &.{},
    form: Form = .roomy,
    whole: bool = false,
    left_out: bool = false,
    tall: bool = false,
    printed: bool = false,
    answer_below: bool = false,
    just_answered: bool = false,
    above: usize = 0,
    hint: []const u8 = "",
    t0: u64 = 0,
};
var question: ?Question = null;
var ask_rows = Buf.init(1 << 30);

pub fn ask(q: Question) void {
    begin();
    next_ask = q;
    next_ask.t0 = sys.nowNs();
    if (question) |was| {
        next_ask.t0 = was.t0;
        next_ask.hint = was.hint;
        next_ask.whole = was.whole;
        next_ask.printed = was.printed and (!screen.on or was.just_answered);
        next_ask.answer_below = next_ask.printed and was.answer_below;
    }
    const x = &next_ask;
    const print_ = askMake(x, width());
    if (question != null) question = x.*;
    if (!print_) return;
    x.printed = true;
    sep(.open);
    put(ask_rows.items());
    flush();
}
var next_ask: Question = undefined;
pub fn askKeys() void {
    question = next_ask;
    if (screen.on) return drawNow();
    stash(sys.stdout);
    if (zoned()) frameNow();
}
pub fn askHint(s: []const u8) void {
    if (question) |*q| q.hint = s;
    flush();
}
pub var typing_question = false;
pub var has_prompt = false;

pub var keys_rest = false;

pub fn askBelow() void {
    const q = if (question) |*x| x else return;
    if (!q.tall) {
        q.printed = false;
        return;
    }
    q.answer_below = true;
    q.just_answered = true;
}

pub fn exchange(asked: []const u8, reply_: []const u8, whose: enum { model, awl }) void {
    begin();
    sep(.open);
    const w = @min(width() -| 6, 100);
    var b = Buf.init(4 * (asked.len + reply_.len) + 64);
    defer b.free();
    for ([_][]const u8{ asked, reply_ }, [_][]const u8{ "you asked", if (whose == .model) "the model says" else "no answer" }, [_]look.Role{ .live, .you }, 0..) |s, who, role, i| {
        b.truncate(0);
        b.add(s);
        if (redact.on) b.truncate(redact.scan(b.items()).len);
        if (i == 1 and whose == .awl) {
            print("   {s}{s}: ", .{ sty(role), who });
            putSafe(b.items());
            print("{s}\n", .{reset()});
            break;
        }
        print("   {s}{s}{s}\n", .{ sty(role), who, reset() });
        var spelled = Buf.init(b.len * 16 + 64);
        defer spelled.free();
        spell(&spelled, b.items());
        var it = std.mem.splitScalar(u8, spelled.items(), '\n');
        while (it.next()) |line| {
            var l = line;
            while (true) {
                const k = rowEnd(l, @max(w, 1));
                print("   {s}│{s} ", .{ sty(.quiet), reset() });
                put(l[0..k]);
                put("\n");
                l = std.mem.trimStart(u8, l[k..], " ");
                if (l.len == 0) break;
            }
        }
    }
    flush();
}

pub fn askWhole() void {
    const q = if (question) |*x| x else return;
    q.whole = true;
    q.printed = false;
}
pub fn asking() bool {
    return question != null;
}
pub fn offers(key: u8) bool {
    const q = question orelse return false;
    return switch (key) {
        'n' => true,
        'y', 'm', 't', '1'...'9' => q.form != .none,
        's' => q.left_out and q.form != .none,
        else => q.form == .roomy or q.form == .tight,
    };
}
pub fn answered() void {
    question = null;
    dropChange();
    ask_rows.reset();
    change_rows.reset();
    tool_t0 = sys.nowNs();
    flush();
}

fn spacesFill() bool {
    return screen.on or capture != null;
}
fn tintRest(b: *Buf, n: usize) void {
    if (n == 0) return;
    if (!spacesFill()) return b.print("\x1b[{d}X", .{n});
    for (0..n) |_| b.byte(' ');
}

fn askRow(b: *Buf, s: []const u8, role: look.Role, tint: look.Tint, w: usize) void {
    b.print("{s}▌{s}", .{ look.on(.you, tint, .{}), look.on(role, tint, .{ .bold = tint == .ask_head }) });
    b.add(s);
    if (look.tinted(tint)) tintRest(b, ledger.measure(w + 1) -| (cellsOf(s) + 1));
    b.print("{s}\n", .{reset()});
}

fn askMake(q: *Question, w: usize) bool {
    const b = &ask_rows;
    b.truncate(0);
    const name = @import("tools.zig").ask_tool;
    const inside = ledger.measure(w + 1) -| 1;
    var x = Buf.init(q.text.len * 24 + 4096);
    defer x.free();
    const text_rows = askRows(&x, q.text, inside);
    if (change) |*c| c.facts = c.draw(&change_rows, inside + 1, if (q.whole) wide else maxDiff(c.new, true), q.whole or inFull(), spacesFill());
    const file = change != null or std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit");
    const new = change != null and change.?.new;
    const plain_path = std.mem.indexOfScalar(u8, q.text, '\n') == null and plainAscii(q.text);
    const in_title = file and text_rows == 1 and plain_path and cellsOf(q.text) + 30 <= inside;
    var hb = Buf.init(q.text.len + 256);
    defer hb.free();
    hb.add("? ");
    if (q.head.len > 0) hb.add(q.head) else if (in_title) hb.print("{s} {s}?", .{ if (new) "Make" else "Change", q.text }) else if (std.mem.eql(u8, name, "bash")) {
        const lines = std.mem.count(u8, std.mem.trim(u8, q.text, "\n"), "\n") + 1;
        if (lines == 1) hb.add("Run this command line?") else hb.print("Run this script of {d} lines?", .{lines});
    } else if (std.mem.eql(u8, name, "agy asks")) hb.add("Let agy do this?") else hb.add(if (!file) "Use this tool?" else if (new) "Make this file?" else "Change this file?");
    const named = hb.len;
    if (change) |c| {
        hb.print("  {s}+{d}", .{ look.on(.ok, .ask_head, .{}), c.facts.plus });
        if (!c.new) hb.print(" {s}−{d}", .{ look.on(.bad, .ask_head, .{}), c.facts.minus });
    }
    if (cellsOf(hb.items()) <= inside) askRow(b, hb.items(), .strong, .ask_head, w) else {
        askWords(b, "? ", hb.items()[2..named], .strong, .ask_head, w);
        if (hb.len > named) askRow(b, hb.items()[named..], .strong, .ask_head, w);
    }
    askWords(b, "  ", q.why, .text, .ask_head, w);
    if (!in_title and q.text.len > 0) {
        var it = std.mem.splitScalar(u8, x.items()[0 .. x.len - 1], '\n');
        var y = Buf.init(4096);
        defer y.free();
        while (it.next()) |l| {
            y.truncate(0);
            const more_ = std.mem.startsWith(u8, l, continued);
            if (more_) y.print("{s}{s}{s}", .{ look.on(.you, .ask, .{}), continued, look.on(.strong, .ask, .{}) });
            y.add(if (more_) l[continued.len..] else l);
            askRow(b, y.items(), .strong, .ask, w);
        }
    }
    q.left_out = false;
    if (change) |c| if (change_rows.len > 0) {
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, change_rows.items(), "\n"), '\n');
        while (it.next()) |l| b.print("{s}▌{s}{s}\n", .{ sty(.you), reset(), if (std.mem.startsWith(u8, l, " ")) l[1..] else l });
        q.left_out = c.facts.hidden + c.facts.cut > 0;
        if (q.left_out) b.print("{s}▌{s}    … ", .{ sty(.you), sty(.quiet) });
        if (c.facts.hidden > 0) b.print("{d} more row{s} not shown", .{ c.facts.hidden, if (c.facts.hidden == 1) "" else "s" });
        if (c.facts.cut > 0) b.print("{s}{d} long line{s} cut", .{ if (c.facts.hidden > 0) ", " else "", c.facts.cut, if (c.facts.cut == 1) "" else "s" });
        if (q.left_out) b.print(" · s shows them{s}\n", .{reset()});
    };
    const h: usize = sys.termRows() -| 1;
    q.above = std.mem.count(u8, b.items(), "\n");
    q.form = .none;
    q.tall = false;
    if (w < 11 or b.len == b.cap) return false;
    const room = if (question != null and cutOff()) h - h / 4 else h;
    for ([_]Form{ .roomy, .tight }) |f| if (q.above + keyRowCount(q, w, f) + 5 <= room) {
        q.form = f;
        return false;
    };
    q.tall = true;
    for ([_]Form{ .tight, .least }) |f| if (keyRowCount(q, w, f) + 1 <= h) {
        q.form = f;
        defer q.printed = true;
        return !q.printed;
    };
    return false;
}

fn askWords(b: *Buf, first: []const u8, s: []const u8, role: look.Role, tint: look.Tint, w: usize) void {
    const hang = cellsOf(first);
    var t = s;
    var y = Buf.init(4096);
    defer y.free();
    while (t.len > 0) {
        const k = rowEnd(t, @max(ledger.measure(w + 1) -| (hang + 2), 1));
        y.truncate(0);
        if (t.ptr == s.ptr) y.add(first) else for (0..hang) |_| y.byte(' ');
        y.print("{s}{s}", .{ look.on(role, tint, .{ .bold = tint == .ask_head and role == .strong }), t[0..k] });
        askRow(b, y.items(), role, tint, w);
        t = std.mem.trimStart(u8, t[k..], " ");
    }
}

fn keyRowCount(q: *const Question, w: usize, form: Form) usize {
    var b = Buf.init(1 << 14);
    defer b.free();
    keyRows(&b, q, w, form);
    return std.mem.count(u8, b.items(), "\n");
}

fn keyGroup(b: *Buf, keys: []const Key, long: bool, join: bool, w: usize) void {
    var l = Buf.init(4096);
    defer l.free();
    const role: look.Role = if (keys_rest) .quiet else .text;
    const S = struct {
        fn cap(o: *Buf, k: Key, role_: look.Role) void {
            const cap_ = if (keys_rest) look.on(.quiet, .ask, .{}) else look.on(.strong, .cap, .{ .bold = true });
            o.print("{s}{s} {s} {s} ", .{ if (o.len == 0) "  " else "   ", cap_, k.key, look.on(role_, .ask, .{}) });
        }
    };
    if (join) for (keys) |k| {
        S.cap(&l, k, role);
        l.add(if (long) k.long else k.short);
    };
    if (join and cellsOf(l.items()) < ledger.measure(w + 1)) return askRow(b, l.items(), role, .ask, w);
    for (keys) |k| {
        l.truncate(0);
        S.cap(&l, k, role);
        askWords(b, l.items(), if (long) k.long else k.short, role, .ask, w);
    }
}

fn keyRows(b: *Buf, q: *const Question, w: usize, form: Form) void {
    const roomy = form == .roomy;
    var nb: [96]u8 = undefined;
    if (q.tall) askWords(b, "↑ ", std.fmt.bufPrint(&nb, "{d} rows{s}: scroll up{s} as far as they are kept", .{ q.above - 1, if (q.answer_below) " above the answer" else "", if (screen.on) " (PgUp)" else "" }) catch "", .you, .ask, w);
    if (roomy) askRow(b, "", .text, .ask, w);
    if (form == .tight and q.about.len > 0) {
        var row: [8]Key = undefined;
        const n = q.once.len + q.about.len;
        @memcpy(row[0..q.once.len], q.once);
        @memcpy(row[q.once.len..n], q.about);
        keyGroup(b, row[0..n], false, true, w);
    } else keyGroup(b, q.once, roomy, !q.listed, w);
    if (roomy and q.about.len > 0) keyGroup(b, q.about, true, true, w);
    const rest = q.left_out or q.wider.len > 0 and form != .least;
    if (roomy and rest) askRow(b, "", .text, .ask, w);
    if (q.left_out) keyGroup(b, &.{.{ .key = "s", .short = "show the whole change", .long = "show the whole change" }}, roomy, true, w);
    if (form != .least and q.wider.len > 0) keyGroup(b, q.wider, roomy, !roomy, w);
}

fn askBlock(b: *Buf, q: *const Question, w: usize) void {
    if (q.form == .none) {
        const says = [_][]const u8{ " window too small: make it larger", " window too small", "too small" };
        for (says) |s| if (s.len < w or s.ptr == says[says.len - 1].ptr) return askRow(b, s, .you, .ask, w);
    }
    if (!q.tall) b.add(ask_rows.items());
    keyRows(b, q, w, q.form);
}

const rows_a_prompt_may_take = 8;
const rows_of_a_longer_one = 6;

pub fn userEcho(typed: marked.Text) void {
    echo(typed, inFull());
}

pub fn userEchoOfBefore(typed: marked.Text) void {
    echo(typed, false);
}

fn echo(typed: marked.Text, in_full: bool) void {
    var folded = Buf.init(8 * typed.bytes.len);
    defer folded.free();
    _ = typed.addFolded(typed.bytes.len, &folded);
    var whole = Buf.init(2 * folded.len);
    defer whole.free();
    (marked.Text{ .bytes = folded.items() }).addPlain(&whole);
    const text = std.mem.trimEnd(u8, whole.items(), " \n");
    const first = std.mem.trimStart(u8, typed.bytes, " \n");
    const cmd = first.len > 0 and (first[0] == '/' or first[0] == '!') and std.mem.indexOfScalar(u8, text, '\n') == null;
    const word = first[0 .. std.mem.indexOfAny(u8, first, " \n") orelse first.len];
    const path = cmd and first[0] == '/' and std.mem.indexOfScalar(u8, word[1..], '/') != null;
    const long = color and sizeOfPrompt(text, promptWidth()).rows > rows_a_prompt_may_take;
    const long_text = long and (path or first.ptr != typed.bytes.ptr);
    if ((cmd and !long_text) or !color) {
        begin();
        openPrompt();
        print(" {s}›{s} ", .{ sty(.live), reset() });
        putSafe(text);
        put("\n");
        return flush();
    }
    var no: usize = 0;
    if (!in_full and text.len < long_prompts.text.cap and long) {
        no = calls_kept.nextNo();
        long_prompts.add(text, no);
    }
    printPrompt(text, no);
}

fn openPrompt() void {
    closeSteps();
    if (above != .blank) put("\n");
    above = .open;
}

fn printPrompt(text: []const u8, fold: usize) void {
    begin();
    openPrompt();
    if (text.len > source.most - 64 or !color or (screen.on and fold > 0)) promptRows(null, text, fold, fold > 0) else {
        var p = source.Pack.of(.prompt);
        defer p.free();
        p.num(fold);
        p.str(text);
        putSource(&p);
    }
    flush();
}

pub fn toggleFold(no: usize) void {
    stash(sys.stdout);
    if (toggleSteps(no, !screen.isOpen(no))) return;
    const i = long_prompts.find(no) orelse return note("this prompt is too old to open", .{});
    const text = long_prompts.get(i);
    const open = !screen.isOpen(no);
    var b = Buf.init(1 << 30);
    defer b.free();
    promptRows(&b, text, no, !open);
    screen.setFold(no, b.items(), if (sizeOfPrompt(text, promptWidth()).rows <= rows_of_a_longer_one) .whole else if (open) .open else .folded);
}

pub fn closeFolds() void {
    var last: usize = 0;
    while (screen.openAfter(last)) |no| {
        if (long_prompts.find(no) != null) toggleFold(no);
        last = no;
    }
}

fn promptWidth() usize {
    return @min(width() -| 4, 100);
}

const PromptSize = struct { rows: usize = 0, widest: usize = 0 };

fn sizeOfPrompt(text: []const u8, w: usize) PromptSize {
    var size = PromptSize{};
    var it = PromptRows{ .text = text, .w = w };
    while (it.next()) |p| {
        size.rows += 1;
        size.widest = @max(size.widest, fit.cols(p));
    }
    return size;
}

const PromptRows = struct {
    text: []const u8,
    w: usize,
    at: usize = 0,

    fn next(x: *PromptRows) ?[]const u8 {
        if (x.at > x.text.len) return null;
        const end = std.mem.indexOfScalarPos(u8, x.text, x.at, '\n') orelse x.text.len;
        const p = wrapPiece(x.text[x.at..end], x.w);
        x.at += p.len;
        while (x.at < end and x.text[x.at] == ' ') x.at += 1;
        if (x.at == end) x.at += 1;
        return p;
    }
};

fn promptRows(to: ?*Buf, text: []const u8, no: usize, folded: bool) void {
    var own = Buf.init(if (to == null) 1 << 20 else 1);
    defer own.free();
    const b = to orelse &own;
    const S = struct {
        fn printed(o: *Buf, whole: bool) void {
            if (o.len < 64 << 10 and !whole) return;
            put(o.items());
            o.truncate(0);
        }
    };
    defer if (to == null) S.printed(b, true);
    const w = promptWidth();
    const size = sizeOfPrompt(text, w);
    const hidden = size.rows -| rows_of_a_longer_one;
    const has_row = no > 0 and hidden > 0;
    const shown = if (has_row and folded) rows_of_a_longer_one else size.rows;
    var lb: [96]u8 = undefined;
    const s = if (hidden == 1) "" else "s";
    const more_ = if (screen.on) std.fmt.bufPrint(&lb, "Show more · {d} row{s} · /expand {d}", .{ hidden, s, no }) catch "" else std.fmt.bufPrint(&lb, "… {d} more row{s} · /expand {d}", .{ hidden, s, no }) catch "";
    const says = if (folded) more_ else "Show less";
    const clipped = says[0..clipCells(says, w)];
    const block = @max(size.widest, if (has_row) @min(fit.cols(more_), w) else 0) + 2;
    var it = PromptRows{ .text = text, .w = w };
    for (0..shown) |_| {
        const p = it.next().?;
        b.print("{s}▌{s}  ", .{ look.on(.live, .user, .{}), look.on(.strong, .user, .{ .bold = true }) });
        _ = fit.addRow(b, p, w);
        endPromptRow(b, block - fit.cols(p));
        if (to == null) S.printed(b, false);
    }
    if (!has_row) return;
    b.print("{s}▌  ", .{look.on(.live, .user, .{})});
    if (screen.on and to == null) b.print(screen.fold_mark, .{ no, shown });
    const button = if (screen.on) @min("Show more".len, clipped.len) else 0;
    b.print("{s}{s}{s}", .{ clipped[0..button], look.on(.quiet, .user, .{}), clipped[button..] });
    endPromptRow(b, block - fit.cols(clipped));
}

fn endPromptRow(b: *Buf, n: usize) void {
    if (look.tinted(.user)) lay.fill(b, n, spacesFill());
    b.print("{s}\n", .{reset()});
}

/// One line printed as given (it carries its own colors).
pub fn raw(s: []const u8) void {
    begin();
    closeSteps();
    above = if (s.len == 0) .blank else .row;
    put(s);
    put(reset());
    put("\n");
    flush();
}

const Own = struct { s: []const u8 };
pub fn asIs(s: []const u8) Own {
    return .{ .s = s };
}
const Lines = struct { s: []const u8 };
pub fn eachLine(s: []const u8) Lines {
    return .{ .s = s };
}

var arg_buf = Buf.init(4 << 20);

fn shownArg(s: []const u8, keep_lines: bool) []const u8 {
    const at = arg_buf.len;
    var rest = s;
    while (keep_lines) {
        const e = std.mem.indexOfScalar(u8, rest, '\n') orelse break;
        _ = fit.addRow(&arg_buf, rest[0..e], wide);
        arg_buf.byte('\n');
        rest = rest[e + 1 ..];
    }
    _ = fit.addRow(&arg_buf, rest, wide);
    return arg_buf.items()[at..];
}

fn isText(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| (p.size == .slice and p.child == u8) or (p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8),
        else => T == Own or T == Lines,
    };
}

fn Shown(comptime A: type) type {
    const fields = @typeInfo(A).@"struct".fields;
    var types: [fields.len]type = undefined;
    for (fields, &types) |x, *T| T.* = if (isText(x.type)) []const u8 else if (x.type == comptime_int) (if (x.defaultValue().? < 0) i64 else u64) else x.type;
    return @Tuple(&types);
}

fn shownArgs(a: anytype) Shown(@TypeOf(a)) {
    arg_buf.truncate(0);
    var out: Shown(@TypeOf(a)) = undefined;
    inline for (a, 0..) |x, i| {
        const T = @TypeOf(x);
        if (T == Own) {
            out[i] = x.s;
        } else if (T == Lines) {
            out[i] = shownArg(x.s, true);
        } else if (comptime isText(T)) {
            out[i] = shownArg(x, false);
        } else out[i] = x;
    }
    return out;
}

pub fn draftRow(o: *@import("buf.zig").Buf, start: usize, color_after: []const u8) void {
    const from = o.len;
    prompts.paint(o, draft, start, accent(), color_after);
    for (o.items()[from..]) |*c| if (c.* == '\n' or c.* == '\t') {
        c.* = ' ';
    };
}

pub fn note(comptime f: []const u8, a: anytype) void {
    noteAs(true, f, a);
}

/// `short`: project paths read as relative (not for the banner, which names the project).
pub fn noteAs(short: bool, comptime f: []const u8, a: anytype) void {
    if (crashed) return plainNote(f, a);
    begin();
    if (!oneshot) sep(.row) else put(muted());
    print_buf.truncate(0);
    print_buf.print(f, shownArgs(a));
    if (sink) |k| k.note(print_buf.items());
    var sb = Buf.init(print_buf.len + 16);
    defer sb.free();
    putLines(if (short) shorten(print_buf.items(), sb.extend(print_buf.len)) else print_buf.items(), .quiet, null);
    put(reset());
    put("\n");
    flush();
}

pub var crashed = false;

fn plainNote(comptime f: []const u8, a: anytype) void {
    const S = struct {
        var mem: [2][64 << 10]u8 = undefined;
    };
    arg_buf, print_buf = .{ .{ .base = &S.mem[0], .cap = S.mem[0].len }, .{ .base = &S.mem[1], .cap = S.mem[1].len } };
    print_buf.print(f ++ "\n", shownArgs(a));
    sys.show(sys.stderr, print_buf.items());
}

pub fn warn(comptime f: []const u8, a: anytype) void {
    begin();
    if (oneshot) return note(f, a);
    retryOver(false);
    sep(.row);
    print_buf.truncate(0);
    print_buf.print(f, shownArgs(a));
    if (sink) |k| k.note(print_buf.items());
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
    out_col = 0;
    out_esc = .none;
    bol = true;
    capture = &S.b;
    defer capture = null;
    @call(.auto, f, args);
    if (prose_line.on) prose_line.flush();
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

fn withAPastReply(s: []const u8) void {
    for (s) |c| {
        content(&.{c});
        var b = Buf.init(1 << 16);
        defer b.free();
        pastReply(&b, "# T\n```c\nint x;\n```\n| a | b |\n|---|---|\n| 1 | 2 |\n[open](http", 40);
        tt.expect(std.mem.endsWith(u8, b.items(), "[open](http\x1b[0m\n")) catch unreachable;
    }
    endMessage();
}

test "a saved reply drawn in the middle of a streamed one changes nothing in it" {
    const text = "# One **two**\n- [x] a `b` *c*\n```zig\nconst a = \"b\";\n```\n| k | v |\n|---|---|\n| 1 | 2 |\n[l](http://x) end";
    color = true;
    defer color = false;
    above = .blank;
    var want = Buf.init(1 << 16);
    defer want.free();
    want.add(try render(mdAll, .{text}));
    above = .blank;
    defer above = .blank;
    try tt.expectEqualStrings(want.items(), try render(withAPastReply, .{text}));
}

test "a reply: its mark, headings, bullets, code without its fences, tables, quotes" {
    try expectMd(" ● Title\n   • item bold and x\n     const a = 1; // **no**\n   plain * star\n   #include\n", "# Title\n- item **bold** and `x`\n```zig\nconst a = 1; // **no**\n```\nplain * star\n#include\n");
    try expectMd("   a  long name\n   " ++ "─" ** 12 ++ "\n   x  y\n ● after\n   │ q\n     | raw |\n", "| a | long name |\n|---|:---:|\n| `x` | **y** |\nafter\n> q\n```\n| raw |\n```\n");
    try expectMd(" ● -\n   2 * 3 = 6*\n", "-\n2 * 3 = 6*\n");
    try expectMd(" ● a\n\n     x\n\n       y\n   b\n", "a\n\n```\nx\n\n  y\n```\nb\n");
}

test "a reply that ends on its closing fence takes nothing from the next one" {
    try expectMd("     a\n", "```\na\n```");
    try expectMd("     x\n   end\n", "```\nx\n```\nend");
    try expectMd("     a\n", "```\na\n```");
    try expectMd(" ● first\n   second\n", "first\nsecond");
}

test "a run of blank lines in a reply is one, at its end none; in code each stays" {
    try expectMd(" ● a\n\n   b\n\n   • c\n\n   x\n   ─\n   1\n\n     p\n\n\n     q\n", "a\n\n\n\nb\n \n\n- c\n\n\n| x |\n|---|\n| 1 |\n\n\n```\np\n\n\nq\n```\n\n\n");
    try expectMd(" ● a\n", "a\n\n\n\n");
    try expectMd(" ● b\n", "b\n  \n\n   ");
}

test "a table's columns line up under wide characters and signs; ---: aligns right" {
    try expectMd("   Test   OK     Time\n   " ++ "─" ** 18 ++ "\n" ++
        "   解析   ✅        7\n" ++
        "   lexer  ❌ 🚀   120\n", "| Test | OK | Time |\n|---|---|---:|\n| 解析 | ✅ | 7 |\n| lexer | ❌ 🚀 | 120 |\n");
}

test "a table's row of dashes is a row, and a dash in a cell changes no column's side" {
    const rule = "\n   " ++ "─" ** 5 ++ "\n";
    try expectMd("   k   n" ++ rule ++ "   -   -\n   x  12\n   y   -\n", "| k | n |\n|---|---:|\n| - | - |\n| x | 12 |\n| y | - |\n");
    try expectMd("   k  n" ++ "\n   " ++ "─" ** 6 ++ "\n   -  ---\n", "| k | n |\n|---|---|\n| - | --- |\n");
}

test "a reply's rows end between words, a list item's later rows under its text; a long line of code never starts at the edge" {
    try expectMd(" ● • " ++ "alpha beta " ** 6 ++ "alpha\n     beta " ++ "alpha beta " ** 3 ++ "end\n     " ++ "x = 1; " ** 10 ++ "x =\n     1; " ++ "x = 1; " ** 2 ++ "x = 1;\n", "- " ++ "alpha beta " ** 10 ++ "end\n```\n" ++ "x = 1; " ** 14 ++ "\n```\n");
}

test "a long line of code: its rows end between words, further in than its first, and a string or comment keeps its color" {
    try expectMd("     - " ++ "word " ** 13 ++ "word\n       more\n", "```\n- " ++ "word " ** 14 ++ "more\n```\n");
    try expectMd("       gh " ++ "word " ** 12 ++ "word\n         moreover\n", "```sh\n  gh " ++ "word " ** 13 ++ "moreover\n```\n");
    color = true;
    defer color = false;
    const got = try render(mdAll, .{"```sh\ngh x # " ++ "word " ** 14 ++ "more\n```\n"});
    const row = got[std.mem.indexOfScalar(u8, got, '\n').? + 1 ..];
    try tt.expect(std.mem.indexOf(u8, row, look.on(.comment, .none, .{})) != null);
}

test "*text* is in italics; a star in a word, beside a space or with no end stays" {
    try expectMd(" ● everything except the list, very. and (so) end\n", "everything *except* the list, *very*. and (*so*) *end*\n");
    for ([_][]const u8{ "2 * 3 * 4", "a*b*c", "*.zig and *.c", "*args, **kwargs", "*a*b", "*open", "*a `b", "f(*p, *q)" }) |s| {
        const want = if (std.mem.eql(u8, s, "*args, **kwargs")) "*args, kwargs" else if (std.mem.eql(u8, s, "*a `b")) "*a b" else s;
        var a: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        try expectMd(try std.fmt.bufPrint(&a, " ● x {s}\n", .{want}), try std.fmt.bufPrint(&b, "x {s}\n", .{s}));
    }
    color = true;
    defer color = false;
    const got = try render(mdAll, .{"**a *b* c**\n"});
    try tt.expect(std.mem.indexOf(u8, got, look.on(.strong, .none, .{ .bold = true, .italic = true })) != null);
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

test "a star before a bracket keeps its place, and an address with a tab is no link" {
    try expectMd(" ● *[a] b\n", "*[a] b\n");
    try expectMd(" ● [a](x        y) b\n", "[a](x\ty) b\n");
}

test "a table with bytes that are no UTF-8 beside its marks" {
    try expectMd("   a   b\n   " ++ "─" ** 5 ++ "\n   ?x  ?\n   ??  y\n", "| a | b |\n|---|---|\n| \xe6**x** | \xf0`*` |\n| \xe6\xf0** | y |\n");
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
    backgrounded = std.mem.startsWith(u8, out, "started background ");
    tool(name, text);
    toolOutput(out, ok, 0);
}

fn forgetCalls() void {
    const tools = @import("tools.zig");
    tools.notes.truncate(0);
    tools.verdict = .{};
}

fn calledIs(want: []const u8, name: []const u8, text: []const u8, out: []const u8, ok: bool) !void {
    above = .blank;
    try tt.expectEqualStrings(want, try stripSgr(try render(called, .{ name, text, out, ok })));
}

test "a call is one row with what came of it; a failure has the lines that say why" {
    color = true;
    defer color = false;
    defer above = .blank;
    calls_kept.clear();
    long_prompts.n = 0;
    long_prompts.text.truncate(0);
    forgetCalls();
    try calledIs(" · read     a.zig                                               10 lines\n", "read", "a.zig", "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n", true);
    @import("tools.zig").notes.add("[lines 2-3 of 4; use offset=4 to continue]\n");
    try calledIs(" · read     a.zig                                         lines 2-3 of 4\n", "read", "a.zig", "2→b\nc\n[lines 2-3 of 4; use offset=4 to continue]", true);
    @import("tools.zig").notes.truncate(0);
    try calledIs(" ✓ run      make                                                all good\n", "bash", "make", "a\nb\nall good\n", true);
    try calledIs(" ✓ run      make  and 1 more line                                2 lines\n", "bash", "make\nls", "a\n" ++ "long " ** 9 ++ "\n", true);
    try calledIs(" · search   rg x                                              no matches\n", "bash", "rg x", "\n[exit 1]", false);
    try calledIs(" ✗ run      make                                                  exit 2\n     b: error: x\n     done\n     2 of 4 lines · /expand 1\n", "bash", "make", "a\nb: error: x\nc\ndone\n[exit 2]", false);
    try calledIs(" ✓ agent    look                                   1 request · ↑1.2k ↓10\n", "agent", "look", "Found it.\n[subagent: 1 requests, 1234 tokens in, 10 out; session (pass it as session for a follow-up): /tmp/x.jsonl]", true);
    try calledIs(" & run      sleep 9                              job 3 in the background\n", "bash", "&sleep 9", "started background job 3 (pid 14); output goes to /tmp/x. You are told when it exits", true);
    try calledIs(" ✓ run      echo -5                                                   -5\n", "bash", "echo -5", "-5\n", true);
    try calledIs(" ✓ run      echo =3=                                                 =3=\n", "bash", "echo =3=", "=3=\n", true);
    try calledIs(" ✓ agent    &x                                                    1 line\n", "agent", "&x", "Found it.", true);
    try calledIs(" ✗ !        ls                                                    failed\n     no\n", "!", "ls", "no", false);
    const tools = @import("tools.zig");
    try calledIs(" ✓ run      cat log                                              2 lines\n", "bash", "cat log", "a\n[still running after 3 s: background job 7 (pid 9)]", true);
    try calledIs(" · read     log                                                  2 lines\n", "read", "log", "a\n[lines 1-2 of 9; use offset=3 to continue]", true);
    const ended = "[background job 990 (make) exited with code 2; output in /tmp/x]\n";
    tools.addEnd(.{ .id = 990, .code = 2 }, "make");
    tools.own_at = ended.len;
    defer tools.own_at = 0;
    try calledIs(" ✗ job 990  make                                                  exit 2\n ✓ run      make                                                    fine\n", "bash", "make", ended ++ "fine\n", true);
    tools.addEnd(.{ .id = 2, .agent = true, .how = .done }, "look at it");
    try tt.expectEqualStrings(" ✓ agent 2  look at it                                    done · /expand\n", try stripSgr(try render(struct {
        fn f() void {
            above = .blank;
            background("[background agent 2 (look at it) is done; its answer:]\n## Summary\n- two files\n[background job 990 (make) exited with code 0; output in /tmp/x]\n");
        }
    }.f, .{})));
    try tt.expectEqualStrings("## Summary\n- two files\n[background job 990 (make) exited with code 0; output in /tmp/x]", calls_kept.get(calls_kept.count() - 1).output);
    try tt.expectEqualStrings("     a\n     b: error: x\n     c\n     done\n     [exit 2]\n", try stripSgr(try render(struct {
        fn f() void {
            above = .blank;
            expand(1);
        }
    }.f, .{})));
}

test "a change is a row and its diff; a planted key shows in neither; compact has the row alone" {
    color = true;
    forgetCalls();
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
    const T = struct {
        fn f() void {
            above = .blank;
            tool("edit", ".env");
            diff(".env", "a=1\nTOKEN=" ++ key ++ "\nb=2\n", "a=1\nTOKEN=" ++ "ghp_" ++ "z9Y8x7W6v5" ** 3 ++ "u4T3s2" ++ "\nb=2\n", false);
            toolOutput("edited", true, 0);
        }
    };
    const swapped = try stripSgr(try render(T.f, .{}));
    try tt.expect(std.mem.indexOf(u8, swapped, "ghp_") == null and std.mem.indexOf(u8, swapped, "+1 −1\n") != null);
    try tt.expect(std.mem.indexOf(u8, swapped, "      2 - TOKEN=[REDACTED]\n      2 + TOKEN=[REDACTED]\n          \\ the line above: a masked value changed\n") != null);
    view = .compact;
    try tt.expectEqual(@as(usize, 1), std.mem.count(u8, try render(S.f, .{false}), "\n"));
}

test "a question shows what the call writes as it is, and a key the file has only masked" {
    const tools = @import("tools.zig");
    color = true;
    const was = .{ redact.on, tools.mode };
    redact.on = true;
    tools.mode = .ask;
    defer {
        color = false;
        redact.on, tools.mode = was;
        dropChange();
        above = .blank;
    }
    const key = "ghp_" ++ "a1B2c3D4e5" ** 3 ++ "f6G7h8";
    const theirs = "ghp_" ++ "z9Y8x7W6v5" ** 3 ++ "u4T3s2";
    diff("a.sh", "token=" ++ theirs ++ "; old\n", "token=" ++ theirs ++ "; old\nx=" ++ key ++ "; rm -r build\n", true);
    _ = change.?.draw(&change_rows, 80, wide, false, spacesFill());
    const rows = try stripSgr(change_rows.items());
    try tt.expectEqualStrings("      1   token=[REDACTED]; old\n      2 + x=" ++ key ++ "; rm -r build", std.mem.trimEnd(u8, rows, " \n"));
    try tt.expectEqualStrings("", try render(printChange, .{&change.?}));

    var q = Question{ .text = "echo " ++ key ++ "; rm -r build" };
    tools.ask_tool = "bash";
    dropChange();
    for (0..11) |w| {
        _ = askMake(&q, w);
        try tt.expect(q.form == .none and ask_rows.len > 0);
    }
    _ = askMake(&q, 100);
    try tt.expect(std.mem.indexOf(u8, try stripSgr(ask_rows.items()), "echo " ++ key ++ "; rm -r build") != null);
}

test "copy: last code block and OSC 52" {
    try tt.expectEqualStrings("b = 2\n", lastCodeBlock("x\n```py\na = 1\n```\ntext\n```\nb = 2\n```\n").?);
    try tt.expect(lastCodeBlock("no code\n```\nunclosed") == null);
    try tt.expectEqualStrings("\x1b]52;c;aGk=\x07", try render(clipboard, .{"hi"}));
}

test "~ stands for the home folder and what is in it, not for a folder beside it" {
    const was = sys.envp;
    defer sys.envp = was;
    var b: [64]u8 = undefined;
    for ([_][*:0]const u8{ "HOME=/home/al", "HOME=/home/al/" }) |home| {
        sys.envp = &.{home};
        for ([_][2][]const u8{ .{ "/home/alice/x", "/home/alice/x" }, .{ "/home/al/x", "~/x" }, .{ "/home/al", "~" }, .{ "/srv/home/al", "/srv/home/al" } }) |c| try tt.expectEqualStrings(c[1], homeShort(c[0], &b));
    }
    sys.envp = &.{"HOME=/"};
    try tt.expectEqualStrings("/x", homeShort("/x", &b));
}

test "paths under the project are shown relative" {
    cwd = "/home/u/proj";
    defer cwd = "";
    var b: [128]u8 = undefined;
    try tt.expectEqualStrings("src/a.zig and cd . && ls", shorten("/home/u/proj/src/a.zig and cd /home/u/proj && ls", &b));
    try tt.expectEqualStrings("/home/u/project/x", shorten("/home/u/project/x", &b)); // not a prefix match
    for ([_][]const u8{ "/home/u/proj/backup/home/u/proj/a.txt", "/mnt/home/u/proj/a.txt", "cat /mnt/home/u/proj", "a.d/home/u/proj/x", "\u{e9}/home/u/proj/x" }, [_][]const u8{ "backup/home/u/proj/a.txt", "/mnt/home/u/proj/a.txt", "cat /mnt/home/u/proj", "a.d/home/u/proj/x", "\u{e9}/home/u/proj/x" }) |s, want| try tt.expectEqualStrings(want, shorten(s, &b));
    try tt.expectEqualStrings("(a) \"b\" X=c:d", shorten("(/home/u/proj/a) \"/home/u/proj/b\" X=/home/u/proj/c:/home/u/proj/d", &b));
}

test "a question's rows: nothing hidden, wrapped at words and between commands, with a mark" {
    const T = struct {
        fn is(w: usize, s: []const u8, want: []const u8) !void {
            var o = Buf.init(1 << 16);
            defer o.free();
            const n = askRows(&o, s, w);
            try tt.expectEqualStrings(want, o.items());
            try tt.expectEqual(n, std.mem.count(u8, want, "\n"));
        }
    };
    try T.is(13, "echo abcdefghijklm", "  echo \n↳ abcdefghij\n↳ klm\n");
    try T.is(80, "make && git push", "  make && git push\n");
    try T.is(18, "make a && git push; echo 'a; b' | cat", "  make a \n↳ && git push; \n↳ echo 'a; b' \n↳ | cat\n");
    try T.is(80, "a\x1b\u{202e}\xffb\u{9b}" ++ " " ** 41 ++ "c\n\n \n\n\nd\te" ++ " " ** 40 ++ "f", "  a\\u{1b}\\u{202e}\\x{ff}b\\u{9b}[41 spaces]c\n  [4 blank lines]\n  d    e" ++ " " ** 40 ++ "f\n");
    try T.is(80, "\xff", "  \\x{ff}\n");
    try T.is(11, "漢漢漢漢漢", "  漢漢漢漢\n↳ 漢\n");
    try T.is(80, "echo\n↳ rm x", "  echo\n  ↳ rm x\n");
}

const hostile = "a\x1b[31;7331mb\x1b]52;c;aGk=\x07c\x08\rd\u{9b}2Je\x7ff\xffg\nh";

test "what a note, a warning or an error names prints as text on its own row; awl's colors and line ends stay" {
    const was = oneshot;
    defer oneshot = was;
    for ([_]bool{ false, true }) |x| {
        oneshot = x;
        above = .blank;
        defer above = .blank;
        const want = "a [31;7331mb ]52;c;aGk= c  d 2Je f?g h is too large\n";
        try tt.expectEqualStrings(want, try render(note, .{ "{s} is too large", .{hostile} }));
        above = .blank;
        try tt.expectEqualStrings(want, try render(warn, .{ "{s} is too large", .{hostile} }));
        above = .blank;
        try tt.expectEqualStrings(want, try render(err, .{ "{s} is too large", .{hostile} }));
        for ([_]*const fn ([]const u8) void{
            struct {
                fn f(s: []const u8) void {
                    note("{s}", .{s});
                }
            }.f,
            struct {
                fn f(s: []const u8) void {
                    warn("{s}", .{s});
                }
            }.f,
        }) |f| {
            above = .blank;
            try tt.expectEqualStrings("fatal: x ✓ run make\n", try render(f, .{"fatal: x\n✓ run make"}));
        }
        above = .blank;
        try tt.expectEqualStrings("\x1b[31mx 1\n2 y\x1b[0m\n", try render(note, .{ "{s}x {s}{s} y{s}", .{ asIs("\x1b[31m"), eachLine("1\n"), "2", asIs("\x1b[0m") } }));
        above = .blank;
        try tt.expectEqualStrings("one\ntwo 5   7\n", try render(note, .{ "{s}{d:>4}", .{ eachLine("one\ntwo 5"), 7 } }));
    }
}

test "long notes are printed whole" {
    above = .blank;
    defer above = .blank;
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
