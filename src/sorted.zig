const std = @import("std");

pub const Item = union(enum) {
    question: struct { number: u32, text: []const u8 },
    under: u32,
    dropped: struct { id: u32, why: []const u8 },
};

pub fn isSorted(reply: []const u8) bool {
    var it = std.mem.splitScalar(u8, afterThinking(reply), '\n');
    return while (it.next()) |l| {
        if (label(bare(l))) |x| if (x.named) break true;
    } else false;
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
    why: []const u8 = "",
    title_b: [1024]u8 = undefined,

    pub fn init(reply: []const u8) Reader {
        return .{ .lines = std.mem.splitScalar(u8, afterThinking(reply), '\n'), .named = isSorted(reply) };
    }

    pub fn next(r: *Reader) ?Item {
        while (true) {
            if (r.ids.next()) |id| return if (r.part == .dropped) .{ .dropped = .{ .id = id, .why = r.why } } else .{ .under = id };
            const whole = r.lines.next() orelse return null;
            const l = bare(whole);
            if (l.len == 0) continue;
            const heading = std.mem.startsWith(u8, std.mem.trimStart(u8, whole, " \t"), "#");
            if (label(l)) |x| if (x.named or (heading or (!r.named and r.part != .dropped))) {
                if (starts(x.rest, "dropped")) {
                    r.drop(x.rest);
                    continue;
                }
                if (r.title(x.rest, x.named)) |text| {
                    r.part = .lines;
                    return .{ .question = .{ .number = x.number, .text = text } };
                }
            };
            r.line(l);
        }
    }

    fn line(r: *Reader, l: []const u8) void {
        if (starts(l, "dropped") or r.part == .dropped) return r.drop(l);
        if (r.part == .none) return;
        if (starts(l, "lines") or starts(l, "line")) {
            r.part = .lines;
            r.ids = .{ .s = l };
            r.ids.within = !r.ids.any();
            if (r.ids.within and !r.ids.any()) r.ids = .{ .s = l, .digits = true };
        } else if (isPart(l)) {
            r.part = .other;
        } else if (r.part == .lines) {
            const s = unlisted(l);
            r.ids = .{ .s = s[0..leading(s)] };
        }
    }

    fn drop(r: *Reader, l: []const u8) void {
        r.part = .dropped;
        const s = std.mem.trimStart(u8, if (starts(l, "dropped")) l["dropped".len..] else unlisted(l), " \t:*_-|");
        const n = leading(s);
        const why = std.mem.trimStart(u8, s[n..], " \t*_");
        if (n == 0 or why.len == 0) return;
        const mark = for ([_][]const u8{ ":", "(", "-", "–", "—", "|", "=", "." }) |x| (if (std.mem.startsWith(u8, why, x)) break x.len) else return;
        r.why = std.mem.trim(u8, why[mark..], " \t:*_|()-");
        r.ids = .{ .s = s[0..n] };
    }

    fn title(r: *Reader, first: []const u8, named: bool) ?[]const u8 {
        var b = std.Io.Writer.fixed(&r.title_b);
        b.writeAll(cut(first)) catch return null;
        var after = r.lines;
        while (std.mem.indexOfScalar(u8, b.buffered(), '?') == null) {
            var ahead = after;
            const l = bare(ahead.next() orelse break);
            if (l.len > 0) {
                if (label(l) != null or isPart(l) or starts(l, "lines") or starts(l, "line") or starts(l, "dropped") or leading(l) > 0) break;
                if (b.buffered().len + l.len + 1 > r.title_b.len) break;
                if (b.buffered().len > 0) b.writeByte(' ') catch break;
                b.writeAll(l) catch break;
            }
            after = ahead;
        }
        const whole = b.buffered();
        if (!named and (std.mem.indexOfScalar(u8, whole, '?') == null or leading(whole) > 0)) return null;
        r.lines = after;
        r.ids = .{ .s = whole, .within = true };
        const text = if (std.mem.indexOfScalar(u8, whole, '|')) |i| whole[0..i] else whole;
        return std.mem.trim(u8, text, " \t*_:");
    }
};

fn cut(s: []const u8) []const u8 {
    return s[0..@min(s.len, 900)];
}

fn bare(l: []const u8) []const u8 {
    return std.mem.trim(u8, l, " \t\r#*_>-+`|");
}

fn starts(l: []const u8, word: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(l, word) and (l.len == word.len or !std.ascii.isAlphanumeric(l[word.len]));
}

fn isPart(l: []const u8) bool {
    return for ([_][]const u8{ "now", "other", "other reading", "settled by", "settled" }) |x| {
        if (starts(l, x) and std.mem.startsWith(u8, std.mem.trimStart(u8, l[x.len..], " \t*_"), ":")) break true;
    } else false;
}

const Label = struct { number: u32, named: bool, rest: []const u8 };

fn label(l: []const u8) ?Label {
    var i: usize = if (std.ascii.startsWithIgnoreCase(l, "question ")) 9 else if (l.len > 0 and (l[0] == 'Q' or l[0] == 'q')) 1 else 0;
    const from = i;
    while (i < l.len and std.ascii.isDigit(l[i])) i += 1;
    if (i == from or i - from > 4 or (i < l.len and std.mem.indexOfScalar(u8, ":.)*_-| \t", l[i]) == null)) return null;
    if (from == 0 and (i == l.len or std.mem.indexOfScalar(u8, ".)", l[i]) == null)) return null;
    return .{ .number = std.fmt.parseInt(u32, l[from..i], 10) catch return null, .named = from > 0, .rest = std.mem.trimStart(u8, l[i..], " \t:.)*_-|") };
}

fn unlisted(l: []const u8) []const u8 {
    return if (label(l)) |x| (if (x.named) l else x.rest) else l;
}

fn leading(l: []const u8) usize {
    var ids = Ids{ .s = l };
    var end: usize = 0;
    var i: usize = 0;
    while (ids.number(i) != null) {
        end = ids.i;
        i = end;
        while (true) {
            while (i < l.len and std.mem.indexOfScalar(u8, " \t,;&/*_`", l[i]) != null) i += 1;
            i += for ([_][]const u8{ "and ", "to ", "through ", "-", "–" }) |x| (if (std.mem.startsWith(u8, l[i..], x)) break x.len) else break;
        }
    }
    return end;
}

const Ids = struct {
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

    fn next(it: *Ids) ?u32 {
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
