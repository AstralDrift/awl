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
    while (from > 0 and log.len > 0 and newest() >= from) n += undo(write, out);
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
/// number of files restored or removed (0: nothing to undo).
pub fn undo(write: *const fn ([]const u8, []const []const u8, *Buf) bool, out: *Buf) usize {
    if (shell == .off and !shell_said) {
        out.print("(changes made by commands are not tracked in this session: {s})\n", .{shell_why});
        shell_said = true;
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
    var diff = Buf.init(64 << 20);
    defer diff.free();
    if (sh) |so| {
        const r = at(so);
        var ab: [41]u8 = undefined;
        var bb: [41]u8 = undefined;
        const a = sys.z(&ab, r.bytes[0..40]);
        const b = sys.z(&bb, r.bytes[40..80]);
        if (runGit(&.{ "diff-tree", "-r", "-z", "--no-renames", "--name-status", a, b }, null, &diff, sys.nowNs() + 60 * std.time.ns_per_s) != 0) {
            out.print("could not list what commands changed in that turn\n", .{});
            diff.reset();
        }
    }
    var n: usize = 0;
    var tmp = Buf.init(4096);
    defer tmp.free();
    off = first.?;
    while (off < log.len) {
        const r = at(off);
        defer off = r.end;
        if (r.turn != last) continue; // a later turn's trees, with nothing between them
        if (r.shell) {
            if (sh == off) n += shellUndo(first.?, off, diff.items(), out);
            continue;
        }
        // saved after the turn's first tree: that tree is older, and puts the file back
        if (sh != null and off > sh.? and changed(diff.items(), relPath(r.path))) continue;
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

/// Time limits for one snapshot (git add -A, then write-tree). The first in a folder copies every
/// file into the shadow repository: 1.8-3.2 s for 22k files / 500 MB, 0.9 s for 9.6k files; the
/// session's first gets more time for it. Later ones look only at what changed (10-20 ms there)
/// and run before and after every command, so they must stay short. Over the limit the session
/// stops tracking commands: a tree that slow is too big to snapshot around every command.
const first_ms = 5000;
const next_ms = 2000;
const list_max = 100; // paths listed per turn; the rest are counted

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
var gd_b: [620]u8 = undefined;
var wt_b: [4120]u8 = undefined;
var home_b: [4120]u8 = undefined;
var xdg_b: [4120]u8 = undefined;
var env: [8:null]?[*:0]const u8 = @splat(null);

fn stopShell(why: []const u8) void {
    shell = .off;
    shell_why = why;
}

/// Why a working directory is not tracked (null: it is).
fn skipDir(cwd: []const u8, home: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, cwd, "/")) return "the working directory is /";
    if (home.len > 0 and std.mem.eql(u8, std.mem.trimEnd(u8, cwd, "/"), std.mem.trimEnd(u8, home, "/"))) return "the working directory is your home folder";
    return null;
}

fn shellInit() void {
    stopShell("git is not installed");
    git = sys.systemTool("git", &git_b) orelse return;
    if (linux.errno(linux.getcwd(&work_b, work_b.len)) != .SUCCESS) return stopShell("the working directory is unknown");
    work = std.mem.span(@as([*:0]const u8, @ptrCast(&work_b)));
    if (skipDir(work, sys.getenv("HOME") orelse "")) |why| return stopShell(why);
    var sb: [400]u8 = undefined;
    setup(session.dirPath(&sb) orelse return stopShell("no HOME or XDG_STATE_HOME"));
}

/// The shadow repository for `work` under `state` (awl's session folder, which commands cannot
/// see: the sandbox hides it, so nothing they do reaches git's config or hooks there).
fn setup(state: []const u8) void {
    stopShell("its shadow repository could not be made");
    shadow = std.fmt.bufPrint(&dir_b, "{s}/undo/{x:0>16}", .{ state, std.hash.Wyhash.hash(0, work) }) catch return;
    env = @splat(null);
    var n: usize = 0;
    for ([_]?[]const u8{ "GIT_DIR=", "GIT_WORK_TREE=", "HOME=", "XDG_CONFIG_HOME=" }, [_][]u8{ &gd_b, &wt_b, &home_b, &xdg_b }, [_]?[]const u8{ shadow, work, sys.getenv("HOME"), sys.getenv("XDG_CONFIG_HOME") }) |k, b, v| {
        // HOME and XDG_CONFIG_HOME: git's default excludes file (~/.config/git/ignore)
        env[n] = (std.fmt.bufPrintZ(b, "{s}{s}", .{ k.?, v orelse continue }) catch return).ptr;
        n += 1;
    }
    // the user's and the system's git config stay out: no filters, hooks or fsmonitor of theirs
    env[n] = "GIT_CONFIG_NOSYSTEM=1";
    env[n + 1] = "GIT_CONFIG_GLOBAL=/dev/null";
    env[n + 2] = "LC_ALL=C";
    session.mkdirs(shadow);
    var pb: [640]u8 = undefined;
    if (!sys.exists(std.fmt.bufPrint(&pb, "{s}/HEAD", .{shadow}) catch return)) {
        if (runGit(&.{ "init", "-q", "--template=" }, null, null, sys.nowNs() + first_ms * std.time.ns_per_ms) != 0) return;
    } else {
        // left by an awl that died while git ran (each snapshot takes it for milliseconds)
        const lock = sys.z(&pb, std.fmt.bufPrint(&pb, "{s}/index.lock", .{shadow}) catch return);
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, lock, 0, .{ .MTIME = true }, &st)) == .SUCCESS and sys.wallSec() - st.mtime.sec > 60) _ = linux.unlink(lock);
    }
    shell = .on;
}

