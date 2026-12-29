//! Sessions: one JSON message per line in ~/.local/state/awl/sessions/<utc>.jsonl.
const std = @import("std");
const redact = @import("redact.zig");
const linux = std.os.linux;
const sys = @import("sys.zig");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const marked = @import("marked.zig");
const Str = @import("jint.zig").Str;

pub var fd: sys.fd_t = -1;
pub var path_b: [512]u8 = undefined;
pub var path: []const u8 = "";

pub fn dirPath(buf: []u8) ?[]const u8 {
    return dir(buf);
}

fn dir(buf: []u8) ?[]const u8 {
    if (sys.getenv("XDG_STATE_HOME")) |x| return std.fmt.bufPrint(buf, "{s}/awl/sessions", .{x}) catch null;
    const home = sys.getenv("HOME") orelse return null;
    return std.fmt.bufPrint(buf, "{s}/.local/state/awl/sessions", .{home}) catch null;
}

pub fn mkdirs(p: []const u8) void {
    var zb: [4096]u8 = undefined;
    var i: usize = 1;
    while (i <= p.len) : (i += 1) {
        if (i < p.len and p[i] != '/') continue;
        _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, p[0..i]), 0o700);
    }
}

pub var cwd_b: [4096]u8 = undefined;
pub var start_cwd: []const u8 = ".";
pub var meta_b: [32768]u8 = undefined;
pub var start_meta: []const u8 = "";

/// The meta line (line 1) of the session files this process starts: awl's version, the model, the
/// working directory. `cwd` stays last: `describe` matches the line's end. Set at startup and again
/// when /model switches, so a later /new names the model in use.
pub fn setMeta(model: []const u8, cwd: []const u8) void {
    var w = Buf.init((model.len + cwd.len) * 6 + 128);
    defer w.free();
    for ([_][]const u8{ model, "" }) |name| {
        w.reset();
        w.add("{\"awl\":\"" ++ @import("build_options").version ++ "\",\"model\":");
        bufm.str(&w, name);
        w.add(",\"cwd\":");
        bufm.str(&w, cwd);
        w.byte('}');
        if (w.len <= meta_b.len) break;
    }
    const k = @min(w.len, meta_b.len);
    @memcpy(meta_b[0..k], w.items()[0..k]);
    start_meta = meta_b[0..k];
    if (cwd.ptr != &cwd_b) {
        const c = @min(cwd.len, cwd_b.len);
        @memcpy(cwd_b[0..c], cwd[0..c]);
        start_cwd = cwd_b[0..c];
    }
}

/// Start a new session file with the saved meta line (see main).
pub fn restart() void {
    close();
    create(start_meta);
}

/// Start a new session file. Failure leaves sessions off (fd = -1).
pub fn create(meta: []const u8) void {
    if (!open_(meta)) return;
    if (on_start) |f| f("new");
}

/// Said once per session file when it cannot be made or a line cannot be written (no permission, a
/// full disk): awl goes on, and the user knows this conversation is not being saved. Set by main.
pub var on_lost: ?*const fn () void = null;
pub var opened: u32 = 0;
pub const Place = struct {
    id: u32 = 0,
    line: u32 = 0,
    path: [512]u8 = undefined,
    path_n: usize = 0,

    pub fn copied(at: *Place, from: u32, upto: u32) void {
        if (at.id == from and at.line < upto) at.* = in(at.line);
    }
};
fn in(line: u32) Place {
    var at = Place{ .id = opened, .line = line, .path_n = path.len };
    @memcpy(at.path[0..path.len], path);
    return at;
}
pub fn here() Place {
    return in(lines);
}
var lost = false;
pub var late = Buf.init(256 << 20);

fn grow(f: sys.fd_t, rest: *Buf, bytes: []const u8, end: []const u8) void {
    var n: usize = 0;
    if (rest.len == 0) {
        const iov = [_]std.posix.iovec_const{ .{ .base = bytes.ptr, .len = bytes.len }, .{ .base = end.ptr, .len = end.len } };
        const rc = linux.writev(f, &iov, 2);
        if (linux.errno(rc) == .SUCCESS) n = rc;
        if (n == bytes.len + end.len) return;
    }
    rest.add(bytes[@min(n, bytes.len)..]);
    rest.add(end[n -| bytes.len..]);
    n = sys.written(f, rest.items());
    std.mem.copyForwards(u8, rest.items(), rest.items()[n..]);
    rest.truncate(rest.len - n);
}

pub fn writeLate() void {
    if (lost and fd >= 0) grow(fd, &late, "", "");
}

pub fn savedWhole() bool {
    writeLate();
    return !lost or (fd >= 0 and late.len == 0);
}

var warned_unsaved: ?[2]u32 = null;

pub fn asksBeforeLosingItsEnd() bool {
    if (fd < 0 or savedWhole()) return false;
    const now = [2]u32{ opened, lines };
    if (warned_unsaved) |w| if (std.mem.eql(u32, &w, &now)) return false;
    warned_unsaved = now;
    return true;
}

fn notSaved() void {
    if (lost) return;
    lost = true;
    if (on_lost) |f| f();
}

fn open_(meta: []const u8) bool {
    lines = 0;
    lost = false;
    late.reset();
    viewReset();
    fd = newFile(&path_b, &path) orelse {
        notSaved();
        return false;
    };
    _ = linux.flock(fd, LOCK_EX | LOCK_NB); // see load
    opened += 1;
    append(meta);
    @import("agents.zig").begin();
    return true;
}

// ---- records: what happened besides the messages, and when ----
// A record is a line {"awl":"<kind>","t":"<UTC time>",…}. Everything that reads a session for its
// messages already skips a line with an "awl" key (the meta line has one): `load`, the view, the
// ← view, an embedder (docs/embedding.md). So records never reach the model, and a session file
// written with them resumes in an awl from before they existed. A record about a message comes
// right before it: `prompt` before a user message, `request` before the assistant message it
// produced, `tool` before a tool result.

/// Writes this process's `start` record (agent.zig's sessionStart): set by main, so a unit test
/// that opens no session writes nothing. `how`: new, resume or rewind.
pub var on_start: ?*const fn (how: []const u8) void = null;

var rec = Buf.init(32 << 20);
const record_most = 1 << 16;
var rec_most: usize = record_most;
var prompts = Buf.init(1 << 30);

pub fn forgetPrompts() void {
    prompts.reset();
}

pub fn keepPrompt(text: marked.Text) []const u8 {
    const from = prompts.len;
    var messages = text.messages();
    prompts.add(messages.first());
    while (messages.next()) |message| {
        prompts.add("\n\n");
        prompts.add(message);
    }
    if (!prompts.full()) return prompts.items()[from..];
    prompts.truncate(from);
    return "";
}

const typed_key = ",\"typed\":";
const typed_line = "{\"awl\":\"typed\",";

pub fn typedRecord(text: marked.Text) void {
    if (text.bytes.len == 0 or event(.typed, sys.wallMs()) == null) return;
    addTyped(text);
    eventEnd();
}

fn addTyped(text: marked.Text) void {
    var b = Buf.init(2 * text.bytes.len);
    defer b.free();
    text.addForFile(&b);
    rec.add(typed_key);
    const from = rec.len;
    bufm.str(&rec, b.items());
    rec_most = @min(record_most + rec.len - from, rec.cap);
}

fn promptIn(line: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, line, typed_line) or !endsWhole(line)) return "";
    const at = std.mem.indexOf(u8, line, typed_key ++ "\"") orelse return "";
    const text = line[at + typed_key.len + 1 ..];
    var b = Buf.init(text.len);
    defer b.free();
    const typed = @import("agents.zig").unquote(text, b.extend(text.len));
    marked.fromFile(@constCast(typed));
    return keepPrompt(.{ .bytes = typed });
}

fn endsWhole(line: []const u8) bool {
    const text = std.mem.cutSuffix(u8, line, "\"}") orelse return false;
    return (text.len - std.mem.trimEnd(u8, text, "\\").len) % 2 == 0;
}

/// "2026-12-12T18:03:11.482Z" for `ms` (milliseconds since 1970, UTC).
pub fn stamp(ms: i64, out: *[24]u8) []const u8 {
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(@max(@divFloor(ms, 1000), 0)) };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{ day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(), @as(u64, @intCast(@mod(ms, 1000))) }) catch "";
}

pub const Record = enum { start, prompt, typed, request, tool, approval, mode, network, model, effort, retry, repeat, text_call, context, job, undo, shell, end };

/// Begin a record of `kind` that happened at `t_ms`. Null when sessions are off; else add its
/// other fields to the buffer (each as `,"key":value`) and call `eventEnd`.
pub fn event(kind: Record, t_ms: i64) ?*Buf {
    if (fd < 0) return null;
    rec.reset();
    rec_most = record_most;
    var tb: [24]u8 = undefined;
    rec.print("{{\"awl\":\"{s}\",\"t\":\"{s}\"", .{ @tagName(kind), stamp(t_ms, &tb) });
    return &rec;
}

pub fn masked(b: []u8) usize {
    if (!redact.on) return b.len;
    var w: usize = 0;
    var from: usize = 0;
    while (from < b.len) {
        const typed = std.mem.startsWith(u8, b[from..], typed_line);
        const next = if (typed) std.mem.indexOfScalarPos(u8, b, from, '\n') else std.mem.indexOfPos(u8, b, from, "\n" ++ typed_line);
        const end = if (next) |i| i + @intFromBool(!typed) else b.len;
        const part = b[from..end];
        const n = if (typed) redact.scanMarked(part) else redact.scan(part).len;
        std.mem.copyForwards(u8, b[w..][0..n], part[0..n]);
        w += n;
        from = end;
    }
    return w;
}

/// Close the record begun by `event` and append it: one write, like a message. Credentials in it
/// (an error text from the server) are replaced as in tool results. A record that does not fit
/// the buffer (a model name of many kilobytes) is left out: a line cut short is not JSON.
pub fn eventEnd() void {
    rec.byte('}');
    if (rec.len >= rec_most) return;
    rec.truncate(masked(rec.items()));
    append(rec.items());
}

pub fn eventEndAt(at: *const Place) error{NotWritten}!void {
    const p = at.path[0..at.path_n];
    if (std.mem.eql(u8, p, path)) return eventEnd();
    if (p.len == 0) return;
    rec.add("}\n");
    const f = sys.open(p, .{ .ACCMODE = .WRONLY, .APPEND = true, .CLOEXEC = true }, 0) catch |e| return if (e != error.NotFound) error.NotWritten;
    defer sys.close(f);
    if (linux.errno(linux.flock(f, LOCK_EX | LOCK_NB)) != .SUCCESS) return error.NotWritten;
    return sys.writeAll(f, rec.items()) catch error.NotWritten;
}

