const std = @import("std");
const log = @import("log.zig");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const fit = @import("fit.zig");
const sys = @import("sys.zig");
const fmtTokens = @import("agent.zig").fmtTokens;
const eq = std.mem.eql;

pub const View = enum { calls, thoughts, files, instructions, review };

const width = 80;

pub fn open(o: *Buf, path: []const u8, what: View, opts: log.Opts) bool {
    var file = log.File{};
    defer file.text.free();
    if (!file.read(path)) return false;
    const at = o.len;
    render(o, file.text.items(), what, opts, false);
    log.scrub(o.items()[at..], opts.color, false);
    return true;
}

pub fn render(o: *Buf, text: []const u8, what: View, opts: log.Opts, json: bool) void {
    var rd: log.Reader = undefined;
    rd.init(text);
    rd.clean = !json;
    defer rd.deinit();
    var w = Work{ .a = rd.fba.allocator(), .fba = &rd.fba };
    var st = log.Stats{};
    var out = Out{ .o = o, .opts = opts, .json = json };
    if (!json) switch (what) {
        .calls => out.head("time         #   took tool   result    what"),
        .thoughts => out.head("time         #  tokens  thought"),
        else => {},
    };
    while (rd.next()) |e| {
        st.add(&e, w.a);
        w.add(&e);
        if (what == .calls and e.kind == .tool) out.call(w.last) else if (what == .thoughts and e.kind == .reply and e.reasoning.len > 0) {
            w.thoughts += 1;
            out.thought(&e, w.thoughts);
        }
    }
    w.letGo();
    if (st.run_open) st.no_end += 1;
    if (w.dropped > 0 and !json) o.print("{d} entries did not fit in memory and are left out\n", .{w.dropped});
    switch (what) {
        .calls => if (w.n == 0 and !json) o.add("no tool calls\n") else out.stars(),
        .thoughts => if (w.thoughts == 0 and !json) o.add("no thoughts recorded\n"),
        .files => out.files(&w),
        .instructions => out.instructions(&w),
        .review => out.review(&w, &st),
    }
}

const Call = struct {
    n: usize = 0,
    t: ?i64 = null,
    stamp: []const u8 = "",
    ms: ?u64 = null,
    asked: u64 = 0,
    tool: []const u8 = "",
    what: []const u8 = "",
    status: []const u8 = "",
    exit: ?u32 = null,
    job: ?u64 = null,
    part: bool = false,
    before: []const u8 = "",
    after: []const u8 = "",
    bytes: usize = 0,
    from: usize = 0,
    resent: usize = 0,
};
var none = Call{};
const File = struct { path: []const u8, changes: usize = 0, writes: usize = 0, first: *Call, last: *Call };
const Start = struct { t: ?i64, stamp: []const u8, given: ?[]const u8 };

const Row = struct {
    key: u64,
    name: []const u8,
    n: usize = 0,
    bad: usize = 0,
    ms: u64 = 0,
    max: u64 = 0,
    bytes: u64 = 0,
    sig: u64 = 0,
    exit: ?u32 = null,
    sessions: usize = 0,
    seen: usize = 0,
    score: u64 = 0,
};
const Table = struct {
    room: []Row = &.{},
    len: usize = 0,
    lost: usize = 0,

    fn rows(t: *const Table) []Row {
        return t.room[0..t.len];
    }

    fn get(t: *Table, a: std.mem.Allocator, name: []const u8, own: bool) ?*Row {
        const key = std.hash.Wyhash.hash(0, name);
        for (t.rows()) |*r| if (r.key == key) return r;
        if (t.len == 0) t.room = a.alloc(Row, 4096) catch return null;
        if (t.len == t.room.len) {
            t.lost += 1;
            return null;
        }
        const kept = if (own) a.dupe(u8, name[0..log.cutAt(name, 400)]) catch return null else name;
        t.room[t.len] = .{ .key = key, .name = kept };
        t.len += 1;
        return &t.room[t.len - 1];
    }

    fn top(t: *Table) []Row {
        const all = t.rows();
        for (0..@min(5, all.len)) |i| {
            for (all[i + 1 ..]) |*x| {
                if (x.score > all[i].score or (x.score == all[i].score and std.mem.order(u8, x.name, all[i].name) == .lt)) std.mem.swap(Row, x, &all[i]);
            }
            if (all[i].score == 0) return all[0..i];
        }
        return all[0..@min(5, all.len)];
    }
};

const Again = struct { n: usize = 0, ms: u64 = 0, bytes: u64 = 0 };

const Work = struct {
    a: std.mem.Allocator,
    fba: *std.heap.FixedBufferAllocator,
    n: usize = 0,
    thoughts: usize = 0,
    asks: usize = 0,
    asked: u64 = 0,
    cwd: []const u8 = "",
    last: *Call = &none,
    cmds: std.ArrayList(*Call) = .empty,
    files: std.ArrayList(File) = .empty,
    opened: std.ArrayList(*Call) = .empty,
    starts: std.ArrayList(Start) = .empty,
    slow: [2]*Call = @splat(&none),
    replies: usize = 0,
    held: std.ArrayList(*Call) = .empty,
    heavy: [2]*Call = @splat(&none),
    resent: u64 = 0,
    end: []const u8 = "",
    trees: usize = 0,
    changers: usize = 0,
    changer: *Call = &none,
    changer1: *Call = &none,
    reads: Table = .{},
    fails: Table = .{},
    reread: Again = .{},
    refail: Again = .{},
    timeouts: Again = .{},
    requests: Again = .{},
    summaries: Again = .{},
    not_run: usize = 0,
    dropped: usize = 0,

    fn add(w: *Work, e: *const log.Event) void {
        switch (e.kind) {
            .session => w.cwd = e.rec.str("cwd"),
            .start => {
                const raw = e.rec.raw;
                const key = ",\"instructions\":[";
                const at = std.mem.indexOf(u8, raw, key);
                w.starts.append(w.a, .{ .t = e.t, .stamp = e.rec.str("t"), .given = if (at) |i| raw[i + key.len ..] else null }) catch {
                    w.dropped += 1;
                };
            },
            .approval => {
                w.asks += 1;
                w.asked += e.rec.num("ms") orelse 0;
            },
            .context => {
                for (w.reads.rows()) |*r| r.sig = 0;
                w.letGo();
            },
            .reply, .request => {
                if (e.kind == .reply) w.replies += 1;
                const x = if (e.rec.opt("error")) |err| (if (eq(u8, err, "Cancel")) return else &w.requests) else if (eq(u8, e.rec.str("purpose"), "summary")) &w.summaries else return;
                x.n += 1;
                x.ms += e.rec.num("ms") orelse 0;
                x.bytes += (e.rec.num("in") orelse 0) + (e.rec.num("out") orelse 0);
            },
            .tool => w.tool(e),
            else => {},
        }
    }

    fn letGo(w: *Work) void {
        for (w.held.items) |h| {
            h.resent = w.replies - h.from -| 1;
            w.resent += h.bytes * h.resent;
            var x = h;
            for (&w.heavy) |*y| if (x.bytes * x.resent > y.*.bytes * y.*.resent) std.mem.swap(*Call, y, &x);
        }
        w.held.clearRetainingCapacity();
    }

    fn tool(w: *Work, e: *const log.Event) void {
        const c = w.a.create(Call) catch return;
        c.* = callOf(e, w.n + 1, w.asked, w.a);
        c.bytes = e.text.len;
        c.from = w.replies;
        w.held.append(w.a, c) catch {
            w.dropped += 1;
        };
        w.n += 1;
        w.asked = 0;
        w.last = c;
        if (!ran(c.status)) {
            w.not_run += 1;
            return;
        }
        const ms = c.ms orelse 0;
        var x = c;
        for (&w.slow) |*y| if ((x.ms orelse 0) > (y.*.ms orelse 0)) std.mem.swap(*Call, y, &x);
        if (eq(u8, c.status, "timeout")) {
            w.timeouts.n += 1;
            w.timeouts.ms += ms;
        }
        const body = result(e.text);
        if (eq(u8, c.tool, "bash")) {
            w.cmds.append(w.a, c) catch {
                w.dropped += 1;
            };
            w.end = c.after;
            if (c.before.len > 0 and c.after.len > 0) {
                w.trees += 1;
                if (!eq(u8, c.before, c.after)) {
                    if (w.changers == 0) w.changer1 = c;
                    w.changers += 1;
                    w.changer = c;
                }
            }
        }
        if (namesGiven(c.what) and (eq(u8, c.tool, "bash") or eq(u8, c.tool, "read"))) w.opened.append(w.a, c) catch {
            w.dropped += 1;
        };
        if (eq(u8, c.status, "failed")) {
            const r = w.fails.get(w.a, if (e.args.len > 0) e.args else c.what, false) orelse return;
            again(&w.refail, r, sameButNumbers(body) +% (c.exit orelse 0), ms, body.len);
            r.name = c.what;
            return;
        }
        if (eq(u8, c.status, "ok") and eq(u8, c.tool, "read")) {
            const r = w.reads.get(w.a, e.args, false) orelse return;
            again(&w.reread, r, std.hash.Wyhash.hash(1, body), ms, body.len);
            r.name = short(c.what, w.cwd);
        }
        if (eq(u8, c.status, "ok") and changes(c.tool)) {
            w.end = "";
            const p = short(c.what, w.cwd);
            const f = for (w.files.items) |*f| {
                if (eq(u8, f.path, p)) break f;
            } else blk: {
                w.files.append(w.a, .{ .path = p, .first = c, .last = c }) catch return;
                break :blk &w.files.items[w.files.items.len - 1];
            };
            f.changes += 1;
            f.writes += @intFromBool(c.tool[0] == 'w');
            f.last = c;
        }
    }

    fn again(sum: *Again, r: *Row, sig0: u64, ms: u64, bytes: usize) void {
        const sig = sig0 | 1;
        if (r.sig == sig) {
            r.score += 1;
            sum.n += 1;
            sum.ms += ms;
            sum.bytes += bytes;
        }
        r.sig = sig;
    }
};

