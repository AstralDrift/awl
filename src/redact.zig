//! Credentials in tool output (issue 43). One pass over the bytes already in the buffer replaces
//! high-confidence credential shapes with a marker, in place, before they reach the model, the
//! session file or its view. On every endpoint: a localhost AWL_URL can be a proxy to a cloud model,
//! and session files stay on disk. AWL_REDACT=off sends tool output as is.
//! Shapes: PEM private key blocks, AWS access key ids and secret keys, GitHub tokens, sk- API keys (OpenAI,
//! Anthropic, OpenRouter), Stripe and Google API keys, Slack tokens, JWTs, GitLab, Hugging Face and npm
//! tokens. Each must start a word, so "task-…" or a base64 blob never match. An AWS secret key is 40
//! bytes of base64 with no prefix: it counts after a name that says so (aws_secret_access_key=,
//! "SecretAccessKey": ) or within 160 bytes after an access key id (the CSV the console hands out).
//! Shapes are matched on the text as a terminal shows it: `skip` steps over color codes, and every
//! matcher reads through it (`lit`, `run`). A code inside a key goes with the key.
const std = @import("std");
const Buf = @import("buf.zig").Buf;
const marked = @import("marked.zig");

pub const marker = "[REDACTED]";
pub var on = true;

pub const kinds = [_][]const u8{ "private key", "AWS key", "GitHub token", "API key", "Slack token", "JWT", "access token" };

pub const Result = struct {
    len: usize,
    hits: u32 = 0,
    kinds: u8 = 0, // bit k: kinds[k] was found
    /// Of the result, what `Part` asked for: where the text to show starts, and up to where no later byte can change it.
    start: usize = 0,
    sure: usize = 0,
};

/// A text that is a part of a longer one, for `scanPart`.
pub const Part = struct {
    open: bool = false, // more may follow
    from: usize = 0, // what is shown starts here (0: at the start); the bytes before it are read all the same
    near: usize = 0, // text before `b` was dropped: up to here an AWS key id or name in it may count
    hits: ?*Buf = null,
};

const Hit = struct { from: usize, to: usize };

pub fn scanMarked(json: []u8) usize {
    if (std.mem.indexOf(u8, json, "\\u001") == null) return scan(json).len;
    var plain = Buf.init(json.len);
    defer plain.free();
    var it = Pieces{ .json = json };
    while (it.next()) |x| plain.add(x.shown);
    var hits = Buf.init((json.len / marker.len + 1) * @sizeOf(Hit));
    defer hits.free();
    if (pass(false, plain.items(), .{ .hits = &hits }).hits == 0) return json.len;
    var w: usize = 0;
    var at: usize = 0;
    var left: []const Hit = @alignCast(std.mem.bytesAsSlice(Hit, hits.items()));
    var ends: usize = 0;
    it.i = 0;
    while (it.next()) |x| {
        if (left.len > 0 and at > left[0].from and x.shown.len == 0) {
            ends += 1;
        } else if (left.len == 0 or at + x.shown.len <= left[0].from) {
            std.mem.copyForwards(u8, json[w..][0..x.bytes.len], x.bytes);
            w += x.bytes.len;
        }
        at += x.shown.len;
        if (left.len == 0 or at < left[0].to) continue;
        for ([_][]const u8{ if (ends % 2 == 1) marked.item_in_json else "", marker }) |s| {
            @memcpy(json[w..][0..s.len], s);
            w += s.len;
        }
        ends = 0;
        left = left[1..];
    }
    return w;
}

const Pieces = struct {
    json: []const u8,
    i: usize = 0,

    fn next(self: *Pieces) ?struct { bytes: []const u8, shown: []const u8 } {
        const rest = self.json[self.i..];
        if (rest.len == 0) return null;
        const as = marked.inJson(rest);
        const n: usize = if (as != null) marked.in_json_len else if (std.mem.startsWith(u8, rest, "\\\\")) 2 else 1;
        self.i += n;
        return .{ .bytes = rest[0..n], .shown = as orelse rest[0..n] };
    }
};

/// Replace each credential in `b` with `marker`, moving the rest down. Returns the new length
/// (never longer: every shape is at least marker.len bytes). No allocation.
pub fn scan(b: []u8) Result {
    return pass(false, b, .{});
}
/// The same for a text that may not be all there. For a text T that starts with `b`, scan(T) starts with the
/// result up to `sure`: the pass goes over all of `b`, and `sure` is taken where it first comes to a byte that what
/// follows can give another meaning (`held`, `mayStart`: a key or a color code cut short; `opens`: a private key), less the
/// lines before that an END line would take along (`endFrom`). So what is shown is cut from a finished scan, and
/// no cut can undo a match.
pub fn scanPart(b: []u8, part: Part) Result {
    return pass(true, b, part);
}
/// `live`: with the bookkeeping for a part; the finished output's scan goes without.
fn pass(comptime live: bool, b: []u8, part: Part) Result {
    var r = Result{ .len = 0 };
    const none = std.math.maxInt(usize);
    const whole = std.mem.trimEnd(u8, b, "\r"); // the first half of a line end
    const word_at = if (part.open) held(whole, keyByte).at else none; // the word being written: a match in it may grow
    const stop = if (part.open) held(whole, b64pad).at else none; // may be a secret key, or a private key's line
    // the line being written may be drawn over (\r): the text may go on from its start too
    const line = if (!live) 0 else if (std.mem.lastIndexOfScalar(u8, b, '\n')) |x| x + 1 else 0;
    var sure: ?usize = null;
    var shows: ?usize = if (part.from == 0) 0 else null;
    var w: usize = 0;
    var i: usize = 0;
    // the two bytes before b[i] as they were (b[w..] is being overwritten behind us)
    var p1: u8 = ' ';
    var p2: u8 = ' ';
    var line_starts = false;
    var near: usize = 0; // an AWS key id ended just before: its secret key may follow, up to here
    var maybe = part.near; // the same, for one that is not in `b`
    var from = part.from;
    var after: usize = 0; // another escape sequence (a cursor move) ended here: a word starts
    var dead: Dead = @splat(0);
    while (true) {
        if (live and shows == null and i >= from) shows = w;
        if (i == b.len) break;
        if (!live and i >= near and (i == 0 or line_starts) and b[i] != '\n' and b[i] != 0x1b) {
            const n = (std.mem.indexOfScalar(u8, b[i..], '\n') orelse b.len - i - 1) + 1;
            if (!mayHoldSecret(b[i..][0..n])) {
                p2 = if (n > 1) b[i + n - 2] else p1;
                p1 = b[i + n - 1];
                line_starts = p1 == '\n';
                if (w < i) std.mem.copyForwards(u8, b[w..][0..n], b[i..][0..n]);
                w += n;
                i += n;
                continue;
            }
        }
        const c = b[i];
        line_starts = c == '\n';
        if (live and sure == null and (i >= stop or (i >= word_at and (i == after or startsAfter(p2, p1)) and mayStart(b, i)) or (part.open and c == '-' and opens(b, i, b[0..w], line)))) sure = endFrom(b[0..w]);
        if (esc(c)) {
            const n = skip(b, i) - i;
            if (n > 0) { // color codes: a word starts after them
                std.mem.copyForwards(u8, b[w..][0..n], b[i..][0..n]);
                w += n;
                i += n;
                p1 = ' ';
                p2 = ' ';
                continue;
            }
            after = i + codeLen(b[i..]);
        }
        if (c == '-' or i < near or (live and i < maybe) or std.ascii.isAlphabetic(c)) {
            const start = i == after or startsAfter(p2, p1);
            const inside = p1 == '/' or p1 == '+' or p1 == '='; // in a longer base64 run or a path: no secret key starts here
            if (live and i < maybe and start and !inside) if (awsSecret(b, i)) |end| { // in doubt it is passed over, not replaced: a replaced line is no private key's
                from = @max(from, end);
                shows = null;
                maybe = end + 160;
            };
            if (if (c == '-') pem(b, i, b[0..w]) else if (start) match(b, i, i < near and !inside, &dead) else null) |m| {
                if (part.hits) |hits| hits.add(std.mem.asBytes(&Hit{ .from = i + m.keep, .to = m.end }));
                if (live and sure == null and m.end > word_at) sure = endFrom(b[0..w]);
                p2 = b[m.end - 2];
                p1 = b[m.end - 1];
                w -= m.back;
                if (live) {
                    if (shows) |x| shows = @min(x, w) else if (m.end > from) shows = w;
                }
                std.mem.copyForwards(u8, b[w..][0..m.keep], b[i..][0..m.keep]); // the name before a secret key
                w += m.keep;
                @memcpy(b[w..][0..marker.len], marker);
                w += marker.len;
                i = m.end;
                r.hits += 1;
                r.kinds |= @as(u8, 1) << m.kind;
                if (m.kind == 1) near = i + 160;
                continue;
            }
        }
        b[w] = c;
        w += 1;
        i += 1;
        p2 = p1;
        p1 = c;
    }
    r.len = w;
    r.start = shows orelse w;
    r.sure = sure orelse if (part.open) endFrom(b[0..w]) else w;
    return r;
}

fn mayHoldSecret(s: []const u8) bool {
    if (s.len < 2) return false;
    var i: usize = 0;
    var hits: u16 = 0;
    var next: usize = 0;
    while (true) : (i += 1) {
        while (hits == 0 and next + 17 <= s.len) : (next += 16) hits = startsIn(s[next..][0..17]);
        if (hits != 0) {
            i = next - 16 + @ctz(hits);
            hits &= hits - 1;
        } else i = @max(i, next);
        if (i + 1 >= s.len) return false;
        const hit = lead0[s[i]] & lead1[s[i + 1]];
        if (hit == 0) continue;
        if (hit & 1 != 0) {
            var j = i;
            for ("secretaccesskey") |k| {
                while (j < s.len and s[j] == '_') j += 1;
                if (j == s.len or s[j] | 0x20 != k) break;
                j += 1;
            } else return true;
        }
        const start = i == 0 or startsAfter(if (i > 1) s[i - 2] else ' ', s[i - 1]);
        if (hit & 2 != 0) for (other_starts, 0..) |o, n| if ((start or n >= ids.len) and std.mem.startsWith(u8, s[i..], o)) return true;
        if (hit & 4 != 0 and start) for (toks) |k| {
            if (!std.mem.startsWith(u8, s[i..], k.p) or s.len < i + k.p.len + k.min) continue;
            for (s[i + k.p.len ..][0..k.min]) |x| {
                if (!k.ok(x)) break;
            } else return true;
        };
    }
}
fn startsIn(s: *const [17]u8) u16 {
    const V = @Vector(16, u8);
    const a: V = s[0..16].*;
    const b: V = s[1..17].*;
    var hits: V = @splat(0);
    const yes: V = @splat(0xff);
    const no: V = @splat(0);
    inline for (start_pairs) |p| {
        var second = no;
        inline for (p.next) |c| second |= @select(u8, b == @as(V, @splat(c)), yes, no);
        hits |= second & @select(u8, a == @as(V, @splat(p.lead)), yes, no);
    }
    return @bitCast(hits != no);
}
const Pair = struct { lead: u8, next: []const u8 };
const start_pairs = blk: {
    @setEvalBranchQuota(200_000);
    var out: []const Pair = &.{};
    for (0..256) |c| {
        var next: []const u8 = &.{};
        for (0..256) |d| if (lead0[c] & lead1[d] != 0) {
            for (other_starts) |o| {
                if (o[0] == c and o[1] == d) break;
            } else for (toks) |o| {
                if (o.p[0] == c and o.p[1] == d) break;
            } else if (lead0[c] & lead1[d] & 1 == 0) continue;
            next = next ++ [_]u8{d};
        };
        if (next.len > 0) out = out ++ [_]Pair{.{ .lead = c, .next = next }};
    }
    break :blk out;
};
const other_starts = ids ++ [_][]const u8{ "-----BEGIN ", "-----END ", "\x1b[", "\x1b(" } ++ escs[1..].*;
const lead0 = leads(0);
const lead1 = leads(1);
fn leads(comptime k: usize) [256]u8 {
    @setEvalBranchQuota(10_000);
    var tab: [256]u8 = @splat(0);
    for (if (k == 0) "sS" else "eE_") |c| tab[c] |= 1;
    for (other_starts) |o| tab[o[k]] |= 2;
    for (toks) |o| tab[o.p[k]] |= 4;
    return tab;
}

