//! Agents: every running awl (a TUI, or a background agent) keeps a small status file next
//! to its session, `<session>.live`, and holds a lock on it while it runs. A reader that can
//! take the lock knows the owner is gone, so "running" never outlives a crash and no pid is
//! trusted. Background agents are detached `awl --bg -p PROMPT` processes: they read
//! steering messages from `<session>.inbox` and approval answers from `<session>.answer`.
//! Other sidecars: `<session>.title` (a name the user gave it), `<session>.log` (a background
//! agent's own output). A subagent (`awl --sub`, the agent tool's) keeps a status file while it runs,
//! so its parent's status line and ← view can show it; how it ended is in its session (finalOf).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const redact = @import("redact.zig");
const session = @import("session.zig");
const tools = @import("tools.zig");
const Buf = @import("buf.zig").Buf;
const fit = @import("fit.zig");
const marked = @import("marked.zig");
const glance = @import("glance.zig");
const bufm = @import("buf.zig");

const LOCK_SH = 1;
const LOCK_EX = 2;
const LOCK_NB = 4;
const LOCK_UN = 8;

pub const Kind = enum { tui, bg, sub };
pub const State = enum { idle, running, waiting, done, failed, stopped, timed_out };

/// `<session path minus .jsonl><ext>` in `buf`.
pub fn sidecar(path: []const u8, ext: []const u8, buf: []u8) []const u8 {
    const base = if (std.mem.endsWith(u8, path, ".jsonl")) path[0 .. path.len - 6] else path;
    return std.fmt.bufPrint(buf, "{s}{s}", .{ base, ext }) catch "";
}

// ---- the owner: this process's own status ----

pub var enabled = false; // set by main for the TUI and for --bg (not for plain -p)
pub var kind: Kind = .tui;
pub var state: State = .idle;
var live_fd: sys.fd_t = -1;
var live_path_b: [600]u8 = undefined;
var live_path: []const u8 = ""; // the .live file
var cur_step: usize = 0;
var doing_b: [160]u8 = undefined;
var now_doing: []const u8 = "";
var ask_mem = Buf.init(64 << 20); // the whole question: a command can be long
var now_ask: []const u8 = "";
var since: i64 = 0; // wall clock when the state last changed
var run_t0: i64 = 0;

fn lockOwn(f: sys.fd_t) bool {
    const t0 = sys.nowNs();
    while (linux.errno(linux.flock(f, LOCK_EX | LOCK_NB)) != .SUCCESS) {
        const only_readers = linux.errno(linux.flock(f, LOCK_SH | LOCK_NB)) == .SUCCESS;
        _ = linux.flock(f, LOCK_UN);
        if (!only_readers or sys.nowNs() - t0 > std.time.ns_per_s) return false;
        const ts: linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
        sys.nap(&ts);
    }
    return true;
}

var starter: sys.fd_t = -1;

pub fn tellStarter(text: []const u8) void {
    if (starter >= 0) sys.show(starter, text);
}

pub fn leaveStarter() void {
    if (starter >= 0) sys.close(starter);
    starter = -1;
}

/// The session file was opened (created or resumed): take its status file.
pub fn begin() void {
    if (!enabled or session.path.len == 0) return;
    end();
    var was: Info = .{};
    glance.begin(if (readLive(session.path, &was) and was.facts.known) was.facts else keptOf(session.path).facts);
    live_path = sidecar(session.path, ".live", &live_path_b);
    const f = sys.open(live_path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600) catch return;
    if (!lockOwn(f)) { // another awl has it
        sys.close(f);
        return;
    }
    live_fd = f;
    cur_step = 0;
    now_doing = "";
    now_ask = "";
    if (kind == .bg) { // a background agent's output goes to <session>.log
        var lb: [600]u8 = undefined;
        if (sys.open(sidecar(session.path, ".log", &lb), .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600)) |l| {
            if (starter < 0 and @import("personal.zig").place != null) starter = sys.dupHigh(2);
            _ = linux.dup2(l, 1);
            _ = linux.dup2(l, 2);
            sys.close(l);
        } else |_| {}
    }
    set(if (kind == .tui) .idle else .running);
}

pub fn linesCopied() void {
    if (!enabled) return;
    glance.begin(keptOf(session.path).facts);
    write();
}

/// The session file is being closed. A TUI's or a subagent's status file goes away; a background
/// agent's stays with its final state, for the dashboard.
pub fn end() void {
    if (live_fd < 0) return;
    if (kind != .bg) {
        var zb: [600]u8 = undefined;
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, live_path), 0);
    }
    sys.close(live_fd); // releases the lock
    live_fd = -1;
}

pub fn set(s: State) void {
    if (s == .running and state != .running and state != .waiting) {
        run_t0 = sys.wallSec();
        cur_step = 0;
        glance.newRun();
    }
    if (s != .waiting) now_ask = "";
    if (s != .running and s != .waiting) now_doing = "";
    state = s;
    since = sys.wallSec();
    write();
}

var tok_in: u64 = 0;
var tok_out: u64 = 0;

/// This awl's token totals after a model request (agent.zig), for /usage in another awl.
pub fn tokens(input: u64, output_: u64) void {
    tok_in = input;
    tok_out = output_;
    writeSoon();
}

/// A new model request in the turn.
pub fn progress(n: usize) void {
    cur_step = n;
    now_doing = "thinking";
    writeSoon();
}

/// A tool call started (from ui.tool).
pub fn activity(name0: []const u8, summary: []const u8) void {
    if (live_fd < 0) return;
    const name = cutUtf8(name0, doing_b.len / 2);
    now_doing = std.fmt.bufPrint(&doing_b, "{s} {s}", .{ name, cutUtf8(summary, doing_b.len - name.len - 1) }) catch name;
    writeSoon();
}

/// Something arrived (from the model, or a command's output): a reader can tell slow from stuck.
/// At most one write in 2 s.
pub fn beat() void {
    if (live_fd < 0 or kind == .tui or sys.nowNs() -| wrote < 2 * std.time.ns_per_s) return;
    write();
}
var wrote: u64 = 0; // nowNs of the last write

fn writeSoon() void {
    write(); // one small pwrite per step or tool call
}

pub fn write() void {
    if (live_fd < 0) return;
    wrote = sys.nowNs();
    var b = Buf.init(8192 + now_ask.len * 6); // an escaped byte is at most 6
    defer b.free();
    b.print("{{\"pid\":{d},\"kind\":\"{s}\",\"state\":\"{s}\",\"step\":{d},\"since\":{d},\"at\":{d},\"secs\":{d},\"changed\":{d},\"tin\":{d},\"tout\":{d},\"focused\":{d},\"explains\":1", .{
        linux.getpid(),                                         @tagName(kind),        @tagName(state), cur_step, since,                                       sys.wallSec(),
        if (run_t0 > 0) @max(sys.wallSec() - run_t0, 0) else 0, tools.files_changed.n, tok_in,          tok_out,  @intFromBool(focus == .in and kind == .tui),
    });
    glance.now().add(&b, .running);
    b.add(",\"doing\":");
    bufm.str(&b, now_doing);
    b.add(",\"ask\":");
    bufm.str(&b, now_ask);
    b.add("}\n");
    _ = linux.pwrite(live_fd, b.items().ptr, b.len, 0);
    _ = linux.ftruncate(live_fd, @intCast(b.len));
}

// ---- background agents ----

/// The environment of an awl started from this one (a background agent, a subagent): ours, with
/// the current model and `mode`, the advisor's server and key when `srv` names them, and
/// --effort, since the child starts as plain `awl`, and AWL_AGY_MODEL when /agy model set one;
/// a subagent (`sub`) also gets AWL_NETWORK=off. The strings live in `c`.
pub const ChildEnv = struct {
    own: [1024]?[*:0]const u8 = undefined,
    env: []?[*:0]const u8 = &.{},
    mb: [300]u8 = undefined,
    ob: [32]u8 = undefined,
    eb: [272]u8 = undefined,
    db: [40]u8 = undefined,
    tb: [48]u8 = undefined,
    ub: [4200]u8 = undefined,
    kb: [8200]u8 = undefined,
    cb: [4200]u8 = undefined,
    gb: [230]u8 = undefined,

    pub fn free(c: *ChildEnv) void {
        if (c.env.len > c.own.len) std.heap.page_allocator.free(c.env);
        c.env = &.{};
    }
};
/// The advisor's server and key (AWL_ADVISOR_URL, AWL_ADVISOR_KEY, AWL_ADVISOR_KEY_CMD), for childEnv.
/// With a url of its own, none of this awl's server settings or keys reach the child: a key goes
/// only to the server it was given for. --effort was for this awl's model, so the child gets none.
pub const Server = struct { url: ?[]const u8 = null, key: ?[]const u8 = null, key_cmd: ?[]const u8 = null };
pub fn childEnv(c: *ChildEnv, model: []const u8, mode: []const u8, sub: bool) ?[*:null]const ?[*:0]const u8 {
    return childEnvAt(c, model, mode, sub, null);
}
pub fn childEnvAt(c: *ChildEnv, model: []const u8, mode: []const u8, sub: bool, srv: ?Server) ?[*:null]const ?[*:0]const u8 {
    c.env = sys.envRoom(&c.own, sys.envp.len + 32) orelse return null;
    const model_e = std.fmt.bufPrintZ(&c.mb, "AWL_MODEL={s}", .{model}) catch return null;
    const mode_e = std.fmt.bufPrintZ(&c.ob, "AWL_MODE={s}", .{mode}) catch return null;
    const own_url = if (srv) |x| x.url != null else false;
    const url_e: ?[:0]const u8 = if (srv) |x| (if (x.url) |u| std.fmt.bufPrintZ(&c.ub, "AWL_URL={s}", .{u}) catch return null else null) else null;
    const key_e: ?[:0]const u8 = if (srv) |x| (if (x.key) |k| std.fmt.bufPrintZ(&c.kb, "AWL_KEY={s}", .{k}) catch return null else null) else null;
    const cmd_e: ?[:0]const u8 = if (srv) |x| (if (x.key_cmd) |k| std.fmt.bufPrintZ(&c.cb, "AWL_KEY_CMD={s}", .{k}) catch return null else null) else null;
    const effort_e: ?[:0]const u8 = if (srv != null) null else if (@import("agent.zig").sessionEffort()) |e| std.fmt.bufPrintZ(&c.eb, "AWL_REASONING={s}", .{e}) catch null else null;
    // /agy model: a background agent runs agy on this session's model, as /model and /mode carry over.
    const agy_e = @import("agy.zig").childEnv(&c.gb);
    // AWL_DEADLINE: a subagent (the agent tool, the advisor) ends before this run's steps stop, not on a clock of its own
    const dl_e: ?[:0]const u8 = if (!sub) null else if (@import("agent.zig").stopWall()) |t| std.fmt.bufPrintZ(&c.db, "AWL_DEADLINE=@{d}", .{t}) catch null else null;
    // AWL_BUDGET_TOKENS: a subagent has a share of this run's (tools.startSub), or none, never the whole of it
    const bt_e: ?[:0]const u8 = if (sub and @import("agent.zig").budget_tokens > 0) std.fmt.bufPrintZ(&c.tb, "AWL_BUDGET_TOKENS={d}", .{@import("agent.zig").budget_tokens}) catch null else null;
    const safe_e: ?[:0]const u8 = if (tools.approve_safe) "AWL_APPROVE=safe" else null;
    var n: usize = 0;
    for (sys.envp) |e| {
        const s = std.mem.span(e);
        if (std.mem.startsWith(u8, s, "AWL_SETTINGS=") or std.mem.startsWith(u8, s, "AWL_MODEL=") or std.mem.startsWith(u8, s, "AWL_MODE=") or std.mem.startsWith(u8, s, "AWL_APPROVE=") or std.mem.startsWith(u8, s, "AWL_FULL=")) continue;
        if (url_e != null and std.mem.startsWith(u8, s, "AWL_URL=")) continue;
        if (effort_e != null and std.mem.startsWith(u8, s, "AWL_REASONING=")) continue;
        if (agy_e != null and std.mem.startsWith(u8, s, "AWL_AGY_MODEL=")) continue;
        if (sub and std.mem.startsWith(u8, s, "AWL_NETWORK=")) continue;
        // Another server: this one's keys, auth kind and window are not the child's.
        if (own_url) if (std.mem.startsWith(u8, s, "AWL_KEY=") or std.mem.startsWith(u8, s, "AWL_KEY_CMD=") or std.mem.startsWith(u8, s, "AWL_AUTH=") or std.mem.startsWith(u8, s, "AWL_CTX=")) continue;
        if (key_e != null and std.mem.startsWith(u8, s, "AWL_KEY=")) continue;
        if (cmd_e != null and std.mem.startsWith(u8, s, "AWL_KEY_CMD=")) continue;
        if (dl_e != null and std.mem.startsWith(u8, s, "AWL_DEADLINE=")) continue;
        if (sub and std.mem.startsWith(u8, s, "AWL_BUDGET_TOKENS=")) continue;
        if (n + 12 >= c.env.len) break;
        c.env[n] = e;
        n += 1;
    }
    const net_e: ?[:0]const u8 = if (sub) "AWL_NETWORK=off" else null;
    for ([_]?[:0]const u8{ "AWL_SETTINGS=off", model_e, mode_e, url_e, effort_e, net_e, key_e, cmd_e, agy_e, dl_e, bt_e, safe_e }) |e| if (e) |v| {
        c.env[n] = v.ptr;
        n += 1;
    };
    c.env[n] = null;
    return @ptrCast(c.env.ptr);
}

