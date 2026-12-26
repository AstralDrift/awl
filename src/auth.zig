//! Where the model server's key comes from.
//!
//! A key is fixed (AWL_KEY, Omarchy's gateway key) or a token that expires: AWL_KEY_CMD, a shell
//! command that prints one (any server). Such a token is fetched again before it expires, and once
//! more when the server answers 401.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const http = @import("http.zig");
const redact = @import("redact.zig");
const Buf = @import("buf.zig").Buf;

/// The server is Google's (any *.googleapis.com): Gemini thought signatures are checked.
pub var google = false;

var tok_b: [8192]u8 = undefined;
var tok_n: usize = 0;
var expires: i64 = 0; // wall seconds when the token stops working
var source: enum { fixed, cmd } = .fixed;
/// The token command when AWL_KEY_CMD is unset: an account's (AWL_URL=gcp takes the accounts file's token_cmd).
pub var default_cmd: ?[]const u8 = null;
/// Why the last fetch failed (for messages).
pub var detail: []const u8 = "";
var detail_b: [600]u8 = undefined;

fn fail(cut: bool, printed: []const u8, cmd: []const u8, why: []const u8, err: []const u8) bool {
    var said = Buf.init(16 << 10);
    defer said.free();
    var shown = Buf.init(32 << 10);
    defer shown.free();
    redact.addWithheld(&said, std.mem.trim(u8, err, " \r\n"), tok_b[0..tok_n], false);
    redact.addWithheld(&shown, said.items(), printed, cut);
    said.reset();
    said.print("`{s}` {s}: ", .{ cmd, why });
    redact.addSaid(&said, shown.items());
    shown.reset();
    redact.addWithheld(&shown, said.items(), tok_b[0..tok_n], false);
    said.reset();
    redact.addWithheld(&said, shown.items(), printed, false);
    const whole = redact.wholeMarkers(said.items(), detail_b.len);
    @memcpy(detail_b[0..whole.len], whole);
    detail = detail_b[0..whole.len];
    return false;
}

/// The key for this server, or null for none. False when a token was needed and could not be had (`detail` says why).
pub fn init(u: http.Url, key: *?[]const u8, gateway: ?[]const u8) bool {
    google = std.mem.endsWith(u8, u.name, ".googleapis.com");
    source = .fixed;
    if (sys.getenv("AWL_KEY")) |k| {
        key.* = k;
        return true;
    }
    if (sys.getenv("AWL_KEY_CMD") != null or default_cmd != null) {
        source = .cmd;
    } else {
        // The gateway key is this machine's: any other server AWL_URL names must not receive it.
        const local = !u.named and u.ip[0] == 127;
        key.* = if (local) gateway else null;
        return true;
    }
    if (!fetch()) return false;
    key.* = tok_b[0..tok_n];
    return true;
}

/// Before a request: a token about to expire (or refused: `force`) is fetched again. False when
/// that failed (`detail` says why); the key stays as it was.
pub fn fresh(key: *?[]const u8, force: bool) bool {
    if (source == .fixed) return !force;
    if (!force and sys.wallSec() < expires - 300) return true;
    if (!fetch()) return false;
    key.* = tok_b[0..tok_n];
    return true;
}

/// Can a 401 be cured by fetching the token again?
pub fn refreshable() bool {
    return source != .fixed;
}

fn fetch() bool {
    return switch (source) {
        .fixed => true,
        .cmd => fromCmd(sys.getenv("AWL_KEY_CMD") orelse default_cmd.?),
    };
}

fn firstText(b: []const u8) []const u8 {
    var it = std.mem.tokenizeAny(u8, std.mem.sliceTo(b, 0), "\r\n");
    while (it.next()) |l| {
        const line = std.mem.trim(u8, l, " \t");
        if (line.len > 0) return line;
    }
    return "";
}

/// A token printed by a command: its first line. Taken to last 30 minutes (a 401 sooner fetches it
/// again).
fn fromCmd(cmd: []const u8) bool {
    var err_out: [400]u8 = undefined;
    var err_n: usize = 0;
    var b: [tok_b.len]u8 = @splat(0);
    const n = run(cmd, &b, &err_out, &err_n) orelse return fail(err_n == err_out.len, firstText(&b), cmd, "failed", err_out[0..err_n]);
    const line = std.mem.trim(u8, b[0 .. std.mem.indexOfScalar(u8, b[0..n], '\n') orelse n], " \r\t");
    if (line.len == 0) return fail(err_n == err_out.len, firstText(&b), cmd, "printed no token", err_out[0..err_n]);
    @memcpy(tok_b[0..line.len], line);
    tok_n = line.len;
    expires = sys.wallSec() + 30 * 60;
    return true;
}

