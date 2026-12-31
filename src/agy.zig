//! The agy tool: Antigravity's own CLI, run unmodified as a subagent.
//!
//! awl's own loop talks to an OpenAI-compatible server, billed by that server. Work handed to agy
//! runs in agy, on the user's own Antigravity sign-in (a Gemini Enterprise seat's credits, for
//! example): awl never sees agy's credentials and never reaches Google's servers in agy's name.
//! Antigravity's terms allow calling agy as a tool or subagent from another harness through its
//! headless mode; they bar using its sign-in or entitlement from other software.
//!
//! Which agy: AWL_AGY (an absolute path, or off), else ~/.local/bin/agy (where agy's installer
//! puts it), /usr/local/bin/agy, /usr/bin/agy. Never PATH: the model's commands can write
//! folders that are often on it (a project's .venv/bin). agy runs outside awl's sandbox, as the
//! user, so a candidate the model's commands could write (the project, /tmp, AWL_SANDBOX_WRITE)
//! is skipped, and so is awl itself (it could once be installed as agy).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const redact = @import("redact.zig");
const sandbox = @import("sandbox.zig");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const Int = @import("jint.zig").Int;
const Str = @import("jint.zig").Str;

/// The agy to run, or "" for none (the tool is then not offered).
pub var path: [:0]const u8 = "";
var path_b: [4096]u8 = undefined;
/// Why no agy is used, for /agy ("" when none was found at all).
pub var why_not: []const u8 = "";
var why_b: [700]u8 = undefined;

/// A prompt goes to agy as one argument: Linux caps one at 128 KiB.
pub const max_prompt = 100 * 1024;
/// The exit status the tool reports for an agy that awl stopped at its time limit.
pub const timed_out: u32 = 124;

pub fn find() void {
    path = "";
    why_not = "";
    if (sys.getenv("AWL_AGY")) |v| {
        if (std.mem.eql(u8, v, "off")) {
            why_not = "AWL_AGY=off";
            return;
        }
        if (v.len == 0 or v[0] != '/') {
            skip("AWL_AGY must be an absolute path or off, not \"{s}\"", .{v});
            return;
        }
        if (!take(v) and why_not.len == 0) skip("AWL_AGY={s}: no such program", .{v});
        return;
    }
    const home = sys.getenv("HOME") orelse "";
    var hb: [600]u8 = undefined;
    const local = if (home.len > 0 and home[0] == '/') (std.fmt.bufPrint(&hb, "{s}/.local/bin/agy", .{home}) catch "") else "";
    for ([_][]const u8{ local, "/usr/local/bin/agy", "/usr/bin/agy" }) |c| {
        if (c.len > 0 and take(c)) return;
    }
}

fn skip(comptime f: []const u8, a: anytype) void {
    why_not = std.fmt.bufPrint(&why_b, f, a) catch "agy was skipped";
}

/// Use `p` if it is a program the model cannot have put there and is not awl.
fn take(p: []const u8) bool {
    var zb: [4096]u8 = undefined;
    const pz = sys.z(&zb, p);
    if (linux.errno(linux.access(pz, linux.X_OK)) != .SUCCESS) return false;
    var rb: [4096]u8 = undefined;
    const real = sandbox.resolve(p, &rb);
    var sb: [4096]u8 = undefined;
    const self_rc = linux.readlink("/proc/self/exe", &sb, sb.len);
    if (linux.errno(self_rc) == .SUCCESS and std.mem.eql(u8, sb[0..self_rc], real)) {
        skip("{s} is awl itself (installed as agy): install Antigravity's agy, or set AWL_AGY", .{p});
        return false;
    }
    // The link and what it points at: either one, swapped by a command, would run as the user.
    if (sandbox.enforce and (sandbox.writable(p) or sandbox.writable(real))) {
        skip("{s} is where the model's commands can write, and agy runs outside the sandbox: install it elsewhere", .{p});
        return false;
    }
    if (p.len >= path_b.len) return false;
    @memcpy(path_b[0..p.len], p);
    path_b[p.len] = 0;
    path = path_b[0..p.len :0];
    return true;
}

