const std = @import("std");
const sys = @import("sys.zig");
const ui = @import("ui.zig");
const fit = @import("fit.zig");
const look = @import("look.zig");
const calls = @import("calls.zig");
const ledger = @import("ledger.zig");
const screen = @import("screen.zig");
const terminal = @import("terminal.zig");
const vector = @import("vector.zig");
const Buf = @import("buf.zig").Buf;
const dash = @import("dash.zig");

pub var on = false;

var call = calls.Call{};
var running = false;
var texts = Buf.init(2 * calls.cap);
var loaded: u64 = 0;

const Section = struct {
    label: []const u8 = "",
    lines: usize = 0,
    key: u8 = 0,
    text: []const u8 = "",
    kind: Kind = .output,
    from: usize = 0,
    rows: usize = 0,
};
const Kind = enum { input, output, notes, diff, none };
var sections: [4]Section = undefined;
var n_sections: usize = 0;
var rows = Buf.init(64 << 20);
var ends = Buf.init(16 << 20);
var top: usize = 0;
var room: usize = 1;
var frame = Buf.init(1 << 20);
var last_frame = Buf.init(1 << 20);

const Act = union(enum) { close, before, after, copy: u8 };
const Hit = struct { y: usize, from: usize, to: usize, act: Act };
var hits: [8]Hit = undefined;
var n_hits: usize = 0;
var copied: u8 = 0;
var copied_until: u64 = 0;
var pasting = false;

const out = dash.out;

pub fn newest() u32 {
    if (ui.runningCall()) |c| return c.id;
    var thought: u32 = 0;
    var i = calls.count();
    while (calls.beside(i, .before)) |k| : (i = k) {
        const c = calls.get(k);
        if (!c.thought) return c.id;
        if (thought == 0) thought = c.id;
    }
    return thought;
}

pub fn show(id: u32) bool {
    if (!find(id)) return false;
    top = 0;
    copied = 0;
    return true;
}

pub fn open() void {
    on = true;
    ui.sceneEnd();
    if (!screen.on) {
        terminal.enterAlt(out);
        out(screen.mouse_on);
    }
    out(vector.hide());
    again();
}

pub fn again() void {
    out("\x1b[?25l\x1b[H\x1b[2J");
    last_frame.reset();
    draw();
}

pub fn close() void {
    on = false;
    out("\x1b[0m\x1b[H\x1b[2J\x1b[?25h");
    if (!screen.on) {
        out(screen.mouse_off);
        terminal.leaveAlt(out);
    }
    forget();
}

pub fn forget() void {
    for ([_]*Buf{ &texts, &rows, &ends, &frame, &last_frame }) |b| b.free();
    call = .{};
    running = false;
    pasting = false;
    loaded = 0;
    n_sections = 0;
    n_hits = 0;
}

pub fn loop(next: dash.Next) void {
    while (true) {
        tick();
        if (feed(next(200))) return;
    }
}

pub fn tick() void {
    if (running) _ = find(call.id);
    draw();
}

fn find(id: u32) bool {
    if (ui.runningCall()) |c| if (c.id == id) {
        take(c, true);
        return true;
    };
    const i = calls.index(id) orelse {
        running = false;
        return false;
    };
    take(calls.get(i), false);
    return true;
}

fn take(c: calls.Call, now_running: bool) void {
    var h = std.hash.Wyhash.init(c.id);
    h.update(c.output);
    h.update(&.{@intFromBool(now_running)});
    const is = h.final();
    const same = is == loaded and call.id == c.id;
    const was = .{ call.input, call.diff, call.output };
    call = c;
    running = now_running;
    if (same) {
        call.input, call.diff, call.output = was;
        return;
    }
    loaded = is;
    rows_width = 0;
    texts.truncate(0);
    for ([_][]const u8{ c.input, c.diff, c.output }) |s| texts.add(s);
    const s = texts.items();
    call.input = s[0..c.input.len];
    call.diff = s[c.input.len..][0..c.diff.len];
    call.output = s[c.input.len + c.diff.len ..];
}

