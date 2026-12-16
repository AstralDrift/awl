//! /undo: before a turn first changes a file (write, edit), its bytes are saved once;
//! undo puts the newest turn's files back and removes the files that turn created.
//! Shell commands: before a turn's first command, and after each, the working directory is
//! recorded as a tree in a git repository of awl's own (<sessions>/undo/<hash of the path>: its
//! own GIT_DIR, the working directory as work tree, so the project's .git is never read or written;
//! .gitignore is honoured). Undo puts every path that differs between the turn's first and last
//! tree back as it was in the first. Not tracked: without git, in $HOME or /, after a snapshot over
//! its time limit (the session goes on without; /undo says so once), a background job's changes
//! after the turn's last command, files in a nested repository (see dropNested), and outside the
//! TUI (-p, background agents, subagents).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const session = @import("session.zig");
const sandbox = @import("sandbox.zig");
const Buf = @import("buf.zig").Buf;

const max_file = 16 << 20; // larger files are not saved (and say so)

// Records, newest last: turn u32, kind u8, path_len u16, len u32, path, bytes. kind 0: the file
// did not exist, 1: its bytes, 2: the turn's shell trees (no path; bytes: first tree, last tree).
var log = Buf.init(512 << 20);
var turn: u32 = 0;

pub fn newTurn() void {
    turn += 1;
}

pub fn current() u32 {
    return turn;
}

/// The newest turn with saved files (0: none).
pub fn newest() u32 {
    var off: usize = 0;
    var last: u32 = 0;
    while (off < log.len) {
        const r = at(off);
        if (live(r)) last = r.turn;
        off = r.end;
    }
    return last;
}

/// Shell trees count once commands changed something between them.
fn live(r: Rec) bool {
    return !r.shell or !std.mem.eql(u8, r.bytes[0..40], r.bytes[40..80]);
}

/// Undo every turn from `from` on, newest first (rewind). Returns files restored or removed.
pub fn undoFrom(from: u32, write: *const fn ([]const u8, []const []const u8, *Buf) bool, out: *Buf) usize {
    var n: usize = 0;
    while (from > 0 and log.len > 0 and newest() >= from) {
        const before = log.len;
        n += undo(write, out);
        if (log.len == before) break; // it could not (see shellUndo)
    }
    return n;
}

const Rec = struct { turn: u32, existed: bool, shell: bool, path: []const u8, bytes: []const u8, end: usize };

fn at(off: usize) Rec {
    const b = log.items();
    const tn = std.mem.readInt(u32, b[off..][0..4], .little);
    const existed = b[off + 4] == 1;
    const pl = std.mem.readInt(u16, b[off + 5 ..][0..2], .little);
    const n = std.mem.readInt(u32, b[off + 7 ..][0..4], .little);
    const p = off + 11;
    return .{ .turn = tn, .existed = existed, .shell = b[off + 4] == 2, .path = b[p .. p + pl], .bytes = b[p + pl .. p + pl + n], .end = p + pl + n };
}

/// Save `path` as it is now, unless this turn already saved it. Returns false when
/// the file is too large to save (the change still happens).
pub fn snapshot(path: []const u8) bool {
    if (path.len > std.math.maxInt(u16)) return false;
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        if (r.turn == turn and !r.shell and std.mem.eql(u8, r.path, path)) return true;
        off = r.end;
    }
    const start = log.len;
    var hdr: [11]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], turn, .little);
    std.mem.writeInt(u16, hdr[5..7], @intCast(path.len), .little);
    // NONBLOCK: a FIFO at this path must not hang the snapshot waiting for a writer
    const fd = sys.open(path, .{ .CLOEXEC = true, .NONBLOCK = true }, 0) catch |e| {
        if (e != error.NotFound) return false;
        hdr[4] = 0; // did not exist: undo removes it
        std.mem.writeInt(u32, hdr[7..11], 0, .little);
        log.add(&hdr);
        log.add(path);
        return true;
    };
    defer sys.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) != .SUCCESS or st.size > max_file) return false;
    hdr[4] = 1;
    log.add(&hdr);
    log.add(path);
    const dst = log.extend(st.size);
    var got: usize = 0;
    while (got < dst.len) {
        const n = sys.read(fd, dst[got..]) catch 0;
        if (n == 0) break;
        got += n;
    }
    if (got != st.size or dst.len != st.size) { // short read or log full: drop the record
        log.truncate(start);
        return false;
    }
    std.mem.writeInt(u32, log.items()[start + 7 ..][0..4], @intCast(got), .little);
    return true;
}

/// Undo the newest turn that changed files. Lists what happened in `out`; returns the
/// number of files restored or removed (0: nothing to undo). When git fails before anything
/// changed, nothing changes and the turn stays (see shellUndo).
pub fn undo(write: *const fn ([]const u8, []const []const u8, *Buf) bool, out: *Buf) usize {
    if (shell == .off and !shell_said) {
        out.print("(changes made by commands are not tracked in this session: {s})\n", .{shell_why});
        shell_said = true;
    }
    if (skipped.len > skipped_said) {
        var it = std.mem.splitScalar(u8, skipped.items()[skipped_said .. skipped.len - 1], 0);
        while (it.next()) |p| out.print("not tracked (over 16 MB): {s}\n", .{p});
        skipped_said = skipped.len;
    }
    const last = newest();
    if (last == 0) return 0;
    // where the turn's records start, and its shell trees
    var first: ?usize = null;
    var sh: ?usize = null;
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        if (r.turn == last and first == null) first = off;
        if (r.turn == last and r.shell and live(r)) sh = off;
        off = r.end;
    }
    var diff = Buf.init(256 << 20); // what the turn's commands changed (diff-tree)
    defer diff.free();
    var n: usize = 0;
    if (sh) |so| n = shellUndo(first.?, so, &diff, out) orelse return 0;
    var tmp = Buf.init(4096);
    defer tmp.free();
    off = first.?;
    while (off < log.len) {
        const r = at(off);
        defer off = r.end;
        if (r.turn != last or r.shell) continue; // shell trees: done above
        // saved after the turn's first tree: that tree is older, and puts the file back
        var rb: [4096]u8 = undefined;
        if (sh != null and off > sh.? and changed(diff.items(), relPath(r.path, &rb))) continue;
        if (r.existed) {
            tmp.reset();
            if (write(r.path, &.{r.bytes}, &tmp)) {
                out.print("restored {s}\n", .{r.path});
                n += 1;
            } else out.print("could not restore {s}: {s}\n", .{ r.path, tmp.items() });
        } else {
            var pb: [4096]u8 = undefined;
            const rc = linux.unlinkat(linux.AT.FDCWD, sys.z(&pb, r.path), 0);
            if (linux.errno(rc) == .SUCCESS) {
                out.print("removed {s} (created by that turn)\n", .{r.path});
                n += 1;
            } else if (linux.errno(rc) == .NOENT) {
                out.print("{s} (created by that turn) was already gone\n", .{r.path});
                n += 1;
            } else out.print("could not remove {s}\n", .{r.path});
        }
    }
    log.truncate(first.?);
    return n;
}

// ---- shell commands: trees in a shadow git repository ----