/// A conversation id as agy names one (letters, digits, - _ . :), so it cannot be a flag.
pub fn validConversation(c: []const u8) bool {
    if (c.len == 0 or c.len > 200 or c[0] == '-') return false;
    for (c) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == ':')) return false;
    return true;
}

/// A model name as agy takes one ("gemini-4-carbon-high"; letters, digits, - _ . : /), so it
/// cannot be a flag or carry a second argument.
pub fn validModel(m: []const u8) bool {
    if (m.len == 0 or m.len > 200 or !std.ascii.isAlphanumeric(m[0])) return false;
    for (m) |ch| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == ':' or ch == '/')) return false;
    return true;
}

/// The model set by /agy model for this session, when `session_set` ("" there: agy's own default,
/// /agy model none). Unset: AWL_AGY_MODEL, else agy's own.
var session_set = false;
var session_model: []const u8 = "";
var session_model_b: [200]u8 = undefined;

/// /agy model NAME: the model for calls that name none, until awl exits; "" is agy's own default
/// (no --model); null goes back to AWL_AGY_MODEL. False (nothing changed) for a name validModel refuses.
pub fn setModel(m: ?[]const u8) bool {
    const v = m orelse {
        session_set = false;
        session_model = "";
        return true;
    };
    if (v.len > 0 and !validModel(v)) return false;
    @memcpy(session_model_b[0..v.len], v);
    session_model = session_model_b[0..v.len];
    session_set = true;
    return true;
}

/// Whether the user set which models agy runs on: /agy model (none too), AWL_AGY_MODEL (set but empty is
/// agy's own default, what childEnv hands on for none) or AWL_AGY_MODELS. Unset: a call may name any.
pub fn modelsSet() bool {
    if (session_set or sys.getenv("AWL_AGY_MODEL") != null) return true;
    var it = listed();
    return it.next() != null;
}

/// AWL_AGY_MODELS: more models a call may name, separated by commas or spaces (a name can hold a colon).
fn listed() std.mem.TokenIterator(u8, .any) {
    return std.mem.tokenizeAny(u8, sys.getenv("AWL_AGY_MODELS") orelse "", ", \t\r\n");
}

/// A call may name `m`: the user set no model, or `m` is the one they set or in AWL_AGY_MODELS. An
/// AWL_AGY_MODEL that /agy model replaced no longer counts.
pub fn mayRun(m: []const u8) bool {
    if (!modelsSet() or std.mem.eql(u8, m, defaultModel().name)) return true;
    var it = listed();
    while (it.next()) |x| if (std.mem.eql(u8, m, x)) return true;
    return false;
}

/// The models a call may name under modelsSet, for the refusal and /agy.
pub fn addAllowed(out: *Buf) void {
    const d = defaultModel().name;
    out.add(if (d.len > 0) d else "agy's own default (no model)");
    var it = listed();
    while (it.next()) |x| if (!std.mem.eql(u8, x, d)) {
        out.add(", ");
        out.add(x);
    };
}

/// The model a call that names none runs on ("" for agy's own default), and where it came from.
pub fn defaultModel() struct { name: []const u8, from: []const u8 } {
    if (session_set) return .{ .name = session_model, .from = if (session_model.len > 0) "/agy model" else "agy's own default, by /agy model none" };
    if (sys.getenv("AWL_AGY_MODEL")) |m| if (m.len > 0) return .{ .name = m, .from = "AWL_AGY_MODEL" };
    return .{ .name = "", .from = "agy's own default" };
}

/// For an awl started from this one (a background agent): AWL_AGY_MODEL=the /agy model one, in
/// `b`, so it runs agy as this session does; null when /agy model set none.
pub fn childEnv(b: []u8) ?[:0]const u8 {
    if (!session_set) return null;
    return std.fmt.bufPrintZ(b, "AWL_AGY_MODEL={s}", .{session_model}) catch null;
}

