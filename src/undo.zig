//! /undo: before a turn first changes a file (write, edit), its bytes are saved once;
//! undo puts the newest turn's files back and removes the files that turn created.
//! Shell commands: before a turn's first command, and after each, the working directory is
//! recorded as a tree in a git repository of awl's own (<sessions>/undo/<hash of the path>: its
//! own GIT_DIR, the working directory as work tree, so the project's .git is never read or written;
//! .gitignore is honoured). Undo puts every path that differs between the turn's first and last
//! tree back as it was in the first. Not tracked: without git, in $HOME or /, after a snapshot over
//! its time limit (the session goes on without; /undo says so once), a background job's changes
//! after the turn's last command, files in a nested repository (see dropNested), and outside the
//! TUI (-p, background agents, subagents). AWL_CHANGES=on also snapshots around a command (under
//! -p too) and appends the paths that changed; /undo still tracks commands only in the TUI.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const session = @import("session.zig");
const sandbox = @import("sandbox.zig");
const Buf = @import("buf.zig").Buf;

pub const Was = struct { file: u32, folders: u32 };
pub const Write = *const fn (path: []const u8, parts: []const []const u8, was: ?Was, out: *Buf) bool;

const max_file = 16 << 20; // larger files are not saved (and say so)

// Records, newest last: turn u32, kind u8, path_len u16, len u32, path, bytes. kind 0: the file
// did not exist, 1: its bytes, 2: the turn's shell trees (no path; bytes: first tree, last tree).
var log = Buf.init(512 << 20);
var turn: u32 = 0;

fn asText(path: []const u8) []const u8 {
    return @import("fit.zig").row(path, std.math.maxInt(usize));
}

pub fn newTurn() void {
    turn += 1;
    const here = seen(session.path);
    owners.add(std.mem.asBytes(&here));
}

const File = struct { id: u64, saved: bool, n: usize, b: [512]u8 };
var files = Buf.init(64 << 20);

fn allFiles() []File {
    return @alignCast(std.mem.bytesAsSlice(File, files.items()));
}

fn seen(path: []const u8) u64 {
    const id = idOf(path);
    for (allFiles()) |*f| if (f.id == id) {
        f.saved = f.saved or sys.exists(path);
        return id;
    };
    var f = File{ .id = id, .saved = sys.exists(path), .n = @min(path.len, 512), .b = undefined };
    @memcpy(f.b[0..f.n], path[0..f.n]);
    files.add(std.mem.asBytes(&f));
    return id;
}

fn gone(id: u64) bool {
    for (allFiles()) |*f| if (f.id == id) return f.n == 0 or (f.saved and !sys.exists(f.b[0..f.n]));
    return false;
}

var owners = Buf.init(64 << 20);

fn owned() []u64 {
    return @alignCast(std.mem.bytesAsSlice(u64, owners.items()));
}

pub fn conversation() u64 {
    return idOf(session.path);
}

fn idOf(path: []const u8) u64 {
    return std.hash.Wyhash.hash(0, std.fs.path.basename(path));
}

const Rewound = struct { here: u64, from: u64, turn: u32, kept: u32, fork: bool = false };
var rewinds = Buf.init(64 << 20);

pub fn mine(tn: u32) bool {
    return reachedBack(conversation(), tn, false, null);
}

pub fn told(tn: u32) bool {
    return reachedBack(conversation(), tn, true, null);
}

fn reachedBack(from: u64, tn: u32, in_messages: bool, without: ?u64) bool {
    const all = owned();
    if (tn == 0 or tn > all.len) return true;
    var here = from;
    const links: []Rewound = @alignCast(std.mem.bytesAsSlice(Rewound, rewinds.items()));
    var k = links.len;
    while (k > 0) {
        if (all[tn - 1] == here) return true;
        k -= 1;
        if (links[k].here != here or (links[k].fork and links[k].from != without and !gone(links[k].from))) continue;
        if (tn > if (in_messages) links[k].kept else links[k].turn) return false;
        here = links[k].from;
    }
    return all[tn - 1] == here;
}

pub fn goesOnHere(from: u64, kept: u32) void {
    if (from == conversation()) return;
    rewinds.add(std.mem.asBytes(&Rewound{ .here = seen(session.path), .from = from, .turn = turn, .kept = kept }));
}

pub fn forked(from: []const u8, copy: []const u8) void {
    rewinds.add(std.mem.asBytes(&Rewound{ .here = seen(copy), .from = seen(from), .turn = turn, .kept = turn, .fork = true }));
}

fn canBeOpened(f: *const File) bool {
    var tb: [1024]u8 = undefined;
    var sb: [16384]u8 = undefined;
    return !gone(f.id) and (!f.saved or @import("agents.zig").titleOf(f.b[0..f.n], &tb, &sb).len > 0);
}

fn undoableBut(without: ?u64, tn: u32) bool {
    for (allFiles()) |*f| if (f.id != without and canBeOpened(f) and reachedBack(f.id, tn, false, without)) return true;
    return false;
}

pub fn undoableOnlyIn(path: []const u8) bool {
    const id = idOf(path);
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        if (live(r) and reachedBack(id, r.turn, false, null) and !undoableBut(id, r.turn)) return true;
        off = r.end;
    }
    return false;
}

pub fn ofDeleted(tn: u32) bool {
    const all = owned();
    return tn > 0 and tn <= all.len and gone(all[tn - 1]);
}

pub fn deletedElsewhere() bool {
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        if (live(r) and !mine(r.turn) and !undoableBut(null, r.turn)) return true;
        off = r.end;
    }
    return false;
}

pub fn elsewhere() bool {
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        if (live(r) and !mine(r.turn)) return true;
        off = r.end;
    }
    return false;
}

const Paths = std.StringHashMap(void);

var held = Buf.init(512 << 20);

const Why = enum(u8) { done, saved, failed };

fn heldAt(off: usize) struct { turn: u32, why: Why, done: []const u8, end: usize } {
    const b = held.items();
    const p = off + 9;
    const n = std.mem.readInt(u32, b[off + 4 ..][0..4], .little);
    return .{ .turn = std.mem.readInt(u32, b[off..][0..4], .little), .why = @enumFromInt(b[off + 8]), .done = b[p .. p + n], .end = p + n };
}

fn isHeld(tn: u32) bool {
    return heldFor(tn, null);
}

fn heldFor(tn: u32, why: ?Why) bool {
    var off: usize = 0;
    while (off < held.len) {
        const h = heldAt(off);
        if (h.turn == tn and (why == null or h.why == why.?)) return true;
        off = h.end;
    }
    return false;
}

fn hold(tn: u32, why: Why, done: []const u8) void {
    if (done.len == 0 and heldFor(tn, why)) return;
    var hdr: [9]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], tn, .little);
    std.mem.writeInt(u32, hdr[4..8], @intCast(done.len), .little);
    hdr[8] = @intFromEnum(why);
    held.add(&hdr);
    held.add(done);
}

fn heldPaths(a: std.mem.Allocator, tn: u32, why: Why) !Paths {
    var done = Paths.init(a);
    var off: usize = 0;
    while (off < held.len) {
        const h = heldAt(off);
        off = h.end;
        if (h.turn != tn or h.why != why) continue;
        var it = std.mem.tokenizeScalar(u8, h.done, 0);
        while (it.next()) |p| try done.put(p, {});
    }
    return done;
}

fn newerDone(tn: u32, done: []const u8) void {
    var off: usize = 0;
    var last = tn;
    while (off < log.len) {
        const r = at(off);
        off = r.end;
        if (r.turn <= last or !mine(r.turn) or !isHeld(r.turn)) continue;
        last = r.turn;
        hold(last, .done, done);
    }
}

fn changedLater(a: std.mem.Allocator, first: usize, tn: u32, elsewhere_: *Paths, here: *Paths) !void {
    var off = first;
    var done = Paths.init(a);
    var saved = Paths.init(a);
    var done_of = tn;
    while (off < log.len) {
        const r = at(off);
        off = r.end;
        if (r.turn <= tn or !live(r)) continue;
        const ours = mine(r.turn);
        if (if (ours) !isHeld(r.turn) else !undoableBut(null, r.turn)) continue;
        const into = if (ours) here else elsewhere_;
        if (r.turn != done_of) {
            done = try heldPaths(a, r.turn, .done);
            saved = try heldPaths(a, r.turn, .saved);
        }
        done_of = r.turn;
        if (!r.shell) {
            var rb: [4096]u8 = undefined;
            const rel = relPath(r.path, &rb);
            if (!done.contains(rel) and !saved.contains(rel)) try into.put(try a.dupe(u8, rel), {});
            continue;
        }
        var d = Buf.init(64 << 20);
        defer d.free();
        if (!diffInto(&d, r.bytes[0..40], r.bytes[40..80], deadlineFor(60))) if (ours) continue else return error.Git;
        var pos: usize = 0;
        while (nextRaw(d.items(), &pos)) |e| if (!done.contains(e.path)) try into.put(try a.dupe(u8, e.path), {});
    }
}

fn drop(tn: u32, first: usize) void {
    var off = first;
    var kept = first;
    while (off < log.len) {
        const r = at(off);
        if (r.turn != tn) {
            std.mem.copyForwards(u8, log.items()[kept..], log.items()[off..r.end]);
            kept += r.end - off;
        }
        off = r.end;
    }
    log.truncate(kept);
    off = 0;
    kept = 0;
    while (off < held.len) {
        const h = heldAt(off);
        if (h.turn != tn) {
            std.mem.copyForwards(u8, held.items()[kept..], held.items()[off..h.end]);
            kept += h.end - off;
        }
        off = h.end;
    }
    held.truncate(kept);
}

pub fn current() u32 {
    return turn;
}

/// The newest turn with saved files (0: none).
pub fn newest() u32 {
    var tn = newestBefore(turn + 1);
    while (heldFor(tn, .saved)) tn = newestBefore(tn);
    return tn;
}

fn newestBefore(tn: u32) u32 {
    var off: usize = 0;
    var last: u32 = 0;
    while (off < log.len) {
        const r = at(off);
        if (r.turn < tn and live(r) and mine(r.turn)) last = r.turn;
        off = r.end;
    }
    return last;
}

/// Shell trees count once commands changed something between them.
fn live(r: Rec) bool {
    return !r.shell or !std.mem.eql(u8, r.bytes[0..40], r.bytes[40..80]);
}

/// Undo every turn from `from` on, newest first (rewind). Returns files restored or removed.
pub fn undoFrom(from: u32, write: Write, out: *Buf) usize {
    if (from == 0) return 0;
    notTracked(out);
    var n: usize = 0;
    var tn = newestBefore(turn + 1);
    while (tn >= from) : (tn = newestBefore(tn)) n += undoTurn(tn, write, out, true) orelse break;
    return n;
}

const hdr_len = 23;
const Rec = struct { left: u64 = 0, turn: u32, existed: bool, was: Was = .{ .file = 0, .folders = 0 }, shell: bool, path: []const u8, bytes: []const u8, end: usize };

fn at(off: usize) Rec {
    const b = log.items();
    const tn = std.mem.readInt(u32, b[off..][0..4], .little);
    const existed = b[off + 4] == 1;
    const pl = std.mem.readInt(u16, b[off + 5 ..][0..2], .little);
    const n = std.mem.readInt(u32, b[off + 7 ..][0..4], .little);
    const p = off + hdr_len;
    return .{ .left = std.mem.readInt(u64, b[off + 15 ..][0..8], .little), .turn = tn, .existed = existed, .was = .{ .file = std.mem.readInt(u16, b[off + 11 ..][0..2], .little), .folders = std.mem.readInt(u16, b[off + 13 ..][0..2], .little) }, .shell = b[off + 4] == 2, .path = b[p .. p + pl], .bytes = b[p + pl .. p + pl + n], .end = p + pl + n };
}

fn foldersMode(rel: []const u8) u16 {
    const outside = std.mem.startsWith(u8, rel, "/");
    var both: u16 = 0o777;
    for (rel, 0..) |c, i| {
        if (c != '/' or (outside and i != std.mem.lastIndexOfScalar(u8, rel, '/').?)) continue;
        var pb: [8200]u8 = undefined;
        const sep = if (outside or work.len == 0) "" else "/";
        const p = std.fmt.bufPrintZ(&pb, "{s}{s}{s}", .{ if (outside) "" else work, sep, rel[0..@max(i, 1)] }) catch return 0o700;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, p, 0, .{ .MODE = true }, &st)) != .SUCCESS) return 0o700;
        both &= st.mode & 0o777;
    }
    return both;
}

const Left = struct {
    const absent = 1;
    const unread = std.math.maxInt(u64);
};

fn textNow(path: []const u8) u64 {
    const fd = sys.open(path, .{ .CLOEXEC = true, .NONBLOCK = true }, 0) catch |e| return if (e == error.NotFound) Left.absent else Left.unread;
    defer sys.close(fd);
    var h = std.hash.Wyhash.init(0);
    var b: [65536]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &b) catch return Left.unread;
        if (n == 0) break;
        h.update(b[0..n]);
    }
    return std.math.clamp(h.final(), Left.absent + 1, Left.unread - 1);
}

fn leave(off: usize, text: u64) void {
    std.mem.writeInt(u64, log.items()[off + 15 ..][0..8], text, .little);
}

const Since = enum { same, changed, unread };

fn since(r: Rec) Since {
    if (r.left == 0) return .same;
    const now = textNow(r.path);
    if (now == Left.unread) return .unread;
    return if (now == r.left or now == Left.absent) .same else .changed;
}