// ---- a command's output ----

/// Run `cmd` with /bin/sh as the user (not the model: no sandbox, awl's own environment), stdin
/// from /dev/null; stdout into `out` (its length is returned), stderr's start into `err`. Null when
/// it could not run, exited non-zero, took over a minute, or Ctrl-C stopped it.
pub var stopped = false;
pub fn run(cmd: []const u8, out: []u8, err: []u8, err_n: *usize) ?usize {
    err_n.* = 0;
    stopped = false;
    var po: [2]i32 = undefined;
    var pe: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&po, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    if (linux.errno(linux.pipe2(&pe, .{ .CLOEXEC = true })) != .SUCCESS) {
        sys.close(po[0]);
        sys.close(po[1]);
        return null;
    }
    var cb: [4096]u8 = undefined;
    const cz = sys.z(&cb, cmd);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        for ([_]i32{ po[0], po[1], pe[0], pe[1] }) |f| sys.close(f);
        return null;
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    if (pid == 0) {
        _ = linux.setsid(); // the terminal's Ctrl-C reaches awl, which stops this
        const devnull = linux.open("/dev/null", .{}, 0);
        _ = linux.dup2(@intCast(devnull), 0);
        _ = linux.dup2(po[1], 1);
        _ = linux.dup2(pe[1], 2);
        sys.unblockAll();
        var env: [1024]?[*:0]const u8 = undefined;
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cz };
        _ = linux.execve("/bin/sh", &argv, sys.childEnvp(sys.envp, &env));
        linux.exit_group(127);
    }
    sys.close(po[1]);
    sys.close(pe[1]);
    defer sys.close(po[0]);
    defer sys.close(pe[0]);
    var n: usize = 0;
    const pfd_rc = linux.pidfd_open(pid, 0);
    const pfd: i32 = if (linux.errno(pfd_rc) == .SUCCESS) @intCast(pfd_rc) else -1;
    defer if (pfd >= 0) sys.close(pfd);
    var fds = [3]i32{ po[0], pe[0], pfd }; // -1 once at end of file (poll skips it)
    var ok = true;
    const t0 = sys.nowNs();
    while (fds[0] >= 0 or fds[1] >= 0 or fds[2] >= 0) {
        const left: i64 = 60_000 - @as(i64, @intCast((sys.nowNs() - t0) / std.time.ns_per_ms));
        if (left <= 0) {
            ok = false;
            break;
        }
        var p = [4]linux.pollfd{
            .{ .fd = fds[0], .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = fds[1], .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = fds[2], .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 },
        };
        const rc = sys.check(sys.poll(&p, p.len, @intCast(left))) catch |e| {
            if (e == error.Interrupted) continue;
            ok = false;
            break;
        };
        if (rc == 0) continue;
        if (p[3].revents != 0) {
            sys.drainSignals();
            stopped = true;
            ok = false;
            break;
        }
        if (p[2].revents != 0) fds[2] = -1;
        var junk: [512]u8 = undefined;
        if (fds[0] >= 0 and p[0].revents != 0) {
            const k = sys.read(fds[0], if (n < out.len) out[n..] else &junk) catch 0;
            if (k == 0) fds[0] = -1 else if (n < out.len) n += k;
        }
        if (fds[1] >= 0 and p[1].revents != 0) {
            const room = err.len - err_n.*;
            const k = sys.read(fds[1], if (room > 0) err[err_n.*..] else &junk) catch 0;
            if (k == 0) fds[1] = -1 else if (room > 0) err_n.* += k;
        }
    }
    if (!ok) {
        _ = linux.kill(pid, .KILL);
        _ = linux.kill(-pid, .KILL);
    }
    var status: u32 = 0;
    _ = linux.wait4(pid, &status, 0, null);
    if (!ok or status != 0) return null;
    return n;
}