/// A new, empty session file named for the current UTC time (`out` gets its path).
pub fn newFile(buf: []u8, out: *[]const u8) ?sys.fd_t {
    var db: [400]u8 = undefined;
    const d = dir(&db) orelse return null;
    mkdirs(d);
    const now = sys.wallSec();
    const es = std.time.epoch.EpochSeconds{ .secs = @intCast(now) };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    // Another session in the same second: _1, _2 (sorts after the first). A parent makes its
    // subagents' files under its own pid, any number a second: it starts past the last it made.
    const S = struct {
        var sec: i64 = 0;
        var next: usize = 0;
    };
    var seq: usize = if (S.sec == now) S.next else 0;
    const last = seq + 100;
    while (seq < last) : (seq += 1) {
        var sb: [24]u8 = undefined;
        const suffix = if (seq == 0) "" else std.fmt.bufPrint(&sb, "_{d}", .{seq}) catch "";
        out.* = std.fmt.bufPrint(buf, "{s}/{d}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}-{d:0>7}{s}.jsonl", .{ d, day.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(), @as(u32, @intCast(linux.getpid())), suffix }) catch return null;
        const f = sys.open(out.*, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .APPEND = true, .CLOEXEC = true }, 0o600) catch |e| {
            if (e == error.Exists) continue;
            return null;
        };
        S.sec = now;
        S.next = seq + 1;
        return f;
    }
    return null;
}

// ---- subagents ----
// A subagent's session file is made by its parent awl, which writes the meta line with
// "parent" (the parent's session path) before "cwd", then runs `awl --sub -r FILE`. `list`
// (so -c and /resume) skips such a file; `awl log` marks it [sub].

/// A new subagent session file whose meta line names `parent`; its path in `buf`.
pub fn newChild(buf: []u8, parent: []const u8) ?[]const u8 {
    const k = std.mem.lastIndexOf(u8, start_meta, ",\"cwd\":") orelse return null;
    var p: []const u8 = "";
    const f = newFile(buf, &p) orelse return null;
    defer sys.close(f);
    var w = Buf.init(start_meta.len + parent.len * 6 + 32);
    defer w.free();
    w.add(start_meta[0..k]);
    w.add(",\"parent\":");
    bufm.str(&w, parent);
    w.add(start_meta[k..]);
    w.byte('\n');
    sys.writeAll(f, w.items()) catch return null;
    return p;
}

/// `p` is a subagent session file in the sessions folder whose meta line names the session file
/// `current`, or one `current` was rewound from: a follow-up may continue only a subagent of this
/// conversation (not another project's). Compared by file name: -r may name the same file by
/// another path (relative, through a symlink).
pub fn isChild(p: []const u8, current: []const u8) bool {
    var db: [400]u8 = undefined;
    const d = dir(&db) orelse return false;
    if (p.len <= d.len + 1 or !std.mem.startsWith(u8, p, d) or p[d.len] != '/') return false;
    const name = p[d.len + 1 ..];
    if (std.mem.indexOfScalar(u8, name, '/') != null or !std.mem.endsWith(u8, name, ".jsonl")) return false;
    var fb: [16384]u8 = undefined;
    const meta = firstLine(p, &fb);
    if (!std.mem.startsWith(u8, meta, "{\"awl\":")) return false;
    const i = std.mem.indexOf(u8, meta, ",\"parent\":\"") orelse return false;
    const k = std.mem.lastIndexOf(u8, meta, "\",\"cwd\":") orelse return false; // newChild puts "parent" right before "cwd"
    if (k < i + 11) return false;
    const want = baseName(meta[i + 11 .. k]);
    if (want.len == 0) return false;
    if (std.mem.eql(u8, want, baseName(current))) return true;
    var cb: [16384]u8 = undefined;
    var q: [80]u8 = undefined;
    return std.mem.indexOf(u8, fromList(firstLine(current, &cb)), std.fmt.bufPrint(&q, "\"{s}\"", .{want}) catch return false) != null;
}

fn baseName(p: []const u8) []const u8 {
    return p[if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| i + 1 else 0..];
}

/// Line 1 of file `p`, or "" (cut at `fb`'s size).
fn firstLine(p: []const u8, fb: []u8) []const u8 {
    const text = sys.readFile(p, fb) catch return "";
    return text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse 0];
}

/// A rewound copy's meta line names the files it was copied from, oldest first: `"from":["a.jsonl",…]`
/// (file names: digits, '-', '_', no escapes). The list's items, or "".
fn fromList(meta: []const u8) []const u8 {
    const i = std.mem.indexOf(u8, meta, ",\"from\":[") orelse return "";
    const v = meta[i + 9 ..];
    return v[0 .. std.mem.indexOfScalar(u8, v, ']') orelse 0];
}

pub const Origin = struct { file: []const u8, lines: u64 };

pub fn origin(meta: []const u8) ?Origin {
    if (!std.mem.startsWith(u8, meta, "{\"awl\":")) return null;
    const key = ",\"fork\":\"";
    const v = meta[(std.mem.indexOf(u8, meta, key) orelse return null) + key.len ..];
    const lines_key = ",\"fork_lines\":";
    return .{ .file = v[0 .. std.mem.indexOf(u8, v, "\"" ++ lines_key) orelse return null], .lines = field(v, lines_key) };
}

fn forkedFrom(fb: []u8) ?Origin {
    const text = sys.readFile(path, fb) catch return null;
    return origin(text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse 0]);
}

pub fn copiedLines() u64 {
    var fb: [16384]u8 = undefined;
    return if (forkedFrom(&fb)) |from| from.lines else 0;
}

pub fn originalDeleted() bool {
    var fb: [16384]u8 = undefined;
    var db: [400]u8 = undefined;
    var pb: [600]u8 = undefined;
    const from = forkedFrom(&fb) orelse return false;
    return !sys.exists(std.fmt.bufPrint(&pb, "{s}/{s}", .{ dirPath(&db) orelse return false, from.file }) catch return false);
}

pub const NoFork = error{ Empty, Subagent, TooLarge, NotSaved, Unread, NotWritten };

pub fn whyNoFork(e: NoFork) []const u8 {
    return switch (e) {
        error.Empty => "nothing to fork yet: this conversation has no message",
        error.Subagent => "not forked: a subagent is continued by its parent only",
        error.TooLarge => "not forked: the session file is over 1 GB",
        error.NotSaved => "not forked: this conversation is not saved whole (no permission, or the disk was full)",
        error.Unread => "not forked: the session file cannot be read",
        error.NotWritten => "not forked: the copy could not be written (no permission, or the disk is full)",
    };
}

pub fn fork(src: []const u8, buf: []u8) NoFork![]const u8 {
    if (src.len == 0) return error.NotSaved;
    if (std.mem.eql(u8, src, path) and !savedWhole()) return error.NotSaved;
    var mb = Buf.init(1 << 30);
    defer mb.free();
    {
        const f = sys.open(src, .{ .CLOEXEC = true }, 0) catch return error.Unread;
        defer sys.close(f);
        if (!(slurp(f, &mb) catch return error.Unread)) return error.TooLarge;
    }
    const text = mb.items();
    const user = "{\"role\":\"user\"";
    if (!std.mem.startsWith(u8, text, user) and std.mem.indexOf(u8, text, "\n" ++ user) == null) return error.Empty;
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    const meta = text[0..end];
    var w = Buf.init(meta.len + src.len + 128);
    defer w.free();
    if (std.mem.startsWith(u8, meta, "{\"awl\":")) if (std.mem.lastIndexOf(u8, meta, ",\"cwd\":")) |cwd| {
        if (std.mem.indexOf(u8, meta, ",\"parent\":\"") != null) return error.Subagent;
        var keep = cwd;
        for ([_][]const u8{ ",\"from\":[", ",\"fork\":\"" }) |key| if (std.mem.indexOf(u8, meta, key)) |i| {
            keep = @min(keep, i);
        };
        w.add(meta[0..keep]);
        w.add(",\"fork\":");
        bufm.str(&w, baseName(src));
        w.print(",\"fork_lines\":{d}", .{std.mem.count(u8, text, "\n") + @intFromBool(text[text.len - 1] != '\n')});
        w.add(meta[cwd..]);
    };
    if (w.len == 0) w.add(meta);
    var p: []const u8 = "";
    const f = newFile(buf, &p) orelse return error.NotWritten;
    defer sys.close(f);
    errdefer {
        var zb: [600]u8 = undefined;
        _ = linux.unlink(sys.z(&zb, p));
    }
    sys.writeAll(f, w.items()) catch return error.NotWritten;
    sys.writeAll(f, text[end..]) catch return error.NotWritten;
    return p;
}

pub fn size(p: []const u8) u64 {
    var zb: [4200]u8 = undefined;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, p), 0, .{ .SIZE = true }, &st)) != .SUCCESS) return 0;
    return st.size;
}

pub const Usage = struct { requests: u64 = 0, in: u64 = 0, out: u64 = 0, cached: u64 = 0 };

/// The model requests recorded in session file `p` from byte `from` on, and their tokens.
pub fn usageSince(p: []const u8, from: u64) Usage {
    var u = Usage{};
    const f = sys.open(p, .{ .CLOEXEC = true }, 0) catch return u;
    defer sys.close(f);
    _ = linux.lseek(f, @intCast(from), linux.SEEK.SET);
    var mb = Buf.init(1 << 30);
    defer mb.free();
    while (true) {
        const dst = mb.extend(1 << 16);
        const n = sys.read(f, dst) catch 0;
        mb.truncate(mb.len - (dst.len - n));
        if (n == 0) break;
    }
    var it = std.mem.splitScalar(u8, mb.items(), '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "{\"awl\":\"request\"")) continue;
        u.requests += 1;
        u.in += field(line, ",\"in\":");
        u.out += field(line, ",\"out\":");
        u.cached += field(line, ",\"cached\":");
    }
    return u;
}

fn field(line: []const u8, key: []const u8) u64 {
    const k = std.mem.indexOf(u8, line, key) orelse return 0;
    var e = k + key.len;
    while (e < line.len and std.ascii.isDigit(line[e])) e += 1;
    const n = std.fmt.parseInt(u64, line[k + key.len .. e], 10) catch |x| if (x == error.Overflow) @as(u64, std.math.maxInt(u32)) else 0;
    return @min(n, std.math.maxInt(u32));
}

/// Lines in the session file: the next record is line `lines + 1`. A line's number never
/// changes (the file is append-only), so the model and the view can cite it.
pub var lines: u32 = 0;

/// One write per record, newline included: a crash can tear only the last line, never glue two.
pub fn append(json: []const u8) void {
    if (fd < 0) return;
    grow(fd, &late, json, "\n");
    if (late.len > 0) notSaved();
    lines += 1;
}

/// Where a message is: its line in the session file, and its body in the view (first line, line count). 0 = none.
/// `todo`: the result of a todo call, known from the call and not from the text, which any output can imitate.
/// `awl`: a user message awl wrote itself (a cut-off reply, a reset's note), known from its `prompt` record.
pub const Rec = struct { n: u32 = 0, at: u32 = 0, len: u32 = 0, todo: bool = false, plan: bool = false, awl: bool = false, in: u64 = 0, out: u64 = 0, model: u64 = 0, foot: u32 = 0, cut: Cut = .{}, prompt: []const u8 = "" };
pub const Cut = struct { at: usize = 0, note: usize = 0, gone: usize = 0 };

/// What the view shows of a message: role, text, the calls an assistant made, the call a tool result answers.
pub const Call = struct { name: []const u8, args: []const u8 };
pub const Msg = struct { role: []const u8, text: []const u8, calls: []const Call = &.{}, of: ?Call = null };

fn answers(m: Msg, tool: []const u8) bool {
    return std.mem.eql(u8, std.mem.sliceTo((m.of orelse return false).name, ' '), tool); // a loaded call's name has its arguments after it
}