/// Time limits for one snapshot (list what is new, git add -A, write-tree). The first in a folder
/// copies every file into the shadow repository: 1.8-3.2 s for 22k files / 500 MB, 0.9 s for
/// 9.6k files; the session's first gets more time for it. Later ones look only at what changed
/// (20-45 ms there) and run around every command, so they must stay short. Over the limit the
/// session stops tracking commands, and the folder is remembered as too big for `too_big_days`.
const first_ms = 5000;
const next_ms = 2000;
const list_max = 100; // paths listed per turn; the rest are counted
const keep_days = 7; // what an undo undid stays in the shadow repository (refs/undo/*)
const stale_days = 30; // a shadow repository no session used for this long is deleted
const too_big_days = 7;
const day = 86400;

var shell: enum { unknown, on, off } = .unknown;
var shell_why: []const u8 = "";
var shell_said = false;
var first_snap = true;
var git_b: [64]u8 = undefined;
var git: [:0]const u8 = "";
var work_b: [4096]u8 = undefined;
var work: [:0]const u8 = ""; // the working directory
var dir_b: [600]u8 = undefined;
var shadow: []const u8 = ""; // the shadow repository
var env_b: [8][700]u8 = undefined;
var env: [16:null]?[*:0]const u8 = @splat(null);
var lock_fd: i32 = -1; // shared while the session runs; a session that gets it alone prunes
/// Files left out of tracking this session (over 16 MB), NUL-separated; /undo names them once.
var skipped = Buf.init(1 << 20);
var skipped_said: usize = 0;
/// For tests: runs between opening a file's folder and acting in it.
var race_hook: ?*const fn () void = null;

fn stopShell(why: []const u8) void {
    shell = .off;
    shell_why = why;
}

/// Why a working directory is not tracked (null: it is).
fn skipDir(cwd: []const u8, home: []const u8, state: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, cwd, "/")) return "the working directory is /";
    if (home.len > 0 and std.mem.eql(u8, std.mem.trimEnd(u8, cwd, "/"), std.mem.trimEnd(u8, home, "/"))) return "the working directory is your home folder";
    if (std.mem.startsWith(u8, state, cwd) and (state.len == cwd.len or state[cwd.len] == '/')) return "the working directory holds awl's own state folder";
    return null;
}

fn shellInit() void {
    stopShell("git is not installed");
    git = sys.systemTool("git", &git_b) orelse return;
    if (linux.errno(linux.getcwd(&work_b, work_b.len)) != .SUCCESS) return stopShell("the working directory is unknown");
    work = std.mem.span(@as([*:0]const u8, @ptrCast(&work_b)));
    var sb: [400]u8 = undefined;
    const state = session.dirPath(&sb) orelse return stopShell("no HOME or XDG_STATE_HOME");
    if (skipDir(work, sys.getenv("HOME") orelse "", state)) |why| return stopShell(why);
    setup(state);
}

/// `<shadow>/name`, zero-terminated in `buf`.
fn inShadow(buf: []u8, name: []const u8) [:0]const u8 {
    return std.fmt.bufPrintZ(buf, "{s}/{s}", .{ shadow, name }) catch buf[0..0 :0];
}

/// This session's own file in the shadow repository (its index, excludes, stdin for git).
fn own(buf: []u8, name: []const u8) [:0]const u8 {
    return std.fmt.bufPrintZ(buf, "{s}/s-{d}-{s}", .{ shadow, linux.getpid(), name }) catch buf[0..0 :0];
}

fn ageDays(path: [*:0]const u8) ?i64 {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .MTIME = true }, &st)) != .SUCCESS) return null;
    return @divFloor(sys.wallSec() - st.mtime.sec, day);
}

/// The shadow repository for `work` under `state` (awl's session folder, which commands cannot
/// see: the sandbox hides it, so nothing they do reaches git's config or hooks there).
fn setup(state: []const u8) void {
    stopShell("its shadow repository could not be made");
    shadow = std.fmt.bufPrint(&dir_b, "{s}/undo/{x:0>16}", .{ state, std.hash.Wyhash.hash(0, work) }) catch return;
    var pb: [700]u8 = undefined;
    var qb: [700]u8 = undefined;
    if (ageDays(inShadow(&pb, "too-big"))) |d| if (d < too_big_days) return stopShell("an earlier session found the working directory too big to snapshot in time");
    session.mkdirs(inShadow(&pb, "empty"));
    session.mkdirs(inShadow(&pb, "info"));
    // git finds no other git to run, so it never runs one in a nested repository (with that
    // repository's config: an fsmonitor or a filter there would run outside the sandbox);
    // the user's and the system's config stay out; one index and one excludes file per session
    env = @splat(null);
    const vars = [_][2][]const u8{
        .{ "GIT_DIR", shadow },
        .{ "GIT_WORK_TREE", work },
        .{ "GIT_INDEX_FILE", own(&qb, "index") },
        .{ "GIT_EXEC_PATH", inShadow(&pb, "empty") },
        .{ "PATH", inShadow(&pb, "empty") },
        .{ "GIT_CONFIG_VALUE_0", own(&qb, "exclude") },
    };
    for (vars, 0..) |v, i| env[i] = (std.fmt.bufPrintZ(&env_b[i], "{s}={s}", .{ v[0], v[1] }) catch return).ptr;
    const fixed = [_][*:0]const u8{ "GIT_CONFIG_NOSYSTEM=1", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_COUNT=1", "GIT_CONFIG_KEY_0=core.excludesFile", "LC_ALL=C" };
    for (fixed, vars.len..) |f, i| env[i] = f;
    if (!sys.exists(inShadow(&pb, "HEAD")) and runGit(&.{ "init", "-q", "--template=" }, null, null, sys.nowNs() + first_ms * std.time.ns_per_ms) != 0) return;
    // the bytes as they are: no line-ending, encoding or filter conversion when a file is added
    if (!writeFile(inShadow(&pb, "info/attributes"), "* -text -eol -ident -filter -working-tree-encoding -diff -merge\n", false)) return;
    lock_fd = @intCast(sys.open(inShadow(&pb, "lock"), .{ .CREAT = true, .CLOEXEC = true }, 0o600) catch return);
    _ = linux.link(inShadow(&pb, "index"), own(&qb, "index")); // the last session's: only changes are read again
    if (linux.errno(linux.flock(lock_fd, LOCK_EX | LOCK_NB)) == .SUCCESS) {
        prune();
        _ = linux.flock(lock_fd, LOCK_SH);
    } else _ = linux.flock(lock_fd, LOCK_SH);
    pruneStale(state);
    // the user's global ignore file, which core.excludesFile replaces
    var gb: [65536]u8 = undefined;
    var ib: [600]u8 = undefined;
    const xdg = sys.getenv("XDG_CONFIG_HOME");
    const ign = if (xdg) |x| std.fmt.bufPrint(&ib, "{s}/git/ignore", .{x}) catch "" else std.fmt.bufPrint(&ib, "{s}/.config/git/ignore", .{sys.getenv("HOME") orelse "/nonexistent"}) catch "";
    const user_ign = sys.readFile(ign, &gb) catch gb[0..0];
    if (!writeFile(own(&qb, "exclude"), user_ign, false)) return;
    shell = .on;
}

const LOCK_SH = 1;
const LOCK_EX = 2;
const LOCK_NB = 4;

fn writeFile(path: []const u8, bytes: []const u8, append: bool) bool {
    const fd = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = !append, .APPEND = append, .CLOEXEC = true }, 0o600) catch return false;
    defer sys.close(fd);
    sys.writeAll(fd, bytes) catch return false;
    return true;
}

