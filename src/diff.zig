const std = @import("std");
const Buf = @import("buf.zig").Buf;
const fit = @import("fit.zig");
const lex = @import("lex.zig");
const look = @import("look.zig");
const redact = @import("redact.zig");
const source = @import("source.zig");

pub const Opts = struct {
    path: []const u8 = "",
    context: usize = 1,
    rows: usize = std.math.maxInt(usize),
    cols: usize = 100,
    whole: bool = false,
    fill: bool = false,
    first: usize = 1,
    color: bool = true,
    masked_file: ?[]const u8 = null,
    masked_new: ?[]const u8 = null,
    edge: bool = false,
    sources: bool = false,
    numbers: bool = true,
};
pub const Facts = struct { plus: usize = 0, minus: usize = 0, places: usize = 0, hidden: usize = 0, cut: usize = 0 };

const Kind = enum(u8) { same, del, add };
const Op = struct { kind: Kind, a: u32, b: u32 };
const Lines = struct {
    s: []const u8,
    at: []align(1) const u32,
    fn n(l: Lines) usize {
        return l.at.len - 1;
    }
    fn get(l: Lines, i: usize) []const u8 {
        return std.mem.trimEnd(u8, l.whole(i), "\n");
    }
    fn whole(l: Lines, i: usize) []const u8 {
        return l.s[l.at[i]..l.at[i + 1]];
    }
};

fn split(s: []const u8, b: *Buf) Lines {
    var i: usize = 0;
    b.add(std.mem.asBytes(&@as(u32, 0)));
    while (i < s.len) {
        i = if (std.mem.indexOfScalarPos(u8, s, i, '\n')) |e| e + 1 else s.len;
        b.add(std.mem.asBytes(&@as(u32, @intCast(i))));
    }
    return .{ .s = s, .at = @as([*]align(1) const u32, @ptrCast(b.items().ptr))[0 .. b.len / 4] };
}

const most = 128;
const reach = 400;
var table: [most + 1][most + 1]u8 = undefined;

const Walk = struct {
    x: Lines,
    y: Lines,
    ops: *Buf,

    fn op(w: *Walk, k: Kind, a: usize, b: usize) void {
        w.ops.add(std.mem.asBytes(&Op{ .kind = k, .a = @intCast(a), .b = @intCast(b) }));
    }
    fn eq(w: *const Walk, i: usize, j: usize) bool {
        return std.mem.eql(u8, w.x.whole(i), w.y.whole(j));
    }

    fn run(w: *Walk) void {
        var i: usize = 0;
        var j: usize = 0;
        while (true) {
            while (i < w.x.n() and j < w.y.n() and w.eq(i, j)) : ({
                i += 1;
                j += 1;
            }) w.op(.same, i, j);
            if (i == w.x.n() and j == w.y.n()) return;
            const e = w.agree(i, j);
            w.place(i, e[0], j, e[1]);
            i = e[0];
            j = e[1];
        }
    }

    fn agree(w: *const Walk, i: usize, j: usize) [2]usize {
        const nx = w.x.n();
        const ny = w.y.n();
        var d: usize = 1;
        while (d <= reach) : (d += 1) {
            var k: usize = 0;
            while (k <= d) : (k += 1) {
                const a = i + k;
                const b = j + d - k;
                if (a > nx or b > ny) continue;
                var m: usize = 0;
                while (m < 3 and a + m < nx and b + m < ny and w.eq(a + m, b + m)) m += 1;
                if (m == 3 or (a + m == nx and b + m == ny)) return .{ a, b };
            }
        }
        var suf: usize = 0;
        while (suf < nx - i and suf < ny - j and w.eq(nx - 1 - suf, ny - 1 - suf)) suf += 1;
        return .{ nx - suf, ny - suf };
    }

    fn place(w: *Walk, a0: usize, a1: usize, b0: usize, b1: usize) void {
        const n = a1 - a0;
        const m = b1 - b0;
        if (n > most or m > most) {
            for (a0..a1) |i| w.op(.del, i, b0);
            for (b0..b1) |j| w.op(.add, a1, j);
            return;
        }
        var i = n + 1;
        while (i > 0) {
            i -= 1;
            var j = m + 1;
            while (j > 0) {
                j -= 1;
                table[i][j] = if (i == n or j == m) 0 else if (w.eq(a0 + i, b0 + j)) table[i + 1][j + 1] + 1 else @max(table[i + 1][j], table[i][j + 1]);
            }
        }
        i = 0;
        var j: usize = 0;
        while (i < n or j < m) {
            if (i < n and j < m and w.eq(a0 + i, b0 + j)) {
                w.op(.same, a0 + i, b0 + j);
                i += 1;
                j += 1;
            } else if (j == m or (i < n and table[i + 1][j] >= table[i][j + 1])) {
                w.op(.del, a0 + i, b0 + j);
                i += 1;
            } else {
                w.op(.add, a0 + i, b0 + j);
                j += 1;
            }
        }
    }
};