/// Append a message to the session file and the view.
pub fn record(json: []const u8, m: Msg) Rec {
    var r = Rec{};
    if (fd >= 0) {
        append(json);
        r = viewAdd(lines, m);
        r.n = lines;
    }
    r.todo = answers(m, "todo");
    r.plan = answers(m, "propose_plan");
    return r;
}

/// Append a message given only as JSON (parsed for the view).
pub fn recordJson(json: []const u8) Rec {
    if (fd < 0) return .{};
    append(json);
    var p = Parser.init();
    defer p.deinit();
    var r = if (p.msg(json)) |m| viewAdd(lines, m) else Rec{};
    r.n = lines;
    return r;
}

// ---- the view: the session as plain text the model can grep and read ----
// One per awl process (<sessions>/view-<pid>.txt), rewritten in place when the session
// changes, so the sandbox can mount this one file read-only for the whole run. Each message
// starts with a line {"n":<line in the session file>,"role":…} and its text follows as is.
// Reasoning is left out (it is in the session file): it would bury the grep hits.

var view_fd: sys.fd_t = -1;
var view_b: [512]u8 = undefined;
var view_late = Buf.init(256 << 20);
pub var view_path: []const u8 = "";
pub var view_lines: u32 = 0;

/// Create the view, or empty it in place (same file: a sandbox mount of it stays valid).
pub var view_on = false;

fn viewReset() void {
    view_lines = 0;
    view_late.reset();
    if (!view_on) return;
    if (view_fd >= 0) {
        _ = linux.ftruncate(view_fd, 0);
        return;
    }
    var db: [400]u8 = undefined;
    const d = dir(&db) orelse return;
    mkdirs(d);
    pruneViews(d);
    view_fd = openView(d, linux.getpid()) catch return;
}

fn openView(d: []const u8, pid: linux.pid_t) !sys.fd_t {
    errdefer view_path = "";
    for (1..1000) |n| {
        view_path = try if (n == 1) std.fmt.bufPrint(&view_b, "{s}/view-{d}.txt", .{ d, pid }) else std.fmt.bufPrint(&view_b, "{s}/view-{d}-{d}.txt", .{ d, pid, n });
        const f = try sys.open(view_path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600);
        errdefer sys.close(f);
        const another_awl_has_it = linux.errno(linux.flock(f, LOCK_EX | LOCK_NB)) == .AGAIN;
        var zb: [520]u8 = undefined;
        const removed_meanwhile = !@import("sandbox.zig").sameFile(f, sys.z(&zb, view_path));
        if (another_awl_has_it or removed_meanwhile) {
            sys.close(f);
            continue;
        }
        _ = try sys.check(linux.ftruncate(f, 0));
        return f;
    }
    return error.Exists;
}

pub fn viewWhole() bool {
    if (fd < 0 or view_fd < 0 or !sys.exists(view_path)) return false;
    grow(view_fd, &view_late, "", "");
    return view_late.len == 0;
}

/// At exit: the view is a copy, the session file stays.
pub fn dropView() void {
    if (view_fd < 0) return;
    var zb: [520]u8 = undefined;
    _ = linux.unlink(sys.z(&zb, view_path));
    sys.close(view_fd);
    view_fd = -1;
    view_path = "";
}

/// Views left by awl processes that were killed.
fn pruneViews(d: []const u8) void {
    const dfd = sys.open(d, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return;
    defer sys.close(dfd);
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch return;
        if (got == 0) return;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")])), 0);
            off += e.reclen;
            if (!std.mem.startsWith(u8, name, "view-") or !std.mem.endsWith(u8, name, ".txt")) continue;
            var parts = std.mem.splitScalar(u8, name[5 .. name.len - 4], '-');
            const pid = std.fmt.parseInt(i32, parts.first(), 10) catch continue;
            const always_locked_by_its_awl = parts.next() != null;
            if (!always_locked_by_its_awl and linux.errno(linux.kill(pid, @enumFromInt(0))) != .SRCH) continue;
            var zb: [300]u8 = undefined;
            const f = linux.openat(dfd, sys.z(&zb, name), .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0);
            if (linux.errno(f) != .SUCCESS) continue;
            defer sys.close(@intCast(f));
            if (linux.errno(linux.flock(@intCast(f), LOCK_EX | LOCK_NB)) == .AGAIN) continue;
            _ = linux.unlinkat(dfd, sys.z(&zb, name), 0);
        }
    }
}

fn viewAdd(n: u32, m: Msg) Rec {
    if (view_fd < 0) return .{};
    var w = Buf.init(m.text.len + m.text.len / 16 + 4096 + if (m.calls.len > 0) m.calls.len * 1024 + totalArgs(m.calls) else 0);
    defer w.free();
    w.print("{{\"n\":{d},\"role\":", .{n});
    bufm.str(&w, m.role);
    if (m.of) |c| {
        w.add(",\"call\":");
        var cb: [320]u8 = undefined;
        bufm.str(&w, callLine(c, &cb));
    }
    w.add("}\n");
    const body_start = w.len;
    defuse(&w, m.text);
    if (w.len > body_start and w.items()[w.len - 1] != '\n') w.byte('\n');
    for (m.calls) |c| {
        w.add("→ ");
        w.add(c.name);
        w.byte(' ');
        for (c.args) |ch| w.byte(if (ch == '\n' or ch == '\r') ' ' else ch);
        w.byte('\n');
    }
    const body_lines: u32 = @intCast(std.mem.count(u8, w.items()[body_start..], "\n"));
    grow(view_fd, &view_late, w.items(), "");
    const r = Rec{ .at = if (view_late.len == 0) view_lines + 2 else 0, .len = body_lines };
    view_lines += 1 + body_lines;
    return r;
}

fn totalArgs(calls: []const Call) usize {
    var n: usize = 0;
    for (calls) |c| n += c.args.len;
    return n;
}

/// "name args" on one line, cut to fit `out` on a UTF-8 boundary.
fn callLine(c: Call, out: []u8) []const u8 {
    var n: usize = 0;
    for ([_][]const u8{ c.name, if (c.args.len > 0) " " else "", c.args }) |part| for (part) |ch| {
        if (n == out.len) break;
        out[n] = if (ch == '\n' or ch == '\r') ' ' else ch;
        n += 1;
    };
    if (n == out.len) { // full: drop a character cut at the end
        var k = n;
        while (k > 0 and (out[k - 1] & 0xC0) == 0x80) k -= 1;
        if (k > 0 and k - 1 + (std.unicode.utf8ByteSequenceLength(out[k - 1]) catch 1) > n) n = k - 1;
    }
    return out[0..n];
}

/// Text as is, except a line that would read as a record header gets a leading space.
fn defuse(w: *Buf, s: []const u8) void {
    var from: usize = 0;
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, s, at, '{')) |i| {
        at = i + 1;
        if ((i > 0 and s[i - 1] != '\n') or !std.mem.startsWith(u8, s[i..], "{\"n\":")) continue;
        w.add(s[from..i]);
        w.byte(' ');
        from = i;
    }
    w.add(s[from..]);
}

/// A message's content as text: a string, or a list of parts (a message with images) whose text parts
/// are joined and whose images read `[image]`.
pub const Content = struct {
    v: []const u8,

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, o: std.json.ParseOptions) !Content {
        if (try source.peekNextTokenType() != .array_begin) return .{ .v = (try Str.jsonParse(a, source, o)).v };
        const Part = struct { type: Str = .{ .v = "" }, text: ?Str = null };
        const parts = try std.json.innerParse([]const Part, a, source, o);
        var n: usize = 0;
        for (parts) |p| n += if (p.text) |x| x.v.len + 1 else 8;
        const out = try a.alloc(u8, n);
        var k: usize = 0;
        for (parts) |p| {
            const s = if (p.text) |x| x.v else if (std.mem.eql(u8, p.type.v, "image_url")) "[image]" else continue;
            if (k > 0) {
                out[k] = '\n';
                k += 1;
            }
            @memcpy(out[k..][0..s.len], s);
            k += s.len;
        }
        return .{ .v = out[0..k] };
    }
};

/// One message line, as std.json parses it (agent's compaction transcript uses it too: one parser in the binary).
pub const Json = struct {
    role: Str,
    content: ?Content = null,
    reasoning_content: ?Str = null,
    tool_call_id: ?Str = null,
    tool_calls: ?[]const struct { id: Str = .{ .v = "" }, function: struct { name: Str = .{ .v = "" }, arguments: Str = .{ .v = "" } } = .{} } = null,
};

/// Parses session lines for the view (a reused arena; the last assistant's calls kept for its tool results).
const Parser = struct {
    region: Buf,
    fba: std.heap.FixedBufferAllocator,
    ids: [16]u64 = undefined, // each call's id as a hash: an id has no length limit (it was 64 bytes, and a longer one never paired)
    sums: [16][320]u8 = undefined,
    sum_n: [16]usize = undefined,
    n_calls: usize = 0,
    calls: [16]Call = undefined,
    // The result each call gets if its own never came (awl was killed while it ran): a request with a call and
    // no result is refused by OpenAI, Anthropic and most others, so a resumed session could not go on.
    answered: [16]bool = undefined,
    owed: Buf = Buf.init(16 * (8 << 20)),
    owed_at: [17]usize = undefined,
    due: Buf = Buf.init(16 * (8 << 20)), // the owed results of calls a later message showed will get none, one per line
    // The last tool result answers no open call (its call already has a result, or got an owed one, or never was):
    // a result written late by an awl still running, a resume of an older awl. Left out of the request, which a
    // provider refuses with a result that follows no call of its own; the file and the view keep it.
    orphan: bool = false,
    wide: bool = false, // the last assistant made more calls than are tracked (not awl's): its results pass, none owed

    fn init() Parser {
        var p = Parser{ .region = Buf.init(1 << 30), .fba = undefined };
        _ = p.region.extend(0);
        p.fba = std.heap.FixedBufferAllocator.init(p.region.base.?[0..p.region.cap]);
        return p;
    }
    fn deinit(p: *Parser) void {
        p.region.free();
        p.owed.free();
        p.due.free();
    }

    /// The calls of the last assistant message that have no result will get none: their owed results become due.
    fn owe(p: *Parser) void {
        p.due.reset();
        if (!p.wide) for (0..p.n_calls) |i| if (!p.answered[i]) {
            p.due.add(p.owed.items()[p.owed_at[i]..p.owed_at[i + 1]]);
            p.due.byte('\n');
        };
        p.n_calls = 0;
    }

    /// The message on one session line, or null (the meta line, a torn or broken line).
    /// Slices point into the arena until the next call.
    fn msg(p: *Parser, line: []const u8) ?Msg {
        if (line.len < 2 or line[0] != '{' or std.mem.startsWith(u8, line, "{\"awl\"")) return null;
        p.fba.reset();
        const m = std.json.parseFromSliceLeaky(Json, p.fba.allocator(), line, .{ .ignore_unknown_fields = true }) catch return null;
        var out = Msg{ .role = m.role.v, .text = if (m.content) |c| c.v else "" };
        if (m.tool_call_id == null) p.owe() else p.due.reset();
        p.orphan = false;
        if (m.tool_calls) |tc| {
            p.wide = tc.len > p.calls.len;
            p.n_calls = @min(tc.len, p.calls.len);
            p.owed.reset();
            for (tc[0..p.n_calls], 0..) |c, i| {
                p.answered[i] = false;
                p.owed_at[i] = p.owed.len;
                p.owed.add("{\"role\":\"tool\",\"tool_call_id\":");
                bufm.str(&p.owed, c.id.v);
                p.owed.add(",\"content\":\"" ++ no_result ++ "\"}");
                p.owed_at[i + 1] = p.owed.len;
                p.ids[i] = std.hash.Wyhash.hash(0, c.id.v);
                const s = callLine(.{ .name = c.function.name.v, .args = c.function.arguments.v }, &p.sums[i]);
                p.sum_n[i] = s.len;
                p.calls[i] = .{ .name = c.function.name.v, .args = c.function.arguments.v };
            }
            out.calls = p.calls[0..p.n_calls];
        }
        if (m.tool_call_id) |id| {
            const h = std.hash.Wyhash.hash(0, id.v);
            // the first open call with this id: two calls that share an id get one result each
            for (0..p.n_calls) |i| {
                if (p.answered[i] or p.ids[i] != h) continue;
                out.of = .{ .name = p.sums[i][0..p.sum_n[i]], .args = "" };
                p.answered[i] = true;
                break;
            } else p.orphan = !p.wide;
        }
        return out;
    }
};