test "init: AWL_KEY first, the gateway key to this machine only, no Google key picked up" {
    const saved = sys.envp;
    defer sys.envp = saved;
    var key: ?[]const u8 = null;
    // GEMINI_API_KEY is not awl's: a Google host gets AWL_KEY, or nothing.
    const e1 = [_][*:0]const u8{"GEMINI_API_KEY=gk"};
    sys.envp = &e1;
    try std.testing.expect(init(try http.parseUrl("https://generativelanguage.googleapis.com/v1beta/openai"), &key, "gw"));
    try std.testing.expect(key == null and !refreshable() and google);
    try std.testing.expect(init(try http.parseUrl("http://127.0.0.1:12434"), &key, "gw"));
    try std.testing.expectEqualStrings("gw", key.?);
    try std.testing.expect(!google);
    const e2 = [_][*:0]const u8{ "AWL_KEY=mine", "GEMINI_API_KEY=gk" };
    sys.envp = &e2;
    try std.testing.expect(init(try http.parseUrl("https://aiplatform.googleapis.com/v1/projects/p/locations/global/endpoints/openapi"), &key, null));
    try std.testing.expectEqualStrings("mine", key.?);
    try std.testing.expect(!refreshable());
}

test "init: the gateway key goes to this machine only" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const none = [_][*:0]const u8{};
    sys.envp = &none;
    for ([_][]const u8{ "http://127.0.0.1:12434", "http://localhost:9", "http://127.0.0.2:9" }) |u| {
        var key: ?[]const u8 = null;
        try std.testing.expect(init(try http.parseUrl(u), &key, "gw"));
        try std.testing.expectEqualStrings("gw", key.?);
    }
    for ([_][]const u8{ "https://api.example.com", "http://127.0.0.1.example.com", "http://192.168.1.5:12434" }) |u| {
        var key: ?[]const u8 = null;
        try std.testing.expect(init(try http.parseUrl(u), &key, "gw"));
        try std.testing.expect(key == null);
    }
}

test "AWL_KEY_CMD: the first line, fetched again on force" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const e1 = [_][*:0]const u8{ "AWL_KEY_CMD=printf 'tok-1\\nignored\\n'", "PATH=/usr/bin:/bin" };
    sys.envp = &e1;
    var key: ?[]const u8 = null;
    try std.testing.expect(init(try http.parseUrl("http://127.0.0.1:9"), &key, null));
    try std.testing.expectEqualStrings("tok-1", key.?);
    try std.testing.expect(refreshable());
    try std.testing.expect(fresh(&key, true));
    try std.testing.expectEqualStrings("tok-1", key.?);
    const e2 = [_][*:0]const u8{ "AWL_KEY_CMD=echo oops >&2; exit 3", "PATH=/usr/bin:/bin" };
    sys.envp = &e2;
    try std.testing.expect(!fresh(&key, true));
    try std.testing.expect(std.mem.indexOf(u8, detail, "oops") != null);
    source = .fixed;
}

test "AWL_KEY_CMD: a refetch that prints and then fails leaves the key in use as it was" {
    const saved = sys.envp;
    defer sys.envp = saved;
    defer source = .fixed;
    var key: ?[]const u8 = null;
    sys.envp = &.{ "AWL_KEY_CMD=echo first-token", "PATH=/usr/bin:/bin" };
    try std.testing.expect(init(try http.parseUrl("http://127.0.0.1:9"), &key, null));
    for ([_][*:0]const u8{ "AWL_KEY_CMD=echo damaged; exit 1", "AWL_KEY_CMD=echo; echo damaged" }) |c| {
        sys.envp = &.{ c, "PATH=/usr/bin:/bin" };
        try std.testing.expect(!fresh(&key, true));
        try std.testing.expectEqualStrings("first-token", key.?);
    }
}

test "run: Ctrl-C right after the start ends the command" {
    const saved = sys.sigfd;
    var old: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.SETMASK, null, &old);
    sys.setupSignals();
    defer {
        sys.close(sys.sigfd);
        sys.sigfd = saved;
        _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
    }
    var o: [64]u8 = undefined;
    var e: [64]u8 = undefined;
    var en: usize = 0;
    for (0..50) |_| {
        _ = linux.kill(linux.getpid(), .INT);
        const t0 = sys.nowNs();
        try std.testing.expectEqual(null, run("sleep 3", &o, &e, &en));
        try std.testing.expect(sys.nowNs() - t0 < std.time.ns_per_s);
    }
}

