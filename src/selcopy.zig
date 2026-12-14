//! Copy on select. Inline, awl leaves the mouse to the terminal, so its wheel scrollback and its
//! selection keep working, and a highlight only fills PRIMARY. On Wayland a child,
//! `wl-paste --primary --watch wc -c`, prints one line per PRIMARY change anywhere on the desktop:
//! the byte count, never the text. A change read while awl's terminal has the focus (it reported
//! focus in, and every key and focus report already waiting has been read) is read without
//! blocking (`wl-paste --primary`) and put on the clipboard. Fails closed: no focus report yet,
//! focus out, a stop and continue (Ctrl-Z, fg) or a focus change all drop what is queued.
//! AWL_COPY_SELECT=off, tmux, screen and zellij start no child.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const Buf = @import("buf.zig").Buf;
const agents = @import("agents.zig");

var fd: sys.fd_t = -1; // the watcher's stdout
var pid: linux.pid_t = 0;
var cont_fd: sys.fd_t = -1; // SIGCONT: awl was stopped and continued
var lines: usize = 0; // change lines read; the first is the selection there was at start
var part: [32]u8 = undefined; // a line not yet ended
var part_n: usize = 0;

// The selection being read: a second wl-paste, its pipe polled in place of the watcher's.
var cap_fd: sys.fd_t = -1;
var cap_pid: linux.pid_t = 0;
var cap_until: u64 = 0;
var cap: Buf = undefined;
var cap_on = false;

/// A larger selection is not copied: the status line says so.
pub const max_bytes = 256 << 10;
const cap_ns = 5 * std.time.ns_per_s;

/// Is copy on select on? AWL_COPY_SELECT=off turns it off.
pub fn enabled() bool {
    const v = sys.getenv("AWL_COPY_SELECT") orelse return true;
    return !std.mem.eql(u8, v, "off");
}

/// Start the watcher: Wayland only, not under tmux, screen or zellij (a pane's focus does not follow
/// its neighbours, and tmux copies a drag itself), and only when wl-paste and wc are in a system
/// folder (sys.systemTool, never PATH).
pub fn start() void {
    if (fd >= 0 or !enabled() or sys.getenv("WAYLAND_DISPLAY") == null) return;
    if (sys.getenv("TMUX") != null or sys.getenv("STY") != null or sys.getenv("ZELLIJ") != null) return;
    var pb: [4096]u8 = undefined;
    var wb: [4096]u8 = undefined;
    const exe = sys.systemTool("wl-paste", &pb) orelse return;
    const wc = sys.systemTool("wc", &wb) orelse return;
    // A stop and continue is read from cont_fd: SIGCONT is blocked (it still continues awl).
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .CONT);
    _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
    cont_fd = @intCast(sys.check(linux.signalfd(-1, &set, linux.SFD.NONBLOCK | linux.SFD.CLOEXEC)) catch return);
    const p = spawn(&.{ exe.ptr, "--primary", "--watch", wc.ptr, "-c" }, true) orelse return;
    fd = p.fd;
    pid = p.pid;
    lines = 0;
    part_n = 0;
}

const Child = struct { fd: sys.fd_t, pid: linux.pid_t };

/// argv with stdout on a non-blocking pipe for awl; `own`: in its own session (the terminal's
/// Ctrl-C is for awl) and gone when awl is.
fn spawn(argv: []const ?[*:0]const u8, own: bool) ?Child {
    var av: [8:null]?[*:0]const u8 = .{null} ** 8;
    for (argv, 0..) |a, i| av[i] = a;
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return null;
    const parent = linux.getpid();
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) {
        sys.close(p[0]);
        sys.close(p[1]);
        return null;
    }
    if (rc == 0) {
        if (own) {
            _ = linux.setsid();
            _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.TERM), 0, 0, 0);
            if (linux.getppid() != parent) linux.exit_group(0); // awl died before the line above
        }
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        _ = linux.dup2(@intCast(devnull), 0);
        _ = linux.dup2(p[1], 1);
        _ = linux.dup2(@intCast(devnull), 2);
        _ = linux.fcntl(1, linux.F.SETFL, 0); // blocking for the child
        sys.unblockAll();
        var env: [1024]?[*:0]const u8 = undefined;
        _ = linux.execve(av[0].?, &av, sys.childEnvp(sys.envp, &env));
        linux.exit_group(127);
    }
    sys.close(p[1]);
    return .{ .fd = p[0], .pid = @intCast(rc) };
}

/// Stop the watcher (awl is leaving).
pub fn stop() void {
    abort();
    if (fd < 0) return;
    sys.close(fd);
    fd = -1;
    _ = linux.kill(pid, .TERM);
    reap(pid);
}

fn reap(p: linux.pid_t) void {
    var st: u32 = 0;
    while (linux.errno(linux.wait4(p, &st, 0, null)) == .INTR) {}
}

/// The fd waits poll for copy on select (-1: none): the selection being read, else the watcher.
pub fn pollFd() sys.fd_t {
    return if (cap_on) cap_fd else fd;
}

/// A selection is being read: waits wake to end it at its deadline (see `expire`).
pub fn busy() bool {
    return cap_on;
}

/// Drop everything queued: the watcher's backlog and a selection being read. On every focus
/// change, and after a stop and continue.
pub fn discard() void {
    abort();
    _ = drain();
}

fn abort() void {
    if (!cap_on) return;
    cap_on = false;
    sys.close(cap_fd);
    cap_fd = -1;
    sys.event_fd = fd; // waits poll the watcher again, not the closed pipe
    _ = linux.kill(cap_pid, .KILL);
    reap(cap_pid);
    cap.free();
}

