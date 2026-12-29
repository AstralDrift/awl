//! /undo: before a turn first changes a file (write, edit), its bytes are saved once;
//! undo puts the newest turn's files back and removes the files that turn created.
//! Shell commands: before a turn's first command, and after each, the working directory is
//! recorded as a tree in a git repository of awl's own (<sessions>/undo/<hash of the path>: its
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

const nobody = std.math.maxInt(u32);
pub const Was = struct { file: u32, folders: u32, uid: u32 = nobody, gid: u32 = nobody };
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
    prompts.add(std.mem.asBytes(&@as([]const u8, "")));
}

var texts = Buf.init(64 << 20);
var prompts = Buf.init(64 << 20);

fn promptOf(tn: u32) *[]const u8 {
    const all: [][]const u8 = @alignCast(std.mem.bytesAsSlice([]const u8, prompts.items()));
    return &all[tn - 1];
}

fn held(text: []const u8) []const u8 {
    const kept = texts.extend(text.len);
    @memcpy(kept, text[0..kept.len]);
    return kept;
}

pub fn turnBegan(prompt: []const u8) void {
    promptOf(turn).* = held(@import("fit.zig").row(prompt, 60));
}

pub var earlier_turn: []const u8 = "";

fn isLast(tn: u32) bool {
    var last = turn;
    while (!mine(last)) last -= 1;
    return tn == last;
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
    return reachedBack(tn, false) or ofDeleted(tn);
}

pub fn told(tn: u32) bool {
    return reachedBack(tn, true);
}

fn reachedBack(tn: u32, in_messages: bool) bool {
    const all = owned();
    if (tn == 0 or tn > all.len) return true;
    var here = conversation();
    const links: []Rewound = @alignCast(std.mem.bytesAsSlice(Rewound, rewinds.items()));
    var k = links.len;
    while (k > 0) {
        if (all[tn - 1] == here) return true;
        k -= 1;
        if (links[k].here != here or (links[k].fork and !gone(links[k].from))) continue;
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

pub fn ofDeleted(tn: u32) bool {
    const all = owned();
    return tn > 0 and tn <= all.len and gone(all[tn - 1]);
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

const undone = std.math.maxInt(u32);

fn drop(tn: u32) void {
    var may_be_pointed_at: usize = 0;
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        if (r.kind == .text and r.turn != tn and r.turn != undone) may_be_pointed_at = r.end;
        off = r.end;
    }
    off = 0;
    var kept: usize = 0;
    while (off < log.len) {
        const r = at(off);
        const out = r.turn == tn or r.turn == undone;
        if (r.end <= may_be_pointed_at) {
            if (out) std.mem.writeInt(u32, log.items()[off..][0..4], undone, .little);
            kept = r.end;
        } else if (!out) {
            std.mem.copyForwards(u8, log.items()[kept..], log.items()[off..r.end]);
            kept += r.end - off;
        }
        off = r.end;
    }
    log.truncate(kept);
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
        if (live(r) and mine(r.turn)) last = r.turn;
        off = r.end;
    }
    return last;
}

/// Shell trees count once commands changed something between them.
fn live(r: Rec) bool {
    return r.turn != undone and r.kind != .left and (r.kind != .shell or !std.mem.eql(u8, r.bytes[0..40], r.bytes[40..80]));
}

/// Undo every turn from `from` on, newest first (rewind). Returns files restored or removed.
pub fn undoFrom(from: u32, write: Write, out: *Buf) usize {
    if (from == 0) return 0;
    notTracked(out);
    var n: usize = 0;
    while (newest() >= from) {
        const tn = newest();
        n += undoTurn(tn, write, out, true);
        if (newest() == tn) break;
    }
    _ = sayMissed(from, out, .forget);
    return n;
}

const Missed = struct { turn: u32, why: []const u8, path: []const u8 = "" };
var missed = Buf.init(16 << 20);
pub const in_background = "it went on in the background";
pub const why_not_kept = "over 16 MB, not readable, or no room left for it";
const text_not_kept = "what was there before awl wrote it could not be kept (" ++ why_not_kept ++ ") and does not come back";
const big_changed = "not recorded (it is or was over 16 MB): new, changed or gone after a command, so it may not be as it was before";

pub fn notRecorded(why: []const u8) void {
    missed.add(std.mem.asBytes(&Missed{ .turn = turn, .why = why }));
}

pub fn notKept(path: []const u8) void {
    var kb: [4096]u8 = undefined;
    missed.add(std.mem.asBytes(&Missed{ .turn = turn, .why = text_not_kept, .path = held(gitName(path, &kb)) }));
}

fn sayMissed(from: u32, out: *Buf, then: enum { forget, keep }) bool {
    const all: []Missed = @alignCast(std.mem.bytesAsSlice(Missed, missed.items()));
    const start = out.len;
    var said: usize = 0;
    var more = false;
    var kept: usize = 0;
    for (all) |m| {
        const told_now = m.turn >= from and mine(m.turn);
        if (!told_now or then == .keep) {
            all[kept] = m;
            kept += 1;
        }
        if (!told_now) continue;
        const line_at = out.len;
        if (m.path.len > 0) out.print("{s}: {s}\n", .{ m.why, asText(m.path) }) else out.print("a command ran that awl did not record ({s}): what it changed may still be there\n", .{m.why});
        const is_said = std.mem.indexOf(u8, out.items()[start..line_at], out.items()[line_at..]) != null;
        if (is_said or said == list_max) out.truncate(line_at) else said += 1;
        more = more or !is_said and said == list_max and out.len == line_at;
    }
    if (more) out.add("and more\n");
    missed.truncate(kept * @sizeOf(Missed));
    return said > 0;
}

pub fn notUndone(from: u32, out: *Buf) void {
    notTracked(out);
    _ = sayMissed(from, out, .keep);
}

const hdr_len = 23;
const Kind = enum(u8) { absent, text, shell, left };
const kind_in_pieces = 4;
const Rec = struct { turn: u32, kind: Kind, was: Was = .{ .file = 0, .folders = 0 }, path: []const u8, bytes: []const u8, end: usize, pieces: bool = false };

fn at(off: usize) Rec {
    const b = log.items();
    const pl = std.mem.readInt(u16, b[off + 5 ..][0..2], .little);
    const n = std.mem.readInt(u32, b[off + 7 ..][0..4], .little);
    const p = off + hdr_len;
    const pieces = b[off + 4] == kind_in_pieces;
    return .{ .turn = std.mem.readInt(u32, b[off..][0..4], .little), .kind = if (pieces) .text else @enumFromInt(b[off + 4]), .pieces = pieces, .was = .{ .file = std.mem.readInt(u16, b[off + 11 ..][0..2], .little), .folders = std.mem.readInt(u16, b[off + 13 ..][0..2], .little), .uid = std.mem.readInt(u32, b[off + 15 ..][0..4], .little), .gid = std.mem.readInt(u32, b[off + 19 ..][0..4], .little) }, .path = b[p .. p + pl], .bytes = b[p + pl .. p + pl + n], .end = p + pl + n };
}

pub fn giveBack(fd: i32, was: Was, perm: u32, out: *Buf) void {
    if (linux.errno(linux.fchown(fd, was.uid, was.gid)) != .SUCCESS) _ = linux.fchown(fd, nobody, was.gid);
    var st: linux.Statx = undefined;
    const look: linux.STATX = .{ .MODE = true, .UID = true, .GID = true };
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, look, &st)) != .SUCCESS) return out.add("its owner and permissions could not be read");
    const other_group = was.gid != nobody and st.gid != was.gid;
    const other_owner = other_group or (was.uid != nobody and st.uid != was.uid);
    var mode = if (other_owner) perm & 0o777 else perm;
    if (other_group) mode &= 0o707 | (mode & 0o7) << 3;
    _ = linux.fchmod(fd, mode);
    _ = linux.statx(fd, "", linux.AT.EMPTY_PATH, look, &st);
    if (other_owner) out.print("its owner and group are {d}:{d} now, not {d}:{d}", .{ st.uid, st.gid, was.uid, was.gid });
    if (st.mode & 0o7777 != was.file) out.print("{s}its permissions are {o} now, not {o}", .{ if (other_owner) "; " else "", st.mode & 0o7777, was.file });
}

const unsure = 0o10000;

pub fn folderNote(folders: u32, out: *Buf) void {
    if (folders & unsure != 0) out.print("{s}its folder was gone: the new one may not have the owner and permissions of the old", .{if (out.len > 0) "; " else ""});
}

fn foldersMode(rel: []const u8) u16 {
    const outside = std.mem.startsWith(u8, rel, "/");
    var both: u16 = 0o777;
    var alike = !outside;
    var first: ?u32 = null;
    for (rel, 0..) |c, i| {
        if (c != '/' or (outside and i != std.mem.lastIndexOfScalar(u8, rel, '/').?)) continue;
        var pb: [8200]u8 = undefined;
        const sep = if (outside or work.len == 0) "" else "/";
        const p = std.fmt.bufPrintZ(&pb, "{s}{s}{s}", .{ if (outside) "" else work, sep, rel[0..@max(i, 1)] }) catch return 0o700;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, p, 0, .{ .MODE = true, .UID = true, .GID = true }, &st)) != .SUCCESS) return 0o700 | unsure;
        if (first == null) first = st.mode;
        if (st.mode != first.? or st.mode & 0o7000 != 0 or st.uid != linux.geteuid() or st.gid != linux.getegid()) alike = false;
        both &= st.mode & 0o777;
    }
    return if (alike and both & 0o700 == 0o700) both else both | unsure;
}

const Sha = [40]u8;
const absent: Sha = @splat('0');

fn shaOf(parts: []const []const u8) Sha {
    var len: usize = 0;
    for (parts) |p| len += p.len;
    var h = startSha(len);
    for (parts) |p| h.update(p);
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

fn startSha(len: u64) std.crypto.hash.Sha1 {
    var h = std.crypto.hash.Sha1.init(.{});
    var b: [32]u8 = undefined;
    h.update(std.fmt.bufPrint(&b, "blob {d}\x00", .{len}) catch unreachable);
    return h;
}

pub fn wrote(path: []const u8, parts: []const []const u8) void {
    const sha = shaOf(parts);
    var kb: [4096]u8 = undefined;
    const key = fullPath(path, &kb);
    if (key.len > std.math.maxInt(u16) or log.cap - log.len < hdr_len + key.len + sha.len) return;
    addHeader(.left, key.len, sha.len, .{ .file = 0, .folders = 0 });
    log.add(key);
    log.add(&sha);
}

fn addHeader(kind: Kind, path_len: usize, len: usize, was: Was) void {
    var hdr: [hdr_len]u8 = undefined;
    std.mem.writeInt(u32, hdr[0..4], turn, .little);
    hdr[4] = @intFromEnum(kind);
    std.mem.writeInt(u16, hdr[5..7], @intCast(path_len), .little);
    std.mem.writeInt(u32, hdr[7..11], @intCast(len), .little);
    std.mem.writeInt(u16, hdr[11..13], @intCast(was.file), .little);
    std.mem.writeInt(u16, hdr[13..15], @intCast(was.folders), .little);
    std.mem.writeInt(u32, hdr[15..19], was.uid, .little);
    std.mem.writeInt(u32, hdr[19..23], was.gid, .little);
    log.add(&hdr);
}

fn commandStarts() void {
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    var newest_of: std.StringArrayHashMapUnmanaged(struct { rec: usize, written: bool }) = .empty;
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        defer off = r.end;
        if (r.turn != turn or r.kind == .shell) continue;
        const g = newest_of.getOrPut(arena.allocator(), r.path) catch return;
        g.value_ptr.* = .{ .rec = off, .written = r.kind == .left or (g.found_existing and g.value_ptr.written) };
    }
    for (newest_of.keys(), newest_of.values()) |path, v| if (v.written and placeOf(path) == .same) {
        _ = save(path, shaIn(at(v.rec)));
    };
}

fn shaIn(r: Rec) Sha {
    return switch (r.kind) {
        .left => r.bytes[0..40].*,
        .text => if (r.pieces) shaOfPieces(piecesOf(r)) else shaOf(&.{r.bytes}),
        else => absent,
    };
}

fn shaOfPieces(list: []align(1) const Piece) Sha {
    var len: usize = 0;
    for (list) |p| len += p.len;
    var h = startSha(len);
    for (list) |p| h.update(log.items()[p.at..][0..p.len]);
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

/// Save `path` as it is now, unless this turn already saved it. Returns false when
/// the file is too large to save (the change still happens).
pub fn snapshot(path: []const u8) bool {
    // One file named two ways in a turn ("a.zig" and its absolute path, "./a.zig", a link to it) is
    // saved once: a second copy, taken after the turn's first change, would be put back last and win.
    var kb: [4096]u8 = undefined;
    const key = fullPath(path, &kb);
    if (std.mem.eql(u8, key, "/nonexistent")) return true;
    if (key.len > std.math.maxInt(u16)) return false;
    var found: ?usize = null;
    var off: usize = 0;
    while (off < log.len) {
        const r = at(off);
        if (r.turn == turn and r.kind != .shell and std.mem.eql(u8, r.path, key)) found = off;
        off = r.end;
    }
    return save(key, if (found) |o| shaIn(at(o)) else null);
}

pub fn mark() usize {
    return log.len;
}

pub fn forget(from: usize) void {
    if (from < log.len and at(from).kind == .absent) removeMade(at(from).path, at(from).was.folders);
    log.truncate(from);
}

fn isSpecial(dfd: i32, name: []const u8) bool {
    var zb: [4097]u8 = undefined;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(dfd, sys.z(&zb, name), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) != .SUCCESS) return false;
    return !linux.S.ISREG(st.mode) and !linux.S.ISLNK(st.mode);
}

fn missingFolders(path: []const u8) u16 {
    var n: u16 = 0;
    var up = std.fs.path.dirname(path) orelse return n;
    while (!sys.exists(up)) : (n += 1) up = std.fs.path.dirname(up) orelse return n;
    return n;
}

fn removeMade(path: []const u8, folders: u32) void {
    var up = path;
    for (0..folders) |_| {
        up = std.fs.path.dirname(up) orelse return;
        const fd = (openFolder(std.fs.path.dirname(up) orelse return) catch return) orelse continue;
        defer sys.close(fd);
        var lb: [256]u8 = undefined;
        switch (linux.errno(linux.unlinkat(fd, leafOf(up, &lb), linux.AT.REMOVEDIR))) {
            .SUCCESS, .NOENT => {},
            else => return,
        }
    }
}

fn save(key: []const u8, known: ?Sha) bool {
    const start = log.len;
    if (log.cap - log.len < hdr_len + key.len) return known != null;
    if (isSpecial(linux.AT.FDCWD, key)) return false;
    // NONBLOCK: a FIFO at this path must not hang the snapshot waiting for a writer
    const fd = sys.open(key, .{ .CLOEXEC = true, .NONBLOCK = true }, 0) catch |e| {
        if (known != null) return true;
        if (e != error.NotFound) return false;
        addHeader(.absent, key.len, 0, .{ .file = 0, .folders = missingFolders(key) });
        log.add(key);
        return true;
    };
    defer sys.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true, .MODE = true, .TYPE = true, .UID = true, .GID = true }, &st)) != .SUCCESS or !linux.S.ISREG(st.mode) or st.size > max_file) return false;
    addHeader(.text, key.len, st.size, .{ .file = st.mode & 0o7777, .folders = foldersMode(inWork(key)), .uid = st.uid, .gid = st.gid });
    log.add(key);
    const dst = log.extend(st.size);
    var got: usize = 0;
    while (got < dst.len) {
        const n = sys.read(fd, dst[got..]) catch 0;
        if (n == 0) break;
        got += n;
    }
    const whole = got == st.size and dst.len == st.size;
    if (!whole or (known != null and std.mem.eql(u8, &known.?, &shaOf(&.{dst})))) log.truncate(start) else keepAsPieces(start);
    return whole;
}

const Piece = extern struct { at: u32, len: u32 };
const pieces_max = 4096;
const block = 64;

fn piecesOf(r: Rec) []align(1) const Piece {
    const end = r.bytes.len - 4;
    const n = std.mem.readInt(u32, r.bytes[end..][0..4], .little);
    return std.mem.bytesAsSlice(Piece, r.bytes[end - n * @sizeOf(Piece) .. end]);
}

fn wholeText(r: Rec, room: *Buf) []const u8 {
    if (!r.pieces) return r.bytes;
    room.reset();
    for (piecesOf(r)) |p| room.add(log.items()[p.at..][0..p.len]);
    return room.items();
}

fn keepAsPieces(start: usize) void {
    const r = at(start);
    const new = r.bytes;
    if (new.len < 1024) return;
    var before: ?Rec = null;
    var off: usize = 0;
    while (off < start) {
        const o = at(off);
        if (o.kind == .text and std.mem.eql(u8, o.path, r.path)) before = o;
        off = o.end;
    }
    var room = Buf.init(max_file);
    defer room.free();
    const old = wholeText(before orelse return, &room);
    const data = r.end - new.len;
    var d = Pieces{ .before = before.?, .data = data, .own = Buf.init(new.len) };
    defer d.own.free();
    defer d.list.free();
    const head = sameStart(old, new);
    const tail = sameEnd(old[head..], new[head..]);
    d.shared(0, head);
    d.middle(old[0 .. old.len - tail], new[head .. new.len - tail], head);
    d.shared(old.len - tail, tail);
    const n: u32 = @intCast(d.list.len / @sizeOf(Piece));
    if (d.many or d.own.len + d.list.len + 4 > new.len / 2) return;
    if (!givesBack(d, new)) return;
    log.items()[start + 4] = kind_in_pieces;
    std.mem.writeInt(u32, log.items()[start + 7 ..][0..4], @intCast(d.own.len + d.list.len + 4), .little);
    log.truncate(data);
    log.add(d.own.items());
    log.add(d.list.items());
    log.add(&std.mem.toBytes(std.mem.nativeToLittle(u32, n)));
}

fn givesBack(d: Pieces, new: []const u8) bool {
    var pos: usize = 0;
    for (std.mem.bytesAsSlice(Piece, d.list.items())) |p| {
        const b = if (p.at >= d.data) d.own.items()[p.at - d.data ..] else log.items()[p.at..];
        if (p.len > new.len - pos or !std.mem.eql(u8, b[0..p.len], new[pos..][0..p.len])) return false;
        pos += p.len;
    }
    return pos == new.len;
}

