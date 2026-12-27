const std = @import("std");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const sorted = @import("sorted.zig");
const unquote = @import("agents.zig").unquote;

pub var on = false;
pub var in_prompt = false;
pub var acted = false;
pub var over = false;
pub var task: ?*const fn (*Buf) void = null;
pub var fileSum: ?*const fn ([]const u8) ?u64 = null;

const held_max = 1024;
const asked_max = 5;
const quoted_max = 5;
const sort_bytes = 16 << 10;
const text_max = 320;

const State = enum { found, open, done, guess, sorted, dropped };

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
    before: bool = false,
    cited: ?usize = null,
    place: usize = 0,
    to_sort: bool = false,
    q: u32 = 0,
    settling: bool = false,
    earlier: bool = false,
    about_n: usize = 0,
    text_b: [text_max]u8 = undefined,
    note_b: [text_max]u8 = undefined,
    about_b: [48]u64 = undefined,

    pub fn text(d: *const Doubt) []const u8 {
        return d.text_b[0..d.text_n];
    }

    fn say(d: *Doubt, s: []const u8) void {
        d.text_n = clip(&d.text_b, s);
        d.about_n = telling(d.text(), &d.about_b).len;
    }

    fn about(d: *const Doubt) []const u64 {
        return d.about_b[0..d.about_n];
    }

    pub fn words(d: *const Doubt) []const u8 {
        return if (d.note_n > 0 and !d.isOpen()) d.note_b[0..d.note_n] else d.text();
    }

    pub fn mark(d: *const Doubt) []const u8 {
        return switch (d.state) {
            .found, .open => "[?]",
            .done, .sorted => "[x]",
            .guess, .dropped => "[-]",
        };
    }

    pub fn isQuestion(d: *const Doubt) bool {
        return d.q != 0;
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
pub var sorting = false;
var sorts: u8 = 0;
var settling = false;
var ran = Buf.init(4 << 20);
var commands_at: std.StaticBitSet((4 << 20) + 1) = undefined;
var paths_at: std.StaticBitSet((4 << 20) + 1) = undefined;
var changed_at: std.StaticBitSet((4 << 20) + 1) = undefined;

pub const End = struct {
    exit: ?u32,
    how: []const u8,
    piped: bool = false,

    fn put(e: End, out: *Buf) void {
        const x = e.exit orelse return out.add(e.how);
        if (e.piped) out.print("unknown (pipe, exit {d})", .{x}) else out.print("exit {d}", .{x});
    }

    fn isBad(e: End) bool {
        return if (e.exit == null) !std.mem.eql(u8, e.how, not_known) else !e.piped;
    }
};
pub const not_known = "unknown";
const Bad = struct { from: usize, to: usize, end: End, job: usize };
var bad: [4096]Bad = undefined;
var bad_n: usize = 0;
var last_ran: usize = 0;
var last_piped = false;

pub fn cameOut(exit: ?u32, how: []const u8, job: ?usize) void {
    if (!on or (exit == 0 and !last_piped)) return;
    bad[bad_n % bad.len] = .{ .from = last_ran, .to = ran.len, .end = .{ .exit = exit, .how = how, .piped = last_piped }, .job = if (exit == null) job orelse 0 else 0 };
    bad_n += 1;
}

pub fn jobCameOut(job: usize, exit: u32) void {
    for (bad[0..@min(bad_n, bad.len)]) |*b| if (b.job == job) {
        if (exit == 0 and !b.end.piped) b.to = b.from else b.end.exit = exit;
        b.job = 0;
    };
}

fn endAt(p: usize) ?End {
    if (bad_n > bad.len and p < bad[bad_n % bad.len].from) return .{ .exit = null, .how = not_known };
    return for (bad[0..@min(bad_n, bad.len)]) |*b| (if (p >= b.from and p < b.to) break b.end) else null;
}

fn citedAt(from: usize, said: []const u8) ?usize {
    if (ran.full()) return null;
    var best: ?Run = null;
    var i: usize = 0;
    while (i < said.len) {
        const q = quoteAt(said, i) orelse {
            i += 1;
            continue;
        };
        i = q.end;
        best = better(best, (cites(from, q.said) orelse continue).run);
    }
    return if (best) |r| r.at else null;
}

fn better(a: ?Run, b: ?Run) ?Run {
    const x = a orelse return b;
    const y = b orelse return a;
    return if (x.named and x.passed()) x else if (y.passed() and !y.named) x else y;
}

fn endNow(d: *const Doubt) ?End {
    return endAt(lastRun(d.cited orelse return null));
}

fn lastRun(p: usize) usize {
    const all = ran.items();
    var lines = std.mem.splitScalar(u8, all[p..], '\n');
    const line = lines.first();
    var last = p;
    while (lines.next()) |l| {
        const at_ = @intFromPtr(l.ptr) - @intFromPtr(all.ptr);
        if (std.mem.eql(u8, l, line) and commands_at.isSet(at_)) last = at_;
    }
    return last;
}

pub fn clear() void {
    n = 0;
    bad_n = 0;
    too_many = 0;
    acted = false;
    sorting = false;
    sorts = 0;
    settling = false;
    forgetFinished();
    ran.reset();
}

pub fn newRun() void {
    defer over = false;
    sorting = false;
    sorts = 0;
    settling = false;
    forgetFinished();
    for (list[0..n]) |*d| d.earlier = isAside(d);
    if (over) return;
    acted = false;
    for (list[0..n]) |*d| d.before = true;
}

fn waits(d: *const Doubt) bool {
    return d.before and !acted;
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
    "assumed",         "assumes",          "assume",      "assumption",   "assumptions",  "guess",         "guessed",       "not tested",     "not checked", "not confirmed",
    "unverified",      "unsettled",        "didn't test", "did not test", "didn't check", "did not check", "didn't verify", "did not verify", "read it as",  "if that is wrong",
    "if that's wrong", "if this is wrong",
} ++ pairs(&.{ "couldn't", "could not", "can't", "cannot", "can not", "unable to" }, &.{ "test", "verify", "check", "confirm", "tell", "reproduce", "run", "find", "see", "say", "try" });
const takings = [_][]const u8{ "took", "taken", "taking", "treated" };
const as_what = [_][]const u8{ "as", "to be", "to mean" };
const headings = [_][]const u8{
    "assumption", "assumptions",     "guesses", "open question", "open questions", "unverified", "not verified", "not checked", "not tested", "not confirmed", "not settled", "unsettled",
    "uncertain",  "what is unclear", "caveat",  "caveats",
};

fn pairs(comptime first: []const []const u8, comptime then: []const []const u8) [first.len * then.len][]const u8 {
    comptime {
        var all: [first.len * then.len][]const u8 = undefined;
        for (first, 0..) |a, i| for (then, 0..) |b, j| {
            all[i * then.len + j] = a ++ " " ++ b;
        };
        return all;
    }
}

const test_nouns = [_][]const u8{ "tests", "test suite", "test cases", "the test", "a test", "any test", "no test" };
const unseen_tests = [_][]const u8{
    "hidden test",     "hidden tests", "grader", "graders", "won't be tested", "will not be tested", "wouldn't be tested", "not going to be tested", "unlikely to be tested", "probably not tested",
    "unlikely tested",
};
const hedges = [_][]const u8{
    "probably", "likely", "presumably", "hopefully", "unlikely to", "unlikely that", "is unlikely", "are unlikely",
} ++ pairs(&.{ "tests", "test suite", "test cases", "the test" }, &.{ "may", "might", "could", "would" }) ++
    pairs(&opinions, &.{ "tests", "the tests", "a test", "any test", "no test", "that tests", "that the tests", "that a test", "that any test", "that no test" });
const opinions = [_][]const u8{ "i doubt", "i think", "i guess", "i assume", "i expect", "i believe" };
const forecasts = [_][]const u8{ "won't", "will not", "wouldn't", "would not", "not going to", "never going to" };
const denials = [_][]const u8{ "no", "not", "never", "don't", "doesn't", "isn't", "aren't", "can't", "cannot" };
const test_verbs = [_][]const u8{
    "check",     "checks",       "cover", "covers", "covered", "exercise", "exercises", "have", "has", "hit", "hits", "include", "includes", "look", "see", "care", "notice", "want", "come up", "in the tests",
    "in a test", "by the tests",
};
const uncovered = pairs(&.{ "tests don't", "tests do not" }, &.{ "check", "test", "cover", "have", "look", "notice", "care", "exercise", "hit", "include", "see" });
const own_tests = [_][]const u8{ "existing", "added", "wrote", "ran", "pass", "passes", "passed", "new test", "new tests", "my test", "my tests" };
const behaviour = [_][]const u8{
    "empty", "null",   "none",    "nil",        "zero",      "negative", "missing", "blank",    "input",      "inputs",     "output",   "outputs", "return",   "returns",
    "raise", "raises", "error",   "errors",     "exception", "default",  "order",   "sorted",   "duplicate",  "duplicates", "overflow", "timeout", "encoding", "unicode",
    "exit",  "caller", "callers", "concurrent", "race",      "option",   "header",  "existing", "compatible", "wrong",      "delete",   "deletes", "deleted",
};
const harmless = [_][]const u8{
    "comment", "comments", "docstring", "readme", "changelog", "formatting", "style", "naming", "wording", "typo", "lint", "linter", "performance", "slow", "slower", "faster", "speed",
};

const Signs = struct { at: usize = 0, guess: bool = false, question: bool = false, lean: bool = false, check: bool = false, search: bool = false, naming: bool = false };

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
                if (std.mem.eql(u8, f, "guess") or (std.mem.eql(u8, f, "question") and !r.guess)) r.at = i;
                @field(r, f) = true;
                break;
            };
        }
    }
    r.naming = r.naming or (has(s, &takings) and has(s, &as_what));
    return r;
}

fn has(s: []const u8, table: []const []const u8) bool {
    for (s, 0..) |c, i| {
        if (!wordChar(c) or (i > 0 and wordChar(s[i - 1]))) continue;
        for (table) |p| if (p[0] == std.ascii.toLower(c) and phraseAt(s, i, p)) return true;
    }
    return false;
}

fn aboutTests(s: []const u8, proven: bool) bool {
    var it = Sentences{ .text = s, .least = 1 };
    while (it.next()) |x| {
        const one = s[x[0]..x[1]];
        if (has(one, &unseen_tests)) return true;
        if (!namesTests(one)) continue;
        if (has(one, &hedges) or (has(one, &forecasts) and has(one, &test_verbs))) return true;
        if (has(one, &own_tests)) continue;
        if (has(one, &uncovered) or (!proven and (has(one, &opinions) or (has(one, &denials) and has(one, &test_verbs))))) return true;
    }
    return false;
}

fn namesTests(s: []const u8) bool {
    for (s, 0..) |c, i| {
        if (!wordChar(c) or (i > 0 and (wordChar(s[i - 1]) or s[i - 1] == '/' or s[i - 1] == '.'))) continue;
        for (test_nouns) |p| if (phraseAt(s, i, p) and (i + p.len >= s.len or s[i + p.len] != '/')) return true;
    }
    return false;
}