pub fn wrote(path: []const u8) void {
    var kb: [4096]u8 = undefined;
    const key = relPath(path, &kb);
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        if (r.turn == turn and !r.shell and sameFile(r.path, path, key)) return leave(off, textNow(path));
        off = r.end;
    }
}

var before_command = Buf.init(64 << 20);

fn commandStarts() void {
    before_command.reset();
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        if (!r.shell and r.left != 0 and mine(r.turn) and (r.turn == turn or shell != .on) and textNow(r.path) == r.left) before_command.add(std.mem.asBytes(&off));
        off = r.end;
    }
}

fn commandEnded() void {
    const offs: []usize = @alignCast(std.mem.bytesAsSlice(usize, before_command.items()));
    for (offs) |off| leave(off, textNow(at(off).path));
    before_command.reset();
}

/// Save `path` as it is now, unless this turn already saved it. Returns false when
/// the file is too large to save (the change still happens).
pub fn snapshot(path: []const u8) bool {
    if (path.len > std.math.maxInt(u16)) return false;
    // One file named two ways in a turn ("a.zig" and its absolute path, "./a.zig", a link to it) is
    // saved once: a second copy, taken after the turn's first change, would be put back last and win.
    var kb: [4096]u8 = undefined;
    const key = relPath(path, &kb);
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        if (r.turn == turn and !r.shell and sameFile(r.path, path, key)) return true;
        off = r.end;
    }
    const start = log.len;
    var hdr: [hdr_len]u8 = @splat(0);
    if (log.cap - log.len < hdr.len + path.len) return false;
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
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true, .MODE = true }, &st)) != .SUCCESS or st.size > max_file) return false;
    hdr[4] = 1;
    std.mem.writeInt(u16, hdr[11..13], st.mode & 0o777, .little);
    std.mem.writeInt(u16, hdr[13..15], foldersMode(key), .little);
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
pub fn undo(write: Write, out: *Buf) usize {
    notTracked(out);
    var waits = Buf.init(64 << 20);
    defer waits.free();
    var tn = newestBefore(turn + 1);
    while (tn > 0) : (tn = newestBefore(tn)) {
        if (!isHeld(tn)) return undoTurn(tn, write, out, false) orelse 0;
        const start = waits.len;
        const failed = heldFor(tn, .failed);
        const n = undoTurn(tn, write, &waits, failed) orelse break;
        if (n == 0 and !failed and heldFor(tn, .failed)) break;
        if (n == 0) continue;
        out.add(waits.items()[start..]);
        return n;
    }
    out.add(waits.items());
    return 0;
}

fn notTracked(out: *Buf) void {
    if (shell == .off and !shell_said) {
        out.print("(changes made by commands are not tracked in this session: {s})\n", .{shell_why});
        shell_said = true;
    }
    if (skipped.len > skipped_said) {
        var it = std.mem.splitScalar(u8, skipped.items()[skipped_said .. skipped.len - 1], 0);
        while (it.next()) |p| out.print("not tracked (over 16 MB): {s}\n", .{asText(p)});
        skipped_said = skipped.len;
    }
}

fn undoTurn(last: u32, write: Write, out: *Buf, without: bool) ?usize {
    var first: ?usize = null;
    var live_sh = false;
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        if (r.turn == last and first == null) first = off;
        if (r.turn == last and r.shell and live(r)) live_sh = true;
        off = r.end;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var plan = Plan.init(arena.allocator());
    defer plan.d.free();
    defer plan.did.free();
    plan.again = isHeld(last);
    plan.without = without;
    plan.recall(last) catch {
        out.add("could not undo that turn: no memory left; nothing was changed\n");
        return null;
    };
    changedLater(arena.allocator(), first.?, last, &plan.elsewhere, &plan.later) catch {
        out.add("could not undo that turn: what another conversation changed since is not known (git failed); nothing was changed\n");
        hold(last, .done, "");
        return null;
    };
    var n: usize = 0;
    var done: Why = .done;
    if (live_sh) n = shellUndo(first.?, last, &plan, out) orelse failed: {
        hold(last, .failed, "");
        if (!without) return 0;
        plan.paths.clearRetainingCapacity();
        plan.kept += 1;
        done = .saved;
        break :failed 0;
    };
    var tmp = Buf.init(4096);
    defer tmp.free();
    off = first.?;
    while (off < log.len) {
        const r = at(off);
        defer off = r.end;
        if (r.turn != last or r.shell) continue; // shell trees: done above
        // saved after a command first changed the file: that command's tree is older
        var rb: [4096]u8 = undefined;
        const rel = relPath(r.path, &rb);
        if (plan.done.contains(rel) or plan.saved.contains(rel)) continue;
        if (plan.elsewhere.contains(rel)) {
            if (plan.paths.get(rel)) |e| if (e.rec != null and off > e.rec.?) continue;
            plan.kept += 1;
            out.print("left alone (changed since in another conversation): {s}\n", .{asText(r.path)});
            continue;
        }
        if (plan.paths.get(rel)) |e| if (e.rec != null and off > e.rec.?) continue;
        const waits = plan.later.contains(rel);
        const now: Since = if (waits) .changed else since(r);
        if (now != .same) {
            if (r.existed or waits or now == .unread) plan.kept += 1 else plan.finished(rel);
            leftAlone(out, if (now == .unread) unread_now else since_turn, r.path, r.existed and now == .changed);
            continue;
        }
        if (plan.paths.get(rel)) |e| if (e.rec) |c| {
            if (r.existed and !guarded(rel)) if (openParent(rel, &modesOf(&plan, c))) |fd| sys.close(fd);
        };
        if (r.existed) {
            tmp.reset();
            if (write(r.path, &.{r.bytes}, r.was, &tmp)) {
                out.print("restored {s}\n", .{asText(r.path)});
                if (r.left != 0 or done == .saved) leave(off, textNow(r.path));
                plan.finished(rel);
                n += 1;
            } else {
                out.print("could not restore {s}: {s}\n", .{ asText(r.path), asText(tmp.items()) });
                plan.kept += 1;
            }
        } else {
            var pb: [4096]u8 = undefined;
            const rc = linux.unlinkat(linux.AT.FDCWD, sys.z(&pb, r.path), 0);
            if (linux.errno(rc) == .SUCCESS) {
                out.print("removed {s} (created by that turn)\n", .{asText(r.path)});
                if (r.left != 0 or done == .saved) leave(off, Left.absent);
                plan.finished(rel);
                n += 1;
            } else if (linux.errno(rc) == .NOENT) {
                out.print("{s} (created by that turn) was already gone\n", .{asText(r.path)});
                plan.finished(rel);
                n += 1;
            } else {
                out.print("could not remove {s}\n", .{asText(r.path)});
                plan.kept += 1;
            }
        }
    }
    newerDone(last, plan.did.items());
    if (plan.kept > 0) {
        hold(last, done, plan.did.items());
        return n;
    }
    // each command's list of what its first tree left out
    off = first.?;
    while (off < log.len) {
        const r = at(off);
        if (r.shell and r.turn == last) {
            var lb: [700]u8 = undefined;
            _ = linux.unlink(leftFile(&lb, r));
            _ = linux.unlink(modesFile(&lb, r));
        }
        off = r.end;
    }
    drop(last, first.?);
    return n;
}

const since_turn = "changed since that turn";
const unread_now = "it cannot be read now, so awl cannot tell whether it changed since that turn";

fn leftAlone(out: *Buf, why: []const u8, path: []const u8, has_text: bool) void {
    out.print("left alone ({s}): {s}{s}\n", .{ why, asText(path), if (has_text) " · move it away, then /undo puts back what it was" else "" });
}

// ---- shell commands: trees in a shadow git repository ----

/// Time limits for one snapshot (list what is new, git add -A, write-tree). The first in a folder
/// copies every file into the shadow repository: 1.8-3.2 s for 22k files / 500 MB, 0.9 s for
/// 9.6k files; the session's first gets more time for it. Later ones look only at what changed
/// (20-45 ms there) and run around every command, so they must stay short. Over the limit the
/// session stops tracking commands (that session only: a command could cause a timeout).
var first_ms: u64 = 5000; // (a var: tests shorten it)
const next_ms = 2000;
const list_max = 100; // paths listed per turn; the rest are counted
const keep_days = 7; // what an undo undid stays in the shadow repository (refs/undo/*)
const stale_days = 30; // a shadow repository no session used for this long is deleted
const day = 86400;

var shell: enum { unknown, on, off } = .unknown;
var shell_why: []const u8 = "";
var shell_said = false;
var first_snap = true;
/// AWL_CHANGES=on: after a command, list the files it created, modified or deleted.
pub var changes_on = false;
var last_tree: [40]u8 = undefined;
var last_tree_ok = false;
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
/// Files left out because they could not be read (or their folder), NUL-separated: undo leaves them alone.
var unread = Buf.init(1 << 20);
/// For tests: runs between opening a file's folder and acting in it.
var race_hook: ?*const fn () void = null;

fn stopShell(why: []const u8) void {
    shell = .off;
    shell_why = why;
    last_tree_ok = false;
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

/// The shadow repository for `work` under `state` (awl's session folder, which commands cannot
/// see: the sandbox hides it, so nothing they do reaches git's config or hooks there).
fn setup(state: []const u8) void {
    stopShell("its shadow repository could not be made");
    shadow = std.fmt.bufPrint(&dir_b, "{s}/undo/{x:0>16}", .{ state, std.hash.Wyhash.hash(0, work) }) catch return;
    var pb: [700]u8 = undefined;
    var qb: [700]u8 = undefined;
    var xb: [700]u8 = undefined;
    session.mkdirs(inShadow(&pb, "empty"));
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, inShadow(&pb, "too-big"), 0, .{ .MTIME = true }, &st)) == .SUCCESS and sys.wallSec() - st.mtime.sec < day)
        return stopShell("a session's first snapshot of this folder took over 5 s in the last day (it is too big)");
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
        .{ "GIT_CONFIG_VALUE_0", own(&xb, "exclude") },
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
    const ign = sys.configPath(&ib, "git/ignore");
    const user_ign = sys.readFile(ign, &gb) catch gb[0..0];
    if (!writeFile(own(&qb, "exclude"), user_ign, false)) return;
    // AWL_SANDBOX_HIDE: never read into the shadow repository (an empty file or folder in the sandbox)
    var ex = Buf.init(64 << 10);
    defer ex.free();
    ex.byte('\n');
    for (sandbox.hiddenPaths()) |h| if (h.len > work.len + 1 and std.mem.startsWith(u8, h, work) and h[work.len] == '/') {
        _ = excludeLine(&ex, h[work.len + 1 ..]);
    };
    if (ex.len > 1 and (ex.full() or !writeFile(own(&qb, "exclude"), ex.items(), true))) return;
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
var timed_out = false; // a git call ran past its deadline (and was killed)

fn runGit(args: []const [*:0]const u8, in: ?[*:0]const u8, out: ?*Buf, deadline: u64) ?u8 {
    var argv: [12:null]?[*:0]const u8 = @splat(null);
    argv[0] = git.ptr;
    for (args, 1..) |a, i| argv[i] = a;
    if (sandbox.on) if (sandbox.gitReady(shadow)) |_| return null;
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
        if (linux.errno(stdin) == .SUCCESS and linux.errno(linux.chdir(work.ptr)) == .SUCCESS) {
            // in the sandbox, git reads only what commands can (a folder swapped for a link to
            // ~/.ssh while it walks leads nowhere); without one there is nothing to keep it from
            if (sandbox.on) sandbox.execGit(&argv, &env, work.ptr);
            _ = linux.execve(git.ptr, &argv, &env);
        }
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
            timed_out = true;
            break;
        }
        var fds = [1]linux.pollfd{.{ .fd = p[0], .events = linux.POLL.IN, .revents = 0 }};
        const ready = sys.check(sys.poll(&fds, 1, @intCast((deadline - now) / std.time.ns_per_ms + 1))) catch |e| {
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
    // the git sandbox first: its start (up to 20 s) is not the snapshot's time
    if (sandbox.on) if (sandbox.gitReady(shadow)) |why| {
        stopShell(why);
        return false;
    };
    timed_out = false;
    const deadline = sys.nowNs() + @as(u64, if (first_snap) first_ms else next_ms) * std.time.ns_per_ms;
    const was_first = first_snap;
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
                @memcpy(&last_tree, h);
                last_tree_ok = true;
                // the next session starts from this index (a hard link, renamed into place)
                _ = linux.unlink(own(&qb, "next"));
                if (linux.errno(linux.link(own(&pb, "index"), own(&qb, "next"))) == .SUCCESS) _ = linux.rename(own(&qb, "next"), inShadow(&pb, "index"));
                return true;
            }
        }
    }
    _ = linux.unlink(own(&pb, "index"));
    // the session's first snapshot, before any of its commands ran (none could have made it
    // slow): sessions in the next day skip this folder rather than wait as long
    if (was_first and timed_out) _ = writeFile(inShadow(&pb, "too-big"), "", false);
    last_tree_ok = false;
    stopShell(if (timed_out) "a snapshot of the working directory took too long (it is too big)" else "git could not snapshot the working directory");
    return false;
}