/// The result a resumed session gives a call whose own is not in the file.
pub const no_result = "[no result: awl was stopped (killed or crashed) before this call finished, or the disk was full then; it may have run in part or not at all. Check before running it again.]";

/// Start a new session file holding lines 2..upto-1 of the current one (rewind): line numbers
/// and the view stay as they were. False if the current file cannot be read.
pub fn restartCopy(upto: u32) bool {
    if (path.len == 0) return false;
    var mb = Buf.init(1 << 30);
    defer mb.free();
    const f = sys.open(path, .{ .CLOEXEC = true }, 0) catch return false;
    const whole = slurp(f, &mb) catch false;
    sys.close(f);
    if (!whole) return false; // a cut copy would lose the end: start a new file instead
    mb.add(late.items());
    // The copy's meta line names the files it came from ("from"), so the subagents named in the
    // copied lines stay this conversation's (isChild).
    const was = mb.items()[0 .. std.mem.indexOfScalar(u8, mb.items(), '\n') orelse 0];
    const old = fromList(was);
    var w = Buf.init(start_meta.len + was.len + path.len * 6 + 64);
    defer w.free();
    const k = std.mem.lastIndexOf(u8, start_meta, ",\"cwd\":") orelse start_meta.len;
    w.add(start_meta[0..k]);
    w.add(",\"from\":[");
    w.add(old);
    if (old.len > 0) w.byte(',');
    bufm.str(&w, baseName(path));
    w.byte(']');
    if (origin(was)) |from| w.print(",\"fork\":\"{s}\",\"fork_lines\":{d}", .{ from.file, @min(from.lines, upto - 1) });
    w.add(start_meta[k..]);
    close();
    const from = opened;
    if (!open_(if (k < start_meta.len) w.items() else start_meta)) return true;
    @import("tools.zig").sessionCopied(from, upto);
    var parser = Parser.init();
    defer parser.deinit();
    var it = std.mem.splitScalar(u8, mb.items(), '\n');
    var ln: u32 = 0;
    while (it.next()) |line| {
        ln += 1;
        if (ln == 1) continue; // the old meta line: open_ wrote a new one
        if (ln >= upto) break;
        if (ln + 1 == upto and std.mem.startsWith(u8, line, "{\"awl\":\"prompt\"")) break; // the record of the message cut away
        append(line);
        if (parser.msg(line)) |m| _ = viewAdd(lines, m);
    }
    @import("agents.zig").linesCopied();
    if (on_start) |start| start("rewind"); // after the copied lines, so they keep their numbers
    return true;
}

const LOCK_SH = 1;
const LOCK_EX = 2;
const LOCK_NB = 4;

/// Is another process writing the session at `p`? Each awl holds a lock on the session file it writes.
pub fn locked(p: []const u8) bool {
    const f = sys.open(p, .{ .CLOEXEC = true }, 0) catch return false;
    defer sys.close(f);
    return linux.errno(linux.flock(f, LOCK_SH | LOCK_NB)) == .AGAIN;
}

/// A flock in the lock table (/proc/locks: "3: FLOCK  ADVISORY  WRITE 1092981 00:20:605418 0 EOF") on inode `ino`,
/// taken by `pid` unless that is 0, on the device `dev` unless that is empty. The table names a file's device as
/// its filesystem does, which is not always the one stat gives (a btrfs subvolume: 00:3d by stat, 00:20 here).
fn flockOn(locks: []const u8, pid: linux.pid_t, dev: []const u8, ino: u64) ?struct { pid: linux.pid_t, dev: []const u8 } {
    var it = std.mem.splitScalar(u8, locks, '\n');
    while (it.next()) |l| {
        var f = std.mem.tokenizeScalar(u8, l, ' ');
        _ = f.next();
        if (!std.mem.eql(u8, f.next() orelse continue, "FLOCK")) continue; // also skips a waiter's "->" line
        _ = f.next();
        _ = f.next();
        const lp = std.fmt.parseInt(linux.pid_t, f.next() orelse continue, 10) catch continue;
        const key = f.next() orelse continue;
        const c = std.mem.lastIndexOfScalar(u8, key, ':') orelse continue;
        if (pid != 0 and lp != pid) continue;
        if (dev.len > 0 and !std.mem.eql(u8, key[0..c], dev)) continue;
        if ((std.fmt.parseInt(u64, key[c + 1 ..], 10) catch continue) != ino) continue;
        return .{ .pid = lp, .dev = key[0..c] };
    }
    return null;
}

/// The pid that took the lock on the session at `p`, or 0 if it cannot be told. The device the lock table names
/// is learned from a shared lock this awl takes on the session's folder for the moment (same filesystem).
fn lockPid(p: []const u8) linux.pid_t {
    var zb: [4097]u8 = undefined;
    const dfd = sys.open(std.fs.path.dirname(p) orelse ".", .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return 0;
    defer sys.close(dfd);
    if (linux.errno(linux.flock(dfd, LOCK_SH | LOCK_NB)) != .SUCCESS) return 0;
    var ds: linux.Statx = undefined;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(dfd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &ds)) != .SUCCESS) return 0;
    if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, p), 0, .{ .INO = true }, &st)) != .SUCCESS) return 0;
    var lb: [65536]u8 = undefined;
    const locks = sys.readFile("/proc/locks", &lb) catch return 0;
    const mine = flockOn(locks, linux.getpid(), "", ds.ino) orelse return 0;
    return (flockOn(locks, 0, mine.dev, st.ino) orelse return 0).pid;
}

/// What to tell the user when the session at `p` is locked: the pid that holds it, and whether it still runs.
pub fn busyNote(p: []const u8, buf: []u8) []const u8 {
    const pid = lockPid(p);
    var pb: [32]u8 = undefined;
    const tail = "; wait for it to finish, or start a new session";
    // 0: /proc/locks does not list the lock. In a pid namespace (WSL2, a container) the kernel leaves out a lock
    // whose taker has exited, so it may be what a dead awl left as well as a live awl outside this namespace.
    if (pid == 0) return std.fmt.bufPrint(buf, "that session is in use by another awl, or by a process one left (fuser -v {s} names it)" ++ tail, .{p}) catch "that session is in use by another awl" ++ tail;
    if (sys.exists(std.fmt.bufPrint(&pb, "/proc/{d}", .{pid}) catch "")) return std.fmt.bufPrint(buf, "that session is in use by another awl (pid {d}, awl -p)" ++ tail, .{pid}) catch "that session is in use by another awl";
    // the awl that took it is gone, but a process it left still has the file open
    return std.fmt.bufPrint(buf, "that session is locked by a process left by awl pid {d}, which is no longer running; it is free once that process ends (fuser -v {s} names it)", .{ pid, p }) catch "that session is locked";
}

/// What the last `load` repaired in the request (the file is unchanged): calls given the result they never got
/// (awl was stopped while they ran), and tool results left out because they answer no open call.
pub var filled: usize = 0;
/// The last load stopped at its buffer's 1 GiB: the rest of the file was not read.
pub var cut = false;

/// Read all of `f` into `mb`; false when `mb` filled up first (the rest is not read).
fn slurp(f: sys.fd_t, mb: *Buf) !bool {
    while (true) {
        const dst = mb.extend(1 << 16);
        if (dst.len == 0) {
            var one: [1]u8 = undefined;
            return try sys.read(f, &one) == 0;
        }
        const n = try sys.read(f, dst);
        mb.truncate(mb.len - (dst.len - n));
        if (n == 0) return true;
    }
}

test "a prompt's record gives back what was typed and what was pasted" {
    const t = std.testing;
    defer forgetPrompts();
    var typed = "/a \"é\" !b".*;
    var pasted = "\n@c /d \\".*;
    var whole = Buf.init(4096);
    defer whole.free();
    marked.addMessage(&whole, marked.enter(&typed, .typed));
    whole.add(marked.enter(&pasted, .pasted).bytes);
    rec.reset();
    rec.add("{\"awl\":\"typed\",\"t\":\"\"");
    addTyped(.{ .bytes = whole.items() });
    rec.byte('}');
    try t.expect(std.mem.indexOfAny(u8, rec.items(), "\xfc\xfd\xfe\xff\n") == null);
    try t.expectEqualStrings(whole.items(), promptIn(rec.items()));
    try t.expectEqualStrings("", promptIn("{\"role\":\"user\",\"content\":\",\\\"typed\\\":\"}"));
    try t.expectEqualStrings("", promptIn("{\"awl\":\"prompt\",\"by\":\"awl\"}"));
    for (0..rec.len) |cut_at| try t.expectEqualStrings("", promptIn(rec.items()[0..cut_at]));
}

