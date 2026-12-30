const std = @import("std");
const Buf = @import("buf.zig").Buf;
const ledger = @import("ledger.zig");
const ui = @import("ui.zig");
const Wrap = @import("wrap.zig").Wrap;

pub const mark = "\x1b[=";

pub const Prose = struct {
    indent: usize,
    full: bool,
    w: usize = 0,

    pub fn width(p: Prose, cols: usize) usize {
        return if (p.full) cols else ledger.measure(cols);
    }

    pub fn bar(p: Prose, b: []u8) []const u8 {
        return std.fmt.bufPrint(b, "{s}{s}│{s} ", .{ "   "[0..@min(p.indent, 3)], ui.sty(.quiet), ui.plain() }) catch "";
    }
};

pub fn proseMark(b: []u8, p: Prose) []const u8 {
    return std.fmt.bufPrint(b, mark ++ "{d};{d};{d}l", .{ p.indent, @intFromBool(p.full), p.w }) catch "";
}

pub fn breakMark(b: []u8, spaces: usize) []const u8 {
    return std.fmt.bufPrint(b, mark ++ "{d}b", .{spaces}) catch "";
}
pub const break_end = mark ++ "e";

const Piece = union(enum) { text: []const u8, prose: Prose, soft: usize, soft_end };

const Pieces = struct {
    s: []const u8,
    i: usize = 0,

    fn next(p: *Pieces) ?Piece {
        if (p.i >= p.s.len) return null;
        const rest = p.s[p.i..];
        const at = std.mem.indexOf(u8, rest, mark) orelse rest.len;
        if (at > 0) {
            p.i += at;
            return .{ .text = rest[0..at] };
        }
        const end = std.mem.indexOfNonePos(u8, rest, mark.len, "0123456789;") orelse {
            p.i = p.s.len;
            return null;
        };
        p.i += end + 1;
        var n: [3]usize = @splat(0);
        var it = std.mem.splitScalar(u8, rest[mark.len..end], ';');
        for (&n) |*x| x.* = std.fmt.parseInt(usize, it.next() orelse break, 10) catch 0;
        return switch (rest[end]) {
            'l' => .{ .prose = .{ .indent = n[0], .full = n[1] == 1, .w = n[2] } },
            'b' => .{ .soft = n[0] },
            else => .soft_end,
        };
    }
};

pub fn shown(o: *Buf, s: []const u8) void {
    var it = Pieces{ .s = s };
    while (it.next()) |p| if (p == .text) o.add(p.text);
}

var tail = Buf.init(1 << 20);
const kept = 128 << 10;

pub fn printed(s: []const u8) void {
    if (s.len > kept) {
        tail.truncate(0);
        tail.add(s[fromALine(s, s.len - kept)..]);
        return;
    }
    if (tail.len + s.len > 2 * kept) {
        const t = tail.items();
        const from = fromALine(t, t.len -| kept);
        std.mem.copyForwards(u8, t, t[from..]);
        tail.truncate(t.len - from);
    }
    tail.add(s);
}

fn fromALine(s: []const u8, at: usize) usize {
    var i = at;
    while (std.mem.indexOfPos(u8, s, i, mark)) |a| : (i = a + mark.len) {
        var it = Pieces{ .s = s[a..] };
        if (it.next()) |p| if (p == .prose) return a;
    }
    return s.len;
}

pub fn forget() void {
    tail.truncate(0);
}

