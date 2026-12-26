const std = @import("std");

pub const Item = union(enum) {
    question: struct { number: u32, text: []const u8 },
    under: u32,
    dropped: struct { ids: Ids, why: []const u8 },
};

pub fn isSorted(reply: []const u8) bool {
    var r = Reader.init(reply);
    if (r.named) return true;
    return while (r.next()) |x| (if (x != .question) break true) else false;
}

fn afterThinking(reply: []const u8) []const u8 {
    const end = "</think>";
    return if (std.mem.lastIndexOf(u8, reply, end)) |i| reply[i + end.len ..] else reply;
}

pub const Reader = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    named: bool,
    part: enum { none, lines, other, dropped } = .none,
    ids: Ids = .{ .s = "" },
    entries: []const u8 = "",
    group_why: []const u8 = "",
    title_b: [1024]u8 = undefined,

    pub fn init(reply: []const u8) Reader {
        const s = afterThinking(reply);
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
            if (label(whole)) |x| if (x.named or heading or (!r.named and r.part != .dropped)) {
                if (!x.named and starts(x.rest, "dropped")) {
                    r.drop(x.rest);
                    continue;
                }
                if (r.title(x)) |text| {
                    r.part = .lines;
                    return .{ .question = .{ .number = x.number, .text = text } };
                }
            };
            if (r.part == .dropped or starts(l, "dropped")) r.drop(l) else if (r.part != .none) r.line(l);
        }
    }

    fn line(r: *Reader, l: []const u8) void {
        const s = unlisted(l);
        if (after(l, &.{ "lines", "line" })) |x| {
            r.part = .lines;
            r.ids = .{ .s = x, .digits = onlyIds(x) };
            if (!r.ids.any()) r.ids = .{ .s = x, .digits = r.ids.digits, .within = true };
        } else if (isPart(l)) {
            r.part = .other;
        } else if (r.part == .lines) {
            const n = leading(s);
            r.ids = .{ .s = if (n > 0) s[0..n] else if (tail(s)) |x| x.ids else "" };
        }
    }

    fn drop(r: *Reader, l: []const u8) void {
        r.part = .dropped;
        var s = unlisted(l);
        if (after(s, &.{"dropped"})) |x| {
            s = x;
            r.group_why = if (tail(s) == null and leading(trimmed(s)) == 0 and std.mem.startsWith(u8, s, "(")) trimmed(s) else "";
        }
        if (after(s, &.{ "lines", "line" })) |x| s = x;
        r.entries = s;
    }

    fn entry(r: *Reader) ?Item {
        const s = std.mem.trimStart(u8, r.entries, " \t:;,.*_-|[]");
        r.entries = "";
        const n = leading(s);
        if (n == 0) return if (tail(s)) |x| .{ .dropped = .{ .ids = .{ .s = x.ids }, .why = trimmed(x.before) } } else null;
        var end = s.len;
        const why = std.mem.trimStart(u8, s[n..], " \t*_]:");
        const from = s.len - why.len;
        if (std.mem.startsWith(u8, why, "(")) {
            if (std.mem.indexOfScalarPos(u8, s, from, ')')) |i| if (leading(std.mem.trimStart(u8, s[i + 1 ..], " \t,;.*_[")) > 0) {
                end = i + 1;
            };
        } else {
            var i = from;
            while (std.mem.indexOfScalarPos(u8, s, i, ';')) |k| : (i = k + 1) {
                if (leading(std.mem.trimStart(u8, s[k + 1 ..], " \t*_[")) == 0) continue;
                end = k;
                break;
            }
        }
        r.entries = s[end..];
        const said = trimmed(s[from..end]);
        return .{ .dropped = .{ .ids = .{ .s = s[0..n] }, .why = if (said.len > 0) said else r.group_why } };
    }

    fn title(r: *Reader, x: Label) ?[]const u8 {
        var b = std.Io.Writer.fixed(&r.title_b);
        const first = x.rest[0..@min(x.rest.len, 900)];
        b.writeAll(first) catch return null;
        var rest = r.lines;
        while (!x.row and std.mem.indexOfScalar(u8, b.buffered(), '?') == null) {
            var ahead = rest;
            const whole = ahead.next() orelse break;
            var l = bare(whole);
            if (after(l, &.{"question"})) |y| l = std.mem.trimStart(u8, y, " *_");
            if (l.len > 0) {
                if (label(whole) != null or isPart(l) or after(l, &.{ "lines", "line", "dropped" }) != null or leading(l) > 0 or (tail(l) != null and std.mem.indexOfScalar(u8, l, '?') == null)) break;
                if (b.buffered().len + l.len + 1 > r.title_b.len) break;
                if (b.buffered().len > 0) b.writeByte(' ') catch break;
                b.writeAll(l) catch break;
            }
            rest = ahead;
        }
        const whole: []const u8 = b.buffered();
        if (!x.named and (std.mem.indexOfScalar(u8, whole, '?') == null or leading(whole) > 0 and !x.row)) return null;
        r.lines = rest;
        r.ids = .{ .s = whole, .within = true };
        var text = whole;
        if (x.row) {
            var cells = std.mem.splitScalar(u8, whole, '|');
            text = while (cells.next()) |c| {
                if (std.mem.indexOfScalar(u8, c, '?') != null) break c;
            } else whole;
        }
        return std.mem.trim(u8, text, " \t*_:");
    }
};