fn changes(tool: []const u8) bool {
    return eq(u8, tool, "write") or eq(u8, tool, "edit");
}

fn callOf(e: *const log.Event, n: usize, asked: u64, a: std.mem.Allocator) Call {
    var c = Call{ .n = n, .t = e.t, .stamp = e.rec.str("t"), .asked = asked, .tool = e.name, .status = e.status, .exit = e.exit, .job = e.rec.num("job") };
    if (e.rec.num("ms")) |m| c.ms = m -| asked;
    c.before = e.rec.str("tree_before");
    c.after = e.rec.str("tree_after");
    c.what = if (e.rec.num("then")) |k| numbered(a.alloc(u8, 48) catch return c, "a step of the call before it: ", k) else if (eq(u8, e.name, "bash")) log.arg(e.args, "command", a) orelse e.args else for ([_][]const u8{ "path", "url", "prompt" }) |k| {
        if (log.arg(e.args, k, a)) |v| break v;
    } else e.args;
    c.part = eq(u8, e.name, "bash") and (eq(u8, e.status, "ok") or eq(u8, e.status, "failed")) and lastPart(c.what);
    return c;
}

fn lastPart(cmd0: []const u8) bool {
    const cmd = std.mem.trimEnd(u8, cmd0, " \r\n\t;");
    if (std.mem.indexOf(u8, cmd, "pipefail") != null or std.mem.indexOf(u8, cmd, "set -e") != null) return false;
    var i: usize = 0;
    var doc: []const u8 = "";
    var some = false;
    var depth: usize = 0;
    while (i < cmd.len) : (i += 1) switch (cmd[i]) {
        ' ', '\t', '\r' => {},
        '\\' => i += 1,
        '\'' => i = std.mem.indexOfScalarPos(u8, cmd, i + 1, '\'') orelse return false,
        '"' => {
            i += 1;
            while (i < cmd.len and cmd[i] != '"') : (i += 1) if (cmd[i] == '\\') {
                i += 1;
            };
        },
        '(' => depth += 1,
        ')' => depth -|= 1,
        '#' => if (i == 0 or std.ascii.isWhitespace(cmd[i - 1])) {
            i = (std.mem.indexOfScalarPos(u8, cmd, i, '\n') orelse return false) - 1;
        },
        '<' => if (std.mem.startsWith(u8, cmd[i..], "<<<")) {
            i += 2;
        } else if (std.mem.startsWith(u8, cmd[i..], "<<")) {
            const w = std.mem.trimStart(u8, cmd[i + 2 ..], "- '\"\\");
            var n: usize = 0;
            while (n < w.len and (std.ascii.isAlphanumeric(w[n]) or w[n] == '_')) n += 1;
            doc = w[0..n];
            i = cmd.len - w.len + n;
            if (i < cmd.len and cmd[i] != '\'' and cmd[i] != '"') i -= 1;
        },
        '|', ';' => if (depth == 0) return true,
        '\n' => if (doc.len > 0) {
            while (true) {
                const end = std.mem.indexOfScalarPos(u8, cmd, i + 1, '\n') orelse return false;
                const line = std.mem.trim(u8, cmd[i + 1 .. end], "\t\r");
                i = end;
                if (eq(u8, line, doc)) return true;
            }
        } else if (some and depth == 0) return true,
        else => some = true,
    };
    return false;
}

fn ran(z: []const u8) bool {
    for ([_][]const u8{ "ok", "failed", "timeout", "background", "interrupted", "" }) |x| if (eq(u8, z, x)) return true;
    return false;
}

fn result(t: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, t, '\n') orelse return t;
    return if (std.mem.startsWith(u8, t[i + 1 ..], "[time ")) t[0..i] else t;
}

fn sameButNumbers(t: []const u8) u64 {
    var h: u64 = 0xcbf29ce484222325;
    for (t) |c| if (c < '0' or c > '9') {
        h = (h ^ c) *% 0x100000001b3;
    };
    return h;
}

fn namesGiven(t: []const u8) bool {
    for ([_][]const u8{ "AGENTS.md", "GEMINI.md", "SKILL.md", "SYSTEM.md" }) |n| if (std.mem.indexOf(u8, t, n) != null) return true;
    return false;
}

fn short(p: []const u8, cwd: []const u8) []const u8 {
    if (cwd.len > 1 and p.len > cwd.len + 1 and p[cwd.len] == '/' and std.mem.startsWith(u8, p, cwd)) return p[cwd.len + 1 ..];
    return if (std.mem.startsWith(u8, p, "./") and p.len > 2) p[2..] else p;
}

fn mentions(cmd: []const u8, path: []const u8) bool {
    const name = std.fs.path.basename(path);
    if (name.len == 0) return false;
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, cmd, from, name)) |i| {
        const end = i + name.len;
        if ((i == 0 or !wordByte(cmd[i - 1])) and (end == cmd.len or !wordByte(cmd[end]) or (cmd[end] == '.' and (end + 1 == cmd.len or !wordByte(cmd[end + 1]))))) return true;
        from = i + 1;
    }
    return false;
}
fn wordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.' or c >= 0x80;
}