/// Before add: nested repositories (never added: a gitlink in the index makes git look inside
/// it), files over 16 MB (not copied on every command) and unreadable files go into this
/// session's excludes, and out of the index if they are in it.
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
            // unreadable (or its folder is): add would keep the index's old entry for it, and undo
            // would write that back
            const pr = probe(p);
            if (pr == .gone or pr == .small) continue;
            const unreadable = pr == .unreadable;
            rm.add(p);
            rm.byte(0);
            if (unreadable and !inList(unread.items(), p)) {
                unread.add(p);
                unread.byte(0);
            }
            if (!unreadable and !inList(skipped.items(), p)) {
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

/// A path ls-files named, looked at without following a link on the way (a folder a command
/// replaced with a file or a link is gone, not unreadable).
fn probe(p: []const u8) enum { gone, small, big, unreadable } {
    if (!plainPath(p)) return .small; // git's to judge
    const path_flags: linux.O = .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
    var rc = linux.openat(linux.AT.FDCWD, work.ptr, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return .small;
    var fd: i32 = @intCast(rc);
    defer sys.close(fd);
    var it = std.mem.splitScalar(u8, p, '/');
    var part = it.next().?;
    var cb: [256]u8 = undefined;
    while (it.next()) |next| {
        rc = linux.openat(fd, sys.z(&cb, part), path_flags, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .NOENT, .NOTDIR, .LOOP => return .gone, // not a folder (any more), or a link
            else => return .unreadable, // fd, a real folder, cannot be searched (or an I/O error)
        }
        sys.close(fd);
        fd = @intCast(rc);
        part = next;
    }
    const leaf = sys.z(&cb, part);
    var st: linux.Statx = undefined;
    switch (linux.errno(linux.statx(fd, leaf, linux.AT.SYMLINK_NOFOLLOW, .{ .SIZE = true, .TYPE = true }, &st))) {
        .SUCCESS => {},
        .NOENT, .NOTDIR, .LOOP => return .gone,
        else => return .unreadable,
    }
    if (st.mode & linux.S.IFMT == linux.S.IFREG) {
        // the leaf itself, not a link a job put there since (faccessat2; a kernel before 5.8 has only faccessat)
        var e = linux.errno(linux.faccessat(fd, leaf, linux.R_OK, linux.AT.SYMLINK_NOFOLLOW));
        if (e == .NOSYS) e = linux.errno(linux.faccessat(fd, leaf, linux.R_OK, 0));
        if (e != .SUCCESS) return .unreadable;
    }
    return if (st.size > max_file) .big else .small;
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

/// The turn's newest shell record.
fn shellRec(tn: u32) ?usize {
    var o: usize = 0;
    var found: ?usize = null;
    while (o < log.len) {
        const r = at(o);
        if (r.turn == tn and r.shell) found = o;
        o = r.end;
    }
    return found;
}

var left_seq: u32 = 0;

/// The file that holds what a shell record's first tree left out.
fn leftFile(buf: []u8, r: Rec) [:0]const u8 {
    var nb: [32]u8 = undefined;
    return own(buf, std.fmt.bufPrint(&nb, "left-{d}", .{std.mem.readInt(u32, r.bytes[80..84], .little)}) catch "left");
}

fn modesFile(buf: []u8, r: Rec) [:0]const u8 {
    var nb: [32]u8 = undefined;
    return own(buf, std.fmt.bufPrint(&nb, "modes-{d}", .{std.mem.readInt(u32, r.bytes[80..84], .little)}) catch "modes");
}

fn umask() u32 {
    const m: u32 = @intCast(linux.syscall1(.umask, 0o77));
    _ = linux.syscall1(.umask, m);
    return m;
}

fn addUnusualMode(out: *Buf, dfd: i32, path: []const u8, mask: u32) void {
    var zb: [4096]u8 = undefined;
    var st: linux.Statx = undefined;
    var mode: u32 = 0;
    if (linux.errno(linux.statx(dfd, sys.z(&zb, path), linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true, .TYPE = true }, &st)) == .SUCCESS) {
        const folder = st.mode & linux.S.IFMT == linux.S.IFDIR;
        if (!folder and st.mode & linux.S.IFMT != linux.S.IFREG) return;
        mode = st.mode & @as(u32, if (folder) 0o3777 else 0o777);
        const usual: u32 = if (folder or mode & 0o100 != 0) 0o777 else 0o666;
        if (mode == usual & ~mask) return;
    }
    out.print("{o} {s}\x00", .{ mode, path });
}

fn recordModes(tracked: []const u8, file: []const u8, deadline: u64) bool {
    var out = Buf.init(256 << 20);
    defer out.free();
    const dfd = sys.open(work, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0) catch return false;
    defer sys.close(dfd);
    const mask = umask();
    var last: []const u8 = "";
    var n: usize = 0;
    var it = std.mem.tokenizeScalar(u8, tracked, 0);
    while (it.next()) |tagged| : (n += 1) {
        if (n % 256 == 0 and sys.nowNs() > deadline) return false;
        const p = tagged[@min(tagged.len, 2)..];
        for (p, 0..) |c, i| if (c == '/' and !std.mem.startsWith(u8, last, p[0 .. i + 1])) addUnusualMode(&out, dfd, p[0..i], mask);
        addUnusualMode(&out, dfd, p, mask);
        last = p;
    }
    return !out.full() and writeFile(file, out.items(), false);
}

const Modes = struct {
    known: bool = false,
    mask: u32,
    unusual: std.StringHashMap(u32),

    fn read(a: std.mem.Allocator, file: []const u8) Modes {
        var m = Modes{ .mask = umask(), .unusual = .init(a) };
        const text = readAll(a, file) orelse return m;
        var it = std.mem.tokenizeScalar(u8, text, 0);
        while (it.next()) |e| {
            const sp = std.mem.indexOfScalar(u8, e, ' ') orelse return m;
            m.unusual.put(e[sp + 1 ..], std.fmt.parseInt(u32, e[0..sp], 8) catch return m) catch return m;
        }
        m.known = true;
        return m;
    }
    fn of(m: *const Modes, path: []const u8, usual: u32) ?u32 {
        if (!m.known) return null;
        const mode = m.unusual.get(path) orelse return usual & ~m.mask;
        return if (mode == 0) null else mode;
    }
};

fn modesOf(p: *Plan, rec: usize) Modes {
    if (p.modes.get(rec)) |m| return m;
    var lb: [700]u8 = undefined;
    const m = Modes.read(p.a, modesFile(&lb, at(rec)));
    p.modes.put(rec, m) catch return m;
    return m;
}

/// Before a command: the working directory as it is. A turn keeps one record per stretch of
/// commands with nothing else between them: when the tree is what the last command left, that
/// stretch goes on; else (an editor saved, a background job wrote) a new one starts, and what
/// changed in between is not the turn's to undo. A new stretch also records what its first tree
/// leaves out (ignored, unreadable, too big, nested repositories, empty folders), in the shadow
/// repository: undo never removes a path that was there.
pub fn shellBefore() void {
    if (shell == .unknown) shellInit();
    commandStarts();
    if (shell != .on) return;
    var tb: [40]u8 = undefined;
    if (!tree(&tb)) return;
    if (shellRec(turn)) |o| if (std.mem.eql(u8, at(o).bytes[40..80], &tb)) return;
    var lo = Buf.init(256 << 20);
    defer lo.free();
    const deadline = sys.nowNs() + next_ms * std.time.ns_per_ms;
    if (runGit(&.{ "ls-files", "-z", "-t", "-o", "-c", "--directory" }, null, &lo, deadline) != 0) return stopShell("git could not list what the snapshot leaves out");
    // an empty folder is kept as "dir": it was there, but nothing in it was
    var it = std.mem.splitScalar(u8, lo.items(), 0);
    var w: usize = 0;
    var tracked: []const u8 = "";
    while (it.next()) |tagged| {
        if (tagged.len < 3) continue;
        if (tagged[0] != '?') {
            tracked = lo.items()[@intFromPtr(tagged.ptr) - @intFromPtr(lo.items().ptr) ..];
            break;
        }
        const e = tagged[2..];
        const keep = if (e[e.len - 1] == '/' and emptyDir(e)) e[0 .. e.len - 1] else e;
        std.mem.copyForwards(u8, lo.items()[w..], keep);
        lo.items()[w + keep.len] = 0;
        w += keep.len + 1;
    }
    left_seq += 1;
    var bytes: [84]u8 = undefined;
    @memcpy(bytes[0..40], &tb);
    @memcpy(bytes[40..80], &tb);
    std.mem.writeInt(u32, bytes[80..84], left_seq, .little);
    var lb: [700]u8 = undefined;
    const rec = Rec{ .turn = turn, .existed = false, .shell = true, .path = "", .bytes = &bytes, .end = 0 };
    if (!writeFile(leftFile(&lb, rec), lo.items()[0..w], false)) return stopShell("could not write to the shadow repository");
    const modes = modesFile(&lb, rec);
    if (!recordModes(tracked, modes, deadline)) _ = linux.unlink(modes);
    const start = log.len;
    var hdr: [hdr_len]u8 = @splat(0);
    std.mem.writeInt(u32, hdr[0..4], turn, .little);
    hdr[4] = 2;
    std.mem.writeInt(u16, hdr[5..7], 0, .little);
    std.mem.writeInt(u32, hdr[7..11], bytes.len, .little);
    log.add(&hdr);
    log.add(&bytes);
    if (log.len != start + hdr.len + bytes.len) log.truncate(start); // log full
}

/// After a command: where the turn's stretch of commands has got to.
pub fn shellAfter() void {
    commandEnded();
    if (shell != .on) return;
    const o = shellRec(turn) orelse {
        last_tree_ok = false;
        return;
    };
    var tb: [40]u8 = undefined;
    if (tree(&tb)) @memcpy(log.items()[o + hdr_len + 40 ..][0..40], &tb);
}

/// Snapshot the working directory for a change note, without recording an /undo tree.
/// Used under -p when AWL_CHANGES=on: /undo still does not track commands there.
pub fn noteSnap() void {
    if (shell == .unknown) shellInit();
    if (shell != .on) {
        last_tree_ok = false;
        return;
    }
    var tb: [40]u8 = undefined;
    _ = tree(&tb);
}

/// The last successful snapshot's tree hash.
pub fn copyLast(tb: *[40]u8) bool {
    if (!last_tree_ok) return false;
    tb.* = last_tree;
    return true;
}

/// `p` as git names it in the shadow repository (relative to the working directory).
pub fn gitName(p: []const u8, buf: []u8) []const u8 {
    return relPath(p, buf);
}

const note_max = 20; // paths listed in one change note; the rest are counted

/// Append `[changed while it ran: +new, ~mod (you read it), -gone, old -> new]` for the
/// trees `before` and `after`. Nothing is appended when the trees match or git cannot diff.
pub fn appendChanges(out: *Buf, before: *const [40]u8, after: *const [40]u8, had_read: *const fn ([]const u8) bool) void {
    if (std.mem.eql(u8, before, after) or shell != .on) return;
    var d = Buf.init(16 << 20);
    defer d.free();
    var ab: [41]u8 = undefined;
    var bb: [41]u8 = undefined;
    if (runGit(&.{ "diff-tree", "-r", "-z", "--name-status", "-M", sys.z(&ab, before), sys.z(&bb, after) }, null, &d, sys.nowNs() + next_ms * std.time.ns_per_ms) != 0) return;
    var n: usize = 0;
    var shown: usize = 0;
    var pos: usize = 0;
    const start = out.len;
    out.add("\n[changed while it ran: ");
    while (nextName(d.items(), &pos)) |e| {
        n += 1;
        if (shown == note_max) continue;
        if (shown > 0) out.add(", ");
        switch (e.st) {
            'A' => out.byte('+'),
            'D' => out.byte('-'),
            'R', 'C' => {},
            else => out.byte('~'),
        }
        if (e.st == 'R' or e.st == 'C') {
            addPath(out, e.path);
            out.add(" -> ");
            addPath(out, e.path2);
        } else addPath(out, e.path);
        if (had_read(e.path) or (e.path2.len > 0 and had_read(e.path2))) out.add(" (you read it)");
        shown += 1;
    }
    if (n == 0) {
        out.truncate(start);
        return;
    }
    if (n > note_max) out.print(", and {d} more", .{n - note_max});
    out.byte(']');
}

fn addPath(out: *Buf, p: []const u8) void {
    for (p) |c| out.byte(if (c == '\n' or c == '\r') ' ' else c);
}

/// `git diff-tree -z --name-status` entries: `A\0path\0`, `R100\0old\0new\0`.
fn nextName(d: []const u8, pos: *usize) ?struct { st: u8, path: []const u8, path2: []const u8 } {
    if (pos.* >= d.len) return null;
    const s_end = std.mem.indexOfScalarPos(u8, d, pos.*, 0) orelse return null;
    if (s_end == pos.*) return null;
    const st = d[pos.*];
    pos.* = s_end + 1;
    const p_end = std.mem.indexOfScalarPos(u8, d, pos.*, 0) orelse return null;
    const path = d[pos.*..p_end];
    pos.* = p_end + 1;
    var path2: []const u8 = "";
    if (st == 'R' or st == 'C') {
        const q_end = std.mem.indexOfScalarPos(u8, d, pos.*, 0) orelse return null;
        path2 = d[pos.*..q_end];
        pos.* = q_end + 1;
    }
    return .{ .st = st, .path = path, .path2 = path2 };
}

/// A path the write and edit tools saved, as git names it: resolved like the tools resolve it
/// ("a//b", "x/../b", a link on the way), relative to the working directory.
fn relPath(p: []const u8, buf: []u8) []const u8 {
    // `work` is set when commands are first tracked; before that (or without git, or in -p) a
    // relative path is the process's own, as the file tools open it
    var cb: [4096]u8 = undefined;
    const base: []const u8 = if (work.len > 0) work else if (linux.errno(linux.getcwd(&cb, cb.len)) == .SUCCESS) std.mem.sliceTo(&cb, 0) else return p;
    var ab: [4096]u8 = undefined;
    const r = sandbox.resolve(sandbox.absolute(p, base, &ab), buf);
    if (std.mem.startsWith(u8, r, base) and r.len > base.len and r[base.len] == '/') return r[base.len + 1 ..];
    return r;
}

/// Did this turn save `path` already as `saved`? Compared as written, then resolved (`key` is
/// relPath of `path`). A path that does not resolve ("/nonexistent": a dangling link) is compared
/// only as written, so two such paths are never taken for one file. Names resolve as they are now:
/// a link saved while it led nowhere, written through since, is one file with where it now leads.
fn sameFile(saved: []const u8, path: []const u8, key: []const u8) bool {
    if (std.mem.eql(u8, saved, path)) return true;
    if (std.mem.eql(u8, key, "/nonexistent")) return false;
    var rb: [4096]u8 = undefined;
    return std.mem.eql(u8, relPath(saved, &rb), key);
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
fn openParent(path: []const u8, make: ?*const Modes) ?i32 {
    if (!plainPath(path)) return null;
    var fd: i32 = sys.open(work, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return null;
    var it = std.mem.splitScalar(u8, path, '/');
    var part = it.next().?;
    while (it.next()) |next| {
        var cb: [256]u8 = undefined;
        const c = sys.z(&cb, part);
        const flags: linux.O = .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
        var rc = linux.openat(fd, c, flags, 0);
        if (make) |modes| if (linux.errno(rc) == .NOENT) {
            const folder = path[0 .. @intFromPtr(part.ptr) + part.len - @intFromPtr(path.ptr)];
            const mode = (modes.of(folder, 0o777) orelse 0) | 0o700;
            const made = linux.errno(linux.mkdirat(fd, c, mode & 0o777)) == .SUCCESS;
            rc = linux.openat(fd, c, flags, 0);
            if (made and linux.errno(rc) == .SUCCESS and mode & (modes.mask | 0o3000) != 0) _ = linux.fchmod(@intCast(rc), mode);
        };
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
fn putBack(path: []const u8, mode: []const u8, bytes: []const u8, modes: *const Modes) enum { failed, done, mode_unknown } {
    const dfd = openParent(path, modes) orelse return .failed;
    defer sys.close(dfd);
    var lb: [256]u8 = undefined;
    const leaf = leafOf(path, &lb);
    var tb: [64]u8 = undefined;
    const tmp = std.fmt.bufPrintZ(&tb, ".awl-undo-{d}", .{linux.getpid()}) catch return .failed;
    _ = linux.unlinkat(dfd, tmp, 0);
    var unknown = false;
    if (std.mem.eql(u8, mode, "120000")) {
        var kb: [4096]u8 = undefined;
        if (bytes.len >= kb.len or linux.errno(linux.symlinkat(sys.z(&kb, bytes), dfd, tmp)) != .SUCCESS) return .failed;
    } else {
        const exec = std.mem.eql(u8, mode, "100755");
        const was = modes.of(path, if (exec) 0o777 else 0o666);
        var perm: u32 = was orelse 0o600;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(dfd, leaf, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true, .TYPE = true }, &st)) == .SUCCESS and st.mode & linux.S.IFMT == linux.S.IFREG) {
            perm &= st.mode;
        }
        unknown = was == null;
        perm = if (exec) perm | (perm & 0o444) >> 2 else perm & ~@as(u32, 0o111);
        const rc = linux.openat(dfd, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, perm & 0o600);
        if (linux.errno(rc) != .SUCCESS) return .failed;
        const fd: i32 = @intCast(rc);
        const ok = if (sys.writeAll(fd, bytes)) true else |_| false;
        _ = linux.fchmod(fd, perm);
        sys.close(fd);
        if (!ok) {
            _ = linux.unlinkat(dfd, tmp, 0);
            return .failed;
        }
    }
    if (linux.errno(linux.renameat(dfd, tmp, dfd, leaf)) == .SUCCESS) return if (unknown) .mode_unknown else .done;
    _ = linux.unlinkat(dfd, tmp, 0);
    return .failed;
}

/// Remove `path` (a file or link) in its folder, opened as openParent does. False if it is not there.
fn removeAt(path: []const u8, dir: bool) bool {
    const dfd = openParent(path, null) orelse return false;
    defer sys.close(dfd);
    var lb: [256]u8 = undefined;
    return linux.errno(linux.unlinkat(dfd, leafOf(path, &lb), if (dir) linux.AT.REMOVEDIR else 0)) == .SUCCESS;
}

/// What a turn's commands changed, path by path: the first stretch that changed each one, and
/// the file's mode and object before it (all zeros: it did not exist).
/// What happened to one path in a turn: the first command that changed it (its record, and the
/// file's mode and object before: all zeros, it did not exist), the turn's first write or edit of
/// it, and whether it changed between the turn's commands or since the turn.
const Info = struct { rec: ?usize = null, ri: usize = 0, mode: []const u8 = "", sha: []const u8 = "", write: ?usize = null, between: bool = false, since: bool = false };
const Plan = struct {
    a: std.mem.Allocator,
    paths: std.StringHashMap(Info), // its keys and values point into d
    elsewhere: Paths,
    later: Paths,
    d: Buf = Buf.init(256 << 20), // the trees' diffs
    modes: std.AutoHashMap(usize, Modes),
    done: Paths,
    saved: Paths,
    did: Buf = Buf.init(256 << 20),
    kept: usize = 0,
    again: bool = false,
    without: bool = false,
    fn init(a: std.mem.Allocator) Plan {
        return .{ .a = a, .paths = std.StringHashMap(Info).init(a), .elsewhere = .init(a), .later = .init(a), .modes = .init(a), .done = .init(a), .saved = .init(a) };
    }
    fn at(p: *Plan, path: []const u8) ?*Info {
        const g = p.paths.getOrPut(path) catch return null;
        if (!g.found_existing) g.value_ptr.* = .{};
        return g.value_ptr;
    }
    fn recall(p: *Plan, tn: u32) !void {
        p.done = try heldPaths(p.a, tn, .done);
        p.saved = try heldPaths(p.a, tn, .saved);
    }
    fn finished(p: *Plan, path: []const u8) void {
        p.did.add(path);
        p.did.byte(0);
    }
};

const Action = enum { restore, remove, gone, elsewhere, changed, unsure, between, existed, big, unreadable, guarded, skip };
const Item = struct { path: []const u8, act: Action, mode: []const u8, sha: []const u8, ri: usize };

/// `git diff-tree -r -z --raw` entries: ":<mode> <mode> <sha> <sha> <status>\0<path>\0".
fn nextRaw(d: []const u8, pos: *usize) ?struct { mode: []const u8, sha: []const u8, path: []const u8 } {
    const h_end = std.mem.indexOfScalarPos(u8, d, pos.*, 0) orelse return null;
    const p_end = std.mem.indexOfScalarPos(u8, d, h_end + 1, 0) orelse return null;
    const h = d[pos.*..h_end];
    pos.* = p_end + 1;
    if (h.len < 1 + 7 + 7 + 41) return null;
    return .{ .mode = h[1..7], .sha = h[15..55], .path = d[h_end + 1 .. p_end] };
}

/// Diff two trees into `into` (appended); false if git failed.
fn diffInto(into: *Buf, a: []const u8, b: []const u8, deadline: u64) bool {
    var ab: [41]u8 = undefined;
    var bb: [41]u8 = undefined;
    return runGit(&.{ "diff-tree", "-r", "-z", "--no-renames", "--raw", sys.z(&ab, a), sys.z(&bb, b) }, null, into, deadline) == 0;
}

fn deadlineFor(s: u64) u64 {
    return sys.nowNs() + s * std.time.ns_per_s;
}

/// Put back what the turn's commands changed: each path one of its commands changed goes back as
/// it was before the first command that changed it, except:
/// - a write or edit saved it before that command (that record is older);
/// - it also changed between the turn's commands, or since the turn, and not by a write or edit
///   of the turn (someone else's: an editor, a background job, another session): left alone;
/// - it is new, and the command's first tree left it out (it was there: ignored, a nested
///   repository): left alone;
/// - a guarded file (AGENTS.md, .agents, the git folder) or one the guard moved aside.
fn shellUndo(first: usize, tn: u32, plan: *Plan, out: *Buf) ?usize {
    const a = plan.a;
    var recs: [4096]usize = undefined; // the turn's shell records, oldest first
    var nr: usize = 0;
    var o = first;
    while (o < log.len and nr < recs.len) {
        const r = at(o);
        if (r.turn == tn and r.shell) {
            recs[nr] = o;
            nr += 1;
        }
        o = r.end;
    }
    var nb: [40]u8 = undefined;
    if (!tree(&nb)) return giveUp(plan, out);
    // the turn's writes and edits, by path as git names it
    o = first;
    while (o < log.len) {
        const r = at(o);
        if (r.turn == tn and !r.shell) {
            var rb: [4096]u8 = undefined;
            const e = plan.at(a.dupe(u8, relPath(r.path, &rb)) catch return giveUp(plan, out)) orelse return giveUp(plan, out);
            if (e.write == null) e.write = o;
        }
        o = r.end;
    }
    const d = &plan.d;
    // what each command changed, what changed between them, and what changed since
    var ign_ri: ?usize = null; // the first command that changed a .gitignore
    for (0..nr + 1) |i| {
        const from = if (i == 0) null else at(recs[i - 1]).bytes[40..80];
        const to = if (i < nr) at(recs[i]).bytes[0..40] else &nb;
        if (from) |f| {
            const start = d.len;
            if (!diffInto(d, f, to, deadlineFor(60))) return giveUp(plan, out);
            var pos = start;
            while (nextRaw(d.items(), &pos)) |e| {
                const x = plan.at(e.path) orelse return giveUp(plan, out);
                if (i < nr) x.between = true else x.since = true;
            }
        }
        if (i == nr) break;
        const start = d.len;
        if (!diffInto(d, to, at(recs[i]).bytes[40..80], deadlineFor(60))) return giveUp(plan, out);
        var pos = start;
        while (nextRaw(d.items(), &pos)) |e| {
            if (ign_ri == null and (std.mem.eql(u8, e.path, ".gitignore") or std.mem.endsWith(u8, e.path, "/.gitignore"))) ign_ri = i;
            const x = plan.at(e.path) orelse return giveUp(plan, out);
            if (x.rec == null) x.* = .{ .rec = recs[i], .ri = i, .mode = e.mode, .sha = e.sha, .write = x.write, .between = x.between };
        }
    }
    var lefts: [recs.len]?[]const u8 = @splat(null);
    // decide once per path, in path order
    var items: std.ArrayList(Item) = .empty;
    var it = plan.paths.iterator();
    while (it.next()) |kv| {
        const p = kv.key_ptr.*;
        const e = kv.value_ptr.*;
        const rec = e.rec orelse continue;
        if (plan.done.contains(p)) continue;
        const act: Action = blk: {
            if (e.write) |wo| if (wo < rec) break :blk .skip;
            if (std.mem.indexOf(u8, p, ".awl-refused") != null or guarded(p)) break :blk .guarded;
            if (plan.elsewhere.contains(p)) break :blk .elsewhere;
            if (plan.later.contains(p)) break :blk .changed;
            const missing = isMissing(p);
            if (!missing) {
                if (inList(skipped.items(), p)) break :blk .big;
                if (inList(unread.items(), p)) break :blk .unreadable;
                if (e.write) |wo| switch (since(at(wo))) {
                    .same => {},
                    .changed => break :blk .changed,
                    .unread => break :blk .unsure,
                } else {
                    if (e.between) break :blk .between;
                    if (e.since) break :blk .changed;
                }
            }
            if (std.mem.allEqual(u8, e.sha, '0')) {
                if (missing) break :blk .gone;
                if (lefts[e.ri] == null) {
                    var lb: [700]u8 = undefined;
                    lefts[e.ri] = readAll(a, leftFile(&lb, at(rec))) orelse return giveUp(plan, out);
                }
                break :blk if (covered(lefts[e.ri].?, p)) .existed else .remove;
            }
            break :blk .restore;
        };
        items.append(a, .{ .path = p, .act = act, .mode = e.mode, .sha = e.sha, .ri = e.ri }) catch return giveUp(plan, out);
    }
    std.sort.heap(Item, items.items, {}, struct {
        fn lt(_: void, x: Item, y: Item) bool {
            return std.mem.lessThan(u8, x.path, y.path);
        }
    }.lt);
    // the objects to write back: their sizes first, so the buffer is just big enough
    var want = Buf.init(64 << 20);
    defer want.free();
    for (items.items) |x| if (x.act == .restore) {
        want.add(x.sha);
        want.byte('\n');
    };
    // a .gitignore the turn changed hides what it then made from the trees: those files are named
    // (not removed: they may be someone else's since)
    var ignored = Buf.init(64 << 20);
    defer ignored.free();
    if (ign_ri) |ri| if (!plan.again) {
        if (runGit(&.{ "ls-files", "-z", "-o", "-i", "--exclude-standard" }, null, &ignored, deadlineFor(60)) != 0) return giveUp(plan, out);
        if (lefts[ri] == null) {
            var lb: [700]u8 = undefined;
            lefts[ri] = readAll(a, leftFile(&lb, at(recs[ri]))) orelse return giveUp(plan, out);
        }
    };
    var ib: [700]u8 = undefined;
    var blobs = Buf.init(4096);
    defer blobs.free();
    // kept: the tree now (what undo overwrites) and each command's tree before (what it writes back)
    const changes = for (items.items) |x| {
        if (x.act == .restore or x.act == .remove) break true;
    } else !plan.again;
    if (changes) {
        var refs = Buf.init(1 << 20);
        defer refs.free();
        const ref = .{ sys.wallSec(), linux.getpid(), tn };
        refs.print("update refs/undo/{d}-{d}-{d}-now {s}\n", .{ ref[0], ref[1], ref[2], &nb });
        for (recs[0..nr], 0..) |ro, i| refs.print("update refs/undo/{d}-{d}-{d}-b{d} {s}\n", .{ ref[0], ref[1], ref[2], i, at(ro).bytes[0..40] });
        if (refs.full() or !writeFile(own(&ib, "in"), refs.items(), false) or
            runGit(&.{ "update-ref", "--stdin" }, own(&ib, "in").ptr, null, deadlineFor(60)) != 0) return giveUp(plan, out);
    }
    if (want.len > 0) {
        var sizes = Buf.init(64 << 20);
        defer sizes.free();
        if (want.full() or !writeFile(own(&ib, "in"), want.items(), false) or
            runGit(&.{ "cat-file", "--batch-check" }, own(&ib, "in").ptr, &sizes, deadlineFor(60)) != 0) return giveUp(plan, out);
        var total: usize = 0;
        var lines = std.mem.splitScalar(u8, sizes.items(), '\n');
        while (lines.next()) |l| {
            if (l.len == 0) continue;
            // "<sha> missing": the shadow repository lost it; nothing changes
            const size = std.fmt.parseInt(usize, l[(std.mem.lastIndexOfScalar(u8, l, ' ') orelse l.len - 1) + 1 ..], 10) catch return giveUp(plan, out);
            total += 70 + size;
        }
        if (total > restore_max) {
            out.print("more than {d} MB to put back at once\n", .{restore_max >> 20});
            return giveUp(plan, out);
        }
        blobs = Buf.init(total + 4096);
        if (runGit(&.{ "cat-file", "--batch" }, own(&ib, "in").ptr, &blobs, deadlineFor(120)) != 0) return giveUp(plan, out);
    }
    // removals first: a folder that became a file (or a link) frees its place
    var n: usize = 0;
    for (items.items) |x| switch (x.act) {
        .remove => {
            if (!removeAt(x.path, false)) {
                out.print("could not remove {s}\n", .{asText(x.path)});
                plan.kept += 1;
                continue;
            }
            plan.finished(x.path);
            if (n < list_max) out.print("removed {s} (created by that turn)\n", .{asText(x.path)});
            n += 1;
            // and the folders that held only it, unless they were there (empty: in the left-out list)
            var dp = x.path;
            while (std.mem.lastIndexOfScalar(u8, dp, '/')) |k| {
                dp = dp[0..k];
                if (covered(lefts[x.ri].?, dp) or !removeAt(dp, true)) break;
            }
        },
        .elsewhere => {
            out.print("left alone (changed since in another conversation): {s}\n", .{asText(x.path)});
            plan.kept += 1;
        },
        .gone => {
            out.print("{s} (created by that turn) was already gone\n", .{asText(x.path)});
            plan.finished(x.path);
        },
        .changed, .unsure, .between, .big, .unreadable => {
            const had = !std.mem.allEqual(u8, x.sha, '0');
            const why = switch (x.act) {
                .changed => since_turn,
                .unsure => unread_now,
                .between => "changed between that turn's commands, not by them",
                .big => "over 16 MB, not tracked",
                else => "unreadable during the session, not tracked",
            };
            leftAlone(out, why, x.path, had and x.act != .unsure);
            if (had or x.act == .unsure or plan.later.contains(x.path)) plan.kept += 1 else plan.finished(x.path);
        },
        .existed => {
            out.print("left alone (it was there before that turn, untracked): {s}\n", .{asText(x.path)});
            plan.finished(x.path);
        },
        .guarded => {
            out.print("left alone (guarded): {s}\n", .{asText(x.path)});
            plan.finished(x.path);
        },
        .restore, .skip => {},
    };
    var bpos: usize = 0;
    for (items.items) |x| if (x.act == .restore) {
        const body = nextBlob(blobs.items(), &bpos) orelse {
            out.print("could not restore {s}\n", .{asText(x.path)});
            plan.kept += 1;
            break;
        };
        const put = putBack(x.path, x.mode, body, &modesOf(plan, recs[x.ri]));
        if (put == .failed) {
            out.print("could not restore {s}\n", .{asText(x.path)});
            plan.kept += 1;
            continue;
        }
        plan.finished(x.path);
        if (n < list_max) out.print("restored {s}{s}\n", .{ asText(x.path), if (put == .mode_unknown) " (its permissions are not known: only you can read it now)" else "" });
        n += 1;
    };
    if (n > list_max) out.print("and {d} more\n", .{n - list_max});
    var named: usize = 0;
    var ig = std.mem.splitScalar(u8, ignored.items(), 0);
    while (ig.next()) |p| if (p.len > 0 and !covered(lefts[ign_ri.?].?, p)) {
        if (named < list_max) out.print("left in place (new since that turn's command changed a .gitignore that ignores it): {s}\n", .{asText(p)});
        named += 1;
    };
    if (named > list_max) out.print("and {d} more left in place\n", .{named - list_max});
    return n;
}

const restore_max = 256 << 20; // bytes one undo puts back at once

fn guarded(rel: []const u8) bool {
    var ab: [4200]u8 = undefined;
    const p = std.fmt.bufPrint(&ab, "{s}/{s}", .{ work, rel }) catch return true;
    return sandbox.guardedPath(p) or sandbox.userHidden(p); // never written or removed by undo
}

fn readAll(a: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const fd = sys.open(path, .{ .CLOEXEC = true }, 0) catch return null;
    defer sys.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) != .SUCCESS) return null;
    const b = a.alloc(u8, st.size) catch return null;
    var got: usize = 0;
    while (got < b.len) {
        const k = sys.read(fd, b[got..]) catch return null;
        if (k == 0) return null;
        got += k;
    }
    return b;
}

fn giveUp(plan: *const Plan, out: *Buf) ?usize {
    out.print("could not undo what commands changed in that turn ({s}); {s}\n", .{ if (shell == .off) shell_why else "git failed", if (plan.without) "/undo tries it again" else "nothing was changed. /undo tries it again, and undoes the rest of that turn if it still fails" });
    return null;
}

fn isMissing(rel: []const u8) bool {
    var ab: [4200]u8 = undefined;
    var st: linux.Statx = undefined;
    const p = std.fmt.bufPrintZ(&ab, "{s}/{s}", .{ work, rel }) catch return false;
    return linux.errno(linux.statx(linux.AT.FDCWD, p, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) == .NOENT;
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

const t = std.testing;

fn fakeWrite(path: []const u8, parts: []const []const u8, was: ?Was, _: *Buf) bool {
    const fd = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, if (was) |w| w.file else 0o644) catch return false;
    if (was) |w| _ = linux.fchmod(fd, w.file);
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
    const new = try std.fmt.bufPrint(&nb, "{s}/new\nrestored x\x1b[2J", .{dir});
    var tmp = Buf.init(4096);
    defer tmp.free();
    _ = fakeWrite(a, &.{"one\n"}, null, &tmp);

    newTurn(); // turn 1: a.txt one -> two
    try t.expect(snapshot(a));
    _ = fakeWrite(a, &.{"two\n"}, null, &tmp);
    newTurn(); // turn 2: a.txt two -> three (saved once), new.txt created
    try t.expect(snapshot(a));
    _ = fakeWrite(a, &.{"three\n"}, null, &tmp);
    try t.expect(snapshot(a));
    _ = fakeWrite(a, &.{"four\n"}, null, &tmp);
    try t.expect(snapshot(new));
    _ = fakeWrite(new, &.{"x"}, null, &tmp);

    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("two\n", try sys.readFile(a, &rb));
    try t.expectError(error.NotFound, sys.readFile(new, &rb));
    try t.expect(std.mem.indexOf(u8, out.items(), "\nrestored x") == null);
    try t.expect(std.mem.indexOf(u8, out.items(), "/new restored x [2J (created by that turn)\n") != null);
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectEqualStrings("one\n", try sys.readFile(a, &rb));
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    newTurn();
    try t.expect(snapshot(a));
    out.reset();
    try t.expectEqual(@as(usize, 0), undo(&struct {
        fn f(_: []const u8, _: []const []const u8, _: ?Was, o: *Buf) bool {
            o.add("cannot write b\nrestored c");
            return false;
        }
    }.f, &out));
    try t.expect(std.mem.endsWith(u8, out.items(), "/a.txt: cannot write b restored c\n"));
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, a), 0);
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, dir), linux.AT.REMOVEDIR);
}