/// With no other session on this repository: drop other sessions' leftovers, what undos undid
/// more than `keep_days` ago, and every object neither those nor the index hold (old versions,
/// git's tmp_obj_* left by a timeout).
fn prune() void {
    var pb: [700]u8 = undefined;
    eachEntry(shadow, struct {
        fn f(dfd: i32, name: []const u8) void {
            var zb: [300]u8 = undefined;
            const pre = std.fmt.bufPrint(&zb, "s-{d}-", .{linux.getpid()}) catch return;
            if (std.mem.startsWith(u8, name, "s-") and !std.mem.startsWith(u8, name, pre)) _ = linux.unlinkat(dfd, sys.z(&zb, name), 0);
        }
    }.f);
    eachEntry(inShadow(&pb, "refs/undo"), struct {
        fn f(dfd: i32, name: []const u8) void {
            const sec = std.fmt.parseInt(i64, name[0 .. std.mem.indexOfScalar(u8, name, '-') orelse name.len], 10) catch return;
            var zb: [300]u8 = undefined;
            if (sys.wallSec() - sec > keep_days * day) _ = linux.unlinkat(dfd, sys.z(&zb, name), 0);
        }
    }.f);
    _ = runGit(&.{ "prune", "--expire=now" }, null, null, sys.nowNs() + first_ms * std.time.ns_per_ms);
}

/// Shadow repositories of other folders that no session has used for `stale_days`.
fn pruneStale(state: []const u8) void {
    var pb: [500]u8 = undefined;
    const root = std.fmt.bufPrint(&pb, "{s}/undo", .{state}) catch return;
    eachEntry(root, struct {
        fn f(dfd: i32, name: []const u8) void {
            if (name.len != 16 or std.mem.eql(u8, name, std.fs.path.basename(shadow))) return;
            var zb: [64]u8 = undefined;
            const lfd = linux.openat(dfd, sys.z(&zb, std.fmt.bufPrint(&zb, "{s}/lock", .{name}) catch return), .{ .CLOEXEC = true }, 0);
            if (linux.errno(lfd) != .SUCCESS) return;
            defer sys.close(@intCast(lfd));
            if (linux.errno(linux.flock(@intCast(lfd), LOCK_EX | LOCK_NB)) != .SUCCESS) return; // in use
            var st: linux.Statx = undefined;
            if (linux.errno(linux.statx(dfd, sys.z(&zb, std.fmt.bufPrint(&zb, "{s}/index", .{name}) catch return), 0, .{ .MTIME = true }, &st)) != .SUCCESS and
                linux.errno(linux.statx(dfd, sys.z(&zb, name), 0, .{ .MTIME = true }, &st)) != .SUCCESS) return;
            if (sys.wallSec() - st.mtime.sec < stale_days * day) return;
            var rb: [64]u8 = undefined;
            var ab: [600]u8 = undefined;
            const rm = sys.systemTool("rm", &rb) orelse return;
            const p = std.fmt.bufPrintZ(&ab, "{s}/{s}", .{ std.fs.path.dirname(shadow) orelse return, name }) catch return;
            spawnWait(&.{ rm.ptr, "-rf", "--", p.ptr });
        }
    }.f);
}

fn eachEntry(dir: []const u8, f: *const fn (i32, []const u8) void) void {
    const dfd = sys.open(dir, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return;
    defer sys.close(dfd);
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch return;
        if (got == 0) return;
        var o: usize = 0;
        while (o < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[o]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[o + @offsetOf(linux.dirent64, "name")])), 0);
            o += e.reclen;
            if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) f(dfd, name);
        }
    }
}

fn spawnWait(argv: []const [*:0]const u8) void {
    var av: [8:null]?[*:0]const u8 = @splat(null);
    for (argv, 0..) |a, i| av[i] = a;
    const pid = linux.fork();
    if (pid == 0) {
        sys.unblockAll();
        _ = linux.execve(av[0].?, &av, &.{null});
        linux.exit_group(127);
    }
    if (linux.errno(pid) != .SUCCESS) return;
    var status: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid), &status, 0, null)) == .INTR) {}
}

/// Run git on the shadow repository, in the working directory, outside the sandbox; its stdout
/// into `out` (if given; a full `out` is a failure). The exit code, or null if it could not
/// run, filled `out` or was still running at `deadline` (then killed). Its stdin is the file `in`.
fn runGit(args: []const [*:0]const u8, in: ?[*:0]const u8, out: ?*Buf, deadline: u64) ?u8 {
    var argv: [12:null]?[*:0]const u8 = @splat(null);
    argv[0] = git.ptr;
    for (args, 1..) |a, i| argv[i] = a;
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        sys.close(p[0]);
        sys.close(p[1]);
        return null;
    }
    if (pid_rc == 0) {
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        const stdin = if (in) |f| linux.open(f, .{ .ACCMODE = .RDONLY }, 0) else devnull;
        _ = linux.dup2(@intCast(stdin), 0);
        _ = linux.dup2(p[1], 1);
        _ = linux.dup2(@intCast(devnull), 2);
        sys.unblockAll();
        if (linux.errno(stdin) == .SUCCESS and linux.errno(linux.chdir(work.ptr)) == .SUCCESS) _ = linux.execve(git.ptr, &argv, &env);
        linux.exit_group(127);
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    sys.close(p[1]);
    defer sys.close(p[0]);
    var failed = false;
    var chunk: [65536]u8 = undefined;
    while (true) {
        const now = sys.nowNs();
        if (now >= deadline) {
            failed = true;
            break;
        }
        var fds = [1]linux.pollfd{.{ .fd = p[0], .events = linux.POLL.IN, .revents = 0 }};
        const ready = sys.check(linux.poll(&fds, 1, @intCast((deadline - now) / std.time.ns_per_ms + 1))) catch |e| {
            if (e == error.Interrupted) continue;
            failed = true;
            break;
        };
        if (ready == 0) continue;
        const k = sys.read(p[0], &chunk) catch 0;
        if (k == 0) break;
        if (out) |o| {
            o.add(chunk[0..k]);
            if (o.full()) { // never act on a list cut short
                failed = true;
                break;
            }
        }
    }
    if (failed) _ = linux.kill(pid, .KILL);
    var status: u32 = 0;
    while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    if (failed) { // git leaves its lock when killed; the index is this session's own
        var lb: [700]u8 = undefined;
        _ = linux.unlink(own(&lb, "index.lock"));
        return null;
    }
    return if (linux.W.IFEXITED(status)) linux.W.EXITSTATUS(status) else null;
}