const Pieces = struct {
    before: Rec,
    data: usize,
    own: Buf,
    list: Buf = Buf.init(pieces_max * @sizeOf(Piece)),
    many: bool = false,
    before_k: usize = 0,
    before_k_at: usize = 0,

    fn add(d: *Pieces, from: usize, len: usize) void {
        if (len == 0) return;
        const list = std.mem.bytesAsSlice(Piece, d.list.items());
        if (list.len > 0) {
            const last = &list[list.len - 1];
            if (last.at + last.len == from) {
                last.len += @intCast(len);
                return;
            }
        }
        d.many = d.many or list.len == pieces_max;
        if (!d.many) d.list.add(std.mem.asBytes(&Piece{ .at = @intCast(from), .len = @intCast(len) }));
    }

    fn only(d: *Pieces, b: []const u8) void {
        d.add(d.data + d.own.len, b.len);
        d.own.add(b);
    }

    fn shared(d: *Pieces, from: usize, len: usize) void {
        if (len == 0) return;
        if (!d.before.pieces) return d.add(d.before.end - d.before.bytes.len + from, len);
        const list = piecesOf(d.before);
        if (from < d.before_k_at) {
            d.before_k = 0;
            d.before_k_at = 0;
        }
        var pos = from;
        while (true) {
            const p = list[d.before_k];
            if (pos < d.before_k_at + p.len) {
                const skip = pos - d.before_k_at;
                const n = @min(from + len - pos, p.len - skip);
                d.add(p.at + skip, n);
                pos += n;
                if (pos == from + len) return;
            }
            d.before_k_at += p.len;
            d.before_k += 1;
        }
    }

    fn middle(d: *Pieces, old: []const u8, new: []const u8, head: usize) void {
        var in_list: usize = 0;
        if (old.len - head >= block and new.len >= block) {
            const size = std.math.ceilPowerOfTwoAssert(usize, (old.len - head) / block * 2);
            var mem = Buf.init(size * 4);
            defer mem.free();
            const slots: []u32 = @alignCast(std.mem.bytesAsSlice(u32, mem.extend(size * 4)));
            var b = head + (old.len - head) / block * block;
            while (b > head) {
                b -= block;
                slots[slotOf(hashOf(old[b..][0..block]), size)] = @intCast(b + 1);
            }
            var i: usize = 0;
            var h = hashOf(new[0..block]);
            while (true) {
                const c = slots[slotOf(h, size)];
                if (c > 0) {
                    var from: usize = c - 1;
                    var len = sameStart(old[from..], new[i..]);
                    if (len >= block) {
                        while (i > in_list and from > 0 and new[i - 1] == old[from - 1]) : (len += 1) {
                            i -= 1;
                            from -= 1;
                        }
                        d.only(new[in_list..i]);
                        d.shared(from, len);
                        i += len;
                        in_list = i;
                        if (d.many or i + block > new.len) break;
                        h = hashOf(new[i..][0..block]);
                        continue;
                    }
                }
                if (i + block >= new.len) break;
                h = h *% hash_mul +% new[i + block] -% hash_leaves *% new[i];
                i += 1;
            }
        }
        d.only(new[in_list..]);
    }
};

fn sameStart(a: []const u8, b: []const u8) usize {
    const max = @min(a.len, b.len);
    var n: usize = 0;
    while (n + 8 <= max and std.mem.readInt(u64, a[n..][0..8], .little) == std.mem.readInt(u64, b[n..][0..8], .little)) n += 8;
    while (n < max and a[n] == b[n]) n += 1;
    return n;
}

fn sameEnd(a: []const u8, b: []const u8) usize {
    const max = @min(a.len, b.len);
    var n: usize = 0;
    while (n + 8 <= max and std.mem.readInt(u64, a[a.len - n - 8 ..][0..8], .little) == std.mem.readInt(u64, b[b.len - n - 8 ..][0..8], .little)) n += 8;
    while (n < max and a[a.len - n - 1] == b[b.len - n - 1]) n += 1;
    return n;
}

const hash_mul: u32 = 0x01000193;
const hash_leaves = blk: {
    var m: u32 = 1;
    for (0..block) |_| m *%= hash_mul;
    break :blk m;
};

fn hashOf(b: *const [block]u8) u32 {
    var h: u32 = 0;
    for (b) |c| h = h *% hash_mul +% c;
    return h;
}

fn slotOf(h: u32, size: usize) usize {
    return (h *% 0x9E3779B1 >> 7) & (size - 1);
}

/// Undo the newest turn that changed files. Lists what happened in `out`; returns the
/// number of files restored or removed (0: nothing to undo). When git fails before anything
/// changed, nothing changes and the turn stays (see shellUndo).
pub fn undo(write: Write, out: *Buf) usize {
    earlier_turn = "";
    notTracked(out);
    const tn = newest();
    const passed_over = sayMissed(tn + 1, out, .forget);
    nothing_there = tn == 0 and !passed_over;
    if (passed_over) return stopsBefore(tn, out);
    if (tn == 0) return 0;
    const n = undoTurn(tn, write, out, false);
    if (n > 0 and !isLast(tn)) earlier_turn = promptOf(tn).*;
    const next = newest();
    if (next == tn) return n;
    _ = sayMissed(if (n > 0) tn else next + 1, out, .forget);
    return if (n > 0) n else stopsBefore(next, out);
}

fn stopsBefore(tn: u32, out: *Buf) usize {
    out.add(if (tn > 0) "nothing was undone: /undo again undoes the turn before it\n" else "nothing was undone\n");
    return 0;
}

pub var nothing_there = false;
var git_failed: u32 = 0;

pub fn notTracked(out: *Buf) void {
    if (shell == .off and !shell_said) {
        out.print("(changes made by commands are not tracked in this session: {s})\n", .{shell_why});
        shell_said = true;
    }
    for (bigFiles()[big_said..]) |b| out.print("not tracked (over 16 MB): {s}\n", .{asText(b.path)});
    big_said = bigFiles().len;
    if (unread.len > unread_said) {
        var it = std.mem.splitScalar(u8, unread.items()[unread_said .. unread.len - 1], 0);
        var n: usize = 0;
        while (it.next()) |p| : (n += 1) if (n < list_max) out.print("not tracked (commands cannot read it): {s}\n", .{asText(p)});
        if (n > list_max) out.print("and {d} more\n", .{n - list_max});
        unread_said = unread.len;
    }
}

fn undoTurn(tn: u32, write: Write, out: *Buf, at_once: bool) usize {
    var first: usize = 0;
    while (at(first).turn != tn) first = at(first).end;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const lines: [3]usize = @splat(std.mem.count(u8, out.items(), "\n"));
    var plan = Plan{ .a = arena.allocator(), .out = out, .lines = lines };
    defer plan.free();
    plan.read(first, tn, true) catch |e| {
        const why = if (e == error.TooMuch) std.fmt.comptimePrint("more than {d} MB to put back at once", .{restore_max >> 20}) else "git failed";
        if (!at_once and git_failed != tn) {
            git_failed = tn;
            out.print("could not undo what commands changed in that turn ({s}); nothing was changed. /undo tries it again, and undoes the rest of that turn if it still fails\n", .{why});
            return 0;
        }
        git_failed = tn;
        out.print("could not undo what commands changed in that turn ({s}): that stays as it is\n", .{why});
        plan.free();
        plan = .{ .a = arena.allocator(), .out = out, .lines = lines };
        plan.read(first, tn, false) catch {
            out.add("could not undo that turn: no memory left; nothing was changed\n");
            return 0;
        };
    };
    shellRemove(&plan);
    writesUndo(&plan, first, tn, .absent, write);
    shellPut(&plan);
    writesUndo(&plan, first, tn, .text, write);
    plan.keepMet();
    plan.saysRest();
    if (plan.stuck) {
        out.add("awl holds the texts of that turn until it exits: /undo tries that turn again\n");
        return plan.n;
    }
    // each command's list of what its first tree left out
    var off = first;
    while (off < log.len) {
        const r = at(off);
        if (r.kind == .shell and r.turn == tn) {
            var lb: [700]u8 = undefined;
            _ = linux.unlink(leftFile(&lb, r));
            _ = linux.unlink(modesFile(&lb, r));
        }
        off = r.end;
    }
    drop(tn);
    return plan.n;
}

fn writesUndo(plan: *Plan, first: usize, tn: u32, kind: Kind, write: Write) void {
    var made: std.ArrayList(usize) = .empty;
    var tmp = Buf.init(4096);
    defer tmp.free();
    var room = Buf.init(max_file);
    defer room.free();
    var off = first;
    while (off < log.len) {
        const r = at(off);
        defer off = r.end;
        if (r.turn != tn or r.kind != kind) continue;
        const rel = inWork(r.path);
        const x = plan.paths.getPtr(rel).?;
        if (x.write != off) continue;
        const bytes = if (r.kind == .text) wholeText(r, &room) else "";
        var pb: [4097]u8 = undefined;
        const name = sys.z(&pb, r.path);
        const place = placeOf(r.path);
        var nb: [4400]u8 = undefined;
        const to = if (place == .elsewhere) movedTo(r.path, &nb) else r.path;
        if (r.kind == .text and place != .elsewhere) if (x.rec) |c| {
            if (!guarded(rel)) if (openParent(rel, c, plan)) |fd| sys.close(fd);
        };
        const folder = openFolder(std.fs.path.dirname(to) orelse "/") catch |e| {
            plan.stays(rel, e, "", if (r.kind == .text) bytes else null, false);
            continue;
        };
        defer if (folder) |fd| sys.close(fd);
        var lb: [256]u8 = undefined;
        const leaf = leafOf(to, &lb);
        if (place == .elsewhere and (folder == null or inWork(to).len == to.len or sandbox.guardedPath(to) or plan.paths.contains(inWork(to)) or !holds(folder.?, leaf, x.left))) {
            if (r.kind == .text) plan.stays(rel, error.Failed, "its folder is a link now", bytes, false) else if (sys.exists(name)) plan.left("left alone (its folder is a link now)", rel) else plan.gone(rel);
            continue;
        }
        if (r.kind == .absent) {
            if (folder) |fd| plan.removed(rel, x, fd, leaf) else plan.gone(rel);
            if (r.was.folders > 0 and place == .same) made.append(plan.a, off) catch removeMade(r.path, r.was.folders);
            continue;
        }
        const copy = if (folder) |fd| plan.keepNow(rel, x, fd, leaf) catch |e| {
            plan.stays(rel, e, "", bytes, false);
            continue;
        } else "";
        if (folder) |fd| if (place == .link) {
            _ = linux.unlinkat(fd, leaf, 0);
        };
        tmp.reset();
        if (write(to, &.{bytes}, r.was, &tmp)) plan.did("restored", rel, x, tmp.items(), copy) else {
            if (copy.len > 0) tmp.print("; a copy of what was there{s}: {s}", .{ asLink(x.copied_link), copy });
            plan.stays(rel, error.Failed, tmp.items(), bytes, false);
        }
    }
    while (made.pop()) |o| removeMade(at(o).path, at(o).was.folders);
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
const env_index = 2;
var lock_fd: i32 = -1; // shared while the session runs; a session that gets it alone prunes
var big_files = Buf.init(64 << 20);
var big_said: usize = 0;
var unread = Buf.init(1 << 20);
var unread_said: usize = 0;
/// For tests: runs between opening a file's folder and acting in it.
var race_hook: ?*const fn () void = null;

var stop_is_news = false;
const git_error = "git could not snapshot the working directory";

pub fn tracks() bool {
    return shell == .on;
}

pub fn stopNews() ?[]const u8 {
    if (!stop_is_news) return null;
    stop_is_news = false;
    shell_said = true;
    return shell_why;
}

fn stopShell(why: []const u8) void {
    stop_is_news = stop_is_news or shell == .on;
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
    dropOldCopies();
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

fn seed() bool {
    var pb: [700]u8 = undefined;
    const has_the_last_sessions_index = sys.exists(own(&pb, "index"));
    if (has_the_last_sessions_index) return false;
    var top: []const u8 = work;
    var db: [4200]u8 = undefined;
    const dotgit = while (top.len > 1) : (top = std.fs.path.dirname(top) orelse return false) {
        const g = std.fmt.bufPrint(&db, "{s}/.git", .{top}) catch return false;
        if (sys.exists(g)) break g;
    } else return false;
    var ob: [4096]u8 = undefined;
    var cb: [4096]u8 = undefined;
    var fb: [4200]u8 = undefined;
    const gitdir = sandbox.gitPointer(dotgit, "gitdir: ", top, &ob) orelse dotgit;
    const common = sandbox.gitPointer(std.fmt.bufPrint(&fb, "{s}/commondir", .{gitdir}) catch return false, "", gitdir, &cb) orelse gitdir;
    const packs = std.fmt.bufPrintZ(&fb, "{s}/objects/pack", .{common}) catch return false;
    has_pack = false;
    eachEntry(packs, struct {
        fn f(_: i32, name: []const u8) void {
            if (std.mem.endsWith(u8, name, ".pack")) has_pack = true;
        }
    }.f);
    if (!has_pack) return false;
    session.mkdirs(inShadow(&pb, "seed"));
    const only_packs = inShadow(&pb, "seed/pack");
    const seeded_before = linux.errno(linux.symlink(packs, only_packs)) != .SUCCESS;
    if (seeded_before) return false;
    const copied = copyPacked(top, gitdir);
    if (!copied) _ = linux.unlink(only_packs);
    return copied;
}

var has_pack = false;

fn copyPacked(top: []const u8, gitdir: []const u8) bool {
    const deadline = sys.nowNs() + first_ms * 2 / 5 * std.time.ns_per_ms;
    const saved = env;
    defer env = saved;
    var pb: [700]u8 = undefined;
    var to: [700]u8 = undefined;
    var ab: [800]u8 = undefined;
    const slot = for (&env, 0..) |e, i| {
        if (e == null) break i;
    } else return false;
    env[slot] = (std.fmt.bufPrintZ(&ab, "GIT_ALTERNATE_OBJECT_DIRECTORIES={s}", .{inShadow(&pb, "seed")}) catch return false).ptr;
    var list = Buf.init(256 << 20);
    defer list.free();
    {
        const own_index = env[env_index];
        defer env[env_index] = own_index;
        var ib: [4200]u8 = undefined;
        env[env_index] = (std.fmt.bufPrintZ(&ib, "GIT_INDEX_FILE={s}/index", .{gitdir}) catch return false).ptr;
        if (runGit(&.{ "ls-files", "-s", "-z" }, null, &list, deadline) != 0) return false;
    }
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var asked: std.AutoHashMapUnmanaged(Sha, void) = .empty;
    var ask = Buf.init(64 << 20);
    defer ask.free();
    var it = std.mem.splitScalar(u8, list.items(), 0);
    while (it.next()) |e| {
        if (e.len < 51 or e[49] != '\t' or !inWorkOf(top, e[50..])) continue;
        const g = asked.getOrPut(a, e[7..47].*) catch return false;
        if (!g.found_existing) ask.print("{s}\n", .{e[7..47]});
    }
    var want = Buf.init(64 << 20);
    defer want.free();
    var o = Buf.init(128 << 20);
    defer o.free();
    const rounds_of_delta_bases = 10;
    const few = 100 * (@sizeOf(Sha) + 1);
    for (0..if (hidesIn(top)) 1 else rounds_of_delta_bases) |_| {
        if (ask.len < few and want.len > 0) break;
        o.reset();
        if (ask.full() or !writeFile(own(&pb, "in"), ask.items(), false) or
            runGit(&.{ "cat-file", "--batch-check=%(objectname) %(deltabase) %(objectsize)" }, own(&pb, "in").ptr, &o, deadline) != 0) return false;
        ask.reset();
        var lines = std.mem.tokenizeScalar(u8, o.items(), '\n');
        while (lines.next()) |l| {
            const missing = l.len < 83;
            if (missing) continue;
            const size = std.fmt.parseInt(u64, l[82..], 10) catch continue;
            if (size > max_file) continue;
            want.print("{s}\n", .{l[0..40]});
            const base = l[41..81].*;
            if (std.mem.eql(u8, &base, &absent)) continue;
            const g = asked.getOrPut(a, base) catch return false;
            if (!g.found_existing) ask.print("{s}\n", .{&base});
        }
    }
    return want.len > 0 and !want.full() and writeFile(own(&pb, "in"), want.items(), false) and
        runGit(&.{ "-c", "pack.compression=1", "pack-objects", "-q", "--window=0", "--delta-base-offset", inShadow(&to, "objects/pack/pack").ptr }, own(&pb, "in").ptr, null, deadline) == 0;
}

fn hidesIn(top: []const u8) bool {
    for (sandbox.hiddenPaths()) |h| if (h.len > top.len + 1 and std.mem.startsWith(u8, h, top) and h[top.len] == '/') return true;
    return false;
}

fn inWorkOf(top: []const u8, path: []const u8) bool {
    if (work.len > top.len and !(std.mem.startsWith(u8, path, work[top.len + 1 ..]) and path.len > work.len - top.len - 1 and path[work.len - top.len - 1] == '/')) return false;
    for (sandbox.hiddenPaths()) |h| {
        if (h.len <= top.len + 1 or !std.mem.startsWith(u8, h, top) or h[top.len] != '/') continue;
        const rel = h[top.len + 1 ..];
        if (std.mem.startsWith(u8, path, rel) and (path.len == rel.len or path[rel.len] == '/')) return false;
    }
    return true;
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
            var zb: [300]u8 = undefined;
            if (expired(name)) _ = linux.unlinkat(dfd, sys.z(&zb, name), 0);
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
            removeTree(dfd, sys.z(&zb, name));
        }
    }.f);
}

