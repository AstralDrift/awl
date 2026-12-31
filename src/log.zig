//! `awl log`: what the agent did, read back from the session files.
//!   awl log                 the sessions of every project, newest first
//!   awl log SESSION         one session as a timeline
//!   awl log --approvals     approvals across sessions, candidates, -p refusals
//! `Reader` turns a session file's lines into events (a prompt, a reply, a tool call with its
//! result, an approval, …), each with the record that says when and how it went (session.zig,
//! "records"); `Stats` adds them up; `row`, `timeline` and `jsonEvent` print them. A session
//! written before records existed reads the same way, with no times. The TUI can show a
//! session from the same Reader and Stats.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const session = @import("session.zig");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const Str = @import("jint.zig").Str;
const redact = @import("redact.zig");
const review = @import("review.zig");
const fmtTokens = @import("agent.zig").fmtTokens;

const usage =
    \\usage: awl log [DAY] [--since DAY] [--here] [-g TEXT] [-n N] [--json]
    \\       awl log SESSION [--full] [--json]
    \\       awl log SESSION --calls | --thoughts | --files | --instructions | --review [--full] [--json]
    \\       awl log --approvals [DIR] [--json]
    \\Without SESSION: the sessions of every project, newest first (the newest 30 when nothing narrows it).
    \\  DAY          today, yesterday or YYYY-MM-DD (your time zone): sessions started that day
    \\  --since DAY  sessions started that day or later
    \\  --here       sessions started in this folder
    \\  -g TEXT      sessions where a prompt, reply, thought, tool call or its output contains TEXT
    \\               (letter case ignored), with the lines that matched
    \\  -n N         at most N sessions (0: all)
    \\With SESSION (a number from the list, the start of a session's name, or a file): its timeline.
    \\  --full       whole thoughts, arguments and outputs (the default folds long ones)
    \\  --json       one JSON object per line instead of text: per session, or per event
    \\Of a SESSION, one row each:
    \\  --calls         tool calls: when, how long, how each ended
    \\  --thoughts      the model's thinking, its first words (--full: all of it)
    \\  --files         paths that write and edit wrote
    \\  --instructions  AGENTS.md, skills and prompt files: sent, or left out and why
    \\  --review        a page: what the session file records of it, in order
    \\Across sessions (--here, a DAY, --since, -g and -n narrow them; DIR: a folder of .jsonl files):
    \\  --approvals  groups, candidate prefixes, and -p refusals
    \\Times are local (TZ, else /etc/localtime). Colors only on a terminal, never with NO_COLOR.
    \\
;

// ---- one line of a session file ----

/// A record line: the flat JSON object awl wrote, {"awl":"kind","t":"…","key":value,…}. Read by
/// walking it (no parser: the binary stays small), a string's escapes decoded on demand.
pub const Rec = struct {
    raw: []const u8 = "",
    mem: ?*std.heap.FixedBufferAllocator = null,
    clean: bool = false, // for text: a control character in a string (a line break in a model's name) reads as a space

    /// The value of `key` as written: a string's body (still escaped) or a bare number / true.
    pub fn val(r: Rec, key: []const u8) ?[]const u8 {
        const j = r.raw;
        var i: usize = 1;
        while (i < j.len and j[i] == '"') {
            const k1 = std.mem.indexOfScalarPos(u8, j, i + 1, '"') orelse return null;
            const k = j[i + 1 .. k1];
            i = k1 + 1;
            if (i >= j.len or j[i] != ':') return null;
            i += 1;
            const v0 = i;
            const quoted = i < j.len and j[i] == '"';
            if (quoted) {
                i += 1;
                while (i < j.len and j[i] != '"') : (i += 1) {
                    if (j[i] == '\\') i += 1;
                }
                if (i >= j.len) return null; // torn
                i += 1;
            } else if (i < j.len and j[i] == '[') {
                i = listEnd(j, i) orelse return null;
            } else while (i < j.len and j[i] != ',' and j[i] != '}') i += 1;
            if (std.mem.eql(u8, k, key)) return if (quoted) j[v0 + 1 .. i - 1] else j[v0..i];
            if (i < j.len and j[i] == ',') i += 1 else return null;
        }
        return null;
    }
    fn listEnd(j: []const u8, from: usize) ?usize {
        var depth: usize = 0;
        var quoted = false;
        var i = from;
        while (i < j.len) : (i += 1) switch (j[i]) {
            '\\' => i += 1,
            '"' => quoted = !quoted,
            '[' => depth += @intFromBool(!quoted),
            ']' => if (!quoted) {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            else => {},
        };
        return null;
    }
    pub fn has(r: Rec, key: []const u8) bool {
        return r.val(key) != null;
    }
    pub fn opt(r: Rec, key: []const u8) ?[]const u8 {
        const v = r.val(key) orelse return null;
        if (std.mem.indexOfScalar(u8, v, '\\') == null) return v;
        const m = r.mem orelse return v;
        const buf = m.allocator().alloc(u8, v.len) catch return v;
        const out = @import("agents.zig").unquote(v, buf);
        if (r.clean) for (buf[0..out.len]) |*c| if (c.* < 0x20 or c.* == 0x7f) {
            c.* = ' ';
        };
        return out;
    }
    pub fn str(r: Rec, key: []const u8) []const u8 {
        return r.opt(key) orelse "";
    }
    pub fn num(r: Rec, key: []const u8) ?u64 {
        return @min(std.fmt.parseInt(u64, r.val(key) orelse return null, 10) catch return null, 1 << 40);
    }
    pub fn flag(r: Rec, key: []const u8) bool {
        return std.mem.eql(u8, r.val(key) orelse "", "true");
    }
};

fn sv(o: ?Str) []const u8 {
    return if (o) |x| x.v else "";
}

pub const Kind = enum { session, start, prompt, reply, tool, request, approval, mode, network, model, effort, context, job, undo, shell, end };

/// One thing that happened. `rec` is its record (empty when the file has none: written before
/// records, or the record was lost); `t` its time in ms (UTC).
pub const Event = struct {
    kind: Kind,
    t: ?i64 = null,
    rec: Rec = .{},
    text: []const u8 = "", // prompt: its text. reply: the model's text. tool: the result
    reasoning: []const u8 = "",
    calls: []const Call = &.{}, // reply: the calls it made
    name: []const u8 = "", // tool: its name and arguments (JSON, as the model wrote them)
    args: []const u8 = "",
    status: []const u8 = "", // tool: recorded, else read off the result where that is certain, else ""
    exit: ?u32 = null,
    stray: enum { no, guessed, alone } = .no,
    copied: bool = false,
};
pub const Call = struct { name: []const u8, args: []const u8, id: []const u8 = "" };

/// Session text to events. Slices live as long as the text and the reader.
pub const Reader = struct {
    it: std.mem.SplitIterator(u8, .scalar),
    region: Buf,
    fba: std.heap.FixedBufferAllocator,
    pending: Rec = .{}, // a prompt, request or tool record waiting for its message
    redo: ?[]const u8 = null,
    calls: []Call = &.{},
    next_call: usize = 0,
    first: bool = true,
    line: u64 = 0,
    copies: u64 = 0,
    torn: usize = 0,
    first_rec: Rec = .{},
    last_rec: Rec = .{},
    clean: bool = false, // the caller prints text, not JSON: names come back on one line (see Rec.clean)

    /// The reader must stay where it is afterwards: records point back at its allocator.
    pub fn init(r: *Reader, text: []const u8) void {
        r.* = .{ .it = std.mem.splitScalar(u8, text, '\n'), .region = Buf.init(1 << 30), .fba = undefined };
        _ = r.region.extend(0);
        r.fba = std.heap.FixedBufferAllocator.init(r.region.base.?[0..r.region.cap]);
    }
    pub fn deinit(r: *Reader) void {
        r.region.free();
    }

    pub fn next(r: *Reader) ?Event {
        var e = r.read() orelse return null;
        e.copied = r.line - @intFromBool(r.redo != null) <= r.copies;
        return e;
    }

    fn read(r: *Reader) ?Event {
        const eq = std.mem.eql;
        while (true) {
            const line = r.redo orelse r.it.next() orelse return r.unanswered() orelse r.takeAlone();
            r.line += @intFromBool(r.redo == null);
            r.redo = null;
            const was_first = r.first;
            r.first = false;
            if (line.len < 2 or line[0] != '{' or line[line.len - 1] != '}') { // torn by a crash
                r.torn += @intFromBool(line.len > 0);
                continue;
            }
            if (std.mem.startsWith(u8, line, "{\"awl\":")) {
                if (!(std.json.validate(r.fba.allocator(), line) catch false)) {
                    r.torn += 1;
                    continue;
                }
                const l = Rec{ .raw = line, .mem = &r.fba, .clean = r.clean };
                const k = l.str("awl");
                if (!l.has("t")) { // the meta line
                    if (was_first) r.copies = l.num("fork_lines") orelse 0;
                    if (was_first or l.has("cwd")) return .{ .kind = .session, .rec = l };
                    r.torn += 1;
                    continue;
                }
                if (r.first_rec.raw.len == 0) r.first_rec = l;
                r.last_rec = l;
                const kind = std.meta.stringToEnum(session.Record, k);
                const is_request = kind == .request;
                // an AWL_PLAN step's record: it follows its call's result, whose text holds the step's output,
                // so it is an event of its own (counted in the totals; the timeline shows it in that result)
                if (kind == .tool and l.has("then")) {
                    var e = Event{ .kind = .tool, .t = parseStamp(l.str("t")), .rec = l, .name = "bash", .status = l.str("status") };
                    if (l.num("exit")) |x| e.exit = @intCast(@min(x, std.math.maxInt(u32)));
                    return e;
                }
                // a new process, prompt, request or the run's end: calls still waiting never got a result
                if (is_request and isQuestion(l)) return .{ .kind = .request, .t = parseStamp(l.str("t")), .rec = l };
                const lone = kind == .tool and eq(u8, r.pending.str("awl"), "tool");
                if (lone or is_request or kind == .start or kind == .prompt or kind == .end) if (r.unanswered()) |e| {
                    r.redo = line;
                    return e;
                };
                // a request with no reply after it (it failed, or was a summary's) stands alone
                if (kind != .approval) if (r.takeAlone()) |e| {
                    r.redo = line;
                    return e;
                };
                if (kind == .prompt or kind == .tool or (is_request and !l.has("error"))) {
                    r.pending = l;
                    continue;
                }
                const ek: Kind = switch (kind orelse continue) {
                    .prompt, .typed, .tool, .retry, .repeat, .text_call => continue,
                    inline .start, .request, .approval, .mode, .network, .model, .effort, .context, .job, .undo, .shell, .end => |x| @field(Kind, @tagName(x)),
                };
                return .{ .kind = ek, .t = parseStamp(l.str("t")), .rec = l };
            }
            const l = std.json.parseFromSliceLeaky(session.Json, r.fba.allocator(), line, .{ .ignore_unknown_fields = true }) catch {
                r.torn += 1;
                continue;
            };
            const role = l.role.v;
            const want: []const u8 = if (eq(u8, role, "user")) "prompt" else if (eq(u8, role, "assistant")) "request" else if (eq(u8, role, "tool")) "tool" else continue;
            if (want[0] != 't') if (r.unanswered()) |e| {
                r.redo = line;
                return e;
            };
            const at = if (want[0] == 't') r.answers(sv(l.tool_call_id)) else null;
            if (want[0] == 't' and eq(u8, r.pending.str("awl"), "tool")) if (if (r.pending.opt("id")) |id| !eq(u8, id, sv(l.tool_call_id)) else if (at) |i| !isOf(r.pending, r.calls[i]) else false) {
                r.redo = line;
                return r.unanswered();
            };
            if (at) |i| if (i > r.next_call) {
                const own = r.pending;
                r.pending = .{};
                const e = r.unanswered();
                r.pending = own;
                r.redo = line;
                return e;
            };
            var e = Event{ .kind = .prompt, .text = if (l.content) |c| c.v else "" };
            if (eq(u8, r.pending.str("awl"), want)) {
                e.rec = r.pending;
                e.t = parseStamp(e.rec.str("t"));
            } else if (r.takeAlone()) |req| {
                r.redo = line;
                return req;
            }
            r.pending = .{};
            if (want[0] == 'r') {
                e.kind = .reply;
                e.reasoning = sv(l.reasoning_content);
                const tc = l.tool_calls orelse &.{};
                r.calls = r.fba.allocator().alloc(Call, tc.len) catch &.{};
                for (r.calls, 0..) |*c, i| c.* = .{ .name = r.oneLine(tc[i].function.name.v), .args = tc[i].function.arguments.v, .id = tc[i].id.v };
                r.next_call = 0;
                e.calls = r.calls;
            } else if (want[0] == 't') {
                e.kind = .tool;
                if (at != null) {
                    e.name = r.calls[r.next_call].name;
                    e.args = r.calls[r.next_call].args;
                    r.next_call += 1;
                }
                if (e.rec.opt("tool")) |n| e.name = n;
                if (e.rec.opt("status")) |st| {
                    e.status = st;
                    if (e.rec.num("exit")) |x| e.exit = @intCast(@min(x, std.math.maxInt(u32)));
                } else statusFromText(&e);
            }
            return e;
        }
    }

    fn answers(r: *const Reader, id: []const u8) ?usize {
        if (r.next_call >= r.calls.len) return null;
        for (r.calls[r.next_call..], r.next_call..) |c, i| if (std.mem.eql(u8, c.id, id)) return i;
        return if (id.len == 0 or r.calls[r.next_call].id.len == 0) r.next_call else null;
    }

    /// A tool's name as the model wrote it, on one line when the caller prints text.
    fn oneLine(r: *Reader, name: []const u8) []const u8 {
        if (!r.clean) return name;
        const out = r.fba.allocator().dupe(u8, name) catch return "";
        for (out) |*c| if (c.* < 0x20 or c.* == 0x7f) {
            c.* = ' ';
        };
        return out;
    }

    /// The next call of the last reply that has no result in the file: awl was stopped (killed, its
    /// terminal closed, the disk full) while the call ran or waited, or is still running it. Its
    /// record, when that much was written, says how it went; else its status is "unfinished".
    fn unanswered(r: *Reader) ?Event {
        const rec: Rec = if (std.mem.eql(u8, r.pending.str("awl"), "tool")) r.pending else .{};
        const open = r.next_call < r.calls.len;
        if (!open and rec.raw.len == 0) return null;
        const id = rec.opt("id");
        const near = if (!open) null else if (id) |x| r.answers(x) else r.next_call;
        const at = if (near) |i| (if (id != null or isOf(rec, r.calls[i])) near else null) else null;
        const mine = rec.raw.len > 0 and (at == null or at.? == r.next_call);
        var e = Event{ .kind = .tool, .status = "unfinished" };
        if (open and (at != null or !mine)) {
            e.name = r.calls[r.next_call].name;
            e.args = r.calls[r.next_call].args;
            r.next_call += 1;
        }
        if (!mine) return e;
        r.pending = .{};
        e.rec = rec;
        e.stray = if (at == null) .alone else if (id == null) .guessed else .no;
        e.t = parseStamp(rec.str("t"));
        if (rec.opt("status")) |z| e.status = z;
        if (e.name.len == 0) e.name = rec.str("tool");
        if (rec.num("exit")) |x| e.exit = @intCast(@min(x, std.math.maxInt(u32)));
        return e;
    }

    fn isOf(rec: Rec, c: Call) bool {
        const tool = rec.opt("tool") orelse return true;
        return std.mem.eql(u8, tool, c.name[0..@min(c.name.len, 64)]);
    }

    fn takeAlone(r: *Reader) ?Event {
        const p = r.pending;
        r.pending = .{};
        const kind: Kind = if (std.mem.eql(u8, p.str("awl"), "request")) .request else if (std.mem.eql(u8, p.str("awl"), "prompt")) .prompt else return null;
        return .{ .kind = kind, .t = parseStamp(p.str("t")), .rec = p, .stray = .alone };
    }
};

/// A tool result with no record (a session from before records): how it ended, where the result's
/// own wording settles it (the stable openings and endings in docs/embedding.md). "" otherwise.
fn statusFromText(e: *Event) void {
    const t = e.text;
    const sw = std.mem.startsWith;
    const bash = std.mem.eql(u8, e.name, "bash");
    e.status = if (sw(u8, t, "not run: ") or sw(u8, t, "not read: ") or sw(u8, t, "not written: ") or sw(u8, t, "Plan mode: ") or sw(u8, t, "not asked: ") or sw(u8, t, "too many background jobs")) "refused" else if (sw(u8, t, "The user declined") or sw(u8, t, "The user did not approve the plan")) "declined" else if (sw(u8, t, "invalid arguments for ")) "invalid" else if (sw(u8, t, "unknown tool: ")) "unknown" else if (sw(u8, t, "[not run: ")) "cut" else if (sw(u8, t, "[skipped: ")) "skipped" else if (std.mem.indexOf(u8, t, "[interrupted by user]") != null) "interrupted" else if (bash and (std.mem.indexOf(u8, t, "\n[timed out after ") != null or std.mem.indexOf(u8, t, "\n[still running after ") != null)) "timeout" else if (bash and sw(u8, t, "started background job ")) "background" else if (sw(u8, t, "wrote ") or sw(u8, t, "edited ") or sw(u8, t, "replaced ")) "ok" else "";
    if (bash and e.status.len == 0) if (std.mem.lastIndexOf(u8, t, "\n[exit ")) |i| {
        const rest = t[i + 7 ..];
        const end = std.mem.indexOfScalar(u8, rest, ']') orelse return;
        e.exit = std.fmt.parseInt(u32, rest[0..end], 10) catch return;
        e.status = "failed";
    };
}

// ---- totals ----

var files_b: [512][]const u8 = undefined; // one Stats at a time uses it

pub const Stats = struct {
    start: ?i64 = null, // first and last recorded time
    last: ?i64 = null,
    worked_ms: u64 = 0, // the runs' own durations
    model_ms: u64 = 0, // where they went: model requests, the waits for their first tokens among it,
    first_ms: u64 = 0,
    first_missing: usize = 0, // replies with no ttft_ms (recorded before it; null: no token came): first_ms is not known
    first_hidden: bool = false, // a reply's reasoning was not streamed: first_ms is to the first visible token
    tool_ms: u64 = 0, // tool calls (one at a time), the waits for the user's approval among it
    asked_ms: u64 = 0,
    retry_ms: u64 = 0, // from a failed request's end to the next request: awl's backoff
    retry_from: ?i64 = null, // the end of a failed request when the next event is the retry
    compact_ms: u64 = 0, // /compact's summary requests between runs, their retry waits among it: in no run's duration
    run_in: u64 = 0, // tokens of the run in progress; at its end record, of the run that just ended
    run_out: u64 = 0,
    run_open: bool = false,
    prompts: usize = 0,
    requests: usize = 0,
    in: u64 = 0,
    out: u64 = 0,
    cached: u64 = 0,
    estimated: bool = false,
    tools: usize = 0,
    commands: usize = 0, // bash calls that started
    failed: usize = 0,
    timed_out: usize = 0,
    interrupted: usize = 0,
    refused: usize = 0,
    declined: usize = 0,
    unfinished: usize = 0, // calls with no result
    no_end: usize = 0, // runs with no end record: awl was stopped mid-run (or the last one is still going)
    was_open: bool = false, // this start record came while a run was open: the process before was stopped
    yes: usize = 0,
    no: usize = 0,
    net_yes: usize = 0,
    by_safe: usize = 0,
    resets: usize = 0,
    undone: usize = 0,
    files: *[512][]const u8 = &files_b, // paths write/edit changed, each once
    n_files: usize = 0,
    more_files: usize = 0,
    model: []const u8 = "",
    cwd: []const u8 = "",
    ui: []const u8 = "",
    first_prompt: []const u8 = "",
    fork: []const u8 = "",
    with_copied: bool = false,

    fn openRun(st: *Stats) void {
        st.run_open = true;
        st.run_in = 0;
        st.run_out = 0;
    }

    pub fn add(st: *Stats, e: *const Event, a: std.mem.Allocator) void {
        const eq = std.mem.eql;
        const retry_from = st.retry_from;
        st.retry_from = null;
        if (e.copied and !st.with_copied and e.kind != .session) {
            if (e.kind == .prompt and st.first_prompt.len == 0 and !byAwl(e)) st.first_prompt = afterNotes(e);
            return;
        }
        if (e.t) |t| {
            if (st.start == null) st.start = t;
            st.last = t + @as(i64, @intCast(if (e.kind == .end) 0 else e.rec.num("ms") orelse 0)); // an end record is stamped at the end
        }
        switch (e.kind) {
            .session => {
                st.cwd = e.rec.str("cwd");
                st.model = e.rec.str("model");
                const from = e.rec.str("fork");
                st.fork = std.mem.cutSuffix(u8, from, ".jsonl") orelse from;
            },
            .start => {
                st.was_open = st.run_open;
                if (st.run_open) st.no_end += 1;
                st.run_open = false;
                if (st.ui.len == 0) st.ui = e.rec.str("ui");
                if (e.rec.opt("model")) |m| st.model = m;
            },
            .prompt => {
                if (byAwl(e)) return;
                if (e.rec.raw.len > 0 and !st.run_open) st.openRun();
                st.prompts += 1;
                if (st.first_prompt.len == 0) st.first_prompt = afterNotes(e);
            },
            .reply, .request => {
                if (e.rec.raw.len == 0) return;
                st.requests += 1;
                st.in += e.rec.num("in") orelse 0;
                st.out += e.rec.num("out") orelse 0;
                st.cached += e.rec.num("cached") orelse 0;
                if (isQuestion(e.rec)) {
                    st.run_in += e.rec.num("in") orelse 0;
                    st.run_out += e.rec.num("out") orelse 0;
                    if (e.rec.flag("estimated")) st.estimated = true;
                    return;
                }
                const ms = e.rec.num("ms") orelse 0;
                const outside = !st.run_open and eq(u8, e.rec.str("purpose"), "summary"); // /compact typed between runs
                if (outside) st.compact_ms += ms else {
                    if (!st.run_open) st.openRun();
                    st.run_in += e.rec.num("in") orelse 0;
                    st.run_out += e.rec.num("out") orelse 0;
                    st.model_ms += ms;
                    if (e.rec.num("ttft_ms")) |f| st.first_ms += f else if (!e.rec.has("ttft_ms") and e.rec.opt("error") == null) st.first_missing += 1;
                    if (e.rec.flag("reasoning_hidden")) st.first_hidden = true;
                }
                if (e.t) |t| {
                    if (retry_from) |from| {
                        const gap: u64 = @intCast(@max(0, t - from));
                        if (outside) st.compact_ms += gap else st.retry_ms += gap;
                    }
                    if (e.rec.opt("error") != null) st.retry_from = t + @as(i64, @intCast(ms));
                }
                if (e.rec.flag("estimated")) st.estimated = true;
                if (e.rec.opt("model")) |m| st.model = m;
            },
            .tool => {
                st.tools += 1;
                st.tool_ms += e.rec.num("ms") orelse 0;
                const z = e.status;
                if (eq(u8, e.rec.str("by"), "safe")) st.by_safe += 1;
                if (eq(u8, z, "unfinished")) st.unfinished += 1;
                if (eq(u8, z, "refused")) st.refused += 1;
                if (eq(u8, z, "declined")) st.declined += 1;
                if (eq(u8, e.name, "bash") and didRun(z) and !eq(u8, z, "unfinished")) {
                    st.commands += 1;
                    if (eq(u8, z, "failed")) st.failed += 1;
                    if (eq(u8, z, "timeout")) st.timed_out += 1;
                    if (eq(u8, z, "interrupted")) st.interrupted += 1;
                }
                if (changes(e.name) and eq(u8, z, "ok")) {
                    const p = arg(e.args, "path", a) orelse return;
                    for (st.files[0..st.n_files]) |f| if (eq(u8, f, p)) return;
                    if (st.n_files < st.files.len) {
                        st.files[st.n_files] = p;
                        st.n_files += 1;
                    } else st.more_files += 1;
                }
            },
            .approval => {
                st.asked_ms += e.rec.num("ms") orelse 0;
                if (eq(u8, e.rec.str("for"), "question")) return;
                const ans = e.rec.str("answer");
                if (eq(u8, ans, "no")) st.no += 1 else if (!eq(u8, ans, "stop")) {
                    st.yes += 1;
                    if (eq(u8, e.rec.str("for"), "network")) st.net_yes += 1;
                }
            },
            .context => {
                if (!eq(u8, e.rec.str("action"), "elide")) st.resets += 1;
            },
            .end => {
                st.worked_ms += e.rec.num("ms") orelse 0;
                st.run_open = false;
            },
            .job => if (!e.rec.flag("agent")) {
                const code = e.rec.num("exit") orelse 0;
                if (code != 0 and !bySignal(code)) st.failed += 1;
            },
            .undo => st.undone += 1,
            .shell, .mode, .network, .effort => {},
            .model => {
                if (e.rec.opt("to")) |m| st.model = m;
            },
        }
    }
};

fn isQuestion(r: Rec) bool {
    return std.mem.eql(u8, r.str("purpose"), "ask");
}

fn didRun(status: []const u8) bool {
    for ([_][]const u8{ "refused", "declined", "invalid", "unknown", "skipped", "cut" }) |z| if (std.mem.eql(u8, z, status)) return false;
    return true;
}

pub fn changes(tool: []const u8) bool {
    return std.mem.eql(u8, tool, "write") or std.mem.eql(u8, tool, "edit");
}

fn bySignal(exit: u64) bool {
    return switch (exit) {
        128 + 1, 128 + 2, 128 + 9, 128 + 15 => true,
        else => false,
    };
}

/// String argument `key` of a tool call's arguments (the model's JSON text); null if it has none.
fn arg(args: []const u8, key: []const u8, a: std.mem.Allocator) ?[]const u8 {
    const buf = a.alloc(u8, args.len) catch return null;
    const v = @import("tools.zig").argOf(args, key, buf);
    return if (v.len > 0) v else null;
}

fn byAwl(e: *const Event) bool {
    return if (e.rec.opt("by")) |by| std.mem.eql(u8, by, "awl") else awlNote(e.text);
}

/// A user message awl wrote itself, in a session without records to say so.
fn awlNote(t: []const u8) bool {
    for ([_][]const u8{ "[awl: ", "[Your last reply hit", "[Earlier work, summarized", "[Context reset:" }) |p| if (std.mem.startsWith(u8, t, p)) return true;
    return false;
}

/// A prompt without the [note] awl put before it (/undo, /mode, !cmd).
pub fn afterNotes(e: *const Event) []const u8 {
    const t = e.text;
    if (e.rec.num("note_lines")) |n| {
        var at: usize = 0;
        for (0..@min(n, t.len)) |_| at = (std.mem.indexOfScalarPos(u8, t, at, '\n') orelse return t) + 1;
        return t[at..];
    }
    if (std.mem.indexOf(u8, t, "[background agent ") != null) return t;
    for ([_][]const u8{ "[The user ", "[Mode is now ", "[Plan mode is on: ", "[background job " }) |p| if (std.mem.startsWith(u8, t, p)) {
        const k = std.mem.indexOf(u8, t, "]\n\n") orelse return t;
        return if (std.mem.indexOfPos(u8, t, k + 1, "]\n\n") == null) t[k + 3 ..] else t;
    };
    return t;
}

// ---- time ----

/// "2026-12-12T18:03:11.482Z" to ms since 1970; null if it is not that.
pub fn parseStamp(t: []const u8) ?i64 {
    if (t.len < 19 or t[4] != '-' or t[10] != 'T') return null;
    const n = struct {
        fn n(x: []const u8) ?i64 {
            return std.fmt.parseInt(i64, x, 10) catch null;
        }
    }.n;
    const secs = (daysFromCivil(n(t[0..4]) orelse return null, n(t[5..7]) orelse return null, n(t[8..10]) orelse return null)) * 86400 +
        (n(t[11..13]) orelse return null) * 3600 + (n(t[14..16]) orelse return null) * 60 + (n(t[17..19]) orelse return null);
    const ms = if (t.len >= 23 and t[19] == '.') n(t[20..23]) orelse 0 else 0;
    if (secs < 0 or secs > 253402300799 or ms < 0) return null; // 1970 to 9999: what the printing code takes
    return secs * 1000 + ms;
}

/// A session file name's start, "20261022-152614-…" (UTC), in ms.
fn nameTime(f: []const u8) ?i64 {
    if (f.len < 15 or f[8] != '-') return null;
    var b: [24]u8 = undefined;
    return parseStamp(std.fmt.bufPrint(&b, "{s}-{s}-{s}T{s}:{s}:{s}", .{ f[0..4], f[4..6], f[6..8], f[9..11], f[11..13], f[13..15] }) catch return null);
}

/// Days from 1970-01-01 to y-m-d (Howard Hinnant's days_from_civil).
fn daysFromCivil(y0: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * @mod(m + 9, 12) + 2, 5) + d - 1;
    return era * 146097 + yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy - 719468;
}

const Civil = struct { y: i64, mo: i64, d: i64, h: i64, mi: i64, sec: i64 };
fn civil(secs: i64) Civil {
    const days = @divFloor(secs, 86400);
    const rem = @mod(secs, 86400);
    // civil_from_days
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const mo = if (mp < 10) mp + 3 else mp - 9;
    return .{ .y = yoe + era * 400 + @as(i64, if (mo <= 2) 1 else 0), .mo = mo, .d = doy - @divFloor(153 * mp + 2, 5) + 1, .h = @divFloor(rem, 3600), .mi = @divFloor(@mod(rem, 3600), 60), .sec = @mod(rem, 60) };
}

/// The user's time zone: the offset from UTC at any moment. From TZ (a zone name, a file, or a
/// POSIX rule such as CET-1CEST,M3.5.0,M10.5.0/3), else /etc/localtime, else UTC. Reads the
/// zone file's 64-bit transitions and, past the last one, the rule in its footer.
var zone_file: [16384]u8 = undefined; // the zone file a Zone's slices point into (one zone per process)

pub const Zone = struct {
    trans: []const u8 = "", // big-endian i64 each
    idx: []const u8 = "",
    types: []const u8 = "", // 6 bytes each: i32 offset, isdst, abbreviation index
    rule: ?Rule = null,
    fixed: i64 = 0,

    const Rule = struct { std: i64, dst: i64, start: When = .{}, end: When = .{}, has_dst: bool = false };
    const When = struct { kind: u8 = 'M', a: i64 = 0, b: i64 = 0, c: i64 = 0, time: i64 = 7200 };

    pub fn load(z: *Zone) void {
        z.* = .{};
        var pb: [512]u8 = undefined;
        var p: []const u8 = "/etc/localtime";
        if (sys.getenv("TZ")) |tz0| {
            const tz = if (tz0.len > 0 and tz0[0] == ':') tz0[1..] else tz0;
            if (tz.len == 0) return;
            p = if (tz[0] == '/') tz else std.fmt.bufPrint(&pb, "/usr/share/zoneinfo/{s}", .{tz}) catch return;
            if (!z.file(p)) z.rule = parseRule(tz);
            return;
        }
        _ = z.file(p);
    }

    fn file(z: *Zone, p: []const u8) bool {
        const d = sys.readFile(p, &zone_file) catch return false;
        if (d.len < 44 or !std.mem.eql(u8, d[0..4], "TZif") or d[4] < '2') return false;
        const be = struct {
            fn u(b: []const u8) usize {
                return std.mem.readInt(u32, b[0..4], .big);
            }
        }.u;
        // skip the 32-bit block
        const v1 = be(d[32..]) * 5 + be(d[36..]) * 6 + be(d[40..]) + be(d[28..]) * 8 + be(d[24..]) + be(d[20..]);
        const h = 44 + v1;
        if (d.len < h + 44 or !std.mem.eql(u8, d[h..][0..4], "TZif")) return false;
        const timecnt = be(d[h + 32 ..]);
        const typecnt = be(d[h + 36 ..]);
        var at = h + 44;
        const body = timecnt * 9 + typecnt * 6 + be(d[h + 40 ..]) + be(d[h + 28 ..]) * 12 + be(d[h + 24 ..]) + be(d[h + 20 ..]);
        if (d.len < at + body or typecnt == 0) return false;
        z.trans = d[at .. at + timecnt * 8];
        at += timecnt * 8;
        z.idx = d[at .. at + timecnt];
        at += timecnt;
        z.types = d[at .. at + typecnt * 6];
        const foot = d[h + 44 + body ..];
        if (foot.len > 2 and foot[0] == '\n') z.rule = parseRule(foot[1 .. std.mem.indexOfScalarPos(u8, foot, 1, '\n') orelse foot.len]);
        return true;
    }

    fn typeOffset(z: *const Zone, i: usize) i64 {
        if (i * 6 + 4 > z.types.len) return 0;
        return std.mem.readInt(i32, z.types[i * 6 ..][0..4], .big);
    }

    /// Seconds east of UTC at `secs` (UTC).
    pub fn offset(z: *const Zone, secs: i64) i64 {
        const n = z.trans.len / 8;
        const at = struct {
            fn f(tr: []const u8, i: usize) i64 {
                return std.mem.readInt(i64, tr[i * 8 ..][0..8], .big);
            }
        }.f;
        if (n > 0 and secs < at(z.trans, n - 1)) {
            if (secs < at(z.trans, 0)) return z.typeOffset(0);
            var lo: usize = 0; // the last transition at or before secs
            var hi: usize = n - 1;
            while (hi - lo > 1) {
                const mid = (lo + hi) / 2;
                if (at(z.trans, mid) <= secs) lo = mid else hi = mid;
            }
            return z.typeOffset(z.idx[lo]);
        }
        if (z.rule) |r| return ruleOffset(r, secs);
        if (n > 0) return z.typeOffset(z.idx[n - 1]);
        return if (z.types.len > 0) z.typeOffset(0) else z.fixed;
    }

    fn ruleOffset(r: Rule, secs: i64) i64 {
        if (!r.has_dst) return r.std;
        const y = civil(secs + r.std).y;
        const start = whenSecs(r.start, y) - r.std; // in UTC
        const end = whenSecs(r.end, y) - r.dst;
        const in_dst = if (start < end) secs >= start and secs < end else !(secs >= end and secs < start);
        return if (in_dst) r.dst else r.std;
    }

    /// A rule's moment in year `y`, as local seconds since 1970.
    fn whenSecs(w: When, y: i64) i64 {
        const jan1 = daysFromCivil(y, 1, 1);
        const leap = @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
        const day = switch (w.kind) {
            'J' => jan1 + w.a - 1 + @as(i64, if (leap and w.a > 59) 1 else 0), // 1..365, Feb 29 never counted
            'n' => jan1 + w.a,
            else => blk: { // M: month a, week b (5 = last), weekday c (0 = Sunday)
                const first = daysFromCivil(y, w.a, 1);
                const wd = @mod(first + 4, 7); // 1970-01-01 was a Thursday
                var d = first + @mod(w.c - wd, 7) + (w.b - 1) * 7;
                const next = if (w.a == 12) daysFromCivil(y + 1, 1, 1) else daysFromCivil(y, w.a + 1, 1);
                while (d >= next) d -= 7;
                break :blk d;
            },
        };
        return day * 86400 + w.time;
    }

    /// "CST6CDT,M3.2.0,M11.1.0", "<+03>-3", "UTC0". Null if it is not a POSIX TZ rule.
    fn parseRule(t: []const u8) ?Rule {
        var i: usize = 0;
        if (!skipName(t, &i)) return null;
        if (i == t.len) return .{ .std = 0, .dst = 0 };
        var r = Rule{ .std = -(hms(t, &i) orelse return null), .dst = 0 };
        r.dst = r.std + 3600;
        if (i == t.len) return r;
        if (!skipName(t, &i)) return null;
        r.has_dst = true;
        if (i < t.len and t[i] != ',') r.dst = -(hms(t, &i) orelse return null);
        if (i == t.len) { // no rule given: the US one, as the C library assumes
            r.start = .{ .a = 3, .b = 2, .c = 0 };
            r.end = .{ .a = 11, .b = 1, .c = 0 };
            return r;
        }
        r.start = when(t, &i) orelse return null;
        r.end = when(t, &i) orelse return null;
        return r;
    }

    fn skipName(t: []const u8, i: *usize) bool {
        const from = i.*;
        if (i.* < t.len and t[i.*] == '<') {
            i.* = (std.mem.indexOfScalarPos(u8, t, i.*, '>') orelse return false) + 1;
            return true;
        }
        while (i.* < t.len and std.ascii.isAlphabetic(t[i.*])) i.* += 1;
        return i.* - from >= 3;
    }

    /// [+-]hh[:mm[:ss]] in seconds.
    fn hms(t: []const u8, i: *usize) ?i64 {
        var sign: i64 = 1;
        if (i.* < t.len and (t[i.*] == '-' or t[i.*] == '+')) {
            if (t[i.*] == '-') sign = -1;
            i.* += 1;
        }
        var total: i64 = 0;
        var unit: i64 = 3600;
        var any = false;
        while (unit > 0) : (unit = @divTrunc(unit, 60)) {
            const from = i.*;
            while (i.* < t.len and std.ascii.isDigit(t[i.*])) i.* += 1;
            if (i.* == from) break;
            any = true;
            const n = std.fmt.parseInt(u8, t[from..i.*], 10) catch return null;
            if (n > @as(u8, if (unit == 3600) 167 else 59)) return null;
            total += unit * n;
            if (i.* < t.len and t[i.*] == ':') i.* += 1 else break;
        }
        return if (any) sign * total else null;
    }

    fn when(t: []const u8, i: *usize) ?When {
        if (i.* >= t.len or t[i.*] != ',') return null;
        i.* += 1;
        var w = When{};
        const num = struct {
            fn f(x: []const u8, k: *usize) ?i64 {
                const from = k.*;
                while (k.* < x.len and std.ascii.isDigit(x[k.*])) k.* += 1;
                return std.fmt.parseInt(i64, x[from..k.*], 10) catch null;
            }
        }.f;
        if (i.* < t.len and t[i.*] == 'M') {
            i.* += 1;
            w.a = num(t, i) orelse return null;
            if (i.* >= t.len or t[i.*] != '.') return null;
            i.* += 1;
            w.b = num(t, i) orelse return null;
            if (i.* >= t.len or t[i.*] != '.') return null;
            i.* += 1;
            w.c = num(t, i) orelse return null;
            if (w.a < 1 or w.a > 12 or w.b < 1 or w.b > 5 or w.c > 6) return null;
        } else {
            w.kind = 'n';
            if (i.* < t.len and t[i.*] == 'J') {
                w.kind = 'J';
                i.* += 1;
            }
            w.a = num(t, i) orelse return null;
            if (w.a > 365 or (w.a == 0 and w.kind == 'J')) return null;
        }
        if (i.* < t.len and t[i.*] == '/') {
            i.* += 1;
            w.time = hms(t, i) orelse return null;
        }
        return w;
    }

    /// The UTC second at which local day y-m-d starts.
    fn dayStart(z: *const Zone, y: i64, m: i64, d: i64) i64 {
        const local = daysFromCivil(y, m, d) * 86400;
        return local - z.offset(local - z.offset(local));
    }

    /// "2026-12-12 18:03" (or with seconds) for `ms`, local.
    pub fn fmt(z: *const Zone, ms: i64, secs: bool, out: []u8) []const u8 {
        const c = civil(@divFloor(ms, 1000) + z.offset(@divFloor(ms, 1000)));
        return (if (secs) std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{ @as(u64, @intCast(c.y)), @as(u64, @intCast(c.mo)), @as(u64, @intCast(c.d)), @as(u64, @intCast(c.h)), @as(u64, @intCast(c.mi)), @as(u64, @intCast(c.sec)) }) else std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{ @as(u64, @intCast(c.y)), @as(u64, @intCast(c.mo)), @as(u64, @intCast(c.d)), @as(u64, @intCast(c.h)), @as(u64, @intCast(c.mi)) })) catch "";
    }

    /// "UTC" or "+01:00" at `ms`.
    pub fn name(z: *const Zone, ms: i64, out: []u8) []const u8 {
        const o = z.offset(@divFloor(ms, 1000));
        if (o == 0) return "UTC";
        const a: u64 = @intCast(if (o < 0) -o else o);
        return std.fmt.bufPrint(out, "{c}{d:0>2}:{d:0>2}", .{ @as(u8, if (o < 0) '-' else '+'), a / 3600, a % 3600 / 60 }) catch "";
    }
};