/// The working directory as a tree (its 40 hex digits). On failure or over the time limit,
/// the session stops tracking commands and its index is dropped (nothing half-done is reused).
fn tree(tb: *[40]u8) bool {
    const deadline = sys.nowNs() + @as(u64, if (first_snap) first_ms else next_ms) * std.time.ns_per_ms;
    first_snap = false;
    var o = Buf.init(4096);
    defer o.free();
    var pb: [700]u8 = undefined;
    var qb: [700]u8 = undefined;
    if (leaveOut(deadline)) {
        // exit 1: a file it could not read (no permission) is left out
        const add = runGit(&.{ "add", "-A", "--ignore-errors" }, null, null, deadline);
        if (add != null and add.? <= 1 and runGit(&.{"write-tree"}, null, &o, deadline) == 0) {
            const h = std.mem.trimEnd(u8, o.items(), "\n");
            if (h.len == 40) {
                @memcpy(tb, h);
                // the next session starts from this index (a hard link, renamed into place)
                _ = linux.unlink(own(&qb, "next"));
                if (linux.errno(linux.link(own(&pb, "index"), own(&qb, "next"))) == .SUCCESS) _ = linux.rename(own(&qb, "next"), inShadow(&pb, "index"));
                return true;
            }
        }
    }
    _ = linux.unlink(own(&pb, "index"));
    const slow = sys.nowNs() >= deadline;
    if (slow) _ = writeFile(inShadow(&pb, "too-big"), "", false);
    stopShell(if (slow) "a snapshot of the working directory took too long (it is too big)" else "git could not snapshot the working directory");
    return false;
}

/// Before add: nested repositories (never added: a gitlink in the index makes git look inside
/// it) and files over 16 MB (not copied on every command) go into this session's excludes,
/// and out of the index if they are in it.
fn leaveOut(deadline: u64) bool {
    var o = Buf.init(256 << 20);
    defer o.free();
    if (runGit(&.{ "ls-files", "-z", "-o", "-m", "--exclude-standard" }, null, &o, deadline) != 0) return false;
    var ex = Buf.init(16 << 20);
    defer ex.free();
    var rm = Buf.init(16 << 20);
    defer rm.free();
    var it = std.mem.splitScalar(u8, o.items(), 0);
    while (it.next()) |p| {
        if (p.len == 0) continue;
        const nested = p[p.len - 1] == '/';
        if (!nested) {
            var ab: [4200]u8 = undefined;
            var st: linux.Statx = undefined;
            const abs = std.fmt.bufPrintZ(&ab, "{s}/{s}", .{ work, p }) catch return false;
            if (linux.errno(linux.statx(linux.AT.FDCWD, abs, linux.AT.SYMLINK_NOFOLLOW, .{ .SIZE = true }, &st)) != .SUCCESS or st.size <= max_file) continue;
            rm.add(p);
            rm.byte(0);
            if (!inList(skipped.items(), p)) {
                skipped.add(p);
                skipped.byte(0);
            }
        }
        if (!excludeLine(&ex, p) or ex.full() or rm.full()) return false;
    }
    var pb: [700]u8 = undefined;
    if (ex.len > 0 and !writeFile(own(&pb, "exclude"), ex.items(), true)) return false;
    if (rm.len == 0) return true;
    if (!writeFile(own(&pb, "in"), rm.items(), false)) return false;
    return runGit(&.{ "update-index", "-z", "--force-remove", "--stdin" }, own(&pb, "in").ptr, null, deadline) == 0;
}

/// An exclude line that matches exactly `p` ("dir/" a folder): anchored, glob characters escaped.
/// False for a name a line cannot hold (a newline).
fn excludeLine(ex: *Buf, p: []const u8) bool {
    if (std.mem.indexOfScalar(u8, p, '\n') != null) return false;
    ex.byte('/');
    for (p) |c| {
        if (c == '\\' or c == '*' or c == '?' or c == '[' or c == ' ') ex.byte('\\');
        ex.byte(c);
    }
    ex.byte('\n');
    return true;
}

fn inList(list: []const u8, p: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, 0);
    while (it.next()) |e| if (std.mem.eql(u8, e, p)) return true;
    return false;
}

/// `p` is in `list` (ls-files -o --directory: what the first tree left out) or under a folder there.
fn covered(list: []const u8, p: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, 0);
    while (it.next()) |e| {
        if (e.len == 0) continue;
        if (std.mem.eql(u8, e, p) or (e[e.len - 1] == '/' and std.mem.startsWith(u8, p, e))) return true;
    }
    return false;
}

fn emptyDir(rel: []const u8) bool {
    var ab: [4200]u8 = undefined;
    const fd = sys.open(std.fmt.bufPrint(&ab, "{s}/{s}", .{ work, rel }) catch return false, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch return false;
    defer sys.close(fd);
    var b: [1024]u8 align(8) = undefined;
    const got = sys.check(linux.getdents64(fd, &b, b.len)) catch return false;
    var o: usize = 0;
    while (o < got) {
        const e: *align(1) linux.dirent64 = @ptrCast(&b[o]);
        const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[o + @offsetOf(linux.dirent64, "name")])), 0);
        o += e.reclen;
        if (!std.mem.eql(u8, name, ".") and !std.mem.eql(u8, name, "..")) return false;
    }
    return true;
}

fn shellRec(tn: u32) ?usize {
    var o: usize = 0;
    while (o < log.len) {
        const r = at(o);
        if (r.turn == tn and r.shell) return o;
        o = r.end;
    }
    return null;
}

/// Before a command: the turn's first records the working directory as it is, and what that
/// tree leaves out (ignored, unreadable, too big, nested repositories, empty folders): undo
/// never removes a path that was there.
pub fn shellBefore() void {
    if (shell == .unknown) shellInit();
    if (shell != .on or shellRec(turn) != null) return;
    var tb: [40]u8 = undefined;
    if (!tree(&tb)) return;
    var lo = Buf.init(256 << 20);
    defer lo.free();
    if (runGit(&.{ "ls-files", "-z", "-o", "--directory" }, null, &lo, sys.nowNs() + next_ms * std.time.ns_per_ms) != 0) return stopShell("git could not list what the snapshot leaves out");
    // an empty folder is kept as "dir": it was there, but nothing in it was
    var it = std.mem.splitScalar(u8, lo.items(), 0);
    var w: usize = 0;
    while (it.next()) |e| {
        if (e.len == 0) continue;
        const keep = if (e[e.len - 1] == '/' and emptyDir(e)) e[0 .. e.len - 1] else e;
        std.mem.copyForwards(u8, lo.items()[w..], keep);
        lo.items()[w + keep.len] = 0;
        w += keep.len + 1;
    }
    lo.truncate(w);
    const start = log.len;
    var hdr: [11]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], turn, .little);
    hdr[4] = 2;
    std.mem.writeInt(u16, hdr[5..7], 0, .little);
    std.mem.writeInt(u32, hdr[7..11], @intCast(80 + lo.len), .little);
    log.add(&hdr);
    log.add(&tb);
    log.add(&tb);
    log.add(lo.items());
    if (log.len != start + 91 + lo.len) log.truncate(start); // log full
}

/// After a command, or a write or edit in a turn that ran one: the turn's last tree.
pub fn shellAfter() void {
    if (shell != .on) return;
    const o = shellRec(turn) orelse return;
    var tb: [40]u8 = undefined;
    if (tree(&tb)) @memcpy(log.items()[o + 11 + 40 ..][0..40], &tb);
}

/// The next entry of `git diff-tree -z --name-status` output.
fn nextEntry(diff: []const u8, pos: *usize) ?struct { status: u8, path: []const u8 } {
    const a = pos.*;
    const s_end = std.mem.indexOfScalarPos(u8, diff, a, 0) orelse return null;
    const p_end = std.mem.indexOfScalarPos(u8, diff, s_end + 1, 0) orelse return null;
    pos.* = p_end + 1;
    return .{ .status = if (s_end > a) diff[a] else '?', .path = diff[s_end + 1 .. p_end] };
}