const Mask = std.StaticBitSet(1024);
const Token = struct { a: u16, b: u16 };

fn tokens(s: []const u8, out: *[96]Token) []Token {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < out.len) : (n += 1) {
        const a = i;
        const w = part(s[i]);
        i += 1;
        while (w != 0 and i < s.len and part(s[i]) == w) i += 1;
        out[n] = .{ .a = @intCast(a), .b = @intCast(i) };
    }
    return out[0..n];
}
fn part(c: u8) u8 {
    return if (std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80) 1 else if (c == ' ') 2 else 0;
}

fn words(x: []const u8, y: []const u8, mx: *Mask, my: *Mask) bool {
    if (x.len > 1024 or y.len > 1024) return false;
    var tx: [96]Token = undefined;
    var ty: [96]Token = undefined;
    const p = tokens(x, &tx);
    const q = tokens(y, &ty);
    if (p.len == tx.len or q.len == ty.len) return false;
    const eq = struct {
        fn f(s: []const u8, a: Token, t: []const u8, b: Token) bool {
            return std.mem.eql(u8, s[a.a..a.b], t[b.a..b.b]);
        }
    }.f;
    var i = p.len + 1;
    while (i > 0) {
        i -= 1;
        var j = q.len + 1;
        while (j > 0) {
            j -= 1;
            table[i][j] = if (i == p.len or j == q.len) 0 else if (eq(x, p[i], y, q[j])) table[i + 1][j + 1] + 1 else @max(table[i + 1][j], table[i][j + 1]);
        }
    }
    mx.* = Mask.initEmpty();
    my.* = Mask.initEmpty();
    var kept: usize = 0;
    i = 0;
    var j: usize = 0;
    while (i < p.len or j < q.len) {
        if (i < p.len and j < q.len and eq(x, p[i], y, q[j])) {
            if (x[p[i].a] != ' ') kept += p[i].b - p[i].a;
            i += 1;
            j += 1;
        } else if (j == q.len or (i < p.len and table[i + 1][j] >= table[i][j + 1])) {
            mx.setRangeValue(.{ .start = p[i].a, .end = p[i].b }, true);
            i += 1;
        } else {
            my.setRangeValue(.{ .start = q[j].a, .end = q[j].b }, true);
            j += 1;
        }
    }
    join(x, mx);
    join(y, my);
    mx.setRangeValue(.{ .start = 0, .end = std.mem.indexOfNone(u8, x, " \t") orelse x.len }, false);
    my.setRangeValue(.{ .start = 0, .end = std.mem.indexOfNone(u8, y, " \t") orelse y.len }, false);
    return kept * 10 >= 4 * @min(solid(x), solid(y)) and kept > 0;
}
fn join(s: []const u8, m: *Mask) void {
    var i: usize = 1;
    while (i < s.len) : (i += 1) {
        const a = i;
        while (i < s.len and s[i] == ' ' and !m.isSet(i)) i += 1;
        if (i > a and i < s.len and m.isSet(i) and m.isSet(a - 1)) m.setRangeValue(.{ .start = a, .end = i }, true);
    }
}
fn solid(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| n += @intFromBool(c != ' ' and c != '\t');
    return n;
}

const margin = 3;

fn piece(s: []const u8, i: usize, col: usize, b: *[16]u8) fit.Piece {
    if (s[i] != '\t') if (fit.spelled(s, i, b)) |p| return p;
    return fit.piece(s, i, col, false);
}

fn colsOf(s: []const u8) usize {
    var b: [16]u8 = undefined;
    var col: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const p = piece(s, i, col, &b);
        col += p.cols;
        i += p.len;
    }
    return col;
}

pub const Paint = struct { st: lex.State = .{}, kind: lex.Kind = .plain, end: usize = 0 };