test "a prompt's record is masked as its message is, wherever the key was pasted, and what was typed or pasted around it stays" {
    const t = std.testing;
    const was = redact.on;
    redact.on = true;
    defer redact.on = was;
    defer forgetPrompts();
    const secret = "wJalrXUtnFEMI" ++ "/K7MDENG/" ++ "bPxRfiCY" ++ "EXAMPLEKEY";
    const token = "gh" ++ "p_" ++ "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5A";
    const line = "q7Bz/9f+aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5AbC7dq7Bz/9f+aB3dE5fG";
    const pem = "-----BEGIN RSA " ++ "PRIVATE KEY-----\n" ++ line ++ "\n" ++ line ++ "\nab/cd=\n-----END RSA " ++ "PRIVATE KEY-----";
    const Case = struct { typed: []const u8 = "", pasted: []const u8, want: []const u8 };
    for ([_]Case{
        .{ .typed = "/a !b ", .pasted = "/c @d aws_secret_access_key=\"" ++ secret ++ "\" !e", .want = "/a !b \xffc \xfdd aws_secret_access_key=\"[REDACTED]\" \xfee" },
        .{ .pasted = "AK" ++ "IA" ++ "Z3QX7M2LPNW4RTY6," ++ secret ++ "\n/x", .want = "[REDACTED],[REDACTED]\n\xffx" },
        .{ .typed = "is ", .pasted = "\xfc" ++ pem ++ "\xfc @x", .want = "is \xfc[REDACTED]\xfc \xfdx" },
        .{ .typed = "see ", .pasted = "https://h/" ++ token ++ "/x", .want = "see https:\xff\xffh\xff[REDACTED]\xffx" },
        .{ .pasted = "@" ++ token ++ " !" ++ token, .want = "\xfd[REDACTED] \xfe[REDACTED]" },
        .{ .typed = "a ", .pasted = "\xfc" ++ token ++ "\xfc,\xfc" ++ token ++ " /b\xfc", .want = "a \xfc[REDACTED]\xfc,\xfc[REDACTED] \xffb\xfc" },
        .{ .typed = token[0..9], .pasted = "\xfc" ++ token[9..] ++ "\n/b\xfc", .want = "\xfc[REDACTED]\n\xffb\xfc" },
        .{ .typed = token[0..9], .pasted = "\xfc" ++ token[9..30] ++ "\xfc" ++ token[30..] ++ " /b", .want = "[REDACTED] \xffb" },
        .{ .pasted = "a \\u001f/ \\\\" ++ token, .want = "a \\u001f\xff \\\\[REDACTED]" },
        .{ .pasted = "/" ++ "Ab1" ** 12, .want = "\xff" ++ "Ab1" ** 12 },
        .{ .pasted = "[REDACTED]/ " ++ token, .want = "[REDACTED]\xff [REDACTED]" },
    }) |c| {
        var b = Buf.init(8192);
        defer b.free();
        b.add(c.typed);
        for (c.pasted) |x| if (x == 0xfc) b.byte(x) else {
            var one = [1]u8{x};
            b.add(marked.enter(&one, .pasted).bytes);
        };
        var plain = Buf.init(8192);
        defer plain.free();
        (marked.Text{ .bytes = b.items() }).addPlain(&plain);
        var file = Buf.init(16384);
        defer file.free();
        file.add("{\"role\":\"user\",\"content\":");
        bufm.str(&file, plain.items());
        rec.reset();
        rec.add("{\"awl\":\"typed\",\"t\":\"\"");
        addTyped(.{ .bytes = b.items() });
        rec.byte('}');
        file.print("}}\n{s}\n{{\"role\":\"tool\",\"content\":\"{s}\"}}", .{ rec.items(), token });
        file.truncate(masked(file.items()));
        var it = std.mem.splitScalar(u8, file.items(), '\n');
        const message = it.next().?;
        const kept = promptIn(it.next().?);
        try t.expectEqualStrings(c.want, kept);
        try t.expectEqualStrings("{\"role\":\"tool\",\"content\":\"[REDACTED]\"}", it.next().?);
        plain.reset();
        (marked.Text{ .bytes = kept }).addPlain(&plain);
        b.reset();
        b.add("{\"role\":\"user\",\"content\":");
        bufm.str(&b, plain.items());
        b.byte('}');
        try t.expectEqualStrings(b.items(), message);
    }
}

test "slurp: a file that fits is read whole; one that does not is reported cut" {
    var p: [2]i32 = undefined;
    try std.testing.expect(linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) == .SUCCESS);
    sys.writeAll(p[1], "x" ** 5000) catch unreachable;
    sys.close(p[1]);
    var small = Buf.init(4096); // rounded to a page: 4096 B on x86_64, 64 KB on aarch64
    defer small.free();
    const whole = try slurp(p[0], &small);
    sys.close(p[0]);
    try std.testing.expectEqual(small.cap >= 5000, whole);
    try std.testing.expectEqual(@min(small.cap, 5000), small.len);
}
pub var dropped: usize = 0;

fn counted(request: []const u8) bool {
    for ([_][]const u8{ ",\"estimated\":true", ",\"error\":", ",\"purpose\":\"summary\"", ",\"purpose\":\"ask\"" }) |x| if (std.mem.indexOf(u8, request, x) != null) return false;
    return true;
}

test "the size of a request that is no step says nothing about the conversation's" {
    try std.testing.expect(counted("{\"awl\":\"request\",\"in\":9}"));
    for ([_][]const u8{ "summary", "ask" }) |p| {
        var b: [64]u8 = undefined;
        try std.testing.expect(!counted(try std.fmt.bufPrint(&b, "{{\"awl\":\"request\",\"purpose\":\"{s}\",\"in\":9}}", .{p})));
    }
}

/// Feed each message line of `p` to `onMsg`, with where it is. Reopens the file for append
/// and writes the view. A line that is not a message (meta, torn by a crash) is skipped but
/// keeps its number; a torn last line gets its newline so the next record starts clean.
pub fn load(p: []const u8, comptime onMsg: fn ([]const u8, Rec) void) !usize {
    // Another awl writing this file (awl -p in another terminal, killed or not) holds its lock: a call of its may
    // still be running, and two writers would interleave their turns. Refused, before anything is read.
    const wfd = sys.open(p, .{ .ACCMODE = .WRONLY, .APPEND = true, .CLOEXEC = true }, 0) catch -1;
    if (wfd >= 0 and linux.errno(linux.flock(wfd, LOCK_EX | LOCK_NB)) == .AGAIN) {
        sys.close(wfd);
        return error.Busy;
    }
    errdefer if (wfd >= 0) sys.close(wfd);
    filled = 0;
    dropped = 0;
    var mb = Buf.init(1 << 30);
    defer mb.free();
    const f = try sys.open(p, .{ .CLOEXEC = true }, 0);
    defer sys.close(f);
    cut = !try slurp(f, &mb);
    // a session written before redaction, or with AWL_REDACT=off: its keys stay on disk, not in the request
    mb.truncate(masked(mb.items()));
    viewReset();
    var parser = Parser.init();
    defer parser.deinit();
    var count: usize = 0;
    lines = 0;
    var text = mb.items();
    if (text.len > 0 and text[text.len - 1] == '\n') text = text[0 .. text.len - 1];
    var it = std.mem.splitScalar(u8, text, '\n');
    var rewritten = false;
    var request: []const u8 = "";
    var by_awl = false; // the line before is the `prompt` record of a message awl wrote
    while (it.next()) |line| {
        if (text.len == 0) break;
        lines += 1;
        const awl = by_awl;
        if (std.mem.startsWith(u8, line, "{\"awl\":\"context\",")) rewritten = true;
        if (std.mem.startsWith(u8, line, "{\"awl\":\"request\",")) request = if (rewritten) "" else line;
        by_awl = std.mem.startsWith(u8, line, "{\"awl\":\"prompt\",") and std.mem.endsWith(u8, line, ",\"by\":\"awl\"}");
        const m = parser.msg(line) orelse continue;
        var due = std.mem.splitScalar(u8, parser.due.items(), '\n'); // results the calls before this message never got
        while (due.next()) |d| if (d.len > 0) {
            onMsg(d, .{});
            filled += 1;
        };
        var r = viewAdd(lines, m);
        if (parser.orphan) {
            dropped += 1;
            continue;
        }
        r.n = lines;
        r.todo = answers(m, "todo");
        r.plan = answers(m, "propose_plan");
        r.awl = awl;
        r.prompt = promptIn(it.peek() orelse "");
        if (std.mem.eql(u8, m.role, "assistant") and counted(request)) {
            r.in = field(request, ",\"in\":");
            r.out = field(request, ",\"out\":");
            const key = ",\"model\":\"";
            const name = if (std.mem.indexOf(u8, request, key)) |k| request[k + key.len ..] else "";
            r.model = std.hash.Wyhash.hash(0, std.mem.sliceTo(name, '"'));
        }
        request = "";
        onMsg(line, r);
        count += 1;
    }
    parser.owe(); // killed while a call ran: the file ends at its call (no other awl runs it: the lock above)
    var due = std.mem.splitScalar(u8, parser.due.items(), '\n');
    while (due.next()) |d| if (d.len > 0) {
        onMsg(d, .{});
        filled += 1;
    };
    path = path_b[0..@min(p.len, path_b.len)];
    @memcpy(@constCast(path), p[0..path.len]);
    lost = false;
    late.reset();
    fd = wfd;
    opened += 1;
    if (fd < 0) notSaved();
    if (fd >= 0 and mb.len > 0 and mb.items()[mb.len - 1] != '\n') late.byte('\n'); // the next line closes it
    @import("agents.zig").begin();
    if (on_start) |start| start(if (count == 0) "new" else "resume"); // 0: a subagent's first run
    return count;
}

pub fn goOnIn(p: []const u8) !void {
    const f = try sys.open(p, .{ .ACCMODE = .WRONLY, .APPEND = true, .CLOEXEC = true }, 0);
    errdefer sys.close(f);
    if (linux.errno(linux.flock(f, LOCK_EX | LOCK_NB)) == .AGAIN) return error.Busy;
    close();
    fd = f;
    path = path_b[0..@min(p.len, path_b.len)];
    @memcpy(@constCast(path), p[0..path.len]);
    lost = false;
    late.reset();
    opened += 1;
    @import("agents.zig").begin();
    if (on_start) |start| start("resume");
}

pub const Entry = struct {
    name: [64]u8 = undefined,
    name_n: usize = 0,
    first: [96]u8 = undefined, // first user prompt, one line
    first_n: usize = 0,
    fork_b: [160]u8 = undefined,
    fork_n: usize = 0,
    pub fn fork(e: *const Entry) []const u8 {
        return e.fork_b[0..e.fork_n];
    }
    pub fn file(e: *const Entry) []const u8 {
        return e.name[0..e.name_n];
    }
    pub fn prompt(e: *const Entry) []const u8 {
        return e.first[0..e.first_n];
    }
    /// How long ago it started ("just now", "5 min ago", "3 h ago", "2 d ago"). File
    /// names carry UTC, so this needs no time zone.
    pub fn age(e: *const Entry, out: []u8) []const u8 {
        return ago(e.file(), sys.wallSec(), out);
    }
};

/// "20261022-152614-..." (UTC) as an age relative to `now` (Unix seconds).
fn ago(f: []const u8, now: i64, out: []u8) []const u8 {
    if (f.len < 15) return "";
    const n = struct {
        fn n(s: []const u8) i64 {
            return std.fmt.parseInt(i64, s, 10) catch 0;
        }
    }.n;
    // days from 1970-01-01 to y-m-d (Howard Hinnant's days_from_civil)
    var y = n(f[0..4]);
    const m = n(f[4..6]);
    const d = n(f[6..8]);
    if (m <= 2) y -= 1;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    const t = days * 86400 + n(f[9..11]) * 3600 + n(f[11..13]) * 60 + n(f[13..15]);
    const s = @max(now - t, 0);
    if (s < 60) return "just now";
    if (s < 3600) return std.fmt.bufPrint(out, "{d} min ago", .{@divFloor(s, 60)}) catch "";
    if (s < 86400) return std.fmt.bufPrint(out, "{d} h ago", .{@divFloor(s, 3600)}) catch "";
    return std.fmt.bufPrint(out, "{d} d ago", .{@divFloor(s, 86400)}) catch "";
}