/// agy's argv for one call, the strings in `a`: headless, its JSON result on stdout, its terminal
/// sandbox on. awl's plan mode is agy's (it only reads); otherwise agy may edit files and asks
/// nobody about commands (headless agy declines what its settings do not allow). agy's auto mode
/// is not offered to business and enterprise accounts, so it is never asked for. `model` is the
/// call's own (null or "": defaultModel's); one validModel or mayRun refuses is error.BadModel.
pub fn argv(a: std.mem.Allocator, prompt: []const u8, conversation: ?[]const u8, model: ?[]const u8, plan: bool) ![*:null]const ?[*:0]const u8 {
    const own: []const u8 = model orelse "";
    if (own.len > 0 and (!validModel(own) or !mayRun(own))) return error.BadModel;
    var l: [12]?[*:0]const u8 = undefined;
    var n: usize = 0;
    // A prompt that starts with "-" could read as one of agy's flags: a space in front keeps it text.
    const p = if (prompt.len > 0 and prompt[0] == '-') try std.mem.concat(a, u8, &.{ " ", prompt }) else prompt;
    for ([_][]const u8{ "-p", p, "--output-format", "json", "--sandbox", "--mode", if (plan) "plan" else "accept-edits" }) |s| {
        l[n] = (try a.dupeZ(u8, s)).ptr;
        n += 1;
    }
    if (conversation) |c| {
        l[n] = "--conversation";
        l[n + 1] = (try a.dupeZ(u8, c)).ptr;
        n += 2;
    }
    const m = if (own.len > 0) own else defaultModel().name;
    if (m.len > 0) {
        l[n] = "--model";
        l[n + 1] = (try a.dupeZ(u8, m)).ptr;
        n += 2;
    }
    const v = try a.allocSentinel(?[*:0]const u8, n + 1, null);
    v[0] = path.ptr;
    @memcpy(v[1 .. n + 1], l[0..n]);
    return v.ptr;
}

pub fn acpArgv(a: std.mem.Allocator) ![*:null]const ?[*:0]const u8 {
    const v = try a.allocSentinel(?[*:0]const u8, 3, null);
    v[0..3].* = .{ path.ptr, "acp", "--sandbox" };
    return v.ptr;
}

pub fn modeId(mode: @import("tools.zig").Mode) []const u8 {
    return switch (mode) {
        .plan => "plan",
        .ask => "default",
        .edits, .auto, .full => "accept-edits",
    };
}

const Usage = struct { input_tokens: ?Int(u64) = null, output_tokens: ?Int(u64) = null, thinking_tokens: ?Int(u64) = null };
pub const Result = struct {
    conversation_id: ?Str = null,
    status: ?Str = null,
    response: ?Str = null,
    @"error": ?Str = null,
    num_turns: ?Int(u64) = null,
    usage: ?Usage = null,
    denied_actions: ?[]const struct { action: ?Str = null } = null,
};

/// agy's JSON result in `stdout`: from the first line that starts with "{" to the last "}".
pub fn parse(a: std.mem.Allocator, stdout: []const u8) ?Result {
    var start: ?usize = if (std.mem.startsWith(u8, stdout, "{")) 0 else null;
    if (start == null) if (std.mem.indexOf(u8, stdout, "\n{")) |i| {
        start = i + 1;
    };
    const s = start orelse return null;
    const e = std.mem.lastIndexOfScalar(u8, stdout, '}') orelse return null;
    if (e < s) return null;
    return std.json.parseFromSliceLeaky(Result, a, stdout[s .. e + 1], .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed }) catch null;
}

fn sv(x: ?Str) []const u8 {
    return if (x) |s| s.v else "";
}

const only_the_user = "). Only the user can allow that, in agy's own settings: tell them what agy needed, and do not change those settings. Or say in agy's conversation what to do instead, or do that step yourself as far as your own tools allow.";