fn changed(diff: []const u8, path: []const u8) bool {
    var pos: usize = 0;
    while (nextEntry(diff, &pos)) |e| if (std.mem.eql(u8, e.path, path)) return true;
    return false;
}

/// A path the write and edit tools saved, as git names it: resolved like the tools resolve it
/// ("a//b", "x/../b", a link on the way), relative to the working directory.
fn relPath(p: []const u8, buf: []u8) []const u8 {
    var ab: [4096]u8 = undefined;
    const r = sandbox.resolve(sandbox.absolute(p, work, &ab), buf);
    if (work.len > 0 and std.mem.startsWith(u8, r, work) and r.len > work.len and r[work.len] == '/') return r[work.len + 1 ..];
    return r;
}

/// A relative path with no ".git", "..", "." or empty part.
fn plainPath(p: []const u8) bool {
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |c| if (c.len == 0 or c.len > 255 or std.mem.eql(u8, c, ".git") or std.mem.eql(u8, c, "..") or std.mem.eql(u8, c, ".")) return false;
    return true;
}

/// The folder that holds `path`, opened one part at a time from the working directory and never
/// through a link, so what follows acts in that folder even if a link is swapped in on the way
/// meanwhile. `make`: create missing folders.
fn openParent(path: []const u8, make: bool) ?i32 {
    if (!plainPath(path)) return null;
    var fd: i32 = sys.open(work, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return null;
    var it = std.mem.splitScalar(u8, path, '/');
    var part = it.next().?;
    while (it.next()) |next| {
        var cb: [256]u8 = undefined;
        const c = sys.z(&cb, part);
        const flags: linux.O = .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
        var rc = linux.openat(fd, c, flags, 0);
        if (make and linux.errno(rc) == .NOENT) {
            _ = linux.mkdirat(fd, c, 0o755);
            rc = linux.openat(fd, c, flags, 0);
        }
        sys.close(fd);
        if (linux.errno(rc) != .SUCCESS) return null;
        fd = @intCast(rc);
        part = next;
    }
    if (race_hook) |h| h();
    return fd;
}

fn leafOf(path: []const u8, buf: []u8) [:0]const u8 {
    return sys.z(buf, path[if (std.mem.lastIndexOfScalar(u8, path, '/')) |k| k + 1 else 0..]);
}

/// Write `bytes` at `path` as git mode `mode` (100644, 100755, 120000: a link), whole: a new
/// file renamed over the old. Keeps an existing file's permissions but for the executable bits.
fn putBack(path: []const u8, mode: []const u8, bytes: []const u8) bool {
    const dfd = openParent(path, true) orelse return false;
    defer sys.close(dfd);
    var lb: [256]u8 = undefined;
    const leaf = leafOf(path, &lb);
    var tb: [64]u8 = undefined;
    const tmp = std.fmt.bufPrintZ(&tb, ".awl-undo-{d}", .{linux.getpid()}) catch return false;
    _ = linux.unlinkat(dfd, tmp, 0);
    if (std.mem.eql(u8, mode, "120000")) {
        var kb: [4096]u8 = undefined;
        if (bytes.len >= kb.len or linux.errno(linux.symlinkat(sys.z(&kb, bytes), dfd, tmp)) != .SUCCESS) return false;
    } else {
        var perm: u32 = 0o644;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(dfd, leaf, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true, .TYPE = true }, &st)) == .SUCCESS and st.mode & linux.S.IFMT == linux.S.IFREG) perm = st.mode & 0o777;
        perm = if (std.mem.eql(u8, mode, "100755")) perm | (perm & 0o444) >> 2 else perm & ~@as(u32, 0o111);
        const rc = linux.openat(dfd, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
        if (linux.errno(rc) != .SUCCESS) return false;
        const fd: i32 = @intCast(rc);
        const ok = if (sys.writeAll(fd, bytes)) true else |_| false;
        _ = linux.fchmod(fd, perm);
        sys.close(fd);
        if (!ok) {
            _ = linux.unlinkat(dfd, tmp, 0);
            return false;
        }
    }
    if (linux.errno(linux.renameat(dfd, tmp, dfd, leaf)) == .SUCCESS) return true;
    _ = linux.unlinkat(dfd, tmp, 0);
    return false;
}

/// Remove `path` (a file or link) in its folder, opened as openParent does. False if it is not there.
fn removeAt(path: []const u8, dir: bool) bool {
    const dfd = openParent(path, false) orelse return false;
    defer sys.close(dfd);
    var lb: [256]u8 = undefined;
    return linux.errno(linux.unlinkat(dfd, leafOf(path, &lb), if (dir) linux.AT.REMOVEDIR else 0)) == .SUCCESS;
}

/// Put back what the turn's commands changed. Every path that differs between the turn's first
/// and last tree goes back to the first, except: one a write or edit saved before that first
/// tree (that record is older), one that changed again since the turn (someone else's: left
/// alone), and, among paths that are new in the last tree, one the first tree left out (it was
/// there: an ignored file, a nested repository). All git work happens before any file changes:
/// if git fails, nothing changes and the turn stays (null). Removed and overwritten files stay
/// in the shadow repository for `keep_days` (refs/undo/<time>-<pid>-<turn>, the turn's last tree).
fn shellUndo(first: usize, sh: usize, p: *Buf, out: *Buf) ?usize {
    const r = at(sh);
    var trees: [3][41]u8 = undefined;
    const pre = sys.z(&trees[0], r.bytes[0..40]);
    const post = sys.z(&trees[1], r.bytes[40..80]);
    const left = r.bytes[80..];
    var cb: [40]u8 = undefined;
    if (!tree(&cb)) return giveUp(sh, out);
    const now = sys.z(&trees[2], &cb);
    var c = Buf.init(256 << 20); // changed since the turn
    defer c.free();
    var ls = Buf.init(256 << 20); // the first tree: modes, objects and folders
    defer ls.free();
    const dl = sys.nowNs() + 60 * std.time.ns_per_s;
    var rb: [100]u8 = undefined;
    const ref = std.fmt.bufPrintZ(&rb, "refs/undo/{d}-{d}-{d}", .{ sys.wallSec(), linux.getpid(), r.turn }) catch return giveUp(sh, out);
    if (runGit(&.{ "diff-tree", "-r", "-z", "--no-renames", "--name-status", pre, post }, null, p, dl) != 0 or
        runGit(&.{ "diff-tree", "-r", "-z", "--no-renames", "--name-status", post, now }, null, &c, dl) != 0 or
        runGit(&.{ "ls-tree", "-r", "-t", "-z", "--full-tree", pre }, null, &ls, dl) != 0 or
        runGit(&.{ "update-ref", ref, post }, null, null, dl) != 0) return giveUp(sh, out);
    // the objects to write back, in diff order
    var want = Buf.init(64 << 20);
    defer want.free();
    var pos: usize = 0;
    while (nextEntry(p.items(), &pos)) |e| if (decide(first, sh, e.status, e.path, c.items(), left) == .restore) {
        const ent = lookup(ls.items(), e.path) orelse return giveUp(sh, out);
        want.add(ent.sha);
        want.byte('\n');
    };
    var blobs = Buf.init(4 << 30);
    defer blobs.free();
    var ib: [700]u8 = undefined;
    if (want.len > 0 and (want.full() or !writeFile(own(&ib, "in"), want.items(), false) or
        runGit(&.{ "cat-file", "--batch" }, own(&ib, "in").ptr, &blobs, dl) != 0)) return giveUp(sh, out);
    // removals first: a folder that became a file (or a link) frees its place
    var n: usize = 0;
    pos = 0;
    while (nextEntry(p.items(), &pos)) |e| switch (decide(first, sh, e.status, e.path, c.items(), left)) {
        .remove => {
            if (!removeAt(e.path, false)) {
                out.print("could not remove {s}\n", .{e.path});
                continue;
            }
            if (n < list_max) out.print("removed {s} (created by that turn)\n", .{e.path});
            n += 1;
            // and the folders that held only it, unless they were there before
            var d = e.path;
            while (std.mem.lastIndexOfScalar(u8, d, '/')) |k| {
                d = d[0..k];
                var db: [4097]u8 = undefined;
                const slash = std.fmt.bufPrint(&db, "{s}/", .{d}) catch break;
                if (isTree(ls.items(), d) or covered(left, d) or covered(left, slash) or !removeAt(d, true)) break;
            }
        },
        .changed => out.print("left alone (changed since that turn): {s}\n", .{e.path}),
        .existed => out.print("left alone (it was there before that turn, untracked): {s}\n", .{e.path}),
        .big => out.print("left alone (over 16 MB, not tracked): {s}\n", .{e.path}),
        .restore, .skip => {},
    };
    var bpos: usize = 0;
    pos = 0;
    while (nextEntry(p.items(), &pos)) |e| if (decide(first, sh, e.status, e.path, c.items(), left) == .restore) {
        const ent = lookup(ls.items(), e.path).?;
        const body = nextBlob(blobs.items(), &bpos) orelse {
            out.print("could not restore {s}\n", .{e.path});
            break;
        };
        if (putBack(e.path, ent.mode, body)) {
            if (n < list_max) out.print("restored {s}\n", .{e.path});
            n += 1;
        } else out.print("could not restore {s}\n", .{e.path});
    };
    if (n > list_max) out.print("and {d} more\n", .{n - list_max});
    return n;
}