test "each conversation undoes its own turns, and leaves what another changed since" {
    log.reset();
    const saved = session.path;
    defer session.path = saved;
    var pb: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&pb, "/tmp/awl-undo-two-{d}", .{linux.getpid()});
    var zb: [80]u8 = undefined;
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, dir), 0o755);
    defer _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, dir), linux.AT.REMOVEDIR);
    var ab: [96]u8 = undefined;
    var bb: [96]u8 = undefined;
    const a = try std.fmt.bufPrint(&ab, "{s}/a", .{dir});
    const b = try std.fmt.bufPrint(&bb, "{s}/b", .{dir});
    defer for ([_][]const u8{ a, b }) |p| {
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, p), 0);
    };
    var out = Buf.init(4096);
    defer out.free();
    const edit = struct {
        fn f(p: []const u8, text: []const u8, o: *Buf) !void {
            try t.expect(snapshot(p) and fakeWrite(p, &.{text}, null, o));
        }
    }.f;
    session.path = "/s/one.jsonl";
    newTurn();
    try edit(a, "1", &out);
    newTurn();
    try edit(a, "2", &out);
    try edit(b, "2", &out);
    const one = newest();
    session.path = "/s/two.jsonl";
    try t.expect(newest() == 0 and elsewhere());
    newTurn();
    try edit(a, "3", &out);
    session.path = "/s/one.jsonl";
    try t.expectEqual(one, newest());
    out.reset();
    var rb: [64]u8 = undefined;
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expect(std.mem.indexOf(u8, out.items(), "left alone (changed since in another conversation): ") != null);
    try t.expectEqualStrings("3", try sys.readFile(a, &rb));
    try t.expectError(error.NotFound, sys.readFile(b, &rb));
    session.path = "/s/two.jsonl";
    try t.expectEqual(@as(usize, 1), undoFrom(1, &fakeWrite, &out));
    try t.expectEqualStrings("2", try sys.readFile(a, &rb));
    const was = conversation();
    newTurn();
    try edit(b, "4", &out);
    session.path = "/s/two-rewound.jsonl";
    goesOnHere(was, turn);
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    session.path = "/s/one.jsonl";
    try t.expect(!elsewhere());
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectEqualStrings("1", try sys.readFile(a, &rb));
    try t.expectError(error.NotFound, sys.readFile(b, &rb));
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectError(error.NotFound, sys.readFile(a, &rb));
}