const Given = struct {
    t: []const u8,

    fn next(g: *Given) ?log.Rec {
        const from = std.mem.indexOfScalar(u8, g.t, '{') orelse return null;
        var i = from;
        var quoted = false;
        while (i < g.t.len) : (i += 1) switch (g.t[i]) {
            '\\' => i += 1,
            '"' => quoted = !quoted,
            '}' => if (!quoted) {
                defer g.t = g.t[i + 1 ..];
                return .{ .raw = g.t[from .. i + 1] };
            },
            else => {},
        };
        return null;
    }
};

const After = struct { n: usize = 0, ok: usize = 0, failed: usize = 0, timed_out: usize = 0, other: usize = 0, last: ?*const Call = null, named: ?*const Call = null };

fn after(w: *const Work, f: *const File) After {
    var r = After{};
    for (w.cmds.items) |c| {
        if (c.n <= f.last.n) continue;
        r.n += 1;
        if (eq(u8, c.status, "ok")) r.ok += 1 else if (eq(u8, c.status, "failed")) r.failed += 1 else if (eq(u8, c.status, "timeout")) r.timed_out += 1 else r.other += 1;
        r.last = c;
        if (mentions(c.what, f.path)) r.named = c;
    }
    return r;
}

fn filesThen(w: *const Work, c: *const Call) []const u8 {
    if (w.end.len == 0 or c.before.len == 0) return "";
    return if (eq(u8, c.before, w.end)) ", same files" else ", older files";
}

fn pl(n: u64) []const u8 {
    return if (n == 1) "" else "s";
}

fn cell(o: *Buf, t: []const u8, w: usize) void {
    for (fit.addRow(o, t, w)..w) |_| o.byte(' ');
}

fn numbered(b: []u8, word: []const u8, n0: u64) []const u8 {
    @memcpy(b[0..word.len], word);
    var d: [20]u8 = undefined;
    var i: usize = d.len;
    var n = n0;
    while (true) {
        i -= 1;
        d[i] = '0' + @as(u8, @intCast(n % 10));
        n /= 10;
        if (n == 0) break;
    }
    const k = @min(d.len - i, b.len - word.len);
    @memcpy(b[word.len..][0..k], d[i..][0..k]);
    return b[0 .. word.len + k];
}

fn how(c: *const Call, b: []u8) []const u8 {
    const z = c.status;
    if (z.len == 0) return "?";
    if (eq(u8, z, "failed")) if (c.exit) |x| return numbered(b, "exit ", x);
    if (eq(u8, z, "background")) if (c.job) |j| return numbered(b, "job ", j);
    if (eq(u8, z, "timeout")) return "timed out";
    if (eq(u8, z, "interrupted")) return "stopped";
    if (eq(u8, z, "unfinished")) return "no result";
    if (eq(u8, z, "cut")) return "cut off";
    return z;
}

fn sinceThen(path: []const u8, h: []const u8) []const u8 {
    var fb: [32768]u8 = undefined;
    const t = sys.readFile(path, &fb) catch return " (not there now)";
    return if (std.fmt.parseInt(u64, h, 16) catch 0 == std.hash.Wyhash.hash(0, t)) "" else " (changed since)";
}