fn bare(l: []const u8) []const u8 {
    return std.mem.trim(u8, l, " \t\r#*_>-+`|");
}

fn trimmed(s: []const u8) []const u8 {
    var x = std.mem.trim(u8, s, " \t:*_|()-=.,;");
    while (true) {
        const n = for ([_][]const u8{ "–", "—", "→" }) |y| (if (std.mem.startsWith(u8, x, y)) break y.len) else return x;
        x = std.mem.trimStart(u8, x[n..], " \t:*_|()-=.,;");
    }
}

fn starts(l: []const u8, word: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(l, word) and (l.len == word.len or !std.ascii.isAlphanumeric(l[word.len]));
}

fn after(l: []const u8, words: []const []const u8) ?[]const u8 {
    return for (words) |x| {
        if (starts(l, x)) break std.mem.trimStart(u8, l[x.len..], " \t:*_");
    } else null;
}

fn isPart(l: []const u8) bool {
    return for ([_][]const u8{ "now", "other", "other reading", "settled by", "settled" }) |x| {
        if (starts(l, x) and std.mem.startsWith(u8, std.mem.trimStart(u8, l[x.len..], " \t*_"), ":")) break true;
    } else false;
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

fn unlisted(l: []const u8) []const u8 {
    return if (label(l)) |x| (if (x.named) l else x.rest) else l;
}

fn gap(l: []const u8, from: usize) usize {
    var i = from;
    while (true) {
        while (i < l.len and std.mem.indexOfScalar(u8, " \t,;&/*_`[]", l[i]) != null) i += 1;
        i += for ([_][]const u8{ "and ", "to ", "through ", "-", "–" }) |x| (if (std.mem.startsWith(u8, l[i..], x)) break x.len) else return i;
    }
}

fn leading(l: []const u8) usize {
    var ids = Ids{ .s = l };
    var end: usize = 0;
    var i: usize = 0;
    while (ids.number(i) != null) {
        end = ids.i;
        i = gap(l, end);
        ids.digits = joined(l, end, i);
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

fn tail(l: []const u8) ?struct { before: []const u8, ids: []const u8 } {
    const i = std.mem.lastIndexOfAny(u8, l, ":(") orelse return null;
    const s = std.mem.trim(u8, l[i + 1 ..], " \t*_`.)");
    if (leading(s) == 0 or gap(s, leading(s)) != s.len) return null;
    return .{ .before = l[0..i], .ids = s };
}

pub const Ids = struct {
    s: []const u8,
    digits: bool = false,
    within: bool = false,
    i: usize = 0,
    last: u32 = 0,
    to: u32 = 0,

    const most = 1024;

    fn any(it: Ids) bool {
        var x = it;
        return x.next() != null;
    }

    pub fn next(it: *Ids) ?u32 {
        if (it.last < it.to) {
            it.last += 1;
            return it.last;
        }
        const s = it.s;
        while (it.i < s.len) {
            const from = it.i;
            it.i += 1;
            if (s[from] == '(' and !it.within) {
                it.i = if (std.mem.indexOfScalarPos(u8, s, from, ')')) |x| x + 1 else s.len;
                continue;
            }
            if (from > 0 and wordly(s[from - 1])) continue;
            const id = it.number(from) orelse continue;
            it.last = id;
            it.to = id;
            const end = it.i;
            var k = end;
            while (k < s.len and s[k] == ' ') k += 1;
            k += for ([_][]const u8{ "-", "–", "to ", "through " }) |x| (if (std.mem.startsWith(u8, s[k..], x)) break x.len) else return id;
            while (k < s.len and s[k] == ' ') k += 1;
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
        if (k == from or !(d or it.digits) or (k < s.len and wordly(s[k]))) return null;
        const id = std.fmt.parseInt(u32, s[from..k], 10) catch return null;
        it.i = k;
        return id;
    }
};

fn wordly(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}