/// Was awl stopped and continued (Ctrl-Z, fg) since the last look? Then the shell had the
/// terminal and its focus reports: the focus is unknown and what was queued is dropped. Read
/// before a focus report is applied, so a stale stop never undoes a newer focus in.
pub fn resumed() void {
    if (cont_fd < 0) return;
    var si: [4]linux.signalfd_siginfo = undefined;
    if (linux.errno(linux.read(cont_fd, @ptrCast(&si), @sizeOf(@TypeOf(si)))) != .SUCCESS) return;
    agents.setFocus(.unknown);
    discard();
}

/// A selection read for longer than 5 s is dropped.
pub fn expire() void {
    if (cap_on and sys.nowNs() >= cap_until) abort();
}

/// Read the watcher's backlog; the newest change's size (a burst is one change), null if none.
fn drain() ?usize {
    if (fd < 0) return null;
    var newest: ?usize = null;
    var b: [256]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &b, b.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => break,
            else => {
                stop();
                break;
            },
        }
        if (rc == 0) { // the watcher is gone (no compositor): no copy on select from here on
            stop();
            break;
        }
        if (feed(b[0..rc])) |n| newest = n;
    }
    return newest;
}

/// The watcher's output, one byte count per line: the newest size of a line that ended, not
/// counting the selection there was at start or a cleared one.
fn feed(data: []const u8) ?usize {
    var newest: ?usize = null;
    for (data) |c| {
        if (c != '\n') {
            if (part_n < part.len) part[part_n] = c;
            part_n += 1;
            continue;
        }
        const size = std.fmt.parseInt(usize, std.mem.trim(u8, part[0..@min(part_n, part.len)], " \t"), 10) catch 0;
        part_n = 0;
        lines += 1;
        if (lines > 1 and size > 0) newest = size;
    }
    return newest;
}

/// What a readable copy on select fd came to.
pub const Got = union(enum) {
    none,
    later, // keys or focus reports wait on the terminal: read them first, then come back
    copy: []const u8, // the selection to put on the clipboard; `done` after
    too_large,
};

/// The fd from `pollFd` is readable. `keys_waiting`: the terminal has input not read yet.
pub fn ready(keys_waiting: bool) Got {
    resumed();
    if (keys_waiting) return .later; // a focus out may be among them
    if (cap_on) return reading();
    const size = drain() orelse return .none;
    if (!wanted(agents.focus)) return .none;
    if (size > max_bytes) return .too_large;
    var eb: [4096]u8 = undefined;
    const exe = sys.systemTool("wl-paste", &eb) orelse return .none;
    const c = spawn(&.{ exe.ptr, "--primary", "--no-newline", "--type", "text" }, false) orelse return .none;
    cap_fd = c.fd;
    cap_pid = c.pid;
    cap_until = sys.nowNs() + cap_ns;
    cap = Buf.init(max_bytes + 1);
    cap_on = true;
    return .none;
}

fn reading() Got {
    expire();
    if (!cap_on) return .none;
    var chunk: [16384]u8 = undefined;
    while (true) {
        const rc = linux.read(cap_fd, &chunk, chunk.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            .AGAIN => return .none,
            else => {
                abort();
                return .none;
            },
        }
        if (rc == 0) break;
        if (cap.len + rc > max_bytes) {
            abort();
            return .too_large;
        }
        cap.add(chunk[0..rc]);
    }
    sys.close(cap_fd);
    cap_fd = -1;
    var st: u32 = 0;
    while (linux.errno(linux.wait4(cap_pid, &st, 0, null)) == .INTR) {}
    if (st != 0 or cap.len == 0) {
        cap_on = false;
        cap.free();
        return .none;
    }
    return .{ .copy = cap.items() };
}

/// The text from `.copy` is on the clipboard: free it.
pub fn done() void {
    if (!cap_on or cap_fd >= 0) return;
    cap_on = false;
    cap.free();
}

/// Should a selection be copied? Only after the terminal reported focus in, and not after it
/// reported focus out. Unknown (no report yet: kitty sends none until the focus changes) fails
/// closed: a selection in another window must never reach the clipboard, so at worst the first
/// drag is not copied.
pub fn wanted(focus: agents.Focus) bool {
    return focus == .in;
}

/// Lines in a copied text, for the hint.
pub fn lineCount(t: []const u8) usize {
    return std.mem.count(u8, std.mem.trimEnd(u8, t, "\n"), "\n") + 1;
}

const tt = std.testing;

test "wanted: only after focus in; unknown and out never" {
    try tt.expect(wanted(.in));
    try tt.expect(!wanted(.unknown));
    try tt.expect(!wanted(.out));
}

test "feed: a burst is its newest change; the selection at start and a cleared one are none" {
    lines = 0;
    part_n = 0;
    try tt.expectEqual(@as(?usize, null), feed("12\n")); // there at start
    try tt.expectEqual(@as(?usize, null), feed("0\n")); // cleared
    try tt.expectEqual(@as(?usize, null), feed("7"));
    try tt.expectEqual(@as(?usize, 7), feed("\n")); // a line split over two reads
    try tt.expectEqual(@as(?usize, 99999999), feed("99999999\n")); // too large: the caller says so
    try tt.expectEqual(@as(?usize, 5), feed("3\n4\n5\n0\n")); // a burst
    try tt.expectEqual(@as(usize, 8), lines);
}

test "lineCount" {
    try tt.expectEqual(@as(usize, 1), lineCount("one"));
    try tt.expectEqual(@as(usize, 2), lineCount("one\ntwo\n"));
}