/// What the model gets back: agy's answer and how to follow up, or why there is none. `code` is
/// agy's exit status; `stderr` the start of what it wrote there; `model` the one the call ran on
/// ("" for agy's own default).
pub fn report(r: ?Result, model: []const u8, stdout: []const u8, stderr: []const u8, code: u32, denied: []const u8, out: *Buf) bool {
    const errs = std.mem.trim(u8, stderr, " \r\n\t");
    const res = r orelse {
        const said = if (errs.len > 0) errs else std.mem.trim(u8, stdout, " \r\n\t");
        if (signedOut(said)) {
            out.add("agy is not signed in. The user runs `agy` once in a terminal and signs in (a Gemini Enterprise seat: Use Business Account); then call again.");
        } else if (code == 3) {
            out.add("agy reported a quota error: the seat's usage is used up, or not allowed for now (`agy usage` shows it; /agy in awl too).");
        } else if (code == timed_out) {
            out.add("agy ran past awl's 30 minutes for a subagent and was stopped; ask for a smaller step, or follow up in its conversation if it named one");
        } else if (code == 127) {
            out.add("agy could not be started");
        } else out.add("agy gave no result");
        if (said.len > 0) {
            out.add("\nagy said: ");
            redact.addWithheld(out, said[0..@min(said.len, 2000)], "", said.len > 2000);
        }
        if (code != 0 and code != timed_out) out.print("\n[exit {d}]", .{code});
        return false;
    };
    const status = sv(res.status);
    const answer = std.mem.trim(u8, sv(res.response), " \r\n\t");
    const success = std.mem.eql(u8, status, "SUCCESS");
    const declined = res.denied_actions orelse &.{};
    const ok = success and answer.len > 0 and declined.len == 0 and denied.len == 0;
    if (!success) {
        out.print("agy ended with {s}", .{if (status.len > 0) status else "no status"});
        if (sv(res.@"error").len > 0) out.print(": {s}", .{sv(res.@"error")});
        if (signedOut(sv(res.@"error")) or signedOut(errs)) out.add("\nThe user runs `agy` once in a terminal and signs in; then call again.");
        if (std.mem.eql(u8, status, "WAITING")) out.add("\nagy stopped at a question it could not ask here; say in the follow-up what to do, or do that step yourself.");
        out.add("\n");
    }
    if (answer.len > 0) out.add(sv(res.response));
    const gap: []const u8 = if (answer.len > 0) "\n\n" else "";
    if (denied.len > 0) {
        out.print("{s}agy is not done: it asked for this and did not get it, and it stops at a no:{s}\n", .{ gap, denied });
        out.add("Do not get it done another way, and do not change agy's settings. Ask the user what they want, or say in agy's conversation how to go on without it.");
    } else if (declined.len > 0) {
        out.print("{s}agy is not done: it runs headless here, cannot ask the user, and declined a step its settings do not allow (", .{gap});
        for (declined, 0..) |d, i| out.print("{s}{s}", .{ if (i > 0) ", " else "", sv(d.action) });
        out.add(only_the_user);
    } else if (success and answer.len == 0) out.add("agy ended without an answer. It may have declined a step its settings do not allow" ++ only_the_user[1..]);
    out.add("\n[agy");
    if (model.len > 0) {
        out.add(" on ");
        out.add(model);
    }
    if (res.num_turns) |n| out.print(": {d} turns", .{n.v});
    if (res.usage) |u| out.print("{s}{d} tokens in, {d} out", .{ if (res.num_turns != null) ", " else ": ", if (u.input_tokens) |x| x.v else 0, (if (u.output_tokens) |x| x.v else 0) +| (if (u.thinking_tokens) |x| x.v else 0) });
    if (sv(res.conversation_id).len > 0) out.print("; conversation (pass it as conversation for a follow-up): {s}", .{sv(res.conversation_id)});
    out.add("]");
    return ok;
}

fn signedOut(s: []const u8) bool {
    for ([_][]const u8{ "authentication required", "not signed in", "not logged in", "agy login" }) |k| {
        if (std.ascii.indexOfIgnoreCase(s, k) != null) return true;
    }
    return false;
}

