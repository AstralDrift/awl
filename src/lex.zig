const std = @import("std");

pub const Kind = enum { plain, comment, string, number, keyword, call, type };

pub const State = struct { triple: u8 = 0, block: bool = false, args: bool = false, value: bool = false };

pub const Lang = packed struct(u8) { hash: bool = false, slash: bool = false, dash: bool = false, known: bool = false, shell: bool = false, _: u3 = 0 };

const exts = " py1 pyi1 python1 sh9 bash9 zsh9 shell9 console1 fish9 rb1 ruby1 pl1 r1 toml1 yaml1 yml1 ini1 conf1 cfg1 cmake1 mk1 make1 dockerfile1 makefile1 " ++
    "zig2 zon2 c2 h2 cc2 cpp2 hpp2 c++2 cs2 rs2 rust2 go2 js2 jsx2 mjs2 javascript2 ts2 tsx2 typescript2 java2 kt2 kotlin2 swift2 scala2 dart2 proto2 css2 scss2 json2 jsonc2 php3 tf3 nix1 " ++
    "lua4 sql4 hs4 elm4 ada4 ";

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
        if (std.ascii.isDigit(d)) break d - '0';
    } else return .{};
    return .{ .hash = bits & 1 != 0, .slash = bits & 2 != 0, .dash = bits & 4 != 0, .shell = bits & 8 != 0, .known = true };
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

const leads = " if then do else elif while until time sudo env exec command nohup ";

pub fn next(s: []const u8, lang: Lang, st: *State, kind: *Kind) usize {
    if (!lang.shell or s.len == 0) return token(s, lang, st, kind);
    const name = if (st.args or st.value or st.triple != 0) 0 else commandName(s);
    var n = if (name > 0) name else token(s, lang, st, kind);
    if (kind.* == .plain and !word(s[0])) if (std.mem.indexOfAny(u8, s[0..n], " \t")) |a| {
        n = std.mem.indexOfNonePos(u8, s[0..n], a, " \t") orelse n;
    };
    const t = s[0..n];
    if (name > 0) {
        kind.* = if (among(words, t) or among(leads, t)) .keyword else .call;
        st.args = !among(leads, t);
    } else if (kind.* == .keyword) {
        if (!std.mem.eql(u8, t, "in")) kind.* = .plain;
    } else if (kind.* == .plain and !word(t[0])) {
        const op = std.mem.trimEnd(u8, t, " \t");
        const last = if (op.len > 0) op[op.len - 1] else 0;
        const prev = if (op.len > 1) op[op.len - 2] else 0;
        const starts = switch (last) {
            ';', '(' => prev != '\\',
            '|', '&' => prev != '\\' and prev != '>' and prev != '<',
            else => false,
        };
        if (starts) st.args = false else if (std.mem.indexOfAny(u8, t, "-[") != null and !st.value) st.args = true;
        if (starts or std.mem.indexOfAny(u8, t, " \t") != null) st.value = false else if (t[0] == '=') st.value = true;
    }
    if (n == s.len) {
        st.args = std.mem.endsWith(u8, s, "\\");
        st.value = false;
    }
    return n;
}

fn commandName(s: []const u8) usize {
    if (!(word(s[0]) or s[0] == '.' or s[0] == '/' or s[0] == '~') or std.ascii.isDigit(s[0])) return 0;
    const n = std.mem.indexOfAny(u8, s, " \t;|&()<>\"'`$\\") orelse s.len;
    return if (std.mem.indexOfScalar(u8, s[0..n], '=') != null or s[n - 1] == ':') 0 else n;
}

fn token(s: []const u8, lang: Lang, st: *State, kind: *Kind) usize {
    kind.* = .plain;
    if (!lang.known or s.len == 0) return s.len;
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
        const n = token(s[2..], lang, st, kind) + 2;
        kind.* = .comment;
        return n;
    }
    if (c == '"' or c == '\'' or c == '`') {
        if (lang.hash and s.len >= 3 and s[1] == c and s[2] == c) {
            kind.* = .string;
            st.triple = c;
            return if (s.len == 3) 3 else 3 + token(s[3..], lang, st, kind);
        }
        var i: usize = 1;
        while (i < s.len) : (i += 1) {
            if (s[i] == '\\') i += 1 else if (s[i] == c) {
                kind.* = .string;
                return i + 1;
            }
        }
        return 1;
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
    var i: usize = 1;
    while (i < s.len and !word(s[i]) and std.mem.indexOfScalar(u8, "\"'`#/-", s[i]) == null) i += 1;
    return i;
}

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
    st = .{};
    try t.expectEqualStrings("  cc", S.f("x /*", "a.c", &st, &b));
    try t.expect(st.block);
    try t.expect(!langOf("notes.txt").known and !langOf("").known and langOf("src/Makefile").hash and langOf("a.tar.py").known);
}

test "shell: the command's name is colored after an operator, an assignment and sudo; its arguments are not words of a language" {
    const t = std.testing;
    const S = struct {
        fn f(s: []const u8, st: *State, out: []u8) []const u8 {
            var i: usize = 0;
            var k: Kind = undefined;
            while (i < s.len) {
                const m = next(s[i..], langOf("bash"), st, &k);
                @memset(out[i .. i + m], " cs0kfT"[@intFromEnum(k)]);
                i += m;
            }
            return out[0..i];
        }
    };
    var b: [96]u8 = undefined;
    for ([_][2][]const u8{
        .{ "gh auth login --insecure-storage # HTTPS", "ff                               ccccccc" },
        .{ "AWL_SANDBOX=off awl", "TTTTTTTTTTT     fff" },
        .{ "A=\"$HOME/x\" ./zig-out/bin/awl -c", "T sssssssss fffffffffffffffff   " },
        .{ "export A=\"b\" && cd x; ls|wc", "kkkkkk T sss    ff    ff ff" },
        .{ "make 2>&1 | tee with import", "ffff 0  0   fff            " },
        .{ "sudo apt-get install for", "kkkk fffffff            " },
        .{ "find . -exec rm {} \\; -name x", "ffff                         " },
        .{ "$ git status", "  fff       " },
    }) |c| {
        var st = State{};
        try t.expectEqualStrings(c[1], S.f(c[0], &st, &b));
        try t.expect(!st.args and !st.value);
    }
    var st = State{};
    _ = S.f("curl -s \\", &st, &b);
    try t.expectEqualStrings("      ", S.f("  name", &st, &b));
    try t.expectEqualStrings("  ffff", S.f("  name", &st, &b));
}
