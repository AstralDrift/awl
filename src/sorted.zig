const std = @import("std");

pub const Item = union(enum) {
    question: struct { number: u32, text: []const u8 },
    under: u32,
    dropped: struct { ids: Ids, why: []const u8 },
};

pub fn isSorted(reply: []const u8) bool {
    var r = Reader.init(reply);
    return while (r.next()) |x| switch (x) {
        .question => {},
        .under => if (r.sure) break true,
        .dropped => break true,
    } else false;
}

pub const Reader = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    named: bool,
    part: enum { none, lines, other, dropped } = .none,
    sure: bool = false,
    ids: Ids = .{ .s = "" },
    entries: []const u8 = "",
    title_b: [1024]u8 = undefined,

    pub fn init(reply: []const u8) Reader {
        const end = "</think>";
        const s = if (std.mem.lastIndexOf(u8, reply, end)) |i| reply[i + end.len ..] else reply;
        var it = std.mem.splitScalar(u8, s, '\n');
        const named = while (it.next()) |l| {
            if (label(l)) |x| if (x.named) break true;
        } else false;
        return .{ .lines = std.mem.splitScalar(u8, s, '\n'), .named = named };
    }

    pub fn next(r: *Reader) ?Item {
        while (true) {
            if (r.entries.len > 0) if (r.entry()) |x| return x;
            if (r.ids.next()) |id| return .{ .under = id };
            const whole = r.lines.next() orelse return null;
            const l = bare(whole);
            if (l.len == 0) continue;
            const heading = std.mem.startsWith(u8, std.mem.trimStart(u8, whole, " \t"), "#");
            const x = label(whole);
            if (droppedList(if (x) |y| (if (y.named) l else y.rest) else l)) |rest| {
                r.part = .dropped;
                r.entries = rest;
                continue;
            }
            if (x) |y| if (y.named or heading or (!r.named and r.part != .dropped)) if (r.title(y)) |text| {
                r.part = .lines;
                r.sure = y.row;
                return .{ .question = .{ .number = y.number, .text = text } };
            };
            const s = if (x) |y| (if (y.named) l else y.rest) else l;
            if (heading or (leading(s, false) == 0 and std.mem.endsWith(u8, std.mem.trimEnd(u8, s, " *_"), ":") and linesOf(s) == null)) {
                r.part = .other;
            } else if (r.part == .dropped) r.entries = s else if (r.part != .none) r.line(s);
        }
    }

    fn line(r: *Reader, s: []const u8) void {
        if (linesOf(s)) |x| {
            r.part = .lines;
            const n = leading(x, true);
            r.sure = r.sure or n > 0;
            const rest = std.mem.trimStart(u8, x[n..], " \t*_`");
            const goes_on = rest.len > 0 and std.ascii.isAlphabetic(rest[0]) and namesQuestion(rest);
            r.ids = if (onlyIds(x)) .{ .s = x, .digits = true } else .{ .s = if (goes_on) "" else x[0..n] };
        } else if (r.part == .lines) {
            const n = leading(s, false);
            if (n == 0 or (reason(s[n..]) == null and gap(s, n) != s.len) or namesQuestion(s[n..])) {
                r.part = .other;
            } else r.ids = .{ .s = s[0..n] };
        }
    }

    fn entry(r: *Reader) ?Item {
        const s = std.mem.trimStart(u8, r.entries, " \t:;,.*_-|[]");
        r.entries = "";
        const n = leading(s, false);
        if (n == 0) return null;
        const why = reason(s[n..]) orelse return null;
        const from = s.len - why.len;
        var end = s.len;
        if (why[0] == '(') {
            if (std.mem.indexOfScalarPos(u8, s, from, ')')) |i| if (leading(std.mem.trimStart(u8, s[i + 1 ..], " \t,;.*_["), false) > 0) {
                end = i + 1;
            };
        } else {
            var i = from;
            while (std.mem.indexOfScalarPos(u8, s, i, ';')) |k| : (i = k + 1) {
                if (leading(std.mem.trimStart(u8, s[k + 1 ..], " \t*_["), false) == 0) continue;
                end = k;
                break;
            }
        }
        r.entries = s[end..];
        const said = std.mem.trim(u8, s[from..end], " \t:*_|()-=.,;");
        if (namesQuestion(said)) return if (r.entries.len > 0) r.entry() else null;
        return .{ .dropped = .{ .ids = .{ .s = s[0..n] }, .why = said } };
    }

    fn title(r: *Reader, x: Label) ?[]const u8 {
        if (x.row) return r.row(x);
        var b = std.Io.Writer.fixed(&r.title_b);
        b.writeAll(x.rest[0..@min(x.rest.len, 900)]) catch return null;
        var one = b.end;
        var after_one = r.lines;
        var joins: usize = 0;
        var ahead = r.lines;
        while (std.mem.indexOfScalar(u8, b.buffered(), '?') == null) {
            const whole = ahead.next() orelse break;
            var l = bare(whole);
            if (after(l, "question")) |y| l = std.mem.trimStart(u8, y, " *_:");
            if (l.len == 0) continue;
            if (label(whole) != null or isPart(l) or linesOf(l) != null or droppedList(l) != null or leading(l, false) > 0) break;
            if (b.end + l.len + 1 > r.title_b.len) break;
            if (b.end > 0) b.writeByte(' ') catch break;
            b.writeAll(l) catch break;
            joins += 1;
            if (joins > 1 and std.mem.indexOfScalar(u8, l, '?') == null) continue;
            one = b.end;
            after_one = ahead;
        }
        const text = r.title_b[0..one];
        if (!x.named and (std.mem.indexOfScalar(u8, text, '?') == null or leading(text, false) > 0)) return null;
        r.lines = after_one;
        const n = leading(text, false);
        if (n > 0 and gap(text, n) == text.len) {
            r.ids = .{ .s = text };
            return "";
        }
        if (std.mem.lastIndexOfScalar(u8, text, '(')) |i| {
            const last = std.mem.trimEnd(u8, text[i + 1 ..], " *_.");
            const k = leading(last, false);
            if (k > 0 and std.mem.eql(u8, last[gap(last, k)..], ")")) r.ids = .{ .s = last[0..k] };
        }
        return std.mem.trim(u8, text, " \t*_:");
    }

    fn row(r: *Reader, x: Label) ?[]const u8 {
        r.ids = .{ .s = "" };
        var text: []const u8 = "";
        var cells = std.mem.splitScalar(u8, x.rest, '|');
        while (cells.next()) |c| {
            const n = leading(c, false);
            if (n > 0 and gap(c, n) == c.len and r.ids.s.len == 0) r.ids = .{ .s = c };
            if (text.len == 0 and std.mem.indexOfScalar(u8, c, '?') != null) text = std.mem.trim(u8, c, " \t*_:");
        }
        return if (text.len > 0) text else null;
    }
};