const Line = struct {
    s: []const u8,
    prose: ?Prose,
    ended: bool,

    fn stale(l: Line, cols: usize) bool {
        const p = l.prose orelse return false;
        return l.ended and p.w != p.width(cols);
    }

    fn rows(l: Line, cols: usize) ?usize {
        var b = Buf.init(l.s.len + 1);
        defer b.free();
        shown(&b, l.s);
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, b.items(), '\n');
        while (it.next()) |r| {
            if (it.peek() == null) break;
            const k = ui.rowsOf(r, cols);
            if (k > 1 and ui.inTmux() and ui.hasWideCell(r)) return null;
            if (k != ui.rowsOf(withoutLastSpaces(r), cols)) return null;
            n += k;
        }
        return n;
    }

    fn lastRows(l: Line, cols: usize, room: usize) ?Part {
        if (!l.stale(cols)) return null;
        var it = Pieces{ .s = l.s };
        while (true) {
            const at = it.i;
            if ((it.next() orelse return null) != .soft) continue;
            const row = std.mem.indexOfScalarPos(u8, l.s, it.i, '\n') orelse return null;
            const n = (Line{ .s = l.s[row + 1 ..], .prose = null, .ended = true }).rows(cols) orelse return null;
            if (n <= room) return .{ .from = at, .rows = n };
        }
    }

    fn layOut(l: Line, o: *Buf, cols: usize) void {
        if (!l.stale(cols)) return o.add(l.s);
        const S = struct {
            var to: *Buf = undefined;
            fn out(s: []const u8) void {
                to.add(s);
            }
        };
        S.to = o;
        var p = l.prose.?;
        p.w = p.width(cols);
        var mb: [80]u8 = undefined;
        var bb: [96]u8 = undefined;
        o.add(proseMark(&mb, p));
        var x = Wrap{ .out = &S.out, .marks = true };
        x.start(p.w, cols, p.bar(&bb));
        var it = Pieces{ .s = l.s };
        var ours = false;
        while (it.next()) |piece| switch (piece) {
            .text => |s| if (!ours) {
                const k = if (x.on) x.feed(s) else 0;
                o.add(s[k..]);
            },
            .soft => |n| {
                ours = true;
                for (0..n) |_| if (x.on) {
                    _ = x.feed(" ");
                } else o.byte(' ');
            },
            .soft_end => ours = false,
            .prose => {},
        };
    }
};

fn withoutLastSpaces(r: []const u8) []const u8 {
    var i: usize = 0;
    var end: usize = 0;
    while (i < r.len) : (i += 1) {
        if (r[i] == 0x1b) {
            i = std.mem.indexOfScalarPos(u8, r, i, 'm') orelse return r;
        } else if (r[i] != ' ') end = i + 1;
    }
    return r[0..end];
}

fn lineAt(at: usize) Line {
    const s = tail.items()[at..];
    var it = Pieces{ .s = s };
    var l = Line{ .s = s, .prose = null, .ended = false };
    var ours = false;
    while (true) {
        const from = it.i;
        switch (it.next() orelse return l) {
            .prose => |p| l.prose = l.prose orelse p,
            .soft => ours = true,
            .soft_end => ours = false,
            .text => |t| if (!ours) if (std.mem.indexOfScalar(u8, t, '\n')) |n| {
                l.s = s[0 .. from + n + 1];
                l.ended = true;
                return l;
            },
        }
    }
}

pub const Part = struct { from: usize, rows: usize, cut: ?usize = null };

pub fn part(cols: usize, room: usize) ?Part {
    var starts = Buf.init(4 * (tail.len + 1));
    defer starts.free();
    var at: usize = 0;
    while (at < tail.len) {
        starts.add(std.mem.asBytes(&@as(u32, @intCast(at))));
        at += lineAt(at).s.len;
    }
    var found: ?Part = null;
    var rows: usize = 0;
    var i = starts.len / 4;
    while (i > 0) {
        i -= 1;
        const from = std.mem.bytesToValue(u32, starts.items()[i * 4 ..][0..4]);
        const l = lineAt(from);
        const n = l.rows(cols) orelse break;
        if (rows + n > room) {
            if (l.lastRows(cols, room - rows)) |c| found = .{ .from = from, .rows = rows + c.rows, .cut = c.from };
            break;
        }
        rows += n;
        if (l.stale(cols)) found = .{ .from = from, .rows = rows };
    }
    return found;
}

pub fn again(o: *Buf, p: Part, cols: usize) void {
    const from = o.len;
    const start = if (p.cut) |c| cutAt(p.from, c) else p.from;
    var at = start;
    while (at < tail.len) {
        const l = lineAt(at);
        l.layOut(o, cols);
        at += l.s.len;
    }
    tail.truncate(start);
    printed(o.items()[from..]);
}

fn cutAt(from: usize, cut: usize) usize {
    const l = lineAt(from);
    const at = from + cut;
    var rest = Buf.init(tail.len);
    defer rest.free();
    rest.add(tail.items()[at..]);
    var it = Pieces{ .s = rest.items() };
    _ = it.next();
    const row = std.mem.indexOfScalarPos(u8, rest.items(), it.i, '\n').? + 1;
    const end = std.mem.indexOfPos(u8, rest.items(), row, break_end).?;
    tail.truncate(at);
    tail.add(rest.items()[it.i..row]);
    const second = tail.len;
    var b: [80]u8 = undefined;
    tail.add(proseMark(&b, l.prose.?));
    tail.add(rest.items()[row..end]);
    tail.add(rest.items()[end + break_end.len ..]);
    return second;
}