/// Start a detached background agent in this folder on `prompt`; it continues the session
/// at `resume_path` when given. It uses the current model and mode.
pub fn spawn(prompt: marked.Text, resume_path: ?[]const u8, model: []const u8, mode: []const u8) bool {
    const memfd = linux.memfd_create("prompt", linux.MFD.CLOEXEC);
    if (linux.errno(memfd) != .SUCCESS) return false;
    const pf: sys.fd_t = @intCast(memfd);
    defer sys.close(pf);
    sys.writeAll(pf, prompt.bytes) catch return false;
    _ = linux.lseek(pf, 0, linux.SEEK.SET);
    var rb: [600]u8 = undefined;
    var ce: ChildEnv = .{};
    defer ce.free();
    const env = childEnv(&ce, model, mode, false) orelse return false;
    var argv: [8:null]?[*:0]const u8 = .{ "awl", "--bg", "--typed", null, null, null, null, null };
    var an: usize = 3;
    if (resume_path) |r| {
        argv[3] = "-r";
        argv[4] = (std.fmt.bufPrintZ(&rb, "{s}", .{r}) catch return false).ptr;
        an = 5;
    }
    if (@import("skills.zig").project_trusted) argv[an] = "--trust"; // the agent sees the skills this awl does
    const pid = linux.fork();
    if (linux.errno(pid) != .SUCCESS) return false;
    if (pid != 0) { // the middle child exits at once, so the agent is nobody's zombie
        var st: u32 = 0;
        _ = linux.wait4(@intCast(pid), &st, 0, null);
        return true;
    }
    _ = linux.setsid(); // no terminal: closing this one leaves the agent running
    if (linux.fork() != 0) linux.exit(0);
    const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    _ = linux.dup2(pf, 0);
    _ = linux.dup2(@intCast(devnull), 1);
    _ = linux.dup2(@intCast(devnull), 2);
    sys.unblockAll();
    _ = linux.execve("/proc/self/exe", &argv, env);
    linux.exit(127);
}

pub const Child = struct { pid: linux.pid_t, to: sys.fd_t, from: sys.fd_t };

pub fn startSession(folder: sys.fd_t, options: []const [*:0]const u8) ?Child {
    var argv: [66:null]?[*:0]const u8 = @splat(null);
    if (options.len + 2 > argv.len) return null;
    argv[0] = "awl";
    argv[1] = "--acp-session";
    for (options, 2..) |o, i| argv[i] = o;
    var env = Buf.init((sys.envp.len + 1) * @sizeOf(?[*:0]const u8));
    defer env.free();
    const vars = std.mem.bytesAsSlice(?[*:0]const u8, env.extend((sys.envp.len + 1) * @sizeOf(?[*:0]const u8)));
    for (sys.envp, vars[0..sys.envp.len]) |e, *v| v.* = e;
    vars[sys.envp.len] = null;
    var down: [2]i32 = undefined;
    var up: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&down, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    if (linux.errno(linux.pipe2(&up, .{ .CLOEXEC = true })) != .SUCCESS) {
        for (down) |fd| sys.close(fd);
        return null;
    }
    const parent = linux.getpid();
    const pid = linux.fork();
    if (linux.errno(pid) == .SUCCESS and pid == 0) {
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.TERM), 0, 0, 0);
        if (linux.getppid() != parent) linux.exit(1);
        if (linux.errno(linux.fchdir(folder)) != .SUCCESS) linux.exit(1);
        _ = linux.dup2(down[0], 0);
        _ = linux.dup2(up[1], 1);
        sys.unblockAll();
        _ = linux.execve("/proc/self/exe", &argv, @ptrCast(@alignCast(vars.ptr)));
        linux.exit(127);
    }
    sys.close(down[0]);
    sys.close(up[1]);
    if (linux.errno(pid) == .SUCCESS) return .{ .pid = @intCast(pid), .to = down[1], .from = up[0] };
    sys.close(down[1]);
    sys.close(up[0]);
    return null;
}

pub fn reap(pid: linux.pid_t) void {
    var status: u32 = 0;
    _ = linux.wait4(pid, &status, 0, null);
}

/// Watch `dir` for `mask`. -1 when inotify is not available (then the caller polls).
pub fn watchDir(dir: []const u8, mask: u32) sys.fd_t {
    const rc = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
    if (linux.errno(rc) != .SUCCESS) return -1;
    const fd: sys.fd_t = @intCast(rc);
    var zb: [512]u8 = undefined;
    const w = linux.inotify_add_watch(fd, sys.z(&zb, dir), mask);
    if (linux.errno(w) != .SUCCESS) {
        sys.close(fd);
        return -1;
    }
    return fd;
}

/// Empty the inotify fd so the next poll can sleep. Overflow is the caller's to notice.
pub fn drainWatch(fd: sys.fd_t) bool {
    var overflow = false;
    var b: [4096]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        const rc = linux.read(fd, &b, b.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return overflow;
                var off: usize = 0;
                while (off + @sizeOf(linux.inotify_event) <= rc) {
                    const ev: *const linux.inotify_event = @ptrCast(@alignCast(&b[off]));
                    off += @sizeOf(linux.inotify_event) + ev.len;
                    if (ev.mask & linux.IN.Q_OVERFLOW != 0) overflow = true;
                }
            },
            .INTR => continue,
            else => return overflow,
        }
    }
}

const Reply = union(enum) { answer: tools.Answer, question: []const u8 };

fn takeBgAnswer(ap: []const u8) ?Reply {
    const S = struct {
        var fb: [32 << 10]u8 = undefined;
    };
    const a = sys.readFile(ap, &S.fb) catch return null;
    var zb: [600]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, ap), 0);
    const c = if (a.len > 0) a[0] else 'n';
    if (c == 'e') return .{ .question = a[1..] };
    set(.running);
    return .{ .answer = switch (c) {
        'y' => .yes,
        'a' => if (tools.asking_once) .yes else .always,
        else => .no,
    } };
}

pub const Exchange = struct {
    asked: []const u8,
    said: []const u8 = "",
    by: enum { nobody_yet, model, awl } = .nobody_yet,
};

fn writeExchange(x: Exchange) void {
    var b = Buf.init((x.asked.len + x.said.len) * 6 + 256);
    defer b.free();
    b.print("{{\"by\":\"{s}\",\"asked\":", .{@tagName(x.by)});
    for ([_][]const u8{ x.asked, x.said }, 0..) |s, i| {
        if (i == 1) b.add(",\"said\":");
        var m = Buf.init(s.len * 2 + 64);
        defer m.free();
        m.add(s);
        if (redact.on) m.truncate(redact.scan(m.items()).len);
        bufm.str(&b, m.items());
    }
    b.add("}\n");
    if (!putSidecar(session.path, ".why", b.items())) _ = putSidecar(session.path, ".why", "");
}

pub fn readExchange(jsonl: []const u8, mem: *Buf) ?Exchange {
    mem.reset();
    var pb: [600]u8 = undefined;
    const f = sys.open(sidecar(jsonl, ".why", &pb), .{ .CLOEXEC = true }, 0) catch return null;
    defer sys.close(f);
    var b = Buf.init(mem.cap / 2);
    defer b.free();
    while (true) {
        const dst = b.extend(1 << 16);
        const n = sys.read(f, dst) catch return null;
        b.truncate(b.len - (dst.len - n));
        if (n == 0) break;
    }
    var kb: [16]u8 = undefined;
    const by = std.meta.stringToEnum(@FieldType(Exchange, "by"), field(b.items(), "by", &kb)) orelse return null;
    const asked = field(b.items(), "asked", mem.extend(b.len));
    return .{ .asked = asked, .said = field(b.items(), "said", mem.extend(b.len)), .by = by };
}

var answer_came = false;

fn endExplanation() void {
    var ab: [600]u8 = undefined;
    if (answer_came or !sys.exists(sidecar(session.path, ".answer", &ab))) return;
    answer_came = true;
    _ = linux.kill(linux.getpid(), .INT);
}

fn bgExplain(question: []const u8) bool {
    const agent = @import("agent.zig");
    const q = if (question.len > 0) question else agent.standard_question;
    var o = Buf.init(4 << 20);
    defer o.free();
    writeExchange(.{ .asked = q });
    tools.questions_asked += 1;
    answer_came = false;
    const tick_was = sys.tick;
    sys.tick = &endExplanation;
    const got = agent.explain(q, &o);
    sys.tick = tick_was;
    if (answer_came and got != .cancelled) sys.drainSignals();
    if (got == .cancelled) return answer_came;
    writeExchange(.{ .asked = q, .said = o.items(), .by = if (got == .answered) .model else .awl });
    return true;
}

/// --bg: an approval question. Waits for `<session>.answer` (written by the dashboard), or a stop.
/// The session directory is watched (`IN_CLOSE_WRITE`, `IN_MOVED_TO`: a plain write and
/// `putSidecar`'s rename) and polled with the signal fd; no timeout. Without inotify, check
/// the file every 5 s.
pub fn bgAsk() tools.Answer {
    _ = putSidecar(session.path, ".answer", ""); // a second y to the last question is no answer to this one
    _ = putSidecar(session.path, ".why", "");
    defer _ = putSidecar(session.path, ".why", "");
    ask_mem.reset();
    ask_mem.print("{s}: {s} {s}", .{ tools.ask_reason, tools.ask_tool, tools.ask_text });
    now_ask = ask_mem.items();
    set(.waiting);
    var lb: [300]u8 = undefined;
    var qb: [400]u8 = undefined;
    var tb: [900]u8 = undefined;
    tellStarter(std.fmt.bufPrint(&tb, "awl: waiting for your approval to {s}\nawl: to answer, open awl in a terminal and press \u{2190}; this agent goes on only then\n", .{fit.row(askLine(&lb), 400)}) catch "awl: waiting for your approval: open awl in a terminal and press \u{2190}\n");
    bgNotify("awl agent asks", std.fmt.bufPrint(&qb, "wants to {s} · answer with ← in awl", .{askLine(&lb)}) catch "");
    var ab: [600]u8 = undefined;
    const ap = sidecar(session.path, ".answer", &ab);
    var db: [400]u8 = undefined;
    const ino = if (session.dirPath(&db)) |d| watchDir(d, linux.IN.CLOSE_WRITE | linux.IN.MOVED_TO | linux.IN.ONLYDIR | linux.IN.DONT_FOLLOW) else -1;
    defer if (ino >= 0) sys.close(ino);
    while (true) {
        if (takeBgAnswer(ap)) |r| switch (r) {
            .answer => |a| return a,
            .question => |q| {
                if (bgExplain(q)) continue;
                set(.running);
                return .cancel;
            },
        };
        var p = [2]linux.pollfd{
            .{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = ino, .events = linux.POLL.IN, .revents = 0 },
        };
        _ = sys.poll(&p, 2, if (ino >= 0) -1 else 5000);
        if (p[0].revents != 0) {
            sys.drainSignals();
            set(.running);
            return .cancel;
        }
        if (ino >= 0 and p[1].revents != 0) _ = drainWatch(ino);
    }
}

var inbox_mem = Buf.init(64 << 20);

/// --bg: messages sent from the dashboard, taken before the next step.
pub fn bgSteer() ?marked.Text {
    var ib: [600]u8 = undefined;
    var tb: [600]u8 = undefined;
    const ip = sidecar(session.path, ".inbox", &ib);
    const tp = sidecar(session.path, ".inbox.taking", &tb);
    var z1: [600]u8 = undefined;
    var z2: [600]u8 = undefined;
    // A taken file still there was never read to its end (this agent was killed mid-take, or the
    // take below gave up): it is read first, and the newer inbox waits for the next take. Only
    // the session's one agent takes, so nothing else makes this file between the check and the rename.
    if (!sys.exists(tp)) _ = linux.renameat(linux.AT.FDCWD, sys.z(&z1, ip), linux.AT.FDCWD, sys.z(&z2, tp));
    inbox_mem.reset();
    const f = sys.open(tp, .{ .CLOEXEC = true }, 0) catch return null;
    defer sys.close(f);
    // A sender that opened the file before the rename may still be writing: it holds this lock
    // while it does. The file is removed before the lock is let go, so a sender that gets the
    // lock next sees a file with no name (inboxPut) and starts a new inbox.
    if (!inboxLock(f)) return null; // the taken file stays: the next take reads it
    while (true) {
        const dst = inbox_mem.extend(1 << 16);
        const got = sys.read(f, dst) catch return null; // not read to its end: it stays too
        inbox_mem.truncate(inbox_mem.len - (dst.len - got));
        if (got == 0) break;
    }
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&z1, tp), 0);
    const t = marked.enter(inbox_mem.items(), .pasted);
    const sent = std.mem.trim(u8, t.bytes, " \n");
    return if (sent.len > 0) .{ .bytes = sent } else null;
}