fn bare(l: []const u8) []const u8 {
    return std.mem.trim(u8, l, " \t\r#*_>-+`|");
}

fn after(l: []const u8, word: []const u8) ?[]const u8 {
    if (!std.ascii.startsWithIgnoreCase(l, word) or (l.len > word.len and std.ascii.isAlphanumeric(l[word.len]))) return null;
    return std.mem.trimStart(u8, l[word.len..], " \t*_");
}

fn droppedList(l: []const u8) ?[]const u8 {
    var s = after(l, "dropped lines") orelse after(l, "dropped") orelse return null;
    if (s.len > 0 and s[0] == '(') s = std.mem.trimStart(u8, s[(std.mem.indexOfScalar(u8, s, ')') orelse return null) + 1 ..], " \t*_");
    return if (s.len == 0 or s[0] == ':' or leading(s, false) > 0) std.mem.trimStart(u8, s, ": \t*_") else null;
}

fn linesOf(l: []const u8) ?[]const u8 {
    return for ([_][]const u8{ "lines", "line", "covers", "relevant lines" }) |x| {
        const s = after(l, x) orelse continue;
        if (s.len > 0 and s[0] == ':') break std.mem.trimStart(u8, s, ": \t*_");
        if (s.len > 0 and onlyIds(s)) break s;
    } else null;
}

fn isPart(l: []const u8) bool {
    return for ([_][]const u8{ "now", "other", "other reading", "settled by", "settled" }) |x| {
        if (after(l, x)) |s| if (std.mem.startsWith(u8, s, ":")) break true;
    } else false;
}

fn reason(s: []const u8) ?[]const u8 {
    const x = std.mem.trimStart(u8, s, " \t*_]`");
    for ([_][]const u8{ ":", "(", "- ", "– ", "—", "→", "->", "|", "=" }) |mark| if (std.mem.startsWith(u8, x, mark)) {
        const why = if (mark[0] == '(') x else std.mem.trimStart(u8, x[mark.len..], " \t*_");
        return if (why.len > 0) why else null;
    };
    return null;
}

fn namesQuestion(s: []const u8) bool {
    if (std.ascii.indexOfIgnoreCase(s, "question ")) |i| if (i + 9 < s.len and std.ascii.isDigit(s[i + 9])) return true;
    for ([_][]const u8{ "first", "second", "third", "last" }) |x| if (std.ascii.indexOfIgnoreCase(s, x)) |i| {
        if (std.ascii.startsWithIgnoreCase(s[i + x.len ..], " question")) return true;
    };
    for (s, 0..) |c, i| {
        if ((c != 'Q' and c != 'q') or (i > 0 and wordly(s[i - 1]))) continue;
        if (i + 1 < s.len and std.ascii.isDigit(s[i + 1])) return true;
    }
    return false;
}

const Label = struct { number: u32, named: bool, row: bool, rest: []const u8 };

