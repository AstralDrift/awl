const std = @import("std");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const unquote = @import("agents.zig").unquote;

pub var on = false;
pub var in_prompt = false;
pub var acted = false;
pub var task: ?*const fn (*Buf) void = null;

const held_max = 32;
const asked_max = 5;
const quoted_max = 5;
const text_max = 320;

const State = enum { found, open, done, guess };

pub const Doubt = struct {
    state: State = .found,
    id: u32 = 0,
    from: usize = 0,
    listed: bool = false,
    named: bool = false,
    listed_by_model: bool = false,
    t: ?i64 = null,
    text_n: usize = 0,
    note_n: usize = 0,
    text_b: [text_max]u8 = undefined,
    note_b: [text_max]u8 = undefined,

    pub fn text(d: *const Doubt) []const u8 {
        return d.text_b[0..d.text_n];
    }

    pub fn words(d: *const Doubt) []const u8 {
        return if (d.note_n > 0 and !d.isOpen()) d.note_b[0..d.note_n] else d.text();
    }

    pub fn mark(d: *const Doubt) []const u8 {
        return switch (d.state) {
            .found, .open => "[?]",
            .done => "[x]",
            .guess => "[-]",
        };
    }

    pub fn isOpen(d: *const Doubt) bool {
        return d.state == .found or d.state == .open;
    }

    fn number(d: *Doubt) void {
        if (d.id != 0) return;
        last_id += 1;
        d.id = last_id;
        d.from = ran.len;
    }
};

var list: [held_max]Doubt = undefined;
var n: usize = 0;
var too_many: usize = 0;
pub var last_id: u32 = 0;
var ran = Buf.init(4 << 20);

pub fn clear() void {
    n = 0;
    too_many = 0;
    acted = false;
    ran.reset();
}

const guesses = [_][]const u8{
    "unlikely",           "i'll assume",         "i will assume",    "i'll just assume",        "let's assume",    "let me assume",    "i assume",        "i'd assume",       "we assume",
    "we'll assume",       "we can assume",       "i'm assuming",     "i am assuming",           "we're assuming",  "safe to assume",   "my assumption",   "best guess",       "educated guess",
    "my guess",           "i guess",             "i'd guess",        "i'm guessing",            "probably fine",   "probably ok",      "probably okay",   "should be fine",   "should be ok",
    "should be okay",     "won't matter",        "shouldn't matter", "probably doesn't matter", "i can't verify",  "i cannot verify",  "i can't test",    "i cannot test",    "can't verify this",
    "can't verify that",  "can't test this",     "can't test that",  "can't be sure",           "cannot be sure",  "hard to say",      "hard to tell",    "no way to verify", "no way to test",
    "no way to check",    "no way to know",      "take the risk",    "take that risk",          "accept the risk", "accept that risk", "not worry about", "won't worry",      "don't worry about",
    "not going to worry", "don't need to worry",
};
const questions = [_][]const u8{
    "ambiguous",       "ambiguity",         "ambiguities",  "unclear",      "not clear",        "isn't clear",      "unspecified",     "not specified",     "isn't specified",
    "doesn't specify", "does not specify",  "doesn't say",  "does not say", "doesn't mention",  "does not mention", "not mentioned",   "isn't mentioned",   "not sure",
    "unsure",          "not certain",       "uncertain",    "could mean",   "might mean",       "may mean",         "could be read",   "can be read",       "interpretation",
    "interpretations", "hidden test",       "hidden tests", "tests might",  "tests may",        "tests could",      "tests probably",  "tests will likely", "test might",
    "grader",          "edge case",         "corner case",  "what if",      "assuming",         "assumption",       "presumably",      "debatable",         "open question",
    "the question is", "strictly speaking", "technically",  "not verified", "haven't verified", "haven't tested",   "haven't checked", "untested",
};
const leans = [_][]const u8{
    "probably",    "likely",      "hopefully",       "i think",     "i'd say",       "go with",    "going with",  "stick with",  "sticking with", "i'll pick",
    "i'll choose", "i'll keep",   "keep it",         "keep the",    "leave it",      "leave that", "leave as is", "ignore",      "skip",          "prefer",
    "simplest",    "simpler",     "safer",           "good enough", "seems fine",    "is fine",    "be fine",     "that's fine", "acceptable",    "reasonable",
    "sensible",    "makes sense", "natural reading", "seems right", "seems correct",
};
const checks = [_][]const u8{
    "let me check",   "let me verify", "let me test", "let me look",   "let me confirm", "let me see",  "let me grep", "let me read",
    "let me re-read", "let me reread", "let me find", "let me search", "let me try",     "i'll check",  "i'll verify", "i'll test",
    "i'll look",      "to be sure",    "handle both", "support both",  "cover both",     "accept both", "both cases",  "both readings",
    "test both",
};
const searches = [_][]const u8{
    "why",             "cause",          "causes",     "caused",      "causing",    "culprit",    "the reason", "the problem is", "the issue is", "the bug is", "fails because",
    "failing because", "failed because", "sure where", "clear where", "which file", "defined in", "lives in",   "located",
};
const namings = [_][]const u8{
    "assumed",      "assumes",       "assume",        "guess",         "guessed",        "took",       "taken",            "taking",          "not tested",
    "not checked",  "not confirmed", "unverified",    "unsettled",     "couldn't",       "could not",  "can't",            "cannot",          "didn't test",
    "did not test", "didn't check",  "did not check", "didn't verify", "did not verify", "read it as", "if that is wrong", "if that's wrong", "if this is wrong",
};