test "an undo overwrites only what awl left in the file: a retry, a turn before it, a command between" {
    var f = Fix{};
    try f.init("left");
    defer f.deinit();
    var out = Buf.init(8192);
    defer out.free();
    var pb: [200]u8 = undefined;
    var rb: [64]u8 = undefined;
    const p = f.path("x", &pb);
    const write = struct {
        fn change(path: []const u8, text: []const u8, o: *Buf) !void {
            try t.expect(snapshot(path) and fakeWrite(path, &.{text}, null, o));
            wrote(path);
        }
    }.change;
    for ([_]bool{ true, false }) |tracked| {
        shell = if (tracked) .on else .off;
        shell_said = true;
        f.sh("printf mine >x");
        newTurn();
        try write(p, "one", &out);
        shellBefore();
        f.sh("printf command >x");
        shellAfter();
        f.sh("printf later >x");
        newTurn();
        try write(p, "two", &out);
        f.sh("printf 'by hand' >x");
        out.reset();
        for (0..2) |_| try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
        try t.expectEqualStrings("by hand", try f.read("x", &rb));
        try t.expect(std.mem.indexOf(u8, out.items(), "x · move it away, then /undo puts back what it was\n") != null);
        for ([_][]const u8{ "later", "mine" }) |text| {
            f.sh("rm x");
            try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
            try t.expectEqualStrings(text, try f.read("x", &rb));
        }
        try t.expect(newest() == 0 and undo(&fakeWrite, &out) == 0);
        newTurn();
        try write(p, "one", &out);
        shellBefore();
        f.sh("printf command >x");
        shellAfter();
        try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
        try t.expectEqualStrings("mine", try f.read("x", &rb));
    }
}