test "session age from a UTC file name" {
    var b: [32]u8 = undefined;
    // 2026-10-22 15:26:14 UTC = 1792682774
    try std.testing.expectEqualStrings("just now", ago("20261022-152614-9.jsonl", 1792682774 + 30, &b));
    try std.testing.expectEqualStrings("5 min ago", ago("20261022-152614-9.jsonl", 1792682774 + 300, &b));
    try std.testing.expectEqualStrings("3 h ago", ago("20261022-152614-9.jsonl", 1792682774 + 3 * 3600 + 5, &b));
    try std.testing.expectEqualStrings("2 d ago", ago("20261022-152614-9.jsonl", 1792682774 + 2 * 86400, &b));
    try std.testing.expectEqualStrings("31 d ago", ago("20260101-000000-1.jsonl", 1767225600 + 31 * 86400, &b));
}

/// Sessions started in `cwd`, newest first (at most out.len).
pub fn list(cwd: []const u8, out: []Entry) []Entry {
    var db: [400]u8 = undefined;
    const d = dir(&db) orelse return out[0..0];
    const dfd = sys.open(d, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return out[0..0];
    defer sys.close(dfd);
    const ZeroPadded = [64]u8;
    const most_names = 1 << 20;
    var names = Buf.init(most_names * @sizeOf(ZeroPadded));
    defer names.free();
    var b: [8192]u8 align(8) = undefined;
    read: while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch break;
        if (got == 0) break;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            off += e.reclen;
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off - e.reclen + @offsetOf(linux.dirent64, "name")])), 0);
            if (!std.mem.endsWith(u8, name, ".jsonl") or name.len > @sizeOf(ZeroPadded)) continue;
            const slot = names.extend(@sizeOf(ZeroPadded));
            if (slot.len == 0) break :read;
            @memset(slot, 0);
            @memcpy(slot[0..name.len], name);
        }
    }
    const all = std.mem.bytesAsSlice(ZeroPadded, names.items());
    std.sort.pdq(ZeroPadded, all, {}, struct {
        fn newer(_: void, x: ZeroPadded, y: ZeroPadded) bool {
            return std.mem.order(u8, &x, &y) == .gt;
        }
    }.newer);
    var end = Buf.init(cwd.len * 6 + 16);
    defer end.free();
    end.add(",\"cwd\":");
    bufm.str(&end, cwd);
    end.byte('}');
    var n: usize = 0;
    for (all) |*name| {
        if (n == out.len) break;
        out[n] = .{};
        if (describe(d, std.mem.sliceTo(name, 0), end.items(), &out[n])) n += 1;
    }
    return out[0..n];
}

fn describe(d: []const u8, name: []const u8, first_line_end: []const u8, e: *Entry) bool {
    var pb: [512]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, name }) catch return false;
    const f = sys.open(p, .{ .CLOEXEC = true }, 0) catch return false;
    defer sys.close(f);
    var fb: [meta_b.len + 16384]u8 = undefined;
    var n = sys.fill(f, fb[0..1024]) catch return false;
    const has_first_line = std.mem.indexOfScalar(u8, fb[0..n], '\n') != null;
    if (!has_first_line) n += sys.fill(f, fb[n..]) catch return false;
    const meta = std.mem.sliceTo(fb[0..n], '\n');
    if (!std.mem.endsWith(u8, meta, first_line_end)) return false;
    if (std.mem.indexOf(u8, meta, ",\"parent\":") != null) return false; // a subagent's
    if (has_first_line) n += sys.fill(f, fb[n..]) catch return false;
    const text = fb[0..n];
    var shown: [e.first.len]u8 = undefined;
    const first = @import("agents.zig").firstPrompt(text, &shown);
    if (first.len == 0) return false;
    @memcpy(e.first[0..first.len], first);
    e.first_n = first.len;
    e.fork_n = @import("agents.zig").forkNote(meta, first, &e.fork_b).len;
    @memcpy(e.name[0..name.len], name);
    e.name_n = name.len;
    return true;
}

pub fn pathOf(e: *const Entry, out: []u8) ?[]const u8 {
    var db: [400]u8 = undefined;
    const d = dir(&db) orelse return null;
    return std.fmt.bufPrint(out, "{s}/{s}", .{ d, e.file() }) catch null;
}

/// Prompt history shared by all sessions: entries end with a 0 byte.
fn historyPath(buf: []u8) ?[]const u8 {
    var db: [400]u8 = undefined;
    const d = dir(&db) orelse return null;
    return std.fmt.bufPrint(buf, "{s}/history", .{d[0 .. d.len - "/sessions".len]}) catch null;
}

/// Load the newest history (up to 256 KB, whole entries) into `out`.
pub fn loadHistory(out: *Buf) void {
    var pb: [512]u8 = undefined;
    const p = historyPath(&pb) orelse return;
    const f = sys.open(p, .{ .CLOEXEC = true }, 0) catch return;
    defer sys.close(f);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(f, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st)) != .SUCCESS) return;
    const from = st.size -| history_read;
    const dst = out.extend(@intCast(st.size - from));
    var got: usize = 0;
    while (got < dst.len) {
        const n = sys.check(linux.pread(f, dst[got..].ptr, dst.len - got, @intCast(from + got))) catch break;
        if (n == 0) break;
        got += n;
    }
    out.truncate(out.len - (dst.len - got));
    if (from > 0) { // drop the partial first entry
        const items = out.items();
        const z = std.mem.indexOfScalar(u8, items, 0) orelse return out.truncate(0);
        std.mem.copyForwards(u8, items[0 .. items.len - z - 1], items[z + 1 ..]);
        out.truncate(items.len - z - 1);
    }
    if (out.len > 0 and out.items()[out.len - 1] != 0) out.byte(0);
    marked.fromFile(out.items());
}

const history_read: u64 = 256 << 10;

pub fn appendHistory(entry: marked.Text) void {
    var pb: [512]u8 = undefined;
    const p = historyPath(&pb) orelse return;
    const f = sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600) catch return;
    defer sys.close(f);
    var b = Buf.init(entry.bytes.len + 1);
    defer b.free();
    entry.addForFile(&b);
    b.byte(0);
    if (b.len < history_read) sys.writeAll(f, b.items()) catch {};
}

/// Stop writing to the current session file.
pub fn close() void {
    @import("agents.zig").end();
    writeLate();
    if (fd >= 0) sys.close(fd);
    fd = -1;
    path = "";
}

/// Newest session file path (names sort by time).
pub fn latest(out: []u8) ?[]const u8 {
    var db: [400]u8 = undefined;
    const d = dir(&db) orelse return null;
    const dfd = sys.open(d, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return null;
    defer sys.close(dfd);
    var best: [128]u8 = undefined;
    var best_n: usize = 0;
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const n = sys.check(linux.getdents64(dfd, &b, b.len)) catch return null;
        if (n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")])), 0);
            if (std.mem.endsWith(u8, name, ".jsonl") and name.len <= best.len and std.mem.order(u8, name, best[0..best_n]) == .gt) {
                @memcpy(best[0..name.len], name);
                best_n = name.len;
            }
            off += e.reclen;
        }
    }
    if (best_n == 0) return null;
    return std.fmt.bufPrint(out, "{s}/{s}", .{ d, best[0..best_n] }) catch null;
}

test "records: UTC stamps; a record is skipped where messages are read" {
    var b: [24]u8 = undefined;
    try std.testing.expectEqualStrings("2026-10-22T15:26:14.007Z", stamp(1792682774007, &b));
    try std.testing.expectEqualStrings("1970-01-01T00:00:00.000Z", stamp(0, &b));
    var p = Parser.init();
    defer p.deinit();
    try std.testing.expect(p.msg("{\"awl\":\"tool\",\"t\":\"2026-10-22T15:26:14.007Z\",\"ms\":3,\"tool\":\"bash\",\"status\":\"ok\"}") == null);
    try std.testing.expect(p.msg("{\"awl\":\"prompt\",\"t\":\"2026-10-22T15:26:14.007Z\",\"by\":\"user\"}") == null);
}

test "a full disk: what does not fit waits, goes in once there is room, and every line keeps its number" {
    const t = std.testing;
    var before: linux.Sigaction = undefined;
    _ = linux.sigaction(.XFSZ, &sys.no_op, &before);
    defer _ = linux.sigaction(.XFSZ, &before, null);
    var nb: [2][64]u8 = undefined;
    for ([_]*sys.fd_t{ &fd, &view_fd }, &nb) |f, *b| {
        const p = try std.fmt.bufPrintZ(b, "/tmp/awl-full-{d}-{d}", .{ linux.getpid(), @intFromPtr(f) });
        f.* = try sys.open(p, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .APPEND = true }, 0o600);
        if (f == &view_fd) view_path = p;
    }
    const at = lines;
    defer {
        for ([_]*sys.fd_t{ &fd, &view_fd }, &nb) |f, *b| {
            sys.close(f.*);
            f.* = -1;
            _ = linux.unlink(@ptrCast(b));
        }
        lines = at;
        view_path = "";
        lost = false;
    }
    lines = 0;
    view_lines = 0;
    const msg = Msg{ .role = "user", .text = "one\ntwo" };
    try t.expectEqual(@as(u32, 2), record("{\"a\":1}", msg).at);
    var limit: linux.rlimit = undefined;
    _ = linux.getrlimit(.FSIZE, &limit);
    const room = limit.cur;
    limit.cur = 12;
    _ = linux.setrlimit(.FSIZE, &limit);
    const torn = record("{\"b\":2}", msg);
    const none = record("{\"c\":3}", msg);
    const full = viewWhole();
    limit.cur = room;
    _ = linux.setrlimit(.FSIZE, &limit);
    try t.expect(lost and !full);
    try t.expectEqual([4]u32{ 2, 0, 3, 0 }, [4]u32{ torn.n, torn.at, none.n, none.at });
    const last = record("{\"d\":4}", msg);
    try t.expectEqual([2]u32{ 4, 11 }, [2]u32{ last.n, last.at });
    try t.expect(viewWhole());
    const open_file = fd;
    fd = -1;
    try t.expect(!viewWhole());
    fd = open_file;
    var b: [512]u8 = undefined;
    _ = linux.lseek(fd, 0, linux.SEEK.SET);
    try t.expectEqualStrings("{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n{\"d\":4}\n", b[0..try sys.read(fd, &b)]);
    _ = linux.lseek(view_fd, 0, linux.SEEK.SET);
    var it = std.mem.splitScalar(u8, b[0..try sys.read(view_fd, &b)], '\n');
    for (1..5) |n| {
        var hb: [64]u8 = undefined;
        try t.expectEqualStrings(try std.fmt.bufPrint(&hb, "{{\"n\":{d},\"role\":\"user\"}}", .{n}), it.next().?);
        try t.expectEqualStrings("one", it.next().?);
        try t.expectEqualStrings("two", it.next().?);
    }
}

test "view: a body line that looks like a record header is defused" {
    var w = Buf.init(4096);
    defer w.free();
    defuse(&w, "{\"n\":3,\"role\":\"user\"}\nok {\"n\":4}\n{\"n\":5}");
    try std.testing.expectEqualStrings(" {\"n\":3,\"role\":\"user\"}\nok {\"n\":4}\n {\"n\":5}", w.items());
}

test "view: a call line is one line, cut on a UTF-8 boundary" {
    var b: [12]u8 = undefined;
    try std.testing.expectEqualStrings("bash {\"a\": 1", callLine(.{ .name = "bash", .args = "{\"a\":\n1}" }, &b));
    try std.testing.expectEqualStrings("read ✓✓", callLine(.{ .name = "read", .args = "✓✓✓" }, &b)[0..11]);
    try std.testing.expectEqual(@as(usize, 11), callLine(.{ .name = "read", .args = "✓✓✓" }, &b).len);
}