const Out = struct {
    o: *Buf,
    opts: log.Opts,
    json: bool,
    day: i64 = std.math.minInt(i64),
    starred: bool = false,

    fn ended(p: *Out, c: *const Call, b: *[24]u8) []const u8 {
        const h = how(c, b);
        if (!c.part) return h;
        p.starred = true;
        std.mem.copyForwards(u8, b, h);
        b[h.len] = '*';
        return b[0 .. h.len + 1];
    }

    fn stars(p: *Out) void {
        if (p.starred and !p.json) p.o.add("* the exit code of its last part: a pipe, or several commands\n");
    }

    fn head(p: *Out, t: []const u8) void {
        log.paint(p.o, p.opts, log.bold, t);
        p.o.byte('\n');
    }

    fn rest(p: *Out, t: []const u8, w: usize) void {
        _ = fit.addRow(p.o, t, if (p.opts.full) std.math.maxInt(u32) else w);
        p.o.byte('\n');
    }

    fn row(p: *Out, comptime f: []const u8, a: anytype) void {
        var b = Buf.init(1 << 20);
        defer b.free();
        b.print(f, a);
        p.rest(b.items(), width);
    }

    fn tail(p: *Out, t: []const u8, w: usize) void {
        var i: usize = 0;
        if (!p.opts.full and fit.cols(t) > w) {
            while (i < t.len and fit.cols(t[i..]) >= w) i += std.unicode.utf8ByteSequenceLength(t[i]) catch 1;
            p.o.add("…");
        }
        _ = fit.addRow(p.o, t[@min(i, t.len)..], std.math.maxInt(u32));
    }

    fn right(p: *Out, n: u64, w: usize) void {
        var b: [24]u8 = undefined;
        log.right(p.o, numbered(&b, "", n), w);
    }

    fn str(p: *Out, key: []const u8, v: []const u8) void {
        p.o.print(",\"{s}\":", .{key});
        bufm.str(p.o, v);
    }
    fn num(p: *Out, key: []const u8, v: ?u64) void {
        if (v) |n| p.o.print(",\"{s}\":{d}", .{ key, n }) else p.o.print(",\"{s}\":null", .{key});
    }
    fn stamp(p: *Out, key: []const u8, v: []const u8) void {
        if (v.len > 0) p.str(key, v) else p.num(key, null);
    }
    fn begin(p: *Out, kind: []const u8) void {
        p.o.print("{{\"type\":\"{s}\"", .{kind});
    }
    fn callFields(p: *Out, c: *const Call) void {
        p.num("n", c.n);
        p.stamp("t", c.stamp);
        p.num("ms", c.ms);
        if (c.asked > 0) p.num("asked_ms", c.asked);
        p.str("tool", c.tool);
        p.stamp("status", c.status);
        if (c.exit) |x| p.num("exit", x);
        if (c.part) p.o.add(",\"exit_of\":\"last_part\"");
        if (c.before.len > 0) p.str("tree_before", c.before);
        if (c.after.len > 0) p.str("tree_after", c.after);
        if (c.job) |x| p.num("job", x);
        p.str("what", c.what);
    }
    fn jcall(p: *Out, kind: []const u8, c: *const Call) void {
        p.begin(kind);
        p.callFields(c);
        p.o.add("}\n");
    }

    fn call(p: *Out, c: *const Call) void {
        const o = p.o;
        if (p.json) return p.jcall("call", c);
        var b: [24]u8 = undefined;
        log.clock(o, p.opts, c.t, &p.day);
        p.right(c.n, 4);
        o.byte(' ');
        log.right(o, if (c.ms) |m| log.fmtDur(m, &b) else "-", 6);
        o.byte(' ');
        cell(o, c.tool, 6);
        o.byte(' ');
        const z = c.status;
        log.paint(o, p.opts, if (z.len == 0 or eq(u8, z, "ok") or eq(u8, z, "background")) "" else log.red, p.ended(c, &b));
        for (@min(9, p.ended(c, &b).len)..10) |_| o.byte(' ');
        p.rest(c.what, width - 39);
    }

    fn thought(p: *Out, e: *const log.Event, n: usize) void {
        const o = p.o;
        const counted = e.rec.num("reasoning_tokens");
        if (p.json) {
            p.begin("thought");
            p.num("n", n);
            p.stamp("t", e.rec.str("t"));
            p.num("tokens", counted);
            p.str("text", e.reasoning);
            return o.add("}\n");
        }
        var b: [16]u8 = undefined;
        log.clock(o, p.opts, e.t, &p.day);
        p.right(n, 4);
        var c: [24]u8 = undefined;
        log.right(o, cat(&c, if (counted == null) "~" else "", fmtTokens(counted orelse e.reasoning.len / 4, &b)), 8);
        const t = std.mem.trim(u8, e.reasoning, " \r\n\t");
        if (!p.opts.full) {
            o.add("  ");
            return p.rest(t, width - 24);
        }
        o.byte('\n');
        var it = std.mem.splitScalar(u8, t, '\n');
        while (it.next()) |l| o.print("    {s}\n", .{l});
    }

    fn files(p: *Out, w: *Work) void {
        const o = p.o;
        if (p.json) {
            for (w.files.items) |*f| {
                p.begin("file");
                p.str("path", f.path);
                p.num("changes", f.changes);
                p.num("writes", f.writes);
                p.num("edits", f.changes - f.writes);
                p.stamp("first", f.first.stamp);
                p.stamp("last", f.last.stamp);
                p.num("last_call", f.last.n);
                o.add("}\n");
            }
            return;
        }
        if (w.files.items.len > 0) p.head("changes  first     last         #  file");
        for (w.files.items) |*f| {
            p.right(f.changes, 7);
            o.add("  ");
            for ([_]?i64{ f.first.t, f.last.t }) |t| {
                p.day = std.math.minInt(i64);
                log.clock(o, p.opts, t, &p.day);
            }
            p.right(f.last.n, 4);
            o.add("  ");
            p.tail(f.path, width - 35);
            o.byte('\n');
        }
        if (w.files.items.len == 0) o.add("no file was changed with write or edit\n");
        p.byCommands(w, "");
    }

    fn byCommands(p: *Out, w: *const Work, indent: []const u8) void {
        const n = w.cmds.items.len;
        if (n == 0) return;
        if (w.trees == 0) return p.o.print("{s}{d} command{s} ran: which files a command changed is not recorded\n", .{ indent, n, pl(n) });
        p.o.print("{s}{d} of {d} commands changed files (by git trees, which leave ignored files out)\n", .{ indent, w.changers, w.trees });
    }

    fn given(p: *Out, g: log.Rec, now: bool) void {
        const o = p.o;
        const why = g.str("why");
        const path = g.str("file");
        var b: [16]u8 = undefined;
        var end = Buf.init(4096);
        defer end.free();
        if (now) if (g.opt("hash")) |h| end.add(sinceThen(path, h));
        if (why.len > 0) end.print(" ({s})", .{why}) else if (g.num("found")) |n| end.print(" ({d} skill{s}, {d} listed)", .{ n, pl(n), g.num("listed") orelse 0 });
        o.add(if (why.len > 0) "  left out " else "  sent     ");
        log.right(o, fmtTokens(g.num("bytes") orelse 0, &b), 6);
        o.add("  ");
        p.tail(if (path.len > 0) path else "awl's built-in prompt", @max(width - 19 -| fit.cols(end.items()), 20));
        o.add(end.items());
        o.byte('\n');
    }

    fn start(p: *Out, w: *Work, x: *const Start, max: usize) void {
        var it = Given{ .t = x.given orelse return };
        var n: usize = 0;
        while (it.next()) |g| {
            n += 1;
            if (p.json) {
                p.begin("instruction");
                p.stamp("t", x.stamp);
                p.o.byte(',');
                p.o.add(g.raw[1..]);
                p.o.byte('\n');
            } else if (n <= max) {
                const r = log.Rec{ .raw = g.raw, .mem = w.fba, .clean = true };
                p.given(r, max > 9);
                if (max > 9) if (r.opt("names")) |names| p.row("                     {s}", .{names});
            }
        }
        if (!p.json and n > max) p.o.print("  {d} more: --instructions\n", .{n - max});
    }

    const not_recorded = "not recorded: this session is from before awl kept it\n";

    fn instructions(p: *Out, w: *Work) void {
        const o = p.o;
        var before: ?[]const u8 = null;
        for (w.starts.items) |*x| {
            const g = x.given orelse continue;
            if (before) |b| if (eq(u8, b, g)) continue;
            if (!p.json) p.head(if (before == null) "  given       bytes  to the model with every request" else "  from the next start of awl on");
            before = g;
            p.start(w, x, std.math.maxInt(usize));
        }
        if (!p.json) {
            if (before == null) o.add("what the model was given is " ++ not_recorded);
            if (w.opened.items.len == 0) o.add("no read or command of the model names such a file\n") else p.head("reads and commands of the model that name such a file");
        }
        for (w.opened.items) |c| if (p.json) p.jcall("opened", c) else p.call(c);
        p.stars();
    }

    fn repeated(p: *Out, kind: []const u8, text: []const u8, x: Again, ms: ?u64, most: ?*const Row) void {
        if (x.n == 0) return;
        if (p.json) {
            p.begin("repeated");
            p.str("kind", kind);
            p.num("count", x.n);
            p.num("ms", ms);
            p.num("tokens", x.bytes / 4);
            if (most) |r| {
                p.str("most", r.name);
                p.num("most_count", r.score);
            }
            return p.o.add("}\n");
        }
        var b = Buf.init(1 << 20);
        defer b.free();
        var d: [24]u8 = undefined;
        b.print("  {d}x {s}", .{ x.n, text });
        if (ms) |m| b.print(" · {s}", .{log.fmtDur(m, &d)});
        if (x.bytes >= 4) b.print(" · ~{s} tokens", .{fmtTokens(x.bytes / 4, d[0..16])});
        if (most) |r| b.print(" · most: {s}", .{r.name});
        p.rest(b.items(), width);
    }

    fn review(p: *Out, w: *Work, st: *const log.Stats) void {
        const o = p.o;
        var b: [4][24]u8 = undefined;
        const timed = st.start != null;
        if (!p.json) {
            p.row("{d} prompt{s}, {d} tool call{s}, {d} model request{s}", .{ st.prompts, pl(st.prompts), w.n, pl(w.n), st.requests, pl(st.requests) });
        }

        if (!p.json) {
            p.head("changed with write or edit, and what ran after that (not proof of a check)");
            if (w.cmds.items.len > 0) o.add(if (w.trees == 0) "  by the order of events: the state of the files was not recorded\n" else "  same files: the folder was as at the end when it ran (ignored files aside)\n");
        }
        const all = w.files.items;
        const last = if (w.cmds.items.len > 0) w.cmds.items[w.cmds.items.len - 1].n else 0;
        for (all, 0..) |*f, i| {
            for (all[i + 1 ..]) |*g| {
                const later = if ((g.last.n > last) == (f.last.n > last)) g.last.n > f.last.n else g.last.n > last;
                if (later) std.mem.swap(File, f, g);
            }
            if (!p.json and i == 4) {
                o.print("  {d} more: --files, or --review --json\n", .{w.files.items.len - i});
                break;
            }
            p.evidence(w, f);
        }
        if (w.changers > 0) p.evidence(w, &.{ .path = "", .changes = w.changers, .first = w.changer1, .last = w.changer });
        if (!p.json) {
            if (w.files.items.len == 0 and w.changers == 0) o.add("  no file\n");
            p.byCommands(w, "  ");
        }

        var x: ?*const Start = null;
        var sets: usize = 0;
        for (w.starts.items) |*q| if (q.given) |g| {
            if (x == null or !eq(u8, x.?.given.?, g)) sets += 1;
            x = q;
        };
        if (!p.json) p.head("instructions the model was given");
        if (x) |q| p.start(w, q, 4) else if (!p.json) o.add("  " ++ not_recorded);
        if (p.json) {
            for (w.opened.items) |c| p.jcall("opened", c);
        } else {
            if (sets > 1) o.add("  they changed when the session was resumed: --instructions\n");
            const n = w.opened.items.len;
            if (n > 0) p.row("  {d} call{s} of the model name{s} such a file, the first #{d}: {s}", .{ n, pl(n), if (n == 1) "s" else "", w.opened.items[0].n, w.opened.items[0].what });
        }

        if (!p.json) p.head("repeated or lost");
        const was = o.len;
        const reads = w.reads.top();
        const fails = w.fails.top();
        p.repeated("reread", "read again, unchanged", w.reread, if (timed) w.reread.ms else null, if (reads.len > 0) &reads[0] else null);
        p.repeated("same_failure", "failed again the same way", w.refail, if (timed) w.refail.ms else null, if (fails.len > 0) &fails[0] else null);
        p.repeated("timeout", "a command timed out", .{ .n = w.timeouts.n }, if (timed) w.timeouts.ms else null, null);
        p.repeated("approval", "waited for your answer", .{ .n = w.asks }, st.asked_ms, null);
        p.repeated("request", "a model request failed", .{ .n = w.requests.n }, w.requests.ms + st.retry_ms, null);
        p.repeated("context", "older messages left the context", .{ .n = st.resets, .bytes = w.summaries.bytes * 4 }, w.summaries.ms, null);
        p.repeated("not_run", "a call did not run (refused, declined, invalid, cut off)", .{ .n = w.not_run }, null, null);
        if (!p.json and o.len == was) o.add("  nothing of the kind recorded\n");

        if (p.json) {
            p.begin("tokens");
            p.num("in", st.in);
            p.num("cached", st.cached);
            p.num("out", st.out);
            p.num("outputs_sent_again", w.resent / 4);
            o.add("}\n");
            p.begin("time");
            p.num("worked_ms", st.worked_ms);
            p.num("model_ms", st.model_ms);
            p.num("tool_ms", st.tool_ms);
            p.num("approval_ms", st.asked_ms);
            p.num("retry_ms", st.retry_ms);
            p.num("other_ms", log.otherMs(st));
            o.add("}\n");
        } else {
            p.head("where the tokens and the time went");
            if (!timed) {
                o.add("  not recorded: this session is from before awl kept it\n");
                return p.stars();
            }
            o.print("  tokens {s} in, {s} of them cached · {s} out · about {s} were tool outputs sent again\n", .{ fmtTokens(st.in, b[0][0..16]), fmtTokens(st.cached, b[1][0..16]), fmtTokens(st.out, b[2][0..16]), fmtTokens(w.resent / 4, b[3][0..16]) });
        }
        for (&w.heavy) |c| if (c.bytes * c.resent >= 4) {
            if (p.json) {
                p.begin("carried");
                p.num("tokens", c.bytes * c.resent / 4);
                p.num("each", c.bytes / 4);
                p.num("requests", c.resent);
                p.callFields(c);
                o.add("}\n");
            } else p.row("  ~{s} by #{d}: ~{s} sent again in {d} request{s}: {s} {s}", .{ fmtTokens(c.bytes * c.resent / 4, b[0][0..16]), c.n, fmtTokens(c.bytes / 4, b[1][0..16]), c.resent, pl(c.resent), c.tool, c.what });
        };
        if (!p.json) {
            o.print("  model {s} · tools {s}, {s} of it waiting for you", .{ log.fmtDur(st.model_ms, &b[0]), log.fmtDur(st.tool_ms, &b[1]), log.fmtDur(st.asked_ms, &b[2]) });
            if (log.otherMs(st)) |ms| o.print(" · other {s}\n", .{log.fmtDur(ms + st.retry_ms, &b[3])}) else o.add(" · other unknown\n");
        }
        for (&w.slow) |c| if (c.n > 0 and (c.ms orelse 0) > 0) {
            if (p.json) p.jcall("slowest", c) else p.row("  {s}  #{d} {s}  {s} {s}", .{ log.fmtDur(c.ms.?, &b[0]), c.n, p.ended(c, &b[1]), c.tool, c.what });
        };
        p.stars();
    }

    fn evidence(p: *Out, w: *const Work, f: *const File) void {
        const o = p.o;
        const r = after(w, f);
        if (p.json) {
            p.begin("changed");
            if (f.path.len > 0) p.str("path", f.path) else o.add(",\"path\":null");
            p.str("by", if (f.path.len > 0) "write_edit" else "commands");
            p.num("changes", f.changes);
            p.num("last_call", f.last.n);
            p.num("commands_after", r.n);
            p.num("ok", r.ok);
            p.num("failed", r.failed);
            p.num("timed_out", r.timed_out);
            p.num("other", r.other);
            for ([_][]const u8{ "last", "last_naming_it" }, [_]?*const Call{ r.last, r.named }) |key, c0| {
                o.print(",\"{s}\":", .{key});
                if (c0) |c| {
                    o.byte('{');
                    const at = o.len;
                    p.callFields(c);
                    std.mem.copyForwards(u8, o.items()[at .. o.len - 1], o.items()[at + 1 ..]);
                    o.truncate(o.len - 1);
                    if (filesThen(w, c).len > 0) o.print(",\"same_files_as_the_end\":{s}}}", .{if (eq(u8, c.before, w.end)) "true" else "false"}) else o.add(",\"same_files_as_the_end\":null}");
                } else o.add("null");
            }
            return o.add("}\n");
        }
        o.add("  ");
        p.tail(if (f.path.len > 0) f.path else "files, by commands", 24);
        o.print(" · {d} change{s} · ", .{ f.changes, pl(f.changes) });
        if (r.n == 0) return o.add("no command ran after the last one\n");
        o.print("then {d} command{s}:", .{ r.n, pl(r.n) });
        var sep: []const u8 = " ";
        for ([_]usize{ r.ok, r.failed, r.timed_out, r.other }, [_][]const u8{ "ok", "failed", "timed out", "other" }) |n, word| if (n > 0) {
            o.print("{s}{d} {s}", .{ sep, n, word });
            sep = ", ";
        };
        o.byte('\n');
        var b: [24]u8 = undefined;
        const c = r.named orelse r.last.?;
        p.row("    {s} #{d} {s}{s}: {s}", .{ if (r.named != null) "last to name it:" else if (f.path.len > 0) "none names it; the last:" else "the last:", c.n, p.ended(c, &b), filesThen(w, c), c.what });
    }
};

