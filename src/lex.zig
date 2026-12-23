//! One small lexer for the code awl shows (diffs, new files, code blocks): comments, strings, numbers, a
//! shared list of keywords, calls and types. It only names pieces of a line for look.zig to colour; a
//! piece it takes for the wrong thing costs a colour, never a character.
const std = @import("std");

pub const Kind = enum { plain, comment, string, number, keyword, call, type };

/// What goes on from one line to the next.
pub const State = struct { triple: u8 = 0, block: bool = false };

/// How a language writes comments. 0: a text awl knows no language for, shown as it is.
pub const Lang = packed struct(u8) { hash: bool = false, slash: bool = false, dash: bool = false, known: bool = false, _: u4 = 0 };

const exts = " py1 pyi1 python1 sh1 bash1 zsh1 shell1 console1 fish1 rb1 ruby1 pl1 r1 toml1 yaml1 yml1 ini1 conf1 cfg1 cmake1 mk1 make1 dockerfile1 makefile1 " ++
    "zig2 zon2 c2 h2 cc2 cpp2 hpp2 c++2 cs2 rs2 rust2 go2 js2 jsx2 mjs2 javascript2 ts2 tsx2 typescript2 java2 kt2 kotlin2 swift2 scala2 dart2 proto2 css2 scss2 json2 jsonc2 php3 tf3 nix1 " ++
    "lua4 sql4 hs4 elm4 ada4 ";

/// The language of a path or of a code fence's word.
pub fn langOf(name: []const u8) Lang {
    const base = std.fs.path.basename(name);
    const dot = std.mem.lastIndexOfScalar(u8, base, '.');
    var b: [16]u8 = undefined;
    const e = if (dot) |i| base[i + 1 ..] else base;
    if (e.len == 0 or e.len > b.len - 2) return .{};
    b[0] = ' ';
    const l = std.ascii.lowerString(b[1..], e);
    var i: usize = 0;
    const bits = while (std.mem.indexOfPos(u8, exts, i, b[0 .. l.len + 1])) |at| : (i = at + 1) {
        const d = exts[at + 1 + l.len];
        if (std.ascii.isDigit(d)) break d - '0'; // (no name in the list goes on with a digit)
    } else return .{};
    return .{ .hash = bits & 1 != 0, .slash = bits & 2 != 0, .dash = bits & 4 != 0, .known = true };
}

const words = " and as assert async await break case catch class comptime const continue def default defer del do done elif else elseif end ensure enum errdefer esac except export extends extern false fi final finally fn for foreach from func function global goto if impl implements import in include inline instanceof interface is lambda let local loop match mod module move mut namespace new nil none nonlocal not null of opaque or orelse package packed pass priv private protected pub public raise readonly ref require rescue return select self static struct super switch template test then this threadlocal throw throws trait true try type typedef typeof union unless unsafe unsigned until use using var virtual void volatile when where while with yield " ++
    "None True False NULL SELECT FROM WHERE INSERT UPDATE DELETE CREATE TABLE INTO VALUES JOIN ON AND OR NOT SET BY ORDER GROUP LIMIT AS ";
const types = " bool boolean byte bytes char dict double f32 f64 float i16 i32 i64 i8 int isize list long number object rune short set str string tuple u16 u32 u64 u8 usize ";

fn among(list: []const u8, w: []const u8) bool {
    var b: [18]u8 = undefined;
    if (w.len > b.len - 2) return false;
    b[0] = ' ';
    @memcpy(b[1 .. w.len + 1], w);
    b[w.len + 1] = ' ';
    return std.mem.indexOf(u8, list, b[0 .. w.len + 2]) != null;
}

fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// The bytes of the piece `s` (not empty) starts with, and what it is. `s` goes to the end of its line.
pub fn next(s: []const u8, lang: Lang, st: *State, kind: *Kind) usize {
    kind.* = .plain;
    if (!lang.known) return s.len;
    const c = s[0];
    if (st.block) {
        kind.* = .comment;
        const e = std.mem.indexOf(u8, s, "*/") orelse return s.len;
        st.block = false;
        return e + 2;
    }
    if (st.triple != 0) {
        kind.* = .string;
        const q = [_]u8{st.triple} ** 3;
        const e = std.mem.indexOf(u8, s, &q) orelse return s.len;
        st.triple = 0;
        return e + 3;
    }
    if (lang.hash and c == '#' or lang.slash and std.mem.startsWith(u8, s, "//") or lang.dash and std.mem.startsWith(u8, s, "--")) {
        kind.* = .comment;
        return s.len;
    }
    if (lang.slash and std.mem.startsWith(u8, s, "/*")) {
        st.block = true;
        const n = next(s[2..], lang, st, kind) + 2;
        kind.* = .comment;
        return n;
    }
    if (c == '"' or c == '\'' or c == '`') {
        if (lang.hash and s.len >= 3 and s[1] == c and s[2] == c) {
            kind.* = .string;
            st.triple = c;
            return if (s.len == 3) 3 else 3 + next(s[3..], lang, st, kind);
        }
        var i: usize = 1;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\') i += 1 else if (s[i] == c) {
                kind.* = .string;
                return i + 1;
            }
        }
        return 1; // not closed on this line: an apostrophe, a lifetime
    }
    if (std.ascii.isDigit(c)) {
        var i: usize = 1;
        while (i < s.len and (word(s[i]) or s[i] == '.' and i + 1 < s.len and std.ascii.isDigit(s[i + 1]))) i += 1;
        kind.* = .number;
        return i;
    }
    if (word(c)) {
        var i: usize = 1;
        while (i < s.len and word(s[i])) i += 1;
        const w = s[0..i];
        kind.* = if (among(words, w)) .keyword else if (among(types, w) or std.ascii.isUpper(c)) .type else if (i < s.len and s[i] == '(') .call else .plain;
        return i;
    }
    var i: usize = 1; // signs and spaces go together
    while (i < s.len and !word(s[i]) and std.mem.indexOfScalar(u8, "\"'`#/-", s[i]) == null) i += 1;
    return i;
}

/// Runs over a line that is not shown, for what it leaves open.
pub fn skip(s: []const u8, lang: Lang, st: *State) void {
    if (!lang.known) return;
    var i: usize = 0;
    var k: Kind = undefined;
    while (i < s.len) i += next(s[i..], lang, st, &k);
}

test "pieces of a line: strings, numbers, keywords, calls, comments; what stays open" {
    const t = std.testing;
    const S = struct {
        fn f(s: []const u8, name: []const u8, st: *State, out: []u8) []const u8 {
            var n: usize = 0;
            var i: usize = 0;
            var k: Kind = undefined;
            while (i < s.len) {
                const m = next(s[i..], langOf(name), st, &k);
                @memset(out[n .. n + m], " cs0kfT"[@intFromEnum(k)]);
                n += m;
                i += m;
            }
            return out[0..n];
        }
    };
    var b: [80]u8 = undefined;
    var st = State{};
    try t.expectEqualStrings("kkk ffff      TTT  ccc", S.f("def slug(text:str) # x", "a.py", &st, &b));
    try t.expectEqualStrings("kkkkkk sss 0000", S.f("return \"a\" 6.50", "py", &st, &b));
    try t.expectEqualStrings("  sssss", S.f("x \"\"\"ab", "py", &st, &b));
    try t.expectEqualStrings("ssss", S.f("c\"\"\"", "py", &st, &b));
    try t.expectEqual(@as(u8, 0), st.triple);
    try t.expectEqualStrings("   ", S.f("it'", "rs", &st, &b));
    try t.expectEqualStrings("cccccc", S.f("/* two", "a.c", &st, &b));
    try t.expect(st.block);
    try t.expectEqualStrings("ccc  ", S.f(" */ ;", "a.c", &st, &b));
    try t.expect(!langOf("notes.txt").known and !langOf("").known and langOf("src/Makefile").hash and langOf("a.tar.py").known);
}