const test_words = [_][]const u8{ "test", "tests", "tested" };
const hedges = [_][]const u8{ "probably", "likely", "unlikely", "presumably", "hopefully", "i think", "i guess", "i doubt", "i assume", "i expect", "might", "tests may" };
const test_guesses = [_][]const u8{
    "hidden test",      "hidden tests",       "grader",            "graders",            "tests won't",     "tests will not",     "tests wouldn't",     "tests don't check",
    "tests don't test", "tests do not check", "tests don't cover", "tests do not cover", "won't be tested", "will not be tested", "wouldn't be tested", "not going to be tested",
};
const behaviour = [_][]const u8{
    "empty", "null",   "none",    "nil",        "zero",      "negative", "missing", "blank",    "input",      "inputs",     "output",   "outputs", "return",   "returns",
    "raise", "raises", "error",   "errors",     "exception", "default",  "order",   "sorted",   "duplicate",  "duplicates", "overflow", "timeout", "encoding", "unicode",
    "exit",  "caller", "callers", "concurrent", "race",      "option",   "header",  "existing", "compatible", "wrong",      "delete",   "deletes", "deleted",
};
const harmless = [_][]const u8{
    "comment", "comments", "docstring", "readme", "changelog", "formatting", "style", "naming", "wording", "typo", "lint", "linter", "performance", "slow", "slower", "faster", "speed",
};

const Signs = struct { guess: bool = false, question: bool = false, lean: bool = false, check: bool = false, search: bool = false, naming: bool = false };

fn wordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn phraseAt(s: []const u8, i: usize, p: []const u8) bool {
    var j = i;
    for (p) |c| {
        if (c == '\'' and std.mem.startsWith(u8, s[j..], "’")) {
            j += "’".len;
            continue;
        }
        if (j >= s.len or std.ascii.toLower(s[j]) != c) return false;
        j += 1;
    }
    return j == s.len or (!wordChar(s[j]) and s[j] != '(');
}

fn signs(s: []const u8) Signs {
    var r = Signs{};
    for (s, 0..) |c, i| {
        if (!wordChar(c) or (i > 0 and wordChar(s[i - 1]))) continue;
        const l = std.ascii.toLower(c);
        inline for (.{ &guesses, &questions, &leans, &checks, &searches, &namings }, .{ "guess", "question", "lean", "check", "search", "naming" }) |table, f| {
            if (!@field(r, f)) for (table) |p| if (p[0] == l and phraseAt(s, i, p)) {
                @field(r, f) = true;
                break;
            };
        }
    }
    return r;
}

fn has(s: []const u8, table: []const []const u8) bool {
    for (s, 0..) |c, i| {
        if (!wordChar(c) or (i > 0 and wordChar(s[i - 1]))) continue;
        for (table) |p| if (p[0] == std.ascii.toLower(c) and phraseAt(s, i, p)) return true;
    }
    return false;
}

fn aboutTests(s: []const u8) bool {
    var it = Sentences{ .text = s };
    while (it.next()) |x| {
        const one = s[x[0]..x[1]];
        if (has(one, &test_guesses) or (has(one, &test_words) and has(one, &hedges))) return true;
    }
    return false;
}

const Sentences = struct {
    text: []const u8,
    at: usize = 0,

    fn next(it: *Sentences) ?[2]usize {
        const all = it.text;
        while (it.at < all.len) {
            while (it.at < all.len and std.ascii.isWhitespace(all[it.at])) it.at += 1;
            if (std.mem.startsWith(u8, all[it.at..], "```")) {
                const end = std.mem.indexOfPos(u8, all, it.at + 3, "\n```") orelse return null;
                it.at = std.mem.indexOfScalarPos(u8, all, end + 4, '\n') orelse all.len;
                continue;
            }
            const a = it.at;
            while (it.at < all.len and all[it.at] != '\n') {
                const c = all[it.at];
                it.at += 1;
                if ((c == '.' or c == '?' or c == '!') and (it.at == all.len or all[it.at] == ' ') and !short(all[a..it.at])) break;
            }
            if (it.at - a >= 8) return .{ a, it.at };
        }
        return null;
    }

    fn short(s: []const u8) bool {
        for ([_][]const u8{ "e.g.", "i.e.", "etc.", " vs.", "cf." }) |x| if (std.ascii.endsWithIgnoreCase(s, x)) return true;
        return false;
    }
};

pub fn scan(text: []const u8) void {
    if (!on) return;
    var it = Sentences{ .text = text };
    var before: ?[2]usize = null;
    var s = it.next() orelse return;
    var a = signs(text[s[0]..s[1]]);
    while (true) {
        const after = it.next();
        const b = if (after) |x| signs(text[x[0]..x[1]]) else Signs{};
        const left = a.question and !a.search and !a.check and !b.check;
        const turned = b.check and after.?[1] - after.?[0] <= 60;
        const alone = if (a.guess) !a.search and !a.check and !turned else left and a.lean;
        const pair = !a.guess and !alone and left and !b.search and (b.lean or b.guess);
        if (alone or pair) {
            var from = s[0];
            const to = if (pair) after.?[1] else s[1];
            if (before) |x| if (s[1] - s[0] < 80 and s[0] - x[1] <= 3 and to - x[0] <= text_max) {
                from = x[0];
            };
            found(text[from..to]);
        }
        before = if (alone) null else s;
        if (pair) {
            before = null;
            s = it.next() orelse return;
            a = signs(text[s[0]..s[1]]);
            continue;
        }
        s = after orelse return;
        a = b;
    }
}