fn eachEntry(dir: []const u8, f: *const fn (i32, []const u8) void) void {
    const dfd = sys.open(dir, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return;
    defer sys.close(dfd);
    eachIn(dfd, f);
}

fn eachIn(dfd: i32, f: *const fn (i32, []const u8) void) void {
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

fn spawnWait(dir: i32, argv: []const [*:0]const u8) void {
    var av: [8:null]?[*:0]const u8 = @splat(null);
    for (argv, 0..) |a, i| av[i] = a;
    const pid = linux.fork();
    if (pid == 0) {
        sys.unblockAll();
        if (linux.errno(linux.fchdir(dir)) == .SUCCESS) _ = linux.execve(av[0].?, &av, &.{null});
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
var git_errors: u32 = 0;
const git_errors_max = 3;
const more_tries = 2;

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
    const code: ?u8 = if (failed or !linux.W.IFEXITED(status)) null else linux.W.EXITSTATUS(status);
    if (code == null or code.? > 128) { // git leaves its lock when killed; the index is this session's own
        var lb: [700]u8 = undefined;
        _ = linux.unlink(own(&lb, "index.lock"));
    }
    return code;
}

var store_most: u64 = 2 << 30;
const measure_every = 16;
var measured: u32 = 0;
var free_when_measured: u64 = 0;

fn leastFree(disk: u64) u64 {
    return @min(500 << 20, disk / 10);
}

const Disk = struct { size: u64, free: u64 };
var disk_of_a_test: ?Disk = null;

fn stateDisk() ?Disk {
    if (disk_of_a_test) |disk| return disk;
    var zb: [700]u8 = undefined;
    var st: [32]u64 = undefined;
    if (linux.errno(linux.syscall2(.statfs, @intFromPtr(sys.z(&zb, shadow).ptr), @intFromPtr(&st))) != .SUCCESS) return null;
    const block_size, const blocks, const free_blocks, const fragment_size = .{ st[1], st[2], st[4], st[9] };
    const unit = if (fragment_size > 0) fragment_size else block_size;
    return .{ .size = blocks *| unit, .free = free_blocks *| unit };
}

fn diskFull() ?[]const u8 {
    const disk = stateDisk() orelse return null;
    return if (disk.free < leastFree(disk.size)) "the disk with awl's state folder is almost full" else null;
}

fn storeFull() ?[]const u8 {
    const free = (stateDisk() orelse return null).free;
    defer measured +%= 1;
    if (measured % measure_every != 0 and free +| store_most / 8 > free_when_measured) return null;
    free_when_measured = free;
    var o = Buf.init(4096);
    defer o.free();
    if (runGit(&.{ "count-objects", "-v" }, null, &o, sys.nowNs() + next_ms * std.time.ns_per_ms) != 0) return null;
    var kib: u64 = 0;
    var lines = std.mem.tokenizeScalar(u8, o.items(), '\n');
    while (lines.next()) |l| for ([_][]const u8{ "size: ", "size-pack: ", "size-garbage: " }) |key| if (std.mem.startsWith(u8, l, key)) {
        kib += std.fmt.parseInt(u64, l[key.len..], 10) catch 0;
    };
    return if (kib << 10 > store_most) "what awl keeps for /undo of this folder is over 2 GB; a new session here cleans it up, once no other awl is open in this folder" else null;
}

fn tree(tb: *[40]u8) bool {
    // the git sandbox first: its start (up to 20 s) is not the snapshot's time
    if (sandbox.on) if (sandbox.gitReady(shadow)) |why| {
        stopShell(why);
        return false;
    };
    if (first_snap) if (diskFull()) |why| {
        stopShell(why);
        return false;
    };
    const before_seed = sys.nowNs();
    const start = if (first_snap and seed()) before_seed else sys.nowNs();
    timed_out = false;
    const deadline = start + @as(u64, if (first_snap) first_ms else next_ms) * std.time.ns_per_ms;
    const was_first = first_snap;
    var git_gave_an_error = false;
    var o = Buf.init(4096);
    defer o.free();
    var pb: [700]u8 = undefined;
    var qb: [700]u8 = undefined;
    if (leaveOut(deadline, false)) {
        // exit 1: a file it could not read (no permission) is left out
        var add = runGit(&.{ "add", "-A", "--ignore-errors" }, null, null, deadline);
        for (0..more_tries) |_| if (add != null and add.? > 1) {
            git_gave_an_error = true;
            add = runGit(&.{ "add", "-A", "--ignore-errors" }, null, null, deadline);
        };
        if (add != null and add.? <= 1 and (add.? == 0 or leaveOut(deadline, true)) and runGit(&.{"write-tree"}, null, &o, deadline) == 0) {
            const h = std.mem.trimEnd(u8, o.items(), "\n");
            if (h.len == 40) {
                @memcpy(tb, h);
                @memcpy(&last_tree, h);
                last_tree_ok = true;
                first_snap = false;
                git_errors = 0;
                // the next session starts from this index (a hard link, renamed into place)
                _ = linux.unlink(own(&qb, "next"));
                if (linux.errno(linux.link(own(&pb, "index"), own(&qb, "next"))) == .SUCCESS) _ = linux.rename(own(&qb, "next"), inShadow(&pb, "index"));
                if (diskFull() orelse storeFull()) |why| stopShell(why);
                return true;
            }
        }
    }
    // the session's first snapshot, before any of its commands ran (none could have made it
    // slow): sessions in the next day skip this folder rather than wait as long
    const too_slow = timed_out and !git_gave_an_error;
    if (was_first and too_slow and git_errors == 0) _ = writeFile(inShadow(&pb, "too-big"), "", false);
    last_tree_ok = false;
    git_errors += 1;
    if (too_slow) stopShell("a snapshot of the working directory took too long (it is too big)") else if (diskFull()) |why| stopShell(why) else if (git_errors >= git_errors_max) stopShell(git_error);
    if (shell == .off) _ = linux.unlink(own(&pb, "index"));
    return false;
}

fn deniedWithoutCaps(p: []const u8) bool {
    var ab: [4200]u8 = undefined;
    var st: linux.Statx = undefined;
    const path = std.fmt.bufPrintZ(&ab, "{s}/{s}", .{ work, p }) catch return false;
    if (linux.errno(linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true, .GID = true }, &st)) != .SUCCESS or !linux.S.ISREG(st.mode)) return false;
    const read: u32 = if (st.uid == linux.geteuid()) 0o400 else if (st.gid == linux.getegid()) 0o040 else 0o004;
    return st.mode & read == 0;
}

/// Before add: nested repositories (never added: a gitlink in the index makes git look inside
/// it), files over 16 MB (not copied on every command) and unreadable files go into this
/// session's excludes, and out of the index if they are in it.
fn leaveOut(deadline: u64, git_failed_some: bool) bool {
    var o = Buf.init(256 << 20);
    defer o.free();
    if (runGit(&.{ "ls-files", "-z", "-t", "-o", "-m", "--exclude-standard" }, null, &o, deadline) != 0) return false;
    var ex = Buf.init(16 << 20);
    defer ex.free();
    var rm = Buf.init(16 << 20);
    defer rm.free();
    var it = std.mem.splitScalar(u8, o.items(), 0);
    while (it.next()) |tagged| {
        if (tagged.len < 3) continue;
        const p = tagged[2..];
        const nested = p[p.len - 1] == '/';
        if (!nested) {
            // unreadable (or its folder is): add would keep the index's old entry for it, and undo
            // would write that back
            const seen_by_awl = probe(p);
            const pr = if (git_failed_some and seen_by_awl == .small and deniedWithoutCaps(p)) .unreadable else seen_by_awl;
            if (pr == .gone or pr == .small) continue;
            rm.add(p);
            rm.byte(0);
            if (pr == .special) continue;
            if (pr == .unreadable and !inList(unread.items(), p)) {
                unread.add(p);
                unread.byte(0);
            }
            const undo_has_its_text = tagged[0] != '?';
            if (pr == .big and !isListed(p)) big_files.add(std.mem.asBytes(&Big{ .path = held(p), .seen = if (undo_has_its_text) lookAt(p) else .{} }));
        }
        if (!excludeLine(&ex, p) or ex.full() or rm.full() or texts.full()) return false;
    }
    var pb: [700]u8 = undefined;
    if (ex.len > 0 and !writeFile(own(&pb, "exclude"), ex.items(), true)) return false;
    if (rm.len == 0) return true;
    if (!writeFile(own(&pb, "in"), rm.items(), false)) return false;
    return runGit(&.{ "update-index", "-z", "--force-remove", "--stdin" }, own(&pb, "in").ptr, null, deadline) == 0;
}

/// A path ls-files named, looked at without following a link on the way (a folder a command
/// replaced with a file or a link is gone, not unreadable).
fn probe(p: []const u8) enum { gone, small, big, unreadable, special } {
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
    if (!linux.S.ISREG(st.mode) and !linux.S.ISLNK(st.mode) and !linux.S.ISDIR(st.mode)) return .special;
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

const Look = struct { size: u64 = 0, sec: i64 = 0, nsec: u32 = 0 };
const Big = struct { path: []const u8, seen: Look };

fn bigFiles() []Big {
    return @alignCast(std.mem.bytesAsSlice(Big, big_files.items()));
}

fn isListed(p: []const u8) bool {
    for (bigFiles()) |b| if (std.mem.eql(u8, b.path, p)) return true;
    return false;
}

fn lookAt(p: []const u8) Look {
    var ab: [8200]u8 = undefined;
    var st: linux.Statx = undefined;
    const path = std.fmt.bufPrintZ(&ab, "{s}/{s}", .{ work, p }) catch return .{};
    if (linux.errno(linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .SIZE = true, .MTIME = true }, &st)) != .SUCCESS) return .{};
    return .{ .size = st.size, .sec = st.mtime.sec, .nsec = st.mtime.nsec };
}

fn lookAtBigFiles(when: enum { before, after }) void {
    for (bigFiles()) |*b| {
        const now = lookAt(b.path);
        if (std.meta.eql(now, b.seen)) continue;
        if (when == .after) missed.add(std.mem.asBytes(&Missed{ .turn = turn, .why = big_changed, .path = b.path }));
        b.seen = now;
    }
}

const Left = std.StringHashMapUnmanaged(void);

fn leftSet(a: std.mem.Allocator, kept_list: []const u8) !Left {
    var set: Left = .empty;
    try set.ensureTotalCapacity(a, @intCast(std.mem.countScalar(u8, kept_list, 0) + 1));
    var it = std.mem.tokenizeScalar(u8, kept_list, 0);
    while (it.next()) |e| set.putAssumeCapacity(e, {});
    return set;
}

/// `p` is in `list` (ls-files -o --directory: what the first tree left out) or under a folder there.
fn covered(list: *const Left, p: []const u8) bool {
    if (list.contains(p)) return true;
    for (p, 1..) |c, k| if (c == '/' and list.contains(p[0..k])) return true;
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
        if (r.turn == tn and r.kind == .shell) found = o;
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
    var was: Was = .{ .file = unsure, .folders = 0 };
    if (linux.errno(linux.statx(dfd, sys.z(&zb, path), linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true, .TYPE = true, .UID = true, .GID = true }, &st)) == .SUCCESS) {
        const link = linux.S.ISLNK(st.mode);
        if (!link and !linux.S.ISDIR(st.mode) and !linux.S.ISREG(st.mode)) return;
        was = .{ .file = st.mode & 0o7777, .folders = 0, .uid = st.uid, .gid = st.gid };
        const usual: u32 = if (linux.S.ISDIR(st.mode) or was.file & 0o100 != 0) 0o777 else 0o666;
        if ((link or was.file == usual & ~mask) and st.uid == linux.geteuid() and st.gid == linux.getegid()) return;
    }
    out.print("{o} {d} {d} {s}\x00", .{ was.file, was.uid, was.gid, path });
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
    unusual: std.StringHashMap(Was),

    fn read(a: std.mem.Allocator, file: []const u8) Modes {
        var m = Modes{ .mask = umask(), .unusual = .init(a) };
        const text = readAll(a, file) orelse return m;
        var it = std.mem.tokenizeScalar(u8, text, 0);
        while (it.next()) |e| {
            var f = std.mem.splitScalar(u8, e, ' ');
            const mode = std.fmt.parseInt(u32, f.first(), 8) catch return m;
            const uid = std.fmt.parseInt(u32, f.next() orelse return m, 10) catch return m;
            const gid = std.fmt.parseInt(u32, f.next() orelse return m, 10) catch return m;
            m.unusual.put(f.rest(), .{ .file = mode, .folders = 0, .uid = uid, .gid = gid }) catch return m;
        }
        m.known = true;
        return m;
    }
    fn of(m: *const Modes, path: []const u8, usual: u32) ?Was {
        if (!m.known) return null;
        const was = m.unusual.get(path) orelse return .{ .file = usual & ~m.mask, .folders = 0, .uid = linux.geteuid(), .gid = linux.getegid() };
        return if (was.file == unsure) null else was;
    }
};

fn modesOf(p: *Plan, rec: usize) Modes {
    if (p.modes.get(rec)) |m| return m;
    var lb: [700]u8 = undefined;
    const m = Modes.read(p.a, modesFile(&lb, at(rec)));
    p.modes.put(p.a, rec, m) catch return m;
    return m;
}

var before_recorded = false;

pub fn shellBefore() void {
    before_recorded = false;
    if (shell == .unknown) shellInit();
    commandStarts();
    if (shell != .on) return;
    var tb: [40]u8 = undefined;
    if (!tree(&tb)) return;
    lookAtBigFiles(.before);
    if (shellRec(turn)) |o| if (!live(at(o)) and std.mem.eql(u8, at(o).bytes[40..80], &tb)) {
        before_recorded = true;
        return;
    };
    var lo = Buf.init(256 << 20);
    defer lo.free();
    const deadline = sys.nowNs() + next_ms * std.time.ns_per_ms;
    if (runGit(&.{ "ls-files", "-z", "-t", "-o", "-c", "--directory" }, null, &lo, deadline) != 0) {
        if (lo.full() or sys.nowNs() >= deadline) stopShell("git could not list what the snapshot leaves out");
        return;
    }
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
    const rec = Rec{ .turn = turn, .kind = .shell, .path = "", .bytes = &bytes, .end = 0 };
    if (!writeFile(leftFile(&lb, rec), lo.items()[0..w], false)) return stopShell(diskFull() orelse "could not write to the shadow repository");
    const modes = modesFile(&lb, rec);
    if (!recordModes(tracked, modes, deadline)) _ = linux.unlink(modes);
    if (log.cap - log.len < hdr_len + bytes.len) return;
    addHeader(.shell, 0, bytes.len, .{ .file = 0, .folders = 0 });
    log.add(&bytes);
    before_recorded = true;
}