const Names = struct { []const u8, []const u8 };
fn labels(name: []const u8) Names {
    const eq = std.mem.eql;
    if (eq(u8, name, "bash") or eq(u8, name, "!")) return .{ "command", "output" };
    if (eq(u8, name, "read") or eq(u8, name, "write") or eq(u8, name, "edit")) return .{ "path", if (eq(u8, name, "read")) "text" else "result" };
    if (eq(u8, name, "agent") or eq(u8, name, "agy")) return .{ "prompt", "answer" };
    if (eq(u8, name, "advisor") or eq(u8, name, "question")) return .{ "question", "answer" };
    if (eq(u8, name, "propose_plan")) return .{ "plan", "answer" };
    if (eq(u8, name, "fetch")) return .{ "address", "text" };
    if (eq(u8, name, "todo")) return .{ "progress", "plan" };
    if (eq(u8, name, "thought")) return .{ "", "thought" };
    return .{ "arguments", "result" };
}

fn lineCount(s: []const u8) usize {
    const t = std.mem.trimEnd(u8, s, "\n");
    return if (t.len == 0) 0 else std.mem.count(u8, t, "\n") + 1;
}

var rows_width: usize = 0;
fn make(w: usize) void {
    if (rows_width == w) return;
    rows_width = w;
    const at_end = top > 0 and top >= lastTop();
    rows.truncate(0);
    ends.truncate(0);
    n_sections = 0;
    const names = labels(call.name.get());
    if (call.input.len > 0) section(.{ .label = names[0], .key = 'c', .text = call.input, .kind = .input }, w);
    if (call.ok and call.diff.len > 0) {
        section(.{ .label = "diff", .key = 'o', .text = call.diff, .kind = .diff }, w);
    } else {
        const own = call.output[call.own[0]..call.own[1]];
        const n = lineCount(own);
        if (n > 0) {
            const shown = if (running) @import("tools.zig").running.shown else n;
            section(.{ .label = if (running) "newest output" else names[1], .key = 'o', .text = own, .lines = shown }, w);
        } else section(.{ .label = names[1], .text = if (running) "nothing yet" else "nothing", .kind = .none }, w);
        if (call.diff.len > 0) section(.{ .label = "diff, not made", .key = 'd', .text = call.diff, .kind = .diff }, w);
    }
    const notes = std.mem.trim(u8, call.output[call.own[1]..], "\n");
    const said = std.mem.startsWith(u8, notes, "[exit ") and std.mem.indexOfScalar(u8, notes, '\n') == null;
    if (notes.len > 0 and !said and call.diff.len == 0) section(.{ .label = "awl's notes", .text = notes, .kind = .notes }, w);
    top = if (at_end) lastTop() else @min(top, lastTop());
}

fn total() usize {
    return ends.len / 4;
}

fn lastTop() usize {
    return total() -| room;
}

fn endRow() void {
    rows.byte('\n');
    const e: u32 = @intCast(rows.len);
    ends.add(std.mem.asBytes(&e));
}

fn rowAt(i: usize) []const u8 {
    const e = ends.items();
    const from = if (i == 0) 0 else std.mem.bytesToValue(u32, e[(i - 1) * 4 ..][0..4]);
    return rows.items()[from .. std.mem.bytesToValue(u32, e[i * 4 ..][0..4]) - 1];
}

const indent = 3;

fn section(s0: Section, w: usize) void {
    var s = s0;
    if (n_sections > 0) endRow();
    s.from = total();
    endRow();
    const text = std.mem.trimEnd(u8, s.text, "\n");
    var b = Buf.init(16 * text.len + 64);
    defer b.free();
    switch (s.kind) {
        .input => spell(&b, text),
        .diff => b.add(text),
        else => b.truncate(ui.plainText(b.extend(8 * text.len), text)),
    }
    const wide = @max(w -| indent, 8);
    var it = std.mem.splitScalar(u8, b.items(), '\n');
    while (it.next()) |l| if (s.kind == .diff) diffRows(l, w) else textRows(l, wide, s.kind);
    s.rows = total() - s.from - 1;
    sections[n_sections] = s;
    n_sections += 1;
}