fn found(s: []const u8) void {
    var d = Doubt{ .t = at };
    d.text_n = clip(&d.text_b, s);
    for (list[0..n]) |*x| if (same(x.text(), d.text()) or (x.note_n > 0 and same(x.note_b[0..x.note_n], d.text()))) return;
    _ = hold(d);
}

fn hold(d: Doubt) ?*Doubt {
    if (n == held_max) {
        const k = for (list[0..n], 0..) |*x, i| (if (x.state == .done) break i) else {
            too_many += 1;
            return null;
        };
        std.mem.copyForwards(Doubt, list[k .. n - 1], list[k + 1 .. n]);
        n -= 1;
    }
    list[n] = d;
    n += 1;
    return &list[n - 1];
}

fn clip(b: *[text_max]u8, s: []const u8) usize {
    var k: usize = 0;
    for (std.mem.trim(u8, s, " \t\r\n-*>#")) |c| {
        const x = if (c < 0x20 or c == 0x7f) ' ' else c;
        if (x == ' ' and k > 0 and b[k - 1] == ' ') continue;
        if (k == b.len) {
            k -= "…".len;
            while (k > 0 and (b[k] & 0xC0) == 0x80) k -= 1;
            @memcpy(b[k..][0.."…".len], "…");
            return k + "…".len;
        }
        b[k] = x;
        k += 1;
    }
    return k;
}

fn same(a: []const u8, b: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(a, b)) return true;
    var wa: [48]u64 = undefined;
    var wb: [48]u64 = undefined;
    const x = telling(a, &wa);
    const y = telling(b, &wb);
    const few, const many = if (x.len < y.len) .{ x, y } else .{ y, x };
    var common: usize = 0;
    for (few) |w| common += @intFromBool(std.mem.indexOfScalar(u64, many, w) != null);
    return (common >= 2 and common * 10 >= few.len * 7) or (common >= 4 and common * 2 >= few.len);
}

const Telling = struct {
    s: []const u8,
    i: usize = 0,

    const plain = " the and for not are was has had can may but its isn don let you use that this then than them they there these those with would could should might will have been also just only from what when where which about because unlike unlikely probably likely hidden test task spec say assume assumed assuming guess ambiguou unclear fine go going ";

    fn next(it: *Telling) ?u64 {
        const s = it.s;
        while (it.i < s.len) {
            const from = it.i;
            while (it.i < s.len and wordChar(s[it.i])) it.i += 1;
            var w = s[from..it.i];
            it.i += @intFromBool(it.i == from);
            if (w.len > 3 and std.ascii.toLower(w[w.len - 1]) == 's') w.len -= 1;
            if (w.len < 3 or w.len > 30) continue;
            var b: [32]u8 = undefined;
            b[0] = ' ';
            const low = std.ascii.lowerString(b[1..], w);
            b[low.len + 1] = ' ';
            if (std.mem.indexOf(u8, plain, b[0 .. low.len + 2]) == null) return std.hash.Wyhash.hash(0, low);
        }
        return null;
    }
};

fn telling(s: []const u8, into: *[48]u64) []const u64 {
    var k: usize = 0;
    var it = Telling{ .s = s };
    while (k < into.len) {
        const h = it.next() orelse break;
        if (std.mem.indexOfScalar(u64, into[0..k], h) != null) continue;
        into[k] = h;
        k += 1;
    }
    return into[0..k];
}

fn shared(s: []const u8, of: []const u64) usize {
    var seen: u64 = 0;
    var it = Telling{ .s = s };
    while (it.next()) |h| {
        const i = std.mem.indexOfScalar(u64, of, h) orelse continue;
        seen |= @as(u64, 1) << @intCast(i);
    }
    return @popCount(seen);
}

pub fn did(name: []const u8, args: []const u8) bool {
    const eq = std.mem.eql;
    if (!on or eq(u8, name, "todo")) return false;
    const changes = eq(u8, name, "write") or eq(u8, name, "edit");
    var value = Buf.init(args.len + 1);
    defer value.free();
    var reads = false;
    var skip = false;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, args, i, '"')) |a| {
        i = a + 1;
        while (i < args.len and args[i] != '"') i += if (args[i] == '\\') 2 else 1;
        const raw = args[a + 1 .. @min(i, args.len)];
        i += 1;
        if (i < args.len and std.mem.startsWith(u8, std.mem.trimStart(u8, args[i..], " \t\r\n"), ":")) {
            skip = changes and !isOne(raw, &.{ "path", "file_path", "filePath", "absolute_path", "file", "filename" });
            reads = eq(u8, name, "bash") and (reads or eq(u8, raw, "command"));
            continue;
        }
        if (skip) continue;
        value.reset();
        const v = unquote(raw, value.extend(raw.len));
        if (reads) reads = onlyReads(v);
        oneLine(v, &ran);
        ran.byte('\n');
    }
    if (eq(u8, name, "bash")) return !reads;
    return changes or eq(u8, name, "agy");
}

const readers = [_][]const u8{
    "rg", "grep", "find", "fd",   "ls", "cat", "head", "tail", "sed", "wc", "sort", "uniq",  "cut",  "tr",
    "nl", "tree", "file", "stat", "du", "pwd", "cd",   "echo", "jq",  "[",  "test", "which", "true",
};
const git_readers = [_][]const u8{ "log", "show", "diff", "status", "blame", "grep", "ls-files" };

