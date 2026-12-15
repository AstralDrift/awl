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
const bufm = @import("buf.zig");
const agents = @import("agents.zig");
const summary = @import("summary.zig");
const auth = @import("auth.zig");

const build_options = @import("build_options");
pub const version = build_options.version;
/// "0.1.0 (8d7c9ae)": the version and the commit this binary was built from.
pub const version_line = version ++ " (" ++ build_options.commit[0..@min(7, build_options.commit.len)] ++ ")";

// Release builds drop std's stack-trace machinery (DWARF, ELF, Io): it was most of the binary.
pub const panic = if (@import("builtin").mode == .Debug) std.debug.FullPanic(std.debug.defaultPanic) else std.debug.FullPanic(shortPanic);
pub const std_options: std.Options = .{ .enable_segfault_handler = false, .signal_stack_size = null };
fn shortPanic(msg: []const u8, _: ?usize) noreturn {
    tui.restore();
    sys.writeAll(sys.stderr, "awl: panic: ") catch {};
    sys.writeAll(sys.stderr, msg) catch {};
    sys.writeAll(sys.stderr, "\n") catch {};
    sys.exit(134);
}

fn notSaved() void {
    ui.note("this conversation is not being saved: awl cannot write {s} (no permission, or the disk is full); awl log and -c will not have it", .{if (session.path.len > 0) session.path else "a session file (no HOME)"});
}