/// After a command: where the turn's stretch of commands has got to.
pub fn shellAfter() void {
    var tb: [40]u8 = undefined;
    const rec = if (before_recorded and shell == .on) shellRec(turn) else null;
    if (rec) |o| if (tree(&tb)) {
        lookAtBigFiles(.after);
        return @memcpy(log.items()[o + hdr_len + 40 ..][0..40], &tb);
    };
    last_tree_ok = false;
    notRecorded(if (shell == .off) shell_why else git_error);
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
    return inWork(fullPath(p, buf));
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

fn baseDir(buf: []u8) ?[]const u8 {
    if (work.len > 0) return work;
    return if (linux.errno(linux.getcwd(buf.ptr, buf.len)) == .SUCCESS) std.mem.sliceTo(buf, 0) else null;
}

fn fullPath(p: []const u8, buf: []u8) []const u8 {
    // `work` is set when commands are first tracked; before that (or without git, or in -p) a
    // relative path is the process's own, as the file tools open it
    var cb: [4096]u8 = undefined;
    var ab: [4096]u8 = undefined;
    return sandbox.resolve(sandbox.absolute(p, baseDir(&cb) orelse return p, &ab), buf);
}

fn inWork(full: []const u8) []const u8 {
    var cb: [4096]u8 = undefined;
    const base = baseDir(&cb) orelse return full;
    if (std.mem.startsWith(u8, full, base) and full.len > base.len and full[base.len] == '/') return full[base.len + 1 ..];
    return full;
}

fn placeOf(full: []const u8) enum { same, link, elsewhere } {
    var rb: [4096]u8 = undefined;
    var zb: [4097]u8 = undefined;
    var to: [1]u8 = undefined;
    const dir = std.fs.path.dirname(full) orelse "/";
    if (!std.mem.eql(u8, sandbox.resolve(dir, &rb), dir)) return .elsewhere;
    return if (linux.errno(linux.readlink(sys.z(&zb, full), &to, to.len)) == .SUCCESS) .link else .same;
}

fn movedTo(full: []const u8, buf: []u8) []const u8 {
    var rb: [4096]u8 = undefined;
    const dir = sandbox.resolve(std.fs.path.dirname(full) orelse "/", &rb);
    return std.fmt.bufPrint(buf, "{s}/{s}", .{ if (dir.len == 1) "" else dir, std.fs.path.basename(full) }) catch "/nonexistent/x";
}

fn openFolder(full: []const u8) error{Unread}!?i32 {
    var fd = sys.open("/", .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0) catch return error.Unread;
    var it = std.mem.tokenizeScalar(u8, full, '/');
    while (it.next()) |part| {
        var cb: [256]u8 = undefined;
        const rc = linux.openat(fd, sys.z(&cb, part), .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
        sys.close(fd);
        switch (linux.errno(rc)) {
            .SUCCESS => fd = @intCast(rc),
            .NOENT, .NOTDIR, .LOOP => return null,
            else => return error.Unread,
        }
    }
    if (race_hook) |h| h();
    return fd;
}

fn holds(dfd: i32, leaf: [:0]const u8, sha: []const u8) bool {
    if (isSpecial(dfd, leaf)) return false;
    const rc = linux.openat(dfd, leaf, .{ .CLOEXEC = true, .NONBLOCK = true, .NOFOLLOW = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    const fd: i32 = @intCast(rc);
    defer sys.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) != .SUCCESS) return false;
    return std.mem.eql(u8, &(shaOfFile(fd, st.size) catch return false), sha);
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
fn openParent(path: []const u8, rec: usize, make: ?*Plan) ?i32 {
    if (!plainPath(path)) return null;
    var fd: i32 = sys.open(work, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return null;
    var it = std.mem.splitScalar(u8, path, '/');
    var part = it.next().?;
    while (it.next()) |next| {
        var cb: [256]u8 = undefined;
        const c = sys.z(&cb, part);
        const flags: linux.O = .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true };
        var rc = linux.openat(fd, c, flags, 0);
        if (make) |plan| if (linux.errno(rc) == .NOENT) {
            const folder = path[0 .. @intFromPtr(part.ptr) + part.len - @intFromPtr(path.ptr)];
            const made = linux.errno(linux.mkdirat(fd, c, 0o700)) == .SUCCESS;
            rc = linux.openat(fd, c, flags, 0);
            if (made and linux.errno(rc) == .SUCCESS) {
                var note = Buf.init(4096);
                defer note.free();
                const modes = modesOf(plan, rec);
                if (modes.of(folder, 0o777)) |was| giveBack(@intCast(rc), was, was.file | 0o700, &note) else note.add("its owner and permissions are not known: only you can open it now");
                if (note.len > 0 and plan.says(.done)) plan.out.print("made the folder {s} again ({s})\n", .{ asText(folder), note.items() });
            }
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
fn putBack(plan: *Plan, path: []const u8, x: *Info, bytes: []const u8) Stays!void {
    const modes = modesOf(plan, x.rec.?);
    const dfd = openParent(path, x.rec.?, plan) orelse return error.Failed;
    defer sys.close(dfd);
    var lb: [256]u8 = undefined;
    const leaf = leafOf(path, &lb);
    var tb: [64]u8 = undefined;
    const tmp = std.fmt.bufPrintZ(&tb, ".awl-undo-{d}", .{linux.getpid()}) catch return error.Failed;
    _ = linux.unlinkat(dfd, tmp, 0);
    errdefer _ = linux.unlinkat(dfd, tmp, 0);
    const exec = std.mem.eql(u8, x.mode, "100755");
    const was = modes.of(path, if (exec) 0o777 else 0o666);
    var note = Buf.init(4096);
    defer note.free();
    if (x.isLink()) {
        var kb: [4096]u8 = undefined;
        if (bytes.len >= kb.len or linux.errno(linux.symlinkat(sys.z(&kb, bytes), dfd, tmp)) != .SUCCESS) return error.Failed;
        if (was) |w| {
            if (linux.errno(linux.fchownat(dfd, tmp, w.uid, w.gid, linux.AT.SYMLINK_NOFOLLOW)) != .SUCCESS) note.print("its owner and group were {d}:{d}", .{ w.uid, w.gid });
        } else note.add("its owner is not known");
    } else {
        var st: linux.Statx = undefined;
        const there = linux.errno(linux.statx(dfd, leaf, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true, .TYPE = true }, &st)) == .SUCCESS and linux.S.ISREG(st.mode);
        const rc = linux.openat(dfd, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
        if (linux.errno(rc) != .SUCCESS) return error.Failed;
        const fd: i32 = @intCast(rc);
        defer sys.close(fd);
        sys.writeAll(fd, bytes) catch return error.Failed;
        if (was) |w| giveBack(fd, w, if (there) w.file & (st.mode | 0o7111) else w.file, &note) else {
            const now: u32 = if (there) st.mode | 0o100 else 0o700;
            _ = linux.fchmod(fd, now & @as(u32, if (exec) 0o700 else 0o600));
            note.add("its owner and permissions are not known: only you can read it now");
        }
    }
    const copy = try plan.keepNow(path, x, dfd, leaf);
    if (linux.errno(linux.renameat(dfd, tmp, dfd, leaf)) != .SUCCESS) return error.Failed;
    plan.did("restored", path, x, note.items(), copy);
}

fn removeFolder(path: []const u8) bool {
    const dfd = openParent(path, 0, null) orelse return false;
    defer sys.close(dfd);
    var lb: [256]u8 = undefined;
    return linux.errno(linux.unlinkat(dfd, leafOf(path, &lb), linux.AT.REMOVEDIR)) == .SUCCESS;
}

const Met = struct { link: bool, sha: []const u8, rec: ?usize = null };
const Info = struct {
    write: ?usize = null,
    rec: ?usize = null,
    mode: []const u8 = "",
    sha: []const u8 = &absent,
    left: []const u8 = "",
    after: []const u8 = "",
    copied: Sha = absent,
    copied_link: bool = false,
    met: std.ArrayList(Met) = .empty,
    act: enum { put, remove, existed, guarded } = .put,

    fn isLink(x: *const Info) bool {
        return std.mem.eql(u8, x.mode, "120000");
    }
    fn meet(x: *Info, a: std.mem.Allocator, m: Met) !void {
        for ([_][]const u8{ &absent, x.sha, x.left }) |sha| if (std.mem.eql(u8, m.sha, sha)) return;
        for (x.met.items) |other| if (std.mem.eql(u8, m.sha, other.sha)) return;
        try x.met.append(a, m);
    }
};
const Stays = error{ Failed, Unread, NoCopy, Special };
const link_suffix = ".link-target";

fn asLink(link: bool) []const u8 {
    return if (link) ", the link's target as text" else "";
}

const Plan = struct {
    a: std.mem.Allocator,
    out: *Buf,
    paths: std.StringArrayHashMapUnmanaged(Info) = .empty,
    d: Buf = Buf.init(256 << 20), // the trees' diffs
    blobs: Buf = Buf.init(4096),
    ignored: Buf = Buf.init(64 << 20),
    texts: std.StringHashMapUnmanaged([]const u8) = .empty,
    lefts: std.AutoHashMapUnmanaged(usize, Left) = .empty,
    modes: std.AutoHashMapUnmanaged(usize, Modes) = .empty,
    ign: ?usize = null,
    dir: []const u8 = "",
    kept: ?i32 = null,
    n: usize = 0,
    copies: usize = 0,
    lines: [3]usize = @splat(0),
    unsaid: usize = 0,
    unsaid_stays: usize = 0,
    stuck: bool = false,

    fn free(p: *Plan) void {
        for ([_]*Buf{ &p.d, &p.blobs, &p.ignored }) |b| b.free();
        if (p.kept) |fd| sys.close(fd);
        p.kept = null;
    }

    fn says(p: *Plan, what: enum { done, copy, stays }) bool {
        p.lines[@intFromEnum(what)] += 1;
        if (p.lines[@intFromEnum(what)] <= list_max) return true;
        p.unsaid += 1;
        p.unsaid_stays += @intFromBool(what == .stays);
        return false;
    }

    fn saysRest(p: *Plan) void {
        if (p.unsaid == 0) return;
        p.out.print("and {d} more", .{p.unsaid});
        if (p.unsaid_stays > 0) p.out.print(" ({d} of them not put back)", .{p.unsaid_stays});
        if (p.copies > 0) p.out.print("; {d} copies, each under its path: {s}", .{ p.copies, asText(p.dir) });
        p.out.byte('\n');
    }

    fn at(p: *Plan, path: []const u8) !*Info {
        const g = try p.paths.getOrPut(p.a, path);
        if (!g.found_existing) g.value_ptr.* = .{};
        return g.value_ptr;
    }

    fn leftOut(p: *Plan, rec: usize) !*const Left {
        if (p.lefts.getPtr(rec)) |l| return l;
        var lb: [700]u8 = undefined;
        const set = try leftSet(p.a, readAll(p.a, leftFile(&lb, logAt(rec))) orelse return error.Git);
        try p.lefts.put(p.a, rec, set);
        return p.lefts.getPtr(rec).?;
    }

    fn read(p: *Plan, first: usize, tn: u32, commands: bool) error{ Git, TooMuch, OutOfMemory }!void {
        var recs: std.ArrayList(usize) = .empty;
        var o = first;
        while (o < log.len) {
            const r = logAt(o);
            defer o = r.end;
            if (r.turn != tn) continue;
            switch (r.kind) {
                .left => (try p.at(inWork(r.path))).left = r.bytes,
                .text, .absent => {
                    const x = try p.at(inWork(r.path));
                    const sha: []const u8 = if (r.kind == .text) try p.a.dupe(u8, &shaIn(r)) else &absent;
                    if (x.write == null and x.rec == null) {
                        x.write = o;
                        x.sha = sha;
                    } else try x.meet(p.a, .{ .link = false, .sha = sha, .rec = o });
                },
                .shell => if (commands and live(r)) {
                    try recs.append(p.a, o);
                    var pos = p.d.len;
                    if (!diffInto(&p.d, r.bytes[0..40], r.bytes[40..80], deadlineFor(60))) return error.Git;
                    while (nextRaw(p.d.items(), &pos)) |e| {
                        if (p.ign == null and (std.mem.eql(u8, e.path, ".gitignore") or std.mem.endsWith(u8, e.path, "/.gitignore"))) p.ign = o;
                        const x = try p.at(e.path);
                        if (x.write == null and x.rec == null) {
                            x.mode = e.mode;
                            x.sha = e.sha;
                        } else try x.meet(p.a, .{ .link = std.mem.eql(u8, e.mode, "120000"), .sha = e.sha });
                        if (x.rec == null) x.rec = o;
                        x.left = "";
                        x.after = e.after;
                    }
                },
            }
        }
        p.paths.sort(struct {
            names: []const []const u8,
            pub fn lessThan(c: @This(), i: usize, j: usize) bool {
                return std.mem.lessThan(u8, c.names[i], c.names[j]);
            }
        }{ .names = p.paths.keys() });
        var want = Buf.init(64 << 20);
        defer want.free();
        for (p.paths.keys(), p.paths.values()) |path, *x| {
            for (x.met.items) |m| if (m.rec == null) want.print("{s}\n", .{m.sha});
            if (x.write != null or x.rec == null) continue;
            if (std.mem.indexOf(u8, path, ".awl-refused") != null or guarded(path)) {
                x.act = .guarded;
            } else if (std.mem.eql(u8, x.sha, &absent)) {
                x.act = if (covered(try p.leftOut(x.rec.?), path)) .existed else .remove;
            } else want.print("{s}\n", .{x.sha});
        }
        // a .gitignore the turn changed hides what it then made from the trees: those files are named
        // (not removed: they may be someone else's since)
        if (p.ign) |rec| {
            _ = try p.leftOut(rec);
            if (runGit(&.{ "ls-files", "-z", "-o", "-i", "--exclude-standard" }, null, &p.ignored, deadlineFor(60)) != 0) return error.Git;
        }
        if (recs.items.len > 0) try keepTrees(recs.items, tn);
        if (want.len > 0) try p.fetch(&want);
    }

    fn keepTrees(recs: []const usize, tn: u32) !void {
        var refs = Buf.init(1 << 20);
        defer refs.free();
        for (recs, 0..) |o, i| refs.print("update refs/undo/{d}-{d}-{d}-b{d} {s}\n", .{ sys.wallSec(), linux.getpid(), tn, i, logAt(o).bytes[0..40] });
        var ib: [700]u8 = undefined;
        if (refs.full() or !writeFile(own(&ib, "in"), refs.items(), false) or
            runGit(&.{ "update-ref", "--stdin" }, own(&ib, "in").ptr, null, deadlineFor(60)) != 0) return error.Git;
    }

    fn fetch(p: *Plan, want: *const Buf) !void {
        var ib: [700]u8 = undefined;
        var sizes = Buf.init(64 << 20);
        defer sizes.free();
        if (want.full() or !writeFile(own(&ib, "in"), want.items(), false) or
            runGit(&.{ "cat-file", "--batch-check" }, own(&ib, "in").ptr, &sizes, deadlineFor(60)) != 0) return error.Git;
        var total: usize = 0;
        var lines = std.mem.tokenizeScalar(u8, sizes.items(), '\n');
        while (lines.next()) |l| {
            // "<sha> missing": the shadow repository lost it; nothing changes
            const size = std.fmt.parseInt(usize, l[(std.mem.lastIndexOfScalar(u8, l, ' ') orelse l.len - 1) + 1 ..], 10) catch return error.Git;
            total += 70 + size;
        }
        if (total > restore_max) return error.TooMuch;
        p.blobs = Buf.init(total + 4096);
        if (runGit(&.{ "cat-file", "--batch" }, own(&ib, "in").ptr, &p.blobs, deadlineFor(120)) != 0) return error.Git;
        var pos: usize = 0;
        while (pos < p.blobs.len) {
            const sha = p.blobs.items()[pos..][0..40];
            const text = nextBlob(p.blobs.items(), &pos) orelse return error.Git;
            if (!std.mem.eql(u8, sha, &shaOf(&.{text}))) return error.Git;
            try p.texts.put(p.a, sha, text);
        }
        var shas = std.mem.tokenizeScalar(u8, want.items(), '\n');
        while (shas.next()) |sha| if (!p.texts.contains(sha)) return error.Git;
    }

    fn openKeptDir(p: *Plan) ?i32 {
        dropOldCopies();
        const root = openKept(true) orelse return null;
        defer sys.close(root);
        var rb: [600]u8 = undefined;
        for (0..100) |_| {
            left_seq += 1;
            const name = std.fmt.allocPrintSentinel(p.a, "{d:0>10}-{d}-{d}", .{ @as(u64, @intCast(@max(sys.wallSec(), 0))), linux.getpid(), left_seq }, 0) catch return null;
            p.dir = std.fmt.allocPrint(p.a, "{s}/{s}", .{ keptRoot(&rb).?, name }) catch return null;
            switch (linux.errno(linux.mkdirat(root, name, 0o700))) {
                .SUCCESS => return folderIn(root, name, false) catch null,
                .EXIST => {},
                else => return null,
            }
        }
        return null;
    }

    fn keep(p: *Plan, path: []const u8, link: bool, bytes: []const u8, fd: ?i32) ?[]const u8 {
        if (p.kept == null) p.kept = p.openKeptDir() orelse return null;
        const plain = std.mem.trimStart(u8, path, "/");
        const suffix = if (link) link_suffix else "";
        const over = (std.fs.path.basename(plain).len + suffix.len) -| 255;
        const name = std.fmt.allocPrint(p.a, "{s}{s}", .{ plain[0 .. plain.len - over], suffix }) catch return null;
        if (!std.mem.eql(u8, asText(name), name)) for (name) |*c| if (c.* <= ' ' or c.* >= 0x7f) {
            c.* = '_';
        };
        for (1..10_000) |k| {
            const to = std.fmt.allocPrint(p.a, "{s}/{d}/{s}", .{ p.dir, k, name }) catch return null;
            if (to.len >= 4096) return null;
            const dfd = foldersIn(p.kept.?, std.fs.path.dirname(to[p.dir.len + 1 ..]).?) catch |e| if (e == error.NoFolder) continue else return null;
            defer sys.close(dfd);
            var lb: [256]u8 = undefined;
            const leaf = leafOf(name, &lb);
            const rc = linux.openat(dfd, leaf, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .EXIST => continue,
                else => return null,
            }
            defer sys.close(@intCast(rc));
            copyTo(@intCast(rc), bytes, fd) catch {
                _ = linux.unlinkat(dfd, leaf, 0);
                return null;
            };
            p.copies += 1;
            return to;
        }
        return null;
    }

    fn keepNow(p: *Plan, path: []const u8, x: *Info, dfd: i32, name: [:0]const u8) Stays![]const u8 {
        var st: linux.Statx = undefined;
        switch (linux.errno(linux.statx(dfd, name, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .SIZE = true }, &st))) {
            .SUCCESS => {},
            .NOENT, .NOTDIR => return "",
            else => return error.Unread,
        }
        const is_link = st.mode & linux.S.IFMT == linux.S.IFLNK;
        if (!is_link and st.mode & linux.S.IFMT != linux.S.IFREG) return error.Special;
        var kb: [4096]u8 = undefined;
        var text: []const u8 = "";
        var now: Sha = undefined;
        var file: ?i32 = null;
        defer if (file) |fd| sys.close(fd);
        if (is_link) {
            const n = linux.readlinkat(dfd, name, &kb, kb.len - 1);
            if (linux.errno(n) != .SUCCESS) return error.Unread;
            text = kb[0..n];
            now = shaOf(&.{text});
        } else {
            const rc = linux.openat(dfd, name, .{ .CLOEXEC = true, .NONBLOCK = true, .NOFOLLOW = true }, 0);
            if (linux.errno(rc) != .SUCCESS) return error.Unread;
            file = @intCast(rc);
            now = shaOfFile(file.?, st.size) catch return error.Unread;
            _ = linux.lseek(file.?, 0, linux.SEEK.SET);
        }
        if (is_link == x.isLink() and std.mem.eql(u8, &now, x.sha)) return "";
        if (!is_link and std.mem.eql(u8, &now, x.left)) return "";
        const copy = p.keep(path, is_link, text, file) orelse return error.NoCopy;
        x.copied = now;
        x.copied_link = is_link;
        return copy;
    }

    fn keepMet(p: *Plan) void {
        var room = Buf.init(max_file);
        defer room.free();
        for (p.paths.keys(), p.paths.values()) |path, *x| for (x.met.items) |m| {
            if (std.mem.eql(u8, m.sha, &x.copied)) continue;
            const copy = p.keep(path, m.link, if (m.rec) |o| wholeText(logAt(o), &room) else p.texts.get(m.sha) orelse "", null) orelse {
                p.stuck = true;
                if (p.says(.stays)) p.out.print("{s} held another {s} during that turn, and no copy of it could be kept\n", .{ asText(path), if (m.link) "link" else "text" });
                continue;
            };
            if (p.says(.copy)) p.out.print("{s} held another {s} during that turn (a copy of it{s}: {s})\n", .{ asText(path), if (m.link) "link" else "text", asLink(m.link), asText(copy) });
        };
    }

    fn did(p: *Plan, what: []const u8, path: []const u8, x: *const Info, note: []const u8, copy: []const u8) void {
        p.n += 1;
        if (!p.says(if (copy.len == 0 or (x.write == null and std.mem.eql(u8, &x.copied, x.after))) .done else .copy)) return;
        const both = note.len > 0 and copy.len > 0;
        p.out.print("{s} {s}{s}{s}{s}", .{ what, asText(path), if (note.len + copy.len > 0) " (" else "", note, if (both) "; " else "" });
        if (copy.len > 0) p.out.print("a copy of what was there{s}: {s}", .{ asLink(x.copied_link), asText(copy) });
        p.out.add(if (note.len + copy.len > 0) ")\n" else "\n");
    }

    fn left(p: *Plan, why: []const u8, path: []const u8) void {
        if (p.says(.stays)) p.out.print("{s}: {s}\n", .{ why, asText(path) });
    }

    fn gone(p: *Plan, path: []const u8) void {
        p.n += 1;
        if (p.says(.done)) p.out.print("{s} (created by that turn) was already gone\n", .{asText(path)});
    }

    fn removed(p: *Plan, path: []const u8, x: *Info, dfd: i32, name: [:0]const u8) void {
        const copy = p.keepNow(path, x, dfd, name) catch |e| return p.stays(path, e, "", null, false);
        switch (linux.errno(linux.unlinkat(dfd, name, 0))) {
            .SUCCESS => p.did("removed", path, x, "created by that turn", copy),
            .NOENT => p.gone(path),
            else => p.left("could not remove", path),
        }
    }

    fn stays(p: *Plan, path: []const u8, e: Stays, why: []const u8, before: ?[]const u8, link: bool) void {
        const copy = if (before) |bytes| p.keep(path, link, bytes, null) else "";
        p.stuck = p.stuck or e == error.NoCopy or copy == null;
        if (!p.says(.stays)) return;
        switch (e) {
            error.NoCopy => p.out.print("left alone (no copy of it could be kept): {s}", .{asText(path)}),
            error.Unread => p.out.print("left alone (it cannot be read, so no copy of it can be kept): {s}", .{asText(path)}),
            error.Special => p.out.print("left alone (a folder, device, pipe or socket is there now): {s}", .{asText(path)}),
            error.Failed => p.out.print("could not restore {s}{s}{s}", .{ asText(path), if (why.len > 0) ": " else "", asText(why) }),
        }
        if (copy) |c| if (c.len > 0) p.out.print(" (a copy of what it was before that turn{s}: {s})", .{ asLink(link), asText(c) });
        p.out.byte('\n');
    }
};
const logAt = at;

fn shaOfFile(fd: i32, size: u64) !Sha {
    var h = startSha(size);
    var b: [65536]u8 = undefined;
    while (true) {
        const n = try sys.read(fd, &b);
        if (n == 0) return std.fmt.bytesToHex(h.finalResult(), .lower);
        h.update(b[0..n]);
    }
}

fn copyTo(to: i32, bytes: []const u8, from: ?i32) !void {
    try sys.writeAll(to, bytes);
    var b: [65536]u8 = undefined;
    while (from) |fd| {
        const n = try sys.read(fd, &b);
        if (n == 0) return;
        try sys.writeAll(to, b[0..n]);
    }
}

fn keptRoot(buf: []u8) ?[]const u8 {
    if (std.fs.path.dirname(shadow)) |undo_dir| return std.fmt.bufPrint(buf, "{s}/kept", .{undo_dir}) catch null;
    var sb: [400]u8 = undefined;
    return std.fmt.bufPrint(buf, "{s}/undo/kept", .{session.dirPath(&sb) orelse return null}) catch null;
}

fn openKept(make: bool) ?i32 {
    var rb: [600]u8 = undefined;
    const in = std.fs.path.dirname(keptRoot(&rb) orelse return null).?;
    if (make) session.mkdirs(in);
    const dfd = sys.open(in, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return null;
    defer sys.close(dfd);
    return folderIn(dfd, "kept", make) catch null;
}

fn folderIn(dfd: i32, name: []const u8, make: bool) error{ NoFolder, Failed }!i32 {
    var zb: [256]u8 = undefined;
    const part = sys.z(&zb, name);
    if (make) _ = linux.mkdirat(dfd, part, 0o700);
    const rc = linux.openat(dfd, part, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .NOTDIR, .LOOP => error.NoFolder,
        else => error.Failed,
    };
}

fn foldersIn(dfd: i32, path: []const u8) error{ NoFolder, Failed }!i32 {
    var it = std.mem.splitScalar(u8, path, '/');
    var fd = try folderIn(dfd, it.first(), true);
    while (it.next()) |part| {
        const next = folderIn(fd, part, true);
        sys.close(fd);
        fd = try next;
    }
    return fd;
}

fn dropOldCopies() void {
    const root = openKept(false) orelse return;
    defer sys.close(root);
    eachIn(root, struct {
        fn f(dfd: i32, name: []const u8) void {
            if (!keptByAwl(name) or !expired(name)) return;
            const dir = folderIn(dfd, name, false) catch return;
            defer sys.close(dir);
            var st: linux.Statx = undefined;
            if (linux.errno(linux.statx(dir, "seen-old", linux.AT.SYMLINK_NOFOLLOW, .{ .MTIME = true }, &st)) != .SUCCESS) {
                const rc = linux.openat(dir, "seen-old", .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
                if (linux.errno(rc) == .SUCCESS) sys.close(@intCast(rc));
            } else if (sys.wallSec() - st.mtime.sec > keep_days * day) {
                var zb: [256]u8 = undefined;
                removeTree(dfd, sys.z(&zb, name));
            }
        }
    }.f);
}

fn keptByAwl(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '-');
    if (parts.first().len != 10) return false;
    parts.reset();
    var n: usize = 0;
    while (parts.next()) |part| : (n += 1) {
        if (part.len == 0) return false;
        for (part) |c| if (!std.ascii.isDigit(c)) return false;
    }
    return n == 3;
}

fn expired(name: []const u8) bool {
    const sec = std.fmt.parseInt(i64, name[0 .. std.mem.indexOfScalar(u8, name, '-') orelse name.len], 10) catch return false;
    return sys.wallSec() - sec > keep_days * day;
}

fn removeTree(dir: i32, name: [:0]const u8) void {
    var rb: [64]u8 = undefined;
    const rm = sys.systemTool("rm", &rb) orelse return;
    spawnWait(dir, &.{ rm.ptr, "-rf", "--", name.ptr });
}

/// `git diff-tree -r -z --raw` entries: ":<mode> <mode> <sha> <sha> <status>\0<path>\0".
fn nextRaw(d: []const u8, pos: *usize) ?struct { mode: []const u8, sha: []const u8, after: []const u8, path: []const u8 } {
    const h_end = std.mem.indexOfScalarPos(u8, d, pos.*, 0) orelse return null;
    const p_end = std.mem.indexOfScalarPos(u8, d, h_end + 1, 0) orelse return null;
    const h = d[pos.*..h_end];
    pos.* = p_end + 1;
    if (h.len < 1 + 7 + 7 + 41 + 40) return null;
    return .{ .mode = h[1..7], .sha = h[15..55], .after = h[56..96], .path = d[h_end + 1 .. p_end] };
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

fn shellRemove(p: *Plan) void {
    // removals first: a folder that became a file (or a link) frees its place
    for (p.paths.keys(), p.paths.values()) |path, *x| if (x.write == null and x.rec != null) switch (x.act) {
        .put => {},
        .existed => p.left("left alone (it was there before that turn, untracked)", path),
        .guarded => p.left("left alone (guarded)", path),
        .remove => {
            if (isMissing(path)) {
                if (p.says(.done)) p.out.print("{s} (created by that turn) was already gone\n", .{asText(path)});
                continue;
            }
            const dfd = openParent(path, 0, null) orelse {
                p.left("could not remove", path);
                continue;
            };
            defer sys.close(dfd);
            var lb: [256]u8 = undefined;
            p.removed(path, x, dfd, leafOf(path, &lb));
            // and the folders that held only it, unless they were there (empty: in the left-out list)
            var dp = path;
            while (std.mem.lastIndexOfScalar(u8, dp, '/')) |k| {
                dp = dp[0..k];
                if (covered(p.lefts.getPtr(x.rec.?).?, dp) or !removeFolder(dp)) break;
            }
        },
    };
}

fn shellPut(p: *Plan) void {
    for (p.paths.keys(), p.paths.values()) |path, *x| if (x.write == null and x.rec != null and x.act == .put) {
        const bytes = p.texts.get(x.sha).?;
        putBack(p, path, x, bytes) catch |e| p.stays(path, e, "", bytes, x.isLink());
    };
    var named: usize = 0;
    var ig = std.mem.tokenizeScalar(u8, p.ignored.items(), 0);
    while (ig.next()) |f| if (!covered(p.lefts.getPtr(p.ign.?).?, f)) {
        if (named < list_max) p.out.print("left in place (new since that turn's command changed a .gitignore that ignores it): {s}\n", .{asText(f)});
        named += 1;
    };
    if (named > list_max) p.out.print("and {d} more left in place\n", .{named - list_max});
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

fn change(path: []const u8, text: []const u8) !void {
    var none = Buf.init(4096);
    defer none.free();
    try t.expect(snapshot(path) and fakeWrite(path, &.{text}, null, &none));
    wrote(path, &.{text});
}

fn command(f: *Fix, cmd: []const u8) void {
    shellBefore();
    f.sh(cmd);
    shellAfter();
}

fn copyNamed(out: *const Buf, line: []const u8, buf: []u8) ![]const u8 {
    const from = (std.mem.indexOf(u8, out.items(), line) orelse return error.NotNamed) + line.len;
    const end = std.mem.indexOfScalarPos(u8, out.items(), from, ')') orelse return error.NotNamed;
    return sys.readFile(out.items()[from..end], buf);
}

test "undo restores the newest turn, then the one before" {
    var f = Fix{};
    try f.init("newest");
    defer f.deinit();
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
    try change(a, "two\n");
    newTurn(); // turn 2: a.txt two -> three (saved once), new.txt created
    try change(a, "three\n");
    try change(a, "four\n");
    try change(new, "x");

    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("two\n", try sys.readFile(a, &rb));
    try t.expectError(error.NotFound, sys.readFile(new, &rb));
    try t.expect(std.mem.indexOf(u8, out.items(), "\nrestored x") == null);
    try t.expect(std.mem.indexOf(u8, out.items(), "/new restored x [2J (created by that turn)\n") != null);
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expect(std.mem.indexOf(u8, out.items(), "a copy of") == null);
    try t.expectEqualStrings("one\n", try sys.readFile(a, &rb));
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    newTurn();
    try t.expect(snapshot(a));
    out.reset();
    try t.expectEqual(@as(usize, 0), undo(&struct {
        fn no(_: []const u8, _: []const []const u8, _: ?Was, o: *Buf) bool {
            o.add("cannot write b\nrestored c");
            return false;
        }
    }.no, &out));
    try t.expect(std.mem.indexOf(u8, out.items(), "/a.txt: cannot write b restored c (a copy of what it was before that turn: ") != null);
    try t.expectEqualStrings("one\n", try copyNamed(&out, " (a copy of what it was before that turn: ", &rb));
    try t.expectEqual(@as(u32, 0), newest());
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, a), 0);
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, dir), linux.AT.REMOVEDIR);
}

test "each conversation undoes its own turns, and keeps a copy of what another changed since" {
    var f = Fix{};
    try f.init("two");
    defer f.deinit();
    const saved = session.path;
    defer session.path = saved;
    var ab: [200]u8 = undefined;
    var bb: [200]u8 = undefined;
    const a = f.path("a", &ab);
    const b = f.path("b", &bb);
    var out = Buf.init(4096);
    defer out.free();
    var rb: [64]u8 = undefined;
    session.path = "/s/one.jsonl";
    newTurn();
    try change(a, "1");
    newTurn();
    try change(a, "2");
    try change(b, "2");
    const one = newest();
    session.path = "/s/two.jsonl";
    try t.expect(newest() == 0 and elsewhere());
    newTurn();
    try change(a, "3");
    session.path = "/s/one.jsonl";
    try t.expectEqual(one, newest());
    try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
    try t.expectEqualStrings("3", try copyNamed(&out, "a (a copy of what was there: ", &rb));
    try t.expectEqualStrings("1", try f.read("a", &rb));
    try t.expect(!f.has("b"));
    session.path = "/s/two.jsonl";
    out.reset();
    try t.expectEqual(@as(usize, 1), undoFrom(1, &fakeWrite, &out));
    try t.expectEqualStrings("1", try copyNamed(&out, "a (a copy of what was there: ", &rb));
    try t.expectEqualStrings("2", try f.read("a", &rb));
    const was = conversation();
    newTurn();
    try change(b, "4");
    session.path = "/s/two-rewound.jsonl";
    goesOnHere(was, turn);
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    session.path = "/s/one.jsonl";
    try t.expect(!elsewhere() and !f.has("b"));
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expect(!f.has("a"));
}

test "every text that a turn met in a file and awl's write did not leave there is on disk or in a named copy" {
    const Step = union(enum) { write: []const u8, hand: []const u8, cmd: []const u8 };
    const Case = struct { steps: []const Step, back: []const u8, copies: []const []const u8 };
    for ([_]bool{ true, false }) |ignored| for ([_]Case{
        .{ .steps = &.{ .{ .write = "w1" }, .{ .write = "w2" } }, .back = "mine", .copies = &.{} },
        .{ .steps = &.{ .{ .write = "w1" }, .{ .cmd = "true" }, .{ .write = "w2" }, .{ .cmd = "true" } }, .back = "mine", .copies = &.{} },
        .{ .steps = &.{ .{ .write = "w1" }, .{ .hand = "h1" } }, .back = "mine", .copies = &.{"h1"} },
        .{ .steps = &.{ .{ .write = "w1" }, .{ .hand = "h1" }, .{ .write = "w2" } }, .back = "mine", .copies = &.{"h1"} },
        .{ .steps = &.{ .{ .write = "w1" }, .{ .hand = "h1" }, .{ .write = "w2" }, .{ .hand = "h2" }, .{ .write = "w3" }, .{ .hand = "h3" } }, .back = "mine", .copies = &.{ "h1", "h2", "h3" } },
        .{ .steps = &.{ .{ .write = "w1" }, .{ .hand = "h1" }, .{ .cmd = "printf c1 >x" } }, .back = "mine", .copies = &.{ "h1", "c1" } },
        .{ .steps = &.{ .{ .write = "w1" }, .{ .cmd = "printf h1 >x" }, .{ .write = "w2" } }, .back = "mine", .copies = &.{"h1"} },
        .{ .steps = &.{ .{ .write = "w1" }, .{ .cmd = "printf h1 >x" }, .{ .cmd = "printf c2 >x" } }, .back = "mine", .copies = &.{ "h1", "c2" } },
        .{ .steps = &.{ .{ .write = "w1" }, .{ .hand = "h1" }, .{ .cmd = "rm x" } }, .back = "mine", .copies = &.{"h1"} },
        .{ .steps = &.{ .{ .write = "w1" }, .{ .hand = "h1" }, .{ .write = "h1" } }, .back = "mine", .copies = &.{"h1"} },
        .{ .steps = &.{ .{ .hand = "h1" }, .{ .write = "w1" } }, .back = "h1", .copies = &.{} },
        .{ .steps = &.{ .{ .write = "w1" }, .{ .hand = "mine" } }, .back = "mine", .copies = &.{} },
    }) |c| {
        var f = Fix{};
        try f.init("met");
        defer f.deinit();
        var pb: [200]u8 = undefined;
        var cb: [64]u8 = undefined;
        f.sh(if (ignored) "echo x >.gitignore; printf mine >x" else "printf mine >x");
        newTurn();
        for (c.steps) |step| switch (step) {
            .write => |text| try change(f.path("x", &pb), text),
            .hand => |text| f.sh(try std.fmt.bufPrint(&cb, "printf {s} >x", .{text})),
            .cmd => |cmd| command(&f, cmd),
        };
        var out = Buf.init(8192);
        defer out.free();
        try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
        var rb: [64]u8 = undefined;
        try t.expectEqualStrings(c.back, try f.read("x", &rb));
        try t.expect(std.mem.indexOf(u8, out.items(), "restored ") != null);
        try t.expectEqual(c.copies.len, std.mem.count(u8, out.items(), "a copy of "));
        for (c.copies) |text| {
            var pos: usize = 0;
            const found = while (std.mem.indexOfPos(u8, out.items(), pos, ": /")) |k| {
                pos = std.mem.indexOfScalarPos(u8, out.items(), k, ')').?;
                if (std.mem.eql(u8, text, try sys.readFile(out.items()[k + 2 .. pos], &rb))) break true;
            } else false;
            try t.expect(found);
        }
    };
}

test "a file that a command changed first: what a later command or write met there is kept" {
    var f = Fix{};
    try f.init("met-command");
    defer f.deinit();
    var pb: [200]u8 = undefined;
    var rb: [64]u8 = undefined;
    var out = Buf.init(8192);
    defer out.free();
    f.sh("printf mine >x; ln -s one l");
    newTurn();
    command(&f, "printf c1 >x; ln -sfn two l; printf new >made");
    f.sh("printf h1 >x; ln -sfn hand l; printf h1 >made");
    command(&f, "printf c2 >x; ln -sfn three l; rm made");
    f.sh("printf h2 >x");
    try change(f.path("x", &pb), "w1");
    try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
    try t.expectEqualStrings("mine", try f.read("x", &rb));
    try t.expect(std.mem.indexOf(u8, out.items(), "restored x\n") != null and std.mem.indexOf(u8, out.items(), "made (created by that turn) was already gone\n") != null);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, out.items(), "x held another text during that turn (a copy of it: "));
    try t.expectEqualStrings("h1", try copyNamed(&out, "x held another text during that turn (a copy of it: ", &rb));
    try t.expectEqualStrings("h1", try copyNamed(&out, "made held another text during that turn (a copy of it: ", &rb));
    for ([_][]const u8{ "restored l (a copy of what was there, the link's target as text: ", "l held another link during that turn (a copy of it, the link's target as text: " }, [_][]const u8{ "three", "hand" }) |line, to| {
        try t.expectEqualStrings(to, try copyNamed(&out, line, &rb));
    }
}

test "a copy goes through no link: not in the copies' folder, not in a name a command chose, not in an old folder of copies" {
    var f = Fix{};
    try f.init("kept-links");
    defer f.deinit();
    var pb: [200]u8 = undefined;
    var kb: [600]u8 = undefined;
    var cb: [1200]u8 = undefined;
    var rb: [300]u8 = undefined;
    var out = Buf.init(8192);
    defer out.free();
    const root = keptRoot(&kb).?;
    const long = "n" ** 250;
    f.sh("mkdir ../$(basename $PWD).state/out; printf mine >" ++ long ++ "; printf mine >x");
    f.sh(try std.fmt.bufPrint(&cb, "ln -s ../out {s}; mkdir -p {s}.state/out/0000001000-1-1", .{ root, f.d }));
    newTurn();
    try change(f.path("x", &pb), "one");
    f.sh("printf hand >x");
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    try t.expect(std.mem.indexOf(u8, out.items(), "left alone (no copy of it could be kept): x\n") != null);
    f.sh(try std.fmt.bufPrint(&cb, "find {s}.state/out -mindepth 1 ! -name 0000001000-1-1 >seen; rm {s}; mkdir {s}; ln -s ../../out {s}/0000001000-1-1", .{ f.d, root, root, root }));
    try t.expectEqualStrings("", try f.read("seen", &rb));
    out.reset();
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    f.sh(try std.fmt.bufPrint(&cb, "find {s}.state/out -mindepth 1 ! -name 0000001000-1-1 >seen", .{f.d}));
    try t.expectEqualStrings("", try f.read("seen", &rb));
    newTurn();
    command(&f, "rm " ++ long ++ "; ln -s gone " ++ long);
    out.reset();
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectEqualStrings("gone", try copyNamed(&out, long ++ " (a copy of what was there, the link's target as text: ", &rb));
}

test "copies are private, in awl's state folder, and removed a week after awl first sees them as a week old" {
    var f = Fix{};
    try f.init("private");
    defer f.deinit();
    var pb: [200]u8 = undefined;
    var out = Buf.init(8192);
    defer out.free();
    f.sh("umask 022; mkdir d; printf mine >d/x; chmod 644 d/x");
    newTurn();
    try change(f.path("d/x", &pb), "one");
    f.sh("printf hand >d/x");
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    var kb: [600]u8 = undefined;
    var cb: [1200]u8 = undefined;
    const root = keptRoot(&kb).?;
    f.sh(try std.fmt.bufPrint(&cb, "find {s} -type d ! -perm 700 -o -type f ! -perm 600 >wide; mkdir -p {s}/0000001000-1-1/1; touch {s}/0000001000-1-1/1/x", .{ root, root, root }));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("", try f.read("wide", &rb));
    var ob: [700]u8 = undefined;
    const old = try std.fmt.bufPrint(&ob, "{s}/0000001000-1-1", .{root});
    dropOldCopies();
    dropOldCopies();
    try t.expect(sys.exists(old));
    f.sh(try std.fmt.bufPrint(&cb, "touch -d '8 days ago' {s}/seen-old", .{old}));
    dropOldCopies();
    try t.expect(!sys.exists(old));
    try t.expectEqualStrings("hand", try copyNamed(&out, "d/x (a copy of what was there: ", &rb));
}

test "when no copy can be kept the file stays, and /undo can be repeated" {
    var f = Fix{};
    try f.init("nocopy");
    defer f.deinit();
    var pb: [200]u8 = undefined;
    var rb: [64]u8 = undefined;
    var out = Buf.init(8192);
    defer out.free();
    f.sh("printf mine >x; printf mine >c; printf mine >y");
    newTurn();
    try change(f.path("x", &pb), "one");
    try change(f.path("y", &pb), "one");
    command(&f, "printf one >c; printf one >made");
    f.sh("printf hand >x");
    var kb: [600]u8 = undefined;
    var cb: [1200]u8 = undefined;
    f.sh(try std.fmt.bufPrint(&cb, "touch {s}", .{keptRoot(&kb).?}));
    try t.expectEqual(@as(usize, 1), undoFrom(turn, &fakeWrite, &out));
    for ([_][]const u8{ "x", "c", "made" }) |n| {
        var lb: [100]u8 = undefined;
        try t.expect(std.mem.indexOf(u8, out.items(), try std.fmt.bufPrint(&lb, "left alone (no copy of it could be kept): {s}\n", .{n})) != null);
    }
    try t.expectEqualStrings("hand", try f.read("x", &rb));
    try t.expect(f.has("made") and newest() == turn);
    f.sh(try std.fmt.bufPrint(&cb, "rm {s}", .{keptRoot(&kb).?}));
    out.reset();
    try t.expectEqual(@as(usize, 4), undo(&fakeWrite, &out));
    try t.expectEqualStrings("hand", try copyNamed(&out, "x (a copy of what was there: ", &rb));
    for ([_][]const u8{ "x", "y", "c" }) |n| try t.expectEqualStrings("mine", try f.read(n, &rb));
    try t.expect(!f.has("made") and newest() == 0);
}

test "what a deleted conversation changed is undone in the one that is open" {
    var f = Fix{};
    try f.init("deleted");
    defer f.deinit();
    const saved = session.path;
    defer session.path = saved;
    var out = Buf.init(8192);
    defer out.free();
    var rb: [64]u8 = undefined;
    var bufs: [4][200]u8 = undefined;
    f.sh("touch one-deleted.jsonl two-deleted.jsonl; printf mine >x");
    const one = f.path("one-deleted.jsonl", &bufs[0]);
    const two = f.path("two-deleted.jsonl", &bufs[1]);
    session.path = one;
    newTurn();
    const first = turn;
    try change(f.path("x", &bufs[2]), "one");
    forked(one, two);
    session.path = two;
    try t.expect(!mine(first) and !told(first) and elsewhere() and undo(&fakeWrite, &out) == 0);
    f.sh("rm one-deleted.jsonl");
    try t.expect(mine(first) and told(first) and ofDeleted(first));
    session.path = "/s/other.jsonl";
    try t.expect(mine(first) and !told(first) and !elsewhere());
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectEqualStrings("mine", try f.read("x", &rb));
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

test "what a command changed or deleted comes back with its setuid and setgid bits, and for root with its owner and group" {
    var f = Fix{};
    try f.init("owner");
    defer f.deinit();
    const root = linux.geteuid() == 0;
    f.sh("umask 022; mkdir -p d/in; for x in open gone d/in/deep; do echo a >$x; done; ln -s open link; ln -s gone link2; chmod 6755 open; chmod 664 gone d/in/deep; chmod 2775 d");
    if (root) f.sh("chown -h 1234:1235 open gone d d/in d/in/deep link; chown 0:1235 d/in; chmod 6755 open; chmod 2775 d");
    f.sh("stat -c '%n %a %u %g' open gone d d/in d/in/deep link link2 >../$(basename $PWD).state/was");
    var out = Buf.init(8192);
    defer out.free();
    try t.expectEqual(@as(usize, 5), f.turnUndo("umask 077; rm -r gone d link link2; echo b >open.new; mv open.new open; chmod 755 open", &out));
    try t.expect(std.mem.indexOf(u8, out.items(), " now") == null and std.mem.indexOf(u8, out.items(), "its ") == null);
    f.sh("stat -c '%n %a %u %g' open gone d d/in d/in/deep link link2 | diff ../$(basename $PWD).state/was - >differs");
    var rb: [400]u8 = undefined;
    try t.expectEqualStrings("", try f.read("differs", &rb));
}

test "a file that a command turned into a pipe is left alone, said, and what it was is in a copy; as a file again it is tracked" {
    var f = Fix{};
    try f.init("to-pipe");
    defer f.deinit();
    f.sh("printf mine >x; printf mine >y");
    var out = Buf.init(8192);
    defer out.free();
    try t.expectEqual(@as(usize, 1), f.turnUndo("rm x; mkfifo x; printf one >y", &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("mine", try copyNamed(&out, "is there now): x (a copy of what it was before that turn: ", &rb));
    f.sh("rm x; printf again >x");
    try t.expectEqual(@as(usize, 1), f.turnUndo("printf two >x", &out));
    try t.expectEqualStrings("again", try f.read("x", &rb));
}

test "the folders that a write made go with its files, before what a command removed comes back in one of them" {
    var f = Fix{};
    try f.init("made-folders");
    defer f.deinit();
    f.sh("umask 022; mkdir -p d/in kept; echo a >d/in/x; chmod 2775 d; chmod 700 d/in");
    var out = Buf.init(8192);
    defer out.free();
    var tmp = Buf.init(4096);
    defer tmp.free();
    var pb: [200]u8 = undefined;
    newTurn();
    command(&f, "rm -r d");
    for ([_][]const u8{ "d/new", "n/a/x", "n/a/b/y", "n/z", "kept/x", "held/x" }) |name| {
        try t.expect(snapshot(f.path(name, &pb)));
        f.sh(try std.fmt.bufPrint(tmp.extend(300), "umask 022; mkdir -p $(dirname {s}); echo one >{s}", .{ name, name }));
        wrote(f.path(name, &pb), &.{"one\n"});
    }
    f.sh("echo mine >held/mine");
    try t.expectEqual(@as(usize, 7), undo(&fakeWrite, &out));
    for ([_][]const u8{ "d/in/x", "kept", "held/mine" }) |name| try t.expect(f.has(name));
    for ([_][]const u8{ "n", "d/new", "kept/x", "held/x" }) |name| try t.expect(!f.has(name));
    try f.expectMode("d", 0o2775);
    try f.expectMode("d/in", 0o700);
}

test "a folder that is made again for a written file: said when it may not be as it was" {
    for ([_][]const u8{ "chmod 755 d d/in", "chmod 777 d; chmod 755 d/in", "chmod 2755 d; chmod 755 d/in" }, [_]bool{ false, true, true }) |modes, says| {
        var f = Fix{};
        try f.init("folder-note");
        defer f.deinit();
        var pb: [200]u8 = undefined;
        f.sh("umask 022; mkdir -p d/in; echo a >d/in/x");
        f.sh(modes);
        const folders = foldersMode(inWork(f.path("d/in/x", &pb)));
        var out = Buf.init(4096);
        defer out.free();
        folderNote(folders, &out);
        try t.expectEqual(says, out.len > 0);
        try t.expectEqual(@as(u32, 0o755), folders & 0o777);
    }
}

test "undo puts no file in the place of a folder, pipe or socket, and removes none" {
    for ([_][]const u8{ "mkdir", "mkfifo", "python3 -c 'import socket,sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])'" }, [_]u32{ linux.S.IFDIR, linux.S.IFIFO, linux.S.IFSOCK }) |make, kind| {
        var f = Fix{};
        try f.init("special");
        defer f.deinit();
        var pb: [200]u8 = undefined;
        var zb: [200]u8 = undefined;
        var cb: [500]u8 = undefined;
        var rb: [64]u8 = undefined;
        var out = Buf.init(8192);
        defer out.free();
        const names = [_][]const u8{ "wrote", "made", "ran", "ran-made" };
        f.sh("printf mine >wrote; printf mine >ran");
        newTurn();
        try change(f.path("wrote", &pb), "one");
        try change(f.path("made", &pb), "one");
        command(&f, "printf one >ran; printf one >ran-made");
        f.sh(try std.fmt.bufPrint(&cb, "for x in wrote made ran ran-made; do rm $x; {s} $x; done", .{make}));
        try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
        for (names, 0..) |name, i| {
            var st: linux.Statx = undefined;
            try t.expectEqual(.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, f.path(name, &pb)), 0, .{ .TYPE = true }, &st)));
            try t.expectEqual(kind, st.mode & linux.S.IFMT);
            const line = try std.fmt.bufPrint(&cb, "left alone (a folder, device, pipe or socket is there now): {s}{s}", .{ name, if (i % 2 == 0) " (a copy of what it was before that turn: " else "\n" });
            if (i % 2 == 0) try t.expectEqualStrings("mine", try copyNamed(&out, line, &rb)) else try t.expect(std.mem.indexOf(u8, out.items(), line) != null);
        }
        try t.expect(newest() == 0);
        newTurn();
        try t.expect(!snapshot(f.path("wrote", &pb)));
        try t.expect(newest() == 0);
    }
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
    var l = try leftSet(t.allocator, "ign/\x00.env\x00");
    defer l.deinit(t.allocator);
    try t.expect(covered(&l, "ign/a/b") and covered(&l, ".env") and !covered(&l, "ignx") and !covered(&l, "ign"));
    var ex = Buf.init(4096);
    defer ex.free();
    try t.expect(excludeLine(&ex, "a b/*[x]?\\") and !excludeLine(&ex, "a\nb"));
    try t.expectEqualStrings("/a\\ b/\\*\\[x]\\?\\\\\n", ex.items());
    try t.expect(plainPath("a/b.txt"));
    try t.expect(!plainPath(".git/index") and !plainPath("sub/.git/HEAD") and !plainPath("a/../b") and !plainPath("a//b"));
}

test "covered says what a scan of the whole left-out list says" {
    const scan = struct {
        fn covered(list: []const u8, p: []const u8) bool {
            var it = std.mem.tokenizeScalar(u8, list, 0);
            while (it.next()) |e| if (std.mem.eql(u8, e, p) or (e[e.len - 1] == '/' and std.mem.startsWith(u8, p, e))) return true;
            return false;
        }
    }.covered;
    const share_a_start = [_][]const u8{ "ign", "ignx", "i", ".env", "a b", "x.o" };
    var rng = std.Random.DefaultPrng.init(40);
    const r = rng.random();
    var yes: usize = 0;
    var no: usize = 0;
    for (0..400) |_| {
        var list = Buf.init(1 << 16);
        defer list.free();
        for (0..r.uintLessThan(usize, 12)) |_| {
            for (0..r.uintLessThan(usize, 3)) |_| list.print("{s}/", .{share_a_start[r.uintLessThan(usize, share_a_start.len)]});
            list.print("{s}{s}\x00", .{ share_a_start[r.uintLessThan(usize, share_a_start.len)], if (r.boolean()) "/" else "" });
        }
        var set = try leftSet(t.allocator, list.items());
        defer set.deinit(t.allocator);
        for (0..50) |_| {
            var p = Buf.init(4096);
            defer p.free();
            for (0..r.uintLessThan(usize, 4)) |_| p.print("{s}/", .{share_a_start[r.uintLessThan(usize, share_a_start.len)]});
            p.print("{s}{s}", .{ share_a_start[r.uintLessThan(usize, share_a_start.len)], if (r.uintLessThan(u8, 4) == 0) "/" else "" });
            const want = scan(list.items(), p.items());
            try t.expectEqual(want, covered(&set, p.items()));
            if (want) yes += 1 else no += 1;
        }
    }
    try t.expect(yes > 1000 and no > 1000);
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
        big_files.reset();
        big_said = 0;
        unread.reset();
        unread_said = 0;
        first_snap = true;
        last_tree_ok = false;
        shell = .unknown;
        git_errors = 0;
        measured = 0;
        stop_is_news = false;
        missed.reset();
        unlock();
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
    fn unlock() void {
        if (lock_fd >= 0) sys.close(lock_fd);
        lock_fd = -1;
    }
    fn deinit(f: *Fix) void {
        unlock();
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
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, out.items(), "restored both.txt"));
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
    try t.expectEqual(@as(u16, 0o700), 0o777 & foldersMode("a/b/c/f"));
    try t.expectEqual(@as(u16, 0o750), 0o777 & foldersMode("a/f"));
    try t.expectEqual(@as(u16, 0o777), 0o777 & foldersMode("f"));
    try t.expectEqual(@as(u16, 0o700), 0o777 & foldersMode("gone/f"));
    var pb: [200]u8 = undefined;
    try t.expectEqual(@as(u16, 0o755), 0o777 & foldersMode(f.path("a/b/c/f", &pb)));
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
    for ([_][]const u8{ "again", "d/gone", "tool" }) |n| {
        var lb: [100]u8 = undefined;
        try t.expect(std.mem.indexOf(u8, out.items(), try std.fmt.bufPrint(&lb, "restored {s} (its owner and permissions are not known: only you can read it now", .{n})) != null);
    }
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
    for (1..git_errors_max) |_| try t.expect(!tree(&tb) and shell == .on);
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

fn expectObjects(want: []const u8) !void {
    var o = Buf.init(4096);
    defer o.free();
    try t.expectEqual(@as(?u8, 0), runGit(&.{ "count-objects", "-v" }, null, &o, sys.nowNs() + 10 * std.time.ns_per_s));
    var got = Buf.init(4096);
    defer got.free();
    var it = std.mem.tokenizeScalar(u8, o.items(), '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "count:") or std.mem.startsWith(u8, l, "in-pack:")) got.print("{s} ", .{l});
    try t.expectEqualStrings(want, got.items());
}

const as_t = "export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t; ";

test "a git project's packed files are copied, not compressed again: the tree is the same, with a filter, UTF-16 and line ends too" {
    const made = as_t ++ "git init -q; git config gc.auto 0; printf 'a filter=up\nw working-tree-encoding=UTF-16LE\nc text eol=crlf\n' >.gitattributes; " ++
        "git config filter.up.clean 'tr a-z A-Z'; echo lower >a; printf 'h\\0i\\0' >w; printf 'x\\r\\n' >c; echo plain >p; seq 2000 >'n 1'; " ++
        "echo old >m; echo d >d; mkdir s; echo in >s/f; ln -s p l; echo i >i; ";
    const commit = "git add -A; git commit -qm m; git repack -adq; ";
    const cases = [_]struct { what: []const u8, run: []const u8, objects: []const u8 }{
        .{ .what = "no index", .run = "", .objects = "count: 13 in-pack: 0 " },
        .{ .what = "loose objects only", .run = "git add -A; git commit -qm m; ", .objects = "count: 13 in-pack: 0 " },
        .{ .what = "packed: all but a, w, c, m, u and the trees are copied", .run = commit, .objects = "count: 7 in-pack: 11 " },
        .{ .what = "index v4", .run = "git add -A; git update-index --index-version 4; git commit -qm m; git repack -adq; ", .objects = "count: 7 in-pack: 11 " },
        .{ .what = "a delta whose base is in the history", .run = "seq 2001 >'n 1'; git add -A; git commit -qm m; seq 2000 >'n 1'; git add -A; git commit -qm m; git repack -adfq --window=50; ", .objects = "" },
        .{ .what = "an index cut short", .run = commit ++ "head -c 300 .git/index >x; mv x .git/index; ", .objects = "" },
        .{ .what = "a pack cut short", .run = commit ++ "chmod -R u+w .git/objects; for p in .git/objects/pack/*.pack; do head -c 90 $p >x; mv x $p; done; ", .objects = "" },
    };
    var first: Sha = undefined;
    for (cases, 0..) |c, i| {
        var f = Fix{};
        var nb: [32]u8 = undefined;
        try f.init(try std.fmt.bufPrint(&nb, "seed{d}", .{i}));
        defer f.deinit();
        var cb: [1900]u8 = undefined;
        f.sh(try std.fmt.bufPrint(&cb, "{s}{s}echo i >.gitignore; echo new >m; rm d; echo u >u", .{ made, c.run }));
        var tb: Sha = undefined;
        errdefer std.debug.print("{s}\n", .{c.what});
        try t.expect(tree(&tb));
        if (i == 0) first = tb;
        try t.expectEqualStrings(&first, &tb);
        if (c.objects.len > 0) try expectObjects(c.objects);
    }
}

test "undo does not need the project's .git: removed, or its objects deleted" {
    var f = Fix{};
    try f.init("gone");
    defer f.deinit();
    f.sh(as_t ++ "git init -q; echo main >m; git add -A; git commit -qm m; git checkout -qb side; mkdir d; seq 3000 >d/one; echo two >two; git add -A; git commit -qm s; git repack -adq");
    var out = Buf.init(8192);
    defer out.free();
    newTurn();
    shellBefore();
    try expectObjects("count: 2 in-pack: 3 ");
    f.sh("git checkout -q -; git branch -qD side; git reflog expire --expire=now --all; git gc -q --prune=now");
    shellAfter();
    try t.expect(!f.has("two"));
    try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("two\n", try f.read("two", &rb));
    f.sh("seq 3000 | cmp - d/one && echo same >same");
    try t.expect(f.has("same"));
    try t.expectEqual(@as(usize, 2), f.turnUndo("rm -rf .git m two", &out));
    try t.expectEqualStrings("two\n", try f.read("two", &rb));
    try t.expectEqualStrings("main\n", try f.read("m", &rb));
}

test "copied from the project's packs: only what the working directory holds and nothing hidden, also in a linked worktree" {
    var f = Fix{};
    try f.init("top/sub");
    var tb: Sha = undefined;
    var cb: [400]u8 = undefined;
    defer {
        f.deinit();
        shTest(std.fmt.bufPrintZ(&cb, "rm -rf {s}", .{std.fs.path.dirname(f.d).?}) catch unreachable);
    }
    f.sh("cd ..; " ++ as_t ++ "git init -q; echo no >no; mkdir subs; echo no2 >subs/x; echo one >sub/one; mkdir sub/s; echo two >sub/s/two; git add no subs sub; git commit -qm m; git repack -adq");
    try t.expect(tree(&tb));
    try expectObjects("count: 2 in-pack: 2 ");
    var g = Fix{};
    try g.init("linked");
    defer g.deinit();
    g.sh(try std.fmt.bufPrint(&cb, "git -C {s}/.. worktree add -q --detach {s}", .{ f.d, g.d }));
    try t.expect(tree(&tb));
    try expectObjects("count: 4 in-pack: 4 ");
}

test "copied from the project's packs: no text of a hidden file, though the files copied are deltas of such" {
    var nb: [96]u8 = undefined;
    const saved = .{ sandbox.root, sys.envp };
    var hwb: [4400]u8 = undefined;
    defer {
        sandbox.root = saved[0];
        sys.envp = &.{};
        _ = sandbox.findHidden(&hwb);
        sys.envp = saved[1];
    }
    sandbox.root = try std.fmt.bufPrint(&nb, "/tmp/awl-undo-{d}-bases", .{linux.getpid()});
    sys.envp = &.{"AWL_SANDBOX_HIDE=keys"};
    var f = Fix{ .pre = "mkdir keys pub; for i in $(seq 250); do { echo $i; seq $i 400 1000000; } >pub/$i; { cat pub/$i; echo hidden; } >keys/$i; done; " ++ as_t ++ "git init -q; git add -A; git commit -qm m; git repack -adfq" };
    try f.init("bases");
    defer f.deinit();
    try t.expectEqual(@as(usize, 1), sandbox.hiddenPaths().len);
    var hb: Sha = undefined;
    try t.expect(tree(&hb));
    try expectObjects("count: 2 in-pack: 250 ");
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

test "4: a file changed again after the turn is put back, and a copy of it kept" {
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
    try t.expectEqual(@as(usize, 3), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("one\n", try f.read("a.txt", &rb));
    try t.expectEqualStrings("one\n", try f.read("b.txt", &rb));
    try t.expect(!f.has("c.txt"));
    try t.expectEqualStrings("mine\n", try copyNamed(&out, "restored a.txt (a copy of what was there: ", &rb));
    try t.expectEqualStrings("mine\n", try copyNamed(&out, "removed c.txt (created by that turn; a copy of what was there: ", &rb));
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

test "5: nor the removal of a file that an edit created" {
    var f = Fix{};
    try f.init("race-edit");
    defer f.deinit();
    var cb: [400]u8 = undefined;
    shTest(try std.fmt.bufPrintZ(&cb, "rm -rf {s}.out; mkdir -p {s}.out {s}/n; echo outside >{s}.out/new.txt", .{ f.d, f.d, f.d, f.d }));
    defer shTest(std.fmt.bufPrintZ(&cb, "rm -rf {s}.out", .{f.d}) catch unreachable);
    var pb: [200]u8 = undefined;
    newTurn();
    try change(f.path("n/new.txt", &pb), "new");
    race_dir = f.d;
    race_hook = &swapForLink;
    var out = Buf.init(4096);
    defer out.free();
    _ = undo(&fakeWrite, &out);
    try t.expect(sys.exists(try std.fmt.bufPrint(&pb, "{s}.out/new.txt", .{f.d})));
    try t.expect(!f.has("n.old/new.txt"));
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
    f.sh("echo v2-user >x; chmod 000 x"); // the user, between turns
    var out = Buf.init(8192);
    defer out.free();
    _ = f.turnUndo("chmod 644 x", &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("v2-user\n", try f.read("x", &rb));
    if (linux.geteuid() != 0) try t.expect(std.mem.indexOf(u8, out.items(), "not tracked (commands cannot read it): x\n") != null);
}

test "R3: a file that changes between a turn's commands, not by them, stays, and a copy is kept of one they changed too" {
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
    try t.expectEqual(@as(usize, 3), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("one\n", try f.read("a.txt", &rb));
    try t.expectEqualStrings("user-edit\n", try copyNamed(&out, "a.txt (a copy of what was there: ", &rb));
    try t.expect(f.has("notes.txt") and !f.has("b.txt") and !f.has("c.txt"));
}

test "a file named two ways in one turn is saved once: /undo puts back the turn's start" {
    var f = Fix{};
    try f.init("alias");
    defer f.deinit();
    const dir = f.d;
    var ab: [96]u8 = undefined;
    const a = try std.fmt.bufPrint(&ab, "{s}/a.txt", .{dir});
    var qb: [96]u8 = undefined;
    const dot = try std.fmt.bufPrint(&qb, "{s}/./a.txt", .{dir});
    var lb: [96]u8 = undefined;
    const link = try std.fmt.bufPrint(&lb, "{s}/l.txt", .{dir});
    var lz: [96]u8 = undefined;
    _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&lz, link), 0);
    _ = linux.symlinkat("a.txt", linux.AT.FDCWD, sys.z(&lz, link));
    var tmp = Buf.init(4096);
    defer tmp.free();
    _ = fakeWrite(a, &.{"v0\n"}, null, &tmp);

    newTurn();
    try change(a, "v1\n");
    try change(dot, "v2\n");
    try change(link, "v3\n");
    // relative to the working directory, as the model usually names it
    try t.expect(snapshot("a.txt"));

    var out = Buf.init(4096);
    defer out.free();
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out)); // one record: a.txt as the turn found it
    try t.expect(std.mem.indexOf(u8, out.items(), "a copy of") == null);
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

test "when git fails twice, what commands changed stays and the rest is undone, by a rewind at once" {
    var f = Fix{};
    try f.init("gitback");
    defer f.deinit();
    const works = git;
    defer git = works;
    var out = Buf.init(8192);
    defer out.free();
    var pb: [200]u8 = undefined;
    var rb: [64]u8 = undefined;
    const stays = "could not undo what commands changed in that turn (git failed): that stays as it is\n";
    for ([_]enum { back, twice, rewind }{ .back, .twice, .rewind }) |how| {
        f.sh("printf mine >cmd; printf mine >file; printf mine >old");
        newTurn();
        const from = turn;
        try change(f.path("old", &pb), "one");
        newTurn();
        command(&f, "printf one >cmd");
        try change(f.path("file", &pb), "one");
        newTurn();
        command(&f, "printf two >cmd");
        git = "/nonexistent/git";
        out.reset();
        if (how == .rewind) {
            try t.expectEqual(@as(usize, 2), undoFrom(from, &fakeWrite, &out));
            try t.expectEqual(@as(usize, 2), std.mem.count(u8, out.items(), stays));
        } else {
            try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
            try t.expect(std.mem.indexOf(u8, out.items(), "; nothing was changed. /undo tries it again") != null);
            if (how == .back) git = works;
            try t.expectEqual(@as(usize, if (how == .back) 1 else 0), undo(&fakeWrite, &out));
            try t.expectEqual(how == .twice, std.mem.indexOf(u8, out.items(), stays ++ "nothing was undone: /undo again undoes the turn before it\n") != null);
            if (how == .twice) try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
            try t.expectEqual(@as(usize, if (how == .back) 2 else 1), undo(&fakeWrite, &out));
            try t.expectEqualStrings("mine", try f.read("file", &rb));
            try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
        }
        try t.expectEqualStrings(if (how == .back) "mine" else "two", try f.read("cmd", &rb));
        try t.expectEqualStrings("mine", try f.read("file", &rb));
        try t.expectEqualStrings("mine", try f.read("old", &rb));
        try t.expectEqual(@as(u32, 0), newest());
        git = works;
        shell = .on;
    }
}

test "/undo never goes on to an earlier turn in the same step: not when git fails twice, not after a mark, not when nothing of a turn could be put back" {
    var f = Fix{};
    try f.init("onestep");
    defer f.deinit();
    const works = git;
    defer git = works;
    var out = Buf.init(8192);
    defer out.free();
    var pb: [200]u8 = undefined;
    var rb: [64]u8 = undefined;
    const goes_on = "nothing was undone: /undo again undoes the turn before it\n";
    for ([_]enum { git_fails, git_fails_and_a_mark, a_mark_between, git_back_but_all_left_alone, file_too_big }{ .git_fails, .git_fails_and_a_mark, .a_mark_between, .git_back_but_all_left_alone, .file_too_big }) |how| {
        f.sh("rm -rf good notes; printf v1 >good; printf mine >notes");
        newTurn();
        try change(f.path("good", &pb), "v2");
        if (how == .a_mark_between) {
            newTurn();
            notRecorded(in_background);
        }
        newTurn();
        if (how == .file_too_big) notKept("big") else command(&f, "rm notes");
        if (how == .git_fails_and_a_mark) notRecorded(in_background);
        out.reset();
        if (how != .file_too_big) {
            git = "/nonexistent/git";
            try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
            try t.expect(!nothing_there and std.mem.endsWith(u8, out.items(), "/undo tries it again, and undoes the rest of that turn if it still fails\n"));
            if (how == .git_back_but_all_left_alone) {
                git = works;
                f.sh("mkdir notes");
            }
            out.reset();
        }
        try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
        git = works;
        try t.expectEqualStrings("v2", try f.read("good", &rb));
        try t.expect(!nothing_there and std.mem.endsWith(u8, out.items(), goes_on));
        try t.expectEqual(how == .git_fails_and_a_mark or how == .a_mark_between, std.mem.indexOf(u8, out.items(), "did not record (" ++ in_background ++ ")") != null);
        try t.expectEqual(how == .file_too_big, std.mem.indexOf(u8, out.items(), text_not_kept ++ ": big\n") != null);
        out.reset();
        try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
        try t.expectEqualStrings("v1", try f.read("good", &rb));
        try t.expectEqualStrings("restored good\n", out.items());
    }
    f.sh("rm -rf notes; printf mine >notes");
    command(&f, "rm notes");
    git = "/nonexistent/git";
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    out.reset();
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    try t.expect(!nothing_there and newest() == 0);
    try t.expect(std.mem.endsWith(u8, out.items(), "\nnothing was undone\n"));
    out.reset();
    notRecorded(in_background);
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    try t.expect(!nothing_there and std.mem.endsWith(u8, out.items(), "\nnothing was undone\n"));
    out.reset();
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    try t.expect(nothing_there and out.len == 0);
}

test "a write over a file too big to keep, then a command on it: /undo names the file and does not say that it stays" {
    var f = Fix{};
    try f.init("bigwrite");
    defer f.deinit();
    var out = Buf.init(8192);
    defer out.free();
    var pb: [200]u8 = undefined;
    var rb: [64]u8 = undefined;
    const big = f.path("big", &pb);
    for ([_]bool{ false, true }) |seen_as_big| {
        f.sh("truncate -s 17M big");
        newTurn();
        if (seen_as_big) command(&f, "true");
        try t.expect(!snapshot(big));
        notKept(big);
        try t.expect(fakeWrite(big, &.{"small"}, null, &out));
        wrote(big, &.{"small"});
        command(&f, "printf mid >big");
        out.reset();
        _ = undo(&fakeWrite, &out);
        try t.expectEqualStrings(if (seen_as_big) "mid" else "small", try f.read("big", &rb));
        try t.expectEqual(!seen_as_big, std.mem.indexOf(u8, out.items(), "restored big (a copy of what was there: ") != null);
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, out.items(), "what was there before awl wrote it could not be kept (over 16 MB, not readable, or no room left for it) and does not come back: big\n"));
        try t.expectEqual(seen_as_big, std.mem.indexOf(u8, out.items(), big_changed ++ ": big\n") != null);
        try t.expect(std.mem.indexOf(u8, out.items(), "stays") == null);
    }
}

test "a command that makes, changes or removes a file over 16 MB: /undo stops at its turn and names the file" {
    var f = Fix{};
    try f.init("bigcommand");
    defer f.deinit();
    var out = Buf.init(64 << 10);
    defer out.free();
    var pb: [200]u8 = undefined;
    var rb: [64]u8 = undefined;
    for ([_][]const u8{ "printf small >big", "truncate -s 18M big", "rm big", "truncate -s 17M other", "touch -d 2001-01-01 big", "for i in $(seq 1 130); do truncate -s 17M n$i; done" }, 0..) |cmd, i| {
        f.sh("rm -f other; truncate -s 17M big; printf v1 >good");
        newTurn();
        try change(f.path("good", &pb), "v2");
        newTurn();
        command(&f, cmd);
        newTurn();
        command(&f, "true");
        out.reset();
        try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
        try t.expectEqualStrings("v2", try f.read("good", &rb));
        try t.expectEqual(@as(usize, if (i == 5) list_max else 1), std.mem.count(u8, out.items(), big_changed));
        try t.expectEqual(i == 5, std.mem.indexOf(u8, out.items(), "\nand more\n") != null);
        if (i < 5) try t.expect(std.mem.indexOf(u8, out.items(), if (i == 3) big_changed ++ ": other\n" else big_changed ++ ": big\n") != null);
        try t.expect(std.mem.endsWith(u8, out.items(), "nothing was undone: /undo again undoes the turn before it\n"));
        try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
        try t.expectEqualStrings("v1", try f.read("good", &rb));
    }
    f.sh("printf old >log");
    newTurn();
    command(&f, "truncate -s 17M log");
    out.reset();
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectEqualStrings("old", try f.read("log", &rb));
    try t.expect(std.mem.indexOf(u8, out.items(), big_changed) == null);
}

test "a big file that a background job goes on writing: every turn can be undone, and /undo names the file once per step" {
    var f = Fix{};
    try f.init("biglog");
    defer f.deinit();
    var out = Buf.init(8192);
    defer out.free();
    var rb: [64]u8 = undefined;
    f.sh("truncate -s 17M log; printf 0 >good");
    for ([_][]const u8{ "printf 1 >good", "true", "true", "printf 2 >good", "true" }) |cmd| {
        newTurn();
        shellBefore();
        f.sh("echo line >>log");
        f.sh(cmd);
        shellAfter();
        f.sh("echo line >>log");
    }
    for ([_]struct { usize, []const u8 }{ .{ 0, "2" }, .{ 1, "1" }, .{ 0, "1" }, .{ 1, "0" } }) |want| {
        out.reset();
        try t.expectEqual(want[0], undo(&fakeWrite, &out));
        try t.expectEqualStrings(want[1], try f.read("good", &rb));
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, out.items(), big_changed ++ ": log\n"));
    }
    newTurn();
    command(&f, "true");
    f.sh("echo mine >>log");
    command(&f, "true");
    out.reset();
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    try t.expect(nothing_there and out.len == 0);
}

test "when /undo undoes a turn that is not the last one, it names that turn by its prompt" {
    var f = Fix{};
    try f.init("whichturn");
    defer f.deinit();
    const conversation_was = session.path;
    defer session.path = conversation_was;
    session.path = "/which-turn.jsonl";
    var out = Buf.init(8192);
    defer out.free();
    f.sh("printf ign >.gitignore; printf 0 >good");
    for ([_][2][]const u8{ .{ "make\x1b[2J it\n1", "printf 1 >good" }, .{ "a long prompt " ** 9, "printf 2 >good" }, .{ "only an ignored file", "echo x >ign" } }) |turn_of| {
        newTurn();
        turnBegan(turn_of[0]);
        command(&f, turn_of[1]);
    }
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectEqualStrings("a long prompt a long prompt a long prompt a long prompt a l\u{2026}", earlier_turn);
    try t.expect(std.mem.indexOf(u8, out.items(), "a long") == null);
    out.reset();
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expect(std.mem.startsWith(u8, earlier_turn, "make") and std.mem.indexOfAny(u8, earlier_turn, "\x1b\n") == null);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, out.items(), "\n"));
    newTurn();
    turnBegan("the last one");
    command(&f, "printf 3 >good");
    out.reset();
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectEqualStrings("", earlier_turn);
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