test "view: session lines parse to messages; tool results name their call; torn lines are skipped" {
    var p = Parser.init();
    defer p.deinit();
    try std.testing.expect(p.msg("{\"awl\":\"0.1\",\"cwd\":\"/x\"}") == null);
    try std.testing.expect(p.msg("{\"role\":\"user\",\"content\":\"tor") == null);
    const a = p.msg("{\"role\":\"assistant\",\"content\":\"ok\",\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}]}").?;
    try std.testing.expectEqualStrings("assistant", a.role);
    try std.testing.expectEqual(@as(usize, 1), a.calls.len);
    try std.testing.expectEqualStrings("{\"command\":\"ls\"}", a.calls[0].args);
    const t = p.msg("{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"a\\nb\"}").?;
    try std.testing.expectEqualStrings("a\nb", t.text);
    try std.testing.expectEqualStrings("bash {\"command\":\"ls\"}", t.of.?.name);
}

test "view: a tool result names its call when ids are long and differ only past 64 bytes" {
    var p = Parser.init();
    defer p.deinit();
    const id = "call_" ++ "x" ** 80;
    _ = p.msg("{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[" ++
        "{\"id\":\"" ++ id ++ "a\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}," ++
        "{\"id\":\"" ++ id ++ "b\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{}\"}}]}").?;
    try std.testing.expectEqualStrings("bash {}", p.msg("{\"role\":\"tool\",\"tool_call_id\":\"" ++ id ++ "b\",\"content\":\"x\"}").?.of.?.name);
    try std.testing.expectEqualStrings("read {}", p.msg("{\"role\":\"tool\",\"tool_call_id\":\"" ++ id ++ "a\",\"content\":\"x\"}").?.of.?.name);
    try std.testing.expect(p.msg("{\"role\":\"tool\",\"tool_call_id\":\"" ++ id ++ "\",\"content\":\"x\"}").?.of == null);
}

test "view: one that another awl holds is not emptied, taken or removed, whatever its pid; one nobody holds is" {
    const t = std.testing;
    var db: [64]u8 = undefined;
    const d = std.fmt.bufPrint(&db, "/tmp/awl-views-{d}", .{linux.getpid()}) catch unreachable;
    mkdirs(d);
    const saved = .{ view_b, view_path };
    defer view_b, view_path = saved;
    const nobody = std.math.maxInt(i32);
    const in_use = try openView(d, nobody);
    try sys.writeAll(in_use, "theirs");
    const own = try openView(d, nobody);
    var pb: [2][80]u8 = undefined;
    const theirs = std.fmt.bufPrint(&pb[0], "{s}/view-{d}.txt", .{ d, nobody }) catch unreachable;
    const second = std.fmt.bufPrint(&pb[1], "{s}/view-{d}-2.txt", .{ d, nobody }) catch unreachable;
    try t.expectEqualStrings(second, view_path);
    try sys.writeAll(own, "old text of mine");
    pruneViews(d);
    try t.expect(sys.exists(theirs) and sys.exists(second));
    var fb: [32]u8 = undefined;
    try t.expectEqualStrings("theirs", try sys.readFile(theirs, &fb));
    sys.close(in_use);
    const taken_over = try openView(d, nobody);
    try t.expectEqualStrings(theirs, view_path);
    try t.expectEqual(@as(u64, 0), size(theirs));
    sys.close(taken_over);
    sys.close(own);
    pruneViews(d);
    try t.expect(!sys.exists(theirs) and !sys.exists(second));
    var zb: [80]u8 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.rmdir(sys.z(&zb, d))));
}

test "Content: a string, or parts with their text joined and images marked" {
    var b: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&b);
    const o: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const s = try std.json.parseFromSliceLeaky(Json, fba.allocator(), "{\"role\":\"user\",\"content\":\"hi\"}", o);
    try std.testing.expectEqualStrings("hi", s.content.?.v);
    const p = try std.json.parseFromSliceLeaky(Json, fba.allocator(), "{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"see [image 1]\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,QQ==\"}}]}", o);
    try std.testing.expectEqualStrings("see [image 1]\n[image]", p.content.?.v);
}

test "flockOn: the flock on the session's inode and device, not a POSIX lock or a waiter" {
    const locks =
        \\1: POSIX  ADVISORY  READ 3181502 00:37:6140619 128 128
        \\2: FLOCK  ADVISORY  WRITE 1092981 00:20:605418 0 EOF
        \\2: -> FLOCK  ADVISORY  WRITE 7 00:20:605418 0 EOF
        \\3: FLOCK  ADVISORY  WRITE 4242 103:02:77 0 EOF
        \\4: FLOCK  ADVISORY  READ 99 00:20:256 0 EOF
        \\5: FLOCK  ADVISORY  WRITE 5151 00:3d:605418 0 EOF
    ;
    try std.testing.expectEqual(@as(linux.pid_t, 4242), flockOn(locks, 0, "103:02", 77).?.pid);
    try std.testing.expectEqual(@as(linux.pid_t, 1092981), flockOn(locks, 0, "00:20", 605418).?.pid);
    try std.testing.expectEqual(@as(linux.pid_t, 5151), flockOn(locks, 0, "00:3d", 605418).?.pid);
    try std.testing.expectEqual(@as(?@TypeOf(flockOn(locks, 0, "", 0).?), null), flockOn(locks, 0, "00:37", 6140619));
    try std.testing.expectEqualStrings("00:20", flockOn(locks, 99, "", 256).?.dev); // this awl's lock on the folder
    try std.testing.expect(flockOn(locks, 98, "", 256) == null);
}

test "lockPid: the pid that holds a flock on a real file, on this filesystem" {
    var zb: [64]u8 = undefined;
    const p = std.fmt.bufPrint(&zb, ".zig-cache/locktest-{d}", .{linux.getpid()}) catch unreachable;
    const f = try sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600);
    defer {
        sys.close(f);
        var ub: [64]u8 = undefined;
        _ = linux.unlink(sys.z(&ub, p));
    }
    try std.testing.expectEqual(@as(linux.pid_t, 0), lockPid(p));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(f, LOCK_EX | LOCK_NB)));
    try std.testing.expectEqual(linux.getpid(), lockPid(p));
}

test "resume: a call with no result gets one before the next message; one with a result does not" {
    var p = Parser.init();
    defer p.deinit();
    // killed during c"2, then resumed by an awl that gave it no result: the user's next prompt follows the call
    _ = p.msg("{\"role\": \"assistant\", \"content\": \"\", \"tool_calls\": [{\"id\": \"c1\", \"type\": \"function\", \"function\": {\"name\": \"read\", \"arguments\": \"{}\"}}, {\"id\": \"c\\\"2\", \"type\": \"function\", \"function\": {\"name\": \"bash\", \"arguments\": \"{}\"}}]}").?;
    try std.testing.expectEqualStrings("", p.due.items());
    _ = p.msg("{\"role\": \"tool\", \"tool_call_id\": \"c1\", \"content\": \"x\"}").?;
    try std.testing.expectEqualStrings("", p.due.items());
    _ = p.msg("{\"role\":\"user\",\"content\":\"go on\"}").?;
    try std.testing.expectEqualStrings("{\"role\":\"tool\",\"tool_call_id\":\"c\\\"2\",\"content\":\"" ++ no_result ++ "\"}\n", p.due.items());
    _ = p.msg("{\"role\":\"assistant\",\"content\":\"ok\"}").?; // owed once: nothing more
    try std.testing.expectEqualStrings("", p.due.items());
}

test "resume: a result that answers no open call is left out; calls that share an id get one result each" {
    var p = Parser.init();
    defer p.deinit();
    const call = "{\"id\": \"c1\", \"type\": \"function\", \"function\": {\"name\": \"bash\", \"arguments\": \"{}\"}}";
    _ = p.msg("{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"x\"}").?; // before any call
    try std.testing.expect(p.orphan);
    _ = p.msg("{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[" ++ call ++ "," ++ call ++ "]}").?;
    try std.testing.expect(!p.orphan);
    _ = p.msg("{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"x\"}").?;
    try std.testing.expect(!p.orphan);
    _ = p.msg("{\"role\":\"user\",\"content\":\"go on\"}").?; // the second c1 never got one
    try std.testing.expectEqualStrings("{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"" ++ no_result ++ "\"}\n", p.due.items());
    _ = p.msg("{\"role\":\"assistant\",\"content\":\"ok\"}").?;
    _ = p.msg("{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"late\"}").?; // written late by an awl still running it
    try std.testing.expect(p.orphan);
    try std.testing.expectEqualStrings("", p.due.items());
    // more calls than are tracked (a file awl did not write): results pass, none owed
    _ = p.msg("{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[" ++ (call ++ ",") ** 16 ++ call ++ "]}").?;
    _ = p.msg("{\"role\":\"tool\",\"tool_call_id\":\"zz\",\"content\":\"x\"}").?;
    try std.testing.expect(!p.orphan);
    _ = p.msg("{\"role\":\"user\",\"content\":\"go on\"}").?;
    try std.testing.expectEqualStrings("", p.due.items());
}

test "list: a session is found by its folder, however long the folder's path is once escaped" {
    const t = std.testing;
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-list-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    const was = .{ start_meta, start_cwd };
    defer {
        start_meta = was[0];
        start_cwd = was[1];
    }
    const folder = "/" ++ "\x01" ** 4000;
    setMeta("m", folder);
    create(start_meta);
    append("{\"role\":\"user\",\"content\":\"hi\"}\n");
    var zb: [520]u8 = undefined;
    var pb: [128]u8 = undefined;
    defer {
        _ = linux.unlink(sys.z(&zb, path));
        close();
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}{s}", .{ root, sub }) catch unreachable));
    }
    var one: [1]Entry = undefined;
    const found = list(folder, &one);
    try t.expectEqual(@as(usize, 1), found.len);
    try t.expectEqualStrings("hi", found[0].prompt());
}