fn spell(b: *Buf, s: []const u8) void {
    var i: usize = 0;
    var col: usize = 0;
    while (i < s.len) {
        if (s[i] == '\n') {
            b.byte('\n');
            col = 0;
            i += 1;
        } else if (s[i] == '\t') {
            const k = 8 - col % 8;
            b.add("        "[0..k]);
            col += k;
            i += 1;
        } else {
            var pb: [16]u8 = undefined;
            const p = fit.spelled(s, i, &pb) orelse fit.piece(s, i, col, false);
            b.add(p.show orelse s[i .. i + p.len]);
            col += p.cols;
            i += p.len;
        }
    }
}

fn textRows(l: []const u8, w: usize, kind: Kind) void {
    const style = ui.sty(switch (kind) {
        .none, .notes => .quiet,
        else => .text,
    });
    var r = l;
    var first = true;
    while (true) : (first = false) {
        const mark = kind == .input and !first;
        rows.add(" " ** indent);
        if (mark) rows.print("{s}↳ ", .{ui.sty(.quiet)});
        rows.add(style);
        const have = if (mark) w - 2 else w;
        var k = fit.prefix(r, have);
        if (k < r.len) if (std.mem.lastIndexOfScalar(u8, r[0..k], ' ')) |i| if (i > k / 2) {
            k = i + 1;
        };
        _ = fit.addRow(&rows, r[0..k], have);
        endRow();
        r = r[k..];
        if (r.len == 0) return;
    }
}

fn diffRows(l: []const u8, w: usize) void {
    const text = std.mem.trimEnd(u8, l, " ");
    const gutter = gutterOf(text, w);
    var r = text;
    const indented = std.mem.trimStart(u8, text, " ");
    const base = lastStyle(indented[0..if (indented.len > 0) fit.escape(indented, 0) else 0]) orelse "";
    var style = base;
    var first = true;
    while (true) : (first = false) {
        if (!first) {
            rows.add(base);
            for (0..gutter) |_| rows.byte(' ');
            rows.add(style);
        }
        const k = ui.clipCells(r, if (first) w else w - gutter);
        rows.add(r[0..k]);
        style = lastStyle(r[0..k]) orelse style;
        r = r[k..];
        const done = k == 0 or blank(r);
        if (!(first and done) and ui.color) rows.print("{s}\x1b[K\x1b[0m", .{base});
        endRow();
        if (done) return;
    }
}

fn gutterOf(l: []const u8, w: usize) usize {
    var cols: usize = 0;
    var digits: usize = 0;
    var i: usize = 0;
    while (i < l.len) {
        const k = fit.escape(l, i);
        if (k == 0) {
            const digit = std.ascii.isDigit(l[i]);
            if (!digit and (digits > 0 or l[i] != ' ')) break;
            digits += @intFromBool(digit);
            cols += 1;
        }
        i += @max(k, 1);
    }
    return if (digits > 0 and cols + 3 + 10 <= w) cols + 3 else 0;
}

fn lastStyle(s: []const u8) ?[]const u8 {
    var last: ?[]const u8 = null;
    var i: usize = 0;
    while (i < s.len) {
        const k = fit.escape(s, i);
        if (k > 2 and s[i + k - 1] == 'm') last = s[i .. i + k];
        i += @max(k, 1);
    }
    return last;
}

fn blank(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const k = fit.escape(s, i);
        if (k == 0 and s[i] != ' ') return false;
        i += @max(k, 1);
    }
    return true;
}