/// 850ms, 12.3s, 4m05s, 2h07m, 3d04h.
pub fn fmtDur(ms: u64, b: []u8) []const u8 {
    const sec = ms / 1000;
    return (if (ms < 1000) std.fmt.bufPrint(b, "{d}ms", .{ms}) else if (sec < 60) std.fmt.bufPrint(b, "{d}.{d}s", .{ sec, ms % 1000 / 100 }) else if (sec < 3600) std.fmt.bufPrint(b, "{d}m{d:0>2}s", .{ sec / 60, sec % 60 }) else if (sec < 86400) std.fmt.bufPrint(b, "{d}h{d:0>2}m", .{ sec / 3600, sec / 60 % 60 }) else std.fmt.bufPrint(b, "{d}d{d:0>2}h", .{ sec / 86400, sec / 3600 % 24 })) catch "";
}

// ---- printing ----

pub const Opts = struct { full: bool = false, color: bool = false, width: usize = 80, zone: *const Zone };

const dim = "\x1b[2m";
pub const red = "\x1b[31m";
pub const bold = "\x1b[1m";
const plain = "\x1b[0m";

pub fn paint(o: *Buf, opts: Opts, code: []const u8, text: []const u8) void {
    if (opts.color and text.len > 0) o.add(code);
    o.add(text);
    if (opts.color and text.len > 0) o.add(plain);
}

/// `text` as indented lines: all of it, or the first `keep` lines and a count of the rest.
fn block(o: *Buf, opts: Opts, text0: []const u8, keep: usize, label: []const u8) void {
    const text = std.mem.trim(u8, text0, "\r\n");
    if (text.len == 0) return;
    const total = std.mem.count(u8, text, "\n") + 1;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |line| : (n += 1) {
        if (!opts.full and n == keep and total > keep + 1) {
            if (opts.color) o.add(dim);
            o.print("    … {d} more lines (--full)", .{total - keep});
            if (opts.color) o.add(plain);
            o.byte('\n');
            return;
        }
        if (line.len == 0 and !(n == 0 and label.len > 0)) {
            o.byte('\n');
            continue;
        }
        o.add("    ");
        if (n == 0) o.add(label);
        const cut = if (opts.full) line.len else cutAt(line, 400);
        if (opts.color and label.len > 0) o.add(dim);
        o.add(line[0..cut]);
        if (cut < line.len) o.add("…");
        if (opts.color and label.len > 0) o.add(plain);
        o.byte('\n');
    }
}

