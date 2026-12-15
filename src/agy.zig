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

/// agy's argv for one call, the strings in `a`: headless, its JSON result on stdout, its terminal
/// sandbox on. awl's plan mode is agy's (it only reads); otherwise agy may edit files and asks
/// nobody about commands (headless agy declines what its settings do not allow). agy's auto mode
/// is not offered to business and enterprise accounts, so it is never asked for.
pub fn argv(a: std.mem.Allocator, prompt: []const u8, conversation: ?[]const u8, plan: bool) ![*:null]const ?[*:0]const u8 {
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
    if (sys.getenv("AWL_AGY_MODEL")) |m| if (m.len > 0) {
        l[n] = "--model";
        l[n + 1] = (try a.dupeZ(u8, m)).ptr;
        n += 2;
    };
    const v = try a.allocSentinel(?[*:0]const u8, n + 1, null);
    v[0] = path.ptr;
    @memcpy(v[1 .. n + 1], l[0..n]);
    return v.ptr;
}

const Usage = struct { input_tokens: ?Int(u64) = null, output_tokens: ?Int(u64) = null, thinking_tokens: ?Int(u64) = null };
pub const Result = struct {
    conversation_id: ?Str = null,
    status: ?Str = null,
    response: ?Str = null,
    @"error": ?Str = null,
    num_turns: ?Int(u64) = null,
    usage: ?Usage = null,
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

/// What the model gets back: agy's answer and how to follow up, or why there is none. `code` is
/// agy's exit status; `stderr` the start of what it wrote there.
pub fn report(r: ?Result, stdout: []const u8, stderr: []const u8, code: u32, out: *Buf) bool {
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
        if (said.len > 0) out.print("\nagy said: {s}", .{said[0..@min(said.len, 2000)]});
        if (code != 0 and code != timed_out) out.print("\n[exit {d}]", .{code});
        return false;
    };
    const status = sv(res.status);
    const ok = std.mem.eql(u8, status, "SUCCESS");
    if (!ok) {
        out.print("agy ended with {s}", .{if (status.len > 0) status else "no status"});
        if (sv(res.@"error").len > 0) out.print(": {s}", .{sv(res.@"error")});
        if (signedOut(sv(res.@"error")) or signedOut(errs)) out.add("\nThe user runs `agy` once in a terminal and signs in; then call again.");
        if (std.mem.eql(u8, status, "WAITING")) out.add("\nagy stopped at a question it could not ask here; say in the follow-up what to do, or do that step yourself.");
        out.add("\n");
    }
    out.add(sv(res.response));
    if (ok and sv(res.response).len == 0) out.add("agy ended without an answer");
    out.add("\n[agy");
    if (res.num_turns) |n| out.print(": {d} turns", .{n.v});
    if (res.usage) |u| out.print("{s}{d} tokens in, {d} out", .{ if (res.num_turns != null) ", " else ": ", if (u.input_tokens) |x| x.v else 0, (if (u.output_tokens) |x| x.v else 0) + (if (u.thinking_tokens) |x| x.v else 0) });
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
    try t.expect(report(r, "", "", 0, &o));
    try t.expectEqualStrings("done: 3 files\n[agy: 2 turns, 120 tokens in, 35 out; conversation (pass it as conversation for a follow-up): c-1]", o.items());
}

test "report: signed out, quota, and a failed run say what to do" {
    var o = Buf.init(4096);
    defer o.free();
    try t.expect(!report(null, "", "Error: authentication required\n", 1, &o));
    try t.expect(std.mem.indexOf(u8, o.items(), "signs in") != null);
    o.reset();
    try t.expect(!report(null, "", "", 3, &o));
    try t.expect(std.mem.indexOf(u8, o.items(), "quota") != null);
    o.reset();
    const r = Result{ .status = .{ .v = "ERROR" }, .@"error" = .{ .v = "tool failed" }, .conversation_id = .{ .v = "c-2" } };
    try t.expect(!report(r, "", "", 1, &o));
    try t.expect(std.mem.startsWith(u8, o.items(), "agy ended with ERROR: tool failed"));
    try t.expect(std.mem.indexOf(u8, o.items(), "c-2") != null);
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
    const av = try argv(fba.allocator(), "fix it", "c-9", false);
    var got = Buf.init(4096);
    defer got.free();
    var i: usize = 0;
    while (av[i]) |s| : (i += 1) got.print("{s} ", .{std.mem.span(s)});
    try t.expectEqualStrings("/opt/agy -p fix it --output-format json --sandbox --mode accept-edits --conversation c-9 --model gemini-x ", got.items());
    const pv = try argv(fba.allocator(), "look", null, true);
    try t.expectEqualStrings("plan", std.mem.span(pv[7].?));
    try t.expect(pv[8] == null or !std.mem.eql(u8, std.mem.span(pv[8].?), "--conversation"));
    const dv = try argv(fba.allocator(), "--dangerously-skip-permissions", null, false);
    try t.expectEqualStrings(" --dangerously-skip-permissions", std.mem.span(dv[2].?));
    try t.expect(validConversation("c-9") and validConversation("8f3e2a1c-77b0_x.y:z"));
    try t.expect(!validConversation("--dangerously-skip-permissions") and !validConversation("a b") and !validConversation(""));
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