// ---- tests ----
const t = std.testing;

test "parse: agy's JSON result, after any line before it" {
    var b: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&b);
    const json =
        \\{"conversation_id":"c-1","status":"SUCCESS","response":"done: 3 files","duration_seconds":4.2,"num_turns":2,"usage":{"input_tokens":120,"output_tokens":30,"thinking_tokens":5,"total_tokens":155}}
    ;
    const r = parse(fba.allocator(), json).?;
    try t.expectEqualStrings("c-1", r.conversation_id.?.v);
    try t.expectEqualStrings("done: 3 files", r.response.?.v);
    try t.expectEqual(@as(u64, 120), r.usage.?.input_tokens.?.v);
    try t.expect(parse(fba.allocator(), "update available\n" ++ json ++ "\n") != null);
    try t.expect(parse(fba.allocator(), "Error: authentication required") == null);
    var o = Buf.init(4096);
    defer o.free();
    try t.expect(report(r, "", "", "", 0, "", &o));
    try t.expectEqualStrings("done: 3 files\n[agy: 2 turns, 120 tokens in, 35 out; conversation (pass it as conversation for a follow-up): c-1]", o.items());
    o.reset();
    const many = std.math.maxInt(u64);
    try t.expect(report(.{ .status = .{ .v = "SUCCESS" }, .response = .{ .v = "ok" }, .usage = .{ .output_tokens = .{ .v = many }, .thinking_tokens = .{ .v = many } } }, "", "", "", 0, "", &o));
    try t.expectEqualStrings("ok\n[agy: 0 tokens in, 18446744073709551615 out]", o.items());
}

test "report: signed out, quota, and a failed run say what to do" {
    var o = Buf.init(4096);
    defer o.free();
    try t.expect(!report(null, "", "", "Error: authentication required\n", 1, "", &o));
    try t.expect(std.mem.indexOf(u8, o.items(), "signs in") != null);
    o.reset();
    try t.expect(!report(null, "", "", "", 3, "", &o));
    try t.expect(std.mem.indexOf(u8, o.items(), "quota") != null);
    o.reset();
    const r = Result{ .status = .{ .v = "ERROR" }, .@"error" = .{ .v = "tool failed" }, .conversation_id = .{ .v = "c-2" } };
    try t.expect(!report(r, "", "", "", 1, "", &o));
    try t.expect(std.mem.startsWith(u8, o.items(), "agy ended with ERROR: tool failed"));
    try t.expect(std.mem.indexOf(u8, o.items(), "c-2") != null);
}

test "report: a step agy did not get is no success, whatever agy says, and its settings are not the model's to change" {
    var b: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&b);
    var o = Buf.init(4096);
    defer o.free();
    const r = parse(fba.allocator(), "{\"conversation_id\":\"c-3\",\"status\":\"SUCCESS\",\"response\":\"\",\"num_turns\":2,\"denied_actions\":[{\"action\":\"write_file\",\"display_name\":\"Edit\"}]}");
    try t.expect(!report(r, "", "", "", 0, "", &o));
    const rest = "). Only the user can allow that, in agy's own settings: tell them what agy needed, and do not change those settings. Or say in agy's conversation what to do instead, or do that step yourself as far as your own tools allow.\n[agy: 2 turns; conversation (pass it as conversation for a follow-up): c-3]";
    try t.expectEqualStrings("agy is not done: it runs headless here, cannot ask the user, and declined a step its settings do not allow (write_file" ++ rest, o.items());
    o.reset();
    var some = r.?;
    some.response = .{ .v = "All done." };
    try t.expect(!report(some, "", "", "", 0, "", &o));
    try t.expect(std.mem.startsWith(u8, o.items(), "All done.\n\nagy is not done: "));
    o.reset();
    some.denied_actions = null;
    some.response = .{ .v = " \n" };
    try t.expect(!report(some, "", "", "", 0, "", &o));
    try t.expectEqualStrings("agy ended without an answer. It may have declined a step its settings do not allow" ++ rest[1..], o.items());
    o.reset();
    try t.expect(!report(.{ .status = .{ .v = "SUCCESS" }, .response = .{ .v = "ok" } }, "", "", "", 0, "\n- run_command: make (the user said no)", &o));
    try t.expect(std.mem.startsWith(u8, o.items(), "ok\n\nagy is not done: it asked for this and did not get it, and it stops at a no:\n- run_command: make (the user said no)\nDo not get it done another way"));
}