fn label(whole: []const u8) ?Label {
    const l = bare(whole);
    const row = std.mem.startsWith(u8, std.mem.trimStart(u8, whole, " \t"), "|");
    var i: usize = if (std.ascii.startsWithIgnoreCase(l, "question ")) 9 else if (l.len > 0 and (l[0] == 'Q' or l[0] == 'q')) 1 else 0;
    const from = i;
    while (i < l.len and std.ascii.isDigit(l[i])) i += 1;
    if (i == from or i - from > 4 or (i < l.len and std.mem.indexOfScalar(u8, ":.)*_-| \t", l[i]) == null)) return null;
    if (from == 0 and !row and (i == l.len or std.mem.indexOfScalar(u8, ".)", l[i]) == null)) return null;
    var rest = std.mem.trimStart(u8, l[i..], " \t:.)*_-|");
    for ([_][]const u8{ "—", "–" }) |x| if (std.mem.startsWith(u8, rest, x)) {
        rest = std.mem.trimStart(u8, rest[x.len..], " \t*_");
    };
    return .{ .number = std.fmt.parseInt(u32, l[from..i], 10) catch return null, .named = from > 0, .row = row, .rest = rest };
}

fn gap(l: []const u8, from: usize) usize {
    var i = from;
    while (true) {
        while (i < l.len and std.mem.indexOfScalar(u8, " \t,;&/*_`[]", l[i]) != null) i += 1;
        i += for ([_][]const u8{ "and ", "to ", "through ", "-", "–" }) |x| (if (std.mem.startsWith(u8, l[i..], x)) break x.len) else return i;
    }
}

fn leading(l: []const u8, remarks: bool) usize {
    var ids = Ids{ .s = l };
    var end: usize = 0;
    var i = gap(l, 0);
    while (ids.number(i) != null) {
        end = ids.i;
        i = gap(l, end);
        ids.digits = joined(l, end, i);
        if (remarks and i < l.len and l[i] == '(') i = gap(l, (std.mem.indexOfScalarPos(u8, l, i, ')') orelse return end) + 1);
    }
    return end;
}

fn joined(l: []const u8, end: usize, next: usize) bool {
    const between = l[end..next];
    return std.mem.eql(u8, between, "-") or std.mem.eql(u8, between, "–");
}

fn onlyIds(l: []const u8) bool {
    var ids = Ids{ .s = l, .digits = true };
    var i = gap(l, 0);
    while (i < l.len) {
        if (l[i] == '(') {
            i = gap(l, (std.mem.indexOfScalarPos(u8, l, i, ')') orelse return false) + 1);
        } else if (l[i] == '.') {
            i = gap(l, i + 1);
        } else {
            if (ids.number(i) == null) return false;
            i = gap(l, ids.i);
        }
    }
    return true;
}

pub const Ids = struct {
    s: []const u8,
    digits: bool = false,
    i: usize = 0,
    last: u32 = 0,
    to: u32 = 0,

    const most = 1024;

    pub fn next(it: *Ids) ?u32 {
        if (it.last < it.to) {
            it.last += 1;
            return it.last;
        }
        const s = it.s;
        while (it.i < s.len) {
            const from = it.i;
            it.i += 1;
            if (s[from] == '(') {
                it.i = if (std.mem.indexOfScalarPos(u8, s, from, ')')) |x| x + 1 else s.len;
                continue;
            }
            if (from > 0 and wordly(s[from - 1])) continue;
            const id = it.number(from) orelse continue;
            it.last = id;
            it.to = id;
            const end = it.i;
            var k = end;
            while (k < s.len and std.mem.indexOfScalar(u8, " *_`", s[k]) != null) k += 1;
            k += for ([_][]const u8{ "-", "–", "to ", "through " }) |x| (if (std.mem.startsWith(u8, s[k..], x)) break x.len) else return id;
            while (k < s.len and std.mem.indexOfScalar(u8, " *_`", s[k]) != null) k += 1;
            const digits = it.digits;
            it.digits = digits or joined(s, end, k);
            defer it.digits = digits;
            const to = it.number(k) orelse return id;
            if (to > id and to - id <= most) it.to = to else it.i = end;
            return id;
        }
        return null;
    }

    fn number(it: *Ids, at: usize) ?u32 {
        const s = it.s;
        var k = at;
        const d = k < s.len and (s[k] == 'D' or s[k] == 'd');
        k += @intFromBool(d);
        const from = k;
        while (k < s.len and std.ascii.isDigit(s[k])) k += 1;
        if (k == from or !(d or it.digits) or (k < s.len and wordly(s[k]) and !dash(s[k..]))) return null;
        const id = std.fmt.parseInt(u32, s[from..k], 10) catch return null;
        it.i = k;
        return id;
    }
};

fn dash(s: []const u8) bool {
    return for ([_][]const u8{ "–", "—", "→" }) |x| {
        if (std.mem.startsWith(u8, s, x)) break true;
    } else false;
}

fn wordly(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}