test "run: Ctrl-C ends a command that closed its output and goes on" {
    const saved = sys.sigfd;
    var old: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.SETMASK, null, &old);
    sys.setupSignals();
    defer {
        sys.close(sys.sigfd);
        sys.sigfd = saved;
        _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
    }
    var cb: [96]u8 = undefined;
    const cmd = try std.fmt.bufPrint(&cb, "exec >&- 2>&-; sleep 0.2; kill -INT {d}; sleep 3", .{linux.getpid()});
    var o: [64]u8 = undefined;
    var e: [64]u8 = undefined;
    var en: usize = 0;
    const t0 = sys.nowNs();
    try std.testing.expectEqual(null, run(cmd, &o, &e, &en));
    try std.testing.expect(sys.nowNs() - t0 < 2 * std.time.ns_per_s);
    const saved_detail = detail;
    defer detail = saved_detail;
    try std.testing.expect(!fromCmd(try std.fmt.bufPrint(&cb, "echo nw52/plain-token | tee /dev/stderr; sleep 0.2; kill -INT {d}; sleep 3", .{linux.getpid()})));
    try std.testing.expect(std.mem.endsWith(u8, detail, "failed: [REDACTED]"));
}

test "what a key command writes to stderr is shown without the key in use or any other key" {
    const saved = .{ tok_n, expires, detail };
    defer {
        tok_n = saved[0];
        expires = saved[1];
        detail = saved[2];
    }
    const key = "zq81-plain-token-in-use-77";
    @memcpy(tok_b[0..key.len], key);
    tok_n = key.len;
    try std.testing.expect(!fromCmd("echo permission denied >&2; exit 1"));
    try std.testing.expectEqualStrings("`echo permission denied >&2; exit 1` failed: permission denied", detail);
    const new = "nw52/plain-token-just-made-31";
    for ([_][]const u8{
        "echo '" ++ new ++ "' | tee /dev/stderr; false",
        "printf '\\n" ++ new ++ "\\n'; echo '" ++ new ++ "' >&2",
        "echo '" ++ new ++ "'; printf '%0380d" ++ new ++ new ++ "' 0 >&2; exit 1",
        "echo '" ++ new ++ "'; echo 'bad nw52\\/plain-token-just-made-31' >&2; kill -9 $$",
    }) |cmd| {
        try std.testing.expect(!fromCmd(cmd));
        const said = detail[std.mem.lastIndexOf(u8, detail, "` ").?..];
        std.testing.expect(std.mem.indexOf(u8, said, "nw52") == null and std.mem.indexOf(u8, said, "[RED") != null) catch |e| {
            std.debug.print("{s}\n", .{detail});
            return e;
        };
    }
    for ([_][]const u8{ "echo " ++ new ++ " >&2; exit 1", "echo 'got nw52\\/plain-token-just-made-31, refused' >&2" }) |cmd| {
        try std.testing.expect(!fromCmd(cmd));
        try std.testing.expect(std.mem.indexOf(u8, detail[std.mem.lastIndexOf(u8, detail, "` ").?..], "nw52") == null);
    }
    const gh = "gh" ++ "p_" ++ "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8";
    for ([_][]const u8{ "echo 'refused " ++ key ++ " and " ++ gh ++ "' >&2; exit 1", "echo 'refused " ++ key ++ " and " ++ gh ++ "' >&2", "printf '%0380d" ++ key ++ key ++ "' 0 >&2; exit 1" }) |cmd| {
        try std.testing.expect(!fromCmd(cmd));
        try std.testing.expect(std.mem.indexOf(u8, detail, key[0..8]) == null and std.mem.indexOf(u8, detail, gh[0..12]) == null);
    }
}

test "run: Ctrl-C while the command runs is told apart from a command that failed" {
    const saved = sys.sigfd;
    defer sys.sigfd = saved;
    var p: [2]i32 = undefined;
    _ = try sys.check(linux.pipe2(&p, .{ .CLOEXEC = true, .NONBLOCK = true }));
    defer for (p) |f| sys.close(f);
    sys.sigfd = p[0];
    var out: [8]u8 = undefined;
    var err: [8]u8 = undefined;
    var n: usize = 0;
    try std.testing.expect(run("exit 3", &out, &err, &n) == null and !stopped);
    try sys.writeAll(p[1], "x");
    try std.testing.expect(run("sleep 20", &out, &err, &n) == null and stopped);
    try std.testing.expectEqual(@as(?usize, 1), run("printf y", &out, &err, &n));
    try std.testing.expect(!stopped);
}