fn onlyReads(cmd: []const u8) bool {
    var left = cmd;
    while (left.len > 0) {
        var quote: u8 = 0;
        var i: usize = 0;
        while (i < left.len) : (i += 1) {
            const c = left[i];
            if (quote != '\'' and (c == '`' or std.mem.startsWith(u8, left[i..], "$("))) return false;
            if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '\'' or c == '"') {
                quote = c;
            } else if (c == '>') {
                i += for ([_][]const u8{ ">/dev/null", "> /dev/null", ">&1" }) |to| {
                    if (std.mem.startsWith(u8, left[i..], to)) break to.len - 1;
                } else return false;
            } else if (std.mem.indexOfScalar(u8, "|;&\n", c) != null) break;
        }
        var words = std.mem.tokenizeAny(u8, left[0..i], " \t(){}");
        left = left[@min(i + 1, left.len)..];
        const w = words.next() orelse continue;
        const git = std.mem.eql(u8, w, "git");
        if (!isOne(if (git) words.next() orelse "" else w, if (git) &git_readers else &readers)) return false;
        const writes: []const []const u8 = switch (w[0]) {
            'f' => &.{ "-exec", "-execdir", "-ok", "-delete", "-x", "-X" },
            's' => &.{ "-i", "-o", "--in-place" },
            else => &.{},
        };
        while (words.next()) |x| if (isOne(x, writes)) return false;
    }
    return true;
}

fn isOne(w: []const u8, of: []const []const u8) bool {
    for (of) |x| if (std.mem.eql(u8, w, x)) return true;
    return false;
}

fn oneLine(s: []const u8, out: *Buf) void {
    var blank = true;
    for (s) |c| {
        const b = std.ascii.isWhitespace(c);
        if (!b) out.byte(c) else if (!blank) out.byte(' ');
        blank = b;
    }
}

const Proof = enum { yes, none, beside };

const quote_marks = [_][2][]const u8{ .{ "`", "`" }, .{ "\"", "\"" }, .{ "“", "”" } };

fn unquoted(said: []const u8, but: []const u8, out: *Buf) void {
    var i: usize = 0;
    while (i < said.len) {
        const end = if (but.len > 0 and std.ascii.startsWithIgnoreCase(said[i..], but)) i + but.len else for (quote_marks) |q| {
            if (!std.mem.startsWith(u8, said[i..], q[0])) continue;
            break (std.mem.indexOfPos(u8, said, i + q[0].len, q[1]) orelse continue) + q[1].len;
        } else i;
        out.byte(if (end > i) ' ' else said[i]);
        i = @max(end, i + 1);
    }
}

fn answers(d: *const Doubt, quoted: []const u8, said: []const u8) bool {
    var b: [48]u64 = undefined;
    const about = telling(d.text(), &b);
    if (about.len == 0 or shared(quoted, about) > 0) return true;
    var own = Buf.init(said.len + 1);
    defer own.free();
    unquoted(said, "", &own);
    return shared(own.items(), about) > 0;
}

fn settles(d: *const Doubt, said: []const u8) Proof {
    var words = Buf.init(16 << 20);
    defer words.free();
    if (task) |f| {
        var raw = Buf.init(16 << 20);
        defer raw.free();
        f(&raw);
        oneLine(raw.items(), &words);
    }
    if (ran.full()) return .yes;
    var beside = false;
    for (quote_marks) |q| {
        var i: usize = 0;
        while (std.mem.indexOfPos(u8, said, i, q[0])) |a| {
            const from = a + q[0].len;
            const to = std.mem.indexOfPos(u8, said, from, q[1]) orelse break;
            i = to + q[1].len;
            var piece = Buf.init(to - from + 1);
            defer piece.free();
            oneLine(said[from..to], &piece);
            var p: []const u8 = piece.items();
            for ([_][]const u8{ "...", "…" }) |dots| p = p[0 .. std.mem.indexOf(u8, p, dots) orelse p.len];
            p = std.mem.trim(u8, p, " ");
            if (p.len < 4) continue;
            if (std.mem.indexOf(u8, ran.items()[@min(d.from, ran.len)..], p) != null) return .yes;
            if (p.len < 12 or std.ascii.indexOfIgnoreCase(words.items(), p) == null) continue;
            if (answers(d, p, said)) return .yes;
            beside = true;
        }
    }
    return if (beside) .beside else .none;
}

fn numbered(s: []const u8) struct { u32, []const u8 } {
    if (s.len < 2 or (s[0] != 'D' and s[0] != 'd')) return .{ 0, s };
    var i: usize = 1;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == 1 or (i < s.len and wordChar(s[i]))) return .{ 0, s };
    return .{ std.fmt.parseInt(u32, s[1..i], 10) catch return .{ 0, s }, std.mem.trimStart(u8, s[i..], " :.-\t\r\n") };
}

pub fn take(text: []const u8, status: []const u8, why: *Buf) ?*Doubt {
    if (!on) return null;
    const eq = std.mem.eql;
    const id, const said = numbered(std.mem.trim(u8, text, " \t\r\n"));
    const raised = eq(u8, status, "doubt");
    const d = for (list[0..n]) |*x| {
        if (if (id != 0) x.id == id else (raised or x.state == .open) and same(x.text(), said)) break x;
    } else if (raised) blk: {
        var x = Doubt{ .listed_by_model = true };
        x.text_n = clip(&x.text_b, said);
        break :blk hold(x) orelse return null;
    } else return null;
    d.listed = true;
    const again = raised and !d.isOpen();
    if (again) d.id = 0;
    d.number();
    if (d.isOpen() or again) d.state = .open else return d;
    const done = eq(u8, status, "done");
    if (!done and !eq(u8, status, "skip")) return d;
    var own = Buf.init(said.len + 1);
    defer own.free();
    unquoted(said, d.text(), &own);
    const no = if (aboutTests(own.items())) tests_say else if (!done) null else switch (settles(d, said)) {
        .yes => null,
        .none => no_proof,
        .beside => no_answer,
    };
    if (no) |x| {
        why.print("\nD{d} stays open: {s}", .{ d.id, x });
    } else {
        d.state = if (done) .done else .guess;
        d.note_n = clip(&d.note_b, said);
    }
    return d;
}