/// The credential ends at `end`. `keep`: bytes at its start copied as they are (a secret key's name), the rest replaced.
/// `back`: bytes before it that go too (a private key's lines, found at their END line).
const Match = struct { end: usize, kind: u3, keep: usize = 0, back: usize = 0 };

/// A prefix, then `min` or more bytes of `ok`. `need`: a digit among them, or a stretch without a dash of
/// 20 or more holding one: sk-proj-…, sk-ant-api03-…, sk-or-v1-<hex> have it, "sk-learn-model-selection" not.
const Tok = struct { p: []const u8, min: u8, kind: u3, ok: *const fn (u8) bool = std.ascii.isAlphanumeric, need: enum { any, digit, stretch } = .any };
const toks = [_]Tok{
    .{ .p = "AIza", .min = 35, .kind = 3, .ok = b64url }, // Google API key
    .{ .p = "sk_live_", .min = 20, .kind = 3 }, // Stripe: secret and restricted keys, live and test
    .{ .p = "sk_test_", .min = 20, .kind = 3 },
    .{ .p = "rk_live_", .min = 20, .kind = 3 },
    .{ .p = "rk_test_", .min = 20, .kind = 3 },
    .{ .p = "glpat-", .min = 20, .kind = 6, .ok = b64url }, // GitLab
    .{ .p = "hf_", .min = 30, .kind = 6 }, // Hugging Face
    .{ .p = "npm_", .min = 36, .kind = 6 },
    .{ .p = "github_pat_", .min = 22, .kind = 2, .ok = word },
    .{ .p = "sk-", .min = 20, .kind = 3, .ok = b64url, .need = .stretch },
} ++ each("gh?_", "pousr", .{ .p = "", .min = 36, .kind = 2 }) ++ each("xox?-", "abposr", .{ .p = "", .min = 10, .kind = 4, .ok = b64url, .need = .digit });

/// `tok` for each prefix that `p` makes with one of `letters` in place of its `?`.
fn each(comptime p: []const u8, comptime letters: []const u8, comptime tok: Tok) [letters.len]Tok {
    const at = std.mem.indexOfScalar(u8, p, '?').?;
    var out: [letters.len]Tok = @splat(tok);
    for (&out, letters) |*o, l| o.p = p[0..at] ++ [_]u8{l} ++ p[at + 1 ..];
    return out;
}
const ids = [_][]const u8{ "AKIA", "ASIA", "eyJ" };
/// What a credential starts with; after a color code it ends the key before it.
const heads = blk: {
    const more = ids ++ [_][]const u8{ "-----BEGIN ", "aws_secret", "AWS_SECRET", "SecretAccessKey" };
    var h: [toks.len + more.len][]const u8 = undefined;
    for (toks, h[0..toks.len]) |k, *x| x.* = k.p;
    h[toks.len..].* = more;
    break :blk h;
};
/// The bytes they start with.
const first = blk: {
    var tab = [_]bool{false} ** 256;
    for (heads) |h| tab[h[0]] = true;
    break :blk tab;
};

/// Per shape, how far a failed match read. A start before that is in the same run of key bytes, so it has less
/// of what was missing and fails too: not read again, which keeps "sk-sk-sk-…" linear.
const Dead = [toks.len + 2]usize;

fn match(b: []const u8, i: usize, near: bool, dead: *Dead) ?Match {
    if (near) if (awsSecret(b, i)) |end| return .{ .end = end, .kind = 1 };
    if (first[b[i]]) {
        for (toks, dead[0..toks.len]) |k, *d| {
            if (k.p[0] != b[i] or i < d.*) continue;
            const from = lit(b, i, k.p) orelse continue;
            const r = run(b, from, b.len, k.ok);
            if (r.n >= k.min and switch (k.need) {
                .any => true,
                .digit => r.digit,
                .stretch => stretch(b, from),
            }) return .{ .end = r.end, .kind = k.kind };
            d.* = r.next;
        }
        if (b[i] == 'A') if (awsId(b, i)) |end| return .{ .end = end, .kind = 1 };
        if (b[i] == 'e' and i >= dead[toks.len]) if (jwt(b, i, &dead[toks.len])) |end| return .{ .end = end, .kind = 5 };
    }
    return if (std.ascii.isAlphabetic(b[i]) and i >= dead[toks.len + 1]) awsNamed(b, i, &dead[toks.len + 1]) else null; // any word: MY_AWS_SECRET_ACCESS_KEY=
}

/// A word starts after these two bytes; `\n` in JSON text (a resumed session) is no part of one.
fn startsAfter(p2: u8, p1: u8) bool {
    return !word(p1) or (p2 == '\\' and (p1 == 'n' or p1 == 't' or p1 == 'r'));
}
fn word(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}
fn b64url(c: u8) bool {
    return word(c) or c == '-';
}
fn b64(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '+' or c == '/';
}
/// A byte a key can hold: a cut through a run of these may have cut a key in two.
pub fn keyByte(c: u8) bool {
    return b64url(c) or b64(c) or c == '.' or c == '=';
}

/// ESC as output has it, and as JSON text, scripts and `cat -v` write it.
const escs = [_][]const u8{ "\x1b", "\\u001b", "\\u001B", "\\x1b", "\\x1B", "\\033", "\\e", "\\E", "^[" };
fn esc(c: u8) bool {
    return c == 0x1b or c == '\\' or c == '^';
}
fn param(c: u8) bool {
    return std.ascii.isDigit(c) or c == ';' or c == ':' or c == '?';
}
/// The bytes of the color code `s` starts with (ESC [ 32 m; ESC ( B, which `tput sgr0` prints before one); 0: none.
fn codeLen(s: []const u8) usize {
    for (escs) |e| if (std.mem.startsWith(u8, s, e)) {
        if (std.mem.startsWith(u8, s[e.len..], "(B")) return e.len + 2;
        if (s.len == e.len or s[e.len] != '[') continue;
        var n = e.len + 1;
        while (n < s.len and param(s[n])) n += 1;
        return if (n < s.len and std.ascii.isAlphabetic(s[n])) n + 1 else 0;
    };
    return 0;
}
/// `s` is the start of a color code that goes on after it.
fn codeCut(s: []const u8) bool {
    if (s.len > 0 and !esc(s[0])) return false;
    for (escs) |e| {
        if (s.len <= e.len) {
            if (std.mem.startsWith(u8, e, s)) return true;
        } else if (std.mem.startsWith(u8, s, e)) {
            if (s[e.len] == '(' and s.len == e.len + 1) return true;
            if (s[e.len] == '[') return for (s[e.len + 1 ..]) |c| {
                if (!param(c)) break false;
            } else true;
        }
    }
    return false;
}
/// The first byte at or after `i` that is no part of a color code. Only what leaves the cursor where it is
/// (m, K, `(B`): after a move the text goes on somewhere else.
fn skip(s: []const u8, i: usize) usize {
    var j = i;
    while (j < s.len and esc(s[j])) {
        const n = codeLen(s[j..]);
        if (n == 0 or std.mem.indexOfScalar(u8, "mKB", s[j + n - 1]) == null) break;
        j += n;
    }
    return j;
}
/// Past `p` at `from`, color codes in it aside; null: something else is there.
fn lit(s: []const u8, from: usize, p: []const u8) ?usize {
    var j = from;
    for (p) |c| {
        j = skip(s, j);
        if (j >= s.len or s[j] != c) return null;
        j += 1;
    }
    return j;
}
/// The first place where `p` is, color codes in it aside.
pub fn find(s: []const u8, p: []const u8) ?usize {
    for (s, 0..) |c, i| if (c == p[0] and lit(s, i, p) != null) return i;
    return null;
}
/// The one of `heads` that is at `i`.
fn head(s: []const u8, i: usize) ?[]const u8 {
    if (!first[s[i]]) return null;
    for (heads) |h| if (h[0] == s[i] and lit(s, i, h) != null) return h;
    return null;
}

/// `n` bytes of a kind in a row, color codes among them aside: the last one ends at `end`; `next` is what stopped it.
const Run = struct { end: usize, next: usize, n: usize = 0, digit: bool = false };
fn run(s: []const u8, from: usize, max: usize, ok: *const fn (u8) bool) Run {
    var r = Run{ .end = from, .next = from };
    while (r.n < max) {
        r.next = skip(s, r.end);
        if (r.next == s.len or !ok(s[r.next])) break;
        if ((r.next > r.end or s[r.next] == '-') and head(s, r.next) != null) break; // another key, in a color of its own; BEGIN also without
        r.digit = r.digit or std.ascii.isDigit(s[r.next]);
        r.end = r.next + 1;
        r.n += 1;
    }
    return r;
}
fn stretch(s: []const u8, from: usize) bool {
    var i = from;
    while (true) {
        const r = run(s, i, s.len, word);
        if (r.n >= 20 and r.digit) return true;
        i = lit(s, r.end, "-") orelse return false;
    }
}