const usage =
    \\usage: awl [-p PROMPT] [-c | -r FILE] [--model M] [--full]
    \\       awl log [DAY | SESSION] …   what awl did: every session, or one as a timeline (awl log -h)
    \\  -p PROMPT   run once and print the reply (no TUI); also --print, --prompt
    \\  -c          continue the latest session started in this directory; also --continue
    \\  -r FILE     resume a session file; also --conversation FILE
    \\  --model M   the model (AWL_MODEL); with Gemini, agy's slugs work: gemini-3.8-flash-high
    \\  --effort E  reasoning effort (AWL_REASONING): minimal, low, medium, high, off
    \\  --output-format text|json  with -p: the reply as text, or agy's JSON result on stdout
    \\  --dangerously-skip-permissions  run without asking (AWL_MODE=auto; network still asks)
    \\  --full      full-screen mode (also AWL_FULL=1, or /full)
    \\  --bg        with -p: run as a background agent (the TUI's ← view starts these)
    \\  --trust     load this repository's own skills (.agents/skills) for this run; the TUI asks,
    \\              and an answer of "always" is kept in ~/.config/awl/trusted
    \\  --sub       run as a subagent (the agent tool starts these), the prompt on stdin or -p: only the final reply on stdout
    \\  --version   print "awl VERSION (COMMIT)": the build's version and git commit
    \\env: AWL_URL (http:// or https://, name or address; gemini: Gemini Enterprise, the default when run as agy)
    \\     AWL_CA_FILE (PEM bundle for https) AWL_KEY_CMD (prints a token; run again when it expires)
    \\     AWL_AUTH (google: Google Cloud tokens for a host that is not aiplatform.googleapis.com)
    \\     GOOGLE_CLOUD_PROJECT GOOGLE_CLOUD_LOCATION GEMINI_API_KEY (with AWL_URL=gemini; docs/gemini.md)
    \\     AWL_MODEL AWL_KEY AWL_MODE AWL_REASONING AWL_MAX_TOKENS AWL_MAX_STEPS
    \\     AWL_RETRIES AWL_TIMEOUT (s without data from the model, default 600; 0: none)
    \\     AWL_CTX (context window in tokens, when the server does not report it) AWL_SYSTEM
    \\     AWL_AGENTS (off) AWL_WELCOME (off: one line)
    \\     AWL_ADVISOR (a stronger model the advisor tool asks) AWL_ADVISOR_URL (its server; gemini works)
    \\     AWL_ADVISOR_KEY AWL_ADVISOR_KEY_CMD AWL_ADVISOR_CMD (a headless command instead: prompt on stdin)
    \\     AWL_ADVISOR_MAX (advisor calls per prompt, default 3; docs/advisor.md)
    \\     AWL_MODELS (Ctrl-P cycles) AWL_STATUS (model,ctx,mode,tokens,branch,dir,session,agents or off)
    \\     AWL_SANDBOX (off: no sandbox) AWL_SANDBOX_NET (on: every command gets the network) AWL_SANDBOX_WRITE=dir:dir
    \\     AWL_SANDBOX_HOME=path:path (more of your home folder that the model may read)
    \\     AWL_NETWORK (off: refuse commands that ask for the network, without asking anyone)
    \\     AWL_REDACT (off: send credentials found in tool output to the model as they are)
    \\     AWL_SANDBOX_SOCKETS=path:path (sockets under /tmp that commands may still reach)
    \\     AWL_SUMMARY=FILE (with -p: write a JSON summary of the run there; docs/embedding.md)
    \\     AWL_THINK_BUDGET=N (SGLang --enable-strict-thinking: cap reasoning per reply)
    \\     AWL_THINK_MAX=N (any server: stop a reply that thinks past N tokens, then act)
    \\     AWL_THINKING (off: ask the chat template for no thinking on every request)
    \\     AWL_KEEP_REASONING (N: send only the newest N turns' reasoning back; 0: none)
    \\     AWL_THINK_VIEW (off, peek or full: how much reasoning shows; default peek)
    \\     AWL_THINK_ROWS (reasoning rows shown live in peek, default 6; 0: off)
    \\     AWL_CTX_MODE (fresh: fresh context + session view when the window fills; compact: a summary)
    \\     AWL_DEBUG_KEYS=FILE (log raw input, escaped: for keyboard / paste problems)
    \\     AWL_NOTIFY (off: no desktop notifications; N: seconds a turn must run first, default 15)
    \\     AWL_TOOL_DIR (desktop helpers like notify-send: looked for here, then /usr/local/bin, /usr/bin, /bin; never PATH)
    \\     AWL_COPY_SELECT (off: a selection in awl's terminal does not go on the clipboard)
    \\     AWL_TITLE (off: leave the terminal title alone) NO_COLOR (any value: no colors)
    \\
;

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
        if (!std.mem.eql(u8, u, "gemini")) _ = http.parseUrl(u) catch die("AWL_ADVISOR_URL must look like http://127.0.0.1:12434, https://host/prefix or gemini", .{});
    }
}

fn die(comptime f: []const u8, a: anytype) noreturn {
    ui.err(f, a);
    summary.write(.error_, 2, session.path, &tools.files_changed, version_line);
    sys.exit(2);
}

pub fn main(init: std.process.Init.Minimal) u8 {
    tui.bigBuffersLazy();
    sys.envp = @ptrCast(init.environ.block.slice);
    const argv = init.args.vector;

    // `awl log …` reads session files and needs nothing else: no model, no sandbox, no terminal setup.
    if (argv.len > 1 and std.mem.eql(u8, std.mem.span(argv[1]), "log")) return @import("log.zig").main(argv[2..]);

    var prompt: ?[]const u8 = null;
    var resume_path: ?[]const u8 = null;
    var cont = false;
    var idle = false;
    var bg = false;
    var want_model: ?[]const u8 = null;
    var json = false;
    var skip_perms = false;
    var trust = false;
    // Installed as (or linked to) `agy`: Gemini Enterprise unless AWL_URL says otherwise.
    const agy = argv.len > 0 and std.mem.eql(u8, std.fs.path.basename(std.mem.span(argv[0])), "agy");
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
            prompt = std.mem.span(argv[i]);
        } else if ((eq(u8, a, "-r") or eq(u8, a, "--conversation") or eq(u8, a, "--resume")) and value) {
            i += 1;
            resume_path = std.mem.span(argv[i]);
        } else if (eq(u8, a, "--model") and value) {
            i += 1;
            want_model = std.mem.span(argv[i]);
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
        } else if (eq(u8, a, "--sandbox")) {
            // agy's opt-in sandbox: awl's commands always run in one
        } else if (eq(u8, a, "-c") or eq(u8, a, "--continue")) {
            cont = true;
        } else if (eq(u8, a, "--full")) {
            tui.start_full = true;
        } else if (eq(u8, a, "--bg")) {
            bg = true;
        } else if (eq(u8, a, "--trust")) {
            trust = true;
        } else if (eq(u8, a, "--sub")) {
            tools.subagent = true;
        } else if (eq(u8, a, "--idle-rss")) {
            idle = true;
        } else if (eq(u8, a, "-h") or eq(u8, a, "--help")) {
            sys.writeAll(sys.stdout, usage) catch {};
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

    var stdin_b = Buf.init(1 << 30);
    if (tools.subagent and prompt == null) { // the agent tool sends the prompt on stdin: no argv limit, not in /proc/PID/cmdline
        while (true) {
            const dst = stdin_b.extend(1 << 16);
            const n = sys.read(0, dst) catch 0;
            stdin_b.truncate(stdin_b.len - (dst.len - n));
            if (n == 0) break;
        }
        if (stdin_b.len > 0) prompt = stdin_b.items();
    }
    if ((bg or json or tools.subagent) and prompt == null) {
        sys.writeAll(sys.stderr, usage) catch {};
        return 2;
    }
    if (prompt != null and !bg and !tools.subagent) summary.path = sys.getenv("AWL_SUMMARY"); // the summary is the parent's
    sys.setupSignals();
    tools.detect();
    ui.oneshot = prompt != null;
    ui.json_out = json or tools.subagent; // a subagent's replies stay off stdout until the last one
    agents.enabled = prompt == null or bg; // plain -p (scripts, benchmarks) leaves no status file
    agents.kind = if (bg) .bg else .tui;
    ui.color = !ui.oneshot and sys.isatty(sys.stdout);
    // no-color.org: any non-empty NO_COLOR turns hues off.
    ui.no_color = if (sys.getenv("NO_COLOR")) |v| v.len > 0 else false;
    ui.loadTheme();

    var cwd_b: [4096]u8 = undefined;
    const cwd_rc = linux.getcwd(&cwd_b, cwd_b.len);
    const cwd = if (linux.errno(cwd_rc) == .SUCCESS) std.mem.sliceTo(&cwd_b, 0) else ".";
    @import("sandbox.zig").setup(agent.projectRoot(cwd));

    var url_s = sys.getenv("AWL_URL") orelse if (agy) "gemini" else "http://127.0.0.1:12434";
    if (std.mem.eql(u8, url_s, "gemini")) url_s = auth.geminiUrl() catch die("Gemini Enterprise needs a Google Cloud project: set GOOGLE_CLOUD_PROJECT (or run `gcloud config set project ID`), or GEMINI_API_KEY for the Gemini API", .{});
    agent.cfg = .{ .url = http.parseUrl(url_s) catch die("AWL_URL must look like http://127.0.0.1:12434, https://host/prefix or gemini", .{}) };
    auth.detect(agent.cfg.url);
    var want = want_model orelse sys.getenv("AWL_MODEL");
    var gm_b: [256]u8 = undefined;
    if (auth.google) {
        // Gemini does not choose for you: Agent Platform lists no models, the Gemini API lists every kind.
        want = geminiModel(want orelse die("pick a Gemini model with --model or AWL_MODEL (for example {s}gemini-3.5-flash; docs/gemini.md)", .{if (auth.platform) "google/" else ""}), &gm_b);
    }
    http.resolve(&agent.cfg.url) catch die("cannot resolve {s} (checked /etc/hosts and the resolv.conf nameservers)", .{agent.cfg.url.name});
    var key_b: [512]u8 = undefined;
    if (!auth.init(agent.cfg.url, &agent.cfg.key, gatewayKey(&key_b))) die("no token for {s}: {s}", .{ agent.cfg.url.name, auth.detail });
    // Numeric settings: a value that is not a whole number is a mistake, not a default (exit 2,
    // like a bad AWL_MODE), so an embedder's typo cannot run 200 steps or 65536 tokens unnoticed.
    llm.think_max = 4 * num("AWL_THINK_MAX", usize, 0);
    agent.max_steps = num("AWL_MAX_STEPS", usize, 200);
    if (agent.max_steps == 0) die("AWL_MAX_STEPS must be at least 1", .{});
    agent.max_retries = num("AWL_RETRIES", u32, 5);
    _ = num("AWL_MAX_TOKENS", u32, 65536); // agent.zig reads it again (0: no cap)
    _ = num("AWL_THINK_BUDGET", u32, 0); // agent.zig reads it again
    const timeout_s = num("AWL_TIMEOUT", u32, 600);
    http.idle_ms = if (timeout_s == 0) -1 else @intCast(@min(timeout_s, 2_000_000) * 1000);
    tui.keylog_path = sys.getenv("AWL_DEBUG_KEYS");
    if (sys.getenv("AWL_THINKING")) |s| agent.thinking = !std.mem.eql(u8, s, "off");
    agent.keep_reasoning = if (sys.getenv("AWL_KEEP_REASONING")) |s| (if (std.mem.eql(u8, s, "off")) 0 else if (std.mem.eql(u8, s, "on")) std.math.maxInt(usize) else num("AWL_KEEP_REASONING", usize, 0)) else std.math.maxInt(usize);
    ui.think_rows = @min(num("AWL_THINK_ROWS", usize, 6), 64);
    if (ui.think_rows == 0) ui.think_view = .off; // AWL_THINK_ROWS=0 meant the timer only before AWL_THINK_VIEW
    if (sys.getenv("AWL_THINK_VIEW")) |v| {
        ui.think_view = std.meta.stringToEnum(ui.ThinkView, v) orelse die("AWL_THINK_VIEW must be off, peek or full, not \"{s}\"", .{v});
        ui.think_chosen = true;
    }
    if (sys.getenv("AWL_FULL")) |s| tui.start_full = tui.start_full or std.mem.eql(u8, s, "1");
    if (sys.getenv("AWL_MODE")) |s| tools.mode = tools.parseMode(s) orelse die("AWL_MODE must be ask (supervised), edits, auto, full or plan", .{});
    if (skip_perms) tools.mode = .auto;
    advisorSettings();

    // A repository's own skills (.agents/skills) are text its authors put in front of the model:
    // they load in a trusted folder only. -p and --bg never ask.
    const skills = @import("skills.zig");
    trustProject(agent.projectRoot(cwd), trust, prompt == null and !idle and sys.isatty(sys.stdin) and sys.isatty(sys.stdout));

    if (idle) { // budget probe: full startup minus the network
        agent.cfg.model = "idle";
        agent.init(cwd);
        var b: [32]u8 = undefined;
        sys.writeAll(sys.stdout, std.fmt.bufPrint(&b, "{d}\n", .{sys.peakRssKb()}) catch "0\n") catch {};
        return 0;
    }

    var model_b: [256]u8 = undefined;
    const info: ?llm.ModelInfo = if (auth.platform) null else llm.pickModel(agent.cfg, want, &model_b) catch |e| switch (e) {
        error.Tls => die("TLS to {s} failed: {s}. AWL_CA_FILE=path points at another CA bundle.", .{ agent.cfg.url.host, @import("tls.zig").detail }),
        else => null,
    };
    if (want == null and info == null and llm.last_status == 401 and agent.cfg.key == null) die("{s}", .{llm.need_key});
    agent.cfg.model = want orelse if (info) |m| m.id else die("no model at {s}. Start one with Omarchy Local AI, or set AWL_URL / AWL_MODEL.", .{agent.cfg.url.host});
    if (info) |m| agent.ctx_limit = m.ctx;
    if (auth.google and agent.ctx_limit == 0) agent.ctx_limit = 1_048_576; // Gemini's window; the servers do not say
    const ctx_override = num("AWL_CTX", u64, 0); // the server did not say, or said it for another model
    if (ctx_override > 0) agent.ctx_limit = ctx_override;
    agent.init(cwd);
    defer tools.killJobs(); // background jobs never outlive awl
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
        if (!ui.oneshot) ui.note("resumed {d} messages from {s}", .{ n, p });
        if (session.filled > 0) ui.note("{d} call(s) had no result (awl was stopped while they ran): the model is told they may have run in part", .{session.filled});
    } else {
        session.create(session.start_meta);
    }
    defer session.dropView(); // the view is a copy for this run; the session file stays

    // With no session path its answers and messages would be read from files in the working directory, which
    // the model's commands can write.
    if (bg and session.path.len == 0) die("a background agent needs a session file: set HOME or XDG_STATE_HOME", .{});
    if (prompt != null and !bg) {
        var nb: [128]u8 = undefined;
        var ob: [80]u8 = undefined;
        if (skills.untrusted + skills.untrusted_prompts > 0) sys.writeAll(sys.stderr, std.fmt.bufPrint(&nb, "awl: {s} of this repository not loaded: the folder is not trusted (--trust loads them)\n", .{skills.offText(&ob, skills.untrusted, skills.untrusted_prompts)}) catch "") catch {};
        if (skills.notes().len > 0) sys.writeAll(sys.stderr, skills.notes()) catch {};
    }
    // `-p "/review"` or `-p "/skill:NAME args"` expands as at the TUI's prompt, in a background
    // agent too; other text, /etc/hosts included, goes as typed. An unknown skill is exit 2 with
    // no request.
    var ex = bufm.Buf.init(8 << 20);
    var desc = bufm.Buf.init(4096);
    const p = prompt orelse "";
    const kind = if (p.len > 1 and p[0] == '/') (@import("prompts.zig").expandLine(agent.projectRoot(cwd), p, &ex, &desc) catch |e| die("{s}: {s}", .{ p[0 .. std.mem.indexOfScalar(u8, p, ' ') orelse p.len], switch (e) {
        error.UnknownSkill => "no such skill",
        error.TooBig => "SKILL.md is 1 MiB or more",
        error.Unreadable => "cannot read its SKILL.md",
    } })) else null;
    const sent = if (kind != null) ex.items() else p;
    if (bg) return background(sent);
    if (prompt != null) {
        const t0 = sys.nowNs();
        agent.user(sent);
        const o = agent.run();
        if (json) jsonResult(o, t0);
        if (tools.subagent and !json) sys.writeAll(sys.stdout, switch (o) { // the parent's tool result
            .done => agent.lastText(), // empty: the parent says it ended without an answer
            .max_steps => "the subagent reached its step limit (AWL_MAX_STEPS) before it answered",
            .cancelled => "the subagent was stopped",
            .failed => summary.lastError(),
        }) catch {};
        const rc: u8 = switch (o) {
            .done => 0,
            .cancelled => 130,
            else => 1,
        };
        summary.write(switch (o) {
            .done => .done,
            .cancelled => .cancelled,
            .failed => .error_,
            .max_steps => .step_limit,
        }, rc, session.path, &tools.files_changed, version_line);
        if (sys.getenv("AWL_RSS") != null) { // budget probe: peak RSS of this process
            var b: [48]u8 = undefined;
            sys.writeAll(sys.stderr, std.fmt.bufPrint(&b, "peak_rss_kb {d}\n", .{sys.peakRssKb()}) catch "") catch {};
        }
        return rc;
    }
    defer session.close(); // a TUI's status file goes with it
    return tui.repl();
}

/// Whether the project's skills and prompt files load (skills.project_trusted): --trust, the
/// root's line in the trust file, or, when `ask`, a yes to the question asked here before the TUI
/// starts. A small frame and no write for the common case, a project with neither folder: stack
/// and data pages touched here stay resident (measured: the whole check in one frame cost 24 KB of
/// idle RSS).
noinline fn trustProject(root: []const u8, flag: bool, ask: bool) void {
    if (flag) {
        @import("skills.zig").project_trusted = true;
        return;
    }
    var rb: [4200]u8 = undefined;
    const sk = std.fmt.bufPrint(&rb, "{s}/.agents/skills", .{root}) catch return;
    if (sys.exists(sk) or sys.exists(std.fmt.bufPrint(&rb, "{s}/.agents/prompts", .{root}) catch return)) trustExisting(root, ask);
}

noinline fn trustExisting(root: []const u8, ask: bool) void {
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
    skills.project_trusted = skills.trustedIn(tp, root);
    if (skills.project_trusted) return;
    const n = skills.count(sk);
    const np = @import("prompts.zig").count(pr);
    if (n + np > 0 and ask) skills.project_trusted = askTrust(root, n, np, tp);
    if (!skills.project_trusted) {
        skills.untrusted = n;
        skills.untrusted_prompts = np;
    }
}

/// Ask whether the project's `n` skills and `np` prompt files may load: y this run, a always (a line in `trust_path`; this run
/// only when `root` holds a line break), anything else no. Before the TUI takes the terminal, so a plain line read.
fn askTrust(root: []const u8, n: usize, np: usize, trust_path: []const u8) bool {
    const skills = @import("skills.zig");
    var c1: [4200]u8 = undefined;
    var c2: [4200]u8 = undefined;
    var ob: [80]u8 = undefined;
    var qb: [9000]u8 = undefined;
    // the trust file is one root a line: a path with a line break would trust another folder
    const keep = std.mem.indexOfAny(u8, root, "\r\n") == null;
    const always: [2][]const u8 = if (keep) .{ "a: always for ", skills.clean(&c2, root) } else .{ "a: this time only, a path with a line break is not kept", "" };
    const q = std.fmt.bufPrint(&qb, "{s}/.agents has {s} written by this repository's authors. Loaded, the model is told of the skills, and /NAME sends a prompt file.\nLoad them? y: this time · {s}{s} · n: no (Enter) ", .{ skills.clean(&c1, root), skills.offText(&ob, n, np), always[0], always[1] }) catch return false;
    sys.writeAll(sys.stdout, q) catch {};
    var ab: [64]u8 = undefined;
    const got = sys.read(sys.stdin, &ab) catch 0;
    const a = std.mem.trim(u8, ab[0..got], " \t\r\n");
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

/// --bg: a background agent. Messages sent to it meanwhile (its inbox) run as follow-ups;
/// questions wait for an answer from the dashboard; SIGINT stops it.
fn background(prompt: []const u8) u8 {
    tools.ask = &agents.bgAsk;
    agent.steer = &agents.bgSteer;
    agent.user(prompt);
    var o = agent.run();
    while (o == .done) {
        const more = agents.bgSteer() orelse break;
        agent.user(more);
        o = agent.run();
    }
    const end: agents.State = switch (o) {
        .done => .done,
        .cancelled => .stopped,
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

/// A Gemini model as the server takes it. agy's slugs carry the effort ("gemini-3.8-flash-high"): it
/// becomes reasoning_effort unless --effort set one. Agent Platform names Google's models "google/…".
fn geminiModel(m0: []const u8, buf: []u8) []const u8 {
    var m = m0;
    if (std.mem.indexOfScalar(u8, m, '/') == null) {
        for ([_][]const u8{ "minimal", "low", "medium", "high", "xhigh", "max" }) |e| {
            if (m.len > e.len + 1 and m[m.len - e.len - 1] == '-' and std.mem.endsWith(u8, m, e)) {
                m = m[0 .. m.len - e.len - 1];
                if (agent.effort == null and sys.getenv("AWL_REASONING") == null) agent.effort = e;
                break;
            }
        }
        if (auth.platform) m = std.fmt.bufPrint(buf, "google/{s}", .{m}) catch m;
    }
    // Gemini's reasoning_effort stops at high.
    if (agent.effort) |e| if (std.mem.eql(u8, e, "xhigh") or std.mem.eql(u8, e, "max")) {
        agent.effort = "high";
    };
    return m;
}

/// --output-format json: agy's result object, one line on stdout (the reply was not printed).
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
        bufm.str(&w, if (o == .max_steps) "the step limit was reached (AWL_MAX_STEPS)" else summary.lastError());
    }
    const ms = (sys.nowNs() - t0) / std.time.ns_per_ms;
    w.print(",\"duration_seconds\":{d}.{d:0>2},\"num_turns\":1,\"usage\":{{\"input_tokens\":{d},\"output_tokens\":{d},\"total_tokens\":{d}}}}}\n", .{
        ms / 1000, ms % 1000 / 10, agent.tokens_in, agent.tokens_out, agent.tokens_in + agent.tokens_out,
    });
    sys.writeAll(sys.stdout, w.items()) catch {};
}

/// Omarchy Local AI keeps its gateway key here.
fn gatewayKey(buf: []u8) ?[]const u8 {
    const home = sys.getenv("HOME") orelse return null;
    var pb: [512]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/.local/state/omarchy/local-ai/gateway.key", .{home}) catch return null;
    const k = std.mem.trim(u8, sys.readFile(p, buf) catch return null, " \r\n\t");
    return if (k.len > 0) k else null;
}

test {
    _ = @import("buf.zig");
    _ = @import("redact.zig");
    _ = @import("http.zig");
    _ = @import("llm.zig");
    _ = @import("sys.zig");
    _ = @import("skills.zig");
    _ = @import("tools.zig");
    _ = @import("undo.zig");
    _ = @import("jint.zig");
    _ = @import("session.zig");
    _ = @import("tui.zig");
    _ = @import("screen.zig");
    _ = @import("sandbox.zig");
    _ = @import("agent.zig");
    _ = @import("ui.zig");
    _ = @import("agents.zig");
    _ = @import("dash.zig");
    _ = @import("prompts.zig");
    _ = @import("dns.zig");
    _ = @import("tls.zig");
    _ = @import("summary.zig");
    _ = @import("auth.zig");
    _ = @import("log.zig");
    _ = @import("image.zig");
    _ = @import("owl.zig");
    _ = @import("selcopy.zig");
}