/// What a session holds is whatever a model wrote and a command printed. Before it reaches the
/// reader's terminal, every control byte in `b` except a line break and a tab becomes "?", and so
/// does a C1 control character (U+0080 to U+009F: some terminals obey U+009B like ESC [). With
/// `color`, the four codes awl writes itself stay. `after_c2`: the bytes before `b` ended in 0xC2.
fn scrub(b: []u8, color: bool, after_c2: bool) void {
    if (after_c2 and b.len > 0 and b[0] >= 0x80 and b[0] < 0xA0) b[0] = '?';
    var i: usize = 0;
    while (i < b.len) : (i += 1) {
        const c = b[i];
        if (c == 0x1b and color and i + 3 < b.len and b[i + 1] == '[') {
            const n: usize = if (b[i + 2] == '3' and b[i + 3] == '1') 4 else 3; // dim, bold, plain: one digit; red: 31
            if ((n == 4 or (b[i + 2] >= '0' and b[i + 2] <= '2')) and i + n < b.len and b[i + n] == 'm') {
                i += n;
                continue;
            }
        }
        if ((c < 0x20 and c != '\n' and c != '\t') or c == 0x7f) {
            b[i] = '?';
        } else if (c == 0xC2 and i + 1 < b.len and b[i + 1] >= 0x80 and b[i + 1] < 0xA0) {
            b[i] = '?';
            b[i + 1] = '?';
        } else if (c >= 0x80) {
            const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
            if (n > 1 and i + n <= b.len and std.unicode.utf8ValidateSlice(b[i..][0..n])) {
                i += n - 1;
            } else if (c < 0xA0) b[i] = '?';
        }
    }
}

/// A command of several lines, whole: the later lines indented under the first.
fn addLines(o: *Buf, t: []const u8) void {
    for (t) |c| if (c == '\n') o.add("\n            ") else o.byte(c);
}

/// At most `max` bytes of `t`, whole UTF-8 characters.
fn cutAt(t: []const u8, max: usize) usize {
    if (t.len <= max) return t.len;
    var n = max;
    while (n > 0 and t[n] & 0xC0 == 0x80) n -= 1;
    return n;
}

fn oneLine(o: *Buf, t: []const u8, max: usize) void {
    const cut = cutAt(t, max);
    for (t[0..cut]) |c| o.byte(if (c < 0x20 or c == 0x7f) ' ' else c);
    if (cut < t.len) o.add("…");
}

pub fn clock(o: *Buf, opts: Opts, t: ?i64, day: *i64) void {
    const ms = t orelse {
        paint(o, opts, dim, "--:--:--");
        o.add("  ");
        return;
    };
    const local = @divFloor(ms, 1000) + opts.zone.offset(@divFloor(ms, 1000));
    const c = civil(local);
    const d = @divFloor(local, 86400);
    if (d != day.*) {
        if (day.* != std.math.minInt(i64)) {
            var db: [40]u8 = undefined;
            paint(o, opts, dim, std.fmt.bufPrint(&db, "── {d:0>4}-{d:0>2}-{d:0>2} ──", .{ @as(u64, @intCast(c.y)), @as(u64, @intCast(c.mo)), @as(u64, @intCast(c.d)) }) catch "");
            o.add("\n\n");
        }
        day.* = d;
    }
    var b: [16]u8 = undefined;
    paint(o, opts, dim, std.fmt.bufPrint(&b, "{d:0>2}:{d:0>2}:{d:0>2}", .{ @as(u64, @intCast(c.h)), @as(u64, @intCast(c.mi)), @as(u64, @intCast(c.sec)) }) catch "");
    o.add("  ");
}

fn byWord(by: []const u8) []const u8 {
    const eq = std.mem.eql;
    return if (eq(u8, by, "user")) "the user" else if (eq(u8, by, "mode")) "the mode" else if (eq(u8, by, "env")) "a setting" else if (eq(u8, by, "sandbox")) "the sandbox" else if (eq(u8, by, "prefix")) "an allowed prefix" else if (eq(u8, by, "safe")) "/approve safe" else by;
}

/// One event of a timeline as text. `day`: the local day of the event before (start with minInt).
/// `st`: the totals with this event already added (an end line shows its run's tokens from them).
pub fn timeline(o: *Buf, e: *const Event, st: *const Stats, opts: Opts, day: *i64, a: std.mem.Allocator) void {
    const eq = std.mem.eql;
    var db: [24]u8 = undefined;
    var ib: [16]u8 = undefined;
    const r = e.rec;
    switch (e.kind) {
        .session => return,
        .start => {
            if (st.was_open) noEnd(o, opts);
            clock(o, opts, e.t, day);
            const how = r.str("how");
            o.print("awl {s} ({s}) {s} · {s} · mode {s} · sandbox {s} · network {s}", .{ r.str("version"), r.str("commit"), if (eq(u8, how, "new")) "started" else if (eq(u8, how, "resume")) "resumed the session" else "rewound the session", r.str("ui"), r.str("mode"), r.str("sandbox"), r.str("network") });
            o.print("\n          model {s} at {s}", .{ r.str("model"), r.str("endpoint") });
            if (r.opt("git_commit")) |c| o.print("\n          git {s}{s}{s}", .{ if (r.str("git_branch").len > 0) r.str("git_branch") else "detached", if (c.len > 0) " " else "", c });
            o.byte('\n');
        },
        .prompt => {
            clock(o, opts, e.t, day);
            const by = r.str("by");
            const who = if (eq(u8, by, "steer")) "you (while it worked)" else if (eq(u8, by, "awl") or (by.len == 0 and awlNote(e.text))) "awl (a note to the model)" else if (eq(u8, by, "parent")) "its parent" else "you";
            paint(o, opts, bold, who);
            o.byte('\n');
            block(o, opts, if (e.stray == .no) e.text else "(its text is not in the file)", if (who[0] == 'a') 3 else 40, "");
        },
        .reply => {
            clock(o, opts, e.t, day);
            paint(o, opts, bold, r.opt("model") orelse "model");
            requestTail(o, r);
            o.byte('\n');
            block(o, opts, e.reasoning, 3, "thinking: ");
            block(o, opts, e.text, 40, "");
            if (e.text.len == 0 and e.reasoning.len == 0 and e.calls.len == 0) o.add("    (empty reply)\n");
        },
        .request => {
            clock(o, opts, e.t, day);
            if (r.opt("error")) |err| {
                if (eq(u8, err, "Cancel")) o.add("model request stopped by the user") else {
                    paint(o, opts, red, "model request failed");
                    o.print(": {s}", .{err});
                }
                if (r.num("http")) |h| o.print(" {d}", .{h});
                if (r.opt("detail")) |d| {
                    o.add(" (");
                    oneLine(o, d, 200);
                    o.byte(')');
                }
            } else if (isQuestion(r)) o.add("the user asked the model about the request below") else o.print("model request{s}{s}", .{ if (r.has("purpose")) " for a " else "", r.str("purpose") });
            requestTail(o, r);
            o.byte('\n');
        },
        .tool => {
            if (e.rec.has("then")) return; // an AWL_PLAN step: its output is in its call's result, shown above
            clock(o, opts, e.t, day);
            paint(o, opts, bold, if (e.name.len > 0) e.name else "tool");
            o.byte(' ');
            const is_bash = eq(u8, e.name, "bash");
            if (arg(e.args, if (is_bash) "command" else "path", a)) |v| {
                if (opts.full and is_bash) addLines(o, v) else if (opts.full) o.add(e.args) else oneLine(o, v, 200);
                if (is_bash and (std.mem.indexOf(u8, e.args, "\"background\": true") != null or std.mem.indexOf(u8, e.args, "\"background\":true") != null)) o.add(" (background)");
            } else if (opts.full) o.add(e.args) else oneLine(o, e.args, 200);
            o.add(" · ");
            const z = e.status;
            const ran = eq(u8, z, "ok") or eq(u8, z, "failed") or eq(u8, z, "timeout") or eq(u8, z, "background") or eq(u8, z, "interrupted");
            const bad = (ran and z[0] != 'o' and z[0] != 'b') or eq(u8, z, "refused") or eq(u8, z, "declined") or eq(u8, z, "unfinished");
            var sb: [96]u8 = undefined;
            const job = r.num("job");
            const word = if (z.len == 0)
                "status not recorded"
            else if (eq(u8, z, "failed") and e.exit != null)
                std.fmt.bufPrint(&sb, "FAILED exit {d}", .{e.exit.?}) catch z
            else if (eq(u8, z, "failed"))
                "FAILED"
            else if (eq(u8, z, "timeout"))
                (if (job) |j| std.fmt.bufPrint(&sb, "TIMED OUT, continues as job {d}", .{j}) catch z else "TIMED OUT")
            else if (eq(u8, z, "refused"))
                (if (eq(u8, r.str("by"), "no_terminal")) "REFUSED: nobody to ask (no terminal)" else std.fmt.bufPrint(&sb, "REFUSED by {s}", .{byWord(r.opt("by") orelse "awl")}) catch z)
            else if (eq(u8, z, "declined"))
                "DECLINED by the user"
            else if (eq(u8, z, "interrupted"))
                "INTERRUPTED"
            else if (eq(u8, z, "background"))
                (if (job) |j| std.fmt.bufPrint(&sb, "started as job {d}", .{j}) catch z else "started as a job")
            else if (eq(u8, z, "cut"))
                "not run (the reply was cut off)"
            else if (eq(u8, z, "skipped"))
                "skipped (interrupted before it)"
            else if (eq(u8, z, "unfinished"))
                "NO RESULT: awl was stopped before this finished, or is still running it"
            else if (eq(u8, z, "invalid"))
                "invalid arguments"
            else if (eq(u8, z, "unknown"))
                "unknown tool"
            else
                z;
            paint(o, opts, if (bad) red else "", word);
            if (r.flag("net")) o.add(" · with network");
            if (r.opt("login")) |by| o.add(if (eq(u8, by, "full")) " · git login lent by Full access, nobody asked" else " · git login lent by a yes");
            if (r.num("ms")) |m| o.print(" · {s}", .{fmtDur(m, &db)});
            if (r.opt("by")) |by| if (ran and !eq(u8, by, "awl")) o.print(" · allowed by {s}", .{byWord(by)});
            o.byte('\n');
            block(o, opts, e.text, 12, "");
        },
        .approval => {
            clock(o, opts, e.t, day);
            const what = r.str("for");
            const ans = r.str("answer");
            o.print("asked the user: {s}? ", .{if (eq(u8, what, "command")) "run this command" else if (eq(u8, what, "file")) "change this file" else if (eq(u8, what, "guarded")) "change this guarded file" else if (eq(u8, what, "network")) "give this command the network" else if (eq(u8, what, "mcp")) "run this MCP tool, outside the sandbox" else if (eq(u8, what, "agy")) "let agy do what it asks" else if (eq(u8, what, "plan")) "carry out this plan" else if (eq(u8, what, "question")) "the model's question" else what});
            paint(o, opts, if (eq(u8, ans, "no")) red else "", if (eq(u8, ans, "no")) "NO" else if (eq(u8, ans, "stop")) "stopped the run" else if (eq(u8, ans, "always")) "yes, and all from now on" else if (eq(u8, ans, "prefix")) "yes, and always for" else ans);
            if (r.opt("prefix")) |p| o.print(" `{s}`", .{p});
            if (r.num("ms")) |m| o.print(" · after {s}", .{fmtDur(m, &db)});
            o.byte('\n');
        },
        .mode => {
            clock(o, opts, e.t, day);
            o.print("mode is now {s} (changed by {s})\n", .{ r.str("mode"), if (eq(u8, r.str("by"), "approval")) "the answer above" else byWord(r.str("by")) });
        },
        .network => {
            clock(o, opts, e.t, day);
            o.print("network for commands is now {s} (changed by {s})\n", .{ r.str("network"), byWord(r.str("by")) });
        },
        .model => {
            clock(o, opts, e.t, day);
            o.print("model {s} to {s} at step {d}\n", .{ r.str("from"), r.str("to"), r.num("step") orelse 0 });
        },
        .effort => {
            clock(o, opts, e.t, day);
            o.print("effort {s} to {s} at step {d}\n", .{ if (r.str("from").len > 0) r.str("from") else "default", if (r.str("to").len > 0) r.str("to") else "default", r.num("step") orelse 0 });
        },
        .job => {
            clock(o, opts, e.t, day);
            const x = r.num("exit");
            o.print("background {s} {d} ", .{ if (r.flag("agent")) "agent" else "job", r.num("job") orelse 0 });
            if (x == null) o.add("was stopped") else if (x.? == 0) o.add("ended ok") else if (bySignal(x.?)) o.print("was stopped by signal {d}", .{x.? - 128}) else {
                paint(o, opts, red, "FAILED");
                if (!r.flag("agent")) o.print(" exit {d}", .{x.?});
            }
            o.byte('\n');
        },
        .undo => {
            clock(o, opts, e.t, day);
            const n = r.num("files") orelse 0;
            o.print("you put {d} file{s} back (/undo or /rewind)\n", .{ n, if (n == 1) "" else "s" });
        },
        .shell => {
            clock(o, opts, e.t, day);
            o.print("you ran a command with ! · {s}\n", .{if (r.flag("ok")) "ok" else "failed"});
        },
        .context => {
            clock(o, opts, e.t, day);
            const act = r.str("action");
            if (eq(u8, act, "elide")) {
                o.print("context: {d} old tool outputs cut from what the model is sent", .{r.num("outputs") orelse 0});
            } else o.print("context {s}: {d} older messages {s}", .{ act, r.num("dropped") orelse 0, if (eq(u8, act, "reset")) "dropped from what the model is sent" else "replaced by a summary" });
            if (r.num("tokens")) |n| o.print(" (about {s} tokens now)", .{fmtTokens(n, &ib)});
            o.add("; they stay in this file\n");
        },
        .end => {
            clock(o, opts, e.t, day);
            const oc = r.str("outcome");
            paint(o, opts, if (eq(u8, oc, "failed")) red else dim, if (eq(u8, oc, "done")) "run finished" else if (eq(u8, oc, "cancelled")) "run stopped by the user" else if (eq(u8, oc, "max_steps")) "run stopped at the step limit" else if (eq(u8, oc, "deadline")) "run stopped at its deadline" else if (eq(u8, oc, "budget")) "run stopped at its token budget" else "run failed");
            if (r.opt("error")) |err| {
                o.add(": ");
                oneLine(o, err, 300);
            }
            if (r.num("ms")) |m| o.print(" · {s}", .{fmtDur(m, &db)});
            if (st.run_in + st.run_out > 0) {
                var ob: [16]u8 = undefined;
                o.print(" · ↑{s} ↓{s}", .{ fmtTokens(st.run_in, &ib), fmtTokens(st.run_out, &ob) });
            }
            o.byte('\n');
            const whole = Rec{ .raw = r.raw, .mem = r.mem };
            if (whole.opt("added")) |more| {
                var it = std.mem.splitScalar(u8, more, '\n');
                while (it.next()) |l| {
                    o.add("          ");
                    oneLine(o, l, 400);
                    o.byte('\n');
                }
            }
        },
    }
    o.byte('\n');
}

/// A run with no `end` record: the line that says so.
fn noEnd(o: *Buf, opts: Opts) void {
    o.add("          ");
    paint(o, opts, red, "no end recorded for this run: awl was stopped here (killed, its terminal closed), or is still running");
    o.add("\n\n");
}

fn requestTail(o: *Buf, r: Rec) void {
    var db: [24]u8 = undefined;
    var ib: [16]u8 = undefined;
    var ob: [16]u8 = undefined;
    var cb: [16]u8 = undefined;
    if (r.num("ms")) |m| {
        o.print(" · {s}", .{fmtDur(m, &db)});
        if (r.num("ttft_ms")) |f| if (f <= m) {
            var fb: [24]u8 = undefined;
            const hidden = r.flag("reasoning_hidden");
            o.print(" (first {s}token {s}", .{ if (hidden) "visible " else "", fmtDur(f, &fb) });
            if (!r.flag("estimated")) if (tokRate(m, f, r.num("last_ms") orelse m, r.num("out") orelse 0, hidden)) |v| o.print(", {d} tok/s", .{v});
            o.byte(')');
        };
    }
    if (r.num("in")) |n| {
        o.print(" · {s}↑{s} ↓{s}", .{ if (r.flag("estimated")) "~" else "", fmtTokens(n, &ib), fmtTokens(r.num("out") orelse 0, &ob) });
        if (r.num("cached")) |c| if (c > 0) o.print(" ({s} cached)", .{fmtTokens(c, &cb)});
    }
}

/// Generation speed of one request, from the server's output count (`out`): the tokens after the first
/// over the time from the first token to the last (`ms` for a record from before `last_ms`). The whole
/// request (`ms`) instead when that window cannot hold them: reasoning the server did not stream
/// (`hidden`), or over 3000 tok/s, a burst of tokens generated before they were sent (a buffering
/// proxy, a call sent whole). null for one token or none.
pub fn tokRate(ms: u64, ttft: u64, last: u64, out: u64, hidden: bool) ?u64 {
    var speed = Speed{};
    speed.add(ms, ttft, last, out, hidden);
    return speed.rate();
}

pub const Speed = struct {
    tokens: u64 = 0,
    ms: u64 = 0,

    pub fn add(s: *Speed, ms: u64, ttft: u64, last: u64, out: u64, hidden: bool) void {
        if (out < 2 or ms == 0) return;
        const streamed = !hidden and last > ttft and (out - 1) * 1000 <= 3000 * (last - ttft);
        s.tokens += if (streamed) out - 1 else out;
        s.ms += if (streamed) last - ttft else ms;
    }

    pub fn rate(s: Speed) ?u64 {
        return if (s.ms == 0) null else s.tokens * 1000 / s.ms;
    }
};

test "Speed: a turn's requests weigh by the time each took to generate, and one that cannot be measured adds nothing" {
    var s = Speed{};
    try std.testing.expectEqual(@as(?u64, null), s.rate());
    s.add(5000, 1000, 2000, 1, false);
    try std.testing.expectEqual(@as(?u64, null), s.rate());
    s.add(9000, 8000, 9000, 101, false);
    try std.testing.expectEqual(@as(?u64, 100), s.rate());
    s.add(4000, 1000, 4000, 901, false);
    try std.testing.expectEqual(@as(?u64, 250), s.rate());
    s.add(1000, 990, 991, 500, false);
    try std.testing.expectEqual(@as(?u64, 300), s.rate());
}

test "tokRate: the window from the first token to the last, or the whole request when it cannot hold them" {
    try std.testing.expectEqual(@as(?u64, 48), tokRate(1500, 700, 1500, 40, false)); // a record from before last_ms
    try std.testing.expectEqual(@as(?u64, 38), tokRate(1500, 700, 1200, 20, false)); // 19 over 500 ms, not 26 to the body's end
    try std.testing.expectEqual(@as(?u64, 487), tokRate(615, 602, 606, 300, false)); // a burst: 299 in 4 ms
    try std.testing.expectEqual(@as(?u64, 3000), tokRate(1000, 0, 1000, 3001, false)); // at the cap, the window still
    try std.testing.expectEqual(@as(?u64, 525), tokRate(952, 651, 950, 500, true)); // 490 of 500 reasoned out of view
    try std.testing.expectEqual(@as(?u64, 1000), tokRate(900, 900, 900, 900, false)); // one event: no window
    try std.testing.expectEqual(@as(?u64, null), tokRate(1500, 700, 1500, 1, false));
    try std.testing.expectEqual(@as(?u64, null), tokRate(0, 0, 0, 40, false));
}

test "requestTail: no speed for an estimated count or one token; hidden reasoning says first visible token" {
    var mem: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    const cases = [_][2][]const u8{
        .{ "{\"ms\":1500,\"ttft_ms\":700,\"last_ms\":1200,\"in\":9,\"out\":20}", " · 1.5s (first token 700ms, 38 tok/s) · ↑9 ↓20" },
        .{ "{\"ms\":1500,\"ttft_ms\":700,\"last_ms\":1200,\"in\":9,\"out\":20,\"estimated\":true}", " · 1.5s (first token 700ms) · ~↑9 ↓20" },
        .{ "{\"ms\":1500,\"ttft_ms\":700,\"last_ms\":700,\"in\":9,\"out\":1}", " · 1.5s (first token 700ms) · ↑9 ↓1" },
        .{ "{\"ms\":615,\"ttft_ms\":602,\"last_ms\":606,\"in\":9,\"out\":300}", " · 615ms (first token 602ms, 487 tok/s) · ↑9 ↓300" },
        .{ "{\"ms\":18446744073709551615,\"ttft_ms\":0,\"last_ms\":18446744073709551615,\"in\":9,\"out\":18446744073709551615}", " · 12725d19h (first token 0ms, 999 tok/s) · ↑9 ↓1099511M" },
        .{ "{\"ms\":952,\"ttft_ms\":651,\"last_ms\":950,\"in\":9,\"out\":500,\"reasoning_tokens\":490,\"reasoning_hidden\":true}", " · 952ms (first visible token 651ms, 525 tok/s) · ↑9 ↓500" },
    };
    for (cases) |c| {
        var o = Buf.init(1024);
        defer o.free();
        requestTail(&o, Rec{ .raw = c[0], .mem = &fba });
        try std.testing.expectEqualStrings(c[1], o.items());
    }
}

