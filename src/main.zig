const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const http = @import("http.zig");
const llm = @import("llm.zig");
const tools = @import("tools.zig");
const ui = @import("ui.zig");
const agent = @import("agent.zig");
const Buf = @import("buf.zig").Buf;
const session = @import("session.zig");
const tui = @import("tui.zig");
const update = @import("update.zig");
const bufm = @import("buf.zig");
const agents = @import("agents.zig");
const summary = @import("summary.zig");
const auth = @import("auth.zig");
const herdr = @import("herdr.zig");
const settings = @import("settings.zig");
const acp = @import("acp.zig");
const contain = @import("contain.zig");

const build_options = @import("build_options");
pub const version = build_options.version;
/// "0.1.0 (8d7c9ae)": the version and the commit this binary was built from.
pub const version_line = version ++ " (" ++ build_options.commit[0..@min(7, build_options.commit.len)] ++ ")";

// Release builds drop std's stack-trace machinery (DWARF, ELF, Io): it was most of the binary.
pub const panic = std.debug.FullPanic(panicked);
pub const std_options: std.Options = .{ .enable_segfault_handler = false, .signal_stack_size = null };
var own_pid: linux.pid_t = 0;
var first_panic: ?[]const u8 = null;
var after_panic: []const *const fn () void = &.{ &tui.restore, &tui.everythingOff, &sayCause, &session.writeLate, &tools.stopForeground, &tools.killJobs };
fn panicked(msg: []const u8, from: ?usize) noreturn {
    if (first_panic == null) contain.goBack(msg);
    if (@import("builtin").mode == .Debug) std.debug.defaultPanic(msg, from);
    shortPanic(msg, from);
}

fn shortPanic(msg: []const u8, _: ?usize) noreturn {
    ui.crashed = true;
    if (linux.getpid() != own_pid) after_panic = if (first_panic == null) &.{&sayCause} else &.{};
    first_panic = first_panic orelse msg;
    while (after_panic.len > 0) {
        const step = after_panic[0];
        after_panic = after_panic[1..];
        step();
    }
    sys.exit(134);
}

fn sayCause() void {
    for ([_][]const u8{ "awl: panic: ", first_panic.?, "\n" }) |s| sys.show(sys.stderr, s);
}

fn notSaved() void {
    ui.note("this conversation is not being saved: awl cannot write {s} (no permission, or the disk is full); awl log and -c will not have it{s}", .{
        if (session.path.len > 0) session.path else "a session file (no HOME)",
        if (session.late.len > 0) ", unless there is room again before it ends" else "",
    });
}

const about =
    \\awl is a coding agent for the Linux terminal. By default it runs commands in a sandbox.
    \\
    \\  awl                             work with it in this folder
    \\  awl -p "explain this project"   one answer, then exit
    \\  awl setup                       check this machine, and keep your model server's address and key
    \\
    \\