fn draw() void {
    if (copied != 0 and sys.nowNs() >= copied_until) copied = 0;
    _ = compose(sys.termCols(), sys.termRows());
    if (std.mem.eql(u8, frame.items(), last_frame.items())) return;
    out("\x1b[?2026h");
    out(frame.items());
    out("\x1b[?2026l");
    last_frame.truncate(0);
    last_frame.add(frame.items());
}

pub fn compose(w: usize, h: usize) []const u8 {
    room = @max(h -| 2, 1);
    make(@max(w -| 1, 1));
    top = @min(top, lastTop());
    n_hits = 0;
    const b = &frame;
    b.truncate(0);
    title(b, w);
    var sec: usize = 0;
    for (0..room) |y| {
        const i = top + y;
        b.print("\x1b[{d};1H\x1b[0m\x1b[K", .{y + 2});
        if (i >= total()) continue;
        while (sec + 1 < n_sections and sections[sec + 1].from <= i) sec += 1;
        if (y == 0 or sections[sec].from == i) heading(b, &sections[sec], y + 2, w) else b.add(rowAt(i));
    }
    b.print("\x1b[{d};1H\x1b[0m\x1b[K", .{h});
    if (h > 2) footer(b, w, h);
    b.add("\x1b[0m");
    return b.items();
}

fn title(b: *Buf, w: usize) void {
    var pb: [48]u8 = undefined;
    b.add("\x1b[1;1H\x1b[0m\x1b[K");
    const at = place();
    ledger.row(b, .{
        .mark = call.mark.get(),
        .role = call.role,
        .verb = call.verb.get(),
        .text = std.fmt.bufPrint(&pb, "step {d} of {d}", .{ at[0], at[1] }) catch "",
        .text_role = .quiet,
        .result = &.{.{ .s = if (running) "running" else call.result.get(), .role = if (call.role == .bad or call.role == .you) call.role else .quiet }},
        .ms = call.ms,
        .clock = running,
        .color = ui.color,
    }, w);
}

fn place() [2]usize {
    var n: usize = 0;
    var mine: usize = 0;
    var i: ?usize = calls.beside(calls.count(), .before);
    const live = ui.runningCall();
    if (live) |c| {
        n = 1;
        if (c.id == call.id) mine = 1;
    }
    while (i) |k| : (i = calls.beside(k, .before)) {
        n += 1;
        if (calls.get(k).id == call.id) mine = n;
    }
    return .{ n + 1 - @max(mine, 1), n };
}

fn hit(y: usize, from: usize, to: usize, a: Act) void {
    if (n_hits == hits.len) return;
    hits[n_hits] = .{ .y = y, .from = from, .to = to, .act = a };
    n_hits += 1;
}

fn heading(b: *Buf, s: *const Section, y: usize, w: usize) void {
    var lb: [64]u8 = undefined;
    const label = if (s.lines > 0) std.fmt.bufPrint(&lb, "{s} · {d} line{s}", .{ s.label, s.lines, if (s.lines == 1) "" else "s" }) catch s.label else s.label;
    const m = ledger.measure(w);
    b.print("{s} ── {s}{s}{s} ", .{ ui.sty(.faint), ui.sty(.quiet), fit.row(label, m -| 5), ui.sty(.faint) });
    var col = 5 + @min(fit.cols(label), m -| 5);
    var wb: [16]u8 = undefined;
    const done = copied == s.key and s.key != 0;
    const word = if (s.key == 0) "" else if (done) " copied " else std.fmt.bufPrint(&wb, " {c} copy ", .{s.key}) catch "";
    const from = m -| word.len;
    if (word.len > 0 and from < col + 1) return;
    while (col + 1 < from) : (col += 1) b.add("─");
    if (word.len == 0) return;
    b.print("{s} {s}{s}{s}", .{ if (ui.color) "\x1b[0m" else "", if (ui.color) look.chip(if (done) .ok else .live) else "", word, if (ui.color) "\x1b[0m" else "" });
    hit(y, from + 1, from + word.len, .{ .copy = s.key });
}