pub fn rowEnd(s: []const u8, from: usize, w: usize) usize {
    var b: [16]u8 = undefined;
    var i = from;
    var col: usize = 0;
    var text = false;
    var space: ?usize = null;
    var sign: ?usize = null;
    while (i < s.len) {
        const c = s[i];
        const p = piece(s, i, col, &b);
        if (col + p.cols > w and col > 0) return if (text and c == ' ') i else space orelse sign orelse i;
        col += p.cols;
        i += p.len;
        if (c == ' ' or c == '\t') {
            if (text and !(space != null and opensComment(s[space.?..i]))) space = i;
        } else {
            text = true;
            if (col * 2 > w and std.mem.indexOfScalar(u8, "/,;=&|?", c) != null) sign = i;
        }
    }
    return s.len;
}

fn opensComment(s: []const u8) bool {
    const t = std.mem.trim(u8, s, " \t");
    return std.mem.eql(u8, t, "#") or std.mem.eql(u8, t, "//") or std.mem.eql(u8, t, "--");
}

pub fn code(b: *Buf, s: []const u8, from: usize, to: usize, w: usize, lang: lex.Lang, paint: *Paint, base: look.Role, tint: look.Tint, mark: ?*const Mask, cut: bool, color: bool) [2]usize {
    var i = from;
    var col: usize = 0;
    var role = base;
    var t = tint;
    if (color) b.add(look.on(role, t, .{}));
    var keep: [2]usize = .{ b.len, 0 };
    var pb: [16]u8 = undefined;
    while (i < to) {
        while (paint.end <= i) paint.end += lex.next(s[paint.end..], lang, &paint.st, &paint.kind);
        const p = piece(s, i, col, &pb);
        if (col + p.cols > w and col > 0) {
            if (cut) {
                b.truncate(keep[0]);
                b.add("…");
                col = keep[1] + 1;
                while (paint.end < s.len) paint.end += lex.next(s[paint.end..], lang, &paint.st, &paint.kind);
            }
            break;
        }
        const r2: look.Role = switch (paint.kind) {
            .plain => base,
            inline else => |k| @field(look.Role, @tagName(k)),
        };
        const t2 = if (mark) |m| (if (i < 1024 and m.isSet(i)) @as(look.Tint, if (tint == .add) .add_word else .del_word) else tint) else tint;
        if (color and (r2 != role or t2 != t)) b.add(look.on(r2, t2, .{}));
        role = r2;
        t = t2;
        b.add(p.show orelse s[i .. i + p.len]);
        col += p.cols;
        i += p.len;
        if (col < w) keep = .{ b.len, col };
    }
    return .{ i, col };
}

fn number(b: *Buf, n: ?usize, w: usize) void {
    var nb: [24]u8 = undefined;
    const s = if (n) |x| std.fmt.bufPrint(&nb, "{d}", .{x}) catch "" else "";
    for (0..w -| s.len) |_| b.byte(' ');
    b.add(s);
}

const longest_line = 3000;

fn addGutter(b: *Buf, kind: Kind, fresh: bool, no: ?usize, nw: usize, tint: look.Tint, color: bool) void {
    for (0..margin) |_| b.byte(' ');
    if (color) b.add(look.on(if (kind == .del) .bad else if (kind == .add and !fresh) .ok else .quiet, tint, .{}));
    number(b, no, nw);
    b.add(if (kind == .same or fresh) "   " else if (kind == .del) " - " else " + ");
}

fn maskedLine(l: []const u8, masked_file: ?[]const u8, from: *usize) []const u8 {
    const text = masked_file orelse return l;
    var it = std.mem.splitScalar(u8, text[from.*..], '\n');
    while (it.next()) |m| if (std.mem.eql(u8, m, l)) {
        from.* = @min(text.len, @intFromPtr(m.ptr) - @intFromPtr(text.ptr) + m.len + 1);
        return l;
    };
    const S = struct {
        var b = Buf.init(64 << 10);
    };
    S.b.truncate(0);
    S.b.add(l[0..@min(l.len, S.b.cap)]);
    const r = redact.scan(S.b.items());
    return if (r.hits > 0) S.b.items()[0..r.len] else "[REDACTED]";
}

const Quiet = enum { none, ends, blanks, both, secret };

fn unseen(x: []const u8, y: []const u8) Quiet {
    const a = std.mem.trimEnd(u8, x, "\r");
    const b = std.mem.trimEnd(u8, y, "\r");
    if (std.mem.eql(u8, a, b)) return .ends;
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and (a[i] == ' ' or a[i] == '\t')) i += 1;
        while (j < b.len and (b[j] == ' ' or b[j] == '\t')) j += 1;
        if (i == a.len or j == b.len) break;
        if (a[i] != b[j]) return .none;
        i += 1;
        j += 1;
    }
    if (i < a.len or j < b.len) return .none;
    return if (x.len - a.len == y.len - b.len) .blanks else .both;
}