/// Run git on the shadow repository, in the working directory, outside the sandbox; its stdout
/// into `out` (if given). The exit code, or null if it could not run or was still running at
/// `deadline` (then killed). Its stdin is the file `in`, if given.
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
    var timed_out = false;
    var chunk: [65536]u8 = undefined;
    while (true) {
        const now = sys.nowNs();
        if (now >= deadline) {
            timed_out = true;
            break;
        }
        var fds = [1]linux.pollfd{.{ .fd = p[0], .events = linux.POLL.IN, .revents = 0 }};
        const ready = sys.check(linux.poll(&fds, 1, @intCast((deadline - now) / std.time.ns_per_ms + 1))) catch |e| {
            if (e == error.Interrupted) continue;
            timed_out = true;
            break;
        };
        if (ready == 0) continue;
        const k = sys.read(p[0], &chunk) catch 0;
        if (k == 0) break;
        if (out) |o| o.add(chunk[0..k]);
    }
    if (timed_out) _ = linux.kill(pid, .KILL);
    var status: u32 = 0;
    while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    if (timed_out) { // git leaves its lock when killed; nothing else of ours holds it now
        var lb: [640]u8 = undefined;
        _ = linux.unlink(sys.z(&lb, std.fmt.bufPrint(&lb, "{s}/index.lock", .{shadow}) catch return null));
        return null;
    }
    return if (linux.W.IFEXITED(status)) linux.W.EXITSTATUS(status) else null;
}

/// The working directory as a tree (its 40 hex digits). On failure or over the time limit,
/// the session stops tracking commands.
fn tree(tb: *[40]u8) bool {
    const deadline = sys.nowNs() + @as(u64, if (first_snap) first_ms else next_ms) * std.time.ns_per_ms;
    first_snap = false;
    var o = Buf.init(4096);
    defer o.free();
    // exit 1: a file it could not read (no permission, a nested repository without a commit) is left out
    const add = runGit(&.{ "add", "-A", "--ignore-errors" }, null, null, deadline);
    if (add != null and add.? <= 1 and dropNested(deadline) and runGit(&.{"write-tree"}, null, &o, deadline) == 0) {
        const h = std.mem.trimEnd(u8, o.items(), "\n");
        if (h.len == 40) {
            @memcpy(tb, h);
            return true;
        }
    }
    stopShell(if (sys.nowNs() >= deadline) "a snapshot of the working directory took too long (it is too big)" else "git could not snapshot the working directory");
    return false;
}