/// The runs' time that was not a request, a call or a retry wait: awl itself, cutting context. null
/// when it is not known: a run with no end record (killed) has requests and calls but no duration.
fn otherMs(st: *const Stats) ?u64 {
    if (st.no_end > 0) return null;
    return st.worked_ms -| st.model_ms -| st.tool_ms -| st.retry_ms;
}

/// The lines under a timeline: what ran, what did not, what changed, what it cost.
pub fn footer(o: *Buf, st: *const Stats, opts: Opts) void {
    var db: [24]u8 = undefined;
    var ib: [16]u8 = undefined;
    var ob: [16]u8 = undefined;
    var cb: [16]u8 = undefined;
    paint(o, opts, bold, "summary");
    o.print("\n  commands run: {d}", .{st.commands});
    if (st.failed + st.timed_out + st.interrupted > 0) {
        o.add(" (");
        var sep: []const u8 = "";
        for ([_]struct { n: usize, w: []const u8 }{ .{ .n = st.failed, .w = "failed" }, .{ .n = st.timed_out, .w = "timed out" }, .{ .n = st.interrupted, .w = "interrupted" } }) |x| if (x.n > 0) {
            o.print("{s}{d} {s}", .{ sep, x.n, x.w });
            sep = ", ";
        };
        o.byte(')');
    }
    o.print("\n  refused: {d} · declined by the user: {d}", .{ st.refused, st.declined });
    if (st.unfinished + st.no_end > 0) o.print("\n  stopped mid-run: {d} run{s} with no end recorded, {d} call{s} with no result", .{ st.no_end, if (st.no_end == 1) "" else "s", st.unfinished, if (st.unfinished == 1) "" else "s" });
    o.print("\n  approvals: {d} yes, {d} no · network approvals: {d}", .{ st.yes, st.no, st.net_yes });
    if (st.by_safe > 0) o.print(" · run by /approve safe, nobody asked: {d}", .{st.by_safe});
    o.print("\n  files written: {d}", .{st.n_files + st.more_files});
    const named = @min(st.n_files, 32);
    for (st.files[0..named], 0..) |f, i| {
        o.add(if (i == 0) " (" else ", ");
        oneLine(o, f, 120);
    }
    const more = st.n_files - named + st.more_files;
    if (more > 0) o.print(", {d} more", .{more});
    if (st.n_files > 0) o.byte(')');
    if (st.undone > 0) o.print(" · put back by you: {d}x", .{st.undone});
    o.print("\n  totals: {d} prompt{s}, {d} tool call{s}", .{ st.prompts, if (st.prompts == 1) "" else "s", st.tools, if (st.tools == 1) "" else "s" });
    if (st.start != null) {
        o.print(", {d} model request{s}, {s}↑{s} ↓{s} tokens", .{ st.requests, if (st.requests == 1) "" else "s", if (st.estimated) "~" else "", fmtTokens(st.in, &ib), fmtTokens(st.out, &ob) });
        if (st.cached > 0) o.print(" ({s} cached)", .{fmtTokens(st.cached, &cb)});
        o.print(", worked {s}", .{fmtDur(st.worked_ms, &db)});
        if (st.resets > 0) o.print(", {d} context reset{s}", .{ st.resets, if (st.resets == 1) "" else "s" });
        if (st.worked_ms > 0) {
            var b: [4][16]u8 = undefined;
            o.print("\n  time: model {s} (", .{fmtDur(st.model_ms, &b[0])});
            if (st.first_missing > 0) o.add("first tokens unknown") else o.print("{s} to first {s}tokens", .{ fmtDur(st.first_ms, &b[1]), if (st.first_hidden) "visible " else "" });
            o.print(") · tools {s} ({s} waiting for you)", .{ fmtDur(st.tool_ms, &b[2]), fmtDur(st.asked_ms, &b[3]) });
            if (st.retry_ms > 0) o.print(" · retry waits {s}", .{fmtDur(st.retry_ms, &b[0])});
            if (otherMs(st)) |x| o.print(" · other {s}", .{fmtDur(x, &db)}) else o.print(" · other unknown ({d} run{s} with no end)", .{ st.no_end, if (st.no_end == 1) "" else "s" });
        }
        if (st.compact_ms > 0) o.print("\n  outside runs: /compact summaries {s}", .{fmtDur(st.compact_ms, &db)});
    } else o.add(" (times, tokens and approvals were not recorded: this session is from before awl kept them)");
    o.byte('\n');
}

/// One event as a JSON object on one line: {"type":…,"t":…} with the record's fields, then the
/// message's ("text", "reasoning", "calls", "arguments", "output"). "t" is null when not recorded.
pub fn jsonEvent(o: *Buf, e: *const Event) void {
    o.print("{{\"type\":\"{s}\"", .{@tagName(e.kind)});
    if (e.kind == .session) {
        o.add(",\"awl\":");
        bufm.str(o, e.rec.str("awl"));
        o.add(",\"model\":");
        bufm.str(o, e.rec.str("model"));
        o.add(",\"cwd\":");
        bufm.str(o, e.rec.str("cwd"));
    } else if (e.rec.raw.len > 0) {
        // the record as written, from its "t" on, without the closing brace
        const raw = e.rec.raw;
        o.add(raw[(std.mem.indexOf(u8, raw, ",\"t\":") orelse raw.len - 1) .. raw.len - 1]);
    } else o.add(",\"t\":null");
    switch (e.kind) {
        .prompt => {
            o.add(",\"text\":");
            bufm.str(o, e.text);
        },
        .reply => {
            o.add(",\"text\":");
            bufm.str(o, e.text);
            o.add(",\"reasoning\":");
            bufm.str(o, e.reasoning);
            o.add(",\"calls\":[");
            for (e.calls, 0..) |c, i| {
                if (i > 0) o.byte(',');
                o.add("{\"name\":");
                bufm.str(o, c.name);
                o.add(",\"arguments\":");
                bufm.str(o, c.args);
                o.byte('}');
            }
            o.byte(']');
        },
        .tool => {
            if (e.rec.raw.len == 0) {
                o.add(",\"tool\":");
                bufm.str(o, e.name);
                if (e.status.len > 0) o.print(",\"status\":\"{s}\"", .{e.status}) else o.add(",\"status\":null");
                if (e.exit) |x| o.print(",\"exit\":{d}", .{x});
            }
            o.add(",\"arguments\":");
            bufm.str(o, e.args);
            o.add(",\"output\":");
            bufm.str(o, e.text);
        },
        else => {},
    }
    o.add("}\n");
}

// ---- sessions on disk ----

const File = struct {
    text: Buf = Buf.init(1 << 31),
    mtime_ms: i64 = 0,

    fn read(f: *File, p: []const u8, lower_needle: []const u8) bool {
        f.text.reset();
        const fd = sys.open(p, .{ .CLOEXEC = true }, 0) catch return false;
        defer sys.close(fd);
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .MTIME = true }, &st)) == .SUCCESS) f.mtime_ms = @as(i64, st.mtime.sec) * 1000;
        while (true) {
            const dst = f.text.extend(1 << 16);
            const n = sys.read(fd, dst) catch 0;
            f.text.truncate(f.text.len - (dst.len - n));
            if (n == 0) break;
        }
        if (lower_needle.len > 0 and !mayHoldOnceRedacted(f.text.items(), lower_needle)) return false;
        // a session from before redaction, or written with it off: its keys do not go to the screen
        if (redact.on) f.text.truncate(redact.scan(f.text.items()).len);
        return true;
    }
};

fn mayHoldOnceRedacted(raw: []const u8, needle: []const u8) bool {
    var piece: []const u8 = "";
    var it = std.mem.splitAny(u8, needle, escaped_or_in_marker);
    while (it.next()) |x| if (x.len > piece.len) {
        piece = x;
    };
    const may_be_marker = std.mem.indexOf(u8, "redacted", piece) != null;
    if (piece.len == 0 or may_be_marker) return true;
    return find(raw, piece) != null or hasEscapedPrintable(raw);
}
const escaped_or_in_marker = blk: {
    var b: []const u8 = "\"\\/[]\x7f";
    for (0..0x20) |c| b = b ++ [_]u8{c};
    for (0x80..0x100) |c| b = b ++ [_]u8{c};
    break :blk b;
};
fn hasEscapedPrintable(raw: []const u8) bool {
    var rest = raw;
    while (find(rest, "\\u00")) |i| {
        rest = rest[i + 4 ..];
        if (rest.len > 0 and rest[0] >= '2' and rest[0] <= '7') return true;
    }
    return false;
}

/// Every session file's name (without .jsonl), newest first, each ending in 0.
fn names(d: []const u8, into: *Buf) usize {
    const dfd = sys.open(d, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return 0;
    defer sys.close(dfd);
    var all = Buf.init(64 << 20);
    defer all.free();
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
            var slot: [72]u8 = @splat(0);
            @memcpy(slot[0 .. nm.len - 6], nm[0 .. nm.len - 6]);
            all.add(&slot);
            count += 1;
        }
    }
    const rows = std.mem.bytesAsSlice([72]u8, all.items());
    std.sort.pdq([72]u8, rows, {}, struct {
        fn gt(_: void, x: [72]u8, y: [72]u8) bool {
            return std.mem.order(u8, &x, &y) == .gt;
        }
    }.gt);
    for (rows) |*r| {
        into.add(std.mem.sliceTo(r, 0));
        into.byte(0);
    }
    return count;
}

fn lower(c: u8) u8 {
    return std.ascii.toLower(c);
}

fn sameLetter(x: @Vector(32, u8), lowercase: u8) @Vector(32, bool) {
    return (x == @as(@Vector(32, u8), @splat(lowercase))) | (x == @as(@Vector(32, u8), @splat(std.ascii.toUpper(lowercase))));
}

/// Where `needle` (lowercase) is in `hay`, letter case ignored.
fn find(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or hay.len < needle.len) return null;
    var i: usize = 0;
    const last = needle.len - 1;
    while (i + last + 32 <= hay.len) : (i += 32) {
        var ends_match: u32 = @bitCast(sameLetter(hay[i..][0..32].*, needle[0]) & sameLetter(hay[i + last ..][0..32].*, needle[last]));
        while (ends_match != 0) : (ends_match &= ends_match - 1) {
            const at = i + @ctz(ends_match);
            if (std.ascii.eqlIgnoreCase(hay[at..][0..needle.len], needle)) return at;
        }
    }
    while (i + needle.len <= hay.len) : (i += 1) {
        if (lower(hay[i]) != needle[0]) continue;
        var k: usize = 1;
        while (k < needle.len and lower(hay[i + k]) == needle[k]) k += 1;
        if (k == needle.len) return i;
    }
    return null;
}

/// The lines of `text` that hold `needle`, each as "      HH:MM:SS what: line" (at most `left`).
fn matches(o: *Buf, opts: Opts, t: ?i64, what: []const u8, text: []const u8, needle: []const u8, shown: *usize, total: *usize) void {
    var rest = text;
    var base: usize = 0;
    while (find(rest, needle)) |i| {
        const at = base + i;
        const from = if (std.mem.lastIndexOfScalar(u8, text[0..at], '\n')) |k| k + 1 else 0;
        const to = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
        total.* += 1;
        if (shown.* < 5) {
            shown.* += 1;
            o.add("       ");
            var day: i64 = std.math.minInt(i64);
            clock(o, opts, t, &day);
            o.print("{s}: ", .{what});
            // keep the match in view when the line is long
            const lead = if (at - from > 80) at - 60 else from;
            var k = lead;
            while (k > from and k < to and text[k] & 0xC0 == 0x80) k += 1;
            if (k > from) o.add("…");
            oneLine(o, text[k..to], 160);
            o.byte('\n');
        }
        base = @min(to + 1, text.len);
        rest = text[base..];
        if (to >= text.len) break;
    }
}

fn search(o: *Buf, opts: Opts, e: *const Event, needle: []const u8, shown: *usize, total: *usize) void {
    switch (e.kind) {
        .prompt => matches(o, opts, e.t, "prompt", e.text, needle, shown, total),
        .reply => {
            matches(o, opts, e.t, "thought", e.reasoning, needle, shown, total);
            matches(o, opts, e.t, "reply", e.text, needle, shown, total);
        },
        .tool => {
            matches(o, opts, e.t, e.name, e.args, needle, shown, total);
            matches(o, opts, e.t, "output", e.text, needle, shown, total);
        },
        else => {},
    }
}

const Filter = struct {
    from: ?i64 = null, // session start, UTC seconds
    to: ?i64 = null,
    here: ?[]const u8 = null,
    grep: []const u8 = "",
    limit: ?usize = null,
    json: bool = false,
};

/// How `flush` scrubs: always, except JSON into a pipe or a file (a program reads that as written).
var out_scrub = true;
var out_color = false;
var out_c2 = false;

fn flush(o: *Buf, force: bool) void {
    if (!force and o.len < (1 << 16)) return;
    if (out_scrub and o.len > 0) {
        scrub(o.items(), out_color, out_c2);
        out_c2 = o.items()[o.len - 1] == 0xC2;
    }
    sys.writeAll(sys.stdout, o.items()) catch sys.exit(0); // the reader went away (| head)
    o.reset();
}

fn fail(comptime f: []const u8, a: anytype) u8 {
    var b: [1024]u8 = undefined;
    const said = std.fmt.bufPrint(&b, "awl log: " ++ f, a) catch "awl log: error";
    for ([_][]const u8{ @import("fit.zig").row(said, b.len), "\n" }) |s| sys.show(sys.stderr, s);
    return 2;
}

/// "today", "yesterday" or YYYY-MM-DD: the UTC seconds at which that local day starts and ends.
fn dayRange(z: *const Zone, w: []const u8, now: i64) ?[2]i64 {
    var c = civil(now + z.offset(now));
    if (std.mem.eql(u8, w, "yesterday")) {
        c = civil(daysFromCivil(c.y, c.mo, c.d) * 86400 - 86400);
    } else if (!std.mem.eql(u8, w, "today")) {
        if (w.len != 10 or w[4] != '-' or w[7] != '-') return null;
        c.y = std.fmt.parseInt(i64, w[0..4], 10) catch return null;
        c.mo = std.fmt.parseInt(i64, w[5..7], 10) catch return null;
        c.d = std.fmt.parseInt(i64, w[8..10], 10) catch return null;
        const back = civil(daysFromCivil(c.y, c.mo, c.d) * 86400); // 02-31 is no day: it would read as March 3
        if (back.mo != c.mo or back.d != c.d) return null;
    }
    const next = civil((daysFromCivil(c.y, c.mo, c.d) + 1) * 86400);
    return .{ z.dayStart(c.y, c.mo, c.d), z.dayStart(next.y, next.mo, next.d) };
}

// ---- approvals across sessions ----

/// Prefixes approved this many times and never declined are candidates for a saved prefix.
const candidate_n: usize = 2;

const Group = struct {
    kind: []const u8,
    key: []const u8,
    n: usize = 0,
    yes: usize = 0,
    no: usize = 0,
    waits: std.ArrayList(u64) = .empty,
};

const Refuse = struct {
    by: []const u8,
    call: []const u8,
    next: []const u8 = "",
};

const Pending = struct {
    what: []const u8,
    answer: []const u8,
    prefix: []const u8,
    ms: ?u64,
};

/// Approvals and -p refusals, gathered from one or more session files.
pub const Approvals = struct {
    a: std.mem.Allocator,
    groups: std.ArrayList(Group) = .empty,
    refuses: std.ArrayList(Refuse) = .empty,
    sessions: usize = 0,
    n: usize = 0,
    wait_ms: u64 = 0,

    fn dup(r: *Approvals, s: []const u8) []const u8 {
        return r.a.dupe(u8, s) catch "";
    }

    fn group(r: *Approvals, kind: []const u8, key0: []const u8) ?*Group {
        const key = if (key0.len > 0) key0 else "?";
        for (r.groups.items) |*g| if (std.mem.eql(u8, g.kind, kind) and std.mem.eql(u8, g.key, key)) return g;
        r.groups.append(r.a, .{ .kind = r.dup(kind), .key = r.dup(key) }) catch return null;
        return &r.groups.items[r.groups.items.len - 1];
    }

    /// Walk one session file. Approval records pair with the tool event that follows them.
    pub fn add(r: *Approvals, text: []const u8) void {
        const eq = std.mem.eql;
        var rd: Reader = undefined;
        rd.init(text);
        rd.clean = true;
        defer rd.deinit();
        r.sessions += 1;
        var print_ui = false;
        var pending: ?Pending = null;
        var wait_next: ?usize = null; // last -p refusal still looking for the next call
        while (rd.next()) |e| {
            if (e.copied) continue;
            switch (e.kind) {
                .start => print_ui = eq(u8, e.rec.str("ui"), "print"),
                .approval => if (!eq(u8, e.rec.str("for"), "question")) {
                    if (pending) |p| r.take(&p, null, rd.fba.allocator());
                    pending = .{
                        .what = e.rec.str("for"),
                        .answer = e.rec.str("answer"),
                        .prefix = e.rec.str("prefix"),
                        .ms = e.rec.num("ms"),
                    };
                },
                .tool => {
                    if (wait_next) |i| {
                        r.refuses.items[i].next = r.dup(callLine(&e, rd.fba.allocator()));
                        wait_next = null;
                    }
                    if (pending) |p| {
                        r.take(&p, &e, rd.fba.allocator());
                        pending = null;
                    }
                    if (print_ui and eq(u8, e.status, "refused")) {
                        const by = e.rec.str("by");
                        if (eq(u8, by, "no_terminal") or eq(u8, by, "mode") or eq(u8, by, "sandbox") or eq(u8, by, "env")) {
                            r.refuses.append(r.a, .{ .by = r.dup(by), .call = r.dup(callLine(&e, rd.fba.allocator())) }) catch {};
                            wait_next = r.refuses.items.len - 1;
                        }
                    }
                },
                else => {},
            }
        }
        if (pending) |p| r.take(&p, null, rd.fba.allocator());
    }

    fn take(r: *Approvals, p: *const Pending, tool: ?*const Event, scratch: std.mem.Allocator) void {
        const eq = std.mem.eql;
        var kb: [512]u8 = undefined;
        const kind, const key = groupKey(p, tool, scratch, &kb);
        const g = r.group(kind, key) orelse return;
        g.n += 1;
        r.n += 1;
        if (eq(u8, p.answer, "no")) g.no += 1 else if (!eq(u8, p.answer, "stop")) g.yes += 1;
        if (p.ms) |ms| {
            g.waits.append(r.a, ms) catch {};
            r.wait_ms += ms;
        }
    }
};

/// Kind and key for one approval: command prefix, file path pattern, or network host.
fn groupKey(p: *const Pending, tool: ?*const Event, scratch: std.mem.Allocator, kb: []u8) struct { []const u8, []const u8 } {
    const eq = std.mem.eql;
    const what = p.what;
    if (eq(u8, what, "command") or (what.len == 0 and tool != null and eq(u8, tool.?.name, "bash"))) {
        if (p.prefix.len > 0) return .{ "command", p.prefix };
        const cmd = if (tool) |t| arg(t.args, "command", scratch) orelse t.args else "";
        return .{ "command", @import("tools.zig").commandPrefix(cmd) };
    }
    if (eq(u8, what, "file") or eq(u8, what, "guarded")) {
        const path = if (tool) |t| arg(t.args, "path", scratch) orelse "" else "";
        return .{ "file", pathPattern(path, kb) };
    }
    if (eq(u8, what, "network")) {
        const text = if (tool) |t| blk: {
            if (eq(u8, t.name, "fetch")) break :blk arg(t.args, "url", scratch) orelse "";
            break :blk arg(t.args, "command", scratch) orelse t.args;
        } else "";
        return .{ "network", urlHost(text) orelse @import("tools.zig").commandPrefix(text) };
    }
    if (eq(u8, what, "plan")) return .{ "plan", "propose_plan" };
    if (eq(u8, what, "mcp")) return .{ "mcp", if (tool) |t| t.name else "mcp" };
    if (eq(u8, what, "agy")) return .{ "agy", "what agy asks for" };
    return .{ if (what.len > 0) what else "other", "?" };
}

/// `src/a.zig` → `src/*.zig`, `a.txt` → `*.txt`, a name with no extension → `*`.
fn pathPattern(path: []const u8, buf: []u8) []const u8 {
    if (path.len == 0) return "?";
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const base_i = if (slash) |k| k + 1 else 0;
    const dir = path[0..base_i];
    const base = path[base_i..];
    const ext = if (std.mem.lastIndexOfScalar(u8, base, '.')) |k| (if (k > 0) base[k..] else "") else "";
    return std.fmt.bufPrint(buf, "{s}*{s}", .{ dir, ext }) catch path;
}