const Block = struct {
    from: usize = 0,
    to: usize = 0,
    adds: usize = 0,
    mask_from: usize = 0,
    values: [most]u64 = undefined,
    n: ?usize = null,

    fn quiet(k: *Block, x: Lines, ops: []align(1) const Op, raw: []const u8, shown: []const u8, masked: ?[]const u8) Quiet {
        if (shown.ptr != raw.ptr) {
            if (k.n == null) {
                k.n = 0;
                var at = k.mask_from;
                for (ops[k.from..@min(k.to, k.from + 2 * most)]) |op| if (op.kind == .del) {
                    const l = x.get(op.a);
                    const m = maskedLine(l, masked, &at);
                    if (m.ptr != l.ptr) k.n.? += hidden(l, m, k.values[k.n.?..]);
                };
            }
            var v: [8]u64 = undefined;
            for (v[0..hidden(raw, shown, &v)]) |h| if (k.n.? > 0 and std.mem.indexOfScalar(u64, k.values[0..k.n.?], h) == null) return .secret;
        }
        const near = k.from + k.adds;
        const all = k.to - k.from <= 2 * most;
        var got: Quiet = .none;
        for (ops[if (all) k.from else @max(k.from, near -| 8)..if (all) k.to else @min(k.to, near + 8)]) |op| if (op.kind == .del) {
            const l = x.get(op.a);
            if (std.mem.eql(u8, l, raw)) return .none;
            if (got == .none) got = unseen(l, raw);
        };
        return got;
    }
};

fn hidden(raw: []const u8, shown: []const u8, out: []u64) usize {
    var n: usize = 0;
    var at: usize = 0;
    var it = std.mem.splitSequence(u8, shown, redact.marker);
    var first = true;
    while (it.next()) |l| {
        const e = if (it.peek() == null and !first) raw.len -| l.len else std.mem.indexOfPos(u8, raw, at, l) orelse raw.len;
        if (!first and n < out.len) {
            out[n] = std.hash.Wyhash.hash(0, raw[at..@max(at, e)]);
            n += 1;
        }
        first = false;
        at = @min(e +| l.len, raw.len);
    }
    return n;
}

fn say(b: *Buf, q: Quiet, n: usize, at: usize, room: usize, color: bool) void {
    var nb: [96]u8 = undefined;
    const what = switch (q) {
        .none => return,
        .ends => "only line ends differ",
        .blanks => "only spaces and tabs differ",
        .both => "only spaces, tabs and line ends differ",
        .secret => if (n == 1) "a masked value changed" else "masked values changed",
    };
    var t = if (n == 1) std.fmt.bufPrint(&nb, "\\ the line above: {s}", .{what}) catch what else std.fmt.bufPrint(&nb, "\\ the {d} lines above: {s}", .{ n, what }) catch what;
    while (t.len > 0) {
        const k = @max(@import("ui.zig").rowEnd(t, room), 1);
        for (0..at) |_| b.byte(' ');
        b.print("{s}{s}{s}\n", .{ if (color) look.on(.quiet, .none, .{}) else "", t[0..k], if (color) "\x1b[0m" else "" });
        t = @constCast(std.mem.trimStart(u8, t[k..], " "));
    }
}

fn unended(l: []const u8, line: []const u8, drop: bool) []const u8 {
    return if (drop and std.mem.endsWith(u8, line, "\r\n") and std.mem.endsWith(u8, l, "\r")) l[0 .. l.len - 1] else l;
}

fn crlf(s: []const u8) bool {
    return std.mem.count(u8, s, "\n") == std.mem.count(u8, s, "\r\n");
}

pub fn changedPart(old: []const u8, new: []const u8) ?struct { from: usize, ends: usize } {
    const full = 1 << 20;
    if (old.len <= full and new.len <= full) return .{ .from = 0, .ends = 0 };
    const same = std.mem.indexOfDiff(u8, old, new) orelse return null;
    const from = if (std.mem.lastIndexOfScalar(u8, old[0..same -| (64 << 10)], '\n')) |i| i + 1 else 0;
    var ends: usize = 0;
    while (ends < @min(old.len, new.len) - same and old[old.len - 1 - ends] == new[new.len - 1 - ends]) ends += 1;
    ends -|= 64 << 10;
    if (ends > 0) ends = if (std.mem.indexOfScalar(u8, old[old.len - ends ..], '\n')) |i| ends - i - 1 else 0;
    return .{ .from = from, .ends = ends };
}