const tests_say = "a guess about what tests check settles nothing. Say what the task's words, the code or a check of the case itself show, or skip it and say what goes wrong if you took it wrong.";
const no_answer = "the words you quoted are in the task, but nothing says how they answer this. Quote the ones that do and say what they answer, or run the check.";
const no_proof = "its text has to quote, in `backticks`, the command you ran, the file you read or the file you built for both readings since it was listed, or the task's own words. Run the check now (again, if you ran it before), or skip it: then the answer names it as a guess.";

pub fn rest(out: *Buf) usize {
    var k: usize = 0;
    for (list[0..n]) |*d| {
        defer d.listed = false;
        if (d.listed or d.state != .open) continue;
        out.print("\n[?] D{d} {s}", .{ d.id, d.text() });
        k += 1;
    }
    return k;
}

const ask_head =
    \\[awl: the work is not done yet. While you worked you wrote the lines below, and nothing shows that they were settled. They are on your checklist now, as doubts:
;
const ask_tail =
    \\
    \\Settle each one now, in one of three ways: run a check that comes out differently if you are wrong (a test of only the version you picked shows nothing); find the words of the task or the code that answer it; or, where two readings make sense, build what fits both. If the work turns out to be right, close the doubt and leave the code as it is: change only what is shown to be wrong or fits one reading alone. That something is unlikely settles nothing, nor does a guess about what tests check.
    \\Then send them with todo, each text starting with its number. done: name in `backticks` the command you ran, the file you read or the file you built for both readings just now, or quote the words of the task that answer it, and say what you tried and what came out. skip: only for one that cannot be settled here; say what you took and what goes wrong if that is not right. awl puts the skipped ones into your answer as you wrote them, so write them for the person who reads it.
    \\After that give your final answer again, all of it.]
;
const ask_again =
    \\[awl: these doubts are open, still or since then:
;
const again_tail =
    \\
    \\Settle them and send them with todo as before: done with what settled it in `backticks`, or skip. What is still open after this goes into your answer as it stands. Then give your final answer again, all of it.]
;

fn hear(answer: []const u8, before_the_end: bool) void {
    for (list[0..n]) |*d| {
        d.named = false;
        var it = Sentences{ .text = answer };
        while (it.next()) |s| {
            const x = answer[s[0]..s[1]];
            if (!same(x, d.words()) and !same(x, d.text())) continue;
            const g = signs(x);
            d.named = (g.naming or g.guess or g.question) and !(before_the_end and aboutTests(x));
            if (d.named) break;
        }
    }
}

pub fn ask(out: *Buf, answer: []const u8, again: bool) usize {
    hear(answer, true);
    var k: usize = 0;
    var b: [held_max]usize = undefined;
    for (weightiest(&b)) |i| {
        const d = &list[i];
        if (k == 0) out.add(if (again) ask_again else ask_head);
        d.number();
        d.state = .open;
        out.print("\nD{d}: {s}", .{ d.id, d.text() });
        k += 1;
        if (k == asked_max) break;
    }
    if (k > 0) out.add(if (again) again_tail else ask_tail);
    return k;
}

pub fn mayAsk() bool {
    if (!on) return false;
    return acted or for (list[0..n]) |*d| (if (d.state == .open) break true) else false;
}

fn weightiest(into: *[held_max]usize) []const usize {
    var words = Buf.init(16 << 20);
    defer words.free();
    if (task) |f| f(&words);
    var w: [held_max]i32 = undefined;
    var k: usize = 0;
    for (list[0..n], 0..) |*d, i| {
        if (!binding(d)) continue;
        w[i] = weight(d, words.items());
        var j = k;
        while (j > 0 and w[into[j - 1]] < w[i]) : (j -= 1) into[j] = into[j - 1];
        into[j] = i;
        k += 1;
    }
    return into[0..k];
}

fn weight(d: *const Doubt, task_words: []const u8) i32 {
    var b: [48]u64 = undefined;
    const s = d.text();
    var w: i32 = @intCast(@min(3, shared(task_words, telling(s, &b))));
    if (d.state == .open) w += 8;
    if (signs(s).question) w += 2;
    if (has(s, &behaviour)) w += 2;
    if (has(s, &harmless)) w -= 3;
    return w;
}

fn binding(d: *const Doubt) bool {
    return !d.named and (d.state == .open or (d.state == .found and acted));
}

const carry_head = "\n\n[Doubts you wrote down before the reset, not settled yet. Settle each with a check that comes out differently if you are wrong, then send it with todo: done with what settled it in `backticks`, or skip:]";

pub fn carry(out: *Buf, checklist: []const u8) void {
    var k: usize = 0;
    const end = out.len + 2048;
    for (list[0..n]) |*d| {
        if (!d.isOpen() or out.len + text_max > end) continue;
        var b: [24]u8 = undefined;
        if (d.id != 0 and std.mem.indexOf(u8, checklist, std.fmt.bufPrint(&b, "\n[?] D{d} ", .{d.id}) catch unreachable) != null) continue;
        if (k == 0) out.add(carry_head);
        d.number();
        out.print("\nD{d}: {s}", .{ d.id, d.text() });
        k += 1;
    }
}