/// Take nested repositories (gitlinks) out of the index again. With one in the index, the next
/// add runs `git status` in it, with that repository's config: its fsmonitor or a filter would
/// run outside the sandbox. Not in the index, add only reads its HEAD.
fn dropNested(deadline: u64) bool {
    var o = Buf.init(64 << 20);
    defer o.free();
    if (runGit(&.{ "ls-files", "-s", "-z" }, null, &o, deadline) != 0) return false;
    var list = Buf.init(1 << 20);
    defer list.free();
    var it = std.mem.splitScalar(u8, o.items(), 0);
    while (it.next()) |e| { // "160000 <hash> 0\t<path>"
        const tab = std.mem.indexOfScalar(u8, e, '\t') orelse continue;
        if (!std.mem.startsWith(u8, e, "160000 ")) continue;
        list.add(e[tab + 1 ..]);
        list.byte(0);
    }
    if (list.len == 0) return true;
    var fb: [640]u8 = undefined;
    const f = sys.z(&fb, std.fmt.bufPrint(&fb, "{s}/nested-{d}", .{ shadow, linux.getpid() }) catch return false);
    defer _ = linux.unlink(f);
    const fd = sys.open(f, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600) catch return false;
    const ok = if (sys.writeAll(fd, list.items())) true else |_| false;
    sys.close(fd);
    return ok and runGit(&.{ "update-index", "-z", "--force-remove", "--stdin" }, f.ptr, null, deadline) == 0;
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

/// Before a command: the turn's first records the working directory as it is.
pub fn shellBefore() void {
    if (shell == .unknown) shellInit();
    if (shell != .on or shellRec(turn) != null) return;
    var tb: [40]u8 = undefined;
    if (!tree(&tb)) return;
    const start = log.len;
    var hdr: [11]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], turn, .little);
    hdr[4] = 2;
    std.mem.writeInt(u16, hdr[5..7], 0, .little);
    std.mem.writeInt(u32, hdr[7..11], 80, .little);
    log.add(&hdr);
    log.add(&tb);
    log.add(&tb);
    if (log.len != start + 91) log.truncate(start); // log full
}

/// After a command: the turn's last tree.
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

/// A path the write and edit tools saved, as git names it: relative to the working directory.
fn relPath(p: []const u8) []const u8 {
    var r = p;
    if (work.len > 0 and std.mem.startsWith(u8, r, work) and r.len > work.len and r[work.len] == '/') r = r[work.len + 1 ..];
    while (std.mem.startsWith(u8, r, "./")) r = r[2..];
    return r;
}

/// A relative path with no ".git", "..", "." or empty part.
fn plainPath(p: []const u8) bool {
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |c| if (c.len == 0 or std.mem.eql(u8, c, ".git") or std.mem.eql(u8, c, "..") or std.mem.eql(u8, c, ".")) return false;
    return true;
}

