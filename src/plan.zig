//! AWL_PLAN=on: a bash call may carry `then`, the commands the model already knows it will run
//! next, each with a guard on the result of the command before it (an exit code, default 0, and
//! optionally a text the output must contain). awl runs them in order after the call, through the
//! same bash tool (approvals, sandbox, redaction, output caps), without asking the model again, and
//! stops at the first step whose guard does not hold: the model decides from there. Their results
//! come back with the call's own, and the plan is left out of the arguments that go back in the
//! history (the results name each command), so it costs its tokens once.
//!
//! After HarnessMinusMinus (Jiang, Xu, Gao and Zhao, arXiv 2610.32813, github.com/microsoft/
//! HarnessMinusMinus): guarded decision reuse (a stored action runs only when the receipt before it
//! passes its guard) and callback substitution (it runs through the native tool, and the model
//! request it replaces is not made). awl keeps the parts that need no training data: terminal steps
//! only, a linear chain (one eligible step at a time, so it commits without a selector request),
//! guards that read only the receipt, and at most 8 steps, as the paper's v6 policy does.
const std = @import("std");
const Buf = @import("buf.zig").Buf;
const jint = @import("jint.zig");
const Ran = @import("summary.zig").Ran;

/// AWL_PLAN (main.zig).
pub var on = false;
pub const max_steps = 8;

pub const Step = struct { command: []const u8, timeout: ?u32 = null, exit: u32 = 0, contains: ?[]const u8 = null };

pub const Parsed = union(enum) { none, bad: []const u8, steps: []const Step };

/// The bash tool's `then` property, spliced into its schema when AWL_PLAN=on (tools.schema).
pub const schema_then =
    \\,"then":{"type":"array","description":"commands to run after this one without another reply from you, in order: each runs only if the command before it exited with exit (default 0) and, with contains, printed that text; the first that does not stops the rest and you decide from its result. Only commands whose every word you know now; steps cannot ask for the network. At most 8; their results come back with this one's.","items":{"type":"object","properties":{"command":{"type":"string"},"timeout":{"type":"integer","description":"seconds"},"exit":{"type":"integer"},"contains":{"type":"string"}},"required":["command"]}}
;

/// One step as the model wrote it: an object of command, timeout, exit and contains (any other key is
/// refused, since a misnamed guard would let the step run unguarded), or a bare command string.
const Raw = struct {
    command: []const u8 = "",
    timeout: ?u32 = null,
    exit: ?u32 = null,
    contains: ?[]const u8 = null,

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, o: std.json.ParseOptions) !Raw {
        var r = Raw{};
        switch (try source.peekNextTokenType()) {
            .string => {
                r.command = (try jint.Str.jsonParse(a, source, o)).v;
                return r;
            },
            .object_begin => _ = try source.next(),
            else => return error.UnexpectedToken,
        }
        while (true) {
            const key = switch (try source.nextAllocMax(a, .alloc_if_needed, o.max_value_len.?)) {
                inline .string, .allocated_string => |k| k,
                .object_end => return r,
                else => return error.UnexpectedToken,
            };
            const eq = std.mem.eql;
            const optional = eq(u8, key, "timeout") or eq(u8, key, "exit") or eq(u8, key, "contains");
            if (optional and try source.peekNextTokenType() == .null) { // an optional field sent as null
                _ = try source.next();
                continue;
            }
            if (eq(u8, key, "command")) {
                r.command = (try jint.Str.jsonParse(a, source, o)).v;
            } else if (eq(u8, key, "timeout")) {
                r.timeout = (try jint.Int(u32).jsonParse(a, source, o)).v;
            } else if (eq(u8, key, "exit")) {
                r.exit = (try jint.Int(u32).jsonParse(a, source, o)).v;
            } else if (eq(u8, key, "contains")) {
                r.contains = (try jint.Str.jsonParse(a, source, o)).v;
            } else {
                unknown(key);
                return error.UnknownField;
            }
        }
    }
};