/// Where the key bytes that run up to the end of `s` start, with the color codes among and after them, a code
/// cut short by the end included. `n`: how many.
fn held(s: []const u8, ok: *const fn (u8) bool) struct { at: usize, n: usize } {
    var at = s.len;
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (esc(s[i])) {
            const j = skip(s, i);
            if (j > i) {
                i = j;
                continue;
            }
            if (codeCut(s[i..])) return .{ .at = @min(at, i), .n = n };
        }
        if (!ok(s[i])) {
            at = s.len;
            n = 0;
        } else {
            if (n == 0) at = i;
            n += 1;
        }
        i += 1;
    }
    return .{ .at = at, .n = n };
}
/// Output cut short (a long command's kept head and tail, a long line) may cut a key in two, and
/// neither half matches a shape: the key bytes that run up to the end of `s` (at most 1024) go with
/// what was cut. Returns how many bytes that is.
pub fn edge(s: []const u8) usize {
    if (!on) return 0;
    const h = held(s, keyByte);
    return if (h.n > 1024) 1024 else s.len - h.at;
}
const escapes_max = 16;
fn escapedByte(s: []const u8, i: usize, c: u8) ?usize {
    var j = i;
    while (j < s.len and s[j] == '\\' and j - i < escapes_max) j += 1;
    const slashes = j - i;
    if (slashes > 0 and j < s.len and s[j] == 'u') {
        const hex = s[j + 1 .. @min(s.len, j + 5)];
        if (hex.len < 4) return s.len;
        if ((std.fmt.parseInt(u16, hex, 16) catch 0) == c) return j + 5;
    }
    if (c == '\\') return if (slashes > 0) j else null;
    if (j == s.len) return j;
    return if (s[j] == c and (slashes == 0 or !std.ascii.isAlphanumeric(c))) j + 1 else null;
}
fn percentByte(s: []const u8, i: usize, c: u8) ?usize {
    if (i == s.len or s[i] != '%') return null;
    var j = i + 1;
    while (j - i <= escapes_max) : (j += 2) {
        const hex = s[j..@min(s.len, j + 2)];
        if (hex.len < 2) return s.len;
        if (std.ascii.isHex(hex[0]) and std.ascii.isHex(hex[1]) and (std.fmt.parseInt(u8, hex, 16) catch 0) == c) return j + 2;
        if (!std.mem.eql(u8, hex, "25")) return null;
    }
    return null;
}
fn secretEnd(s: []const u8, i: usize, secret: []const u8, percent: bool) ?usize {
    if (std.mem.startsWith(u8, s[i..], secret)) return i + secret.len;
    var j = i;
    for (secret, 0..) |c, n| {
        if (j == s.len) return if (n >= 4) j else null;
        j = (if (percent) percentByte(s, j, c) else null) orelse escapedByte(s, j, c) orelse return null;
    }
    return j;
}
fn addWithout(out: *Buf, s: []const u8, secret: []const u8, percent: bool) void {
    var from: usize = 0;
    var i: usize = 0;
    while (secret.len >= 8 and i < s.len) {
        const end = secretEnd(s, i, secret, percent) orelse {
            i += 1;
            continue;
        };
        out.add(s[from..i]);
        out.add(marker);
        from = end;
        i = end;
    }
    out.add(s[from..]);
}
pub fn addWithheld(out: *Buf, s: []const u8, secret: []const u8, cut: bool) void {
    const at = out.len;
    if (secret.len >= 8 and std.mem.indexOfScalar(u8, s, '%') != null) {
        var plain = Buf.init(2 * s.len + marker.len);
        defer plain.free();
        addWithout(&plain, s, secret, false);
        addWithout(out, plain.items(), secret, true);
    } else addWithout(out, s, secret, false);
    if (on) out.truncate(at + scan(out.items()[at..]).len);
    if (cut) out.truncate(out.len - edge(out.items()[at..]));
}
pub fn addSaid(out: *Buf, s: []const u8) void {
    var i: usize = 0;
    while (i < s.len) {
        const from = i;
        var letters: usize = 0;
        var digits: usize = 0;
        while (i < s.len and (keyByte(s[i]) or s[i] == '~' or s[i] == '%' or s[i] == '\\')) : (i += 1) {
            letters += @intFromBool(std.ascii.isAlphabetic(s[i]));
            digits += @intFromBool(std.ascii.isDigit(s[i]));
        }
        const one = s[from..i];
        const url = from > 0 and s[from - 1] == ':' and std.mem.startsWith(u8, one, "//");
        if (url) {
            const site = s[from + 2 ..][0 .. std.mem.indexOfAny(u8, s[from + 2 ..], "/ \t\r\n\"'") orelse s.len - from - 2];
            i = from + 2;
            if (std.mem.indexOfScalar(u8, site, '@') == null) i += std.mem.indexOfScalar(u8, one[2..], '/') orelse one.len - 2;
            out.add(s[from..i]);
        } else out.add(if ((one.len >= 16 and digits > 0 or letters >= 32 and letters == one.len) and !ownPath(one)) marker else one);
        if (i == from) {
            out.byte(s[i]);
            i += 1;
        }
    }
}
fn ownPath(s: []const u8) bool {
    for ([_][]const u8{ "/usr/", "/bin/", "/etc/", "/home/", "/root/", "/opt/", "/var/", "/run/", "/tmp/", "/nix/", "~/" }) |d| if (std.mem.startsWith(u8, s, d)) return true;
    return false;
}
pub fn wholeMarkers(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    const i = std.mem.lastIndexOf(u8, s[0..@min(s.len, max + marker.len - 1)], marker) orelse return s[0..max];
    return s[0..if (i + marker.len > max) i else max];
}
/// The same for what is kept after a cut: the bytes at the start of `s` that may be the rest of a key.
pub fn lead(s: []const u8) usize {
    var i = codeRest(s);
    while (on) {
        const r = run(s, i, 1024, keyByte);
        if (r.next == i or r.n == 1024 or r.next == s.len or !keyByte(s[r.next])) return r.end;
        i = r.next; // the second eyJ of a JWT, in a color of its own
    }
    return 0;
}
/// The bytes at the start of `s` that are the rest of a color code cut in two ("[32m", "001b[1;32m", ";32m").
fn codeRest(s: []const u8) usize {
    if (std.mem.startsWith(u8, s, "(B")) return 2;
    var i: usize = 0;
    while (i < @min(s.len, 5) and std.ascii.isAlphanumeric(s[i])) i += 1;
    while (i < @min(s.len, 7) and s[i] == '[') i += 1;
    if (i == 0 or s[i - 1] != '[') i = 0;
    while (i < s.len and param(s[i])) i += 1;
    return if (i > 0 and i < s.len and (s[i] == 'm' or s[i] == 'K')) i + 1 else 0;
}
/// `s` holds a run of key bytes as long as a key's.
pub fn keyLike(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const r = run(s, i, 20, keyByte);
        if (r.n == 20) return true;
        i = r.end + 1;
    }
    return false;
}
/// The last private key's BEGIN that starts before `end`.
fn lastHead(s: []const u8, end: usize) ?usize {
    var i = end;
    while (i > 0) {
        i -= 1;
        if (s[i] == '-' and pemHead(s, i) != null) return i;
    }
    return null;
}
/// What `pem` finds at the dash at `i` may change with what follows `s`: a BEGIN line cut short, or a private key
/// that goes on to the end of `s` by either way its text is read. `before`: as for `pem`.
/// `line`: where the last line starts; one that goes on into it is open too, as that line may be drawn over.
fn opens(s: []const u8, i: usize, before: []const u8, line: usize) bool {
    const p = "-----BEGIN ";
    const from = pemHead(s, i) orelse return if (lit(s, i, p)) |h| lineOpen(s, h, "PRIVATE KEY-----") else toEnd(s, i, p);
    for ([_]usize{ pemBody(s, from, lineStart(before)).next, pemText(s, from).next }) |next| {
        if (i < line and next >= line) return true;
        if (lit(s, next, "-----END ")) |e| return lineOpen(s, e, "-----");
        if (toEnd(s, next, "-----END ") or next + 1 == s.len or (next + 48 >= s.len and next >= codeAt(s))) return true; // "name." and "name.pem" are not the same
    }
    return false;
}
/// Where a color code starts that the end of `s` cuts short; s.len: none.
fn codeAt(s: []const u8) usize {
    var i = s.len -| 48;
    while (i < s.len) : (i += 1) if (esc(s[i]) and codeCut(s[i..])) break;
    return i;
}
/// The word being written at `i` starts like a key (`heads`), or is too short to tell.
fn mayStart(s: []const u8, i: usize) bool {
    if (s[i] == '-' or !first[s[i]]) return false; // a dash: `opens`
    for (heads) |h| if (h[0] == s[i] and (lit(s, i, h) != null or toEnd(s, i, h))) return true;
    return false;
}
/// `pemLine` finds no `p`, but may once more of the line is there.
fn lineOpen(s: []const u8, from: usize, p: []const u8) bool {
    var j = from;
    for (0..54 + p.len) |_| {
        j = skip(s, j);
        if (j == s.len or codeCut(s[j..])) return pemLine(s, from, p) == null;
        if (s[j] == '\n' or s[j] == '\\') return false;
        j += 1;
    }
    return false;
}
/// From `i` on `s` has nothing but color codes and the first part of `p`, cut short by its end.
fn toEnd(s: []const u8, i: usize, p: []const u8) bool {
    var j = i;
    for (p) |c| {
        j = skip(s, j);
        if (j == s.len or codeCut(s[j..])) return true;
        if (s[j] != c) return false;
        j += 1;
    }
    return false;
}
/// Where the rest of a private key that `s` may start with stops; s.len: it may go on after `s`.
pub fn pemRest(s: []const u8) usize {
    const next = pemBody(s, codeRest(s), "").next;
    return if (toEnd(s, next, "-----END ")) s.len else next;
}
/// Text is to be dropped before `at`, inside a private key: `line` stands for what goes, a BEGIN line with what the
/// key's lines have before them and enough base64 to count as a key (in `buf`, `stub_max` long), and `from` is where
/// the rest starts, at a line break. Near its BEGIN (its header lines may be there) the key stays whole: no `line`, and
/// `from` is before `at`. No `line` either where the key ends before `from`. Null: `at` is in no key. What the line has before BEGIN may be another key's text.
pub fn stub(s: []const u8, at: usize, buf: []u8) ?struct { line: []const u8, from: usize } {
    if (!on) return null;
    // a BEGIN after `at` in its line counts: what the line has before it is needed
    const i = lastHead(s, std.mem.indexOfScalarPos(u8, s[0..@min(s.len, at + 256)], at, '\n') orelse at) orelse return null;
    const end = if (opens(s, i, s[0..i], 0)) s.len else (pem(s, i, s[0..i]) orelse return null).end;
    if (end <= at) return null;
    const p = lineStart(s[0..i]);
    const start = i - p.len;
    if (at < pemHead(s, i).? + 256 and at <= start + stub_max) return .{ .line = "", .from = start };
    const br = std.mem.indexOfScalarPos(u8, s, at, '\n') orelse s.len;
    const from = @min(br, std.mem.indexOfPos(u8, s, at, "\\n") orelse br);
    if (from >= end) return .{ .line = "", .from = from }; // nothing of the key is left; a stub would take what follows for it
    const plain = pemText(s, pemHead(s, i).?).next > at; // else a color code stops that walk at the stub too
    return .{ .line = std.fmt.bufPrint(buf, "{s}-----BEGIN " ++ "PRIVATE KEY-----" ++ "A" ** 32 ++ "{s}", .{ p, if (plain) "" else "\x1b[m" }) catch return null, .from = from };
}
pub const stub_max = 1024;
/// The private key text from `from` on, up to END or the first byte that is none of it: base64, line breaks,
/// JSON's \n, header lines ("DEK-Info: AES-128-CBC,…"), and what each line has before it, as the BEGIN line has
/// `p`. `end`: past the last base64 byte, `n`: how many, `next`: what stopped it. A last line that is prose, a
/// path or another key is no part of it.
fn pemBody(s: []const u8, from: usize, p: []const u8) struct { end: usize, n: usize, next: usize } {
    var end = from;
    var n: usize = 0;
    var line = from; // this line's text starts here; `end` and `n` before it:
    var line_end = from;
    var line_n: usize = 0;
    var headers = true; // no line of base64 yet: header lines may come
    var colon = false; // this line has one: it is a header
    var j = from;
    while (true) : (j += 1) {
        const color = skip(s, j) > j;
        j = skip(s, j);
        if (j == s.len) return .{ .end = end, .n = n, .next = j };
        const c = s[j];
        const br: usize = if (c == '\n') 1 else if (std.mem.startsWith(u8, s[j..], "\\n")) 2 else 0;
        if (br > 0) {
            headers = headers and (n == line_n or colon);
            colon = false;
            line = lineText(s, j + br, p);
            line_end = end;
            line_n = n;
            j = line - 1;
        } else if (b64pad(c)) {
            if (color) if (head(s, j)) |h| if (std.mem.indexOfAny(u8, h, "-_") != null) break; // another key, in a color of its own; AKIA or eyJ is in base64 by chance
            n += 1;
            end = j + 1;
        } else switch (c) {
            '\r' => {},
            ':', ',' => if (headers) {
                colon = true;
            } else break,
            '-' => if (lit(s, j, "-----END ") != null or head(s, j) != null) break,
            '\\' => if (codeLen(s[j..]) > 0) break,
            ' ' => if (j == 0 or s[j - 1] != ':') break,
            else => break,
        }
    }
    const other = switch (s[j]) {
        '.', '_', ':' => line > from and j + 1 < s.len and word(s[j + 1]), // a file's name, not "..."
        ' ', ',' => false,
        else => return .{ .end = end, .n = n, .next = j },
    };
    if (other or n - line_n < 32 or head(s, line) != null) {
        end = line_end;
        n = line_n;
    }
    return .{ .end = end, .n = n, .next = j };
}
fn b64pad(c: u8) bool {
    return b64(c) or c == '=';
}