// ---- desktop notifications ----
// Only for something the user has to act on (an approval question) or a long result they may be
// waiting for, never while they are looking at awl: a TUI writes its terminal's focus to its status
// file, and a background agent stays quiet while any awl TUI has the focus.

/// AWL_NOTIFY: `off`, or the seconds a turn must run before its end is worth a notification.
pub fn notifyMinSecs() ?u32 {
    const v = sys.getenv("AWL_NOTIFY") orelse return 15;
    if (std.mem.eql(u8, v, "off")) return null;
    return std.fmt.parseInt(u32, v, 10) catch 15;
}

/// `notify-send -a awl TITLE BODY` in a detached process (sys.systemTool finds it: never on PATH,
/// which sandboxed commands may write). Nothing with AWL_NOTIFY=off.
pub fn desktop(title: [*:0]const u8, body: []const u8) void {
    if (notifyMinSecs() == null) return;
    var eb: [600]u8 = undefined;
    const exe = sys.systemTool("notify-send", &eb) orelse return;
    var mb: [300]u8 = undefined; // one line, cut short: a whole command does not fit a notification
    const line = oneLine(body, &mb);
    const pid = linux.fork();
    if (pid != 0) { // fork twice: the middle child exits at once and is waited for, so no zombie is left
        var st: u32 = 0;
        if (linux.errno(pid) == .SUCCESS) _ = linux.wait4(@intCast(pid), &st, 0, null);
        return;
    }
    if (linux.fork() != 0) linux.exit(0);
    const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    _ = linux.dup2(@intCast(devnull), 0);
    _ = linux.dup2(@intCast(devnull), 1);
    _ = linux.dup2(@intCast(devnull), 2);
    sys.unblockAll();
    var env: [1024]?[*:0]const u8 = undefined;
    const argv = [_:null]?[*:0]const u8{ exe.ptr, "-a", "awl", title, line.ptr };
    _ = linux.execve(exe.ptr, &argv, sys.childEnvp(sys.envp, &env));
    linux.exit(0);
}

/// `s` as one line in `buf`: control characters become spaces, and what does not fit is cut at a
/// character boundary and ends in "…".
fn oneLine(s: []const u8, buf: []u8) [:0]const u8 {
    const ell = "…";
    const fits = s.len < buf.len;
    const t = if (fits) s else cutUtf8(s, buf.len - 1 - ell.len);
    for (t, 0..) |c, i| buf[i] = if (c < 32 or c == 127) ' ' else c;
    var n = t.len;
    if (!fits) {
        @memcpy(buf[n .. n + ell.len], ell);
        n += ell.len;
    }
    buf[n] = 0;
    return buf[0..n :0];
}

/// At most `max` bytes of `s`, never ending inside a UTF-8 character.
pub fn cutUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1; // s[n] is the first byte left out: back to a character's start
    return s[0..n];
}

fn wholeUtf8(s: []const u8) []const u8 {
    var k = s.len;
    while (k > 0 and s.len - k < 3 and (s[k - 1] & 0xC0) == 0x80) k -= 1;
    if (k == 0) return s;
    const need = std.unicode.utf8ByteSequenceLength(s[k - 1]) catch return s;
    return if (k - 1 + need > s.len) s[0 .. k - 1] else s;
}

test "notification text: one line, cut on a character boundary with an ellipsis" {
    var b: [12]u8 = undefined;
    try std.testing.expectEqualStrings("a b", oneLine("a\nb", &b));
    try std.testing.expectEqualStrings("abcdefgh…", oneLine("abcdefghijklmnop", &b));
    try std.testing.expectEqualStrings("abcdefg…", oneLine("abcdefg\u{e9}xyz", &b)); // é would straddle the cut
    try std.testing.expectEqualStrings("ab", cutUtf8("ab\u{20ac}", 4)); // € is 3 bytes: none of it
    try std.testing.expectEqualStrings("ab\u{20ac}", cutUtf8("ab\u{20ac}c", 5));
}

/// "<reason>: <tool> <command>" for a notification, the command cut short with "…".
pub fn askLine(buf: []u8) []const u8 {
    const t = cutUtf8(tools.ask_text, 160);
    return std.fmt.bufPrint(buf, "{s}: {s} {s}{s}", .{ cutUtf8(tools.ask_reason, 80), cutUtf8(tools.ask_tool, 40), t, if (t.len < tools.ask_text.len) "…" else "" }) catch "";
}

/// This TUI's terminal focus, from its focus reports. Unknown until one arrives (a terminal or
/// tmux that sends none stays unknown): only a reported "out" counts as away, only "in" as watched.
pub const Focus = enum { unknown, in, out };
pub var focus: Focus = .unknown;
pub fn setFocused(f: bool) void {
    @import("selcopy.zig").resumed(); // a stop and continue before this report: it came first
    setFocus(if (f) .in else .out);
}
/// Every change also drops what copy on select has queued: it was selected under the old focus.
pub fn setFocus(v: Focus) void {
    if (v == focus) return;
    focus = v;
    @import("selcopy.zig").discard();
    write();
}

/// Is an awl TUI on this machine in the focused window (its terminal reported focus in)? Then it
/// shows what happened, and a background agent sends no notification.
fn tuiFocused() bool {
    var db: [400]u8 = undefined;
    const d = session.dirPath(&db) orelse return false;
    const dfd = sys.open(d, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return false;
    defer sys.close(dfd);
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch return false;
        if (got == 0) return false;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            off += e.reclen;
            const nm = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off - e.reclen + @offsetOf(linux.dirent64, "name")])), 0);
            if (!std.mem.endsWith(u8, nm, ".live") or nm.len > 72) continue;
            var pb: [600]u8 = undefined;
            const jsonl = std.fmt.bufPrint(&pb, "{s}/{s}.jsonl", .{ d, nm[0 .. nm.len - 5] }) catch continue;
            var info: Info = .{};
            if (readLive(jsonl, &info) and info.alive and info.kind == .tui and info.focused) return true;
        }
    }
}

/// --bg: a notification naming this agent's task, unless an awl TUI has the focus.
fn bgNotify(title: [*:0]const u8, what: []const u8) void {
    if (tuiFocused()) return;
    var tb: [title_head]u8 = undefined;
    var title_b: [120]u8 = undefined;
    const task = titleOf(session.path, &title_b, &tb);
    var mb: [600]u8 = undefined;
    desktop(title, std.fmt.bufPrint(&mb, "“{s}” {s}", .{ cutUtf8(task, 120), what }) catch return);
}

/// --bg: the run ended. A long run that finished or failed is told; a stop is the user's own doing.
pub fn bgEnded(s: State) void {
    if (s == .stopped) return;
    const min = notifyMinSecs() orelse return;
    if (sys.wallSec() - run_t0 < min) return;
    bgNotify(if (s == .done) "awl agent finished" else "awl agent failed", if (s == .done) "is done · ← in awl to see it" else "failed · ← in awl to see it");
}

// ---- readers: the dashboard and the status line ----

pub const Info = struct {
    alive: bool = false,
    kind: Kind = .tui,
    state: State = .idle,
    pid: i32 = 0,
    step: u32 = 0,
    since: i64 = 0,
    at: i64 = 0, // wall clock of the last write: when it last did anything
    secs: u32 = 0, // of its run, at that time
    changed: u32 = 0,
    tin: u64 = 0, // tokens in and out so far
    tout: u64 = 0,
    focused: bool = false, // a TUI whose terminal has the focus
    explains: bool = false,
    facts: glance.Facts = .{},
    doing_b: [160]u8 = undefined,
    doing_n: usize = 0,
    ask_b: [400]u8 = undefined,
    ask_n: usize = 0,
    pub fn doing(i: *const Info) []const u8 {
        return i.doing_b[0..i.doing_n];
    }
    /// Its start, for one row of a list; readQuestion has all of it.
    pub fn question(i: *const Info) []const u8 {
        return i.ask_b[0..i.ask_n];
    }
    /// Seconds since its run started.
    pub fn elapsed(i: *const Info) u32 {
        return std.math.lossyCast(u32, i.secs + @max(sys.wallSec() - i.at, 0));
    }
    /// Seconds since it last did anything, when long enough to say so (else 0).
    pub fn quiet(i: *const Info) u32 {
        const q = sys.wallSec() - i.at;
        return if (i.state == .running and i.at > 0 and q >= quiet_min) std.math.lossyCast(u32, q) else 0;
    }
    /// Running or waiting in a live background agent.
    pub fn active(i: *const Info) bool {
        return i.alive and i.kind == .bg and (i.state == .running or i.state == .waiting);
    }
};

pub const quiet_min = 10;

/// The status file of the session at `jsonl`, if it has one.
pub fn readLive(jsonl: []const u8, out: *Info) bool {
    var pb: [600]u8 = undefined;
    const p = sidecar(jsonl, ".live", &pb);
    const f = sys.open(p, .{ .CLOEXEC = true }, 0) catch return false;
    defer sys.close(f);
    var b: [6144]u8 = undefined;
    const n = sys.read(f, &b) catch return false;
    const j = b[0..n];
    if (n < 10 or j[0] != '{') return false;
    out.* = .{};
    out.alive = linux.errno(linux.flock(f, LOCK_SH | LOCK_NB)) != .SUCCESS; // held: its owner runs
    out.kind = std.meta.stringToEnum(Kind, field(j, "kind", &out.doing_b)) orelse .tui;
    out.state = std.meta.stringToEnum(State, field(j, "state", &out.doing_b)) orelse .idle;
    out.pid = std.math.lossyCast(i32, num(j, "pid"));
    out.step = std.math.lossyCast(u32, num(j, "step"));
    out.since = num(j, "since");
    out.at = num(j, "at");
    out.secs = std.math.lossyCast(u32, num(j, "secs"));
    out.changed = std.math.lossyCast(u32, num(j, "changed"));
    out.tin = @intCast(@max(num(j, "tin"), 0));
    out.tout = @intCast(@max(num(j, "tout"), 0));
    out.focused = num(j, "focused") == 1;
    out.explains = num(j, "explains") == 1;
    out.facts = glance.Facts.read(j);
    out.ask_n = field(j, "ask", &out.ask_b).len;
    out.doing_n = field(j, "doing", &out.doing_b).len;
    return true;
}

/// All of the question the session at `jsonl` waits on, into `out` ("" when there is none, or its
/// status file is being written right now).
pub fn readQuestion(jsonl: []const u8, out: *Buf) []const u8 {
    out.reset();
    var pb: [600]u8 = undefined;
    const f = sys.open(sidecar(jsonl, ".live", &pb), .{ .CLOEXEC = true }, 0) catch return "";
    defer sys.close(f);
    var b = Buf.init(out.cap * 6);
    defer b.free();
    while (true) {
        const dst = b.extend(1 << 16);
        const n = sys.read(f, dst) catch return "";
        b.truncate(b.len - (dst.len - n));
        if (n == 0) break;
    }
    if (!std.mem.endsWith(u8, b.items(), "\"}\n")) return "";
    const q = field(b.items(), "ask", out.extend(b.len));
    out.truncate(q.len);
    return q;
}

/// Integer field `key` of a flat JSON object awl wrote (0 when missing).
pub fn num(j: []const u8, key: []const u8) i64 {
    const v = value(j, key) orelse return 0;
    var e: usize = 0;
    if (e < v.len and v[e] == '-') e += 1;
    while (e < v.len and std.ascii.isDigit(v[e])) e += 1;
    return std.math.clamp(std.fmt.parseInt(i64, v[0..e], 10) catch 0, -(1 << 40), 1 << 40);
}

/// What follows `"key":` (and any spaces) in `j`.
fn value(j: []const u8, key: []const u8) ?[]const u8 {
    var kb: [40]u8 = undefined;
    const k = std.fmt.bufPrint(&kb, "\"{s}\":", .{key}) catch return null;
    const i = std.mem.indexOf(u8, j, k) orelse return null;
    return std.mem.trimStart(u8, j[i + k.len ..], " \t\n\r");
}