test "a deleted conversation holds no file back, and its fork can undo the turns it was copied with" {
    var f = Fix{};
    try f.init("deleted");
    defer f.deinit();
    const saved = session.path;
    defer session.path = saved;
    var out = Buf.init(8192);
    defer out.free();
    var bufs: [4][200]u8 = undefined;
    f.sh("printf '{\"role\":\"user\",\"content\":\"hi\"}\\n' | tee one-deleted.jsonl two-deleted.jsonl >three-deleted.jsonl; touch empty-deleted.jsonl; printf mine >x");
    const one = f.path("one-deleted.jsonl", &bufs[0]);
    const two = f.path("two-deleted.jsonl", &bufs[1]);
    const three = f.path("three-deleted.jsonl", &bufs[2]);
    const x = f.path("x", &bufs[3]);
    session.path = one;
    newTurn();
    const first = turn;
    try t.expect(snapshot(x) and fakeWrite(x, &.{"one"}, null, &out));
    try t.expect(undoableOnlyIn(one) and !undoableOnlyIn(two));
    var eb: [200]u8 = undefined;
    session.path = f.path("empty-deleted.jsonl", &eb);
    goesOnHere(idOf(one), 0);
    try t.expect(mine(first) and undoableOnlyIn(one));
    session.path = one;
    forked(one, two);
    forked(two, three);
    try t.expect(!undoableOnlyIn(one));
    session.path = three;
    try t.expect(!mine(first) and !deletedElsewhere());
    f.sh("rm one-deleted.jsonl");
    try t.expect(!mine(first) and !undoableOnlyIn(three) and !undoableOnlyIn(two));
    session.path = two;
    try t.expect(mine(first) and ofDeleted(first));
    session.path = three;
    f.sh("rm two-deleted.jsonl");
    try t.expect(mine(first) and undoableOnlyIn(three));
    session.path = "/s/other.jsonl";
    newTurn();
    try t.expect(!mine(first) and !deletedElsewhere());
    f.sh("rm three-deleted.jsonl");
    try t.expect(deletedElsewhere());
}

test "after a rewind both the kept conversation and the one that goes on can undo the turns before it" {
    log.reset();
    const saved = session.path;
    defer session.path = saved;
    session.path = "/s/kept.jsonl";
    const kept = conversation();
    newTurn();
    const first = turn;
    newTurn();
    session.path = "/s/rewound.jsonl";
    goesOnHere(kept, first);
    newTurn();
    const again = conversation();
    try t.expect(mine(first) and mine(first + 1) and mine(turn) and told(first) and !told(first + 1) and told(turn));
    session.path = "/s/rewound-again.jsonl";
    goesOnHere(again, first);
    try t.expect(mine(first + 1) and mine(turn) and told(first) and !told(first + 1) and !told(turn));
    session.path = "/s/kept.jsonl";
    try t.expect(mine(first) and mine(first + 1) and !mine(turn) and told(first + 1) and !told(turn));
    session.path = "/s/other.jsonl";
    try t.expect(!mine(first) and !mine(turn));
}

test "an undo that left files alone can be repeated for them, and puts nothing back a second time" {
    var f = Fix{};
    try f.init("again");
    defer f.deinit();
    const saved = session.path;
    defer session.path = saved;
    var out = Buf.init(8192);
    defer out.free();
    var pb: [200]u8 = undefined;
    var rb: [64]u8 = undefined;
    const S = struct {
        fn write(g: *Fix, name: []const u8, text: []const u8, o: *Buf) !void {
            var nb: [200]u8 = undefined;
            const p = g.path(name, &nb);
            try t.expect(snapshot(p) and fakeWrite(p, &.{text}, null, o));
        }
        fn command(g: *Fix, cmd: []const u8) void {
            shellBefore();
            g.sh(cmd);
            shellAfter();
        }
    };
    for ([_]bool{ false, true }) |rewound| {
        f.sh("printf mine >notes; printf mine >cmd; printf mine >old; rm -f new made");
        session.path = "/s/one.jsonl";
        newTurn();
        const from = turn;
        try S.write(&f, "old", "one", &out);
        newTurn();
        try S.write(&f, "notes", "one", &out);
        try S.write(&f, "new", "one", &out);
        S.command(&f, "printf one >cmd; printf one >made");
        session.path = "/s/two.jsonl";
        newTurn();
        try S.write(&f, "notes", "two", &out);
        S.command(&f, "printf two >cmd");
        session.path = "/s/one.jsonl";
        out.reset();
        if (rewound) {
            try t.expectEqual(@as(usize, 3), undoFrom(from, &fakeWrite, &out));
        } else {
            try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
            try t.expectEqualStrings("one", try f.read("old", &rb));
            try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
        }
        try t.expectEqual(@as(usize, 2), std.mem.count(u8, out.items(), "left alone (changed since in another conversation): "));
        try t.expect(!f.has("new") and !f.has("made"));
        try t.expectEqualStrings("mine", try f.read("old", &rb));
        f.sh("printf later >new; printf later >old; printf later >made");
        out.reset();
        try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
        try t.expectEqual(@as(usize, 2), std.mem.count(u8, out.items(), "left alone (changed since in another conversation): "));
        session.path = "/s/two.jsonl";
        try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
        try t.expectEqualStrings("one", try f.read("notes", &rb));
        session.path = "/s/one.jsonl";
        out.reset();
        try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
        try t.expectEqualStrings("mine", try f.read("notes", &rb));
        try t.expectEqualStrings("mine", try f.read("cmd", &rb));
        for ([_][]const u8{ "new", "old", "made" }) |name| try t.expectEqualStrings("later", try f.read(name, &rb));
        try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
        try t.expect(newest() == 0 and !isHeld(from) and !isHeld(from + 1));
    }
    f.sh("mkdir -p d; printf mine >d/x");
    newTurn();
    const p = f.path("d/x", &pb);
    try t.expect(snapshot(p) and fakeWrite(p, &.{"one"}, null, &out));
    const no = struct {
        fn write(_: []const u8, _: []const []const u8, _: ?Was, o: *Buf) bool {
            o.add("disk full");
            return false;
        }
    }.write;
    try t.expectEqual(@as(usize, 0), undo(&no, &out));
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectEqualStrings("mine", try f.read("d/x", &rb));
}

test "skipDir: /, the home folder and a folder holding awl's state are not tracked" {
    try t.expect(skipDir("/", "/home/u", "/s") != null);
    try t.expect(skipDir("/home/u", "/home/u/", "/s") != null);
    try t.expect(skipDir("/home", "/home/u", "/home/u/.local/state/awl/sessions") != null);
    try t.expect(skipDir("/home/u/p", "/home/u", "/home/u/.local/state/awl/sessions") == null);
    try t.expect(skipDir("/home/u/pp", "/home/u", "/home/u/p") == null);
}

test "diff-tree and cat-file output, covered, excludeLine and plainPath" {
    const z = "0000000000000000000000000000000000000000";
    const d = ":100644 100755 " ++ "a" ** 40 ++ " " ++ "b" ** 40 ++ " M\x00a.txt\x00:000000 100644 " ++ z ++ " " ++ "c" ** 40 ++ " A\x00sub/new\x00";
    var pos: usize = 0;
    const e1 = nextRaw(d, &pos).?;
    try t.expectEqualStrings("100644", e1.mode);
    try t.expectEqualStrings("a" ** 40, e1.sha);
    try t.expectEqualStrings("a.txt", e1.path);
    const e2 = nextRaw(d, &pos).?;
    try t.expectEqualStrings("sub/new", e2.path);
    try t.expectEqualStrings(z, e2.sha);
    try t.expect(nextRaw(d, &pos) == null);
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
    pre: []const u8 = "", // run in it first, then AWL_SANDBOX_HIDE read
    fn init(f: *Fix, name: []const u8) !void {
        f.d = try std.fmt.bufPrint(&f.b, "/tmp/awl-undo-{d}-{s}", .{ linux.getpid(), name });
        var cb: [400]u8 = undefined;
        shTest(try std.fmt.bufPrintZ(&cb, "rm -rf {s} {s}.state; mkdir -p {s}", .{ f.d, f.d, f.d }));
        if (f.pre.len > 0) { // files AWL_SANDBOX_HIDE names are there before it is read, as it needs
            f.sh(f.pre);
            var hb: [4400]u8 = undefined;
            _ = sandbox.findHidden(&hb);
        }
        @memcpy(work_b[0..f.d.len], f.d);
        work_b[f.d.len] = 0;
        work = work_b[0..f.d.len :0];
        git = sys.systemTool("git", &git_b) orelse return error.SkipZigTest;
        log.reset();
        skipped.reset();
        skipped_said = 0;
        unread.reset();
        first_snap = true;
        last_tree_ok = false;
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
    fn expectMode(f: *Fix, name: []const u8, mode: u32) !void {
        var pb: [200]u8 = undefined;
        var zb: [200]u8 = undefined;
        var st: linux.Statx = undefined;
        try t.expectEqual(.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, f.path(name, &pb)), 0, .{ .MODE = true }, &st)));
        try t.expectEqual(mode, st.mode & 0o7777);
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
    _ = fakeWrite(f.path("both.txt", &pb), &.{"edited\n"}, null, &tmp);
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

test "permissions: what a command deleted or made again comes back no wider than it was, its folders too" {
    var f = Fix{};
    try f.init("perm");
    defer f.deinit();
    f.sh("umask 022; echo secret >key; chmod 600 key; echo a >again; chmod 640 again; echo b >open; echo c >tool; chmod 700 tool; echo d >wide; chmod 666 wide; " ++
        "echo e >read; chmod 400 read; mkdir -p priv/sub team; echo f >priv/sub/f; chmod 700 priv; echo g >team/g; chmod 2775 team; ln -s key link");
    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 9), f.turnUndo("rm -rf key open tool wide read priv team link; umask 022; rm again; echo x >again", &out));
    try t.expect(std.mem.indexOf(u8, out.items(), "permissions") == null);
    for ([_]struct { []const u8, u32 }{
        .{ "key", 0o600 },  .{ "again", 0o640 },    .{ "open", 0o644 },       .{ "tool", 0o700 },  .{ "wide", 0o666 },   .{ "read", 0o400 },
        .{ "priv", 0o700 }, .{ "priv/sub", 0o755 }, .{ "priv/sub/f", 0o644 }, .{ "team", 0o2775 }, .{ "team/g", 0o644 },
    }) |x| f.expectMode(x[0], x[1]) catch |e| {
        std.debug.print("{s}\n", .{x[0]});
        return e;
    };
}

test "permissions: a file an edit saved and a command then deleted comes back with its own, its folder too" {
    var f = Fix{};
    try f.init("perm-edit");
    defer f.deinit();
    f.sh("umask 022; mkdir priv; echo secret >priv/key; chmod 600 priv/key; chmod 700 priv; echo a >again; chmod 600 again");
    var tmp = Buf.init(4096);
    defer tmp.free();
    var pb: [200]u8 = undefined;
    newTurn();
    for ([_][]const u8{ "priv/key", "again" }) |n| {
        try t.expect(snapshot(f.path(n, &pb)));
        _ = fakeWrite(f.path(n, &pb), &.{"edited\n"}, null, &tmp);
    }
    shellBefore();
    f.sh("umask 022; rm -rf priv again; echo x >again");
    shellAfter();
    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("secret\n", try f.read("priv/key", &rb));
    try f.expectMode("priv/key", 0o600);
    try f.expectMode("priv", 0o700);
    try f.expectMode("again", 0o600);
}

test "permissions: a saved file's folders count together, the ones above the project not" {
    var f = Fix{};
    try f.init("perm-folders");
    defer f.deinit();
    f.sh("umask 022; mkdir -p a/b/c; chmod 750 a; chmod 705 a/b; chmod 700 .");
    try t.expectEqual(@as(u16, 0o700), foldersMode("a/b/c/f"));
    try t.expectEqual(@as(u16, 0o750), foldersMode("a/f"));
    try t.expectEqual(@as(u16, 0o777), foldersMode("f"));
    try t.expectEqual(@as(u16, 0o700), foldersMode("gone/f"));
    var pb: [200]u8 = undefined;
    try t.expectEqual(@as(u16, 0o755), foldersMode(f.path("a/b/c/f", &pb)));
}

test "permissions: when they were not recorded, a deleted file comes back for its owner only, and undo says so" {
    var f = Fix{};
    try f.init("perm-none");
    defer f.deinit();
    f.sh("mkdir d; echo one >d/gone; echo secret >again; echo c >tool; chmod 700 tool; chmod 600 again");
    newTurn();
    shellBefore();
    f.sh("umask 022; rm -r d again; echo x >again; echo x >tool; chmod 755 tool; rm -f ../$(basename $PWD).state/undo/*/s-*-modes-*");
    shellAfter();
    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 3), undo(&fakeWrite, &out));
    try f.expectMode("d/gone", 0o600);
    try f.expectMode("d", 0o700);
    try f.expectMode("again", 0o600);
    try f.expectMode("tool", 0o700);
    const says = " (its permissions are not known: only you can read it now)\n";
    try t.expectEqualStrings("restored again" ++ says ++ "restored d/gone" ++ says ++ "restored tool" ++ says, out.items());
}