/// `then` itself: a list, or the same list sent as a JSON string (local models do both).
const List = struct {
    items: []const Raw,

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, o: std.json.ParseOptions) !List {
        if (try source.peekNextTokenType() == .string) {
            const s = (try jint.Str.jsonParse(a, source, o)).v;
            return .{ .items = try std.json.parseFromSliceLeaky([]const Raw, a, s, o) };
        }
        return .{ .items = try std.json.innerParse([]const Raw, a, source, o) };
    }
};

var bad_b: [200]u8 = undefined;
var bad_n: usize = 0;

/// The refusal for an unknown step key, with the key shown safely (it is the model's bytes and goes on screen).
fn unknown(key: []const u8) void {
    const head = "a step has the key \"";
    const tail = "\", which steps do not take: their keys are command, timeout, exit and contains";
    const k = key[0..@min(key.len, bad_b.len - head.len - tail.len)];
    @memcpy(bad_b[0..head.len], head);
    for (k, 0..) |c, i| bad_b[head.len + i] = if (c < 0x20 or c >= 0x7f) '?' else c;
    @memcpy(bad_b[head.len + k.len ..][0..tail.len], tail);
    bad_n = head.len + k.len + tail.len;
}

/// The `then` steps of bash arguments `args` (aliases already applied: cmd is command).
pub fn parse(args: []const u8, a: std.mem.Allocator, into: *[max_steps]Step) Parsed {
    if (member(args, "then") == null) return .none;
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed };
    const p = std.json.parseFromSliceLeaky(struct { command: ?jint.Str = null, then: ?List = null }, a, args, opts) catch |e|
        return .{ .bad = if (e == error.UnknownField) bad_b[0..bad_n] else "then must be a list of {command, timeout, exit, contains}" };
    const then = (p.then orelse return .none).items; // null: a model that sends every optional parameter
    if (then.len == 0) return .none;
    if (then.len > max_steps) return .{ .bad = "then has more than 8 steps; put the rest in a later call" };
    const root = if (p.command) |c| std.mem.trim(u8, c.v, " \t\r\n") else "";
    for (then, 0..) |r, i| {
        const cmd = std.mem.trim(u8, r.command, " \t\r\n");
        if (cmd.len == 0) return .{ .bad = "a step's command is empty" };
        if (std.mem.eql(u8, cmd, root)) return .{ .bad = "a step repeats the command itself" };
        const contains = if (r.contains) |c| (if (c.len > 0) c else null) else null;
        into[i] = .{ .command = r.command, .timeout = r.timeout, .exit = r.exit orelse 0, .contains = contains };
    }
    return .{ .steps = into[0..then.len] };
}

/// A step's command as its result's header shows it: whole up to this many bytes. Longer, the header
/// shows its start, and the call keeps its `then` in the history so the model can still read it.
pub const header_max = 2000;

/// Why step `s` may not run after a command that ended as `ran` and printed `text`, added to `why`;
/// false (nothing added) when it may.
pub fn refused(s: Step, ran: Ran, text: []const u8, why: *Buf) bool {
    switch (ran) {
        .exited => |code| if (code != s.exit) {
            why.print("the command before it exited {d}, not {d}", .{ code, s.exit });
        } else if (s.contains) |want| {
            if (std.mem.indexOf(u8, text, want) != null) return false;
            why.print("the output before it does not contain \"{s}\"", .{want[0..@min(want.len, 200)]});
        } else return false,
        .timed_out => why.add("the command before it timed out"),
        .background => why.add("the command before it is still running in the background"),
        .interrupted => why.add("the command before it was interrupted"),
        .not_run => why.add("the command before it did not run"),
    }
    return true;
}

/// `args` without its top-level `then` member(s), in `out`; false (and `out` untouched) when it has none.
pub fn strip(args: []const u8, out: *Buf) bool {
    var span = member(args, "then") orelse return false;
    var cur = Buf.init(args.len + 1);
    defer cur.free();
    cur.add(args);
    while (true) {
        var next = Buf.init(cur.len + 1);
        next.add(cur.items()[0..span[0]]);
        next.add(cur.items()[span[1]..]);
        cur.free();
        cur = next;
        span = member(cur.items(), "then") orelse break;
    }
    out.reset();
    out.add(cur.items());
    return true;
}