/// git failed before any file changed: say so, and let the next /undo pass over the commands'
/// part of that turn (its trees made equal) rather than block every older turn.
fn giveUp(sh: usize, out: *Buf) ?usize {
    out.print("could not undo what commands changed in that turn ({s}); nothing was changed. /undo again to undo the rest of that turn without it\n", .{if (shell == .off) shell_why else "git failed"});
    @memcpy(log.items()[sh + 11 + 40 ..][0..40], log.items()[sh + 11 ..][0..40]);
    return null;
}

const Action = enum { restore, remove, changed, existed, big, skip };

fn decide(first: usize, sh: usize, status: u8, path: []const u8, since: []const u8, left: []const u8) Action {
    if (savedBefore(first, sh, path)) return .skip;
    if (inList(skipped.items(), path)) return .big;
    if (changed(since, path)) return .changed;
    if (status == 'A') return if (covered(left, path)) .existed else .remove;
    return .restore;
}

/// The entry for `path` in `ls-tree -r -t -z` output: "<mode> <type> <sha>\t<path>".
fn lookup(ls: []const u8, path: []const u8) ?struct { mode: []const u8, sha: []const u8 } {
    var it = std.mem.splitScalar(u8, ls, 0);
    while (it.next()) |e| {
        const tab = std.mem.indexOfScalar(u8, e, '\t') orelse continue;
        if (!std.mem.eql(u8, e[tab + 1 ..], path)) continue;
        var f = std.mem.splitScalar(u8, e[0..tab], ' ');
        const mode = f.next() orelse return null;
        const kind = f.next() orelse return null;
        const sha = f.next() orelse return null;
        if (!std.mem.eql(u8, kind, "blob")) return null;
        return .{ .mode = mode, .sha = sha };
    }
    return null;
}

fn isTree(ls: []const u8, path: []const u8) bool {
    var it = std.mem.splitScalar(u8, ls, 0);
    while (it.next()) |e| {
        const tab = std.mem.indexOfScalar(u8, e, '\t') orelse continue;
        if (std.mem.eql(u8, e[tab + 1 ..], path) and std.mem.indexOf(u8, e[0..tab], " tree ") != null) return true;
    }
    return false;
}

/// The next object of `cat-file --batch` output: "<sha> blob <size>\n<bytes>\n".
fn nextBlob(b: []const u8, pos: *usize) ?[]const u8 {
    const nl = std.mem.indexOfScalarPos(u8, b, pos.*, '\n') orelse return null;
    const head = b[pos.*..nl];
    const sp = std.mem.lastIndexOfScalar(u8, head, ' ') orelse return null;
    if (std.mem.indexOf(u8, head, " blob ") == null) return null;
    const size = std.fmt.parseInt(usize, head[sp + 1 ..], 10) catch return null;
    if (nl + 1 + size + 1 > b.len) return null;
    pos.* = nl + 1 + size + 1;
    return b[nl + 1 .. nl + 1 + size];
}

/// `path` has a write or edit record of this turn older than its first tree.
fn savedBefore(first: usize, sh: usize, path: []const u8) bool {
    var o = first;
    while (o < sh) {
        const r = at(o);
        var rb: [4096]u8 = undefined;
        if (!r.shell and std.mem.eql(u8, relPath(r.path, &rb), path)) return true;
        o = r.end;
    }
    return false;
}

const t = std.testing;

fn fakeWrite(path: []const u8, parts: []const []const u8, _: *Buf) bool {
    const fd = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644) catch return false;
    defer sys.close(fd);
    for (parts) |p| sys.writeAll(fd, p) catch return false;
    return true;
}

test "undo restores the newest turn, then the one before" {
    log.reset(); // other tests' edits were saved too
    var pb: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&pb, "/tmp/awl-undo-{d}", .{linux.getpid()});
    var zb: [80]u8 = undefined;
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, dir), 0o755);
    var ab: [96]u8 = undefined;
    const a = try std.fmt.bufPrint(&ab, "{s}/a.txt", .{dir});
    var nb: [96]u8 = undefined;
    const new = try std.fmt.bufPrint(&nb, "{s}/new.txt", .{dir});
    var tmp = Buf.init(4096);
    defer tmp.free();
    _ = fakeWrite(a, &.{"one\n"}, &tmp);

    newTurn(); // turn 1: a.txt one -> two
    try t.expect(snapshot(a));
    _ = fakeWrite(a, &.{"two\n"}, &tmp);
    newTurn(); // turn 2: a.txt two -> three (saved once), new.txt created
    try t.expect(snapshot(a));
    _ = fakeWrite(a, &.{"three\n"}, &tmp);
    try t.expect(snapshot(a));
    _ = fakeWrite(a, &.{"four\n"}, &tmp);
    try t.expect(snapshot(new));
    _ = fakeWrite(new, &.{"x"}, &tmp);

    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("two\n", try sys.readFile(a, &rb));
    try t.expectError(error.NotFound, sys.readFile(new, &rb));
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectEqualStrings("one\n", try sys.readFile(a, &rb));
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, a), 0);
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, dir), linux.AT.REMOVEDIR);
}