test "argv: headless JSON, sandboxed, plan only in plan mode, follow-up and model" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const e = [_][*:0]const u8{"AWL_AGY_MODEL=gemini-x"};
    sys.envp = &e;
    path = "/opt/agy";
    defer path = "";
    var b: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&b);
    const av = try argv(fba.allocator(), "fix it", "c-9", null, false);
    var got = Buf.init(4096);
    defer got.free();
    var i: usize = 0;
    while (av[i]) |s| : (i += 1) got.print("{s} ", .{std.mem.span(s)});
    try t.expectEqualStrings("/opt/agy -p fix it --output-format json --sandbox --mode accept-edits --conversation c-9 --model gemini-x ", got.items());
    const pv = try argv(fba.allocator(), "look", null, null, true);
    try t.expectEqualStrings("plan", std.mem.span(pv[7].?));
    try t.expect(pv[8] == null or !std.mem.eql(u8, std.mem.span(pv[8].?), "--conversation"));
    const dv = try argv(fba.allocator(), "--dangerously-skip-permissions", null, null, false);
    try t.expectEqualStrings(" --dangerously-skip-permissions", std.mem.span(dv[2].?));
    try t.expect(validConversation("c-9") and validConversation("8f3e2a1c-77b0_x.y:z"));
    try t.expect(!validConversation("--dangerously-skip-permissions") and !validConversation("a b") and !validConversation(""));
}

fn joined(av: [*:null]const ?[*:0]const u8, b: *Buf) []const u8 {
    b.reset();
    var i: usize = 0;
    while (av[i]) |s| : (i += 1) b.print("{s} ", .{std.mem.span(s)});
    return b.items();
}

test "argv: a call's model runs only if the user set it or set none" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const e = [_][*:0]const u8{"AWL_AGY_MODEL=gemini-4-neon-medium"};
    sys.envp = &e;
    path = "/opt/agy";
    defer path = "";
    var b: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&b);
    var got = Buf.init(4096);
    defer got.free();
    const base = "/opt/agy -p review it --output-format json --sandbox --mode accept-edits ";
    try t.expectError(error.BadModel, argv(fba.allocator(), "review it", null, "gemini-4-carbon-high", false));
    try t.expectError(error.BadModel, argv(fba.allocator(), "review it", "c-9", "gemini-4-neon", false)); // part of the name is not the name
    try t.expectEqualStrings(base ++ "--model gemini-4-neon-medium ", joined(try argv(fba.allocator(), "review it", null, "gemini-4-neon-medium", false), &got));
    try t.expectEqualStrings(base ++ "--model gemini-4-neon-medium ", joined(try argv(fba.allocator(), "review it", null, null, false), &got));
    try t.expectEqualStrings(base ++ "--model gemini-4-neon-medium ", joined(try argv(fba.allocator(), "review it", null, "", false), &got));
    // No AWL_AGY_MODEL: no --model at all (agy's own default), unless the call names one.
    sys.envp = &.{};
    try t.expectEqualStrings(base, joined(try argv(fba.allocator(), "review it", null, null, false), &got));
    try t.expectEqualStrings(base ++ "--model gemini-4-flash ", joined(try argv(fba.allocator(), "review it", null, "gemini-4-flash", false), &got));
    // AWL_AGY_MODELS: a call may name any in the list; one that names none still runs on the default.
    const l = [_][*:0]const u8{ "AWL_AGY_MODELS=gemini-4-flash, models/pro:latest", "AWL_AGY_MODEL=gemini-4-neon-medium" };
    for ([_][]const [*:0]const u8{ &l, l[0..1] }) |env| {
        sys.envp = env;
        for ([_][]const u8{ "gemini-4-flash", "models/pro:latest" }) |m| try t.expect(mayRun(m));
        for ([_][]const u8{ "gemini-4-carbon-high", "models/pro", "latest" }) |m| try t.expect(!mayRun(m));
        try t.expectEqual(env.len == 2, mayRun("gemini-4-neon-medium"));
    }
    try t.expectEqualStrings(base, joined(try argv(fba.allocator(), "review it", null, null, false), &got));
    // An empty list is no list; AWL_AGY_MODEL set but empty is agy's own default, and holds.
    sys.envp = &.{"AWL_AGY_MODELS= ,"};
    try t.expect(!modelsSet() and mayRun("gemini-4-flash"));
    sys.envp = &.{"AWL_AGY_MODEL="};
    try t.expect(modelsSet() and !mayRun("gemini-4-flash"));
}