fn ws(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// The end of the JSON value that starts at or after `i` in `s` (whitespace skipped); null if it does not end.
fn valueEnd(s: []const u8, from: usize) ?usize {
    var i = from;
    while (i < s.len and ws(s[i])) i += 1;
    if (i >= s.len) return null;
    var depth: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '"' => {
            i += 1;
            while (i < s.len and s[i] != '"') i += if (s[i] == '\\') 2 else 1;
            if (i >= s.len) return null;
            if (depth == 0) return i + 1;
        },
        '{', '[' => depth += 1,
        '}', ']' => {
            if (depth == 0) return i; // a scalar's end: the object's own bracket
            depth -= 1;
            if (depth == 0) return i + 1;
        },
        ',' => if (depth == 0) return i,
        else => if (depth == 0 and ws(s[i])) return i,
    };
    return if (depth == 0) i else null;
}

/// The bytes of top-level member `key` in JSON object text `s` (`"key": value`) with one comma
/// beside it, so that cutting them leaves a valid object; null when it has no such member.
pub fn member(s: []const u8, key: []const u8) ?[2]usize {
    var depth: usize = 0;
    var comma: ?usize = null; // the last comma between top-level members
    var i: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '{', '[' => depth += 1,
        '}', ']' => depth -|= 1,
        ',' => if (depth == 1) {
            comma = i;
        },
        '"' => {
            const st = i;
            i += 1;
            while (i < s.len and s[i] != '"') i += if (s[i] == '\\') 2 else 1;
            if (i >= s.len) return null;
            if (depth != 1) continue;
            var j = i + 1;
            while (j < s.len and ws(s[j])) j += 1;
            if (j >= s.len or s[j] != ':' or !std.mem.eql(u8, s[st + 1 .. i], key)) continue;
            const ve = valueEnd(s, j + 1) orelse return null;
            var k = ve;
            while (k < s.len and ws(s[k])) k += 1;
            if (k < s.len and s[k] == ',') return .{ st, k + 1 }; // members follow: its comma after it goes
            if (comma) |c| return .{ c, ve }; // the last member: the comma before it goes
            return .{ st, ve };
        },
        else => {},
    };
    return null;
}

test "member and strip: first, middle, last and only member, nested then untouched" {
    const t = std.testing;
    var o = Buf.init(4096);
    defer o.free();
    const cases = [_][2][]const u8{
        .{ "{\"then\":[{\"command\":\"b\"}],\"command\":\"a\"}", "{\"command\":\"a\"}" },
        .{ "{\"command\":\"a\", \"then\" : [{\"command\":\"b,}\"}] , \"timeout\":3}", "{\"command\":\"a\",  \"timeout\":3}" },
        .{ "{\"command\":\"a\",\"then\":[]}", "{\"command\":\"a\"}" },
        .{ "{\"then\":null}", "{}" },
        .{ "{\"command\":\"echo \\\"then\\\":1\",\"x\":{\"then\":1},\"then\":[{\"command\":\"b\"}]}", "{\"command\":\"echo \\\"then\\\":1\",\"x\":{\"then\":1}}" },
        .{ "{\"then\":[1],\"command\":\"a\",\"then\":[2]}", "{\"command\":\"a\"}" },
    };
    for (cases) |c| {
        try t.expect(strip(c[0], &o));
        try t.expectEqualStrings(c[1], o.items());
        try t.expect(try std.json.validate(t.allocator, o.items()));
    }
    o.reset();
    o.add("kept");
    try t.expect(!strip("{\"command\":\"a\",\"x\":{\"then\":1}}", &o));
    try t.expectEqualStrings("kept", o.items());
}