pub const Repeats = struct {
    a: std.mem.Allocator,
    sessions: usize = 0,
    calls: usize = 0,
    missing: Table = .{},
    cmds: Table = .{},
    reads: Table = .{},

    pub fn add(r: *Repeats, text: []const u8, json: bool) void {
        var rd: log.Reader = undefined;
        rd.init(text);
        rd.clean = !json;
        defer rd.deinit();
        const a = rd.fba.allocator();
        r.sessions += 1;
        var cwd: []const u8 = "";
        var asked: u64 = 0;
        while (rd.next()) |e| switch (e.kind) {
            .session => cwd = e.rec.str("cwd"),
            .approval => asked += e.rec.num("ms") orelse 0,
            .tool => {
                const c = callOf(&e, 0, asked, a);
                asked = 0;
                if (!ran(c.status)) continue;
                r.calls += 1;
                if (eq(u8, c.tool, "read") and eq(u8, c.status, "ok")) {
                    if (r.count(&r.reads, short(c.what, cwd))) |x| {
                        x.bytes += result(e.text).len;
                        if (std.mem.indexOf(u8, e.args, "\"offset\"") == null and std.mem.indexOf(u8, e.args, "\"limit\"") == null) x.bad += 1;
                    }
                }
                if (!eq(u8, c.tool, "bash") or e.rec.has("then")) continue;
                if (r.count(&r.cmds, std.mem.trim(u8, c.what, " \r\n\t"))) |x| {
                    x.ms += c.ms orelse 0;
                    x.max = @max(x.max, c.ms orelse 0);
                    if (eq(u8, c.status, "failed")) {
                        x.bad += 1;
                        x.exit = c.exit;
                    }
                }
                r.missingIn(result(e.text));
            },
            else => {},
        };
    }

    fn count(r: *Repeats, t: *Table, name: []const u8) ?*Row {
        const x = t.get(r.a, name, true) orelse return null;
        x.n += 1;
        if (x.seen != r.sessions) x.sessions += 1;
        x.seen = r.sessions;
        return x;
    }

    fn missingIn(r: *Repeats, out: []const u8) void {
        if (std.mem.indexOf(u8, out, "not found") == null and std.mem.indexOf(u8, out, "No module named ") == null) return;
        var it = std.mem.splitScalar(u8, out, '\n');
        while (it.next()) |l| {
            var b: [96]u8 = undefined;
            const name = missingName(l, &b) orelse continue;
            const x = r.missing.get(r.a, name, true) orelse continue;
            if (x.bytes == r.calls) continue;
            x.bytes = r.calls;
            _ = r.count(&r.missing, name);
        }
    }

    pub fn print(r: *Repeats, o: *Buf, opts: log.Opts, json: bool) void {
        var p = Out{ .o = o, .opts = opts, .json = json };
        if (!json) o.print("{d} session{s}, {d} tool call{s}\n", .{ r.sessions, pl(r.sessions), r.calls, pl(r.calls) });
        for (r.missing.rows()) |*x| x.score = x.n;
        sectionRows(&p, .missing, r.missing.top());
        for (r.cmds.rows()) |*x| x.score = if (x.bad > 1) x.bad else 0;
        sectionRows(&p, .failing, r.cmds.top());
        for (r.reads.rows()) |*x| x.score = if (x.n > 1) x.n else 0;
        sectionRows(&p, .read, r.reads.top());
        for (r.cmds.rows()) |*x| x.score = if (x.max >= 1000) x.max else 0;
        sectionRows(&p, .slow, r.cmds.top());
        const lost = r.missing.lost + r.cmds.lost + r.reads.lost;
        if (lost > 0 and !json) o.print("not counted: {d} calls, past 4096 different commands or files\n", .{lost});
    }
};