pub fn count(old: []const u8, new: []const u8) Facts {
    var f = Facts{};
    const changed = changedPart(old, new) orelse return f;
    const was = old[changed.from .. old.len - changed.ends];
    const is = new[changed.from .. new.len - changed.ends];
    var xb = Buf.init((std.mem.count(u8, was, "\n") + 2) * 4);
    defer xb.free();
    var yb = Buf.init((std.mem.count(u8, is, "\n") + 2) * 4);
    defer yb.free();
    const x = split(was, &xb);
    const y = split(is, &yb);
    var ob = Buf.init((x.n() + y.n() + 1) * @sizeOf(Op));
    defer ob.free();
    var w = Walk{ .x = x, .y = y, .ops = &ob };
    w.run();
    for (@as([*]align(1) const Op, @ptrCast(ob.items().ptr))[0 .. ob.len / @sizeOf(Op)]) |op| {
        f.plus += @intFromBool(op.kind == .add);
        f.minus += @intFromBool(op.kind == .del);
    }
    return f;
}

pub fn draw(b: *Buf, old: []const u8, new: []const u8, o: Opts) Facts {
    var xb = Buf.init((std.mem.count(u8, old, "\n") + 2) * 4);
    defer xb.free();
    var yb = Buf.init((std.mem.count(u8, new, "\n") + 2) * 4);
    defer yb.free();
    const x = split(old, &xb);
    const y = split(new, &yb);
    var ob = Buf.init((x.n() + y.n() + 1) * @sizeOf(Op));
    defer ob.free();
    var w = Walk{ .x = x, .y = y, .ops = &ob };
    w.run();
    const ops = @as([*]align(1) const Op, @ptrCast(ob.items().ptr))[0 .. ob.len / @sizeOf(Op)];
    var f = Facts{};
    var vb = Buf.init(ops.len + 1);
    defer vb.free();
    const show = vb.extend(ops.len);
    @memset(show, 0);
    var same: usize = 3;
    var total: usize = 0;
    for (ops, 0..) |op, i| {
        f.plus += @intFromBool(op.kind == .add);
        f.minus += @intFromBool(op.kind == .del);
        if (op.kind == .same) {
            same += 1;
            continue;
        }
        f.places += @intFromBool(same > 2);
        if (same == 1 and i > 0) show[i - 1] = 1;
        same = 0;
        for (i -| o.context..@min(i + o.context + 1, ops.len)) |k| {
            if (ops[k].kind != .same or o.context != 1 or std.mem.trim(u8, y.get(ops[k].b), " \t\r").len > 0) show[k] = 1;
        }
    }
    for (show) |v| total += v;
    const limit = if (total <= o.rows +| 4 and o.rows > 0) total else o.rows;
    const fresh = old.len == 0;
    const drop = crlf(old) and crlf(new);
    const last_end = !fresh and new.len > 0 and (old[old.len - 1] == '\n') != (new[new.len - 1] == '\n');
    var nw: usize = if (o.numbers) 4 else 0;
    var top = o.first + @max(x.n(), y.n());
    if (o.numbers) while (top >= 10000) : (top /= 10) {
        nw += 1;
    };
    const at = margin + nw + 3;
    const room = @max(o.cols -| at, 10);
    var widest: usize = 60;
    var row_text = Buf.init(64 << 10);
    defer row_text.free();
    var rows: usize = 0;
    for (ops, 0..) |op, i| {
        if (show[i] == 0) continue;
        rows += 1;
        if (rows > limit) break;
        const line = if (op.kind == .del) x.whole(op.a) else y.whole(op.b);
        if (op.kind != .same) widest = @max(widest, at + colsOf(unended(std.mem.trimEnd(u8, line, "\n"), line, drop)) + 1);
    }
    const uncut = widest;
    widest = if (o.edge) o.cols else @min(widest, @max(o.cols, 1));

    const lang = lex.langOf(o.path);
    var sx = lex.State{};
    var sy = lex.State{};
    var mx: [2]Mask = undefined;
    const Pair = struct { del: usize, add: usize };
    var pairs: [most]Pair = undefined;
    var np: usize = 0;
    var pair_end: usize = 0;
    var i: usize = 0;
    rows = 0;
    var gap: usize = 0;
    var masked_at: usize = 0;
    var masked_new_at: usize = 0;
    var kept = Buf.init(64 << 10);
    defer kept.free();
    var block = Block{};
    var run: struct { q: Quiet = .none, n: usize = 0 } = .{};
    while (i < ops.len) : (i += 1) {
        const op = ops[i];
        const raw = if (op.kind == .del) x.get(op.a) else y.get(op.b);
        if (op.kind != .same and i >= block.to) {
            block = .{ .from = i, .to = i, .mask_from = masked_at };
            while (block.to < ops.len and ops[block.to].kind != .same) block.to += 1;
        }
        const l = if (show[i] == 0 or rows >= limit) raw else if (op.kind == .add) maskedLine(raw, o.masked_new, &masked_new_at) else maskedLine(raw, o.masked_file, &masked_at);
        if (show[i] == 0 or rows >= limit) {
            if (show[i] != 0) f.hidden += 1 else gap += 1;
            if (op.kind != .add) lex.skip(x.get(op.a), lang, &sx);
            if (op.kind != .del) lex.skip(l, lang, &sy);
            continue;
        }
        kept.truncate(0);
        if (l.ptr != raw.ptr) kept.add(l);
        const text = if (l.ptr != raw.ptr) kept.items() else raw;
        const q: Quiet = if (op.kind == .add and !fresh) block.quiet(x, ops, raw, text, o.masked_file) else .none;
        block.adds += @intFromBool(op.kind == .add);
        if (q != run.q) {
            say(b, run.q, run.n, at, room, o.color);
            run = .{ .q = q };
        }
        run.n += 1;
        if (gap > 0 and rows > 0) {
            b.byte(' ');
            if (o.color) b.add(look.on(.quiet, .none, .{}));
            for (0..(margin + nw) -| 2) |_| b.byte(' ');
            b.print("⋯   {d} unchanged line{s}{s}\n", .{ gap, if (gap == 1) "" else "s", if (o.color) "\x1b[0m" else "" });
        }
        gap = 0;
        rows += 1;
        if (op.kind != .same and i >= pair_end) {
            np = 0;
            pair_end = i;
            while (pair_end < ops.len and ops[pair_end].kind != .same) pair_end += 1;
            var a = i;
            for (i..pair_end) |d| if (ops[d].kind == .del) {
                var k = @max(a, d + 1);
                while (k < @min(pair_end, d + 64) and np < pairs.len) : (k += 1) if (ops[k].kind == .add and words(x.get(ops[d].a), y.get(ops[k].b), &mx[0], &mx[1])) {
                    pairs[np] = .{ .del = d, .add = k };
                    np += 1;
                    a = k + 1;
                    break;
                };
            };
        }
        var mark: ?*const Mask = null;
        for (pairs[0..np]) |p| if (op.kind != .same and (p.del == i or p.add == i)) {
            _ = words(x.get(ops[p.del].a), y.get(ops[p.add].b), &mx[0], &mx[1]);
            mark = if (l.ptr == raw.ptr) &mx[@intFromBool(p.add == i)] else null;
        };
        const tint: look.Tint = if (fresh) .none else switch (op.kind) {
            .same => .none,
            .del => .del,
            .add => .add,
        };
        const shown = unended(text, if (op.kind == .del) x.whole(op.a) else y.whole(op.b), drop);
        var first = true;
        var done: usize = 0;
        var paint = Paint{ .st = if (op.kind == .del) sx else sy };
        if (o.sources) {
            row_text.truncate(0);
            addGutter(&row_text, op.kind, fresh, if (!o.numbers) null else o.first + @as(usize, if (op.kind == .del) op.a else op.b), nw, tint, o.color);
            _ = code(&row_text, shown, 0, shown.len, longest_line, lang, &paint, .text, tint, mark, true, o.color);
            var lb: [128]u8 = undefined;
            const back = if (o.color) look.on(.text, tint, .{}) else "";
            const lead = std.fmt.bufPrint(&lb, "{s}{s}{s}", .{ " " ** margin, back, (" " ** 24)[0 .. at - margin] }) catch " " ** margin;
            const tinted = look.tinted(tint) and o.color;
            var p = (source.Line{ .text = row_text.items(), .lead = lead, .head = at, .tint = if (tinted) back else "", .fill = if (tinted) uncut else 0, .few = !o.whole }).pack();
            defer p.free();
            source.add(b, &p, o.cols + 1, o.color);
        } else while (first or done < shown.len) {
            for (0..margin) |_| b.byte(' ');
            if (o.color) b.add(look.on(if (op.kind == .del) .bad else if (op.kind == .add and !fresh) .ok else .quiet, tint, .{}));
            number(b, if (!first or !o.numbers) null else o.first + @as(usize, if (op.kind == .del) op.a else op.b), nw);
            b.add(if (!first or op.kind == .same or fresh) "   " else if (op.kind == .del) " - " else " + ");
            const got = code(b, shown, done, shown.len, room, lang, &paint, .text, tint, mark, !o.whole, o.color);
            if (look.tinted(tint) and o.color) {
                const left = widest -| (at + got[1]);
                if (left > 0) {
                    b.add(look.on(.text, tint, .{}));
                    if (o.fill) {
                        for (0..left) |_| b.byte(' ');
                    } else b.print("\x1b[{d}X", .{left});
                }
            }
            b.add(if (o.color) "\x1b[0m\n" else "\n");
            first = false;
            f.cut += @intFromBool(!o.whole and got[0] < shown.len);
            done = if (o.whole) got[0] else shown.len;
        }
        if (last_end and op.kind != .same and !std.mem.endsWith(u8, if (op.kind == .del) x.whole(op.a) else y.whole(op.b), "\n")) {
            for (0..at) |_| b.byte(' ');
            b.print("{s}\\ no newline at the end{s}\n", if (o.color) .{ look.on(.quiet, .none, .{}), "\x1b[0m" } else .{ "", "" });
        }
        if (op.kind != .add) if (op.kind == .del) {
            sx = paint.st;
        } else lex.skip(x.get(op.a), lang, &sx);
        if (op.kind != .del) sy = paint.st;
    }
    say(b, run.q, run.n, at, room, o.color);
    return f;
}