const Saved = struct { turn: u32, name: u8, from: usize, len: usize };

fn expectSaved(f: *Fix, want: []const Saved, bytes: []const u8) !void {
    var room = Buf.init(max_file);
    defer room.free();
    var pb: [200]u8 = undefined;
    var off: usize = 0;
    var k: usize = 0;
    while (off < log.len) {
        const r = at(off);
        off = r.end;
        if (r.kind != .text or r.turn == undone) continue;
        const w = want[k];
        const was = bytes[w.from..][0..w.len];
        try t.expectEqual(w.turn, r.turn);
        try t.expectEqualStrings(f.path(&.{w.name}, &pb), r.path);
        try t.expect(std.mem.eql(u8, was, wholeText(r, &room)));
        try t.expectEqualStrings(&shaOf(&.{was}), &shaIn(r));
        k += 1;
    }
    try t.expectEqual(want.len, k);
}

fn edited(rnd: std.Random, now: *Buf) void {
    for (0..1 + rnd.uintLessThan(usize, 5)) |_| {
        var next = Buf.init(4 << 20);
        defer next.free();
        const from = rnd.uintAtMost(usize, now.len);
        const n = @min(now.len - from, rnd.uintLessThan(usize, if (rnd.uintLessThan(u32, 30) == 0) 1 << 17 else 300));
        const fresh = rnd.uintLessThan(u32, 60) == 0;
        if (!fresh) next.add(now.items()[0..from]);
        for (0..if (fresh) 900 else rnd.uintLessThan(usize, 12)) |_| next.print("new {d}\n", .{rnd.int(u64)});
        next.add(now.items()[from + n ..]);
        if (rnd.boolean()) next.add(now.items()[from..][0..n]);
        now.reset();
        now.add(next.items());
    }
}