/// What the line that `s` ends in has so far (its last 256 bytes): "     1\t" (cat -n), "key.pem:1:" (grep -n), "+".
fn lineStart(s: []const u8) []const u8 {
    const p = s[s.len -| 256..];
    const a = if (std.mem.lastIndexOfScalar(u8, p, '\n')) |i| i + 1 else 0;
    const b = if (std.mem.lastIndexOf(u8, p, "\\n")) |i| i + 2 else 0; // JSON text
    return p[@max(a, b)..];
}
/// Where the text of the line at `i` starts, after what it has like `p`, or like `p` after its last quote (JSON text).
fn lineText(s: []const u8, i: usize, p: []const u8) usize {
    const j = like(s, i, p);
    return if (std.mem.lastIndexOfScalar(u8, p, '"')) |q| @max(j, like(s, i, p[q + 1 ..])) else j;
}
/// Past what `s` at `i` has in common with `p`: any number is like any other, blanks and marks count for nothing.
fn like(s: []const u8, i: usize, p: []const u8) usize {
    var j = marks(s, i);
    var k = marks(p, 0);
    while (j < s.len and k < p.len) {
        if (std.ascii.isDigit(s[j]) and std.ascii.isDigit(p[k])) {
            while (j < s.len and std.ascii.isDigit(s[j])) j += 1;
            while (k < p.len and std.ascii.isDigit(p[k])) k += 1;
        } else if (s[j] == p[k]) {
            j += 1;
            k += 1;
        } else break;
        j = marks(s, j);
        k = marks(p, k);
    }
    return j;
}
/// Past the blanks, color codes and marks at `i`: a diff's + - < >, a quote's > |, the : or - after a line's number.
fn marks(s: []const u8, i: usize) usize {
    var j = i;
    while (true) {
        j = skip(s, j);
        if (j == s.len) return j;
        switch (s[j]) {
            ' ', '\t', '+', '<', '>', '|', ':' => j += 1,
            '-' => if (lit(s, j, "-----END ") != null or lit(s, j, "-----BEGIN ") != null) return j else {
                j += 1;
            },
            '\\' => if (std.mem.startsWith(u8, s[j..], "\\t")) {
                j += 2;
            } else return j,
            else => return j,
        }
    }
}

/// The lines at the end of `s` that are a private key's if an END line follows, its BEGIN not in view (`tail key.pem`):
/// each ends with 48 or more bytes of base64, the last one with any number. Null: no such line.
fn pemLines(s: []const u8) ?usize {
    const near = s.len -| 256; // the END line's start
    return pemUp(s, near + (std.mem.lastIndexOfScalar(u8, s[near..], '\n') orelse return null));
}
/// The start of the lines that an END line still to come would take along, whatever the last line of `s`, which
/// is not whole, turns into; s.len: none.
fn endFrom(s: []const u8) usize {
    const at = pemUp(s, std.mem.lastIndexOfScalar(u8, s, '\n') orelse return s.len) orelse return s.len;
    return if (std.mem.lastIndexOfScalar(u8, s[0..at], '\n')) |i| i + 1 else 0;
}
/// `pemLines` for the lines up to the line end at `end`.
fn pemUp(s: []const u8, end: usize) ?usize {
    var e = end;
    var at: ?usize = null;
    var short: ?usize = null; // the last line, when it is short: it counts with one before it
    while (true) {
        const b = if (std.mem.lastIndexOfScalar(u8, s[0..e], '\n')) |i| i + 1 else 0;
        const h = held(std.mem.trimEnd(u8, s[b..e], "\r"), b64pad);
        if (h.n >= 48) {
            at = b + h.at;
        } else if (at == null and short == null and h.n > 0) {
            short = b + h.at;
        } else return at;
        if (b == 0) return at;
        e = b - 1;
    }
}

/// The private keys in a text, first to last: for one shown in parts (a file's lines, numbered), where a part
/// may hold too little of the key to know it.
pub const Keys = struct {
    s: []const u8,
    start: usize = 0,
    end: usize = 0, // 0: none looked for yet

    /// Stands for a key that is left out: `scan` replaces it and counts it.
    pub const mark = "-----BEGIN " ++ "PRIVATE KEY----------END " ++ "PRIVATE KEY-----";

    /// A key that has bytes in s[lo..hi]. `lo` never goes back from call to call.
    fn in(k: *Keys, lo: usize, hi: usize) bool {
        while (on and k.end <= lo and k.start < k.s.len) k.find();
        return on and k.start < hi and k.end > lo;
    }
    /// It is there in part: the rest is before `lo` or after `hi`.
    pub fn cut(k: *Keys, lo: usize, hi: usize) bool {
        return k.in(lo, hi) and (k.start < lo or k.end > hi);
    }
    fn find(k: *Keys) void {
        var i = k.end;
        while (std.mem.indexOfScalarPos(u8, k.s, i, '-')) |at| : (i = at + 1) if (pem(k.s, at, k.s[k.end..at])) |m| {
            k.start = at - m.back;
            k.end = m.end;
            return;
        };
        k.start = k.s.len;
        k.end = k.s.len;
    }
};
/// Past "-----BEGIN … PRIVATE KEY-----" at `i`.
fn pemHead(s: []const u8, i: usize) ?usize {
    return pemLine(s, lit(s, i, "-----BEGIN ") orelse return null, "PRIVATE KEY-----");
}
/// Past `p`, on the line that `from` is in and near it.
fn pemLine(s: []const u8, from: usize, p: []const u8) ?usize {
    var j = from;
    for (0..54) |_| {
        if (lit(s, j, p)) |end| return end;
        j = skip(s, j);
        if (j == s.len or s[j] == '\n' or s[j] == '\\') return null;
        j += 1;
    }
    return null;
}

/// A private key block through the END line that closes its body: prose or a JSON line's closing
/// quote ends the body, so a later -----END elsewhere in the output is never reached.
/// A body cut off before END (truncated output) counts with 32 key bytes or more; a header that is
/// only mentioned is left alone. An END line with no BEGIN takes the key's lines right before it along
/// (`before`: the text up to `i`).
fn pem(s: []const u8, i: usize, before: []const u8) ?Match {
    const from = pemHead(s, i) orelse {
        const end = pemLine(s, lit(s, i, "-----END ") orelse return null, "PRIVATE KEY-----") orelse return null;
        return .{ .end = end, .kind = 0, .back = before.len - (pemLines(before) orelse return null) };
    };
    const body = pemBody(s, from, lineStart(before));
    if (lit(s, body.next, "-----END ")) |e| return .{ .end = pemLine(s, e, "-----") orelse e, .kind = 0 };
    const text = pemText(s, from); // the longer of the two goes
    if (lit(s, text.next, "-----END ")) |e| return .{ .end = pemLine(s, e, "-----") orelse e, .kind = 0 };
    if (@max(body.n, text.n) < 32) return null;
    const j = @max(if (body.n < 32) 0 else body.end, if (text.n < 32) 0 else text.end);
    const more = j + 1 < s.len and (s[j] == '.' or s[j] == '_') and word(s[j + 1]); // it took the start of another key: the rest goes too
    return .{ .end = if (more) run(s, j, s.len, keyByte).end else j, .kind = 0 };
}
/// The plain key text from `from` on, whatever its lines look like: base64, line breaks and what header lines have,
/// up to END, another BEGIN or a byte that is none of it. A last line that starts a file's name or another key is left out.
fn pemText(s: []const u8, from: usize) struct { end: usize, n: usize, next: usize } {
    var end = from;
    var n: usize = 0;
    var lines = false; // `end` and `n` before the last line:
    var line_end = from;
    var line_n: usize = 0;
    var j = from;
    while (j < s.len) : (j += 1) switch (s[j]) {
        '\n' => {
            lines = true;
            line_end = end;
            line_n = n;
        },
        '\r', ':', ',' => {},
        '\\' => if (codeLen(s[j..]) > 0) break, // a key may follow the color code
        '-' => if (lit(s, j, "-----END ") != null or lit(s, j, "-----BEGIN ") != null) break,
        ' ' => if (s[j - 1] != ':') break,
        else => |c| {
            if (!b64pad(c)) break;
            n += 1;
            end = j + 1;
        },
    };
    if (lines and j + 1 < s.len and (s[j] == '.' or s[j] == '_') and word(s[j + 1])) return .{ .end = line_end, .n = line_n, .next = j };
    return .{ .end = end, .n = n, .next = j };
}

/// AKIA/ASIA + 16 upper-case letters or digits, then not a word byte.
fn awsId(s: []const u8, i: usize) ?usize {
    const r = run(s, lit(s, i, "AKIA") orelse lit(s, i, "ASIA") orelse return null, 16, upperOrDigit);
    return if (r.n == 16 and (r.end == s.len or !word(s[r.end]))) r.end else null;
}
fn upperOrDigit(c: u8) bool {
    return std.ascii.isUpper(c) or std.ascii.isDigit(c);
}

/// An AWS secret access key: 40 bytes of base64 with upper and lower case (a hex digest has one),
/// then no more of it. Where a color code is in it, none after the next code either.
fn awsSecret(s: []const u8, i: usize) ?usize {
    const r = run(s, i, 40, b64);
    if (r.n < 40) return null;
    const next = if (r.end - i == 40) r.end else skip(s, r.end);
    if (next < s.len and (word(s[next]) or b64(s[next]) or s[next] == '=')) return null;
    var up = false;
    var low = false;
    var j = i;
    while (j < r.end) : (j += 1) {
        j = skip(s, j);
        up = up or std.ascii.isUpper(s[j]);
        low = low or std.ascii.isLower(s[j]);
    }
    return if (up and low) r.end else null;
}

/// A name ending in secret access key, any case, `_` or none (AWS_SECRET_ACCESS_KEY, SecretAccessKey),
/// then `=` or `:` (quotes and spaces around it), then the key: the name stays.
fn awsNamed(s: []const u8, i: usize, dead: *usize) ?Match {
    const id = run(s, i, s.len, word);
    dead.* = id.next;
    if (!secretName(s[i..id.end])) return null;
    var v = id.end;
    var set = false;
    var n: usize = 0; // bytes between the name and the key, escape sequences aside
    while (v < s.len) {
        const code = codeLen(s[v..]);
        if (code == 0) {
            if (n == 8 or std.mem.indexOfScalar(u8, " \t\"'\\:=", s[v]) == null) break;
            set = set or s[v] == '=' or s[v] == ':';
            n += 1;
        }
        v += @max(code, 1);
    }
    return if (set) .{ .end = awsSecret(s, v) orelse return null, .kind = 1, .keep = v - i } else null;
}
fn secretName(s: []const u8) bool {
    if (s[s.len - 1] | 0x20 != 'y') return false; // most words, at once
    const want = "secretaccesskey";
    var last: [want.len]u8 = @splat(0); // the last letters, `_` left out
    var j: usize = 0;
    while (j < s.len) : (j += 1) {
        j = skip(s, j);
        if (s[j] == '_') continue;
        std.mem.copyForwards(u8, last[0 .. want.len - 1], last[1..]);
        last[want.len - 1] = std.ascii.toLower(s[j]);
    }
    return std.mem.eql(u8, &last, want);
}

/// eyJ….eyJ….… : header and payload are base64url JSON objects, then a signature.
fn jwt(s: []const u8, i: usize, dead: *usize) ?usize {
    const a = run(s, lit(s, i, "eyJ") orelse return null, s.len, b64url);
    dead.* = a.next;
    const b = run(s, lit(s, a.end, ".eyJ") orelse return null, s.len, b64url);
    const c = run(s, lit(s, b.end, ".") orelse return null, s.len, b64url);
    return if (a.n >= 7 and b.n >= 7 and c.n >= 10) c.end else null;
}

/// "private key, AWS key" for the kinds in `k`.
pub fn names(k: u8, out: []u8) []const u8 {
    var w = std.Io.Writer.fixed(out);
    var n: usize = 0;
    for (kinds, 0..) |name, j| if (k & (@as(u8, 1) << @intCast(j)) != 0) {
        w.print("{s}{s}", .{ if (n > 0) ", " else "", name }) catch break;
        n += 1;
    };
    return w.buffered();
}