const tt = std.testing;
fn bare(b: *Buf, old: []const u8, new: []const u8, o: Opts) !Facts {
    b.truncate(0);
    return draw(b, old, new, o);
}

test "numbers of both sides, what lies between, one row around a change" {
    var b = Buf.init(1 << 16);
    defer b.free();
    const f = try bare(&b, "a\nb\nc\nd\ne\nf\ng\nh\ni\n", "a\nB\nc\nd\ne\nf\ng\nh\ni\nj\n", .{ .color = false });
    try tt.expectEqualStrings(
        \\      1   a
        \\      2 - b
        \\      2 + B
        \\      3   c
        \\      ⋯   5 unchanged lines
        \\      9   i
        \\     10 + j
        \\
    , b.items());
    try tt.expectEqual(Facts{ .plus = 2, .minus = 1, .places = 2 }, f);
}

test "cut at its rows; a new file has no signs; long, wide and tabbed lines" {
    var b = Buf.init(1 << 16);
    defer b.free();
    var f = try bare(&b, "", "one\ntwo\n" ++ "x\n" ** 6, .{ .rows = 2, .color = false });
    try tt.expectEqualStrings("      1   one\n      2   two\n", b.items());
    try tt.expectEqual(@as(usize, 6), f.hidden);
    f = try bare(&b, "x\n", "\tab漢字漢字漢字\n", .{ .cols = 24, .color = false });
    try tt.expectEqualStrings("      1 - x\n      1 +         ab漢…\n", b.items());
    f = try bare(&b, "x\n", "y" ** 40 ++ "\n", .{ .cols = 30, .whole = true, .color = false });
    try tt.expectEqualStrings("      1 - x\n      1 + " ++ "y" ** 20 ++ "\n          " ++ "y" ** 20 ++ "\n", b.items());
    f = try bare(&b, "same\n" ** 3000 ++ "old\n" ++ "same\n" ** 3000, "same\n" ** 3000 ++ "new\n" ++ "same\n" ** 3000, .{ .context = 0, .color = false });
    try tt.expectEqualStrings("   3001 - old\n   3001 + new\n", b.items());
}