/// String field `key` of a JSON object, decoded into `out` (cut to fit).
pub fn field(j: []const u8, key: []const u8, out: []u8) []const u8 {
    const v = value(j, key) orelse return out[0..0];
    if (v.len == 0 or v[0] != '"') return out[0..0];
    return unquote(v[1..], out);
}

/// The body of a JSON string (starting after its opening quote), decoded into `out`.
pub fn unquote(s: []const u8, out: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len and n < out.len) : (i += 1) {
        const c = s[i];
        if (c == '"') break;
        if (c != '\\' or i + 1 >= s.len) {
            out[n] = c;
            n += 1;
            continue;
        }
        i += 1;
        switch (s[i]) {
            'n' => out[n] = '\n',
            't' => out[n] = '\t',
            'r' => out[n] = '\r',
            'u' => {
                var cp = if (i + 4 < s.len) std.fmt.parseInt(u21, s[i + 1 .. i + 5], 16) catch '?' else '?';
                i += 4;
                if (cp >> 10 == 0x36 and i + 7 <= s.len and s[i + 1] == '\\' and s[i + 2] == 'u') {
                    const low = std.fmt.parseInt(u21, s[i + 3 .. i + 7], 16) catch 0;
                    if (low >> 10 == 0x37) {
                        cp = 0x10000 + (((cp & 0x3ff) << 10) | (low & 0x3ff));
                        i += 6;
                    }
                }
                var eb: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(if (cp >= 0xD800 and cp <= 0xDFFF) 0xFFFD else cp, &eb) catch 1;
                if (n + len > out.len) break;
                @memcpy(out[n .. n + len], eb[0..len]);
                n += len;
                continue;
            },
            else => |x| out[n] = x,
        }
        n += 1;
    }
    return wholeUtf8(out[0..n]);
}

test "a session's title: the first prompt, found behind the start and prompt records" {
    var pb: [64]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "/tmp/awl-title-{d}.jsonl", .{linux.getpid()}) catch unreachable;
    const f = try sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
    var zb: [80]u8 = undefined;
    defer _ = linux.unlink(sys.z(&zb, p));
    try sys.writeAll(f, "{\"awl\":\"0.1.0\",\"model\":\"qwen3.6-35b-a3b\",\"cwd\":\"/home/someone/Work/a-project\"}\n" ++
        "{\"awl\":\"start\",\"t\":\"2026-12-12T16:14:35.815Z\",\"how\":\"new\",\"version\":\"0.1.0\",\"commit\":\"dfe3092\",\"pid\":2108035,\"ui\":\"bg\",\"endpoint\":\"http://127.0.0.1:12434\",\"model\":\"qwen3.6-35b-a3b\",\"mode\":\"auto\",\"sandbox\":\"on\",\"network\":\"ask\",\"context\":\"fresh\",\"window\":262144,\"system_bytes\":3754,\"git_branch\":\"main\",\"git_commit\":\"16c56bf\"}\n" ++
        "{\"awl\":\"prompt\",\"t\":\"2026-12-12T16:14:35.815Z\",\"by\":\"user\"}\n" ++
        "{\"role\":\"user\",\"content\":\"port the parser\\nthen run the tests\"}\n");
    sys.close(f);
    var tb: [title_head]u8 = undefined; // what bgNotify reads
    var out: [120]u8 = undefined;
    try std.testing.expectEqualStrings("port the parser then run the tests", titleOf(p, &out, &tb));
}

test "unquote and fields" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("a\"b\nc é", unquote("a\\\"b\\nc \\u00e9\" tail", &b));
    const j = "{\"pid\":42,\"state\":\"waiting\",\"ask\":\"network: curl \\\"x\\\"\"}";
    try std.testing.expectEqual(@as(i64, 42), num(j, "pid"));
    try std.testing.expectEqualStrings("waiting", field(j, "state", &b));
    try std.testing.expectEqualStrings("network: curl \"x\"", field(j, "ask", &b));
    try std.testing.expectEqual(@as(i64, 0), num(j, "nope"));
    try std.testing.expectEqualStrings("sleep 3", field("{\"command\": \"sleep 3\"}", "command", &b)); // models put spaces in

}

/// How much of a session file holds its first prompt's start: the meta line (model, folder), the
/// `start` record (endpoint, model, git branch) and the `prompt` record come before it.
pub const title_head = 4096;

/// The name a session goes by: its title file, else its first prompt (one line).
pub fn titleOf(jsonl: []const u8, out: []u8, scratch: []u8) []const u8 {
    const named = titleFile(jsonl, out);
    if (named.len > 0) return named;
    const text = sys.readFile(jsonl, scratch) catch return out[0..0];
    return firstPrompt(text, out);
}

pub fn forkNote(meta: []const u8, shown: []const u8, out: []u8) []const u8 {
    const from = session.origin(meta) orelse return out[0..0];
    var db: [400]u8 = undefined;
    var pb: [600]u8 = undefined;
    var tb: [120]u8 = undefined;
    var sb: [16384]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ session.dirPath(&db) orelse "", from.file }) catch "";
    const title = titleOf(p, &tb, &sb);
    if (title.len == 0) return std.fmt.bufPrint(out, "fork of a deleted conversation", .{}) catch out[0..0];
    if (std.mem.cutSuffix(u8, shown, fork_mark)) |name| if (std.mem.startsWith(u8, title, name[0..@min(name.len, title.len)])) return out[0..0];
    if (shown.len > 0 and std.mem.startsWith(u8, title, shown[0..@min(shown.len, title.len)])) return std.fmt.bufPrint(out, "fork", .{}) catch out[0..0];
    return std.fmt.bufPrint(out, "fork of “{s}”", .{title}) catch out[0..0];
}
pub const fork_mark = " (fork)";

pub fn nameCopy(jsonl: []const u8, of: []const u8, mark: []const u8) void {
    var ob: [1024]u8 = undefined;
    var sb: [16384]u8 = undefined;
    const title = titleOf(of, &ob, &sb);
    const name = std.mem.cutSuffix(u8, title, mark) orelse title;
    const dots = "…";
    const room = title_max - mark.len;
    var cols: usize = 150;
    var n = fit.prefix(name, cols);
    while (cols > 1 and n + (if (n < name.len) dots.len else 0) > room) {
        cols -= 1;
        n = fit.prefix(name, cols);
    }
    var tb: [title_max]u8 = undefined;
    _ = putSidecar(jsonl, ".title", std.fmt.bufPrint(&tb, "{s}{s}{s}", .{ std.mem.cutSuffix(u8, name[0..n], "\u{200d}") orelse name[0..n], if (n < name.len) dots else "", mark }) catch mark);
}
const title_max = 160;

pub fn forkOf(jsonl: []const u8, shown: []const u8, out: []u8) []const u8 {
    var fb: [16384]u8 = undefined;
    const text = sys.readFile(jsonl, &fb) catch return out[0..0];
    return forkNote(text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse 0], shown, out);
}

/// The name in a session's title file, or "".
fn titleFile(jsonl: []const u8, out: []u8) []const u8 {
    var pb: [600]u8 = undefined;
    var whole: [1024]u8 = undefined;
    const t = sys.readFile(sidecar(jsonl, ".title", &pb), &whole) catch return out[0..0];
    const s = cutUtf8(withheld(&whole, std.mem.trim(u8, t, " \r\n\t")), out.len);
    @memcpy(out[0..s.len], s);
    return out[0..s.len];
}

/// A user message's text as it is in the JSON, after its opening quote: the content string, or the
/// text part that comes first when the message carries images. Null for any other line.
pub fn promptBody(line: []const u8) ?[]const u8 {
    const plain = "{\"role\":\"user\",\"content\":\"";
    const parts = "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"";
    if (std.mem.startsWith(u8, line, plain)) return line[plain.len..];
    if (std.mem.startsWith(u8, line, parts)) return line[parts.len..];
    return null;
}

/// A user message's text, decoded into `out` (the text part when it carries images).
pub fn userText(m: []const u8, out: []u8) []const u8 {
    return unquote(promptBody(m) orelse return out[0..0], out);
}

/// The first user prompt in session text, as one line (a leading [note] skipped), its credentials withheld: the
/// session may be from before awl did that, or from a run with AWL_REDACT=off.
pub fn firstPrompt(text: []const u8, out: []u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        var body = promptBody(line) orelse continue;
        if (std.mem.startsWith(u8, body, "[")) { // a note from /undo, /mode or !cmd comes first
            if (std.mem.indexOf(u8, body, "]\\n\\n")) |k| body = body[k + 5 ..];
        }
        var message = Buf.init(body.len);
        defer message.free();
        var named: [80]u8 = undefined;
        const typed = @import("prompts.zig").withoutBlocks(unquote(body, message.extend(body.len)), &named);
        var whole: [1024]u8 = undefined; // more than a title holds: a key that the title's end cuts is seen too
        const head = cutUtf8(typed, whole.len);
        @memcpy(whole[0..head.len], head);
        const s0 = std.mem.trim(u8, withheld(&whole, whole[0..head.len]), " \n\t\r");
        const s = out[0..cutUtf8(s0, out.len).len];
        @memcpy(s, s0[0..s.len]);
        for (s) |*c| if (c.* == '\n' or c.* == '\t' or c.* == '\r') {
            c.* = ' ';
        };
        return std.mem.trimEnd(u8, s, " ");
    }
    return out[0..0];
}

/// `s`, which lies in `b`, with its credentials replaced.
fn withheld(b: []u8, s: []const u8) []const u8 {
    const at = @intFromPtr(s.ptr) - @intFromPtr(b.ptr);
    return if (redact.on) b[at..][0..redact.scan(b[at..][0..s.len]).len] else s;
}

test "a title withholds a key, whole or cut by the title's end" {
    const t = std.testing;
    const was = redact.on;
    redact.on = true;
    defer redact.on = was;
    const key = "sk-" ++ "proj-" ++ "A1b2C3d4E5f6G7h8J9k0" ** 2;
    const head = "{\"role\":\"user\",\"content\":\"";
    var out: [160]u8 = undefined;
    try t.expectEqualStrings("why does [REDACTED] fail", firstPrompt(head ++ "why does " ++ key ++ "\\nfail\"}\n", &out));
    var small: [20]u8 = undefined;
    try t.expectEqualStrings("why does [REDACTED]", firstPrompt(head ++ "why does " ++ key ++ " fail\"}\n", &small));
    try t.expectEqualStrings("a b", firstPrompt(head ++ "a\\nb\"}\n", &out));
    const skill = "<skill name=\\\"tdd\\\" location=\\\"/s/SKILL.md\\\">\\nBODY";
    try t.expectEqualStrings("fix it /tdd now", firstPrompt(head ++ skill ++ "\\n</skill>\\n\\nfix it /tdd now\"}\n", &out));
    try t.expectEqualStrings("/tdd", firstPrompt(head ++ skill ++ "\\n</skill>\"}\n", &out));
    try t.expectEqualStrings("both", firstPrompt(head ++ skill ++ "\\n</skill>\\n\\n" ++ skill ++ "\\n</skill>\\n\\nboth\"}\n", &out));
    try t.expectEqualStrings("/tdd", firstPrompt(head ++ skill ++ " cut", &out));
}

/// One saved session, for the dashboard.
pub const Row = struct {
    name_b: [72]u8 = undefined,
    name_n: usize = 0,
    title_b: [title_max]u8 = undefined,
    title_n: usize = 0,
    cwd_b: [300]u8 = undefined,
    cwd_n: usize = 0,
    model_b: [80]u8 = undefined,
    model_n: usize = 0,
    parent_b: [72]u8 = undefined, // a subagent's: its parent session's file name
    parent_n: usize = 0,
    fork_b: [160]u8 = undefined,
    fork_n: usize = 0,
    fork_said: bool = false,
    mtime: i64 = 0,
    size: u64 = 0,
    has_live: bool = false,
    live: Info = .{},
    final: Final = .{}, // a subagent's or background agent's that no longer runs
    pub fn name(r: *const Row) []const u8 {
        return r.name_b[0..r.name_n];
    }
    pub fn title(r: *const Row) []const u8 {
        return r.title_b[0..r.title_n];
    }
    pub fn cwd(r: *const Row) []const u8 {
        return r.cwd_b[0..r.cwd_n];
    }
    pub fn model(r: *const Row) []const u8 {
        return r.model_b[0..r.model_n];
    }
    pub fn parent(r: *const Row) []const u8 {
        return r.parent_b[0..r.parent_n];
    }
    pub fn fork(r: *const Row) []const u8 {
        return r.fork_b[0..r.fork_n];
    }
    pub fn path(r: *const Row, buf: []u8) []const u8 {
        var db: [400]u8 = undefined;
        const d = session.dirPath(&db) orelse return "";
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ d, r.name() }) catch "";
    }
    /// Re-read only the status file (cheap; the dashboard does it several times a second).
    pub fn refreshLive(r: *Row) void {
        var pb: [600]u8 = undefined;
        const p = r.path(&pb);
        r.has_live = readRowLive(p, &r.live);
        r.readFinal(p, true); // it had a status file: it ran
    }
    pub fn refreshFiles(r: *Row) void {
        var pb: [600]u8 = undefined;
        const p = r.path(&pb);
        var zb: [600]u8 = undefined;
        r.stat(linux.AT.FDCWD, sys.z(&zb, p), 0);
        const ran = r.has_live or r.final.state != .idle;
        r.has_live = readRowLive(p, &r.live);
        r.readFinal(p, ran or r.has_live);
    }
    fn stat(r: *Row, fd: sys.fd_t, p: [*:0]const u8, flags: u32) void {
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, p, flags, .{ .SIZE = true, .MTIME = true }, &st)) != .SUCCESS) return;
        r.mtime = st.mtime.sec;
        r.size = st.size;
    }
    fn readFinal(r: *Row, p: []const u8, started: bool) void {
        r.final = if (r.has_live and (r.live.alive or r.live.kind != .bg) or !r.has_live and r.parent_n == 0) .{} else finalOf(p, started);
    }
};