const Section = enum { missing, failing, read, slow };

fn sectionRows(p: *Out, kind: Section, rows: []Row) void {
    const o = p.o;
    if (!p.json) p.head(switch (kind) {
        .missing => "programs and modules that were missing",
        .failing => "commands that failed more than once",
        .read => "files read more than once",
        .slow => "slowest commands",
    });
    for (rows) |*x| {
        if (p.json) {
            p.begin(@tagName(kind));
            p.str("name", x.name);
            p.num("count", x.n);
            p.num("sessions", x.sessions);
            switch (kind) {
                .missing => {},
                .read => {
                    p.num("whole", x.bad);
                    p.num("bytes", x.bytes);
                },
                .failing, .slow => {
                    p.num("failed", x.bad);
                    p.num("exit", if (x.exit) |v| v else null);
                    p.num("ms", x.ms);
                    p.num("longest_ms", x.max);
                },
            }
            o.add("}\n");
            continue;
        }
        var b: [24]u8 = undefined;
        var l = Buf.init(4096);
        defer l.free();
        switch (kind) {
            .missing => l.print("  {d}x", .{x.n}),
            .failing => l.print("  {d} of {d}", .{ x.bad, x.n }),
            .read => l.print("  {d}x, ~{s} tokens", .{ x.n, fmtTokens(x.bytes / 4, b[0..16]) }),
            .slow => l.print("  {s}, ran {d}x", .{ log.fmtDur(x.max, &b), x.n }),
        }
        l.print(" in {d} session{s}", .{ x.sessions, pl(x.sessions) });
        cell(o, l.items(), switch (kind) {
            .missing => 22,
            .failing => 26,
            .read => 36,
            .slow => 34,
        });
        o.add("  ");
        const left: usize = switch (kind) {
            .missing => width - 24,
            .failing => width - 28,
            .read => width - 38,
            .slow => width - 36,
        };
        if (kind == .read) {
            p.tail(x.name, left);
            o.byte('\n');
        } else p.rest(x.name, left);
    }
    if (p.json) return;
    if (rows.len == 0) return o.add("  none\n");
    for (rows) |*x| if (suggestion(kind, x)) |t| return p.row("  Suggestion: {s}: {s}", .{ t, x.name });
}

fn suggestion(kind: Section, x: *const Row) ?[]const u8 {
    return switch (kind) {
        .missing => if (x.sessions > 1) "add it to the project's setup" else null,
        .failing => if (x.bad > 2 and x.sessions > 1) "if it is a check, run it in a hook or CI" else null,
        .read => if (x.bad > 2 and x.bytes / x.n >= 16 << 10) "split the file (often read whole)" else null,
        .slow => if (x.n > 2 and x.max >= 30_000) "make a faster target of it" else null,
    };
}

fn missingName(l0: []const u8, b: []u8) ?[]const u8 {
    const l = std.mem.trim(u8, l0, " \r\t");
    const module = "No module named ";
    if (std.mem.indexOf(u8, l, module)) |i| {
        if (i > 0 and !std.mem.endsWith(u8, l[0..i], ": ")) return null;
        const m = std.mem.trimStart(u8, l[i + module.len ..], "'\"");
        var n: usize = 0;
        while (n < m.len and (std.ascii.isAlphanumeric(m[n]) or m[n] == '_' or m[n] == '.')) n += 1;
        return if (n == 0) null else cat(b, "Python module ", m[0..n]);
    }
    const cut = if (std.mem.endsWith(u8, l, ": command not found")) l[0 .. l.len - ": command not found".len] else if (std.mem.endsWith(u8, l, ": not found") and std.mem.indexOf(u8, l, "sh: ") != null) l[0 .. l.len - ": not found".len] else return null;
    const at = std.mem.lastIndexOf(u8, cut, ": ") orelse return null;
    const name = cut[at + 2 ..];
    if (name.len == 0 or name.len > 80 or std.mem.indexOfAny(u8, name, " \t\"'") != null) return null;
    return cat(b, "", name);
}

fn cat(b: []u8, x: []const u8, y: []const u8) []const u8 {
    @memcpy(b[0..x.len], x);
    const n = @min(y.len, b.len - x.len);
    @memcpy(b[x.len..][0..n], y[0..n]);
    return b[0 .. x.len + n];
}

const tst = std.testing;

