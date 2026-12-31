//! The tools: read, write, edit, bash, todo. The model searches with grep, rg and find through bash, as pi does.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const http = @import("http.zig");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const ui = @import("ui.zig");
const undo = @import("undo.zig");
const named_files = @import("named.zig");
const reads = @import("reads.zig");
const Int = @import("jint.zig").Int;
const Str = @import("jint.zig").Str;
const agy = @import("agy.zig");
const agytalk = @import("agytalk.zig");
const quota = @import("quota.zig");
const image = @import("image.zig");
const mcp = @import("mcp.zig");
const redact = @import("redact.zig");
const fit = @import("fit.zig");
const gitlogin = @import("gitlogin.zig");
const contain = @import("contain.zig");
const propose = @import("propose.zig");

fn opt(x: ?Str) ?[]const u8 {
    return if (x) |v| v.v else null;
}

/// The permission ladder, least to most allowed, then plan (outside it). The tag is the AWL_MODE
/// value and what session records say; `name` is what the user sees (/mode takes either).
/// ask: the user approves each command and file change. edits: file changes run, commands ask.
/// auto: commands and file changes run (in the sandbox); the network and guarded files ask.
/// full: the network runs without asking too (fetch and network: true reach what the host can);
/// guarded files still ask; the sandbox still confines files. Shift-Tab never enters it.
pub const Mode = enum { ask, edits, auto, full, plan };
pub var mode: Mode = .auto;

pub fn modeName(m: Mode) []const u8 {
    return switch (m) {
        .ask => "Supervised",
        .edits => "Auto-accept edits",
        .auto => "Auto",
        .full => "Full access",
        .plan => "Plan",
    };
}

pub fn modeDesc(m: Mode) []const u8 {
    return switch (m) {
        .ask => "Ask before commands and file changes.",
        .edits => "Auto-approve edits, ask before other actions.",
        .auto => "Commands and edits run in the sandbox without asking; the network and guarded files still ask.",
        .full => "Commands, edits and the network run without asking, including fetch and localhost; the sandbox still confines files, and guarded files still ask.",
        .plan => "Files are read-only; commands run with the project read-only, and the network still asks.",
    };
}

/// A mode by its tag (`ask`) or its name, in any case, with `-` or a space between words
/// (`supervised`, `auto-accept-edits`, `Full access`, `FULL`).
pub fn parseMode(s: []const u8) ?Mode {
    for (std.enums.values(Mode)) |m| {
        const n = modeName(m);
        if (std.ascii.eqlIgnoreCase(s, @tagName(m))) return m;
        if (s.len != n.len) continue;
        for (s, n) |a, b| {
            if (std.ascii.toLower(a) != std.ascii.toLower(b) and !(a == '-' and b == ' ')) break;
        } else return m;
    }
    return null;
}

test "mode names" {
    try std.testing.expectEqual(Mode.ask, parseMode("ask").?);
    try std.testing.expectEqual(Mode.ask, parseMode("supervised").?);
    try std.testing.expectEqual(Mode.edits, parseMode("auto-accept-edits").?);
    try std.testing.expectEqual(Mode.full, parseMode("Full access").?);
    try std.testing.expectEqual(Mode.full, parseMode("full").?);
    try std.testing.expectEqual(Mode.plan, parseMode("plan").?);
    try std.testing.expectEqual(Mode.ask, parseMode("ASK").?);
    try std.testing.expectEqual(Mode.full, parseMode("FULL").?);
    try std.testing.expectEqual(Mode.edits, parseMode("Edits").?);
    try std.testing.expectEqual(@as(?Mode, null), parseMode("yolo"));
    try std.testing.expectEqual(@as(?Mode, null), parseMode("full-accesss"));
}

/// Does this mode ask before a file change (`changes_files`) or a command, with a terminal?
/// (Plan refuses file changes before it would ask.)
fn modeAsks(changes_files: bool) bool {
    return switch (mode) {
        .ask => true,
        .edits, .plan => !changes_files,
        .auto, .full => false,
    };
}

fn planSandboxChangesNothing() bool {
    const plan_commands_offline = !sandbox.net or net_by_user;
    const other_folders_writable = if (sys.getenv("AWL_SANDBOX_WRITE")) |dirs| dirs.len > 0 else false;
    return mode == .plan and sandbox.on and plan_commands_offline and !other_folders_writable;
}

pub const Answer = enum { yes, no, always, cancel };
/// Set by the TUI. Without it (one-shot, pipes) what a mode would ask about is refused.
pub var ask: ?*const fn () Answer = null;
pub const PlanAnswer = enum { yes_in_auto, yes_in_supervised, again, cancel };
pub var ask_plan: ?*const fn (plan: *Buf, words: *Buf) PlanAnswer = null;
pub const max_options = 4;
pub var ask_question: ?*const fn (question: []const u8, options: []const []const u8, answer: *Buf) bool = null;
pub var interactive = false;
/// How a call ended and who decided it, for the session's `tool` record (agent.zig writes it).
/// `status` is set here only where this file knows better than "ok or failed": a refusal, a
/// decline, bad arguments. `by`: who decided whether the call ran. user: asked and answered.
/// mode: auto ran it without asking, or plan refused it. prefix: a command prefix the user allowed
/// earlier. env: a setting (AWL_NETWORK=off). no_terminal: nobody could be asked. sandbox: outside
/// what the sandbox allows, or no sandbox to run in. awl: a limit of awl's own.
pub const Status = enum { ok, failed, timeout, background, interrupted, refused, declined, invalid, unknown, skipped, cut };
pub const By = enum { none, user, mode, prefix, safe, env, no_terminal, sandbox, awl };
pub var verdict: struct { status: ?Status = null, by: By = .none, network: bool = false, login: @import("gitlogin.zig").Lent = .none, early_ms: ?u64 = null, trees: [2]?[40]u8 = .{ null, null }, job: ?usize = null } = .{};

fn treeSeen(i: usize) void {
    var x: [40]u8 = undefined;
    if (undo.copyLast(&x)) verdict.trees[i] = x;
}

fn refuse(by: By) void {
    verdict = .{ .status = if (by == .user) .declined else .refused, .by = by };
}

/// Ask the user (`f`: the TUI's question, or a background agent's) and write the `approval` record:
/// what was asked (`what`: its kind), the answer, and how long it waited. "prefix": yes, and the command's
/// prefix runs without asking from now on. "always": yes, and ask or edits mode becomes auto.
fn askFor(f: *const fn () Answer, what: []const u8, name: []const u8, text: []const u8) Answer {
    ask_tool = name;
    ask_text = text;
    const at = sys.wallMs();
    const t0 = sys.nowNs();
    const had = n_prefixes;
    questions_asked = 0;
    defer questions_asked = 0;
    const a = f();
    verdict.by = .user;
    if (a == .cancel) verdict.status = .skipped; // the run stops at the question: the call never started
    const prefix = if (n_prefixes > had) prefixes[had][0..prefix_len[had]] else null;
    recordAnswer(at, t0, what, if (prefix != null) "prefix" else if (a == .cancel) "stop" else @tagName(a), prefix);
    return a;
}

fn recordAnswer(at: i64, t0: u64, what: []const u8, answer: []const u8, prefix: ?[]const u8) void {
    const w = session.event(.approval, at) orelse return;
    w.print(",\"ms\":{d},\"for\":\"{s}\",\"answer\":\"{s}\",\"by\":\"user\"", .{ (sys.nowNs() - t0) / std.time.ns_per_ms, what, answer });
    if (questions_asked > 0) w.print(",\"asked\":{d}", .{questions_asked});
    if (prefix) |p| {
        w.add(",\"prefix\":");
        bufm.str(w, p);
    }
    session.eventEnd();
}

fn proposePlan(text: []const u8, out: *Buf) error{Cancel}!bool {
    const agent = @import("agent.zig");
    if (mode != .plan) {
        out.add("not asked: Plan mode is off, so there is nothing to approve. Go on with the work.");
        refuse(.mode);
        return false;
    }
    const f = ask_plan orelse {
        out.add("not asked: there is no terminal to approve a plan in. Give the plan as your reply.");
        refuse(.no_terminal);
        return false;
    };
    var plan = Buf.init(4 * propose.max_bytes);
    defer plan.free();
    plan.add(text);
    agent.withhold(&plan);
    const submitted = arg_fba.allocator().dupe(u8, plan.items()) catch text;
    var words = Buf.init(1 << 20);
    defer words.free();
    ask_tool = "propose_plan";
    ask_text = propose.title(submitted);
    ask_reason = "carry out a plan";
    const at = sys.wallMs();
    const t0 = sys.nowNs();
    const answer = f(&plan, &words);
    verdict.by = .user;
    recordAnswer(at, t0, "plan", switch (answer) {
        .yes_in_auto, .yes_in_supervised => "yes",
        .again => "no",
        .cancel => "stop",
    }, null);
    switch (answer) {
        .yes_in_auto, .yes_in_supervised => {
            setMode(if (answer == .yes_in_auto) .auto else .ask, "approval");
            agent.mode_note = "";
            propose.sayApproved(out, answer == .yes_in_supervised, if (propose.same(plan.items(), submitted)) null else plan.items());
            return true;
        },
        .again => {
            refuse(.user);
            propose.sayAgain(out, mode == .plan, words.items());
            return false;
        },
        .cancel => {
            verdict.status = .skipped;
            out.add("[interrupted by user]");
            return error.Cancel;
        },
    }
}

fn askQuestion(text: []const u8, options: []const []const u8, out: *Buf) error{Cancel}!bool {
    const f = ask_question orelse {
        out.add("not asked: there is no terminal to ask in. Decide yourself, and say what you chose in your reply.");
        refuse(.no_terminal);
        return false;
    };
    var answer = Buf.init(1 << 20);
    defer answer.free();
    ask_tool = "question";
    ask_text = text;
    ask_reason = "answer a question";
    const at = sys.wallMs();
    const t0 = sys.nowNs();
    const answered = f(text, options, &answer);
    verdict.by = .user;
    recordAnswer(at, t0, "question", if (answered) "answered" else "stop", null);
    if (!answered) {
        verdict.status = .skipped;
        out.add("[interrupted by user]");
        return error.Cancel;
    }
    out.add(answer_mark);
    out.add(answer.items());
    return true;
}

pub const answer_mark = "The user answered: ";

/// Change the mode, with a `mode` record saying who did (`by`: user for /mode, approval for the
/// "all from now on" answer).
pub fn setMode(m: Mode, by: []const u8) void {
    if (m == mode) return;
    mode = m;
    const w = session.event(.mode, sys.wallMs()) orelse return;
    w.print(",\"mode\":\"{s}\",\"by\":\"{s}\"", .{ @tagName(m), by });
    session.eventEnd();
}

/// /network on|off: the user gives the session's commands the host network, or takes it back (the
/// model cannot: only the TUI calls this). A sandbox keeps the network namespace it started with, so
/// the session sandbox is stopped and the next command starts a new one; background jobs in it end.
/// Returns how many were running.
/// Plan-mode commands stay offline after it (net_by_user); AWL_SANDBOX_NET=on keeps them online.
pub var net_by_user = false;
pub fn setNetwork(on: bool) usize {
    if (on == sandbox.net) return 0;
    net_by_user = on;
    var n: usize = 0;
    for (jobs) |j| n += @intFromBool(j.pid != 0 and !j.stopped and linux.errno(linux.kill(j.pid, @enumFromInt(0))) == .SUCCESS);
    sandbox.net = on;
    sandbox.stop();
    const w = session.event(.network, sys.wallMs()) orelse return n;
    w.print(",\"network\":\"{s}\",\"by\":\"user\"", .{if (on) "on" else "off"});
    session.eventEnd();
    return n;
}

/// What the pending question is about (a background agent shows it in the dashboard).
pub var ask_reason: []const u8 = "";
pub var questions_asked: usize = 0;
pub var ask_why: []const u8 = "";
/// The tool that asks, and all of what it asks for: the command, or the file's path.
pub var ask_tool: []const u8 = "";
pub var ask_text: []const u8 = "";
/// The command a bash call asks to run (empty for other tools): the TUI offers its prefix.
pub var ask_command: []const u8 = "";

// Command prefixes the user allowed for this session ("zig build", "cargo test").
var prefixes: [16][64]u8 = undefined;
var prefix_len: [16]usize = undefined;
var n_prefixes: usize = 0;

/// The words that name what `cmd` runs: its first word, plus the second for tools whose
/// second word is a subcommand ("zig build test" → "zig build"; "echo hi" → "echo").
pub fn commandPrefix(cmd: []const u8) []const u8 {
    const c0 = std.mem.trim(u8, cmd, " \t");
    var it = std.mem.tokenizeScalar(u8, c0, ' ');
    const first = it.next() orelse return "";
    const second = it.next() orelse return first;
    const sub = [_][]const u8{ "git", "cargo", "npm", "pnpm", "yarn", "bun", "go", "zig", "docker", "podman", "kubectl", "uv", "pip", "mise", "mix", "gh", "dotnet", "mvn", "gradle", "deno", "swift", "systemctl", "just" };
    for (sub) |x| if (std.mem.eql(u8, first, x)) {
        for (second) |c| if (!(std.ascii.isLower(c) or c == '-' or c == '_')) return first;
        return c0[0 .. @intFromPtr(second.ptr) - @intFromPtr(c0.ptr) + second.len];
    };
    return first;
}

/// The commands whose prefix `p` can allow: ones whose arguments name files or things, and the build and test
/// tools, which run the project's code whatever stands behind them. By name: a list of what must not be here
/// (sh, env, taskset, find, test, printf -v, …: their arguments are commands or are evaluated; sort, tree and
/// uniq: they can name a file to overwrite) never ends.
const offered = "cat,basename,black,bun test,cargo bench,cargo build,cargo check,cargo clippy,cargo doc,cargo fmt,cargo run,cargo test,cmp,ctest,cut,deno check,deno lint,deno test,df,diff,dirname,dotnet build,dotnet run,dotnet test,du,echo,eslint,file,git add,git blame,git commit,git diff,git log,git ls-files,git rev-parse,git show,git status,go build,go run,go test,go vet,gradle build,gradle check,gradle test,./gradlew,grep,head,jest,jq,ls,make,md5sum,mix test,mkdir,mvn compile,mvn package,mvn test,mvn verify,./mvnw,mypy,ninja,nl,npm run,npm test,pnpm run,pnpm test,prettier,pwd,pytest,readlink,realpath,rg,ruff,sha256sum,stat,swift build,swift run,swift test,tac,tail,touch,tsc,vitest,wc,yarn run,yarn test,zig build,zig fmt,zig run,zig test";

/// Is the option `o` in `cmd` once the shell has taken the quotes out?
fn hasOption(cmd: []const u8, o: []const u8) bool {
    var n: usize = 0; // how much of o stands before c
    for (cmd) |c| switch (c) {
        '"', '\'', '\\' => {},
        else => {
            while (n > 0 and c != o[n]) n = if (n == 2 and c == '-') 1 else 0;
            if (c == o[n]) n += 1;
            if (n == o.len) return true;
        },
    };
    return false;
}

/// The prefix `p` allows for the session, or "": not for a command that chains, substitutes, redirects or has
/// a second line. `${x@P}` and `$[a[…]]` run what a quoted string holds, so no `${` or `$[` either.
pub fn sessionPrefix(cmd: []const u8) []const u8 {
    if (std.mem.indexOfAny(u8, cmd, ";&|`<>\n\r") != null) return "";
    for ([_][]const u8{ "$(", "${", "$[" }) |s| if (std.mem.indexOf(u8, cmd, s) != null) return "";
    const p = commandPrefix(cmd);
    // Options that start a program or name a file to overwrite, also with quotes in them. Not a guard against every
    // way to write one (a file name behind a `*`): rg may start a program as `go test -exec` does.
    if (std.mem.eql(u8, p, "rg") and (hasOption(cmd, "--pre") or hasOption(cmd, "--hostname-bin"))) return "";
    if (std.mem.startsWith(u8, p, "git ") and hasOption(cmd, "--ou")) return "";
    var it = std.mem.splitScalar(u8, offered, ',');
    while (it.next()) |x| if (std.mem.eql(u8, x, p)) return p;
    return "";
}

pub fn allowPrefix(p: []const u8) bool {
    if (n_prefixes == prefixes.len or p.len == 0 or p.len > 64) return false;
    @memcpy(prefixes[n_prefixes][0..p.len], p);
    prefix_len[n_prefixes] = p.len;
    n_prefixes += 1;
    return true;
}

/// Another conversation (/new, /resume): what was allowed for the last one asks again.
pub fn endPrefixes() void {
    n_prefixes = 0;
}

fn prefixAllowed(cmd: []const u8) bool {
    const p = sessionPrefix(cmd);
    if (p.len > 0) for (0..n_prefixes) |i| if (std.mem.eql(u8, prefixes[i][0..prefix_len[i]], p)) return true;
    return false;
}

test "a prefix there is no room for is not said to be allowed, and its command still asks" {
    defer endPrefixes();
    endPrefixes();
    for (0..prefixes.len) |_| try std.testing.expect(allowPrefix("make"));
    try std.testing.expect(!allowPrefix("jq"));
    try std.testing.expect(!prefixAllowed("jq .a x.json") and prefixAllowed("make -j8"));
}

test "a question keeps its reason behind the longest login text" {
    defer ask_why, ask_reason = .{ "", "" };
    const login = "It gets the network and can push to " ++ "h" ** 253 ++ "/" ++ "p" ** 1500 ++ " as octo, for this call only.";
    askWhy(.{ .run = false, .why = "a force push" }, login, "use the network");
    try std.testing.expectEqualStrings(login ++ " /approve safe does not cover it: a force push.", ask_why);
    try std.testing.expectEqualStrings("use the network (a force push)", ask_reason);
}

test "command prefixes" {
    try std.testing.expectEqualStrings("zig build", commandPrefix("zig build test -Doptimize=ReleaseSmall"));
    try std.testing.expectEqualStrings("python3", commandPrefix("python3 calc.py"));
    try std.testing.expectEqualStrings("ls", commandPrefix("ls -la"));
    try std.testing.expectEqualStrings("make", commandPrefix("make"));
    try std.testing.expectEqualStrings("echo", commandPrefix("echo one"));
    try std.testing.expectEqualStrings("git", commandPrefix("git -C x status"));
}

test "p is offered for the commands of a list, by name, and covers only plain calls of them" {
    for ([_][2][]const u8{
        .{ "zig build test", "zig build" },         .{ " make -j8", "make" },           .{ "cargo test --all", "cargo test" },
        .{ "cargo run", "cargo run" },              .{ "./gradlew test", "./gradlew" }, .{ "./mvnw -q test", "./mvnw" },
        .{ "git log --oneline", "git log" },        .{ "npm run build", "npm run" },    .{ "echo $HOME 'a b'", "echo" },
        .{ "rg -n 'a.*b' src", "rg" },              .{ "jq .a x.json", "jq" },          .{ "mix test", "mix test" },
        .{ "git log --pretty=oneline", "git log" },
    }) |c| {
        try std.testing.expectEqualStrings(c[1], sessionPrefix(c[0]));
        defer endPrefixes();
        try std.testing.expect(allowPrefix(c[1]));
        try std.testing.expect(prefixAllowed(c[0]));
    }
    // a prefix allowed by name still covers none of these: their arguments are commands or are evaluated,
    // or the command chains, substitutes, redirects or is another one
    for ([_][2][]const u8{
        .{ "find", "find . -name x" },         .{ "find", "find . -d*" },                    .{ "/usr/bin/find", "/usr/bin/find . -delete" },
        .{ "test", "test -v 'a[$''(rm x)]'" }, .{ "[", "[ -v 'a[$''(rm x)]' ]" },            .{ "printf", "printf -v 'a[$''(rm x)]' x" },
        .{ "let", "let 'a[$''(rm x)]'" },      .{ "read", "read 'a[$''(rm x)]'" },           .{ "trap", "trap 'rm x' EXIT" },
        .{ "taskset", "taskset 1 rm x" },      .{ "env", "env rm x" },                       .{ "sudo", "sudo rm x" },
        .{ "timeout", "timeout 5 rm x" },      .{ "xargs", "xargs rm" },                     .{ "sh", "sh -c 'rm x'" },
        .{ "X=1", "X=1 rm x" },                .{ "git", "git -c alias.x=!sh x" },           .{ "bun run", "bun run rm x" },
        .{ "/tmp/ls", "/tmp/ls" },             .{ "echo", "echo ${x:='$''(rm x)'} ${x@P}" }, .{ "echo", "echo $[a[1]]" },
        .{ "echo", "echo a && rm x" },         .{ "echo", "echo a\nrm x" },                  .{ "echo", "echo a >f" },
        .{ "echo", "echo $(rm x)" },           .{ "echo", "X=1 echo a" },                    .{ "zig build", "zig buildx" },
        .{ "rg", "rg --pre sh x" },            .{ "rg", "rg --pre=sh x" },                   .{ "git diff", "git diff --output=f" },
        .{ "rg", "rg \"--pre\" sh x" },        .{ "rg", "rg a\t--pre=sh x" },                .{ "git diff", "git diff \"--output=f\"" },
        .{ "rg", "rg --p're' sh x" },          .{ "rg", "rg --hostname-bin=sh x" },          .{ "git log", "git log \\--output=f" },
        .{ "tree", "tree -o f" },              .{ "uniq", "uniq a b" },                      .{ "sort", "sort -o f f" },
        .{ "zig build", "zig fmt ." },         .{ "", "" },
    }) |c| {
        defer endPrefixes();
        _ = allowPrefix(c[0]);
        if (sessionPrefix(c[1]).len > 0 and !std.mem.eql(u8, sessionPrefix(c[1]), "zig fmt") or prefixAllowed(c[1])) {
            std.debug.print("p for {s} covers {s}\n", .{ c[0], c[1] });
            return error.Covered;
        }
    }
}

pub var approve_safe = false;
pub const approve_hint = "A command that awl knows to destroy nothing (a read, a build, git status, git commit) runs without asking the user. With network: true, reads with curl do too, but where the mode asks, every git, every gh and every go command still does, and so does an install: set it for git only where git needs it (fetch, pull, push, clone). Write such commands plainly, with no $ and no script around them. Others ask.";

pub fn parseApprove(s: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(s, "safe")) return true;
    return if (std.ascii.eqlIgnoreCase(s, "off")) false else null;
}

fn approved(name: []const u8, text: []const u8, command: approve.Kind) ?approve.Decision {
    if (!approve_safe or mode == .plan or !sandbox.on) return null;
    const kind: approve.Kind = if (std.mem.eql(u8, name, "bash")) command else if (std.mem.eql(u8, name, "fetch")) .url else return null;
    return approve.decide(kind, text, approve.system);
}

fn askWhy(d: ?approve.Decision, what: []const u8, reason: []const u8) void {
    const S = struct {
        var why: [2048]u8 = undefined;
        var row: [400]u8 = undefined;
    };
    ask_why = what;
    ask_reason = reason;
    const w = (d orelse return).why;
    ask_why = std.fmt.bufPrint(&S.why, "{s}{s}/approve safe does not cover it: {s}.", .{ what, if (what.len > 0) " " else "", w }) catch what;
    ask_reason = std.fmt.bufPrint(&S.row, "{s} ({s})", .{ reason, w }) catch reason;
}

fn refusedWhy(d: ?approve.Decision, out: *Buf) void {
    if (d) |x| out.print(" AWL_APPROVE=safe, which runs what awl knows to destroy nothing, does not cover it: {s}.", .{x.why});
}

/// May this file change or command run? false: refused, and `out` says why.
fn gate(name: []const u8, changes_files: bool, text: []const u8, out: *Buf) error{Cancel}!bool {
    if (verdict.by == .none) verdict.by = .mode; // unless a guarded-file question was answered first
    if (mode == .plan and changes_files) {
        out.add("Plan mode: files are read-only. Investigate with read and bash, then ");
        out.add(if (interactive) "call propose_plan with the change you propose; once the user approves it, you may make it." else "describe the change you propose; the user will switch modes to let you make it.");
        refuse(.mode);
        return false;
    }
    if (!modeAsks(changes_files) or (changes_files and guard_ok)) return true;
    const runs_in_sandbox = std.mem.eql(u8, name, "bash") or std.mem.eql(u8, name, "agent");
    if (runs_in_sandbox and planSandboxChangesNothing()) return true;
    const judged = if (changes_files) null else approved(name, text, if (sandbox.net) .always_network else .command);
    if (judged) |d| if (d.run) {
        verdict.by = .safe;
        return true;
    };
    const f = ask orelse {
        // nobody to ask (awl -p): a mode refuses what it would have asked about (plan's commands run read-only)
        if (mode == .plan) return true;
        out.print("not {s}: {s} mode needs the user's yes for this {s} call and there is no terminal to ask in (awl -p). The user can run with AWL_MODE=auto to allow it.", .{ if (changes_files) "written" else "run", @tagName(mode), name });
        refusedWhy(judged, out);
        refuse(.no_terminal);
        return false;
    };
    if (!changes_files and prefixAllowed(ask_command)) {
        verdict.by = .prefix;
        return true;
    }
    askWhy(judged, "", if (changes_files) "change a file" else "run a command");
    defer ask_why = "";
    switch (askFor(f, if (changes_files) "file" else "command", name, text)) {
        .yes => return true,
        .always => {
            if (mode == .ask or mode == .edits) setMode(.auto, "approval");
            return true;
        },
        .no => {
            out.print("The user declined this {s} call. Ask what they want, or try another way.", .{name});
            refuse(.user);
            return false;
        },
        .cancel => {
            out.add("[interrupted by user]");
            return error.Cancel;
        },
    }
}

/// Snapshot `path` for /undo before it changes.
const Saved = struct {
    from: usize,
    whole: bool,

    fn done(s: Saved, path: []const u8, changed: bool) bool {
        if (!changed) undo.forget(s.from) else if (!s.whole) {
            undo.notKept(path);
            ui.note("{s}: /undo cannot put back what was there (" ++ undo.why_not_kept ++ ")", .{path});
        }
        return changed;
    }
};

fn save(path: []const u8) Saved {
    const from = undo.mark();
    if (ui.oneshot and sys.exists(path)) return .{ .from = from, .whole = true };
    return .{ .from = from, .whole = undo.snapshot(path) };
}

fn trackingStopped() bool {
    const why = undo.stopNews() orelse return false;
    ui.note("awl no longer records what commands change in this session{s}: {s}", .{ if (ui.oneshot) "" else ", so /undo cannot put it back", why });
    return true;
}

/// A command the user typed with `!`: no approval, same output limits as bash.
pub fn userShell(cmd: [:0]const u8, out: *Buf) error{Cancel}!bool {
    _ = sweepGuarded(null, false); // a background job may have made one since the last call
    if (tooLong(cmd, out)) return false;
    const argv = [_:null]?[*:0]const u8{ "/bin/bash", "-c", cmd };
    return spawn(&argv, 600_000, out, .bash, false, null);
}

fn tooLong(cmd: []const u8, out: *Buf) bool {
    const most = 32 * std.heap.pageSize() - 1;
    if (cmd.len <= most) return false;
    out.print("not run: this command is {d} bytes long, and Linux starts none over {d}. Put it in a script file and run that file.", .{ cmd.len, most });
    return true;
}

/// A command of awl's own that runs git in the project: in a sandbox of its own like the
/// model's, the project read-only, so whatever the repository's config starts stays in there.
pub fn ownGit(cmd: [:0]const u8, out: *Buf) error{Cancel}!bool {
    const argv = [_:null]?[*:0]const u8{ "/bin/bash", "-c", cmd };
    ro_once = sandbox.on;
    defer ro_once = false;
    return spawn(&argv, 600_000, out, .bash, sandbox.on, null);
}

pub const max_files = 20000;

/// The project's files for the @file picker (fd: respects .gitignore), one per line.
pub fn listFiles(out: *Buf) bool {
    if (!have_fd) return false;
    const argv = [_:null]?[*:0]const u8{ fd_path, "--type", "f", "--color", "never", "--max-results", std.fmt.comptimePrint("{d}", .{max_files + 1}), "--print0" };
    return spawn(&argv, 5_000, out, .find, false, null) catch false;
}

pub fn undoLast(out: *Buf) usize {
    guard_ok = true; // the user's own /undo may put a guarded file back
    defer guard_ok = false;
    reads.begin(); // what changed before it is still news; what it puts back the model is told anyway
    defer reads.check(null);
    return undo.undo(&writeAs, out);
}

/// Rewind: put back every file change from undo turn `from` on.
pub fn undoFrom(from: u32, out: *Buf) usize {
    guard_ok = true;
    defer guard_ok = false;
    return undo.undoFrom(from, &writeAs, out);
}

pub const out_cap = 64 * 1024;
pub var have_fd = false;
const fd_path = "/usr/bin/fd";

pub fn detect() void {
    have_fd = sys.exists(fd_path);
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    t0_ns = @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

/// When awl started (wall clock, ns): a file modified at or after it was changed this session.
var t0_ns: i128 = 0;

/// `path` is in the project, not in awl's own sessions folder (both compared as real paths), and was modified since awl started (by write,
/// edit, a command; a command that keeps the old time, as cp -p, tar x and rsync -a do, is not seen).
pub fn changedHere(path: []const u8) bool {
    var ab: [4096]u8 = undefined;
    var nb: [4096]u8 = undefined;
    var sb: [4096]u8 = undefined;
    const cwd = workdir(); // getcwd: already the real path
    const abs = sandbox.resolve(sandbox.absolute(path, cwd, &ab), &nb); // links followed, as the kernel would
    const sess = sandbox.resolve(std.fs.path.dirname(session.view_path) orelse "/nonexistent", &sb);
    const in = struct {
        fn f(p: []const u8, d: []const u8) bool {
            return d.len > 1 and std.mem.startsWith(u8, p, d) and (p.len == d.len or p[d.len] == '/');
        }
    }.f;
    if (!in(abs, cwd) or abs.len == cwd.len or in(abs, sess)) return false;
    var zb: [256]u8 = undefined;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, path), 0, .{ .MTIME = true }, &st)) != .SUCCESS) return false;
    return @as(i128, st.mtime.sec) * std.time.ns_per_s + st.mtime.nsec >= t0_ns;
}

pub const Tool = enum {
    read,
    write,
    edit,
    bash,
    fetch,
    todo,
    agent,
    agy,
    quota,
    advisor,
    propose_plan,
    question,

    fn on(tool: Tool) bool {
        return switch (tool) {
            .read, .write, .edit, .bash, .fetch => true,
            .todo => with_todo,
            .agent => !subagent,
            .agy => !subagent and agy.path.len > 0,
            .quota => !subagent and !sandbox.no_net and quota.gcp != null,
            .advisor => advisorOn(),
            .propose_plan, .question => interactive and !subagent,
        };
    }
    fn text(tool: Tool) []const u8 {
        return switch (tool) {
            .read => schema_read,
            .write => schema_write,
            .edit => schema_edit,
            .bash => schema_bash,
            .fetch => schema_fetch,
            .todo => schema_todo,
            .agent => schema_agent,
            .agy => schema_agy,
            .quota => schema_quota,
            .advisor => schema_advisor_a ++ schema_advisor_b,
            .propose_plan => schema_propose_plan,
            .question => schema_question,
        };
    }
    fn required(tool: Tool) []const u8 {
        const key = "\"required\":[";
        const s = tool.text();
        const at = (std.mem.lastIndexOf(u8, s, key) orelse return "") + key.len;
        return s[at..][0..std.mem.indexOfScalar(u8, s[at..], ']').?];
    }
    fn named(name: []const u8) ?Tool {
        const tool = std.meta.stringToEnum(Tool, name) orelse return null;
        return if (tool.on()) tool else null;
    }
};
const with_todo = !@import("build_options").no_todo; // -Dno_todo: an arena A/B variant (build.zig)
const schema_read =
    \\{"type":"function","function":{"name":"read","description":"Read a text file, a PDF or an image. The first line shown and every 10th line start with their number and an arrow (10→); the markers are not part of the file. Up to 2000 lines per call; a line over 2000 characters is cut. Without a limit, about 16 KB is shown per call. For large files, grep for what you need first, then read with offset/limit (1-based).","parameters":{"type":"object","properties":{"path":{"type":"string"},"offset":{"type":"integer"},"limit":{"type":"integer"}},"required":["path"]}}}
;
const schema_write =
    \\{"type":"function","function":{"name":"write","description":"Create or overwrite a file with the given content. Creates parent directories.","parameters":{"type":"object","properties":{"path":{"type":"string"},"content":{"type":"string"}},"required":["path","content"]}}}
;
const schema_edit =
    \\{"type":"function","function":{"name":"edit","description":"Replace exact text in a file. One change: old_string + new_string. Several changes in one file: edits, a list of {old_string, new_string}, each matched against the file as it was before this call; all apply or none do. Each old_string must occur exactly once; include enough context. Read the file first; leave out read's N→ line markers.","parameters":{"type":"object","properties":{"path":{"type":"string"},"old_string":{"type":"string"},"new_string":{"type":"string"},"replace_all":{"type":"boolean","description":"with old_string: replace every occurrence (renames)"},"edits":{"type":"array","items":{"type":"object","properties":{"old_string":{"type":"string"},"new_string":{"type":"string"}},"required":["old_string","new_string"]}}},"required":["path"]}}}
;
const schema_bash =
    \\{"type":"function","function":{"name":"bash","description":"Run a bash command in the working directory. Use it to list and search files too (ls, grep, rg, find). Returns stdout+stderr and exit code; long output keeps its first 8 KB and last 12 KB, and the full output is saved to a file named in the result. Default timeout 120 s; a command still running then is not killed: it continues as a background job and you get its output so far and its log file.","parameters":{"type":"object","properties":{"command":{"type":"string"},"timeout":{"type":"integer","description":"seconds"},"background":{"type":"boolean","description":"start it and return at once (watchers, long test runs, a server used only during this run); output goes to a log file; you are told when it exits. awl stops background jobs when it exits: detach what must keep running instead (setsid, all I/O redirected). Nothing started in the sandbox outlives awl: there, report how to start it"},"network":{"type":"boolean","description":"the command uses the network (install, git fetch or push, gh, a page); awl asks the user if it has to"}},"required":["command"]}}}
;
const schema_fetch =
    \\{"type":"function","function":{"name":"fetch","description":"Get a URL over http or https (GET, up to 5 redirects). An HTML page comes back as plain text. The text is saved to a file named in the result and shown as read shows a file (about 16 KB); read that file with offset/limit for more. The same network rules as bash with network: true.","parameters":{"type":"object","properties":{"url":{"type":"string"}},"required":["url"]}}}
;
const schema_todo =
    \\{"type":"function","function":{"name":"todo","description":"Checklist for long tasks with several distinct steps; skip it for quick fixes. Send the whole list every time. status: pending, doing, done or skip (put the reason in text). Keep exactly one item doing. The latest list always stays in context.","parameters":{"type":"object","properties":{"items":{"type":"array","items":{"type":"object","properties":{"text":{"type":"string"},"status":{"type":"string","enum":["pending","doing","done","skip"]}},"required":["text","status"]}}},"required":["items"]}}}
;
const schema_agent =
    \\{"type":"function","function":{"name":"agent","description":"Ask a subagent: a fresh awl that sees none of this conversation, reads and runs commands with the project read-only, and returns only its final answer, so its searching costs your context nothing. For broad searches across many files. Put everything it needs in prompt, and what the answer must contain. For a follow-up, pass the session its result named.","parameters":{"type":"object","properties":{"prompt":{"type":"string"},"session":{"type":"string"},"background":{"type":"boolean","description":"return an id at once; the answer comes later as a message"},"stop":{"type":"integer","description":"id of a background agent to stop"}}}}}
;
const schema_agy =
    \\{"type":"function","function":{"name":"agy","description":"Hand a task to agy, Google's Antigravity agent, which runs on the user's own Antigravity sign-in (a Gemini Enterprise seat, for example) instead of this model server. It works in this folder with its own tools, outside awl's sandbox, sees none of this conversation, and returns its final answer. What its own settings do not allow it asks the user, who sees the request here; never change agy's settings for it. Use it when the user asks for agy, Antigravity or Gemini, or wants work done on their seat. Put everything it needs in prompt. In plan mode it only reads. For a follow-up, pass the conversation its result named. To run this one call on another agy model than the session's default, pass model: only a name the user gave (when the user set agy's models, any other is refused); otherwise leave it out.","parameters":{"type":"object","properties":{"prompt":{"type":"string"},"conversation":{"type":"string"},"model":{"type":"string"}},"required":["prompt"]}}}
;
const schema_quota =
    \\{"type":"function","function":{"name":"quota","description":"Read-only: what the user's model accounts have used and how much is left (their own Google Cloud project: the user's tokens by day and model, the project's per-minute quota limits against the busiest minute of the last 24h, and how often it was throttled). Use it when the user asks about usage, quota, limits or cost, and before handing a large job to agy or another account when running out matters. window: 24h, 7d (default) or 30d.","parameters":{"type":"object","properties":{"window":{"type":"string","enum":["24h","7d","30d"]}}}}}
;
// The advisor tool's text is the only place the model learns when to ask: the system prompt is
// unchanged, so with no advisor set the request is byte for byte what it was.
const schema_advisor_a =
    \\{"type":"function","function":{"name":"advisor","description":"Ask a stronger model for a second opinion. It sees none of this conversation: put in question the goal, what you did, what you are unsure of, and the relevant code or diff; list the key files in files (their text is attached). Ask before you call a non-trivial change done; when the work touches security (auth, crypto, permissions, sandboxing, secrets, parsing untrusted input) or code many callers depend on; when two attempts at the same problem have failed; or before a design choice that is hard to undo. Not for lookups you can do yourself. At most
;
const schema_advisor_b =
    \\ calls per prompt you get. For a follow-up, pass the session its result named.","parameters":{"type":"object","properties":{"question":{"type":"string"},"files":{"type":"array","items":{"type":"string"}},"session":{"type":"string"}},"required":["question"]}}}
;
/// awl --sub: this awl is a subagent, and gets no agent or advisor tool of its own (one level deep), nor agy.
pub var subagent = false;
const schema_propose_plan =
    \\{"type":"function","function":{"name":"propose_plan","description":"Plan mode only: hand in your plan and ask the user to approve it. Call it once you have read the code involved and know what to change; not for a question that needs no change. If the user approves, you may change files at once and carry the plan out; if not, the result says what to change in it.","parameters":{"type":"object","properties":{"plan":{"type":"string","description":"the whole plan in Markdown, which the user reads on its own: a title, why, what changes in which files, the steps in order, and how the result is checked"}},"required":["plan"]}}}
;
const schema_question =
    \\{"type":"function","function":{"name":"question","description":"Ask the user one question, only when the answer changes what you do and neither the request nor the code settles it, such as a choice between two designs. Never to ask for permission: awl does that. The user picks an option or types an answer of their own.","parameters":{"type":"object","properties":{"question":{"type":"string","description":"one or two sentences"},"options":{"type":"array","items":{"type":"string"},"description":"2 to 4 short answers, the one you recommend first"}},"required":["question","options"]}}}
;
fn placeOf(comptime s: []const u8, comptime mark: []const u8) usize {
    @setEvalBranchQuota(100_000);
    return comptime std.mem.indexOf(u8, s, mark).?;
}
const jobs_end = "awl stops background jobs when it exits: detach what must keep running instead (setsid, all I/O redirected). Nothing started in the sandbox outlives awl: there, report how to start it";
const jobs_go_on = "a job still running when this run ends normally goes on without awl; a run that fails, is stopped or runs out of steps or time stops its jobs";
const sub_runs = "reads and runs commands with the project read-only, and returns only its final answer, so its searching costs your context nothing. For broad searches across many files.";
const sub_reads = "can only read files (commands run only in the OS sandbox, and there is none here), and returns only its final answer, so its reading costs your context nothing. For reading many files: it cannot search, so name them.";
fn addSchema(tool: Tool, out: *Buf) void {
    switch (tool) {
        .agent => if (sandbox.on) out.add(schema_agent) else {
            const at = comptime placeOf(schema_agent, sub_runs);
            out.add(schema_agent[0..at]);
            out.add(sub_reads);
            out.add(schema_agent[at + sub_runs.len ..]);
        },
        .bash => {
            const jobs_at = comptime placeOf(schema_bash, jobs_end);
            const after_last_property = comptime schema_bash.len - "},\"required\":[\"command\"]}}}".len;
            out.add(schema_bash[0..jobs_at]);
            out.add(if (jobs_outlive) jobs_go_on else jobs_end);
            out.add(schema_bash[jobs_at + jobs_end.len .. after_last_property]);
            if (@import("plan.zig").on) out.add(@import("plan.zig").schema_then);
            out.add(schema_bash[after_last_property..]);
        },
        .advisor => out.print("{s} {d}{s}", .{ schema_advisor_a, advisor.max, schema_advisor_b }),
        else => out.add(tool.text()),
    }
}
pub fn schema(out: *Buf) void {
    for (std.enums.values(Tool), 0..) |tool, i| if (tool.on()) {
        if (i > 0) out.add(if (i <= @intFromEnum(Tool.fetch)) ",\n" else ",");
        addSchema(tool, out);
    };
}

/// AWL_ADVISOR*: a second model the model may ask (the advisor tool). main.zig fills it.
pub const Advisor = struct {
    model: ?[]const u8 = null, // AWL_ADVISOR: a child awl on this model, read-only
    server: agents.Server = .{}, // AWL_ADVISOR_URL, _KEY, _KEY_CMD
    cmd: ?[]const u8 = null, // AWL_ADVISOR_CMD: a headless command instead (prompt on stdin, advice on stdout)
    max: usize = 3, // AWL_ADVISOR_MAX: calls per prompt
    used: usize = 0, // this prompt's calls (agent.zig resets it when a prompt starts)
    off: bool = false, // /advisor off: the tool stays in the request (no cache miss) and refuses
};
pub var advisor: Advisor = .{};
/// /advisor: the advisor setting, or a change to it (`arg`: MODEL, on, off); the reply in `out`.
/// The tool is in the request only when awl started with an advisor set: that request is built once.
pub fn advisorCommand(arg: []const u8, out: *Buf) void {
    const S = struct {
        var b: [256]u8 = undefined;
    };
    if (!advisorOn()) {
        out.add("advisor: none. Start awl with AWL_ADVISOR=MODEL (and AWL_ADVISOR_URL for another server) or AWL_ADVISOR_CMD; see docs/advisor.md");
        return;
    }
    if (std.mem.eql(u8, arg, "off")) advisor.off = true else if (std.mem.eql(u8, arg, "on")) advisor.off = false else if (arg.len > 0) {
        if (arg.len > S.b.len) {
            out.add("advisor: that model name is too long");
            return;
        }
        @memcpy(S.b[0..arg.len], arg);
        advisor.model = S.b[0..arg.len];
        advisor.cmd = null;
        advisor.off = false;
    }
    if (advisor.cmd) |c| out.print("advisor: command `{s}`", .{c}) else out.print("advisor: {s} at {s}", .{ advisor.model.?, advisor.server.url orelse "this server" });
    if (advisor.off) out.add(" · off (/advisor on)") else out.print(" · {d} of {d} calls left for this prompt (/advisor MODEL, off)", .{ advisor.max -| advisor.used, advisor.max });
}

/// The system prompt's line when an advisor is set (agent.zig).
pub const advisor_hint = "A stronger model is on call through the advisor tool. Before you call a change done that touches security (auth, tokens, crypto, file paths from users, permissions, secrets) or code many callers depend on, ask it to review, and act on what it finds.";

pub fn advisorOn() bool {
    return !subagent and advisor.max > 0 and (advisor.model != null or advisor.cmd != null);
}

// Argument parsing scratch: a reserved region, reset after each tool call.
var arg_region = Buf.init(512 << 20);
var arg_fba: std.heap.FixedBufferAllocator = undefined;
fn argAlloc() std.mem.Allocator {
    if (arg_region.base == null) _ = arg_region.extend(0);
    arg_fba = std.heap.FixedBufferAllocator.init(arg_region.base.?[0..arg_region.cap]);
    return arg_fba.allocator();
}
fn argFree() void {
    arg_region.len = arg_fba.end_index;
    arg_region.reset();
}

pub const Result = struct { ok: bool, open_items: ?usize = null, summary: [160]u8 = undefined, summary_n: usize = 0 };
/// Where the last run's own output starts in its `out`: after the finished background jobs' notices,
/// which come first (an AWL_PLAN guard reads only what the command printed).
pub var own_at: usize = 0;
pub var said_to: ?usize = null;

/// Record a one-line summary of the call and show it before the tool runs.
fn sum(r: *Result, name: []const u8, comptime f: []const u8, a: anytype) void {
    var full = Buf.init(1 << 20); // reserved: pages as the text needs them
    defer full.free();
    full.print(f, a);
    var sb = Buf.init(full.len + 1);
    defer sb.free();
    const short = ui.shorten(full.items(), sb.extend(full.len)); // paths under the project read as relative
    const s = r.summary[0..@min(short.len, r.summary.len)];
    @memcpy(s, short[0..s.len]);
    r.summary_n = s.len;
    for (r.summary[0..r.summary_n]) |*c| if (c.* == '\n') {
        c.* = ' ';
    };
    ui.tool(name, short);
    ui.toolInput(full.items());
}

/// Run tool `name` with JSON `args`. Output text goes to `out` (bounded), then the files the model read
/// that something else changed (reads.zig).
pub fn run(name: []const u8, args: []const u8, out: *Buf) error{Cancel}!Result {
    const eq = std.mem.eql;
    reads.begin();
    changes_at = null;
    const r = runTool(name, args, out) catch |e| {
        reads.check(&.{reads.words(argAlloc(), args)});
        argFree();
        return e;
    };
    if (said_to == null) said_to = out.len;
    // What a command did to a file it names is no news to the model, nor what the AWL_CHANGES note lists. A
    // command now in the background goes on: what it changes is told.
    if (!(eq(u8, name, "read") or eq(u8, name, "write") or eq(u8, name, "edit") or eq(u8, name, "todo"))) {
        defer argFree();
        reads.check(&.{ if (summary.ran == .background) "" else reads.words(argAlloc(), args), if (changes_at) |at| out.items()[at..] else "" });
    }
    if (!eq(u8, name, "todo")) reads.note(out, name, r.ok); // a checklist is carried over a reset as it is
    return r;
}
var changes_at: ?usize = null; // where the AWL_CHANGES note starts in this call's output

fn runTool(name: []const u8, args_in: []const u8, out: *Buf) error{Cancel}!Result {
    defer argFree();
    defer _ = sweepGuarded(out, false);
    verdict = .{};
    guard_ok = false;
    summary.ran = .not_run;
    _ = workdir();
    reapJobs(out, true);
    _ = sweepGuarded(out, false); // what the user made since the last call is theirs
    own_at = out.len;
    notes.truncate(0);
    said_to = null;
    agreed = null;
    const a = argAlloc();
    const eq = std.mem.eql;
    const tool = Tool.named(name);
    const awl_tool = tool == .read or tool == .write or tool == .edit or tool == .bash;
    const args = if (awl_tool) aliased(args_in, a) else args_in; // an MCP tool's file_path is its own name
    var r = Result{ .ok = false };
    const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed };
    if (tool == .read) {
        const p = std.json.parseFromSliceLeaky(struct { path: Str, offset: ?Int(usize) = null, limit: ?Int(usize) = null }, a, args, opts) catch return badArgs(out, name, args, &r);
        const path = p.path.v;
        sum(&r, name, "{s}", .{path});
        if (cannotBePath(path, out)) return r;
        r.ok = try read(path, if (p.offset) |o| o.v else 1, if (p.limit) |l| l.v else null, out, true);
        if (r.ok) files_read.note(path);
    } else if (tool == .write) {
        const p = std.json.parseFromSliceLeaky(struct { path: Str, content: Str }, a, args, opts) catch return badArgs(out, name, args, &r);
        const path = p.path.v;
        const content = p.content.v;
        sum(&r, name, "{s} ({d} lines)", .{ path, std.mem.count(u8, content, "\n") + @intFromBool(content.len > 0 and content[content.len - 1] != '\n') });
        ui.toolInput(path);
        if (cannotBePath(path, out) or outside(path, out)) return r;
        const was: ?Map = if (ui.oneshot and !agents.enabled) null else mapFile(path) catch null;
        defer if (was) |m| m.deinit();
        if (showsBefore(path)) ui.diff(path, if (was) |m| m.bytes else null, content, true);
        if (try guarded(name, path, out)) return r;
        if (!try gate(name, true, path, out)) return r;
        const saved = save(path);
        r.ok = saved.done(path, write(path, &.{content}, out));
        if (r.ok) files_changed.note(path);
        if (r.ok) ui.diff(path, if (was) |m| m.bytes else null, content, false);
        if (r.ok) glance.edited(if (was) |m| m.bytes else "", content);
        if (r.ok) out.print("wrote {d} bytes to {s}", .{ content.len, path });
    } else if (tool == .edit) {
        const E = struct { old_string: ?Str = null, new_string: ?Str = null, old: ?Str = null, new: ?Str = null, replace_all: ?std.json.Value = null };
        const p = std.json.parseFromSliceLeaky(struct { path: Str, old_string: ?Str = null, new_string: ?Str = null, old: ?Str = null, new: ?Str = null, replace_all: bool = false, edits: ?[]const E = null }, a, args, opts) catch return badArgs(out, name, args, &r);
        const path = p.path.v;
        if (cannotBePath(path, out) or outside(path, out)) {
            sum(&r, name, "{s}", .{path});
            return r;
        }
        var pairs: [max_edits]Pair = undefined;
        var n: usize = 0;
        if (opt(p.old_string) orelse opt(p.old)) |old| {
            pairs[0] = .{ .old = old, .new = opt(p.new_string) orelse opt(p.new) orelse return badArgs(out, name, args, &r) };
            n = 1;
        }
        for (p.edits orelse &.{}) |e| {
            if (n == max_edits) {
                out.print("too many edits in one call (max {d}); split them", .{max_edits});
                sum(&r, name, "{s}", .{path});
                return r;
            }
            pairs[n] = .{ .old = opt(e.old_string) orelse opt(e.old) orelse return badArgs(out, name, args, &r), .new = opt(e.new_string) orelse opt(e.new) orelse return badArgs(out, name, args, &r) };
            n += 1;
        }
        if (n == 0) return badArgs(out, name, args, &r);
        var all = p.replace_all;
        for (p.edits orelse &.{}) |e| switch (e.replace_all orelse .null) {
            .null => {},
            .bool => |b| all = all or b,
            .string => |x| if (std.mem.eql(u8, x, "true")) {
                all = true;
            } else if (!std.mem.eql(u8, x, "false")) return badArgs(out, name, args, &r),
            else => return badArgs(out, name, args, &r),
        };
        if (all and n > 1) {
            out.print("replace_all takes one old_string per call, and this call has {d}. No changes were made. Send each old_string to replace everywhere in a call of its own.", .{n});
            sum(&r, name, "{s} ({d} changes)", .{ path, n });
            ui.toolInput(path);
            return r;
        }
        if (all) {
            sum(&r, name, "{s} (all)", .{path});
            ui.toolInput(path);
            if (showsBefore(path) and !preview(path, pairs[0..1], true, out)) return r;
            if (try guarded(name, path, out)) return r;
            if (!try gate(name, true, path, out)) return r;
            const saved = save(path);
            r.ok = saved.done(path, replaceAll(path, pairs[0].old, pairs[0].new, out));
            if (r.ok) files_changed.note(path);
            return r;
        }
        if (n == 1) sum(&r, name, "{s}", .{path}) else sum(&r, name, "{s} ({d} changes)", .{ path, n });
        ui.toolInput(path);
        if (showsBefore(path) and !preview(path, pairs[0..n], false, out)) return r;
        if (try guarded(name, path, out)) return r;
        if (!try gate(name, true, path, out)) return r;
        const saved = save(path);
        r.ok = saved.done(path, editFile(path, pairs[0..n], out));
        if (r.ok) files_changed.note(path);
    } else if (tool == .todo) {
        const p = std.json.parseFromSliceLeaky(struct { items: []const struct { text: Str, status: Str = .{ .v = "pending" } } }, a, args, opts) catch return badArgs(out, name, args, &r);
        const n = todo(p.items, out) orelse {
            sum(&r, name, "not taken", .{});
            return r;
        };
        sum(&r, name, "{d}/{d} done", .{ n.done, n.of });
        glance.checklist(out.items()[own_at..]);
        r.ok = true;
        r.open_items = n.of - n.done;
    } else if (tool == .bash) {
        const p = std.json.parseFromSliceLeaky(struct { command: Str, timeout: ?Int(u32) = null, background: bool = false, network: bool = false }, a, args, opts) catch return badArgs(out, name, args, &r);
        defer {
            glance.commandRan(p.command.v, out.items()[@min(own_at, out.len)..]);
            tellPushes(out);
            gitlogin.drop();
        }
        ui.backgrounded = p.background;
        if (p.background) sum(&r, name, "&{s}", .{p.command.v}) else sum(&r, name, "{s}", .{p.command.v});
        ui.toolInput(p.command.v);
        if (p.network and sandbox.no_net) {
            out.add("not run: AWL_NETWORK=off: commands cannot use the network in this session, and nobody can approve it. Do without it: use what is installed and in the project.");
            refuse(.env);
            return r;
        }
        if (tooLong(p.command.v, out)) {
            refuse(.awl);
            return r;
        }
        const online = p.network and sandbox.on and (!sandbox.net or (mode == .plan and net_by_user));
        if (online) {
            if (p.background) {
                out.add("not run: a command with network cannot run in the background; run it in the foreground");
                refuse(.awl);
                return r;
            }
            gitlogin.prepare(p.command.v, workdir(), mode == .plan, if (sandbox.backend == .docker) .docker else if (mode == .full and !approve_safe) .full else if (ask == null) .nobody_asked else null) catch |e| {
                out.add("[interrupted by user]");
                return e;
            };
            if (!try networkApproved(name, p.command.v, out)) return r;
        } else {
            ask_command = p.command.v;
            defer ask_command = "";
            if (!try gate(name, false, p.command.v, out)) return r;
        }
        if (subagent and !sandbox.on and !sandbox.missing) { // nothing would keep the project read-only, and nobody approves each command
            out.add("not run: a subagent runs commands only in the OS sandbox, which is off (AWL_SANDBOX=off). Use read.");
            refuse(.env);
            return r;
        }
        if (!sandboxReady(out)) return r;
        // Plan mode: files are read-only for commands too (a sandbox of its own, the project
        // mounted read-only). Without the sandbox (AWL_SANDBOX=off) nothing can enforce that.
        const ro = mode == .plan and sandbox.on;
        if (ro and p.background) {
            out.add("not run: in plan mode a command runs with the project read-only and cannot stay in the background; run it in the foreground");
            refuse(.mode);
            return r;
        }
        const cmd = a.dupeZ(u8, p.command.v) catch return badArgs(out, name, args, &r);
        // /undo of the turn puts back what its commands changed (only the TUI has /undo)
        const track = !ro and !ui.oneshot;
        // AWL_CHANGES=on: list files this command created, changed or deleted. Skip plan-mode
        // commands and background jobs, as /undo does. Under -p, snapshot only when the setting is on.
        const note = undo.changes_on and !ro and !p.background;
        while (true) {
            if (track) undo.shellBefore() else if (note) undo.noteSnap();
            const again = if (online) changedSince(p.command.v) catch {
                _ = filesUnread(out);
                return r;
            } else false;
            if (!again) break;
            if (!try askNetwork(name, p.command.v, agreed.?.judged, null, out) or !sandboxReady(out)) return r;
        }
        var stopped = trackingStopped();
        var before: [40]u8 = undefined;
        const have_before = note and undo.copyLast(&before);
        if (track or note) treeSeen(0);
        if (p.background) {
            r.ok = startJob(cmd, out);
            if (track and r.ok) undo.notRecorded(undo.in_background);
            return r;
        }
        var tracked_after = false;
        defer if (track and !tracked_after) { // Cancel: still record the tree
            undo.shellAfter();
            treeSeen(1);
            _ = trackingStopped();
        };
        const av = [_:null]?[*:0]const u8{ "/bin/bash", "-c", cmd };
        net_once = online;
        if (online) gitlogin.start(if (verdict.by == .user) .user else if (mode == .full and verdict.by == .mode) .full else .none);
        verdict.login = gitlogin.lent_by;
        verdict.network = online; // the host network, for this command, by the user's yes
        ro_once = ro;
        defer net_once = false;
        defer ro_once = false;
        const base = out.len;
        // AWL_DEADLINE: no longer than the time left before the run's steps stop (at least 1 s); a command
        // still running then goes to the background as at its own timeout
        const asked = @as(u64, if (p.timeout) |x| x.v else 120) * 1000;
        const t_ms = if (@import("agent.zig").timeLeftMs()) |left| @min(asked, @max(left, 1000)) else asked;
        r.ok = try spawn(&av, t_ms, out, .bash, true, null);
        if (t_ms < asked and (summary.ran == .background or summary.ran == .timed_out)) tell(out, "\n[awl: that timeout was the time this run has left (AWL_DEADLINE), less a reserve for its final report]", .{});
        // git that changes AGENTS.md or skills (a reset, checkout, pull) stops on the guard
        const git = !ro and std.mem.indexOf(u8, p.command.v, "git ") != null;
        const upstream = gitlogin.upstreamUnsaved(out.items()[base..]);
        if ((sweepGuarded(out, git) or (!upstream and blockedGuarded(out.items()[base..]))) and git) guardedHint(out, p.command.v);
        if (!r.ok and failedOnHiddenDockerSocket(out.items()[base..])) dockerHint(out);
        if (upstream) out.add("\n[the push went through. Only its upstream was not saved, as .git/config is read-only here: nothing to do again; name the remote and branch in the next push or pull]");
        tellPushes(out);
        const advice = gitlogin.advice(out.items()[base..], online);
        if (advice.len > 0) {
            ui.note("no login for this command: {s}", .{advice});
            out.print("\n[no login for this command: {s}. Tell the user, and do not look for another way to log in]", .{advice});
        }
        if (online) {
            out.add(if (verdict.by == .safe) "\n[ran with network, allowed by the user's setting for commands that destroy nothing" else if (mode == .full) "\n[ran with network, allowed by full access mode" else "\n[ran with network, approved by the user for this command only");
            gitlogin.lent(out);
            out.add("]");
        }
        if (track) {
            undo.shellAfter();
            tracked_after = true;
            if (summary.ran == .background or verdict.job != null) undo.notRecorded(undo.in_background);
        } else if (have_before) undo.noteSnap();
        if (track or have_before) treeSeen(1);
        stopped = trackingStopped() or stopped;
        var after: [40]u8 = undefined;
        if (have_before and undo.copyLast(&after)) {
            changes_at = out.len;
            undo.appendChanges(out, &before, &after, &hadRead);
        } else if (note and (stopped or undo.tracks())) out.print("\n[awl could not see which files it changed{s}]", .{if (stopped) ", and does not look after later commands" else ""});
    } else if (tool == .agent) {
        const turn_t0 = sys.nowNs();
        const p = std.json.parseFromSliceLeaky(struct { prompt: ?Str = null, session: ?Str = null, background: bool = false, stop: ?Int(usize) = null }, a, args, opts) catch return badArgs(out, name, args, &r);
        if (p.stop) |id| {
            sum(&r, name, "stop {d}", .{id.v});
            r.ok = stopBg(id.v, out);
            return r;
        }
        const prompt = if (p.prompt) |x| x.v else "";
        ui.backgrounded = p.background;
        if (p.background) sum(&r, name, "&{s}", .{prompt}) else sum(&r, name, "{s}", .{prompt});
        ui.toolInput(prompt);
        const sp: ?[]const u8 = if (p.session) |x| x.v else null;
        if (agentInvalid(prompt, sp, out)) {
            verdict.status = .invalid;
            return r;
        }
        // One startAgents started passes here without a question (it starts only those); gate sets `by`.
        if (!try gate(name, false, prompt, out)) return r;
        // Started already with the others of this reply (startAgents), else now.
        var s = takeSub(args) orelse startSub(args, prompt, sp, out, false, 1) orelse return r;
        if (p.background) {
            r.ok = keepBg(&s, prompt, out);
            return r;
        }
        if (s.t0 < turn_t0) verdict.early_ms = (turn_t0 - s.t0) / std.time.ns_per_ms;
        r.ok = spawn(&.{null}, sub_ms, out, .agent, false, &s) catch |e| {
            endSub(&s, null);
            return e;
        };
        endSub(&s, out);
    } else if (tool == .advisor) {
        const p = std.json.parseFromSliceLeaky(struct { question: Str, files: ?[]const Str = null, session: ?Str = null }, a, args, opts) catch return badArgs(out, name, args, &r);
        sum(&r, name, "{s}", .{p.question.v});
        if (std.mem.trim(u8, p.question.v, " \t\r\n").len == 0) {
            out.add("not run: the question is empty; put the goal, what you did and what you are unsure of in it");
            verdict.status = .invalid;
            return r;
        }
        if (advisor.off) {
            out.add("not run: the user turned the advisor off for now (/advisor off). Decide with what you have.");
            verdict.status = .invalid;
            return r;
        }
        if (advisor.used >= advisor.max) {
            out.print("not run: the advisor has answered {d} times for this prompt, the most it may (AWL_ADVISOR_MAX). Decide with what you have.", .{advisor.max});
            verdict.status = .invalid;
            return r;
        }
        const sp: ?[]const u8 = if (advisor.cmd != null) null else if (p.session) |x| x.v else null;
        if (sp != null and agentInvalid(p.question.v, sp, out)) {
            verdict.status = .invalid;
            return r;
        }
        var q = Buf.init(1 << 20);
        defer q.free();
        const before_files = verdict;
        try advisorPrompt(p.question.v, p.files orelse &.{}, &q);
        verdict = before_files;
        var s = startSub(args, q.items(), sp, out, true, 1) orelse return r;
        advisor.used += 1;
        defer if (s.err >= 0) sys.close(s.err);
        r.ok = spawn(&.{null}, sub_ms, out, .agent, false, &s) catch |e| {
            endSub(&s, null);
            return e;
        };
        endSub(&s, out);
        if (!r.ok and s.err >= 0) { // the command failed: its stderr says why
            var eb: [4096]u8 = undefined;
            const n = linux.pread(s.err, &eb, eb.len, 0);
            if (linux.errno(n) == .SUCCESS and n > 0) {
                out.add("\n[AWL_ADVISOR_CMD stderr]\n");
                out.add(std.mem.trimEnd(u8, eb[0..n], "\n"));
            }
        }
        while (out.len > 0 and out.items()[out.len - 1] == '\n') out.truncate(out.len - 1); // a command's last newline
        out.print("\n[advisor: {d} of {d} calls left for this prompt]", .{ advisor.max - advisor.used, advisor.max });
    } else if (tool == .agy) {
        const p = std.json.parseFromSliceLeaky(struct { prompt: Str, conversation: ?Str = null, model: ?Str = null }, a, args, opts) catch return badArgs(out, name, args, &r);
        // The call's own model, else the session's (/agy model, AWL_AGY_MODEL); "" is agy's default.
        const own_t = if (p.model) |x| std.mem.trim(u8, x.v, " \t\r\n") else "";
        const own: ?[]const u8 = if (own_t.len > 0) own_t else null;
        const model = own orelse agy.defaultModel().name;
        sum(&r, name, "{s}{s}{s}", .{ model, if (model.len > 0) ": " else "", p.prompt.v });
        if (std.mem.trim(u8, p.prompt.v, " \t\r\n").len == 0 or p.prompt.v.len > agy.max_prompt) {
            out.add(if (p.prompt.v.len > agy.max_prompt) "not run: the prompt is over 100 KB; agy takes it as one argument. Shorten it, or write the details to a file in the project and name the file." else "not run: the prompt is empty; put the task and everything it needs in it");
            verdict.status = .invalid;
            return r;
        }
        const conv: ?[]const u8 = if (p.conversation) |x| (if (x.v.len > 0) x.v else null) else null;
        if (conv) |c| if (!agy.validConversation(c)) {
            out.add("not run: conversation must be the id an earlier agy result named (letters, digits, - _ . :)");
            verdict.status = .invalid;
            return r;
        };
        if (own) |m| if (!agy.validModel(m)) {
            out.add("not run: model must be an agy model name (letters, digits, - _ . : /, not starting with -); `agy models` lists them. Leave it out for the session's default.");
            verdict.status = .invalid;
            return r;
        };
        // The user's choice of model holds here, not only in the tool's description: the seat pays for it.
        if (own) |m| if (!agy.mayRun(m)) {
            out.print("not run: the user did not set {s} for agy. A call may run on: ", .{m});
            agy.addAllowed(out);
            out.add(". Leave model out for the first; only the user can change this (/agy model, AWL_AGY_MODEL, AWL_AGY_MODELS).");
            refuse(.env);
            return r;
        };
        // The approval shows the model the call runs on: it is what the seat is billed for.
        const shown = if (model.len > 0) (std.mem.concat(a, u8, &.{ model, ": ", p.prompt.v }) catch p.prompt.v) else p.prompt.v;
        if (!try gate(name, false, shown, out)) return r;
        const av = agy.argv(a, p.prompt.v, conv, own, mode == .plan) catch return badArgs(out, name, args, &r);
        const asks = try talkAgy(a, .{ .prompt = p.prompt.v, .conversation = conv, .model = model, .mode = agy.modeId(mode), .folder = workdir() }, out);
        r.ok = asks orelse try runAgy(a, av, model, out);
    } else if (tool == .propose_plan) {
        const p = std.json.parseFromSliceLeaky(struct { plan: Str }, a, args, opts) catch return badArgs(out, name, args, &r);
        const text = std.mem.trim(u8, p.plan.v, " \t\r\n");
        sum(&r, name, "{s}", .{propose.title(text)});
        ui.toolInput(text);
        if (text.len == 0 or text.len > propose.max_bytes) {
            out.print("not asked: the plan {s}", .{if (text.len == 0) "is empty" else "is over 32 KB: the user has to read it, so shorten it"});
            verdict.status = .invalid;
            return r;
        }
        r.ok = try proposePlan(text, out);
    } else if (tool == .question) {
        const p = std.json.parseFromSliceLeaky(struct { question: Str, options: []const Str }, a, args, opts) catch return badArgs(out, name, args, &r);
        const text = std.mem.trim(u8, p.question.v, " \t\r\n");
        sum(&r, name, "{s}", .{fit.row(text, std.math.maxInt(usize))});
        ui.toolInput(text);
        var options: [max_options][]const u8 = undefined;
        var bad = text.len == 0 or text.len > 2000 or p.options.len < 2 or p.options.len > max_options;
        if (!bad) for (p.options, options[0..p.options.len]) |o, *to| {
            to.* = std.mem.trim(u8, o.v, " \t\r\n");
            bad = bad or to.len == 0 or to.len > 400;
        };
        if (bad) {
            out.add("not asked: a question takes at most 2000 bytes and 2 to 4 options of at most 400 bytes each, none of them empty");
            verdict.status = .invalid;
            return r;
        }
        r.ok = try askQuestion(text, options[0..p.options.len], out);
    } else if (tool == .quota) {
        // Reads the user's own accounts with their own login and changes nothing: no approval. Its result
        // (the project's name and usage) goes to the model's server like any tool result.
        const p = std.json.parseFromSliceLeaky(struct { window: ?Str = null }, a, args, opts) catch return badArgs(out, name, args, &r);
        const w_s = if (p.window) |x| x.v else "7d";
        sum(&r, name, "{s}", .{w_s});
        const w = std.meta.stringToEnum(quota.Window, w_s) orelse {
            out.add("not run: window is 24h, 7d or 30d");
            verdict.status = .invalid;
            return r;
        };
        r.ok = quota.panel(w, out) catch |e| {
            out.add("[interrupted by user]");
            return e;
        };
    } else if (tool == .fetch) {
        const p = std.json.parseFromSliceLeaky(struct { url: Str }, a, args, opts) catch return badArgs(out, name, args, &r);
        sum(&r, name, "{s}", .{p.url.v});
        if (sandbox.no_net) {
            out.add("not run: AWL_NETWORK=off: nothing in this session can use the network, and nobody can approve it.");
            refuse(.env);
            return r;
        }
        if (sandbox.on and !sandbox.net) {
            if (!try networkApproved(name, p.url.v, out)) return r;
            verdict.network = true;
        } else if (!try gate(name, false, p.url.v, out)) return r;
        // The yes above was for this URL: a redirect to another site is followed only where fetch
        // runs without asking (Full access; the network on, or no sandbox, in a mode that does not ask).
        const any_site = if (sandbox.on and !sandbox.net) mode == .full else !modeAsks(false);
        r.ok = try fetch(p.url.v, out, any_site);
    } else if (mcp.tool(name)) |i| {
        sum(&r, name, "{s}", .{args});
        if (!try mcpApproved(name, args, out)) return r;
        sandbox.acting();
        r.ok = try mcp.call(i, args, out);
    } else {
        out.print("unknown tool: {s}", .{name});
        verdict.status = .unknown;
        // grep and find were tools until 2026-12; a model may still call them from an old session
        if (eq(u8, name, "grep") or eq(u8, name, "find")) out.add(". Search with bash instead: grep -rn, rg or find.") else toolList(out);
        if (eq(u8, name, "agy") and !subagent) out.add(" agy is not set up here: the user installs Antigravity's agy CLI (or sets AWL_AGY) and starts awl again.");
        if (std.mem.indexOf(u8, name, "__") != null) out.print(" MCP tools are offered only when their server started; {s}.", .{if (mcp.off_why.len > 0) mcp.off_why else "the user's /mcp shows why one did not"});
        sum(&r, name, "?", .{});
    }
    return r;
}

/// Say what is wrong so the model can fix the call in one step: not JSON (cut off?), or which fields are missing.
// ---- agy (Antigravity's CLI as a subagent; agy.zig finds it and reads its result) ----

/// agy's stderr for the call under way (a memfd), apart from its JSON on stdout.
var agy_err_fd: i32 = -1;
/// The exit status of the last command spawn waited for.
var last_exit: u32 = 0;
var agy_out = Buf.init(16 << 20);

var agy_talk: ?*agytalk.Talk = null;
var agy_in: i32 = -1;
var agy_reads_from: i32 = -1;
var agy_headless = false;
const agy_hello_ns = 30 * std.time.ns_per_s;
const agy_leave_ns = 3 * std.time.ns_per_s;

fn closeAgyIn() void {
    for ([_]*i32{ &agy_in, &agy_reads_from }) |fd| if (fd.* >= 0) {
        sys.close(fd.*);
        fd.* = -1;
    };
}

fn agySaid(b: []u8) []const u8 {
    if (agy_err_fd < 0) return "";
    const n = linux.pread(agy_err_fd, b.ptr, b.len, 0);
    return if (linux.errno(n) == .SUCCESS) b[0..n] else "";
}

fn spawnAgy(av: [*:null]const ?[*:0]const u8, out: *Buf) error{Cancel}!void {
    const m_rc = linux.memfd_create("awl-agy-stderr", linux.MFD.CLOEXEC);
    agy_err_fd = if (linux.errno(m_rc) == .SUCCESS) @intCast(m_rc) else -1;
    last_exit = 0;
    _ = spawn(av, sub_ms, &agy_out, .agy, false, null) catch |e| {
        out.add("[interrupted by user]");
        return e;
    };
}

fn agyDone() void {
    if (agy_err_fd >= 0) sys.close(agy_err_fd);
    agy_err_fd = -1;
    agy_out.reset();
}

fn mayAgy(q: agytalk.Request) agytalk.Verdict {
    switch (mode) {
        .full => return .yes_unasked,
        .plan => return .{ .no = "Plan mode: agy only reads" },
        else => {},
    }
    const f = ask orelse return .{ .no = "nobody to ask here: the user can run awl in a terminal, or with AWL_MODE=full" };
    ask_why = if (q.outside_agys_sandbox) "agy asks to run this outside its own sandbox too, as you (this once)." else "agy asks: it runs as you, outside awl's sandbox (this once).";
    ask_reason = "let agy go on";
    ask_command = "";
    asking_once = true;
    defer {
        asking_once = false;
        ask_why = "";
    }
    const was = verdict;
    defer verdict = was;
    return switch (askFor(f, "agy", "agy asks", q.text)) {
        .yes, .always => .yes,
        .no => .{ .no = "the user said no" },
        .cancel => .stop,
    };
}

fn talkAgy(a: std.mem.Allocator, want: agytalk.Want, out: *Buf) error{Cancel}!?bool {
    if (agy_headless) return null;
    const av = agy.acpArgv(a) catch return null;
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    _ = linux.fcntl(p[1], linux.F.SETFL, @as(u32, @bitCast(linux.O{ .ACCMODE = .WRONLY, .NONBLOCK = true })));
    agy_reads_from, agy_in = p;
    var talk = agytalk.Talk{ .want = want, .mayAgy = &mayAgy };
    defer talk.free();
    talk.begin();
    agy_talk = &talk;
    defer {
        agy_talk = null;
        closeAgyIn();
        agyDone();
    }
    try spawnAgy(av, out);
    if (talk.at == .hello) {
        agy_headless = true;
        ui.note("this agy cannot ask you ({s} acp did not answer): it declines what its settings do not allow. A newer Antigravity CLI asks here", .{agy.path});
        return null;
    }
    talk.ended(if (last_exit == agy.timed_out) "it ran past awl's 30 minutes for a subagent and was stopped; ask for a smaller step" else "agy stopped before it was done");
    var eb: [4096]u8 = undefined;
    const base = out.len;
    const failed = talk.failed.len > 0;
    const ok = agy.report(talk.result(), want.model, "", agySaid(&eb), 0, talk.denied.items(), out);
    if (talk.allowed_unasked.len > 0) out.print("\n[agy asked for this, and Full access allowed it:{s}]", .{talk.allowed_unasked.items()});
    endAgyReport(out, base, failed and std.ascii.indexOfIgnoreCase(talk.failed.items(), "quota") != null);
    return ok;
}

fn runAgy(a: std.mem.Allocator, av: [*:null]const ?[*:0]const u8, model: []const u8, out: *Buf) error{Cancel}!bool {
    defer agyDone();
    try spawnAgy(av, out);
    var eb: [4096]u8 = undefined;
    var fb: [1 << 16]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fb);
    const stdout = agy_out.items();
    // A long answer: parsed again with room for it (the arg region is reserved, not committed).
    const parsed = agy.parse(fba.allocator(), stdout) orelse agy.parse(a, stdout);
    const base = out.len;
    const ok = agy.report(parsed, model, stdout, agySaid(&eb), last_exit, "", out);
    endAgyReport(out, base, last_exit == 3);
    return ok;
}

fn endAgyReport(out: *Buf, base: usize, over_quota: bool) void {
    if (over_quota and quota.gcp != null and !sandbox.no_net) {
        out.add("\n[quota] ");
        quota.brief(out) catch {};
    }
    if (out.len >= out.cap) { // Buf stops at its capacity
        out.len = @min(out.len, base + out_cap - 400);
        out.len -= redact.edge(out.items()[base..]); // a key cut in two goes with the cut
        out.add("\n[… agy's answer was cut here; ask it for the rest in a follow-up (its conversation) …]");
    }
}

/// /agy: which agy, its model, whether it is signed in, and its quota.
pub fn agyInfo(out: *Buf) void {
    if (agy.path.len == 0) {
        out.print("no agy: {s}", .{if (agy.why_not.len > 0) agy.why_not else "Antigravity's agy CLI is not in ~/.local/bin, /usr/local/bin or /usr/bin (AWL_AGY=path names another)"});
        return;
    }
    out.print("agy: {s}{s}\n", .{ agy.path, if (subagent) " (not offered to a subagent)" else "" });
    agyModelLine(out);
    const login = [_:null]?[*:0]const u8{ agy.path.ptr, "login", "--status" };
    const usage = [_:null]?[*:0]const u8{ agy.path.ptr, "usage" };
    for ([_][*:null]const ?[*:0]const u8{ &login, &usage }, 0..) |av, i| {
        const base = out.len;
        _ = spawn(av, 15_000, out, .agy, false, null) catch return;
        if (out.len == base) out.add(if (i == 0) (if (last_exit == 0) "signed in" else "not signed in: run agy once and sign in") else "(no usage shown)");
        if (out.len > 0 and out.items()[out.len - 1] != '\n') out.byte('\n');
    }
    if (quota.gcp != null and !sandbox.no_net) {
        out.add("quota: ");
        quota.brief(out) catch {};
    }
}

fn agyModelLine(out: *Buf) void {
    const d = agy.defaultModel();
    if (!agy.modelsSet()) return out.print("model: {s} (a call can name one; /agy model NAME sets one)\n", .{d.from});
    out.print("model: {s}{s}{s}; a call may run on: ", .{ d.name, if (d.name.len > 0) ", by " else "", d.from });
    agy.addAllowed(out);
    out.byte('\n');
}

test "agyModelLine: says which models a call may run on" {
    const saved = sys.envp;
    defer sys.envp = saved;
    defer _ = agy.setModel(null);
    var o = Buf.init(1024);
    defer o.free();
    sys.envp = &.{};
    agyModelLine(&o);
    try std.testing.expectEqualStrings("model: agy's own default (a call can name one; /agy model NAME sets one)\n", o.items());
    sys.envp = &.{ "AWL_AGY_MODEL=m-1", "AWL_AGY_MODELS=m-2,m-1 m-3" };
    o.reset();
    agyModelLine(&o);
    try std.testing.expectEqualStrings("model: m-1, by AWL_AGY_MODEL; a call may run on: m-1, m-2, m-3\n", o.items());
    sys.envp = &.{};
    o.reset();
    agyModel("none", &o);
    try std.testing.expectEqualStrings("model: agy's own default, by /agy model none; a call may run on: agy's own default (no model)\n", o.items());
}

/// /agy model [NAME]: the model agy runs a call on when the call names none, for this session.
/// No NAME: that model and agy's list (`agy models`). `none`: agy's own default (no --model);
/// `default` goes back to AWL_AGY_MODEL.
pub fn agyModel(arg: []const u8, out: *Buf) void {
    if (arg.len == 0) {
        agyModelLine(out);
        if (agy.path.len == 0) {
            out.print("no agy: {s}", .{if (agy.why_not.len > 0) agy.why_not else "Antigravity's agy CLI is not installed"});
            return;
        }
        const models = [_:null]?[*:0]const u8{ agy.path.ptr, "models" };
        const base = out.len;
        const ran = if (spawn(&models, 15_000, out, .agy, false, null)) |_| true else |_| false;
        if (!ran) {
            out.add("agy models could not run");
        } else if (out.len == base) {
            if (last_exit == 0) out.add("(agy models listed none)") else out.print("agy models failed (exit {d}; /agy shows whether it is signed in)", .{last_exit});
        }
        if (out.items()[out.len - 1] != '\n') out.byte('\n');
        out.add("/agy model NAME sets one for this session; /agy model none uses agy's own; /agy model default goes back to AWL_AGY_MODEL");
        return;
    }
    if (std.mem.eql(u8, arg, "default")) {
        _ = agy.setModel(null);
    } else if (std.mem.eql(u8, arg, "none")) {
        _ = agy.setModel("");
    } else if (!agy.setModel(arg)) {
        out.print("not a model name: {s} (letters, digits, - _ . : /, not starting with -; /agy model lists them)", .{arg});
        return;
    }
    agyModelLine(out);
}

// ---- subagents (the agent tool) ----
// One is a child awl (`awl --sub -r FILE`, the prompt on stdin) that runs in plan mode in a
// session file of its own; stdout is its final answer. When a reply asks for several, they all
// start before the first is waited for (startAgents), so they run at once; each result still
// comes back in its call's place. A subagent session runs one call at a time: the subagent holds the
// lock on its file that every awl holds on the session it writes (session.load).

pub const sub_ms = 30 * 60 * 1000;
const Sub = struct { args: []const u8, pid: linux.pid_t, fd: i32, from: u64, t0: u64, file_b: [512]u8 = undefined, file_n: usize = 0, err: i32 = -1, share: u64 = 0 };
var subs: [16]Sub = undefined; // started by startAgents, not yet waited for
var subs_n: usize = 0;
var sub_now: ?*const Sub = null; // the one spawn waits on

/// A subagent this awl started and has not taken the answer of.
pub const Child = struct { path: []const u8, pid: linux.pid_t, t0: u64 };

/// The subagents under way, in the order they started (the advisor's too, when it is an awl).
pub fn children(out: []Child) []Child {
    var n: usize = 0;
    const C = struct {
        fn add(o: []Child, k: *usize, s: *const Sub) void {
            if (s.file_n == 0 or k.* == o.len) return;
            for (o[0..k.*]) |x| if (x.pid == s.pid) return; // a background one whose answer is being read
            var i = k.*;
            while (i > 0 and o[i - 1].t0 > s.t0) : (i -= 1) o[i] = o[i - 1];
            o[i] = .{ .path = s.file_b[0..s.file_n], .pid = s.pid, .t0 = s.t0 };
            k.* += 1;
        }
    };
    if (sub_now) |s| C.add(out, &n, s);
    for (subs[0..subs_n]) |*s| C.add(out, &n, s);
    for (&bg) |*b| if (b.id != 0) C.add(out, &n, &b.sub);
    return out[0..n];
}

/// Whether `name` is a tool this awl offers (as run() takes it) or a connected MCP server's: for a call
/// written as text.
pub fn isTool(name: []const u8) bool {
    return Tool.named(name) != null or mcp.tool(name) != null;
}

/// The tools this awl offers, as an unknown tool's result names them: a subagent has no agent tool.
fn toolList(out: *Buf) void {
    var on: [std.enums.values(Tool).len][]const u8 = undefined;
    var n: usize = 0;
    for (std.enums.values(Tool)) |tool| if (tool.on()) {
        on[n] = @tagName(tool);
        n += 1;
    };
    out.add(". The tools are ");
    for (on[0..n], 0..) |name, i| out.print("{s}{s}", .{ if (i == 0) "" else if (i + 1 == n) " and " else ", ", name });
    out.byte('.');
}

const advisor_preamble =
    \\You are advising another coding agent, a smaller model working in this project, which asked you the question below. You see only what it wrote here and the files attached; you may read more of the project, read-only. Answer directly: your recommendation, the risks or bugs you see (with file:line where you can), and what it should verify before calling the work done. Say plainly if its plan is sound. Do not edit files.
;

/// The advisor's prompt: the preamble, the question, then each of `files` as read shows it (the same
/// path checks and size cap), up to 8 files. Redacted as a tool result is: it leaves for another model.
fn advisorPrompt(question: []const u8, files: []const Str, out: *Buf) error{Cancel}!void {
    out.add(advisor_preamble);
    out.add("\n\n<question>\n");
    out.add(question);
    out.add("\n</question>");
    var tb = Buf.init(1 << 20);
    defer tb.free();
    for (files[0..@min(files.len, 8)]) |f| {
        tb.reset();
        _ = try read(f.v, 1, null, &tb, false); // a failure says why, and that goes along too
        out.add("\n\n<file path=\"");
        xmlAttr(out, f.v);
        out.add("\">\n");
        out.add(tb.items());
        out.add("\n</file>");
    }
    if (files.len > 8) out.print("\n\n({d} more files were named; only the first 8 are attached)", .{files.len - 8});
    if (redact.on) out.len = redact.scan(out.items()).len;
}

fn xmlAttr(out: *Buf, s: []const u8) void {
    for (s) |c| switch (c) {
        '&' => out.add("&amp;"),
        '<' => out.add("&lt;"),
        '"' => out.add("&quot;"),
        else => out.byte(c),
    };
}

/// Why an agent call cannot run (into `out`), or false.
fn agentInvalid(prompt: []const u8, sess: ?[]const u8, out: *Buf) bool {
    if (std.mem.trim(u8, prompt, " \t\r\n").len == 0) {
        out.add("not run: the prompt is empty; put the task and everything it needs in it");
        return true;
    }
    const sp = sess orelse return false;
    if (session.isChild(sp, session.path)) return false;
    out.print("not run: {s} is not a subagent of this session; pass the session an agent result here named, or leave session out", .{sp});
    return true;
}

fn subEnv(ce: *agents.ChildEnv, adv: bool, share: u64) ?[*:null]const ?[*:0]const u8 {
    const agent = @import("agent.zig");
    const whole = agent.budget_tokens;
    defer agent.budget_tokens = whole;
    agent.budget_tokens = share;
    if (adv) return agents.childEnvAt(ce, advisor.model orelse agent.cfg.model, "plan", true, advisor.server);
    return agents.childEnv(ce, agent.cfg.model, "plan", true);
}

/// Fork the subagent for one agent call: its session file (`sess`, else a new one linked to ours),
/// refused while another run of it is under way; the prompt in a memfd on its stdin (no 128 KiB argv limit, and not in
/// /proc/PID/cmdline). Null when it cannot start; why is in `out`.
/// `adv`: the advisor, a child awl on AWL_ADVISOR at its own server, or AWL_ADVISOR_CMD (no session).
/// `k`: how many start together, this one included; they share the token budget (AWL_BUDGET_TOKENS).
fn startSub(args: []const u8, prompt: []const u8, sess: ?[]const u8, out: *Buf, adv: bool, k: usize) ?Sub {
    sandbox.acting();
    var s = Sub{ .args = args, .pid = 0, .fd = -1, .from = 0, .t0 = sys.nowNs() };
    const cmd: ?[]const u8 = if (adv) advisor.cmd else null;
    if (cmd != null) {} else if (sess) |x| {
        if (x.len >= s.file_b.len) return null; // isChild passed: a path in the sessions folder
        @memcpy(s.file_b[0..x.len], x);
        s.file_n = x.len;
    } else s.file_n = (session.newChild(&s.file_b, session.path) orelse {
        out.add("not run: the subagent's session file could not be made (set HOME or XDG_STATE_HOME)");
        return null;
    }).len;
    const file = s.file_b[0..s.file_n];
    var started = false;
    defer if (!started and cmd == null and sess == null) {
        var ub: [513]u8 = undefined;
        _ = linux.unlink(sys.z(&ub, file));
    };
    var cb: [4200]u8 = undefined;
    const cmd_z: [:0]const u8 = if (cmd) |c| std.fmt.bufPrintZ(&cb, "{s}", .{c}) catch {
        out.add("not run: AWL_ADVISOR_CMD is too long");
        return null;
    } else "";
    // Two runs at once would interleave its turns (user, user, assistant, assistant). The subagent locks
    // its file as it loads it, so the parent holds no lock of its own (the child would be refused): a run
    // under way holds it, and one started by this reply may not have taken it yet.
    var busy = cmd == null and session.locked(file);
    if (cmd == null) for (subs[0..subs_n]) |*o| {
        busy = busy or std.mem.eql(u8, o.file_b[0..o.file_n], file);
    };
    if (cmd == null) for (&bg) |*o| {
        busy = busy or (o.id != 0 and std.mem.eql(u8, o.sub.file_b[0..o.sub.file_n], file));
    };
    if (busy) {
        out.add("not run: that subagent is answering another call; ask it again once that result is back");
        return null;
    }
    s.from = if (cmd == null) session.size(file) else 0;
    var zb: [513]u8 = undefined;
    const file_z = sys.z(&zb, file);
    const m_rc = linux.memfd_create("awl-prompt", linux.MFD.CLOEXEC);
    var p: [2]i32 = .{ -1, -1 };
    if (linux.errno(m_rc) != .SUCCESS or linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) {
        if (linux.errno(m_rc) == .SUCCESS) sys.close(@intCast(m_rc));
        out.add("not run: no memfd or pipe for the subagent");
        return null;
    }
    const m: i32 = @intCast(m_rc);
    defer sys.close(m);
    // AWL_ADVISOR_CMD's stderr: kept aside, and shown only when the command fails (a CLI's notices,
    // such as a login that expires soon, are not advice).
    if (cmd != null) {
        const e_rc = linux.memfd_create("awl-advisor-err", linux.MFD.CLOEXEC);
        if (linux.errno(e_rc) == .SUCCESS) s.err = @intCast(e_rc);
    }
    if (cmd == null) s.share = @import("agent.zig").subShare(k); // a command's tokens are not known
    var ce: agents.ChildEnv = .{};
    defer ce.free();
    const env = if (cmd == null) subEnv(&ce, adv, s.share) else null;
    const written = sys.writeAll(m, prompt);
    const why: []const u8 = if (std.meta.isError(written)) "the subagent's prompt could not be passed on whole" else if (cmd != null and linux.errno(linux.access("/bin/sh", linux.X_OK)) != .SUCCESS) "AWL_ADVISOR_CMD could not start: /bin/sh is missing" else if (cmd == null and env == null) "the subagent could not start (its environment or the model name is too large)" else "";
    if (why.len > 0) {
        for ([_]i32{ p[0], p[1], s.err }) |f| if (f >= 0) sys.close(f);
        out.print("not run: {s}", .{why});
        return null;
    }
    _ = linux.lseek(m, 0, linux.SEEK.SET);
    const parent = linux.getpid();
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        sys.close(p[0]);
        sys.close(p[1]);
        if (s.err >= 0) sys.close(s.err);
        out.add("not run: fork failed");
        return null;
    }
    if (pid_rc == 0) {
        _ = linux.setsid(); // own session and process group: no terminal, one kill stops it all
        const devnull = linux.open("/dev/null", .{}, 0);
        _ = linux.dup2(m, 0);
        _ = linux.dup2(p[1], 1);
        // its progress; stdout is its final answer or its error
        _ = linux.dup2(if (s.err >= 0) s.err else @intCast(devnull), 2);
        // A subagent whose parent awl dies (even by SIGKILL) gets SIGINT: it stops its command and exits.
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.INT), 0, 0, 0);
        if (linux.getppid() != parent) linux.exit_group(0);
        sys.unblockAll();
        if (cmd != null) {
            // The user's own command (AWL_ADVISOR_CMD), run as they would run it: their environment
            // without awl's settings, outside the sandbox. The model's text reaches it on stdin only.
            const sh = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd_z.ptr };
            var envb: [1024]?[*:0]const u8 = undefined;
            _ = linux.execve(sh[0].?, &sh, sys.childEnvp(sys.envp, &envb));
            sys.writeAll(1, "AWL_ADVISOR_CMD could not start: /bin/sh is missing") catch {};
            linux.exit_group(127);
        }
        // trusted as this awl is: it gets the project's AGENTS.md and skills only when this one did
        const av = [_:null]?[*:0]const u8{ "/proc/self/exe", "--sub", "-r", file_z, if (@import("skills.zig").project_trusted) "--trust" else null };
        _ = linux.execve(av[0].?, &av, env.?);
        sys.writeAll(1, "the subagent could not start (its environment or the model name is too large)") catch {};
        linux.exit_group(127);
    }
    sys.close(p[1]);
    s.pid = @intCast(pid_rc);
    s.fd = p[0];
    @import("agent.zig").granted += s.share;
    started = true;
    return s;
}

/// A started subagent's run is over: count its tokens as this run's
/// (--output-format json), also when it was stopped. With `out`, the result names the session.
fn endSub(s: *Sub, out: ?*Buf) void {
    @import("agent.zig").granted -= s.share; // what it used is counted instead
    s.share = 0;
    if (s.file_n == 0) return; // AWL_ADVISOR_CMD: no session, no count
    const file = s.file_b[0..s.file_n];
    const u = session.usageSince(file, s.from);
    @import("agent.zig").countSub(u.in, u.out, u.cached, u.requests);
    const o = out orelse return;
    if (u.requests == 0) return; // it never reached the model: nothing to follow up
    o.print("\n[subagent: {d} requests, {d} tokens in, {d} out; session (pass it as session for a follow-up): {s}]", .{ u.requests, u.in, u.out, file });
}

fn takeSub(args: []const u8) ?Sub {
    for (subs[0..subs_n], 0..) |*s, i| if (s.args.ptr == args.ptr and s.args.len == args.len) {
        const x = s.*;
        subs[i] = subs[subs_n - 1];
        subs_n -= 1;
        return x;
    };
    return null;
}

/// SIGINT: a subagent stops its own command, as awl does on Ctrl-C, and exits. SIGKILL alone
/// would leave that command running (a process group of its own). True once it is reaped.
fn interrupt(pid: linux.pid_t, status: *u32) bool {
    _ = linux.kill(pid, .INT);
    var tries: usize = 0;
    while (tries < 40) : (tries += 1) {
        const rc = linux.wait4(pid, status, 1, null); // WNOHANG
        if (linux.errno(rc) == .SUCCESS and rc == pid) return true;
        sys.nap(&.{ .sec = 0, .nsec = 25 * std.time.ns_per_ms });
    }
    return false;
}

/// Agent calls at the head of `calls` (the rest of a reply, from an agent call on).
pub fn agentRun(calls: anytype) usize {
    for (calls, 0..) |*c, i| if (!std.mem.eql(u8, c.name.get(), "agent")) return i;
    return calls.len;
}

/// When a reply's calls reach an agent call: start it and the agent calls right after it, so
/// they run at once (not past another call: that one may write what they read). Only two or
/// more, and only when none needs a yes (a question is asked per call, in order); a call that
/// cannot start here runs, and says why, in its turn.
pub fn startAgents(rest: anytype) void {
    if (subagent) return;
    const calls = rest[0..agentRun(rest)];
    if (calls.len < 2 or (modeAsks(false) and !planSandboxChangesNothing() and !(mode == .plan and ask == null))) return;
    var scratch = Buf.init(64 << 10);
    defer scratch.free();
    for (calls, 0..) |*c, i| {
        if (subs_n == subs.len) break;
        defer argFree();
        const args = c.args.items();
        const p = std.json.parseFromSliceLeaky(struct { prompt: Str, session: ?Str = null }, argAlloc(), args, .{ .ignore_unknown_fields = true, .allocate = .alloc_if_needed }) catch continue;
        const sp: ?[]const u8 = if (p.session) |x| x.v else null;
        scratch.reset();
        if (agentInvalid(p.prompt.v, sp, &scratch)) continue;
        subs[subs_n] = startSub(args, p.prompt.v, sp, &scratch, false, calls.len - i) orelse continue;
        subs_n += 1;
    }
}

/// After a reply's tool calls (or an interrupt among them): stop the subagents started for calls
/// that never ran, and count their tokens.
pub fn stopAgents() void {
    while (subs_n > 0) {
        subs_n -= 1;
        halt(&subs[subs_n]);
        endSub(&subs[subs_n], null);
    }
}

/// Stop a started subagent (SIGINT, then SIGKILL) and reap it.
fn halt(s: *Sub) void {
    var status: u32 = 0;
    if (!interrupt(s.pid, &status)) {
        _ = linux.kill(-s.pid, .KILL);
        _ = linux.kill(s.pid, .KILL);
        while (linux.errno(linux.wait4(s.pid, &status, 0, null)) == .INTR) {}
    }
    _ = linux.kill(-s.pid, .KILL);
    sys.close(s.fd);
}

// Background agents (agent with background=true): the subagent runs while the model works on; its
// answer is a notice like a background job's exit (reapJobs). They share the jobs' ids.
const Bg = struct { sub: Sub = undefined, id: usize = 0, session: session.Place = .{}, what: [60]u8 = undefined, what_n: usize = 0, call: u32 = 0 };
var bg: [8]Bg = [_]Bg{.{}} ** 8;

fn keepBg(s: *Sub, prompt: []const u8, out: *Buf) bool {
    const slot = for (&bg) |*b| {
        if (b.id == 0) break b;
    } else {
        halt(s);
        endSub(s, null);
        out.print("not run: too many background agents ({d}); stop one with agent stop first", .{bg.len});
        refuse(.awl);
        return false;
    };
    job_seq += 1;
    s.args = ""; // the call's arguments are freed after the call; takeSub must never match it
    verdict.job = job_seq;
    verdict.status = .background;
    slot.* = .{ .sub = s.*, .id = job_seq, .session = session.here(), .call = ui.tool_id };
    slot.what_n = startOf(prompt, &slot.what);
    for (slot.what[0..slot.what_n]) |*c| if (c.* == '\n') {
        c.* = ' ';
    };
    out.print("started background agent {d}; its answer comes as a message when it is done: do not wait or poll for it. Stop it with agent stop={d}.", .{ job_seq, job_seq });
    return true;
}

fn stopBg(id: usize, out: *Buf) bool {
    for (&bg) |*b| if (b.id == id and id != 0) {
        halt(&b.sub);
        out.print("stopped background agent {d}", .{id});
        endSub(&b.sub, out);
        jobEnded(b.id, &b.session, true, null);
        b.id = 0;
        return true;
    };
    out.print("no background agent {d} is running (a finished one's answer has already come)", .{id});
    return false;
}

/// Stop every background agent and count its tokens.
pub fn stopBgAll() void {
    for (&bg) |*b| if (b.id != 0) {
        halt(&b.sub);
        if (!ui.crashed) endSub(&b.sub, null);
        b.id = 0;
    };
}

/// A background agent whose answer is ready (its pipe readable or closed): read it into `out`.
fn finishBg(b: *Bg, out: *Buf) void {
    var s = b.sub;
    s.t0 = sys.nowNs(); // spawn's deadline counts from here: the answer is already written
    const done = "is done; its answer:";
    const failed = "has failed; it said:"; // as long as `done`: it takes its place once the exit is known
    comptime std.debug.assert(done.len == failed.len);
    out.print("[background agent {d} ({s}) ", .{ b.id, b.what[0..b.what_n] });
    const at = out.len;
    out.add(done ++ "]\n");
    const ok = spawn(&.{null}, sub_ms, out, .agent, false, &s) catch false;
    if (!ok and out.len >= at + failed.len) @memcpy(out.items()[at..][0..failed.len], failed);
    addEnd(.{ .id = b.id, .agent = true, .how = if (ok) .done else .failed, .call = b.call }, b.what[0..b.what_n]);
    endSub(&s, out);
    out.add("\n");
    jobEnded(b.id, &b.session, true, @intFromBool(!ok));
    b.id = 0;
}

fn bgReady(b: *const Bg) bool {
    var f = [1]linux.pollfd{.{ .fd = b.sub.fd, .events = linux.POLL.IN, .revents = 0 }};
    return (sys.check(sys.poll(&f, 1, 0)) catch 0) > 0;
}

const approve = @import("approve.zig");
const sandbox = @import("sandbox.zig");
const summary = @import("summary.zig");
const session = @import("session.zig");
const agents = @import("agents.zig");
const glance = @import("glance.zig");

pub fn workdir() []const u8 {
    const last_known = struct {
        var b: [4096]u8 = .{0} ** 4096;
    };
    const p = std.mem.sliceTo(&last_known.b, 0);
    if (linux.errno(linux.getcwd(&last_known.b, last_known.b.len)) == .SUCCESS) return std.mem.sliceTo(&last_known.b, 0);
    const made_again = p.len > 0 and linux.errno(linux.chdir(@ptrCast(&last_known.b))) == .SUCCESS;
    return if (made_again) p else ".";
}

fn cannotBePath(path: []const u8, out: *Buf) bool {
    const can = path.len < 4096 and std.mem.indexOfScalar(u8, path, 0) == null;
    if (!can) out.add("invalid path: it is over 4095 bytes or has a NUL byte in it");
    return !can;
}

fn deadLink(path: []const u8, out: *Buf) bool {
    var ab: [4096]u8 = undefined;
    var zb: [4097]u8 = undefined;
    var to: [1]u8 = undefined;
    const p = sys.z(&zb, sandbox.absolute(path, workdir(), &ab));
    if (linux.errno(linux.readlink(p, &to, to.len)) != .SUCCESS) return false;
    const fd = sys.open(p, .{ .PATH = true, .CLOEXEC = true }, 0) catch |why| {
        out.print("not written: {s} is a link ", .{path});
        if (why == error.NotFound) out.add("to a file that does not exist") else out.print("that cannot be followed ({s})", .{@tagName(sys.last_errno)});
        out.add("; write to the path it should lead to, or remove the link first");
        return true;
    };
    sys.close(fd);
    return false;
}

/// write/edit outside what the sandbox allows: refuse, and say what is writable.
fn outside(path: []const u8, out: *Buf) bool {
    var ab: [4096]u8 = undefined;
    var nb: [4096]u8 = undefined;
    const abs = sandbox.resolve(sandbox.absolute(path, workdir(), &ab), &nb);
    if (deadLink(path, out)) return true;
    if (sandbox.userHidden(abs)) {
        var wb: [4400]u8 = undefined;
        out.print("not written: {s} {s}", .{ path, sandbox.whyHidden(abs, &wb) });
        refuse(.sandbox);
        return true;
    }
    if (sandbox.writable(abs)) return false;
    out.print("not written: {s} is outside the sandbox (writable: the project {s}, /tmp, build caches; the user can add AWL_SANDBOX_WRITE=dir)", .{ abs, sandbox.root });
    refuse(.sandbox);
    return true;
}

pub var notes = Buf.init(16 << 10);
pub fn tell(out: *Buf, comptime f: []const u8, a: anytype) void {
    out.print(f, a);
    notes.print(f, a);
    notes.byte('\n');
}

/// After every tool call: a guarded path a command created is moved aside (sandbox.sweepGuarded).
/// true: one was there. git: the guarded-git hint follows, which says what to do instead.
pub fn sweepGuarded(out: ?*Buf, git: bool) bool {
    var moved: [sandbox.guarded.len][]const u8 = undefined;
    var stuck: [sandbox.guarded.len][]const u8 = undefined;
    var back: [sandbox.guarded.len][]const u8 = undefined;
    var n_stuck: usize = 0;
    var n_back: usize = 0;
    if (sandbox.watchUnsaid()) hideStopped(null); // a process an earlier command left could still write then
    if (sandbox.blindBy()) |k| ui.note("no more file watches for awl: other programs use up {s} (sudo sysctl {s}=N raises it). Commands run, and awl looks 20 times a second whether a file it keeps read-only was replaced", .{ k, k });
    if (sandbox.abstractReachableUnsaid()) ui.note("awl cannot close the host's abstract Unix sockets to commands here (that takes Linux 6.12 with Landlock): a command that runs with the network can connect to them, an X server's for example", .{});
    var busy = agentsRunning() > 0;
    for (jobs) |j| busy = busy or j.pid != 0;
    const n_moved = sandbox.sweepGuarded(&moved, &stuck, &n_stuck, &back, &n_back, busy);
    for (back[0..n_back]) |g| {
        for (sandbox.guarded, sandbox.changed) |x, c| {
            if (c and std.mem.eql(u8, x, g)) break;
        } else {
            ui.note("{s} is there again, and a command or background job was running: awl cannot tell whether you or it made it, so it stays, and is read-only to commands from now on. Look at it before you use git here again", .{g[1..]});
            if (out) |o| tell(o, "\n[awl: {s} is there again and read-only to commands from now on; the sandbox was restarted, so background jobs ended.]", .{g[1..]});
            continue;
        }
        ui.note("{s} was a link and was replaced or removed while a command or background job was running: awl cannot tell whether you or it did that, so it stays as it is; what is there is read-only to commands from now on. Look at it before you use git here again", .{g[1..]});
        if (out) |o| tell(o, "\n[awl: the link {s} was replaced or removed; what is there is read-only to commands from now on. The sandbox was restarted, so background jobs ended.]", .{g[1..]});
    }
    for (moved[0..n_moved]) |g| {
        ui.note("{s} was not there and appeared while a command could run; moved to {s}.awl-refused… (git config, hooks and other tools' settings start programs outside the sandbox; AGENTS.md and skills instruct later sessions). If you made it, move it back", .{ g[1..], g[1..] });
        if (out) |o| tell(o, "\n[awl moved {s} aside ({s}.awl-refused…): a command may not create it.{s}]", .{ g[1..], g[1..], if (git) "" else " write or edit it instead, in a terminal session, where the user approves it." });
    }
    for (stuck[0..n_stuck]) |g| {
        ui.note("WARNING: a command created {s} and awl could not move it aside. Check it before you use git here or start another session.", .{g[1..]});
        if (out) |o| tell(o, "\n[awl could not move {s} aside: a command may not create it. Tell the user to check and remove it.]", .{g[1..]});
    }
    return n_moved + n_stuck > 0;
}

/// Did the command fail on a guarded path? Replacing a read-only mount (unlink, rename) is EBUSY;
/// writing in one (an .agents that already exists) is EROFS.
fn blockedGuarded(text: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "Device or resource busy") == null and std.mem.indexOf(u8, line, "Read-only file system") == null) continue;
        for (sandbox.guarded) |g| {
            if (std.mem.eql(u8, g, "/.git") or std.mem.eql(u8, g, "/HEAD")) continue; // too broad: .git/index, .git/HEAD are writable
            if (std.mem.indexOf(u8, line, g[1..]) != null) return true;
        }
        if (sandbox.namesLock(line)) return true;
    }
    return false;
}

/// One plain git invocation: safe to quote back as a command to run outside the sandbox.
/// Not one with options before the subcommand: -c, --config-env, --exec-path and -C make git run a program.
fn simpleGit(cmd: []const u8) bool {
    if (!std.mem.startsWith(u8, cmd, "git ") or cmd.len > 300 or std.mem.indexOfAny(u8, cmd, ";&|$`><") != null) return false;
    for (cmd) |c| if (c < 0x20 or c == 0x7f) return false; // ui.note prints it raw
    const sub = std.mem.trimStart(u8, cmd[4..], " ");
    return sub.len > 0 and sub[0] != '-';
}

/// A git command stopped by the guard: the one step that ends it is the user's own run, outside the sandbox.
/// The command is quoted only when it is one plain git invocation (output alone can trigger this).
fn guardedHint(out: *Buf, cmd: []const u8) void {
    const head = "\n[git could not change a guarded path (AGENTS.md, skills, git config or hooks, awl's settings): the sandbox keeps them read-only. Do not recreate those files with write or edit; git has their exact bytes. Ask the user to run ";
    const tail = " git may have stopped halfway: run git status afterwards.]";
    if (simpleGit(cmd)) {
        ui.note("a git command stopped on a guarded path. To finish it, run it yourself outside the sandbox: !{s} at this prompt, or {s} in a terminal", .{ cmd, cmd });
        out.print("{s}the command themselves, outside the sandbox: at awl's prompt as !{s} ; or in a terminal as {s} (no leading !, which bash would expand from history).{s}", .{ head, cmd, cmd, tail });
    } else {
        ui.note("a git command stopped on a guarded path. To finish it, run the command shown above yourself outside the sandbox, after you read it", .{});
        out.print("{s}the same command themselves, outside the sandbox: at awl's prompt with a leading !, or in a terminal without it (bash would expand a leading ! from history).{s}", .{ head, tail });
    }
}

fn failedOnHiddenDockerSocket(text: []const u8) bool {
    for ([_][]const u8{ "Cannot connect to the Docker daemon at unix://", "failed to connect to the docker API at unix://" }) |said| {
        var rest = text;
        while (std.mem.indexOf(u8, rest, said)) |i| {
            rest = rest[i + said.len ..];
            const end = std.mem.indexOfAny(u8, rest, " \t\r\n;,\"'") orelse rest.len;
            if (sandbox.hidesHostSocket(std.mem.trimEnd(u8, rest[0..end], ".:"))) return true;
        }
    }
    return false;
}

fn dockerHint(out: *Buf) void {
    ui.note("a command needs Docker, which the sandbox keeps from commands. To run it, run it yourself outside the sandbox, after you read it: with a leading ! at this prompt, or in a terminal", .{});
    out.add("\n[Docker is out of reach here: the sandbox hides its socket, since whoever can use it is root on the machine. This does not say whether the daemon runs. Do not try to start or install Docker, or to get around this. Ask the user to run the same command themselves, outside the sandbox: at awl's prompt with a leading !, or in their own terminal without it.]");
}

/// Set while the user is asked about a guarded path or the network: y/n only, never "all".
pub var asking_once = false;

fn guarded(name: []const u8, path: []const u8, out: *Buf) error{Cancel}!bool {
    var ab: [4096]u8 = undefined;
    var nb: [4096]u8 = undefined;
    const abs = sandbox.resolve(sandbox.absolute(path, workdir(), &ab), &nb);
    if (!sandbox.guardedPath(abs)) return false;
    const f = ask orelse {
        out.print("not written: {s} is guarded (git config, hooks and other tools' settings start programs outside the sandbox; AGENTS.md and skills instruct later sessions). Only the user can approve this, in a terminal session.", .{abs});
        refuse(.no_terminal);
        return true;
    };
    if (mode == .plan) return !try gate(name, true, path, out);
    ask_why = "A guarded file: it runs outside the sandbox or instructs later sessions.";
    ask_reason = "change a guarded file (git config, hooks, other tools' settings, AGENTS.md or skills)";
    asking_once = true;
    defer {
        asking_once = false;
        ask_why = "";
    }
    switch (askFor(f, "guarded", name, abs)) {
        .yes, .always => {
            sandbox.allowGuarded(abs);
            guard_ok = true;
            return false;
        },
        .no => {
            out.print("The user declined this {s} call to {s}.", .{ name, abs });
            refuse(.user);
            return true;
        },
        .cancel => {
            out.add("[interrupted by user]");
            return error.Cancel;
        },
    }
}

test "plan mode refuses a guarded file before it asks" {
    const Asked = struct {
        var n: usize = 0;
        fn yes() Answer {
            n += 1;
            return .yes;
        }
    };
    const was = .{ mode, ask, sandbox.enforce, sandbox.root };
    defer {
        mode = was[0];
        ask = was[1];
        sandbox.enforce = was[2];
        sandbox.root = was[3];
    }
    mode = .plan;
    ask = &Asked.yes;
    sandbox.enforce = true;
    sandbox.root = "/home/u/proj";
    for ([_][]const u8{ "/home/u/proj/AGENTS.md", "/home/u/proj/.mcp.json" }) |path| {
        var out = Buf.init(4096);
        defer out.free();
        try std.testing.expect(try guarded("write", path, &out));
        try std.testing.expect(std.mem.startsWith(u8, out.items(), "Plan mode: files are read-only."));
        try std.testing.expect(!guard_ok);
    }
    try std.testing.expectEqual(0, Asked.n);
}

/// The user approved this call's write to a guarded path (write() checks again what it opens).
var guard_ok = false;

/// Set for one approved command: it runs in its own sandbox with the host network.
var net_once = false;
/// Set for one plan-mode command: it runs in its own sandbox with the project read-only.
var ro_once = false;

fn tellPushes(out: *Buf) void {
    if (gitlogin.lent_by != .full) return;
    gitlogin.finish();
    var all = gitlogin.told();
    while (all.next()) |x| {
        const what = if (x.sure) "pushed" else "may have pushed";
        const unsure = if (x.sure) "" else "; awl did not see the host's report";
        ui.note("{s} {s} to {s} (Full access{s})", .{ what, x.name, gitlogin.pushedTo(), unsure });
        out.print("\n[{s} {s} to {s}, by Full access's rules{s}]", .{ what, x.name, gitlogin.pushedTo(), unsure });
    }
    gitlogin.pushesSaid();
}

const needs_login = approve.Decision{ .run = false, .why = "it needs your login" };

fn networkApproved(name: []const u8, cmd: []const u8, out: *Buf) error{Cancel}!bool {
    if (mode == .full) {
        if (approve_safe and sandbox.on and try gitlogin.needsLogin()) return askNetwork(name, cmd, needs_login, null, out);
        verdict.by = .mode;
        return true;
    }
    var judged = approved(name, cmd, .network);
    if (judged) |d| if (d.run and try gitlogin.needsLogin()) {
        judged = needs_login;
    };
    if (judged) |d| if (d.run) {
        verdict.by = .safe;
        return true;
    };
    return askNetwork(name, cmd, judged, null, out);
}

var agreed: ?struct { files: []const named_files.File, judged: ?approve.Decision, changed: ?named_files.Change = null } = null;

fn changedSince(cmd: []const u8) named_files.Error!bool {
    const x = if (agreed) |*x| x else return false;
    x.changed = named_files.changed(x.files, try named_files.read(arg_fba.allocator(), cmd, workdir(), sandbox.root));
    return x.changed != null;
}

fn askNetwork(name: []const u8, cmd: []const u8, judged: ?approve.Decision, inside: ?http.Url, out: *Buf) error{Cancel}!bool {
    const f = ask orelse {
        out.add("not run: the network is off in the sandbox and only the user can approve a command that needs it, in a terminal session. Do without it, or ask the user to run the command with !");
        if (judged != null) out.byte('.');
        refusedWhy(judged, out);
        refuse(.no_terminal);
        return false;
    };
    asking_once = true;
    defer {
        asking_once = false;
        ask_why = "";
    }
    const a = arg_fba.allocator();
    const text = if (std.mem.eql(u8, name, "bash")) cmd else "";
    var changed = if (agreed) |x| x.changed else null;
    while (true) {
        const was = askAbout(a, text, judged, inside, changed) catch return filesUnread(out);
        switch (askFor(f, "network", name, cmd)) {
            .yes, .always => {
                const now = named_files.read(a, text, workdir(), sandbox.root) catch return filesUnread(out);
                changed = named_files.changed(was, now);
                if (changed != null) continue;
                agreed = .{ .files = was, .judged = judged };
                return true;
            },
            .no => {
                refuse(.user);
                out.add("The user declined network access for this command. Do without it, or ask the user.");
                return false;
            },
            .cancel => {
                out.add("[interrupted by user]");
                return error.Cancel;
            },
        }
    }
}

fn askAbout(a: std.mem.Allocator, cmd: []const u8, judged: ?approve.Decision, inside: ?http.Url, changed: ?named_files.Change) named_files.Error![]const named_files.File {
    const dir = workdir();
    const found = try named_files.read(a, cmd, dir, sandbox.root);
    const not_read = try named_files.reach(a, try named_files.unread(a, found), &sandbox.exposed);
    const in_reach = if (found.len > 0 and shellJobs() > 0) try named_files.reach(a, found, &sandbox.exposed) else &.{};
    if (inside) |u| {
        const ip = try std.fmt.allocPrint(a, "{d}.{d}.{d}.{d}", .{ u.ip[0], u.ip[1], u.ip[2], u.ip[3] });
        ask_why = try std.fmt.allocPrint(a, "{s} is {s}: {s}.", .{ u.name, ip, approve.whereIp(u.ip) });
        ask_reason = try std.fmt.allocPrint(a, "fetch from {s} ({s})", .{ ip, approve.whereIp(u.ip) });
    } else askWhy(judged, if (gitlogin.why.len > 0) gitlogin.why else "It gets the network, for this call only.", if (gitlogin.asks.len > 0) gitlogin.asks else "use the network");
    const note = try named_files.note(a, dir, changed, in_reach, not_read);
    if (note.len > 0) {
        ask_why = try std.fmt.allocPrint(a, "{s} {s}.", .{ ask_why, note });
        ask_reason = try std.fmt.allocPrint(a, "{s} ({s})", .{ ask_reason, note });
    }
    return found;
}

fn filesUnread(out: *Buf) bool {
    out.add("not run: the command, or the path of a file it names, is too long for awl to check its files. Use shorter ones");
    refuse(.awl);
    return false;
}

/// An MCP server's tool: the server runs as the user, outside the sandbox, often with the network
/// and credentials, so each call is asked about as a command with the network is, in every mode but
/// Full access (plan too), and refused with nobody to ask. /network on does not cover it.
/// AWL_NETWORK=off starts no server at all (mcp.load).
fn mcpApproved(name: []const u8, args: []const u8, out: *Buf) error{Cancel}!bool {
    if (mode == .full) {
        verdict.by = .mode;
        return true;
    }
    const f = ask orelse {
        out.add("not run: an MCP tool runs outside the sandbox, and only the user can approve each call, in a terminal session (or with AWL_MODE=full). Do without it.");
        refuse(.no_terminal);
        return false;
    };
    ask_why = "An MCP server's tool: it runs outside the sandbox (this call only).";
    ask_reason = "run an MCP tool";
    asking_once = true;
    defer {
        asking_once = false;
        ask_why = "";
    }
    const text = std.mem.concat(arg_fba.allocator(), u8, &.{ name, " ", args }) catch name;
    return switch (askFor(f, "mcp", name, text)) {
        .yes, .always => true,
        .no => blk: {
            refuse(.user);
            out.add("The user declined this MCP call. Ask what they want, or do without it.");
            break :blk false;
        },
        .cancel => blk: {
            out.add("[interrupted by user]");
            break :blk error.Cancel;
        },
    };
}

/// fetch: GET `url0`, following up to 5 redirects; the body (HTML as plain text) is saved to
/// /tmp/awl-PID-N.txt and shown the way read shows that file. A redirect to another site (scheme,
/// host or port) is followed only when `any_site`; otherwise the model is told where it leads, so a
/// fetch of that URL is asked about on its own.
fn fetch(url0: []const u8, out: *Buf, any_site: bool) error{Cancel}!bool {
    const was = http.Limits.forCall(@import("agent.zig").timeLeftMs()); // a stalled site ends the call, not the session
    defer was.restore();
    var t0 = sys.nowNs();
    var late = false;
    var cut = false;
    var ub: [2][2048]u8 = undefined;
    var url = url0;
    var raw = Buf.init(64 << 20);
    defer raw.free();
    var hops: usize = 0;
    var reached: [6][4]u8 = undefined;
    var status: u16 = 0;
    var html = false;
    while (true) : (hops += 1) {
        const u_s = url[0 .. std.mem.indexOfScalar(u8, url, '#') orelse url.len];
        const site = origin(u_s);
        if (site.len == 0) return fetchErr(out, url, "not an http:// or https:// URL");
        var u = http.parseUrl(site) catch return fetchErr(out, url, "not an http:// or https:// URL");
        const rest = u_s[site.len..];
        const rooted = std.mem.startsWith(u8, rest, "/");
        u.base = if (rooted) rest else "/";
        http.resolve(&u) catch |e| return if (e == error.Cancel) error.Cancel else fetchErr(out, url, if (e == error.NoRandom) sys.no_random else "cannot resolve the host name");
        const safe = verdict.by == .safe;
        const asked = verdict.by == .user and u.named and !any_site;
        const again = for (reached[0..hops]) |ip| {
            if (std.mem.eql(u8, &ip, &u.ip)) break true;
        } else false;
        reached[hops] = u.ip;
        if ((safe or asked) and !again and !approve.publicIp(u.ip)) {
            var why: [80]u8 = undefined;
            const d: approve.Decision = .{ .run = false, .why = std.fmt.bufPrint(&why, "it leads to {d}.{d}.{d}.{d}, not a public address", .{ u.ip[0], u.ip[1], u.ip[2], u.ip[3] }) catch "" };
            if (!try askNetwork("fetch", url, if (safe) d else null, if (safe) null else u, out)) return false;
            _ = http.Limits.forCall(@import("agent.zig").timeLeftMs());
            t0 = sys.nowNs();
        }
        const fd = http.connect(u) catch |e| return if (e == error.Cancel) error.Cancel else fetchErr(out, url, if (e == error.Tls) tls_detail() else "cannot connect");
        var resp = http.Response{ .fd = fd, .tls = u.tls };
        defer resp.deinit();
        http.send(fd, u, "GET", if (rooted) "" else rest, null, &.{}, false) catch |e| return if (e == error.Cancel) error.Cancel else fetchErr(out, url, "the request failed");
        resp.readHead() catch |e| return if (e == error.Cancel) error.Cancel else fetchErr(out, url, "no HTTP reply");
        status = resp.status;
        const loc = resp.location_b[0..resp.location_n];
        if (status >= 300 and status < 400 and loc.len > 0) {
            if (hops == 5) return fetchErr(out, url, "more than 5 redirects");
            const nb = &ub[hops % 2]; // url may live in the other one
            const web = std.ascii.startsWithIgnoreCase(loc, "http://") or std.ascii.startsWithIgnoreCase(loc, "https://");
            if (!web and hasScheme(loc)) {
                out.print("not fetched: {s} redirects (HTTP {d}) to {s}, which is not an http:// or https:// URL", .{ url, status, loc });
                return false;
            }
            const dest = redirectUrl(nb, u_s, loc) catch return fetchErr(out, url, "redirect URL too long");
            if (!redirectOk(url0, dest, any_site)) {
                out.print("not fetched: {s} redirects (HTTP {d}) to another site: {s}. The user allowed only the URL asked about; fetch the new URL to ask for it.", .{ url, status, dest });
                return false;
            }
            url = dest;
            continue;
        }
        html = resp.html;
        while (resp.body() catch |e| blk: {
            late = e == error.Timeout and http.tooLate() and raw.len > 0;
            if (late) break :blk null;
            return if (e == error.Cancel) error.Cancel else fetchErr(out, url, "the reply broke off");
        }) |b| {
            cut = raw.len + b.len > 8 << 20;
            if (cut) break; // 8 MB is plenty of page
            raw.add(b);
            late = http.tooLate() and !resp.done;
            if (late) break;
        }
        break;
    }
    var text = Buf.init(64 << 20);
    defer text.free();
    if (html) htmlText(raw.items(), &text) else text.add(raw.items());
    var pb: [64]u8 = undefined;
    const fd, const path = newLog(&pb, "{d}.txt", &log_seq, log_flags) catch return fetchErr(out, url, "cannot save it under /tmp");
    const wrote = sys.writeAll(fd, text.items());
    sys.close(fd);
    wrote catch {
        _ = linux.unlink(path);
        return fetchErr(out, url, "the page came, but it could not be saved: a write under /tmp failed (is it full?)");
    };
    out.print("[HTTP {d} from {s}; {d} bytes{s}, saved in {s}", .{ status, url, text.len, if (html) " as text" else "", path });
    if (late) out.print("; more was still coming after {d} s, so this is only the start of it", .{(sys.nowNs() - t0) / std.time.ns_per_s});
    if (cut) out.add("; the page is longer than 8 MB, so this is only the start of it");
    out.add("]\n");
    _ = try read(path, 1, null, out, true); // an image or a PDF fetched is shown as read shows the file
    return status < 400;
}

fn hasScheme(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '-' and c != '.') return c == ':';
    return false;
}

/// "scheme://host[:port]" of an absolute URL, or "" when it has none.
fn origin(url: []const u8) []const u8 {
    const hb = (std.mem.indexOf(u8, url, "://") orelse return "") + 3;
    return url[0 .. std.mem.indexOfAnyPos(u8, url, hb, "/?#") orelse url.len];
}

fn redirectUrl(buf: []u8, from: []const u8, loc: []const u8) error{NoSpaceLeft}![]const u8 {
    return withoutDots(try joinedUrl(buf, from, loc));
}

fn withoutDots(url: []u8) []const u8 {
    const start = origin(url).len;
    const end = std.mem.indexOfAnyPos(u8, url, start, "?#") orelse url.len;
    const path = url[start..end];
    var to: usize = 0;
    var i: usize = 0;
    while (i < path.len) {
        const next = std.mem.indexOfScalarPos(u8, path, i + 1, '/') orelse path.len;
        const part = path[i + 1 .. next];
        const up = std.mem.eql(u8, part, "..");
        if (up) to = std.mem.lastIndexOfScalar(u8, path[0..to], '/') orelse 0;
        if (up or std.mem.eql(u8, part, ".")) {
            if (next == path.len) {
                path[to] = '/';
                to += 1;
            }
        } else {
            std.mem.copyForwards(u8, path[to..], path[i..next]);
            to += next - i;
        }
        i = next;
    }
    std.mem.copyForwards(u8, url[start + to ..], url[end..]);
    return url[0 .. start + to + url.len - end];
}

fn joinedUrl(buf: []u8, from: []const u8, loc: []const u8) error{NoSpaceLeft}![]u8 {
    // absolute only by its scheme (a query such as /login?next=https://x stays relative);
    // "//host/path" keeps the scheme and goes to that host
    if (std.ascii.startsWithIgnoreCase(loc, "http://") or std.ascii.startsWithIgnoreCase(loc, "https://")) return std.fmt.bufPrint(buf, "{s}", .{loc});
    if (loc.len > 0 and loc[0] == '#') return std.fmt.bufPrint(buf, "{s}{s}", .{ from, loc });
    const site = origin(from);
    if (std.mem.startsWith(u8, loc, "//")) return std.fmt.bufPrint(buf, "{s}{s}", .{ site[0 .. std.mem.indexOfScalar(u8, site, ':').? + 1], loc });
    if (std.mem.startsWith(u8, loc, "/")) return std.fmt.bufPrint(buf, "{s}{s}", .{ site, loc });
    const page = from[0 .. std.mem.indexOfScalar(u8, from, '?') orelse from.len];
    if (page.len == site.len) return std.fmt.bufPrint(buf, "{s}/{s}", .{ site, loc });
    if (std.mem.startsWith(u8, loc, "?")) return std.fmt.bufPrint(buf, "{s}{s}", .{ page, loc });
    return std.fmt.bufPrint(buf, "{s}{s}", .{ page[0 .. std.mem.lastIndexOfScalar(u8, page, '/').? + 1], loc });
}

/// May fetch follow a redirect from what was asked for (`first`) to `next`? Within the same site
/// always; to another only when the network runs without asking (`any_site`).
fn redirectOk(first: []const u8, next: []const u8, any_site: bool) bool {
    if (any_site) return true;
    const a = origin(first);
    return a.len > 0 and std.ascii.eqlIgnoreCase(a, origin(next));
}

fn tls_detail() []const u8 {
    return @import("tls.zig").detail;
}

fn fetchErr(out: *Buf, url: []const u8, why: []const u8) bool {
    out.print("not fetched: {s}: {s}", .{ url, why });
    return false;
}

/// HTML as plain text: tags dropped (a block tag ends the line), script, style and comments
/// dropped, whitespace collapsed outside <pre>, the common entities decoded.
fn htmlText(s: []const u8, out: *Buf) void {
    const blocks = [_][]const u8{ "p", "div", "br", "li", "tr", "pre", "table", "ul", "ol", "dl", "dt", "dd", "blockquote", "hr", "title", "section", "article", "header", "footer", "nav", "main", "form", "h1", "h2", "h3", "h4", "h5", "h6", "caption" };
    var i: usize = 0;
    var pre: usize = 0;
    var space = false;
    while (i < s.len) {
        const c = s[i];
        if (c == '<' and i + 1 < s.len and (std.ascii.isAlphabetic(s[i + 1]) or std.mem.indexOfScalar(u8, "/!?", s[i + 1]) != null)) {
            if (std.mem.startsWith(u8, s[i..], "<!--")) {
                i = if (std.mem.indexOfPos(u8, s, i + 4, "-->")) |e| e + 3 else s.len;
                continue;
            }
            const end = std.mem.indexOfScalarPos(u8, s, i, '>') orelse s.len;
            const tag = s[i + 1 .. end];
            i = @min(end + 1, s.len);
            const close = tag.len > 0 and tag[0] == '/';
            var k: usize = @intFromBool(close);
            while (k < tag.len and std.ascii.isAlphanumeric(tag[k])) k += 1;
            const name = tag[@intFromBool(close)..k];
            if (!close and (std.ascii.eqlIgnoreCase(name, "script") or std.ascii.eqlIgnoreCase(name, "style"))) {
                var cb: [9]u8 = undefined;
                const closing = std.fmt.bufPrint(&cb, "</{s}", .{name}) catch "</";
                i = std.ascii.indexOfIgnoreCasePos(s, i, closing) orelse s.len;
                continue;
            }
            if (std.ascii.eqlIgnoreCase(name, "pre")) pre = if (close) pre -| 1 else pre + 1;
            var block = false;
            for (blocks) |b| block = block or std.ascii.eqlIgnoreCase(name, b);
            if (block) {
                if (out.len > 0 and out.items()[out.len - 1] != '\n') out.byte('\n');
                space = false;
            } else if (std.ascii.eqlIgnoreCase(name, "td") or std.ascii.eqlIgnoreCase(name, "th")) space = true;
            continue;
        }
        if (pre == 0 and std.ascii.isWhitespace(c)) {
            space = true;
            i += 1;
            continue;
        }
        if (space and out.len > 0 and out.items()[out.len - 1] != '\n') out.byte(' ');
        space = false;
        if (c == '&') if (entity(s[i..])) |e| {
            var eb: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(e.cp, &eb) catch 0;
            out.add(eb[0..n]);
            i += e.len;
            continue;
        };
        out.byte(c);
        i += 1;
    }
    if (out.len > 0 and out.items()[out.len - 1] != '\n') out.byte('\n');
}

/// The character an entity at the start of `s` stands for, and the entity's length.
fn entity(s: []const u8) ?struct { cp: u21, len: usize } {
    const semi = std.mem.indexOfScalar(u8, s[0..@min(s.len, 12)], ';') orelse return null;
    const n = s[1..semi];
    const named = [_]struct { []const u8, u21 }{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' }, .{ "nbsp", ' ' } };
    for (named) |e| if (std.mem.eql(u8, n, e[0])) return .{ .cp = e[1], .len = semi + 1 };
    if (n.len < 2 or n[0] != '#') return null;
    const v = (if (n[1] == 'x' or n[1] == 'X') std.fmt.parseInt(u21, n[2..], 16) else std.fmt.parseInt(u21, n[1..], 10)) catch return null;
    return .{ .cp = if (std.unicode.utf8ValidCodepoint(v)) v else 0xFFFD, .len = semi + 1 };
}

test "htmlText keeps the words, drops the markup" {
    var b = Buf.init(4096);
    defer b.free();
    htmlText("<html><head><title>T</title><style>p{x}</style><script>if(a<b)x()</SCRIPT></head><body><h1>Format</h1>" ++
        "<p>A &lt;b&gt; &amp; c&#39;s\n   <a href=x>page</a>.</p><!-- no <p> --><pre>  x = 1\n  y</pre><ul><li>one</li><li>t&#x20AC;o &bogus; &</li></ul>" ++
        "<table><tr><td>k</td><td>v</td></tr></table></body></html>", &b);
    try std.testing.expectEqualStrings("T\nFormat\nA <b> & c's page.\n  x = 1\n  y\none\nt€o &bogus; &\nk v\n", b.items());
}

test "htmlText keeps a '<' that opens no tag" {
    for ([_][2][]const u8{
        .{ "<p>if a < b then stop</p><p>next</p>", "if a < b then stop\nnext\n" },
        .{ "<pre>i <= 3 << 1</pre>x <3 <b>y</b> <", "i <= 3 << 1\nx <3 y <\n" },
        .{ "<!DOCTYPE html><?xml?><P>a</P\n>b</>c", "a\nbc\n" },
    }) |c| {
        var b = Buf.init(4096);
        defer b.free();
        htmlText(c[0], &b);
        try std.testing.expectEqualStrings(c[1], b.items());
    }
}

/// A command or job killed: say so when it was the sandbox's watcher (a hidden path or a guarded file
/// changed), to the model and, once, to the user.
fn hideStopped(out: ?*Buf) void {
    var note = false;
    const why = sandbox.watchStopped(&note);
    if (why == 0) return;
    if (why == 5) {
        if (out) |o| tell(o, "\n[sandbox stopped: Herdr or tmux made a new control socket outside the sandbox; background jobs ended. Not caused by this command: run it again, and start the jobs you need again. The next command runs in a new sandbox, which hides that socket]\n", .{});
        if (note) terminalNote();
        return;
    }
    if (why == 7) {
        if (out) |o| tell(o, "\n[sandbox stopped: a file system was mounted outside the sandbox, and awl could not make it read-only in it; background jobs ended. Not caused by this command: run it again, and start the jobs you need again. The next command runs in a new sandbox, where it is read-only]\n", .{});
        if (note) mountedNote();
        return;
    }
    if (why != 3) {
        if (out) |o| tell(o, "\n[sandbox stopped: a file that is read-only to commands (AGENTS.md, skills, git config or hooks, mise configs, awl's settings) was saved, moved or removed outside the sandbox; background jobs ended. Not caused by this command: run it again, and start the jobs you need again. The next command runs in a new sandbox]\n", .{});
        if (note and why == 4) replacedNote(); // (6: sweepGuarded says it)
        return;
    }
    if (out) |o| tell(o, "\n[sandbox stopped: a hidden path (AWL_SANDBOX_HIDE) changed; background jobs ended. The next command runs in a new sandbox]\n", .{});
    if (note) ui.note("AWL_SANDBOX_HIDE: a hidden path changed: awl stopped the sandbox (the running command and background jobs); a command running then could have read the new contents", .{});
}

fn mountedNote() void {
    ui.note("a file system was mounted while a command or background job was running, and awl could not make it read-only for them: awl ended them, and the next command has it read-only; until then one could write to it", .{});
}

fn terminalNote() void {
    ui.note("Herdr or tmux made a new control socket where commands could reach it: awl stopped the sandbox (the running command and background jobs), and the next one hides it", .{});
}

/// For the user: what one write can have done meanwhile is theirs to see.
fn replacedNote() void {
    var b: [4096]u8 = undefined;
    const f = ui.shorten(sandbox.lostAt(), &b);
    ui.note("{s} was saved, moved or removed while a command or background job was running. awl ended them, and the next command has it read-only again; until then one could write to it. Look at {s} before you use git here again", .{ f, f });
}

var told_not_started = false;
var told_lock: u64 = 0; // the last sandbox.unlockable() the screen showed

/// awl's settings cannot be kept from commands (nor would AWL_SANDBOX=off help). The screen says what to
/// type; the model only what is in the way, and that it is not for it to solve.
fn notLocked(out: *Buf, what: []const u8, why: []const u8) bool {
    out.print("not {s}: {s} awl cannot keep its own settings from commands here. Only the user can solve this: tell them awl shows how on their screen, and do not work around it.", .{ what, std.mem.sliceTo(why, '\n') });
    const h = std.hash.Wyhash.hash(0, why);
    if (h != told_lock) ui.noteAs(false, "the model's commands, write and edit do not run here: {s}", .{ui.eachLine(why)});
    told_lock = h;
    refuse(.sandbox);
    return false;
}

/// The model's commands need the session sandbox (or AWL_SANDBOX=off). false: `out` says why.
fn sandboxReady(out: *Buf) bool {
    if (sandbox.missing) {
        out.add(if (sandbox.backend == .docker) "not run: awl runs the model's commands in a Docker sandbox (AWL_SANDBOX=docker) and the docker CLI is missing. Tell the user: install Docker, or restart awl with AWL_SANDBOX=off to run commands unsandboxed." else "not run: awl runs the model's commands in a bubblewrap sandbox and /usr/bin/bwrap is missing. Tell the user: install bubblewrap, or restart awl with AWL_SANDBOX=off to run commands unsandboxed.");
        refuse(.sandbox);
        return false;
    }
    if (sandbox.unlockable()) |why| return notLocked(out, "run", why);
    if (!sandbox.on) return true;
    if (sandbox.hideProblem()) |why| { // the user's to fix: AWL_SANDBOX=off would not help
        out.print("not run: {s}. Tell the user; do not try to work around it.", .{why});
        ui.note("{s}", .{why});
        sandbox.stop(); // and nothing started before it goes on
        refuse(.sandbox);
        return false;
    }
    if (sandbox.ready()) |why| {
        if (sandbox.unlockable()) |w| return notLocked(out, "run", w);
        out.print("not run: {s}. Tell the user; AWL_SANDBOX=off runs commands unsandboxed.", .{why});
        if (!told_not_started) ui.note("{s}: the model's commands are refused (AWL_SANDBOX=off runs them unsandboxed; docs/safety.md)", .{why}); // the TUI cannot know before it tries
        told_not_started = true;
        refuse(.sandbox);
        return false;
    }
    if (sandbox.ended != .no) {
        var n: usize = 0;
        for (jobs) |j| n += @intFromBool(j.pid != 0);
        const its_jobs_are_reaped_already = sandbox.ended == .died;
        if (n > 0 or its_jobs_are_reaped_already) tell(out, "[awl restarted the sandbox: {s}; background jobs ended, start those you need again]\n", .{switch (sandbox.ended) {
            .terminal => "Herdr or tmux made a new control socket outside it",
            .died => "its first process ended",
            .mounted => "a file system was mounted outside it, and awl could not make it read-only in it",
            else => "a file that is read-only to commands changed outside it",
        }});
        if (sandbox.ended == .terminal) terminalNote();
        if (sandbox.ended == .mounted) mountedNote();
        if (sandbox.ended == .replaced) replacedNote();
        sandbox.ended = .no;
    }
    return true;
}

fn badArgs(out: *Buf, name: []const u8, args: []const u8, r: *Result) Result {
    r.ok = false;
    if (r.summary_n == 0) {
        ui.tool(name, "");
        ui.toolInput(args);
    }
    verdict.status = .invalid;
    const eql = std.mem.eql;
    if (!(std.json.validate(std.heap.page_allocator, args) catch false)) {
        out.print("invalid arguments for {s}: not valid JSON (was the call cut off?)", .{name});
        return r.*;
    }
    const tool = std.meta.stringToEnum(Tool, name) orelse return r.*;
    const req = tool.required();
    var mb: [96]u8 = undefined;
    var m = std.ArrayListUnmanaged(u8).initBuffer(&mb);
    var need = std.mem.tokenizeAny(u8, req, "\",");
    while (need.next()) |k| {
        var kb: [32]u8 = undefined;
        const q = std.fmt.bufPrint(&kb, "\"{s}\"", .{k}) catch continue;
        if (std.mem.indexOf(u8, args, q) != null) continue;
        if (m.items.len > 0) m.appendSliceBounded(", ") catch {};
        m.appendSliceBounded(k) catch {};
    }
    const has = struct {
        fn f(a: []const u8, k: []const u8) bool {
            return std.mem.indexOf(u8, a, k) != null;
        }
    }.f;
    if (eql(u8, name, "edit") and !has(args, "\"edits\"") and (!has(args, "\"old_string\"") or !has(args, "\"new_string\""))) {
        if (m.items.len > 0) m.appendSliceBounded(", ") catch {};
        m.appendSliceBounded("old_string + new_string (or edits)") catch {};
    }
    if (m.items.len > 0) out.print("invalid arguments for {s}: missing {s}", .{ name, m.items }) else out.print("invalid arguments for {s}: a field has the wrong type", .{name});
    // what the tool takes, from its schema, and what the call sent that it does not
    var names: [16][]const u8 = undefined;
    var n: usize = 0;
    var props = Keys{ .s = tool.text()[std.mem.indexOf(u8, tool.text(), "\"properties\":").? + 13 ..] };
    while (props.next()) |key| : (n += 1) {
        if (n == names.len) break;
        names[n] = key;
    }
    out.print(". {s} takes ", .{name});
    for (names[0..n], 0..) |key, j| {
        var kb: [40]u8 = undefined;
        const kq = std.fmt.bufPrint(&kb, "\"{s}\"", .{key}) catch key;
        out.print("{s}{s}{s}", .{ if (j > 0) ", " else "", key, if (std.mem.indexOf(u8, req, kq) != null) " (required)" else "" });
    }
    var k = Keys{ .s = args[std.mem.indexOfScalar(u8, args, '{') orelse return r.* ..] };
    var other: usize = 0;
    while (k.next()) |key| {
        for (names[0..n]) |x| {
            if (eql(u8, x, key)) break;
        } else {
            out.print("{s}{s}", .{ if (other == 0) "; this call also had " else ", ", key });
            other += 1;
        }
    }
    return r.*;
}

/// The keys of the JSON object that `s` starts with (not those of the objects inside it), as written.
const Keys = struct {
    s: []const u8,
    i: usize = 1,
    depth: usize = 1,
    fn next(k: *Keys) ?[]const u8 {
        while (k.i < k.s.len and k.depth > 0) {
            const c = k.s[k.i];
            k.i += 1;
            switch (c) {
                '{', '[' => k.depth += 1,
                '}', ']' => k.depth -= 1,
                '"' => {
                    const st = k.i;
                    while (k.i < k.s.len and k.s[k.i] != '"') k.i += if (k.s[k.i] == '\\') 2 else 1;
                    const str = k.s[st..@min(k.i, k.s.len)];
                    k.i += 1;
                    var j = k.i;
                    while (j < k.s.len and std.ascii.isWhitespace(k.s[j])) j += 1;
                    if (k.depth == 1 and j < k.s.len and k.s[j] == ':') return str;
                },
                else => {},
            }
        }
        return null;
    }
};

const arg_aliases = [_][2][]const u8{
    .{ "file_path", "path" },      .{ "filePath", "path" },       .{ "absolute_path", "path" },      .{ "filename", "path" },
    .{ "file", "path" },           .{ "cmd", "command" },         .{ "script", "command" },          .{ "old_str", "old_string" },
    .{ "oldText", "old_string" },  .{ "old_text", "old_string" }, .{ "new_str", "new_string" },      .{ "newText", "new_string" },
    .{ "new_text", "new_string" }, .{ "contents", "content" },    .{ "replaceAll", "replace_all" },  .{ "start_line", "offset" },
    .{ "line_start", "offset" },   .{ "max_lines", "limit" },     .{ "timeout_seconds", "timeout" }, .{ "timeoutSeconds", "timeout" },
};

fn awlName(key: []const u8) ?[]const u8 {
    for (arg_aliases) |al| if (std.mem.eql(u8, al[0], key)) return al[1];
    return null;
}

pub fn argOf(args: []const u8, name: []const u8, out: []u8) []const u8 {
    const own = agents.field(args, name, out);
    return if (own.len > 0) own else argByAlias(args, name, out);
}

pub fn argByAlias(args: []const u8, name: []const u8, out: []u8) []const u8 {
    for (arg_aliases) |al| if (std.mem.eql(u8, al[1], name)) {
        const v = agents.field(args, al[0], out);
        if (v.len > 0) return v;
    };
    return "";
}

pub fn aliased(args: []const u8, a: std.mem.Allocator) []const u8 {
    const Key = struct { st: usize, en: usize, obj: usize, to: ?[]const u8 = null };
    var keys: std.ArrayListUnmanaged(Key) = .empty;
    var stack: [64]usize = undefined; // the object each open { or [ is (maxInt: an array)
    var depth: usize = 0;
    var objs: usize = 0;
    var i: usize = 0;
    while (i < args.len) : (i += 1) switch (args[i]) {
        '{', '[' => {
            if (depth == stack.len) return args;
            stack[depth] = if (args[i] == '{') objs else std.math.maxInt(usize);
            objs += @intFromBool(args[i] == '{');
            depth += 1;
        },
        '}', ']' => depth -|= 1,
        '"' => {
            const st = i + 1;
            i = st;
            while (i < args.len and args[i] != '"') i += if (args[i] == '\\') 2 else 1;
            if (i >= args.len) return args;
            var j = i + 1;
            while (j < args.len and std.ascii.isWhitespace(args[j])) j += 1;
            if (depth > 0 and stack[depth - 1] != std.math.maxInt(usize) and j < args.len and args[j] == ':')
                keys.append(a, .{ .st = st, .en = i, .obj = stack[depth - 1] }) catch return args;
        },
        else => {},
    };
    var any = false;
    for (keys.items, 0..) |*k, n| {
        const to = awlName(args[k.st..k.en]) orelse continue;
        const taken = for (keys.items, 0..) |o, m| {
            if (o.obj == k.obj and (std.mem.eql(u8, args[o.st..o.en], to) or (m < n and o.to != null and std.mem.eql(u8, o.to.?, to)))) break true;
        } else false;
        if (taken) continue;
        k.to = to;
        any = true;
    }
    if (!any) return args;
    var o: std.ArrayListUnmanaged(u8) = .empty;
    var pos: usize = 0;
    for (keys.items) |k| if (k.to) |to| {
        o.appendSlice(a, args[pos..k.st]) catch return args;
        o.appendSlice(a, to) catch return args;
        pos = k.en;
    };
    o.appendSlice(a, args[pos..]) catch return args;
    return o.items;
}

fn errMsg(out: *Buf, what: []const u8, path: []const u8, e: anyerror) bool {
    var ab: [4096]u8 = undefined;
    var wb: [4400]u8 = undefined;
    out.print("{s} {s}: {s}", .{ what, path, switch (e) {
        error.NotFound => "no such file or directory",
        error.Access => "permission denied",
        error.IsDir => "is a directory",
        error.NotRegular => "is not a regular file (a pipe, socket or device)",
        error.Hidden => sandbox.whyHidden(sandbox.absolute(path, workdir(), &ab), &wb),
        error.Exists => "already exists",
        else => @tagName(sys.last_errno),
    } });
    if (e == error.Hidden) refuse(.sandbox);
    if (e == error.NotFound) _ = pathHint(out, path);
    return false;
}

/// A path that does not exist: say what was probably meant, so a mis-copied path costs one turn instead of a
/// guessing loop. Models copying long paths drop folders (…/bench/run-1/… for …/bench/2026-10-19/runs/run-1/…)
/// or repeat them (…/app/app/app.html for …/app/app.html). From the deepest folder that exists: the missing
/// part with leading folders left out, then the missing part under a folder up to 3 levels down, else the
/// names there that start like the missing one. False when there is nothing to say.
pub fn pathHint(out: *Buf, path: []const u8) bool {
    const p = std.mem.trimEnd(u8, path, "/");
    if (p.len == 0 or p.len > 1024 or sys.exists(p)) return false;
    var dir: []const u8 = ".";
    var ms: usize = 0; // p[ms..] is the missing part
    var end = p.len;
    while (std.mem.lastIndexOfScalar(u8, p[0..end], '/')) |i| {
        const d = if (i == 0) "/" else p[0..i];
        if (sys.exists(d)) {
            dir = d;
            ms = i + 1;
            break;
        }
        end = i;
    }
    const miss = p[ms..];
    var pb: [2048]u8 = undefined;
    // extra folders: leave out leading parts of the missing path
    var k = std.mem.indexOfScalar(u8, miss, '/');
    while (k) |i| : (k = std.mem.indexOfScalarPos(u8, miss, i + 1, '/')) {
        const c = std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, miss[i + 1 ..] }) catch return false;
        if (sys.exists(c) and !sandbox.hidden(c)) {
            out.print(" Did you mean {s}?", .{c});
            return true;
        }
    }
    // dropped folders: the missing part under a folder below `dir`
    var budget: usize = 400; // folders opened at most
    const n = std.fmt.bufPrint(&pb, "{s}", .{dir}) catch return false;
    if (std.mem.indexOfScalar(u8, miss, '/') != null) if (findUnder(&pb, n.len, miss, 3, &budget)) |c| {
        out.print(" Did you mean {s}?", .{c});
        return true;
    };
    // else: names in `dir` that start like the missing one
    const want = miss[0 .. std.mem.indexOfScalar(u8, miss, '/') orelse miss.len];
    if (sandbox.hidden(dir)) return false; // a command's "No such file" line must not list ~/.ssh
    const dfd = sys.open(dir, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return false;
    defer sys.close(dfd);
    var best: [5][]const u8 = undefined;
    var score: [5]usize = .{0} ** 5;
    var keep: [5][256]u8 = undefined;
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch break;
        if (got == 0) break;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")])), 0);
            off += e.reclen;
            var s: usize = 0;
            while (s < @min(name.len, want.len) and std.ascii.toLower(name[s]) == std.ascii.toLower(want[s])) s += 1;
            if (s < 3 or name.len > 255) continue;
            var w: usize = 0; // replace the weakest kept name
            for (score, 0..) |v, j| {
                if (v < score[w]) w = j;
            }
            if (s <= score[w]) continue;
            @memcpy(keep[w][0..name.len], name);
            best[w] = keep[w][0..name.len];
            score[w] = s;
        }
    }
    var shown = false;
    for (score, 0..) |v, j| {
        if (v == 0) continue;
        if (shown) out.print(", {s}", .{best[j]}) else out.print(" Close names in {s}/: {s}", .{ dir, best[j] });
        shown = true;
    }
    return shown;
}

/// Depth-first search below `pb[0..n]` (a folder) for a subfolder `f` with `f/miss` existing; returns that path
/// in `pb`. Skips hidden folders and node_modules; stops after `budget` folders.
fn findUnder(pb: *[2048]u8, n: usize, miss: []const u8, depth: u8, budget: *usize) ?[]const u8 {
    if (depth == 0 or budget.* == 0) return null;
    budget.* -= 1;
    const dfd = sys.open(pb[0..n], .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return null;
    defer sys.close(dfd);
    var b: [4096]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch return null;
        if (got == 0) return null;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")])), 0);
            off += e.reclen;
            if (e.type != linux.DT.DIR or name[0] == '.' or std.mem.eql(u8, name, "node_modules")) continue;
            const m = (std.fmt.bufPrint(pb[n..], "/{s}", .{name}) catch continue).len + n;
            const c = std.fmt.bufPrint(pb[m..], "/{s}", .{miss}) catch continue;
            if (sys.exists(pb[0 .. m + c.len]) and !sandbox.hidden(pb[0 .. m + c.len])) return pb[0 .. m + c.len];
            if (findUnder(pb, m, miss, depth - 1, budget)) |r| return r;
        }
    }
}

/// Absolute paths a command reported missing ("…: No such file or directory"), at most 2, each with a hint.
fn missingHints(out: *Buf, base: usize) void {
    var seen: [2][]const u8 = undefined;
    var ns: usize = 0;
    var hb = Buf.init(8192);
    defer hb.free();
    var it = std.mem.splitScalar(u8, out.items()[base..], '\n');
    while (it.next()) |line| {
        if (ns == seen.len) break;
        const at = std.mem.indexOf(u8, line, ": No such file or directory") orelse continue;
        const sp = std.mem.lastIndexOfAny(u8, line[0..at], " '\"`") orelse continue;
        const pth = std.mem.trim(u8, line[sp + 1 .. at], "'\"`");
        if (pth.len < 2 or pth[0] != '/') continue;
        var dup = false;
        for (seen[0..ns]) |s| dup = dup or std.mem.eql(u8, s, pth);
        if (dup) continue;
        seen[ns] = pth;
        ns += 1;
        if (sandbox.hidden(pth)) {
            var wb: [4400]u8 = undefined;
            hb.print("\n[{s} {s}]", .{ pth, sandbox.whyHidden(pth, &wb) });
            continue;
        }
        const mark = hb.len;
        hb.print("\n[{s} does not exist.", .{pth});
        if (pathHint(&hb, pth)) hb.add("]") else hb.len = mark;
    }
    out.add(hb.items());
}

const Map = struct {
    bytes: []const u8,
    copy: usize = 0,
    fn deinit(m: Map) void {
        mapped.end = 0;
        if (mapped.fd >= 0) sys.close(mapped.fd);
        mapped.fd = -1;
        if (m.bytes.len > 0) _ = linux.munmap(@ptrCast(@constCast(m.bytes.ptr)), @max(m.bytes.len, m.copy));
    }
};

const mapped = struct {
    var at: usize = 0;
    var end: usize = 0;
    var cut = false;
    var fd: sys.fd_t = -1;
    var size: u64 = 0;
    const act = linux.Sigaction{ .handler = .{ .sigaction = &contain.handlerWithInfo(onBus) }, .mask = linux.sigemptyset(), .flags = linux.SA.SIGINFO };

    fn onBus(si: *const linux.siginfo_t) void {
        const page = std.mem.alignBackward(usize, @intFromPtr(si.fields.sigfault.addr), std.heap.pageSize());
        cut = page >= at and page < end and linux.errno(linux.mmap(@ptrFromInt(page), end - page, .{ .READ = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .FIXED = true }, -1, 0)) == .SUCCESS;
        if (cut) return;
        _ = linux.sigaction(.BUS, &.{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 }, null);
        if (si.code <= 0) _ = linux.kill(linux.getpid(), .BUS);
    }

    fn shorter() bool {
        var st: linux.Statx = undefined;
        if (!cut and fd >= 0 and linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) == .SUCCESS) cut = st.size < size;
        return cut;
    }

    fn gotShorter(path: []const u8, out: *Buf) bool {
        if (shorter()) out.print("{s} got shorter while awl read it: another program is writing it. Try again", .{path});
        return cut;
    }
};

fn mapFile(path: []const u8) !Map {
    const st = try sandbox.openShown(path);
    const fd = st.fd;
    var in_use = false;
    defer if (!in_use) sys.close(fd);
    mapped.cut = false;
    if (st.size == 0) return readUnsized(fd);
    const rc = try sys.check(linux.mmap(null, st.size, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0));
    mapped.at = rc;
    mapped.end = rc + std.mem.alignForward(usize, st.size, std.heap.pageSize());
    if (mapped.fd >= 0) sys.close(mapped.fd);
    mapped.fd = fd;
    mapped.size = st.size;
    in_use = true;
    _ = linux.sigaction(.BUS, &mapped.act, null);
    return .{ .bytes = @as([*]const u8, @ptrFromInt(rc))[0..st.size] };
}

fn readUnsized(fd: sys.fd_t) !Map {
    var b = Buf.init(64 << 20);
    errdefer b.free();
    while (true) {
        const had = b.len;
        const room = b.extend(64 << 10);
        b.len = had;
        const n = sys.read(fd, room) catch |e| if (had > 0) 0 else return e;
        if (n == 0) break;
        b.len += n;
        if (b.full()) {
            sys.last_errno = .FBIG;
            return error.Sys;
        }
    }
    if (b.len == 0) {
        b.free();
        return .{ .bytes = &.{} };
    }
    mapped.end = 0;
    if (mapped.fd >= 0) sys.close(mapped.fd);
    mapped.fd = -1;
    return .{ .bytes = b.items(), .copy = b.cap };
}

/// Without a limit, read shows at most read_budget bytes: a whole large file in context is
/// re-sent on every later turn. An explicit limit gets up to 2000 lines and out_cap.
const read_budget = 16 * 1024;

/// `see`: an image (or a scanned PDF's pages) goes to the model (image.attach); false for awl's own
/// callers (the advisor's files), which get the line without it.
fn read(path: []const u8, offset: usize, limit: ?usize, out: *Buf, see: bool) error{Cancel}!bool {
    var ab: [4096]u8 = undefined;
    var nb: [4096]u8 = undefined;
    if (sandbox.hidden(sandbox.resolve(sandbox.absolute(path, workdir(), &ab), &nb))) {
        var wb: [4400]u8 = undefined;
        out.print("not read: {s} {s}", .{ path, sandbox.whyHidden(sandbox.absolute(path, workdir(), &ab), &wb) });
        refuse(.sandbox);
        return false;
    }
    const sig = if (see) reads.sign(path) else null;
    const m = mapFile(path) catch |e| return errMsg(out, "read", path, e);
    defer m.deinit();
    const b = m.bytes;
    if (see and m.copy == 0) reads.saw(path, sandbox.resolve(sandbox.absolute(path, workdir(), &ab), &nb), sig, b);
    if (b.len == 0) {
        out.add("(empty file)");
        return true;
    }
    if (mapped.gotShorter(path, out)) return false;
    if (image.mimeOf(b)) |mime| return readImage(path, mime, b, out, see);
    if (std.mem.startsWith(u8, b, "%PDF-")) return readPdf(path, b, offset, limit, out, see);
    const base = out.len;
    const text = std.mem.indexOfScalar(u8, b[0..@min(b.len, 8192)], 0) == null;
    const ok = !text or showLines(b, offset, limit, out);
    if (mapped.shorter()) out.len = base;
    if (mapped.gotShorter(path, out)) return false;
    if (!text) out.print("(binary file, {d} bytes)", .{b.len});
    return ok;
}

pub fn readWhole(s: []const u8) bool {
    var it = std.mem.splitScalar(u8, s, '\n');
    while (it.next()) |l| if (l.len > 2000) return false;
    return true;
}

/// A line as read shows it, at most 2000 bytes of it.
fn addLine(out: *Buf, line: []const u8) void {
    if (line.len > 2000) {
        out.add(line[0 .. 2000 - redact.edge(line[0..2000])]); // a key cut in two goes with the cut
        out.add("…");
    } else out.add(line);
}

/// Lines `offset`.. of text `b`, numbered, as `read` shows them (see read_budget).
fn showLines(b: []const u8, offset: usize, limit: ?usize, out: *Buf) bool {
    var it = std.mem.splitScalar(u8, b, '\n');
    var ln: usize = 0;
    var shown: usize = 0;
    const start = @max(offset, 1);
    const max = @min(limit orelse 2000, 2000);
    const base = out.len;
    const cap: usize = if (limit == null) read_budget else out_cap;
    var last: usize = 0;
    var full = false; // the first line that does not fit ends what is shown: the range stays whole
    var keys = redact.Keys{ .s = b }; // looked for in the file: a number before a line, or a start inside one, would hide a key
    var number = false; // the next line gets its number: a key's lines were left out before it
    var in_key = false; // its mark is written, its end not reached
    while (it.next()) |line0| {
        ln += 1;
        if (it.index == null and line0.len == 0) {
            ln -= 1;
            break;
        }
        if (ln < start) continue;
        if (full or shown == max) continue;
        const line = std.mem.trimEnd(u8, line0, "\r");
        const lo = @intFromPtr(line.ptr) - @intFromPtr(b.ptr);
        const hi = lo + line.len;
        const has_key = keys.cut(lo, hi);
        if (!in_key) { // else its lines are left out, and take no room
            if (out.len - base + @min(line0.len, 2000) + 24 + (if (has_key) redact.Keys.mark.len else 0) > cap) {
                full = true;
                continue;
            }
            if (shown == 0 or ln % 10 == 0 or number) out.print("{d}→", .{ln});
            number = false;
        }
        if (has_key) {
            if (!in_key) {
                if (keys.start > lo) addLine(out, line[0 .. keys.start - lo]);
                out.add(redact.Keys.mark);
            }
            in_key = keys.end > hi;
            if (!in_key) addLine(out, line[keys.end - lo ..]);
            number = true;
        } else if (!in_key) addLine(out, line);
        if (!in_key) out.byte('\n');
        shown += 1;
        last = ln;
    }
    if (in_key) out.byte('\n');
    if (start > ln) {
        out.print("offset {d} is past the end ({d} lines)", .{ start, ln });
        return false;
    }
    if (max == 0) {
        tell(out, "[no lines shown: limit is 0; the file has {d} lines. Leave limit out, or give 1 or more]", .{ln});
    } else if (last < ln and limit == null) {
        tell(out, "[lines {d}-{d} of {d} ({d} bytes); grep for what you need, or read on with offset={d} limit=2000]", .{ start, last, ln, b.len, last + 1 });
    } else if (last < ln) tell(out, "[lines {d}-{d} of {d}; use offset={d} to continue]", .{ start, last, ln, last + 1 });
    return true;
}

/// An image file goes to the model in the user message after this step's results (image.attach).
fn readImage(path: []const u8, mime: []const u8, b: []const u8, out: *Buf, see: bool) bool {
    out.print("{s}: {s}, {d} bytes; ", .{ path, mime, b.len });
    if (!see) {
        out.add(not_seen);
        return false;
    }
    if (!image.vision) {
        out.print("not shown: {s}", .{image.no_vision});
        return false;
    }
    const before = image.held();
    image.attach(b, path) catch |e| {
        out.add(switch (e) {
            error.TooLarge => "not shown: over the 10 MB an image may be",
            error.TooMuch => "not shown: too much image data in one step; read it in the next step",
            else => "not shown: at most 8 images per step; read it again in the next step",
        });
        return false;
    };
    if (mapped.gotShorter(path, out)) {
        image.keepOnly(before);
        return false;
    }
    out.add("the image is attached below");
    if (!image.listed) out.add(image.unsure);
    return true;
}

const not_seen = "not attached here (only the model's own read attaches an image)";
const poppler_hint = "it needs poppler's {s}, which is not installed (Arch: pacman -S poppler; Debian/Ubuntu: apt install poppler-utils; Fedora: dnf install poppler-utils)";
const pdf_pages = 3; // page images per call, for a PDF without text
// AWL_SANDBOX=docker: poppler runs in the sandbox's image, not from the host
const in_docker_pdf_text = "; with AWL_SANDBOX=docker it runs in the sandbox's image, which needs poppler-utils";

/// A PDF: its text (pdftotext -layout, in the sandbox), shown like a text file with a
/// `--- page N ---` line where each page starts. One without text (scanned) is rendered instead
/// (pdftoppm), pages offset.. as images, three per call.
fn readPdf(path: []const u8, b: []const u8, offset: usize, limit: ?usize, out: *Buf, see: bool) error{Cancel}!bool {
    var eb: [4096]u8 = undefined;
    const exe = sys.systemTool("pdftotext", &eb) orelse {
        out.print("{s} is a PDF; " ++ poppler_hint, .{ path, "pdftotext" });
        return false;
    };
    if (!sandboxReady(out)) return false;
    const copy = pdfFd(b);
    defer if (copy) |f| sys.close(f);
    if (mapped.gotShorter(path, out)) return false;
    const fd = copy orelse return errMsg(out, "read", path, error.Sys);
    var raw = Buf.init(64 << 20);
    defer raw.free();
    const av = [_:null]?[*:0]const u8{ exe.ptr, "-layout", "-q", "-", "-" };
    if (!(try pdfRun(&av, fd, &raw, out))) {
        out.print("{s}: pdftotext could not read this PDF (damaged, encrypted, over 64 MB of text, or over 30 s{s})", .{ path, if (sandbox.backend == .docker) in_docker_pdf_text else "" });
        return false;
    }
    var text = Buf.init(raw.len + (std.mem.count(u8, raw.items(), "\x0c") + 1) * 32); // a page line each
    defer text.free();
    const pages = pdfPages(raw.items(), &text);
    if (!scanned(raw.items(), pages)) return showLines(text.items(), offset, limit, out);
    // no text layer: the pages as images
    out.print("{s}: a PDF of {d} pages with no text layer (scanned); ", .{ path, pages });
    if (!see) {
        out.add(not_seen);
        return false;
    }
    if (!image.vision) {
        out.print("not shown: {s}", .{image.no_vision});
        return false;
    }
    const ppm = sys.systemTool("pdftoppm", &eb) orelse {
        out.print(poppler_hint, .{"pdftoppm"});
        return false;
    };
    const first = @max(offset, 1);
    if (first > pages) {
        out.print("offset {d} is past the last page", .{first});
        return false;
    }
    const last = @min(first + pdf_pages - 1, pages);
    var png = Buf.init(image.max_bytes + 1);
    defer png.free();
    var n: usize = 0;
    var why: []const u8 = if (sandbox.backend == .docker) "pdftoppm could not render its pages (with AWL_SANDBOX=docker it runs in the sandbox's image, which needs poppler-utils)" else "pdftoppm could not render its pages";
    for (first..last + 1) |pg| {
        if (image.seenCount() == image.max_images) {
            why = "not shown: this step already attached 8 images; read it again in the next step";
            break;
        }
        var fb: [24]u8 = undefined;
        const f = std.fmt.bufPrintZ(&fb, "{d}", .{pg}) catch break;
        const pv = [_:null]?[*:0]const u8{ ppm.ptr, "-png", "-r", "100", "-f", f, "-l", f, "-" };
        png.reset();
        _ = linux.lseek(fd, 0, linux.SEEK.SET);
        var nb: [4200]u8 = undefined;
        const done = image.capture(&pv, fd, sandbox.on, true, &png, png.cap, 30_000) catch {
            if (n > 0) out.print("pages {d}-{d} are attached below; ", .{ first, first + n - 1 });
            out.add("[interrupted by user]");
            return error.Cancel;
        };
        if (!done) break;
        image.attach(png.items(), std.fmt.bufPrint(&nb, "{s} page {d}", .{ path, pg }) catch path) catch |e| {
            why = switch (e) {
                error.TooLarge => "a page image is over the 10 MB an image may be",
                error.TooMuch => "not shown: too much image data in one step; read it in the next step",
                else => why,
            };
            break;
        };
        n += 1;
    }
    if (n == 0) {
        out.add(why);
        return false;
    }
    out.print("pages {d}-{d} are attached below as images", .{ first, first + n - 1 });
    if (first + n - 1 < pages) out.print("; read with offset={d} for the next pages", .{first + n});
    if (!image.listed) out.add(image.unsure);
    return true;
}

/// A poppler tool on the PDF (`fd`), in the sandbox when it is on, 30 s at most; Ctrl-C stops it.
fn pdfRun(argv: [*:null]const ?[*:0]const u8, fd: sys.fd_t, into: *Buf, out: *Buf) error{Cancel}!bool {
    return image.capture(argv, fd, sandbox.on, true, into, into.cap, 30_000) catch {
        out.add("[interrupted by user]");
        return error.Cancel;
    };
}

/// The PDF's bytes in a memfd for poppler's stdin: the bytes the sandbox rules were checked on, not
/// a path a link could move.
fn pdfFd(b: []const u8) ?sys.fd_t {
    const rc = linux.memfd_create("awl-pdf", linux.MFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: sys.fd_t = @intCast(rc);
    sys.writeAll(fd, b) catch {
        sys.close(fd);
        return null;
    };
    _ = linux.lseek(fd, 0, linux.SEEK.SET);
    return fd;
}

/// pdftotext's output (a form feed ends each page) with a `--- page N ---` line where each page
/// starts, into `out`. Returns the page count.
fn pdfPages(raw: []const u8, out: *Buf) usize {
    var it = std.mem.splitScalar(u8, raw, '\x0c');
    var n: usize = 0;
    while (it.next()) |pg| {
        if (it.index == null and std.mem.trim(u8, pg, " \n").len == 0) break; // after the last form feed
        n += 1;
        out.print("--- page {d} ---\n", .{n});
        out.add(std.mem.trimEnd(u8, pg, "\n"));
        out.byte('\n');
    }
    return n;
}

/// Too little text for its pages: a scan (a page number or a stamp is not a text layer).
fn scanned(raw: []const u8, pages: usize) bool {
    var k: usize = 0;
    for (raw) |c| k += @intFromBool(!std.ascii.isWhitespace(c));
    return k < 8 * @max(pages, 1);
}

/// The folders above `path` (resolved: no link in it), made one inside the other and never
/// through a link: a command that swaps a folder for a link while write runs gets no folder
/// made where its link points.
fn mkdirs(path: []const u8, perm: u32) bool {
    var made = false;
    var fd = sys.open("/", .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0) catch return made;
    defer sys.close(fd);
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return made;
    var it = std.mem.tokenizeScalar(u8, path[0..slash], '/');
    while (it.next()) |name| {
        var nb: [256]u8 = undefined;
        if (name.len >= nb.len) return made;
        const nz = sys.z(&nb, name);
        made = linux.errno(linux.mkdirat(fd, nz, perm)) == .SUCCESS or made;
        const next = linux.openat(fd, nz, .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
        if (linux.errno(next) != .SUCCESS) return made;
        sys.close(fd);
        fd = @intCast(next);
    }
    return made;
}

/// Atomic write: temp file in the same directory, then rename over the target. The directory is
/// opened first and everything happens relative to it, checked against its real path: a symlink
/// or ".." in the model's path, or one a background job plants between the check and the write,
/// cannot move the target. The temp name is random and opened O_EXCL|O_NOFOLLOW, so a planted
/// link cannot catch it either.
fn write(path: []const u8, parts: []const []const u8, out: *Buf) bool {
    if (!writeAs(path, parts, null, out)) return false;
    undo.wrote(path, parts);
    return true;
}

fn writeAs(path: []const u8, parts: []const []const u8, was: ?undo.Was, out: *Buf) bool {
    var ab: [4096]u8 = undefined;
    var rb: [4096]u8 = undefined;
    var found = sandbox.realPath(sandbox.absolute(path, workdir(), &ab), &rb);
    for (0..3) |_| {
        if (!found.leads_there) found = sandbox.realPath(sandbox.absolute(path, workdir(), &ab), &rb);
    }
    const real = found.text;
    const slash = std.mem.lastIndexOfScalar(u8, real, '/') orelse return errMsg(out, "write", path, error.Sys);
    const leaf = real[slash + 1 ..];
    if (leaf.len == 0) return errMsg(out, "write", path, error.IsDir);
    var names = std.mem.tokenizeScalar(u8, real, '/');
    while (names.next()) |name| if (name.len > 255) {
        out.print("not written: {s}: a name in it is over 255 bytes; use a shorter one", .{path});
        return false;
    };
    if (was != null and !std.mem.eql(u8, real, path)) return errMsg(out, "write", path, error.Access);
    if (sandbox.userHidden(real)) return errMsg(out, "write", path, error.Hidden); // (undo's writes come here too)
    if (deadLink(path, out)) return false;
    if (!found.leads_there) return errMsg(out, "write", path, error.NotFound);
    if (sandbox.unlockable()) |why| return notLocked(out, "written", why);
    if (!sandbox.writable(real)) return errMsg(out, "write", path, error.Access); // before any folder is made
    var rnd: [4]u8 = undefined;
    sys.random(&rnd) catch {
        out.print("not written: {s}: " ++ sys.no_random, .{path});
        return false;
    };
    const mask = if (was != null) linux.syscall1(.umask, 0) else 0;
    const made = mkdirs(real, if (was) |w| w.folders & 0o777 | 0o700 else 0o755);
    if (was != null) _ = linux.syscall1(.umask, mask);
    const dir = if (slash == 0) "/" else real[0..slash];
    const dfd = sys.open(dir, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0) catch |e| return errMsg(out, "write", path, e);
    defer sys.close(dfd);
    var db: [4096]u8 = undefined;
    var fb: [4400]u8 = undefined;
    const dreal = sandbox.fdPath(dfd, &db) orelse return errMsg(out, "write", path, error.Access);
    const freal = std.fmt.bufPrint(&fb, "{s}/{s}", .{ if (dreal.len == 1) "" else dreal, leaf }) catch return errMsg(out, "write", path, error.Sys);
    if (was != null and !std.mem.eql(u8, freal, path)) return errMsg(out, "write", path, error.Access);
    if (sandbox.userHidden(freal)) return errMsg(out, "write", path, error.Hidden);
    if (!sandbox.writable(freal)) return errMsg(out, "write", path, error.Access);
    // the path was checked before the directory was opened: a link swapped in since then
    // must not turn an ordinary write into one to a guarded file
    if (sandbox.guardedPath(freal) and !guard_ok) {
        out.print("not written: {s} is guarded and this call was not approved for it", .{freal});
        refuse(.sandbox);
        return false;
    }
    var tb: [300]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tb, "{s}.awl-{x}", .{ leaf[0..@min(leaf.len, 200)], std.mem.readInt(u32, &rnd, .little) }) catch return errMsg(out, "write", path, error.Sys);
    var fmode: linux.mode_t = if (was != null) 0o600 else 0o644;
    var zl: [256]u8 = undefined;
    var st: linux.Statx = undefined;
    const there = linux.errno(linux.statx(dfd, sys.z(&zl, leaf), 0, .{ .MODE = true, .TYPE = true, .UID = true, .GID = true }, &st)) == .SUCCESS;
    const old_file = there and linux.S.ISREG(st.mode);
    if (there and linux.S.ISDIR(st.mode)) return errMsg(out, "write", path, error.IsDir);
    if (there and !old_file) return errMsg(out, "write", path, error.NotRegular);
    if (old_file and was == null) fmode = st.mode & 0o7777;
    var zt: [300]u8 = undefined;
    const fd_rc = linux.openat(dfd, sys.z(&zt, tmp), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, fmode);
    const fd: i32 = @intCast(sys.check(fd_rc) catch |e| return errMsg(out, "write", path, e));
    defer sys.close(fd);
    const same_owner = old_file and was == null and linux.errno(linux.fchown(fd, st.uid, st.gid)) == .SUCCESS;
    if (old_file and was == null and !same_owner) _ = linux.fchown(fd, std.math.maxInt(u32), st.gid);
    const filled = for (parts) |p| {
        sys.writeAll(fd, p) catch |e| break e;
    } else {};
    const said = out.len;
    if (was) |w| undo.giveBack(fd, w, if (old_file) w.file & (st.mode | 0o7111) else w.file, out) else if (old_file) _ = linux.fchmod(fd, if (same_owner) fmode else fmode & 0o777);
    const done = if (filled) sys.check(linux.renameat(dfd, sys.z(&zt, tmp), dfd, sys.z(&zl, leaf))) else |e| e;
    _ = done catch |e| {
        const is_dir = sys.last_errno == .ISDIR;
        out.truncate(said);
        if (same_owner or was != null) _ = linux.fchown(fd, linux.geteuid(), std.math.maxInt(u32));
        _ = linux.unlinkat(dfd, sys.z(&zt, tmp), 0);
        return errMsg(out, "write", path, if (is_dir) error.IsDir else e);
    };
    if (was) |w| if (made) undo.folderNote(w.folders, out);
    reads.wrote(freal, parts);
    return true;
}

/// Log files under /tmp are created fresh and never through a link: /tmp is writable from inside the
/// sandbox, so a command could plant `/tmp/awl-PID-N.log -> ~/.bashrc` for the next command's output.
const log_flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true };
const log_cap: usize = 64 << 20;

const names_tried = 1 << 16;

fn newLog(name: []u8, comptime end: []const u8, seq: *usize, flags: linux.O) !struct { sys.fd_t, [:0]const u8 } {
    for (0..names_tried) |_| { // a name a command planted (a link into $HOME) is skipped, never followed
        seq.* += 1;
        const path = try std.fmt.bufPrintZ(name, "/tmp/awl-{d}-" ++ end, .{ linux.getpid(), seq.* });
        return .{ sys.open(path, flags, 0o600) catch |e| if (e == error.Exists) continue else return e, path };
    }
    return error.Exists;
}

pub fn keepText(text: []const u8, name: *[64]u8) ?[]const u8 {
    const f, const path = newLog(name, "{d}.txt", &log_seq, log_flags) catch return null;
    defer sys.close(f);
    sys.writeAll(f, text) catch {
        _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
        return null;
    };
    return path;
}

const tee_flags = blk: {
    var f = log_flags;
    f.ACCMODE = .RDWR;
    break :blk f;
};

const Log = struct {
    fd: sys.fd_t = -1,
    pos: usize = 0,
    round: bool = false,
    failing: bool = false,
    owed: []const u8 = "",
    whole: ?usize = null,
    since: usize = 0,

    const half = log_cap / 2;
    const cut = "\n[awl: the middle of this output is left out here; its last 32 MB follow]\n";
    const start = half + cut.len;
    const end = start + half;
    const no_room = "\n[awl: the disk was full: some output is missing here]\n";
    const unsorted = "\n[awl: this copy was stopped while it put the 32 MB above in order]\n";

    fn put(l: *Log, bytes: []const u8) void {
        if (l.fd < 0) return;
        var s = bytes;
        while (s.len > 0) {
            if (l.pos == end) {
                if (!l.round) _ = l.write(cut, half);
                if (l.whole) |n| l.whole = @min(n, half);
                l.round = true;
                l.pos = start;
            }
            const next = if (l.owed.len > 0) &l.owed else &s;
            const n = l.write(next.*[0..@min(next.len, end - l.pos)], l.pos);
            l.pos += n;
            next.* = next.*[n..];
            if (n == 0 and l.failing) break;
            if (n == 0) l.miss();
            if (next == &s and n > 0) {
                l.failing = false;
                l.since += n;
            }
        }
        if (!l.round) return;
        if (l.whole == half and l.since >= half) l.whole = null;
        var b: [200]u8 = undefined;
        _ = l.write(std.fmt.bufPrint(&b, "\n[awl: over 64 MB: until the job ends, its newest output is not here at the end but before byte {d}: head -c {d} this file | tail]\n", .{ l.pos, l.pos }) catch return, end);
    }

    fn miss(l: *Log) void {
        l.failing = true;
        l.since = 0;
        l.owed = no_room;
        l.pos -= @min(no_room.len, l.pos - if (l.round) start else 0);
        if (l.whole == null) l.whole = if (l.round) half else l.pos;
    }

    fn afterGap(l: *const Log) []const u8 {
        if (l.round or l.pos == end) return if (l.since >= half) ", and its last 32 MB" else ", then part of its last 32 MB";
        return if (!l.failing and l.pos > l.whole.? + no_room.len) ", then from where the disk had room again" else "";
    }

    fn write(l: *const Log, s: []const u8, at: usize) usize {
        while (true) return sys.check(linux.pwrite(l.fd, s.ptr, s.len, @intCast(at))) catch |e| {
            if (e == error.Interrupted) continue;
            return 0;
        };
    }

    fn finish(l: *Log) void {
        if (l.fd < 0 or !l.round) return;
        l.round = false;
        _ = l.write(unsorted, end);
        _ = linux.ftruncate(l.fd, end + unsorted.len);
        if (l.pos < end and !(l.reverse(start, l.pos) and l.reverse(l.pos, end) and l.reverse(start, end))) return;
        _ = linux.ftruncate(l.fd, end);
        l.pos = end;
    }

    fn reverse(l: *const Log, from: usize, to: usize) bool {
        var x: [32 << 10]u8 = undefined;
        var y: [32 << 10]u8 = undefined;
        var a = from;
        var b = to;
        while (b - a > 1) {
            const n = @min(x.len, (b - a) / 2);
            b -= n;
            if (!l.all(.read, x[0..n], a) or !l.all(.read, y[0..n], b)) return false;
            std.mem.reverse(u8, x[0..n]);
            std.mem.reverse(u8, y[0..n]);
            if (!l.all(.write, y[0..n], a) or !l.all(.write, x[0..n], b)) return false;
            a += n;
        }
        return true;
    }

    fn all(l: *const Log, how: enum { read, write }, s: []u8, at: usize) bool {
        var i: usize = 0;
        while (i < s.len) {
            const off: i64 = @intCast(at + i);
            const rc = if (how == .read) linux.pread(l.fd, s[i..].ptr, s.len - i, off) else linux.pwrite(l.fd, s[i..].ptr, s.len - i, off);
            const n = sys.check(rc) catch |e| if (e == error.Interrupted) continue else return false;
            if (n == 0) return false;
            i += n;
        }
        return true;
    }
};

test "Log: what a full disk does not take is marked where it is missing, once there is room for the mark" {
    var pb: [64]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&pb, "/tmp/awl-{d}-full.log", .{linux.getpid()});
    var l = Log{ .fd = try sys.open(path, tee_flags, 0o600) };
    defer sys.close(l.fd);
    _ = linux.unlink(path);
    var before: linux.Sigaction = undefined;
    _ = linux.sigaction(.XFSZ, &sys.no_op, &before);
    defer _ = linux.sigaction(.XFSZ, &before, null);
    var limit: linux.rlimit = undefined;
    _ = linux.getrlimit(.FSIZE, &limit);
    const room = limit.cur;
    defer {
        limit.cur = room;
        _ = linux.setrlimit(.FSIZE, &limit);
    }
    const mark = Log.no_room;
    for ([_]usize{ 0, 100 + mark.len, room }, [_][]const u8{ "lost", "a" ** 300, "end\n" }) |most, said| {
        limit.cur = most;
        _ = linux.setrlimit(.FSIZE, &limit);
        l.put(said);
        l.put(said);
    }
    const want = mark ++ "a" ** (100 - mark.len) ++ mark ++ "end\nend\n";
    var got: [want.len + 1]u8 = undefined;
    try t.expectEqual(want.len, linux.pread(l.fd, &got, got.len, 0));
    try t.expectEqualStrings(want, got[0..want.len]);
    try t.expectEqual(@as(?usize, 0), l.whole);
}

test "Log: what is over 64 MB keeps its first and last 32 MB in order, read while it grows and at its end" {
    var pb: [64]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&pb, "/tmp/awl-{d}-ring.log", .{linux.getpid()});
    var l = Log{ .fd = try sys.open(path, tee_flags, 0o600) };
    defer sys.close(l.fd);
    _ = linux.unlink(path);
    var chunk: [1000]u8 = undefined;
    var n: u64 = 0;
    const lines = 7_000_000;
    while (n < lines) : (n += 100) {
        for (0..100) |i| _ = std.fmt.bufPrint(chunk[i * 10 ..][0..10], "{d:0>9}\n", .{n + i}) catch unreachable;
        l.put(&chunk);
    }
    var got: [Log.cut.len + 32]u8 = undefined;
    try t.expect(l.round and l.all(.read, got[0..10], l.pos - 10));
    try t.expectEqualStrings("006999999\n", got[0..10]);
    l.finish();
    try t.expect(l.whole == null and !l.all(.read, got[0..1], Log.end));
    try t.expect(l.all(.read, got[0..], Log.half - 12));
    try t.expect(std.mem.startsWith(u8, &got, "003355442\n00" ++ Log.cut));
    const from = lines * 10 - Log.half;
    var at: usize = 0;
    while (at < Log.half) : (at += 9973) {
        try t.expect(l.all(.read, got[0..1], Log.start + at));
        var nb: [10]u8 = undefined;
        const line = try std.fmt.bufPrint(&nb, "{d:0>9}\n", .{(from + at) / 10});
        try t.expectEqual(line[(from + at) % 10], got[0]);
    }
}

/// Results start with this; context elision keeps every message that carries it.
pub const todo_marker = "Checklist (current):";

fn todo(items: anytype, out: *Buf) ?struct { done: usize, of: usize } {
    if (items.len > 50) {
        out.add("too many items (max 50); group them");
        return null;
    }
    const marks = [_][2][]const u8{ .{ "pending", "[ ]" }, .{ "doing", "[>]" }, .{ "done", "[x]" }, .{ "skip", "[-]" } };
    const mark = struct {
        fn of(status: []const u8, in: []const [2][]const u8) ?[]const u8 {
            return for (in) |k| (if (std.mem.eql(u8, status, k[0])) break k[1]) else null;
        }
    }.of;
    for (items) |it| if (mark(it.status.v, &marks) == null) {
        out.print("unknown status \"{s}\" for \"{s}\"; use pending, doing, done or skip", .{ it.status.v, it.text.v });
        return null;
    };
    out.add(todo_marker);
    var open: usize = 0;
    for (items) |it| {
        const m = mark(it.status.v, &marks).?;
        out.print("\n{s} {s}", .{ m, it.text.v });
        open += @intFromBool(m[1] != 'x' and m[1] != '-');
    }
    out.print("\n({d}/{d} done)", .{ items.len - open, items.len });
    return .{ .done = items.len - open, .of = items.len };
}

const max_edits = 64;
const Pair = struct { old: []const u8, new: []const u8 };

fn edit(path: []const u8, old: []const u8, new: []const u8, out: *Buf) bool {
    return editFile(path, &.{.{ .old = old, .new = new }}, out);
}

fn editFile(path: []const u8, pairs: []const Pair, out: *Buf) bool {
    for (pairs, 0..) |p, k| if (p.old.len == 0) {
        editLabel(k, pairs.len, out);
        out.add("old_string is empty; use write to create a file");
        return false;
    };
    const m = mapFile(path) catch |e| return errMsg(out, "edit", path, e);
    defer m.deinit();
    var conv = Buf.init(1 << 30);
    defer conv.free();
    var fixed: [max_edits]Pair = undefined;
    for (pairs, 0..) |p, k| fixed[k] = crlfPair(m.bytes, p, &conv);
    // Models writing raw tool arguments (XML formats) sometimes escape quotes as if in JSON: t[\"due\"].
    // When the text as sent is not there but the unescaped text occurs exactly once, use that (new text too).
    var unesc = false;
    for (fixed[0..pairs.len]) |*f| {
        if (std.mem.indexOf(u8, m.bytes, f.old) != null) continue;
        if (std.mem.indexOf(u8, f.old, "\\\"") == null and std.mem.indexOf(u8, f.old, "\\'") == null) continue;
        const o0 = conv.len;
        dropQuoteEscapes(f.old, &conv);
        const n0 = conv.len;
        dropQuoteEscapes(f.new, &conv);
        const o = conv.items()[o0..n0];
        if (std.mem.count(u8, m.bytes, o) == 1) {
            f.* = .{ .old = o, .new = conv.items()[n0..] };
            unesc = true;
        }
    }
    return editIn(path, m.bytes, fixed[0..pairs.len], unesc, out);
}

fn dropQuoteEscapes(s: []const u8, out: *Buf) void {
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len and (s[i + 1] == '"' or s[i + 1] == '\'')) continue;
        out.byte(s[i]);
    }
}

/// Replace every occurrence of `old` (exact text; CRLF files are matched like edit does).
fn replaceAll(path: []const u8, old: []const u8, new: []const u8, out: *Buf) bool {
    if (old.len == 0) {
        out.add("old_string is empty");
        return false;
    }
    const m = mapFile(path) catch |e| return errMsg(out, "edit", path, e);
    defer m.deinit();
    var conv = Buf.init((old.len + new.len) * 2 + 16);
    defer conv.free();
    const f = crlfPair(m.bytes, .{ .old = old, .new = new }, &conv);
    const o = f.old;
    const nw = f.new;
    const count = std.mem.count(u8, m.bytes, o);
    if (count == 0) {
        if (mapped.gotShorter(path, out)) return false;
        out.print("old_string not found in {s}.", .{path});
        if (!missHint(m.bytes, o, out)) out.add(" Read the file and copy the text exactly, including whitespace.");
        return false;
    }
    var body = Buf.init(m.bytes.len + count * (nw.len + 1) + 16);
    defer body.free();
    var spans: [3]Span = undefined;
    var ns: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, m.bytes, pos, o)) |i| {
        body.add(m.bytes[pos..i]);
        if (ns < spans.len) {
            spans[ns] = .{ .at = body.len, .len = nw.len };
            ns += 1;
        }
        body.add(nw);
        pos = i + o.len;
    }
    body.add(m.bytes[pos..]);
    if (mapped.gotShorter(path, out)) return false;
    if (dry) {
        ui.diff(path, m.bytes, body.items(), true);
        return true;
    }
    if (!write(path, &.{body.items()}, out)) return false;
    ui.diff(path, m.bytes, body.items(), false);
    glance.edited(m.bytes, body.items());
    out.print("replaced {d} occurrences in {s}", .{ count, path });
    if (count > ns) out.print(" (the first {d} shown)", .{ns});
    showChanged(body.items(), spans[0..ns], out);
    return true;
}

/// CRLF files: models write \n. The new text takes the ending of the line the old text is found on
/// as sent; old text not found as sent is looked for with \r\n.
fn crlfPair(file: []const u8, p: Pair, conv: *Buf) Pair {
    const at = std.mem.indexOf(u8, file, p.old);
    if (at) |x| {
        const e = std.mem.indexOfScalarPos(u8, file, x, '\n') orelse std.mem.lastIndexOfScalar(u8, file[0..x], '\n') orelse return p;
        if (e == 0 or file[e - 1] != '\r') return p;
    } else if (std.mem.indexOf(u8, file, "\r\n") == null) return p;
    const o0 = conv.len;
    if (at == null) toCrlf(p.old, conv);
    const n0 = conv.len;
    toCrlf(p.new, conv);
    return .{ .old = if (at == null) conv.items()[o0..n0] else p.old, .new = conv.items()[n0..] };
}

const Span = struct { at: usize, len: usize };

/// After an edit: the changed lines as the file now reads, with one line around each change, numbered as
/// read numbers them (the first line of each part and every 10th), so the model can check the result and
/// anchor its next edit without reading the file again. About 3 KB at most.
fn showChanged(text: []const u8, spans: []const Span, out: *Buf) void {
    if (text.len == 0) {
        out.add("; the file is now empty");
        return;
    }
    const cap = out.len + 3 * 1024;
    out.add(":\n");
    var shown_to: usize = 0; // next line not yet shown (1-based), across parts
    var keys = redact.Keys{ .s = text };
    for (spans, 0..) |sp, j| {
        var first = std.mem.count(u8, text[0..sp.at], "\n") + 1;
        const end = if (sp.len > 0) sp.at + sp.len - 1 else sp.at;
        var last = first + std.mem.count(u8, text[sp.at..@min(end, text.len)], "\n");
        first -|= 1; // a line of context before and after
        if (first == 0) first = 1;
        last += 1;
        if (first < shown_to) first = shown_to;
        if (first > last) continue;
        if (j > 0 and first > shown_to) out.add("…\n");
        // line `first` starts after the (first-1)-th newline
        var at: usize = 0;
        var n: usize = 1;
        while (n < first) : (n += 1) at = (std.mem.indexOfScalarPos(u8, text, at, '\n') orelse return) + 1;
        while (n <= last and at < text.len) : (n += 1) {
            if (out.len >= cap) {
                out.add("[… more changed lines; read the file to see them]\n");
                return;
            }
            const e = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
            const full = std.mem.trimEnd(u8, text[at..e], "\r");
            var line = full;
            var cut = false;
            var k0: usize = 0;
            var more = false;
            if (line.len > 400) { // a minified line: 400 bytes of it, from a little before its first change when that is further in
                for (spans) |x| if (x.at >= at and x.at <= at + full.len) {
                    if (x.at - at > 300) k0 = x.at - at - 100;
                    break;
                };
                while (k0 > 0 and full[k0] & 0xc0 == 0x80) k0 -= 1;
                line = full[k0..];
                if (line.len > 400) {
                    var k: usize = 400;
                    while (k > 0 and line[k] & 0xc0 == 0x80) k -= 1;
                    line = line[0..k];
                    cut = true;
                }
                for (spans) |x| more = more or (x.at > at + k0 + line.len and x.at <= at + full.len);
            }
            if (n == first or n % 10 == 0) out.print("{d}→", .{n});
            if (k0 > 0) out.add("…");
            out.add(if (keys.cut(at + k0, at + k0 + line.len)) redact.Keys.mark else line);
            out.add(if (cut) "…" else "");
            out.add(if (more) " [this line has more changes further on; read it to see them]\n" else "\n");
            at = e + 1;
        }
        shown_to = n;
    }
}

fn toCrlf(s: []const u8, out: *Buf) void {
    for (s, 0..) |c, i| {
        if (c == '\n' and (i == 0 or s[i - 1] != '\r')) out.byte('\r');
        out.byte(c);
    }
}

fn editLabel(k: usize, n: usize, out: *Buf) void {
    if (n > 1) out.print("edit {d} of {d}: ", .{ k + 1, n });
}

fn preview(path: []const u8, pairs: []const Pair, all: bool, out: *Buf) bool {
    dry = true;
    defer dry = false;
    return if (all) replaceAll(path, pairs[0].old, pairs[0].new, out) else editFile(path, pairs, out);
}

fn showsBefore(path: []const u8) bool {
    return ask != null and (mode == .ask or mode == .plan or isGuarded(path));
}

pub fn isGuarded(path: []const u8) bool {
    var ab: [4096]u8 = undefined;
    var nb: [4096]u8 = undefined;
    return sandbox.guardedPath(sandbox.resolve(sandbox.absolute(path, workdir(), &ab), &nb));
}
var dry = false;

fn sayPlaces(bytes: []const u8, old: []const u8, path: []const u8, out: *Buf) void {
    var named: [5]usize = undefined;
    var places: usize = 0;
    var lines: usize = 0;
    var line: usize = 1;
    var last: usize = 0;
    var seen: usize = 0;
    var pos: usize = 0;
    const step = if (std.mem.count(u8, bytes, old) > 1) old.len else 1;
    while (std.mem.indexOfPos(u8, bytes, pos, old)) |i| : (pos = i + step) {
        line += std.mem.count(u8, bytes[seen..i], "\n");
        seen = i;
        places += 1;
        if (line != last) {
            if (lines < named.len) named[lines] = line;
            lines += 1;
            last = line;
        }
    }
    out.print("old_string matches {d} places in {s}, on line{s} ", .{ places, path, if (lines == 1) "" else "s" });
    for (named[0..@min(lines, named.len)], 0..) |n, k| out.print("{s}{d}", .{ if (k == 0) "" else ", ", n });
    if (lines > named.len) out.print(" and {d} more", .{lines - named.len});
}

fn editIn(path: []const u8, bytes: []const u8, pairs: []const Pair, unesc: bool, out: *Buf) bool {
    var at: [max_edits]usize = undefined; // match offset per pair
    for (pairs, 0..) |p, k| {
        const i = std.mem.indexOf(u8, bytes, p.old) orelse {
            if (mapped.gotShorter(path, out)) return false;
            editLabel(k, pairs.len, out);
            out.print("old_string not found in {s}.", .{path});
            if (!missHint(bytes, p.old, out)) out.add(" Read the file and copy the text exactly, including whitespace.");
            if (pairs.len > 1) out.add(" No changes were made.");
            return false;
        };
        if (std.mem.indexOfPos(u8, bytes, i + 1, p.old) != null) {
            editLabel(k, pairs.len, out);
            sayPlaces(bytes, p.old, path, out);
            out.add(". Add surrounding lines to make it unique, or change them all with replace_all: true");
            out.add(if (pairs.len > 1) " in a call of its own. No changes were made." else ".");
            return false;
        }
        at[k] = i;
    }
    // Order by position (insertion sort; n <= 64) and reject overlaps.
    var ord: [max_edits]usize = undefined;
    for (0..pairs.len) |k| {
        var j = k;
        while (j > 0 and at[ord[j - 1]] > at[k]) : (j -= 1) ord[j] = ord[j - 1];
        ord[j] = k;
    }
    for (1..pairs.len) |j| {
        const a = ord[j - 1];
        const b = ord[j];
        if (at[a] + pairs[a].old.len > at[b]) {
            out.print("edits {d} and {d} overlap in {s}; merge them into one edit. No changes were made.", .{ @min(a, b) + 1, @max(a, b) + 1, path });
            return false;
        }
    }
    var segs: [2 * max_edits + 1][]const u8 = undefined;
    var ns: usize = 0;
    var pos: usize = 0;
    for (ord[0..pairs.len]) |k| {
        segs[ns] = bytes[pos..at[k]];
        segs[ns + 1] = pairs[k].new;
        ns += 2;
        pos = at[k] + pairs[k].old.len;
    }
    segs[ns] = bytes[pos..];
    var size: usize = 16;
    for (segs[0 .. ns + 1]) |x| size += x.len;
    var now = Buf.init(size); // the whole new text: Buf stops adding at its size
    defer now.free();
    for (segs[0 .. ns + 1]) |x| now.add(x);
    if (mapped.gotShorter(path, out)) return false;
    if (dry) {
        ui.diff(path, bytes, now.items(), true);
        return true;
    }
    if (!write(path, &.{now.items()}, out)) return false;
    ui.diff(path, bytes, now.items(), false);
    glance.edited(bytes, now.items());
    var spans: [max_edits]Span = undefined;
    var shift: isize = 0; // where each change is in the new text
    for (ord[0..pairs.len], 0..) |k, j| {
        spans[j] = .{ .at = @intCast(@as(isize, @intCast(at[k])) + shift), .len = pairs[k].new.len };
        shift += @as(isize, @intCast(pairs[k].new.len)) - @as(isize, @intCast(pairs[k].old.len));
    }
    defer showChanged(now.items(), spans[0..pairs.len], out);
    defer if (unesc) out.add(" (matched after removing backslashes before quotes; new_string unescaped the same way)");
    var minus: usize = 0;
    var plus: usize = 0;
    for (pairs) |p| {
        minus += std.mem.count(u8, p.old, "\n") + 1;
        plus += std.mem.count(u8, p.new, "\n") + 1;
    }
    if (pairs.len == 1) {
        out.print("edited {s} at line {d} (-{d} +{d} lines)", .{ path, std.mem.count(u8, bytes[0..at[0]], "\n") + 1, minus, plus });
        return true;
    }
    out.print("edited {s}: {d} changes at lines ", .{ path, pairs.len });
    for (ord[0..pairs.len], 0..) |k, j| out.print("{s}{d}", .{ if (j == 0) "" else ", ", std.mem.count(u8, bytes[0..at[k]], "\n") + 1 });
    out.print(" (-{d} +{d} lines)", .{ minus, plus });
    return true;
}

/// Where a missing old_string stops matching the file: the longest leading part of it that occurs in the file
/// (binary search; whether a prefix occurs is monotone in its length), then the file line and the old_string line
/// at the first difference. A stray leading quote or backtick (models copy them from template strings) is retried
/// without. False when not even 8 bytes match, so the caller gives the generic hint.
fn missHint(bytes: []const u8, old: []const u8, out: *Buf) bool {
    var o = std.mem.trim(u8, old, " \t\r\n");
    var dropped: ?u8 = null;
    var k = matchedPrefix(bytes, o);
    if (k < 8 and o.len > 1 and std.mem.indexOfScalar(u8, "`'\"", o[0]) != null) {
        const k2 = matchedPrefix(bytes, o[1..]);
        if (k2 >= 8) {
            dropped = o[0];
            o = o[1..];
            k = k2;
        }
    }
    if (k < 8) return false;
    const pos = std.mem.indexOf(u8, bytes, o[0..k]).?;
    const fd = pos + k; // first byte that differs, in the file
    const fs = if (std.mem.lastIndexOfScalar(u8, bytes[0..fd], '\n')) |n| n + 1 else 0;
    const fl = std.mem.trimEnd(u8, bytes[fs .. std.mem.indexOfScalarPos(u8, bytes, fd, '\n') orelse bytes.len], "\r");
    const line = std.mem.count(u8, bytes[0..fs], "\n") + 1;
    const part = around(fl, fd - fs);
    const lo = @intFromPtr(part.ptr) - @intFromPtr(bytes.ptr);
    var keys = redact.Keys{ .s = bytes };
    const has = if (keys.cut(lo, lo + part.len)) redact.Keys.mark else part;
    if (k == o.len) {
        if (dropped) |c|
            out.print(" Without its leading {c} it occurs at line {d}: `{s}`", .{ c, line, has })
        else
            out.print(" It occurs at line {d} with different whitespace around it: `{s}`", .{ line, has });
        return true;
    }
    if (dropped) |c| out.print(" Without its leading {c} it", .{c}) else out.add(" It");
    const os = if (std.mem.lastIndexOfScalar(u8, o[0..k], '\n')) |n| n + 1 else 0;
    const ol = std.mem.trimEnd(u8, o[os .. std.mem.indexOfScalarPos(u8, o, k, '\n') orelse o.len], "\r");
    const ws = std.mem.eql(u8, std.mem.trim(u8, fl, " \t"), std.mem.trim(u8, ol, " \t"));
    out.print(" matches the file up to line {d}, where the file has ", .{line});
    quoted(out, has);
    out.add(" and old_string has ");
    quoted(out, around(ol, k - os));
    out.print("{s}.", .{if (ws) " (whitespace differs)" else ""});
    return true;
}

fn matchedPrefix(bytes: []const u8, o: []const u8) usize {
    var lo: usize = 0; // o[0..lo] occurs
    var hi: usize = o.len + 1; // o[0..hi] does not (or past the end)
    while (hi - lo > 1) {
        const mid = lo + (hi - lo) / 2;
        if (std.mem.indexOf(u8, bytes, o[0..mid]) != null) lo = mid else hi = mid;
    }
    return lo;
}

/// At most 160 bytes of a line, starting up to 60 before column `col` when the line is longer, so the
/// difference stays in view; cut on UTF-8 boundaries.
fn around(s: []const u8, col: usize) []const u8 {
    var a: usize = if (s.len > 160 and col > 60) @min(col - 60, s.len - 160) else 0;
    while (a > 0 and (s[a] & 0xC0) == 0x80) a -= 1;
    var c = @min(s.len, a + 160);
    while (c < s.len and c > a and (s[c] & 0xC0) == 0x80) c -= 1;
    return s[a..c];
}

fn quoted(out: *Buf, s: []const u8) void {
    if (std.mem.trim(u8, s, " \t").len == 0) out.add("an empty line") else out.print("`{s}`", .{s});
}

const Kind = enum { bash, find, agent, agy }; // find: the @file picker's fd listing; agent: a subagent (awl --sub); agy: Antigravity's CLI
/// Paths the model read or changed this session (for compaction summaries). Up to 64 each.
pub const PathSet = struct {
    buf: [64][200]u8 = undefined,
    len: [64]u8 = undefined,
    n: usize = 0,
    pub fn note(self: *PathSet, p: []const u8) void {
        if (p.len == 0 or p.len > 200) return;
        for (0..self.n) |i| if (std.mem.eql(u8, self.buf[i][0..self.len[i]], p)) return;
        if (self.n == self.buf.len) return;
        @memcpy(self.buf[self.n][0..p.len], p);
        self.len[self.n] = @intCast(p.len);
        self.n += 1;
    }
    /// One path per line: a newline in a name shows as a space, or the name could add lines of its own.
    pub fn list(self: *const PathSet, out: *Buf) void {
        for (0..self.n) |i| {
            for (self.buf[i][0..self.len[i]]) |c| out.byte(if (c == '\n') ' ' else c);
            out.byte('\n');
        }
    }
};
pub var files_read = PathSet{};
pub var files_changed = PathSet{};

/// Did a `read` this session name this git path (as written, or resolved)?
fn hadRead(gitpath: []const u8) bool {
    var rb: [4096]u8 = undefined;
    for (0..files_read.n) |i| {
        const s = files_read.buf[i][0..files_read.len[i]];
        if (std.mem.eql(u8, s, gitpath) or std.mem.eql(u8, undo.gitName(s, &rb), gitpath)) return true;
    }
    return false;
}

pub fn startOf(s: []const u8, b: []u8) usize {
    const l = agents.cutUtf8(s, b.len);
    @memcpy(b[0..l.len], l);
    const whole = l.len - if (l.len < s.len) redact.edge(l) else 0; // no half of a key
    return if (redact.on) redact.scan(b[0..whole]).len else whole;
}

// Background jobs (bash with background=true): own session, output in a log file.
// grp != 0: what a command left running in the background (`cmd &`) still writes to its output after it exited;
// pid is then the drainer that copies that output to the log, and grp the command's process group.
const Job = struct {
    pid: linux.pid_t = 0,
    grp: linux.pid_t = 0,
    drain: linux.pid_t = 0,
    told: ?*volatile u8 = null,
    lost: bool = false,
    pipe: u64 = 0,
    id: usize = 0,
    session: session.Place = .{},
    log: [96]u8 = undefined,
    log_n: usize = 0,
    cmd: [60]u8 = undefined,
    cmd_n: usize = 0,
    lead: linux.pid_t = 0,
    stopped: bool = false, // by the user, in the ← view
    alone_until: u64 = 0,
    end: u64 = 0, // when awl saw that it had ended (0: it runs); reapJobs tells the model later
    code: u32 = 0,
    status: ?u32 = null,
    t0: u64 = 0,
    line: [300]u8 = undefined, // the command again, as much as a preview shows
    line_n: usize = 0,

    fn command(j: *Job, cmd_: []const u8) void {
        j.cmd_n = startOf(cmd_, &j.cmd);
        j.line_n = startOf(cmd_, &j.line);
    }
    /// One the end of a reply waits for, and whose end wakes the model: not what a command left behind,
    /// nor one the user stopped (that is told with the next tool result or prompt).
    fn awaited(j: *const Job) bool {
        return j.pid != 0 and j.grp == 0 and !j.stopped;
    }
    fn sids(j: *const Job) [2]linux.pid_t {
        return if (j.grp != 0) .{ j.grp, j.grp } else sessionsOf(j.pid, j.lead, sandbox.on);
    }
    fn reap(j: *Job) ?u32 {
        if (j.status == null) j.status = endedWith(j.pid);
        return j.status;
    }
};
var job_mem = Buf.init(@sizeOf(Job) << 16);
var jobs: []Job = &.{};
const job_max = 16;
pub var jobs_outlive = false;

fn freeSlot() ?*Job {
    for (jobs) |*j| if (j.pid == 0) return j;
    if (job_mem.extend(@sizeOf(Job)).len < @sizeOf(Job)) return null;
    jobs = @alignCast(std.mem.bytesAsSlice(Job, job_mem.items()));
    jobs[jobs.len - 1] = .{};
    return &jobs[jobs.len - 1];
}

fn jobsFull() bool {
    seeEnds();
    var n: usize = 0;
    for (jobs) |j| n += @intFromBool(j.pid != 0 and j.grp == 0 and j.end == 0);
    return n >= job_max;
}
var job_seq: usize = 0;

fn tracked() bool {
    return !sandbox.on and @import("agent.zig").wait_jobs;
}

fn startJob(cmd: [*:0]const u8, out: *Buf) bool {
    const slot = (if (jobsFull()) null else freeSlot()) orelse {
        out.add("too many background jobs (16); stop one with kill first");
        refuse(.awl);
        return false;
    };
    const lfd, const path = newLog(&slot.log, "job{d}.log", &job_seq, tee_flags) catch |e| return errMsg(out, "background", std.mem.sliceTo(&slot.log, 0), e);
    sandbox.begin();
    const alone_until = startsAlone();
    var p: [2]i32 = undefined;
    _ = sys.check(linux.pipe2(&p, .{ .CLOEXEC = true })) catch |e| {
        sys.close(lfd);
        return errMsg(out, "background", "pipe", e);
    };
    const pipe = inode(p[0]);
    const told = if (tracked()) null else toldAt(job_seq);
    const drainer: ?linux.pid_t = if (tracked()) forkDrain(p[0], .{ .fd = lfd }) else if (detachDrain(p[0], .{ .fd = lfd }, told)) 0 else null;
    sys.close(p[0]);
    sys.close(lfd);
    if (drainer == null) {
        sys.close(p[1]);
        return errMsg(out, "background", "fork", error.Sys);
    }
    var pp: [2]i32 = .{ -1, -1 };
    _ = linux.pipe2(&pp, .{ .CLOEXEC = true });
    const JobCommand = struct {
        cmd: [*:0]const u8,
        out: i32,
        inner_pid: i32,
        pub fn run(c: *const @This()) noreturn {
            _ = linux.setsid(); // own session and process group: no terminal signals, one kill stops it all
            const devnull = linux.open("/dev/null", .{}, 0);
            _ = linux.dup2(@intCast(devnull), 0);
            _ = linux.dup2(c.out, 1);
            _ = linux.dup2(c.out, 2);
            sys.unblockAll();
            var env: [1024]?[*:0]const u8 = undefined;
            const av = [_:null]?[*:0]const u8{ "/bin/bash", "-c", c.cmd };
            const e = sandbox.envp(sys.envp, &env);
            if (!sandbox.on) passOn(c.inner_pid, c.cmd);
            if (sandbox.on) sandbox.execIn(&av, e, @ptrCast(workdir().ptr), c.inner_pid);
            _ = linux.execve(av[0].?, &av, e);
            linux.exit_group(127);
        }
    };
    const pid_rc = sandbox.forkCommand(sandbox.net, &JobCommand{ .cmd = cmd, .out = p[1], .inner_pid = pp[1] });
    _ = sys.check(pid_rc) catch |e| {
        for ([_]i32{ p[1], pp[0], pp[1] }) |f| if (f >= 0) sys.close(f);
        if (drainer.? != 0) _ = endsSoon(drainer.?);
        return errMsg(out, "background", "fork", e);
    };
    sys.close(p[1]);
    // Inside the sandbox the job has its own pid; the model needs that one to stop it.
    var said = Said{};
    if (pp[0] >= 0) {
        sys.close(pp[1]);
        said = saidPids(pp[0]);
        sys.close(pp[0]);
    }
    const pid = if (sandbox.on) @as(linux.pid_t, @intCast(pid_rc)) else said.command(@intCast(pid_rc));
    const shown = said.shown orelse pid;
    var stop_b: [192]u8 = undefined;
    const c = std.mem.span(cmd);
    slot.* = .{ .pid = pid, .alone_until = alone_until, .drain = drainer.?, .told = told, .pipe = pipe, .id = job_seq, .session = session.here(), .log = slot.log, .log_n = path.len, .lead = said.lead orelse 0, .t0 = sys.nowNs() };
    slot.command(c);
    summary.ran = .{ .background = job_seq };
    // The sandbox's pid namespace (or container) ends with awl, and a detached process with it.
    const life = if (jobs_outlive) " only if this run fails, is stopped or runs out of steps or time; after a normal end it goes on" else if (sandbox.on) ", like anything started in the sandbox; if it must keep running, report how to start it" else "; detach what must keep running instead (setsid, all I/O redirected)";
    out.print("started background job {d} (pid {d}); output goes to {s}. You are told when it exits: do not sleep or poll for it. awl stops it on exit{s}. Stop it with: {s}{s}", .{ job_seq, shown, path, life, said.stopWith(&stop_b, "kill -- -", shown), missedByIt(c) });
    return true;
}

const Said = struct {
    shown: ?linux.pid_t = null,
    session: ?linux.pid_t = null,
    lead: ?linux.pid_t = null,

    fn command(said: *const Said, forked: linux.pid_t) linux.pid_t {
        const pid = said.shown orelse return forked;
        var status: u32 = 0;
        if (pid != forked) while (linux.errno(linux.wait4(forked, &status, 0, null)) == .INTR) {};
        return pid;
    }

    fn stopWith(said: *const Said, b: *[192]u8, kill_it: []const u8, shown: linux.pid_t) []const u8 {
        if (sandbox.on and sandbox.backend == .docker) return std.fmt.bufPrint(b, "{s}{d}", .{ kill_it, shown }) catch unreachable;
        const sid = said.session orelse shown;
        const pkill = inPath("pkill", sys.getenv("PATH") orelse "");
        if (sid == shown and pkill != .none) return std.fmt.bufPrint(b, "pkill -s {d}", .{shown}) catch unreachable;
        if (pkill == .full) return std.fmt.bufPrint(b, "pkill -s {d},{d}", .{ sid, shown }) catch unreachable;
        const each_process_once = "for s in /proc/[0-9]*/stat; do read -r l <$s && set -- ${{l##*) }} && case $4 in {d}|{d}) kill ${{l%% *}};; esac; done 2>/dev/null";
        return std.fmt.bufPrint(b, each_process_once, .{ sid, shown }) catch unreachable;
    }
};

fn missedByIt(cmd: []const u8) []const u8 {
    return if (std.mem.indexOf(u8, cmd, "setsid") != null) " (what setsid started can be in a session of its own, which this does not reach: stop that by its own pid)" else "";
}

fn saidPids(fd: i32) Said {
    var b: [64]u8 = undefined;
    var n: usize = 0;
    var said = Said{};
    while (n < b.len) {
        const k = sys.read(fd, b[n..]) catch 0;
        if (k == 0) break;
        n += k;
        var it = std.mem.tokenizeAny(u8, b[0..n], " \n");
        while (it.next()) |word| {
            if (std.mem.cutPrefix(u8, word, sandbox.seen_by_awl)) |v| {
                said.lead = std.fmt.parseInt(linux.pid_t, v, 10) catch null;
            } else if (std.mem.cutScalar(u8, word, ',')) |both| {
                said.session = std.fmt.parseInt(linux.pid_t, both[0], 10) catch continue;
                said.shown = std.fmt.parseInt(linux.pid_t, both[1], 10) catch continue;
            } else said.shown = std.fmt.parseInt(linux.pid_t, word, 10) catch continue;
        }
        if (said.shown != null and (said.lead != null or sandbox.on and sandbox.backend == .docker)) break;
    }
    return said;
}

fn passOn(pid_fd: i32, cmd: [*:0]const u8) void {
    if (pid_fd < 0) return;
    sandbox.sayLeader(pid_fd, linux.getpid());
    sandbox.leaderEnds(pid_fd, cmd);
}

fn inPath(name: []const u8, path: []const u8) enum { none, busybox, full } {
    var dirs = std.mem.splitScalar(u8, path, ':');
    while (dirs.next()) |d| {
        var b: [linux.PATH_MAX]u8 = undefined;
        const p = std.fmt.bufPrintZ(&b, "{s}/{s}", .{ d, name }) catch continue;
        if (d.len == 0 or linux.errno(linux.access(p, linux.X_OK)) != .SUCCESS) continue;
        var to: [linux.PATH_MAX]u8 = undefined;
        const n = sys.check(linux.readlink(p, &to, to.len)) catch 0;
        return if (std.mem.endsWith(u8, to[0..n], "busybox")) .busybox else .full;
    }
    return .none;
}

/// Take over a command that is still running at its timeout as a background job: a drainer process keeps copying
/// its pipe into the log file (double-forked, so init reaps it), and the job table reports its exit like any job's.
fn adoptJob(pid: linux.pid_t, lead: linux.pid_t, open_pipe: ?i32, log: Log, log_path: []const u8, argv: [*:null]const ?[*:0]const u8) bool {
    if (log.fd < 0 or log_path.len == 0) return false;
    const slot = freeSlot() orelse return false;
    const pipe_fd = open_pipe orelse {
        addJob(slot, pid, 0, log_path, argv);
        slot.lead = lead;
        slot.lost = log.whole != null;
        return true;
    };
    if (tracked()) {
        const drainer = forkDrain(pipe_fd, log) orelse return false;
        addJob(slot, pid, 0, log_path, argv);
        slot.lead = lead;
        slot.drain = drainer;
        slot.pipe = inode(pipe_fd);
        return true;
    }
    const told = toldAt(job_seq + 1);
    if (!detachDrain(pipe_fd, log, told)) return false;
    addJob(slot, pid, 0, log_path, argv);
    slot.lead = lead;
    slot.told = told;
    slot.pipe = inode(pipe_fd);
    return true;
}

fn holdOutput(grp: linux.pid_t, pipe_fd: i32, log: Log, log_path: []const u8, argv: [*:null]const ?[*:0]const u8) bool {
    if (log.fd < 0 or log_path.len == 0) return false;
    const slot = freeSlot() orelse return false;
    addJob(slot, forkDrain(pipe_fd, log) orelse return false, grp, log_path, argv);
    slot.pipe = inode(pipe_fd);
    return true;
}

fn forkDrain(pipe_fd: i32, log: Log) ?linux.pid_t {
    const d: linux.pid_t = @intCast(sys.check(linux.fork()) catch return null);
    if (d == 0) drain(pipe_fd, log, null);
    _ = linux.setpgid(d, d); // as the child does: a killJobs before it runs still reaches it
    return d;
}

fn detachDrain(pipe_fd: i32, log: Log, told: ?*volatile u8) bool {
    const d: linux.pid_t = @intCast(sys.check(linux.fork()) catch return false);
    if (d == 0) {
        const copier = linux.fork();
        if (copier == 0) drain(pipe_fd, log, told);
        linux.exit_group(@intCast(@intFromEnum(linux.errno(copier))));
    }
    var st: u32 = 0;
    while (linux.errno(linux.wait4(d, &st, 0, null)) == .INTR) {}
    if (st != 0) sys.last_errno = @enumFromInt(st >> 8);
    return st == 0;
}

fn hasEnded(pid: linux.pid_t) bool {
    return endedWith(pid) != null;
}

fn endedWith(pid: linux.pid_t) ?u32 {
    var status: u32 = 0;
    const rc = linux.wait4(pid, &status, 1, null);
    return if (linux.errno(rc) == .SUCCESS and rc != 0) status else null;
}

fn endsSoon(pid: linux.pid_t) bool {
    for (0..20) |_| {
        if (hasEnded(pid)) return true;
        sys.nap(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms });
    }
    return false;
}

fn holdRest(j: *Job) void {
    j.grp = if (j.grp != 0) j.grp else if (j.lead != 0) j.lead else j.pid;
    j.pid = j.drain;
    j.drain = 0;
    j.end = 0;
    j.status = null;
}

fn settle(j: *Job) void {
    settleLog(j);
    holdRest(j);
}

const copy_lost = 1;
var told_page: ?[*]u8 = null;

fn toldAt(n: usize) ?*volatile u8 {
    const len = 4096;
    if (told_page == null) {
        const rc = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        told_page = @ptrFromInt(rc);
    }
    const at: *volatile u8 = &told_page.?[n % len];
    at.* = 0;
    return at;
}

fn settleLog(j: *Job) void {
    if (j.drain == 0 and j.told == null) return;
    const status = copierEnds(j, j.drain) orelse return;
    j.lost = status == copy_lost << 8;
    j.drain = 0;
}

fn copierEnds(j: *const Job, copier: linux.pid_t) ?u32 {
    const sorting = logHas(j) == .cut and findProc(.output, j.pipe) == null;
    for (0..if (sorting) 400 else 20) |_| {
        if (j.told) |told| {
            if (told.* != 0) return @as(u32, told.* - 1) << 8;
        } else if (endedWith(copier)) |status| return status;
        sys.nap(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms });
    }
    return null;
}

fn logHas(j: *const Job) enum { all, cut, gone } {
    var pb: [100]u8 = undefined;
    const rc = linux.open(sys.z(&pb, j.log[0..j.log_n]), .{ .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) == .NOENT) return .gone;
    if (linux.errno(rc) != .SUCCESS) return .all;
    const l = Log{ .fd = @intCast(rc) };
    defer sys.close(l.fd);
    var b: [Log.cut.len]u8 = undefined;
    return if (l.all(.read, &b, Log.half) and std.mem.eql(u8, &b, Log.cut)) .cut else .all;
}

fn logNote(j: *const Job) []const u8 {
    return switch (logHas(j)) {
        .all => if (j.lost) " (part of it is missing: the disk was full)" else "",
        .cut => if (j.lost) " (its first and last 32 MB, and part of those is missing: the disk was full)" else " (its first and last 32 MB; the middle is left out)",
        .gone => " (deleted since: that output is lost)",
    };
}

/// It can outlive awl if awl is killed: holding awl's files would keep the session's lock, and a resume refused,
/// and holding awl's stdout would keep whoever reads awl's output waiting. So it keeps only the pipe and the log.
fn drain(pipe_fd_in: i32, log_in: Log, told: ?*volatile u8) noreturn {
    sys.rename("joblog");
    _ = linux.setpgid(0, 0); // no Ctrl-C from awl's terminal; killJobs stops it with its group
    sys.unblockAll();
    const p_hi = linux.fcntl(pipe_fd_in, linux.F.DUPFD, 10); // above 0-2 first, so neither is lost if one is 0 or 1
    const l_hi = linux.fcntl(log_in.fd, linux.F.DUPFD, 10);
    _ = linux.dup2(@intCast(p_hi), 0); // pipe and log become 0 and 1
    _ = linux.dup2(@intCast(l_hi), 1);
    const devnull = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
    if (linux.errno(devnull) == .SUCCESS) _ = linux.dup2(@intCast(devnull), 2) else _ = linux.close(2);
    if (linux.errno(linux.close_range(3, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) for (3..1024) |f| {
        _ = linux.close(@intCast(f));
    };
    const pipe_fd = 0;
    var log = log_in;
    log.fd = 1;
    var too_big = linux.sigemptyset();
    linux.sigaddset(&too_big, .XFSZ);
    _ = linux.sigprocmask(linux.SIG.BLOCK, &too_big, null);
    var b: [16384]u8 = undefined;
    while (true) {
        const n = sys.read(pipe_fd, &b) catch 0;
        if (n == 0) break;
        log.put(b[0..n]);
    }
    log.finish();
    const code: u8 = if (log.whole != null) copy_lost else 0;
    if (told) |at| at.* = 1 + code;
    linux.exit_group(code);
}

fn inode(fd: i32) u64 {
    var sx: linux.Statx = undefined;
    return if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &sx)) == .SUCCESS) sx.ino else 0;
}

fn addJob(slot: *Job, pid: linux.pid_t, grp: linux.pid_t, log_path: []const u8, argv: [*:null]const ?[*:0]const u8) void {
    job_seq += 1;
    const cmd: []const u8 = if (argv[0] != null and argv[1] != null and argv[2] != null) std.mem.span(argv[2].?) else "command";
    slot.* = .{ .pid = pid, .alone_until = spawn_alone_until, .grp = grp, .id = job_seq, .session = session.here(), .log_n = @min(log_path.len, slot.log.len), .t0 = spawn_t0 };
    @memcpy(slot.log[0..slot.log_n], log_path[0..slot.log_n]);
    slot.command(cmd);
}
var spawn_t0: u64 = 0; // when the command spawn runs started
var spawn_alone_until: u64 = 0;

const no_end = std.math.maxInt(u64);

fn startsAlone() u64 {
    if (!sandbox.on) return 0;
    var alone = sandbox.idle();
    const now = bootTicks();
    for (jobs) |*j| {
        alone = alone and (j.pid == 0 or j.grp != 0 or j.end != 0);
        j.alone_until = @min(j.alone_until, now);
    }
    return if (alone) no_end else 0;
}

fn bootTicks() u64 {
    const user_hz = 100;
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.BOOTTIME, &ts);
    return @as(u64, @intCast(ts.sec)) * user_hz + @as(u64, @intCast(ts.nsec)) / (std.time.ns_per_s / user_hz);
}

pub fn sessionCopied(from: u32, upto: u32) void {
    for (jobs) |*j| j.session.copied(from, upto);
    for (&bg) |*b| b.session.copied(from, upto);
}

fn jobEnded(id: usize, in: *const session.Place, agent: bool, exit: ?u32) void {
    const w = session.event(.job, sys.wallMs()) orelse return;
    w.print(",\"job\":{d}", .{id});
    if (agent) w.add(",\"agent\":true");
    if (exit) |x| w.print(",\"end\":\"exited\",\"exit\":{d}", .{x}) else w.add(",\"end\":\"stopped\"");
    session.eventEndAt(in) catch ui.note("the end of background {s} {d} is not in its conversation's file: it could not be written", .{ if (agent) "agent" else "job", id });
}

/// Note finished background jobs and agents in `out` (and reap them): at the top of the next tool
/// result, or as a message of their own when the model's reply ends (agent.zig). held: also held output that
/// ended, and a job the user stopped, which wait for a tool result or a prompt (false: that alone starts no
/// turn of the model's).
pub fn reapJobs(out: *Buf, held: bool) void {
    seeEnds();
    for (jobs) |*j| {
        if (j.pid == 0 or j.end == 0 or (!j.awaited() and !held)) continue;
        var status = j.reap() orelse continue;
        if (j.grp != 0 and status == copy_lost << 8) {
            j.lost = true;
            status = 0;
        }
        const code: u32 = if (status & 0x7f == 0) (status >> 8) & 0xff else 128 + (status & 0x7f);
        settleLog(j);
        const note = logNote(j);
        if (j.stopped) {
            var lb: [160]u8 = undefined;
            out.print("[background job {d} ({s}) was stopped by the user{s}; output in {s}{s}]\n", .{ j.id, j.cmd[0..j.cmd_n], leftBy(j.id).asCommandsSeeIt().but(&lb), j.log[0..j.log_n], note });
        } else if (j.grp != 0) {
            out.print("[background job {d} ({s}) ended: nothing holds its output any more; output in {s}{s}]\n", .{ j.id, j.cmd[0..j.cmd_n], j.log[0..j.log_n], note });
        } else out.print("[background job {d} ({s}) exited with code {d}; output in {s}{s}]\n", .{ j.id, j.cmd[0..j.cmd_n], code, j.log[0..j.log_n], note });
        if (j.grp == 0) jobEnded(j.id, &j.session, false, if (j.stopped) null else code);
        addEnd(.{ .id = j.id, .how = if (j.stopped) .stopped else if (j.grp != 0) .ended else .exited, .code = code, .ms = if (j.t0 > 0) (j.end -| j.t0) / std.time.ns_per_ms else 0 }, j.line[0..j.line_n]);
        if (code > 128) hideStopped(out);
        std.mem.copyBackwards(Job, past[1..], past[0 .. past.len - 1]);
        past[0] = j.*;
        holdRest(j);
    }
    for (&bg) |*b| if (b.id != 0 and bgReady(b)) finishBg(b, out);
}

/// Background jobs and agents still running.
/// Background agents still running (they always end, unlike a server a bash job may be).
pub fn agentsRunning() usize {
    var n: usize = 0;
    for (bg) |b| n += @intFromBool(b.id != 0);
    return n;
}

pub fn agentsAtWork() bool {
    for (&bg) |*b| if (b.id != 0 and !bgReady(b)) return true;
    return false;
}

/// Not counted: output a command left behind (`cmd &`); nobody asked to wait for that (a server never ends).
pub fn jobsRunning() usize {
    var n: usize = 0;
    for (jobs) |*j| n += @intFromBool(j.awaited());
    for (bg) |b| n += @intFromBool(b.id != 0);
    return n;
}

/// The model's reply ended while jobs or agents run: wait up to `ms` for one to finish, and put its
/// notice in `out` (empty when none finished in time). Ctrl-C (SIGINT) stops the wait.
pub fn waitJobs(ms: u64, out: *Buf) error{Cancel}!void {
    const most = 32;
    var fds: [most + bg.len + 1]linux.pollfd = undefined;
    var more = false;
    var n: usize = 0;
    for (jobs) |*j| if (j.awaited()) { // held output is not waited for (reapJobs leaves it)
        more = more or n == most;
        if (n == most) break;
        const rc = linux.pidfd_open(j.pid, 0);
        if (linux.errno(rc) != .SUCCESS) continue;
        fds[n] = .{ .fd = @intCast(rc), .events = linux.POLL.IN, .revents = 0 };
        n += 1;
    };
    const pidfds = n;
    for (bg) |b| if (b.id != 0) {
        fds[n] = .{ .fd = b.sub.fd, .events = linux.POLL.IN, .revents = 0 };
        n += 1;
    };
    fds[n] = .{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 };
    defer for (fds[0..pidfds]) |f| sys.close(f.fd);
    const end = sys.nowNs() + ms * std.time.ns_per_ms;
    while (out.len == 0) {
        const now = sys.nowNs();
        if (now >= end) return;
        const left: i32 = @intCast(@min((end - now) / std.time.ns_per_ms + 1, @as(u64, if (more) 200 else std.math.maxInt(i32))));
        const k = sys.check(sys.poll(&fds, @intCast(n + 1), left)) catch |e| {
            if (e == error.Interrupted) continue;
            return;
        };
        if (k == 0 and !more) continue;
        if (fds[n].revents != 0) {
            sys.drainSignals();
            return error.Cancel;
        }
        reapJobs(out, false);
        if (out.len == 0) sys.nap(&.{ .sec = 0, .nsec = 10 * std.time.ns_per_ms }); // a pidfd is readable a moment before wait4 can reap
    }
}

/// As awl ends: an unfinished rebase or cherry-pick that a command left (sandbox.sweepOps).
fn opMoved(p: []const u8, moved: bool) void {
    const what = "which runs a program on your git rebase --continue or cherry-pick --continue (an exec line, a merge strategy)";
    if (moved) ui.note("a command left {s}, {s}; moved to {s}.awl-refused… Read it before you move it back. Without it git sees no rebase: git switch takes you back to a branch.", .{ p, what, p }) else ui.note("WARNING: a command left {s}, {s}, and awl could not move it aside. Read it, or end it with git rebase --abort (git cherry-pick --abort).", .{ p, what });
}

/// A held job's group (its command's pid, reaped long ago) is still the command's: no process has that pid now.
/// Once the group empties (what held the output moved to a group of its own) its number can be a new process's,
/// and a new group's; awl then leaves it alone.
fn ownSession(j: *const Job) bool {
    return j.grp == 0 or noProcess(j.grp);
}

fn noProcess(pid: linux.pid_t) bool {
    return linux.errno(linux.kill(pid, @enumFromInt(0))) == .SRCH;
}

fn sessionsOf(pid: linux.pid_t, lead: linux.pid_t, is_waiter: bool) [2]linux.pid_t {
    const command = if (is_waiter and lead != 0) findProc(.parent, pid) orelse pid else pid;
    return .{ if (lead != 0 and noProcess(lead)) lead else command, command };
}

// ---- the user's view of the shell jobs (dash.zig) ----

var past: [8]Job = [_]Job{.{}} ** 8; // the last ones the model was told about, newest first

pub const End = struct {
    id: usize = 0,
    agent: bool = false,
    call: u32 = 0,
    how: enum { exited, stopped, ended, done, failed } = .exited,
    code: u32 = 0,
    ms: u64 = 0,
    line: [300]u8 = undefined,
    line_n: usize = 0,
};
var ends: [32 + bg.len]End = [_]End{.{}} ** (32 + bg.len);
var ends_n: usize = 0;

pub fn addEnd(e: End, what: []const u8) void {
    const x = &ends[ends_n % ends.len];
    ends_n += 1;
    x.* = e;
    x.line_n = @min(what.len, x.line.len);
    @memcpy(x.line[0..x.line_n], what[0..x.line_n]);
}

pub fn endAt(text: []const u8) ?*End {
    for (&ends) |*e| if (e.id != 0) {
        var b: [48]u8 = undefined;
        const head = std.fmt.bufPrint(&b, "[background {s} {d} (", .{ if (e.agent) "agent" else "job", e.id }) catch continue;
        if (std.mem.startsWith(u8, text, head)) return e;
    };
    return null;
}

/// Note which jobs ended, without reaping them: that is for reapJobs, which tells the model.
fn seeEnds() void {
    for (jobs) |*j| if (j.pid != 0 and j.end == 0) {
        j.code = endOf(j.pid) orelse continue;
        j.end = sys.nowNs();
    };
}

fn reapEnded() bool {
    seeEnds();
    var left = false;
    for (jobs) |*j| if (j.pid != 0 and (j.end == 0 or j.reap() == null)) {
        left = true;
    };
    return left;
}

fn endOf(pid: linux.pid_t) ?u32 {
    var si: linux.siginfo_t = std.mem.zeroes(linux.siginfo_t);
    if (linux.errno(linux.waitid(.PID, pid, &si, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null)) != .SUCCESS or si.fields.common.first.piduid.pid != pid) return null;
    const st: u32 = @bitCast(si.fields.common.second.sigchld.status);
    return if (si.code == 1) st & 0xff else 128 + (st & 0x7f); // CLD_EXITED, else a signal's number
}

pub const JobView = struct { id: usize, cmd: []const u8, log: []const u8, t0: u64, end: u64, code: u32, stopped: bool, left: Left, held: bool };

/// The shell jobs, oldest first: those that run and the last ones that ended. Their text is good until the next tool call.
pub fn jobViews(out: []JobView) []JobView {
    seeEnds();
    var n: usize = 0;
    for ([_][]Job{ &past, jobs }) |list| for (list) |*j| {
        if (j.pid == 0) continue;
        const v: JobView = .{ .id = j.id, .cmd = j.line[0..j.line_n], .log = j.log[0..j.log_n], .t0 = j.t0, .end = j.end, .code = j.code, .stopped = j.stopped, .left = leftBy(j.id), .held = j.grp != 0 };
        if (n == out.len) {
            if (out[0].id > v.id) continue;
            std.mem.copyForwards(JobView, out[0 .. n - 1], out[1..n]);
            n -= 1;
        }
        var i = n;
        while (i > 0 and out[i - 1].id > v.id) : (i -= 1) out[i] = out[i - 1];
        out[i] = v;
        n += 1;
    };
    return out[0..n];
}

/// Shell jobs that run, with what a command left running in the background.
pub fn shellJobs() usize {
    seeEnds();
    var n: usize = 0;
    for (jobs) |j| n += @intFromBool(j.pid != 0 and j.end == 0);
    return n;
}

const Procs = struct {
    d: sys.fd_t,
    b: [8192]u8 align(8) = undefined,
    got: usize = 0,
    off: usize = 0,

    const Proc = struct { pid: linux.pid_t, parent: linux.pid_t, group: linux.pid_t, session: linux.pid_t, dead: bool, start: u64 };

    fn open() ?Procs {
        return .{ .d = sys.open("/proc", .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return null };
    }

    fn next(p: *Procs) ?Proc {
        while (true) {
            if (p.off >= p.got) {
                p.got = sys.check(linux.getdents64(p.d, &p.b, p.b.len)) catch return null;
                p.off = 0;
                if (p.got == 0) return null;
            }
            const e: *align(1) linux.dirent64 = @ptrCast(&p.b[p.off]);
            p.off += e.reclen;
            const nm = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&p.b[p.off - e.reclen + @offsetOf(linux.dirent64, "name")])), 0);
            return of(std.fmt.parseInt(linux.pid_t, nm, 10) catch continue) orelse continue;
        }
    }

    fn of(pid: linux.pid_t) ?Proc {
        var pb: [32]u8 = undefined;
        var sb: [512]u8 = undefined;
        const st = sys.readFile(std.fmt.bufPrint(&pb, "/proc/{d}/stat", .{pid}) catch return null, &sb) catch return null;
        const at = std.mem.lastIndexOfScalar(u8, st, ')') orelse return null; // PID (COMM) STATE PPID PGRP …
        var it = std.mem.tokenizeScalar(u8, st[at + 1 ..], ' ');
        const state = it.next() orelse return null;
        const ppid = std.fmt.parseInt(linux.pid_t, it.next() orelse return null, 10) catch return null;
        const pgrp = std.fmt.parseInt(linux.pid_t, it.next() orelse return null, 10) catch return null;
        const sid = std.fmt.parseInt(linux.pid_t, it.next() orelse return null, 10) catch return null;
        for (0..13) |_| _ = it.next();
        const threads = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
        _ = it.next();
        const start = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch return null;
        const first_ended = state[0] == 'Z' or state[0] == 'X';
        return .{ .pid = pid, .parent = ppid, .group = pgrp, .session = sid, .dead = first_ended and threads <= 1, .start = start };
    }
};

fn findProc(comptime by: enum { parent, session, output }, id: if (by == .output) u64 else linux.pid_t) ?linux.pid_t {
    var procs = Procs.open() orelse return null;
    defer sys.close(procs.d);
    while (procs.next()) |p| if (switch (by) {
        .parent => p.parent == id,
        .session => p.session == id and !p.dead,
        .output => writesTo(p.pid, id),
    }) return p.pid;
    return null;
}

const Apart = struct {
    sessions: Groups = .{},

    fn seek(a: *Apart, top: linux.pid_t, own: []const linux.pid_t, started_before: u64) void {
        var mem = Buf.init(1 << 26);
        defer mem.free();
        var procs = Procs.open() orelse return;
        defer sys.close(procs.d);
        while (procs.next()) |p| mem.add(std.mem.asBytes(&p));
        var below = Groups{};
        defer below.b.free();
        var more = below.add(top);
        while (more) {
            more = false;
            for (@as([]const Procs.Proc, @alignCast(std.mem.bytesAsSlice(Procs.Proc, mem.items())))) |p| {
                if (!below.has(p.parent) or !below.add(p.pid)) continue;
                more = true;
                if (!p.dead and p.start < started_before and p.session != top and std.mem.indexOfScalar(linux.pid_t, own, p.session) == null) _ = a.sessions.add(p.session);
            }
        }
    }

    fn seekOrphans(a: *Apart, own: []const linux.pid_t, alone_until: u64) void {
        if (alone_until == 0) return;
        const reaper = sandbox.reaper() orelse return;
        var b: [8]linux.pid_t = undefined;
        @memcpy(b[0..own.len], own);
        b[own.len] = reaper.own_child;
        a.seek(reaper.pid, b[0 .. own.len + 1], alone_until);
    }

    fn left(a: *const Apart) Left {
        var l = Left{};
        for (a.sessions.all()) |sid| l.add(runsIn(sid, leaderStart(sid)) orelse continue);
        return l;
    }

    fn leaderStart(sid: linux.pid_t) u64 {
        return if (Procs.of(sid)) |p| p.start else 0;
    }

    fn runsIn(sid: linux.pid_t, start: u64) ?linux.pid_t {
        if (Procs.of(sid)) |p| if (p.start != start) return null else if (p.session == sid and !p.dead) return sid;
        return findProc(.session, sid);
    }
};

pub const Left = struct {
    named: [3]linux.pid_t = undefined,
    n: usize = 0,

    fn add(l: *Left, pid: linux.pid_t) void {
        if (l.n < l.named.len) l.named[l.n] = pid;
        l.n += 1;
    }

    fn asCommandsSeeIt(l: Left) Left {
        var seen = l;
        for (seen.named[0..@min(l.n, l.named.len)]) |*pid| pid.* = innerPid(pid.*);
        return seen;
    }

    pub fn but(l: Left, b: *[160]u8) []const u8 {
        if (l.n == 0) return "";
        var w = std.Io.Writer.fixed(b);
        l.write(&w) catch unreachable;
        return w.buffered();
    }

    fn write(l: Left, w: *std.Io.Writer) !void {
        try w.writeAll(if (l.n == 1) ", but pid " else ", but pids ");
        const names = l.named[0..@min(l.n, l.named.len)];
        for (names, 0..) |pid, i| try w.print("{s}{d}", .{ if (i == 0) "" else if (i + 1 == l.n) " and " else ", ", pid });
        if (l.n > names.len) try w.print(" and {d} more", .{l.n - names.len});
        try w.writeAll(if (l.n == 1) ", in a session of its own, still runs" else ", each in a session of its own, still run");
    }
};

const LeftBy = struct { job: usize, session: linux.pid_t, start: u64 };
var left_by = Buf.init(1 << 20);

fn leftBy(job: usize) Left {
    var l = Left{};
    for (@as([]LeftBy, @alignCast(std.mem.bytesAsSlice(LeftBy, left_by.items())))) |*x| if (x.job == job) {
        if (Apart.runsIn(x.session, x.start)) |pid| l.add(pid) else x.job = 0;
    };
    return l;
}

fn innerPid(pid: linux.pid_t) linux.pid_t {
    var pb: [32]u8 = undefined;
    var sb: [4096]u8 = undefined;
    const st = sys.readFile(std.fmt.bufPrint(&pb, "/proc/{d}/status", .{pid}) catch return pid, &sb) catch return pid;
    const at = std.mem.indexOf(u8, st, "\nNSpid:") orelse return pid;
    const line = std.mem.sliceTo(st[at + 1 ..], '\n');
    const last = std.mem.lastIndexOfAny(u8, line, " \t") orelse return pid;
    return std.fmt.parseInt(linux.pid_t, line[last + 1 ..], 10) catch pid;
}

fn writesTo(pid: linux.pid_t, pipe: u64) bool {
    return pipe != 0 and std.mem.indexOfScalar(u64, &pipesOf(pid), pipe) != null;
}

fn pipesOf(pid: linux.pid_t) [2]u64 {
    var got = [2]u64{ 0, 0 };
    for (&got, 1..) |*o, fd| {
        var pb: [48]u8 = undefined;
        var lb: [64]u8 = undefined;
        const p = std.fmt.bufPrintZ(&pb, "/proc/{d}/fd/{d}", .{ pid, fd }) catch continue;
        const s = lb[0 .. sys.check(linux.readlink(p, &lb, lb.len)) catch continue];
        if (std.mem.startsWith(u8, s, "pipe:[")) o.* = std.fmt.parseInt(u64, s[6 .. s.len - 1], 10) catch 0;
    }
    return got;
}

const Groups = struct {
    b: Buf = Buf.init(1 << 20),

    var mem: [2][64 << 10]u8 align(@alignOf(linux.pid_t)) = undefined;

    fn ready(which: enum { sent, sids }) Groups {
        const m = &mem[@intFromEnum(which)];
        return .{ .b = .{ .base = m, .cap = m.len } };
    }
    fn all(g: *const Groups) []align(1) const linux.pid_t {
        return std.mem.bytesAsSlice(linux.pid_t, g.b.items());
    }
    fn has(g: *const Groups, id: linux.pid_t) bool {
        return std.mem.indexOfScalar(linux.pid_t, @alignCast(g.all()), id) != null;
    }
    fn add(g: *Groups, id: linux.pid_t) bool {
        if (g.has(id)) return false;
        g.b.add(std.mem.asBytes(&id));
        return true;
    }
};

pub fn leaveJobs() void {
    var groups = Groups{};
    defer groups.b.free();
    var stop = Buf.init(1 << 20);
    defer stop.free();
    for (jobs) |*j| if (j.pid != 0 and j.reap() != null) settle(j);
    const Seen = struct { p: Procs.Proc, pipes: [2]u64 };
    var mem = Buf.init(1 << 26);
    defer mem.free();
    var procs = Procs.open() orelse return;
    defer sys.close(procs.d);
    while (procs.next()) |p| mem.add(std.mem.asBytes(&Seen{ .p = p, .pipes = pipesOf(p.pid) }));
    const seen: []const Seen = @alignCast(std.mem.bytesAsSlice(Seen, mem.items()));
    var waited = false;
    for (jobs) |*j| {
        if (j.pid == 0) continue;
        defer j.pid = 0;
        groups.b.reset();
        stop.reset();
        var pid: ?linux.pid_t = if (j.grp == 0) j.pid else null;
        const sids = j.sids();
        if (ownSession(j)) for (seen) |x| if (std.mem.indexOfScalar(linux.pid_t, &sids, x.p.session) != null and !x.p.dead and groups.add(x.p.group)) {
            pid = pid orelse x.p.pid;
        };
        for (seen) |x| if (j.pipe != 0 and std.mem.indexOfScalar(u64, &x.pipes, j.pipe) != null and groups.add(x.p.group)) {
            pid = pid orelse x.p.pid;
        };
        if (pid != null and groups.all().len == 0) _ = groups.add(sids[0]);
        for (groups.all()) |g| stop.print(" -{d}", .{g});
        if (pid) |p| {
            ui.note("background job {d} ({s}) goes on without awl: pid {d}, output in {s}. Stop it with: kill --{s}", .{ j.id, j.cmd[0..j.cmd_n], p, j.log[0..j.log_n], stop.items() });
            continue;
        }
        const over = if (waited) hasEnded(j.pid) else copierEnds(j, j.pid) != null;
        waited = true;
        if (!over) ui.note("background job {d} ({s}) goes on without awl, output in {s}. awl does not know its pid: only descriptors other than 1 and 2 hold that output", .{ j.id, j.cmd[0..j.cmd_n], j.log[0..j.log_n] });
    }
}

pub const Stop = enum { stopped, ended, left };

pub fn stopJob(id: usize) Stop {
    seeEnds();
    const j = for (jobs) |*j| {
        if (j.pid != 0 and j.id == id) break j;
    } else return .ended;
    if (j.end != 0) return .ended;
    if (!ownSession(j)) return .left;
    const which: *const [1]Job = j;
    const sids = j.sids();
    var apart = Apart{};
    defer apart.sessions.b.free();
    apart.seek(j.pid, &sids, no_end);
    defer {
        apart.seekOrphans(&sids, j.alone_until);
        for (apart.sessions.all()) |sid| left_by.add(std.mem.asBytes(&LeftBy{ .job = id, .session = sid, .start = Apart.leaderStart(sid) }));
    }
    var sent = Groups.ready(.sent);
    const nap = linux.timespec{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
    var left = true;
    for (0..25) |_| {
        left = signalSessions(&sids, which, .TERM, &sent);
        if (!left) break;
        sys.nap(&nap);
    }
    for (0..25) |_| { // its waiter, or what copies its output, ends right after it
        sent.b.reset();
        if (left) left = signalSessions(&sids, which, .KILL, &sent);
        seeEnds();
        if (j.end != 0 and !left) break;
        sys.nap(&nap);
    }
    // slow to go after SIGKILL is still the user's doing; what a held job's other groups do is not
    j.stopped = j.end != 0 or j.grp == 0;
    return if (j.end != 0) .stopped else .left;
}

fn sessionAlive(sid: linux.pid_t) bool {
    return findProc(.session, sid) != null;
}

fn goneSoon(comptime alive: fn (linux.pid_t) bool, pid: linux.pid_t) bool {
    const limit = sys.nowNs() + 2 * std.time.ns_per_s;
    while (alive(pid)) {
        if (sys.nowNs() > limit) return false;
        sys.nap(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms });
    }
    return true;
}

test "stopJob: each session of its own that runs on is named, in the view and to the model, until it ends" {
    ui.quiet = true;
    var out = Buf.init(1 << 20);
    defer out.free();
    _ = try run("bash", "{\"command\":\"setsid sleep 36 >/dev/null 2>&1 & setsid sleep 37 >/dev/null 2>&1 & sleep 38\",\"background\":true}", &out);
    const j = for (jobs) |*j| {
        if (j.pid != 0) break j;
    } else unreachable;
    const limit = sys.nowNs() + 5 * std.time.ns_per_s;
    const both = while (true) {
        try t.expect(sys.nowNs() < limit);
        var a = Apart{};
        defer a.sessions.b.free();
        a.seek(j.pid, &j.sids(), no_end);
        if (a.left().n == 2) break a.left().named[0..2].*;
        sys.nap(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms });
    };
    const id = j.id;
    try t.expectEqual(Stop.stopped, stopJob(id));
    var vb: [40]JobView = undefined;
    var v = jobViews(&vb);
    try t.expectEqual(2, v[v.len - 1].left.n);
    try t.expectEqualSlices(linux.pid_t, &both, v[v.len - 1].left.named[0..2]);
    out.reset();
    reapJobs(&out, true);
    var wb: [200]u8 = undefined;
    try t.expect(std.mem.indexOf(u8, out.items(), try std.fmt.bufPrint(&wb, " was stopped by the user, but pids {d} and {d}, each in a session of its own, still run; output in ", .{ both[0], both[1] })) != null);
    var lb: [160]u8 = undefined;
    const x: *LeftBy = @ptrCast(@alignCast(left_by.items().ptr + left_by.len - @sizeOf(LeftBy)));
    const was = x.*;
    x.start -= 1;
    const another_program_has_that_pid_now = try std.fmt.bufPrint(&wb, ", but pid {d}, in a session of its own, still runs", .{if (was.session == both[0]) both[1] else both[0]});
    try t.expectEqualStrings(another_program_has_that_pid_now, jobViews(&vb)[0].left.but(&lb));
    x.* = was;
    _ = linux.kill(both[0], .KILL);
    try t.expect(goneSoon(procAlive, both[0]));
    v = jobViews(&vb);
    try t.expectEqualStrings(try std.fmt.bufPrint(&wb, ", but pid {d}, in a session of its own, still runs", .{both[1]}), v[0].left.but(&lb));
    _ = linux.kill(both[1], .KILL);
    try t.expect(goneSoon(procAlive, both[1]));
    try t.expectEqualStrings("", jobViews(&vb)[0].left.but(&lb));
    var zb: [64]u8 = undefined;
    _ = linux.unlink(sys.z(&zb, try std.fmt.bufPrint(&wb, "/tmp/awl-{d}-job{d}.log", .{ linux.getpid(), id })));
}

test "Left: the first three pids by name, and how many more" {
    var b: [160]u8 = undefined;
    var l = Left{};
    try t.expectEqualStrings("", l.but(&b));
    l.add(5);
    try t.expectEqualStrings(", but pid 5, in a session of its own, still runs", l.but(&b));
    l.add(6);
    l.add(7);
    try t.expectEqualStrings(", but pids 5, 6 and 7, each in a session of its own, still run", l.but(&b));
    l.add(8);
    try t.expectEqualStrings(", but pids 5, 6, 7 and 1 more, each in a session of its own, still run", l.but(&b));
    @memset(&l.named, std.math.maxInt(linux.pid_t));
    l.n = std.math.maxInt(usize);
    try t.expect(std.mem.endsWith(u8, l.but(&b), " still run"));
}

test "a process that a stop left is certain to be the command's only until the next command starts beside it" {
    const was = .{ sandbox.on, spawn_alone_until };
    defer sandbox.on, spawn_alone_until = was;
    var ab: [96]u8 = undefined;
    const argv = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "true" };
    sandbox.on = false;
    try t.expectEqual(0, startsAlone());
    sandbox.on = true;
    spawn_alone_until = startsAlone();
    try t.expectEqual(no_end, spawn_alone_until);
    const j = freeSlot().?;
    defer j.pid = 0;
    addJob(j, linux.getpid(), 0, try std.fmt.bufPrint(&ab, "/tmp/none", .{}), &argv);
    const before = bootTicks();
    try t.expectEqual(0, startsAlone());
    try t.expect(j.alone_until >= before and j.alone_until <= bootTicks());
    j.alone_until = 7;
    _ = startsAlone();
    try t.expectEqual(7, j.alone_until);
}

test "stopJob: the whole group of the job, nothing else; the model is told once, and not woken for it" {
    ui.quiet = true;
    var out = Buf.init(1 << 20);
    defer out.free();
    // a child that ignores SIGTERM, one that does not, and a second job beside it
    _ = try run("bash", "{\"command\":\"(trap '' TERM; echo ready; sleep 31)& timeout 60 sleep 32; :\",\"background\":true}", &out);
    _ = try run("bash", "{\"command\":\"sleep 33.5\",\"background\":true}", &out);
    defer killJobs();
    var vb: [40]JobView = undefined;
    var v = jobViews(&vb);
    const a = v[v.len - 2].id;
    const b = v[v.len - 1].id;
    var g: linux.pid_t = 0;
    var other: linux.pid_t = 0;
    for (jobs) |j| if (j.pid != 0 and j.id == a) {
        g = j.lead;
    } else if (j.pid != 0 and j.id == b) {
        other = j.lead;
    };
    const limit = sys.nowNs() + 5 * std.time.ns_per_s;
    var rb: [64]u8 = undefined;
    while (!std.mem.eql(u8, try sys.readFile(v[v.len - 2].log, &rb), "ready\n") or !sessionAlive(other)) {
        try t.expect(sys.nowNs() < limit);
        sys.nap(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms });
    }
    try t.expectEqual(@as(usize, 2), shellJobs());
    try t.expectEqual(Stop.stopped, stopJob(a));
    try t.expect(goneSoon(sessionAlive, g));
    try t.expect(sessionAlive(other));
    try t.expectEqual(Stop.ended, stopJob(a)); // again: nothing to stop
    try t.expectEqual(@as(usize, 1), shellJobs());
    try t.expectEqual(@as(usize, 1), jobsRunning()); // not waited for at the end of a reply
    out.reset();
    reapJobs(&out, false);
    try t.expectEqualStrings("", out.items()); // no turn for it alone
    reapJobs(&out, true);
    var wb: [200]u8 = undefined;
    try t.expectEqualStrings(try std.fmt.bufPrint(&wb, "[background job {d} ((trap '' TERM; echo ready; sleep 31)& timeout 60 sleep 32; :) was stopped by the user; output in /tmp/awl-{d}-job{d}.log]\n", .{ a, linux.getpid(), a }), out.items());
    out.reset();
    reapJobs(&out, true);
    try t.expectEqualStrings("", out.items());
    var ready: [2]i32 = undefined;
    var hold: [2]i32 = undefined;
    for ([_]*[2]i32{ &ready, &hold }) |x| _ = try sys.check(linux.pipe2(x, .{ .CLOEXEC = true }));
    const first: linux.pid_t = @intCast(try sys.check(linux.fork()));
    if (first == 0) {
        _ = linux.setpgid(0, 0);
        if (linux.fork() == 0) {
            sys.close(hold[1]);
            const me = linux.getpid();
            sys.writeAll(ready[1], std.mem.asBytes(&me)) catch linux.exit_group(1);
            _ = sys.read(hold[0], &rb) catch 0;
        }
        linux.exit_group(0);
    }
    var stranger: linux.pid_t = 0;
    try t.expectEqual(@sizeOf(linux.pid_t), try sys.read(ready[0], std.mem.asBytes(&stranger)));
    var st: u32 = 0;
    _ = try sys.check(linux.wait4(first, &st, 0, null));
    const reused = for (jobs) |*j| {
        if (j.pid != 0 and j.id == b) break j;
    } else unreachable;
    reused.grp = first;
    try t.expectEqual(Stop.left, stopJob(b));
    try t.expect(procAlive(stranger) and sessionAlive(other));
    reused.grp = 0;
    for (ready ++ hold) |f| sys.close(f);
    v = jobViews(&vb); // still in the list, as stopped
    try t.expect(v[v.len - 2].id == a and v[v.len - 2].stopped and v[v.len - 1].end == 0);
    var zb: [64]u8 = undefined;
    for ([_]usize{ a, b }) |id| _ = linux.unlink(sys.z(&zb, std.fmt.bufPrint(&wb, "/tmp/awl-{d}-job{d}.log", .{ linux.getpid(), id }) catch unreachable));
    _ = try run("bash", "{\"command\":\"setsid sleep 3.7 & echo x\"}", &out);
    const out_of_reach = for (jobs) |*j| {
        if (j.pid != 0 and j.grp != 0) break j;
    } else unreachable;
    var pb: [100]u8 = undefined;
    const held_log = sys.z(&pb, out_of_reach.log[0..out_of_reach.log_n]);
    defer _ = linux.unlink(held_log);
    var before: linux.rusage = undefined;
    var after: linux.rusage = undefined;
    _ = linux.getrusage(linux.rusage.SELF, &before);
    killJobs();
    _ = linux.getrusage(linux.rusage.SELF, &after);
    const naps = after.nvcsw - before.nvcsw;
    try t.expect(!tracked() and naps < 60);
    try t.expectEqual(@as(usize, 0), shellJobs());
}

fn signalSessions(sids: []align(1) const linux.pid_t, which: []const Job, sig: linux.SIG, sent: *Groups) bool {
    const probe: linux.SIG = @enumFromInt(0);
    var unreaped = false;
    for (which) |*j| if (j.pid != 0 and j.grp == 0 and (j.lead == 0 or !sandbox.on) and j.status == null) {
        const group = j.sids()[0];
        if (linux.errno(linux.kill(-group, if (sent.add(group)) sig else probe)) == .SUCCESS) unreaped = true;
    };
    var procs = Procs.open() orelse return unreaped;
    defer sys.close(procs.d);
    const by_output = tracked() and which.len > 0;
    const own = linux.getpgid(0);
    var left = false;
    while (procs.next()) |p| {
        if (p.dead or p.group <= 1 or p.group == own) continue;
        const ours = std.mem.indexOfScalar(linux.pid_t, @alignCast(sids), p.session) != null or by_output and blk: {
            const pipes = pipesOf(p.pid);
            if (pipes[0] == 0 and pipes[1] == 0) break :blk false;
            break :blk for (which) |*j| {
                if (j.pid != 0 and j.pipe != 0 and std.mem.indexOfScalar(u64, &pipes, j.pipe) != null) break true;
            } else false;
        };
        if (!ours or linux.errno(linux.kill(-p.group, if (sent.add(p.group)) sig else probe)) == .PERM) continue;
        left = true;
    }
    return left;
}

fn endedJobs() bool {
    var all = true;
    for (jobs) |*j| {
        while (j.pid != 0 and j.reap() != null) holdRest(j);
        all = all and j.pid == 0;
    }
    return all;
}

/// Stop every background job still running (on exit): SIGTERM, then SIGKILL after ~0.5 s.
pub fn killJobs() void {
    defer {
        sandbox.stop(); // first: what a command left running could create another
        _ = sweepGuarded(null, false);
        sandbox.sweepOps(opMoved);
    }
    stopBgAll();
    if (endedJobs()) return;
    var sids = Groups.ready(.sids);
    for (jobs) |*j| if (j.pid != 0 and ownSession(j)) {
        for (j.sids()) |sid| _ = sids.add(sid);
    };
    var sent = Groups.ready(.sent);
    for (0..10) |_| {
        const left = signalSessions(sids.all(), jobs, .TERM, &sent);
        if (endedJobs() and !left) return;
        sys.nap(&.{ .sec = 0, .nsec = 50 * std.time.ns_per_ms });
    }
    for (0..100) |_| {
        sent.b.reset();
        const left = signalSessions(sids.all(), jobs, .KILL, &sent);
        if (endedJobs() and !left) return;
        if (!left and !tracked()) break;
        sys.nap(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms });
    }
    for (jobs) |*j| while (j.pid != 0) {
        _ = linux.kill(-j.pid, .KILL);
        _ = linux.kill(j.pid, .KILL);
        var status: u32 = 0;
        _ = linux.wait4(j.pid, &status, 0, null);
        holdRest(j);
    };
}

/// Output that may still go on (`open`), as it can be shown: the one way to the screen for the live lines of a
/// running command and for a background job's log. As in the finished output, progress frames are dropped and then
/// all of the text goes through the credential scan with its color codes in place; what is shown is cut from the
/// result, up to where later bytes can still change it, and only then are escape sequences taken out. `lost`: 0, or
/// text before `s` was dropped, and a credential that began there ends within that many bytes, or as a private
/// key's lines do. In place.
pub fn liveText(s: []u8, lost: usize, open: bool) []u8 {
    const f = collapse(s, lost);
    var v = s[0..f.n];
    if (!redact.on) return v[0..fit.plain(v)];
    const r = redact.scanPart(v, .{ .open = open, .near = lost, .from = if (lost == 0) 0 else clearOf(v, f.fresh) });
    v = v[@min(r.start, r.sure)..r.sure];
    v = v[0..fit.plain(v)];
    return v[0..redact.scanPart(v, .{ .open = open }).sure]; // and as shown: an escape sequence may have cut a key in two
}

/// Text was dropped before `s`: where what follows is no more the rest of a credential that began there. `fresh`: the
/// first line, or frame of a progress line, that starts far enough from the cut.
fn clearOf(s: []const u8, fresh: ?usize) usize {
    const at = fresh orelse return s.len;
    if (!redact.keyLike(s[0..at])) return at; // `seq` prints nothing but digits: no private key
    const rest = redact.pemRest(s);
    if (rest <= at) return at;
    return if (std.mem.indexOfScalarPos(u8, s, rest, '\n')) |i| i + 1 else s.len;
}

/// The running command's newest output, for the live area (`liveText`).
pub const Preview = struct {
    const cap = 32 << 10;
    const room = cap + redact.stub_max;
    const every = std.time.ns_per_s; // new text at most this often: rows that change faster cannot be read
    raw: [room]u8 = undefined, // progress frames dropped
    n: usize = 0,
    cr: bool = false, // a \r came last: what follows decides if the line starts again
    cut: bool = false, // text before `raw` was dropped that a credential in it may have begun in
    on: bool = false, // a command runs
    lines: usize = 0,
    shown: usize = 0, // `lines` when the text was made
    last: u64 = 0, // when it last wrote (ns); 0: not yet
    fresh: bool = false, // bytes came since the text was made
    made: u64 = 0,
    a: [room]u8 = undefined,
    b: [8 * room]u8 = undefined, // a tab can take eight columns
    b_n: usize = 0,

    fn start(p: *Preview) void {
        p.n = 0;
        p.cr = false;
        p.cut = false;
        p.lines = 0;
        p.last = 0;
        p.fresh = false;
        p.made = 0;
        p.b_n = 0;
        p.on = true;
    }

    fn feed(p: *Preview, c0: []const u8, now: u64) void {
        p.last = now;
        p.fresh = true;
        p.lines += std.mem.count(u8, c0, "\n");
        var c = c0;
        while (c.len > 0) {
            if (p.cr and c[0] != '\n') p.n = if (std.mem.lastIndexOfScalar(u8, p.raw[0..p.n], '\n')) |i| i + 1 else 0;
            p.cr = c[0] == '\r';
            if (p.cr) {
                c = c[1..];
                continue;
            }
            const k = @min(std.mem.indexOfScalar(u8, c, '\r') orelse c.len, cap / 2);
            if (p.n + k > cap) p.trim(p.n - cap / 2); // the newest half stays
            @memcpy(p.raw[p.n..][0..k], c[0..k]);
            p.n += k;
            c = c[k..];
        }
    }

    /// Past this a key that a cut went through has ended, and so has the reach of an AWS key id before the cut; one
    /// after it counts as in the whole text (`Part.near`).
    const lost = 1024;

    /// Drop what is before `at0`. A private key that `at0` is inside of keeps a BEGIN line: its lines are known by that.
    fn trim(p: *Preview, at0: usize) void {
        var at = at0;
        var sb: [redact.stub_max]u8 = undefined;
        var line: []const u8 = "";
        p.cut = true;
        if (redact.stub(p.raw[0..p.n], at, &sb)) |k| {
            line = k.line;
            at = k.from;
        }
        std.mem.copyForwards(u8, p.raw[line.len..][0 .. p.n - at], p.raw[at..p.n]); // `at` is past that line
        @memcpy(p.raw[0..line.len], line);
        p.n = line.len + p.n - at;
    }

    /// The text to show at `now`: whole lines, and what is certain of the one being written.
    pub fn text(p: *Preview, now: u64) []const u8 {
        if (p.fresh and now -| p.made >= every) {
            p.fresh = false;
            p.made = now;
            p.shown = @max(p.lines, 1);
            p.b_n = p.make();
        }
        return p.b[0..p.b_n];
    }

    fn make(p: *Preview) usize {
        @memcpy(p.a[0..p.n], p.raw[0..p.n]);
        return ui.plainText(&p.b, liveText(p.a[0..p.n], if (p.cut) lost else 0, true));
    }
};
pub var running: Preview = .{};

var tail_ring: [out_cap / 2]u8 = undefined;
var tail_line: [12 * 1024]u8 = undefined;

const Tail = struct {
    cap: usize,
    n: usize = 0, // bytes written into tail ring (monotonic)
    dropped: usize = 0,
    pend_n: usize = 0, // bash: the tail's current line, held back until its \n so a \r can drop its frame
    cr: bool = false, // bash: a \r whose next byte decides (a progress frame, or \r\n)
    line0: usize, // where the head's current line starts

    fn ringPut(r: *Tail, s: []const u8) void {
        r.dropped += @min(s.len, (r.n + s.len) -| r.cap);
        const kept = s[s.len -| r.cap..];
        const at = (r.n + s.len - kept.len) % r.cap;
        const k = @min(kept.len, r.cap - at);
        @memcpy(tail_ring[at..][0..k], kept[0..k]);
        @memcpy(tail_ring[0 .. kept.len - k], kept[k..]);
        r.n += s.len;
    }

    fn lines(r: *Tail, s: []const u8, out: *Buf) void {
        var c = s;
        while (c.len > 0) {
            if (r.cr) {
                r.cr = false;
                if (c[0] != '\n') { // a progress frame: the line starts again
                    r.pend_n = 0;
                    if (r.n == 0) out.len = r.line0; // the line began in the head
                }
            }
            if (c[0] == '\r') {
                r.cr = true;
                c = c[1..];
                continue;
            }
            var part = c[0 .. std.mem.indexOfScalar(u8, c, '\r') orelse c.len];
            c = c[part.len..];
            if (std.mem.lastIndexOfScalar(u8, part, '\n')) |i| {
                r.flush();
                r.ringPut(part[0 .. i + 1]);
                part = part[i + 1 ..];
            }
            while (part.len > 0) {
                const k = @min(part.len, tail_line.len - r.pend_n);
                @memcpy(tail_line[r.pend_n..][0..k], part[0..k]);
                r.pend_n += k;
                part = part[k..];
                if (r.pend_n == tail_line.len) r.flush();
            }
        }
    }

    fn flush(r: *Tail) void {
        r.ringPut(tail_line[0..r.pend_n]);
        r.pend_n = 0;
    }
};
var log_seq: usize = 0;

const InFront = struct {
    pid: linux.pid_t = 0,
    inner: i32 = -1,
    said: Said = .{},
    kind: Kind,
    direct: bool,

    fn hear(c: *InFront) void {
        if (c.inner >= 0) c.said = saidPids(c.inner);
    }

    fn reap(c: *const InFront, status: *u32) void {
        while (linux.errno(linux.wait4(c.pid, status, 0, null)) == .INTR) {}
    }

    fn stop(c: *const InFront, status: *u32, apart: ?*Apart) void {
        const pid = c.pid;
        const by_itself = (c.kind == .agent or c.kind == .agy) and interrupt(pid, status);
        if (!by_itself) {
            const lead = c.said.lead orelse if (c.inner >= 0 and !c.direct) findProc(.parent, pid) else null;
            const sids = sessionsOf(pid, lead orelse 0, !c.direct) ++ .{pid};
            if (apart) |a| a.seek(pid, &sids, no_end);
            // The group, and the process itself: a Ctrl-C that was already pending when the child
            // was forked gets here before the child has made its own session, and a kill of a
            // group that does not exist yet reaches nothing (awl then waited, frozen, for the
            // command to end by itself).
            _ = linux.kill(-sids[0], .KILL);
            _ = linux.kill(pid, .KILL);
            var sent = Groups.ready(.sent);
            for (0..20) |_| {
                sent.b.reset();
                if (!signalSessions(&sids, &.{}, .KILL, &sent)) break;
                sys.nap(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms });
            }
            c.reap(status);
            if (apart) |a| a.seekOrphans(&sids, spawn_alone_until);
        }
        const group = c.said.lead orelse pid;
        if (noProcess(group)) _ = linux.kill(-group, .KILL); // whatever joined the group in between
    }
};
var in_front: ?*InFront = null;

pub fn stopForeground() void {
    const c = in_front orelse return;
    in_front = null;
    if (c.pid == 0) return;
    if (!c.direct) c.hear();
    var status: u32 = 0;
    c.stop(&status, null);
}

/// fork+execve `argv` in its own process group with stdout+stderr on one pipe.
/// Keeps the first and last 32 KB (bash: 8 KB + 12 KB, with the full output saved to a log
/// file whose path is reported when anything was cut). Timeout or Ctrl-C kills the whole group.
/// `model`: the model's command (sandboxed, allowlisted environment); else the user's own.
fn spawn(argv: [*:null]const ?[*:0]const u8, timeout_ms: u64, out: *Buf, kind: Kind, model: bool, sub: ?*const Sub) error{Cancel}!bool {
    var p: [2]i32 = .{ -1, -1 };
    // A model command may outlive its timeout as a background job; inside the sandbox the model needs the inner pid to stop it.
    const adoptable = model and kind == .bash and !net_once and !ro_once;
    var pp: [2]i32 = .{ -1, -1 };
    spawn_t0 = sys.nowNs();
    sub_now = sub;
    defer sub_now = null;
    const own_sandbox = model and sandbox.on and (net_once or ro_once);
    const direct = kind == .bash and !(model and sandbox.on);
    if (kind == .agy) sandbox.acting() else if (model and !ro_once) sandbox.begin();
    spawn_alone_until = if (model and kind == .bash and !own_sandbox) startsAlone() else 0;
    const host_net = model and (net_once or (sandbox.net and !(ro_once and net_by_user)));
    const Command = struct {
        argv: [*:null]const ?[*:0]const u8,
        out: i32,
        inner_pid: i32,
        direct: bool,
        kind: Kind,
        model: bool,
        own_sandbox: bool,
        host_net: bool,
        pub fn run(c: *const @This()) noreturn {
            _ = linux.setsid(); // own session and process group: no terminal, one kill stops it all
            const devnull = linux.open("/dev/null", .{}, 0);
            _ = linux.dup2(if (c.kind == .agy and agy_reads_from >= 0) agy_reads_from else @intCast(devnull), 0);
            _ = linux.dup2(c.out, 1);
            _ = linux.dup2(if (c.kind == .agy and agy_err_fd >= 0) agy_err_fd else c.out, 2); // agy: stdout is its JSON result
            sys.unblockAll();
            if (c.direct) passOn(c.inner_pid, c.argv[2].?);
            var env: [1024]?[*:0]const u8 = undefined; // this desktop already has ~220 vars
            if (c.model) {
                const e = gitlogin.env(sandbox.envp(sys.envp, &env), &env);
                if (c.own_sandbox) sandbox.execOnce(c.argv, e, @ptrCast(workdir().ptr), c.host_net, ro_once);
                if (sandbox.on) sandbox.execIn(c.argv, e, @ptrCast(workdir().ptr), c.inner_pid);
                _ = linux.execve(c.argv[0].?, c.argv, e);
            } else _ = linux.execve(c.argv[0].?, c.argv, sys.childEnvp(sys.envp, &env));
            linux.exit_group(127);
        }
    };
    sandbox.foreground(model);
    defer sandbox.foreground(false);
    var command = InFront{ .kind = kind, .direct = direct };
    in_front = &command;
    defer in_front = null;
    // A subagent was forked by startSub; here awl only reads its answer and waits.
    const forked: linux.pid_t = if (sub) |x| x.pid else blk: {
        if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return errMsg(out, "spawn", "pipe", error.Sys);
        if (direct or adoptable) _ = linux.pipe2(&pp, .{ .CLOEXEC = true, .NONBLOCK = !direct });
        const pid_rc = sandbox.forkCommand(host_net, &Command{ .argv = argv, .out = p[1], .inner_pid = pp[1], .direct = direct, .kind = kind, .model = model, .own_sandbox = own_sandbox, .host_net = host_net });
        _ = sys.check(pid_rc) catch |e| {
            for ([_]i32{ p[0], p[1], pp[0], pp[1] }) |f| if (f >= 0) sys.close(f);
            return errMsg(out, "spawn", "fork", e);
        };
        break :blk @intCast(pid_rc);
    };
    command.pid = forked;
    if (kind == .agy and agy_reads_from >= 0) {
        sys.close(agy_reads_from);
        agy_reads_from = -1;
    }
    if (sub) |x| p[0] = x.fd;
    if (p[1] >= 0) sys.close(p[1]);
    defer sys.close(p[0]);
    if (pp[1] >= 0) sys.close(pp[1]);
    defer if (pp[0] >= 0) sys.close(pp[0]);
    command.inner = pp[0];
    if (direct) command.hear();
    const said = &command.said;
    const pid = if (direct) said.command(forked) else forked;
    command.pid = pid;

    const head_cap: usize = if (kind == .bash) 8 * 1024 else if (kind == .agy or kind == .find) out.cap - out.len else out_cap / 2;
    const tail_cap: usize = if (kind == .bash) 12 * 1024 else tail_ring.len;
    const base = out.len;
    // bash: tee everything into a log file; kept only if the output gets cut.
    var log_b: [96]u8 = undefined;
    var log_path: []const u8 = "";
    var log = Log{};
    if (kind == .bash) {
        log.fd, log_path = newLog(&log_b, "{d}.log", &log_seq, tee_flags) catch .{ -1, "" };
    }
    var total: usize = 0;
    var end = Tail{ .cap = tail_cap, .line0 = base };
    var deadline = if (sub) |x| x.t0 + sub_ms * std.time.ns_per_ms else sys.nowNs() + timeout_ms * std.time.ns_per_ms;
    const talk = if (kind == .agy) agy_talk else null;
    const hello_until = sys.nowNs() + agy_hello_ns;
    var timed_out = false;
    var cancelled = false;
    var chunk: [16384]u8 = undefined;
    // pidfd: notice when the command itself exits, even if a background job still holds the pipe.
    const pfd_rc = linux.pidfd_open(pid, 0);
    const pfd: i32 = if (linux.errno(pfd_rc) == .SUCCESS) @intCast(pfd_rc) else -1;
    defer if (pfd >= 0) sys.close(pfd);
    var exited = false;
    var exit_t: u64 = 0;
    var eof = false;
    var held = false; // exited, yet something it started still holds the pipe (`cmd &`)
    var nl: usize = 0; // newlines in the whole output: line numbers for the log
    var in_tail = false; // bash: the head is full; every later byte goes on in the tail
    var ev_off = false; // copy on select waits for the keys (see http.waitFor)
    if (kind == .bash) running.start();
    defer running.on = false;
    const job_ns = 200 * std.time.ns_per_ms;
    var jobs_run = true;
    var jobs_at: u64 = 0;
    while (!exited or !eof) {
        const now = sys.nowNs();
        const until = if (talk != null and talk.?.at == .hello) @min(deadline, hello_until) else deadline;
        if (now >= until) {
            timed_out = true;
            break;
        }
        var wait_ms: i32 = @intCast(@min((until - now) / std.time.ns_per_ms + 1, std.math.maxInt(i32)));
        if (sys.tick != null) wait_ms = @min(wait_ms, sys.tick_ms);
        if (jobs_run and now >= jobs_at) {
            jobs_run = reapEnded();
            jobs_at = now + job_ns;
        }
        if (jobs_run) wait_ms = @min(wait_ms, job_ns / std.time.ns_per_ms);
        if (exited) wait_ms = 100; // after exit, drain what is already buffered, then stop
        if (pfd < 0 and !exited) {
            wait_ms = @min(wait_ms, @as(i32, if (eof) 5 else 50));
            if (endOf(pid) != null) {
                exited = true;
                exit_t = sys.nowNs();
                continue;
            }
        }
        if (exited and kind == .bash and now - exit_t > std.time.ns_per_s) { // still writing a second after the exit
            held = !own_sandbox;
            break;
        }
        const to_say = if (talk) |k| k.unsent() else "";
        var fds = [6]linux.pollfd{
            .{ .fd = if (eof) -1 else p[0], .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (exited) -1 else pfd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = if (sys.tick != null) sys.key_fd else -1, .events = linux.POLL.IN, .revents = 0 }, // a key: echo it now
            if (ev_off) .{ .fd = -1, .events = 0, .revents = 0 } else sys.eventPoll(), // copy on select
            .{ .fd = if (to_say.len > 0) agy_in else -1, .events = linux.POLL.OUT, .revents = 0 },
        };
        const n_ready = sys.check(sys.poll(&fds, fds.len, wait_ms)) catch |e| {
            if (e == error.Interrupted) continue;
            break;
        };
        if (fds[1].revents != 0) {
            sys.drainSignals();
            cancelled = true;
            break;
        }
        if (n_ready == 0) {
            if (exited) { // quiet for 100 ms with no end of file: a writer is left
                held = kind == .bash and !own_sandbox;
                break;
            }
            sys.maybeTick();
            continue;
        }
        if (fds[3].revents != 0) sys.keyTick() else sys.maybeTick(); // keys (and focus reports) first
        if (fds[4].revents != 0 and !sys.runEvent()) ev_off = true;
        if (fds[2].revents != 0 and !exited) {
            exited = true;
            exit_t = sys.nowNs();
        }
        if (fds[5].revents != 0) {
            const rc = linux.write(agy_in, to_say.ptr, to_say.len);
            switch (linux.errno(rc)) {
                .SUCCESS => talk.?.took(rc),
                .INTR, .AGAIN => {},
                else => closeAgyIn(),
            }
        }
        if (fds[0].revents == 0) continue;
        const n = sys.read(p[0], &chunk) catch 0;
        if (n == 0) {
            eof = true;
            continue;
        }
        agents.beat();
        if (talk) |k| {
            if (k.at == .over) continue;
            const t0 = sys.nowNs();
            k.feed(chunk[0..n]);
            const now_over = sys.nowNs();
            if (k.stopped) {
                cancelled = true;
                break;
            }
            deadline += now_over - t0;
            if (k.at == .over) {
                closeAgyIn();
                deadline = @min(deadline, now_over + agy_leave_ns);
            }
            continue;
        }
        var c = chunk[0..n];
        total += n;
        nl += std.mem.count(u8, c, "\n");
        log.put(c);
        if (kind == .bash and sys.tick != null) running.feed(c, now);
        if (kind == .bash) { // progress frames (text\r) collapse to the last as they come, so they do not fill the head
            while (c.len > 0 and !in_tail and out.len - base < head_cap) : (c = c[1..]) {
                if (end.cr) {
                    end.cr = false;
                    if (c[0] != '\n') out.len = end.line0;
                }
                if (c[0] == '\r') {
                    end.cr = true;
                    continue;
                }
                out.byte(c[0]);
                if (c[0] == '\n') end.line0 = out.len;
            }
            if (c.len > 0) in_tail = true;
            end.lines(c, out);
            continue;
        } else {
            const room = head_cap -| (out.len - base);
            if (room > 0) {
                const k = @min(room, c.len);
                out.add(c[0..k]);
                c = c[k..];
            }
        }
        end.ringPut(c);
    }
    end.flush(); // a last line with no \n
    const tn = end.n;
    var dropped = end.dropped;
    if (!direct and (timed_out or cancelled or held)) command.hear();
    const adopted = timed_out and adoptable and adoptJob(pid, said.lead orelse 0, if (eof) null else p[0], log, log_path, argv);
    const kill_it = (timed_out and !adopted) or cancelled;
    var status: u32 = 0;
    var apart = Apart{};
    defer apart.sessions.b.free();
    if (kill_it) command.stop(&status, if (kind == .bash and !own_sandbox) &apart else null) else if (!adopted) command.reap(&status);
    in_front = null;
    const escaped = kill_it and kind == .bash and tracked() and findProc(.output, inode(p[0])) != null;
    const kept = (held or escaped) and holdOutput(said.lead orelse pid, p[0], log, log_path, argv);
    if (eof or (!adopted and !kept)) log.finish();
    if (log.fd >= 0) sys.close(log.fd);
    if (kind == .bash and log.fd >= 0) {
        shape(out, base, tn, tail_cap, dropped, total, nl, log_path, &log);
    } else if (tn > 0) {
        var tail = keptTail(tn, tail_cap);
        if (dropped > 0) { // a key cut in two by the omission matches no shape: both halves go with it
            const h = redact.edge(out.items()[base..]);
            out.len -= h;
            const i = redact.lead(tail);
            tail = tail[i..];
            dropped += h + i;
        }
        if (dropped > 0) {
            if (kind == .agent) {
                out.print("\n[… {d} bytes of the answer omitted; a follow-up (its session) can ask for that part …]\n", .{dropped});
            } else out.print("\n[… {d} bytes omitted …]\n", .{dropped});
        }
        out.add(tail);
    }
    if (kind == .bash) said_to = out.len;
    if (adopted) {
        const shown = said.shown orelse pid;
        var stop_b: [192]u8 = undefined;
        tell(out, "\n[still running after {d} s: it continues as background job {d} (pid {d}); {s}{s}{s}; stop it with: {s}{s}]", .{ timeout_ms / 1000, job_seq, shown, if (eof) "it closed this output or sent it elsewhere, so " else "its output goes on in ", log_path, if (eof) " gets no more of it" else ". Read or tail that file when you need the rest", said.stopWith(&stop_b, "kill ", shown), missedByIt(std.mem.span(argv[2].?)) });
        if (kind == .bash) summary.ran = .{ .background = job_seq };
        if (kind == .bash) verdict.status = .timeout; // timed out, and goes on as a job
        return true;
    }
    if (kept) verdict.job = job_seq;
    if (log.fd >= 0 and dropped == 0 and !kept) {
        var zb: [96]u8 = undefined;
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, log_path), 0);
    }
    const left = apart.left();
    if (left.n > 0) {
        var lb: [160]u8 = undefined;
        out.print("\n[{s}]", .{left.asCommandsSeeIt().but(&lb)[", but ".len..]});
        const ends_with_awl_now = cancelled and ui.oneshot and sandbox.on;
        if (!ends_with_awl_now) ui.note("the command was stopped{s}", .{left.but(&lb)});
    }
    if (cancelled) {
        if (kind == .bash) summary.ran = .interrupted;
        out.add("\n[interrupted by user]");
        return error.Cancel;
    }
    if (timed_out) {
        last_exit = agy.timed_out;
        if (kind == .bash) summary.ran = .timed_out;
        out.print("\n[timed out after {d} s; process group killed]", .{timeout_ms / 1000});
        return false;
    }
    const code: u32 = if (status & 0x7f == 0) (status >> 8) & 0xff else 128 + (status & 0x7f);
    last_exit = code;
    if (kind == .agy) return code == 0; // agy.report says what happened
    if (kind == .bash) summary.ran = .{ .exited = code };
    if (kind == .find and code == 0 and out.len == base) {
        out.add("no files found");
        return true;
    }
    if (kind == .agent and out.len == base) out.add("the subagent ended without an answer");
    if (code == 127 and out.len == base and kind != .agent) {
        out.add("command not found");
        if (kind == .bash) said_to = out.len;
    }
    if (code != 0) out.print("\n[exit {d}]", .{code});
    if (code > 128 or code == 126) hideStopped(out); // (126: the sandbox ended before the command was in it)
    if (code != 0 and dropped == 0 and kind != .agent) missingHints(out, base);
    if (kept) {
        const life = if (jobs_outlive) "It goes on after a normal end of this run; awl stops it if the run fails, is stopped or runs out of steps or time" else "awl stops the original process group on exit. If the task requires a persistent service, use a service manager or a separate session with all streams redirected, then verify it from another command";
        tell(out, "\n[a process it started in the background still has this output open: what it writes goes on in {s} (background job {d}). {s}]", .{ log_path, job_seq, life });
    } else if (kind == .bash and code == 0 and out.len == base) out.add("(no output)");
    return code == 0;
}

/// The last bytes of `tn` that went through ringPut, oldest first.
fn keptTail(tn: usize, cap: usize) []u8 {
    const s = tail_ring[0..@min(tn, cap)];
    if (tn > cap) std.mem.rotate(u8, s, tn % cap);
    return s;
}

/// bash: put the tail after the head in `out`, as the model sees it. A cut lands on whole lines (or a whole
/// UTF-8 character when a line is too long), its marker gives the omitted lines' numbers in the log with a
/// way to read them, and a progress frame (text\r) is replaced by the one after it.
fn shape(out: *Buf, base: usize, tn: usize, tail_cap: usize, dropped: usize, total: usize, nl: usize, log_path: []const u8, log: *const Log) void {
    var tail = keptTail(tn, tail_cap);
    if (dropped == 0) { // head and tail meet: nothing was cut
        out.add(tail);
        out.len = base + collapseCr(out.items()[base..]);
        return;
    }
    const ends_nl = tail[tail.len - 1] == '\n';
    const head = out.items()[base..];
    out.len = base + if (std.mem.lastIndexOfScalar(u8, head, '\n')) |i| i + 1 else blk: { // inside one long line:
        const k = utf8Floor(head);
        break :blk k - redact.edge(head[0..k]); // a key cut in two goes with the cut
    };
    const head_nl = std.mem.count(u8, out.items()[base..], "\n");
    out.len = base + collapseCr(out.items()[base..]);
    var mid_line = true;
    if (std.mem.indexOfScalar(u8, tail, '\n')) |i| if (i + 1 < tail.len) {
        tail = tail[i + 1 ..];
        mid_line = false;
    };
    if (mid_line) while (tail.len > 0 and tail[0] & 0xc0 == 0x80) : (tail = tail[1..]) {}; // a character's middle
    if (mid_line) tail = tail[redact.lead(tail)..]; // a key cut in two by the omission matches no shape: its tail half goes too
    tail = tail[0..collapseCr(tail)];
    const lines = nl + @intFromBool(!ends_nl);
    if (redact.on) if (redact.find(tail, "PRIVATE " ++ "KEY-----")) |e| { // the rest of a private key whose start was cut
        const b = redact.find(tail, "-----BEGIN ") orelse tail.len;
        if (b > e) tail = tail[if (std.mem.indexOfScalarPos(u8, tail, e, '\n')) |x| x + 1 else tail.len..];
    };
    const shown = std.mem.count(u8, tail, "\n") + @intFromBool(tail.len > 0 and !ends_nl) -| @intFromBool(mid_line);
    const a = head_nl + 1;
    const b = @max(a, lines -| shown);
    if (a == b) out.print("\n[… part of line {d} of {d} omitted", .{ a, lines }) else out.print("\n[… lines {d}-{d} of {d} omitted", .{ a, b, lines });
    if (log.whole) |n| {
        out.print(": the output ({d} KB) is in {s} up to its first {d} {s}{s}", .{ (total + 1023) / 1024, log_path, if (n >= 1 << 20) n >> 20 else n >> 10, if (n >= 1 << 20) "MB" else "KB", log.afterGap() });
    } else if (total > Log.end) {
        out.print(": the first and the last 32 MB of the output ({d} KB) are in {s} (lines after the part left out have other numbers there)", .{ (total + 1023) / 1024, log_path });
    } else out.print(": the full output ({d} KB) is in {s}", .{ (total + 1023) / 1024, log_path });
    out.print(". Read them with sed -n '{d},{d}p' {s}, or search it with grep -n PATTERN {s}; they were not searched, so look there before you conclude something is missing …]\n", .{ a, b, log_path, log_path });
    out.add(tail);
}

/// Each line keeps what follows its last \r (a progress bar's last frame); \r\n becomes \n. In place; the new length.
fn collapseCr(s: []u8) usize {
    return collapse(s, 0).n;
}
/// `fresh`: where the first line or frame that starts after byte `after` is in the result.
fn collapse(s: []u8, after: usize) struct { n: usize, fresh: ?usize } {
    var w: usize = 0;
    var line0: usize = 0;
    var fresh: ?usize = null;
    for (s, 0..) |c, i| {
        if (c == '\r') {
            if (i + 1 < s.len and s[i + 1] != '\n') {
                w = line0;
                if (i >= after and fresh == null) fresh = w;
            }
            continue;
        }
        s[w] = c;
        w += 1;
        if (c == '\n') {
            line0 = w;
            if (i >= after and fresh == null) fresh = w;
        }
    }
    return .{ .n = w, .fresh = fresh };
}

/// The longest start of `s` that does not end inside a UTF-8 character.
fn utf8Floor(s: []const u8) usize {
    var j = s.len;
    while (j > 0 and s[j - 1] & 0xc0 == 0x80) j -= 1;
    if (j == 0) return 0; // only continuation bytes: no whole character
    const need = std.unicode.utf8ByteSequenceLength(s[j - 1]) catch 1;
    return if (s.len - (j - 1) < need) j - 1 else s.len;
}

// ---- tests ----

const t = std.testing;

// Put together at comptime, never written whole (secret scanners flag them).
const test_keys = [_][]const u8{
    "gh" ++ "p_" ++ "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5A",
    "sk" ++ "-ant-api03-" ++ "Q7d9KfL2mN4pR6sT8vW0xY2zA4bC6eG8hJ0k-Xy_Z",
    "ey" ++ "JhbGciOiJIUzI1NiJ9.ey" ++ "JzdWIiOiIxMjM0NTY3ODkwIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r_wW1gFWFOEjXk",
    "AK" ++ "IA" ++ "Z3QX7M2LPNW4RTY6",
    "-----BEGIN RSA " ++ "PRIVATE KEY-----\n" ++ "MIIEowIBAAKCAQEA\nq7BzW1xY3z5AaB3d\nE5fG7hJ9kL1mN3pQ\n5rS7tU9v" ++ "\n-----END RSA " ++ "PRIVATE KEY-----",
    "aws_secret_access_key = " ++ "wJalrXUtnFEMI" ++ "/K7MDENG/" ++ "bPxRfiCY" ++ "EXAMPLEKEY",
    "AK" ++ "IA" ++ "Z3QX7M2LPNW4RTY6\n" ++ "wJalrXUtnFEMI" ++ "/K7MDENG/" ++ "bPxRfiCY" ++ "EXAMPLEKEY",
};

test "Preview: a credential never shows, wherever two reads or the kept text cut it" {
    const p = &running;
    defer p.* = .{};
    const cap = Preview.cap;
    for (test_keys ++ test_keys, 0..) |key, nth| {
        var b: [1024]u8 = undefined;
        var w = std.Io.Writer.fixed(&b);
        try w.writeAll("first line\nkey: ");
        for (key, 0..) |c, i| { // the second time in color, codes inside the key too
            if (nth >= test_keys.len and (i % 9 == 4 or i == 0)) try w.writeAll("\x1b[1;32m");
            try w.writeByte(c);
        }
        const key_len = w.end - "first line\nkey: ".len;
        try w.writeAll(" after\nlast line\n");
        const text = w.buffered();
        for (0..text.len) |at| { // in two reads
            p.start();
            p.feed(text[0..at], 1);
            p.b_n = p.make();
            try leaks(p.b[0..p.b_n], key);
            p.feed(text[at..], 1);
            p.b_n = p.make();
            try leaks(p.b[0..p.b_n], key);
            try t.expect(std.mem.startsWith(u8, p.b[0..p.b_n], "first line\n") and std.mem.endsWith(u8, p.b[0..p.b_n], "last line\n"));
            try t.expect(std.mem.indexOf(u8, p.b[0..p.b_n], redact.marker) != null);
        }
        const every: usize = if (nth < test_keys.len) 1 else 8;
        var k: usize = 0;
        while (k < key_len + 8) : (k += every) { // older bytes dropped up to byte k of it
            p.start();
            const fill = "ab cd\n" ** (cap / 6 / 2);
            const at = cap / 2 - k - 8;
            p.feed(fill[0..at], 1);
            p.feed(text["first line\n".len..], 1);
            const left = cap - 8 - p.n;
            p.feed(fill[0..@min(left, cap / 2)], 1);
            p.feed(fill[0 .. cap - 8 - p.n], 1);
            p.feed("the end is\nhere now\n", 1);
            try t.expect(p.lines > std.mem.count(u8, p.raw[0..p.n], "\n")); // so they were
            p.b_n = p.make();
            try leaks(p.b[0..p.b_n], key);
            try t.expect(std.mem.endsWith(u8, p.b[0..p.b_n], "ab cd\nthe end is\nhere now\n") or std.mem.endsWith(u8, p.b[0..p.b_n], "the end is\nhere now\n"));
        }
    }
}

/// Every 8 bytes of `secret` in the preview are in the finished output too.
fn notAhead(p: *Preview, secret: []const u8, finished: []const u8) !void {
    p.b_n = p.make();
    const shown = p.b[0..p.b_n];
    var i: usize = 0;
    while (i + 8 <= secret.len) : (i += 1) {
        const part = secret[i .. i + 8];
        if (std.mem.indexOf(u8, shown, part) == null or std.mem.indexOf(u8, finished, part) != null) continue;
        std.debug.print("\n\"{s}\" shows in:\n{s}\nfinished:\n{s}\n", .{ part, shown[0..@min(shown.len, 2000)], finished });
        return error.Leak;
    }
}

test "Preview: shows nothing the finished output withholds, in color, with a prefix on each line, cut anywhere" {
    const p = &running;
    defer p.* = .{};
    const l64 = "MIIEowIBAAKCAQEAq7Bz/9f+aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5AbC7d";
    const long = "-----BEGIN RSA " ++ "PRIVATE KEY-----\n" ++ l64 ++ "\nQ2" ++ l64[2..] ++ "\nR3" ++ l64[2..] ++ "\nS4" ++ l64[2..] ++ "\nT5" ++ l64[2..] ++ "\nU6" ++ l64[2..] ++ "\nV7" ++ l64[2..] ++ "\nW8" ++ l64[2..] ++ "\n5rS7tU9vZz==\n-----END RSA " ++ "PRIVATE KEY-----";
    const Style = enum { plain, inside, lines, cat_n, grep, diff, indent, json };
    const Part = enum { whole, no_end, no_begin, dots };
    const fill = "ab cd\n" ** 50;
    for (test_keys ++ [_][]const u8{long}) |key| for (std.enums.values(Style)) |style| for (std.enums.values(Part)) |part| {
        const is_pem = key[0] == '-';
        if (part != .whole and !is_pem) continue;
        const body = switch (part) {
            .whole => key,
            .no_begin => key[std.mem.indexOfScalar(u8, key, '\n').? + 1 ..],
            .no_end, .dots => key[0..std.mem.indexOf(u8, key, "\n-----END").?],
        };
        var b: [2048]u8 = undefined;
        var w = std.Io.Writer.fixed(&b);
        try w.writeAll("first line\n");
        var it = std.mem.splitScalar(u8, body, '\n');
        var ln: usize = 8;
        while (it.next()) |l| {
            ln += 1;
            switch (style) {
                .plain, .inside, .json => {},
                .lines => try w.writeAll("\x1b[32m"),
                .cat_n => try w.print("{d: >6}\t", .{ln}),
                .grep => try w.print("etc/key.pem:{d}:", .{ln}),
                .diff => try w.writeAll("+"),
                .indent => try w.writeAll("    "),
            }
            for (l, 0..) |c, i| {
                if (style == .inside and i % 9 == 4) try w.writeAll("\x1b[1;32m");
                try w.writeByte(c);
            }
            if (style == .lines) try w.writeAll("\x1b[0m");
            if (it.peek() != null) try w.writeAll(if (style == .json) "\\n" else "\n");
        }
        try w.writeAll(if (part == .dots) "... and so on\nlast line\n" else "\nlast line\n");
        const text = w.buffered();
        // the bytes that are secret: the key without its BEGIN and END lines and its name
        const secret = if (is_pem) std.mem.trimStart(u8, body, "-BEGINRSPVATKY ") else if (std.mem.startsWith(u8, key, "aws_")) key["aws_secret_access_key = ".len..] else key;
        const stop = std.mem.indexOf(u8, secret, "\n-----END") orelse secret.len;
        var fb: [2048]u8 = undefined;
        var done: [2048]u8 = undefined;
        @memcpy(fb[0..text.len], text);
        const finished = done[0..ui.plainText(&done, fb[0..redact.scan(fb[0..text.len]).len])];
        const step: usize = if (text.len < 300) 1 else 7;
        var k: usize = 0;
        while (k <= text.len) : (k += step) { // in two reads
            p.start();
            p.feed(text[0..k], 1);
            try notAhead(p, secret[0..stop], finished);
            p.feed(text[k..], 1);
            try notAhead(p, secret[0..stop], finished);
            try t.expect(std.mem.endsWith(u8, p.b[0..p.b_n], " line\n")); // what is no key shows
        }
        k = 1;
        while (k < text.len) : (k += 2 * step + 1) { // what came before byte k dropped, the rest coming in two reads
            errdefer std.debug.print("{s} {s} cut at {d} of {d}\n", .{ @tagName(style), @tagName(part), k, text.len });
            for ([_]usize{ @min(k + 150, text.len), text.len }) |to| { // feed keeps 16 KB after the cut
                p.start();
                p.feed(fill, 1);
                p.feed(text[0..to], 1);
                p.trim(fill.len + k);
                try notAhead(p, secret[0..stop], finished);
                p.feed(text[to..], 1);
                p.feed(fill, 1);
                try notAhead(p, secret[0..stop], finished);
            }
        }
    };
}

/// `raw` as the live lines and as a job's log show it, all at once: neither may have `secret` in it, both must have `seen`.
fn expectViews(raw: []const u8, secret: []const u8, seen: []const u8) !void {
    const p = &running;
    defer p.* = .{};
    p.start();
    p.feed(raw, 1);
    p.b_n = p.make();
    var b: [4096]u8 = undefined;
    @memcpy(b[0..raw.len], raw);
    for ([_][]const u8{ p.b[0..p.b_n], liveText(b[0..raw.len], 0, true) }) |v| {
        errdefer std.debug.print("\nshown:\n{s}\n", .{v});
        try t.expect(std.mem.indexOf(u8, v, secret) == null);
        try t.expect(std.mem.indexOf(u8, v, seen) != null);
    }
}

test "live output: base64 right after an END line does not undo the private key before it" {
    const l64 = "MIIEowIBAAKCAQEAq7Bz/9f+aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5AbC7d";
    const end = "-----END " ++ "PRIVATE KEY-----";
    // tail -n +2 key.pem; cat ca.b64: the file has no line end
    try expectViews("start\n" ++ l64 ++ "\n" ++ l64 ++ "\n5rS7tU9v==\n" ++ end ++ "Q2" ++ l64[2..] ++ "\n", l64[8..], "start\n");
    try expectViews("start\nk.pem:-----BEGIN " ++ "PRIVATE KEY-----\nk.pem:" ++ l64 ++ "\nk.pem:" ++ end ++ "Q2" ++ l64[2..] ++ "\n", l64[8..], "start\n");
}

test "live output: a key joined to its neighbour text once the escape sequences are out" {
    const key = test_keys[0];
    const secret = "aB1cD2eF3gH4iJ5kL6mN7oP8qR9sT0uV1wX2yZ3a";
    try expectViews("\x1b[1mtoken\x1b[0m" ++ key ++ "\n", key[4..], "token" ++ redact.marker ++ "\n");
    try expectViews("token\x1b[20G" ++ key ++ "\n", key[4..], "token" ++ redact.marker ++ "\n");
    try expectViews("aws_secret_access_key=" ++ secret ++ "\x1b[0mregion=us-east-1\n", secret, "aws_secret_access_key=" ++ redact.marker ++ "region=us-east-1\n");
}

test "live output: no byte of a key that is still being written" {
    for (1..test_keys[0].len) |k| {
        var b: [64]u8 = undefined;
        const s = try std.fmt.bufPrint(&b, "ready\nkey {s}", .{test_keys[0][0..k]});
        try t.expectEqualStrings("ready\nkey ", liveText(s, 0, true));
    }
}

test "Preview: text dropped up to a private key's END line; the next key, with other text before its lines, is still known" {
    const p = &running;
    defer p.* = .{};
    const l64 = "MIIEowIBAAKCAQEAq7Bz/9f+aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5AbC7d";
    const h = "-----BEGIN " ++ "PRIVATE KEY-----\n";
    const e = "-----END " ++ "PRIVATE KEY-----\n";
    const one = "    10\t" ++ h ++ ("    11\t" ++ l64 ++ "\n") ** 20 ++ "    12\t" ++ e;
    p.start();
    p.feed(one ++ "web-1 | 10:00:38Z " ++ h ++ ("web-1 | 10:00:39Z Q2" ++ l64[2..] ++ "\n") ** 5 ++ "all is done\nand well\n", 1);
    p.trim(one.len - 9);
    p.b_n = p.make();
    try t.expect(std.mem.indexOf(u8, p.b[0..p.b_n], l64[8..]) == null);
}

test "Preview: an AWS secret whose key name, id or neighbour secret was dropped just before it does not show" {
    const p = &running;
    defer p.* = .{};
    const secret = "aB1cD2eF3gH4iJ5kL6mN7oP8qR9sT0uV1wX2yZ3a";
    const befores = [_][]const u8{ "aws_secret_access_key = " ++ "wJalrXUtnFEMI" ++ "/K7MDENG/" ++ "bPxRfiCY" ++ "EXAMPLEKEY\n", test_keys[3] ++ "\n", test_keys[3] ++ "\n" ++ ("Zz" ++ secret[2..] ++ "\n") ** 40 };
    for (befores) |before| for (0..12) |j| {
        p.start();
        // the buffer is full, with its middle a little after the secret's line starts
        const lead = "\n" ** (16 << 10);
        const key = before.len + j * 4;
        p.feed(lead[0 .. lead.len - @min(key, lead.len)], 1);
        p.feed(before, 1);
        p.feed(secret ++ "\n", 1);
        while (p.n + 100 <= Preview.cap) p.feed("{\"a\": 1, \"b\": 22}, {\"a\": 1}\n", 1);
        for (0..8) |_| p.feed("{\"a\": 1, \"b\": 22}, {\"a\": 1}\n", 1);
        p.b_n = p.make();
        try t.expect(std.mem.indexOf(u8, p.b[0..p.b_n], secret) == null);
        try t.expect(std.mem.endsWith(u8, p.b[0..p.b_n], "{\"a\": 1}\n"));
    };
}

test "live output: the word being written shows as far as it can be no key" {
    const cases = [_][2][]const u8{
        .{ "tests/a.py .....", "tests/a.py ....." }, .{ "Compiling serde v1.0.219", "Compiling serde v1.0." },
        .{ "saved as report_final_v2.", "saved as report_final_v2." }, .{ "port 3000", "port " }, // may be a private key's line
        .{ "run sk-", "run " },                                        .{ "x npm_", "x " },
        .{ "a ----", "a " },
    };
    var b: [64]u8 = undefined;
    for (cases) |c| {
        @memcpy(b[0..c[0].len], c[0]);
        try t.expectEqualStrings(c[1], liveText(b[0..c[0].len], 0, true));
    }
}

test "Preview: output of digits alone goes on showing" {
    const p = &running;
    defer p.* = .{};
    p.start();
    for (0..20000) |i| {
        var fb: [16]u8 = undefined;
        p.feed(try std.fmt.bufPrint(&fb, "{d}\n", .{i}), 1);
    }
    p.b_n = p.make();
    try t.expect(std.mem.endsWith(u8, p.b[0..p.b_n], "\n19999\n"));
}

test "Preview: lines after a long progress bar show at once" {
    const p = &running;
    defer p.* = .{};
    p.start();
    for (0..4000) |i| {
        var fb: [64]u8 = undefined;
        p.feed(try std.fmt.bufPrint(&fb, "\r{d} of 4000 files done", .{i + 1}), 1);
    }
    p.feed("\nlinking\n", 1);
    p.b_n = p.make();
    try t.expectEqualStrings("4000 of 4000 files done\nlinking\n", p.b[0..p.b_n]);
}

test "Preview: the finished output's redaction and more; no control or escape sequence" {
    const p = &running;
    defer p.* = .{};
    p.start();
    p.feed("\x1b[31mred\x1b[0m\x1b]52;c;aGk=\x07 \xc2\x9b2J\x07ok\x08\n10%\r55%\r99% of it", 5);
    p.b_n = p.make();
    try t.expectEqualStrings("red 2Jok\n99% of ", p.b[0..p.b_n]); // the word being written is not certain yet
    // colors inside a key: joined on screen, so masked as joined
    p.start();
    p.feed(test_keys[0][0..20] ++ "\x1b[1m" ++ test_keys[0][20..] ++ "\n", 5);
    p.b_n = p.make();
    try t.expectEqualStrings(redact.marker ++ "\n", p.b[0..p.b_n]);
    p.start(); // and the first part of one, before the rest comes
    p.feed("x " ++ test_keys[0][0..20] ++ "\x1b[1m", 5);
    p.b_n = p.make();
    try t.expectEqualStrings("x ", p.b[0..p.b_n]);
    // a long progress line, with no line end in all of the kept text: its last frame
    p.start();
    for (0..2000) |i| {
        var fb: [64]u8 = undefined;
        p.feed(try std.fmt.bufPrint(&fb, "\r{d} of 2000 files done", .{i + 1}), 5);
    }
    p.b_n = p.make();
    try t.expectEqualStrings("2000 of 2000 files ", p.b[0..p.b_n]);
    // AWL_REDACT=off: as the finished output, everything
    redact.on = false;
    defer redact.on = true;
    p.start();
    p.feed(test_keys[0], 5);
    p.b_n = p.make();
    try t.expectEqualStrings(test_keys[0], p.b[0..p.b_n]);
}
fn tmpdir(buf: []u8) []const u8 {
    const p = std.fmt.bufPrint(buf, "/tmp/awl-test-{d}", .{linux.getpid()}) catch unreachable;
    var zb: [256]u8 = undefined;
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, p), 0o755);
    return p;
}

test "missing paths get a did-you-mean: dropped folders, repeated folders, close names, bash output" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var cb: [512]u8 = undefined;
    var out = Buf.init(1 << 20);
    const mk = try std.fmt.bufPrint(&cb, "{{\"command\":\"cd {s} && rm -rf ph && mkdir -p ph/bench/2026-10-19/runs/run-1/bb ph/app ph/bench/bonsai-a ph/bench/bonsai-b && touch ph/bench/2026-10-19/runs/run-1/bb/x.js ph/app/app.html\"}}", .{d});
    _ = try run("bash", mk, &out);
    var pb: [256]u8 = undefined;
    var eb: [512]u8 = undefined;
    // dropped folders (the awl slip)
    out.reset();
    _ = pathHint(&out, try std.fmt.bufPrint(&pb, "{s}/ph/bench/run-1/bb/x.js", .{d}));
    try t.expectEqualStrings(try std.fmt.bufPrint(&eb, " Did you mean {s}/ph/bench/2026-10-19/runs/run-1/bb/x.js?", .{d}), out.items());
    // repeated folders (the omp loop)
    out.reset();
    _ = pathHint(&out, try std.fmt.bufPrint(&pb, "{s}/ph/app/app/app/app.html", .{d}));
    try t.expectEqualStrings(try std.fmt.bufPrint(&eb, " Did you mean {s}/ph/app/app.html?", .{d}), out.items());
    // nothing found below: names that start like the missing one
    out.reset();
    _ = pathHint(&out, try std.fmt.bufPrint(&pb, "{s}/ph/bench/bonsai-c/y.js", .{d}));
    try t.expect(std.mem.indexOf(u8, out.items(), "Close names in ") != null and std.mem.indexOf(u8, out.items(), "bonsai-a") != null and std.mem.indexOf(u8, out.items(), "bonsai-b") != null);
    // read's error, and a command's "No such file or directory" line
    out.reset();
    _ = try run("read", try std.fmt.bufPrint(&cb, "{{\"path\":\"{s}/ph/app/app/app.html\"}}", .{d}), &out);
    try t.expect(std.mem.endsWith(u8, out.items(), try std.fmt.bufPrint(&eb, "no such file or directory Did you mean {s}/ph/app/app.html?", .{d})));
    out.reset();
    _ = try run("bash", try std.fmt.bufPrint(&cb, "{{\"command\":\"cat {s}/ph/bench/run-1/bb/x.js\"}}", .{d}), &out);
    try t.expect(std.mem.endsWith(u8, out.items(), try std.fmt.bufPrint(&eb, "[{s}/ph/bench/run-1/bb/x.js does not exist. Did you mean {s}/ph/bench/2026-10-19/runs/run-1/bb/x.js?]", .{ d, d })));
}

test "undo's writes: a missing file and its folders get the permissions they had, one that is there none it had not" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var out = Buf.init(1 << 20);
    defer out.free();
    for ([_]struct { name: []const u8, there: ?linux.mode_t = null, was: ?undo.Was, mode: u32, folder: u32 }{
        .{ .name = "w1", .was = .{ .file = 0o600, .folders = 0o700 }, .mode = 0o600, .folder = 0o700 },
        .{ .name = "w2", .was = .{ .file = 0o400, .folders = 0o500 }, .mode = 0o400, .folder = 0o700 },
        .{ .name = "w3", .was = null, .mode = 0o644, .folder = 0o755 },
        .{ .name = "w4", .there = 0o644, .was = .{ .file = 0o600, .folders = 0o700 }, .mode = 0o600, .folder = 0o755 },
        .{ .name = "w6", .was = .{ .file = 0o664, .folders = 0o755 }, .mode = 0o664, .folder = 0o755 },
        .{ .name = "w7", .was = .{ .file = 0o4755, .folders = 0o755 }, .mode = 0o4755, .folder = 0o755 },
        .{ .name = "w8", .there = 0o644, .was = .{ .file = 0o2755, .folders = 0o755 }, .mode = 0o2755 & ~@as(u32, 0o022), .folder = 0o755 },
        .{ .name = "w5", .there = 0o600, .was = .{ .file = 0o644, .folders = 0o755 }, .mode = 0o600, .folder = 0o755 },
    }) |c| {
        var pb: [200]u8 = undefined;
        var zb: [200]u8 = undefined;
        const f = try std.fmt.bufPrint(&pb, "{s}/{s}/in/key", .{ d, c.name });
        if (c.there) |m| {
            try t.expect(write(f, &.{"other"}, &out));
            try t.expectEqual(.SUCCESS, linux.errno(linux.chmod(sys.z(&zb, f), m)));
        }
        out.reset();
        try t.expect(writeAs(f, &.{"secret"}, c.was, &out));
        try t.expectEqualStrings(if (c.was != null and c.was.?.file != c.mode) "its permissions are 600 now, not 644" else "", out.items());
        var rb: [16]u8 = undefined;
        try t.expectEqualStrings("secret", try sys.readFile(f, &rb));
        for ([_][]const u8{ f, f[0 .. f.len - 4], f[0 .. f.len - 7] }, [_]u32{ c.mode, c.folder, c.folder }) |p, want| {
            var st: linux.Statx = undefined;
            try t.expectEqual(.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, p), 0, .{ .MODE = true }, &st)));
            try t.expectEqual(want, st.mode & 0o7777);
        }
    }
}

test "undo gives back owner, group and setuid of a written file, and without the right to it no setuid and no group's permissions" {
    if (linux.geteuid() != 0) {
        var db: [64]u8 = undefined;
        const d = tmpdir(&db);
        var out = Buf.init(1 << 16);
        defer out.free();
        var pb: [200]u8 = undefined;
        const f = try std.fmt.bufPrintZ(&pb, "{s}/not-mine", .{d});
        try t.expect(writeAs(f, &.{"x"}, .{ .file = 0o6750, .folders = 0o755, .uid = 0, .gid = 0 }, &out));
        var st: linux.Statx = undefined;
        _ = linux.statx(linux.AT.FDCWD, f, 0, .{ .MODE = true }, &st);
        try t.expectEqual(@as(u32, 0o700), st.mode & 0o7777);
        var wb: [200]u8 = undefined;
        try t.expectEqualStrings(try std.fmt.bufPrint(&wb, "its owner and group are {d}:{d} now, not 0:0; its permissions are 700 now, not 6750", .{ linux.geteuid(), linux.getegid() }), out.items());
        return;
    }
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var out = Buf.init(1 << 16);
    defer out.free();
    var pb: [200]u8 = undefined;
    const f = try std.fmt.bufPrintZ(&pb, "{s}/theirs", .{d});
    try t.expect(write(f, &.{"one"}, &out));
    const may_give = linux.errno(linux.chown(f, 1234, 1235)) == .SUCCESS;
    _ = linux.unlink(f);
    const said = if (may_give) "" else "its owner and group are 0:0 now, not 1234:1235; its permissions are 755 now, not 6755";
    const left = if (may_give) [3]u32{ 0o6755, 1234, 1235 } else [3]u32{ 0o755, 0, 0 };
    for ([_]bool{ true, false }) |there| {
        try t.expect(write(f, &.{"one"}, &out));
        if (!there) _ = linux.unlink(f);
        out.reset();
        try t.expect(writeAs(f, &.{"x"}, .{ .file = 0o6755, .folders = 0o755, .uid = 1234, .gid = 1235 }, &out));
        try t.expectEqualStrings(said, out.items());
        var st: linux.Statx = undefined;
        _ = linux.statx(linux.AT.FDCWD, f, 0, .{ .MODE = true, .UID = true, .GID = true }, &st);
        try t.expectEqual(left, [3]u32{ st.mode & 0o7777, st.uid, st.gid });
    }
}

test "undo's writes go through no link" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var out = Buf.init(1 << 20);
    defer out.free();
    var cb: [400]u8 = undefined;
    undo.shTest(try std.fmt.bufPrintZ(&cb, "mkdir -p {s}/wl/real && ln -s real {s}/wl/to && ln -s real/x {s}/wl/x", .{ d, d, d }));
    for ([_][]const u8{ "wl/to/x", "wl/to/new/x", "wl/x" }) |name| {
        var pb: [200]u8 = undefined;
        try t.expect(!writeAs(try std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, name }), &.{"secret"}, .{ .file = 0o600, .folders = 0o700 }, &out));
    }
    var pb: [200]u8 = undefined;
    for ([_][]const u8{ "wl/real/x", "wl/real/new" }) |name| try t.expect(!sys.exists(try std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, name })));
}

test "a write or an edit that is refused or fails leaves nothing to undo" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var out = Buf.init(1 << 20);
    defer out.free();
    var cb: [600]u8 = undefined;
    undo.shTest(try std.fmt.bufPrintZ(&cb, "mkdir -p {s}/no/folder && cd {s}/no && printf mine >text && ln -s nowhere dead", .{ d, d }));
    var pb: [200]u8 = undefined;
    _ = linux.mknodat(linux.AT.FDCWD, try std.fmt.bufPrintZ(&pb, "{s}/no/sock", .{d}), linux.S.IFSOCK | 0o600, 0);
    const was = undo.newest();
    undo.newTurn();
    for ([_][]const u8{ "sock", "folder", "dead", "text/x", "n" ** 256 }) |name| {
        try t.expect(!(try run("write", try std.fmt.bufPrint(&cb, "{{\"path\":\"{s}/no/{s}\",\"content\":\"x\"}}", .{ d, name }), &out)).ok);
        try t.expectEqual(was, undo.newest());
    }
    for ([_][]const u8{ "", ",\"replace_all\":true" }) |all| {
        try t.expect(!(try run("edit", try std.fmt.bufPrint(&cb, "{{\"path\":\"{s}/no/text\",\"old_string\":\"yours\",\"new_string\":\"x\"{s}}}", .{ d, all }), &out)).ok);
        try t.expectEqual(was, undo.newest());
    }
    var before: linux.Sigaction = undefined;
    _ = linux.sigaction(.XFSZ, &sys.no_op, &before);
    var limit: linux.rlimit = undefined;
    _ = linux.getrlimit(.FSIZE, &limit);
    const room = limit.cur;
    limit.cur = 0;
    _ = linux.setrlimit(.FSIZE, &limit);
    const full = try run("write", try std.fmt.bufPrint(&cb, "{{\"path\":\"{s}/no/new/in/x\",\"content\":\"x\"}}", .{d}), &out);
    limit.cur = room;
    _ = linux.setrlimit(.FSIZE, &limit);
    _ = linux.sigaction(.XFSZ, &before, null);
    try t.expect(!full.ok and !sys.exists(try std.fmt.bufPrint(&pb, "{s}/no/new", .{d})));
    try t.expectEqual(was, undo.newest());
    try t.expect((try run("write", try std.fmt.bufPrint(&cb, "{{\"path\":\"{s}/no/text\",\"content\":\"x\"}}", .{d}), &out)).ok);
    try t.expectEqual(undo.current(), undo.newest());
}

test "under -p the text that a write replaces is not kept in memory, and a write that fails takes the folders it made away" {
    const was = ui.oneshot;
    defer ui.oneshot = was;
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [200]u8 = undefined;
    const old = try std.fmt.bufPrint(&pb, "{s}/big", .{d});
    var out = Buf.init(4 << 20);
    defer out.free();
    @memset(out.extend(1 << 20), 'x');
    try t.expect(write(old, &.{out.items()}, &out));
    undo.newTurn();
    const start = undo.mark();
    ui.oneshot = false;
    undo.forget(save(old).from);
    try t.expectEqual(start, undo.mark());
    try t.expect(save(old).whole and undo.mark() > start + (1 << 20));
    undo.forget(start);
    ui.oneshot = true;
    try t.expect(save(old).whole);
    try t.expectEqual(start, undo.mark());
    var nb: [200]u8 = undefined;
    const new = try std.fmt.bufPrint(&nb, "{s}/made/in/x", .{d});
    const saved = save(new);
    try t.expect(mkdirs(new, 0o755));
    try t.expect(!saved.done(new, false));
    try t.expect(!sys.exists(try std.fmt.bufPrint(&nb, "{s}/made", .{d})));
}

test "edit and read on a CRLF file" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/crlf.py", .{d});
    var out = Buf.init(1 << 20);
    try t.expect(write(f, &.{"def f():\r\n    return 1\r\n"}, &out));
    out.reset();
    try t.expect(edit(f, "def f():\n    return 1", "def f():\n    return 2", &out));
    out.reset();
    try t.expect(try read(f, 1, 10, &out, true));
    try t.expectEqualStrings("1→def f():\n    return 2\n", out.items());
    var fb: [64]u8 = undefined;
    try t.expectEqualStrings("def f():\r\n    return 2\r\n", try sys.readFile(f, &fb));
    // one line found as sent, new text of two lines: they end in \r\n like the rest
    out.reset();
    try t.expect(edit(f, "    return 2", "    x = 2\n    return x", &out));
    try t.expectEqualStrings("def f():\r\n    x = 2\r\n    return x\r\n", try sys.readFile(f, &fb));
    out.reset();
    try t.expect(replaceAll(f, "x", "y\n#", &out));
    try t.expectEqualStrings("def f():\r\n    y\r\n# = 2\r\n    return y\r\n#\r\n", try sys.readFile(f, &fb));
    // both endings in one file: the new text takes the ending of the line the old text is on
    var gb: [128]u8 = undefined;
    const g = try std.fmt.bufPrint(&gb, "{s}/mixed.txt", .{d});
    try t.expect(write(g, &.{"a\r\nb\nc\r\n"}, &out));
    try t.expect(edit(g, "b", "b1\nb2", &out));
    try t.expect(edit(g, "c", "c1\nc2", &out));
    try t.expectEqualStrings("a\r\nb1\nb2\nc1\r\nc2\r\n", try sys.readFile(g, &fb));
}

test "write, read, edit" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/sub/a.txt", .{d});
    var out = Buf.init(1 << 20);
    try t.expect(write(f, &.{"one\ntwo\ntwo\nthree\n"}, &out));
    out.reset();
    try t.expect(try read(f, 2, 2, &out, true));
    try t.expectEqualStrings("2→two\ntwo\n[lines 2-3 of 4; use offset=4 to continue]", out.items());
    out.reset();
    try t.expect(!edit(f, "two", "2", &out));
    try t.expect(std.mem.indexOf(u8, out.items(), "matches 2 places") != null);
    out.reset();
    try t.expect(!edit(f, "four", "4", &out));
    out.reset();
    try t.expect(edit(f, "two\nthree", "3", &out));
    out.reset();
    try t.expect(try read(f, 1, 2000, &out, true));
    try t.expectEqualStrings("1→one\ntwo\n3\n", out.items());
    out.reset();
    try t.expect(!try read("/nonexistent/x", 1, 10, &out, true));
    try t.expectEqualStrings("read /nonexistent/x: no such file or directory", out.items());
}

test "read without a limit stops at 16 KB of a large file; an explicit limit does not" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/big.json", .{d});
    var content = Buf.init(1 << 20);
    for (1..2001) |i| content.print("  \"key_{d:0>4}\": \"value\",\n", .{i}); // 23 bytes a line, 46000 in all
    var out = Buf.init(1 << 20);
    try t.expect(write(f, &.{content.items()}, &out));
    out.reset();
    try t.expect(try read(f, 1, null, &out, true));
    try t.expectEqual(16348 + 98, out.len); // 16 KB of lines and the closing line
    try t.expect(std.mem.startsWith(u8, out.items(), "1→  \"key_0001\": \"value\",\n"));
    try t.expect(std.mem.endsWith(u8, out.items(), "  \"key_0693\": \"value\",\n[lines 1-693 of 2000 (46000 bytes); grep for what you need, or read on with offset=694 limit=2000]"));
    out.reset();
    try t.expect(try read(f, 1, 1500, &out, true));
    try t.expect(std.mem.endsWith(u8, out.items(), "  \"key_1500\": \"value\",\n[lines 1-1500 of 2000; use offset=1501 to continue]"));
    out.reset();
    try t.expect(try read(f, 1990, 2000, &out, true));
    try t.expect(std.mem.endsWith(u8, out.items(), "2000→  \"key_2000\": \"value\",\n"));
}

test "read without a limit: a line that does not fit ends what is shown, no gap" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/gap.json", .{d});
    var content = Buf.init(1 << 20);
    for (1..631) |i| content.print("  \"key_{d:0>4}\": \"value\",\n", .{i}); // 630 lines, 14490 bytes
    for (0..1800) |_| content.byte('x'); // line 631 does not fit in what is left of 16 KB
    content.byte('\n');
    for (632..682) |i| content.print("  \"key_{d:0>4}\": \"value\",\n", .{i}); // short lines that would fit
    var out = Buf.init(1 << 20);
    try t.expect(write(f, &.{content.items()}, &out));
    out.reset();
    try t.expect(try read(f, 1, null, &out, true));
    try t.expect(std.mem.endsWith(u8, out.items(), "  \"key_0630\": \"value\",\n[lines 1-630 of 681 (17441 bytes); grep for what you need, or read on with offset=631 limit=2000]"));
    try t.expect(std.mem.indexOf(u8, out.items(), "key_0632") == null);
    out.reset();
    try t.expect(try read(f, 631, 1, &out, true));
    try t.expect(std.mem.startsWith(u8, out.items(), "631→xxx"));
}

test "read: a key cut in two at a long line's cut goes with the cut" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/long.txt", .{d});
    const key = "gh" ++ "p_" ++ "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5A";
    var out = Buf.init(1 << 20);
    defer out.free();
    try t.expect(write(f, &.{" " ** 1990 ++ key ++ " tail\n"}, &out)); // the cut at 2000 is 10 bytes into the key
    out.reset();
    try t.expect(try read(f, 1, 1, &out, true));
    try t.expect(std.mem.startsWith(u8, out.items(), "1→" ++ " " ** 1990 ++ "…\n"));
}

test "read: no line of a private key, wherever it starts or stops; the numbers stay right" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/key.txt", .{d});
    const line = "MIIEowIBAAKCAQEAq7Bz/9f+aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5AbC7d\n";
    var out = Buf.init(1 << 20);
    defer out.free();
    for ([_][]const u8{ "", "    " }) |indent| {
        // lines 1 and 2, the key in 3 to 42, then 43 and 44
        var file = Buf.init(1 << 16);
        defer file.free();
        file.print("one\ntwo\n{s}-----BEGIN RSA " ++ "PRIVATE KEY-----\n", .{indent});
        for (0..37) |_| file.print("{s}{s}", .{ indent, line });
        file.print("{s}5rS7tU9v==\n{s}-----END RSA " ++ "PRIVATE KEY-----\nlast\nend\n", .{ indent, indent });
        out.reset();
        try t.expect(write(f, &.{file.items()}, &out));
        for (1..45) |offset| for ([_]?usize{ null, 1, 2, 9, 30 }) |limit| {
            out.reset();
            try t.expect(try read(f, offset, limit, &out, false));
            out.len = redact.scan(out.items()).len;
            const o = out.items();
            try t.expect(std.mem.indexOf(u8, o, line[0..12]) == null and std.mem.indexOf(u8, o, "5rS7tU9v") == null and std.mem.indexOf(u8, o, "KEY--") == null);
            const last = @min(44, offset + (limit orelse 2000) - 1);
            try t.expectEqual(offset <= 42 and last >= 3, std.mem.indexOf(u8, o, redact.marker) != null);
            if (offset <= 42 and last >= 43) try t.expect(std.mem.indexOf(u8, o, redact.marker ++ "\n43→last\n") != null);
            var rb: [64]u8 = undefined;
            if (last < 44) try t.expect(std.mem.indexOf(u8, o, try std.fmt.bufPrint(&rb, "[lines {d}-{d} of 44;", .{ offset, last })) != null);
        };
        out.reset();
        try t.expect(try read(f, 1, null, &out, false));
        out.len = redact.scan(out.items()).len;
        var wb: [128]u8 = undefined;
        try t.expectEqualStrings(try std.fmt.bufPrint(&wb, "1→one\ntwo\n{s}[REDACTED]\n43→last\nend\n", .{indent}), out.items());
        // edit's messages quote the file: the line where old_string stops matching, and those around a change
        out.reset();
        try t.expect(!editIn(f, file.items(), &.{.{ .old = "-----BEGIN RSA " ++ "PRIVATE KEY-----\n[REDACTED]", .new = "" }}, false, &out));
        try t.expect(std.mem.indexOf(u8, out.items(), line[0..12]) == null);
        out.reset();
        const at = std.mem.lastIndexOf(u8, file.items(), "5rS7").?;
        showChanged(file.items(), &.{.{ .at = at, .len = 3 }}, &out);
        try t.expect(std.mem.indexOf(u8, out.items(), line[0..12]) == null and std.mem.indexOf(u8, out.items(), "5rS7tU9v") == null);
    }
    // text on the key's own lines stays
    var same = Buf.init(1 << 12);
    defer same.free();
    same.print("a: \"-----BEGIN RSA " ++ "PRIVATE KEY-----\n{s}-----END RSA " ++ "PRIVATE KEY-----\", b: 1\nend\n", .{line});
    try t.expect(write(f, &.{same.items()}, &out));
    out.reset();
    try t.expect(try read(f, 1, null, &out, false));
    out.len = redact.scan(out.items()).len;
    try t.expectEqualStrings("1→a: \"[REDACTED]\", b: 1\n4→end\n", out.items());
    // more than one read shows without a limit; AWL_REDACT=off shows the lines as they are
    var big = Buf.init(1 << 16);
    defer big.free();
    big.add("-----BEGIN RSA " ++ "PRIVATE KEY-----\n");
    for (0..400) |_| big.add(line);
    try t.expect(write(f, &.{big.items()}, &out));
    out.reset();
    try t.expect(try read(f, 200, null, &out, false));
    out.len = redact.scan(out.items()).len;
    try t.expectEqualStrings("200→[REDACTED]\n", out.items());
    redact.on = false;
    defer redact.on = true;
    out.reset();
    try t.expect(try read(f, 200, 1, &out, false));
    try t.expect(std.mem.startsWith(u8, out.items(), "200→" ++ line));
}

test "write: the file keeps its mode whatever the umask, and a pipe, a socket and what is no path are not written" {
    var b: [64]u8 = undefined;
    const p = try std.fmt.bufPrintZ(&b, "/tmp/awl-keeps-{d}", .{linux.getpid()});
    defer _ = linux.unlink(p);
    var out = Buf.init(1 << 16);
    defer out.free();
    try t.expect(write(p, &.{"one"}, &out));
    var st: linux.Statx = undefined;
    const before = linux.syscall1(.umask, 0o077);
    defer _ = linux.syscall1(.umask, before);
    for ([_]linux.mode_t{ 0o664, 0o777, 0o600, 0o2775, 0o4755 }) |perm| {
        _ = linux.chmod(p, perm);
        try t.expect(write(p, &.{"two"}, &out));
        _ = linux.statx(linux.AT.FDCWD, p, 0, .{ .MODE = true }, &st);
        try t.expectEqual(perm, st.mode & 0o7777);
    }
    for ([_]u32{ linux.S.IFSOCK, linux.S.IFIFO }) |kind| {
        _ = linux.unlink(p);
        _ = linux.mknodat(linux.AT.FDCWD, p, kind | 0o600, 0);
        out.reset();
        try t.expect(!write(p, &.{"three"}, &out));
        try t.expect(std.mem.indexOf(u8, out.items(), "is not a regular file") != null);
        try t.expect(!writeAs(p, &.{"as it was"}, .{ .file = 0o640, .folders = 0o755 }, &out));
        _ = linux.statx(linux.AT.FDCWD, p, 0, .{ .TYPE = true, .MODE = true }, &st);
        try t.expectEqual(kind, st.mode & linux.S.IFMT);
    }
    out.reset();
    try t.expect(cannotBePath("AGENTS.md\x00", &out) and cannotBePath("a/" ** 2048, &out));
    try t.expect(!cannotBePath("a b.txt", &out) and !cannotBePath("a/" ** 2047, &out));
}

test "edit: a file that another program cuts short meanwhile ends the call, not awl, and no zeros are written" {
    var b: [4096]u8 = undefined;
    const p = try std.fmt.bufPrint(&b, "/tmp/awl-cut-{d}.txt", .{linux.getpid()});
    var zb: [64]u8 = undefined;
    defer _ = linux.unlink(sys.z(&zb, p));
    var out = Buf.init(1 << 20);
    defer out.free();
    const page = std.heap.pageSize();
    var text = Buf.init(3 * page);
    defer text.free();
    @memset(text.extend(3 * page), 'a');
    try std.testing.expect(write(p, &.{text.items()}, &out));
    const m = try mapFile(p);
    defer m.deinit();
    const fd = try sys.open(p, .{ .ACCMODE = .WRONLY }, 0);
    _ = linux.ftruncate(fd, @intCast(page));
    sys.close(fd);
    try std.testing.expect(!mapped.cut);
    out.reset();
    try std.testing.expect(!editIn(p, m.bytes, &.{.{ .old = "a\x00", .new = "b" }}, false, &out));
    try std.testing.expect(std.mem.indexOf(u8, out.items(), "got shorter while awl read it") != null);
    const left = try mapFile(p);
    defer left.deinit();
    try std.testing.expectEqualStrings(text.items()[0..page], left.bytes);
    const again = try sys.open(p, .{ .ACCMODE = .WRONLY }, 0);
    _ = linux.ftruncate(again, 10);
    sys.close(again);
    out.reset();
    try std.testing.expect(!editIn(p, left.bytes, &.{.{ .old = "aaaaaaaaaa\x00", .new = "b" }}, false, &out));
    try std.testing.expect(std.mem.startsWith(u8, out.items(), p) and std.mem.indexOf(u8, out.items(), "got shorter while awl read it") != null);
}

test "edit: a file cut short is said of that file alone, not of an empty one after it" {
    var b: [2][64]u8 = undefined;
    const cut = try std.fmt.bufPrint(&b[0], "/tmp/awl-cut-a-{d}.txt", .{linux.getpid()});
    const empty = try std.fmt.bufPrint(&b[1], "/tmp/awl-cut-b-{d}.txt", .{linux.getpid()});
    var zb: [2][64]u8 = undefined;
    defer for ([_][]const u8{ cut, empty }, &zb) |p, *z| {
        _ = linux.unlink(sys.z(z, p));
    };
    var out = Buf.init(1 << 20);
    defer out.free();
    try std.testing.expect(write(cut, &.{"some text"}, &out) and write(empty, &.{""}, &out));
    const m = try mapFile(cut);
    const fd = try sys.open(cut, .{ .ACCMODE = .WRONLY }, 0);
    _ = linux.ftruncate(fd, 1);
    sys.close(fd);
    try std.testing.expect(mapped.shorter());
    m.deinit();
    out.reset();
    try std.testing.expect(!edit(empty, "a", "b", &out));
    try std.testing.expect(std.mem.indexOf(u8, out.items(), "got shorter") == null and std.mem.indexOf(u8, out.items(), "not found") != null);
}

test "edit: several changes in one call, all or nothing" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/multi.txt", .{d});
    var out = Buf.init(1 << 20);
    var fb: [256]u8 = undefined;
    try t.expect(write(f, &.{"a = 1\nb = 2\nc = 3\nd = 4\n"}, &out));
    // matched against the original text, applied in file order whatever the list order
    out.reset();
    try t.expect(editFile(f, &.{ .{ .old = "d = 4", .new = "d = 40" }, .{ .old = "a = 1", .new = "a = 10\na2 = 11" } }, &out));
    try t.expect(std.mem.startsWith(u8, out.items(), "edited /tmp/awl-test-"));
    try t.expect(std.mem.endsWith(u8, out.items(), ": 2 changes at lines 1, 4 (-2 +3 lines):\n1→a = 10\na2 = 11\nb = 2\n4→c = 3\nd = 40\n"));
    try t.expectEqualStrings("a = 10\na2 = 11\nb = 2\nc = 3\nd = 40\n", try sys.readFile(f, &fb));
    // one missing old_string: nothing is written
    out.reset();
    try t.expect(!editFile(f, &.{ .{ .old = "b = 2", .new = "B" }, .{ .old = "zzzzzzzz", .new = "Z" } }, &out));
    try t.expect(std.mem.startsWith(u8, out.items(), "edit 2 of 2: old_string not found in "));
    try t.expect(std.mem.endsWith(u8, out.items(), "No changes were made."));
    try t.expectEqualStrings("a = 10\na2 = 11\nb = 2\nc = 3\nd = 40\n", try sys.readFile(f, &fb));
    // overlapping old_strings are refused
    out.reset();
    try t.expect(!editFile(f, &.{ .{ .old = "b = 2\nc", .new = "x" }, .{ .old = "c = 3", .new = "y" } }, &out));
    try t.expect(std.mem.startsWith(u8, out.items(), "edits 1 and 2 overlap in "));
    // ambiguous old_string names the edit
    out.reset();
    try t.expect(!editFile(f, &.{ .{ .old = "c = 3", .new = "C" }, .{ .old = " = ", .new = "=" } }, &out));
    var want: [400]u8 = undefined;
    try t.expectEqualStrings(try std.fmt.bufPrint(&want, "edit 2 of 2: old_string matches 5 places in {s}, on lines 1, 2, 3, 4, 5. Add surrounding lines to make it unique, or change them all with replace_all: true in a call of its own. No changes were made.", .{f}), out.items());
    try t.expectEqualStrings("a = 10\na2 = 11\nb = 2\nc = 3\nd = 40\n", try sys.readFile(f, &fb));
}

test "edit: several changes on a CRLF file" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/multi_crlf.py", .{d});
    var out = Buf.init(1 << 20);
    var fb: [128]u8 = undefined;
    try t.expect(write(f, &.{"def f():\r\n    return 1\r\n\r\ndef g():\r\n    return 2\r\n"}, &out));
    out.reset();
    try t.expect(editFile(f, &.{ .{ .old = "def f():\n    return 1", .new = "def f():\n    return 10" }, .{ .old = "return 2", .new = "return 20" } }, &out));
    try t.expectEqualStrings("def f():\r\n    return 10\r\n\r\ndef g():\r\n    return 20\r\n", try sys.readFile(f, &fb));
}

test "edit tool call with an edits list" {
    ui.quiet = true;
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/call.txt", .{d});
    var out = Buf.init(1 << 20);
    var fb: [64]u8 = undefined;
    try t.expect(write(f, &.{"x\ny\n"}, &out));
    out.reset();
    var ab: [256]u8 = undefined;
    const args = try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",\"edits\":[{{\"old_string\":\"x\",\"new_string\":\"X\"}},{{\"old_string\":\"y\",\"new_string\":\"Y\"}}]}}", .{f});
    const r = try run("edit", args, &out);
    try t.expect(r.ok);
    try t.expectEqualStrings("X\nY\n", try sys.readFile(f, &fb));
    try t.expect(std.mem.endsWith(u8, out.items(), ": 2 changes at lines 1, 2 (-2 +2 lines):\n1→X\nY\n"));
}

test "edit: quotes escaped as in JSON still match once; real escapes are left alone" {
    ui.quiet = true;
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/esc.py", .{d});
    var out = Buf.init(1 << 20);
    var fb: [256]u8 = undefined;
    try t.expect(write(f, &.{"x = t[\"due\"]\ny = 'a\\'b'\n"}, &out));
    out.reset();
    var ab: [512]u8 = undefined;
    // the model sent t[\"due\"] (backslashes in the decoded string)
    const args = try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",\"old_string\":\"x = t[\\\\\\\"due\\\\\\\"]\",\"new_string\":\"x = t[\\\\\\\"when\\\\\\\"]\"}}", .{f});
    const r = try run("edit", args, &out);
    try t.expect(r.ok);
    try t.expectEqualStrings("x = t[\"when\"]\ny = 'a\\'b'\n", try sys.readFile(f, &fb));
    try t.expect(std.mem.endsWith(u8, out.items(), "new_string unescaped the same way):\n1→x = t[\"when\"]\ny = 'a\\'b'\n"));
    // a backslash that is really in the file is matched as sent, untouched
    out.reset();
    const args2 = try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",\"old_string\":\"'a\\\\'b'\",\"new_string\":\"'a\\\\'c'\"}}", .{f});
    try t.expect((try run("edit", args2, &out)).ok);
    try t.expectEqualStrings("x = t[\"when\"]\ny = 'a\\'c'\n", try sys.readFile(f, &fb));
}

test "bad tool arguments say what is wrong" {
    ui.quiet = true;
    var out = Buf.init(1 << 16);
    _ = try run("edit", "{\"old_string\":\"a\",\"new_string\":\"b\"}", &out);
    const takes = ". edit takes path (required), old_string, new_string, replace_all, edits";
    try t.expectEqualStrings("invalid arguments for edit: missing path" ++ takes, out.items());
    out.reset();
    _ = try run("edit", "{\"path\":\"x\"}", &out);
    try t.expectEqualStrings("invalid arguments for edit: missing old_string + new_string (or edits)" ++ takes, out.items());
    out.reset();
    _ = try run("read", "{\"pth\":\"x\",\"limit\":5,\"opts\":{\"a\":1}}", &out);
    try t.expectEqualStrings("invalid arguments for read: missing path. read takes path (required), offset, limit; this call also had pth, opts", out.items());
    out.reset();
    _ = try run("bash", "{\"command\":\"true\",\"timeout\":\"soon\"}", &out);
    try t.expectEqualStrings("invalid arguments for bash: a field has the wrong type. bash takes command (required), timeout, background, network", out.items());
    out.reset();
    _ = try run("write", "{\"path\":\"x\",\"content\":\"abc", &out);
    try t.expectEqualStrings("invalid arguments for write: not valid JSON (was the call cut off?)", out.items());
    out.reset();
    _ = try run("write", "{}", &out);
    try t.expectEqualStrings("invalid arguments for write: missing path, content. write takes path (required), content (required)", out.items());
}

test "argOf: awl's own name for an argument first, then every other name in the table" {
    var jb: [128]u8 = undefined;
    var out: [16]u8 = undefined;
    for (arg_aliases) |al| {
        const other = try std.fmt.bufPrint(&jb, "{{\"{s}\":\"x\"}}", .{al[0]});
        try std.testing.expectEqualStrings("x", argOf(other, al[1], &out));
        try std.testing.expectEqualStrings("x", argByAlias(other, al[1], &out));
        const both = try std.fmt.bufPrint(&jb, "{{\"{s}\":\"x\",\"{s}\":\"own\"}}", .{ al[0], al[1] });
        try std.testing.expectEqualStrings("own", argOf(both, al[1], &out));
    }
    try std.testing.expectEqualStrings("", argOf("{\"other\":\"x\"}", "path", &out));
    for ([_][]const u8{ "file_path", "filePath", "absolute_path", "filename", "file" }) |k| try std.testing.expectEqualStrings("path", awlName(k).?);
}

test "other harnesses' argument names work as awl's own" {
    ui.quiet = true;
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/alias.py", .{d});
    var out = Buf.init(1 << 20);
    var ab: [512]u8 = undefined;
    try t.expect((try run("write", try std.fmt.bufPrint(&ab, "{{\"file_path\":\"{s}\",\"contents\":\"x = 1\\ny = 1\\n\"}}", .{f}), &out)).ok);
    out.reset();
    try t.expect((try run("edit", try std.fmt.bufPrint(&ab, "{{\"filePath\" : \"{s}\",\"edits\":[{{\"old_str\":\"x = 1\",\"new_str\":\"x = 2\"}},{{\"oldText\":\"y = 1\",\"newText\":\"y = 3\"}}]}}", .{f}), &out)).ok);
    out.reset();
    try t.expect((try run("read", try std.fmt.bufPrint(&ab, "{{\"absolute_path\":\"{s}\",\"start_line\":\"2\"}}", .{f}), &out)).ok);
    try t.expectEqualStrings("2→y = 3\n", out.items());
    out.reset();
    try t.expect((try run("bash", "{\"cmd\":\"echo file_path\",\"timeout_seconds\":5}", &out)).ok);
    try t.expectEqualStrings("file_path\n", out.items()); // a value is never renamed
    // awl's own name wins; the alias is then an unknown key
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    try t.expectEqualStrings("{\"path\":\"a\",\"file_path\":\"b\"}", aliased("{\"path\":\"a\",\"file_path\":\"b\"}", al));
    try t.expectEqualStrings("{\"x\":\"\\\"cmd\\\": 1\"}", aliased("{\"x\":\"\\\"cmd\\\": 1\"}", al));
    // each object on its own: one edit with awl's names does not stop the next from being renamed
    try t.expectEqualStrings("{\"path\":\"f\",\"edits\":[{\"old_string\":\"a\",\"new_string\":\"b\"},{\"old_string\":\"c\",\"new_string\":\"d\"}]}", aliased("{\"path\":\"f\",\"edits\":[{\"old_string\":\"a\",\"new_string\":\"b\"},{\"old_str\":\"c\",\"new_str\":\"d\"}]}", al));
    // two aliases of one name: the first is renamed, the second stays as it was (no key twice)
    try t.expectEqualStrings("{\"old_string\":\"a\",\"old_text\":\"b\"}", aliased("{\"oldText\":\"a\",\"old_text\":\"b\"}", al));
    try t.expectEqualStrings("{\"path\" :\"cmd\"}", aliased("{\"file\" :\"cmd\"}", al)); // the value stays
    // an invalid call: what the tool takes; advisor's schema too
    out.reset();
    var r = Result{ .ok = false };
    _ = badArgs(&out, "advisor", "{\"files\":3}", &r);
    try t.expect(std.mem.indexOf(u8, out.items(), ". advisor takes question (required), files, session") != null and std.mem.indexOf(u8, out.items(), "also had") == null);
}

test "a grep or find call (no longer tools) is pointed at bash" {
    ui.quiet = true;
    var out = Buf.init(1 << 16);
    const r = try run("grep", "{\"path\":\"config.json\",\"ignore_case\":true}", &out);
    try t.expect(!r.ok);
    try t.expectEqualStrings("unknown tool: grep. Search with bash instead: grep -rn, rg or find.", out.items());
    out.reset();
    _ = try run("find", "{\"pattern\":\"*.py\"}", &out);
    try t.expectEqualStrings("unknown tool: find. Search with bash instead: grep -rn, rg or find.", out.items());
    out.reset();
    _ = try run("nope", "{}", &out);
    try t.expectEqualStrings("unknown tool: nope. The tools are read, write, edit, bash, fetch" ++ (if (with_todo) ", todo" else "") ++ " and agent.", out.items());
}

test "the tools sent to the model are read, write, edit, bash, fetch, todo, agent; a subagent gets no agent" {
    for ([_]bool{ false, true }) |as_sub| {
        subagent = as_sub;
        defer subagent = false;
        var out = Buf.init(1 << 16);
        schema(&out);
        var names_seen = Buf.init(1 << 10);
        var it = std.mem.splitSequence(u8, out.items(), "\"name\":\"");
        _ = it.next();
        while (it.next()) |x| {
            names_seen.add(x[0..std.mem.indexOfScalar(u8, x, '"').?]);
            names_seen.byte(' ');
        }
        const base = if (with_todo) "read write edit bash fetch todo " else "read write edit bash fetch ";
        try t.expectEqualStrings(if (as_sub) base else base ++ "agent ", names_seen.items());
        // a subagent asked for one anyway: no such tool, nothing started
        if (as_sub) {
            out.reset();
            _ = try run("agent", "{\"prompt\":\"x\"}", &out);
            try t.expectEqualStrings("unknown tool: agent. The tools are read, write, edit, bash" ++ (if (with_todo) ", fetch and todo." else " and fetch."), out.items());
        }
    }
}

test "the agent tool says what a subagent may do: commands in the sandbox, reading alone without it" {
    const was = sandbox.on;
    defer sandbox.on = was;
    var out = Buf.init(1 << 16);
    defer out.free();
    for ([_]bool{ true, false }) |on| {
        sandbox.on = on;
        out.reset();
        addSchema(.agent, &out);
        try t.expectEqual(on, std.mem.indexOf(u8, out.items(), "reads and runs commands with the project read-only, and returns only its final answer, so its searching costs your context nothing. For broad searches across many files.") != null);
        try t.expectEqual(!on, std.mem.indexOf(u8, out.items(), "can only read files (commands run only in the OS sandbox, and there is none here), and returns only its final answer, so its reading costs your context nothing. For reading many files: it cannot search, so name them.") != null);
        const v = try std.json.parseFromSlice(std.json.Value, t.allocator, out.items(), .{});
        v.deinit();
    }
}

test "question and propose_plan: what cannot be put to the user is said to the model, and nobody is asked" {
    ui.quiet = true;
    interactive = true;
    defer {
        interactive = false;
        mode = .auto;
    }
    var out = Buf.init(256 << 10);
    defer out.free();
    for ([_][]const u8{
        "{\"question\":\"which?\",\"options\":[\"a\"]}",
        "{\"question\":\"which?\",\"options\":[\"a\",\"b\",\"c\",\"d\",\"e\"]}",
        "{\"question\":\"which?\",\"options\":[\"a\",\" \"]}",
        "{\"question\":\"\",\"options\":[\"a\",\"b\"]}",
    }) |args| {
        out.reset();
        verdict = .{};
        try t.expect(!(try run("question", args, &out)).ok);
        try t.expect(verdict.status == .invalid and std.mem.startsWith(u8, out.items(), "not asked: a question takes"));
    }
    out.reset();
    verdict = .{};
    try t.expect(!(try run("question", "{\"question\":\"which?\",\"options\":[\"a\",\"b\"]}", &out)).ok);
    try t.expect(verdict.by == .no_terminal and std.mem.startsWith(u8, out.items(), "not asked: there is no terminal"));
    mode = .plan;
    var long = Buf.init(64 << 10);
    defer long.free();
    long.add("{\"plan\":\"");
    for (0..propose.max_bytes + 1) |_| long.byte('x');
    long.add("\"}");
    for ([_][]const u8{ "{\"plan\":\" \\n\"}", long.items() }, [_][]const u8{ "is empty", "is over 32 KB" }) |args, says| {
        out.reset();
        verdict = .{};
        try t.expect(!(try run("propose_plan", args, &out)).ok);
        try t.expect(verdict.status == .invalid and std.mem.indexOf(u8, out.items(), says) != null);
    }
}

test "every tool on offer is one isTool knows, the unknown tool's text lists and refused arguments describe" {
    const model, const path, const gcp = .{ advisor.model, agy.path, quota.gcp };
    defer {
        advisor.model, agy.path, quota.gcp = .{ model, path, gcp };
        subagent, interactive = .{ false, false };
    }
    interactive = true;
    advisor.model, agy.path, quota.gcp = .{ "m", "/bin/agy", .{ .project = "p" } };
    for ([_]bool{ false, true }) |as_sub| {
        subagent = as_sub;
        var out = Buf.init(1 << 16);
        defer out.free();
        schema(&out);
        var list = Buf.init(1 << 10);
        defer list.free();
        _ = try run("nope", "{}", &list);
        var it = std.mem.splitSequence(u8, out.items(), "{\"name\":\"");
        _ = it.next();
        var n: usize = 0;
        while (it.next()) |x| : (n += 1) {
            const name = x[0..std.mem.indexOfScalar(u8, x, '"').?];
            errdefer std.debug.print("tool {s}, subagent {}: {s}\n", .{ name, as_sub, list.items() });
            try t.expect(isTool(name));
            var words = std.mem.tokenizeAny(u8, list.items(), " ,.");
            while (words.next()) |w| {
                if (std.mem.eql(u8, w, name)) break;
            } else return error.NotListed;
            var bad = Buf.init(1 << 12);
            defer bad.free();
            _ = try run(name, "[]", &bad);
            var tb: [32]u8 = undefined;
            try t.expect(std.mem.indexOf(u8, bad.items(), try std.fmt.bufPrint(&tb, ". {s} takes ", .{name})) != null);
        }
        try t.expectEqual(@as(usize, if (as_sub) 5 else 11) + @intFromBool(with_todo), n);
    }
}

test "read marks the first line and every 10th line" {
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/n.txt", .{d});
    var out = Buf.init(1 << 20);
    try t.expect(write(f, &.{"a\nb\nc\nd\ne\nf\ng\nh\ni\nj\nk\nl\n"}, &out));
    out.reset();
    try t.expect(try read(f, 8, 4, &out, true));
    try t.expectEqualStrings("8→h\ni\n10→j\nk\n[lines 8-11 of 12; use offset=12 to continue]", out.items());
}

test "edit replace_all" {
    ui.quiet = true;
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/ra.txt", .{d});
    var out = Buf.init(1 << 20);
    var fb: [128]u8 = undefined;
    try t.expect(write(f, &.{"foo(1); foo(2);\nbar(foo);\n"}, &out));
    var ab: [256]u8 = undefined;
    out.reset();
    const r = try run("edit", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",\"old_string\":\"foo\",\"new_string\":\"baz\",\"replace_all\":true}}", .{f}), &out);
    try t.expect(r.ok);
    try t.expect(std.mem.startsWith(u8, out.items(), "replaced 3 occurrences in "));
    try t.expect(std.mem.endsWith(u8, out.items(), "ra.txt:\n1→baz(1); baz(2);\nbar(baz);\n"));
    try t.expectEqualStrings("baz(1); baz(2);\nbar(baz);\n", try sys.readFile(f, &fb));
    out.reset(); // more than three: the first three are shown
    try t.expect(write(f, &.{"q\n\n\nq\n\n\nq\n\n\nq\n\n\nq\n"}, &out));
    out.reset();
    try t.expect((try run("edit", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",\"old_string\":\"q\",\"new_string\":\"Q\",\"replace_all\":true}}", .{f}), &out)).ok);
    try t.expect(std.mem.indexOf(u8, out.items(), "replaced 5 occurrences in ") != null and std.mem.indexOf(u8, out.items(), " (the first 3 shown):\n1→Q\n\n3→\nQ\n\n6→\nQ\n\n") != null);
    var want: [400]u8 = undefined;
    for ([_][3][]const u8{
        .{ "x\nq q\nq\n", "3 places", "lines 2, 3" },
        .{ "x\nq q\n", "2 places", "line 2" },
        .{ "q\n" ** 8, "8 places", "lines 1, 2, 3, 4, 5 and 3 more" },
    }) |c| {
        out.reset();
        try t.expect(write(f, &.{c[0]}, &out));
        out.reset();
        try t.expect(!(try run("edit", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",\"old_string\":\"q\",\"new_string\":\"Q\"}}", .{f}), &out)).ok);
        try t.expectEqualStrings(try std.fmt.bufPrint(&want, "old_string matches {s} in {s}, on {s}. Add surrounding lines to make it unique, or change them all with replace_all: true.", .{ c[1], f, c[2] }), out.items());
    }
    for ([_][3][]const u8{
        .{ "a\n\n\n\n\nb\n\nc", "\n\n", "3 places in f, on lines 1, 3, 6" },
        .{ "x\n        y\n", "    ", "2 places in f, on line 2" },
        .{ "x\naaa", "aa", "2 places in f, on line 2" },
    }) |c| {
        out.reset();
        sayPlaces(c[0], c[1], "f", &out);
        try t.expectEqualStrings(c[2], out.items()["old_string matches ".len..]);
    }
    out.reset();
    try t.expect(write(f, &.{"q\nq\nz\n"}, &out));
    const q = "{\"old_string\":\"q\",\"new_string\":\"Q\"";
    const z = "{\"old_string\":\"z\",\"new_string\":\"Z\"}";
    for ([_][2][]const u8{ .{ "\"replace_all\":true,", q ++ "}," ++ z }, .{ "", q ++ ",\"replace_all\":true}," ++ z }, .{ "\"replaceAll\":true,", z ++ "," ++ z } }) |c| {
        out.reset();
        try t.expect(!(try run("edit", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",{s}\"edits\":[{s}]}}", .{ f, c[0], c[1] }), &out)).ok);
        try t.expectEqualStrings("replace_all takes one old_string per call, and this call has 2. No changes were made. Send each old_string to replace everywhere in a call of its own.", out.items());
        try t.expectEqualStrings("q\nq\nz\n", try sys.readFile(f, &fb));
    }
    for ([_][]const u8{ "null", "false", "\"false\"" }) |no| {
        out.reset();
        try t.expect(write(f, &.{"q\nz\n"}, &out));
        try t.expect((try run("edit", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",\"edits\":[{s},\"replace_all\":{s}}},{s}]}}", .{ f, q, no, z }), &out)).ok);
        try t.expectEqualStrings("Q\nZ\n", try sys.readFile(f, &fb));
    }
    for ([_][]const u8{ "0", "\"False\"", "[]" }) |odd| {
        out.reset();
        try t.expect(write(f, &.{"q\nq\n"}, &out));
        out.reset();
        try t.expect(!(try run("edit", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",\"edits\":[{s},\"replace_all\":{s}}}]}}", .{ f, q, odd }), &out)).ok);
        try t.expect(std.mem.startsWith(u8, out.items(), "invalid arguments for edit: a field has the wrong type"));
        try t.expectEqualStrings("q\nq\n", try sys.readFile(f, &fb));
    }
    out.reset();
    try t.expect(write(f, &.{"q\nq\nz\n"}, &out));
    try t.expect((try run("edit", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",\"edits\":[{s},\"replace_all\":true}}]}}", .{ f, q }), &out)).ok);
    try t.expectEqualStrings("Q\nQ\nz\n", try sys.readFile(f, &fb));
}

test "an edit's result shows the changed lines as the file now reads" {
    var out = Buf.init(1 << 20);
    var text = Buf.init(1 << 20);
    for (1..31) |i| text.print("l{d}\r\n", .{i});
    const at5 = std.mem.indexOf(u8, text.items(), "l5\r").?;
    const at25 = std.mem.indexOf(u8, text.items(), "l25\r").?;
    showChanged(text.items(), &.{ .{ .at = at5, .len = 2 }, .{ .at = at25, .len = 0 } }, &out);
    try t.expectEqualStrings(":\n4→l4\nl5\nl6\n…\n24→l24\nl25\nl26\n", out.items());
    out.reset();
    showChanged(text.items(), &.{.{ .at = 0, .len = text.len }}, &out); // the whole file: line 10 numbered too
    try t.expect(std.mem.startsWith(u8, out.items(), ":\n1→l1\nl2\n") and std.mem.indexOf(u8, out.items(), "\n10→l10\n") != null);
    out.reset();
    var big = Buf.init(1 << 20);
    for (0..400) |_| big.add("a fairly long line of new code, repeated\n");
    showChanged(big.items(), &.{.{ .at = 0, .len = big.len }}, &out);
    try t.expect(out.len < 3 * 1024 + 200 and std.mem.endsWith(u8, out.items(), "[… more changed lines; read the file to see them]\n"));
    out.reset(); // a change far into a minified line: shown from a little before it
    var long = Buf.init(8192);
    for (0..2000) |_| long.byte('x');
    const at_c = long.len;
    long.add("CHANGED");
    for (0..2000) |_| long.byte('y');
    showChanged(long.items(), &.{.{ .at = at_c, .len = 7 }}, &out);
    try t.expect(std.mem.startsWith(u8, out.items(), ":\n1→…xxx") and std.mem.indexOf(u8, out.items(), "CHANGED") != null and std.mem.endsWith(u8, out.items(), "y…\n"));
    out.reset(); // a second change further on that line: said, not hidden
    showChanged(long.items(), &.{ .{ .at = at_c, .len = 7 }, .{ .at = at_c + 1500, .len = 1 } }, &out);
    try t.expect(std.mem.indexOf(u8, out.items(), "CHANGED") != null and std.mem.endsWith(u8, out.items(), "y… [this line has more changes further on; read it to see them]\n"));
    out.reset();
    showChanged("", &.{.{ .at = 0, .len = 0 }}, &out);
    try t.expectEqualStrings("; the file is now empty", out.items());
}

test "todo renders the checklist and rejects unknown statuses" {
    if (!with_todo) return;
    ui.quiet = true;
    var out = Buf.init(1 << 20);
    const r = try run("todo", "{\"items\":[{\"text\":\"read code\",\"status\":\"done\"},{\"text\":\"fix bug\",\"status\":\"doing\"},{\"text\":\"add test\",\"status\":\"pending\"},{\"text\":\"docs (skip: no public API change)\",\"status\":\"skip\"}]}", &out);
    try t.expect(r.ok);
    try t.expectEqualStrings("Checklist (current):\n[x] read code\n[>] fix bug\n[ ] add test\n[-] docs (skip: no public API change)\n(2/4 done)", out.items());
    try t.expectEqualStrings("2/4 done", r.summary[0..r.summary_n]);
    out.reset();
    const bad = try run("todo", "{\"items\":[{\"text\":\"x\",\"status\":\"maybe\"}]}", &out);
    try t.expect(!bad.ok);
    try t.expectEqualStrings("unknown status \"maybe\" for \"x\"; use pending, doing, done or skip", out.items());
}

test "background jobs: start, log, exit notice, kill on exit" {
    ui.quiet = true;
    var out = Buf.init(1 << 20);
    var r = try run("bash", "{\"command\":\"echo hi; sleep 0.2; echo bye\",\"background\":true}", &out);
    try t.expect(r.ok);
    var first: linux.pid_t = 0;
    for (jobs) |j| if (j.pid != 0 and j.id == job_seq) {
        first = j.pid;
    };
    try t.expect(first != 0);
    try t.expect(std.mem.startsWith(u8, out.items(), "started background job "));
    try t.expect(std.mem.indexOf(u8, out.items(), ". awl stops it on exit") != null);
    const ps = std.mem.indexOf(u8, out.items(), "/tmp/awl-").?;
    const pe = std.mem.indexOfPos(u8, out.items(), ps, ". You").?;
    var lp: [96]u8 = undefined;
    const log = lp[0 .. pe - ps];
    @memcpy(log, out.items()[ps..pe]);
    try t.expect(goneSoon(procAlive, first));
    out.reset();
    r = try run("bash", "{\"command\":\"echo next\"}", &out);
    try t.expect(std.mem.startsWith(u8, out.items(), "[background job "));
    try t.expect(std.mem.indexOf(u8, out.items(), "(echo hi; sleep 0.2; echo bye) exited with code 0; output in /tmp/awl-") != null);
    try t.expect(std.mem.endsWith(u8, out.items(), "]\nnext\n"));
    var lb: [64]u8 = undefined;
    try t.expectEqualStrings("hi\nbye\n", try sys.readFile(log, &lb));
    var zb: [128]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, log), 0);
    // a long job is stopped by killJobs (what main does on exit)
    out.reset();
    r = try run("bash", "{\"command\":\"sleep 30\",\"background\":true}", &out);
    try t.expect(r.ok);
    var pid: linux.pid_t = 0;
    for (jobs) |j| if (j.pid != 0) {
        pid = j.pid;
    };
    try t.expect(pid != 0);
    const t0 = sys.nowNs();
    killJobs();
    try t.expect(sys.nowNs() - t0 < 1 * std.time.ns_per_s);
    try t.expect(linux.errno(linux.kill(pid, @enumFromInt(0))) == .SRCH);
    const pe2 = std.mem.indexOf(u8, out.items(), ". You").?;
    const ps2 = std.mem.indexOf(u8, out.items(), "/tmp/awl-").?;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, out.items()[ps2..pe2]), 0);
}

test "background jobs: waitJobs returns the exit notice, or nothing at its limit" {
    ui.quiet = true;
    var out = Buf.init(1 << 20);
    _ = try run("bash", "{\"command\":\"sleep 0.2; exit 3\",\"background\":true}", &out);
    try t.expectEqual(@as(usize, 1), jobsRunning());
    out.reset();
    const t0 = sys.nowNs();
    try waitJobs(5000, &out);
    try t.expect(sys.nowNs() - t0 < 2 * std.time.ns_per_s);
    try t.expect(std.mem.startsWith(u8, out.items(), "[background job "));
    try t.expect(std.mem.indexOf(u8, out.items(), " (sleep 0.2; exit 3) exited with code 3; output in /tmp/awl-") != null);
    try t.expectEqual(@as(usize, 0), jobsRunning());
    var zb: [128]u8 = undefined;
    const ps = std.mem.indexOf(u8, out.items(), "/tmp/awl-").?;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, out.items()[ps .. out.len - 2]), 0);
    out.reset();
    _ = try run("bash", "{\"command\":\"sleep 30\",\"background\":true}", &out);
    const ps2 = std.mem.indexOf(u8, out.items(), "/tmp/awl-").?;
    const pe2 = std.mem.indexOf(u8, out.items(), ". You").?;
    var lb: [96]u8 = undefined;
    const log = lb[0 .. pe2 - ps2];
    @memcpy(log, out.items()[ps2..pe2]);
    out.reset();
    try waitJobs(100, &out);
    try t.expectEqualStrings("", out.items());
    try t.expectEqual(@as(usize, 1), jobsRunning());
    killJobs();
    try t.expectEqual(@as(usize, 0), jobsRunning());
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, log), 0);
}

test "inPath: a file that can run, in any folder of the list" {
    try t.expect(inPath("sh", "/nonexistent::/bin") != .none);
    try t.expect(inPath("passwd", "/etc") == .none);
    try t.expect(inPath("sh", "/nonexistent") == .none);
    try t.expect(inPath("sh", "") == .none);
}

test "agent stop: an id that is not running" {
    ui.quiet = true;
    var out = Buf.init(1 << 20);
    const r = try run("agent", "{\"stop\":99}", &out);
    try t.expect(!r.ok);
    try t.expectEqualStrings("no background agent 99 is running (a finished one's answer has already come)", out.items());
}

test "edit: not-found hint when only whitespace differs" {
    var out = Buf.init(1 << 20);
    try t.expect(!editIn("src/a.zig", "fn main() {\n    const x = foo(1);\n}\n", &.{.{ .old = "\tconst x = foo(1);", .new = "" }}, false, &out));
    try t.expectEqualStrings("old_string not found in src/a.zig. It occurs at line 2 with different whitespace around it: `    const x = foo(1);`", out.items());
}

test "edit: not-found hint names the first line that differs" {
    var out = Buf.init(1 << 20);
    const file = "}\nfn main() {\n    const x = foo(1);\n    const y = bar(2);\n}\n";
    // the first lines match exactly; a later line's text differs (blaming whitespace here sent models into cat -A loops)
    try t.expect(!editIn("src/a.zig", file, &.{.{ .old = "fn main() {\n    const x = foo(1);\n    const y = baz(2);", .new = "" }}, false, &out));
    try t.expectEqualStrings("old_string not found in src/a.zig. It matches the file up to line 4, where the file has `    const y = bar(2);` and old_string has `    const y = baz(2);`.", out.items());
    out.reset();
    // a later line differs only in indentation
    try t.expect(!editIn("src/a.zig", file, &.{.{ .old = "fn main() {\n    const x = foo(1);\n\tconst y = bar(2);", .new = "" }}, false, &out));
    try t.expectEqualStrings("old_string not found in src/a.zig. It matches the file up to line 4, where the file has `    const y = bar(2);` and old_string has `\tconst y = bar(2);` (whitespace differs).", out.items());
    out.reset();
    // a first line that occurs many times (`}`) still finds the right place
    try t.expect(!editIn("src/a.zig", file, &.{.{ .old = "}\nfn main() {\n    const x = foo(9);", .new = "" }}, false, &out));
    try t.expectEqualStrings("old_string not found in src/a.zig. It matches the file up to line 3, where the file has `    const x = foo(1);` and old_string has `    const x = foo(9);`.", out.items());
}

test "edit: not-found hint on a near miss" {
    var out = Buf.init(1 << 20);
    try t.expect(!editIn("src/a.zig", "pub fn readFile(path: []const u8) void\n", &.{.{ .old = "pub fn readFile(path: []const u8, n: usize) void", .new = "" }}, false, &out));
    try t.expectEqualStrings("old_string not found in src/a.zig. It matches the file up to line 1, where the file has `pub fn readFile(path: []const u8) void` and old_string has `pub fn readFile(path: []const u8, n: usize) void`.", out.items());
}

test "edit: not-found hint retries a fragment without its stray leading backtick" {
    var out = Buf.init(1 << 20);
    const file = "const a = 1;\n  return `${n} x @ ${fmt(p, c)} = ${fmt(t)}`;\n";
    try t.expect(!editIn("a.js", file, &.{.{ .old = "`@ ${fmt(p, c)} = ${fmt(t, c)}`", .new = "" }}, false, &out));
    try t.expectEqualStrings("old_string not found in a.js. Without its leading ` it matches the file up to line 2, where the file has `  return `${n} x @ ${fmt(p, c)} = ${fmt(t)}`;` and old_string has `@ ${fmt(p, c)} = ${fmt(t, c)}``.", out.items());
}

test "edit: not-found hint when a stray leading backtick is the only difference" {
    var out = Buf.init(1 << 20);
    try t.expect(!editIn("a.js", "  return `${n} @ ${fmt(p)}`;\n", &.{.{ .old = "`@ ${fmt(p)}`;", .new = "" }}, false, &out));
    try t.expectEqualStrings("old_string not found in a.js. Without its leading ` it occurs at line 1: `  return `${n} @ ${fmt(p)}`;`", out.items());
}

test "edit: not-found hint keeps a late difference in a long line in view, and names empty lines" {
    var out = Buf.init(1 << 20);
    const long = "y" ** 300;
    try t.expect(!editIn("a", "a();\n" ++ long ++ "Z\n", &.{.{ .old = "a();\n" ++ long ++ "Q", .new = "" }}, false, &out));
    try t.expectEqualStrings("old_string not found in a. It matches the file up to line 2, where the file has `" ++ "y" ** 159 ++ "Z` and old_string has `" ++ "y" ** 159 ++ "Q`.", out.items());
    out.reset();
    try t.expect(!editIn("a", "fn a() {\n  b();\n}\n", &.{.{ .old = "fn a() {\n\n  b();", .new = "" }}, false, &out));
    try t.expectEqualStrings("old_string not found in a. It matches the file up to line 2, where the file has `  b();` and old_string has an empty line.", out.items());
}

test "edit: long file line in the hint is cut on a utf-8 boundary" {
    var out = Buf.init(1 << 20);
    const line = "x" ** 159 ++ "é and more";
    try t.expect(!editIn("a", line ++ "\n", &.{.{ .old = "x" ** 20 ++ "y", .new = "" }}, false, &out));
    try t.expectEqualStrings("old_string not found in a. It matches the file up to line 1, where the file has `" ++ "x" ** 159 ++ "` and old_string has `" ++ "x" ** 20 ++ "y`.", out.items());
}

test "edit: no hint without a useful match" {
    var out = Buf.init(1 << 20);
    try t.expect(!editIn("src/a.zig", "const a = 1;\nconst b = 2;\n", &.{.{ .old = "zzzzzzzzzzzz", .new = "" }}, false, &out));
    try t.expectEqualStrings(
        "old_string not found in src/a.zig. Read the file and copy the text exactly, including whitespace.",
        out.items(),
    );
}

test "spawn returns when the command exits even if a background job holds the pipe" {
    var out = Buf.init(1 << 20);
    const t0 = sys.nowNs();
    const a = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "sleep 5 & echo started" };
    try t.expect(try spawn(&a, 10_000, &out, .bash, false, null));
    try t.expect(sys.nowNs() - t0 < 2 * std.time.ns_per_s);
    try t.expect(std.mem.startsWith(u8, out.items(), "started\n\n[a process it started in the background still has this output open: what it writes goes on in /tmp/awl-"));
    try t.expect(std.mem.indexOf(u8, out.items(), "awl stops the original process group on exit") != null);
    try t.expectEqual(@as(usize, 0), jobsRunning()); // nothing to wait for at the end of a run
    killJobs();
}

test "spawn: a server started with & keeps its output: it goes on in the log, and the job ends with it" {
    var out = Buf.init(1 << 20);
    const a = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "(echo one; sleep 0.3; echo two; sleep 0.05; echo three) & echo started" };
    try t.expect(try spawn(&a, 10_000, &out, .bash, false, null));
    const at = std.mem.indexOf(u8, out.items(), "goes on in ").? + "goes on in ".len;
    const log = out.items()[at..std.mem.indexOfPos(u8, out.items(), at, " ").?];
    var lb: [256]u8 = undefined;
    @memcpy(lb[0..log.len], log);
    var ob = Buf.init(1 << 16);
    var tries: usize = 0;
    while (ob.len == 0 and tries < 100) : (tries += 1) {
        sys.nap(&.{ .sec = 0, .nsec = 30 * std.time.ns_per_ms });
        reapJobs(&ob, true);
    }
    try t.expect(std.mem.indexOf(u8, ob.items(), "ended: nothing holds its output any more; output in /tmp/awl-") != null);
    var fb: [256]u8 = undefined;
    const got = try sys.readFile(lb[0..log.len], &fb);
    try t.expect(std.mem.indexOf(u8, got, "two\nthree\n") != null); // written after the command had exited
    var zb: [256]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, lb[0..log.len]), 0);
}

test "spawn: bash output is cut on whole lines, with line numbers, and progress frames collapse" {
    var out = Buf.init(1 << 20);
    const a = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "printf 'start\\n\\rp 10%%\\rp 50%%\\rp 100%%\\ndone\\r\\n'" };
    try t.expect(try spawn(&a, 5000, &out, .bash, false, null));
    try t.expectEqualStrings("start\np 100%\ndone\n", out.items());
    out.reset();
    const b = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "for i in $(seq 1 5000); do echo \"line $i é\"; done" };
    try t.expect(try spawn(&b, 5000, &out, .bash, false, null));
    const o = out.items();
    const m = std.mem.indexOf(u8, o, "\n[… lines ").?;
    try t.expect(o[m - 1] == '\n'); // the head ends on a whole line
    const nums = o[m + "\n[… lines ".len ..];
    const dash = std.mem.indexOfScalar(u8, nums, '-').?;
    const a1 = try std.fmt.parseInt(usize, nums[0..dash], 10);
    const of = std.mem.indexOf(u8, nums, " of ").?;
    const b1 = try std.fmt.parseInt(usize, nums[dash + 1 .. of], 10);
    try t.expect(std.mem.startsWith(u8, nums[of..], " of 5000 omitted: the full output ("));
    var lb: [32]u8 = undefined;
    try t.expect(std.mem.endsWith(u8, o[0..m], try std.fmt.bufPrint(&lb, "line {d} é\n", .{a1 - 1})));
    const tail = o[std.mem.indexOf(u8, o, "missing …]\n").? + "missing …]\n".len ..];
    try t.expect(std.mem.startsWith(u8, tail, try std.fmt.bufPrint(&lb, "line {d} é\n", .{b1 + 1})));
    try t.expect(std.mem.endsWith(u8, tail, "line 5000 é\n"));
    const log0 = std.mem.indexOf(u8, o, "/tmp/awl-").?;
    var zb: [256]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, o[log0 .. std.mem.indexOfPos(u8, o, log0, ".log").? + 4]), 0);
}

test "collapseCr and utf8Floor" {
    var s1 = "a\rb\r\nc\rd\re\n\r".*;
    try t.expectEqualStrings("b\ne\n", s1[0..collapseCr(&s1)]);
    try t.expectEqual(@as(usize, 1), utf8Floor("a\xc3"));
    try t.expectEqual(@as(usize, 3), utf8Floor("a\xc3\xa9"));
    try t.expectEqual(@as(usize, 1), utf8Floor("a\xe2\x82"));
    try t.expectEqual(@as(usize, 0), utf8Floor("\xa9\xa9"));
}

test "Tail: lines and frames of any length give the same bytes as a copy of one at a time" {
    var prng = std.Random.DefaultPrng.init(1);
    const rnd = prng.random();
    const S = struct {
        var src: [80 * 1024]u8 = undefined;
        var ring: [12 * 1024]u8 = undefined;
        var line: [tail_line.len]u8 = undefined;
    };
    const alphabet = "ab\n\r";
    for (0..300) |round| {
        const len = rnd.intRangeAtMost(usize, 1, S.src.len);
        const longest = ([_]usize{ 3, 200, 30_000 })[round % 3];
        var n: usize = 0;
        while (n < len) {
            const ch = alphabet[rnd.uintLessThan(usize, alphabet.len)];
            const k = @min(len - n, if (ch < ' ') 1 else rnd.intRangeAtMost(usize, 1, longest));
            for (S.src[n..][0..k], 0..) |*x, i| x.* = if (ch < ' ') ch else ch + @as(u8, @intCast((n + i) % 23));
            n += k;
        }
        const src = S.src[0..len];
        const cap = ([_]usize{ 7, 4096, S.ring.len })[rnd.uintLessThan(usize, 3)];

        var one_n: usize = 0;
        var dropped: usize = 0;
        var pend: usize = 0;
        var cr = false;
        var head: usize = 5;
        for (src) |byte| {
            if (cr and byte != '\n') {
                pend = 0;
                if (one_n == 0) head = 3;
            }
            cr = byte == '\r';
            if (cr) continue;
            S.line[pend] = byte;
            pend += 1;
            if (byte != '\n' and pend < S.line.len) continue;
            for (S.line[0..pend]) |x| {
                dropped += @intFromBool(one_n >= cap);
                S.ring[one_n % cap] = x;
                one_n += 1;
            }
            pend = 0;
        }

        var out = Buf.init(64);
        defer out.free();
        out.add("ab\ncd");
        var r = Tail{ .cap = cap, .line0 = 3 };
        var rest: []const u8 = src;
        while (rest.len > 0) {
            const k = @min(rest.len, rnd.intRangeAtMost(usize, 1, 16384));
            r.lines(rest[0..k], &out);
            rest = rest[k..];
        }
        try t.expectEqual(one_n, r.n);
        try t.expectEqual(dropped, r.dropped);
        try t.expectEqual(cr, r.cr);
        try t.expectEqual(head, out.len);
        try t.expectEqualSlices(u8, S.line[0..pend], tail_line[0..r.pend_n]);
        try t.expectEqualSlices(u8, S.ring[0..@min(one_n, cap)], tail_ring[0..@min(one_n, cap)]);
    }
}

test "stopForeground ends whatever spawn runs, the model's command or the user's or another program" {
    const Forked = struct {
        var to: i32 = 0;
        fn stops() void {
            const pid = findProc(.parent, linux.getpid()) orelse return;
            sys.writeAll(to, std.mem.asBytes(&pid)) catch linux.exit_group(1);
            stopForeground();
            linux.exit_group(0);
        }
    };
    const was_on = sandbox.on;
    defer sandbox.on = was_on;
    sandbox.on = false;
    const a = [_:null]?[*:0]const u8{ "/bin/sh", "-c", "exec sleep 71.5" };
    for ([_]Kind{ .bash, .bash, .agy, .find }, 0..) |kind, i| {
        var p: [2]i32 = undefined;
        _ = try sys.check(linux.pipe2(&p, .{ .CLOEXEC = true }));
        const child: linux.pid_t = @intCast(try sys.check(linux.fork()));
        if (child == 0) {
            Forked.to = p[1];
            sys.tick = &Forked.stops;
            var out = Buf.init(1 << 20);
            const ended = spawn(&a, 5000, &out, kind, i == 0, null) catch false;
            linux.exit_group(if (ended) 2 else 3);
        }
        sys.close(p[1]);
        var pid: linux.pid_t = 0;
        const n = try sys.read(p[0], std.mem.asBytes(&pid));
        sys.close(p[0]);
        var status: u32 = 0;
        _ = try sys.check(linux.wait4(child, &status, 0, null));
        defer if (pid > 1) {
            _ = linux.kill(-pid, .KILL);
        };
        try t.expectEqual(@sizeOf(linux.pid_t), n);
        try t.expectEqual(0, status);
        try t.expect(noProcess(pid));
    }
}

test "spawn: progress frames collapse in the tail too, so they do not push real lines out of it" {
    var out = Buf.init(1 << 20);
    const a = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "seq 1 6000; for i in $(seq 1 2000); do printf 'p %d\\r' $i; done; echo; echo end" };
    try t.expect(try spawn(&a, 10_000, &out, .bash, false, null));
    const o = out.items();
    try t.expect(std.mem.endsWith(u8, o, "\n5999\n6000\np 2000\nend\n"));
    try t.expect(std.mem.indexOf(u8, o, "p 1999") == null);
    const m = std.mem.indexOf(u8, o, "\n[… lines ").?;
    const nums = o[m + "\n[… lines ".len ..];
    const dash = std.mem.indexOfScalar(u8, nums, '-').?;
    const of = std.mem.indexOf(u8, nums, " of ").?;
    const b1 = try std.fmt.parseInt(usize, nums[dash + 1 .. of], 10);
    try t.expect(std.mem.startsWith(u8, nums[of..], " of 6002 omitted"));
    const tail = o[std.mem.indexOf(u8, o, "missing …]\n").? + "missing …]\n".len ..];
    var lb: [32]u8 = undefined;
    try t.expect(std.mem.startsWith(u8, tail, try std.fmt.bufPrint(&lb, "{d}\n", .{b1 + 1}))); // line b+1 of the log
    try t.expect(b1 < 4000); // about 2400 short lines fit in the tail: the frames take none of it
    const log0 = std.mem.indexOf(u8, o, "/tmp/awl-").?;
    var zb: [256]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, o[log0 .. std.mem.indexOfPos(u8, o, log0, ".log").? + 4]), 0);
}
/// Running: not gone, and not a zombie waiting for init to reap it.
fn procAlive(pid: linux.pid_t) bool {
    var pb: [32]u8 = undefined;
    var sb: [256]u8 = undefined;
    const st = sys.readFile(std.fmt.bufPrint(&pb, "/proc/{d}/stat", .{pid}) catch return false, &sb) catch return false;
    const e = std.mem.lastIndexOfScalar(u8, st, ')') orelse return false;
    return e + 2 < st.len and st[e + 2] != 'Z';
}
test "killJobs: what holds a command's output and ignores SIGTERM gets SIGKILL" {
    var out = Buf.init(1 << 16);
    const a = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "(trap '' TERM; exec sleep 20) & echo $!" };
    try t.expect(try spawn(&a, 5000, &out, .bash, false, null));
    const pid = try std.fmt.parseInt(linux.pid_t, out.items()[0..std.mem.indexOfScalar(u8, out.items(), '\n').?], 10);
    try t.expect(procAlive(pid));
    const at = std.mem.indexOf(u8, out.items(), "goes on in ").? + "goes on in ".len;
    var lb: [128]u8 = undefined;
    const log = try std.fmt.bufPrint(&lb, "{s}", .{out.items()[at..std.mem.indexOfPos(u8, out.items(), at, " ").?]});
    killJobs();
    const gone = goneSoon(procAlive, pid);
    if (!gone) { // seen once, on a CI machine (2026-12-22), and not reproduced: say what survived
        var pb: [32]u8 = undefined;
        var sb: [256]u8 = undefined;
        std.debug.print("survivor: {s}\n", .{sys.readFile(try std.fmt.bufPrint(&pb, "/proc/{d}/stat", .{pid}), &sb) catch "gone"});
    }
    try t.expect(gone);
    var zb: [256]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, log), 0);
}
test "spawn: held output takes no job's place, however much; killJobs stops what holds it" {
    var out = Buf.init(1 << 16);
    const a = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "sleep 30 & echo $!" };
    var last: linux.pid_t = 0;
    var i: usize = 0;
    while (i < job_max + 4) : (i += 1) {
        out.reset();
        try t.expect(try spawn(&a, 5000, &out, .bash, false, null));
        try t.expect(std.mem.indexOf(u8, out.items(), "still has this output open") != null);
        last = try std.fmt.parseInt(linux.pid_t, out.items()[0..std.mem.indexOfScalar(u8, out.items(), '\n').?], 10);
    }
    var vb: [job_max + 4]JobView = undefined;
    const id = job_seq;
    try t.expectEqual(id, jobViews(&vb)[vb.len - 1].id);
    try t.expectEqual(id, jobViews(vb[0..3])[2].id);
    out.reset(); // a background job still has its place
    const r = try run("bash", "{\"command\":\"sleep 30\",\"background\":true}", &out);
    try t.expect(r.ok);
    try t.expectEqual(@as(usize, 1), jobsRunning());
    try t.expect(procAlive(last));
    killJobs();
    for (jobs) |j| try t.expect(j.pid == 0);
    try t.expect(goneSoon(procAlive, last));
}
test "a notice about a job or agent shows no part of a key its command or prompt was cut in" {
    var out = Buf.init(1 << 16);
    defer out.free();
    const key = "gh" ++ "p_" ++ "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5A";
    inline for (.{ ": " ++ "x" ** 32 ++ " ", ": " }) |pad| {
        out.reset();
        const cmd = pad ++ key ++ " and the rest of a line that is longer than sixty bytes";
        const pid_rc = linux.fork();
        if (pid_rc == 0) linux.exit_group(0);
        const slot = freeSlot().?;
        job_seq += 1;
        slot.* = .{ .pid = @intCast(pid_rc), .id = job_seq, .session = session.here() };
        slot.command(cmd);
        for (0..400) |_| {
            reapJobs(&out, false);
            if (out.len > 0) break;
            sys.nap(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms });
        }
        try t.expect(std.mem.indexOf(u8, out.items(), "exited with code 0") != null);
        try leaks(out.items(), key);
        out.reset();
        var p: [2]i32 = undefined;
        try t.expect(linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) == .SUCCESS);
        const sub_rc = linux.fork();
        if (sub_rc == 0) linux.exit_group(0);
        sys.close(p[1]);
        var s = Sub{ .args = "", .pid = @intCast(sub_rc), .fd = p[0], .from = 0, .t0 = sys.nowNs() };
        try t.expect(keepBg(&s, cmd, &out));
        out.reset();
        for (&bg) |*b| if (b.id == job_seq) finishBg(b, &out);
        try t.expect(std.mem.indexOf(u8, out.items(), "is done; its answer:") != null);
        try leaks(out.items(), key);
    }
}
fn openFds() !usize {
    const fd = try sys.open("/proc/self/fd", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    defer sys.close(fd);
    var n: usize = 0;
    var b: [4096]u8 align(8) = undefined;
    while (true) {
        const got = try sys.check(linux.getdents64(fd, &b, b.len));
        if (got == 0) return n;
        var off: usize = 0;
        while (off < got) : (n += 1) off += @as(*align(1) linux.dirent64, @ptrCast(&b[off])).reclen;
    }
}

fn noForks() !linux.rlimit {
    var old: linux.rlimit = undefined;
    _ = linux.getrlimit(.NPROC, &old);
    _ = linux.setrlimit(.NPROC, &.{ .cur = 0, .max = old.max });
    const rc = linux.fork();
    if (rc == 0) linux.exit_group(0);
    if (linux.errno(rc) != .SUCCESS) return old;
    _ = linux.setrlimit(.NPROC, &old);
    var st: u32 = 0;
    _ = linux.wait4(@intCast(rc), &st, 0, null);
    return error.SkipZigTest;
}

test "a subagent's command without a sandbox is refused, with the reason that holds" {
    var out = Buf.init(1 << 16);
    defer out.free();
    const was = .{ subagent, sandbox.on, sandbox.missing, mode };
    defer subagent, sandbox.on, sandbox.missing, mode = was;
    subagent, sandbox.on, mode = .{ true, false, .full };
    for ([_]bool{ true, false }, [_][]const u8{ "/usr/bin/bwrap is missing", "which is off (AWL_SANDBOX=off)" }) |missing, why| {
        for ([_][]const u8{ "{\"command\":\"echo ran\"}", "{\"command\":\"echo ran\",\"background\":true}" }) |args| {
            sandbox.missing = missing;
            out.reset();
            const r = try run("bash", args, &out);
            try t.expect(!r.ok and std.mem.startsWith(u8, out.items(), "not run: "));
            try t.expect(std.mem.indexOf(u8, out.items(), why) != null);
        }
    }
}

test "fork fails: a command and a background job leave no pipe open" {
    var out = Buf.init(1 << 16);
    defer out.free();
    const was = sandbox.on;
    defer sandbox.on = was;
    const old = try noForks();
    defer _ = linux.setrlimit(.NPROC, &old);
    sandbox.on = true;
    const seq = job_seq;
    const a = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "true" };
    const before = try openFds();
    sys.last_errno = .NOENT;
    try t.expect(!try spawn(&a, 5000, &out, .bash, true, null));
    try t.expectEqualStrings("spawn fork: AGAIN", out.items());
    try t.expectEqual(before, try openFds());
    out.reset();
    sys.last_errno = .NOENT;
    try t.expect(!startJob("true", &out));
    try t.expectEqualStrings("background fork: AGAIN", out.items());
    var pb: [64]u8 = undefined;
    _ = linux.unlink(try std.fmt.bufPrintZ(&pb, "/tmp/awl-{d}-job{d}.log", .{ linux.getpid(), seq + 1 }));
    try t.expectEqual(before, try openFds());
    _ = linux.setrlimit(.NPROC, &old);
    const rc = linux.fork();
    if (rc == 0) {
        _ = linux.unshare(linux.CLONE.NEWUSER);
        _ = linux.setrlimit(.NPROC, &.{ .cur = 2, .max = 2 });
        const goes_on = adoptJob(linux.getpid(), 0, 0, .{ .fd = 1 }, "/tmp/awl-no-copier.log", &a);
        linux.exit_group(@intFromBool(goes_on));
    }
    var st: u32 = 0;
    try t.expect(linux.errno(linux.wait4(@intCast(rc), &st, 0, null)) == .SUCCESS);
    try t.expectEqual(@as(u32, 0), st);
}
test "bash: a command longer than Linux takes is refused with its size, whether it goes to the background or not" {
    const most = 32 * std.heap.pageSize() - 1;
    var args = Buf.init(1 << 22);
    defer args.free();
    var out = Buf.init(1 << 16);
    defer out.free();
    for ([_][]const u8{ "", ",\"background\":true" }) |more| {
        args.reset();
        out.reset();
        args.add("{\"command\":\"");
        @memset(args.extend(most + 1), 'x');
        args.print("\"{s}}}", .{more});
        try t.expect(!(try run("bash", args.items(), &out)).ok);
        var want: [200]u8 = undefined;
        try t.expectEqualStrings(try std.fmt.bufPrint(&want, "not run: this command is {d} bytes long, and Linux starts none over {d}. Put it in a script file and run that file.", .{ most + 1, most }), out.items());
    }
    try t.expect(!tooLong(args.items()[0..most], &out));
}
test "read: a file in /proc whose size says 0 shows its text" {
    var out = Buf.init(1 << 16);
    defer out.free();
    try t.expect(try read("/proc/self/status", 1, 1, &out, true));
    try t.expect(std.mem.startsWith(u8, out.items(), "1→Name:\t"));
}
test "fork fails: a subagent that did not start leaves no session file" {
    var out = Buf.init(1 << 16);
    defer out.free();
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var eb: [96]u8 = undefined;
    const saved = sys.envp;
    defer sys.envp = saved;
    sys.envp = &.{(try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}/state", .{d})).ptr};
    const meta = session.start_meta;
    defer session.start_meta = meta;
    session.start_meta = "{\"v\":1,\"cwd\":\"/\"}";
    const cfg = &@import("agent.zig").cfg;
    const model = cfg.model;
    defer cfg.model = model;
    cfg.model = "m";
    var fb: [4096]u8 = undefined;
    const made = session.newChild(&fb, "x") orelse return error.TestUnexpectedResult;
    var pb: [600]u8 = undefined;
    const old = try noForks();
    defer _ = linux.setrlimit(.NPROC, &old);
    try t.expect(startSub("{}", "a task", made, &out, false, 1) == null);
    try t.expect(sys.exists(made));
    _ = linux.unlink(sys.z(&pb, made));
    const dir = std.fs.path.dirname(made).?;
    _ = linux.rmdir(sys.z(&pb, dir));
    try t.expect(!sys.exists(dir));
    try t.expect(startSub("{}", "a task", null, &out, false, 1) == null);
    try t.expect(std.mem.endsWith(u8, out.items(), "not run: fork failed"));
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.rmdir(sys.z(&pb, dir))));
}
test "spawn: a drainer does not keep awl's own output open after awl dies" {
    var pp: [2]i32 = undefined;
    try t.expect(linux.errno(linux.pipe2(&pp, .{ .CLOEXEC = false })) == .SUCCESS);
    const pid_rc = linux.fork();
    if (pid_rc == 0) { // awl, its output a pipe, killed while a server holds a command's output
        _ = linux.dup2(pp[1], 1);
        _ = linux.dup2(pp[1], 2);
        _ = linux.close(pp[0]);
        _ = linux.close(pp[1]);
        var out = Buf.init(1 << 16);
        const a = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "sleep 3 & echo x" };
        _ = spawn(&a, 5000, &out, .bash, false, null) catch {};
        sys.writeAll(1, out.items()) catch {};
        linux.exit_group(0);
    }
    _ = linux.close(pp[1]);
    const t0 = sys.nowNs();
    var got = Buf.init(1 << 16);
    var b: [512]u8 = undefined;
    while (true) {
        const k = sys.read(pp[0], &b) catch 0;
        if (k == 0) break;
        got.add(b[0..k]);
    }
    if (std.mem.indexOf(u8, got.items(), "/tmp/awl-")) |l0| if (std.mem.indexOfPos(u8, got.items(), l0, ".log")) |l1| {
        var zb: [256]u8 = undefined;
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, got.items()[l0 .. l1 + 4]), 0);
    };
    _ = linux.close(pp[0]);
    var st: u32 = 0;
    _ = linux.wait4(@intCast(pid_rc), &st, 0, null);
    try t.expect(sys.nowNs() - t0 < 2 * std.time.ns_per_s); // end of file when awl ended, not when sleep 3 did
}

test "spawn: output, exit code, truncation, timeout kills grandchild" {
    var out = Buf.init(1 << 20);
    const a1 = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "echo hi; exit 3" };
    try t.expect(!try spawn(&a1, 5000, &out, .bash, false, null));
    try t.expectEqualStrings("hi\n\n[exit 3]", out.items());
    out.reset();
    const a2 = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "head -c 200000 /dev/zero | tr '\\0' x" };
    try t.expect(try spawn(&a2, 5000, &out, .bash, false, null));
    try t.expect(out.len < 21 * 1024 + 200);
    const omit = std.mem.indexOf(u8, out.items(), "[… part of line 1 of 1 omitted: the full output (196 KB) is in /tmp/awl-") orelse return error.TestUnexpectedResult;
    const pstart = std.mem.indexOfPos(u8, out.items(), omit, "/tmp/awl-").?;
    const pend = std.mem.indexOfPos(u8, out.items(), pstart, ". Read").?;
    var lb: [256 * 1024]u8 = undefined;
    try t.expectEqual(@as(usize, 200000), (try sys.readFile(out.items()[pstart..pend], &lb)).len);
    var zb: [128]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, out.items()[pstart..pend]), 0);
    out.reset();
    const a_small = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "echo small" };
    try t.expect(try spawn(&a_small, 5000, &out, .bash, false, null));
    try t.expectEqualStrings("small\n", out.items()); // short output: no log file mentioned
    out.reset();
    const t0 = sys.nowNs();
    const a3 = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "(sleep 30; echo leaked) & sleep 30" };
    try t.expect(!try spawn(&a3, 300, &out, .bash, false, null));
    try t.expect(sys.nowNs() - t0 < 2 * std.time.ns_per_s);
    try t.expect(std.mem.indexOf(u8, out.items(), "timed out") != null);
}

test "spawn: a key cut in two at the kept head or tail goes with the cut" {
    var out = Buf.init(1 << 20);
    defer out.free();
    const key = "gh" ++ "p_" ++ "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5A";
    // the head keeps 8192 bytes: the first key is cut 12 bytes in; the tail keeps 12288: the second, 22 bytes in
    const a = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "printf '%8180s' ''; printf " ++ key ++ "; printf '%20000s' ''; printf " ++ key ++ "; printf '%12270s' ''" };
    try t.expect(try spawn(&a, 5000, &out, .bash, false, null));
    const o = out.items();
    try t.expect(std.mem.indexOf(u8, o, "part of line 1 of 1 omitted") != null);
    try t.expect(std.mem.indexOf(u8, o, key[0..6]) == null and std.mem.indexOf(u8, o, key[22..28]) == null);
    const pstart = std.mem.indexOf(u8, o, "/tmp/awl-").?;
    var zb: [128]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, o[pstart .. std.mem.indexOfPos(u8, o, pstart, ".log").? + 4]), 0);
}

fn leaks(shown: []const u8, key: []const u8) !void {
    const names = [_][]const u8{ "-----BEGIN RSA " ++ "PRIVATE KEY-----", "-----END RSA " ++ "PRIVATE KEY-----", "aws_secret_access_key = " };
    var i: usize = 0;
    next: while (i + 6 <= key.len) : (i += 1) {
        const part = key[i .. i + 6];
        for (names) |n| if (std.mem.indexOf(u8, n, part) != null) continue :next;
        if (std.mem.indexOf(u8, shown, part) != null) {
            std.debug.print("\n\"{s}\" of {s} in:\n{s}\n", .{ part, key[0..12], shown });
            return error.Leak;
        }
    }
}

test "spawn: a color code cut in two by the omission, and a key in color cut, hide no key" {
    var out = Buf.init(1 << 20);
    defer out.free();
    const key = "gh" ++ "p_" ++ "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5A";
    // the tail keeps 12288 bytes, `pad` of them after the key: it starts at each byte of the code before the key, then
    // at some inside the key and the code in it. The head keeps 8192: the key there is cut in the same places.
    const word = "\x1b[1;32m" ++ key[0..10] ++ "\x1b[m\x1b[K" ++ key[10..];
    for (0..word.len - 6) |k| {
        out.reset();
        var cb: [512]u8 = undefined;
        const c = try std.fmt.bufPrintZ(&cb, "printf '%{d}s' ''; printf '" ++ word ++ "'; printf '%20000s' ''; printf '" ++ word ++ "'; printf '%{d}s' ''", .{ 8192 - k, 12288 - (word.len - k) });
        const a = [_:null]?[*:0]const u8{ "/bin/bash", "-c", c };
        try t.expect(try spawn(&a, 5000, &out, .bash, false, null));
        var o = out.items();
        o.len = redact.scan(o).len;
        try leaks(o, key);
        try t.expect(std.mem.indexOf(u8, o, "part of line 1 of 1 omitted") != null);
        const pstart = std.mem.indexOf(u8, o, "/tmp/awl-").?;
        var zb: [128]u8 = undefined;
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, o[pstart .. std.mem.indexOfPos(u8, o, pstart, ".log").? + 4]), 0);
    }
}

test "spawn: the rest of a private key whose start the omission cut goes too" {
    var out = Buf.init(1 << 20);
    defer out.free();
    inline for (.{ .{ "", "" }, .{ "\x1b[32m", "\x1b[0m" } }) |color| { // plain, and a color on each line
        out.reset();
        // BEGIN in the head, 400 body lines of 64 bytes, END and one line after it in the tail
        const a = [_:null]?[*:0]const u8{ "/bin/bash", "-c", "echo '" ++ color[0] ++ "-----BEGIN RSA " ++ "PRIVATE KEY-----" ++ color[1] ++ "'; for i in $(seq 400); do printf '" ++ color[0] ++ "'; printf 'QUJD%.0s' $(seq 16); echo '" ++ color[1] ++ "'; done; echo '-----END RSA " ++ "PRIVATE \x1b[1mKEY-----'; echo after" };
        try t.expect(try spawn(&a, 5000, &out, .bash, false, null));
        const o = out.items();
        const m = std.mem.indexOf(u8, o, " omitted").?;
        try t.expect(std.mem.endsWith(u8, o, "\nafter\n") or std.mem.indexOf(u8, o[m..], "\nafter\n") != null);
        try t.expect(std.mem.indexOf(u8, o[m..], "QUJDQUJD") == null and std.mem.indexOf(u8, o[m..], "END RSA") == null);
        const pstart = std.mem.indexOf(u8, o, "/tmp/awl-").?;
        var zb: [128]u8 = undefined;
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, o[pstart .. std.mem.indexOfPos(u8, o, pstart, ".log").? + 4]), 0);
    }
}

test "number arguments: plain, quoted and 1.0" {
    ui.quiet = true;
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/num.txt", .{d});
    var out = Buf.init(1 << 20);
    try t.expect(write(f, &.{"a\nb\nc\nd\n"}, &out));
    out.reset();
    var ab: [256]u8 = undefined;
    const r = try run("read", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",\"offset\":2,\"limit\":\"2\"}}", .{f}), &out);
    try t.expect(r.ok);
    try t.expectEqualStrings("2→b\nc\n[lines 2-3 of 4; use offset=4 to continue]", out.items());
    out.reset();
    const b = try run("bash", "{\"command\":\"sleep 3\",\"timeout\":1.0}", &out);
    try t.expect(b.ok); // past its timeout the command goes on as a background job
    try t.expect(std.mem.indexOf(u8, out.items(), "[still running after 1 s: it continues as background job ") != null);
    for (jobs) |*j| if (j.pid != 0) {
        _ = linux.kill(-j.pid, .KILL);
        var status: u32 = 0;
        _ = linux.wait4(j.pid, &status, 0, null);
        j.pid = 0;
    };
    out.reset();
    _ = try run("read", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}\",\"offset\":1.5}}", .{f}), &out);
    try t.expect(std.mem.startsWith(u8, out.items(), "invalid arguments for read"));
}

test "pdfPages: a page line where each page starts; the form feed after the last page adds none" {
    var b = Buf.init(4096);
    defer b.free();
    try std.testing.expectEqual(@as(usize, 2), pdfPages("one\n  two\n\x0cthree\n\x0c", &b));
    try std.testing.expectEqualStrings("--- page 1 ---\none\n  two\n--- page 2 ---\nthree\n", b.items());
    b.reset();
    try std.testing.expectEqual(@as(usize, 3), pdfPages("\x0c\x0clast", &b)); // empty pages keep their numbers
    try std.testing.expectEqualStrings("--- page 1 ---\n\n--- page 2 ---\n\n--- page 3 ---\nlast\n", b.items());
}

test "scanned: under 8 characters of text a page" {
    try std.testing.expect(scanned("\x0c\x0c", 2));
    try std.testing.expect(scanned("  12\n\x0c  13\n\x0c", 2)); // page numbers only
    try std.testing.expect(!scanned("hello page one\n\x0c", 1));
}

test "read: an image goes to the model's next message; the advisor's files never attach one" {
    defer image.dropSeen();
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var pb: [128]u8 = undefined;
    const f = try std.fmt.bufPrint(&pb, "{s}/dot.gif", .{d});
    var out = Buf.init(1 << 20);
    defer out.free();
    try t.expect(write(f, &.{"GIF89a"}, &out));
    out.reset();
    try advisorPrompt("q", &.{.{ .v = f }}, &out);
    try t.expect(std.mem.indexOf(u8, out.items(), "dot.gif: image/gif, 6 bytes; not attached here") != null);
    try t.expectEqual(@as(usize, 0), image.seenCount());
    out.reset();
    try t.expect(try read(f, 1, null, &out, true));
    try t.expect(std.mem.endsWith(u8, out.items(), "dot.gif: image/gif, 6 bytes; the image is attached below" ++ image.unsure)); // the model list did not say
    try t.expectEqual(@as(usize, 1), image.seenCount());
}

test "AWL_SANDBOX_HIDE: read, write and edit refuse the hidden paths and links to them, with or without the sandbox" {
    ui.quiet = true;
    var db: [64]u8 = undefined;
    const d = tmpdir(&db);
    var cb: [512]u8 = undefined;
    var out = Buf.init(1 << 20);
    _ = try run("bash", try std.fmt.bufPrint(&cb, "{{\"command\":\"cd {s} && rm -rf hp && mkdir -p hp/keys && echo SECRET >hp/secret.txt && echo KEY >hp/keys/a && ln -s secret.txt hp/link && ln -s keys hp/klink && echo fine >hp/ok.txt && touch hp/a1 hp/a2\"}}", .{d}), &out);
    var pb: [128]u8 = undefined;
    const proj = try std.fmt.bufPrint(&pb, "{s}/hp", .{d});
    const saved = .{ sandbox.root, sys.envp };
    var hwb: [4400]u8 = undefined;
    defer {
        sandbox.root = saved[0];
        sys.envp = &.{};
        _ = sandbox.findHidden(&hwb);
        sys.envp = saved[1];
    }
    sandbox.root = proj;
    sys.envp = &.{"AWL_SANDBOX_HIDE=secret.txt:keys"};
    try t.expect(sandbox.findHidden(&hwb) == null);
    _ = try run("bash", try std.fmt.bufPrint(&cb, "{{\"command\":\"cd {s} && ln secret.txt hardlink\"}}", .{proj}), &out); // (made since: the same file)
    var fb: [64]u8 = undefined;
    var ab: [512]u8 = undefined;
    for ([_]bool{ false, true }) |e| {
        sandbox.enforce = e;
        defer sandbox.enforce = false;
        for ([_][]const u8{ "secret.txt", "link", "hardlink", "keys/a", "klink/a" }) |f| {
            out.reset();
            try t.expect(!(try run("read", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}/{s}\"}}", .{ proj, f }), &out)).ok);
            try t.expect(std.mem.indexOf(u8, out.items(), "is hidden by AWL_SANDBOX_HIDE") != null);
            out.reset();
            try t.expect(!(try run("write", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}/{s}\",\"content\":\"planted\"}}", .{ proj, f }), &out)).ok);
            try t.expect(std.mem.indexOf(u8, out.items(), "is hidden by AWL_SANDBOX_HIDE") != null);
            out.reset();
            try t.expect(!(try run("edit", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}/{s}\",\"old_string\":\"SECRET\",\"new_string\":\"planted\"}}", .{ proj, f }), &out)).ok);
            try t.expect(std.mem.indexOf(u8, out.items(), "is hidden by AWL_SANDBOX_HIDE") != null);
        }
        out.reset();
        try t.expect(!write(try std.fmt.bufPrint(&ab, "{s}/keys/new/b", .{proj}), &.{"x"}, &out)); // no folder made in one either
        try t.expect(std.mem.indexOf(u8, out.items(), "is hidden by AWL_SANDBOX_HIDE") != null);
        out.reset();
        try t.expect((try run("read", try std.fmt.bufPrint(&ab, "{{\"path\":\"{s}/ok.txt\"}}", .{proj}), &out)).ok);
    }
    try t.expectEqualStrings("SECRET\n", try sys.readFile(try std.fmt.bufPrint(&ab, "{s}/secret.txt", .{proj}), &fb));
    try t.expect(!sys.exists(try std.fmt.bufPrint(&ab, "{s}/keys/new", .{proj})));
    // links made since awl started stop commands, every one named; the user's own from before do not
    _ = try run("bash", try std.fmt.bufPrint(&cb, "{{\"command\":\"cd {s} && rm hardlink\"}}", .{proj}), &out);
    sys.envp = &.{"AWL_SANDBOX_HIDE=klink:a1:a2"};
    try t.expect(sandbox.findHidden(&hwb) == null);
    try t.expect(sandbox.hideProblem() == null);
    _ = try run("bash", try std.fmt.bufPrint(&cb, "{{\"command\":\"cd {s} && rm a1 a2 && ln -s ok.txt a1 && ln -s keys a2\"}}", .{proj}), &out);
    const why = sandbox.hideProblem() orelse return error.TestExpectedProblem;
    try t.expect(std.mem.indexOf(u8, why, "a1 is a symbolic link") != null and std.mem.indexOf(u8, why, "a2 is a symbolic link") != null);
    try t.expect(std.mem.indexOf(u8, sandbox.hideLinks(), "klink leads to keys") != null);
    // the user's own link removed (a folder in its place, where the user would write), a hidden path
    // gone: no commands either
    _ = try run("bash", try std.fmt.bufPrint(&cb, "{{\"command\":\"cd {s} && rm a1 a2 klink && mkdir klink\"}}", .{proj}), &out);
    const why2 = sandbox.hideProblem() orelse return error.TestExpectedProblem;
    try t.expect(std.mem.indexOf(u8, why2, "klink that was there when awl started was removed or replaced") != null);
    try t.expect(std.mem.indexOf(u8, why2, "/a1 is hidden but no longer there") != null);
    // a hidden folder with a link or a second name in it: awl does not start
    _ = try run("bash", try std.fmt.bufPrint(&cb, "{{\"command\":\"cd {s} && mkdir -p f1/d f2/d && ln -s ../../ok.txt f1/d/l && ln ok.txt f2/d/h\"}}", .{proj}), &out);
    for ([_][*:0]const u8{ "AWL_SANDBOX_HIDE=f1", "AWL_SANDBOX_HIDE=f2" }, [_][]const u8{ "/f1/d/l in a hidden folder is a symbolic link", "/f2/d/h has another name (hard link)" }) |en, want| {
        sys.envp = &.{en};
        const bad = sandbox.findHidden(&hwb) orelse return error.TestExpectedRefusal;
        try t.expect(std.mem.indexOf(u8, bad, want) != null and std.mem.endsWith(u8, bad, "awl does not start until then"));
    }
    // a link whose text has ".." (a command could swap the folder before it): awl does not start
    _ = try run("bash", try std.fmt.bufPrint(&cb, "{{\"command\":\"cd {s} && ln -s keys/../ok.txt dl && ln -s dl dl2\"}}", .{proj}), &out);
    for ([_][*:0]const u8{ "AWL_SANDBOX_HIDE=dl", "AWL_SANDBOX_HIDE=dl2" }) |en| {
        sys.envp = &.{en};
        const bad = sandbox.findHidden(&hwb) orelse return error.TestExpectedRefusal;
        try t.expect(std.mem.indexOf(u8, bad, "/dl, which leads on through another link or a \"..\"") != null);
    }
}

test "fetch: where a redirect leads, from a page with a query too" {
    for ([_][3][]const u8{
        .{ "http://h:1/login?next=/a/b", "home", "http://h:1/home" },
        .{ "http://h/dir/list", "?page=2", "http://h/dir/list?page=2" },
        .{ "http://h/dir/list?page=1/2", "?page=2", "http://h/dir/list?page=2" },
        .{ "http://h/dir/list?x=/y", "next/z", "http://h/dir/next/z" },
        .{ "http://h", "a", "http://h/a" },
        .{ "http://h", "?q", "http://h/?q" },
        .{ "http://h?x=/1", "a", "http://h/a" },
        .{ "http://h?x=/1", "/a?b", "http://h/a?b" },
        .{ "https://h/a?b", "//other/c", "https://other/c" },
        .{ "https://h/a", "HTTP://other/c", "HTTP://other/c" },
        .{ "http://h/a", "/login?next=https://x", "http://h/login?next=https://x" },
        .{ "http://h/a/b/c", "../g", "http://h/a/g" },
        .{ "http://h/a/b/c?q=/../x", "./g?y=/a/../b", "http://h/a/b/g?y=/a/../b" },
        .{ "http://h/a/b/c", "..", "http://h/a/" },
        .{ "http://h/a/b/c", ".", "http://h/a/b/" },
        .{ "http://h/a/b/c", "../../../../g/", "http://h/g/" },
        .{ "http://h/a/b/c", "/x/./y/../z", "http://h/x/z" },
        .{ "http://h/a/b/c", "//o/x/../y", "http://o/y" },
        .{ "http://h/a/b/c", "https://o/x/../..#s", "https://o/#s" },
        .{ "http://h/a/b/c", "..g/.h", "http://h/a/b/..g/.h" },
        .{ "http://h/a/b/c?q", "#s", "http://h/a/b/c?q#s" },
        .{ "http://h", "#s", "http://h#s" },
        .{ "http://h/a/b/c", "g#s/../t", "http://h/a/b/g#s/../t" },
        .{ "http://h/a/b/c", "https://o", "https://o" },
    }) |c| {
        var b: [64]u8 = undefined;
        try t.expectEqualStrings(c[2], try redirectUrl(&b, c[0], c[1]));
    }
}

test "fetch: a redirect whose URL does not fit is an error, not a cut URL" {
    var small: [8]u8 = undefined;
    try t.expectError(error.NoSpaceLeft, redirectUrl(&small, "http://h/", "a"));
}

test "fetch: a redirect to another site is not followed unless the network runs without asking" {
    try t.expect(redirectOk("https://example.com/a", "https://EXAMPLE.com/b?x", false));
    try t.expect(redirectOk("https://example.com", "https://example.com/", false));
    try t.expect(!redirectOk("https://example.com/a", "https://evil.example/b", false));
    try t.expect(!redirectOk("https://example.com/a", "http://example.com/a", false)); // scheme
    try t.expect(!redirectOk("http://example.com/a", "http://example.com:8080/a", false)); // port
    try t.expect(!redirectOk("https://example.com/a", "http://169.254.169.254/latest", false));
    try t.expect(!redirectOk("https://example.com@evil.example/", "https://example.com/", false));
    try t.expect(redirectOk("https://example.com/a", "http://127.0.0.1/", true));
    try t.expectEqualStrings("https://h:1", origin("https://h:1?q#f"));
    try t.expectEqualStrings("", origin("/relative"));
}