/// How the last run in a session ended, from its `end` record (docs/log.md): the session file keeps it
/// after the status file is gone. `idle`: not known (a session from before there were records).
pub const Final = struct {
    state: State = .idle,
    ms: u64 = 0,
    why_b: [300]u8 = undefined,
    why_n: usize = 0,
    pub fn why(f: *const Final) []const u8 {
        return f.why_b[0..f.why_n];
    }
};

/// `started`: a process ran in this session, so no `end` record at its end means it was killed.
/// Only for a session nothing runs in now.
pub fn finalOf(jsonl: []const u8, started: bool) Final {
    var out: Final = .{};
    const f = sys.open(jsonl, .{ .CLOEXEC = true }, 0) catch return out;
    defer sys.close(f);
    const size = linux.lseek(f, 0, linux.SEEK.END);
    if (linux.errno(size) != .SUCCESS) return out;
    var b: [12 << 10]u8 = undefined; // an `end` record's error is at most 1 KB, each byte six at most
    const n = sys.check(linux.pread(f, &b, b.len, @intCast(size -| b.len))) catch return out;
    const text = std.mem.trimEnd(u8, b[0..n], "\n");
    const line = text[if (std.mem.lastIndexOfScalar(u8, text, '\n')) |i| i + 1 else 0..];
    if (!std.mem.startsWith(u8, line, "{\"awl\":\"end\"")) {
        if (started) out.state = .failed;
        return out;
    }
    return endOf(line, tools.sub_ms);
}

fn endOf(line: []const u8, parent_stops_at_ms: u64) Final {
    var out: Final = .{};
    out.ms = @intCast(@max(num(line, "ms"), 0));
    var eb: [1200]u8 = undefined;
    const err = cutUtf8(withheld(&eb, field(line, "error", &eb)), out.why_b.len);
    @memcpy(out.why_b[0..err.len], err);
    out.why_n = err.len;
    var ob: [16]u8 = undefined;
    const o = field(line, "outcome", &ob);
    const eq = std.mem.eql;
    out.state = if (eq(u8, o, "done")) .done else if (eq(u8, o, "deadline")) .timed_out else if (eq(u8, o, "cancelled"))
        // its parent stops a subagent at its time limit as a user would, with SIGINT: only the time tells
        (if (out.ms + 2000 >= parent_stops_at_ms) .timed_out else .stopped)
    else if (std.mem.indexOf(u8, out.why(), "(AWL_TIMEOUT)") != null) .timed_out else .failed;
    if (eq(u8, o, "max_steps") and out.why_n == 0) {
        const m = "it reached its step limit (AWL_MAX_STEPS)";
        @memcpy(out.why_b[0..m.len], m);
        out.why_n = m.len;
    }
    return out;
}

pub const Kept = struct { facts: glance.Facts = .{}, last: Final = .{} };

pub fn keptOf(jsonl: []const u8) Kept {
    var kept: Kept = .{};
    const f = sys.open(jsonl, .{ .CLOEXEC = true }, 0) catch return kept;
    defer sys.close(f);
    const size = linux.lseek(f, 0, linux.SEEK.END);
    if (linux.errno(size) != .SUCCESS) return kept;
    var b: [64 << 10]u8 = undefined;
    const n = sys.check(linux.pread(f, &b, b.len, @intCast(size -| b.len))) catch return kept;
    var last_known = false;
    var lines = std.mem.splitBackwardsScalar(u8, b[0..n], '\n');
    while (lines.next()) |line| {
        const ended = std.mem.startsWith(u8, line, "{\"awl\":\"end\"");
        if (!last_known) {
            last_known = ended or std.mem.startsWith(u8, line, "{\"awl\":\"prompt\"");
            if (ended) kept.last = endOf(line, std.math.maxInt(u64));
        }
        if (!kept.facts.known and (ended or std.mem.startsWith(u8, line, "{\"awl\":\"undo\""))) kept.facts = glance.Facts.read(line);
        if (last_known and kept.facts.known) return kept;
    }
    return kept;
}

test "keptOf: the newest counts a session's file has, and how its last turn ended" {
    const t = std.testing;
    var pb: [64]u8 = undefined;
    const p = try std.fmt.bufPrint(&pb, "/tmp/awl-kept-{d}.jsonl", .{linux.getpid()});
    var zb: [80]u8 = undefined;
    defer _ = linux.unlink(sys.z(&zb, p));
    const first = "{\"awl\":\"end\",\"outcome\":\"done\",\"ms\":5000,\"plus\":9,\"minus\":1,\"plan_done\":1,\"plan_of\":2,\"branch\":\"b\"}\n";
    const prompt = "{\"awl\":\"prompt\"}\n{\"role\":\"user\",\"content\":\"{\\\"awl\\\":\\\"end\\\",\\\"plus\\\":7\"}\n";
    for ([_]struct { []const u8, ?u32, State, u64 }{
        .{ first, 9, .done, 5000 },
        .{ first ++ "{\"awl\":\"undo\",\"files\":1,\"plus\":0,\"minus\":0}\n", 0, .done, 5000 },
        .{ first ++ prompt, 9, .idle, 0 },
        .{ first ++ prompt ++ "{\"awl\":\"end\",\"outcome\":\"cancelled\",\"ms\":1900000}\n", 9, .stopped, 1_900_000 },
        .{ "{\"awl\":\"end\",\"outcome\":\"done\",\"ms\":7}\n", null, .done, 7 },
        .{ prompt, null, .idle, 0 },
    }) |c| {
        const f = try sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try sys.writeAll(f, "{\"awl\":\"0.1.0\"}\n");
        try sys.writeAll(f, c[0]);
        sys.close(f);
        const got = keptOf(p);
        errdefer std.debug.print("{s}\n", .{c[0]});
        try t.expectEqual(c[1] != null, got.facts.known);
        try t.expectEqual(c[1] orelse 0, got.facts.plus);
        try t.expectEqual(c[2], got.last.state);
        try t.expectEqual(c[3], got.last.ms);
    }
}

test "finalOf: a key in a run's error is withheld, also where the shown part ends" {
    const t = std.testing;
    const was = redact.on;
    redact.on = true;
    defer redact.on = was;
    var pb: [64]u8 = undefined;
    const p = try std.fmt.bufPrint(&pb, "/tmp/awl-finalkey-{d}.jsonl", .{linux.getpid()});
    var zb: [80]u8 = undefined;
    defer _ = linux.unlink(sys.z(&zb, p));
    const key = "sk-" ++ "proj-" ++ "A1b2C3d4E5f6G7h8J9k0" ** 2;
    inline for (.{ "", "x " ** 140 }) |pad| {
        const f = try sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try sys.writeAll(f, "{\"awl\":\"end\",\"t\":\"x\",\"outcome\":\"failed\",\"ms\":5,\"error\":\"HTTP 400: " ++ pad ++ key ++ "\"}\n");
        sys.close(f);
        const got = finalOf(p, true);
        try t.expect(std.mem.startsWith(u8, got.why(), "HTTP 400: "));
        try t.expect(std.mem.indexOf(u8, got.why(), "sk-") == null);
    }
}

test "finalOf: a run's end record is its state; none is a killed one" {
    const t = std.testing;
    var pb: [64]u8 = undefined;
    const p = try std.fmt.bufPrint(&pb, "/tmp/awl-final-{d}.jsonl", .{linux.getpid()});
    var zb: [80]u8 = undefined;
    defer _ = linux.unlink(sys.z(&zb, p));
    const head = "{\"awl\":\"start\"}\n{\"role\":\"user\",\"content\":\"go\"}\n";
    for ([_]struct { []const u8, State, []const u8 }{
        .{ "{\"awl\":\"end\",\"t\":\"x\",\"outcome\":\"done\",\"ms\":1200}\n", .done, "" },
        .{ "{\"awl\":\"end\",\"t\":\"x\",\"outcome\":\"failed\",\"ms\":5,\"error\":\"model error: HTTP 400\"}\n", .failed, "model error: HTTP 400" },
        .{ "{\"awl\":\"end\",\"t\":\"x\",\"outcome\":\"failed\",\"ms\":5,\"error\":\"no data for 2 s (AWL_TIMEOUT); giving up\"}\n", .timed_out, "no data for 2 s (AWL_TIMEOUT); giving up" },
        .{ "{\"awl\":\"end\",\"t\":\"x\",\"outcome\":\"max_steps\",\"ms\":5}\n", .failed, "it reached its step limit (AWL_MAX_STEPS)" },
        .{ "{\"awl\":\"end\",\"t\":\"x\",\"outcome\":\"deadline\",\"ms\":5}\n", .timed_out, "" },
        .{ "{\"awl\":\"end\",\"t\":\"x\",\"outcome\":\"cancelled\",\"ms\":5}\n", .stopped, "" },
        .{ "{\"awl\":\"end\",\"t\":\"x\",\"outcome\":\"cancelled\",\"ms\":1799990}\n", .timed_out, "" }, // its parent's 30 minutes
        .{ "", .failed, "" },
        .{ "{\"awl\":\"end\",\"t\":\"x\",\"outcome\":\"done\",\"ms\":5}\n{\"awl\":\"prompt\"}\n", .failed, "" }, // a follow-up run, killed
    }) |c| {
        const f = try sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try sys.writeAll(f, head);
        try sys.writeAll(f, c[0]);
        sys.close(f);
        const got = finalOf(p, true);
        try t.expectEqual(c[1], got.state);
        try t.expectEqualStrings(c[2], got.why());
        if (c[0].len == 0) try t.expectEqual(State.idle, finalOf(p, false).state);
    }
}

/// readLive for a list row: a subagent's status file left by one that was killed says nothing.
fn readRowLive(jsonl: []const u8, out: *Info) bool {
    return readLive(jsonl, out) and (out.alive or out.kind != .sub);
}

var foreign_hashes = Buf.init(foreign_slots * @sizeOf(u64));
const foreign_slots = 1 << 16;
var foreign_n: usize = 0;
var foreign_cwd: u64 = 0;

fn foreignSlot(h: u64) *align(1) u64 {
    if (foreign_hashes.len == 0) @memset(foreign_hashes.extend(foreign_slots * @sizeOf(u64)), 0);
    const all = std.mem.bytesAsSlice(u64, foreign_hashes.items());
    var i: usize = @intCast(h % foreign_slots);
    while (all[i] != 0 and all[i] != h) i = (i + 1) % foreign_slots;
    return &all[i];
}

fn foreignHash(nm: []const u8) u64 {
    return @max(std.hash.Wyhash.hash(0, nm), 1);
}

pub fn isForeign(cwd: []const u8, nm: []const u8) bool {
    return foreign_hashes.len > 0 and foreign_cwd == std.hash.Wyhash.hash(0, cwd) and foreignSlot(foreignHash(nm)).* != 0;
}

fn addForeign(cwd: []const u8, nm: []const u8) void {
    const c = std.hash.Wyhash.hash(0, cwd);
    if (c != foreign_cwd) forgetForeign();
    foreign_cwd = c;
    if (foreign_n == foreign_slots / 2) return;
    const h = foreignHash(nm);
    const slot = foreignSlot(h);
    if (slot.* == 0) foreign_n += 1;
    slot.* = h;
}

pub fn forgetForeign() void {
    foreign_hashes.free();
    foreign_n = 0;
}