test "line ends: hidden where both sides have CRLF, spelled where one has not; so are characters nobody sees" {
    var b = Buf.init(1 << 16);
    defer b.free();
    var f = try bare(&b, "a\r\nb\r\n", "a\r\nB\r\n", .{ .color = false, .masked_file = "a\r\nb\r\n" });
    try tt.expectEqualStrings("      1   a\n      2 - b\n      2 + B\n", b.items());
    f = try bare(&b, "a\r\nb\r\n", "a\nb\n", .{ .color = false });
    try tt.expectEqual(Facts{ .plus = 2, .minus = 2, .places = 1 }, f);
    try tt.expectEqualStrings("      1 - a\\u{d}\n      2 - b\\u{d}\n      1 + a\n      2 + b\n          \\ the 2 lines above: only line ends differ\n", b.items());
    f = try bare(&b, "a\r\nb\r\n", "a\r\r\nb\r\n", .{ .color = false });
    try tt.expectEqualStrings("      1 - a\n      1 + a\\u{d}\n          \\ the line above: only line ends differ\n      2   b\n", b.items());
    f = try bare(&b, "if x:\n\ta = 1\n\tb = 2\nend\n", "if x:\n        a = 1\n        b = 2\nEND\n", .{ .color = false });
    try tt.expectEqualStrings("      1   if x:\n      2 -         a = 1\n      3 -         b = 2\n      4 - end\n      2 +         a = 1\n      3 +         b = 2\n          \\ the 2 lines above: only spaces and tabs differ\n      4 + END\n", b.items());
    f = try bare(&b, "a\nb", "a\nb\n", .{ .color = false });
    try tt.expectEqualStrings("      1   a\n      2 - b\n          \\ no newline at the end\n      2 + b\n", b.items());
    f = try bare(&b, "x\n", "a\u{200b}\u{202e}b\x1b\xff\tc\n", .{ .color = false });
    try tt.expectEqualStrings("      1 - x\n      1 + a\\u{200b}\\u{202e}b\\u{1b}\\x{ff}  c\n", b.items());
    f = try bare(&b, "x\n", "\u{200b}" ** 9 ++ "\n", .{ .cols = 40, .color = false });
    try tt.expectEqual(@as(usize, 1), f.cut);
}