fn urlHost(s: []const u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, s, "://") orelse return null;
    var host = s[i + 3 ..];
    if (std.mem.indexOfScalar(u8, host, '@')) |at| host = host[at + 1 ..];
    const end = std.mem.indexOfAny(u8, host, "/:?# \t\"'") orelse host.len;
    if (end == 0) return null;
    return host[0..end];
}

fn callLine(e: *const Event, scratch: std.mem.Allocator) []const u8 {
    const eq = std.mem.eql;
    const detail = if (eq(u8, e.name, "bash")) arg(e.args, "command", scratch) orelse "" else if (eq(u8, e.name, "fetch")) arg(e.args, "url", scratch) orelse "" else arg(e.args, "path", scratch) orelse "";
    if (detail.len == 0) return e.name;
    return std.fmt.allocPrint(scratch, "{s} {s}", .{ e.name, detail }) catch e.name;
}

fn medianMs(waits: []u64) ?u64 {
    if (waits.len == 0) return null;
    std.sort.pdq(u64, waits, {}, std.sort.asc(u64));
    const m = waits.len / 2;
    if (waits.len % 2 == 1) return waits[m];
    return (waits[m - 1] + waits[m]) / 2;
}

fn lessGroup(_: void, x: Group, y: Group) bool {
    const ck = std.mem.order(u8, x.kind, y.kind);
    if (ck != .eq) return ck == .lt;
    if (x.n != y.n) return x.n > y.n;
    return std.mem.order(u8, x.key, y.key) == .lt;
}

fn isCandidate(g: *const Group) bool {
    return std.mem.eql(u8, g.kind, "command") and g.yes >= candidate_n and g.no == 0;
}

/// The three sections of `awl log --approvals`.
pub fn printApprovals(o: *Buf, r: *Approvals) void {
    var db: [24]u8 = undefined;
    o.print("{d} approval{s} in {d} session{s} · {s} waiting for the user\n\napprovals\n", .{ r.n, if (r.n == 1) "" else "s", r.sessions, if (r.sessions == 1) "" else "s", fmtDur(r.wait_ms, &db) });
    std.sort.pdq(Group, r.groups.items, {}, lessGroup);
    if (r.groups.items.len == 0) o.add("  none\n") else for (r.groups.items) |*g| {
        o.print("  {s}  {s}  {d}  {d} yes, {d} no", .{ g.kind, g.key, g.n, g.yes, g.no });
        if (medianMs(g.waits.items)) |ms| o.print("  median {s}", .{fmtDur(ms, &db)}) else o.add("  median -");
        o.byte('\n');
    }
    o.print("\ncandidates: prefix approved {d} or more times, never declined\n", .{candidate_n});
    var n_cand: usize = 0;
    for (r.groups.items) |*g| if (isCandidate(g)) {
        o.print("  {s}  {d} yes\n", .{ g.key, g.yes });
        n_cand += 1;
    };
    if (n_cand == 0) o.add("  none\n");
    o.print("\n-p refusals: {d}\n", .{r.refuses.items.len});
    if (r.refuses.items.len == 0) {
        o.add("  none\n");
        return;
    }
    const order = [_][]const u8{ "no_terminal", "mode", "sandbox", "env" };
    for (order) |by| {
        var n: usize = 0;
        for (r.refuses.items) |f| if (std.mem.eql(u8, f.by, by)) {
            n += 1;
        };
        if (n == 0) continue;
        o.print("  {s}  {d}\n", .{ by, n });
        for (r.refuses.items) |f| if (std.mem.eql(u8, f.by, by)) {
            o.add("    ");
            oneLine(o, f.call, 80);
            o.add("  →  ");
            oneLine(o, if (f.next.len > 0) f.next else "(none)", 80);
            o.byte('\n');
        };
    }
}

fn jsonApprovals(o: *Buf, r: *Approvals) void {
    o.print("{{\"type\":\"approvals\",\"approvals\":{d},\"sessions\":{d},\"wait_ms\":{d}}}\n", .{ r.n, r.sessions, r.wait_ms });
    std.sort.pdq(Group, r.groups.items, {}, lessGroup);
    for (r.groups.items) |*g| {
        o.add("{\"type\":\"group\",\"kind\":");
        bufm.str(o, g.kind);
        o.add(",\"key\":");
        bufm.str(o, g.key);
        o.print(",\"approvals\":{d},\"yes\":{d},\"no\":{d},\"median_ms\":{?d}}}\n", .{ g.n, g.yes, g.no, medianMs(g.waits.items) });
    }
    for (r.groups.items) |*g| if (isCandidate(g)) {
        o.add("{\"type\":\"candidate\",\"prefix\":");
        bufm.str(o, g.key);
        o.print(",\"yes\":{d}}}\n", .{g.yes});
    };
    for (r.refuses.items) |f| {
        o.add("{\"type\":\"refusal\",\"by\":");
        bufm.str(o, f.by);
        o.add(",\"call\":");
        bufm.str(o, f.call);
        o.add(",\"next\":");
        if (f.next.len > 0) bufm.str(o, f.next) else o.add("null");
        o.add("}\n");
    }
}

fn isDir(p: []const u8) bool {
    const fd = sys.open(p, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return false;
    sys.close(fd);
    return true;
}

fn hasMatch(text: []const u8, opts: Opts, needle: []const u8) bool {
    var rd: Reader = undefined;
    rd.init(text);
    defer rd.deinit();
    var hits = Buf.init(64 << 10);
    defer hits.free();
    var n_shown: usize = 0;
    var n_hits: usize = 0;
    while (rd.next()) |e| {
        search(&hits, opts, &e, needle, &n_shown, &n_hits);
        if (n_hits > 0) return true;
    }
    return false;
}

fn showApprovals(o: *Buf, folder: []const u8, f: Filter, opts: Opts, needle: []const u8) u8 {
    var region = Buf.init(1 << 24);
    defer region.free();
    _ = region.extend(0);
    var fba = std.heap.FixedBufferAllocator.init(region.base.?[0..region.cap]);
    var rep = Approvals{ .a = fba.allocator() };
    var all = Buf.init(64 << 20);
    defer all.free();
    _ = names(folder, &all);
    var file = File{};
    defer file.text.free();
    var it = std.mem.splitScalar(u8, all.items(), 0);
    while (it.next()) |nm| {
        if (nm.len == 0) continue;
        const started = nameTime(nm);
        if (started) |t| {
            if (f.from) |from| if (@divFloor(t, 1000) < from) break;
            if (f.to) |to| if (@divFloor(t, 1000) >= to) continue;
        } else if (f.from != null or f.to != null) continue;
        var pb: [600]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}.jsonl", .{ folder, nm }) catch continue;
        if (f.here) |here| {
            if (!startedIn(p, here)) continue;
        }
        if (f.limit) |lim| if (lim > 0 and rep.sessions == lim) break;
        if (!file.read(p, needle)) continue;
        if (needle.len > 0 and !hasMatch(file.text.items(), opts, needle)) continue;
        if (std.mem.indexOf(u8, file.text.items(), "\"role\":") == null and std.mem.indexOf(u8, file.text.items(), "\"awl\":") == null) continue;
        rep.add(file.text.items());
    }
    if (f.json) jsonApprovals(o, &rep) else if (rep.sessions == 0) o.print("no sessions{s} in {s}\n", .{ if (needle.len > 0) " match" else "", folder }) else printApprovals(o, &rep);
    flush(o, true);
    return 0;
}

fn startedIn(p: []const u8, folder: []const u8) bool {
    const fd = sys.open(p, .{ .CLOEXEC = true }, 0) catch return false;
    defer sys.close(fd);
    var head = Buf.init(16 << 20);
    defer head.free();
    const end = while (true) {
        const dst = head.extend(8192);
        const n = sys.read(fd, dst) catch return false;
        head.truncate(head.len - (dst.len - n));
        if (std.mem.indexOfScalarPos(u8, head.items(), head.len - n, '\n')) |i| break i;
        if (n == 0) break head.len;
    };
    var cw = Buf.init(folder.len * 6 + 64);
    defer cw.free();
    cw.add(",\"cwd\":");
    bufm.str(&cw, folder);
    cw.byte('}');
    return std.mem.endsWith(u8, head.items()[0..end], cw.items());
}

fn screenWidth() usize {
    const named = if (sys.getenv("COLUMNS")) |v| std.fmt.parseInt(usize, v, 10) catch 0 else 0;
    return std.math.clamp(if (named > 0) named else sys.termCols(), 30, 400);
}

pub fn main(argv: []const [*:0]const u8) u8 {
    var zone: Zone = undefined;
    zone.load();
    const eq = std.mem.eql;
    var f = Filter{};
    var opts = Opts{ .zone = &zone, .color = sys.isatty(sys.stdout) and (if (sys.getenv("NO_COLOR")) |v| v.len == 0 else true), .width = screenWidth() };
    var which: ?[]const u8 = null;
    var approvals = false;
    var view: ?review.View = null;
    var cwd_b: [4096]u8 = undefined;
    const now = sys.wallSec();
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const a = std.mem.span(argv[i]);
        const value = i + 1 < argv.len;
        if (eq(u8, a, "-h") or eq(u8, a, "--help")) {
            sys.writeAll(sys.stdout, usage) catch {};
            return 0;
        } else if (eq(u8, a, "--json")) {
            f.json = true;
        } else if (eq(u8, a, "--full")) {
            opts.full = true;
        } else if (eq(u8, a, "--approvals")) {
            approvals = true;
        } else if (if (std.mem.startsWith(u8, a, "--")) std.meta.stringToEnum(review.View, a[2..]) else null) |v| {
            if (view) |x| if (x != v) return fail("one list at a time: --{s}, then {s}", .{ @tagName(x), a });
            view = v;
        } else if (eq(u8, a, "--here")) {
            const rc = linux.getcwd(&cwd_b, cwd_b.len);
            f.here = if (linux.errno(rc) == .SUCCESS) std.mem.sliceTo(&cwd_b, 0) else ".";
        } else if ((eq(u8, a, "--since") or eq(u8, a, "-g") or eq(u8, a, "-n")) and !value) {
            return fail("{s} takes a value (awl log -h)", .{a});
        } else if (eq(u8, a, "--since")) {
            i += 1;
            const w = std.mem.span(argv[i]);
            f.from = (dayRange(&zone, w, now) orelse return fail("--since takes today, yesterday or YYYY-MM-DD, not \"{s}\"", .{w}))[0];
        } else if (eq(u8, a, "-g")) {
            i += 1;
            f.grep = std.mem.span(argv[i]);
            if (f.grep.len > 256) return fail("-g takes at most 256 bytes", .{});
        } else if (eq(u8, a, "-n")) {
            i += 1;
            f.limit = std.fmt.parseInt(usize, std.mem.span(argv[i]), 10) catch return fail("-n takes a number, not \"{s}\"", .{std.mem.span(argv[i])});
        } else if (a.len > 0 and a[0] == '-') {
            return fail("unknown option {s} (awl log -h)", .{a});
        } else if (dayRange(&zone, a, now)) |r| {
            f.from = r[0];
            f.to = r[1];
        } else if (a.len == 10 and a[4] == '-' and a[7] == '-') {
            return fail("{s} is not a day of the calendar", .{a});
        } else if (which) |w| {
            return fail("one session at a time: \"{s}\", then \"{s}\"", .{ w, a });
        } else which = a;
    }
    if (view) |v| if (which == null or approvals) return fail("--{s} needs one SESSION (`awl log` lists them, 1 is the newest)", .{@tagName(v)});
    redact.on = !eq(u8, sys.getenv("AWL_REDACT") orelse "", "off");
    out_color = opts.color;
    out_scrub = !f.json or sys.isatty(sys.stdout);
    var db: [400]u8 = undefined;
    const d = session.dirPath(&db) orelse "";
    if (d.len == 0 and !(approvals and which != null)) return fail("no HOME or XDG_STATE_HOME: cannot find the sessions folder", .{});
    var all = Buf.init(64 << 20);
    const count = if (d.len > 0) names(d, &all) else 0;
    var o = Buf.init(1 << 30);
    var file = File{};

    var needle_b: [256]u8 = undefined;
    const needle = needle_b[0..f.grep.len];
    for (needle, 0..) |*c, k| c.* = lower(f.grep[k]);

    if (approvals) {
        const folder = which orelse d;
        if (which) |w| if (!isDir(w)) return fail("{s} is not a folder of session files (awl log --approvals DIR)", .{w});
        return showApprovals(&o, folder, f, opts, needle);
    }

    if (which) |w| {
        var pb: [4096]u8 = undefined;
        var p: []const u8 = w;
        var nm: []const u8 = std.fs.path.basename(w);
        if (std.mem.endsWith(u8, nm, ".jsonl")) nm = nm[0 .. nm.len - 6];
        if (std.mem.indexOfScalar(u8, w, '/') == null and !(nm.len < w.len and sys.exists(w))) {
            const index = if (w.len < 8) std.fmt.parseInt(usize, w, 10) catch 0 else 0;
            var it = std.mem.splitScalar(u8, all.items(), 0);
            var k: usize = 0;
            var hit: []const u8 = "";
            var hits: usize = 0;
            while (it.next()) |n| {
                if (n.len == 0) continue;
                k += 1;
                if (if (index > 0) k == index else std.mem.startsWith(u8, n, nm)) {
                    hits += 1;
                    if (hits == 1) hit = n;
                }
            }
            if (hits == 0) return fail("no session {s}{s} in {s} ({d} there; `awl log` lists them)", .{ if (index > 0) "number " else "named ", w, d, count });
            if (hits > 1) return fail("{d} sessions start with {s}: give more of the name (`awl log` lists them)", .{ hits, w });
            nm = hit;
            p = std.fmt.bufPrint(&pb, "{s}/{s}.jsonl", .{ d, hit }) catch return 2;
        }
        if (!file.read(p, "")) return fail("cannot read {s}", .{p});
        if (view) |v| {
            if (v == .review and !f.json) {
                var b: [128]u8 = undefined;
                review.wrapped(&o, opts, 0, 2, std.fmt.bufPrint(&b, "review of {s}: what its file records", .{nm}) catch nm);
                o.byte('\n');
            }
            review.render(&o, file.text.items(), v, opts, f.json) catch return fail("no memory for {s}", .{p});
            flush(&o, true);
            return 0;
        }
        return show(&o, nm, p, &file, opts, f.json);
    }

    // the list
    const filtered = f.from != null or f.to != null or f.here != null or f.grep.len > 0;
    const limit = f.limit orelse if (filtered) 0 else @as(usize, 30);
    var it = std.mem.splitScalar(u8, all.items(), 0);
    var index: usize = 0;
    var shown: usize = 0;
    var passed: usize = 0;
    while (it.next()) |nm| {
        if (nm.len == 0) continue;
        index += 1;
        const started = nameTime(nm);
        if (started) |t| {
            if (f.from) |from| if (@divFloor(t, 1000) < from) break; // newest first: the rest are older
            if (f.to) |to| if (@divFloor(t, 1000) >= to) continue;
        } else if (f.from != null or f.to != null) continue;
        var pb: [600]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}.jsonl", .{ d, nm }) catch continue;
        if (f.here) |here| { // the meta line names the folder: read only that much first
            if (!startedIn(p, here)) continue;
        }
        if (limit > 0 and shown == limit) {
            passed += 1;
            continue;
        }
        if (!file.read(p, needle)) continue;
        var rd: Reader = undefined;
        rd.init(file.text.items());
        rd.clean = !f.json;
        defer rd.deinit();
        var st = Stats{};
        var hits = Buf.init(64 << 10);
        defer hits.free();
        var n_shown: usize = 0;
        var n_hits: usize = 0;
        while (rd.next()) |e| {
            st.add(&e, rd.fba.allocator());
            if (needle.len > 0) search(&hits, opts, &e, needle, &n_shown, &n_hits);
        }
        if (st.run_open) st.no_end += 1;
        if (needle.len > 0 and n_hits == 0) continue;
        if (st.prompts == 0 and st.tools == 0 and st.requests == 0) continue; // opened and closed with nothing said
        if (shown == 0 and !f.json) {
            paint(&o, opts, dim, "   #  started           took    project           model               turns tools files  tokens  first prompt");
            o.byte('\n');
        }
        shown += 1;
        const t0 = st.start orelse started;
        const t1 = st.last orelse (if (file.mtime_ms > 0) file.mtime_ms else null);
        if (f.json) {
            jsonRow(&o, nm, p, &st, t0, t1);
        } else {
            row(&o, opts, index, &st, t0, t1);
            o.add(hits.items());
            if (n_hits > n_shown) o.print("       … {d} more matching lines (awl log {d})\n", .{ n_hits - n_shown, index });
        }
        flush(&o, false);
    }
    if (!f.json) {
        if (shown == 0) o.print("no sessions{s} in {s}\n", .{ if (filtered) " match" else "", d });
        if (passed > 0) o.print("({d} older not shown: -n 0 lists every session)\n", .{passed});
    }
    flush(&o, true);
    return 0;
}

fn show(o: *Buf, nm: []const u8, p: []const u8, file: *File, opts: Opts, json: bool) u8 {
    var rd: Reader = undefined;
    rd.init(file.text.items());
    rd.clean = !json;
    var st = Stats{ .with_copied = true };
    var own_files: [512][]const u8 = undefined;
    var own = Stats{ .files = &own_files };
    var day: i64 = std.math.minInt(i64);
    var header = false;
    while (rd.next()) |e| {
        st.add(&e, rd.fba.allocator());
        own.add(&e, rd.fba.allocator());
        if (json) {
            if (e.kind == .session) {
                o.add("{\"type\":\"session\",\"session\":");
                bufm.str(o, nm);
                o.add(",\"file\":");
                bufm.str(o, p);
                o.add(",\"awl\":");
                bufm.str(o, e.rec.str("awl"));
                o.add(",\"model\":");
                bufm.str(o, e.rec.str("model"));
                o.add(",\"cwd\":");
                bufm.str(o, e.rec.str("cwd"));
                o.add("}\n");
            } else jsonEvent(o, &e);
        } else {
            if (!header) {
                header = true;
                paint(o, opts, bold, "session");
                o.print(" {s}\n", .{nm});
                o.print("file    {s}\n", .{p});
                if (e.kind == .session) o.print("folder  {s}\n", .{e.rec.str("cwd")});
                if (own.fork.len > 0) o.print("fork of {s} ({d} lines copied from it, not in the totals)\n", .{ own.fork, rd.copies });
                var tb: [32]u8 = undefined;
                var zb: [16]u8 = undefined;
                if (nameTime(nm)) |t| o.print("started {s} {s}\n", .{ opts.zone.fmt(t, true, &tb), opts.zone.name(t, &zb) });
                if (std.mem.indexOf(u8, file.text.items(), "\n{\"awl\":\"start\",") == null) o.add("note    time unknown below: this session is from before awl recorded times, durations and tokens\n");
                o.byte('\n');
            }
            timeline(o, &e, &st, opts, &day, rd.fba.allocator());
        }
        flush(o, false);
    }
    if (own.run_open) own.no_end += 1;
    if (!json) {
        if (!header) o.print("{s}: no session lines\n", .{p}) else {
            if (st.run_open) noEnd(o, opts);
            footer(o, &own, opts);
        }
    }
    flush(o, true);
    return 0;
}

fn padTo(o: *Buf, text: []const u8, w: usize) void {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < text.len and cols < w) : (cols += 1) i += std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
    const cut = @min(i, text.len);
    if (cut < text.len and cols > 0) { // does not fit: end with …
        var k = cut;
        k -= 1;
        while (k > 0 and text[k] & 0xC0 == 0x80) k -= 1;
        for (text[0..k]) |c| o.byte(if (c < 0x20 or c == 0x7f) ' ' else c);
        o.add("…");
    } else for (text[0..cut]) |c| o.byte(if (c < 0x20 or c == 0x7f) ' ' else c);
    for (cols..w) |_| o.byte(' ');
}

pub fn right(o: *Buf, text: []const u8, w: usize) void {
    const cols = std.unicode.utf8CountCodepoints(text) catch text.len;
    for (cols..@max(w, cols)) |_| o.byte(' ');
    o.add(text);
}