test "parse: steps, defaults, lenient numbers; bad shapes, too many, a repeated root" {
    const t = std.testing;
    var b: [1 << 16]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&b);
    const a = fba.allocator();
    var into: [max_steps]Step = undefined;
    try t.expect(parse("{\"command\":\"make\"}", a, &into) == .none);
    try t.expect(parse("{\"command\":\"make\",\"then\":[]}", a, &into) == .none);
    const p = parse("{\"command\":\"make\",\"then\":[{\"command\":\"make test\",\"timeout\":\"30\",\"contains\":\"PASS\"},{\"command\":\"grep -q x f\",\"exit\":1.0}]}", a, &into);
    try t.expectEqual(@as(usize, 2), p.steps.len);
    try t.expectEqualStrings("make test", p.steps[0].command);
    try t.expectEqual(@as(?u32, 30), p.steps[0].timeout);
    try t.expectEqual(@as(u32, 0), p.steps[0].exit);
    try t.expectEqualStrings("PASS", p.steps[0].contains.?);
    try t.expectEqual(@as(u32, 1), p.steps[1].exit);
    try t.expect(p.steps[1].contains == null);
    try t.expect(parse("{\"command\":\"make\",\"then\":\"make test\"}", a, &into) == .bad);
    try t.expect(parse("{\"command\":\"make\",\"then\":null}", a, &into) == .none);
    const nul = parse("{\"command\":\"make\",\"then\":[{\"command\":\"make test\",\"timeout\":null,\"exit\":null,\"contains\":null}]}", a, &into);
    try t.expect(nul.steps[0].timeout == null and nul.steps[0].exit == 0 and nul.steps[0].contains == null);
    const bare = parse("{\"command\":\"make\",\"then\":[\"make test\",{\"command\":\"make lint\",\"exit\":2}]}", a, &into);
    try t.expectEqualStrings("make test", bare.steps[0].command);
    try t.expectEqual(@as(u32, 2), bare.steps[1].exit);
    const text = parse("{\"command\":\"make\",\"then\":\"[{\\\"command\\\":\\\"make test\\\"}]\"}", a, &into);
    try t.expectEqualStrings("make test", text.steps[0].command);
    const k = parse("{\"command\":\"echo FAIL\",\"then\":[{\"command\":\"deploy\",\"if_contains\":\"PASS\"}]}", a, &into);
    try t.expectEqualStrings("a step has the key \"if_contains\", which steps do not take: their keys are command, timeout, exit and contains", k.bad);
    try t.expect(parse("{\"command\":\"a\",\"then\":[{\"command\":\"b\",\"\\u001b[2J\":1}]}", a, &into).bad[20] == '?');
    try t.expect(parse("{\"command\":\"make\",\"then\":[{\"timeout\":3}]}", a, &into) == .bad);
    try t.expect(parse("{\"command\":\"make\",\"then\":[{\"command\":\" \"}]}", a, &into) == .bad);
    try t.expect(parse("{\"command\":\"make\",\"then\":[{\"command\":\"make \"}]}", a, &into) == .bad);
    try t.expect(parse("{\"command\":\"a\",\"then\":[{\"command\":\"1\"},{\"command\":\"2\"},{\"command\":\"3\"},{\"command\":\"4\"},{\"command\":\"5\"},{\"command\":\"6\"},{\"command\":\"7\"},{\"command\":\"8\"},{\"command\":\"9\"}]}", a, &into) == .bad);
}

test "refused: exit code, contains, and every way the command before can end without one" {
    const t = std.testing;
    var b = Buf.init(4096);
    defer b.free();
    const s = Step{ .command = "x" };
    try t.expect(!refused(s, .{ .exited = 0 }, "", &b));
    try t.expect(refused(s, .{ .exited = 2 }, "", &b));
    try t.expectEqualStrings("the command before it exited 2, not 0", b.items());
    try t.expect(!refused(.{ .command = "x", .exit = 1 }, .{ .exited = 1 }, "", &b));
    const c = Step{ .command = "x", .contains = "PASS" };
    try t.expect(!refused(c, .{ .exited = 0 }, "3 tests PASS\n", &b));
    b.reset();
    try t.expect(refused(c, .{ .exited = 0 }, "FAIL", &b));
    try t.expectEqualStrings("the output before it does not contain \"PASS\"", b.items());
    for ([_]Ran{ .timed_out, .{ .background = 1 }, .interrupted, .not_run }) |r| try t.expect(refused(s, r, "", &b));
}