;
const usage =
    \\usage: awl [-p PROMPT] [-c | -r FILE] [--model M] [--deadline S] [--budget-tokens N] [--full]
    \\       awl setup                   what awl needs here, what is missing and the step for it (awl setup -h)
    \\       awl update                  replace this awl with the latest release (/update in awl also starts it again)
    \\       awl acp [OPTION] …          work for an editor (Zed, JetBrains) over the Agent Client Protocol (docs/acp.md)
    \\       awl log [DAY | SESSION] …   what awl did: every session, or one as a timeline (awl log -h)
    \\  -p PROMPT   run once and print the reply (no TUI); also --print, --prompt
    \\  -c          continue the latest session started in this directory; also --continue
    \\  -r FILE     resume a session file; also --conversation FILE
    \\  --model M   the model (AWL_MODEL)
    \\  --effort E  reasoning effort (AWL_REASONING): minimal, low, medium, high, xhigh, off; /effort changes it in a session
    \\  --deadline S  seconds a run may take (AWL_DEADLINE): a wrap-up note at 80%, then a final report
    \\  --budget-tokens N  tokens a run may use, prompts and replies, subagents too (AWL_BUDGET_TOKENS): the same
    \\  --output-format text|json  with -p: the reply as text, or one JSON result line on stdout
    \\  --dangerously-skip-permissions  run without asking (AWL_MODE=auto; network still asks)
    \\  --full      full-screen mode (also AWL_FULL=1, or /full)
    \\  --bg        with -p: run as a background agent (the TUI's ← view starts these)
    \\  --trust     load this repository's own AGENTS.md, skills and prompt files for this run; the
    \\              TUI asks, and an answer of "always" is kept in ~/.config/awl/trusted
    \\  --sub       run as a subagent (the agent tool starts these), the prompt on stdin or -p: only the final reply on stdout
    \\  --version   print "awl VERSION (COMMIT)": the build's version and git commit
    \\  quota [doctor] [--window 24h|7d|30d] [--json]  what your model accounts used and have left (docs/quota.md)
    \\env, or a line each in ~/.config/awl/settings (the environment wins; AWL_SETTINGS=off: the file is not read):
    \\     AWL_URL (http:// or https://, name or address; gcp: Vertex AI in the accounts file's project)
    \\     AWL_ACCOUNTS (the accounts file for /quota and AWL_URL=gcp, or off; default ~/.config/awl/accounts.json)
    \\     AWL_CA_FILE (PEM bundle for https) AWL_KEY_CMD (prints a token; run again when it expires)
    \\     AWL_AGY (the agy tool: path to Antigravity's agy CLI, or off; docs/agy.md) AWL_AGY_MODEL AWL_AGY_MODELS
    \\     AWL_MCP (MCP servers' config file, or off; docs/settings.md) AWL_MCP_TIMEOUT (s, default 60)
    \\     AWL_MODEL AWL_KEY AWL_MODE AWL_REASONING AWL_MAX_TOKENS
    \\     AWL_MAX_STEPS (model calls per prompt, default 10000: a guard against a run that never ends)
    \\     AWL_RETRIES AWL_TIMEOUT (s without data from the model, default 600; 0: none)
    \\     AWL_DEADLINE (--deadline; or @UNIX_TIME) AWL_DEADLINE_WRAP (its wrap-up note's %, default 80)
    \\     AWL_BUDGET_TOKENS (--budget-tokens) AWL_METER (full: the run's tokens after each tool result)
    \\     AWL_PRICE=IN,CACHED,OUT (dollars per million tokens: with AWL_METER=full, the run's cost too)
    \\     AWL_CTX (context window in tokens, when the server does not report it)
    \\     AWL_SYSTEM (FILE: the system prompt instead of the built-in one; default ~/.config/awl/SYSTEM.md, if there)
    \\     AWL_PROFILE (auto: by model id; off; FILE: its text is added to the system prompt;
    \\       unset, ~/.config/awl/APPEND_SYSTEM.md is, if there)
    \\     AWL_AGENTS (off) AWL_WELCOME (auto, vector, ascii, text, off: one line)
    \\     AWL_ADVISOR (a stronger model the advisor tool asks) AWL_ADVISOR_URL (its server)
    \\     AWL_ADVISOR_KEY AWL_ADVISOR_KEY_CMD AWL_ADVISOR_CMD (a headless command instead: prompt on stdin)
    \\     AWL_ADVISOR_MAX (advisor calls per prompt, default 3; docs/advisor.md)
    \\     AWL_MODELS (Ctrl-P cycles) AWL_STATUS (model,ctx,mode,view,think,tokens,branch,dir,session,agents or off)
    \\     AWL_SANDBOX (off: no sandbox; docker: a Docker container; on: -p runs where it cannot start, commands refused; docs/safety.md) AWL_SANDBOX_NET (on: every command gets the network) AWL_SANDBOX_WRITE=dir:dir
    \\     AWL_SANDBOX_IMAGE AWL_SANDBOX_MEMORY AWL_SANDBOX_CPUS AWL_SANDBOX_PIDS AWL_SANDBOX_FILE_SIZE AWL_SANDBOX_TMP (docker's limits)
    \\     AWL_DOCKER_PLATFORM_OK (1: run a docker image of another architecture, emulated and slow)
    \\     AWL_SANDBOX_HOME=path:path (more of your home folder that the model may read)
    \\     AWL_SANDBOX_HIDE=path:path (files and folders of the project hidden from the model)
    \\     AWL_APPROVE (safe: commands awl knows to destroy nothing run without asking; docs/safety.md)
    \\     AWL_NETWORK (off: refuse commands that ask for the network, without asking anyone)
    \\     AWL_REDACT (off: send credentials found in tool output to the model as they are)
    \\     AWL_VISION (0: read refuses images, for a model without vision)
    \\     AWL_SANDBOX_SOCKETS=path:path (sockets that commands may still reach)
    \\     AWL_SUMMARY=FILE (with -p: write a JSON summary of the run there; docs/embedding.md)
    \\     AWL_THINK_BUDGET=N (SGLang --enable-strict-thinking: cap reasoning per reply)
    \\     AWL_THINK_MAX=N (any server: stop a reply that thinks past N tokens, then act)
    \\     AWL_THINKING (off: ask the chat template for no thinking on every request)
    \\     AWL_REPEAT (off: let a reply stuck repeating itself run on to the token limit)
    \\     AWL_KEEP_REASONING (N: send only the newest N turns' reasoning back; 0: none)
    \\     AWL_SWITCH_REASONING (keep: old reasoning crosses /model; drop: strip it; default keep)
    \\     AWL_PLAN (on: bash takes `then`, commands awl runs next while their guards hold)
    \\     AWL_CHANGES (on: after a command, list files it created, changed or deleted)
    \\     AWL_VIEW (compact, normal, detailed or behind: how much of the work shows; Ctrl-O cycles)
    \\     AWL_THINK_VIEW (off, peek or full: how much reasoning shows; default: the view's)
    \\     AWL_THINK_ROWS (reasoning rows at most in peek, 0: off; default: from the window's height)
    \\     AWL_ANIMATE (off: the marks of what runs stand still)
    \\     AWL_ELIDE (on: trim old tool outputs from 60%; default off, so the cache prefix lasts to the reset)
    \\     AWL_RESET_AT=N (context reset at N% of the window, 50 to 95; default 85)
    \\     AWL_DEBUG_KEYS=FILE (log raw input, escaped: for keyboard / paste problems)
    \\     AWL_NOTIFY (off: no desktop notifications; N: seconds a turn must run first, default 15)
    \\     AWL_TOOL_DIR (desktop helpers like notify-send: looked for here, then /usr/local/bin, /usr/bin, /bin; never PATH)
    \\     AWL_COPY_SELECT (off: a selection in awl's terminal does not go on the clipboard)
    \\     AWL_UPDATES (off: do not ask GitHub once a day whether there is a newer awl)
    \\     AWL_TITLE (off: leave the terminal title alone) NO_COLOR (any value: no colors)
    \\
;

pub const help = about ++ usage;

/// A numeric setting: unset gives `default`; anything but a whole number is exit 2.
fn num(comptime name: []const u8, comptime T: type, default: T) T {
    const s = sys.getenv(name) orelse return default;
    return std.fmt.parseInt(T, s, 10) catch die(name ++ " must be a whole number, not \"{s}\"", .{s});
}

/// AWL_ADVISOR*: the model (or headless command) the advisor tool asks; checked at start, as AWL_MODE is.
fn advisorSettings() void {
    const getenv = struct { // a blank value is unset
        fn f(name: []const u8) ?[]const u8 {
            const v = sys.getenv(name) orelse return null;
            return if (std.mem.trim(u8, v, " \t").len == 0) null else v;
        }
    }.f;
    const t = &tools.advisor;
    t.model = getenv("AWL_ADVISOR");
    t.cmd = getenv("AWL_ADVISOR_CMD");
    t.server = .{ .url = getenv("AWL_ADVISOR_URL"), .key = getenv("AWL_ADVISOR_KEY"), .key_cmd = getenv("AWL_ADVISOR_KEY_CMD") };
    t.max = num("AWL_ADVISOR_MAX", usize, 3);
    if (t.server.url) |u| {
        if (t.model == null) die("AWL_ADVISOR_URL needs AWL_ADVISOR, the advisor's model", .{});
        _ = http.parseUrl(u) catch die("AWL_ADVISOR_URL must look like http://127.0.0.1:12434 or https://host/prefix", .{});
    }
}

fn die(comptime f: []const u8, a: anytype) noreturn {
    if (sys.on_quit) |back| back();
    herdr.release();
    ui.err(f, a);
    acp.failedToStart();
    summary.write(.error_, 2, session.path, &tools.files_changed, version_line);
    sys.exit(2);
}

/// A copy of the argument, which is then blanked in place: anyone can read awl's command line (ps), and with no
/// sandbox a model's `pkill -f NAME` matches it, so a prompt that names NAME would end awl.
fn takeArg(arg: [*:0]const u8) []const u8 {
    const s = std.mem.span(@constCast(arg));
    var b = bufm.Buf.init(s.len);
    b.add(s);
    @memset(s, 0);
    return b.items();
}

pub fn main(init: std.process.Init.Minimal) u8 {
    const rc = run(init);
    update.restartIfAsked();
    sys.exit(rc);
}

fn run(init: std.process.Init.Minimal) u8 {
    sys.fillClosedStandard();
    sys.keepInherited();
    tui.bigBuffersLazy();
    sys.envp = @ptrCast(init.environ.block.slice);
    const argv = init.args.vector;
    sys.argv = argv;

    if (argv.len > 1 and std.mem.eql(u8, std.mem.span(argv[1]), "setup")) return @import("setup.zig").main(argv[2..]);
    if (argv.len > 1 and std.mem.eql(u8, std.mem.span(argv[1]), "update")) return update.main(argv[2..]);
    // `awl log …` reads session files and needs nothing else: no model, no sandbox, no terminal setup.
    if (argv.len > 1 and std.mem.eql(u8, std.mem.span(argv[1]), "log")) return if (settings.stopsCommand(agent.projectRoot(tools.workdir()))) 2 else @import("log.zig").main(argv[2..]);
    // Inside a Docker sandbox (AWL_SANDBOX=docker), awl is the container's first process and each command's runner.
    if (argv.len > 1 and std.mem.eql(u8, std.mem.span(argv[1]), "sandbox-hold")) return @import("docker.zig").holdMain();
    if (argv.len > 1 and std.mem.eql(u8, std.mem.span(argv[1]), "sandbox-exec")) return @import("docker.zig").execMain(argv[2..], init.environ.block.slice.ptr);
    // `awl quota …` reads the accounts' usage APIs: nothing else either.
    if (argv.len > 1 and std.mem.eql(u8, std.mem.span(argv[1]), "quota")) return if (settings.stopsCommand(agent.projectRoot(tools.workdir()))) 2 else @import("quota.zig").main(argv[2..]);

    if (argv.len > 1 and std.mem.eql(u8, std.mem.span(argv[1]), "acp")) return @import("acphost.zig").main(argv[2..], version);

    own_pid = linux.getpid();
    var prompt: ?[]const u8 = null;
    var resume_path: ?[]const u8 = null;
    var cont = false;
    var idle = false;
    var bg = false;
    var typed = false;
    var want_model: ?[]const u8 = null;
    var json = false;
    var skip_perms = false;
    var trust = false;
    var deadline: ?[]const u8 = null;
    var budget: ?[]const u8 = null;
    const t_start = sys.nowNs(); // -p: AWL_DEADLINE counts from here, startup included
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a = std.mem.span(argv[i]);
        const eq = std.mem.eql;
        const value = i + 1 < argv.len;
        if (eq(u8, a, "--version")) {
            sys.writeAll(sys.stdout, "awl " ++ version_line ++ "\n") catch {};
            return 0;
        } else if ((eq(u8, a, "-p") or eq(u8, a, "--print") or eq(u8, a, "--prompt")) and value) {
            i += 1;
            prompt = takeArg(argv[i]);
        } else if ((eq(u8, a, "-r") or eq(u8, a, "--conversation") or eq(u8, a, "--resume")) and value) {
            i += 1;
            resume_path = std.mem.span(argv[i]);
        } else if (eq(u8, a, "--model") and value) {
            i += 1;
            want_model = std.mem.span(argv[i]);
        } else if (eq(u8, a, "--deadline") and value) {
            i += 1;
            deadline = std.mem.span(argv[i]);
        } else if (eq(u8, a, "--budget-tokens") and value) {
            i += 1;
            budget = std.mem.span(argv[i]);
        } else if (eq(u8, a, "--effort") and value) {
            i += 1;
            agent.effort = std.mem.span(argv[i]);
        } else if (eq(u8, a, "--output-format") and value) {
            i += 1;
            const f = std.mem.span(argv[i]);
            if (eq(u8, f, "json")) json = true else if (!eq(u8, f, "text")) {
                sys.writeAll(sys.stderr, "awl: --output-format takes text or json (stream-json is not supported; AWL_SUMMARY=FILE writes a JSON summary of a run)\n") catch {};
                return 2;
            }
        } else if (eq(u8, a, "--dangerously-skip-permissions")) {
            skip_perms = true; // network use still asks: the sandbox decides that, not a flag
        } else if (eq(u8, a, "-c") or eq(u8, a, "--continue")) {
            cont = true;
        } else if (eq(u8, a, "--full")) {
            tui.start_full = true;
        } else if (eq(u8, a, "--bg")) {
            bg = true;
        } else if (eq(u8, a, "--typed")) {
            typed = true;
        } else if (eq(u8, a, "--trust")) {
            trust = true;
        } else if (eq(u8, a, "--sub")) {
            tools.subagent = true;
        } else if (eq(u8, a, "--acp-session")) {
            acp.on = true;
        } else if (eq(u8, a, "--idle-rss")) {
            idle = true;
        } else if (eq(u8, a, "-h") or eq(u8, a, "--help")) {
            sys.writeAll(sys.stdout, help) catch {};
            return 0;
        } else {
            sys.writeAll(sys.stderr, usage) catch {};
            return 2;
        }
    }
    if ((cont and resume_path != null) or (prompt != null and prompt.?.len == 0)) { // -c with -r; an empty prompt
        sys.writeAll(sys.stderr, usage) catch {};
        return 2;
    }

    if (acp.on) {
        if (prompt != null or resume_path != null or cont or bg or typed or tools.subagent or json) {
            sys.show(sys.stderr, usage);
            return 2;
        }
        if (!acp.takeRequest()) return 2;
        resume_path = acp.resumes();
    }

    var stdin_b = Buf.init(1 << 30);
    if ((tools.subagent or typed) and prompt == null) { // the agent tool sends the prompt on stdin: no argv limit, not in /proc/PID/cmdline
        while (true) {
            const dst = stdin_b.extend(1 << 16);
            const n = sys.read(0, dst) catch |e| die("the prompt on stdin broke off ({s}): not started", .{@errorName(e)});
            stdin_b.truncate(stdin_b.len - (dst.len - n));
            if (n == 0) break;
        }
        if (stdin_b.len > 0) prompt = stdin_b.items();
        if (typed) _ = linux.ftruncate(0, 0);
    }
    if ((bg or json or tools.subagent) and prompt == null) {
        sys.writeAll(sys.stderr, usage) catch {};
        return 2;
    }
    const cwd = tools.workdir();
    settings.load(agent.projectRoot(cwd));
    if (prompt != null and !bg and !tools.subagent) summary.path = sys.getenv("AWL_SUMMARY"); // the summary is the parent's
    sys.setupSignals();
    tools.detect();
    ui.oneshot = prompt != null;
    sys.stderr_can_be_given_up = ui.oneshot;
    ui.json_out = json or tools.subagent; // a subagent's replies stay off stdout until the last one
    agents.enabled = (prompt == null and !acp.on) or bg or tools.subagent; // plain -p (scripts, benchmarks) leaves no status file
    agents.kind = if (bg) .bg else if (tools.subagent) .sub else .tui;
    ui.color = !ui.oneshot and sys.isatty(sys.stdout);
    // no-color.org: any non-empty NO_COLOR turns hues off.
    ui.no_color = if (sys.getenv("NO_COLOR")) |v| v.len > 0 else false;
    @import("look.zig").mono = ui.no_color;
    ui.loadTheme();
    if (settings.trouble.len > 0) die("{s}", .{settings.trouble});
    if (settings.unused.len > 0) ui.note("{s}", .{settings.unused});

    @import("sandbox.zig").setup(agent.projectRoot(cwd));
    @import("personal.zig").find(agent.projectRoot(cwd));
    @import("gitlogin.zig").remember();
    const mcp = @import("mcp.zig");
    mcp.hide(); // awl's settings are locked, or known not to be, before any of them is read
    @import("agy.zig").find(); // after the sandbox: an agy the model's commands can write is skipped

    const quota = @import("quota.zig");
    quota.load(); // after the sandbox: an accounts file the model's commands can write is not read
    var url_s = sys.getenv("AWL_URL") orelse settings.default_url;
    if (std.mem.eql(u8, url_s, "gcp")) url_s = quota.vertexUrl() orelse {
        var hb = Buf.init(4096);
        quota.setupHint(&hb);
        die("AWL_URL=gcp: {s}", .{hb.items()});
    };
    agent.cfg = .{ .url = http.parseUrl(url_s) catch die("AWL_URL must look like http://127.0.0.1:12434 or https://host/prefix", .{}) };
    const want = want_model orelse sys.getenv("AWL_MODEL");
    http.resolve(&agent.cfg.url) catch |e| die("cannot resolve {s} ({s})", .{ agent.cfg.url.name, http.unresolved(e) });
    var key_b: [512]u8 = undefined;
    if (!auth.init(agent.cfg.url, &agent.cfg.key, gatewayKey(&key_b))) die("no token for {s}: {s}", .{ agent.cfg.url.name, auth.detail });
    // Numeric settings: a value that is not a whole number is a mistake, not a default (exit 2,
    // like a bad AWL_MODE), so an embedder's typo cannot run 10000 steps or 65536 tokens unnoticed.
    llm.think_max = 4 *| num("AWL_THINK_MAX", usize, 0);
    agent.max_steps = num("AWL_MAX_STEPS", usize, agent.default_max_steps);
    if (agent.max_steps == 0) die("AWL_MAX_STEPS must be at least 1", .{});
    agent.max_retries = num("AWL_RETRIES", u32, 5);
    agent.retries_set = sys.getenv("AWL_RETRIES") != null;
    agent.reset_at = num("AWL_RESET_AT", u64, 85);
    if (agent.reset_at < 50 or agent.reset_at > 95) die("AWL_RESET_AT must be 50 to 95 (percent of the window)", .{});
    _ = num("AWL_MAX_TOKENS", u32, 65536); // agent.zig reads it again (0: no cap)
    _ = num("AWL_THINK_BUDGET", u32, 0); // agent.zig reads it again
    if (deadline orelse sys.getenv("AWL_DEADLINE")) |d| {
        const at = d.len > 0 and d[0] == '@';
        const v = std.fmt.parseInt(u32, d[@intFromBool(at)..], 10) catch die("AWL_DEADLINE (--deadline) must be whole seconds or @UNIX_TIME, not \"{s}\"", .{d});
        if (at and v == 0) die("AWL_DEADLINE (--deadline) must be whole seconds or @UNIX_TIME, not \"{s}\"", .{d});
        if (at) agent.deadline_at = v else agent.deadline_s = v;
    }
    agent.deadline_wrap = num("AWL_DEADLINE_WRAP", u64, 80);
    if (agent.deadline_wrap > 100) die("AWL_DEADLINE_WRAP must be 0 to 100 (percent)", .{});
    if (prompt != null) agent.deadline_from = t_start;
    if (budget orelse sys.getenv("AWL_BUDGET_TOKENS")) |b|
        agent.budget_tokens = std.fmt.parseInt(u32, b, 10) catch die("AWL_BUDGET_TOKENS (--budget-tokens) must be a whole number of tokens, not \"{s}\"", .{b});
    if (sys.getenv("AWL_METER")) |s| {
        if (std.mem.eql(u8, s, "full")) agent.meter_full = true else if (!std.mem.eql(u8, s, "short")) die("AWL_METER must be short or full, not \"{s}\"", .{s});
    }
    if (sys.getenv("AWL_PRICE")) |s| agent.price = agent.parsePrice(s) orelse die("AWL_PRICE must be three prices in dollars per million tokens, input,cached,output (such as 0.5,0.05,2), not \"{s}\"", .{s});
    const timeout_s = num("AWL_TIMEOUT", u32, 600);
    http.idle_ms = if (timeout_s == 0) -1 else @as(i32, @intCast(@min(timeout_s, 2_000_000))) * 1000;
    tui.keylog_path = sys.getenv("AWL_DEBUG_KEYS");
    if (sys.getenv("AWL_THINKING")) |s| agent.thinking = !std.mem.eql(u8, s, "off");
    if (sys.getenv("AWL_PLAN")) |s| @import("plan.zig").on = std.mem.eql(u8, s, "on");
    if (sys.getenv("AWL_CHANGES")) |s| @import("undo.zig").changes_on = std.mem.eql(u8, s, "on");
    if (sys.getenv("AWL_REPEAT")) |s| llm.repeat_on = !std.mem.eql(u8, s, "off");
    agent.ask_names = prompt != null and !bg and !tools.subagent;
    agent.keep_reasoning = if (sys.getenv("AWL_KEEP_REASONING")) |s| (if (std.mem.eql(u8, s, "off")) 0 else if (std.mem.eql(u8, s, "on")) std.math.maxInt(usize) else num("AWL_KEEP_REASONING", usize, 0)) else std.math.maxInt(usize);
    if (sys.getenv("AWL_SWITCH_REASONING")) |s| {
        if (std.mem.eql(u8, s, "keep")) agent.switch_drop = false else if (std.mem.eql(u8, s, "drop")) agent.switch_drop = true else die("AWL_SWITCH_REASONING must be keep or drop, not \"{s}\"", .{s});
    }
    if (sys.getenv("AWL_THINK_ROWS") != null) ui.think_rows = @min(num("AWL_THINK_ROWS", usize, 0), 64);
    if (sys.getenv("AWL_ANIMATE")) |v| @import("look.zig").animate = !std.mem.eql(u8, v, "off");
    if (sys.getenv("AWL_VIEW")) |v| ui.view = std.meta.stringToEnum(ui.View, v) orelse die("AWL_VIEW must be compact, normal, detailed or behind, not \"{s}\"", .{v});
    ui.think_view = ui.viewThink(ui.view); // AWL_THINK_ROWS=0: the timer only
    if (sys.getenv("AWL_THINK_VIEW")) |v| {
        ui.think_view = std.meta.stringToEnum(ui.ThinkView, v) orelse die("AWL_THINK_VIEW must be off, peek or full, not \"{s}\"", .{v});
        ui.think_chosen = true;
    }
    if (sys.getenv("AWL_FULL")) |s| tui.start_full = tui.start_full or std.mem.eql(u8, s, "1");
    if (sys.getenv("AWL_MODE")) |s| tools.mode = tools.parseMode(s) orelse die("AWL_MODE must be ask (supervised), edits, auto, full or plan", .{});
    if (skip_perms) tools.mode = .auto;
    const can_answer = bg or prompt == null and !acp.on and !tools.subagent and sys.isatty(sys.stdin) and sys.isatty(sys.stdout);
    const personal = @import("personal.zig");
    const answers_itself = tools.subagent or idle;
    if (!skip_perms and !answers_itself and sys.getenv("AWL_MODE") == null) if (personal.place) |place| {
        if (!can_answer and !acp.on) stopPersonal(place, prompt != null, json);
        tools.mode = .ask;
        personal.defaulted = true;
    };
    const has_a_screen = prompt == null and can_answer;
    if (!has_a_screen and !acp.on and !answers_itself and !@import("sandbox.zig").enforce) sys.show(sys.stderr, "awl: no sandbox (AWL_SANDBOX=off): commands run unconfined\n");
    if (sys.getenv("AWL_APPROVE")) |s| if (s.len > 0) {
        tools.approve_safe = tools.parseApprove(s) orelse die("AWL_APPROVE must be safe or off, not \"{s}\"", .{s});
    };
    advisorSettings();

    // A repository's own AGENTS.md, skills (.agents/skills) and prompt files are text its authors
    // put in front of the model: they load in a trusted folder only. -p and --bg never ask.
    const skills = @import("skills.zig");
    if (!bg and !tools.subagent and !idle) herdr.start();
    trustProject(agent.projectRoot(cwd), cwd, trust, prompt == null and !idle and sys.isatty(sys.stdin) and sys.isatty(sys.stdout));
    // MCP servers: read the config now (nothing found costs a failed open), start them once the
    // model and the session are settled. A subagent has none. The config is hidden from commands
    // in every case.
    mcp.timeout_ms = @as(u64, @max(num("AWL_MCP_TIMEOUT", u32, 60), 1)) * 1000;
    // Under -p nobody can approve a call, so in any mode but Full access no server starts.
    if (prompt != null and !bg and tools.mode != .full) mcp.off_why = "awl -p in a mode other than Full access: nobody can approve a call, so no server starts" else if (!tools.subagent) mcp.load(agent.projectRoot(cwd));
    if (acp.on) acp.addServers();

    // The system prompt's files, before any request; after mcp.hide(), which keeps awl's config folder from commands.
    if (agent.loadPrompt()) |why| die("{s}", .{why});

    if (idle) { // budget probe: full startup minus the network
        agent.cfg.model = "idle";
        agent.init(cwd);
        var b: [32]u8 = undefined;
        sys.writeAll(sys.stdout, std.fmt.bufPrint(&b, "{d}\n", .{sys.peakRssKb()}) catch "0\n") catch {};
        return 0;
    }
    var model_b: [256]u8 = undefined;
    if (sys.isatty(sys.stderr)) {
        sys.settle = &slowServer;
        sys.settle_at = sys.nowNs() + std.time.ns_per_s;
    }
    if (prompt == null and !acp.on) tui.takeKeys();
    var no_server = false;
    const later = prompt == null and want != null and sys.isatty(sys.stdin) and sys.isatty(sys.stdout) and @import("listing.zig").ask(agent.cfg, want.?, &listed);
    const info: ?llm.ModelInfo = if (later) null else llm.pickModel(agent.cfg, want, &model_b) catch |e| switch (e) {
        error.Tls => noTls(@import("tls.zig").detail),
        error.Connect, error.Closed, error.Lost, error.Timeout => blk: {
            no_server = true;
            break :blk null;
        },
        else => null,
    };
    sys.settle_at = 0;
    if (want == null and info == null and llm.last_status == 401 and agent.cfg.key == null) die("{s}", .{llm.need_key});
    agent.cfg.model = want orelse if (info) |m| m.id else noModel(no_server);
    if (info) |m| agent.setWindow(m.ctx);
    if (info) |m| agent.listed_vision = m.vision;
    const ctx_override = num("AWL_CTX", u64, 0); // the server did not say, or said it for another model
    if (ctx_override > 0) agent.setWindow(ctx_override);
    tools.jobs_outlive = prompt != null and !bg and !tools.subagent and !@import("sandbox.zig").on;
    tools.interactive = acp.on or prompt == null and sys.isatty(sys.stdin) and sys.isatty(sys.stdout);
    agent.init(cwd);
    defer tools.killJobs();
    ui.cwd = cwd; // main's buffer lives as long as the program

    session.setMeta(agent.cfg.model, cwd);
    session.on_start = &agent.sessionStart;
    session.on_lost = &notSaved;
    var latest_b: [512]u8 = undefined;
    if (cont) { // the newest session started in this directory
        var one: [1]session.Entry = undefined;
        const l = session.list(cwd, &one);
        if (l.len == 0) die("no saved sessions for {s}", .{cwd});
        resume_path = session.pathOf(&l[0], &latest_b) orelse die("no saved sessions", .{});
    }
    if (resume_path) |p| {
        if (agents.busyElsewhere(p)) |o| die("that session is in use by another awl (pid {d}{s}); open awl and press ← to see it", .{ o.pid, if (o.kind == .bg) ", a background agent" else "" });
        var bb: [4500]u8 = undefined; // locked by an awl that keeps no status file (awl -p)
        const n = agent.resume_(p) catch |e| if (e == error.Busy) die("{s}", .{session.busyNote(p, &bb)}) else die("cannot read session {s}", .{p});
        if (!ui.oneshot) tui.sayResumed(p, n);
        if (session.filled > 0) ui.note("{d} call(s) had no result (awl was stopped while they ran): the model is told they may have run in part", .{session.filled});
    } else {
        session.create(session.start_meta);
    }
    defer session.dropView(); // the view is a copy for this run; the session file stays

    // With no session path its answers and messages would be read from files in the working directory, which
    // the model's commands can write.
    if (bg and session.path.len == 0) die("a background agent needs a session file: set HOME or XDG_STATE_HOME", .{});
    mcp.start();
    defer mcp.stop(); // servers never outlive awl (PDEATHSIG covers an exit without this)
    if (prompt != null and !bg) {
        var nb: [192]u8 = undefined;
        var ob: [96]u8 = undefined;
        if (skills.untrusted + skills.untrusted_prompts + skills.untrusted_agents > 0) sys.writeAll(sys.stderr, std.fmt.bufPrint(&nb, "awl: {s} of this repository not loaded: the folder is not trusted (--trust loads them)\n", .{skills.offText(&ob, skills.untrusted, skills.untrusted_prompts, skills.untrusted_agents)}) catch "") catch {};
        if (skills.notes().len > 0) sys.writeAll(sys.stderr, skills.notes()) catch {};
    }
    if (!tools.interactive and !tools.subagent and !acp.on and (bg or tools.mode != .ask or tools.approve_safe)) sayPersonal(bg);
    var ex = bufm.Buf.init(8 << 20);
    var desc = bufm.Buf.init(4096);
    const p = prompt orelse "";
    const prompts = @import("prompts.zig");
    var given = bufm.Buf.init(p.len);
    given.add(p);
    const text: @import("marked.zig").Text = if (typed) .{ .bytes = p } else @import("marked.zig").enter(given.items(), .typed);
    if (prompt != null) prompts.writer = if (tools.subagent) .model else .argument;
    const kind = if (p.len > 1 and p[0] == '/') (prompts.expandLine(agent.projectRoot(cwd), text, &ex, &desc) catch die("{s}", .{prompts.skill_refusal.items()})) else null;
    const sent = if (kind != null) ex.items() else prompts.withSkills(text, &ex) catch die("{s}", .{prompts.skill_refusal.items()});
    if (!bg and !json) agent.noteSkills();
    if (prompt != null and !bg and !tools.subagent) sandboxGate(json);
    agent.wait_jobs = prompt != null; // -p, --bg, --sub: nobody comes back for what still runs
    if (bg) {
        prompts.writer = .sent;
        return background(sent, if (typed) text else agent.no_prompt);
    }
    if (prompt != null) {
        defer agents.end(); // a subagent's status file goes when it does
        herdr.report(.working);
        defer herdr.release();
        const t0 = sys.nowNs();
        agent.user(sent, agent.no_prompt);
        const o = agent.run();
        tools.stopBgAll(); // a run at its limit does not wait for them; what they used is in its count
        if (json) jsonResult(o, t0);
        if (o == .done and sys.unsent == null and tools.jobs_outlive) tools.leaveJobs();
        if (tools.subagent and !json) _ = sys.answer(switch (o) { // the parent's tool result
            .done => agent.lastText(), // empty: the parent says it ended without an answer
            .max_steps => "the subagent reached its step limit (AWL_MAX_STEPS) before it answered",
            .deadline => if (agent.lastText().len > 0) agent.lastText() else "the subagent stopped at its deadline (AWL_DEADLINE) before it answered",
            .budget => if (agent.lastText().len > 0) agent.lastText() else "the subagent stopped at its token budget (AWL_BUDGET_TOKENS) before it answered",
            .cancelled => "the subagent was stopped",
            .failed => summary.lastError(),
        });
        const cut_answer = "stdout did not take the whole answer: {s}";
        if (sys.unsent) |why| if (o == .done) ui.err(cut_answer, .{why}) else ui.warn(cut_answer, .{why}) else if (sys.unsent_before) |why| ui.warn("stdout did not take all of the text before the answer: {s}", .{why});
        const rc: u8 = switch (o) {
            .done => @intFromBool(sys.unsent != null),
            .cancelled => 130,
            else => 1,
        };
        summary.write(switch (o) {
            .done => if (sys.unsent == null) .done else .error_,
            .cancelled => .cancelled,
            .failed => .error_,
            .max_steps => .step_limit,
            .deadline => .deadline,
            .budget => .budget,
        }, rc, session.path, &tools.files_changed, version_line);
        if (sys.getenv("AWL_RSS") != null) { // budget probe: peak RSS of this process
            var b: [48]u8 = undefined;
            sys.writeAll(sys.stderr, std.fmt.bufPrint(&b, "peak_rss_kb {d}\n", .{sys.peakRssKb()}) catch "") catch {};
        }
        return rc;
    }
    defer session.close(); // a TUI's status file goes with it
    return if (acp.on) acp.serve() else tui.repl();
}

/// Whether the project's AGENTS.md, skills and prompt files load (skills.project_trusted): --trust,
/// the root's line in the trust file, or, when `ask`, a yes to the question asked here before the
/// TUI starts. A small frame and no write for the common case, a project with none of them: stack
/// and data pages touched here stay resident (measured: the whole check in one frame cost 24 KB of
/// idle RSS).
noinline fn trustProject(root: []const u8, cwd: []const u8, flag: bool, ask: bool) void {
    if (flag) {
        @import("skills.zig").project_trusted = true;
        return;
    }
    const na = agent.projectAgentsFiles(root, cwd);
    var rb: [4200]u8 = undefined;
    const sk = std.fmt.bufPrint(&rb, "{s}/.agents/skills", .{root}) catch return;
    if (na > 0 or sys.exists(sk) or sys.exists(std.fmt.bufPrint(&rb, "{s}/.agents/prompts", .{root}) catch return)) trustExisting(root, na, ask);
}

noinline fn trustExisting(root: []const u8, na: usize, ask: bool) void {
    const skills = @import("skills.zig");
    var rb: [4200]u8 = undefined;
    var pb: [4200]u8 = undefined;
    const sk = std.fmt.bufPrint(&rb, "{s}/.agents/skills", .{root}) catch return;
    const pr = std.fmt.bufPrint(&pb, "{s}/.agents/prompts", .{root}) catch return;
    if (sys.getenv("HOME")) |h| if (std.mem.eql(u8, std.mem.trimEnd(u8, h, "/"), root)) { // the home folder: these are yours
        skills.project_trusted = true;
        return;
    };
    var tb: [4200]u8 = undefined;
    const tp = skills.trustPath(&tb);
    if (@import("sandbox.zig").trustOpen()) {
        if (sys.exists(tp)) ui.note("{s} not used: the model's commands can write there, so what it trusts may not be your choice (docs/safety.md)", .{tp});
    } else skills.project_trusted = skills.trustedIn(tp, root);
    if (skills.project_trusted) return;
    const n = skills.count(sk);
    const np = @import("prompts.zig").count(pr);
    if (n + np + na > 0 and ask) skills.project_trusted = askTrust(root, n, np, na, tp);
    if (!skills.project_trusted) {
        skills.untrusted = n;
        skills.untrusted_prompts = np;
        skills.untrusted_agents = na;
    }
}

pub fn typedLine(buf: []u8) ?[]const u8 {
    const got = sys.read(sys.stdin, buf) catch 0;
    return if (got == 0) null else std.mem.trim(u8, buf[0..got], " \t\r\n");
}

/// Ask whether the project's `n` skills, `np` prompt files and `na` AGENTS.md files may load: y this run, a always (a line in
/// `trust_path`; this run only when `root` holds a line break), anything else no. Before the TUI takes the terminal, so a plain
/// line read.
fn askTrust(root: []const u8, n: usize, np: usize, na: usize, trust_path: []const u8) bool {
    const skills = @import("skills.zig");
    var c1: [4200]u8 = undefined;
    var c2: [4200]u8 = undefined;
    var ob: [96]u8 = undefined;
    var qb: [9000]u8 = undefined;
    // the trust file is one root a line: a path with a line break would trust another folder
    const keep = std.mem.indexOfAny(u8, root, "\r\n") == null;
    const always: [2][]const u8 = if (keep) .{ "a: always for ", skills.clean(&c2, root) } else .{ "a: this time only, a path with a line break is not kept", "" };
    const q = std.fmt.bufPrint(&qb, "{s} has {s} written by this repository's authors; loaded, they reach the model.\nLoad them? y: this time · {s}{s} · n: no (Enter) ", .{ skills.clean(&c1, root), skills.offText(&ob, n, np, na), always[0], always[1] }) catch return false;
    sys.writeAll(sys.stdout, q) catch {};
    herdr.report(.blocked);
    defer herdr.report(.idle);
    var ab: [64]u8 = undefined;
    const a = typedLine(&ab) orelse "";
    if (a.len == 0 or (a[0] != 'y' and a[0] != 'Y' and a[0] != 'a' and a[0] != 'A')) return false;
    if ((a[0] == 'a' or a[0] == 'A') and keep and trust_path.len > 0) {
        // ~/.config, then ~/.config/awl: an existing folder is fine
        var zb: [4200]u8 = undefined;
        const awl_dir = std.fs.path.dirname(trust_path) orelse return true;
        if (std.fs.path.dirname(awl_dir)) |cfg| _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, cfg), 0o755);
        _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, awl_dir), 0o755);
        const fd = sys.open(trust_path, .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o644) catch return true;
        defer sys.close(fd);
        // a last line with no newline (a hand edit) would join this root into one line naming
        // neither folder
        const size: i64 = @bitCast(linux.lseek(fd, 0, linux.SEEK.END));
        var last: [1]u8 = .{'\n'};
        if (size > 0) _ = linux.pread(fd, &last, 1, size - 1);
        var lb: [4200]u8 = undefined;
        sys.writeAll(fd, std.fmt.bufPrint(&lb, "{s}{s}\n", .{ if (last[0] == '\n') "" else "\n", root }) catch return true) catch {};
    }
    return true;
}

noinline fn stopPersonal(place: @import("personal.zig").Place, one_run: bool, json: bool) noreturn {
    var b = bufm.Buf.init(2048);
    @import("personal.zig").refusal(&b, place, if (one_run) "awl -p" else "awl");
    ui.err("{s}", .{b.items()});
    if (json) jsonResult(.failed, sys.nowNs());
    summary.write(.error_, 2, session.path, &tools.files_changed, version_line);
    sys.exit(2);
}

fn sayPersonal(bg: bool) void {
    var b = bufm.Buf.init(2048);
    defer b.free();
    b.add("awl: ");
    @import("personal.zig").warning(&b);
    if (b.len > 5) {
        b.byte('\n');
        if (bg) agents.tellStarter(b.items()) else sys.show(sys.stderr, b.items());
    }
    if (bg and tools.mode != .ask and tools.mode != .edits) agents.leaveStarter();
}

/// --bg: a background agent. Messages sent to it meanwhile (its inbox) run as follow-ups;
/// questions wait for an answer from the dashboard; SIGINT stops it.
fn background(sent: []const u8, prompt: @import("marked.zig").Text) u8 {
    tools.ask = &agents.bgAsk;
    agent.steer = &agents.bgSteer;
    agent.user(sent, prompt);
    var o = agent.run();
    while (o == .done) {
        const more = agents.bgSteer() orelse break;
        agent.say(more, "user");
        o = agent.run();
    }
    const end: agents.State = switch (o) {
        .done => .done,
        .cancelled => .stopped,
        .deadline => .timed_out,
        else => .failed,
    };
    agents.set(end);
    agents.bgEnded(end);
    session.close();
    return switch (o) {
        .done => 0,
        .cancelled => 130,
        else => 1,
    };
}

/// --output-format json: the result object, one line on stdout (the reply was not printed).
fn jsonResult(o: agent.Outcome, t0: u64) void {
    var w = bufm.Buf.init(ui.reply.len * 6 + 8192);
    defer w.free();
    w.add("{\"conversation_id\":");
    bufm.str(&w, session.path);
    w.add(",\"status\":");
    bufm.str(&w, switch (o) {
        .done => "SUCCESS",
        .cancelled => "CANCELLED",
        else => "ERROR",
    });
    w.add(",\"response\":");
    bufm.str(&w, ui.reply.items());
    if (o != .done) {
        w.add(",\"error\":");
        bufm.str(&w, if (o == .max_steps) "the step limit was reached (AWL_MAX_STEPS)" else if (o == .deadline) "the run's deadline was reached (AWL_DEADLINE)" else if (o == .budget) "the run's token budget was reached (AWL_BUDGET_TOKENS)" else summary.lastError());
    }
    const ms = (sys.nowNs() - t0) / std.time.ns_per_ms;
    w.print(",\"duration_seconds\":{d}.{d:0>2},\"num_turns\":1,\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d},\"total_tokens\":{d}}}", .{
        ms / 1000, ms % 1000 / 10, agent.tokens_in, agent.tokens_out, agent.tokens_in + agent.tokens_out,
    });
    if (agent.budget_tokens > 0) w.print(",\"budget\":{{\"limit_tokens\":{d},\"used_tokens\":{d}}}", .{ agent.budget_tokens, agent.budgetUsed() });
    w.add("}\n");
    var plain = bufm.Buf.init(w.len * 6 + 1);
    defer plain.free();
    @import("fit.zig").addJson(&plain, w.items());
    _ = sys.answer(plain.items());
}

/// awl -p, AWL_SANDBOX unset, in a mode that runs commands: where the sandbox cannot run them, stop
/// before the first request (exit 2) rather than spend the run on refused commands. awl never runs
/// them unsandboxed on its own: AWL_SANDBOX=off is the person's choice (docs/safety.md, "Running awl
/// in a benchmark or CI container"), and AWL_SANDBOX=on keeps the run going with commands refused.
/// After the model is picked: a run with no model at AWL_URL says that first.
noinline fn sandboxGate(json: bool) void {
    const sandbox = @import("sandbox.zig");
    if (sandbox.unlockable()) |why| {
        ui.err("awl -p stopped before its first request: {s}", .{ui.eachLine(why)});
    } else if (tools.mode != .auto and tools.mode != .full and tools.mode != .plan and !tools.approve_safe) {
        return;
    } else ui.err("awl -p stopped before its first request: {s}, so each command would be refused. `awl setup` shows the steps to a sandbox that starts. Other ways on (docs/safety.md, \"Running awl in a benchmark or CI container\"): AWL_SANDBOX=off in a throwaway container or VM made only for this run (commands run without awl's sandbox), AWL_SANDBOX=docker (commands run in a Docker container), or AWL_SANDBOX=on (the run goes on, commands refused)", .{sandbox.unusable() orelse return});
    if (json) jsonResult(.failed, sys.nowNs());
    summary.write(.error_, 2, session.path, &tools.files_changed, version_line);
    session.dropView();
    sys.exit(2);
}

fn noModel(no_server: bool) noreturn {
    const host = agent.cfg.url.host;
    if (no_server) die("no model server at {s}. {s}, or say where yours is:\n  awl setup\n  (or, for this terminal: export AWL_URL=http://127.0.0.1:8080)", .{ host, startOne() });
    if (llm.last_status >= 500) die("the server at {s} answers HTTP {d} when asked for its models", .{ host, llm.last_status });
    die("the server at {s} answers but lists no model{s}. Load one there, or name it:\n  export AWL_MODEL=NAME", .{ host, if (llm.last_status == 200) "" else " (is it a model server?)" });
}

pub fn startOne() []const u8 {
    var pb: [512]u8 = undefined;
    const omarchy = sys.exists("/usr/share/omarchy") or sys.exists(std.fmt.bufPrint(&pb, "{s}/.local/share/omarchy", .{sys.getenv("HOME") orelse ""}) catch "");
    return if (omarchy) "Start a model in Omarchy Local AI" else "Start one";
}

fn noTls(why: []const u8) noreturn {
    die("TLS to {s} failed: {s}. AWL_CA_FILE=path points at another CA bundle.", .{ agent.cfg.url.host, why });
}

fn listed(s: @import("listing.zig").Said) void {
    const m = switch (s) {
        .tls => |why| noTls(why),
        .info => |m| m,
    };
    if (!std.mem.eql(u8, m.model, agent.cfg.model)) return;
    if (num("AWL_CTX", u64, 0) == 0) agent.setWindow(m.ctx);
    agent.listedVision(m.vision);
}

fn slowServer() void {
    sys.settle_at = 0;
    for ([_][]const u8{ "waiting for the model server at ", agent.cfg.url.host, " (Ctrl-C stops)\n" }) |s| sys.show(sys.stderr, s);
}

/// Omarchy Local AI keeps its gateway key here.
pub fn gatewayKey(buf: []u8) ?[]const u8 {
    const home = sys.getenv("HOME") orelse return null;
    var pb: [512]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/.local/state/omarchy/local-ai/gateway.key", .{home}) catch return null;
    const k = std.mem.trim(u8, sys.readFile(p, buf) catch return null, " \r\n\t");
    return if (k.len > 0) k else null;
}

fn panicking(comptime name: []const u8) fn () void {
    return struct {
        fn step() void {
            sys.show(sys.stderr, name ++ "\n");
            shortPanic("not the first", null);
        }
    }.step;
}

test "after a panic each step runs once in awl's own process alone, whatever panics on the way, and the first cause is said" {
    const Child = struct {
        fn panics() void {
            const pid = linux.fork();
            if (pid == 0) shortPanic("in a child", null);
            var status: u32 = 0;
            _ = linux.wait4(@intCast(pid), &status, 0, null);
            if (linux.W.EXITSTATUS(status) == 134) sys.show(sys.stderr, "forked\n");
        }
        fn notes() void {
            ui.drawNow();
            ui.note("moved {s}, {d}", .{ "a\x1b[Jb", 7 });
            ui.raw("a row");
        }
        fn draws() void {
            sys.show(sys.stderr, "drawn\n");
        }
    };
    for ([_]bool{ true, false }) |own| {
        var p: [2]i32 = undefined;
        _ = try sys.check(linux.pipe2(&p, .{ .CLOEXEC = true }));
        defer sys.close(p[0]);
        const pid = linux.fork();
        if (pid == 0) {
            _ = linux.dup2(p[1], sys.stderr);
            own_pid = if (own) linux.getpid() else linux.getppid();
            _ = linux.dup2(p[1], sys.stdout);
            ui.quiet, ui.color, ui.busy, ui.redraw = .{ false, true, true, &Child.draws };
            after_panic = &.{ &panicking("restored"), &sayCause, &panicking("written"), &Child.panics, &Child.notes, &panicking("stopped") };
            shortPanic("first", null);
        }
        sys.close(p[1]);
        var b: [128]u8 = undefined;
        const said = b[0..try sys.fill(p[0], &b)];
        var status: u32 = 0;
        _ = try sys.check(linux.wait4(@intCast(pid), &status, 0, null));
        try std.testing.expectEqualStrings(if (own) "restored\nawl: panic: first\nwritten\nforked\nmoved a [Jb, 7\na row\x1b[0m\nstopped\n" else "awl: panic: first\n", said);
        try std.testing.expectEqual(134, linux.W.EXITSTATUS(status));
    }
}

test {
    _ = @import("main.zig");
    _ = @import("plan.zig");
    _ = @import("propose_test.zig");
    _ = @import("wrap.zig");
    _ = @import("rewrap.zig");
    _ = @import("lay.zig");
    _ = @import("source.zig");
    _ = @import("lay_test.zig");
    _ = @import("lex.zig");
    _ = @import("look.zig");
    _ = @import("diff.zig");
    _ = @import("ledger.zig");
    _ = @import("progress.zig");
    _ = @import("glance_test.zig");
    _ = @import("buf.zig");
    _ = @import("redact.zig");
    _ = @import("http.zig");
    _ = @import("llm.zig");
    _ = @import("listing.zig");
    _ = @import("sys.zig");
    _ = @import("skills.zig");
    _ = @import("tools.zig");
    _ = @import("undo.zig");
    _ = @import("update.zig");
    _ = @import("unixsock.zig");
    _ = @import("herdr.zig");
    _ = @import("personal.zig");
    _ = @import("reads.zig");
    _ = @import("jint.zig");
    _ = @import("session.zig");
    _ = @import("tui.zig");
    _ = @import("screen.zig");
    _ = @import("sandbox.zig");
    _ = @import("docker.zig");
    _ = @import("agent.zig");
    _ = @import("ui.zig");
    _ = @import("agents.zig");
    _ = @import("dash.zig");
    _ = @import("fit.zig");
    _ = @import("prompts.zig");
    _ = @import("dns.zig");
    _ = @import("tls.zig");
    _ = @import("contain.zig");
    _ = @import("summary.zig");
    _ = @import("auth.zig");
    _ = @import("gitlogin.zig");
    _ = @import("ghlogin.zig");
    _ = @import("pushcheck.zig");
    _ = @import("agy.zig");
    _ = @import("mcp.zig");
    _ = @import("log.zig");
    _ = @import("review.zig");
    _ = @import("image.zig");
    _ = @import("owl.zig");
    _ = @import("vector.zig");
    _ = @import("selcopy.zig");
    _ = @import("marked.zig");
    _ = @import("terminal.zig");
    _ = @import("progress_test.zig");
    _ = @import("settings_test.zig");
    _ = @import("setup_test.zig");
    _ = @import("quota_test.zig");
    _ = @import("approve_test.zig");
    _ = @import("named_test.zig");
    _ = @import("tools_test.zig");
    _ = @import("agytalk_test.zig");
    _ = @import("gonames_test.zig");
    _ = @import("calls_test.zig");
    _ = @import("ui_test.zig");
    _ = @import("callview_test.zig");
    _ = @import("screen_test.zig");
    _ = @import("rewrap_test.zig");
    _ = @import("acp_test.zig");
}