test "a file edited in many turns is held once, and each /undo gives the bytes of its turn back" {
    var f = Fix{};
    try f.init("pieces");
    defer f.deinit();
    var pb: [200]u8 = undefined;
    const p = f.path("a", &pb);
    var now = Buf.init(4 << 20);
    defer now.free();
    var all = Buf.init(64 << 20);
    defer all.free();
    var rnd = std.Random.DefaultPrng.init(7);
    for (0..5000) |i| now.print("line {d} {d}\n", .{ i, rnd.random().int(u32) });
    var ends: [61]usize = @splat(0);
    for (0..60) |k| {
        try fileTest(p, now.items());
        all.add(now.items());
        ends[k + 1] = all.len;
        newTurn();
        const before = mark();
        try t.expect(snapshot(p));
        const after = mark();
        try t.expect(after > before and snapshot(p) and mark() == after);
        const at_ = rnd.random().uintLessThan(usize, now.len - 20);
        @memcpy(now.items()[at_..][0..8], "changed\n");
        try t.expect(fakeWrite(p, &.{now.items()}, null, &all));
        try t.expect(snapshot(p) and mark() > after);
        forget(after);
        try t.expectEqual(after, mark());
    }
    try t.expect(log.len < 2 * ends[1]);
    var out = Buf.init(1 << 16);
    defer out.free();
    var rb: [1 << 19]u8 = undefined;
    var k: usize = 60;
    while (k > 0) {
        k -= 1;
        try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
        try t.expect(std.mem.eql(u8, all.items()[ends[k]..ends[k + 1]], try f.read("a", &rb)));
    }
    try t.expectEqual(@as(usize, 0), log.len);
}