test "lastPart: a pipe or several commands have only the last part's exit code" {
    for ([_][]const u8{ "pytest | tail", "make; echo done", "make || true", "a\nb", "python3 - <<'E'\nx\nE\nls", "cat <<E | wc\nx\nE", "# all\nmake\nls" }) |c| {
        errdefer std.debug.print("{s}\n", .{c});
        try tst.expect(lastPart(c));
    }
    for ([_][]const u8{ "pytest -q", "cd a && make test", "echo 'a|b;c' \"d;\\\"|\"", "echo $(ls | wc -l)", "python3 - <<'E'\na; b | c\nE", "# all\nmake", "make;", "grep x <<<$y", "a \\\n  b", "set -euo pipefail; a | b", "" }) |c| {
        errdefer std.debug.print("{s}\n", .{c});
        try tst.expect(!lastPart(c));
    }
}

test "missingName: what a shell or Python says is not there" {
    var b: [96]u8 = undefined;
    for ([_][2][]const u8{
        .{ "bash: line 1: rg: command not found", "rg" },
        .{ "/bin/sh: 1: hexdump: not found", "hexdump" },
        .{ "ModuleNotFoundError: No module named 'numpy.fft'", "Python module numpy.fft" },
        .{ "/usr/bin/python3: No module named pytest", "Python module pytest" },
    }) |c| try tst.expectEqualStrings(c[1], missingName(c[0], &b).?);
    for ([_][]const u8{ "404: not found", "old_string not found in a.zig", "say No module named x", ": command not found", "bash: line 1: a b: command not found" }) |l| try tst.expect(missingName(l, &b) == null);
}

test "mentions, short, result, sameButNumbers" {
    try tst.expect(mentions("python3 ./src/a.py -q", "src/a.py") and mentions("cat a.py.", "a.py") and mentions("a.py", "x/a.py"));
    try tst.expect(!mentions("cat ba.py", "a.py") and !mentions("cat a.pyc", "a.py") and !mentions("cat a.py.bak", "a.py") and !mentions("x", ""));
    try tst.expectEqualStrings("src/a", short("/p/src/a", "/p"));
    try tst.expectEqualStrings("/pq/a", short("/pq/a", "/p"));
    try tst.expectEqualStrings("a", short("./a", "/p"));
    try tst.expectEqualStrings("1 [time x", result("1 [time x\n[time 7s, context 14k of 524k]"));
    try tst.expect(sameButNumbers("FAIL in 0.31s") == sameButNumbers("FAIL in 2.07s") and sameButNumbers("a1") != sameButNumbers("b1"));
}

const fixture =
    \\{"awl":"0.5.0","model":"m1","cwd":"/p"}
    \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","how":"new","version":"0.5.0","instructions":[{"as":"system","file":"","bytes":305,"state":"sent"},{"as":"agents","file":"/p/AG}EN\"TS.md","bytes":2048,"state":"sent"},{"as":"agents","file":"/p/api/AGENTS.md","bytes":19401,"state":"out","why":"over the 24 KB limit for all of them"},{"as":"skills","file":"/p/.agents/skills","bytes":300,"state":"sent","found":2,"listed":1,"names":"tdd ship"}]}
    \\{"awl":"prompt","t":"2026-12-12T10:00:00.000Z","by":"user"}
    \\{"role":"user","content":"fix it"}
    \\{"awl":"request","t":"2026-12-12T10:00:01.000Z","ms":1000,"ttft_ms":100,"model":"m1","in":1000,"out":10,"cached":900,"reasoning_tokens":7}
    \\{"role":"assistant","content":"","reasoning_content":"look at\nthe file","tool_calls":[{"id":"a","type":"function","function":{"name":"read","arguments":"{\"path\":\"/p/a.py\"}"}},{"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"pytest a.py\"}"}},{"id":"c","type":"function","function":{"name":"edit","arguments":"{\"path\":\"a.py\"}"}},{"id":"d","type":"function","function":{"name":"bash","arguments":"{\"command\":\"pytest a.py\"}"}}]}
    \\{"awl":"tool","t":"2026-12-12T10:00:02.000Z","ms":1,"tool":"read","status":"ok","by":"mode"}
    \\{"role":"tool","tool_call_id":"a","content":"12345678\n[time 1s]"}
    \\{"awl":"approval","t":"2026-12-12T10:00:02.000Z","ms":3000,"for":"command","answer":"yes","by":"user"}
    \\{"awl":"tool","t":"2026-12-12T10:00:02.000Z","ms":5000,"tool":"bash","status":"failed","exit":1,"by":"user","tree_before":"aaaa","tree_after":"aaaa"}
    \\{"role":"tool","tool_call_id":"b","content":"FAILED in 0.3s\nbash: line 1: rg: command not found\n[exit 1]\n[time 2s]"}
    \\{"awl":"tool","t":"2026-12-12T10:00:08.000Z","ms":1,"tool":"edit","status":"ok","by":"mode"}
    \\{"role":"tool","tool_call_id":"c","content":"edited a.py"}
    \\{"awl":"tool","t":"2026-12-12T10:00:09.000Z","ms":1500,"tool":"bash","status":"failed","exit":1,"by":"mode","tree_before":"bbbb","tree_after":"bbbb"}
    \\{"role":"tool","tool_call_id":"d","content":"FAILED in 0.9s\nbash: line 1: rg: command not found\n[exit 1]\n[time 9s]"}
    \\{"awl":"request","t":"2026-12-12T10:00:11.000Z","ms":1000,"ttft_ms":100,"model":"m1","in":2000,"out":10,"cached":900}
    \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"read","arguments":"{\"path\":\"/p/a.py\"}"}},{"id":"b","type":"function","function":{"name":"edit","arguments":"{\"path\":\"/p/a.py\"}"}},{"id":"c","type":"function","function":{"name":"write","arguments":"{\"path\":\"b.txt\",\"content\":\"x\"}"}},{"id":"d","type":"function","function":{"name":"bash","arguments":"{\"command\":\"pytest a.py | tail; cat AGENTS.md\"}"}},{"id":"e","type":"function","function":{"name":"write","arguments":"{\"path\":\"/etc/x\",\"content\":\"x\"}"}}]}
    \\{"awl":"tool","t":"2026-12-12T10:00:12.000Z","ms":1,"tool":"read","status":"ok","by":"mode"}
    \\{"role":"tool","tool_call_id":"a","content":"12345678\n[time 12s]"}
    \\{"awl":"tool","t":"2026-12-12T10:00:12.000Z","ms":1,"tool":"edit","status":"ok","by":"mode"}
    \\{"role":"tool","tool_call_id":"b","content":"edited a.py"}
    \\{"awl":"tool","t":"2026-12-12T10:00:13.000Z","ms":1,"tool":"write","status":"ok","by":"mode"}
    \\{"role":"tool","tool_call_id":"c","content":"wrote 1 bytes"}
    \\{"awl":"tool","t":"2026-12-12T10:00:14.000Z","ms":2000,"tool":"bash","status":"ok","exit":0,"by":"mode","tree_before":"cccc","tree_after":"cccc"}
    \\{"role":"tool","tool_call_id":"d","content":"1 passed"}
    \\{"awl":"tool","t":"2026-12-12T10:00:16.000Z","ms":0,"tool":"write","status":"refused","by":"sandbox"}
    \\{"role":"tool","tool_call_id":"e","content":"not written: outside"}
    \\{"awl":"request","t":"2026-12-12T10:00:17.000Z","ms":500,"ttft_ms":100,"model":"m1","in":3000,"out":5,"cached":2000}
    \\{"role":"assistant","content":"Done."}
    \\{"awl":"end","t":"2026-12-12T10:00:17.500Z","outcome":"done","ms":17500}