test "skipDir: /, the home folder and a folder holding awl's state are not tracked" {
    try t.expect(skipDir("/", "/home/u", "/s") != null);
    try t.expect(skipDir("/home/u", "/home/u/", "/s") != null);
    try t.expect(skipDir("/home", "/home/u", "/home/u/.local/state/awl/sessions") != null);
    try t.expect(skipDir("/home/u/p", "/home/u", "/home/u/.local/state/awl/sessions") == null);
    try t.expect(skipDir("/home/u/pp", "/home/u", "/home/u/p") == null);
}

test "diff-tree and cat-file output, covered, excludeLine and plainPath" {
    const d = "M\x00a.txt\x00A\x00sub/new\x00D\x00gone\x00";
    var pos: usize = 0;
    const e1 = nextEntry(d, &pos).?;
    try t.expectEqual(@as(u8, 'M'), e1.status);
    try t.expectEqualStrings("a.txt", e1.path);
    try t.expectEqualStrings("sub/new", nextEntry(d, &pos).?.path);
    try t.expectEqual(@as(u8, 'D'), nextEntry(d, &pos).?.status);
    try t.expect(nextEntry(d, &pos) == null);
    try t.expect(changed(d, "gone") and !changed(d, "sub"));
    var bp: usize = 0;
    const b = "aa blob 3\nx\ny\nbb blob 0\n\n";
    try t.expectEqualStrings("x\ny", nextBlob(b, &bp).?);
    try t.expectEqualStrings("", nextBlob(b, &bp).?);
    try t.expect(nextBlob(b, &bp) == null);
    try t.expect(covered("ign/\x00.env\x00", "ign/a/b") and covered("ign/\x00.env\x00", ".env") and !covered("ign/\x00.env\x00", "ignx") and !covered("ign/\x00", "ign"));
    var ex = Buf.init(4096);
    defer ex.free();
    try t.expect(excludeLine(&ex, "a b/*[x]?\\") and !excludeLine(&ex, "a\nb"));
    try t.expectEqualStrings("/a\\ b/\\*\\[x]\\?\\\\\n", ex.items());
    try t.expect(plainPath("a/b.txt"));
    try t.expect(!plainPath(".git/index") and !plainPath("sub/.git/HEAD") and !plainPath("a/../b") and !plainPath("a//b"));
}

/// A fresh working directory /tmp/awl-undo-<pid>-<name> (and its state next to it) with tracking set up.
const Fix = struct {
    b: [96]u8 = undefined,
    d: []const u8 = "",
    fn init(f: *Fix, name: []const u8) !void {
        f.d = try std.fmt.bufPrint(&f.b, "/tmp/awl-undo-{d}-{s}", .{ linux.getpid(), name });
        var cb: [400]u8 = undefined;
        shTest(try std.fmt.bufPrintZ(&cb, "rm -rf {s} {s}.state; mkdir -p {s}", .{ f.d, f.d, f.d }));
        @memcpy(work_b[0..f.d.len], f.d);
        work_b[f.d.len] = 0;
        work = work_b[0..f.d.len :0];
        git = sys.systemTool("git", &git_b) orelse return error.SkipZigTest;
        log.reset();
        skipped.reset();
        skipped_said = 0;
        first_snap = true;
        shell = .unknown;
        if (lock_fd >= 0) sys.close(lock_fd);
        lock_fd = -1;
        var sb: [128]u8 = undefined;
        setup(try std.fmt.bufPrint(&sb, "{s}.state", .{f.d}));
        try t.expectEqual(.on, shell);
    }
    fn sh(f: *Fix, cmd: []const u8) void {
        var cb: [2000]u8 = undefined;
        shTest(std.fmt.bufPrintZ(&cb, "cd {s} && {s}", .{ f.d, cmd }) catch unreachable);
    }
    fn read(f: *Fix, name: []const u8, buf: []u8) ![]const u8 {
        var pb: [200]u8 = undefined;
        return sys.readFile(try std.fmt.bufPrint(&pb, "{s}/{s}", .{ f.d, name }), buf);
    }
    fn has(f: *Fix, name: []const u8) bool {
        var pb: [200]u8 = undefined;
        return sys.exists(std.fmt.bufPrint(&pb, "{s}/{s}", .{ f.d, name }) catch unreachable);
    }
    fn path(f: *Fix, name: []const u8, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ f.d, name }) catch unreachable;
    }
    fn deinit(f: *Fix) void {
        shell = .unknown;
        race_hook = null;
        var cb: [400]u8 = undefined;
        f.sh(std.fmt.bufPrint(&cb, "chmod -R u+rwx . ; rm -rf {s} {s}.state", .{ f.d, f.d }) catch unreachable);
    }
    /// One turn: `cmd` as the turn's command, then /undo; its output.
    fn turnUndo(f: *Fix, cmd: []const u8, out: *Buf) usize {
        newTurn();
        shellBefore();
        f.sh(cmd);
        shellAfter();
        return undo(&fakeWrite, out);
    }
};

test "a turn's commands: undo restores an edited and a deleted file, removes a created one and its folder, once with an edit" {
    var f = Fix{};
    try f.init("basic");
    defer f.deinit();
    f.sh("printf 'one\\n' >edit.txt; printf 'keep me\\n' >del.txt; printf 'first\\n' >both.txt; printf 'x\\n' >x.sh; chmod +x x.sh; ln -s edit.txt link");
    var tmp = Buf.init(4096);
    defer tmp.free();
    var pb: [200]u8 = undefined;
    newTurn();
    try t.expect(snapshot(f.path("both.txt", &pb))); // an edit first: its saved bytes are the oldest
    _ = fakeWrite(f.path("both.txt", &pb), &.{"edited\n"}, &tmp);
    shellBefore();
    f.sh("printf 'two\\n' >edit.txt; printf 'by a command\\n' >both.txt; rm del.txt link; chmod -x x.sh; mkdir -p n/m; echo new >n/m/new.txt");
    shellAfter();
    try t.expect(shell == .on and newest() == turn);
    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 6), undo(&fakeWrite, &out));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, out.items(), "both.txt"));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("one\n", try f.read("edit.txt", &rb));
    try t.expectEqualStrings("keep me\n", try f.read("del.txt", &rb));
    try t.expectEqualStrings("first\n", try f.read("both.txt", &rb));
    var st: linux.Statx = undefined;
    _ = linux.statx(linux.AT.FDCWD, sys.z(&rb, f.path("x.sh", &pb)), 0, .{ .MODE = true }, &st);
    try t.expect(st.mode & 0o100 != 0);
    var lb: [64]u8 = undefined;
    const n = linux.readlink(sys.z(&rb, f.path("link", &pb)), &lb, lb.len);
    try t.expectEqualStrings("edit.txt", lb[0..n]);
    try t.expect(!f.has("n")); // its folder too
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    // a turn whose commands changed nothing leaves nothing to undo
    newTurn();
    shellBefore();
    shellAfter();
    try t.expectEqual(@as(u32, 0), newest());
}