test "argv: a flag-like or two-word model is refused, never passed to agy" {
    path = "/opt/agy";
    defer path = "";
    var b: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&b);
    for ([_][]const u8{ "--dangerously-skip-permissions", "-m", "gemini x", "gemini\t", " gemini", "gemini\n--mode=auto", "a=b", "gemini;rm", "-" }) |m| {
        try t.expect(!validModel(m));
        try t.expectError(error.BadModel, argv(fba.allocator(), "x", null, m, false));
    }
    try t.expect(!validModel("") and !validModel("a" ** 201));
    for ([_][]const u8{ "gemini-4-carbon-high", "gemini-4.5-flash", "models/gemini_pro:latest", "a" ** 200 }) |m| try t.expect(validModel(m));
}

test "setModel: /agy model is the session's default until reset; a bad name changes nothing" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const e = [_][*:0]const u8{"AWL_AGY_MODEL=gemini-4-neon-medium"};
    sys.envp = &e;
    defer _ = setModel(null);
    try t.expectEqualStrings("AWL_AGY_MODEL", defaultModel().from);
    try t.expect(setModel("gemini-4-flash"));
    try t.expectEqualStrings("gemini-4-flash", defaultModel().name);
    try t.expectEqualStrings("/agy model", defaultModel().from);
    path = "/opt/agy";
    defer path = "";
    var b: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&b);
    var got = Buf.init(4096);
    defer got.free();
    try t.expect(std.mem.endsWith(u8, joined(try argv(fba.allocator(), "x", null, null, false), &got), "--model gemini-4-flash "));
    // The session's model is the rule: neither another model nor the AWL_AGY_MODEL it replaced runs.
    for ([_][]const u8{ "gemini-4-carbon-high", "gemini-4-neon-medium" }) |m| try t.expectError(error.BadModel, argv(fba.allocator(), "x", null, m, false));
    try t.expect(!setModel("--dangerously-skip-permissions"));
    try t.expectEqualStrings("gemini-4-flash", defaultModel().name);
    var cb: [230]u8 = undefined;
    try t.expectEqualStrings("AWL_AGY_MODEL=gemini-4-flash", childEnv(&cb).?);
    try t.expect(setModel("")); // /agy model none: agy's own default, over AWL_AGY_MODEL
    try t.expectEqualStrings("", defaultModel().name);
    try t.expect(std.mem.endsWith(u8, joined(try argv(fba.allocator(), "x", null, null, false), &got), "--mode accept-edits "));
    try t.expect(!mayRun("gemini-4-neon-medium"));
    try t.expectEqualStrings("AWL_AGY_MODEL=", childEnv(&cb).?);
    try t.expect(setModel(null));
    try t.expect(childEnv(&cb) == null);
    try t.expectEqualStrings("gemini-4-neon-medium", defaultModel().name);
    sys.envp = &.{};
    try t.expectEqualStrings("", defaultModel().name);
    try t.expectEqualStrings("agy's own default", defaultModel().from);
}