/// Sessions newest first (at most out.len), only those started in `cwd` unless it is null.
/// Sessions with no prompt yet are skipped unless something is running in them.
pub fn scan(cwd: ?[]const u8, out: []Row) []Row {
    var db: [400]u8 = undefined;
    const d = session.dirPath(&db) orelse return out[0..0];
    const dfd = sys.open(d, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return out[0..0];
    defer sys.close(dfd);
    var names = Buf.init(1 << 20); // names, each ending in 0
    defer names.free();
    var count: usize = 0;
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch break;
        if (got == 0) break;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            off += e.reclen;
            const nm = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off - e.reclen + @offsetOf(linux.dirent64, "name")])), 0);
            if (!std.mem.endsWith(u8, nm, ".jsonl") or nm.len > 72) continue;
            names.add(nm);
            names.byte(0);
            count += 1;
        }
    }
    // newest first: names start with the UTC time
    var list = Buf.init(@max(count, 1) * @sizeOf([]const u8));
    defer list.free();
    const slots = @as([*][]const u8, @ptrCast(@alignCast(list.extend(count * @sizeOf([]const u8)).ptr)))[0..count];
    var it = std.mem.splitScalar(u8, names.items(), 0);
    var k: usize = 0;
    while (it.next()) |nm| if (nm.len > 0 and k < count) {
        slots[k] = nm;
        k += 1;
    };
    const C = struct {
        fn gt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.order(u8, x, y) == .gt;
        }
    };
    std.sort.pdq([]const u8, slots[0..k], {}, C.gt);
    var n: usize = 0;
    var head = Buf.init(16384);
    defer head.free();
    for (slots[0..k]) |nm| {
        if (n == out.len) break;
        if (cwd) |c| if (isForeign(c, nm)) continue;
        var pb: [600]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, nm }) catch continue;
        var r = &out[n];
        r.* = .{};
        @memcpy(r.name_b[0..nm.len], nm);
        r.name_n = nm.len;
        // the meta line and the first prompt are near the top
        head.reset();
        const f = sys.open(p, .{ .CLOEXEC = true }, 0) catch continue;
        const dst = head.extend(16384);
        const got = sys.read(f, dst) catch 0;
        head.truncate(got);
        r.stat(f, "", linux.AT.EMPTY_PATH);
        sys.close(f);
        const text = head.items();
        const meta = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        var folder_b: [4096]u8 = undefined;
        const folder = field(meta, "cwd", &folder_b);
        if (cwd) |c| if (!std.mem.eql(u8, folder, c)) {
            if (meta.len < text.len) addForeign(c, nm);
            continue;
        };
        r.cwd_n = cutUtf8(folder, r.cwd_b.len).len;
        @memcpy(r.cwd_b[0..r.cwd_n], folder[0..r.cwd_n]);
        var parent_b: [600]u8 = undefined; // a subagent's: listed under its parent
        const parent = field(meta, "parent", &parent_b);
        const pn = parent[if (std.mem.lastIndexOfScalar(u8, parent, '/')) |i| i + 1 else 0..];
        r.parent_n = @min(pn.len, r.parent_b.len);
        @memcpy(r.parent_b[0..r.parent_n], pn[0..r.parent_n]);
        r.model_n = field(meta, "model", &r.model_b).len;
        r.has_live = readRowLive(p, &r.live);
        r.readFinal(p, std.mem.indexOf(u8, text, "\n{\"awl\":\"start\"") != null);
        const named = titleFile(p, &r.title_b);
        r.title_n = if (named.len > 0) named.len else firstPrompt(text, &r.title_b).len;
        if (r.title_n == 0 and !(r.has_live and r.live.alive)) continue;
        r.fork_said = forkNote(meta, r.title(), &r.fork_b).len == 0;
        r.fork_n = forkNote(meta, "", &r.fork_b).len;
        n += 1;
    }
    return out[0..n];
}

/// Running and waiting background agents, in every folder (for the status line).
pub const Summary = struct { running: usize = 0, waiting: usize = 0 };

/// Background agents whose state changed since the last poll: finished, or waiting for an answer.
pub const Event = struct { name_b: [72]u8 = undefined, name_n: usize = 0, state: State = .idle };

const Seen = struct { name: u64, state: State };
var seen = Buf.init(16 << 20);
var baselined = false; // the first poll only records what is there

/// Look at every status file: count what runs, and report background agents whose state
/// changed since the last poll (or that appeared already finished). Cheap: one directory
/// read and a few small files. `events` null: report and remember nothing (a turn runs: the
/// next poll at the prompt has the news). `each` gets every background agent's status.
pub fn poll(events_: ?[]Event, each: ?*const fn (jsonl: []const u8, info: *const Info) void) struct { sum: Summary, events: []Event } {
    var s = Summary{};
    var ne: usize = 0;
    var none: [0]Event = .{};
    const events = events_ orelse &none;
    defer if (events_ != null) {
        baselined = true;
    };
    var db: [400]u8 = undefined;
    const d = session.dirPath(&db) orelse return .{ .sum = s, .events = events[0..0] };
    const dfd = sys.open(d, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return .{ .sum = s, .events = events[0..0] };
    defer sys.close(dfd);
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch break;
        if (got == 0) break;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            off += e.reclen;
            const nm = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off - e.reclen + @offsetOf(linux.dirent64, "name")])), 0);
            if (!std.mem.endsWith(u8, nm, ".live") or nm.len > 72) continue;
            var pb: [600]u8 = undefined;
            const jsonl = std.fmt.bufPrint(&pb, "{s}/{s}.jsonl", .{ d, nm[0 .. nm.len - 5] }) catch continue;
            var info: Info = .{};
            if (!readLive(jsonl, &info) or info.kind != .bg) continue;
            const st = shownState(&info);
            if (st == .running) s.running += 1;
            if (st == .waiting) s.waiting += 1;
            if (each) |f| f(jsonl, &info);
            if (events_ == null) continue;
            const base = nm[0 .. nm.len - 5];
            const name = std.hash.Wyhash.hash(0, base);
            const slot: ?*Seen = for (std.mem.bytesAsSlice(Seen, @as([]align(@alignOf(Seen)) u8, @alignCast(seen.items())))) |*x| {
                if (x.name == name) break x;
            } else null;
            const changed = if (slot) |x| x.state != st else baselined;
            if (changed and st != .running and st != .idle) {
                if (ne == events.len) continue;
                events[ne] = .{ .state = st, .name_n = base.len };
                @memcpy(events[ne].name_b[0..base.len], base);
                ne += 1;
            }
            if (slot) |x| x.state = st else if (seen.cap - seen.len >= @sizeOf(Seen)) seen.add(std.mem.asBytes(&Seen{ .name = name, .state = st }));
        }
    }
    return .{ .sum = s, .events = events[0..ne] };
}

/// The wall clock when this awl's turn started.
pub fn runStart() i64 {
    return run_t0;
}

/// The state to show: a status file says running, but nobody holds its lock → the agent died.
pub fn shownState(i: *const Info) State {
    if (!i.alive and (i.state == .running or i.state == .waiting or i.state == .idle and i.kind == .bg)) return .failed;
    return i.state;
}

/// Write one sidecar file whole (title, answer); empty `text` removes it.
pub fn putSidecar(jsonl: []const u8, ext: []const u8, text: []const u8) bool {
    var pb: [600]u8 = undefined;
    const p = sidecar(jsonl, ext, &pb);
    var zb: [600]u8 = undefined;
    if (text.len == 0) return switch (linux.errno(linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, p), 0))) {
        .SUCCESS, .NOENT => true,
        else => false,
    };
    // Written whole, then renamed into place: the agent wakes on IN_MOVED_TO and reads an
    // empty file as "no", so an O_TRUNC write could turn a y into a decline.
    var tb: [608]u8 = undefined;
    const tmp = std.fmt.bufPrint(&tb, "{s}.tmp", .{p}) catch return false;
    var zt: [616]u8 = undefined;
    const f = sys.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600) catch return false;
    sys.writeAll(f, text) catch {
        sys.close(f);
        _ = linux.unlink(sys.z(&zt, tmp));
        return false;
    };
    sys.close(f);
    if (linux.errno(linux.renameat(linux.AT.FDCWD, sys.z(&zt, tmp), linux.AT.FDCWD, sys.z(&zb, p))) == .SUCCESS) return true;
    _ = linux.unlink(sys.z(&zt, tmp));
    return false;
}

/// Queue a message for a background agent (it reads its inbox before each step).
pub fn sendInbox(jsonl: []const u8, text: []const u8) bool {
    var pb: [600]u8 = undefined;
    const p = sidecar(jsonl, ".inbox", &pb);
    for (0..8) |_| {
        const f = inboxOpen(p) orelse return false;
        defer sys.close(f);
        return inboxPut(f, text) orelse continue;
    }
    return false;
}

/// Lock an inbox file, waiting a quarter of a second at most: the holder writes or reads a few
/// lines, and a holder that is stopped must not stop the dashboard's keys or the agent's next
/// step with it. False when someone else still holds it. A filesystem that cannot lock counts
/// as locked: the send and the take go on as they did before there was a lock.
fn inboxLock(f: sys.fd_t) bool {
    for (0..50) |_| {
        switch (linux.errno(linux.flock(f, LOCK_EX | LOCK_NB))) {
            .AGAIN => {},
            .INTR => continue,
            else => return true,
        }
        const ts = linux.timespec{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
        sys.nap(&ts);
    }
    return false;
}

fn inboxOpen(p: []const u8) ?sys.fd_t {
    return sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600) catch null;
}

/// Append a message to an open inbox. Null when the agent took and removed the file after it
/// was opened: the bytes would land where nobody reads them and the send would still say "sent".
fn inboxPut(f: sys.fd_t, text: []const u8) ?bool {
    if (!inboxLock(f)) return false;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(f, "", linux.AT.EMPTY_PATH, .{ .NLINK = true, .SIZE = true }, &st)) != .SUCCESS or st.nlink == 0) return null;
    if (st.size + text.len + 2 > inbox_mem.cap) return false;
    sys.writeAll(f, text) catch return false;
    sys.writeAll(f, "\n\n") catch return false;
    return true;
}

test "inbox: a message sent while the agent takes its inbox is not lost" {
    const t = std.testing;
    var jb: [64]u8 = undefined;
    const jsonl = try std.fmt.bufPrint(&jb, "/tmp/awl-inbox-test-{d}.jsonl", .{linux.getpid()});
    const saved = session.path;
    defer session.path = saved;
    session.path = jsonl;
    var pb: [64]u8 = undefined;
    const inbox = sidecar(jsonl, ".inbox", &pb);
    // the order that lost the message: sender opens, agent takes (rename, read, unlink), sender writes
    const f = inboxOpen(inbox).?;
    defer sys.close(f);
    try t.expect(bgSteer() == null);
    try t.expect(inboxPut(f, "late") == null); // refused: sendInbox opens a new inbox and writes there
    try t.expect(bgSteer() == null);
    // sender first, agent after, and two messages before one take
    try t.expect(sendInbox(jsonl, "one"));
    try t.expect(sendInbox(jsonl, "two"));
    try t.expectEqualStrings("one\n\ntwo", bgSteer().?.bytes);
    try t.expect(bgSteer() == null);
    try t.expect(!sys.exists(inbox));
}

test "inbox: what a take left behind is read first, and a held lock is waited for only so long" {
    const t = std.testing;
    var jb: [64]u8 = undefined;
    const jsonl = try std.fmt.bufPrint(&jb, "/tmp/awl-inbox-held-{d}.jsonl", .{linux.getpid()});
    const saved = session.path;
    defer session.path = saved;
    session.path = jsonl;
    var pb: [64]u8 = undefined;
    var tb: [64]u8 = undefined;
    const inbox = sidecar(jsonl, ".inbox", &pb);
    const taking = sidecar(jsonl, ".inbox.taking", &tb);
    // an agent killed between taking its inbox and reading it leaves the taken file: the next
    // take reads that first and keeps the newer inbox for the take after
    const o = inboxOpen(taking).?;
    try sys.writeAll(o, "old\n\n");
    sys.close(o);
    try t.expect(sendInbox(jsonl, "new"));
    try t.expectEqualStrings("old", bgSteer().?.bytes);
    try t.expectEqualStrings("new", bgSteer().?.bytes);
    try t.expect(bgSteer() == null);
    // a stopped process holds the lock: the sender says it could not send and the agent goes on
    // with its step, both within a second; the message is taken once the lock is let go
    const h = inboxOpen(inbox).?;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(h, LOCK_EX)));
    try sys.writeAll(h, "held\n\n");
    const t0 = sys.nowNs();
    try t.expect(!sendInbox(jsonl, "refused"));
    try t.expect(bgSteer() == null);
    try t.expect(sys.nowNs() - t0 < std.time.ns_per_s);
    sys.close(h);
    try t.expectEqualStrings("held", bgSteer().?.bytes);
    try t.expect(bgSteer() == null);
    try t.expect(!sys.exists(inbox) and !sys.exists(taking));
}

/// Remove a session and its sidecars.
pub fn remove(jsonl: []const u8) void {
    var zb: [600]u8 = undefined;
    for ([_][]const u8{ ".title", ".live", ".log", ".inbox", ".inbox.taking", ".answer", ".why", @import("propose.zig").extension }) |ext| {
        var pb: [600]u8 = undefined;
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, sidecar(jsonl, ext, &pb)), 0);
    }
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, jsonl), 0);
}