test "a long change is compared with its own deleted lines, not with an earlier change's" {
    var b = Buf.init(1 << 20);
    defer b.free();
    const f = try bare(&b, "  a\nkeep\nkeep 2\nkeep 3\n" ++ "gone\n" ** 150, "keep\nkeep 2\nkeep 3\na\n" ++ "come\n" ** 150, .{ .color = false });
    try tt.expectEqual(@as(usize, 151), f.minus);
    try tt.expect(std.mem.indexOf(u8, b.items(), "only spaces") == null);
    _ = try bare(&b, "keep\n  a\n" ++ "gone\n" ** 150, "keep\na\n" ++ "come\n" ** 150, .{ .color = false });
    try tt.expect(std.mem.indexOf(u8, b.items(), "only spaces") != null);
}

test "tints: each row of a block as wide as its widest, none wider than the window; changed words stronger" {
    var b = Buf.init(1 << 16);
    defer b.free();
    look.pretend(.{ 26, 27, 38 }, .{ 169, 177, 214 });
    defer look.pretend(null, .{ 200, 200, 200 });
    const old = "def slug(text):\n    text = fold(text).replace(' ', '-')\n    return text\n";
    const new = "def slug(text):\n    text = '-'.join(fold(text).split())\n    return KEEP.sub('', text)[:limit].rstrip('-') + '漢字漢字' * 3\n";
    for ([_]usize{ 50, 70, 200 }) |cols| {
        _ = try bare(&b, old, new, .{ .path = "a.py", .cols = cols });
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, b.items(), "\n"), '\n');
        var width: ?usize = null;
        while (it.next()) |l| {
            if (std.mem.indexOf(u8, l, ";48;2;") == null) continue;
            var c = @import("ui.zig").cellsOf(l);
            if (std.mem.lastIndexOfScalar(u8, l, 'X')) |e| c += try std.fmt.parseInt(usize, l[std.mem.lastIndexOfScalar(u8, l[0..e], '[').? + 1 .. e], 10);
            if (width) |k| try tt.expectEqual(k, c);
            width = c;
            try tt.expect(c <= cols and c >= @min(cols, 60) - 1);
        }
    }
    const strong = look.on(.string, .add_word, .{});
    try tt.expect(std.mem.indexOf(u8, b.items(), strong) != null);
}

test "rowEnd: after a space, else after a sign in the second half, else at the width; never in the indentation" {
    for ([_]struct { []const u8, usize }{
        .{ "gh auth status", 8 },
        .{ "gh auth log in", 8 },
        .{ "  abcdefghijkl", 10 },
        .{ "abcdef/ghijklm", 7 },
        .{ "a/bcdefghijklm", 10 },
        .{ "short", 5 },
        .{ "abc de  # comment", 8 },
        .{ "漢字漢字漢字", 15 },
    }) |c| try tt.expectEqual(c[1], rowEnd(c[0], 0, 10));
    try tt.expectEqual(@as(usize, 12), rowEnd("one two word", 8, 10));
}

test "a string that goes on in the next row of a whole diff keeps its color" {
    var b = Buf.init(1 << 16);
    defer b.free();
    _ = try bare(&b, "", "x = \"" ++ "y" ** 30 ++ "\"\n", .{ .path = "a.py", .cols = 30, .whole = true });
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, b.items(), "\n"), '\n');
    _ = it.next();
    try tt.expect(std.mem.indexOf(u8, it.next().?, look.on(.string, .none, .{})) != null);
}