/// One session as a line of the list.
pub fn row(o: *Buf, opts: Opts, index: usize, st: *const Stats, t0: ?i64, t1: ?i64) void {
    var b: [32]u8 = undefined;
    o.print("{d: >4}  ", .{index});
    padTo(o, if (t0) |t| opts.zone.fmt(t, false, &b) else "time unknown", 16);
    o.add("  ");
    padTo(o, if (t0 != null and t1 != null and t1.? >= t0.?) fmtDur(@intCast(t1.? - t0.?), &b) else "?", 6);
    o.add("  ");
    padTo(o, std.fs.path.basename(st.cwd), 16);
    o.add("  ");
    padTo(o, st.model, 18);
    o.add("  ");
    right(o, std.fmt.bufPrint(&b, "{d}", .{st.prompts}) catch "", 5);
    right(o, std.fmt.bufPrint(&b, "{d}", .{st.tools}) catch "", 6);
    right(o, std.fmt.bufPrint(&b, "{d}", .{st.n_files + st.more_files}) catch "", 6);
    o.add("  ");
    right(o, if (st.requests > 0) fmtTokens(st.in + st.out, &b) else "-", 6);
    o.add("  ");
    if (std.mem.eql(u8, st.ui, "bg")) o.add("[agent] ");
    if (std.mem.eql(u8, st.ui, "sub")) o.add("[sub] ");
    if (st.fork.len > 0) o.add("[fork] ");
    oneLine(o, std.mem.trim(u8, st.first_prompt, " \t\r\n"), 72);
    // what went wrong, each kind that happened: [2 failed, 1 refused, stopped mid-run]
    var sep: []const u8 = "  [";
    for ([_]struct { n: usize, w: []const u8 }{ .{ .n = st.failed, .w = " failed" }, .{ .n = st.timed_out, .w = " timed out" }, .{ .n = st.refused, .w = " refused" }, .{ .n = st.declined, .w = " declined" }, .{ .n = st.no_end + st.unfinished, .w = "" } }) |x| if (x.n > 0) {
        o.add(sep);
        if (opts.color) o.add(red);
        if (x.w.len > 0) o.print("{d}{s}", .{ x.n, x.w }) else o.add("stopped mid-run");
        if (opts.color) o.add(plain);
        sep = ", ";
    };
    if (sep.len == 2) o.byte(']');
    o.byte('\n');
}

fn jsonRow(o: *Buf, nm: []const u8, p: []const u8, st: *const Stats, t0: ?i64, t1: ?i64) void {
    var tb: [24]u8 = undefined;
    o.add("{\"session\":");
    bufm.str(o, nm);
    o.add(",\"file\":");
    bufm.str(o, p);
    if (t0) |t| o.print(",\"started\":\"{s}\"", .{session.stamp(t, &tb)}) else o.add(",\"started\":null");
    if (t1) |t| o.print(",\"ended\":\"{s}\"", .{session.stamp(t, &tb)}) else o.add(",\"ended\":null");
    o.add(",\"cwd\":");
    bufm.str(o, st.cwd);
    o.add(",\"model\":");
    bufm.str(o, st.model);
    o.add(",\"ui\":");
    bufm.str(o, st.ui);
    if (st.fork.len > 0) {
        o.add(",\"fork\":");
        bufm.str(o, st.fork);
    }
    o.print(",\"recorded\":{s},\"prompts\":{d},\"tool_calls\":{d},\"commands\":{d},\"failed\":{d},\"timed_out\":{d},\"refused\":{d},\"declined\":{d},\"approvals\":{d},\"network_approvals\":{d},\"by_safe\":{d},\"requests\":{d},\"tokens_in\":{d},\"tokens_out\":{d},\"tokens_cached\":{d},\"worked_ms\":{d},\"model_ms\":{d},\"first_token_ms\":{?d},\"tool_ms\":{d},\"approval_ms\":{d},\"retry_ms\":{d},\"other_ms\":{?d},\"compact_ms\":{d},\"unfinished\":{d},\"no_end\":{d},\"files_written\":[", .{ if (st.start != null) "true" else "false", st.prompts, st.tools, st.commands, st.failed, st.timed_out, st.refused, st.declined, st.yes, st.net_yes, st.by_safe, st.requests, st.in, st.out, st.cached, st.worked_ms, st.model_ms, if (st.first_missing > 0) null else st.first_ms, st.tool_ms, st.asked_ms, st.retry_ms, otherMs(st), st.compact_ms, st.unfinished, st.no_end });
    for (st.files[0..st.n_files], 0..) |f, i| {
        if (i > 0) o.byte(',');
        bufm.str(o, f);
    }
    o.add("],\"first_prompt\":");
    bufm.str(o, st.first_prompt);
    o.add("}\n");
}

// ---- tests ----

const tst = std.testing;

test "stamps and days: parse, civil dates, durations" {
    try tst.expectEqual(@as(?i64, 1792682774007), parseStamp("2026-10-22T15:26:14.007Z"));
    try tst.expectEqual(@as(?i64, 1792682774000), nameTime("20261022-152614-9"));
    try tst.expectEqual(@as(?i64, null), parseStamp("yesterday"));
    const c = civil(1792682774);
    try tst.expectEqual(Civil{ .y = 2026, .mo = 10, .d = 22, .h = 15, .mi = 26, .sec = 14 }, c);
    try tst.expectEqual(Civil{ .y = 2024, .mo = 2, .d = 29, .h = 0, .mi = 0, .sec = 0 }, civil(daysFromCivil(2024, 2, 29) * 86400));
    var b: [24]u8 = undefined;
    try tst.expectEqualStrings("850ms", fmtDur(850, &b));
    try tst.expectEqualStrings("12.3s", fmtDur(12_345, &b));
    try tst.expectEqualStrings("4m05s", fmtDur(245_000, &b));
    try tst.expectEqualStrings("2h07m", fmtDur(7_650_000, &b));
    try tst.expectEqualStrings("3d04h", fmtDur(273_600_000, &b));
}

test "time zone: POSIX rules north and south, fixed offsets, a day's start" {
    var z = Zone{};
    z.rule = Zone.parseRule("CST6CDT,M3.2.0,M11.1.0").?;
    // 2026: CDT from Mar 8 02:00 CST (08:00 UTC) to Nov 1 02:00 CDT (07:00 UTC)
    try tst.expectEqual(@as(i64, -6 * 3600), z.offset(@divFloor(parseStamp("2026-03-08T07:59:59Z").?, 1000)));
    try tst.expectEqual(@as(i64, -5 * 3600), z.offset(@divFloor(parseStamp("2026-03-08T08:00:00Z").?, 1000)));
    try tst.expectEqual(@as(i64, -5 * 3600), z.offset(@divFloor(parseStamp("2026-11-01T06:59:59Z").?, 1000)));
    try tst.expectEqual(@as(i64, -6 * 3600), z.offset(@divFloor(parseStamp("2026-11-01T07:00:00Z").?, 1000)));
    var b: [32]u8 = undefined;
    try tst.expectEqualStrings("2026-12-12 09:43:34", z.fmt(parseStamp("2026-12-12T15:43:34.964Z").?, true, &b));
    try tst.expectEqualStrings("-06:00", z.name(parseStamp("2026-12-12T15:43:34Z").?, &b));
    try tst.expectEqual(@divFloor(parseStamp("2026-12-12T06:00:00Z").?, 1000), z.dayStart(2026, 12, 12));
    z.rule = Zone.parseRule("CET-1CEST,M3.5.0,M10.5.0/3").?; // last Sunday of March 01:00 UTC to last Sunday of October 01:00 UTC
    try tst.expectEqual(@as(i64, 3600), z.offset(@divFloor(parseStamp("2026-03-29T00:59:59Z").?, 1000)));
    try tst.expectEqual(@as(i64, 7200), z.offset(@divFloor(parseStamp("2026-03-29T01:00:00Z").?, 1000)));
    try tst.expectEqual(@as(i64, 3600), z.offset(@divFloor(parseStamp("2026-10-25T01:00:00Z").?, 1000)));
    z.rule = Zone.parseRule("AEST-10AEDT,M10.1.0,M4.1.0/3").?; // summer over the new year
    try tst.expectEqual(@as(i64, 11 * 3600), z.offset(@divFloor(parseStamp("2026-01-15T00:00:00Z").?, 1000)));
    try tst.expectEqual(@as(i64, 10 * 3600), z.offset(@divFloor(parseStamp("2026-07-15T00:00:00Z").?, 1000)));
    z.rule = Zone.parseRule("<+0530>-5:30").?;
    try tst.expectEqual(@as(i64, 19800), z.offset(0));
    z.rule = Zone.parseRule("UTC0").?;
    try tst.expectEqualStrings("UTC", z.name(0, &b));
    try tst.expect(Zone.parseRule("America/Chicago") == null);
    try tst.expect(Zone.parseRule("no") == null);
    for ([_][]const u8{ "AAA9999999999999999", "AAA168", "AAA5:60", "AAA5BBB,M3.2.0/999999999999999999,M11.1.0", "AAA5BBB,J9000000000000000000,M11.1.0", "AAA5BBB,J0,J9", "AAA5BBB,366,9" }) |rule| try tst.expect(Zone.parseRule(rule) == null);
    try tst.expect(Zone.parseRule("AAA24BBB23:59:59,J365/167,0/-167") != null);
}

test "time zone: a zone file's transitions and footer agree with its rule" {
    var z = Zone{};
    if (!z.file("/usr/share/zoneinfo/America/Chicago")) return; // no zone files here
    try tst.expectEqual(@as(i64, -6 * 3600), z.offset(@divFloor(parseStamp("2026-12-12T15:43:34Z").?, 1000)));
    try tst.expectEqual(@as(i64, -5 * 3600), z.offset(@divFloor(parseStamp("2026-07-04T12:00:00Z").?, 1000)));
    try tst.expectEqual(@as(i64, -5 * 3600), z.offset(@divFloor(parseStamp("2040-07-04T12:00:00Z").?, 1000))); // past the last transition: the footer
    try tst.expectEqual(@as(i64, -5 * 3600), z.offset(@divFloor(parseStamp("1999-07-04T12:00:00Z").?, 1000)));
    try tst.expectEqual(@as(i64, -6 * 3600), z.offset(@divFloor(parseStamp("1999-01-04T12:00:00Z").?, 1000)));
}

test "a question about a waiting call leaves the call its result, and its time is the approval's" {
    const text =
        \\{"awl":"0.1.0","model":"m1","cwd":"/p"}
        \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","how":"new","ui":"tui","model":"m1"}
        \\{"awl":"prompt","t":"2026-12-12T10:00:00.000Z","by":"user"}
        \\{"role":"user","content":"go"}
        \\{"awl":"request","t":"2026-12-12T10:00:00.000Z","ms":100,"ttft_ms":50,"last_ms":90,"model":"m1","in":10,"out":5,"cached":0}
        \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make\"}"}}]}
        \\{"awl":"request","t":"2026-12-12T10:00:01.000Z","ms":700,"ttft_ms":300,"last_ms":600,"model":"m1","purpose":"ask","in":20,"out":7,"cached":10}
        \\{"awl":"approval","t":"2026-12-12T10:00:00.100Z","ms":2000,"for":"command","answer":"yes","by":"user","asked":1}
        \\{"awl":"tool","t":"2026-12-12T10:00:00.100Z","ms":2100,"tool":"bash","id":"a","status":"ok","exit":0,"by":"user"}
        \\{"role":"tool","tool_call_id":"a","content":"built"}
        \\{"awl":"end","t":"2026-12-12T10:00:02.200Z","outcome":"done","ms":2200}
    ;
    var rd: Reader = undefined;
    rd.init(text);
    defer rd.deinit();
    var z = Zone{};
    var o = Buf.init(1 << 20);
    defer o.free();
    var st = Stats{};
    var day: i64 = std.math.minInt(i64);
    while (rd.next()) |e| {
        st.add(&e, rd.fba.allocator());
        timeline(&o, &e, &st, .{ .zone = &z }, &day, rd.fba.allocator());
        if (e.kind == .tool) try tst.expectEqualStrings("ok built", try std.fmt.allocPrint(rd.fba.allocator(), "{s} {s}", .{ e.status, e.text }));
    }
    try tst.expectEqual(@as(usize, 1), st.tools);
    try tst.expectEqual(@as(usize, 0), st.unfinished);
    try tst.expectEqual([_]u64{ 100, 2100, 2000, 30, 12 }, [_]u64{ st.model_ms, st.tool_ms, st.asked_ms, st.in, st.out });
    try tst.expect(std.mem.indexOf(u8, o.items(), "the user asked the model about the request below") != null);
}

const fixture =
    \\{"awl":"0.1.0","model":"m1","cwd":"/home/u/proj"}
    \\{"awl":"start","t":"2026-12-11T23:59:58.000Z","how":"new","version":"0.1.0","commit":"8d7c9ae","pid":42,"ui":"tui","endpoint":"http://127.0.0.1:8080/v1","model":"m1","mode":"ask","sandbox":"on","network":"ask","context":"fresh","window":0,"system_bytes":5000,"git_branch":"main","git_commit":"16c56bf"}
    \\{"awl":"prompt","t":"2026-12-11T23:59:59.000Z","by":"user"}
    \\{"role":"user","content":"fix the tests"}
    \\{"awl":"request","t":"2026-12-11T23:59:59.100Z","ms":1500,"ttft_ms":700,"model":"m1","in":1200,"out":40,"cached":1000}
    \\{"role":"assistant","content":"On it.","reasoning_content":"one\ntwo\nthree\nfour\nfive","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make test\"}"}},{"id":"b","type":"function","function":{"name":"write","arguments":"{\"path\":\"a.txt\",\"content\":\"x\"}"}},{"id":"c","type":"function","function":{"name":"bash","arguments":"{\"command\":\"curl example.com\",\"network\":true}"}}]}
    \\{"awl":"approval","t":"2026-12-12T00:00:01.000Z","ms":2500,"for":"command","answer":"prefix","by":"user","prefix":"make"}
    \\{"awl":"tool","t":"2026-12-12T00:00:01.000Z","ms":2900,"tool":"bash","status":"failed","exit":2,"by":"user"}
    \\{"role":"tool","tool_call_id":"a","content":"FAIL\n[exit 2]"}
    \\{"awl":"approval","t":"2026-12-12T00:00:04.000Z","ms":900,"for":"file","answer":"always","by":"user"}
    \\{"awl":"mode","t":"2026-12-12T00:00:04.900Z","mode":"auto","by":"approval"}
    \\{"awl":"tool","t":"2026-12-12T00:00:04.000Z","ms":901,"tool":"write","status":"ok","by":"user"}
    \\{"role":"tool","tool_call_id":"b","content":"wrote 1 bytes to a.txt"}
    \\{"awl":"approval","t":"2026-12-12T00:00:05.000Z","ms":700,"for":"network","answer":"no","by":"user"}
    \\{"awl":"tool","t":"2026-12-12T00:00:05.000Z","ms":700,"tool":"bash","status":"declined","by":"user"}
    \\{"role":"tool","tool_call_id":"c","content":"The user declined network access for this command. Do without it, or ask the user."}
    \\{"awl":"request","t":"2026-12-12T00:00:06.000Z","ms":300,"model":"m1","error":"Status","http":500,"detail":"boom"}
    \\{"awl":"context","t":"2026-12-12T00:00:06.400Z","action":"reset","dropped":12,"tokens":20000}
    \\{"awl":"request","t":"2026-12-12T00:00:06.500Z","ms":800,"ttft_ms":600,"model":"m2","in":300,"out":5,"cached":0}
    \\{"role":"assistant","content":"Done."}
    \\{"awl":"end","t":"2026-12-12T00:00:07.300Z","outcome":"done","ms":8300}
    \\{"role":"user","content":"tor
;

test "reader and timeline: a recorded session, as text" {
    var z = Zone{};
    var rd: Reader = undefined;
    rd.init(fixture);
    defer rd.deinit();
    var o = Buf.init(1 << 20);
    defer o.free();
    var st = Stats{};
    var day: i64 = std.math.minInt(i64);
    const opts = Opts{ .zone = &z };
    while (rd.next()) |e| {
        st.add(&e, rd.fba.allocator());
        timeline(&o, &e, &st, opts, &day, rd.fba.allocator());
    }
    footer(&o, &st, opts);
    try tst.expectEqualStrings(
        \\23:59:58  awl 0.1.0 (8d7c9ae) started · tui · mode ask · sandbox on · network ask
        \\          model m1 at http://127.0.0.1:8080/v1
        \\          git main 16c56bf
        \\
        \\23:59:59  you
        \\    fix the tests
        \\
        \\23:59:59  m1 · 1.5s (first token 700ms, 48 tok/s) · ↑1.2k ↓40 (1.0k cached)
        \\    thinking: one
        \\    two
        \\    three
        \\    … 2 more lines (--full)
        \\    On it.
        \\
        \\── 2026-12-12 ──
        \\
        \\00:00:01  asked the user: run this command? yes, and always for `make` · after 2.5s
        \\
        \\00:00:01  bash make test · FAILED exit 2 · 2.9s · allowed by the user
        \\    FAIL
        \\    [exit 2]
        \\
        \\00:00:04  asked the user: change this file? yes, and all from now on · after 900ms
        \\
        \\00:00:04  mode is now auto (changed by the answer above)
        \\
        \\00:00:04  write a.txt · ok · 901ms · allowed by the user
        \\    wrote 1 bytes to a.txt
        \\
        \\00:00:05  asked the user: give this command the network? NO · after 700ms
        \\
        \\00:00:05  bash curl example.com · DECLINED by the user · 700ms
        \\    The user declined network access for this command. Do without it, or ask the user.
        \\
        \\00:00:06  model request failed: Status 500 (boom) · 300ms
        \\
        \\00:00:06  context reset: 12 older messages dropped from what the model is sent (about 20.0k tokens now); they stay in this file
        \\
        \\00:00:06  m2 · 800ms (first token 600ms, 20 tok/s) · ↑300 ↓5
        \\    Done.
        \\
        \\00:00:07  run finished · 8.3s · ↑1.5k ↓45
        \\
        \\summary
        \\  commands run: 1 (1 failed)
        \\  refused: 0 · declined by the user: 1
        \\  approvals: 2 yes, 1 no · network approvals: 0
        \\  files written: 1 (a.txt)
        \\  totals: 1 prompt, 3 tool calls, 3 model requests, ↑1.5k ↓45 tokens (1.0k cached), worked 8.3s, 1 context reset
        \\  time: model 2.6s (1.3s to first tokens) · tools 4.5s (4.1s waiting for you) · other 1.1s
        \\
    , o.items());
    // the list's line for it
    o.reset();
    row(&o, opts, 7, &st, st.start, st.last);
    try tst.expectEqualStrings("   7  2026-12-11 23:59  9.3s    proj              m2                      1     3     1    1.5k  fix the tests  [1 failed, 1 declined]\n", o.items());
}

test "what /approve safe ran is no approval of the user's: counted apart, and in no group of --approvals" {
    const text =
        \\{"awl":"0.1.0","model":"m1","cwd":"/p"}
        \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","how":"new","version":"0.1.0","commit":"abc","pid":1,"ui":"tui","endpoint":"http://h","model":"m1","mode":"auto","sandbox":"on","network":"ask"}
        \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"git fetch\",\"network\":true}"}}]}
        \\{"awl":"tool","t":"2026-12-12T10:00:01.000Z","ms":9,"tool":"bash","id":"a","status":"ok","net":true,"by":"safe"}
        \\{"role":"tool","tool_call_id":"a","content":"(no output)"}
        \\
    ;
    var z = Zone{};
    var rd: Reader = undefined;
    rd.init(text);
    defer rd.deinit();
    var o = Buf.init(1 << 16);
    defer o.free();
    var st = Stats{};
    var day: i64 = std.math.minInt(i64);
    const opts = Opts{ .zone = &z };
    while (rd.next()) |e| {
        st.add(&e, rd.fba.allocator());
        timeline(&o, &e, &st, opts, &day, rd.fba.allocator());
    }
    footer(&o, &st, opts);
    for ([_][]const u8{ "allowed by /approve safe\n", "approvals: 0 yes, 0 no · network approvals: 0 · run by /approve safe, nobody asked: 1\n" }) |x| try tst.expect(std.mem.indexOf(u8, o.items(), x) != null);
    try tst.expect(std.mem.indexOf(u8, o.items(), "allowed by the user") == null);
    var arena = std.heap.ArenaAllocator.init(tst.allocator);
    defer arena.deinit();
    var rep = Approvals{ .a = arena.allocator() };
    rep.add(text);
    try tst.expectEqual(@as(usize, 0), rep.n);
}

test "timeline: a model switch names from, to and step" {
    const text =
        \\{"awl":"0.1.0","model":"m1","cwd":"/p"}
        \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","how":"new","version":"0.1.0","commit":"abc","pid":1,"ui":"tui","endpoint":"http://h","model":"m1","mode":"auto","sandbox":"on","network":"ask"}
        \\{"awl":"model","t":"2026-12-12T10:00:01.000Z","from":"m1","to":"m2","step":2}
        \\
    ;
    var z = Zone{};
    var rd: Reader = undefined;
    rd.init(text);
    defer rd.deinit();
    var o = Buf.init(1 << 16);
    defer o.free();
    var st = Stats{};
    var day: i64 = std.math.minInt(i64);
    const opts = Opts{ .zone = &z };
    while (rd.next()) |e| {
        st.add(&e, rd.fba.allocator());
        timeline(&o, &e, &st, opts, &day, rd.fba.allocator());
    }
    try tst.expect(std.mem.indexOf(u8, o.items(), "model m1 to m2 at step 2") != null);
    try tst.expectEqualStrings("m2", st.model);
}