fn footer(b: *Buf, w: usize, h: usize) void {
    var col: usize = 1;
    var pb: [64]u8 = undefined;
    const more = lastTop();
    const items = [_]struct { s: []const u8, act: ?Act }{
        .{ .s = "Esc back", .act = .close },
        .{ .s = if (step(.before) != null) "← older" else "", .act = .before },
        .{ .s = if (step(.after) != null) "→ newer" else "", .act = .after },
        .{ .s = if (more > 0) std.fmt.bufPrint(&pb, "↑ ↓ PgUp PgDn · {d}%", .{top * 100 / more}) catch "" else "", .act = null },
    };
    b.print(" {s}", .{ui.sty(.quiet)});
    for (items, 0..) |x, i| {
        const n = fit.cols(x.s);
        if (n == 0) continue;
        const gap: usize = if (i > 0) 3 else 0;
        if (col + gap + n >= w) break;
        if (i > 0) b.add(" · ");
        col += gap;
        b.add(x.s);
        if (x.act) |a| hit(h, col + 1, col + n, a);
        col += n;
    }
}

fn step(by: calls.Side) ?u32 {
    const live = ui.runningCall();
    if (live != null and live.?.id == call.id) {
        if (by == .after) return null;
        return if (calls.beside(calls.count(), .before)) |i| calls.get(i).id else null;
    }
    if (calls.index(call.id)) |i| if (calls.beside(i, by)) |k| return calls.get(k).id;
    return if (by == .after and live != null) live.?.id else null;
}

pub fn feed(k: dash.Key) bool {
    if (k == .paste_start or k == .paste_end) {
        pasting = k == .paste_start;
        return false;
    }
    if (pasting and k != .eof) return false;
    switch (k) {
        .none => {},
        .eof, .esc => return true,
        .left => return act(.before),
        .right => return act(.after),
        .up => top -|= 1,
        .down => top = @min(top + 1, lastTop()),
        .pgup => top -|= @max(room -| 2, 1),
        .pgdn => top = @min(top + @max(room -| 2, 1), lastTop()),
        .home => top = 0,
        .end => top = lastTop(),
        .ctrl => |c| return c == 3 or c == 24,
        .char => |c| switch (c) {
            'q' => return true,
            'c', 'o', 'd' => return act(.{ .copy = c }),
            else => {},
        },
        .mouse => |m| switch (m.button) {
            64 => top -|= 3,
            65 => top = @min(top + 3, lastTop()),
            0 => if (m.up) for (hits[0..n_hits]) |x| if (x.y == m.y and m.x >= x.from and m.x <= x.to) return act(x.act),
            else => {},
        },
        else => {},
    }
    return false;
}

fn act(a: Act) bool {
    switch (a) {
        .close => return true,
        .before => if (step(.before)) |id| {
            _ = show(id);
        },
        .after => if (step(.after)) |id| {
            _ = show(id);
        },
        .copy => |key| for (sections[0..n_sections]) |*s| if (s.key == key) copy(s),
    }
    return false;
}

fn asSeen(b: *Buf, s: []const u8) void {
    var t = Buf.init(s.len + 64);
    defer t.free();
    t.add(s);
    t.truncate(fit.plain(t.items()));
    var rest: []const u8 = t.items();
    while (rest.len > 0) {
        const k = std.mem.indexOfAny(u8, rest, "\n\t") orelse rest.len;
        _ = fit.add(b, rest[0..k], std.math.maxInt(usize));
        if (k == rest.len) return;
        b.byte(rest[k]);
        rest = rest[k + 1 ..];
    }
}

fn copy(s: *const Section) void {
    var b = Buf.init(4 * s.text.len + 64);
    defer b.free();
    switch (s.kind) {
        .input => b.add(s.text),
        .diff => {
            b.add(s.text);
            b.truncate(fit.plain(b.items()));
        },
        else => asSeen(&b, s.text),
    }
    ui.clipboard(b.items());
    copied = s.key;
    copied_until = sys.nowNs() + 2 * std.time.ns_per_s;
}