const t = std.testing;

/// How much of the result is sure when more may follow.
fn settled(s: []const u8) usize {
    const b = t.allocator.dupe(u8, s) catch unreachable;
    defer t.allocator.free(b);
    return scanPart(b, .{ .open = true }).sure;
}

fn expectScan(in: []const u8, want: []const u8, hits: u32) !void {
    var b: [1024]u8 = undefined;
    @memcpy(b[0..in.len], in);
    const r = scan(b[0..in.len]);
    try t.expectEqualStrings(want, b[0..r.len]);
    try t.expectEqual(hits, r.hits);
}

// The shapes are put together at comptime, never written whole (secret scanners flag them).
const aws_id = "AK" ++ "IA" ++ "Z3QX7M2LPNW4RTY6";
const ghp = "gh" ++ "p_" ++ "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5A";
const sk = "sk" ++ "-ant-api03-" ++ "Q7d9KfL2mN4pR6sT8vW0xY2zA4bC6eG8hJ0k-Xy_Z";
const slk = "xo" ++ "xp-" ++ "2741063-48261957-Zq9VbN3mK7wR";
const jw = "ey" ++ "JhbGciOiJIUzI1NiJ9.ey" ++ "JzdWIiOiIxMjM0NTY3ODkwIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1gFWFOEjXk";
const pem_key = "-----BEGIN OPENSSH " ++ "PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW\n-----END OPENSSH " ++ "PRIVATE KEY-----";