/// Is another awl (a background agent, or a TUI in another terminal) using this session now?
pub fn busyElsewhere(jsonl: []const u8) ?Info {
    if (std.mem.eql(u8, jsonl, session.path)) return null;
    var info: Info = .{};
    if (readLive(jsonl, &info) and info.alive) return info;
    return null;
}

test "userText: the content string, or the text part of a message with images" {
    var b: [64]u8 = undefined;
    try std.testing.expectEqualStrings("hi there", userText("{\"role\":\"user\",\"content\":\"hi there\"}", &b));
    try std.testing.expectEqualStrings("[image 1] what is this?", userText("{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"[image 1] what is this?\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,AAAA\"}}]}", &b));
    try std.testing.expectEqualStrings("", userText("{\"role\":\"assistant\",\"content\":\"no\"}", &b));
}

test "childEnv: a background agent runs agy on the /agy model one, over AWL_AGY_MODEL" {
    const agy = @import("agy.zig");
    const saved = sys.envp;
    defer sys.envp = saved;
    const e = [_][*:0]const u8{ "AWL_AGY_MODEL=gemini-4-neon-medium", "HOME=/h" };
    sys.envp = &e;
    defer _ = agy.setModel(null);
    var c: ChildEnv = .{};
    var got = Buf.init(1 << 16);
    defer got.free();
    for ([_]?[]const u8{ null, "gemini-4-flash", "" }, [_][]const u8{
        "AWL_AGY_MODEL=gemini-4-neon-medium\nHOME=/h\nAWL_SETTINGS=off\nAWL_MODEL=m\nAWL_MODE=auto\n",
        "HOME=/h\nAWL_SETTINGS=off\nAWL_MODEL=m\nAWL_MODE=auto\nAWL_AGY_MODEL=gemini-4-flash\n",
        "HOME=/h\nAWL_SETTINGS=off\nAWL_MODEL=m\nAWL_MODE=auto\nAWL_AGY_MODEL=\n",
    }) |m, want| {
        try std.testing.expect(agy.setModel(m));
        const env = childEnv(&c, "m", "auto", false).?;
        got.reset();
        var i: usize = 0;
        while (env[i]) |v| : (i += 1) {
            got.add(std.mem.span(v));
            got.byte('\n');
        }
        try std.testing.expectEqualStrings(want, got.items());
    }
}

test "childEnv: AWL_URL reaches a subagent behind any number of variables" {
    const was = sys.envp;
    defer sys.envp = was;
    var src: [1200][*:0]const u8 = @splat("X=1");
    src[src.len - 1] = "AWL_URL=http://h:1";
    sys.envp = &src;
    var c: ChildEnv = .{};
    defer c.free();
    const got = std.mem.span(childEnv(&c, "m", "plan", true).?);
    for (got) |e| {
        if (std.mem.eql(u8, std.mem.span(e.?), "AWL_URL=http://h:1")) break;
    } else return error.NoUrl;
    try std.testing.expect(got.len > src.len);
}

test "childEnvAt: an advisor on another server gets its own key, never this awl's" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const e = [_][*:0]const u8{ "AWL_URL=http://small:1", "AWL_KEY=parent-key", "AWL_KEY_CMD=echo p", "AWL_AUTH=google", "AWL_CTX=32768", "AWL_SETTINGS=", "HOME=/h", "AWL_REASONING=high" };
    sys.envp = &e;
    var c: ChildEnv = .{};
    const env = childEnvAt(&c, "big", "plan", true, .{ .url = "https://big.example/v1", .key_cmd = "echo a" }).?;
    var got = Buf.init(1 << 16);
    defer got.free();
    var i: usize = 0;
    while (env[i]) |v| : (i += 1) {
        got.add(std.mem.span(v));
        got.byte('\n');
    }
    try std.testing.expectEqualStrings("HOME=/h\nAWL_REASONING=high\nAWL_SETTINGS=off\nAWL_MODEL=big\nAWL_MODE=plan\nAWL_URL=https://big.example/v1\nAWL_NETWORK=off\nAWL_KEY_CMD=echo a\n", got.items());
    // the same server: its key stays, an advisor key replaces it
    got.reset();
    const env2 = childEnvAt(&c, "big", "plan", true, .{ .key = "adv" }).?;
    i = 0;
    while (env2[i]) |v| : (i += 1) {
        got.add(std.mem.span(v));
        got.byte('\n');
    }
    try std.testing.expectEqualStrings("AWL_URL=http://small:1\nAWL_KEY_CMD=echo p\nAWL_AUTH=google\nAWL_CTX=32768\nHOME=/h\nAWL_REASONING=high\nAWL_SETTINGS=off\nAWL_MODEL=big\nAWL_MODE=plan\nAWL_NETWORK=off\nAWL_KEY=adv\n", got.items());
}

test "childEnv: /approve as it is now reaches the child, not as this awl was started" {
    const saved = .{ sys.envp, tools.approve_safe };
    defer sys.envp, tools.approve_safe = saved;
    const e = [_][*:0]const u8{ "HOME=/h", "AWL_APPROVE=safe" };
    var c: ChildEnv = .{};
    for ([_]bool{ false, true }) |on| {
        sys.envp = if (on) e[0..1] else &e;
        tools.approve_safe = on;
        const env = childEnvAt(&c, "m", "auto", false, null).?;
        var n: usize = 0;
        var i: usize = 0;
        while (env[i]) |v| : (i += 1) n += @intFromBool(std.mem.eql(u8, std.mem.span(v), "AWL_APPROVE=safe"));
        try std.testing.expectEqual(@as(usize, @intFromBool(on)), n);
    }
}

test "childEnv: an effort named for this awl reaches the child as AWL_REASONING, over the inherited one" {
    const agent = @import("agent.zig");
    const saved = sys.envp;
    defer sys.envp = saved;
    const saved_effort = agent.effort;
    defer agent.effort = saved_effort;
    defer _ = agent.setEffort(null);
    const e = [_][*:0]const u8{ "HOME=/h", "AWL_REASONING=low" };
    sys.envp = &e;
    var got = Buf.init(1 << 16);
    defer got.free();
    for ([_]struct { flag: ?[]const u8, set: ?[]const u8, child: []const u8 }{
        .{ .flag = "xhigh", .set = null, .child = "xhigh" },
        .{ .flag = null, .set = "xhigh", .child = "xhigh" },
        .{ .flag = "high", .set = "xhigh", .child = "xhigh" },
        .{ .flag = "high", .set = "off", .child = "off" },
        .{ .flag = null, .set = "l" ** 65, .child = "l" ** 65 },
        .{ .flag = null, .set = "l" ** 256, .child = "l" ** 256 },
        .{ .flag = "high", .set = null, .child = "high" },
        .{ .flag = null, .set = null, .child = "" },
    }) |x| {
        agent.effort = x.flag;
        try std.testing.expect(agent.setEffort(x.set));
        var c: ChildEnv = .{};
        const env = childEnv(&c, "m", "auto", false).?;
        got.truncate(0);
        var i: usize = 0;
        while (env[i]) |v| : (i += 1) {
            got.add(std.mem.span(v));
            got.byte('\n');
        }
        var want = Buf.init(1024);
        defer want.free();
        want.add("HOME=/h\n");
        if (x.child.len == 0) want.add("AWL_REASONING=low\n");
        want.add("AWL_SETTINGS=off\nAWL_MODEL=m\nAWL_MODE=auto\n");
        if (x.child.len > 0) want.print("AWL_REASONING={s}\n", .{x.child});
        try std.testing.expectEqualStrings(want.items(), got.items());
    }
}

const StatusDir = struct {
    root_b: [64]u8 = undefined,
    env_b: [96]u8 = undefined,
    env: [1][*:0]const u8 = undefined,
    saved: @TypeOf(sys.envp) = undefined,
    fn open(d: *StatusDir) !void {
        const root = try std.fmt.bufPrint(&d.root_b, "/tmp/awl-test-status-{d}", .{linux.getpid()});
        d.env = .{try std.fmt.bufPrintZ(&d.env_b, "XDG_STATE_HOME={s}", .{root})};
        d.saved = sys.envp;
        sys.envp = &d.env;
        session.setMeta("m", "/w");
        session.create(session.start_meta);
        session.append("{\"role\":\"user\",\"content\":\"status\"}\n");
    }
    fn close(d: *StatusDir) void {
        var zb: [600]u8 = undefined;
        var lb: [600]u8 = undefined;
        for ([_][]const u8{ session.path, sidecar(session.path, ".live", &lb) }) |p| _ = linux.unlink(sys.z(&zb, p));
        session.close();
        const root = std.mem.span(d.env[0])["XDG_STATE_HOME=".len..];
        var db: [128]u8 = undefined;
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&db, "{s}{s}", .{ root, sub }) catch unreachable));
        sys.envp = d.saved;
    }
};

test "the status line of a call whose name is longer than the line" {
    var d = StatusDir{};
    try d.open();
    defer d.close();
    const was = enabled;
    enabled = true;
    defer enabled = was;
    begin();
    defer end();
    activity("n" ** 400, "what it does");
    try std.testing.expect(now_doing.ptr == &doing_b);
    try std.testing.expect(std.mem.endsWith(u8, now_doing, "n what it does"));
}

test "a status file read while its owner writes it is whole" {
    const t = std.testing;
    var d = StatusDir{};
    try d.open();
    defer d.close();
    const was = enabled;
    enabled = true;
    defer enabled = was;
    begin();
    defer end();
    try t.expect(live_fd >= 0);
    const pid = linux.fork();
    if (pid == 0) while (true) {
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
        progress(1);
        activity("bash", "a longer line than thinking");
    };
    defer {
        _ = linux.kill(@intCast(pid), .KILL);
        var status: u32 = 0;
        _ = linux.wait4(@intCast(pid), &status, 0, null);
    }
    var info: Info = .{};
    var missed: usize = 0;
    for (0..20000) |_| {
        if (!readLive(session.path, &info) or info.pid == 0) missed += 1;
    }
    try t.expectEqual(@as(usize, 0), missed);
}

test "a status file with numbers of any size is read, and its times can be told" {
    const t = std.testing;
    var d = StatusDir{};
    try d.open();
    defer d.close();
    var pb: [600]u8 = undefined;
    const p = sidecar(session.path, ".live", &pb);
    for ([_][]const u8{ "-9223372036854775808", "9223372036854775807", "4294967296", "-1", "99999999999999999999" }) |n| {
        var b: [600]u8 = undefined;
        const f = try sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
        try sys.writeAll(f, try std.fmt.bufPrint(&b, "{{\"kind\":\"bg\",\"state\":\"running\",\"pid\":{s},\"step\":{s},\"since\":{s},\"at\":{s},\"secs\":{s},\"changed\":{s},\"tin\":{s},\"tout\":{s}}}", .{ n, n, n, n, n, n, n, n }));
        sys.close(f);
        var info: Info = .{};
        try t.expect(readLive(session.path, &info));
        try t.expectEqual(.bg, info.kind);
        try t.expect(info.tin + info.tout <= 2 << 40);
        try t.expect(info.elapsed() >= info.quiet());
    }
}

test "a reader's look at a new status file does not keep its owner from it" {
    const t = std.testing;
    var d = StatusDir{};
    try d.open();
    defer d.close();
    const was = enabled;
    enabled = true;
    defer enabled = was;
    var lb: [600]u8 = undefined;
    const p = sidecar(session.path, ".live", &lb);
    const f = try sys.open(p, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(f, LOCK_SH)));
    const pid = linux.fork();
    if (pid == 0) {
        const ts: linux.timespec = .{ .sec = 0, .nsec = 20 * std.time.ns_per_ms };
        sys.nap(&ts);
        linux.exit_group(0);
    }
    sys.close(f);
    begin();
    var status: u32 = 0;
    _ = linux.wait4(@intCast(pid), &status, 0, null);
    try t.expect(live_fd >= 0);
    end();
    const other = try sys.open(p, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
    defer sys.close(other);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(other, LOCK_EX)));
    begin();
    try t.expect(live_fd < 0);
}