pub const Count = struct { done: usize = 0, guess: usize = 0, open: usize = 0 };

pub var record = Buf.init(128 << 10);

fn note(d: *const Doubt, end: []const u8) void {
    record.add(if (record.len > 0) ",{\"text\":" else "{\"text\":");
    bufm.str(&record, d.text());
    record.print(",\"found\":\"{s}\",\"end\":\"{s}\"", .{ if (d.listed_by_model) "listed" else "read", end });
    if (d.note_n > 0) {
        record.add(",\"said\":");
        bufm.str(&record, d.note_b[0..d.note_n]);
    }
    record.byte('}');
}

pub fn finish(out: *Buf, answer: []const u8) Count {
    defer clear();
    record.reset();
    hear(answer, false);
    var c = Count{};
    for (list[0..n]) |*d| switch (d.state) {
        .done => {
            c.done += 1;
            note(d, "done");
        },
        .guess => {
            c.guess += 1;
            note(d, "guess");
            if (d.named) continue;
            head(out);
            out.print("\n- {s}", .{d.words()});
        },
        .found, .open => if (binding(d)) {
            c.open += 1;
            note(d, "open");
        } else if (d.named) {
            c.guess += 1;
            note(d, "named");
        },
    };
    if (acted) c.open += too_many;
    var k: usize = 0;
    var b: [held_max]usize = undefined;
    for (weightiest(&b)) |i| {
        const d = &list[i];
        if (k == quoted_max) break;
        head(out);
        out.print("\n- \"{s}\" (the model's own words while it worked; nothing shows that it was settled)", .{d.text()});
        k += 1;
    }
    if (c.open > k) {
        head(out);
        out.print("\n- {d} more like {s}: awl log SESSION --doubts shows them", .{ c.open - k, if (k == 1) "this one" else "these" });
    }
    return c;
}

fn head(out: *Buf) void {
    if (out.len == 0) out.add("Not settled:");
}

pub fn recall(checklist: []const u8, stopped: bool) void {
    var it = std.mem.splitScalar(u8, checklist, '\n');
    while (it.next()) |l| {
        if (l.len < 5 or l[0] != '[' or l[2] != ']') continue;
        const id, const text = numbered(l[4..]);
        if (id == 0) continue;
        last_id = @max(last_id, id);
        if (!on or !stopped) continue;
        var d = Doubt{ .id = id, .from = ran.len, .state = switch (l[1]) {
            '?' => .open,
            '-' => .guess,
            'x' => .done,
            else => continue,
        } };
        d.text_n = clip(&d.text_b, text);
        d.note_n = if (d.state == .open) 0 else clip(&d.note_b, text);
        _ = hold(d);
    }
}

pub var at: ?i64 = null;
pub fn told(answer: []const u8, context: anytype, comptime f: fn (@TypeOf(context), *const Doubt) error{OutOfMemory}!void) !usize {
    defer clear();
    hear(answer, false);
    for (list[0..n]) |*d| try f(context, d);
    return too_many;
}

const t = std.testing;

fn start() void {
    clear();
    last_id = 0;
    on = true;
    task = null;
}

fn stop() void {
    clear();
    last_id = 0;
    on = false;
    task = null;
}

fn expectFound(text: []const u8, want: []const []const u8) !void {
    clear();
    scan(text);
    errdefer std.debug.print("in: {s}\n", .{text});
    try t.expectEqual(want.len, n);
    for (want, list[0..n]) |w, *d| try t.expectEqualStrings(w, d.text());
}

test "a guess, or a question with a leaning, is a doubt; a question the model turns to is not" {
    start();
    defer stop();
    for ([_][]const u8{
        "It's unlikely that a header line has a trailing blank.",
        "The spec doesn't say what an empty list prints, but probably just a newline.",
        "I’ll assume the timestamps are UTC.",
        "Hidden tests probably check the exact message.",
        "Hopefully the hidden tests don't pass a relative path.",
        "Edge case: two rules match, I'll keep the first one.",
        "The order isn't specified. I'll go with insertion order.",
        "\"Recent\" is ambiguous: 24 hours or since midnight. The simplest is 24 hours.",
        "Negative widths should be fine.",
        "I can't test this without a GPU.",
        "Strictly speaking the issue asks for a warning, not an error. I think an error is acceptable.",
    }) |s| try expectFound(s, &.{s});
    try expectFound("It is unlikely that a name has a tab in it. Now let me check the other callers of parse() and then write the docs.", &.{"It is unlikely that a name has a tab in it."});
    for ([_][]const u8{
        "Not sure whether parse() is called elsewhere. Let me grep.",
        "It's unlikely, but let me check with an empty file.",
        "It's unlikely that a name has a tab in it. Let me check.",
        "What if the file is missing? Then open() raises, and the caller prints it.",
        "The spec is ambiguous here, so I'll handle both cases.",
        "Now I run the tests and look at the output.",
        "Hopefully this passes now.",
        "I'm not sure why this fails, probably the cache.",
        "It's unlikely that the lock is the culprit.",
        "Not sure where the helper is, I think in utils.py.",
        "I think the function returns None here.",
        "The likely_value field and assume_role() stay as they are.",
        "The kernel code has if (unlikely(!ptr)) return -EINVAL;",
        "The token can't verify itself, so the server does it.",
        "```\n# unlikely, I assume\n```\nAll of it is there.",
    }) |s| try expectFound(s, &.{});
}