test "1: git never runs in a nested repository, even with a gitlink left in the index" {
    var f = Fix{};
    try f.init("nested");
    defer f.deinit();
    var cb: [600]u8 = undefined;
    f.sh(try std.fmt.bufPrint(&cb, "mkdir sub && cd sub && git init -q && echo x >x && git add x && git -c user.name=t -c user.email=t@t commit -qm m && git config core.fsmonitor ': >{s}/ran; false'", .{f.d}));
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
    _ = fakeWrite(odd, &.{"edited\n"}, null, &tmp);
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

test "R2: a file made unreadable between turns is left out, not written back with its old bytes" {
    var f = Fix{};
    try f.init("stale");
    defer f.deinit();
    f.sh("echo v1 >x");
    var tb: [40]u8 = undefined;
    try t.expect(tree(&tb)); // an earlier turn (or session) recorded x
    f.sh("sleep 1; echo v2-user >x; chmod 000 x"); // the user, between turns
    var out = Buf.init(8192);
    defer out.free();
    _ = f.turnUndo("chmod 644 x", &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("v2-user\n", try f.read("x", &rb));
}

test "R3: what changes between a turn's commands, not by them, is left alone" {
    var f = Fix{};
    try f.init("between");
    defer f.deinit();
    f.sh("echo one >a.txt");
    newTurn();
    shellBefore();
    f.sh("echo cmd >>a.txt; echo cmd >b.txt");
    shellAfter();
    f.sh("echo user-edit >a.txt; echo user-new >notes.txt"); // the user's editor, between two commands
    shellBefore();
    f.sh("echo cmd2 >c.txt");
    shellAfter();
    var out = Buf.init(8192);
    defer out.free();
    try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("user-edit\n", try f.read("a.txt", &rb));
    try t.expect(f.has("notes.txt") and !f.has("b.txt") and !f.has("c.txt"));
}

test "a file named two ways in one turn is saved once: /undo puts back the turn's start" {
    log.reset();
    var db: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-undo-{d}-alias", .{linux.getpid()});
    var zb: [96]u8 = undefined;
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, dir), 0o755);
    var ab: [96]u8 = undefined;
    const a = try std.fmt.bufPrint(&ab, "{s}/a.txt", .{dir});
    var qb: [96]u8 = undefined;
    const dot = try std.fmt.bufPrint(&qb, "{s}/./a.txt", .{dir});
    var lb: [96]u8 = undefined;
    const link = try std.fmt.bufPrint(&lb, "{s}/l.txt", .{dir});
    var lz: [96]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&lz, link), 0);
    _ = linux.symlinkat("a.txt", linux.AT.FDCWD, sys.z(&lz, link));
    defer {
        var cz: [96]u8 = undefined;
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&cz, link), 0);
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&cz, a), 0);
        _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&cz, dir), linux.AT.REMOVEDIR);
    }
    var tmp = Buf.init(4096);
    defer tmp.free();
    _ = fakeWrite(a, &.{"v0\n"}, null, &tmp);

    newTurn();
    try t.expect(snapshot(a));
    _ = fakeWrite(a, &.{"v1\n"}, null, &tmp);
    try t.expect(snapshot(dot));
    _ = fakeWrite(dot, &.{"v2\n"}, null, &tmp);
    try t.expect(snapshot(link));
    _ = fakeWrite(link, &.{"v3\n"}, null, &tmp);
    // relative to the working directory, as the model usually names it
    @memcpy(work_b[0..dir.len], dir);
    work_b[dir.len] = 0;
    work = work_b[0..dir.len :0];
    try t.expect(snapshot("a.txt"));

    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out)); // one record: a.txt as the turn found it
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("v0\n", try sys.readFile(a, &rb));
}

test "R5: command, write, command back: the file is as before the turn, not as the write found it" {
    var f = Fix{};
    try f.init("cwc");
    defer f.deinit();
    f.sh("echo v0 >p.txt");
    var tmp = Buf.init(4096);
    defer tmp.free();
    var pb: [200]u8 = undefined;
    newTurn();
    shellBefore();
    f.sh("echo v1 >p.txt");
    shellAfter();
    try t.expect(snapshot(f.path("p.txt", &pb)));
    _ = fakeWrite(f.path("p.txt", &pb), &.{"v2\n"}, null, &tmp);
    shellBefore();
    f.sh("echo v0 >p.txt; echo z >other.txt");
    shellAfter();
    var out = Buf.init(4096);
    defer out.free();
    _ = undo(&fakeWrite, &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("v0\n", try f.read("p.txt", &rb));
    try t.expect(!f.has("other.txt"));
}

test "R6: a guarded file the guard moved aside stays moved aside" {
    var f = Fix{};
    try f.init("guard");
    defer f.deinit();
    f.sh("echo good >AGENTS.md");
    const saved = .{ sandbox.enforce, sandbox.root };
    sandbox.enforce = true;
    sandbox.root = work;
    defer sandbox.enforce = saved[0];
    defer sandbox.root = saved[1];
    newTurn();
    shellBefore();
    // a command rewrote AGENTS.md; the guard (sweepGuarded, before the tree after it) moved it aside
    f.sh("echo evil >AGENTS.md; mv AGENTS.md AGENTS.md.awl-refused; echo y >b.txt");
    shellAfter();
    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expect(!f.has("AGENTS.md") and f.has("AGENTS.md.awl-refused") and !f.has("b.txt"));
}

test "rewind goes on past a turn whose commands could not be undone" {
    var f = Fix{};
    try f.init("rewind");
    defer f.deinit();
    f.sh("echo one >a.txt");
    var tmp = Buf.init(4096);
    defer tmp.free();
    var pb: [200]u8 = undefined;
    newTurn();
    const from = turn;
    try t.expect(snapshot(f.path("a.txt", &pb)));
    _ = fakeWrite(f.path("a.txt", &pb), &.{"two\n"}, null, &tmp);
    newTurn();
    shellBefore();
    f.sh("echo new >b.txt");
    shellAfter();
    const saved = git;
    git = "/nonexistent/git";
    defer git = saved;
    var out = Buf.init(4096);
    defer out.free();
    _ = undoFrom(from, &fakeWrite, &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("one\n", try f.read("a.txt", &rb)); // the older turn was undone
    try t.expectEqual(@as(u32, 0), newest());
}

test "a turn that git could not undo is undone once git works again, by /undo and after a rewind" {
    var f = Fix{};
    try f.init("gitback");
    defer f.deinit();
    const works = git;
    defer git = works;
    var out = Buf.init(8192);
    defer out.free();
    var pb: [200]u8 = undefined;
    var rb: [64]u8 = undefined;
    for (0..4) |how| {
        shell = .on;
        f.sh("printf mine >cmd; printf mine >both; printf mine >file; printf mine >old");
        newTurn();
        const from = turn;
        try t.expect(snapshot(f.path("old", &pb)));
        f.sh("printf one >old");
        newTurn();
        shellBefore();
        f.sh("printf one >cmd; printf one >both");
        shellAfter();
        for ([_][]const u8{ "both", "file" }) |name| try t.expect(snapshot(f.path(name, &pb)));
        f.sh("printf two >both; printf two >file");
        git = "/nonexistent/git";
        out.reset();
        if (how == 2) {
            try t.expectEqual(@as(usize, 3), undoFrom(from, &fakeWrite, &out));
        } else {
            try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
            try t.expectEqualStrings("two", try f.read("file", &rb));
            if (how > 0) try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
        }
        if (how > 0) {
            try t.expectEqualStrings("one", try f.read("cmd", &rb));
            try t.expectEqualStrings("one", try f.read("both", &rb));
            try t.expectEqualStrings("mine", try f.read("file", &rb));
            f.sh("printf later >file");
        }
        if (how == 3) f.sh("printf later >both");
        git = works;
        out.reset();
        try t.expectEqual(@as(usize, if (how == 0) 3 else if (how == 3) 1 else 2), undo(&fakeWrite, &out));
        try t.expectEqualStrings("mine", try f.read("cmd", &rb));
        try t.expectEqualStrings(if (how == 3) "later" else "mine", try f.read("both", &rb));
        try t.expectEqualStrings(if (how == 0) "mine" else "later", try f.read("file", &rb));
        try t.expectEqual(@as(usize, if (how == 2) 0 else 1), undo(&fakeWrite, &out));
        try t.expectEqualStrings("mine", try f.read("old", &rb));
        try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
        try t.expectEqual(how == 3, isHeld(from + 1));
    }
    const saved = session.path;
    defer session.path = saved;
    session.path = "/s/one.jsonl";
    log.reset();
    f.sh("printf mine >file");
    newTurn();
    try t.expect(snapshot(f.path("file", &pb)));
    f.sh("printf one >file");
    session.path = "/s/two.jsonl";
    newTurn();
    shell = .on;
    shellBefore();
    f.sh("printf two >other");
    shellAfter();
    session.path = "/s/one.jsonl";
    git = "/nonexistent/git";
    out.reset();
    for (0..2) |_| try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, out.items(), "what another conversation changed since is not known"));
    try t.expectEqualStrings("one", try f.read("file", &rb));
    git = works;
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectEqualStrings("mine", try f.read("file", &rb));
}

test "what a first tree leaves out is kept in the shadow repository, not in the undo log" {
    var f = Fix{};
    try f.init("leftlog");
    defer f.deinit();
    f.sh("echo 'ign*/' >.gitignore; i=0; while [ $i -lt 300 ]; do mkdir ign$i; echo x >ign$i/f; i=$((i+1)); done");
    newTurn();
    shellBefore();
    try t.expectEqual(@as(usize, hdr_len + 84), log.len);
}

test "with the undo log full a file is not saved, and no record is cut short" {
    const kept = log;
    defer log = kept;
    var f = Fix{};
    try f.init("full");
    defer f.deinit();
    f.sh("echo one >a.txt");
    var pb: [200]u8 = undefined;
    for ([_][]const u8{ "a.txt", "none.txt" }) |n| {
        const p = f.path(n, &pb);
        for ([_]usize{ 1, 5, hdr_len, hdr_len + 1, hdr_len + p.len - 1, hdr_len + p.len }) |room| {
            log = Buf.init(4096);
            defer log.free();
            newTurn();
            const before = log.cap - room;
            var hdr: [hdr_len]u8 = @splat(0);
            std.mem.writeInt(u32, hdr[0..4], turn, .little);
            hdr[4] = 1;
            std.mem.writeInt(u32, hdr[7..11], @intCast(before - hdr_len), .little);
            log.add(&hdr);
            _ = log.extend(before - hdr_len);
            newTurn();
            const fits = room == hdr_len + p.len and std.mem.eql(u8, n, "none.txt");
            try t.expectEqual(fits, snapshot(p));
            try t.expectEqual(if (fits) log.cap else before, log.len);
            try t.expectEqual(if (fits) turn else turn - 1, newest());
        }
    }
}

test "a session hands its index to the next one, and leftovers of a session that is gone are removed" {
    var f = Fix{};
    try f.init("handover");
    defer f.deinit();
    f.sh("echo one >a.txt; echo two >b.txt");
    var tb: [40]u8 = undefined;
    try t.expect(tree(&tb));
    var pb: [700]u8 = undefined;
    try t.expect(sys.exists(inShadow(&pb, "index")) and sys.exists(own(&pb, "index")));
    try t.expect(writeFile(inShadow(&pb, "s-1-exclu"), "x", false) and writeFile(inShadow(&pb, "s-1-index"), "x", false));
    _ = linux.unlink(own(&pb, "index"));
    sys.close(lock_fd);
    var sb: [128]u8 = undefined;
    setup(try std.fmt.bufPrint(&sb, "{s}.state", .{f.d}));
    try t.expect(shell == .on and !sys.exists(inShadow(&pb, "s-1-exclu")) and !sys.exists(inShadow(&pb, "s-1-index")));
    var o = Buf.init(4096);
    defer o.free();
    try t.expectEqual(@as(?u8, 0), runGit(&.{ "ls-files", "-z" }, null, &o, sys.nowNs() + std.time.ns_per_s));
    try t.expectEqualStrings("a.txt\x00b.txt\x00", o.items());
}

test "a snapshot over its time limit stops tracking for this session only" {
    var f = Fix{};
    try f.init("slow");
    defer f.deinit();
    var pb: [200]u8 = undefined;
    var cb: [400]u8 = undefined;
    const fake = f.path("slowgit", &pb);
    shTest(try std.fmt.bufPrintZ(&cb, "printf '#!/bin/sh\\nexec /bin/sleep 5\\n' >{s}; chmod +x {s}", .{ fake, fake }));
    const saved = git;
    var gb: [200]u8 = undefined;
    git = try std.fmt.bufPrintZ(&gb, "{s}", .{fake});
    first_snap = false;
    var tb: [40]u8 = undefined;
    try t.expect(!tree(&tb) and shell == .off);
    try t.expect(std.mem.indexOf(u8, shell_why, "too long") != null);
    git = saved;
    var sb: [128]u8 = undefined;
    setup(try std.fmt.bufPrint(&sb, "{s}.state", .{f.d})); // the next session
    try t.expectEqual(.on, shell);
}