test "a subagent's session: listed with its parent's name, live only while it runs" {
    const t = std.testing;
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-subrow-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    session.setMeta("m", "/w");
    session.create(session.start_meta);
    session.append("{\"role\":\"user\",\"content\":\"the parent asks\"}\n");
    var pb: [512]u8 = undefined;
    const parent = pb[0..session.path.len];
    @memcpy(parent, session.path);
    var cb: [512]u8 = undefined;
    const child = session.newChild(&cb, parent).?;
    var lb: [600]u8 = undefined;
    const live = sidecar(child, ".live", &lb);
    defer {
        session.close();
        var zb: [600]u8 = undefined;
        for ([_][]const u8{ parent, child, live }) |p| _ = linux.unlink(sys.z(&zb, p));
        var db: [128]u8 = undefined;
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&db, "{s}{s}", .{ root, sub }) catch unreachable));
    }
    const f = try sys.open(child, .{ .ACCMODE = .WRONLY, .APPEND = true }, 0);
    try sys.writeAll(f, "{\"role\":\"user\",\"content\":\"look around\"}\n");
    sys.close(f);
    var rows: [8]Row = undefined;
    const got = scan(null, &rows);
    try t.expectEqual(@as(usize, 2), got.len);
    var kid: ?*Row = null;
    for (got) |*r| if (std.mem.eql(u8, r.title(), "look around")) {
        kid = r;
    };
    try t.expectEqualStrings(std.fs.path.basename(parent), kid.?.parent());
    // its status file while it runs: kind sub, its lock held
    const l = try sys.open(live, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(l, LOCK_EX)));
    try sys.writeAll(l, "{\"pid\":1,\"kind\":\"sub\",\"state\":\"running\",\"doing\":\"\"}\n");
    var info: Info = .{};
    try t.expect(readRowLive(child, &info));
    sys.close(l); // it ended (killed: the file stays) and nothing says running
    try t.expect(!readRowLive(child, &info));
}

fn testAppend(p: []const u8, text: []const u8) !void {
    const f = try sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o600);
    defer sys.close(f);
    try sys.writeAll(f, text);
}

test "a scan reads a session of another folder once, and again when its first line was not whole" {
    const t = std.testing;
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-foreign-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    session.setMeta("m", "/w");
    session.create(session.start_meta);
    session.append("{\"role\":\"user\",\"content\":\"ours\"}\n");
    const names = [_][]const u8{ "20200101-000000-1.jsonl", "20200101-000000-2.jsonl" };
    var pb: [2][600]u8 = undefined;
    var paths: [2][]const u8 = undefined;
    for (names, 0..) |nm, i| paths[i] = try std.fmt.bufPrint(&pb[i], "{s}/awl/sessions/{s}", .{ root, nm });
    defer {
        forgetForeign();
        var zb: [600]u8 = undefined;
        for ([_][]const u8{ session.path, paths[0], paths[1] }) |p| _ = linux.unlink(sys.z(&zb, p));
        session.close();
        var db: [128]u8 = undefined;
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&db, "{s}{s}", .{ root, sub }) catch unreachable));
    }
    const rest = "{\"role\":\"user\",\"content\":\"theirs\"}\n";
    try testAppend(paths[0], "{\"awl\":\"1\",\"cwd\":\"/x\"}\n" ++ rest);
    try testAppend(paths[1], "{\"awl\":\"1\",");
    var rows: [8]Row = undefined;
    try t.expectEqual(@as(usize, 1), scan("/w", &rows).len);
    try t.expect(isForeign("/w", names[0]) and !isForeign("/w", names[1]) and !isForeign("/w", std.fs.path.basename(session.path)));
    try t.expectEqual(@as(usize, 1), foreign_n);
    var zb: [600]u8 = undefined;
    _ = linux.unlink(sys.z(&zb, paths[0]));
    try testAppend(paths[0], "{\"awl\":\"1\",\"cwd\":\"/w\"}\n" ++ rest);
    try testAppend(paths[1], "\"cwd\":\"/w\"}\n" ++ rest);
    const got = scan("/w", &rows);
    try t.expectEqual(@as(usize, 2), got.len);
    try t.expectEqualStrings(names[1], got[1].name());
    try t.expect(!isForeign("/x", names[0]));
    try t.expectEqual(@as(usize, 3), scan(null, &rows).len);
    forgetForeign();
    try t.expectEqual(@as(usize, 3), scan("/w", &rows).len);
}

test "the foreign sessions: a full table takes no more and still answers" {
    const t = std.testing;
    defer forgetForeign();
    var b: [32]u8 = undefined;
    for (0..foreign_slots / 2 + 100) |i| addForeign("/w", try std.fmt.bufPrint(&b, "s{d}.jsonl", .{i}));
    try t.expectEqual(@as(usize, foreign_slots / 2), foreign_n);
    try t.expect(isForeign("/w", "s0.jsonl") and isForeign("/w", "s32767.jsonl"));
    try t.expect(!isForeign("/w", "s32768.jsonl") and !isForeign("/w", "other.jsonl"));
    addForeign("/v", "a.jsonl");
    try t.expect(isForeign("/v", "a.jsonl") and !isForeign("/v", "s0.jsonl") and foreign_n == 1);
}

test "refreshFiles: a row read again after each write is the row a scan gives" {
    const t = std.testing;
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-refresh-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    inline for (.{ "", ",\"parent\":\"/s/p.jsonl\"" }, .{ "bg", "sub" }) |parent, as| {
        session.create("{\"awl\":\"1\",\"model\":\"m\",\"cwd\":\"/w\"" ++ parent ++ "}\n");
        session.append("{\"role\":\"user\",\"content\":\"go\"}\n{\"awl\":\"start\"}\n");
        var lb: [600]u8 = undefined;
        const live = sidecar(session.path, ".live", &lb);
        defer {
            var zb: [600]u8 = undefined;
            for ([_][]const u8{ session.path, live }) |p| _ = linux.unlink(sys.z(&zb, p));
            session.close();
            var db: [128]u8 = undefined;
            for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&db, "{s}{s}", .{ root, sub }) catch unreachable));
        }
        var one: [1]Row = undefined;
        try t.expectEqual(@as(usize, 1), scan(null, &one).len);
        const r = &one[0];
        var l: sys.fd_t = -1;
        for ([_]enum { starts, works, killed, failed, done }{ .starts, .works, .killed, .failed, .done }) |step| {
            switch (step) {
                .starts => {
                    l = try sys.open(live, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600);
                    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(l, LOCK_EX)));
                    try sys.writeAll(l, "{\"pid\":1,\"kind\":\"" ++ as ++ "\",\"state\":\"running\",\"step\":4,\"doing\":\"\"}\n");
                },
                .works => session.append("{\"role\":\"assistant\",\"content\":\"working\"}\n"),
                .killed => sys.close(l),
                .failed => session.append("{\"awl\":\"end\",\"t\":\"x\",\"outcome\":\"failed\",\"ms\":5,\"error\":\"no\"}\n"),
                .done => session.append("{\"awl\":\"end\",\"t\":\"x\",\"outcome\":\"done\",\"ms\":7}\n"),
            }
            r.refreshFiles();
            var again: [1]Row = undefined;
            const s = &scan(null, &again)[0];
            try t.expectEqual(s.size, r.size);
            try t.expectEqual(s.mtime, r.mtime);
            try t.expectEqual(s.has_live, r.has_live);
            try t.expectEqual(step == .starts or step == .works, r.has_live and r.live.alive);
            if (s.has_live) try t.expectEqual(s.live.state, r.live.state);
            try t.expectEqual(s.final.state, r.final.state);
            try t.expectEqual(s.final.ms, r.final.ms);
            try t.expectEqualStrings(s.final.why(), r.final.why());
            try t.expectEqualStrings("go", r.title());
        }
        try t.expectEqual(State.done, r.final.state);
    }
}

test "a title loses the spaces before it, not its end" {
    const t = std.testing;
    var out: [160]u8 = undefined;
    const got = firstPrompt("{\"role\":\"user\",\"content\":\"   \\n fix the parser\"}\n", &out);
    try t.expectEqualStrings("fix the parser", got);
    try t.expectEqualStrings("fix the parser", out[0..got.len]);
    var small: [8]u8 = undefined;
    try t.expectEqualStrings("fix the", firstPrompt("{\"role\":\"user\",\"content\":\"   fix the parser\"}\n", &small));
}

test "a text that ends inside a character loses that character, a whole one stays" {
    const t = std.testing;
    var b: [4]u8 = undefined;
    try t.expectEqualStrings("ab", unquote("ab\xe2\x9c", &b));
    try t.expectEqualStrings("a✓", unquote("a✓b\"", &b));
    try t.expectEqualStrings("ab", unquote("ab✓\"", &b));
    try t.expectEqualStrings("abé", unquote("ab\\u00e9\"", &b));
    var wide: [16]u8 = undefined;
    try t.expectEqualStrings("a🦉b", unquote("a\\ud83e\\udd89b\"", &wide));
    try t.expectEqualStrings("a\u{FFFD}b", unquote("a\\ud83eb\"", &wide));
    try t.expectEqualStrings("a\u{FFFD}é", unquote("a\\ud83e\\u00e9\"", &wide));
    const saved = .{ live_fd, now_doing };
    defer {
        live_fd = saved[0];
        now_doing = saved[1];
    }
    live_fd = @intCast(try sys.check(linux.memfd_create("awl-live", 0)));
    defer sys.close(live_fd);
    activity("read", "caf\u{e9}");
    try t.expectEqualStrings("read caf\u{e9}", now_doing);
    activity("read", "x" ** 153 ++ "\u{2713}");
    try t.expectEqualStrings("read " ++ "x" ** 153, now_doing);
}

test "a session is found by its folder however long the path is" {
    const t = std.testing;
    var d = StatusDir{};
    try d.open();
    defer d.close();
    const cwd = "/" ++ "deep/" ** 120 ++ "end";
    session.setMeta("m", cwd);
    var zb: [600]u8 = undefined;
    _ = linux.unlink(sys.z(&zb, session.path));
    session.close();
    session.create(session.start_meta);
    session.append("{\"role\":\"user\",\"content\":\"deep\"}");
    var rows: [2]Row = undefined;
    try t.expectEqual(@as(usize, 1), scan(cwd, &rows).len);
    try t.expectEqualStrings(cwd[0..300], rows[0].cwd());
    try t.expectEqual(@as(usize, 0), scan(cwd[0..300], &rows).len);
}

test "inbox: a message it has no room for is refused, and what it holds is read whole" {
    const t = std.testing;
    var jb: [64]u8 = undefined;
    const jsonl = try std.fmt.bufPrint(&jb, "/tmp/awl-inbox-full-{d}.jsonl", .{linux.getpid()});
    const saved = session.path;
    defer session.path = saved;
    session.path = jsonl;
    const half = try t.allocator.alloc(u8, inbox_mem.cap / 2);
    defer t.allocator.free(half);
    @memset(half, 'x');
    try t.expect(sendInbox(jsonl, half));
    try t.expect(!sendInbox(jsonl, half));
    try t.expect(sendInbox(jsonl, "last"));
    const got = bgSteer().?.bytes;
    try t.expectEqual(half.len + 6, got.len);
    try t.expectEqualStrings("last", got[got.len - 4 ..]);
    try t.expect(bgSteer() == null);
}

test "poll: past 256 agents one that finished is told once" {
    const t = std.testing;
    var d = StatusDir{};
    try d.open();
    defer d.close();
    var db: [400]u8 = undefined;
    const dir = session.dirPath(&db).?;
    var pb: [600]u8 = undefined;
    var zb: [600]u8 = undefined;
    defer for (0..300) |i| {
        _ = linux.unlink(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}/a{d}.live", .{ dir, i }) catch unreachable));
    };
    var evb: [8]Event = undefined;
    _ = poll(&evb, null);
    for (0..300) |i| {
        const f = try sys.open(try std.fmt.bufPrint(&pb, "{s}/a{d}.live", .{ dir, i }), .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600);
        try sys.writeAll(f, "{\"pid\":1,\"kind\":\"bg\",\"state\":\"done\",\"doing\":\"\"}\n");
        sys.close(f);
    }
    var told = std.StaticBitSet(300).initEmpty();
    for (0..38) |i| {
        const got = poll(&evb, null).events;
        try t.expectEqual(@as(usize, if (i < 37) 8 else 4), got.len);
        for (got) |*e| told.set(try std.fmt.parseInt(usize, e.name_b[1..e.name_n], 10));
    }
    try t.expectEqual(@as(usize, 300), told.count());
    try t.expectEqual(@as(usize, 0), poll(&evb, null).events.len);
}

test "putSidecar: a write that fails leaves no other file" {
    const t = std.testing;
    var jb: [64]u8 = undefined;
    const jsonl = try std.fmt.bufPrint(&jb, "/tmp/awl-sidecar-{d}.jsonl", .{linux.getpid()});
    var pb: [600]u8 = undefined;
    var zb: [600]u8 = undefined;
    const p = sidecar(jsonl, ".title", &pb);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdir(sys.z(&zb, p), 0o700)));
    defer _ = linux.rmdir(sys.z(&zb, p));
    try t.expect(!putSidecar(jsonl, ".title", "name"));
    var tb: [600]u8 = undefined;
    try t.expect(!sys.exists(try std.fmt.bufPrint(&tb, "{s}.tmp", .{p})));
}