test "conversations that edit the same files undo their turns in any order, and every other turn keeps its bytes" {
    var f = Fix{};
    try f.init("mixed");
    defer f.deinit();
    const path_was = session.path;
    defer session.path = path_was;
    f.sh("touch s0.jsonl s1.jsonl s2.jsonl");
    var sb: [3][200]u8 = undefined;
    var talks: [3][]const u8 = undefined;
    for (&talks, 0..) |*s, i| s.* = f.path(([_][]const u8{ "s0.jsonl", "s1.jsonl", "s2.jsonl" })[i], &sb[i]);
    var prng = std.Random.DefaultPrng.init(11);
    const rnd = prng.random();
    var bytes = Buf.init(256 << 20);
    defer bytes.free();
    var want: std.ArrayList(Saved) = .empty;
    defer want.deinit(t.allocator);
    var out = Buf.init(1 << 20);
    defer out.free();
    var now = Buf.init(4 << 20);
    defer now.free();
    var pb: [200]u8 = undefined;
    for ("abc") |c| {
        now.reset();
        for (0..1500) |i| now.print("{c} {d} {d}\n", .{ c, i, rnd.int(u32) });
        try fileTest(f.path(&.{c}, &pb), now.items());
    }
    var between: usize = 0;
    for (0..400) |step| {
        if (step == 150) {
            forked(talks[0], talks[1]);
            f.sh("rm s0.jsonl");
        }
        session.path = talks[if (step < 150) rnd.uintLessThan(usize, 3) else 1 + rnd.uintLessThan(usize, 2)];
        out.reset();
        if (rnd.uintLessThan(u32, 5) < 3) {
            newTurn();
            for ("abc") |c| if (rnd.boolean()) {
                const p = f.path(&.{c}, &pb);
                now.reset();
                now.add(readAll(std.heap.page_allocator, p).?);
                try want.append(t.allocator, .{ .turn = turn, .name = c, .from = bytes.len, .len = now.len });
                bytes.add(now.items());
                edited(rnd, &now);
                try change(p, now.items());
            };
        } else {
            const tn = newest();
            if (tn == 0) continue;
            const back = rnd.uintLessThan(u32, 6) == 0;
            const from = if (back) tn -| 4 + 1 else tn;
            var gone_: [8]u32 = @splat(0);
            var n: usize = 0;
            var u = tn;
            while (u >= from and u > 0) : (u -= 1) if (mine(u)) {
                gone_[n] = u;
                n += 1;
            };
            _ = if (back) undoFrom(from, &fakeWrite, &out) else undo(&fakeWrite, &out);
            var k: usize = want.items.len;
            var last: [3]?Saved = @splat(null);
            while (k > 0) {
                k -= 1;
                if (std.mem.indexOfScalar(u32, gone_[0..n], want.items[k].turn) == null) continue;
                const w = want.orderedRemove(k);
                last[w.name - 'a'] = w;
                between += @intFromBool(k < want.items.len);
            }
            for (last) |l| if (l) |w| {
                const got = readAll(std.heap.page_allocator, f.path(&.{w.name}, &pb)).?;
                try t.expect(std.mem.eql(u8, bytes.items()[w.from..][0..w.len], got));
            };
        }
        try expectSaved(&f, want.items, bytes.items());
    }
    try t.expect(between > 20 and want.items.len > 20);
    for (talks[1..]) |s| {
        session.path = s;
        _ = undoFrom(1, &fakeWrite, &out);
    }
    try t.expectEqual(@as(usize, 0), log.len);
}