test "X1: a file in a folder made unreadable between turns is left out, not written back with its old bytes" {
    var f = Fix{};
    try f.init("x1");
    defer f.deinit();
    f.sh("mkdir d; echo v1 >d/x");
    var tb: [40]u8 = undefined;
    try t.expect(tree(&tb));
    f.sh("sleep 1; echo v2-user >d/x; chmod 000 d");
    var out = Buf.init(8192);
    defer out.free();
    _ = f.turnUndo("chmod 755 d", &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("v2-user\n", try f.read("d/x", &rb));
}

test "X4: a file a command made unreadable is left alone and named" {
    var f = Fix{};
    try f.init("x4");
    defer f.deinit();
    f.sh("echo v1 >a; echo v1 >b");
    var out = Buf.init(8192);
    defer out.free();
    newTurn();
    shellBefore();
    f.sh("chmod 000 a; echo v2 >b; chmod 000 b");
    shellAfter();
    f.sh("chmod 644 a; echo user-after-turn >a");
    _ = undo(&fakeWrite, &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("user-after-turn\n", try f.read("a", &rb));
    try t.expect(std.mem.indexOf(u8, out.items(), "left alone (unreadable during the session, not tracked): a · move it away, then /undo puts back what it was\n") != null);
    // b: made unreadable after its first tree, so its write is the command's (left alone too)
    f.sh("chmod 644 b");
    try t.expectEqualStrings("v2\n", try f.read("b", &rb));
}

test "X6: a blob missing from the shadow repository: nothing changes" {
    var f = Fix{};
    try f.init("x6");
    defer f.deinit();
    f.sh("echo v1-unique-x6 >a.txt");
    var out = Buf.init(8192);
    defer out.free();
    newTurn();
    shellBefore();
    f.sh("echo v2 >a.txt; echo new >b.txt");
    shellAfter();
    var cb: [600]u8 = undefined;
    f.sh(try std.fmt.bufPrint(&cb, "h=$(printf 'v1-unique-x6\\n' | GIT_DIR={s} git hash-object --stdin); rm -f {s}/objects/${{h%${{h#??}}}}/${{h#??}}", .{ shadow, shadow }));
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("v2\n", try f.read("a.txt", &rb));
    try t.expect(f.has("b.txt"));
}

test "a first snapshot over its time limit, before any command ran, skips the folder for a day" {
    var f = Fix{};
    try f.init("firstslow");
    defer f.deinit();
    var pb: [200]u8 = undefined;
    var cb: [400]u8 = undefined;
    const fake = f.path("slowgit", &pb);
    shTest(try std.fmt.bufPrintZ(&cb, "printf '#!/bin/sh\\nexec /bin/sleep 5\\n' >{s}; chmod +x {s}", .{ fake, fake }));
    const saved = .{ git, first_ms };
    defer git, first_ms = saved;
    var gb: [200]u8 = undefined;
    git = try std.fmt.bufPrintZ(&gb, "{s}", .{fake});
    first_ms = 300;
    first_snap = true;
    var tb: [40]u8 = undefined;
    try t.expect(!tree(&tb) and shell == .off);
    git = saved[0];
    var sb: [128]u8 = undefined;
    setup(try std.fmt.bufPrint(&sb, "{s}.state", .{f.d})); // the next session
    try t.expectEqual(.off, shell);
    var qb: [700]u8 = undefined;
    shTest(try std.fmt.bufPrintZ(&cb, "touch -d '2 days ago' {s}", .{inShadow(&qb, "too-big")}));
    setup(try std.fmt.bufPrint(&sb, "{s}.state", .{f.d})); // a day later
    try t.expectEqual(.on, shell);
}

test "refs/undo keeps what undo overwrote, as it was at undo time, and what it wrote back" {
    var f = Fix{};
    try f.init("keep");
    defer f.deinit();
    f.sh("echo v1 >k");
    var tmp = Buf.init(4096);
    defer tmp.free();
    var pb: [200]u8 = undefined;
    newTurn();
    shellBefore();
    f.sh("echo v2 >k");
    shellAfter();
    try t.expect(snapshot(f.path("k", &pb)));
    _ = fakeWrite(f.path("k", &pb), &.{"edited-after-command\n"}, null, &tmp);
    var out = Buf.init(4096);
    defer out.free();
    _ = undo(&fakeWrite, &out);
    var o = Buf.init(1 << 20);
    defer o.free();
    try t.expectEqual(@as(?u8, 0), runGit(&.{ "for-each-ref", "--format=%(refname) %(objectname)", "refs/undo/" }, null, &o, sys.nowNs() + 5 * std.time.ns_per_s));
    var rb: [128]u8 = undefined;
    var lines = std.mem.splitScalar(u8, o.items(), '\n');
    var now: []const u8 = "";
    var before: []const u8 = "";
    while (lines.next()) |l| if (l.len > 41) {
        if (std.mem.endsWith(u8, l[0 .. l.len - 41], "-now")) now = l[l.len - 40 ..];
        if (std.mem.endsWith(u8, l[0 .. l.len - 41], "-b0")) before = l[l.len - 40 ..];
    };
    var bb: [128]u8 = undefined;
    const bref = try std.fmt.bufPrintZ(&bb, "{s}:k", .{before});
    const ref = try std.fmt.bufPrintZ(&rb, "{s}:k", .{now});
    var o2 = Buf.init(4096);
    defer o2.free();
    try t.expectEqual(@as(?u8, 0), runGit(&.{ "cat-file", "-p", bref }, null, &o2, sys.nowNs() + 5 * std.time.ns_per_s));
    try t.expectEqualStrings("v1\n", o2.items());
    o.reset();
    try t.expectEqual(@as(?u8, 0), runGit(&.{ "cat-file", "-p", ref }, null, &o, sys.nowNs() + 5 * std.time.ns_per_s));
    try t.expectEqualStrings("edited-after-command\n", o.items());
}

test "files a turn's new .gitignore hides are named, not left behind silently" {
    var f = Fix{};
    try f.init("ign");
    defer f.deinit();
    f.sh("echo a >a.txt; echo old >old.log; echo '*.log' >.gitignore");
    var out = Buf.init(8192);
    defer out.free();
    newTurn();
    shellBefore();
    f.sh("mkdir notes; echo n >notes/new.txt; echo '*.txt' >>.gitignore");
    shellAfter();
    _ = undo(&fakeWrite, &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("*.log\n", try f.read(".gitignore", &rb));
    try t.expect(std.mem.indexOf(u8, out.items(), "left in place (new since that turn's command changed a .gitignore that ignores it): notes/new.txt\n") != null);
    try t.expect(std.mem.indexOf(u8, out.items(), "old.log") == null and std.mem.indexOf(u8, out.items(), ": a.txt") == null);
}

test "a folder a command replaced with a file comes back whole (its files are not unreadable)" {
    var f = Fix{};
    try f.init("r3");
    defer f.deinit();
    f.sh("mkdir d; echo keep-x >d/x; echo keep-y >d/y");
    var out = Buf.init(8192);
    defer out.free();
    _ = f.turnUndo("rm -r d; echo now-a-file >d", &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("keep-x\n", try f.read("d/x", &rb));
    try t.expectEqualStrings("keep-y\n", try f.read("d/y", &rb));
}

test "a folder a command replaced with a link to an unreadable folder comes back" {
    var f = Fix{};
    try f.init("r4");
    defer f.deinit();
    var cb: [600]u8 = undefined;
    defer shTest(std.fmt.bufPrintZ(&cb, "chmod 755 {s}.locked; rm -rf {s}.locked", .{ f.d, f.d }) catch unreachable);
    f.sh(try std.fmt.bufPrint(&cb, "mkdir d; echo keep-x >d/x; mkdir -p {s}.locked/x; chmod 000 {s}.locked", .{ f.d, f.d }));
    var out = Buf.init(8192);
    defer out.free();
    var lb: [600]u8 = undefined;
    _ = f.turnUndo(try std.fmt.bufPrint(&lb, "rm -r d; ln -s {s}.locked d", .{f.d}), &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("keep-x\n", try f.read("d/x", &rb));
}

test "probe: an error on the way other than gone (here: no descriptor left) is unreadable, not gone" {
    var f = Fix{};
    try f.init("probe");
    defer f.deinit();
    f.sh("mkdir d; echo x >d/x");
    try t.expect(probe("d/x") == .small);
    try t.expect(probe("nothere/x") == .gone and probe("d/x/y") == .gone);
    // the lowest free descriptor: work's gets it, the folder's would need the next one
    const lowest: i32 = @intCast(linux.dup(0));
    sys.close(lowest);
    var old: linux.rlimit = undefined;
    _ = linux.getrlimit(.NOFILE, &old);
    var low = old;
    low.cur = @intCast(lowest + 1);
    _ = linux.setrlimit(.NOFILE, &low);
    const r = probe("d/x");
    _ = linux.setrlimit(.NOFILE, &old);
    try t.expectEqual(.unreadable, r);
}

pub fn fileTest(path: []const u8, text: []const u8) !void {
    session.mkdirs(std.fs.path.dirname(path).?);
    try std.testing.expect(writeFile(path, text, false));
}

pub fn shTest(cmd: [*:0]const u8) void {
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cmd };
    const pid = linux.fork();
    if (pid == 0) {
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        _ = linux.dup2(@intCast(devnull), 0);
        _ = linux.dup2(@intCast(devnull), 1); // the test runner talks to the build on stdout
        const env_ = [_:null]?[*:0]const u8{ "PATH=/usr/bin:/bin", "GIT_CONFIG_GLOBAL=/dev/null", "GIT_CONFIG_NOSYSTEM=1" };
        _ = linux.execve("/bin/sh", &argv, &env_);
        linux.exit_group(127);
    }
    var status: u32 = 0;
    _ = linux.wait4(@intCast(pid), &status, 0, null);
}

fn neverRead(_: []const u8) bool {
    return false;
}
fn readA(p: []const u8) bool {
    return std.mem.eql(u8, p, "a.txt") or std.mem.eql(u8, p, "src/a.py");
}

fn noteAfter(f: *Fix, cmd: []const u8, had: *const fn ([]const u8) bool, out: *Buf) void {
    var before: [40]u8 = undefined;
    noteSnap();
    const ok = copyLast(&before);
    f.sh(cmd);
    noteSnap();
    var after: [40]u8 = undefined;
    if (ok and copyLast(&after)) appendChanges(out, &before, &after, had);
}

test "AWL_CHANGES: create, modify, delete, rename, a file the model read, and over 20 paths" {
    var f = Fix{};
    try f.init("changes");
    defer f.deinit();
    f.sh("printf 'one\\n' >a.txt; printf 'keep\\n' >old.log; printf 'mv me\\n' >from.txt; mkdir src; printf 'x\\n' >src/a.py");
    var out = Buf.init(8192);
    defer out.free();

    noteAfter(&f, "printf 'n\\n' >new.txt", &neverRead, &out);
    try t.expectEqualStrings("\n[changed while it ran: +new.txt]", out.items());

    out.reset();
    noteAfter(&f, "printf 'two\\n' >a.txt", &readA, &out);
    try t.expectEqualStrings("\n[changed while it ran: ~a.txt (you read it)]", out.items());

    out.reset();
    noteAfter(&f, "rm old.log", &neverRead, &out);
    try t.expectEqualStrings("\n[changed while it ran: -old.log]", out.items());

    out.reset();
    noteAfter(&f, "mv from.txt to.txt", &neverRead, &out);
    try t.expectEqualStrings("\n[changed while it ran: from.txt -> to.txt]", out.items());

    out.reset();
    noteAfter(&f, "printf 'y\\n' >src/a.py", &readA, &out);
    try t.expectEqualStrings("\n[changed while it ran: ~src/a.py (you read it)]", out.items());

    out.reset();
    noteAfter(&f, "true", &neverRead, &out);
    try t.expectEqualStrings("", out.items());

    out.reset();
    noteAfter(&f, "i=1; while [ $i -le 25 ]; do echo $i >f$i.txt; i=$((i+1)); done", &neverRead, &out);
    try t.expect(std.mem.startsWith(u8, out.items(), "\n[changed while it ran: +f1.txt, +f10.txt, +f11.txt"));
    try t.expect(std.mem.indexOf(u8, out.items(), ", and 5 more]") != null);
    try t.expectEqual(@as(usize, 20), std.mem.count(u8, out.items(), "+f"));
}

test "AWL_SANDBOX_HIDE: undo leaves hidden paths out of its snapshots and never writes or removes them" {
    var nb: [96]u8 = undefined;
    const saved = .{ sandbox.root, sys.envp };
    var hwb: [4400]u8 = undefined;
    defer {
        sandbox.root = saved[0];
        sys.envp = &.{};
        _ = sandbox.findHidden(&hwb);
        sys.envp = saved[1];
    }
    sandbox.root = try std.fmt.bufPrint(&nb, "/tmp/awl-undo-{d}-hide", .{linux.getpid()});
    sys.envp = &.{"AWL_SANDBOX_HIDE=secret.txt:keys"};
    var f = Fix{ .pre = "echo s1 >secret.txt; mkdir keys; echo k1 >keys/a; echo x1 >x.txt" };
    try f.init("hide");
    defer f.deinit();
    try t.expectEqual(@as(usize, 2), sandbox.hiddenPaths().len);
    var out = Buf.init(4096);
    defer out.free();
    _ = f.turnUndo("echo s2 >secret.txt; rm keys/a; echo k2 >keys/b; echo x2 >x.txt", &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("x1\n", try f.read("x.txt", &rb));
    try t.expectEqualStrings("s2\n", try f.read("secret.txt", &rb));
    try t.expect(f.has("keys/b") and !f.has("keys/a"));
    try t.expect(std.mem.indexOf(u8, out.items(), "secret") == null and std.mem.indexOf(u8, out.items(), "keys") == null);
    var o = Buf.init(4096);
    defer o.free();
    try t.expectEqual(@as(?u8, 0), runGit(&.{"ls-files"}, null, &o, sys.nowNs() + 10 * std.time.ns_per_s));
    try t.expectEqualStrings("x.txt\n", o.items());
}