test "report: names the model a call ran on" {
    var o = Buf.init(4096);
    defer o.free();
    const r = Result{ .status = .{ .v = "SUCCESS" }, .response = .{ .v = "ok" }, .num_turns = .{ .v = 1 } };
    try t.expect(report(r, "gemini-4-flash", "", "", 0, "", &o));
    try t.expectEqualStrings("ok\n[agy on gemini-4-flash: 1 turns]", o.items());
}

test "find: AWL_AGY off, relative, missing; never awl itself" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const off = [_][*:0]const u8{"AWL_AGY=off"};
    sys.envp = &off;
    find();
    try t.expectEqualStrings("", path);
    try t.expectEqualStrings("AWL_AGY=off", why_not);
    const rel = [_][*:0]const u8{"AWL_AGY=bin/agy"};
    sys.envp = &rel;
    find();
    try t.expect(path.len == 0 and std.mem.indexOf(u8, why_not, "absolute") != null);
    const gone = [_][*:0]const u8{"AWL_AGY=/nonexistent/agy"};
    sys.envp = &gone;
    find();
    try t.expect(path.len == 0 and std.mem.indexOf(u8, why_not, "no such program") != null);
    var sb: [4096]u8 = undefined;
    const rc = linux.readlink("/proc/self/exe", &sb, sb.len - 1);
    try t.expect(linux.errno(rc) == .SUCCESS);
    var eb: [4200]u8 = undefined;
    const self_e = try std.fmt.bufPrintZ(&eb, "AWL_AGY={s}", .{sb[0..rc]});
    const me = [_][*:0]const u8{self_e.ptr};
    sys.envp = &me;
    find();
    try t.expect(path.len == 0 and std.mem.indexOf(u8, why_not, "awl itself") != null);
    const sh = [_][*:0]const u8{"AWL_AGY=/bin/sh"};
    sys.envp = &sh;
    find();
    try t.expectEqualStrings("/bin/sh", path);
    path = "";
}

test "find: an agy the model's commands can write (under /tmp, the project) is skipped" {
    const saved = sys.envp;
    defer sys.envp = saved;
    var db: [64]u8 = undefined;
    const dir = try std.fmt.bufPrintZ(&db, "/tmp/awl-agy-{d}", .{linux.getpid()});
    _ = linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o755);
    defer _ = linux.unlinkat(linux.AT.FDCWD, dir.ptr, linux.AT.REMOVEDIR);
    var fb: [96]u8 = undefined;
    const file = try std.fmt.bufPrintZ(&fb, "{s}/agy", .{dir});
    const fd = try sys.open(file, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o755);
    sys.close(fd);
    defer _ = linux.unlinkat(linux.AT.FDCWD, file.ptr, 0);
    var eb: [128]u8 = undefined;
    const e = try std.fmt.bufPrintZ(&eb, "AWL_AGY={s}", .{file});
    const env = [_][*:0]const u8{e.ptr};
    sys.envp = &env;
    const was = sandbox.enforce;
    defer sandbox.enforce = was;
    sandbox.enforce = true;
    find();
    try t.expect(path.len == 0 and std.mem.indexOf(u8, why_not, "the model's commands can write") != null);
    sandbox.enforce = false; // AWL_SANDBOX=off: the model's commands are not held anywhere, so nothing is skipped for it
    find();
    try t.expectEqualStrings(file, path);
    path = "";
}

test "a long error of agy's is cut without leaving a part of a key" {
    var o = Buf.init(1 << 16);
    defer o.free();
    const gh = "gh" ++ "p_" ++ "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8";
    const said = "x" ** 1980 ++ " " ++ gh ++ " " ++ "y" ** 200;
    try std.testing.expect(!report(null, "", "", said, 1, "", &o));
    try std.testing.expect(std.mem.indexOf(u8, o.items(), gh[0..8]) == null);
    try std.testing.expect(std.mem.endsWith(u8, o.items(), "\n[exit 1]"));
}