test "lines that hold nothing are passed over: the scan is the one that reads each byte" {
    const parts = [_][]const u8{
        "\n",         "\n",          "\n{\"role\":\"tool\",\"content\":\"", "\"}\n",                                 " ",                                        "=",                                                            "\\n",
        "AKIA",       "ASIA",        "IOSFODNN7EXAMPLE",                    "AKIA" ++ "IOSFODNN7EXAMPLE",            "sk-",                                      "task-",                                                        "aB3dE6gH9jK2mN5pQ8sT1vW4xY7z",
        "ghp_",       "xoxb-",       "eyJhbGciOiJIUzI1NiJ9.",               "eyJzdWIiOiIxMjM0NTYifQ.",               "sig-_n4ture",                              "hf_",                                                          "npm_config",
        "aws_secret", "_access_key", "SecretAccessKey\": \"",               "AWS_SECRET_ACCESS_KEY=",                "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "\r",                                                           "\x1b[32m",
        "\\u001b[0m", "\x1b[2K",     "^[[1m",                               "-----BEGIN RSA " ++ "PRIVATE KEY-----", "-----END RSA PRIVATE KEY-----",            "MIIEowIBAAKCAQEAvYRwq1XzYyJ0m5n3J8qkR0a2b4c6d8e0f2g4h6i8j0k2", "secret",
        "glpat-",     "sk_live_",    "AIza",
        "é",
        "_",          "-",           "x",
    };
    var prng = std.Random.DefaultPrng.init(3);
    var b: [4096]u8 = undefined;
    var c: [4096]u8 = undefined;
    var found: usize = 0;
    for (0..60_000) |_| {
        var n: usize = 0;
        for (0..prng.random().uintLessThan(usize, 24)) |_| {
            const x = parts[prng.random().uintLessThan(usize, parts.len)];
            @memcpy(b[n..][0..x.len], x);
            n += x.len;
        }
        @memcpy(c[0..n], b[0..n]);
        const fast = scan(b[0..n]);
        const slow = scanPart(c[0..n], .{});
        try std.testing.expectEqualStrings(c[0..slow.len], b[0..fast.len]);
        try std.testing.expectEqual(slow.hits, fast.hits);
        try std.testing.expectEqual(slow.kinds, fast.kinds);
        found += fast.hits;
    }
    try std.testing.expect(found > 1000);
}

test "mayHoldSecret: every way a credential or a color code starts is seen, wherever it is in the line" {
    var b: [160]u8 = undefined;
    const name = "_ACCESS_KEY";
    for (heads ++ escs) |h| for (0..40) |at| {
        @memset(&b, ' ');
        @memcpy(b[at..][0..h.len], h);
        const rest = b[at + h.len ..];
        if (std.ascii.startsWithIgnoreCase(h, "aws_secret")) @memcpy(rest[0..name.len], name) else if (h[0] == 0x1b or h[0] == '\\' or h[0] == '^') rest[0] = '[' else @memset(rest[0..40], 'A');
        try std.testing.expect(mayHoldSecret(&b));
    };
    for ([_][]const u8{ "", "s", "task-list, disk-usage", "the secret access key", "sk-learn", "    const x = b[i + 1]; // ----- \\n" }) |s| try std.testing.expect(!mayHoldSecret(s));
}

test "each shape is replaced; the text around it is kept" {
    try expectScan("AWS_ACCESS_KEY_ID=" ++ aws_id ++ "\n", "AWS_ACCESS_KEY_ID=[REDACTED]\n", 1);
    try expectScan("token: " ++ ghp ++ " ok", "token: [REDACTED] ok", 1);
    try expectScan("\"" ++ sk ++ "\"", "\"[REDACTED]\"", 1);
    try expectScan(slk, "[REDACTED]", 1);
    try expectScan("Bearer " ++ jw ++ ".", "Bearer [REDACTED].", 1);
    try expectScan("key:\n" ++ pem_key ++ "\nafter", "key:\n[REDACTED]\nafter", 1);
    try expectScan(aws_id ++ " " ++ ghp, "[REDACTED] [REDACTED]", 2);
}

const stripe = "sk" ++ "_live_" ++ "51HqZ8kL2mN4pR6sT8vW0xY2zA4bC6";
const google = "AI" ++ "za" ++ "SyD4kL2mN4pR6sT8vW0xY2zA4bC6eG8hJ0k";
const gitlab = "gl" ++ "pat-" ++ "x7Kq2LmN4pR6sT8vW0yZ";
const hf = "hf" ++ "_" ++ "QzKpLmNbVcXzAsDfGhJkLqWeRtYuIoPaSd";
const npm = "np" ++ "m_" ++ "Q7d9KfL2mN4pR6sT8vW0xY2zA4bC6eG8hJ0k";
const aws_secret = "wJalrXUtnFEMI" ++ "/K7MDENG/" ++ "bPxRfiCY" ++ "EXAMPLEKEY";

test "a key right after a color code; the code stays" {
    const all = [_][]const u8{ ghp, sk, slk, jw, aws_id, stripe, google, gitlab, hf, npm };
    // plain and 256 colors, what grep --color prints, and the codes as JSON text (a resumed session)
    const codes = [_][]const u8{
        "\x1b[32m", "\x1b[m",   "\x1b[38;5;208m", "\x1b[01;31m\x1b[K", "\\u001b[1;32m",                             "\\u001B[0m",
        // as scripts write it, and bold with a 24-bit color for text and ground (the longest in use)
        "\\x1b[1m", "\\x1B[1m", "\\033[1m",       "\\e[1m",            "\x1b[1;38;2;255;255;255;48;2;255;255;255m",
    };
    inline for (all) |k| inline for (codes) |c| try expectScan("key: " ++ c ++ k ++ "\x1b[0m end", "key: " ++ c ++ "[REDACTED]\x1b[0m end", 1);
    try expectScan(ghp ++ "\x1b[0m\x1b[32m" ++ gitlab, "[REDACTED]\x1b[0m\x1b[32m[REDACTED]", 2);
    // an AWS secret key: its name in color, its value, and both as `jq -C` prints them
    try expectScan("\x1b[32mMY_AWS_SECRET_ACCESS_KEY\x1b[0m=" ++ aws_secret, "\x1b[32mMY_AWS_SECRET_ACCESS_KEY\x1b[0m=[REDACTED]", 1);
    try expectScan("aws_secret_access_key=\x1b[32m" ++ aws_secret, "aws_secret_access_key=\x1b[32m[REDACTED]", 1);
    try expectScan("\x1b[34;1m\"SecretAccessKey\"\x1b[0m\x1b[1;39m:\x1b[0m \x1b[0;32m\"" ++ aws_secret ++ "\"", "\x1b[34;1m\"SecretAccessKey\"\x1b[0m\x1b[1;39m:\x1b[0m \x1b[0;32m\"[REDACTED]\"", 1);
    // no color code: an index or a word before the shape still makes it part of that word
    const same = [_][]const u8{ "a[32m" ++ ghp, "x[0]m" ++ ghp, "item" ++ ghp, "u001b[32m" ++ ghp, "32m" ++ ghp };
    inline for (same) |x| try expectScan(x, x, 0);
}

const grep_on = "\x1b[01;31m\x1b[K"; // what grep --color=always puts around a match
const grep_off = "\x1b[m\x1b[K";

test "a color code inside a key goes with it; the codes around the key stay" {
    const all = [_][]const u8{ ghp, sk, slk, jw, aws_id, stripe, google, gitlab, hf, npm };
    var b: [256]u8 = undefined;
    for (all) |k| for (1..k.len) |cut| {
        // the start of the key matched, then its end, as grep prints it and as JSON text has it
        try expectScan(try std.fmt.bufPrint(&b, "k=" ++ grep_on ++ "{s}" ++ grep_off ++ "{s} end", .{ k[0..cut], k[cut..] }), "k=" ++ grep_on ++ "[REDACTED] end", 1);
        try expectScan(try std.fmt.bufPrint(&b, "k={s}\\u001b[1m{s}\\u001b[0m end", .{ k[0..cut], k[cut..] }), "k=[REDACTED]\\u001b[0m end", 1);
        try expectScan(try std.fmt.bufPrint(&b, "k={s}\x1b(B\x1b[m{s}\x1b(B\x1b[m", .{ k[0..cut], k[cut..] }), "k=[REDACTED]\x1b(B\x1b[m", 1); // tput sgr0
    };
    // both eyJ of a JWT matched
    try expectScan(grep_on ++ "eyJ" ++ grep_off ++ jw[3..21] ++ grep_on ++ "eyJ" ++ grep_off ++ jw[24..], grep_on ++ "[REDACTED]", 1);
    // two keys with nothing but codes between them: neither hides the other
    inline for (all) |x| inline for (all) |y| {
        const n = try std.fmt.bufPrint(&b, "{s}\x1b[0m\x1b[32m{s}", .{ x, y });
        const r = scan(n);
        try t.expect(std.mem.startsWith(u8, n[0..r.len], marker));
        try t.expect(std.mem.indexOf(u8, n[0..r.len], y[y.len - 6 ..]) == null and std.mem.indexOf(u8, n[0..r.len], x[x.len - 6 ..]) == null);
    };
    try expectScan(gitlab ++ "\x1b[0m" ++ pem_key ++ "\x1b[0m" ++ sk ++ "\x1b[0maws_secret_access_key=" ++ aws_secret, "[REDACTED]\x1b[0m[REDACTED]\x1b[0m[REDACTED]\x1b[0maws_secret_access_key=[REDACTED]", 4);
    // a cursor move is no color: what follows it is somewhere else on the screen
    try expectScan(ghp ++ "\x1b[5Cword", "[REDACTED]\x1b[5Cword", 1);
}

test "a color code inside an AWS secret key's name or its value" {
    const name = "aws_secret_access_key";
    var b: [256]u8 = undefined;
    var w: [256]u8 = undefined;
    for (1..name.len) |cut| {
        const colored = try std.fmt.bufPrint(&w, "{s}" ++ grep_on ++ "{s}" ++ grep_off ++ " = [REDACTED]\n", .{ name[0..cut], name[cut..] });
        try expectScan(try std.fmt.bufPrint(&b, "{s}" ++ grep_on ++ "{s}" ++ grep_off ++ " = " ++ aws_secret ++ "\n", .{ name[0..cut], name[cut..] }), colored, 1);
    }
    try expectScan(name ++ "=" ++ aws_secret[0..9] ++ grep_on ++ aws_secret[9..] ++ grep_off, name ++ "=[REDACTED]" ++ grep_off, 1);
    try expectScan(aws_id ++ "," ++ aws_secret[0..9] ++ grep_on ++ aws_secret[9..] ++ grep_off ++ "\n", "[REDACTED],[REDACTED]" ++ grep_off ++ "\n", 2);
    // a name that only starts like it, colored; forty bytes that only codes put together
    const same = [_][]const u8{
        "aws_secret_" ++ grep_on ++ "access" ++ grep_off ++ "_keys = " ++ aws_secret,
        "aws_secret_access_key: " ++ aws_secret[0..20] ++ "\x1b[0m" ++ aws_secret[20..] ++ "\x1b[32mAndMore",
    };
    for (same) |x| try expectScan(x, x, 0);
}

test "a private key printed in color, whole or cut off" {
    var b: [1024]u8 = undefined;
    // a code on each line, as bat and ls-like tools print it
    var w = std.Io.Writer.fixed(&b);
    var lines = std.mem.splitScalar(u8, pem_key, '\n');
    while (lines.next()) |l| try w.print("\x1b[38;5;231m{s}\x1b[0m\n", .{l});
    try expectScan(w.buffered(), "\x1b[38;5;231m[REDACTED]\x1b[0m\n", 1);
    const end = std.mem.indexOf(u8, w.buffered(), "-----END").?;
    try expectScan(b[0 .. end - "\x1b[0m\n\x1b[38;5;231m".len], "\x1b[38;5;231m[REDACTED]", 1);
    // grep --color -A3 BEGIN
    try expectScan("-----" ++ grep_on ++ "BEGIN" ++ grep_off ++ pem_key["-----BEGIN".len..] ++ "\nafter", "[REDACTED]\nafter", 1);
    // grep --color eyJ: a code before what a JWT starts with, in the key's own base64
    try expectScan("-----BEGIN RSA " ++ "PRIVATE KEY-----\nMIIEowIBAAKCAQEA" ++ grep_on ++ "eyJ" ++ grep_off ++ "q7Bzq7Bzq7Bz\nq7Bz\n-----END RSA " ++ "PRIVATE KEY-----", "[REDACTED]", 1);
    // codes are no key bytes: a header with next to nothing after it stays
    const mention = "-----BEGIN RSA " ++ "PRIVATE KEY-----\x1b[38;5;231m\x1b[38;5;231m\x1b[38;5;231m\x1b[38;5;231m\nMIIE";
    try expectScan(mention, mention, 0);
    // one cut off, then a key of another kind: the key is found, its color code too
    const part = "-----BEGIN RSA " ++ "PRIVATE KEY-----\nMIIEowIBAAKCAQEAq7Bzq7Bzq7Bzq7Bzq7Bz\n";
    try expectScan(part ++ ghp ++ ".", "[REDACTED]\n[REDACTED].", 2);
    try expectScan(part ++ jw ++ " " ++ part ++ google ++ ";", "[REDACTED]\n[REDACTED] [REDACTED];", 3);
    try expectScan(part ++ pem_key ++ ".", "[REDACTED]\n[REDACTED].", 2);
    try expectScan(part ++ "\\u001b[32m" ++ ghp ++ ".", "[REDACTED]\n\\u001b[32m[REDACTED].", 2);
}

/// `fmt` for each line of a private key, with its number; the result in `b`.
fn eachLine(b: []u8, key: []const u8, comptime fmt: []const u8) ![]u8 {
    var w = std.Io.Writer.fixed(b);
    var lines = std.mem.splitScalar(u8, key, '\n');
    var n: usize = 8; // over 10 on the way: the numbers get wider
    while (lines.next()) |l| : (n += 1) try w.print(fmt, .{ n, l });
    return w.buffered();
}
const long_key = "-----BEGIN RSA " ++ "PRIVATE KEY-----\n" ++ ("MIIEowIBAAKCAQEAq7Bz/9f+aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5AbC7d\n" ** 5) ++ "5rS7tU9vQ==\n-----END RSA " ++ "PRIVATE KEY-----";

test "a private key with something before each line: numbers, a path, a diff's marks, indentation" {
    var b: [1024]u8 = undefined;
    inline for (.{
        "{d:>6}\t{s}\n", // cat -n, nl
        "{d}:{s}\n", // grep -n, rg -n
        "conf/server-2.pem:{d}:{s}\n", // grep -rn
        "\x1b[35mkey.pem\x1b[m\x1b[36m:\x1b[m\x1b[32m{d}\x1b[m\x1b[36m:\x1b[m{s}\n",
        "{d:>4} | {s}\n",
        "web-1  | 2026-12-22T10:00:{d}Z {s}\n", // a container's log
        "{d:>6}\\t{s}\\n", // cat -n as JSON text (a resumed session)
    }) |fmt| for ([_][]const u8{ pem_key, long_key }) |key| {
        const s = try eachLine(&b, key, fmt);
        const from = std.mem.indexOf(u8, s, "-----BEGIN").?;
        const last = std.mem.lastIndexOf(u8, s, "-----").? + 5;
        const want = try std.fmt.allocPrint(t.allocator, "{s}[REDACTED]{s}", .{ s[0..from], s[last..] });
        defer t.allocator.free(want);
        try expectScan(s, want, 1);
    };
    inline for (.{ "+", "-", " ", "    ", "> ", "# ", " * ", "// ", "\t" }) |mark| for ([_][]const u8{ pem_key, long_key }) |key| {
        var w = std.Io.Writer.fixed(&b);
        var lines = std.mem.splitScalar(u8, key, '\n');
        while (lines.next()) |l| try w.print(mark ++ "{s}\n", .{l});
        try expectScan(w.buffered(), mark ++ "[REDACTED]\n", 1);
    };
    // the key in a diff changed, its first and last line did not
    try expectScan(" -----BEGIN RSA " ++ "PRIVATE KEY-----\n-MIIEowIBAAKCAQEAq7Bz\n+MIIEowIBAAKCAQEAr8Cz\n -----END RSA " ++ "PRIVATE KEY-----\n", " [REDACTED]\n", 1);
    // grep -A: the matched line has :, the others -; a value in quotes, its other lines without the name
    try expectScan("a.pem:1:-----BEGIN RSA " ++ "PRIVATE KEY-----\na.pem-2-MIIEowIBAAKCAQEAq7Bz\na.pem-3-MIIEowIBAAKCAQEAr8Cz\n", "a.pem:1:[REDACTED]\n", 1);
    try expectScan("     3\tKEY=\"-----BEGIN RSA " ++ "PRIVATE KEY-----\n     4\tMIIEowIBAAKCAQEAq7Bz\n     5\t-----END RSA " ++ "PRIVATE KEY-----\"\n     6\tA=1\n", "     3\tKEY=\"[REDACTED]\"\n     6\tA=1\n", 1);
    try expectScan("{\"content\":\"     1\\t-----BEGIN RSA " ++ "PRIVATE KEY-----\\n     2\\tMIIEowIBAAKCAQEAq7Bz\\n     3\\t-----END RSA " ++ "PRIVATE KEY-----\\n\"}", "{\"content\":\"     1\\t[REDACTED]\\n\"}", 1);
    // indented YAML; the END line cut off
    try expectScan("tls:\n  key: |\n    -----BEGIN RSA " ++ "PRIVATE KEY-----\n    MIIEowIBAAKCAQEAq7Bz\n    MIIEowIBAAKCAQEAr8Cz\n  port: 80\n", "tls:\n  key: |\n    [REDACTED]\n  port: 80\n", 1);
}

test "the end of a private key whose BEGIN is not in view" {
    const line = "MIIEowIBAAKCAQEAq7Bz/9f+aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5AbC7d\n";
    const end = "-----END RSA " ++ "PRIVATE KEY-----";
    try expectScan("tail:\n" ++ line ++ line ++ "5rS7tU9v==\n" ++ end ++ "\nnext", "tail:\n[REDACTED]\nnext", 1);
    try expectScan("k.pem:26:" ++ line ++ "k.pem:27:5rS7tU9v==\nk.pem:28:" ++ end ++ "\n", "k.pem:26:[REDACTED]\n", 1);
    // coming in: held back until it is clear
    try t.expectEqual(@as(usize, 6), settled("tail:\n" ++ line ++ line));
    try t.expectEqual(@as(usize, 6), settled("tail:\n" ++ line ++ line ++ "5rS7tU9v==\n-----EN"));
    // a certificate's end, an END line alone, and base64 that no END line follows
    const same = [_][]const u8{
        line ++ "-----END CERTIFICATE-----\n",
        line ++ "-----END PUBLIC KEY-----\n",
        "the last line is\n" ++ end ++ "\n",
        "ends with:\nabc\n" ++ end ++ "\n",
        line ++ line ++ "done\n",
    };
    for (same) |s| try expectScan(s, s, 0);
}

test "text after a header that is only mentioned stays, with something before each line too" {
    const h = "-----BEGIN RSA " ++ "PRIVATE KEY-----";
    const same = [_][]const u8{
        "a.py:12:" ++ h ++ "\nsrc/components/authentication/providers/keys.ts:3:" ++ h ++ "\n",
        "# " ++ h ++ "\n# This is how the file starts, internationalization aside\n",
        "  1\t" ++ h ++ "\n  2\tsrc/components/authentication/providers/keys.ts\n  3\t\n",
        "+markers = [\"" ++ h ++ "\",\n+  \"internationalizationinternationalization\"]\n",
        h ++ "\n+-----BEGIN CERTIFICATE-----\n+MIIBowIBAAKCAQEAq7BzMIIEowIBAAKCAQEAq7Bz\n+-----END CERTIFICATE-----\n",
    };
    for (same) |s| try expectScan(s, s, 0);
}

test "settled and edge: a key or a private key in color is held back whole, wherever it stops" {
    const all = [_][]const u8{ ghp, sk, slk, jw, aws_id, stripe, google, gitlab, hf, npm };
    var b: [1024]u8 = undefined;
    for (all) |k| for (1..k.len) |cut| {
        const s = try std.fmt.bufPrint(&b, "k: {s}" ++ grep_on ++ "{s}" ++ grep_off, .{ k[0..cut], k[cut..] });
        for (4..s.len + 1) |n| {
            try t.expectEqual(@as(usize, 3), settled(s[0..n]));
            try t.expectEqual(n - 3, edge(s[0..n]));
        }
    };
    var w = std.Io.Writer.fixed(&b);
    var lines = std.mem.splitScalar(u8, pem_key, '\n');
    while (lines.next()) |l| try w.print("\x1b[32m{s}\x1b[0m\n", .{l});
    const s = w.buffered();
    for (std.mem.indexOf(u8, s, "\n").?..std.mem.indexOf(u8, s, "-----END").?) |n| try t.expectEqual(@as(usize, 5), settled(s[0..n]));
    try t.expectEqual("\x1b[32m\x1b[0m\n".len + marker.len, settled(s));
}

test "a scan takes time in line with its input, whatever is in it" {
    const parts = [_][]const u8{
        "sk-", "eyJ-", "eyJabcdefgh.", "xoxb-", "gl" ++ "pat-", "AIza-", "a\x1b[m", "\x1b[m", "sk-\x1b[m", "\\e[1", "y\x1b[1m", "-----BEGIN " ++ "PRIVATE KEY-----\n", "-\x1b[m", "-", "-----BEGIN ",
    };
    var b: [1 << 18]u8 = undefined;
    for (parts) |p| {
        const small = scanTimes(b[0 .. b.len / 8], p);
        const all = scanTimes(&b, p);
        errdefer std.debug.print("\n\"{f}\": {any} ns, {any} ns for 8 times the text\n", .{ std.zig.fmtString(p), small, all });
        const slack = 20 * std.time.ns_per_ms;
        for (small, all) |x, y| {
            try t.expect(y < 2 * std.time.ns_per_s); // some 20 ms; minutes when each start reads on to the end
            try t.expect(y < 24 * x + slack); // 8 times as long; 64 times when it does
        }
        try t.expect(all[1] < 8 * all[0] + slack); // some 3 times a plain scan
    }
}
/// What `scan` takes, and what is asked of a text cut short; the shorter of two runs, as another process may hold one up.
fn scanTimes(b: []u8, p: []const u8) [2]u64 {
    const fake = @import("fake.zig");
    var best: [2]u64 = @splat(std.math.maxInt(u64));
    for (0..2) |_| for (&best, 0..) |*x, part| {
        for (b, 0..) |*c, i| c.* = p[i % p.len];
        const t0 = fake.cpuNs();
        if (part == 0) {
            _ = scan(b);
        } else {
            _ = edge(b);
            _ = lead(b);
            _ = scanPart(b, .{ .open = true });
        }
        x.* = @min(x.*, fake.cpuNs() - t0);
    };
    return best;
}

test "Stripe, Google, GitLab, Hugging Face and npm keys" {
    try expectScan("STRIPE=" ++ stripe ++ " GOOGLE=" ++ google, "STRIPE=[REDACTED] GOOGLE=[REDACTED]", 2);
    try expectScan("r" ++ stripe[1..] ++ "\n" ++ gitlab ++ "\n" ++ hf ++ "\n" ++ npm, "[REDACTED]\n[REDACTED]\n[REDACTED]\n[REDACTED]", 4);
    var nb: [128]u8 = undefined;
    try t.expectEqualStrings("API key, access token", names(0b1001000, &nb));
    const same = [_][]const u8{ "hf_hub_download huggingface_hub npm_config_cache_folder_for_this_project_build", "sk_live_short AIzaShort glpat-x" };
    for (same) |x| try expectScan(x, x, 0);
}

test "an AWS secret key: after its name, or after a key id" {
    try expectScan("aws_secret_access_key = " ++ aws_secret ++ "\n", "aws_secret_access_key = [REDACTED]\n", 1);
    try expectScan("export AWS_SECRET_ACCESS_KEY=" ++ aws_secret, "export AWS_SECRET_ACCESS_KEY=[REDACTED]", 1);
    try expectScan("{\"SecretAccessKey\": \"" ++ aws_secret ++ "\"}", "{\"SecretAccessKey\": \"[REDACTED]\"}", 1);
    try expectScan("MY_AWS_SECRET_ACCESS_KEY=" ++ aws_secret, "MY_AWS_SECRET_ACCESS_KEY=[REDACTED]", 1);
    try expectScan("TF_VAR_aws_secret_access_key: " ++ aws_secret, "TF_VAR_aws_secret_access_key: [REDACTED]", 1);
    try expectScan("user," ++ aws_id ++ "," ++ aws_secret ++ "\n", "user,[REDACTED],[REDACTED]\n", 2);
    try expectScan(aws_id ++ "\n" ++ aws_secret ++ ".", "[REDACTED]\n[REDACTED].", 2);
    // 40 bytes of base64 alone, a hex digest beside a key id, a name with no value: kept
    const same = [_][]const u8{
        aws_secret ++ " alone",
        aws_id[0..19] ++ " " ++ aws_secret,
        "aws_secret_access_key = (unset) secret_access_key",
    };
    for (same) |x| try expectScan(x, x, 0);
    // after a key id, the tail of a longer base64 run or a path is not a secret key
    try expectScan(aws_id ++ " x/" ++ aws_secret ++ " a+" ++ aws_secret ++ " =" ++ aws_secret, "[REDACTED] x/" ++ aws_secret ++ " a+" ++ aws_secret ++ " =" ++ aws_secret, 1);
    try expectScan(aws_id ++ " 9f86d081884c7d659a2feaa0c55ad015a3bf4f1b", "[REDACTED] 9f86d081884c7d659a2feaa0c55ad015a3bf4f1b", 1);
}

test "edge: the key bytes at a cut" {
    try t.expectEqual(@as(usize, 0), edge("done\n"));
}

test "lead: the rest of a key, or of a color code, after a cut" {
    const s = "x" ++ grep_on ++ "eyJ" ++ grep_off ++ jw[3..21] ++ grep_on ++ "eyJ" ++ grep_off ++ jw[24..];
    for (1..s.len) |n| try t.expectEqual(s.len - n, lead(s[n..])); // and no more than that:
    try t.expectEqual(@as(usize, 0), lead(" it goes on"));
    try t.expectEqual(@as(usize, 0), lead("[a, b]"));
    try t.expectEqual(@as(usize, 0), lead(": 12;"));
    inline for ([_][]const u8{ "[32m", "1;32m", ";32m", "u001b[32m", "33[m", "(B" }) |c| try t.expectEqual(c.len, lead(c ++ " it goes on"));
}

test "settled: half a key at the end, and a private key with no END yet, are held back" {
    try t.expectEqual(@as(usize, 8), settled("output: " ++ ghp[0..12]));
    try t.expectEqual(@as(usize, 5), settled("done\n"));
    const end = std.mem.indexOf(u8, pem_key, "-----END").?;
    for (std.mem.indexOf(u8, pem_key, "\n").?..end) |k| try t.expectEqual(@as(usize, 5), settled(("key:\n" ++ pem_key)[0 .. 5 + k]));
    try t.expectEqual(marker.len + 1, settled(pem_key ++ "\nafter"));
    const prose = "-----BEGIN RSA " ++ "PRIVATE KEY-----\nis how it starts\n";
    try t.expectEqual(prose.len, settled(prose));
    // a cut at the last line would leave too little of the key to know it
    const h = "-----BEGIN RSA " ++ "PRIVATE KEY-----\n";
    try t.expectEqual(@as(usize, 0), settled(h ++ "MIIEowIBAAKCAQEAq7Bz\nq7BzW1xY3z5AaB3d."));
    try t.expectEqual(@as(usize, 0), settled("     1\t" ++ h ++ "     2\tMIIEowIBAAKCAQEA\n   ") - 7);
    // JSON text with CRLF and a header line: only the plain walk reads on
    try t.expectEqual(@as(usize, 9), settled("{\"key\": \"" ++ h[0 .. h.len - 1] ++ "\\r\\nX: 4\\r\\nMIIEowIBAAKCAQEA\\r\\n"));
}

test "what is sure of a text cut anywhere is how the scan of the whole starts" {
    const l = "MIIEowIBAAKCAQEAq7Bz/9f+aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5AbC7d";
    const h = "-----BEGIN RSA " ++ "PRIVATE KEY-----";
    const e = "-----END RSA " ++ "PRIVATE KEY-----";
    const parts = [_][]const u8{
        ghp,        sk,         jw,          aws_id,                   aws_secret,   slk,                      h,                         h,                 e,                            e,
        l,          l,          l ++ "\n",   l ++ "\n",                l[0..20],     "\n",                     "\n",                      "\n",              "\\n",                        "\r\n",
        "\x1b[32m", grep_on,    grep_off,    "\x1b[20G",               "\\u001b[1m", "aws_secret_access_key=", "\"SecretAccessKey\": \"", " ",               ": ",                         ".",
        "-",        "_",        "/",         "+",                      "k.pem:12:",  "     7\t",               "word",                    "the end is here", "DEK-Info: AES-128-CBC,0A1B", "-----BEGIN CERTIFICATE-----",
        "\r",       "\\033[1m", "-----END ", "PRIVATE " ++ "KEY-----", gitlab,       "x.",
    };
    var rng = std.Random.DefaultPrng.init(43);
    const r = rng.random();
    var text: [1200]u8 = undefined;
    var whole: [1200]u8 = undefined;
    var part: [1200]u8 = undefined;
    for (0..400) |_| {
        var n: usize = 0;
        for (0..r.intRangeAtMost(usize, 1, 10)) |_| {
            const x = parts[r.uintLessThan(usize, parts.len)];
            @memcpy(text[n..][0..x.len], x);
            n += x.len;
        }
        @memcpy(whole[0..n], text[0..n]);
        const all = whole[0..scan(whole[0..n]).len];
        for (0..n + 1) |k| {
            @memcpy(part[0..k], text[0..k]);
            const s = scanPart(part[0..k], .{ .open = true });
            errdefer std.debug.print("\n{d} of: {s}\nwhole: {s}\npart: {s}\n", .{ k, text[0..n], all, part[0..s.sure] });
            try t.expect(std.mem.startsWith(u8, all, part[0..s.sure]));
        }
    }
}

test "a PEM block cut off before END runs to the end of the key body" {
    try expectScan("-----BEGIN RSA " ++ "PRIVATE KEY-----\nMIIEowIBAAKCAQEAq7Bz\nq7Bzq7Bzq7Bzq7Bzq7Bz", "[REDACTED]", 1);
    // in JSON text the closing quote ends it, so the line stays valid
    try expectScan("{\"c\":\"-----BEGIN RSA " ++ "PRIVATE KEY-----\\nMIIEowIBAAKCAQEAq7Bzq7Bzq7Bzq7Bz\"}", "{\"c\":\"[REDACTED]\"}", 1);
    // too short to be a key body: a header with a word after it
    try expectScan("-----BEGIN RSA " ++ "PRIVATE KEY-----\nMIIE", "-----BEGIN RSA " ++ "PRIVATE KEY-----\nMIIE", 0);
}

test "a private key goes as far as its plain text runs: escaped CRLF headers, a truncation mark, a short last line" {
    const b1 = "MIIEowIBAAKCAQEAq7Bz/9f+aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5AbC7d";
    const h = "-----BEGIN RSA " ++ "PRIVATE KEY-----";
    try expectScan("{\"key\": \"" ++ h ++ "\\r\\nProc-Type: 4,ENCRYPTED\\r\\nDEK-Info: AES-128-CBC,0A1B\\r\\n\\r\\n" ++ b1 ++ "\\r\\n" ++ b1 ++ "\\r\\n-----END RSA " ++ "PRIVATE KEY-----\\r\\n\"}", "{\"key\": \"[REDACTED]\\r\\n\"}", 1);
    try expectScan("key: \"" ++ h ++ "\n" ++ b1 ++ "...\"", "key: \"[REDACTED]...\"", 1);
    try expectScan(h ++ "\n" ++ b1 ++ "\n" ++ b1 ++ "\n" ++ b1 ++ "...", "[REDACTED]...", 1);
    try expectScan(h ++ "\n" ++ b1 ++ "\nXt3pZpMHdjePqWl6DFtK # note", "[REDACTED] # note", 1);
    // a second key cut off right after the first is still found
    try expectScan(h ++ "\n" ++ b1 ++ "\n" ++ h ++ "\n" ++ b1 ++ "\n", "[REDACTED]\n[REDACTED]\n", 2);
}

test "a header that is only mentioned is kept, and never reaches a later END" {
    const same = [_][]const u8{
        "the -----BEGIN EC " ++ "PRIVATE KEY----- line starts the file",
        "-----BEGIN RSA " ++ "PRIVATE KEY-----\nThis key was rotated, see the vault.\n-----BEGIN CERTIFICATE-----\nMIIB\n-----END CERTIFICATE-----",
        "{\"c\":\"-----BEGIN RSA " ++ "PRIVATE KEY-----\"}\n{\"c\":\"x -----END CERTIFICATE-----\"}",
    };
    for (same) |s| try expectScan(s, s, 0);
    try expectScan("-----BEGIN RSA " ++ "PRIVATE KEY-----\nProc-Type: 4,ENCRYPTED\nDEK-Info: AES-128-CBC,3F17F5316E2BAC89\n\nMIIEowIBAAKC\n-----END RSA " ++ "PRIVATE KEY-----\nnext", "[REDACTED]\nnext", 1);
}

test "JSON-escaped text (a resumed session): a key after \\n still starts a word" {
    try expectScan("\"AWS=x\\n" ++ aws_id ++ "\\n\"", "\"AWS=x\\n[REDACTED]\\n\"", 1);
}

test "a secret that is percent-encoded: whole and cut, also encoded twice" {
    const own = "ab/cd+pl%in~key=77";
    const twice = "ab/cd+plain~key=77";
    var out = Buf.init(4096);
    defer out.free();
    inline for (.{ "ab%2Fcd%2Bpl%25in~key%3D77", "ab%2fcd%2bpl%25in%7ekey%3d77", "ab%252Fcd%252Bplain~key%253D77", "%61b/cd+pl%in%7Ekey=77" }, .{ own, own, twice, own }) |text, key| {
        out.reset();
        addWithheld(&out, "GET /x?key=" ++ text ++ "&a=1, or " ++ text ++ ".", key, false);
        try t.expectEqualStrings("GET /x?key=[REDACTED]&a=1, or [REDACTED].", out.items());
        for (12..text.len) |n| {
            out.reset();
            addWithheld(&out, ("bad key " ++ text)[0 .. 8 + n], key, false);
            try t.expectEqualStrings("bad key [REDACTED]", out.items());
        }
    }
    const raw = "ab%25cd%2525ef=77";
    for (4..raw.len + 1) |n| {
        out.reset();
        addWithheld(&out, ("bad key " ++ raw)[0 .. 8 + n], raw, false);
        try t.expectEqualStrings("bad key [REDACTED]", out.items());
    }
    out.reset();
    addWithheld(&out, "abcd%2Fef7\\abcd\\/ef7\\ refused", "abcd/ef7\\", false);
    try t.expectEqualStrings("[REDACTED][REDACTED] refused", out.items());
    out.reset();
    addWithheld(&out, "100% of a%2Fb, ab%2Fce, 5%", own, false);
    try t.expectEqualStrings("100% of a%2Fb, ab%2Fce, 5%", out.items());
}

test "addSaid: a word of a program's error that may be a key is withheld, whatever its shape; words, paths and sites stay" {
    var out = Buf.init(4096);
    defer out.free();
    for ([_][2][]const u8{
        .{ "new key: q8Zt4Lw0Pn6Rv2Xs!", "new key: [REDACTED]!" },
        .{ "a=9f86d081884c7d659a2feaa0c55ad015&b", "[REDACTED]&b" },
        .{ "x nw52\\/ab%2Fcdefgh~ij, 1234567890123456", "x [REDACTED], [REDACTED]" },
        .{ "zQpLmNbVcXzAsDfGhJkLqWeRtYuIoPaSdFg", "[REDACTED]" },
        .{ "https://u:q8Zt4Lw0Pn6Rv2Xs@h/q8Zt4Lw0Pn6Rv2Xs", "https://u:[REDACTED]@[REDACTED]" },
        .{ "https://q8Zt4Lw0Pn6Rv2Xs@h/x 'https://q8Zt4Lw0Pn6Rv2Xs:x-oauth-basic@h/x'", "https://[REDACTED]@h/x 'https://[REDACTED]:x-oauth-basic@h/x'" },
        .{ "https://q8Zt4Lw0Pn6Rv2Xs@h", "https://[REDACTED]@h" },
        .{ "https://oauth2.googleapis.com/token: 403", "https://oauth2.googleapis.com/token: 403" },
        .{ "/home/u1/.config/gcloud/key.json: No such file", "/home/u1/.config/gcloud/key.json: No such file" },
        .{ "/opt/q8Zt4Lw0/x, ./scripts/get-token-v2.sh, ec2-203-0-113-25.compute-1.amazonaws.com", "/opt/q8Zt4Lw0/x, [REDACTED], [REDACTED]" },
        .{ "https://ec2-203-0-113-25.compute-1.amazonaws.com/get-token-v2.sh", "https://ec2-203-0-113-25.compute-1.amazonaws.com[REDACTED]" },
        .{ "gcloud.auth.print-access-token: invalid_grant (exit 1)\n", "gcloud.auth.print-access-token: invalid_grant (exit 1)\n" },
        .{ "", "" },
    }) |c| {
        out.reset();
        addSaid(&out, c[0]);
        try t.expectEqualStrings(c[1], out.items());
    }
}

test "look-alikes pass unchanged" {
    const same = [_][]const u8{
        "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
        "123e4567-e89b-12d3-a456-426614174000",
        "aGVsbG8gd29ybGQgdGhpcyBpcyBhIGJhc2U2NCB0ZXN0IGZpeHR1cmU=",
        "task-runner-configuration-for-the-whole-build disk-usage-report",
        "sk-learn-model-selection-and-cross-validation",
        "AKIA_IS_NOT_A_KEY AKIAshort -----BEGIN CERTIFICATE----- -----BEGIN PUBLIC KEY-----",
        "x" ++ aws_id, // inside a word
        "mask-" ++ "Q7d9KfL2mN4pR6sT8vW0xY2zA4bC6eG8hJ0k", // "sk-" inside a word
        "ghp_short gho_ xoxb-nodigitsatall eyJhbGciOi.notjwt",
        "",
    };
    for (same) |s| try expectScan(s, s, 0);
}

test "names lists the kinds found" {
    var nb: [128]u8 = undefined;
    try t.expectEqualStrings("private key, GitHub token", names(0b101, &nb));
}

test "a secret in a text that was cut: no part of it stays, by its bytes or by its shape" {
    const own = "plain/key+of=no~shape";
    var out = Buf.init(4096);
    defer out.free();
    for (4..own.len) |n| {
        out.reset();
        addWithheld(&out, ("bad key " ++ own)[0 .. 8 + n], own, false);
        try t.expectEqualStrings("bad key [REDACTED]", out.items());
    }
    for (1..ghp.len) |n| {
        out.reset();
        addWithheld(&out, ("bad key " ++ ghp)[0 .. 8 + n], "", true);
        try t.expect(std.mem.eql(u8, out.items(), "bad key ") or std.mem.eql(u8, out.items(), "bad key [REDACTED]"));
    }
    out.reset();
    addWithheld(&out, own ++ " and " ++ own ++ ", none left", own, false);
    try t.expectEqualStrings("[REDACTED] and [REDACTED], none left", out.items());
    out.reset();
    addWithheld(&out, "the pla", own, false);
    try t.expectEqualStrings("the pla", out.items());
}

test "a secret that JSON escapes: whole and cut, also escaped twice" {
    const own = "ab/cd+plain\\key\"77";
    var out = Buf.init(4096);
    defer out.free();
    inline for (.{ "ab\\/cd+plain\\\\key\\\"77", "ab\\u002fcd\\u002Bplain\\u005Ckey\\u002277", "\\u0061b\\\\/cd\\\\u002bplain\\\\\\\\key\\\\\\\"77", "ab/cd\\u002bplain\\\\key\\\"77" }) |text| {
        out.reset();
        addWithheld(&out, "bad key " ++ text ++ ", or " ++ text ++ ".", own, false);
        try t.expectEqualStrings("bad key [REDACTED], or [REDACTED].", out.items());
        for (18..text.len) |n| {
            out.reset();
            addWithheld(&out, ("bad key " ++ text)[0 .. 8 + n], own, false);
            try t.expectEqualStrings("bad key [REDACTED]", out.items());
        }
    }
    out.reset();
    addWithheld(&out, "a path ab\\/ce, a line\\nab and " ++ "\\" ** 40, own, false);
    try t.expectEqualStrings("a path ab\\/ce, a line\\nab and " ++ "\\" ** 40, out.items());
}

test "scanMarked: the marks of a prompt's record are read as what they stand for, and those around a key stay" {
    const slash = "\\u001f";
    const item = "\\u001c";
    for ([_][2][]const u8{
        .{ "aws_secret_access_key=" ++ aws_secret[0..13] ++ slash ++ aws_secret[14..21] ++ slash ++ aws_secret[22..] ++ "\\u001d", "aws_secret_access_key=[REDACTED]\\u001d" },
        .{ slash ++ ghp ++ "\\u001d " ++ "\\u001e" ++ slk, slash ++ "[REDACTED]\\u001d \\u001e[REDACTED]" },
        .{ item ++ ghp ++ "\\nb" ++ item, item ++ "[REDACTED]\\nb" ++ item },
        .{ ghp[0..8] ++ item ++ ghp[8..] ++ " b" ++ item, item ++ "[REDACTED] b" ++ item },
        .{ ghp[0..8] ++ item ++ ghp[8..20] ++ item ++ ghp[20..], "[REDACTED]" },
        .{ slash ++ "a \\\\u001f" ++ ghp, slash ++ "a \\\\u001f" ++ ghp },
        .{ "key " ++ ghp, "key [REDACTED]" },
    }) |c| {
        var b: [1024]u8 = undefined;
        @memcpy(b[0..c[0].len], c[0]);
        try t.expectEqualStrings(c[1], b[0..scanMarked(b[0..c[0].len])]);
    }
}

test "wholeMarkers: a cut never goes through a marker" {
    for (0..5) |n| try t.expectEqualStrings("abcde"[0..n], wholeMarkers("abcde[REDACTED]fg", n));
    for (5..15) |n| try t.expectEqualStrings("abcde", wholeMarkers("abcde[REDACTED]fg", n));
    try t.expectEqualStrings("abcde[REDACTED]", wholeMarkers("abcde[REDACTED]fg", 15));
    try t.expectEqualStrings("abcde[REDACTED]f", wholeMarkers("abcde[REDACTED]fg", 16));
    try t.expectEqualStrings("abcde[REDACTED]fg", wholeMarkers("abcde[REDACTED]fg", 17));
}

test "fuzz: scan and scanPart reach the replacing code and stay safe" {
    var prng = std.Random.DefaultPrng.init(0x0C0FFEE);
    const rnd = prng.random();
    const secrets = [_][]const u8{ stripe, google, gitlab, hf, npm, ghp, jw, pem_key, aws_id };
    var buf: [512]u8 = undefined;
    var cp: [512]u8 = undefined;
    var found: usize = 0;
    var shortened: usize = 0;
    var i: usize = 0;
    while (i < 30_000) : (i += 1) {
        var len: usize = undefined;
        if (rnd.boolean()) {
            const pre = rnd.intRangeAtMost(usize, 0, 48);
            rnd.bytes(buf[0..pre]);
            len = pre;
            buf[len] = ' ';
            len += 1;
            const sec = secrets[rnd.intRangeLessThan(usize, 0, secrets.len)];
            const take = @min(sec.len, buf.len - len - 1);
            @memcpy(buf[len..][0..take], sec[0..take]);
            len += take;
            buf[len] = '\n';
            len += 1;
            const post = @min(rnd.intRangeAtMost(usize, 0, 48), buf.len - len);
            rnd.bytes(buf[len..][0..post]);
            len += post;
        } else {
            len = rnd.intRangeAtMost(usize, 0, buf.len);
            rnd.bytes(buf[0..len]);
        }
        @memcpy(cp[0..len], buf[0..len]);
        const a = scan(cp[0..len]);
        try std.testing.expect(a.len <= len);
        try std.testing.expect(a.start <= a.len);
        found += a.hits;
        if (a.len < len) shortened +%= 1;
        @memcpy(cp[0..len], buf[0..len]);
        const from = rnd.intRangeAtMost(usize, 0, len);
        const b = scanPart(cp[0..len], .{ .open = rnd.boolean(), .from = from });
        try std.testing.expect(b.len <= len);
        try std.testing.expect(b.start <= b.len);
        try std.testing.expect(b.sure <= b.len);
        found += b.hits;
    }
    std.mem.doNotOptimizeAway(found);
    try std.testing.expect(i == 30_000);
    try std.testing.expect(found > 1000);
    try std.testing.expect(shortened > 500);
}