test "a text held as pieces is whole in the copies that /undo makes" {
    var f = Fix{};
    try f.init("piececopy");
    defer f.deinit();
    var pb: [200]u8 = undefined;
    const p = f.path("a", &pb);
    var one = Buf.init(1 << 16);
    defer one.free();
    for (0..500) |i| one.print("line {d}\n", .{i});
    var out = Buf.init(1 << 16);
    defer out.free();
    var rb: [1 << 16]u8 = undefined;
    var two_b: [1 << 16]u8 = undefined;
    const two = try std.fmt.bufPrint(&two_b, "{s}by hand\n", .{one.items()});
    try fileTest(p, one.items());
    newTurn();
    try change(p, "short\n");
    newTurn();
    try fileTest(p, one.items());
    try t.expect(snapshot(p));
    try fileTest(p, two);
    try t.expect(snapshot(p));
    var off: usize = 0;
    var n: usize = 0;
    while (off < log.len) : (off = at(off).end) n += @intFromBool(at(off).pieces);
    try t.expectEqual(@as(usize, 2), n);
    try fileTest(p, "by hand again\n");
    const no = struct {
        fn no(_: []const u8, _: []const []const u8, _: ?Was, _: *Buf) bool {
            return false;
        }
    }.no;
    _ = undo(&no, &out);
    try t.expectEqualStrings(one.items(), try copyNamed(&out, " (a copy of what it was before that turn: ", &rb));
    try t.expectEqualStrings(two, try copyNamed(&out, " held another text during that turn (a copy of it: ", &rb));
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
    Fix.unlock();
    setup(try std.fmt.bufPrint(&sb, "{s}.state", .{f.d})); // the next session
    try t.expectEqual(.on, shell);
}

const FailingGit = struct {
    works: [:0]const u8,
    b: [200]u8 = undefined,

    fn start(g: *FailingGit, f: *Fix, adds_that_fail: usize) !void {
        try g.startWith(f, adds_that_fail, "$1", "add", "exit 128");
    }
    fn startWith(g: *FailingGit, f: *Fix, fail: usize, arg: []const u8, is: []const u8, end: []const u8) !void {
        g.works = git;
        var cb: [900]u8 = undefined;
        shTest(try std.fmt.bufPrintZ(&cb, "echo {d} >{s}.state/left; printf '%s\\n' '#!/bin/sh' 'if [ \"{s}\" = {s} ]; then read n <{s}.state/left; [ $n -gt 0 ] && echo $((n - 1)) >{s}.state/left && {s}; fi' 'exec {s} \"$@\"' >{s}.state/git; chmod +x {s}.state/git", .{ fail, f.d, arg, is, f.d, f.d, end, git, f.d, f.d }));
        git = try std.fmt.bufPrintZ(&g.b, "{s}.state/git", .{f.d});
    }
    fn stop(g: *const FailingGit) void {
        git = g.works;
    }
};
const every_try = 1 + more_tries;

test "after a turn whose commands were not recorded, the first /undo changes nothing and says so, and the next one goes on" {
    var f = Fix{};
    try f.init("missed");
    defer f.deinit();
    var out = Buf.init(8192);
    defer out.free();
    var pb: [200]u8 = undefined;
    var rb: [64]u8 = undefined;
    for ([_]enum { before, after, untracked, background }{ .before, .after, .untracked, .background }) |how| {
        f.sh("printf v1 >good; printf notes >notes");
        newTurn();
        try change(f.path("good", &pb), "v2");
        var failing: FailingGit = undefined;
        for (0..2) |_| {
            newTurn();
            if (how == .untracked) shell = .off;
            shell_why = "a test";
            if (how == .before) try failing.start(&f, every_try);
            shellBefore();
            if (how == .before) failing.stop();
            f.sh("rm -f notes");
            if (how == .after) try failing.start(&f, every_try);
            if (how == .background) notRecorded(in_background) else shellAfter();
            if (how == .after) failing.stop();
        }
        out.reset();
        try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
        try t.expectEqualStrings("v2", try f.read("good", &rb));
        try t.expect(std.mem.endsWith(u8, out.items(), "nothing was undone: /undo again undoes the turn before it\n"));
        const why = switch (how) {
            .before, .after => git_error,
            .untracked => "a test",
            .background => in_background,
        };
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, out.items(), "a command ran that awl did not record ("));
        try t.expect(std.mem.indexOf(u8, out.items(), why) != null);
        try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
        try t.expectEqualStrings("v1", try f.read("good", &rb));
        try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
        try t.expect(nothing_there);
        shell = .on;
    }
}

test "a turn of which only a later command was not recorded: /undo puts back the rest and names that command" {
    var f = Fix{};
    try f.init("later");
    defer f.deinit();
    var out = Buf.init(8192);
    defer out.free();
    var pb: [200]u8 = undefined;
    var rb: [64]u8 = undefined;
    for ([_]bool{ true, false }) |before_fails| {
        f.sh("printf v1 >good; printf seen >seen; printf mine >notes");
        newTurn();
        try change(f.path("good", &pb), "v2");
        newTurn();
        command(&f, "rm seen; printf one >notes");
        var failing: FailingGit = undefined;
        if (before_fails) try failing.start(&f, every_try);
        shellBefore();
        if (before_fails) failing.stop() else try failing.start(&f, every_try);
        f.sh("printf two >notes");
        shellAfter();
        if (!before_fails) failing.stop();
        out.reset();
        try t.expectEqual(@as(usize, 2), undo(&fakeWrite, &out));
        try t.expectEqualStrings("seen", try f.read("seen", &rb));
        try t.expectEqualStrings("mine", try f.read("notes", &rb));
        try t.expectEqualStrings("two", try copyNamed(&out, "restored notes (a copy of what was there: ", &rb));
        try t.expectEqualStrings("v2", try f.read("good", &rb));
        try t.expectEqual(@as(usize, 1), std.mem.count(u8, out.items(), "a command ran that awl did not record (" ++ git_error ++ ")"));
        try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
        try t.expectEqualStrings("v1", try f.read("good", &rb));
    }
}

test "a rewind names the commands since then that were not recorded, and each conversation only its own" {
    var f = Fix{};
    try f.init("missedrewind");
    defer f.deinit();
    const conversation_was = session.path;
    defer session.path = conversation_was;
    var out = Buf.init(8192);
    defer out.free();
    var pb: [200]u8 = undefined;
    session.path = "/the-one.jsonl";
    newTurn();
    const from = turn;
    try change(f.path("good", &pb), "v1");
    newTurn();
    notRecorded(in_background);
    session.path = "/the-other.jsonl";
    newTurn();
    try change(f.path("other", &pb), "v1");
    try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    try t.expect(std.mem.indexOf(u8, out.items(), "did not record") == null);
    session.path = "/the-one.jsonl";
    notUndone(from, &out);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, out.items(), "did not record (" ++ in_background ++ ")"));
    out.reset();
    try t.expectEqual(@as(usize, 1), undoFrom(from, &fakeWrite, &out));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, out.items(), "did not record (" ++ in_background ++ ")"));
    try t.expect(!f.has("good"));
    out.reset();
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    try t.expectEqualStrings("", out.items());
}

test "git add that fails once is tried again; one snapshot that fails keeps tracking on and the index, three in a row stop it, and that is news once" {
    var f = Fix{};
    try f.init("giterror");
    defer f.deinit();
    f.sh("echo one >a.txt");
    var tb: [40]u8 = undefined;
    var pb: [700]u8 = undefined;
    var failing: FailingGit = undefined;
    try failing.start(&f, more_tries);
    try t.expect(tree(&tb) and shell == .on);
    failing.stop();
    try failing.start(&f, every_try * (git_errors_max - 1));
    f.sh("echo two >a.txt");
    for (1..git_errors_max) |_| {
        try t.expect(!tree(&tb) and shell == .on);
        try t.expect(sys.exists(own(&pb, "index")));
    }
    try t.expect(tree(&tb) and shell == .on);
    failing.stop();
    try failing.start(&f, every_try * git_errors_max);
    defer failing.stop();
    for (0..git_errors_max) |_| {
        try t.expect(stopNews() == null);
        try t.expect(!tree(&tb));
    }
    try t.expectEqual(.off, shell);
    try t.expectEqualStrings(git_error, stopNews().?);
    try t.expect(stopNews() == null);
}

test "a git that a signal ends is a failure like others: recording goes on, and only three in a row stop it" {
    var f = Fix{};
    try f.init("gitkilled");
    defer f.deinit();
    f.sh("echo one >a.txt");
    var tb: [40]u8 = undefined;
    var pb: [700]u8 = undefined;
    try t.expect(tree(&tb));
    var failing: FailingGit = undefined;
    try failing.startWith(&f, git_errors_max - 1, "$1", "add", "kill -9 $$");
    f.sh("echo two >a.txt");
    for (1..git_errors_max) |_| try t.expect(!tree(&tb) and shell == .on and sys.exists(own(&pb, "index")));
    try t.expect(tree(&tb) and shell == .on);
    failing.stop();
    try failing.startWith(&f, 1, "$1", "add", ": >$GIT_INDEX_FILE.lock && exit 137");
    try t.expect(tree(&tb));
    failing.stop();
    try failing.startWith(&f, 1, "$5", "-c", "kill -9 $$");
    newTurn();
    shellBefore();
    try t.expect(!before_recorded and shell == .on);
    shellBefore();
    try t.expect(before_recorded);
    failing.stop();
    try failing.startWith(&f, git_errors_max, "$1", "add", "kill -9 $$");
    defer failing.stop();
    for (1..git_errors_max) |_| try t.expect(!tree(&tb) and shell == .on);
    try t.expect(!tree(&tb) and shell == .off);
    try t.expectEqualStrings(git_error, stopNews().?);
}

test "git add that fails slowly until the time is over is an error of git, not a folder that is too big, at the first snapshot too" {
    var f = Fix{};
    try f.init("slowerror");
    defer f.deinit();
    const saved = .{ git, first_ms };
    defer git, first_ms = saved;
    var cb: [900]u8 = undefined;
    var gb: [200]u8 = undefined;
    var pb: [700]u8 = undefined;
    var tb: [40]u8 = undefined;
    shTest(try std.fmt.bufPrintZ(&cb, "printf '%s\\n' '#!/bin/sh' 'if [ \"$1\" = add ]; then if /bin/mkdir {s}.state/once; then /bin/sleep 0.1; else /bin/rmdir {s}.state/once; /bin/sleep 3; fi; exit 128; fi' 'exec {s} \"$@\"' >{s}.state/git; chmod +x {s}.state/git", .{ f.d, f.d, git, f.d, f.d }));
    first_ms = 2000;
    for ([_]bool{ true, false }) |first| {
        git = try std.fmt.bufPrintZ(&gb, "{s}.state/git", .{f.d});
        for (1..git_errors_max) |_| {
            first_snap = first;
            try t.expect(!tree(&tb));
            try t.expect(timed_out);
            try t.expectEqual(.on, shell);
            try t.expect(!sys.exists(inShadow(&pb, "too-big")));
        }
        first_snap = first;
        try t.expect(!tree(&tb) and shell == .off);
        try t.expectEqualStrings(git_error, stopNews().?);
        try t.expect(!sys.exists(inShadow(&pb, "too-big")));
        git = saved[0];
        shell = .on;
        try t.expect(tree(&tb));
    }
}

test "how much of a disk must be free: 500 MB, or a tenth of a disk under 5 GB" {
    const mb = 1 << 20;
    for ([_][2]u64{ .{ 1 << 40, 500 }, .{ 5_000 * mb, 500 }, .{ 3_000 * mb, 300 }, .{ 60 * mb, 6 } }) |c| try t.expectEqual(c[1] * mb, leastFree(c[0]));
}

test "a first snapshot is not taken on an almost full disk, and one that fails there gives the disk as the reason" {
    var f = Fix{};
    try f.init("fulldisk");
    defer f.deinit();
    f.sh("echo one >a.txt");
    var tb: [40]u8 = undefined;
    var pb: [700]u8 = undefined;
    const almost_full = Disk{ .size = 60 << 20, .free = 5 << 20 };
    defer disk_of_a_test = null;
    disk_of_a_test = almost_full;
    try t.expect(!tree(&tb) and shell == .off and first_snap);
    try t.expect(std.mem.indexOf(u8, stopNews().?, "almost full") != null);
    try t.expect(!sys.exists(own(&pb, "index")));
    disk_of_a_test = null;
    shell = .on;
    try t.expect(tree(&tb));
    var failing: FailingGit = undefined;
    try failing.start(&f, every_try);
    defer failing.stop();
    disk_of_a_test = almost_full;
    try t.expect(!tree(&tb) and shell == .off);
    try t.expect(std.mem.indexOf(u8, stopNews().?, "almost full") != null);
}

test "a full store or an almost full disk stops the snapshots with the reason, and what was recorded can still be undone" {
    var f = Fix{};
    try f.init("room");
    defer f.deinit();
    const saved = store_most;
    defer store_most, disk_of_a_test = .{ saved, null };
    var out = Buf.init(8192);
    defer out.free();
    var rb: [64]u8 = undefined;
    for ([_][]const u8{ "over 2 GB", "almost full" }) |why| {
        f.sh("printf one >a.txt; printf keep >b.txt");
        newTurn();
        shellBefore();
        f.sh("printf two >a.txt");
        try t.expectEqual(.on, shell);
        measured = 0;
        if (std.mem.eql(u8, why, "over 2 GB")) store_most = 0 else disk_of_a_test = .{ .size = 10_000 << 20, .free = 499 << 20 };
        shellAfter();
        try t.expectEqual(.off, shell);
        try t.expect(std.mem.indexOf(u8, stopNews().?, why) != null);
        newTurn();
        command(&f, "rm b.txt");
        out.reset();
        try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
        try t.expect(!nothing_there and std.mem.indexOf(u8, out.items(), why) != null);
        try t.expectEqualStrings("two", try f.read("a.txt", &rb));
        try t.expectEqual(@as(usize, 1), undo(&fakeWrite, &out));
        try t.expectEqualStrings("one", try f.read("a.txt", &rb));
        store_most, disk_of_a_test = .{ saved, null };
        shell = .on;
    }
}

test "X1: a file in a folder made unreadable between turns is left out, not written back with its old bytes" {
    var f = Fix{};
    try f.init("x1");
    defer f.deinit();
    f.sh("mkdir d; echo v1 >d/x");
    var tb: [40]u8 = undefined;
    try t.expect(tree(&tb));
    f.sh("echo v2-user >d/x; chmod 000 d");
    var out = Buf.init(8192);
    defer out.free();
    _ = f.turnUndo("chmod 755 d", &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("v2-user\n", try f.read("d/x", &rb));
}

test "X4: a file that cannot be read is left alone, and what it was is kept" {
    if (linux.geteuid() == 0) return error.SkipZigTest;
    var f = Fix{};
    try f.init("x4");
    defer f.deinit();
    f.sh("echo v1 >a; echo v1 >b; chmod 644 a b");
    var out = Buf.init(8192);
    defer out.free();
    newTurn();
    shellBefore();
    f.sh("chmod 000 a; echo v2 >b; chmod 000 b");
    shellAfter();
    f.sh("chmod 644 a; echo user-after-turn >a");
    _ = undo(&fakeWrite, &out);
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("v1\n", try f.read("a", &rb));
    try t.expectEqualStrings("user-after-turn\n", try copyNamed(&out, "a (a copy of what was there: ", &rb));
    try t.expectEqualStrings("v1\n", try copyNamed(&out, "left alone (it cannot be read, so no copy of it can be kept): b (a copy of what it was before that turn: ", &rb));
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

test "X7: an object in the shadow repository that is not what its name says: nothing changes" {
    var f = Fix{};
    try f.init("x7");
    defer f.deinit();
    f.sh("echo v1-unique-x7 >a.txt; echo other >o.txt");
    var out = Buf.init(8192);
    defer out.free();
    newTurn();
    shellBefore();
    f.sh("echo v2 >a.txt");
    shellAfter();
    var cb: [700]u8 = undefined;
    f.sh(try std.fmt.bufPrint(&cb, "o() {{ h=$(echo $1 | git hash-object --stdin); echo {s}/objects/${{h%${{h#??}}}}/${{h#??}}; }}; cp -f $(o other) $(o v1-unique-x7)", .{shadow}));
    try t.expectEqual(@as(usize, 0), undo(&fakeWrite, &out));
    var rb: [64]u8 = undefined;
    try t.expectEqualStrings("v2\n", try f.read("a.txt", &rb));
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
    Fix.unlock();
    setup(try std.fmt.bufPrint(&sb, "{s}.state", .{f.d})); // the next session
    try t.expectEqual(.off, shell);
    var qb: [700]u8 = undefined;
    shTest(try std.fmt.bufPrintZ(&cb, "touch -d '2 days ago' {s}", .{inShadow(&qb, "too-big")}));
    Fix.unlock();
    setup(try std.fmt.bufPrint(&sb, "{s}.state", .{f.d})); // a day later
    try t.expectEqual(.on, shell);
}

test "refs/undo keeps what undo wrote back" {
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
    var lines = std.mem.splitScalar(u8, o.items(), '\n');
    var before: []const u8 = "";
    while (lines.next()) |l| if (l.len > 41) {
        if (std.mem.endsWith(u8, l[0 .. l.len - 41], "-b0")) before = l[l.len - 40 ..];
    };
    var bb: [128]u8 = undefined;
    const bref = try std.fmt.bufPrintZ(&bb, "{s}:k", .{before});
    var o2 = Buf.init(4096);
    defer o2.free();
    try t.expectEqual(@as(?u8, 0), runGit(&.{ "cat-file", "-p", bref }, null, &o2, sys.nowNs() + 5 * std.time.ns_per_s));
    try t.expectEqualStrings("v1\n", o2.items());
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
    var f = Fix{ .pre = "echo s1 >secret.txt; mkdir keys; echo k1 >keys/a; echo x1 >x.txt; " ++ as_t ++ "git init -q; git add -A; git commit -qm m; git repack -adq" };
    try f.init("hide");
    defer f.deinit();
    try t.expectEqual(@as(usize, 2), sandbox.hiddenPaths().len);
    var hb: Sha = undefined;
    try t.expect(tree(&hb));
    try expectObjects("count: 1 in-pack: 1 ");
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