test "timeline: a run's end shows what awl added to the answer line by line, and passes over an older awl's counts of doubts" {
    const text =
        \\{"awl":"0.1.0","model":"m1","cwd":"/p"}
        \\{"awl":"end","t":"2026-12-12T10:00:05.000Z","outcome":"done","ms":5,"doubts_settled":2,"doubts_guessed":1,"doubts_open":0,"added":"Not settled:\n- blanks \u001b[2Jstay"}
    ;
    for ([_]bool{ true, false }) |clean| {
        var o = Buf.init(1 << 16);
        defer o.free();
        var z = Zone{};
        var rd: Reader = undefined;
        rd.init(text);
        defer rd.deinit();
        rd.clean = clean;
        var st = Stats{};
        var day: i64 = std.math.minInt(i64);
        while (rd.next()) |e| {
            st.add(&e, rd.fba.allocator());
            timeline(&o, &e, &st, .{ .zone = &z }, &day, rd.fba.allocator());
        }
        try tst.expectEqualStrings(o.items()[std.mem.indexOf(u8, o.items(), "10:00:05").?..],
            \\10:00:05  run finished · 5ms
            \\          Not settled:
            \\          - blanks  [2Jstay
            \\
            \\
        );
    }
}

test "timeline: an effort change names from, to and step, an empty to as default" {
    const text =
        \\{"awl":"0.1.0","model":"m1","cwd":"/p"}
        \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","how":"new","version":"0.1.0","commit":"abc","pid":1,"ui":"tui","endpoint":"http://h","model":"m1","mode":"auto","sandbox":"on","network":"ask"}
        \\{"awl":"effort","t":"2026-12-12T10:00:01.000Z","from":"low","to":"high","step":2}
        \\{"awl":"effort","t":"2026-12-12T10:00:02.000Z","from":"high","to":"","step":3}
        \\
    ;
    var z = Zone{};
    var rd: Reader = undefined;
    rd.init(text);
    defer rd.deinit();
    var o = Buf.init(1 << 16);
    defer o.free();
    var st = Stats{};
    var day: i64 = std.math.minInt(i64);
    const opts = Opts{ .zone = &z };
    while (rd.next()) |e| {
        st.add(&e, rd.fba.allocator());
        timeline(&o, &e, &st, opts, &day, rd.fba.allocator());
    }
    try tst.expect(std.mem.indexOf(u8, o.items(), "effort low to high at step 2") != null);
    try tst.expect(std.mem.indexOf(u8, o.items(), "effort high to default at step 3") != null);
}

test "reader: awl stopped mid-run: the calls without a result are shown, and that no end was recorded" {
    // killed while the first of two calls ran; resumed later; killed again after a call's record, before its result
    const text =
        \\{"awl":"0.1.0","model":"m","cwd":"/p"}
        \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","how":"new","version":"0.1.0","commit":"abc","pid":1,"ui":"tui","endpoint":"http://h","model":"m","mode":"auto","sandbox":"on","network":"ask"}
        \\{"awl":"prompt","t":"2026-12-12T10:00:01.000Z","by":"user"}
        \\{"role":"user","content":"deploy"}
        \\{"awl":"request","t":"2026-12-12T10:00:01.000Z","ms":500,"model":"m","in":10,"out":2,"cached":0}
        \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make deploy\"}"}},{"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"echo after\"}"}}]}
        \\{"awl":"start","t":"2026-12-12T11:00:00.000Z","how":"resume","version":"0.1.0","commit":"abc","pid":2,"ui":"print","endpoint":"http://h","model":"m","mode":"auto","sandbox":"on","network":"ask"}
        \\{"awl":"prompt","t":"2026-12-12T11:00:00.000Z","by":"user"}
        \\{"role":"user","content":"again"}
        \\{"awl":"request","t":"2026-12-12T11:00:00.000Z","ms":500,"model":"m","in":10,"out":2,"cached":0}
        \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make deploy\"}"}}]}
        \\{"awl":"tool","t":"2026-12-12T11:00:01.000Z","ms":900,"tool":"bash","status":"failed","exit":2,"by":"mode"}
        \\{"role":"tool","tool_call_id":"a","content":"torn by a cra
    ;
    var z = Zone{};
    var rd: Reader = undefined;
    rd.init(text);
    defer rd.deinit();
    var o = Buf.init(1 << 20);
    defer o.free();
    var st = Stats{};
    var day: i64 = std.math.minInt(i64);
    const opts = Opts{ .zone = &z };
    var js = Buf.init(1 << 20);
    defer js.free();
    while (rd.next()) |e| {
        st.add(&e, rd.fba.allocator());
        if (e.kind == .tool) jsonEvent(&js, &e);
        if (e.kind == .tool or (e.kind == .start and st.was_open)) timeline(&o, &e, &st, opts, &day, rd.fba.allocator());
    }
    try tst.expect(st.run_open);
    try tst.expectEqualStrings(
        \\--:--:--  bash make deploy · NO RESULT: awl was stopped before this finished, or is still running it
        \\
        \\--:--:--  bash echo after · NO RESULT: awl was stopped before this finished, or is still running it
        \\
        \\          no end recorded for this run: awl was stopped here (killed, its terminal closed), or is still running
        \\
        \\11:00:00  awl 0.1.0 (abc) resumed the session · print · mode auto · sandbox on · network ask
        \\          model m at http://h
        \\
        \\11:00:01  bash make deploy · FAILED exit 2 · 900ms · allowed by the mode
        \\
        \\
    , o.items());
    try tst.expectEqualStrings(
        \\{"type":"tool","t":null,"tool":"bash","status":"unfinished","arguments":"{\"command\":\"make deploy\"}","output":""}
        \\{"type":"tool","t":null,"tool":"bash","status":"unfinished","arguments":"{\"command\":\"echo after\"}","output":""}
        \\{"type":"tool","t":"2026-12-12T11:00:01.000Z","ms":900,"tool":"bash","status":"failed","exit":2,"by":"mode","arguments":"{\"command\":\"make deploy\"}","output":""}
        \\
    , js.items());
    try tst.expectEqual(@as(usize, 2), st.unfinished);
    try tst.expectEqual(@as(usize, 1), st.no_end); // the first run; the last one is still open, and counted by the caller
    try tst.expectEqual(@as(usize, 1), st.commands);
    o.reset();
    st.no_end += 1;
    row(&o, opts, 1, &st, st.start, st.last);
    try tst.expectEqualStrings("   1  2026-12-12 10:00  1h00m   p                 m                       2     3     0      24  deploy  [1 failed, stopped mid-run]\n", o.items());
}

/// The summary's time line and the JSON row's time fields of a session, as `awl log` prints them.
fn timeOf(text: []const u8, js: *Buf) ![]const u8 {
    var z = Zone{};
    var rd: Reader = undefined;
    rd.init(text);
    defer rd.deinit();
    var st = Stats{};
    while (rd.next()) |e| st.add(&e, rd.fba.allocator());
    if (st.run_open) st.no_end += 1;
    var o = Buf.init(1 << 16);
    defer o.free();
    footer(&o, &st, .{ .zone = &z });
    jsonRow(js, "s", "/p", &st, st.start, st.last);
    const s = o.items();
    const at = std.mem.indexOf(u8, s, "\n  time: ") orelse return error.NoTimeLine;
    return std.testing.allocator.dupe(u8, s[at + 3 .. s.len - 1]);
}

test "summary time: retry waits have their own bucket; a missing first token is unknown, not 0; a run with no end leaves other unknown" {
    const head =
        \\{"awl":"0.1.0","model":"m","cwd":"/p"}
        \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","how":"new","version":"0.1.0","commit":"abc","pid":1,"ui":"print","endpoint":"http://h","model":"m","mode":"auto","sandbox":"on","network":"ask"}
        \\{"awl":"prompt","t":"2026-12-12T10:00:00.000Z","by":"user"}
        \\{"role":"user","content":"go"}
        \\
    ;
    const cases = [_][3][]const u8{
        // two 429s, waits of 1 s and 2 s, then a reply
        .{
            head ++
                \\{"awl":"request","t":"2026-12-12T10:00:00.000Z","ms":20,"model":"m","error":"Status","http":429,"detail":"slow down"}
                \\{"awl":"request","t":"2026-12-12T10:00:01.020Z","ms":20,"model":"m","error":"Status","http":429,"detail":"slow down"}
                \\{"awl":"request","t":"2026-12-12T10:00:03.040Z","ms":300,"ttft_ms":200,"last_ms":290,"model":"m","in":9,"out":5,"cached":0}
                \\{"role":"assistant","content":"hi"}
                \\{"awl":"end","t":"2026-12-12T10:00:03.344Z","outcome":"done","ms":3344}
            ,
            "time: model 340ms (200ms to first tokens) · tools 0ms (0ms waiting for you) · retry waits 3.0s · other 4ms",
            "\"worked_ms\":3344,\"model_ms\":340,\"first_token_ms\":200,\"tool_ms\":0,\"approval_ms\":0,\"retry_ms\":3000,\"other_ms\":4,",
        },
        // recorded before ttft_ms: the wait is not known
        .{
            head ++
                \\{"awl":"request","t":"2026-12-12T10:00:00.000Z","ms":1101,"model":"m","in":9,"out":5,"cached":0}
                \\{"role":"assistant","content":"hi"}
                \\{"awl":"end","t":"2026-12-12T10:00:01.110Z","outcome":"done","ms":1110}
            ,
            "time: model 1.1s (first tokens unknown) · tools 0ms (0ms waiting for you) · other 9ms",
            "\"worked_ms\":1110,\"model_ms\":1101,\"first_token_ms\":null,\"tool_ms\":0,\"approval_ms\":0,\"retry_ms\":0,\"other_ms\":9,",
        },
        // an empty reply (no token arrived: ttft_ms null) leaves the other replies' first tokens known
        .{
            head ++
                \\{"awl":"request","t":"2026-12-12T10:00:00.000Z","ms":301,"ttft_ms":null,"model":"m","in":9,"out":0,"cached":0}
                \\{"awl":"request","t":"2026-12-12T10:00:00.301Z","ms":300,"ttft_ms":200,"last_ms":290,"model":"m","in":9,"out":5,"cached":0}
                \\{"role":"assistant","content":"hi"}
                \\{"awl":"end","t":"2026-12-12T10:00:00.610Z","outcome":"done","ms":610}
            ,
            "time: model 601ms (200ms to first tokens) · tools 0ms (0ms waiting for you) · other 9ms",
            "\"worked_ms\":610,\"model_ms\":601,\"first_token_ms\":200,\"tool_ms\":0,\"approval_ms\":0,\"retry_ms\":0,\"other_ms\":9,",
        },
        // killed during a call, resumed: the first run's time is not in worked; hidden reasoning: first visible
        .{
            head ++
                \\{"awl":"request","t":"2026-12-12T10:00:00.000Z","ms":1500,"ttft_ms":1400,"last_ms":1490,"model":"m","in":9,"out":5,"cached":0}
                \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"sleep 30\"}"}}]}
                \\{"awl":"start","t":"2026-12-12T10:00:04.000Z","how":"resume","version":"0.1.0","commit":"abc","pid":2,"ui":"print","endpoint":"http://h","model":"m","mode":"auto","sandbox":"on","network":"ask"}
                \\{"awl":"prompt","t":"2026-12-12T10:00:04.000Z","by":"user"}
                \\{"role":"user","content":"again"}
                \\{"awl":"request","t":"2026-12-12T10:00:04.000Z","ms":200,"ttft_ms":150,"last_ms":190,"model":"m","in":9,"out":50,"cached":0,"reasoning_tokens":45,"reasoning_hidden":true}
                \\{"role":"assistant","content":"hi"}
                \\{"awl":"end","t":"2026-12-12T10:00:04.200Z","outcome":"done","ms":200}
            ,
            "time: model 1.7s (1.5s to first visible tokens) · tools 0ms (0ms waiting for you) · other unknown (1 run with no end)",
            "\"worked_ms\":200,\"model_ms\":1700,\"first_token_ms\":1550,\"tool_ms\":0,\"approval_ms\":0,\"retry_ms\":0,\"other_ms\":null,",
        },
        // /compact between runs: its summary request (and its retry wait) is outside every run, so not in worked or model
        .{
            head ++
                \\{"awl":"request","t":"2026-12-12T10:00:00.000Z","ms":200,"ttft_ms":200,"last_ms":200,"model":"m","in":9,"out":5,"cached":0}
                \\{"role":"assistant","content":"hi"}
                \\{"awl":"end","t":"2026-12-12T10:00:00.201Z","outcome":"done","ms":201}
                \\{"awl":"request","t":"2026-12-12T10:00:01.000Z","ms":20,"model":"m","purpose":"summary","error":"Status","http":503,"detail":"busy"}
                \\{"awl":"request","t":"2026-12-12T10:00:02.020Z","ms":3000,"ttft_ms":3000,"last_ms":3000,"model":"m","purpose":"summary","in":9,"out":5,"cached":0}
                \\{"awl":"prompt","t":"2026-12-12T10:00:06.000Z","by":"user"}
                \\{"role":"user","content":"third"}
                \\{"awl":"request","t":"2026-12-12T10:00:06.000Z","ms":200,"ttft_ms":200,"last_ms":200,"model":"m","in":9,"out":5,"cached":0}
                \\{"role":"assistant","content":"x"}
                \\{"awl":"end","t":"2026-12-12T10:00:06.201Z","outcome":"done","ms":201}
            ,
            "time: model 400ms (400ms to first tokens) · tools 0ms (0ms waiting for you) · other 2ms\n  outside runs: /compact summaries 4.0s",
            "\"worked_ms\":402,\"model_ms\":400,\"first_token_ms\":400,\"tool_ms\":0,\"approval_ms\":0,\"retry_ms\":0,\"other_ms\":2,\"compact_ms\":4020,",
        },
    };
    for (cases) |c| {
        var js = Buf.init(1 << 16);
        defer js.free();
        const line = try timeOf(c[0], &js);
        defer std.testing.allocator.free(line);
        try std.testing.expectEqualStrings(c[1], line);
        if (std.mem.indexOf(u8, js.items(), c[2]) == null) {
            std.debug.print("{s}\n", .{js.items()});
            return error.TestExpectedEqual;
        }
    }
}

test "a count or time too large in two records: the sums and the speed are still numbers" {
    const huge = "18446744073709551615";
    const times = "\"ms\":" ++ huge ++ ",\"ttft_ms\":" ++ huge ++ ",\"last_ms\":" ++ huge;
    const tokens = "\"in\":" ++ huge ++ ",\"out\":" ++ huge ++ ",\"cached\":" ++ huge;
    const request = "{\"awl\":\"request\",\"t\":\"2026-12-12T10:00:00.000Z\"," ++ times ++ ",\"model\":\"m\"," ++ tokens;
    const at = ",\"t\":\"2026-12-12T10:00:00.000Z\",\"ms\":" ++ huge;
    const run = request ++ ",\"error\":\"Status\",\"http\":429}\n" ++ request ++ ",\"purpose\":\"ask\"}\n" ++
        "{\"awl\":\"approval\"" ++ at ++ ",\"for\":\"command\",\"answer\":\"yes\",\"by\":\"user\"}\n" ++
        "{\"awl\":\"tool\"" ++ at ++ ",\"tool\":\"bash\",\"id\":\"a\",\"status\":\"ok\",\"then\":1}\n" ++
        "{\"awl\":\"end\"" ++ at ++ ",\"outcome\":\"done\"}\n" ++ request ++ ",\"purpose\":\"summary\"}\n";
    var js = Buf.init(1 << 16);
    defer js.free();
    tst.allocator.free(try timeOf("{\"awl\":\"0.1.0\",\"model\":\"m\",\"cwd\":\"/p\"}\n" ++ run ** 2, &js));
    for ([_][]const u8{
        ",\"tokens_in\":6597069766656,\"tokens_out\":6597069766656,\"tokens_cached\":6597069766656,",
        ",\"worked_ms\":2199023255552,\"model_ms\":2199023255552,\"first_token_ms\":2199023255552,\"tool_ms\":2199023255552,\"approval_ms\":2199023255552,",
        ",\"compact_ms\":2199023255552,",
    }) |want| try tst.expect(std.mem.indexOf(u8, js.items(), want) != null);
    var region = Buf.init(1 << 20);
    defer region.free();
    _ = region.extend(0);
    var fba = std.heap.FixedBufferAllocator.init(region.base.?[0..region.cap]);
    var rep = Approvals{ .a = fba.allocator() };
    rep.add(run ** 2);
    try tst.expectEqual(2 << 40, rep.wait_ms);
}

test "reader: a session from before records reads the same, with no times and statuses read off the results" {
    const old =
        \\{"awl":"0.1.0","model":"m","cwd":"/p"}
        \\{"role":"user","content":"[The user ran /undo.]\n\ngo"}
        \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"false\"}"}},{"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"curl x\",\"network\":true}"}},{"id":"c","type":"function","function":{"name":"read","arguments":"{\"path\":\"a\"}"}},{"id":"d","type":"function","function":{"name":"edit","arguments":"{\"path\":\"a\"}"}}]}
        \\{"role":"tool","tool_call_id":"a","content":"\n[exit 1]\n[time 0s]"}
        \\{"role":"tool","tool_call_id":"b","content":"not run: the network is off in the sandbox"}
        \\{"role":"tool","tool_call_id":"c","content":"1→x"}
        \\{"role":"tool","tool_call_id":"d","content":"edited a at line 1 (-1 +1 lines)"}
        \\{"role":"assistant","content":"ok"}
    ;
    var z = Zone{};
    var rd: Reader = undefined;
    rd.init(old);
    defer rd.deinit();
    var o = Buf.init(1 << 20);
    defer o.free();
    var j = Buf.init(1 << 20);
    defer j.free();
    var st = Stats{};
    var day: i64 = std.math.minInt(i64);
    while (rd.next()) |e| {
        st.add(&e, rd.fba.allocator());
        timeline(&o, &e, &st, .{ .zone = &z }, &day, rd.fba.allocator());
        jsonEvent(&j, &e);
    }
    footer(&o, &st, .{ .zone = &z });
    try tst.expectEqualStrings(
        \\--:--:--  you
        \\    [The user ran /undo.]
        \\
        \\    go
        \\
        \\--:--:--  model
        \\
        \\--:--:--  bash false · FAILED exit 1
        \\    [exit 1]
        \\    [time 0s]
        \\
        \\--:--:--  bash curl x · REFUSED by awl
        \\    not run: the network is off in the sandbox
        \\
        \\--:--:--  read a · status not recorded
        \\    1→x
        \\
        \\--:--:--  edit a · ok
        \\    edited a at line 1 (-1 +1 lines)
        \\
        \\--:--:--  model
        \\    ok
        \\
        \\summary
        \\  commands run: 1 (1 failed)
        \\  refused: 1 · declined by the user: 0
        \\  approvals: 0 yes, 0 no · network approvals: 0
        \\  files written: 1 (a)
        \\  totals: 1 prompt, 4 tool calls (times, tokens and approvals were not recorded: this session is from before awl kept them)
        \\
    , o.items());
    try tst.expectEqualStrings("go", st.first_prompt);
    try tst.expectEqualStrings(
        \\{"type":"session","awl":"0.1.0","model":"m","cwd":"/p"}
        \\{"type":"prompt","t":null,"text":"[The user ran /undo.]\n\ngo"}
        \\{"type":"reply","t":null,"text":"","reasoning":"","calls":[{"name":"bash","arguments":"{\"command\":\"false\"}"},{"name":"bash","arguments":"{\"command\":\"curl x\",\"network\":true}"},{"name":"read","arguments":"{\"path\":\"a\"}"},{"name":"edit","arguments":"{\"path\":\"a\"}"}]}
        \\{"type":"tool","t":null,"tool":"bash","status":"failed","exit":1,"arguments":"{\"command\":\"false\"}","output":"\n[exit 1]\n[time 0s]"}
        \\{"type":"tool","t":null,"tool":"bash","status":"refused","arguments":"{\"command\":\"curl x\",\"network\":true}","output":"not run: the network is off in the sandbox"}
        \\{"type":"tool","t":null,"tool":"read","status":null,"arguments":"{\"path\":\"a\"}","output":"1→x"}
        \\{"type":"tool","t":null,"tool":"edit","status":"ok","arguments":"{\"path\":\"a\"}","output":"edited a at line 1 (-1 +1 lines)"}
        \\{"type":"reply","t":null,"text":"ok","reasoning":"","calls":[]}
        \\
    , j.items());
}

test "json events: a record's fields, then the message's" {
    var rd: Reader = undefined;
    rd.init(fixture);
    defer rd.deinit();
    var j = Buf.init(1 << 20);
    defer j.free();
    var n: usize = 0;
    while (rd.next()) |e| : (n += 1) if (n == 2 or n == 5 or n == 11) jsonEvent(&j, &e);
    try tst.expectEqualStrings(
        \\{"type":"prompt","t":"2026-12-11T23:59:59.000Z","by":"user","text":"fix the tests"}
        \\{"type":"tool","t":"2026-12-12T00:00:01.000Z","ms":2900,"tool":"bash","status":"failed","exit":2,"by":"user","arguments":"{\"command\":\"make test\"}","output":"FAIL\n[exit 2]"}
        \\{"type":"request","t":"2026-12-12T00:00:06.000Z","ms":300,"model":"m1","error":"Status","http":500,"detail":"boom"}
        \\
    , j.items());
}

