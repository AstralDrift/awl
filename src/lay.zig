const std = @import("std");
const screen = @import("screen.zig");
const Buf = @import("buf.zig").Buf;

pub const near = 80;

pub fn rowsOfOne(cols: usize) usize {
    return if (cols < 50) 4 else if (cols < near) 3 else 1;
}

pub const How = struct {
    w: usize,
    lead: []const u8 = "",
    head: usize = 0,
    most: usize = std.math.maxInt(usize),
    tint: []const u8 = "",
    fill: usize = 0,
    spaces: bool = false,
};

fn skipEscape(s: []const u8, i: usize) usize {
    var j = i + 1;
    if (j < s.len and s[j] == '[') {
        j += 1;
        while (j < s.len and !(s[j] >= 0x40 and s[j] <= 0x7e)) j += 1;
    }
    return @min(j + 1, s.len);
}

const Char = struct { len: usize, cols: usize };
fn char(s: []const u8, i: usize) Char {
    const n = @min(std.unicode.utf8ByteSequenceLength(s[i]) catch 1, s.len - i);
    return .{ .len = n, .cols = if (s[i] < 0x20) 0 else if (n == 1) 1 else screen.cells(s[i .. i + n]) };
}

pub fn colsOf(s: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i = skipEscape(s, i);
            continue;
        }
        const c = char(s, i);
        n += c.cols;
        i += c.len;
    }
    return n;
}

pub const Style = struct {
    b: [192]u8 = undefined,
    n: usize = 0,

    pub fn set(x: *Style, seq: []const u8) void {
        if (seq[seq.len - 1] != 'm') return;
        if (std.mem.startsWith(u8, seq, "\x1b[0") or seq.len == 3) x.n = 0;
        if (std.mem.eql(u8, seq, "\x1b[0m") or seq.len == 3) return;
        if (x.n + seq.len > x.b.len) x.n = 0;
        if (seq.len > x.b.len) return;
        @memcpy(x.b[x.n..][0..seq.len], seq);
        x.n += seq.len;
    }
};

const Row = struct { end: usize, cols: usize };

fn rowEnd(s: []const u8, from: usize, w: usize, head: usize) Row {
    var i = from;
    var col: usize = 0;
    var text = false;
    var space: ?Row = null;
    var sign: ?Row = null;
    var word: [2]u8 = undefined;
    var word_n: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i = skipEscape(s, i);
            continue;
        }
        const c = char(s, i);
        if (col + c.cols > w and col > 0) {
            const here = Row{ .end = i, .cols = col };
            return if (text and s[i] == ' ') here else space orelse sign orelse here;
        }
        const was = col;
        col += c.cols;
        i += c.len;
        if (was < head) continue;
        if (s[i - c.len] == ' ') {
            const w_ = word[0..@min(word_n, 2)];
            const comment = word_n == 1 and w_[0] == '#' or word_n == 2 and (std.mem.eql(u8, w_, "//") or std.mem.eql(u8, w_, "--"));
            if (text and word_n > 0 and !(space != null and comment)) space = .{ .end = i, .cols = col - 1 };
            if (text and word_n == 0 and space != null and space.?.end == i - 1) space.?.end = i;
            word_n = 0;
        } else {
            text = true;
            if (word_n < 2) word[word_n] = s[i - c.len];
            word_n += 1;
            if (col * 2 > w and std.mem.indexOfScalar(u8, "/,;=&|?", s[i - c.len]) != null) sign = .{ .end = i, .cols = col };
        }
    }
    return .{ .end = s.len, .cols = col };
}

pub fn lay(b: *Buf, s: []const u8, how: How) usize {
    var style = Style{};
    var at: usize = 0;
    var no: usize = 1;
    const lead = colsOf(how.lead);
    while (true) : (no += 1) {
        const in = if (no == 1) 0 else lead;
        const w = @max(how.w -| in, 8);
        if (no > 1) {
            b.add(how.lead);
            b.add(style.b[0..style.n]);
        }
        const styled = style.n > 0;
        var row = rowEnd(s, at, w, if (no == 1) how.head else 0);
        const cut = no >= how.most and row.end < s.len and colsOf(s[at..]) > w;
        if (cut) {
            const after_a_word = rowEnd(s, at, w - 2, if (no == 1) how.head else 0);
            const said = colsOf(withoutLastSpaces(s[at..after_a_word.end]));
            const between_words = after_a_word.end < s.len and (s[after_a_word.end] == ' ' or s[after_a_word.end - 1] == ' ');
            row = if (between_words and said * 3 > w * 2) after_a_word else hardEnd(s, at, w - 1);
        }
        var i = at;
        while (i < row.end) {
            if (s[i] == 0x1b) {
                const e = skipEscape(s, i);
                style.set(s[i..e]);
                i = e;
            } else i += 1;
        }
        const kept = withoutLastSpaces(s[at..row.end]);
        b.add(kept);
        const apart = std.mem.startsWith(u8, s[row.end..], " ") or std.mem.endsWith(u8, s[at..row.end], " ");
        if (cut) b.add(if (apart) " …" else "…");
        const cols = in + colsOf(kept) + (if (!cut) @as(usize, 0) else if (apart) @as(usize, 2) else 1);
        if (how.fill > cols and how.w > cols) {
            b.add(how.tint);
            fill(b, @min(how.fill, how.w) - cols, how.spaces);
        }
        if (how.tint.len > 0 or styled or std.mem.indexOfScalar(u8, kept, 0x1b) != null) b.add("\x1b[0m");
        at = row.end;
        while (at < s.len) {
            if (s[at] == 0x1b) {
                const e = skipEscape(s, at);
                style.set(s[at..e]);
                at = e;
            } else if (s[at] == ' ') at += 1 else break;
        }
        if (cut or at >= s.len) return cols;
        b.byte('\n');
    }
}

fn hardEnd(s: []const u8, from: usize, w: usize) Row {
    var i = from;
    var col: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i = skipEscape(s, i);
            continue;
        }
        const c = char(s, i);
        if (col + c.cols > w) break;
        col += c.cols;
        i += c.len;
    }
    return .{ .end = i, .cols = col };
}

pub fn withoutLastSpaces(s: []const u8) []const u8 {
    var i: usize = 0;
    var end: usize = 0;
    while (i < s.len) {
        const text = s[i] != 0x1b;
        const next = if (text) i + 1 else skipEscape(s, i);
        if (text and s[i] != ' ') end = next;
        i = next;
    }
    return s[0..end];
}

pub fn fill(b: *Buf, n: usize, spaces: bool) void {
    if (!spaces and n > 1) b.print("\x1b[{d}X\x1b[{d}C ", .{ n, n - 1 }) else for (0..n) |_| b.byte(' ');
}