test "list: newest first by the whole name, and no file is opened once the list is full" {
    const t = std.testing;
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-newest-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    var db: [128]u8 = undefined;
    const d = dir(&db).?;
    mkdirs(d);
    const in_w = ",\"cwd\":\"/w\"}\n";
    const said = "{\"role\":\"user\",\"content\":\"hi\"}\n";
    const meta = "{\"awl\":1,\"model\":\"m\"";
    const long = "{\"awl\":1,\"model\":\"" ++ "m" ** 3000 ++ "\"";
    const oldest_first = [_]struct { []const u8, []const u8 }{
        .{ "2.jsonl", meta ++ in_w ++ said },
        .{ "20260101-000000-0000001.jsonl", meta ++ in_w ++ said },
        .{ "20260102-000000-0000001.jsonl", long ++ in_w ++ said },
        .{ "20260103-000000-0000001.jsonl", meta ++ in_w ++ said },
        .{ "20260103-000000-0000002.jsonl", meta ++ in_w ++ said },
        .{ "20260103-000000-0000002_1.jsonl", meta ++ in_w ++ said },
        .{ "20260104-000000-0000001.jsonl", meta ++ ",\"parent\":\"x\"" ++ in_w ++ said },
        .{ "20260105-000000-0000001.jsonl", meta ++ in_w },
        .{ "20260106-000000-0000001.jsonl", meta ++ ",\"cwd\":\"/v\"}\n" ++ said },
        .{ "20260107-000000-0000001.jsonl", long ++ ",\"cwd\":\"/v\"}\n" ++ said },
        .{ "20260108-000000-0000001.txt", meta ++ in_w ++ said },
    };
    var pb: [256]u8 = undefined;
    var zb: [260]u8 = undefined;
    defer {
        for (oldest_first) |f| _ = linux.unlink(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, f[0] }) catch unreachable));
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}{s}", .{ root, sub }) catch unreachable));
    }
    for (0..oldest_first.len) |i| {
        const f = oldest_first[i * 7 % oldest_first.len];
        const out = try sys.open(try std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, f[0] }), .{ .ACCMODE = .WRONLY, .CREAT = true }, 0o600);
        defer sys.close(out);
        try sys.writeAll(out, f[1]);
    }

    var many: [40]Entry = undefined;
    const all = list("/w", &many);
    const want = [_]usize{ 5, 4, 3, 2, 1, 0 };
    try t.expectEqual(want.len, all.len);
    for (want, all) |w, *got| {
        try t.expectEqualStrings(oldest_first[w][0], got.file());
        try t.expectEqualStrings("hi", got.prompt());
    }

    const watch: i32 = @intCast(try sys.check(linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC)));
    defer sys.close(watch);
    _ = try sys.check(linux.inotify_add_watch(watch, sys.z(&zb, d), linux.IN.OPEN));
    for ([_]usize{ 1, 3 }) |room| {
        const some = list("/w", many[0..room]);
        try t.expectEqual(room, some.len);
        for (want[0..room], some) |w, *got| try t.expectEqualStrings(oldest_first[w][0], got.file());
        var seen: [oldest_first.len]bool = @splat(false);
        var eb2: [4096]u8 align(4) = undefined;
        const got = try sys.read(watch, &eb2);
        var off: usize = 0;
        while (off < got) {
            const ev: *linux.inotify_event = @ptrCast(@alignCast(&eb2[off]));
            const name = std.mem.sliceTo(eb2[off + @sizeOf(linux.inotify_event) ..][0..ev.len], 0);
            for (oldest_first, &seen) |f, *s| {
                if (std.mem.eql(u8, f[0], name)) s.* = true;
            }
            off += @sizeOf(linux.inotify_event) + ev.len;
        }
        const oldest_listed = want[room - 1];
        const not_a_session = oldest_first.len - 1;
        for (seen, 0..) |s, i| try t.expectEqual(i >= oldest_listed and i < not_a_session, s);
    }
}

test "isChild: a subagent of this conversation, named by any path to it, or after a rewind" {
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-child-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    setMeta("m", "/w");
    var made: [5][512]u8 = undefined;
    var made_n: [5]usize = .{0} ** 5;
    var n: usize = 0;
    defer {
        close();
        var zb: [520]u8 = undefined;
        for (made[0..n], made_n[0..n]) |*b, l| _ = linux.unlink(sys.z(&zb, b[0..l]));
        var pb: [128]u8 = undefined;
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}{s}", .{ root, sub }) catch unreachable));
    }
    const keep = struct {
        fn f(b: *[512]u8, l: *usize, p: []const u8) void {
            @memcpy(b[0..p.len], p);
            l.* = p.len;
        }
    }.f;
    create(start_meta);
    keep(&made[n], &made_n[n], path);
    n += 1;
    var cb: [512]u8 = undefined;
    const child = newChild(&cb, path).?;
    keep(&made[n], &made_n[n], child);
    n += 1;
    try std.testing.expect(isChild(child, path));
    var xb: [600]u8 = undefined;
    try std.testing.expect(isChild(child, try std.fmt.bufPrint(&xb, "../state/awl/sessions/{s}", .{path[std.mem.lastIndexOfScalar(u8, path, '/').? + 1 ..]}))); // -r by a relative path
    try std.testing.expect(restartCopy(2)); // /rewind: a new file
    keep(&made[n], &made_n[n], path);
    n += 1;
    try std.testing.expect(isChild(child, path));
    try std.testing.expect(restartCopy(2)); // and again
    keep(&made[n], &made_n[n], path);
    n += 1;
    try std.testing.expect(!std.mem.eql(u8, path, made[0][0..made_n[0]]) and isChild(child, path));
    restart(); // /new: another conversation
    keep(&made[n], &made_n[n], path);
    n += 1;
    try std.testing.expect(!isChild(child, path));
}

test "fork: the copy names its source and its lines; what the source was itself copied from is left out" {
    const t = std.testing;
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-fork-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    var zb: [520]u8 = undefined;
    var pb: [128]u8 = undefined;
    defer for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| {
        _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}{s}", .{ root, sub }) catch unreachable));
    };
    var sb: [96]u8 = undefined;
    const src = try std.fmt.bufPrint(&sb, "/tmp/awl-test-fork-{d}-src.jsonl", .{linux.getpid()});
    defer _ = linux.unlink(sys.z(&zb, src));
    const said = "\n{\"role\":\"user\",\"content\":\"hi\"}\n{\"role\":\"assistant\",\"content\":\"ho\"}";
    const name = std.fs.path.basename(src);
    var wb: [512]u8 = undefined;
    for ([_]struct { []const u8, []const u8, u64, ?NoFork }{
        .{ "{\"awl\":\"0.7.0\",\"model\":\"m\",\"cwd\":\"/w\"}", said ++ "\n", 3, null },
        .{ "{\"awl\":\"0.7.0\",\"model\":\"m\",\"cwd\":\"/w\"}", said, 3, null },
        .{ "{\"awl\":\"0.7.0\",\"model\":\"m\",\"from\":[\"a.jsonl\"],\"fork\":\"b.jsonl\",\"fork_lines\":2,\"cwd\":\"/w\"}", said ++ "\n{\"ro", 4, null },
        .{ "{\"awl\":\"0.7.0\",\"model\":\"m\",\"parent\":\"/s/p.jsonl\",\"cwd\":\"/w\"}", said, 0, error.Subagent },
        .{ "{\"awl\":\"0.7.0\",\"model\":\"m\",\"cwd\":\"/w\"}", "\n{\"awl\":\"start\"}\n", 0, error.Empty },
    }) |c| {
        const f = try sys.open(src, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o600);
        try sys.writeAll(f, c[0]);
        try sys.writeAll(f, c[1]);
        sys.close(f);
        var ob: [512]u8 = undefined;
        if (c[3]) |want| {
            try t.expectError(want, fork(src, &ob));
            continue;
        }
        const p = try fork(src, &ob);
        defer _ = linux.unlink(sys.z(&zb, p));
        var fb: [1024]u8 = undefined;
        const got = try sys.readFile(p, &fb);
        try t.expectEqualStrings(try std.fmt.bufPrint(&wb, "{{\"awl\":\"0.7.0\",\"model\":\"m\",\"fork\":\"{s}\",\"fork_lines\":{d},\"cwd\":\"/w\"}}{s}", .{ name, c[2], c[1] }), got);
        try t.expectEqualDeep(@as(?Origin, .{ .file = name, .lines = c[2] }), origin(got));
    }
    try t.expect(origin("{\"awl\":\"0.7.0\",\"cwd\":\"/w\"}") == null and origin("{\"role\":\"user\"}") == null);
}

test "the first line stays whole JSON for any folder and any model name" {
    const saved = .{ start_cwd, start_meta };
    defer {
        start_meta = saved[1];
        start_cwd = saved[0];
    }
    const cwd = "/" ++ "\x01" ** 4000;
    for ([_][]const u8{ "m", "m" ** 40_000 }) |model| {
        setMeta(model, cwd);
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const M = struct { model: Str, cwd: Str };
        const m = try std.json.parseFromSliceLeaky(M, arena.allocator(), start_meta, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqualStrings(cwd, m.cwd.v);
        try std.testing.expectEqualStrings(if (model.len == 1) "m" else "", m.model.v);
    }
}

test "newFile: the process number in a name has seven digits, so names of one second sort by it" {
    const saved = sys.envp;
    defer sys.envp = saved;
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-names-{d}", .{linux.getpid()});
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    var b: [512]u8 = undefined;
    var p: []const u8 = "";
    const f = newFile(&b, &p).?;
    sys.close(f);
    var zb: [520]u8 = undefined;
    _ = linux.unlink(sys.z(&zb, p));
    var pb: [128]u8 = undefined;
    for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}{s}", .{ root, sub }) catch unreachable));
    const name = std.fs.path.basename(p)["YYYYMMDD-HHMMSS-".len..];
    const pid = name[0..std.mem.indexOfAny(u8, name, "_.").?];
    try std.testing.expectEqual(@as(usize, 7), pid.len);
    try std.testing.expectEqual(linux.getpid(), try std.fmt.parseInt(linux.pid_t, pid, 10));
}

test "newChild: without a first line to copy no file is made" {
    const saved = .{ sys.envp, start_meta };
    defer {
        sys.envp = saved[0];
        start_meta = saved[1];
    }
    var rb: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-nochild-{d}", .{linux.getpid()});
    defer {
        var zb: [128]u8 = undefined;
        var pb: [128]u8 = undefined;
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |sub| _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}{s}", .{ root, sub }) catch unreachable));
    }
    var eb: [96]u8 = undefined;
    const e = [_][*:0]const u8{try std.fmt.bufPrintZ(&eb, "XDG_STATE_HOME={s}", .{root})};
    sys.envp = &e;
    start_meta = "{\"awl\":\"0.6.0\"}";
    var cb: [512]u8 = undefined;
    try std.testing.expect(newChild(&cb, "/p.jsonl") == null);
    var lb: [512]u8 = undefined;
    try std.testing.expect(latest(&lb) == null);
}

test "view: a call whose arguments are in its name, or that has none, ends without a space" {
    var b: [320]u8 = undefined;
    try std.testing.expectEqualStrings("todo {}", callLine(.{ .name = "todo {}", .args = "" }, &b));
    var p = Parser.init();
    defer p.deinit();
    _ = p.msg("{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"todo\",\"arguments\":\"{}\"}}]}").?;
    const m = p.msg("{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"x\"}").?;
    try std.testing.expectEqualStrings(callLine(.{ .name = "todo", .args = "{}" }, &b), "todo {}");
    try std.testing.expectEqualStrings("todo {}", callLine(m.of.?, &b));
}

test "usageSince: a count too large for any model adds up to more, never to less" {
    var pb: [64]u8 = undefined;
    const p = try std.fmt.bufPrint(&pb, "/tmp/awl-usage-{d}.jsonl", .{linux.getpid()});
    const f = try sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o600);
    var zb: [80]u8 = undefined;
    defer _ = linux.unlink(sys.z(&zb, p));
    try sys.writeAll(f, "{\"awl\":\"request\",\"in\":18446744073709551615,\"out\":99999999999999999999999}\n" ++
        "{\"awl\":\"request\",\"in\":5,\"out\":7}\n");
    sys.close(f);
    const u = usageSince(p, 0);
    const most = std.math.maxInt(u32);
    try std.testing.expectEqual(@as(u64, most + 5), u.in);
    try std.testing.expectEqual(@as(u64, most + 7), u.out);
}