;

fn expectView(text: []const u8, what: View, json: bool, want: []const u8) !void {
    var z = log.Zone{};
    var o = Buf.init(1 << 20);
    defer o.free();
    render(&o, text, what, .{ .zone = &z }, json);
    try tst.expectEqualStrings(want, o.items());
}

test "review: the evidence by the files' trees, what was given, what came again, where tokens and time went" {
    try expectView(fixture, .review, false,
        \\1 prompt, 9 tool calls, 3 model requests
        \\changed with write or edit, and what ran after that (not proof of a check)
        \\  same files: the folder was as at the end when it ran (ignored files aside)
        \\  b.txt · 1 change · then 1 command: 1 ok
        \\    none names it; the last: #8 ok*, same files: pytest a.py | tail; cat AGENTS…
        \\  a.py · 2 changes · then 1 command: 1 ok
        \\    last to name it: #8 ok*, same files: pytest a.py | tail; cat AGENTS.md
        \\  0 of 3 commands changed files (by git trees, which leave ignored files out)
        \\instructions the model was given
        \\  sent        305  awl's built-in prompt
        \\  sent       2.0k  /p/AG}EN"TS.md
        \\  left out  19.4k  /p/api/AGENTS.md (over the 24 KB limit for all of them)
        \\  sent        300  /p/.agents/skills (2 skills, 1 listed)
        \\  1 call of the model names such a file, the first #8: pytest a.py | tail; cat …
        \\repeated or lost
        \\  1x read again, unchanged · 1ms · ~2 tokens · most: a.py
        \\  1x failed again the same way · 1.5s · ~14 tokens · most: pytest a.py
        \\  1x waited for your answer · 3.0s
        \\  1x a call did not run (refused, declined, invalid, cut off)
        \\where the tokens and the time went
        \\  tokens 6.0k in, 3.8k of them cached · 25 out · about 41 were tool outputs sent again
        \\  ~17 by #2: ~17 sent again in 1 request: bash pytest a.py
        \\  ~17 by #4: ~17 sent again in 1 request: bash pytest a.py
        \\  model 2.5s · tools 8.5s, 3.0s of it waiting for you · other 6.4s
        \\  2.0s  #2 exit 1  bash pytest a.py
        \\  2.0s  #8 ok*  bash pytest a.py | tail; cat AGENTS.md
        \\* the exit code of its last part: a pipe, or several commands
        \\
    );
}

test "the lists: calls, thoughts, files, instructions" {
    try expectView(fixture, .calls, false,
        \\time         #   took tool   result    what
        \\10:00:02     1    1ms read   ok        /p/a.py
        \\10:00:02     2   2.0s bash   exit 1    pytest a.py
        \\10:00:08     3    1ms edit   ok        a.py
        \\10:00:09     4   1.5s bash   exit 1    pytest a.py
        \\10:00:12     5    1ms read   ok        /p/a.py
        \\10:00:12     6    1ms edit   ok        /p/a.py
        \\10:00:13     7    1ms write  ok        b.txt
        \\10:00:14     8   2.0s bash   ok*       pytest a.py | tail; cat AGENTS.md
        \\10:00:16     9    0ms write  refused   /etc/x
        \\* the exit code of its last part: a pipe, or several commands
        \\
    );
    try expectView(fixture, .thoughts, false,
        \\time         #  tokens  thought
        \\10:00:01     1       7  look at the file
        \\
    );
    try expectView(fixture, .files, false,
        \\changes  first     last         #  file
        \\      2  10:00:08  10:00:12     6  a.py
        \\      1  10:00:13  10:00:13     7  b.txt
        \\0 of 3 commands changed files (by git trees, which leave ignored files out)
        \\
    );
    try expectView(fixture, .instructions, false,
        \\  given       bytes  to the model with every request
        \\  sent        305  awl's built-in prompt
        \\  sent       2.0k  /p/AG}EN"TS.md
        \\  left out  19.4k  /p/api/AGENTS.md (over the 24 KB limit for all of them)
        \\  sent        300  /p/.agents/skills (2 skills, 1 listed)
        \\                     tdd ship
        \\reads and commands of the model that name such a file
        \\10:00:14     8   2.0s bash   ok*       pytest a.py | tail; cat AGENTS.md
        \\* the exit code of its last part: a pipe, or several commands
        \\
    );
}

test "a session from before the records: what is not known is said" {
    const old =
        \\{"awl":"0.1.0","model":"m","cwd":"/p"}
        \\{"role":"user","content":"go"}
        \\{"role":"assistant","content":"","reasoning_content":"abcdefgh","tool_calls":[{"id":"a","type":"function","function":{"name":"write","arguments":"{\"path\":\"a\",\"content\":\"x\"}"}},{"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make\"}"}},{"id":"c","type":"function","function":{"name":"write","arguments":"{\"path\":\"b\",\"content\":\"x\"}"}}]}
        \\{"role":"tool","tool_call_id":"a","content":"wrote 1 bytes to a"}
        \\{"role":"tool","tool_call_id":"b","content":"fine"}
        \\{"role":"tool","tool_call_id":"c","content":"wrote 1 bytes to b"}
    ;
    try expectView(old, .review, false,
        \\1 prompt, 3 tool calls, 0 model requests
        \\changed with write or edit, and what ran after that (not proof of a check)
        \\  by the order of events: the state of the files was not recorded
        \\  b · 1 change · no command ran after the last one
        \\  a · 1 change · then 1 command: 1 other
        \\    none names it; the last: #2 ?: make
        \\  1 command ran: which files a command changed is not recorded
        \\instructions the model was given
        \\  not recorded: this session is from before awl kept it
        \\repeated or lost
        \\  nothing of the kind recorded
        \\where the tokens and the time went
        \\  not recorded: this session is from before awl kept it
        \\
    );
    try expectView(old, .thoughts, false,
        \\time         #  tokens  thought
        \\--:--:--     1      ~2  abcdefgh
        \\
    );
    try expectView(old, .calls, true,
        \\{"type":"call","n":1,"t":null,"ms":null,"tool":"write","status":"ok","what":"a"}
        \\{"type":"call","n":2,"t":null,"ms":null,"tool":"bash","status":null,"what":"make"}
        \\{"type":"call","n":3,"t":null,"ms":null,"tool":"write","status":"ok","what":"b"}
        \\
    );
}

test "repeats: counts over sessions, a suggestion only where they speak for one" {
    var mem: [2 << 20]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    var r = Repeats{ .a = fba.allocator() };
    r.add(fixture, false);
    r.add(fixture, false);
    var z = log.Zone{};
    var o = Buf.init(1 << 16);
    defer o.free();
    r.print(&o, .{ .zone = &z }, false);
    try tst.expectEqualStrings(
        \\2 sessions, 16 tool calls
        \\programs and modules that were missing
        \\  4x in 2 sessions      rg
        \\  Suggestion: add it to the project's setup: rg
        \\commands that failed more than once
        \\  4 of 4 in 2 sessions      pytest a.py
        \\  Suggestion: if it is a check, run it in a hook or CI: pytest a.py
        \\files read more than once
        \\  4x, ~8 tokens in 2 sessions         a.py
        \\slowest commands
        \\  2.0s, ran 4x in 2 sessions        pytest a.py
        \\  2.0s, ran 2x in 2 sessions        pytest a.py | tail; cat AGENTS.md
        \\
    , o.items());
}