/// Remove a file the turn's commands created, and the folders that held only it. Never
/// through a link: a folder on the way that is now a link (anywhere) is left alone.
fn remove(path: []const u8, out: *Buf, show: bool) bool {
    var pb: [4096]u8 = undefined;
    const abs = std.fmt.bufPrintZ(&pb, "{s}/{s}", .{ work, path }) catch return false;
    var ok = plainPath(path);
    var i = work.len + 1;
    while (ok) {
        const k = std.mem.indexOfScalarPos(u8, abs, i, '/') orelse break;
        pb[k] = 0;
        var st: linux.Statx = undefined;
        ok = linux.errno(linux.statx(linux.AT.FDCWD, @ptrCast(abs.ptr), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) != .SUCCESS or st.mode & linux.S.IFMT != linux.S.IFLNK;
        pb[k] = '/';
        i = k + 1;
    }
    const e = if (ok) linux.errno(linux.unlinkat(linux.AT.FDCWD, abs, 0)) else .PERM;
    if (e != .SUCCESS and e != .NOENT) {
        out.print("could not remove {s}\n", .{path});
        return false;
    }
    if (show and e == .SUCCESS) out.print("removed {s} (created by that turn)\n", .{path});
    if (show and e != .SUCCESS) out.print("{s} (created by that turn) was already gone\n", .{path});
    var end = abs.len;
    while (std.mem.lastIndexOfScalar(u8, abs[0..end], '/')) |k| {
        if (k <= work.len) break;
        pb[k] = 0;
        const rc = linux.unlinkat(linux.AT.FDCWD, @ptrCast(abs.ptr), linux.AT.REMOVEDIR);
        if (linux.errno(rc) != .SUCCESS) break; // not empty: it held more than this
        end = k;
    }
    return true;
}

/// Put back what the turn's commands changed: every path that differs between its first and
/// last tree, except those a write or edit saved before that first tree (they are older).
fn shellUndo(first: usize, sh: usize, diff: []const u8, out: *Buf) usize {
    var n: usize = 0;
    var list = Buf.init(64 << 20); // the paths to restore, NUL-separated
    defer list.free();
    var pos: usize = 0;
    // created by the turn first: a folder that became a file (or a link) frees its place
    while (nextEntry(diff, &pos)) |e| {
        if (savedBefore(first, sh, e.path)) continue;
        if (e.status != 'A') {
            list.add(e.path);
            list.byte(0);
        } else if (remove(e.path, out, n < list_max)) n += 1;
    }
    if (list.len > 0) {
        var fb: [640]u8 = undefined;
        const f = std.fmt.bufPrint(&fb, "{s}/restore-{d}", .{ shadow, linux.getpid() }) catch return n;
        defer _ = linux.unlink(sys.z(&fb, f));
        var ok = false;
        if (sys.open(f, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600)) |fd| {
            ok = if (sys.writeAll(fd, list.items())) true else |_| false;
            sys.close(fd);
        } else |_| {}
        var sb: [64]u8 = undefined;
        var ab: [680]u8 = undefined;
        const src = std.fmt.bufPrintZ(&sb, "--source={s}", .{at(sh).bytes[0..40]}) catch return n;
        const arg = std.fmt.bufPrintZ(&ab, "--pathspec-from-file={s}", .{f}) catch return n;
        // git writes each file whole, with its mode, and replaces a link on the way rather than follow it
        ok = ok and runGit(&.{ "--literal-pathspecs", "restore", "-q", src, "--worktree", "--overlay", arg, "--pathspec-file-nul" }, null, null, sys.nowNs() + 60 * std.time.ns_per_s) == 0;
        var it = std.mem.splitScalar(u8, list.items()[0 .. list.len - 1], 0);
        while (it.next()) |p| {
            if (ok) {
                if (n < list_max) out.print("restored {s}\n", .{p});
                n += 1;
            } else out.print("could not restore {s}\n", .{p});
        }
    }
    if (n > list_max) out.print("and {d} more\n", .{n - list_max});
    return n;
}

/// `path` has a write or edit record of this turn older than its first tree.
fn savedBefore(first: usize, sh: usize, path: []const u8) bool {
    var o = first;
    while (o < sh) {
        const r = at(o);
        if (!r.shell and std.mem.eql(u8, relPath(r.path), path)) return true;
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

test "skipDir: / and the home folder are not tracked" {
    try t.expect(skipDir("/", "/home/u") != null);
    try t.expect(skipDir("/home/u", "/home/u/") != null);
    try t.expect(skipDir("/home/u/p", "/home/u") == null);
    try t.expect(skipDir("/srv/p", "") == null);
}

test "diff-tree -z entries, relPath and plainPath" {
    const d = "M\x00a.txt\x00A\x00sub/new\x00D\x00gone\x00";
    var pos: usize = 0;
    const e1 = nextEntry(d, &pos).?;
    try t.expectEqual(@as(u8, 'M'), e1.status);
    try t.expectEqualStrings("a.txt", e1.path);
    try t.expectEqualStrings("sub/new", nextEntry(d, &pos).?.path);
    try t.expectEqual(@as(u8, 'D'), nextEntry(d, &pos).?.status);
    try t.expect(nextEntry(d, &pos) == null);
    try t.expect(changed(d, "gone") and !changed(d, "sub"));
    const saved = work;
    defer work = saved;
    work = "/w/p";
    try t.expectEqualStrings("x/y", relPath("/w/p/x/y"));
    try t.expectEqualStrings("x", relPath("././x"));
    try t.expectEqualStrings("/w/px", relPath("/w/px"));
    try t.expect(plainPath("a/b.txt"));
    try t.expect(!plainPath(".git/index") and !plainPath("sub/.git/HEAD") and !plainPath("a/../b") and !plainPath("a//b"));
}

test "a turn's commands: undo restores an edited and a deleted file, removes a created one, once with an edit" {
    var gb: [64]u8 = undefined;
    if (sys.systemTool("git", &gb) == null) return error.SkipZigTest;
    log.reset();
    var tmp = Buf.init(4096);
    defer tmp.free();
    var db: [64]u8 = undefined;
    const d = try std.fmt.bufPrint(&db, "/tmp/awl-undo-sh-{d}", .{linux.getpid()});
    var zb: [128]u8 = undefined;
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, d), 0o755);
    var pb: [128]u8 = undefined;
    const p = struct {
        fn f(b: []u8, dd: []const u8, name: []const u8) []const u8 {
            return std.fmt.bufPrint(b, "{s}/{s}", .{ dd, name }) catch unreachable;
        }
    }.f;
    _ = fakeWrite(p(&pb, d, "edit.txt"), &.{"one\n"}, &tmp);
    _ = fakeWrite(p(&pb, d, "del.txt"), &.{"keep me\n"}, &tmp);
    _ = fakeWrite(p(&pb, d, "both.txt"), &.{"first\n"}, &tmp);
    @memcpy(work_b[0..d.len], d);
    work_b[d.len] = 0;
    work = work_b[0..d.len :0];
    git = sys.systemTool("git", &git_b).?;
    var sb: [128]u8 = undefined;
    setup(p(&sb, d, "state"));
    defer shell = .unknown;
    try t.expectEqual(.on, shell);
    var st: [128]u8 = undefined;
    _ = fakeWrite(p(&st, d, ".gitignore"), &.{"state/\n"}, &tmp); // the test's own shadow repository
    // a nested repository whose fsmonitor would run if git looked into it
    var cb: [600]u8 = undefined;
    shTest(try std.fmt.bufPrintZ(&cb, "cd {s} && mkdir sub && cd sub && git init -q && echo x >x && git add x && git -c user.name=t -c user.email=t@t commit -qm m && git config core.fsmonitor 'touch {s}/ran; false'", .{ d, d }));

    newTurn();
    try t.expect(snapshot(p(&pb, d, "both.txt"))); // an edit first: its saved bytes are the oldest
    _ = fakeWrite(p(&pb, d, "both.txt"), &.{"edited\n"}, &tmp);
    shellBefore();
    _ = fakeWrite(p(&pb, d, "edit.txt"), &.{"two\n"}, &tmp);
    _ = fakeWrite(p(&pb, d, "both.txt"), &.{"by a command\n"}, &tmp);
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, p(&pb, d, "del.txt")), 0);
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, p(&pb, d, "n")), 0o755);
    _ = fakeWrite(p(&pb, d, "n/new.txt"), &.{"new\n"}, &tmp);
    _ = fakeWrite(p(&pb, d, "sub/x"), &.{"changed in the nested repository\n"}, &tmp);
    shellAfter();
    shellAfter();
    try t.expect(shell == .on and newest() == turn);
    try t.expect(!sys.exists(p(&pb, d, "ran"))); // git never ran the nested repository's config

    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 4), undo(&fakeWrite, &out));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, out.items(), "both.txt"));
    try t.expect(std.mem.indexOf(u8, out.items(), "removed n/new.txt (created by that turn)") != null);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("one\n", try sys.readFile(p(&pb, d, "edit.txt"), &rb));
    try t.expectEqualStrings("keep me\n", try sys.readFile(p(&pb, d, "del.txt"), &rb));
    try t.expectEqualStrings("first\n", try sys.readFile(p(&pb, d, "both.txt"), &rb));
    try t.expect(!sys.exists(p(&pb, d, "n"))); // its folder too
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));

    // a turn whose commands changed nothing leaves nothing to undo
    newTurn();
    shellBefore();
    shellAfter();
    try t.expectEqual(@as(u32, 0), newest());
    shTest(try std.fmt.bufPrintZ(&cb, "rm -rf {s}", .{d}));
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