test "a doubt is told with the sentence it is about, once, on one line, and cut to whole characters" {
    start();
    defer stop();
    try expectFound("Should 'a..b' keep the empty part? That seems unlikely to come up.\nNext, the parser.", &.{"Should 'a..b' keep the empty part? That seems unlikely to come up."});
    try expectFound(
        "Negative offsets count from the end?\nUnlikely to be tested. Moving on.\n\nLater: negative offsets that count from the end are unlikely.",
        &.{"Negative offsets count from the end? Unlikely to be tested."},
    );
    var b: [text_max]u8 = undefined;
    const k = clip(&b, "é" ** 300);
    try t.expect(k <= text_max and std.unicode.utf8ValidateSlice(b[0..k]) and std.mem.endsWith(u8, b[0..k], "é…"));
}

fn sent(text: []const u8, s: []const u8, why: *Buf) []const u8 {
    why.reset();
    return (take(text, s, why) orelse return "plain").mark();
}

fn testTask(out: *Buf) void {
    out.add("Print one line per user,\n  sorted by name. Empty names are left out.");
}

test "settled only by what ran after it was given back, or by the task's words" {
    start();
    defer stop();
    task = &testTask;
    var out = Buf.init(1 << 16);
    defer out.free();
    var why = Buf.init(1 << 12);
    defer why.free();
    scan("It is unlikely that two users share a name.");
    _ = did("bash", "{\"command\":\"python3 -m pytest -q\"}");
    acted = true;
    try t.expectEqual(1, ask(&out, "Done.", false));
    try t.expect(std.mem.indexOf(u8, out.items(), "\nD1: It is unlikely that two users share a name.\n") != null);
    for ([_][]const u8{ "D1: the tests pass", "D1 `python3 -m pytest -q` passes", "D1 checked, `ok`" }) |s| {
        try t.expectEqualStrings("[?]", sent(s, "done", &why));
        try t.expect(std.mem.startsWith(u8, why.items(), "\nD1 stays open: "));
    }
    _ = did("bash", "{\"command\":\"printf 'ann\\\\nann\\\\n' |\\n  python3 users.py\"}");
    try t.expectEqualStrings("[x]", sent("D1: both lines are printed: `printf 'ann\\nann\\n' | python3 ...`", "done", &why));
    try t.expectEqual(0, why.len);
    try t.expectEqualStrings("[?]", sent("D1 what about blanks", "doubt", &why));
    try t.expectEqualStrings("plain", sent("D9 no such doubt", "done", &why));
    scan("Hidden tests likely want empty names kept.");
    out.reset();
    try t.expectEqual(2, ask(&out, "Done.", true));
    try t.expectEqualStrings("[x]", sent("D3 the task says \"empty names are left out\"", "done", &why));
}

test "a guess about tests closes nothing, and words of the task only what they are about" {
    start();
    defer stop();
    task = &testTask;
    var out = Buf.init(1 << 16);
    defer out.free();
    var why = Buf.init(1 << 12);
    defer why.free();
    acted = true;
    scan("It is unlikely that two users share a name.\nA name with a tab in it should be fine.");
    try t.expectEqual(2, ask(&out, "Done.", false));
    _ = did("bash", "{\"command\":\"python3 users.py\"}");
    for ([_][2][]const u8{
        .{ "D1 `python3 users.py`: the tests probably don't check this", "done" },
        .{ "D1 hidden tests won't have one", "skip" },
        .{ "D1 it won't be tested, see `python3 users.py`", "done" },
    }) |c| {
        try t.expectEqualStrings("[?]", sent(c[0], c[1], &why));
        try t.expectEqualStrings("\nD1 stays open: " ++ tests_say, why.items());
    }
    try t.expectEqualStrings("[?]", sent("D2 the task says \"Print one line per user\"", "done", &why));
    try t.expectEqualStrings("\nD2 stays open: " ++ no_answer, why.items());
    try t.expectEqualStrings("[x]", sent("D2 a tab stays in the line: \"Print one line per user\"", "done", &why));
    try t.expectEqualStrings("[x]", sent("D1 `python3 users.py` prints both, and test_users.py has the case", "done", &why));
    scan("Names in capitals are unlikely.");
    out.reset();
    const answer = "All done. Names in capitals are not handled, as the hidden tests are unlikely to have them.";
    try t.expectEqual(1, ask(&out, answer, true));
    try t.expectEqual(Count{ .done = 2, .guess = 1 }, finish(&out, answer));
}

test "at most five go back: the model's own first, then what the task and the program's behaviour are about, then the rest" {
    start();
    defer stop();
    task = &testTask;
    acted = true;
    var out = Buf.init(1 << 16);
    defer out.free();
    var why = Buf.init(1 << 12);
    defer why.free();
    scan(
        \\The comment on top is unlikely to be read.
        \\The cache directory should be fine.
        \\An exception from the socket is unlikely.
        \\The spec doesn't say if empty names are printed, probably not.
        \\Speed won't matter for a file of that size.
        \\I'll assume the names are sorted by bytes.
    );
    _ = sent("is a user without a mail address printed?", "doubt", &why);
    try t.expectEqual(5, ask(&out, "Done.", false));
    var at_: usize = 0;
    for ([_][]const u8{ "D1: is a user", "D2: The spec doesn't say", "D3: I'll assume the names", "D4: An exception", "D5: The cache" }) |x|
        at_ = std.mem.indexOfPos(u8, out.items(), at_, x) orelse return error.TestUnexpectedResult;
    try t.expect(std.mem.indexOf(u8, out.items(), "comment on top") == null);
}