const Sentences = struct {
    text: []const u8,
    at: usize = 0,
    least: usize = 8,
    never_closed: usize = std.math.maxInt(usize),

    fn next(it: *Sentences) ?[2]usize {
        const all = it.text;
        while (it.at < all.len) {
            while (it.at < all.len and std.ascii.isWhitespace(all[it.at])) it.at += 1;
            if (std.mem.startsWith(u8, all[it.at..], "```")) {
                it.at = it.pastCode();
                continue;
            }
            const a = it.at;
            while (it.at < all.len and all[it.at] != '\n') {
                const c = all[it.at];
                if (c == '`' and std.mem.startsWith(u8, all[it.at..], "```")) break;
                it.at += 1;
                if ((c == '.' or c == '?' or c == '!') and (it.at == all.len or all[it.at] == ' ') and !short(all[a..it.at])) break;
            }
            if (it.at - a >= it.least) return .{ a, it.at };
        }
        return null;
    }

    fn pastCode(it: *Sentences) usize {
        const all = it.text;
        var to = it.at;
        while (to < all.len and all[to] == '`') to += 1;
        const ticks = all[it.at..to];
        var eol = std.mem.indexOfScalarPos(u8, all, to, '\n') orelse all.len;
        if (std.mem.indexOfPos(u8, all[0..eol], to, ticks)) |end| return end + ticks.len;
        var info = std.mem.tokenizeAny(u8, all[to..eol], " \t\r");
        _ = info.next();
        _ = info.next();
        const says_what = to < all.len and wordChar(all[to]);
        if ((info.next() != null and !says_what) or ticks.len >= it.never_closed) return to;
        while (eol < all.len) {
            const line = eol + 1;
            eol = std.mem.indexOfScalarPos(u8, all, line, '\n') orelse all.len;
            const l = std.mem.trimStart(u8, all[line..eol], " \t\r>");
            var k: usize = 0;
            while (k < l.len and l[k] == '`') k += 1;
            if (k < ticks.len) continue;
            if (k < l.len and wordChar(l[k])) return to;
            return line + (eol - line - l.len) + k;
        }
        it.never_closed = ticks.len;
        return to;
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
            const apart = pair and after.?[0] - s[1] > 3;
            var from = s[0];
            const to = if (pair) after.?[1] else s[1];
            if (before) |x| if (s[1] - s[0] < 80 and s[0] - x[1] <= 3 and to - x[0] <= text_max) {
                from = x[0];
            };
            var kept = Buf.init(4096);
            defer kept.free();
            if (pair and (apart or to - from > text_max)) {
                part(&kept, text[s[0]..s[1]], a.at, text_max / 2 - 8);
                kept.byte(' ');
                part(&kept, text[after.?[0]..to], b.at, text_max / 2 - 8);
            } else part(&kept, text[from..to], s[0] - from + a.at, text_max - 8);
            found(kept.items());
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

fn part(out: *Buf, s: []const u8, at_: usize, max: usize) void {
    if (s.len <= max) return out.add(s);
    var a = if (at_ + 100 > max) at_ -| max / 2 else 0;
    if (a > 0) a = if (std.mem.indexOfScalarPos(u8, s[0..at_], a, ' ')) |x| x + 1 else a;
    while (a < s.len and (s[a] & 0xC0) == 0x80) a += 1;
    var b = @min(s.len, a + max);
    while (b < s.len and (s[b] & 0xC0) == 0x80) b -= 1;
    if (a > 0) out.add("…");
    out.add(s[a..b]);
    if (b < s.len) out.add("…");
}

fn found(s: []const u8) void {
    var d = Doubt{ .t = at };
    d.say(s);
    for (list[0..n]) |*x| {
        if (repeats(x.text(), x.about(), d.text(), d.about())) return;
        var b: [48]u64 = undefined;
        const note_ = x.note_b[0..x.note_n];
        if (note_.len > 0 and repeats(note_, telling(note_, &b), d.text(), d.about())) return;
    }
    d.settling = settling and for (list[0..n]) |*x| {
        if (x.q != 0 and x.isOpen()) break true;
    } else false;
    _ = hold(d);
}

fn hold(d: Doubt) ?*Doubt {
    if (n == held_max) {
        const k = for (list[0..n], 0..) |*x, i| (if (x.state == .done or x.state == .sorted or x.state == .dropped) break i) else blk: {
            too_many += 1;
            var i = n;
            while (d.listed_by_model and i > 0) {
                i -= 1;
                if (list[i].state == .found) break :blk i;
            }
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
    var wa: [48]u64 = undefined;
    var wb: [48]u64 = undefined;
    return repeats(a, telling(a, &wa), b, telling(b, &wb));
}

fn repeats(a: []const u8, wa: []const u64, b: []const u8, wb: []const u64) bool {
    if (std.ascii.eqlIgnoreCase(a, b)) return true;
    const least = @min(wa.len, wb.len);
    const both = common(wa, wb);
    return both >= 2 and both + least / 8 >= least;
}

fn alike(a: []const u64, b: []const u64) bool {
    const both = common(a, b);
    return both >= 2 and both * 10 >= @min(a.len, b.len) * 7;
}

fn common(a: []const u64, b: []const u64) usize {
    var k: usize = 0;
    for (a) |w| k += @intFromBool(std.mem.indexOfScalar(u64, b, w) != null);
    return k;
}

const Telling = struct {
    s: []const u8,
    i: usize = 0,

    const plain = " the and for not are was has had can may but its isn don let you use that this then than them they there these those with would could should might will have been also just only from what when where which about because unlike unlikely probably likely hidden test task spec say assume assumed assuming guess ambiguou unclear fine go goe going tested later next case come thi doe verify verified confirm confirmed unable cannot happen doesn won wouldn shouldn couldn any anything something ";

    fn next(it: *Telling) ?u64 {
        const s = it.s;
        while (it.i < s.len) {
            const from = it.i;
            while (it.i < s.len and wordChar(s[it.i])) it.i += 1;
            var w = s[from..it.i];
            it.i += @intFromBool(it.i == from);
            if (w.len > 3 and std.ascii.toLower(w[w.len - 1]) == 's') w.len -= 1;
            if (w.len == 0 or w.len > 30 or (w.len < 3 and !std.ascii.isDigit(w[0]))) continue;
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
    last_ran = ran.len;
    last_piped = false;
    const changes = eq(u8, name, "write") or eq(u8, name, "edit");
    var value = Buf.init(args.len + 1);
    defer value.free();
    var commands: usize = 0;
    var works = false;
    var is_command = false;
    var is_path = false;
    var skip = false;
    var i: usize = 0;
    while (std.mem.indexOfScalarPos(u8, args, i, '"')) |a| {
        i = a + 1;
        while (i < args.len and args[i] != '"') i += if (args[i] == '\\') 2 else 1;
        const raw = args[a + 1 .. @min(i, args.len)];
        i += 1;
        if (i < args.len and std.mem.startsWith(u8, std.mem.trimStart(u8, args[i..], " \t\r\n"), ":")) {
            const key = @import("tools.zig").awlName(raw) orelse raw;
            skip = changes and !eq(u8, key, "path");
            is_command = eq(u8, name, "bash") and eq(u8, key, "command");
            is_path = !eq(u8, name, "bash") and eq(u8, key, "path");
            continue;
        }
        if (skip) continue;
        value.reset();
        const v = unquote(raw, value.extend(raw.len));
        if (is_command) {
            commands += 1;
            works = works or !onlyReads(v);
            last_piped = last_piped or piped(v);
        }
        commands_at.setValue(ran.len, is_command);
        paths_at.setValue(ran.len, is_path);
        changed_at.setValue(ran.len, is_path and changes);
        oneLine(v, &ran);
        ran.byte('\n');
    }
    if (eq(u8, name, "bash")) return works or commands == 0;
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

fn piped(cmd: []const u8) bool {
    var in_quotes = for ([_][]const u8{ "sh -", "ssh ", "eval " }) |x| (if (std.mem.indexOf(u8, cmd, x) != null) break true) else false;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < cmd.len) : (i += 1) {
        const c = cmd[i];
        const next = if (i + 1 < cmd.len) cmd[i + 1] else 0;
        if (c == '|') {
            if (next == '|') i += 1 else if (quote == 0 or in_quotes) return true;
        } else if (quote != 0 and c == quote) {
            quote = 0;
        } else if (quote == '\'') {
            continue;
        } else if (c == '\\') {
            i += 1;
        } else if (quote == '"') {
            in_quotes = in_quotes or c == '`' or (c == '$' and next == '(');
        } else if (c == '\'' or c == '"') {
            quote = c;
        } else {
            const comment = c == '#' and (i == 0 or std.mem.indexOfScalar(u8, " \t\r\n;&|()", cmd[i - 1]) != null);
            in_quotes = in_quotes or comment or (c == '<' and next == '<') or (c == '$' and next == '\'');
        }
    }
    return false;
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

const Quote = struct { said: []const u8, end: usize };

fn quoteAt(s: []const u8, i: usize) ?Quote {
    if (s[i] == '`') {
        const from = pastTicks(s, i);
        var to = from;
        while (std.mem.indexOfScalarPos(u8, s, to, '`')) |a| {
            to = pastTicks(s, a);
            if (to - a == from - i) return .{ .said = s[from..a], .end = to };
        }
        return .{ .said = "", .end = from };
    }
    for ([_][2][]const u8{ .{ "\"", "\"" }, .{ "“", "”" }, .{ "'", "'" } }) |q| {
        if (!std.mem.startsWith(u8, s[i..], q[0])) continue;
        const from = i + q[0].len;
        var to = std.mem.indexOfPos(u8, s, from, q[1]) orelse return null;
        if (q[0][0] == '\'') {
            if ((i > 0 and wordChar(s[i - 1])) or from == s.len or s[from] == ' ') return null;
            while (s[to - 1] == ' ' or (to + 1 < s.len and wordChar(s[to + 1]))) to = std.mem.indexOfPos(u8, s, to + 1, q[1]) orelse return null;
        }
        return .{ .said = s[from..to], .end = to + q[1].len };
    }
    return null;
}

fn pastTicks(s: []const u8, i: usize) usize {
    return std.mem.indexOfNonePos(u8, s, i, "`") orelse s.len;
}

fn ownWords(d: *const Doubt, said: []const u8, out: *Buf) void {
    var rest_ = Buf.init(said.len + 1);
    defer rest_.free();
    var i: usize = 0;
    while (i < said.len) {
        const q = quoteAt(said, i);
        rest_.byte(if (q != null) ' ' else said[i]);
        i = if (q) |x| x.end else i + 1;
    }
    var it = Sentences{ .text = rest_.items(), .least = 1 };
    while (it.next()) |x| {
        const one = std.mem.trim(u8, rest_.items()[x[0]..x[1]], " .?!:-");
        if (one.len >= 8 and std.ascii.indexOfIgnoreCase(d.text(), one) != null) continue;
        out.add(rest_.items()[x[0]..x[1]]);
        out.byte('\n');
    }
}

fn answers(d: *const Doubt, quoted: []const u8, own: []const u8) bool {
    return d.about_n == 0 or shared(quoted, d.about()) > 0 or shared(own, d.about()) > 0;
}

fn unmarked(s: []const u8, out: *Buf) void {
    for (s) |c| if (c != '*' and c != '`') out.byte(c);
}

fn holdsWords(line: []const u8, p: []const u8) bool {
    if (std.mem.eql(u8, line, p)) return true;
    if (p.len < 4) return false;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, line, i, p)) |a| : (i = a + 1) {
        const b = a + p.len;
        if ((a == 0 or !wordChar(p[0]) or !wordChar(line[a - 1])) and (b == line.len or !wordChar(p[p.len - 1]) or !wordChar(line[b]))) return true;
    }
    return false;
}

const Pieces = struct {
    s: []const u8,

    fn next(it: *Pieces) ?[]const u8 {
        if (it.s.len == 0) return null;
        const a = std.mem.indexOf(u8, it.s, "...") orelse it.s.len;
        const b = std.mem.indexOf(u8, it.s, "…") orelse it.s.len;
        const end = @min(a, b);
        const one = std.mem.trim(u8, it.s[0..end], " ");
        it.s = it.s[@min(it.s.len, end + 3)..];
        return if (std.mem.startsWith(u8, one, "$ ")) one[2..] else one;
    }
};

const Run = struct {
    at: usize,
    named: bool,

    fn passed(r: Run) bool {
        return endAt(r.at) == null;
    }
};
const Cited = struct { run: ?Run = null };

fn ranSince(start_: usize, quoted: []const u8) ?Cited {
    var whole: ?Run = null;
    var bad_in: ?Run = null;
    var good_in: ?Run = null;
    var any = false;
    var file = false;
    var pieces = Pieces{ .s = quoted };
    while (pieces.next()) |one| {
        if (one.len < 2) continue;
        var from = @min(start_, ran.len);
        var since = std.mem.splitScalar(u8, ran.items()[from..], '\n');
        while (since.next()) |l| : (from += l.len + 1) {
            const all = std.mem.eql(u8, l, one);
            if (!all and !holdsWords(l, one)) continue;
            any = true;
            const r = Run{ .at = from, .named = all or startsIn(l, one) };
            if (!commands_at.isSet(from)) {
                file = file or (paths_at.isSet(from) and std.mem.endsWith(u8, l, one) and (all or l[l.len - one.len - 1] == '/'));
            } else if (all) {
                if (whole == null or whole.?.at < from) whole = r;
            } else if (r.passed()) {
                if (good_in == null or r.named or !good_in.?.named) good_in = r;
            } else if (endAt(lastRun(from)) != null) {
                if (bad_in == null or bad_in.?.at < from) bad_in = r;
            }
        }
    }
    if (!any) return null;
    return .{ .run = whole orelse if (file) null else bad_in orelse good_in };
}

fn startsIn(line: []const u8, p: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, line, i, p)) |a| : (i = a + 1) {
        const before = std.mem.trimEnd(u8, line[0..a], " ");
        if (before.len == 0 or std.mem.indexOfScalar(u8, ";&|(", before[before.len - 1]) != null) return true;
    }
    return false;
}

fn cites(from: usize, said: []const u8) ?Cited {
    var line = Buf.init(said.len + 1);
    defer line.free();
    oneLine(said, &line);
    if (ranSince(from, line.items())) |c| return c;
    const first = std.mem.indexOfScalar(u8, said, '\n') orelse return null;
    line.reset();
    oneLine(said[first..], &line);
    if (ranSince(from, std.mem.trim(u8, line.items(), " "))) |c| return c;
    var all: ?Cited = null;
    var lines = std.mem.splitScalar(u8, said[first + 1 ..], '\n');
    while (lines.next()) |l| if (ranSince(from, std.mem.trim(u8, l, " \t\r"))) |c| {
        all = .{ .run = better(if (all) |x| x.run else null, c.run) };
    };
    return all;
}

fn settles(d: *const Doubt, said: []const u8, own: []const u8) Proof {
    if (ran.full()) return .yes;
    var i: usize = 0;
    while (i < said.len) {
        const q = quoteAt(said, i) orelse {
            i += 1;
            continue;
        };
        i = q.end;
        if (cites(d.from, q.said) != null) return .yes;
    }
    return inTask(d, said, own);
}

fn inTask(d: *const Doubt, said: []const u8, own: []const u8) Proof {
    var words = Buf.init(16 << 20);
    defer words.free();
    if (task) |f| {
        var raw = Buf.init(16 << 20);
        defer raw.free();
        f(&raw);
        var plain = Buf.init(16 << 20);
        defer plain.free();
        unmarked(raw.items(), &plain);
        oneLine(plain.items(), &words);
    }
    var beside = false;
    var i: usize = 0;
    while (i < said.len) {
        const q = quoteAt(said, i) orelse {
            i += 1;
            continue;
        };
        i = q.end;
        var line = Buf.init(q.said.len + 1);
        defer line.free();
        oneLine(q.said, &line);
        var pieces = Pieces{ .s = line.items() };
        var p: []const u8 = "";
        while (pieces.next()) |one| if (one.len > p.len) {
            p = one;
        };
        var plain = Buf.init(p.len + 1);
        defer plain.free();
        unmarked(p, &plain);
        const w = plain.items();
        if (w.len < 8 or (w.len < 12 and std.mem.indexOfScalar(u8, w, ' ') == null) or std.ascii.indexOfIgnoreCase(words.items(), w) == null) continue;
        if (answers(d, w, own)) return .yes;
        beside = true;
    }
    return if (beside) .beside else .none;
}

const Finished = struct { at: usize, len: usize, sum: ?u64 };
var finished: [64]Finished = undefined;
var finished_n: usize = 0;
var given = false;
var said_by_user: usize = 0;
var quoted_lines: [64]u64 = undefined;
var quoted_n: usize = 0;
var late_said = false;

fn keepFinished() void {
    if (given) return;
    given = true;
    said_by_user = userSaid();
    const sum = fileSum orelse return;
    var from: usize = 0;
    var it = std.mem.splitScalar(u8, ran.items(), '\n');
    while (it.next()) |l| : (from += l.len + 1) {
        if (l.len == 0 or !changed_at.isSet(from) or isTest(l)) continue;
        const x = Finished{ .at = from, .len = l.len, .sum = sum(l) orelse continue };
        if (finished_n == finished.len) return;
        const known = for (finished[0..finished_n]) |f| {
            if (f.sum == x.sum and oneFile(pathOf(f), pathOf(x))) break true;
        } else false;
        if (known) continue;
        finished[finished_n] = x;
        finished_n += 1;
    }
}

fn userSaid() usize {
    var b = Buf.init(16 << 20);
    defer b.free();
    if (task) |f| f(&b);
    return b.len;
}

fn oneFile(a: []const u8, b: []const u8) bool {
    const long, const short = if (a.len > b.len) .{ a, b } else .{ b, a };
    return std.mem.endsWith(u8, long, short) and (long.len == short.len or long[long.len - short.len - 1] == '/');
}

fn isTest(path: []const u8) bool {
    const folder = std.fs.path.basename(std.fs.path.dirname(path) orelse "");
    return for ([_][]const u8{ folder, std.fs.path.basename(path) }) |x| {
        if (std.ascii.indexOfIgnoreCase(x, "test") != null) break true;
    } else false;
}

fn forgetFinished() void {
    finished_n = 0;
    quoted_n = 0;
    given = false;
    late_said = false;
}

fn pathOf(f: Finished) []const u8 {
    const p = ran.items()[f.at..][0..f.len];
    return if (std.mem.startsWith(u8, p, "./")) p[2..] else p;
}

fn changedLate(out: *Buf) usize {
    const sum = fileSum orelse return 0;
    if (finished_n > 0 and userSaid() != said_by_user) finished_n = 0;
    var k: usize = 0;
    for (finished[0..finished_n]) |f| {
        if (sum(pathOf(f)) == f.sum) continue;
        out.print("{s}`{s}`", .{ if (k == 0) "" else ", ", pathOf(f) });
        k += 1;
    }
    return k;
}

fn accept(said: []const u8, open: bool) void {
    if (finished_n == 0) return;
    const sum = fileSum orelse return;
    const key = std.hash.Wyhash.hash(0, said);
    if (!open and std.mem.indexOfScalar(u64, quoted_lines[0..quoted_n], key) != null) return;
    const of = &Doubt{};
    var own = Buf.init(said.len + 1);
    defer own.free();
    ownWords(of, said, &own);
    if (aboutTests(own.items(), false)) return;
    const by_the_task = inTask(of, said, own.items()) != .none;
    if (!by_the_task and !has(said, &.{"both"})) return;
    for (finished[0..finished_n]) |*f| {
        if (by_the_task or std.mem.indexOf(u8, said, std.fs.path.basename(pathOf(f.*))) != null) f.sum = sum(pathOf(f.*));
    }
    if (quoted_n == quoted_lines.len) return;
    quoted_lines[quoted_n] = key;
    quoted_n += 1;
}

pub fn sayLate(why: *Buf) void {
    if (late_said) return;
    var files = Buf.init(64 << 10);
    defer files.free();
    if (changedLate(&files) == 0) return;
    late_said = true;
    why.print("\nYou changed {s} after your answer, and your list quotes no words of the task for it" ++ late_tail, .{files.items()});
}

fn numbered(whole: []const u8) struct { u32, []const u8 } {
    const s = std.mem.trimStart(u8, whole, "[(*");
    if (s.len < 2 or (s[0] != 'D' and s[0] != 'd')) return .{ 0, whole };
    var i: usize = 1;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == 1 or (i < s.len and wordChar(s[i]))) return .{ 0, whole };
    return .{ std.fmt.parseInt(u32, s[1..i], 10) catch return .{ 0, whole }, std.mem.trimStart(u8, s[i..], " :.-\t\r\n])*") };
}

pub fn take(text: []const u8, status: []const u8, why: *Buf) ?*Doubt {
    if (!on) return null;
    const eq = std.mem.eql;
    const id, const said = numbered(std.mem.trim(u8, text, " \t\r\n"));
    const raised = eq(u8, status, "doubt");
    if (eq(u8, status, "done")) accept(said, id != 0 and if (byNumber(id)) |x| x.isOpen() else false);
    const d = for (list[0..n]) |*x| {
        if (if (id != 0) x.id == id else (raised or x.state == .open) and same(x.text(), said)) break x;
    } else if (raised) blk: {
        var x = Doubt{ .listed_by_model = true };
        x.say(said);
        if (x.text_n == 0) return null;
        break :blk hold(x) orelse return null;
    } else return null;
    d.listed = true;
    if (d.state == .sorted) return d;
    const again = raised and !d.isOpen();
    if (again) {
        d.id = 0;
        d.cited = null;
    }
    d.number();
    const done = eq(u8, status, "done");
    if (d.isOpen() or again) d.state = .open else return d;
    if (!done and !eq(u8, status, "skip")) return d;
    var own = Buf.init(said.len + 1);
    defer own.free();
    ownWords(d, said, &own);
    const proof: Proof = if (done) settles(d, said, own.items()) else if (has(own.items(), &.{"if"})) .yes else .none;
    const only_repeated = !done and std.mem.trim(u8, own.items(), " \r\n").len == 0;
    const no = if (aboutTests(own.items(), proof == .yes) or (only_repeated and aboutTests(d.text(), true))) tests_say else if (!done) null else switch (proof) {
        .yes => null,
        .none => no_proof,
        .beside => no_answer,
    };
    if (no) |x| {
        why.print("\nD{d} stays open: {s}", .{ d.id, x });
    } else {
        d.state = if (done) .done else .guess;
        d.cited = if (done) citedAt(d.from, said) else null;
        d.note_n = clip(&d.note_b, said);
    }
    return d;
}

const tests_say = "a guess about what tests check settles nothing. Say what the task's words, the code or a check of the case itself show, or skip it and say what goes wrong if you took it wrong.";
const no_answer = "the words you quoted are in the task, but nothing says how they answer this. Quote the ones that do and say what they answer, or run the check.";
const late_tail = ". If words of the task call for it, quote them in the list. If it mends a crash or a test that was there before, keep it and say so in your answer. Only if neither is so, put back what was there, and say in your answer what the other reading would be.";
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
    \\Settle each one now, in one of three ways: run a check that comes out differently if you are wrong (a test of only the version you picked shows nothing); find the words of the task or the code that answer it; or, where two readings make sense, build what fits both. If the work turns out to be right, close the doubt and leave the code as it is. What it does now stays, unless words of the task show that it is wrong, or it crashes or fails a test that was there before you began: name those words or that run in the todo line. Another reading, how another project does it or a test that you wrote for another reading is no reason to change it: add what fits both readings beside it, or skip the doubt and say what the other reading would be. That something is unlikely settles nothing, nor does a guess about what tests check.
    \\Then send them with todo, each text starting with its number. done: name in `backticks` the command you ran, the file you read or the file you built for both readings just now, or quote the words of the task that answer it, and say what you tried and what came out. skip: only for one that cannot be settled here; say what you took and what goes wrong if that is not right. awl puts the skipped ones into your answer as you wrote them, so write them for the person who reads it.
    \\After that give your final answer again, all of it.]
;
const ask_others = "\nAnd these lines of yours, which stand under none of them:";
const ask_questions_again =
    \\[awl: these questions are open, still or since then:
;
const ask_again =
    \\[awl: these doubts are open, still or since then:
;
const again_tail =
    \\
    \\Settle them and send them with todo as before: done with what settled it in `backticks`, or skip. What is still open after this goes into your answer as it stands. Then give your final answer again, all of it.]
;

pub const sort_head =
    \\[awl: the work is not done yet. Before you settle anything, sort your doubts. While you worked you wrote the lines below, and nothing shows that they were settled:
;
const sort_tail =
    \\
    \\Several lines may be one question, and a line may hide the question it is about. Find the few separate questions behind them. Make no tool call in this reply.
    \\- Each question is about what the program should do in a case that you can name, never about what tests check: "tests probably expect X" becomes "should it do X in this case, or Y?"
    \\- Lines about the same behavior go under one question. Two different behaviors never share one.
    \\- First come the questions where the other reading would change what a user sees.
    \\Write each one like this:
    \\Q1: the question
    \\Lines: the numbers of its lines, like D3, D7
    \\Now: what the work does now
    \\Other: what else would be a sensible reading
    \\Settled by: what could settle it, which is a sentence of the task, similar code or its tests in the project, a library's source, a published standard, or a run that comes out differently for the two readings
    \\At the end write "Dropped:" and below it each line that is not about behavior, one to a line, like "- D4: the reason". You are done when every number stands under a question or under Dropped. awl checks that and then gives you the questions to settle.]
;
const sort_again =
    \\[awl: these lines stand under no question and not under Dropped with a reason:
;
const sort_again_tail =
    \\
    \\Place them in the same form, and only them: under a new question, under one from above (write its Q number and its text again), or under "Dropped:" like "- D4: the reason", which a guess about what tests check is not. Make no tool call in this reply.]
;
const ask_sorted =
    \\[awl: the work is not done yet: settle your questions now, in your order, at most five at a time. They are on your checklist, as doubts:
;

pub fn askToSort(out: *Buf, answer: []const u8) usize {
    if (sorts > 0) return 0;
    hear(answer, true);
    var b: [held_max]usize = undefined;
    const all = weightiest(&b);
    var k: usize = 0;
    for (all) |i| k += @intFromBool(list[i].q == 0 and !isAside(&list[i]));
    if (k <= asked_max) return 0;
    for (all) |i| list[i].to_sort = list[i].q == 0 and !isAside(&list[i]);
    k = listToSort(out, sort_head, all);
    out.add(sort_tail);
    keepFinished();
    showWaiting(out);
    showEarlier(out);
    sorts = 1;
    sorting = true;
    return k;
}

fn listToSort(out: *Buf, top: []const u8, order: []const usize) usize {
    out.add(top);
    var k: usize = 0;
    for (order) |i| {
        const d = &list[i];
        if (!d.to_sort) continue;
        if (out.len > sort_bytes) {
            d.to_sort = false;
            continue;
        }
        d.number();
        out.print("\nD{d}: {s}", .{ d.id, d.text() });
        k += 1;
    }
    return k;
}

pub const Sorted = struct { questions: usize = 0, under: usize = 0, dropped: usize = 0, left: usize = 0 };

pub fn sort(reply: []const u8) Sorted {
    sorting = false;
    var c = Sorted{};
    var q: u32 = 0;
    var r = sorted.Reader.init(reply);
    while (r.next()) |x| switch (x) {
        .question => |y| q = questionOf(y.number, y.text),
        .under => |id| {
            const of = if (q == 0) continue else byNumber(q) orelse continue;
            const d = toPlace(id) orelse continue;
            d.state = .sorted;
            d.note_n = clip(&d.note_b, of.text());
        },
        .dropped => |y| {
            if (!isReason(y.why) or aboutTests(y.why, false)) continue;
            var ids = y.ids;
            const remark = while (ids.next()) |id| {
                if (byNumber(id)) |d| if (!d.to_sort) break true;
            } else false;
            if (remark) continue;
            ids = y.ids;
            while (ids.next()) |id| if (toPlace(id)) |d| {
                d.state = .dropped;
                d.note_n = clip(&d.note_b, y.why);
            };
        },
    };
    for (list[0..n]) |*d| {
        c.questions += @intFromBool(d.q != 0);
        c.under += @intFromBool(d.state == .sorted);
        c.dropped += @intFromBool(d.state == .dropped);
        c.left += @intFromBool(d.to_sort);
    }
    return c;
}

fn toPlace(id: u32) ?*Doubt {
    const d = byNumber(id) orelse return null;
    if (!d.to_sort) return null;
    d.to_sort = false;
    return d;
}

pub fn isSorting(reply: []const u8, calls: bool) bool {
    return sorting and (!calls or sorted.isSorted(reply));
}

pub fn askToSortRest(out: *Buf) bool {
    if (sorts != 1) return false;
    sorts = 2;
    var b: [held_max]usize = undefined;
    for (list[0..n], 0..) |_, i| b[i] = i;
    _ = listToSort(out, sort_again, b[0..n]);
    out.add(sort_again_tail);
    sorting = true;
    return true;
}

fn questionOf(number_: u32, text: []const u8) u32 {
    const said = std.mem.trim(u8, text, " \t()[].,:-");
    const again = said.len == 0 or for ([_][]const u8{ "above", "as above", "see above", "same as above", "from above", "as before", "same", "same question", "existing", "again", "unchanged", "continued" }) |x| {
        if (std.ascii.eqlIgnoreCase(said, x)) break true;
    } else false;
    var x = Doubt{ .q = @max(number_, 1), .listed_by_model = true, .t = at };
    x.say(text);
    for (list[0..n]) |*d| {
        if (d.q != 0 and (if (again) d.q == number_ else std.ascii.eqlIgnoreCase(d.text(), x.text()))) return d.id;
    }
    if (again or !hasWords(x.text())) return 0;
    const d = hold(x) orelse return 0;
    d.number();
    return d.id;
}

fn isReason(s: []const u8) bool {
    return hasWords(s) and (std.mem.count(u8, s, " ") > 4 or !has(s, &.{ "placed", "accounted", "covered", "done", "open", "unclear", "missing" })) and
        !has(s, &.{ "unplaced", "unsorted", "still open", "not placed", "not sorted", "could not place", "cannot place", "not sure" });
}

fn hasWords(s: []const u8) bool {
    var letters: usize = 0;
    for (s) |c| letters += @intFromBool(std.ascii.isAlphabetic(c) or c >= 0x80);
    return letters >= 4;
}

fn hear(answer: []const u8, before_the_end: bool) void {
    for (list[0..n]) |*d| d.named = false;
    var it = Sentences{ .text = answer, .least = 1 };
    var under = false;
    var part_of = false;
    var line: usize = 0;
    var seen: usize = 0;
    while (it.next()) |s| {
        const x = answer[s[0]..s[1]];
        if (std.mem.lastIndexOfScalar(u8, answer[seen..s[0]], '\n')) |k| line = seen + k + 1;
        seen = s[0];
        const point = listItem(answer[line..]);
        if (isHeading(answer[line..])) {
            part_of = x.len <= 60 and has(x, &headings);
            under = false;
        } else if (!point) under = x.len <= 100 and has(x, &headings);
        const g = signs(x);
        if (!(g.naming or g.guess or g.question or part_of or (point and under)) or (before_the_end and aboutTests(x, true))) continue;
        var b: [48]u64 = undefined;
        const w = telling(x, &b);
        for (list[0..n]) |*d| {
            if (d.named) continue;
            var c: [48]u64 = undefined;
            d.named = alike(w, d.about()) or std.ascii.eqlIgnoreCase(x, d.text()) or (d.note_n > 0 and !d.isOpen() and alike(w, telling(d.words(), &c)));
        }
    }
}

fn isHeading(from: []const u8) bool {
    const line = std.mem.trimEnd(u8, from[0 .. std.mem.indexOfScalar(u8, from, '\n') orelse from.len], " \t\r:");
    return std.mem.startsWith(u8, line, "#") or (line.len > 4 and std.mem.startsWith(u8, line, "**") and std.mem.indexOf(u8, line[2..], "**") == line.len - 4);
}

fn listItem(line: []const u8) bool {
    const l = std.mem.trimStart(u8, line, " \t");
    if (l.len < 2) return false;
    if (std.mem.indexOfScalar(u8, "-*+", l[0]) != null) return l[1] == ' ';
    var k: usize = 0;
    while (k < l.len and std.ascii.isDigit(l[k])) k += 1;
    return k > 0 and k < l.len and (l[k] == '.' or l[k] == ')');
}

pub fn ask(out: *Buf, answer: []const u8, again: bool) usize {
    hear(answer, true);
    var k: usize = 0;
    var sorted_ones = false;
    var b: [held_max]usize = undefined;
    for (weightiest(&b)) |i| {
        const d = &list[i];
        if (isAside(d)) continue;
        if (k == 0) out.add(if (d.q != 0) (if (again) ask_questions_again else ask_sorted) else if (again) ask_again else ask_head);
        d.number();
        d.state = .open;
        if (d.q == 0 and sorted_ones) out.add(ask_others);
        sorted_ones = d.q != 0;
        settling = settling or sorted_ones;
        out.print("\nD{d}: {s}", .{ d.id, d.text() });
        k += 1;
        if (k == asked_max) break;
    }
    if (k == 0) return 0;
    keepFinished();
    out.add(if (again) again_tail else ask_tail);
    showEarlier(out);
    return k;
}

fn showWaiting(out: *Buf) void {
    var any = false;
    for (list[0..n]) |*d| {
        if (d.q == 0 or !d.isOpen()) continue;
        if (!any) out.add(waiting_head);
        any = true;
        d.number();
        out.print("\nD{d}: {s}", .{ d.id, d.text() });
    }
}

fn showEarlier(out: *Buf) void {
    var any = false;
    const end = out.len + sort_bytes;
    for (list[0..n]) |*d| {
        if (!d.earlier or !isAside(d) or out.len > end) continue;
        if (!any) out.add(aside_head);
        any = true;
        d.earlier = false;
        d.number();
        out.print("\nD{d}: {s}", .{ d.id, d.text() });
    }
}

pub fn mayAsk() bool {
    if (!on) return false;
    return acted or for (list[0..n]) |*d| (if (d.state == .open and !d.before) break true) else false;
}

fn weightiest(into: *[held_max]usize) []const usize {
    var text = Buf.init(16 << 20);
    defer text.free();
    if (task) |f| f(&text);
    const a = std.heap.page_allocator;
    var words = Words{};
    defer words.set.deinit(a);
    words.add(a, text.items()) catch words.set.clearRetainingCapacity();
    return byWeight(&words, into);
}

pub const Words = struct {
    set: std.AutoHashMapUnmanaged(u64, void) = .empty,

    pub fn add(w: *Words, a: std.mem.Allocator, s: []const u8) error{OutOfMemory}!void {
        var it = Telling{ .s = s };
        while (it.next()) |h| try w.set.put(a, h, {});
    }

    fn shared(w: *const Words, of: []const u64) usize {
        var k: usize = 0;
        for (of) |h| k += @intFromBool(w.set.contains(h));
        return k;
    }
};

pub fn rank(answer: []const u8, task_words: *const Words) void {
    hear(answer, true);
    acted = true;
    for (list[0..n]) |*d| d.place = 0;
    var b: [held_max]usize = undefined;
    for (byWeight(task_words, &b), 1..) |i, place| list[i].place = place;
}

fn byWeight(task_words: *const Words, into: *[held_max]usize) []const usize {
    var w: [held_max]i32 = undefined;
    var k: usize = 0;
    for (list[0..n], 0..) |*d, i| {
        if (!binding(d)) continue;
        w[i] = weight(d, task_words);
        var j = k;
        while (j > 0 and w[into[j - 1]] < w[i]) : (j -= 1) into[j] = into[j - 1];
        into[j] = i;
        k += 1;
    }
    return into[0..k];
}

fn weight(d: *const Doubt, task_words: *const Words) i32 {
    const s = d.text();
    if (d.q != 0) return if (d.state == .open) 128 else 64;
    var w: i32 = @intCast(@min(3, task_words.shared(d.about())));
    if (d.state == .open) w += 8;
    if (signs(s).question) w += 2;
    if (has(s, &behaviour)) w += 2;
    if (has(s, &harmless)) w -= 3;
    if (isAside(d)) w -= 32;
    return w;
}

fn isAside(d: *const Doubt) bool {
    return d.settling and d.state == .found;
}

pub fn isQuestion(s: []const u8) bool {
    return std.mem.startsWith(u8, s, "[awl: the work is not done yet");
}

pub fn isToSort(s: []const u8) bool {
    return std.mem.indexOf(u8, s, sort_head[0..60]) != null or std.mem.indexOf(u8, s, sort_again[0..60]) != null;
}

fn binding(d: *const Doubt) bool {
    return !d.named and !waits(d) and (d.state == .open or (d.state == .found and (acted or d.settling)));
}

const carry_head = "\n\n[Doubts you wrote down before the reset, not settled yet. Settle each with a check that comes out differently if you are wrong, then send it with todo: done with what settled it in `backticks`, or skip:]";

const carry_questions = "\n\n[Questions about your work from before the reset, not settled yet. Settle each with a check that comes out differently if you are wrong, then send it with todo: done with what settled it in `backticks`, or skip:]";
const waiting_head = "\n\n[These questions are open already and are not to be sorted. Leave them out of this reply; awl gives them back after it:]";
const aside_head = "\n\n[Lines you wrote earlier while you settled your doubts. awl names them in the answer. Do nothing about them; one that decides whether the work is right goes on the checklist as a doubt:]";

pub fn carry(out: *Buf, checklist: []const u8) void {
    const end = out.len + 2048;
    for ([_][]const u8{ carry_questions, carry_head, aside_head }) |top| {
        var k: usize = 0;
        for (list[0..n]) |*d| {
            const its = if (isAside(d)) aside_head else if (d.q != 0) carry_questions else carry_head;
            if (!d.isOpen() or its.ptr != top.ptr or out.len + text_max > end) continue;
            var b: [24]u8 = undefined;
            if (d.id != 0 and std.mem.indexOf(u8, checklist, std.fmt.bufPrint(&b, "\n[?] D{d} ", .{d.id}) catch unreachable) != null) continue;
            if (k == 0) out.add(top);
            d.number();
            out.print("\nD{d}: {s}", .{ d.id, d.text() });
            k += 1;
        }
    }
}

pub const Count = struct { done: usize = 0, guess: usize = 0, open: usize = 0, bad: usize = 0 };

pub var record = Buf.init(128 << 10);

const record_most = 28 << 10;
pub var unrecorded: usize = 0;

fn note(d: *const Doubt, end: []const u8) void {
    if (record.len > record_most + if (d.listed_by_model) @as(usize, 8 << 10) else 0) {
        unrecorded += 1;
        return;
    }
    record.add(if (record.len > 0) ",{\"text\":" else "{\"text\":");
    bufm.str(&record, d.text());
    record.print(",\"found\":\"{s}\",\"end\":\"{s}\"", .{ if (d.q != 0) "question" else if (d.listed_by_model) "listed" else "read", end });
    if (d.note_n > 0) {
        record.add(",\"said\":");
        bufm.str(&record, d.note_b[0..d.note_n]);
    }
    if (endNow(d)) |e| {
        record.add(",\"evidence\":\"");
        e.put(&record);
        record.byte('"');
    }
    record.byte('}');
}

pub fn finish(out: *Buf, answer: []const u8) Count {
    defer clearTold();
    record.reset();
    unrecorded = 0;
    hear(answer, false);
    var c = Count{};
    for (list[0..n]) |*d| if (!waits(d)) switch (d.state) {
        .done => {
            c.done += 1;
            c.bad += @intFromBool(if (endNow(d)) |e| e.isBad() else false);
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
        .sorted, .dropped => note(d, @tagName(d.state)),
    };
    if (acted) c.open += too_many;
    var k: usize = 0;
    var aside: ?*const Doubt = null;
    var asides: usize = 0;
    var b: [held_max]usize = undefined;
    for (weightiest(&b)) |i| {
        const d = &list[i];
        if (isAside(d)) {
            aside = aside orelse d;
            asides += 1;
            continue;
        }
        if (k == quoted_max) continue;
        head(out);
        out.print("\n- \"{s}\" (the model's own words while it worked; nothing shows that it was settled)", .{d.text()});
        k += 1;
    }
    if (c.open > k + asides) {
        head(out);
        out.print("\n- {d} more like {s}{s}", .{ c.open - k - asides, if (k == 1) "this one" else "these", if (too_many == 0) ": awl log SESSION --doubts shows them" else "" });
    }
    if (aside) |d| {
        head(out);
        out.print("\n- \"{s}\"", .{d.text()});
        if (asides > 1) out.print(" and {d} more", .{asides - 1});
        out.add(" (written while the model settled its questions; nothing shows that it was settled");
        out.add(if (asides > 1) ": awl log SESSION --doubts shows them)" else ")");
    }
    var files = Buf.init(64 << 10);
    defer files.free();
    if (changedLate(&files) > 0) out.print("{s}Changed after the first answer, while the model settled its doubts, with no words of yours quoted for it: {s}", .{ if (out.len == 0) "" else "\n\n", files.items() });
    return c;
}

fn clearTold() void {
    if (acted) return clear();
    var k: usize = 0;
    for (list[0..n]) |*d| if (d.before and d.state != .done) {
        list[k] = d.*;
        k += 1;
    };
    if (k == 0) return clear();
    n = k;
    too_many = 0;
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
        const state: State = switch (l[1]) {
            '?' => .open,
            '-' => .guess,
            'x' => .done,
            else => continue,
        };
        const d = byNumber(id) orelse unnumbered(text) orelse blk: {
            var new = Doubt{ .id = id, .from = ran.len, .listed_by_model = true };
            new.say(text);
            break :blk hold(new) orelse continue;
        };
        if (d.id == 0) d.from = ran.len;
        d.id = id;
        var b: [text_max]u8 = undefined;
        const said = b[0..if (state == .open) 0 else clip(&b, text)];
        if (d.state == state and std.mem.eql(u8, d.note_b[0..d.note_n], said)) continue;
        d.state = state;
        d.cited = if (state == .done) citedAt(0, text) else null;
        @memcpy(d.note_b[0..said.len], said);
        d.note_n = said.len;
    }
}

pub fn recallAsked(message: []const u8) void {
    const to_sort = atLineStart(message, sort_head) != null or atLineStart(message, sort_again) != null;
    if (to_sort) {
        sorting = true;
        sorts += 1;
    }
    for ([_][]const u8{ sort_head, sort_again, ask_sorted, ask_questions_again, carry_questions, waiting_head, ask_others, ask_head, ask_again, carry_head, aside_head }, [_]Told{ .to_sort, .to_sort, .question, .question, .question, .waiting, .open, .open, .open, .open, .aside }) |x, how| {
        if (atLineStart(message, x)) |i| recallLines(message[i + x.len ..], how);
    }
}

const Told = enum { to_sort, question, waiting, open, aside };

const unknown = 1 << 20;

fn atLineStart(message: []const u8, top: []const u8) ?usize {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, message, from, top)) |i| : (from = i + 1) {
        if (i == 0 or top[0] == '\n' or message[i - 1] == '\n') return i;
    }
    return null;
}

fn recallLines(lines: []const u8, how: Told) void {
    if (how == .question) settling = true;
    var it = std.mem.splitScalar(u8, std.mem.trimStart(u8, lines, "\n"), '\n');
    while (it.next()) |l| {
        const id, const text = numbered(l);
        if (id == 0) return;
        last_id = @max(last_id, id);
        const d = byNumber(id) orelse unnumbered(text) orelse blk: {
            var new = Doubt{};
            new.say(text);
            break :blk hold(new) orelse continue;
        };
        if (d.id == 0) d.from = ran.len;
        d.id = id;
        d.to_sort = how == .to_sort;
        d.settling = how == .aside;
        if ((how == .question or how == .waiting) and d.q == 0) d.q = unknown;
        if (how != .to_sort and how != .aside) d.state = .open;
    }
}

fn unnumbered(text: []const u8) ?*Doubt {
    return for (list[0..n]) |*d| (if (d.id == 0 and same(d.text(), text)) break d) else null;
}

fn byNumber(id: u32) ?*Doubt {
    return for (list[0..n]) |*d| (if (d.id == id) break d) else null;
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
    fileSum = null;
}

fn stop() void {
    clear();
    last_id = 0;
    on = false;
    task = null;
    fileSum = null;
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

var test_files: [4]?u64 = undefined;
var test_asks: []const u8 = undefined;

fn testSum(path: []const u8) ?u64 {
    return for ([_][]const u8{ "src/a.py", "b.py", "a_test.py", "read.log" }, test_files) |name, x| (if (std.mem.eql(u8, name, path)) break x) else null;
}

fn testAsks(out: *Buf) void {
    out.add(test_asks);
}

test "a finished file that is changed while doubts are settled is told, unless words of the task are quoted, it is put back or the user asked again" {
    const plain = "D1 `python3 src/a.py` leaves an empty name out";
    const quoted = "The task says \"sorted by name\", so the order had to change";
    const named_late = "Changed after the first answer, while the model settled its doubts, with no words of yours quoted for it: `src/a.py`";
    const Way = enum { kept, changed, deleted, fits_both, quoted, quoted_later, changed_after_the_quote, put_back, own_test, only_read, user_asks };
    for (std.enums.values(Way)) |how| {
        start();
        defer stop();
        test_asks = "Print one line per user, sorted by name.";
        task = &testAsks;
        fileSum = &testSum;
        test_files = .{ 1, 2, 3, 4 };
        var out = Buf.init(1 << 16);
        defer out.free();
        var why = Buf.init(1 << 12);
        defer why.free();
        acted = true;
        scan("It is unlikely that an empty name comes up.");
        for ([_][]const u8{ "src/a.py", "./src/a.py", "b.py", "a_test.py", "gone.py" }) |p| {
            var b: [64]u8 = undefined;
            _ = did("write", try std.fmt.bufPrint(&b, "{{\"path\":\"{s}\",\"content\":\"x\"}}", .{p}));
        }
        _ = did("read", "{\"path\":\"read.log\"}");
        try t.expectEqual(1, ask(&out, "Done.", false));
        test_files[
            switch (how) {
                .own_test => 2,
                .only_read => 3,
                else => 0,
            }
        ] = switch (how) {
            .kept => 1,
            .deleted => null,
            else => 9,
        };
        if (how == .user_asks) test_asks = "Print one line per user, sorted by name.\nUse tabs in it.";
        _ = did("bash", "{\"command\":\"python3 src/a.py\"}");
        try t.expectEqual(State.done, take(if (how == .fits_both) "D1 fits both readings, there is a flag: `src/a.py`" else plain, "done", &why).?.state);
        if (how == .quoted) try t.expectEqual(null, take(quoted, "done", &why));
        sayLate(&why);
        const accused = switch (how) {
            .changed, .deleted, .quoted_later, .changed_after_the_quote, .put_back => true,
            else => false,
        };
        try t.expectEqual(accused, std.mem.startsWith(u8, why.items(), "\nYou changed `src/a.py` after your answer"));
        why.reset();
        if (how == .put_back) test_files[0] = 1;
        for (0..2) |_| {
            if (how == .quoted_later or how == .changed_after_the_quote) try t.expectEqual(null, take(quoted, "done", &why));
            if (how == .changed_after_the_quote) test_files[0].? += 1;
        }
        sayLate(&why);
        try t.expectEqual(0, why.len);
        out.reset();
        try t.expectEqual(0, finish(&out, "Done.").open);
        try t.expectEqualStrings(if (how == .changed or how == .deleted or how == .changed_after_the_quote) named_late else "", out.items());
    }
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

test "what a quote needs to count: whole words of a command or the task, in any kind of quotes" {
    start();
    defer stop();
    task = &testTask;
    acted = true;
    var out = Buf.init(1 << 16);
    defer out.free();
    var why = Buf.init(1 << 12);
    defer why.free();
    for ([_]struct { []const u8, bool }{
        .{ "D1 it returns `thon`, so fine", false },
        .{ "D1 `ls` shows both", true },
        .{ "D1 `$ python3 users.py` prints both", true },
        .{ "D1 `users.py` prints both", true },
        .{ "**D1**: `python3 users.py` prints both", true },
        .{ "[D1] `python3 users.py` prints both", true },
        .{ "D1 I tested the unlikely case: `python3 users.py` prints both", true },
        .{ "D1 `python3 users.py` in tests/ shows that it might print one", true },
        .{ "D1 the tests probably cover it, `python3 users.py`", false },
        .{ "D1 two users: 'sorted by name' keeps both", true },
        .{ "D1 two users: \"...one line per user\"", true },
        .{ "D1 two users: \"line\"", false },
        .{ "D1 It is unlikely that two users share a name. \"Empty names are left out.\"", true },
        .{ "D1 It is unlikely that two users share a name. \"Print one line\"", false },
        .{ "D1 it's fine and doesn't matter", false },
        .{ "D1 `python3 users.py … prints both of them, one below the other, as it should`", true },
        .{ "D1 ``python3 users.py`` prints both", true },
        .{ "D1 no test covers this", false },
        .{ "D1 no test covers this, so tried by hand: `python3 users.py` prints both", true },
        .{ "D1 `python3 users.py` prints both. The tests have a case for it now and it does not fail", true },
        .{ "D1 the tests in the repo cover this: `python3 users.py` does not drop one", true },
        .{ "D1 I think it is right: `python3 users.py` prints both, and so do the tests", true },
        .{ "D1 I think the tests skip this: `python3 users.py`", false },
        .{ "D1 I believe that no test has two of them: `python3 users.py`", false },
        .{ "D1 the tests don't check this: `python3 users.py`", false },
        .{ "D1 ```python3 users.py``` prints both", true },
        .{ "D1 ran:\n```sh\npython3 users.py\n```\nand it prints both", true },
        .{ "D1 ran:\n```\n$ python3 users.py\nann\nann\n```", true },
        .{ "D1 an empty `` is not printed: `python3 users.py` shows both", true },
        .{ "D1 ran:\n```\npython3 other.py\n```", false },
        .{ "D1 it won't come up in the tests: `python3 users.py`", false },
        .{ "D1 the tests are not going to check it, `python3 users.py`", false },
        .{ "D1 `python3 users.py`: tests would probably skip it", false },
        .{ "D1 `python3 users.py`: unlikely to be in the tests", false },
        .{ "D1 `python3 users.py`: the test won't check that", false },
        .{ "D1 the existing tests don't cover this, so I ran `python3 users.py`: prints both", true },
        .{ "D1 I added a test that checks that none is dropped: `python3 users.py` passes", true },
    }) |c| {
        errdefer std.debug.print("in: {s}: {s}\n", .{ c[0], why.items() });
        clear();
        last_id = 0;
        acted = true;
        scan("It is unlikely that two users share a name.");
        out.reset();
        try t.expectEqual(1, ask(&out, "Done.", false));
        _ = did("bash", "{\"command\":\"ls\",\"then\":[{\"command\":\"python3 users.py\"}]}");
        try t.expectEqualStrings(if (c[1]) "[x]" else "[?]", sent(c[0], "done", &why));
    }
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

const seven =
    \\Tests probably want an empty name printed.
    \\The comment on top is unlikely to be read.
    \\Hidden tests probably check an empty name.
    \\The cache directory should be fine.
    \\An exception from the socket is unlikely.
    \\I'll assume the port is 8080.
    \\A second reader at the same time is unlikely.
;

test "more than five are sorted into questions first, then the questions go back in the model's order, five at a time" {
    start();
    defer stop();
    acted = true;
    var out = Buf.init(1 << 16);
    defer out.free();
    scan(seven);
    try t.expectEqual(7, askToSort(&out, "Done."));
    try t.expect(sorting and isToSort(out.items()) and isQuestion(out.items()));
    for (1..8) |i| {
        var b: [8]u8 = undefined;
        try t.expect(std.mem.indexOf(u8, out.items(), try std.fmt.bufPrint(&b, "\nD{d}: ", .{i})) != null);
    }
    const c = sort(
        \\Here is what I found, D1 first.
        \\**Q1: Should an empty name be printed as an empty line, or left out?**
        \\Lines: D1-D2
        \\Now: left out, unlike D3 and D4
        \\Other: printed
        \\Settled by: a run, as for D5
        \\
        \\## Q2
        \\Should a second reader wait, or fail?
        \\- **Lines:** 3, 4
        \\- D5
        \\Now: it fails
        \\
        \\**Dropped:**
        \\- D6: only a comment, not what the program does
        \\- D7
    );
    try t.expect(!sorting);
    try t.expectEqual(Sorted{ .questions = 2, .under = 5, .dropped = 1, .left = 1 }, c);
    out.reset();
    try t.expect(askToSortRest(&out));
    try t.expect(isToSort(out.items()) and std.mem.indexOf(u8, out.items(), "\nD7: ") != null and std.mem.indexOf(u8, out.items(), "\nD6: ") == null);
    try t.expectEqual(Sorted{ .questions = 2, .under = 6, .dropped = 1, .left = 0 }, sort("Q1: Should an empty name be printed as an empty line, or left out?\nLines: D7"));
    out.reset();
    try t.expect(!askToSortRest(&out) and askToSort(&out, "Done.") == 0);
    try t.expectEqual(2, ask(&out, "Done.", false));
    try t.expect(std.mem.startsWith(u8, out.items(), ask_sorted) and std.mem.indexOf(u8, out.items(), "\nD8: Should an empty name be printed as an empty line, or left out?\nD9: Should a second reader wait, or fail?\n") != null);
}

test "five or fewer are not sorted, and what no reply places goes back as the model wrote it" {
    start();
    defer stop();
    acted = true;
    var out = Buf.init(1 << 16);
    defer out.free();
    scan("I'll assume the port is 8080. A second reader is unlikely.");
    try t.expectEqual(0, askToSort(&out, "Done."));
    clear();
    acted = true;
    scan(seven);
    try t.expectEqual(7, askToSort(&out, "Done."));
    try t.expectEqual(7, sort("Q1: ?\nLines: D1, D2\nQ2\nLines: D3").left);
    try t.expectEqual(7, sort("I looked at it and all is fine: D1, D2.").left);
    try t.expectEqual(5, sort("Dropped:\n- D1: tests probably don't check this\n- D2: a comment\n1. D3: is it about style? No, wording").left);
    out.reset();
    try t.expect(askToSortRest(&out));
    try t.expectEqual(4, sort("Q4: Should the port be fixed?\nLines: D99, D4").left);
    try t.expect(!askToSortRest(&out));
    out.reset();
    try t.expectEqual(5, ask(&out, "Done.", false));
    try t.expect(std.mem.indexOf(u8, out.items(), "\nD8: Should the port be fixed?" ++ ask_others ++ "\nD1: ") != null);
}

test "two questions stay two when one has all the words of the other, and a line stays open when nothing but a remark names it" {
    start();
    defer stop();
    acted = true;
    var out = Buf.init(1 << 16);
    defer out.free();
    var why = Buf.init(1 << 12);
    defer why.free();
    scan(seven);
    _ = askToSort(&out, "Done.");
    try t.expectEqual(Sorted{ .questions = 2, .under = 3, .dropped = 1, .left = 3 }, sort(
        \\Q1: Should blank lines be printed?
        \\Lines: D1
        \\Q2: Should blank lines be printed when the file ends with them?
        \\Lines: D2, D3
        \\Dropped:
        \\- D4: only a comment
        \\- D5: tests probably don't check this
        \\Every number from D1 to D7 stands under a question or under Dropped.
        \\D1-D7: all of them have been dealt with in the lines above
    ));
    out.reset();
    _ = askToSortRest(&out);
    try t.expectEqual(Sorted{ .questions = 3, .under = 6, .dropped = 1, .left = 0 }, sort("Q2 (as above)\nLines: D5, D6\nQ1: Should it wait for a second reader?\nLines: D7"));
    try t.expectEqualStrings("Should blank lines be printed when the file ends with them?", byNumber(6).?.note_b[0..byNumber(6).?.note_n]);
    try t.expect(take(byNumber(4).?.text(), "doubt", &why).?.isOpen());
}

test "what the model writes while it settles its questions stays a doubt, in one entry of the answer after the others" {
    const own = "(the model's own words while it worked;";
    for (0..4) |part_| {
        start();
        defer stop();
        acted = true;
        var out = Buf.init(1 << 16);
        defer out.free();
        var why = Buf.init(1 << 12);
        defer why.free();
        scan(seven);
        _ = askToSort(&out, "Done.");
        try t.expectEqual(0, sort("Q1: Should an empty name be printed?\nLines: D1, D3\nQ2: Should a second reader wait?\nLines: D4, D7\nDropped:\n- D2: a comment\n- D5: is not reached\n- D6: is not in the work").left);
        _ = ask(&out, "Done.", false);
        scan("I'll assume the config file is always UTF-8.");
        if (part_ > 0) {
            scan("An empty name in the listing is unlikely to matter.");
            try t.expectEqual(State.guess, take("D8: taken as it is, an empty name is printed", "skip", &why).?.state);
            try t.expectEqual(State.guess, take("D9: taken as it is, it does not wait", "skip", &why).?.state);
            scan("The log file should be fine.");
        }
        out.reset();
        if (part_ == 2) {
            try t.expectEqual(1, ask(&out, "Done.", true));
            try t.expect(std.mem.indexOf(u8, out.items(), "The log file should be fine.") != null);
            try t.expectEqual(0, ask(&out, "Done. The log file should be fine.", true));
            try t.expect(take("I'll assume the config file is always UTF-8.", "doubt", &why).?.isOpen());
            try t.expectEqual(2, ask(&out, "Done.", true));
        }
        if (part_ == 3) {
            out.reset();
            carry(&out, "");
            try t.expect(std.mem.indexOf(u8, out.items(), carry_head ++ "\nD10: The log file should be fine." ++ aside_head ++ "\nD11: ") != null);
            clear();
            acted = true;
            recallAsked(out.items());
            try t.expectEqual(1, ask(&out, "Done.", false));
        }
        out.reset();
        try t.expectEqual(3, finish(&out, "Done.").open);
        const s = out.items();
        try t.expectEqual(([_]usize{ 2, 1, 2, 1 })[part_], std.mem.count(u8, s, own));
        switch (part_) {
            0 => try t.expect(std.mem.endsWith(u8, s, "\n- \"I'll assume the config file is always UTF-8.\" (written while the model settled its questions; nothing shows that it was settled)")),
            1, 3 => {
                try t.expect(std.mem.indexOf(u8, s, "\n- \"The log file should be fine.\" " ++ own) != null);
                try t.expect(std.mem.endsWith(u8, s, "\" and 1 more (written while the model settled its questions; nothing shows that it was settled: awl log SESSION --doubts shows them)"));
            },
            else => try t.expect(std.mem.endsWith(u8, s, "\n- \"An empty name in the listing is unlikely to matter.\" (written while the model settled its questions; nothing shows that it was settled)")),
        }
    }
}

test "after a kill the questions are known as such, a line written while they were settled stays in the answer, and a new guess is given back" {
    start();
    defer stop();
    var out = Buf.init(1 << 16);
    defer out.free();
    var next = Buf.init(1 << 16);
    defer next.free();
    acted = true;
    scan(seven);
    _ = askToSort(&out, "Done.");
    try t.expectEqual(0, sort("Q1: Should an empty name be printed?\nLines: D1, D3\nQ2: Should a second reader wait?\nLines: D4, D7\nDropped:\n- D2: a comment\n- D5: is not reached\n- D6: is not in the work").left);
    out.reset();
    _ = ask(&out, "Done.", false);
    for (0..4) |round| {
        clear();
        acted = round == 0;
        over = true;
        recallAsked(out.items());
        if (round == 0) scan("I'll assume the config file is always UTF-8.");
        newRun();
        try t.expect(byNumber(8).?.isQuestion() and byNumber(9).?.isQuestion());
        acted = round == 3;
        if (acted) scan("A symlink as the target should be fine.");
        next.reset();
        try t.expectEqual(([_]usize{ 2, 2, 2, 3 })[round], ask(&next, "Done.", round == 1));
        try t.expectEqual(1, std.mem.count(u8, next.items(), aside_head));
        if (round == 2) {
            next.reset();
            carry(&next, "");
            try t.expect(std.mem.startsWith(u8, next.items(), carry_questions));
        }
        out.reset();
        out.add(next.items());
    }
    acted = false;
    next.reset();
    try t.expectEqual(4, finish(&next, "Done.").open);
    try t.expect(std.mem.endsWith(u8, next.items(), "\n- \"I'll assume the config file is always UTF-8.\" (written while the model settled its questions; nothing shows that it was settled)"));
}

test "a doubt that stands under no question is none after a kill either, and the lines from before are in the request to sort too" {
    start();
    defer stop();
    var out = Buf.init(1 << 16);
    defer out.free();
    var why = Buf.init(1 << 12);
    defer why.free();
    acted = true;
    scan(seven);
    _ = askToSort(&out, "Done.");
    try t.expectEqual(1, sort("Q1: Should an empty name be printed?\nLines: D1, D3, D4, D5, D6, D7").left);
    const raw = "\nD2: ";
    for ([_]bool{ false, true }) |again| {
        out.reset();
        try t.expectEqual(2, ask(&out, "Done.", again));
        try t.expectEqual(1, std.mem.count(u8, out.items(), "\nD8: Should an empty name be printed?" ++ ask_others ++ raw));
        clear();
        acted = true;
        recallAsked(out.items());
        try t.expect(byNumber(8).?.isQuestion() and !byNumber(2).?.isQuestion());
    }
    scan("I'll assume the config file is always UTF-8.");
    try t.expectEqual(State.guess, take("D8: taken as it is, an empty name is printed", "skip", &why).?.state);
    scan("The log file should be fine.");
    newRun();
    clear();
    acted = true;
    over = true;
    recallAsked(carry_questions ++ "\nD8: Should an empty name be printed?");
    for (0..30) |i| {
        var b: [300]u8 = undefined;
        scan(try std.fmt.bufPrint(&b, "I'll assume that part{d} of table{d} in{d} is {s}.", .{ i, i, i, "long" ** 60 }));
    }
    newRun();
    acted = true;
    scan(seven);
    out.reset();
    try t.expect(askToSort(&out, "Done.") > 5);
    try t.expectEqual(1, std.mem.count(u8, out.items(), aside_head));
    clear();
    recallAsked(out.items());
    out.reset();
    try t.expect(finish(&out, "Done.").open >= 30);
    try t.expect(std.mem.indexOf(u8, out.items(), " and 29 more (written while") != null);
}

test "questions that are open when new lines are sorted are in that request, so a kill there loses none" {
    start();
    defer stop();
    var out = Buf.init(1 << 16);
    defer out.free();
    acted = true;
    over = true;
    recallAsked(ask_sorted ++ "\nD20: Should it refuse a locked file?\nD21: Should it follow a symlink?");
    newRun();
    acted = true;
    scan(seven);
    try t.expectEqual(7, askToSort(&out, "Done."));
    try t.expectEqual(1, std.mem.count(u8, out.items(), waiting_head ++ "\nD20: Should it refuse a locked file?\nD21: Should it follow a symlink?"));
    clear();
    acted = true;
    recallAsked(out.items());
    try t.expect(byNumber(20).?.isQuestion() and byNumber(21).?.isQuestion() and !byNumber(20).?.to_sort);
    try t.expectEqual(7, sort("Q1: Should it be sorted?\nLines: D20, D21").left);
    scan("The log file should be fine.");
    try t.expect(!isAside(&list[n - 1]));
    out.reset();
    try t.expect(finish(&out, "Done.").open >= 10);
}

test "the words of a heading inside a doubt are no heading" {
    start();
    defer stop();
    acted = true;
    recallAsked(ask_head ++ "\nD1: I'll assume the log says " ++ ask_questions_again ++ "\nD2: The lock file should be fine.");
    try t.expectEqual(2, n);
    try t.expect(!byNumber(1).?.isQuestion() and !byNumber(2).?.isQuestion());
}

test "a second reply that counts from Q1 again makes a new question, and one that points back does not" {
    start();
    defer stop();
    acted = true;
    var out = Buf.init(1 << 16);
    defer out.free();
    scan(seven);
    _ = askToSort(&out, "Done.");
    try t.expectEqual(2, sort("Q1: Blank lines\nLines: D1\nQ2: Blank lines at the end of the file\nLines: D2").questions);
    _ = askToSortRest(&out);
    const c = sort("Q1: Blank lines when the file has nothing else\nLines: D3\nQ1: Keep the cache in the same folder or make a new one\nLines: D4\nQ1: Text above the header\nLines: D5\nQ2 (see above)\nLines: D6, D7");
    try t.expectEqual(Sorted{ .questions = 5, .under = 7, .dropped = 0, .left = 0 }, c);
    try t.expectEqualStrings("Blank lines at the end of the file", byNumber(7).?.note_b[0..byNumber(7).?.note_n]);
}

test "what stood under a question or was set aside is on record with it, and is not opened again by the checklist" {
    start();
    defer stop();
    acted = true;
    var out = Buf.init(1 << 16);
    defer out.free();
    var why = Buf.init(1 << 12);
    defer why.free();
    scan(seven);
    _ = askToSort(&out, "Done.");
    _ = sort("Q1: Should it print an empty name?\nLines: D1 to D6\nDropped: D7 (is about the wording of a comment)");
    try t.expectEqual(State.sorted, take("D2 as before", "doubt", &why).?.state);
    out.reset();
    const c = finish(&out, "Done.");
    try t.expectEqual(Count{ .open = 1 }, c);
    try t.expect(std.mem.indexOf(u8, out.items(), "\"Should it print an empty name?\"") != null and std.mem.count(u8, out.items(), "\n") == 1);
    try t.expectEqual(6, std.mem.count(u8, record.items(), "\"end\":\"sorted\",\"said\":\"Should it print an empty name?\""));
    try t.expectEqual(1, std.mem.count(u8, record.items(), "\"end\":\"dropped\",\"said\":\"is about the wording of a comment\""));
    try t.expectEqual(1, std.mem.count(u8, record.items(), "\"found\":\"question\",\"end\":\"open\""));
}

test "a run that was killed at the sorting has its lines and its questions again, with their numbers" {
    start();
    defer stop();
    acted = true;
    var asked = Buf.init(1 << 16);
    defer asked.free();
    const reply = "Q1: Should it print an empty name?\nLines: D1, D2, D3\nQ2: Should the port be fixed?\nLines: D4";
    scan(seven);
    _ = askToSort(&asked, "Done.");
    const live = sort(reply);
    clear();
    last_id = 0;
    acted = true;
    scan(seven);
    recallAsked(asked.items());
    try t.expect(sorting);
    try t.expectEqual(live, sort(reply));
    try t.expectEqualStrings("Should it print an empty name?", byNumber(8).?.text());
    try t.expectEqual(State.sorted, byNumber(1).?.state);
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

test "a command is piped when a pipe is outside quotes, or in quotes that a shell may run" {
    for ([_][]const u8{
        "make test | tail -3",
        "make test|&tee log",
        "make test || true | cat",
        "cd a && make test 2>&1 | grep -c 'a|b'; echo done",
        "echo \\\" | cat; echo \\\"",
        "bash -lc 'make test | tail'",
        "x=\"$(make \"test\" | tail)\"",
        "# don't\nmake 'test' | tail",
        "cat <<E\nit's\nE\nmake test | tail",
        "(# don't\nmake test | tail)",
        "make a &# it's\nmake test | tail",
        "set -o pipefail; make test | tail",
    }) |c| try t.expect(piped(c));
    for ([_][]const u8{
        "make test",
        "make test || echo no",
        "grep -E 'a|b' f",
        "grep -E \"it's a|b\" f#1",
        "grep a\\|b f",
        "x=$(grep 'a|b' f)",
        "bash -c 'make test || true'",
    }) |c| try t.expect(!piped(c));
}

test "a doubt closed with a command keeps how that command ended when it last ran, unless another one it names came out well" {
    start();
    defer stop();
    var why = Buf.init(1 << 12);
    defer why.free();
    var out = Buf.init(1 << 12);
    defer out.free();
    const Ran = struct { cmd: []const u8, exit: ?u32 = 0, by: []const u8 = "bash", key: []const u8 = "command" };
    for ([_]struct { []const Ran, []const u8, []const u8 }{
        .{ &.{.{ .cmd = "make test" }}, "`make test` passes", "" },
        .{ &.{.{ .cmd = "make test", .exit = 2 }}, "`make test` passes", "exit 2" },
        .{ &.{.{ .cmd = "cd a && make test", .exit = 2 }}, "`make test` passes", "exit 2" },
        .{ &.{ .{ .cmd = "make test", .exit = 2 }, .{ .cmd = "make test" } }, "`make test` passes", "" },
        .{ &.{ .{ .cmd = "make test" }, .{ .cmd = "make test", .exit = 1 } }, "`make test` passes", "exit 1" },
        .{ &.{ .{ .cmd = "make test" }, .{ .cmd = "make test BAD=1", .exit = 1 } }, "`make test` passes", "" },
        .{ &.{ .{ .cmd = "make old", .exit = 1 }, .{ .cmd = "make new" } }, "`make old` was red, `make new` is green", "" },
        .{ &.{.{ .cmd = "make test", .exit = null }}, "`make test` passes", "background" },
        .{ &.{.{ .cmd = "make test | tail -3" }}, "`make test` passes", "unknown (pipe, exit 0)" },
        .{ &.{.{ .cmd = "make test | grep FAIL", .exit = 1 }}, "`make test | grep FAIL` finds none", "unknown (pipe, exit 1)" },
        .{ &.{.{ .cmd = "make test | tail -3", .exit = null }}, "`make test | tail -3` passes", "background" },
        .{ &.{ .{ .cmd = "make a" }, .{ .cmd = "make b | tail -3" } }, "`make a` and `make b | tail -3` pass", "" },
        .{ &.{ .{ .cmd = "make a", .exit = 1 }, .{ .cmd = "make b | tail -3" } }, "`make a` was red, `make b | tail -3` is green", "unknown (pipe, exit 0)" },
        .{ &.{ .{ .cmd = "cd . && make test 2>&1 | tail -3" }, .{ .cmd = "echo 'make test is green' > notes" } }, "yes `make test`", "unknown (pipe, exit 0)" },
        .{ &.{ .{ .cmd = "cd . && make test", .exit = 2 }, .{ .cmd = "grep -n 'make test' Makefile || true" } }, "yes `make test`", "exit 2" },
        .{ &.{ .{ .cmd = "cd . && make test", .exit = 2 }, .{ .cmd = "make test-unit" } }, "yes `make test`", "exit 2" },
        .{ &.{ .{ .cmd = "cd . && make test", .exit = 2 }, .{ .cmd = "cd . && make test" }, .{ .cmd = "make test-unit" } }, "yes `make test`", "" },
        .{ &.{ .{ .cmd = "cd . && make test", .exit = 2 }, .{ .cmd = "see that make test holds", .by = "agent", .key = "prompt" } }, "yes `make test`", "exit 2" },
        .{ &.{ .{ .cmd = "make test", .exit = 2 }, .{ .cmd = "make test", .by = "grep", .key = "pattern" } }, "yes `make test`", "exit 2" },
        .{ &.{ .{ .cmd = "make test", .exit = 2 }, .{ .cmd = "src/f.py", .by = "write", .key = "path" } }, "fixed in `f.py`, `make test` holds", "exit 2" },
        .{ &.{ .{ .cmd = "make test", .exit = 2 }, .{ .cmd = "cat modes" } }, "`make test` holds, see `modes`", "exit 2" },
        .{ &.{ .{ .cmd = "python3 src/f.py bad", .exit = 1 }, .{ .cmd = "src/f.py", .by = "write", .key = "path" } }, "it does in `f.py`", "" },
        .{ &.{ .{ .cmd = "make a", .exit = 1 }, .{ .cmd = "cd . && make b" } }, "`make a` was red, `make b` is green", "" },
    }) |c| {
        errdefer std.debug.print("{s}: {s}\n", .{ c[1], record.items() });
        clear();
        last_id = 0;
        _ = sent("does it hold?", "doubt", &why);
        for (c[0]) |x| {
            var b: [96]u8 = undefined;
            _ = did(x.by, try std.fmt.bufPrint(&b, "{{\"{s}\":\"{s}\"}}", .{ x.key, x.cmd }));
            if (std.mem.eql(u8, x.by, "bash")) cameOut(x.exit, if (x.exit == null) "background" else "failed", 7);
        }
        var b: [64]u8 = undefined;
        try t.expectEqualStrings("[x]", sent(try std.fmt.bufPrint(&b, "D1 {s}", .{c[1]}), "done", &why));
        acted = true;
        try t.expectEqual(Count{ .done = 1, .bad = @intFromBool(c[2].len > 0 and !std.mem.startsWith(u8, c[2], not_known)) }, finish(&out, "Done."));
        const at_ = std.mem.indexOf(u8, record.items(), "\"evidence\":\"") orelse record.len - 1;
        try t.expectEqualStrings(c[2], std.mem.trimEnd(u8, record.items()[@min(record.len, at_ + "\"evidence\":\"".len)..], "\"}"));
    }
}

test "a job counts by its exit code once it has ended, and a command by its last run, also after the doubt is closed" {
    start();
    defer stop();
    var why = Buf.init(1 << 12);
    defer why.free();
    _ = sent("does it hold?", "doubt", &why);
    for ([_][]const u8{ "make a", "make b", "make c | tail" }, 1..) |cmd, job| {
        var b: [64]u8 = undefined;
        _ = did("bash", try std.fmt.bufPrint(&b, "{{\"command\":\"{s}\",\"background\":true}}", .{cmd}));
        cameOut(null, "background", job);
    }
    jobCameOut(1, 0);
    jobCameOut(2, 3);
    jobCameOut(3, 0);
    list[0].cited = citedAt(0, "`make c`");
    try t.expect(endNow(&list[0]).?.exit == 0 and !endNow(&list[0]).?.isBad());
    list[0].cited = citedAt(0, "`make a`");
    try t.expectEqual(null, endNow(&list[0]));
    list[0].cited = citedAt(0, "`make b`");
    try t.expectEqual(3, endNow(&list[0]).?.exit);
    for ([_]?u32{ 0, 4 }) |exit| {
        _ = did("bash", "{\"command\":\"make b\"}");
        cameOut(exit, "", null);
        try t.expectEqual(if (exit == 0) null else exit, if (endNow(&list[0])) |e| e.exit else null);
    }
    for (0..bad.len) |_| {
        _ = did("bash", "{\"command\":\"ls\"}");
        cameOut(1, "", null);
    }
    try t.expectEqualStrings(not_known, endNow(&list[0]).?.how);
}

test "after a kill the command of a closing is looked for once, not again for each later checklist that has the same closing" {
    start();
    defer stop();
    _ = did("bash", "{\"command\":\"make a\"}");
    recall("[x] D1 `make a` passes", true);
    try t.expectEqual(0, list[0].cited);
    _ = did("bash", "{\"command\":\"make a\"}");
    recall("[x] D1 `make a` passes", true);
    try t.expectEqual(0, list[0].cited);
    recall("[x] D1 now `make a` passes", true);
    try t.expectEqual(7, list[0].cited);
    recall("[?] D1 `make a` passes", true);
    try t.expectEqual(null, list[0].cited);
    recall("[x] D1 now `make a` passes", true);
    try t.expectEqual(7, list[0].cited);
}

test "did: a call works when any command in it does more than read, whatever its name and what is beside it" {
    start();
    defer stop();
    const works = [_][]const u8{
        "{\"cmd\":\"make\"}",
        "{\"command\":\"rm x\",\"then\":[{\"command\":\"ls\"}]}",
        "{\"command\":\"ls\",\"then\":[{\"cmd\":\"rm x\"},{\"command\":\"ls\"}]}",
        "{\"command\":\"rm x\",\"cmd\":\"ls\"}",
        "{\"job\":\"1\"}",
    };
    const reads = [_][]const u8{
        "{\"cmd\":\"ls\"}",
        "{\"script\":\"git status\"}",
        "{\"command\":\"ls\",\"description\":\"Remove nothing\"}",
        "{\"description\":\"List files\",\"command\":\"ls\"}",
        "{\"command\":\"ls\",\"then\":[{\"cmd\":\"wc -l a\"}]}",
    };
    for (works) |c| try std.testing.expect(did("bash", c));
    for (reads) |c| try std.testing.expect(!did("bash", c));
}

test "code is skipped wherever its fence stands, and no fence hides what follows it" {
    start();
    defer stop();
    const g = "It is unlikely that a tab is in the name.";
    for ([_][]const u8{
        "1. Do this:\n   ```python\n   x = 1 # should be fine here\n   ```\n2. " ++ g,
        "Here is the code: ```python\nx = 1 # should be fine here\n```\n" ++ g,
        "```x = 1 should be fine```\n" ++ g,
        "```x = 1```\n" ++ g ++ "\n```\ncode that should be fine here\n```",
        "The format uses \n``` as a delimiter between the parts.\n" ++ g,
        "```python\nx = 1\n" ++ g,
        "````md\n```\nthis should be fine here\n```\n````\n" ++ g,
        "> ```\n> this should be fine here\n> ```\n" ++ g,
        "```\nthis should be fine here\n``` " ++ g ++ "\n```\nand this should be fine here\n```",
        "```\nthis should be fine here\n```.\n" ++ g ++ "\n```\nand this should be fine here\n```",
        "```python title=\"a b\" linenums\nthis should be fine here\n```\n" ++ g,
        "```python\nx = 1\n" ++ g ++ "\n```python\nthis should be fine here\n```",
    }) |x| {
        errdefer std.debug.print("in: {s}\n", .{x});
        clear();
        scan(x);
        try t.expectEqual(1, n);
        try t.expect(std.mem.endsWith(u8, list[0].text(), g));
    }
}

test "a long sentence keeps the part that guesses, and one with code before its answer keeps both" {
    start();
    defer stop();
    scan("So the function " ++ "takes the value and passes it to the next stage of the pipeline, " ** 8 ++ "which is unlikely to fail on an empty list");
    try t.expectEqual(1, n);
    try t.expect(list[0].text().len <= text_max and std.mem.endsWith(u8, list[0].text(), "unlikely to fail on an empty list"));
    clear();
    scan("The task doesn't say if the header is printed.\n```\n" ++ "a = 1\n" ** 100 ++ "```\nI'll go with printing the header.");
    try t.expectEqual(1, n);
    try t.expectEqualStrings("The task doesn't say if the header is printed. I'll go with printing the header.", list[0].text());
}

test "two doubts that differ in one word are two, one said twice is one" {
    start();
    defer stop();
    scan("I'll assume the input file encoding is UTF-8.\nI'll assume the output file encoding is UTF-8.\nEmpty names in the user table are unlikely.\nDuplicate names in the user table are unlikely.");
    try t.expectEqual(4, n);
    scan("I'll assume a limit of 10 rows.\nI'll assume a limit of 50 rows.");
    try t.expectEqual(6, n);
    scan("Again: I'll assume the output file encoding is UTF-8.\nDuplicate names in the user table are probably fine.");
    try t.expectEqual(6, n);
}

test "an answer names a doubt by saying so, also under a heading for it, and not by chance" {
    start();
    defer stop();
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "I'll assume the config file is there.", "Reading the config file took 3 ms less than before.", false },
        .{ "I'll assume the config file is there.", "The config file cannot be empty any more: that raises an error.", false },
        .{ "I'll assume the config file is there.", "Done.\n\n- The config file is read once.", false },
        .{ "I'll assume the config port is 8080.", "Done.\n\n**Assumptions**\n- The config port is 8080 when none is given.", true },
        .{ "I'll assume the config port is 8080.", "Done.\n\nAssumptions made:\n1. The name is unique.\n2. The config port is 8080.", true },
        .{ "I'll assume the config port is 8080.", "Assumptions: the config port is 8080.", true },
        .{ "I'll assume the config port is 8080.", "I took the config port to be 8080.", true },
        .{ "I'll assume the config port is 8080.", "I couldn't verify the config port.", true },
        .{ "I'll assume the config port is 8080.", "Done.\n\n## Assumptions\n\nNone is given in the file. The config port is 8080.\n\n## Use\n\nRun it.", true },
        .{ "I'll assume the config port is 8080.", "Assumptions:\n- The name is unique.\n\n## Changes\n- The config port is 8080 when none is given.", false },
        .{ "I'll assume the config port is 8080.", "## Assumptions\n- The name is unique.\n\n**Changes**\n- The config port is 8080 when none is given.", false },
        .{ "I'll assume the config port is 8080.", "**Assumptions**\n\nThe config port is 8080 when none is given.", true },
        .{ "I'll assume the config port is 8080.", "# Fix the unclear error message\n\nThe config port is 8080 when none is given.", false },
        .{ "I'll assume the config port is 8080.", "## Assumptions\n\nNone.\n\n## Use\n\nThe config port is read from the file.", false },
        .{ "I'll assume the config port is 8080.", "Assumptions:\n- The name is unique.\n\nThe config port is read from the file.", false },
    }) |c| {
        errdefer std.debug.print("in: {s}\n", .{c[1]});
        clear();
        scan(c[0]);
        hear(c[1], true);
        try t.expectEqual(c[2], list[0].named);
    }
}

test "what does not fit in a session's record is counted there, not kept from it" {
    start();
    defer stop();
    acted = true;
    var b: [text_max]u8 = undefined;
    for (0..600) |i| scan(try std.fmt.bufPrint(&b, "It is unlikely that alpha{d} beta{d} gamma{d} delta{d}" ++ " \"q\"" ** 40 ++ ".", .{ i, i, i, i }));
    var out = Buf.init(1 << 16);
    defer out.free();
    var why = Buf.init(1 << 12);
    defer why.free();
    try t.expectEqualStrings("[?]", sent("are the last ones mine?", "doubt", &why));
    try t.expectEqual(601, finish(&out, "Done.").open);
    try t.expect(record.len > record_most and record.len < 40 << 10);
    try t.expect(std.mem.indexOf(u8, record.items(), "are the last ones mine?") != null);
    try t.expectEqual(601, unrecorded + std.mem.count(u8, record.items(), "{\"text\":"));
}

test "a skipped guess about tests is none in the doubt's own words either" {
    start();
    defer stop();
    acted = true;
    var out = Buf.init(1 << 12);
    defer out.free();
    var why = Buf.init(1 << 12);
    defer why.free();
    scan("Hidden tests probably want them sorted.");
    try t.expectEqual(1, ask(&out, "Done.", false));
    try t.expectEqualStrings("[?]", sent("D1: Hidden tests probably want them sorted", "skip", &why));
    try t.expectEqualStrings("[?]", sent("D1: no test covers this", "skip", &why));
    try t.expectEqualStrings("[-]", sent("D1: Hidden tests probably want them sorted. They are left as they come; if order matters, sort them.", "skip", &why));
}

test "the model's own doubt always has a place" {
    start();
    defer stop();
    acted = true;
    var b: [200]u8 = undefined;
    var why = Buf.init(1 << 12);
    defer why.free();
    for (0..held_max) |i| scan(try std.fmt.bufPrint(&b, "It is unlikely that alpha{d} beta{d} gamma{d} delta{d}.", .{ i, i, i, i }));
    try t.expectEqualStrings("[?]", sent("does 'order' mean the input's order?", "doubt", &why));
    var out = Buf.init(1 << 12);
    defer out.free();
    try t.expectEqual(1, rest(&out) + 1);
    try t.expectEqual(1, rest(&out));
    try t.expect(std.mem.endsWith(u8, out.items(), " does 'order' mean the input's order?"));
    try t.expectEqual(null, take("", "doubt", &why));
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
    try t.expect(std.mem.endsWith(u8, out.items(), "\n- 1022 more like these"));
    clear();
    acted = true;
    for (0..8) |i| scan(try std.fmt.bufPrint(&b, "It is unlikely that alpha{d} beta{d} gamma{d} delta{d}.", .{ i, i, i, i }));
    out.reset();
    try t.expectEqual(8, finish(&out, "Done.").open);
    try t.expect(std.mem.endsWith(u8, out.items(), "\n- 3 more like these: awl log SESSION --doubts shows them"));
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
    clear();
    scan("I'll assume the port is 8080.\nThe lock file should be fine by then.");
    recallAsked("D12: a line of a person\n" ++ ask_again ++ "\nD13: I'll assume the port is 8080.\nD14: The lock file should be fine by then.\nSettle each one now.");
    for ([_][]const u8{ "[x] D13 `make` ran\n[?] D14 The lock file should be fine by then.", "[x] D13 `make` ran\n[-] D14 not tried" }) |l| recall(l, true);
    try t.expectEqual(2, n);
    try t.expectEqual(Count{ .done = 1, .guess = 1, .open = 0 }, finish(&out, "Done."));
    try t.expectEqual(14, last_id);
    clear();
    last_id = 0;
    recall("Checklist (current):\n[?] D12 old\n(0/1 done)", false);
    try t.expectEqual(0, n);
    try t.expectEqual(12, last_id);
}