test "1: git never runs in a nested repository, even with a gitlink left in the index" {
    var f = Fix{};
    try f.init("nested");
    defer f.deinit();
    var cb: [600]u8 = undefined;
    f.sh(try std.fmt.bufPrint(&cb, "mkdir sub && cd sub && git init -q && echo x >x && git add x && git -c user.name=t -c user.email=t@t commit -qm m && git config core.fsmonitor 'touch {s}/ran; false'", .{f.d}));
    var tb: [40]u8 = undefined;
    try t.expect(tree(&tb));
    f.sh("echo changed >sub/x");
    try t.expect(tree(&tb)); // excluded before add: never in the index
    try t.expect(!f.has("ran"));
    // one there anyway (a list cut short, a session killed between add and the cleanup): git fails, runs nothing
    var hb: [64]u8 = undefined;
    const head = try f.read("sub/.git/refs/heads/master", &hb);
    const info = try std.fmt.bufPrintZ(&cb, "160000,{s},sub", .{std.mem.trimEnd(u8, head, "\n")});
    try t.expectEqual(@as(?u8, 0), runGit(&.{ "update-index", "--add", "--cacheinfo", info }, null, null, sys.nowNs() + std.time.ns_per_s));
    f.sh("echo again >sub/x");
    try t.expect(!tree(&tb) and shell == .off);
    try t.expect(!f.has("ran"));
    var ib: [700]u8 = undefined;
    try t.expect(!sys.exists(own(&ib, "index"))); // dropped, not reused
}

test "2: undo never removes what was there before the turn but outside its first tree" {
    var f = Fix{};
    try f.init("existed");
    defer f.deinit();
    f.sh("printf '.env\\nnode_modules/\\n' >.gitignore; echo SECRET >.env; mkdir node_modules keep; echo lib >node_modules/x.js; echo locked >locked.txt; chmod 000 locked.txt;" ++
        "mkdir vend && cd vend && git init -q && echo v >v.txt && git add v.txt && git -c user.name=t -c user.email=t@t commit -qm m");
    var out = Buf.init(8192);
    defer out.free();
    _ = f.turnUndo("echo '*.o' >.gitignore; chmod 644 locked.txt; rm -rf vend/.git; echo new >keep/new.txt", &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("SECRET\n", try f.read(".env", &rb));
    try t.expectEqualStrings("lib\n", try f.read("node_modules/x.js", &rb));
    try t.expectEqualStrings("locked\n", try f.read("locked.txt", &rb));
    try t.expectEqualStrings("v\n", try f.read("vend/v.txt", &rb));
    try t.expectEqualStrings(".env\nnode_modules/\n", try f.read(".gitignore", &rb));
    try t.expect(!f.has("keep/new.txt") and f.has("keep")); // an empty folder that was there stays
    try t.expect(std.mem.indexOf(u8, out.items(), "left alone (it was there before that turn, untracked): .env") != null);
}

test "3: bytes come back as they were, whatever .gitattributes says" {
    var f = Fix{};
    try f.init("crlf");
    defer f.deinit();
    f.sh("printf '* text=auto eol=lf ident\\n' >.gitattributes; printf 'line1\\r\\nline2 $Id$\\r\\n' >crlf.txt");
    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 1), f.turnUndo("printf 'line1\\r\\nline2\\r\\nline3\\r\\n' >crlf.txt", &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("line1\r\nline2 $Id$\r\n", try f.read("crlf.txt", &rb));
}

test "4: a file changed again after the turn is left alone" {
    var f = Fix{};
    try f.init("since");
    defer f.deinit();
    f.sh("echo one >a.txt; echo one >b.txt");
    newTurn();
    shellBefore();
    f.sh("echo two >a.txt; echo two >b.txt; echo new >c.txt");
    shellAfter();
    f.sh("echo mine >a.txt; echo mine >c.txt"); // the user's editor, another session, a job
    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("mine\n", try f.read("a.txt", &rb));
    try t.expectEqualStrings("one\n", try f.read("b.txt", &rb));
    try t.expectEqualStrings("mine\n", try f.read("c.txt", &rb));
    try t.expect(std.mem.indexOf(u8, out.items(), "left alone (changed since that turn): a.txt") != null);
}

var race_dir: []const u8 = "";
fn swapForLink() void { // a folder on the way becomes a link to elsewhere
    var cb: [400]u8 = undefined;
    shTest(std.fmt.bufPrintZ(&cb, "cd {s} && mv n n.old && ln -s {s}.out n", .{ race_dir, race_dir }) catch unreachable);
    race_hook = null;
}

test "5: a folder swapped for a link while undo works does not move a removal outside" {
    var f = Fix{};
    try f.init("race");
    defer f.deinit();
    var cb: [400]u8 = undefined;
    shTest(try std.fmt.bufPrintZ(&cb, "rm -rf {s}.out; mkdir -p {s}.out; echo outside >{s}.out/new.txt", .{ f.d, f.d, f.d }));
    defer shTest(std.fmt.bufPrintZ(&cb, "rm -rf {s}.out", .{f.d}) catch unreachable);
    newTurn();
    shellBefore();
    f.sh("mkdir n; echo new >n/new.txt");
    shellAfter();
    race_dir = f.d;
    race_hook = &swapForLink;
    var out = Buf.init(4096);
    defer out.free();
    _ = undo(&fakeWrite, &out);
    var pb: [200]u8 = undefined;
    try t.expect(sys.exists(try std.fmt.bufPrint(&pb, "{s}.out/new.txt", .{f.d})));
    try t.expect(!f.has("n.old/new.txt")); // removed where it was
}

test "6: an edit's path spelled another way is the same file" {
    var f = Fix{};
    try f.init("spell");
    defer f.deinit();
    f.sh("mkdir src; echo first >src/a.txt");
    var tmp = Buf.init(4096);
    defer tmp.free();
    var pb: [200]u8 = undefined;
    newTurn();
    shellBefore();
    f.sh("echo by-command >src/a.txt");
    shellAfter();
    const odd = try std.fmt.bufPrint(&pb, "{s}/src//../src/a.txt", .{f.d});
    try t.expect(snapshot(odd)); // saved after the first tree: that tree is older
    _ = fakeWrite(odd, &.{"edited\n"}, &tmp);
    shellAfter(); // the tools move the last tree after a write or edit
    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("first\n", try f.read("src/a.txt", &rb));
}

test "7: when git fails nothing changes and the turn stays; a killed git leaves other sessions' locks" {
    var f = Fix{};
    try f.init("fail");
    defer f.deinit();
    f.sh("echo one >a.txt");
    newTurn();
    shellBefore();
    f.sh("echo two >a.txt; echo new >b.txt");
    shellAfter();
    const saved = git;
    git = "/nonexistent/git";
    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    git = saved;
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("two\n", try f.read("a.txt", &rb));
    try t.expect(f.has("b.txt"));
    try t.expect(std.mem.indexOf(u8, out.items(), "nothing was changed") != null);
    try t.expect(log.len > 0); // the turn is still there
    var lb: [700]u8 = undefined;
    try t.expect(writeFile(inShadow(&lb, "index.lock"), "", false));
    try t.expect(runGit(&.{"write-tree"}, null, null, 0) == null); // killed at once
    try t.expect(sys.exists(inShadow(&lb, "index.lock")));
}

fn shTest(cmd: [*:0]const u8) void {
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd };
    const pid = linux.fork();
    if (pid == 0) {
        const env_ = [_:null]?[*:0]const u8{ "PATH=/usr/bin:/bin", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1" };
        _ = linux.execve("/bin/sh", &argv, &env_);
        linux.exit_group(127);
    }
    var status: u32 = 0;
    _ = linux.wait4(@intCast(pid), &status, 0, null);
}