test "record fields: strings with escapes, numbers, flags, a torn record" {
    var region = Buf.init(1 << 16);
    defer region.free();
    _ = region.extend(0);
    var fba = std.heap.FixedBufferAllocator.init(region.base.?[0..region.cap]);
    const r = Rec{ .raw = "{\"awl\":\"request\",\"t\":\"2026-12-12T00:00:06.000Z\",\"ms\":300,\"model\":\"a/b\",\"estimated\":true,\"detail\":\"say \\\"no\\\" \\\\ \\n,\\\"x\\\":1}\",\"http\":500}", .mem = &fba };
    try tst.expectEqualStrings("request", r.str("awl"));
    try tst.expectEqual(@as(?u64, 300), r.num("ms"));
    try tst.expectEqual(@as(?u64, 500), r.num("http")); // after a string holding quotes, commas and braces
    try tst.expectEqualStrings("say \"no\" \\ \n,\"x\":1}", r.str("detail"));
    try tst.expect(r.flag("estimated") and !r.flag("ms") and !r.has("x") and r.opt("nope") == null);
    try tst.expectEqual(@as(?u64, null), r.num("model"));
    const torn = Rec{ .raw = "{\"awl\":\"tool\",\"t\":\"2026-12-12T00:00:06.000Z\",\"tool\":\"ba" };
    try tst.expectEqualStrings("tool", torn.str("awl"));
    try tst.expect(!torn.has("tool") and !torn.has("status"));
    try tst.expectEqual(@as(?i64, null), parseStamp("-001-12-12T00:00:06.000Z"));
}

test "scrub: control bytes from a session never reach the terminal; awl's own colors do" {
    var b = "a\x1b]0;title\x07b\x1b[2Jc\x9b31m \xc2\x9b1m\xc3\x9b\u{1f600}\xe6\x9b\xff\x85\r\x00\x7f\t\n\x1b[31mred\x1b[0m\x1b[1m\x1b[2m\x1b[8m\x1b[31".*;
    scrub(&b, false, false);
    try tst.expectEqualStrings("a?]0;title?b?[2Jc?31m ??1m\xc3\x9b\u{1f600}\xe6?\xff????\t\n?[31mred?[0m?[1m?[2m?[8m?[31", &b);
    var c = "\x9bK\x1b[31mred\x1b[0m\x1b[1m\x1b[2m \x1b[8m\x1b[3m\x1b[31;5m\x1b[2J\x1b[31".*;
    scrub(&c, true, true); // the chunk before ended in 0xC2: with this one's first byte, a C1 control
    try tst.expectEqualStrings("?K\x1b[31mred\x1b[0m\x1b[1m\x1b[2m ?[8m?[3m?[31;5m?[2J?[31", &c);
    // a record's strings, for text: on one line
    var fb: [256]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fb);
    const r = Rec{ .raw = "{\"awl\":\"tool\",\"t\":\"x\",\"tool\":\"wr\\u001b[2Jite\\nFORGED\"}", .mem = &fba, .clean = true };
    try tst.expectEqualStrings("wr [2Jite FORGED", r.str("tool"));
}

test "search: letter case ignored, the matching line shown" {
    var z = Zone{};
    var o = Buf.init(1 << 16);
    defer o.free();
    var shown: usize = 0;
    var total: usize = 0;
    matches(&o, .{ .zone = &z }, parseStamp("2026-12-12T00:00:05.000Z"), "output", "first\nrm -rf Build/\nlast RM", "rm", &shown, &total);
    try tst.expectEqualStrings("       00:00:05  output: rm -rf Build/\n       00:00:05  output: last RM\n", o.items());
    try tst.expectEqual(@as(usize, 2), total);
    try tst.expect(find("abc", "d") == null);
}

fn hitsOf(raw: []const u8, needle: []const u8, o: *Buf) usize {
    var text = Buf.init(1 << 20);
    defer text.free();
    text.add(raw);
    if (redact.on) text.truncate(redact.scan(text.items()).len);
    var rd: Reader = undefined;
    rd.init(text.items());
    defer rd.deinit();
    var z = Zone{};
    var shown: usize = 0;
    var total: usize = 0;
    while (rd.next()) |e| search(o, .{ .zone = &z }, &e, needle, &shown, &total);
    return total;
}

test "search: a file is passed over only when the text cannot be in it, and a redacted key is never shown" {
    const key_id = "AKIA" ++ "IOSFODNN7EXAMPLE";
    const secret = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY";
    const token = "ghp_" ++ "A1b2C3d4" ** 5;
    const text = "{\"awl\":\"0.1.0\",\"model\":\"m\",\"cwd\":\"/p\"}\n" ++
        "{\"role\":\"user\",\"content\":\"Fix the B\\u0075ild in src\\/log.zig, caf\u{e9}\"}\n" ++
        "{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"first\\nsecond\",\"tool_calls\":[{\"id\":\"c1\",\"type\":\"function\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"cat k\\\"}\"}}]}\n" ++
        "{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"" ++ token ++ " and " ++ key_id ++ "\"}\n" ++
        "{\"role\":\"user\",\"content\":\"" ++ secret ++ "\"}\n";
    const colored = "{\"role\":\"user\",\"content\":\"Colors \\u001b[1m and " ++ token ++ "\"}\n";
    const Case = struct { file: []const u8, grep: []const u8, lines: usize, read: bool };
    for ([_]Case{
        .{ .file = text, .grep = "build", .lines = 1, .read = true },
        .{ .file = text, .grep = "src/log.zig", .lines = 1, .read = true },
        .{ .file = text, .grep = "caf\u{e9}", .lines = 1, .read = true },
        .{ .file = text, .grep = "\u{e9}", .lines = 1, .read = true },
        .{ .file = text, .grep = "{\"command\":\"cat", .lines = 1, .read = true },
        .{ .file = text, .grep = "redact", .lines = 2, .read = true },
        .{ .file = text, .grep = "[redacted] and [red", .lines = 1, .read = true },
        .{ .file = text, .grep = "ghp_", .lines = 0, .read = true },
        .{ .file = text, .grep = "wjalr", .lines = 0, .read = true },
        .{ .file = text, .grep = "examplekey", .lines = 0, .read = true },
        .{ .file = colored, .grep = "colors", .lines = 1, .read = true },
        .{ .file = colored, .grep = "acted", .lines = 1, .read = true },
        .{ .file = colored, .grep = "\x1b[1m", .lines = 1, .read = true },
        .{ .file = colored, .grep = "\u{e9}", .lines = 0, .read = true },
        .{ .file = colored, .grep = "ghp_", .lines = 0, .read = true },
        .{ .file = colored, .grep = "nosuchtext", .lines = 0, .read = false },
        .{ .file = colored, .grep = "no \"such\" text", .lines = 0, .read = false },
        .{ .file = colored, .grep = "redacted colors", .lines = 0, .read = false },
    }) |c| {
        var o = Buf.init(1 << 16);
        defer o.free();
        errdefer std.debug.print("-g {s}\n", .{c.grep});
        try std.testing.expectEqual(c.lines, hitsOf(c.file, c.grep, &o));
        try std.testing.expectEqual(c.read, mayHoldOnceRedacted(c.file, c.grep));
        for ([_][]const u8{ token, key_id, secret }) |k| try std.testing.expect(std.mem.indexOf(u8, o.items(), k) == null);
    }
}

test "find: the first place, at every offset and length around a block of 32" {
    var hay: [100]u8 = undefined;
    for (1..40) |n| for (0..hay.len - n + 1) |at| {
        @memset(&hay, 'a');
        @memset(hay[at..][0..n], 'B');
        const needle = "b" ** 40;
        try std.testing.expectEqual(@as(?usize, at), find(&hay, needle[0..n]));
        try std.testing.expectEqual(@as(?usize, null), find(&hay, needle[0 .. n + 1]));
        try std.testing.expectEqual(@as(?usize, null), find(hay[0 .. at + n - 1], needle[0..n]));
    };
    try std.testing.expectEqual(@as(?usize, null), find("[@", "{"));
}

test "files written: each once, however many" {
    var st = Stats{};
    var ab: [64][32]u8 = undefined;
    for (0..80) |i| { // 40 files, each written twice
        const a = std.fmt.bufPrint(&ab[i % 40], "{{\"path\":\"f{d}\"}}", .{i % 40}) catch unreachable;
        st.add(&.{ .kind = .tool, .name = "write", .args = a, .status = "ok" }, std.heap.page_allocator);
    }
    var o = Buf.init(1 << 16);
    defer o.free();
    const z = Zone{};
    footer(&o, &st, .{ .zone = &z });
    try tst.expect(std.mem.indexOf(u8, o.items(), "files written: 40 (f0, ") != null);
    try tst.expect(std.mem.indexOf(u8, o.items(), "f31, 8 more)") != null);
}

test "arg: a call written with another harness's names still shows its path and command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a.py", arg("{\"file_path\":\"a.py\"}", "path", a).?);
    try std.testing.expectEqualStrings("ls", arg("{\"cmd\":\"ls\"}", "command", a).?);
    try std.testing.expectEqualStrings("b", arg("{\"file\":\"a\",\"path\":\"b\"}", "path", a).?); // awl's own name first
}

const approvals_tui =
    \\{"awl":"0.1.0","model":"m1","cwd":"/home/u/proj"}
    \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","how":"new","version":"0.1.0","commit":"abc","pid":1,"ui":"tui","endpoint":"http://h","model":"m1","mode":"ask","sandbox":"on","network":"ask"}
    \\{"awl":"prompt","t":"2026-12-12T10:00:01.000Z","by":"user"}
    \\{"role":"user","content":"build"}
    \\{"awl":"request","t":"2026-12-12T10:00:01.000Z","ms":100,"model":"m1","in":10,"out":2,"cached":0}
    \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make test\"}"}},{"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make install\"}"}},{"id":"c","type":"function","function":{"name":"bash","arguments":"{\"command\":\"cargo test\"}"}},{"id":"d","type":"function","function":{"name":"write","arguments":"{\"path\":\"src/a.zig\",\"content\":\"x\"}"}},{"id":"e","type":"function","function":{"name":"write","arguments":"{\"path\":\"src/b.zig\",\"content\":\"y\"}"}},{"id":"f","type":"function","function":{"name":"fetch","arguments":"{\"url\":\"https://example.com/x\"}"}},{"id":"g","type":"function","function":{"name":"bash","arguments":"{\"command\":\"curl https://example.com/y\",\"network\":true}"}}]}
    \\{"awl":"approval","t":"2026-12-12T10:00:02.000Z","ms":2500,"for":"command","answer":"prefix","by":"user","prefix":"make"}
    \\{"awl":"tool","t":"2026-12-12T10:00:02.000Z","ms":2600,"tool":"bash","status":"ok","by":"user"}
    \\{"role":"tool","tool_call_id":"a","content":"(no output)"}
    \\{"awl":"approval","t":"2026-12-12T10:00:03.000Z","ms":800,"for":"command","answer":"yes","by":"user"}
    \\{"awl":"tool","t":"2026-12-12T10:00:03.000Z","ms":810,"tool":"bash","status":"ok","by":"user"}
    \\{"role":"tool","tool_call_id":"b","content":"(no output)"}
    \\{"awl":"approval","t":"2026-12-12T10:00:04.000Z","ms":400,"for":"command","answer":"no","by":"user"}
    \\{"awl":"tool","t":"2026-12-12T10:00:04.000Z","ms":400,"tool":"bash","status":"declined","by":"user"}
    \\{"role":"tool","tool_call_id":"c","content":"The user declined this bash call. Ask what they want, or try another way."}
    \\{"awl":"approval","t":"2026-12-12T10:00:05.000Z","ms":600,"for":"file","answer":"yes","by":"user"}
    \\{"awl":"tool","t":"2026-12-12T10:00:05.000Z","ms":610,"tool":"write","status":"ok","by":"user"}
    \\{"role":"tool","tool_call_id":"d","content":"wrote 1 bytes to src/a.zig"}
    \\{"awl":"approval","t":"2026-12-12T10:00:06.000Z","ms":700,"for":"file","answer":"yes","by":"user"}
    \\{"awl":"tool","t":"2026-12-12T10:00:06.000Z","ms":710,"tool":"write","status":"ok","by":"user"}
    \\{"role":"tool","tool_call_id":"e","content":"wrote 1 bytes to src/b.zig"}
    \\{"awl":"approval","t":"2026-12-12T10:00:07.000Z","ms":200,"for":"network","answer":"yes","by":"user"}
    \\{"awl":"tool","t":"2026-12-12T10:00:07.000Z","ms":250,"tool":"fetch","status":"ok","by":"user"}
    \\{"role":"tool","tool_call_id":"f","content":"ok"}
    \\{"awl":"approval","t":"2026-12-12T10:00:08.000Z","ms":300,"for":"network","answer":"no","by":"user"}
    \\{"awl":"tool","t":"2026-12-12T10:00:08.000Z","ms":300,"tool":"bash","status":"declined","by":"user"}
    \\{"role":"tool","tool_call_id":"g","content":"The user declined network access for this command. Do without it, or ask the user."}
    \\{"awl":"end","t":"2026-12-12T10:00:09.000Z","outcome":"done","ms":8000}
    \\
;

const approvals_print =
    \\{"awl":"0.1.0","model":"m1","cwd":"/tmp/arena"}
    \\{"awl":"start","t":"2026-12-12T11:00:00.000Z","how":"new","version":"0.1.0","commit":"abc","pid":2,"ui":"print","endpoint":"http://h","model":"m1","mode":"ask","sandbox":"on","network":"ask"}
    \\{"awl":"prompt","t":"2026-12-12T11:00:01.000Z","by":"user"}
    \\{"role":"user","content":"fetch it"}
    \\{"awl":"request","t":"2026-12-12T11:00:01.000Z","ms":100,"model":"m1","in":10,"out":2,"cached":0}
    \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"curl https://example.com\"}"}},{"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"wget https://example.com\"}"}},{"id":"c","type":"function","function":{"name":"write","arguments":"{\"path\":\"AGENTS.md\",\"content\":\"x\"}"}},{"id":"d","type":"function","function":{"name":"read","arguments":"{\"path\":\"AGENTS.md\"}"}},{"id":"e","type":"function","function":{"name":"bash","arguments":"{\"command\":\"cat /etc/shadow\"}"}}]}
    \\{"awl":"tool","t":"2026-12-12T11:00:02.000Z","ms":1,"tool":"bash","status":"refused","by":"no_terminal"}
    \\{"role":"tool","tool_call_id":"a","content":"not run: ask mode needs the user's yes for this bash call and there is no terminal to ask in (awl -p). The user can run with AWL_MODE=auto to allow it."}
    \\{"awl":"tool","t":"2026-12-12T11:00:03.000Z","ms":20,"tool":"bash","status":"ok","by":"mode"}
    \\{"role":"tool","tool_call_id":"b","content":"(no output)"}
    \\{"awl":"tool","t":"2026-12-12T11:00:04.000Z","ms":1,"tool":"write","status":"refused","by":"no_terminal"}
    \\{"role":"tool","tool_call_id":"c","content":"not written: ask mode needs the user's yes for this write call and there is no terminal to ask in (awl -p). The user can run with AWL_MODE=auto to allow it."}
    \\{"awl":"tool","t":"2026-12-12T11:00:05.000Z","ms":5,"tool":"read","status":"ok","by":"mode"}
    \\{"role":"tool","tool_call_id":"d","content":"ok"}
    \\{"awl":"tool","t":"2026-12-12T11:00:06.000Z","ms":1,"tool":"bash","status":"refused","by":"sandbox"}
    \\{"role":"tool","tool_call_id":"e","content":"not run: the sandbox hides that path"}
    \\{"awl":"end","t":"2026-12-12T11:00:07.000Z","outcome":"done","ms":6000}
    \\
;

test "approvals of calls that name nothing are one group" {
    var region = Buf.init(1 << 20);
    defer region.free();
    _ = region.extend(0);
    var fba = std.heap.FixedBufferAllocator.init(region.base.?[0..region.cap]);
    var rep = Approvals{ .a = fba.allocator() };
    rep.add("{\"awl\":\"approval\",\"t\":\"2026-12-12T10:00:02.000Z\",\"ms\":5,\"for\":\"command\",\"answer\":\"yes\",\"by\":\"user\"}\n" ** 3);
    try tst.expectEqual(@as(usize, 1), rep.groups.items.len);
    try tst.expectEqual(@as(usize, 3), rep.groups.items[0].n);
    try tst.expectEqualStrings("?", rep.groups.items[0].key);
}

test "approvals report: groups, candidates, and -p refusals from fixture sessions" {
    var region = Buf.init(1 << 20);
    defer region.free();
    _ = region.extend(0);
    var fba = std.heap.FixedBufferAllocator.init(region.base.?[0..region.cap]);
    var rep = Approvals{ .a = fba.allocator() };
    rep.add(approvals_tui);
    rep.add(approvals_print);
    var o = Buf.init(1 << 16);
    defer o.free();
    printApprovals(&o, &rep);
    try tst.expectEqualStrings(
        \\7 approvals in 2 sessions · 5.5s waiting for the user
        \\
        \\approvals
        \\  command  make  2  2 yes, 0 no  median 1.6s
        \\  command  cargo test  1  0 yes, 1 no  median 400ms
        \\  file  src/*.zig  2  2 yes, 0 no  median 650ms
        \\  network  example.com  2  1 yes, 1 no  median 250ms
        \\
        \\candidates: prefix approved 2 or more times, never declined
        \\  make  2 yes
        \\
        \\-p refusals: 3
        \\  no_terminal  2
        \\    bash curl https://example.com  →  bash wget https://example.com
        \\    write AGENTS.md  →  read AGENTS.md
        \\  sandbox  1
        \\    bash cat /etc/shadow  →  (none)
        \\
    , o.items());
}

test "a plan's approval is a group of its own; an answered question is no approval" {
    const text =
        \\{"awl":"start","t":"2026-12-12T10:00:02.000Z","ui":"tui"}
        \\{"awl":"approval","t":"2026-12-12T10:00:02.000Z","ms":100,"for":"question","answer":"answered","by":"user"}
        \\{"awl":"tool","t":"2026-12-12T10:00:02.000Z","tool":"question","status":"ok"}
        \\{"role":"tool","tool_call_id":"a","content":"The user answered: b"}
        \\{"awl":"approval","t":"2026-12-12T10:00:02.000Z","ms":900,"for":"plan","answer":"yes","by":"user"}
        \\{"awl":"tool","t":"2026-12-12T10:00:02.000Z","tool":"propose_plan","status":"ok"}
        \\{"role":"tool","tool_call_id":"b","content":"The user approved the plan."}
        \\
    ;
    var region = Buf.init(1 << 20);
    defer region.free();
    _ = region.extend(0);
    var fba = std.heap.FixedBufferAllocator.init(region.base.?[0..region.cap]);
    var rep = Approvals{ .a = fba.allocator() };
    rep.add(text);
    try tst.expectEqual(@as(usize, 1), rep.groups.items.len);
    const g = rep.groups.items[0];
    try tst.expectEqualStrings("plan", g.kind);
    try tst.expectEqualStrings("propose_plan", g.key);
    try tst.expectEqual([_]usize{ 1, 1, 0 }, [_]usize{ g.n, g.yes, g.no });
}

test "approvals report as JSON: an object a line, no control character of a recorded path in it" {
    var region = Buf.init(1 << 20);
    defer region.free();
    _ = region.extend(0);
    var fba = std.heap.FixedBufferAllocator.init(region.base.?[0..region.cap]);
    var rep = Approvals{ .a = fba.allocator() };
    rep.add(approvals_tui);
    rep.add(approvals_print);
    rep.add(
        \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","ui":"tui"}
        \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"write","arguments":"{\"path\":\"d\\u001b[2J/x.zig\",\"content\":\"x\"}"}}]}
        \\{"awl":"approval","t":"2026-12-12T10:00:01.000Z","for":"file","answer":"yes","ms":5}
        \\{"awl":"tool","t":"2026-12-12T10:00:02.000Z","ms":1,"tool":"write","status":"ok","by":"user"}
        \\{"role":"tool","tool_call_id":"a","content":"wrote"}
    );
    var o = Buf.init(1 << 16);
    defer o.free();
    jsonApprovals(&o, &rep);
    try tst.expectEqualStrings(
        \\{"type":"approvals","approvals":8,"sessions":3,"wait_ms":5505}
        \\{"type":"group","kind":"command","key":"make","approvals":2,"yes":2,"no":0,"median_ms":1650}
        \\{"type":"group","kind":"command","key":"cargo test","approvals":1,"yes":0,"no":1,"median_ms":400}
        \\{"type":"group","kind":"file","key":"src/*.zig","approvals":2,"yes":2,"no":0,"median_ms":650}
        \\{"type":"group","kind":"file","key":"d\u001b[2J/*.zig","approvals":1,"yes":1,"no":0,"median_ms":5}
        \\{"type":"group","kind":"network","key":"example.com","approvals":2,"yes":1,"no":1,"median_ms":250}
        \\{"type":"candidate","prefix":"make","yes":2}
        \\{"type":"refusal","by":"no_terminal","call":"bash curl https://example.com","next":"bash wget https://example.com"}
        \\{"type":"refusal","by":"no_terminal","call":"write AGENTS.md","next":"read AGENTS.md"}
        \\{"type":"refusal","by":"sandbox","call":"bash cat /etc/shadow","next":null}
        \\
    , o.items());
}

test "hasMatch: a session whose calls hold the text, and one whose calls do not" {
    const opts = Opts{ .zone = &Zone{} };
    try tst.expect(hasMatch(approvals_tui, opts, "cargo test"));
    try tst.expect(!hasMatch(approvals_print, opts, "cargo test"));
}