test "a todo call that leaves an open doubt out does not close it" {
    start();
    defer stop();
    var out = Buf.init(1 << 16);
    defer out.free();
    var why = Buf.init(1 << 12);
    defer why.free();
    try t.expectEqualStrings("[?]", sent("are the dates in the export UTC?", "doubt", &why));
    try t.expectEqual(0, rest(&out));
    try t.expectEqualStrings("plain", sent("write the parser", "doing", &why));
    try t.expectEqual(1, rest(&out));
    try t.expectEqualStrings("\n[?] D1 are the dates in the export UTC?", out.items());
    try t.expectEqualStrings("[-]", sent("the dates in the export UTC? I took them as UTC", "skip", &why));
    out.reset();
    try t.expectEqual(0, rest(&out));
}

test "the answer names every guess and every doubt left open, and then the list is empty" {
    start();
    defer stop();
    var out = Buf.init(1 << 16);
    defer out.free();
    var why = Buf.init(1 << 12);
    defer why.free();
    scan("I'll assume the port is 8080.\nIt is unlikely that the socket is already open.");
    try t.expectEqual(0, ask(&out, "Done.", false));
    acted = true;
    try t.expectEqual(2, ask(&out, "Done.", false));
    try t.expectEqualStrings("[-]", sent("D1: The port is taken as 8080; with another one the check fails.", "skip", &why));
    out.reset();
    try t.expectEqual(Count{ .guess = 1, .open = 1 }, finish(&out, "Done."));
    try t.expectEqualStrings(
        \\Not settled:
        \\- The port is taken as 8080; with another one the check fails.
        \\- "It is unlikely that the socket is already open." (the model's own words while it worked; nothing shows that it was settled)
    , out.items());
    out.reset();
    try t.expectEqual(Count{}, finish(&out, "Done."));
    try t.expectEqual(0, out.len);
}

test "a doubt the answer itself names is not asked about, nor told twice" {
    start();
    defer stop();
    acted = true;
    var out = Buf.init(1 << 16);
    defer out.free();
    scan("I'll assume the timestamps in the export are UTC.");
    try t.expectEqual(1, ask(&out, "The export has timestamps in UTC. All tests pass.", false));
    out.reset();
    const answer = "All tests pass. I assumed that the export's timestamps are UTC; if that is wrong, every date is off.";
    try t.expectEqual(0, ask(&out, answer, false));
    try t.expectEqual(Count{ .guess = 1 }, finish(&out, answer));
    try t.expectEqual(0, out.len);
}

test "what counts as work, and what a call leaves as evidence" {
    start();
    defer stop();
    for ([_][]const u8{
        "rg -n 'a|b > c' src | head -5",
        "cd src && sed -n '1,20p' a.py; git log --oneline 2>/dev/null",
        "cat a.py 2>&1 | wc -l",
        "find . -name '*.py'",
    }) |c| try t.expect(onlyReads(c));
    for ([_][]const u8{
        "python3 -m pytest",
        "echo x > a.py",
        "cat a.py | tee b.py",
        "echo \"$(rm a.py)\"",
        "sed -i s/a/b/ a.py",
        "find . -name '*.pyc' -delete",
        "git commit -m x",
        "ls & rm a.py",
    }) |c| try t.expect(!onlyReads(c));
    try t.expect(did("bash", "{\"timeout\":5,\"command\":\"make \\\"all\\\"\"}"));
    try t.expect(!did("bash", "{\"command\":\"ls\"}"));
    try t.expect(!did("read", "{\"path\": \"src/a.zig\", \"offset\": 3}"));
    try t.expect(!did("todo", "{\"items\":[]}"));
    try t.expect(did("edit", "{\"path\":\"b.py\",\"edits\":[{\"old_string\":\"secret one\",\"new_string\":\"two\"}]}"));
    try t.expect(did("bash", "{\"command\":\"a  -v\",\"then\":[{\"command\":\"b\\n\"}]}"));
    try t.expectEqualStrings("make \"all\"\nls\nsrc/a.zig\nb.py\na -v\nb \n", ran.items());
}

test "more doubts than fit: none goes unsaid" {
    start();
    defer stop();
    acted = true;
    var b: [200]u8 = undefined;
    for (0..held_max + 3) |i| scan(try std.fmt.bufPrint(&b, "It is unlikely that alpha{d} beta{d} gamma{d} delta{d}.", .{ i, i, i, i }));
    try t.expectEqual(held_max, n);
    var out = Buf.init(1 << 16);
    defer out.free();
    try t.expectEqual(asked_max, ask(&out, "Done.", false));
    out.reset();
    try t.expectEqual(held_max + 3, finish(&out, "Done.").open);
    try t.expect(std.mem.endsWith(u8, out.items(), "\n- 30 more like these: awl log SESSION --doubts shows them"));
}

test "a reset's note has the open doubts the checklist does not show; an opened session holds a stopped run's" {
    start();
    defer stop();
    acted = true;
    var out = Buf.init(1 << 16);
    defer out.free();
    recall("Checklist (current):\n[x] D3 `make` ran\n[?] D4 are blanks kept?\n[-] D7 took UTC\n[ ] ship it\n(2/4 done)", true);
    try t.expectEqual(3, n);
    scan("The lock file should be fine by then.");
    carry(&out, "Checklist (current):\n[?] D4 are blanks kept?\n(0/1 done)");
    try t.expectEqualStrings(carry_head ++ "\nD8: The lock file should be fine by then.", out.items());
    out.reset();
    try t.expectEqual(Count{ .done = 1, .guess = 1, .open = 2 }, finish(&out, "Done."));
    recall("Checklist (current):\n[?] D12 old\n(0/1 done)", false);
    try t.expectEqual(0, n);
    try t.expectEqual(12, last_id);
}
