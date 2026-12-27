const std = @import("std");
const log = @import("log.zig");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const fit = @import("fit.zig");
const jint = @import("jint.zig");
const redact = @import("redact.zig");
const tools = @import("tools.zig");
const doubts = @import("doubts.zig");
const fmtTokens = @import("agent.zig").fmtTokens;
const eq = std.mem.eql;
const Str = jint.Str;
const Int = jint.Int(u64);
const whole = std.math.maxInt(u32);

pub const View = enum { calls, thoughts, files, instructions, doubts, review };

const not_in_the_record = [_][]const u8{
    "which part of a command failed, in a pipe or a list of commands: there is one exit code",
    "how a background job ended, when awl did not see its end",
    "what a command left running with none of its output open to awl (`cmd >log 2>&1 &`)",
    "what a subagent did, and its tokens: it has a session of its own",
    "whether the model followed an instruction, and whether the work is right",
};
const older = "of an awl that did not keep them: instructions, /undo, ! commands, the end of background jobs";
const as_given = " (as given: its folder is not recorded)";
const legend = "!  recorded as anything but ok, exit 0, done or background    ?  not recorded\n";

const Given = struct { as: Str = jint.empty, file: Str = jint.empty, state: Str = jint.empty, why: Str = jint.empty, bytes: ?Int = null, found: ?Int = null, listed: ?Int = null };
const File = struct { path: []const u8, calls: std.ArrayList(Write) = .empty };
const Write = struct { n: usize, ok: bool };

const Row = struct {
    kind: []const u8,
    name: []const u8,
    result: []const u8 = "",
    what: []const u8 = "",
    mark: u8 = ' ',
    n: usize = 0,
    ms: ?u64 = null,
};

pub fn render(o: *Buf, text: []const u8, view: View, opts: log.Opts, json: bool) error{OutOfMemory}!void {
    var rd: log.Reader = undefined;
    rd.init(text);
    rd.clean = !json;
    defer rd.deinit();
    var region = Buf.init(1 << 31);
    defer region.free();
    _ = region.extend(0);
    var scratch = std.heap.FixedBufferAllocator.init(region.base.?[0..region.cap]);
    var p = Page{ .a = rd.fba.allocator(), .s = scratch.allocator(), .view = view, .opts = opts, .json = json };
    defer p.list.free();
    defer p.given.free();
    const was = doubts.on;
    defer doubts.on = was;
    if (view == .doubts) doubts.on = true;
    while (rd.next()) |e| {
        scratch.reset();
        if (rd.torn > p.torn) p.folder = "";
        p.torn = rd.torn;
        try p.add(&e);
    }
    p.torn = rd.torn;
    scratch.reset();
    if (view == .doubts) try p.held("");
    try p.print(o, &rd);
}

const Page = struct {
    a: std.mem.Allocator,
    s: std.mem.Allocator,
    view: View,
    opts: log.Opts,
    json: bool,
    list: Buf = Buf.init(1 << 31),
    given: Buf = Buf.init(1 << 28),
    task: doubts.Words = .{},
    asked: bool = false,
    day: i64 = std.math.minInt(i64),
    folder: []const u8 = "",
    meta: log.Rec = .{},
    models: std.ArrayList([]const u8) = .empty,
    files: std.ArrayList(File) = .empty,
    file_at: std.StringHashMapUnmanaged(usize) = .empty,
    given_before: ?[]const u8 = null,
    starts: usize = 0,
    old: bool = false,
    torn: usize = 0,
    calls: usize = 0,
    thoughts: usize = 0,
    answer: ?[]const u8 = null,
    runs: usize = 0,
    prompts: usize = 0,
    requests: usize = 0,
    answers: usize = 0,
    counted: usize = 0,
    estimated: bool = false,
    in: u64 = 0,
    out: u64 = 0,
    cached: u64 = 0,
    request_ms: u64 = 0,
    call_ms: u64 = 0,
    answer_ms: u64 = 0,

    fn add(p: *Page, e: *const log.Event) !void {
        if (p.view == .doubts) return p.doubt(e);
        const r = e.rec;
        const ms = r.num("ms");
        switch (e.kind) {
            .session => p.meta = r,
            .start => {
                p.starts += 1;
                p.folder = r.opt("cwd") orelse if (eq(u8, r.str("how"), "new") and !p.meta.has("from")) p.meta.str("cwd") else "";
                try p.model(r);
                try p.instructions(e);
                const at = r.str("cwd");
                try p.row(e, .{ .kind = "start", .name = "start", .result = r.str("how"), .what = try p.join(&.{ "awl ", r.str("version"), if (at.len > 0) " in " else "", at }) });
            },
            .prompt => {
                const by = r.str("by");
                if (eq(u8, by, "awl")) return;
                p.prompts += 1;
                const known = by.len > 0;
                try p.row(e, .{ .kind = "prompt", .name = "prompt", .result = if (known) by else "not recorded", .mark = if (known) ' ' else '?', .what = if (e.stray == .no) log.afterNotes(e) else "(its text is not in the file)" });
            },
            .reply, .request => {
                if (e.reasoning.len > 0) try p.thought(e);
                if (r.raw.len == 0) return;
                p.requests += 1;
                p.request_ms +|= ms orelse 0;
                p.counted += @intFromBool(r.has("in"));
                p.estimated = p.estimated or r.flag("estimated");
                p.in +|= r.num("in") orelse 0;
                p.out +|= r.num("out") orelse 0;
                p.cached +|= r.num("cached") orelse 0;
                try p.model(r);
                if (r.opt("error")) |err| try p.row(e, .{ .kind = "request", .name = "request", .result = "error", .mark = '!', .ms = ms, .what = try p.join(&.{ err, " ", if (r.num("http")) |h| try p.number("", h) else "", " ", r.str("detail") }) });
            },
            .tool => try p.call(e),
            .approval => {
                p.answers += 1;
                p.answer_ms +|= ms orelse 0;
            },
            .job => {
                const exit = r.num("exit");
                const name = try p.number(if (r.flag("agent")) "agent " else "job ", r.num("job"));
                try p.row(e, .{ .kind = "job", .name = name, .result = if (exit) |x| try p.number("exit ", x) else r.opt("end") orelse "not recorded", .mark = if (exit == 0) ' ' else if (r.has("end")) '!' else '?' });
            },
            .undo => try p.row(e, .{ .kind = "undo", .name = "undo", .result = try p.number("files ", r.num("files")), .what = "files put back by /undo or /rewind" }),
            .shell => try p.row(e, .{ .kind = "shell", .name = "!", .ms = ms, .result = if (r.flag("ok")) "ok" else "failed", .mark = if (r.flag("ok")) ' ' else '!', .what = "a command of yours: its text is not recorded" }),
            .end => {
                const how = r.str("outcome");
                try p.row(e, .{ .kind = "end", .name = "end", .result = how, .ms = ms, .what = r.str("error"), .mark = if (eq(u8, how, "done")) ' ' else '!' });
            },
            .network => try p.row(e, .{ .kind = "network", .name = "network", .result = r.str("network"), .what = try p.join(&.{ "for every command, by ", r.str("by") }) }),
            .context, .mode, .model, .effort => {},
        }
    }

    fn call(p: *Page, e: *const log.Event) !void {
        const r = e.rec;
        const ms = r.num("ms");
        p.call_ms +|= ms orelse 0;
        if (e.stray != .alone) try p.numbered(e);
        if (e.stray != .no) try p.row(e, .{ .kind = "record", .name = r.str("tool"), .ms = ms, .result = try p.result(r), .mark = markOf(r), .what = "(which call: not recorded)" });
    }

    fn numbered(p: *Page, e: *const log.Event) !void {
        const own = if (e.stray == .no) e.* else log.Event{ .kind = .tool };
        const r = own.rec;
        const step = r.num("then");
        const arg = if (step) |k| try p.number("AWL_PLAN step ", k) else try p.argument(e.name, e.args);
        const what = arg orelse if (e.args.len > 0) e.args else "(the call is not in the file)";
        p.calls += 1;
        try p.row(&own, .{ .kind = "call", .name = if (e.name.len > 0) e.name else "?", .n = p.calls, .ms = r.num("ms"), .result = try p.result(r), .mark = markOf(r), .what = what });
        if (arg == null or !log.changes(e.name)) return;
        const status = r.opt("status") orelse return p.wrote(what, false);
        if (eq(u8, status, "ok")) try p.wrote(what, true);
    }

    fn markOf(r: log.Rec) u8 {
        const z = r.opt("status") orelse return '?';
        return if ((eq(u8, z, "ok") or eq(u8, z, "background")) and (r.num("exit") orelse 0) == 0) ' ' else '!';
    }

    fn result(p: *Page, r: log.Rec) ![]const u8 {
        const z = r.opt("status") orelse return "not recorded";
        const exit = if (eq(u8, z, "ok") or eq(u8, z, "failed")) r.num("exit") else null;
        const word = if (exit) |x| try p.number("exit ", x) else if (eq(u8, z, "timeout")) "timed out" else if (eq(u8, z, "unknown")) "unknown tool" else z;
        const by = if (eq(u8, z, "refused")) r.str("by") else "";
        return p.join(&.{ word, if (r.flag("net")) ", network" else "", if (r.opt("login")) |l| (if (eq(u8, l, "full")) ", login lent by Full access" else ", login lent by a yes") else "", if (r.num("job")) |j| try p.number(", job ", j) else "", if (by.len > 0) " by " else "", by });
    }

    fn argument(p: *Page, tool: []const u8, args: []const u8) !?[]const u8 {
        const key = for ([_][2][]const u8{ .{ "bash", "command" }, .{ "read", "path" }, .{ "write", "path" }, .{ "edit", "path" }, .{ "fetch", "url" }, .{ "agent", "prompt" } }) |x| {
            if (eq(u8, x[0], tool)) break x[1];
        } else return null;
        inline for (.{ struct { command: ?Str = null }, struct { path: ?Str = null }, struct { url: ?Str = null }, struct { prompt: ?Str = null } }) |Arg| {
            const field = @typeInfo(Arg).@"struct".fields[0].name;
            if (eq(u8, field, key)) {
                const got = std.json.parseFromSliceLeaky(Arg, p.s, tools.aliased(args, p.s), .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
                const t = try p.s.dupe(u8, (@field(got, field) orelse return null).v);
                return if (redact.on) t[0..redact.scan(t).len] else t;
            }
        }
        return null;
    }

    fn wrote(p: *Page, given: []const u8, ok: bool) !void {
        const path = try absolute(p.s, p.folder, given) orelse try p.join(&.{ given, as_given });
        const at = try p.file_at.getOrPut(p.a, path);
        if (!at.found_existing) {
            at.key_ptr.* = try p.a.dupe(u8, path);
            at.value_ptr.* = p.files.items.len;
            try p.files.append(p.a, .{ .path = at.key_ptr.* });
        }
        try p.files.items[at.value_ptr.*].calls.append(p.a, .{ .n = p.calls, .ok = ok });
    }

    fn model(p: *Page, r: log.Rec) !void {
        const m = r.opt("model") orelse return;
        for (p.models.items) |x| if (eq(u8, x, m)) return;
        try p.models.append(p.a, m);
    }

    fn row(p: *Page, e: *const log.Event, x: Row) !void {
        const calls = x.n > 0 or eq(u8, x.kind, "job") or eq(u8, x.kind, "record");
        if (p.view != .review and !(p.view == .calls and calls)) return;
        const o = &p.list;
        const r = e.rec;
        if (p.json) {
            begin(o, x.kind, r.str("t"));
            if (x.n > 0) num(o, "n", x.n);
            if (x.ms) |m| num(o, "ms", m);
            if (e.kind == .tool) str(o, "tool", x.name);
            for ([_][]const u8{ "how", "version", "cwd", "status", "by", "outcome", "end", "error", "detail", "network" }) |k| {
                if (e.kind == .tool and k[0] == 'b' and !eq(u8, r.str("status"), "refused")) continue;
                if (e.kind == .start and k[0] == 'n') continue;
                if (r.opt(k)) |v| str(o, k, v);
            }
            for ([_][]const u8{ "exit", "job", "files", "http" }) |k| if (r.num(k)) |v| num(o, k, v);
            if (r.flag("agent")) o.add(",\"agent\":true");
            if (r.flag("net")) o.add(",\"net\":true");
            if (r.opt("login")) |by| str(o, "login", by);
            if (e.kind == .shell) o.add(if (r.flag("ok")) ",\"ok\":true" else ",\"ok\":false");
            if (e.kind == .tool or e.kind == .prompt) str(o, "what", x.what);
            return o.add("}\n");
        }
        log.clock(o, p.opts, e.t, &p.day);
        const color = if (x.mark == '!') log.red else "";
        const wide = p.resultWidth();
        if (x.mark == '!') log.paint(o, p.opts, color, "!") else o.byte(x.mark);
        log.right(o, if (x.n > 0) try p.number("", x.n) else "", 5);
        var db: [24]u8 = undefined;
        log.right(o, if (x.ms) |m| log.fmtDur(m, &db) else "", 7);
        o.add("  ");
        const beside = p.opts.full or p.opts.width >= 60 or 34 + (fit.cols(x.name) -| 7) + fit.cols(x.result) <= p.opts.width;
        const name = if (p.opts.full) whole else if (beside) @max(p.opts.width -| (26 + fit.cols(x.result)), 16) else p.opts.width -| 25;
        const named = fit.addRow(o, x.name, name);
        for (named..@max(named, 7) + 1) |_| o.byte(' ');
        if (!beside) {
            trimEnd(o);
            o.add("\n    ");
        }
        if (color.len > 0 and p.opts.color) o.add(color);
        pad(o, x.result, wide);
        if (color.len > 0 and p.opts.color) o.add("\x1b[0m");
        const used = 34 + wide + (named -| 7) + (fit.cols(x.result) -| wide);
        const narrow = p.opts.width < 72 or used + 20 > p.opts.width;
        if (narrow) trimEnd(o);
        o.add(if (narrow and x.what.len > 0) "\n    " else " ");
        _ = fit.addRow(o, std.mem.trim(u8, x.what, " \r\n\t"), if (p.opts.full) whole else if (narrow) p.opts.width -| 4 else p.opts.width - used);
        trimEnd(o);
        o.byte('\n');
    }

    fn resultWidth(p: *const Page) usize {
        return if (p.opts.width < 100) 12 else 18;
    }

    fn thought(p: *Page, e: *const log.Event) !void {
        if (p.view != .thoughts) return;
        p.thoughts += 1;
        const o = &p.list;
        const n = e.rec.num("reasoning_tokens");
        const t = std.mem.trim(u8, e.reasoning, " \r\n\t");
        if (p.json) {
            begin(o, "thought", e.rec.str("t"));
            num(o, "n", p.thoughts);
            if (n) |v| num(o, "tokens", v);
            str(o, "text", e.reasoning);
            return o.add("}\n");
        }
        log.clock(o, p.opts, e.t, &p.day);
        log.right(o, try p.number("", p.thoughts), 5);
        log.right(o, if (n) |v| try p.number("", v) else "-", 8);
        o.add("  ");
        if (!p.opts.full) {
            _ = fit.addRow(o, t, p.opts.width -| 25);
            return o.byte('\n');
        }
        o.byte('\n');
        var it = std.mem.splitScalar(u8, t, '\n');
        while (it.next()) |l| put(o, &.{ "    ", l, "\n" });
    }

    fn doubt(p: *Page, e: *const log.Event) !void {
        switch (e.kind) {
            .prompt => if (!log.byAwl(e) and !eq(u8, e.rec.str("by"), "steer")) {
                try p.held("");
                p.runs += 1;
                try p.task.add(p.a, e.text);
            } else if (!log.byAwl(e)) {
                doubts.sorting = false;
                try p.task.add(p.a, e.text);
            } else if (doubts.isQuestion(e.text) or doubts.isToSort(e.text)) {
                p.asked = true;
                doubts.sorting = doubts.isToSort(e.text);
            },
            .reply => {
                p.runs = @max(p.runs, 1);
                doubts.at = e.t;
                if (doubts.isSorting(e.text, e.calls.len > 0)) {
                    _ = doubts.sort(e.text);
                    return;
                }
                doubts.sorting = false;
                doubts.scan(e.reasoning);
                if (e.calls.len > 0) doubts.scan(e.text) else if (e.text.len > 0) {
                    p.answer = e.text;
                    if (!p.asked) doubts.rank(e.text, &p.task);
                }
            },
            .end => {
                try p.held(e.rec.str("added"));
                try p.evidence(e.rec.val("doubts") orelse return, e.rec.str("t"));
            },
            else => {},
        }
    }

    fn evidence(p: *Page, raw: []const u8, when: []const u8) !void {
        const Closed = struct { text: Str = .{ .v = "" }, said: Str = .{ .v = "" }, evidence: Str = .{ .v = "" } };
        const o = &p.list;
        const list = std.json.parseFromSliceLeaky([]const Closed, p.s, raw, .{ .ignore_unknown_fields = true }) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory;
        for (list) |x| {
            if (x.evidence.v.len == 0) continue;
            if (p.json) {
                begin(o, "doubt_closed", when);
                num(o, "run", p.runs);
                for ([_][]const u8{ "evidence", "said", "text" }, [_][]const u8{ x.evidence.v, x.said.v, x.text.v }) |k, v| str(o, k, v);
                o.add("}\n");
                continue;
            }
            const text = try p.join(&.{ "closed with ", x.evidence.v, ": ", x.said.v, " (", x.text.v, ")" });
            if (p.opts.full) {
                p.wrap(o, 0, 4, text);
                continue;
            }
            _ = fit.addRow(o, text, p.opts.width);
            o.byte('\n');
        }
    }

    fn held(p: *Page, added: []const u8) !void {
        const answer = if (p.answer) |a| try p.join(&.{ a, "\n", added }) else null;
        if (p.answer == null) doubts.rank("", &p.task);
        p.asked = false;
        const more = try doubts.told(answer orelse "", p, heldRow);
        p.answer = null;
        if (more == 0) return;
        if (!p.json) return p.wrap(&p.list, 0, 4, try p.number("    more of that run, not shown: ", more));
        begin(&p.list, "doubts_not_shown", null);
        num(&p.list, "run", p.runs);
        num(&p.list, "n", more);
        p.list.add("}\n");
    }

    fn heldRow(p: *Page, d: *const doubts.Doubt) error{OutOfMemory}!void {
        const o = &p.list;
        const how = if (p.answer == null) "no answer" else if (d.named) "named" else "left out";
        if (p.json) {
            var b: [24]u8 = undefined;
            begin(o, if (d.isQuestion()) "question" else "doubt", if (d.t) |ms| @import("session.zig").stamp(ms, &b) else null);
            num(o, "run", p.runs);
            str(o, "answer", how);
            if (d.place > 0) num(o, "place", d.place);
            str(o, "text", d.text());
            return o.add("}\n");
        }
        log.clock(o, p.opts, d.t, &p.day);
        pad(o, how, 9);
        log.right(o, if (d.place > 0) p.number("", d.place) catch "" else "", 6);
        o.add("  ");
        const text = if (d.isQuestion()) try p.join(&.{ "question: ", d.text() }) else d.text();
        if (p.opts.full) return p.wrap(o, 27, 27, text);
        _ = fit.addRow(o, text, p.opts.width -| 27);
        o.byte('\n');
    }

    fn instructions(p: *Page, e: *const log.Event) !void {
        const o = &p.given;
        const raw = e.rec.val("instructions");
        const kept = std.mem.indexOf(u8, e.rec.raw, ",\"instructions\":") != null;
        p.old = p.old or !kept;
        if (!p.json) {
            var day: i64 = std.math.minInt(i64);
            o.add("  ");
            log.clock(o, p.opts, e.t, &day);
        }
        const start = try p.join(&.{ "start ", e.rec.str("how") });
        const same = raw != null and p.given_before != null and eq(u8, raw.?, p.given_before.?);
        p.given_before = raw;
        if (same and !p.json) return p.wrap(o, 12, 4, try p.join(&.{ start, ": the same as at the start before" }));
        const list: ?[]const Given = if (raw) |t| std.json.parseFromSliceLeaky([]const Given, p.s, t, .{ .ignore_unknown_fields = true }) catch |err| (if (err == error.OutOfMemory) return error.OutOfMemory else null) else null;
        const items = list orelse {
            const why = if (kept) "this record cannot be read" else "not recorded";
            if (!p.json) return p.wrap(o, 12, 4, try p.join(&.{ start, ": ", why }));
            begin(o, "instruction", e.rec.str("t"));
            o.add(",\"state\":null");
            str(o, "why", why);
            return o.add("}\n");
        };
        if (!p.json) p.wrap(o, 12, 4, start);
        for (items) |g| {
            if (p.json) {
                begin(o, "instruction", e.rec.str("t"));
                for ([_][]const u8{ "as", "file", "state", "why" }, [_]Str{ g.as, g.file, g.state, g.why }) |k, v| if (v.v.len > 0) str(o, k, v.v);
                for ([_][]const u8{ "bytes", "found", "listed" }, [_]?Int{ g.bytes, g.found, g.listed }) |k, v| if (v) |x| num(o, k, x.v);
                o.add("}\n");
                continue;
            }
            const at = o.len;
            o.add("    ");
            pad(o, if (g.state.v.len == 0) "not recorded" else if (eq(u8, g.state.v, "out")) "left out" else g.state.v, 8);
            log.right(o, try p.number("", if (g.bytes) |b| b.v else null), 7);
            o.add(" B");
            const why = try p.join(&.{ g.as.v, if (g.found) |f| try p.join(&.{ ": ", try p.number("", f.v), " found, ", try p.number("", if (g.listed) |l| l.v else null), " listed" }) else "", if (g.why.v.len > 0) ": " else "", g.why.v });
            p.place(o, fit.cols(o.items()[at..]), if (g.file.v.len > 0) g.file.v else "(built in)", why);
        }
    }

    fn print(p: *Page, o: *Buf, rd: *const log.Reader) !void {
        if (p.view == .review) try p.head(o, rd);
        switch (p.view) {
            .review, .calls => {
                if (!p.json and p.list.len > 0) {
                    log.paint(o, p.opts, log.bold, fit.row("time      ! call   took  tool    result", if (p.opts.full) whole else p.opts.width));
                    if (p.opts.width >= 72) {
                        for (6..p.resultWidth() + 1) |_| o.byte(' ');
                        log.paint(o, p.opts, log.bold, "what");
                    }
                    o.byte('\n');
                }
                o.add(p.list.items());
                if (!p.json) if (p.list.len > 0) p.wrap(o, 0, 3, legend) else o.add("no call recorded\n");
            },
            .thoughts => {
                if (!p.json and p.list.len > 0) p.title(o, "time          #  tokens  thought");
                o.add(p.list.items());
                if (!p.json and p.list.len == 0) o.add("no thought recorded\n");
            },
            .doubts => {
                if (!p.json and p.list.len > 0) p.title(o, "time      answer    place  the model's words");
                o.add(p.list.items());
                if (!p.json) p.wrap(o, 0, 0, if (p.list.len > 0) "left out: the run's last answer does not say it. Whether a check settled it is for you to see (awl log SESSION, or --calls). awl looks for English phrases: a doubt in other words is not here." else "no doubt found: awl looks for English phrases in what the model wrote");
            },
            else => {},
        }
        if (p.view == .review or p.view == .files) try p.written(o);
        if (p.view == .review or p.view == .instructions) {
            if (!p.json) p.title(o, if (p.view == .review) "\nInstructions given to the model" else "Instructions given to the model");
            o.add(p.given.items());
            if (!p.json and p.starts == 0) o.add("  not recorded\n");
        }
        if (p.view == .review) {
            if (!p.json) p.title(o, "\nNot in the record");
            for (not_in_the_record) |t| p.unsaid(o, t);
            if (p.old or p.starts == 0) p.unsaid(o, older);
        }
        if (p.torn == 0) return;
        if (!p.json) {
            o.add("  ");
            return p.wrap(o, 2, 4, try p.number("lines of the file that cannot be read: ", p.torn));
        }
        begin(o, "unreadable", null);
        num(o, "lines", p.torn);
        o.add("}\n");
    }

    fn unsaid(p: *Page, o: *Buf, t: []const u8) void {
        if (!p.json) {
            o.add("  ");
            return p.wrap(o, 2, 4, t);
        }
        begin(o, "not_in_the_record", null);
        str(o, "what", t);
        o.add("}\n");
    }

    fn written(p: *Page, o: *Buf) !void {
        if (!p.json) p.title(o, if (p.view == .review) "\nPaths that write and edit wrote, and the calls that did" else "Paths that write and edit wrote, and the calls that did");
        for (p.files.items) |*f| {
            if (p.json) {
                begin(o, "file", null);
                str(o, "path", f.path);
                for ([_][]const u8{ "calls", "not_recorded" }, [_]bool{ true, false }) |k, ok| {
                    put(o, &.{ ",\"", k, "\":[" });
                    for (f.calls.items) |c| if (c.ok == ok) {
                        if (o.items()[o.len - 1] != '[') o.byte(',');
                        o.print("{d}", .{c.n});
                    };
                    o.byte(']');
                }
                o.add("}\n");
                continue;
            }
            var calls = Buf.init(f.calls.items.len * 24 + as_given.len);
            defer calls.free();
            const path = std.mem.cutSuffix(u8, f.path, as_given);
            if (path != null) calls.add(as_given[1..]);
            for (f.calls.items, 0..) |c, i| calls.print("{s}#{d}{s}", .{ if (i > 0) " " else if (path != null) "  " else "", c.n, if (c.ok) "" else "?" });
            p.place(o, 0, path orelse f.path, calls.items());
        }
        if (p.json) return;
        if (p.files.items.len == 0) o.add("  none recorded\n");
        o.add("  ");
        p.wrap(o, 2, 4, "Commands, subagents, other tools and you can change files too: which ones is not recorded.");
    }

    fn head(p: *Page, o: *Buf, rd: *const log.Reader) !void {
        const folder = p.meta.str("cwd");
        if (p.models.items.len == 0) try p.model(p.meta);
        if (p.json) {
            begin(o, "session", null);
            str(o, "cwd", folder);
            o.add(",\"models\":[");
            for (p.models.items, 0..) |m, i| {
                if (i > 0) o.byte(',');
                bufm.str(o, m);
            }
            o.byte(']');
            for ([_][]const u8{ "first_record", "last_record" }, [_]log.Rec{ rd.first_rec, rd.last_rec }) |k, r| if (r.raw.len > 0) str(o, k, r.str("t"));
            if (rd.last_rec.raw.len > 0) str(o, "last_record_is", rd.last_rec.str("awl"));
            for ([_][]const u8{ "prompts", "requests", "requests_ms", "calls", "calls_ms", "answers", "answers_ms", "tokens_in", "tokens_cached", "tokens_out" }, [_]u64{ p.prompts, p.requests, p.request_ms, p.calls, p.call_ms, p.answers, p.answer_ms, p.in, p.cached, p.out }) |k, v| num(o, k, v);
            o.add(if (p.estimated) ",\"tokens_estimated\":true}\n" else "}\n");
            return;
        }
        if (folder.len > 0) p.line(o, "Folder", &.{folder});
        for (p.models.items, 0..) |m, i| p.line(o, if (i == 0) "Model" else "", &.{m});
        for ([_][]const u8{ "First record", "Last record" }, [_]log.Rec{ rd.first_rec, rd.last_rec }) |k, r| {
            var tb: [32]u8 = undefined;
            var zb: [16]u8 = undefined;
            const kind = r.str("awl");
            if (r.raw.len == 0) p.line(o, k, &.{"none"}) else if (log.parseStamp(r.str("t"))) |t| p.line(o, k, &.{ p.opts.zone.fmt(t, true, &tb), " ", p.opts.zone.name(t, &zb), ", ", kind, if (r.has("outcome")) ": " else "", r.str("outcome") }) else p.line(o, k, &.{ kind, ", its time cannot be read" });
        }
        var db: [3][24]u8 = undefined;
        var tb: [3][16]u8 = undefined;
        p.line(o, "Prompts", &.{try p.number("", p.prompts)});
        if (p.requests == 0) p.line(o, "Model requests", &.{"none recorded"}) else p.line(o, "Model requests", &.{ try p.number("", p.requests), ", ", log.fmtDur(p.request_ms, &db[0]) });
        p.line(o, "Tool calls", &.{ try p.number("", p.calls), ", ", log.fmtDur(p.call_ms, &db[1]) });
        if (p.answers > 0) p.line(o, "Your answers", &.{ try p.number("", p.answers), ", after ", log.fmtDur(p.answer_ms, &db[2]) });
        if (p.counted == 0) p.line(o, "Tokens", &.{"none recorded"}) else p.line(o, "Tokens", &.{ fmtTokens(p.in, &tb[0]), " in (", fmtTokens(p.cached, &tb[1]), " cached), ", fmtTokens(p.out, &tb[2]), " out", if (p.estimated) ", some of it estimated by awl" else "" });
        o.byte('\n');
    }

    fn line(p: *const Page, o: *Buf, name: []const u8, texts: []const []const u8) void {
        log.paint(o, p.opts, log.bold, name);
        for (name.len..16) |_| o.byte(' ');
        var b = Buf.init(1 << 16);
        defer b.free();
        for (texts) |t| b.add(t);
        if (eq(u8, name, "Folder")) p.tail(o, b.items(), p.opts.width -| 16) else p.wrap(o, 16, 16, b.items());
        if (eq(u8, name, "Folder")) o.byte('\n');
    }

    fn title(p: *const Page, o: *Buf, t: []const u8) void {
        if (p.opts.color) o.add(log.bold);
        p.wrap(o, 0, 2, t);
        if (!p.opts.color) return;
        o.truncate(o.len - 1);
        o.add("\x1b[0m\n");
    }

    fn wrap(p: *const Page, o: *Buf, used: usize, hang: usize, text: []const u8) void {
        wrapped(o, p.opts, used, hang, text);
    }

    fn tail(p: *const Page, o: *Buf, path: []const u8, room: usize) void {
        var from: usize = 0;
        if (!p.opts.full and fit.cols(path) > room) {
            o.add("…");
            while (fit.cols(path[from..]) > room -| 1) from += fit.piece(path, from, 0, false).len;
        }
        _ = fit.addRow(o, path[from..], whole);
    }

    fn place(p: *const Page, o: *Buf, used: usize, path: []const u8, about: []const u8) void {
        const one = p.opts.full or used + fit.cols(path) + fit.cols(about) + 4 <= p.opts.width;
        o.add("  ");
        p.tail(o, path, p.opts.width -| (used + 2));
        if (about.len == 0) return o.byte('\n');
        o.add(if (!one) "\n    " else if (about[0] == '(') " " else "  ");
        if (one) p.wrap(o, 0, 0, about) else p.wrap(o, 4, 4, about);
    }

    fn number(p: *Page, word: []const u8, n: ?u64) ![]const u8 {
        return if (n) |x| std.fmt.allocPrint(p.s, "{s}{d}", .{ word, x }) else p.join(&.{ word, "?" });
    }

    fn join(p: *Page, texts: []const []const u8) ![]const u8 {
        return std.mem.concat(p.s, u8, texts);
    }
};

pub fn wrapped(o: *Buf, opts: log.Opts, used: usize, hang: usize, text: []const u8) void {
    var rest = std.mem.trimEnd(u8, text, "\n");
    while (std.mem.startsWith(u8, rest, "\n")) : (rest = rest[1..]) o.byte('\n');
    var room = if (opts.full) whole else opts.width -| used;
    while (fit.cols(rest) > room) : (room = opts.width -| hang) {
        const n = fit.prefix(rest, room);
        const to = if (rest[n] == ' ') n else std.mem.lastIndexOfScalar(u8, rest[0..n], ' ') orelse n;
        _ = fit.addRow(o, std.mem.trimEnd(u8, rest[0..if (to == 0) n else to], " "), whole);
        rest = std.mem.trimStart(u8, rest[if (to == 0) n else to..], " ");
        o.byte('\n');
        for (0..hang) |_| o.byte(' ');
    }
    _ = fit.addRow(o, rest, whole);
    o.byte('\n');
}

fn absolute(a: std.mem.Allocator, folder: []const u8, path: []const u8) !?[]const u8 {
    if (path.len == 0) return null;
    const under = path[0] != '/';
    if (under and (folder.len == 0 or folder[0] != '/')) return null;
    var b: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ if (under) folder else "", path }) |t| {
        var it = std.mem.tokenizeScalar(u8, t, '/');
        while (it.next()) |x| if (!eq(u8, x, ".")) {
            try b.append(a, '/');
            try b.appendSlice(a, x);
        };
    }
    return b.items;
}

fn pad(o: *Buf, t: []const u8, w: usize) void {
    const used = fit.addRow(o, t, whole);
    for (used..@max(used, w)) |_| o.byte(' ');
}

fn trimEnd(o: *Buf) void {
    o.truncate(std.mem.trimEnd(u8, o.items(), " ").len);
}

fn put(o: *Buf, texts: []const []const u8) void {
    for (texts) |t| o.add(t);
}

fn begin(o: *Buf, kind: []const u8, t: ?[]const u8) void {
    put(o, &.{ "{\"type\":\"", kind, "\"" });
    if (t) |x| if (x.len > 0) str(o, "t", x) else o.add(",\"t\":null");
}

fn str(o: *Buf, key: []const u8, v: []const u8) void {
    put(o, &.{ ",\"", key, "\":" });
    bufm.str(o, v);
}

fn num(o: *Buf, key: []const u8, v: u64) void {
    o.print(",\"{s}\":{d}", .{ key, v });
}

const tst = std.testing;

const fixture =
    \\{"awl":"0.6.1","model":"m0","cwd":"/p"}
    \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","how":"new","version":"0.6.1","cwd":"/p","model":"m1","instructions":[{"as":"system","file":"","bytes":305,"state":"sent"},{"as":"agents","file":"/p/AG}E]N\"TS.md","bytes":2048,"state":"sent"},{"as":"agents","file":"/p/api/AGENTS.md","bytes":19400,"state":"out","why":"over the 24 KB limit for all of them"},{"as":"skills","file":"/p/s","bytes":300,"state":"sent","found":2,"listed":1,"names":"tdd ship"}]}
    \\{"awl":"prompt","t":"2026-12-12T10:00:00.000Z","by":"user"}
    \\{"role":"user","content":"fix\nit"}
    \\{"awl":"request","t":"2026-12-12T10:00:01.000Z","ms":300,"model":"m1","error":"Status","http":500,"detail":"boom"}
    \\{"awl":"request","t":"2026-12-12T10:00:01.000Z","ms":1000,"model":"m1","in":1000,"out":10,"cached":900,"reasoning_tokens":7}
    \\{"role":"assistant","content":"","reasoning_content":"look at\nthe file","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"sleep 9; make | tail\",\"timeout\":1}"}},{"id":"b","type":"function","function":{"name":"write","arguments":"{\"path\":\"src//a\"}"}},{"id":"c","type":"function","function":{"name":"edit","arguments":"{\"file_path\":\"./src/a\"}"}},{"id":"d","type":"function","function":{"name":"write","arguments":"{\"path\":\"sub/../src/a\"}"}},{"id":"e","type":"function","function":{"name":"write","arguments":"{\"path\":\"/etc/x\"}"}}]}
    \\{"awl":"approval","t":"2026-12-12T10:00:02.000Z","ms":3000,"for":"command","answer":"yes","by":"user"}
    \\{"awl":"tool","t":"2026-12-12T10:00:02.000Z","ms":4000,"tool":"bash","id":"a","status":"timeout","job":1,"by":"user"}
    \\{"role":"tool","tool_call_id":"a","content":"[timed out after 1 s]"}
    \\{"awl":"tool","t":"2026-12-12T10:00:06.000Z","ms":1,"tool":"write","id":"b","status":"ok"}
    \\{"role":"tool","tool_call_id":"b","content":"wrote 1 bytes"}
    \\{"awl":"tool","t":"2026-12-12T10:00:07.000Z","ms":1,"tool":"edit","id":"c","status":"ok"}
    \\{"role":"tool","tool_call_id":"c","content":"edited"}
    \\{"awl":"tool","t":"2026-12-12T10:00:08.000Z","ms":1,"tool":"write","id":"e","status":"refused","by":"sandbox"}
    \\{"role":"tool","tool_call_id":"e","content":"not written"}
    \\{"awl":"job","t":"2026-12-12T10:00:09.000Z","job":1,"end":"exited","exit":0}
    \\{"awl":"end","t":"2026-12-12T10:00:17.500Z","outcome":"done","ms":17500}
    \\{"awl":"undo","t":"2026-12-12T10:00:18.000Z","files":2}
    \\{"awl":"shell","t":"2026-12-12T10:00:19.000Z","ms":20,"ok":false}
    \\{"awl":"start","t":"2026-12-12T11:00:00.000Z","how":"resume","version":"0.6.1","cwd":"/q","model":"m2","instructions":[{"as":"system","file":"","bytes":3
    \\{"awl":"prompt","t":"2026-12-12T11:00:01.000Z","by":"user"}
;

fn expectView(text: []const u8, view: View, width: usize, json: bool, want: []const u8) !void {
    var z = log.Zone{};
    var o = Buf.init(1 << 20);
    defer o.free();
    try render(&o, text, view, .{ .zone = &z, .width = width }, json);
    try tst.expectEqualStrings(want, o.items());
}

test "review: the records in their order, with their own words" {
    try expectView(fixture, .review, 100, false,
        \\Folder          /p
        \\Model           m1
        \\First record    2026-12-12 10:00:00 UTC, start
        \\Last record     2026-12-12 11:00:01 UTC, prompt
        \\Prompts         2
        \\Model requests  2, 1.3s
        \\Tool calls      5, 4.0s
        \\Your answers    1, after 3.0s
        \\Tokens          1.0k in (900 cached), 10 out
        \\
        \\time      ! call   took  tool    result             what
        \\10:00:00                 start   new                awl 0.6.1 in /p
        \\10:00:00                 prompt  user               fix it
        \\10:00:01  !       300ms  request error              Status 500 boom
        \\10:00:02  !    1   4.0s  bash    timed out, job 1   sleep 9; make | tail
        \\10:00:06       2    1ms  write   ok                 src//a
        \\10:00:07       3    1ms  edit    ok                 ./src/a
        \\--:--:--  ?    4         write   not recorded       sub/../src/a
        \\10:00:08  !    5    1ms  write   refused by sandbox /etc/x
        \\10:00:09                 job 1   exit 0
        \\10:00:17          17.5s  end     done
        \\10:00:18                 undo    files 2            files put back by /undo or /rewind
        \\10:00:19  !        20ms  !       failed             a command of yours: its text is not recorded
        \\11:00:01                 prompt  user               (its text is not in the file)
        \\!  recorded as anything but ok, exit 0, done or background    ?  not recorded
        \\
        \\Paths that write and edit wrote, and the calls that did
        \\  /p/src/a  #2 #3
        \\  /p/sub/../src/a  #4?
        \\  Commands, subagents, other tools and you can change files too: which ones is not recorded.
        \\
        \\Instructions given to the model
        \\  10:00:00  start new
        \\    sent        305 B  (built in)  system
        \\    sent       2048 B  /p/AG}E]N"TS.md  agents
        \\    left out  19400 B  /p/api/AGENTS.md  agents: over the 24 KB limit for all of them
        \\    sent        300 B  /p/s  skills: 2 found, 1 listed
        \\
        \\Not in the record
        \\  which part of a command failed, in a pipe or a list of commands: there is one exit code
        \\  how a background job ended, when awl did not see its end
        \\  what a command left running with none of its output open to awl (`cmd >log 2>&1 &`)
        \\  what a subagent did, and its tokens: it has a session of its own
        \\  whether the model followed an instruction, and whether the work is right
        \\  lines of the file that cannot be read: 1
        \\
    );
}

test "doubts: a row each, by run, with whether the run's last answer or what awl added to it names it" {
    const s =
        \\{"awl":"0.6.1","model":"m0","cwd":"/p"}
        \\{"awl":"prompt","t":"2026-12-12T10:00:00.000Z","by":"user"}
        \\{"role":"user","content":"go"}
        \\{"awl":"request","t":"2026-12-12T10:00:01.000Z","ms":1000,"model":"m1"}
        \\{"role":"assistant","content":"I'll assume UTF-8 input files.","reasoning_content":"A tab in a name is unlikely. Now write.","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make\"}"}}]}
        \\{"role":"tool","tool_call_id":"a","content":"ok"}
        \\{"awl":"request","t":"2026-12-12T10:00:02.000Z","ms":1000,"model":"m1"}
        \\{"role":"assistant","content":"Done. I assumed the input files are UTF-8."}
        \\{"awl":"end","t":"2026-12-12T10:00:03.000Z","outcome":"done","ms":3000}
        \\{"awl":"prompt","t":"2026-12-12T10:01:00.000Z","by":"user"}
        \\{"role":"user","content":"more"}
        \\{"awl":"request","t":"2026-12-12T10:01:01.000Z","ms":1000,"model":"m1"}
        \\{"role":"assistant","content":"","reasoning_content":"Negative widths should be fine.","tool_calls":[{"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make\"}"}}]}
    ;
    try expectView(s, .doubts, 100, false,
        \\time      answer    place  the model's words
        \\10:00:01  left out      1  A tab in a name is unlikely.
        \\10:00:01  named            I'll assume UTF-8 input files.
        \\10:01:01  no answer     1  Negative widths should be fine.
        \\left out: the run's last answer does not say it. Whether a check settled it is for you to see (awl
        \\log SESSION, or --calls). awl looks for English phrases: a doubt in other words is not here.
        \\
    );
    try expectView(s[0 .. std.mem.indexOf(u8, s, "{\"awl\":\"end\"").? - 1], .doubts, 100, true,
        \\{"type":"doubt","t":"2026-12-12T10:00:01.000Z","run":1,"answer":"left out","place":1,"text":"A tab in a name is unlikely."}
        \\{"type":"doubt","t":"2026-12-12T10:00:01.000Z","run":1,"answer":"named","text":"I'll assume UTF-8 input files."}
        \\
    );
    try expectView("{\"awl\":\"0.6.1\",\"model\":\"m0\",\"cwd\":\"/p\"}", .doubts, 100, false, "no doubt found: awl looks for English phrases in what the model wrote\n");
}

test "doubts: one that was closed with a command that failed has a row with how it ended" {
    const s =
        \\{"awl":"0.6.1","model":"m0","cwd":"/p"}
        \\{"role":"user","content":"Write it."}
        \\{"role":"assistant","content":"Done."}
        \\{"awl":"end","t":"2026-12-12T10:00:03.000Z","outcome":"done","ms":3000,"doubts":[{"text":"Is debug refused?","found":"listed","end":"done","said":"yes: `make test`","evidence":"exit 2"},{"text":"Is it fast?","found":"listed","end":"done","said":"yes: `make bench`"}]}
    ;
    try expectView(s, .doubts, 100, true,
        \\{"type":"doubt_closed","t":"2026-12-12T10:00:03.000Z","run":1,"evidence":"exit 2","said":"yes: `make test`","text":"Is debug refused?"}
        \\
    );
}

test "doubts: the place is the one at the answer that awl gives back, with the task's words and the ones typed while it worked" {
    const s =
        \\{"awl":"0.6.1","model":"m0","cwd":"/p"}
        \\{"awl":"prompt","t":"2026-12-12T10:00:00.000Z","by":"user"}
        \\{"role":"user","content":"print the ledger"}
        \\{"role":"assistant","content":"","reasoning_content":"The cache directory should be fine. The ledger should be fine. The invoice total currency should be fine. Hidden tests probably don't cover tabs.","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make\"}"}}]}
        \\{"role":"tool","tool_call_id":"a","content":"ok"}
        \\{"role":"assistant","content":"I wait for the build."}
        \\{"awl":"prompt","t":"2026-12-12T10:00:01.000Z","by":"awl"}
        \\{"role":"user","content":"[awl: job 1 ended]"}
        \\{"role":"assistant","content":"","reasoning_content":"The font folder should be fine.","tool_calls":[{"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make\"}"}}]}
        \\{"role":"tool","tool_call_id":"b","content":"ok"}
        \\{"awl":"prompt","t":"2026-12-12T10:00:02.000Z","by":"steer"}
        \\{"role":"user","content":"and invoice currency"}
        \\{"role":"assistant","content":"Done. The tests probably don't cover tabs."}
        \\{"awl":"prompt","t":"2026-12-12T10:00:03.000Z","by":"awl"}
        \\{"role":"user","content":"[awl: the work is not done yet. While you worked you wrote the lines below, and nothing shows that they were settled."}
        \\{"role":"assistant","content":"Done.","reasoning_content":"Negative widths should be fine."}
        \\{"awl":"end","t":"2026-12-12T10:00:04.000Z","outcome":"done","ms":3000,"added":"Not settled:\n- \"The cache directory should be fine.\""}
    ;
    try expectView(s, .doubts, 100, true,
        \\{"type":"doubt","run":1,"answer":"named","place":4,"text":"The cache directory should be fine."}
        \\{"type":"doubt","run":1,"answer":"left out","place":3,"text":"The ledger should be fine."}
        \\{"type":"doubt","run":1,"answer":"left out","place":1,"text":"The invoice total currency should be fine."}
        \\{"type":"doubt","run":1,"answer":"left out","place":2,"text":"Hidden tests probably don't cover tabs."}
        \\{"type":"doubt","run":1,"answer":"left out","place":5,"text":"The font folder should be fine."}
        \\{"type":"doubt","run":1,"answer":"left out","text":"Negative widths should be fine."}
        \\
    );
}

test "the page's parts: calls in two lines when narrow, thoughts, JSON" {
    try expectView(fixture, .calls, 40, false,
        \\time      ! call   took  tool    result
        \\10:00:02  !    1   4.0s  bash
        \\    timed out, job 1
        \\    sleep 9; make | tail
        \\10:00:06       2    1ms  write   ok
        \\    src//a
        \\10:00:07       3    1ms  edit    ok
        \\    ./src/a
        \\--:--:--  ?    4         write
        \\    not recorded
        \\    sub/../src/a
        \\10:00:08  !    5    1ms  write
        \\    refused by sandbox
        \\    /etc/x
        \\10:00:09                 job 1   exit 0
        \\!  recorded as anything but ok, exit 0,
        \\   done or background    ?  not recorded
        \\  lines of the file that cannot be read:
        \\    1
        \\
    );
    try expectView(fixture, .thoughts, 80, false,
        \\time          #  tokens  thought
        \\10:00:01      1       7  look at the file
        \\  lines of the file that cannot be read: 1
        \\
    );
    try expectView(fixture, .calls, 80, true,
        \\{"type":"call","t":"2026-12-12T10:00:02.000Z","n":1,"ms":4000,"tool":"bash","status":"timeout","job":1,"what":"sleep 9; make | tail"}
        \\{"type":"call","t":"2026-12-12T10:00:06.000Z","n":2,"ms":1,"tool":"write","status":"ok","what":"src//a"}
        \\{"type":"call","t":"2026-12-12T10:00:07.000Z","n":3,"ms":1,"tool":"edit","status":"ok","what":"./src/a"}
        \\{"type":"call","t":null,"n":4,"tool":"write","what":"sub/../src/a"}
        \\{"type":"call","t":"2026-12-12T10:00:08.000Z","n":5,"ms":1,"tool":"write","status":"refused","by":"sandbox","what":"/etc/x"}
        \\{"type":"job","t":"2026-12-12T10:00:09.000Z","end":"exited","exit":0,"job":1}
        \\{"type":"unreadable","lines":1}
        \\
    );
}

test "a session of an older awl: a status is only what a record says, a path is not put in a folder that is not recorded" {
    const old =
        \\{"awl":"0.5.1","model":"m","cwd":"/p"}
        \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"write","arguments":"{\"path\":\"a\"}"}},{"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"make\"}"}},{"id":"c","type":"function","function":{"name":"write","arguments":"{\"path\":\"a\"}"}},{"id":"d","type":"function","function":{"name":"bash","arguments":"{\"command\":\"ls\"}"}}]}
        \\{"role":"tool","tool_call_id":"a","content":"wrote 1 bytes to a"}
        \\{"role":"tool","tool_call_id":"b","content":"\n[exit 1]"}
        \\{"awl":"tool","t":"2026-12-12T10:00:06.000Z","ms":1,"tool":"write","status":"ok"}
        \\{"role":"tool","tool_call_id":"c","content":"wrote 1 bytes to a"}
        \\{"awl":"tool","t":"2026-12-12T10:00:07.000Z","ms":1,"tool":"bash","status":"ok","exit":0}
        \\{"awl":"start","t":"2026-12-12T10:00:08.000Z","how":"resume","version":"0.5.1"}
    ;
    try expectView(old, .calls, 80, false,
        \\time      ! call   took  tool    result       what
        \\--:--:--  ?    1         write   not recorded a
        \\--:--:--  ?    2         bash    not recorded make
        \\10:00:06       3    1ms  write   ok           a
        \\--:--:--  ?    4         bash    not recorded ls
        \\10:00:07            1ms  bash    exit 0       (which call: not recorded)
        \\!  recorded as anything but ok, exit 0, done or background    ?  not recorded
        \\
    );
    try expectView(old, .files, 80, false,
        \\Paths that write and edit wrote, and the calls that did
        \\  a (as given: its folder is not recorded)  #1? #3
        \\  Commands, subagents, other tools and you can change files too: which ones is
        \\    not recorded.
        \\
    );
    try expectView(old, .instructions, 80, false,
        \\Instructions given to the model
        \\  10:00:08  start resume: not recorded
        \\
    );
}

test "a long tool name: the row is no wider than the terminal, --full has the whole name" {
    const long = "mcp__github__" ++ "add_issue_comment_" ** 2 ++ "add_issue_comme";
    const text =
        "{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"a\",\"function\":{\"name\":\"mcp__fake__echo_twice\",\"arguments\":\"{\\\"x\\\":1,\\\"y\\\":\\\"0123456789012345678901234567890123456789\\\"}\"}}," ++
        "{\"id\":\"b\",\"function\":{\"name\":\"" ++ long ++ "\",\"arguments\":\"{\\\"x\\\":1}\"}}]}\n" ++
        "{\"awl\":\"tool\",\"t\":\"2026-12-12T10:00:06.000Z\",\"ms\":1,\"tool\":\"mcp__fake__echo_twice\",\"id\":\"a\",\"status\":\"ok\"}\n" ++
        "{\"awl\":\"tool\",\"t\":\"2026-12-12T10:00:07.000Z\",\"ms\":1,\"tool\":\"" ++ long ++ "\",\"id\":\"b\",\"status\":\"refused\",\"by\":\"sandbox\"}\n";
    try expectView(text, .calls, 80, false,
        \\time      ! call   took  tool    result       what
        \\10:00:06       1    1ms  mcp__fake__echo_twice ok           {"x":1,"y":"0123456…
        \\10:00:07  !    2    1ms  mcp__github__add_issue_comment_add_… refused by sandbox
        \\    {"x":1}
        \\!  recorded as anything but ok, exit 0, done or background    ?  not recorded
        \\
    );
    var z = log.Zone{};
    for ([_]usize{ 60, 71, 72, 80, 99, 100, 120, 160 }) |w| {
        var o = Buf.init(1 << 16);
        defer o.free();
        try render(&o, text, .calls, .{ .zone = &z, .width = w }, false);
        var it = std.mem.splitScalar(u8, o.items(), '\n');
        while (it.next()) |l| if (!std.mem.startsWith(u8, l, "!  recorded")) try tst.expect(fit.cols(l) <= w);
        o.truncate(0);
        try render(&o, text, .calls, .{ .zone = &z, .width = w, .full = true }, false);
        try tst.expect(std.mem.indexOf(u8, o.items(), " " ++ long ++ " refused by sandbox") != null);
    }
}

test "no row of the page is wider than the window, a path keeps its end, and --full cuts nothing" {
    const deep = "/home/you/a-project-with-a-long-name/packages/backend/src/handlers/authentication/session.zig";
    const text = "{\"awl\":\"0.7.1\",\"model\":\"m0\",\"cwd\":\"/home/you/a-project-with-a-long-name/packages/backend\"}\n" ++
        "{\"awl\":\"start\",\"t\":\"2026-12-12T10:00:00.000Z\",\"how\":\"new\",\"version\":\"0.7.1\",\"cwd\":\"/home/you/a-project-with-a-long-name/packages/backend\",\"model\":\"a-provider/a-model-with-a-name-of-many-words-and-numbers-2026-12\",\"instructions\":[{\"as\":\"agents\",\"file\":\"" ++ deep ++ "\",\"bytes\":19400,\"state\":\"out\",\"why\":\"over the 24 KB limit for all of them\"}]}\n" ++
        "{\"role\":\"assistant\",\"content\":\"\",\"reasoning_content\":\"a thought of some length, longer than a window\",\"tool_calls\":[{\"id\":\"a\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"" ++ deep ++ "\\\"}\"}}]}\n" ++
        "{\"awl\":\"tool\",\"t\":\"2026-12-12T10:00:08.000Z\",\"ms\":1,\"tool\":\"write\",\"id\":\"a\",\"status\":\"ok\"}\n" ++
        "{\"awl\":\"start\",\"t\":\"2026-12-12T10:00:09.000Z\",\"how\":\"resume\",\"instructions\":[]}\n" ** 2 ++ "{\"awl\":\"start\",\"t\":\"2026-12-12T10:00:09.000Z\",\"how\":\"resume\"}\n" ++ fixture ++
        "\n{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"z\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"some/folder/with/a/name/a.zig\\\"}\"}}]}\n";
    var z = log.Zone{};
    var o = Buf.init(1 << 16);
    defer o.free();
    for (30..130) |w| for ([_]View{ .review, .thoughts }) |view| {
        o.truncate(0);
        try render(&o, text, view, .{ .zone = &z, .width = w }, false);
        var it = std.mem.splitScalar(u8, o.items(), '\n');
        while (it.next()) |l| {
            errdefer std.debug.print("{d} columns: {s}\n", .{ w, l });
            try tst.expect(fit.cols(l) <= w);
        }
        if (view == .review) try tst.expect(std.mem.indexOf(u8, o.items(), "session.zig") != null and std.mem.indexOf(u8, o.items(), if (w < 120) "…" else deep) != null);
    };
    o.truncate(0);
    try render(&o, text, .review, .{ .zone = &z, .width = 30, .full = true }, false);
    try tst.expect(std.mem.indexOf(u8, o.items(), "  " ++ deep ++ "  agents: over the 24 KB limit for all of them\n") != null);
    try tst.expect(std.mem.indexOf(u8, o.items(), "\n  " ++ deep ++ "  #1\n") != null);
}

test "a prompt of a subagent is its parent's; the network, a command that had it, and what a command left running are named" {
    try expectView(
        \\{"awl":"0.7.1","model":"m","parent":"/s/p.jsonl","cwd":"/p"}
        \\{"awl":"prompt","t":"2026-12-12T10:00:00.000Z","by":"user","note_lines":0}
        \\{"role":"user","content":"look into it"}
        \\{"awl":"network","t":"2026-12-12T10:00:01.000Z","network":"on","by":"user"}
        \\{"role":"assistant","content":"","tool_calls":[{"id":"a","type":"function","function":{"name":"bash","arguments":"{\"command\":\"curl x\"}"}},{"id":"b","type":"function","function":{"name":"bash","arguments":"{\"command\":\"serve &\"}"}}]}
        \\{"awl":"tool","t":"2026-12-12T10:00:02.000Z","ms":1,"tool":"bash","id":"a","status":"ok","exit":0,"net":true}
        \\{"role":"tool","tool_call_id":"a","content":"x"}
        \\{"awl":"tool","t":"2026-12-12T10:00:03.000Z","ms":1,"tool":"bash","id":"b","status":"ok","exit":0,"job":1}
        \\{"role":"tool","tool_call_id":"b","content":"y"}
    , .calls, 100, false,
        \\time      ! call   took  tool    result             what
        \\10:00:02       1    1ms  bash    exit 0, network    curl x
        \\10:00:03       2    1ms  bash    exit 0, job 1      serve &
        \\!  recorded as anything but ok, exit 0, done or background    ?  not recorded
        \\
    );
    try expectView(
        \\{"awl":"0.7.1","model":"m","parent":"/s/p.jsonl","cwd":"/p"}
        \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","how":"new","version":"0.7.1","network":"ask","instructions":[]}
        \\{"awl":"prompt","t":"2026-12-12T10:00:00.000Z","by":"parent","note_lines":0}
        \\{"role":"user","content":"look into it"}
        \\{"awl":"network","t":"2026-12-12T10:00:01.000Z","network":"on","by":"user"}
        \\{"awl":"prompt","t":"2026-12-12T10:00:02.000Z","by":"user","note_lines":0}
        \\{"role":"user","content":"typed"}
    , .review, 100, true,
        \\{"type":"session","cwd":"/p","models":["m"],"first_record":"2026-12-12T10:00:00.000Z","last_record":"2026-12-12T10:00:02.000Z","last_record_is":"prompt","prompts":2,"requests":0,"requests_ms":0,"calls":0,"calls_ms":0,"answers":0,"answers_ms":0,"tokens_in":0,"tokens_cached":0,"tokens_out":0}
        \\{"type":"start","t":"2026-12-12T10:00:00.000Z","how":"new","version":"0.7.1"}
        \\{"type":"prompt","t":"2026-12-12T10:00:00.000Z","by":"parent","what":"look into it"}
        \\{"type":"network","t":"2026-12-12T10:00:01.000Z","by":"user","network":"on"}
        \\{"type":"prompt","t":"2026-12-12T10:00:02.000Z","by":"user","what":"typed"}
        \\{"type":"not_in_the_record","what":"which part of a command failed, in a pipe or a list of commands: there is one exit code"}
        \\{"type":"not_in_the_record","what":"how a background job ended, when awl did not see its end"}
        \\{"type":"not_in_the_record","what":"what a command left running with none of its output open to awl (`cmd >log 2>&1 &`)"}
        \\{"type":"not_in_the_record","what":"what a subagent did, and its tokens: it has a session of its own"}
        \\{"type":"not_in_the_record","what":"whether the model followed an instruction, and whether the work is right"}
        \\
    );
}

test "a prompt is the user's words: awl's notes before it are left out, typed text never" {
    const sh = "{\"awl\":\"prompt\",\"t\":\"2026-12-12T10:00:00.000Z\",\"by\":\"user\"";
    for ([_][3][]const u8{
        .{ ",\"note_lines\":2", "[Mode is now auto: x]\\n\\ngo", "go" },
        .{ ",\"note_lines\":7", "[The user ran `a` in the shell:\\n]\\n\\nb\\n]\\n[Mode is x]\\n\\ngo]\\n\\non", "go]\\n\\non" },
        .{ ",\"note_lines\":0", "[The user is right]\\n\\ngo", "[The user is right]\\n\\ngo" },
        .{ ",\"note_lines\":9", "[a]\\n\\ngo", "[a]\\n\\ngo" },
        .{ "", "[The user ran /undo. x]\\n[The user ran `a` in the shell:\\nb\\n]\\n\\ngo", "go" },
        .{ "", "[Plan mode is on: x]\\n\\ngo", "go" },
        .{ "", "[background job 1 (a) exited with code 0; output in x]\\n\\n\\ngo", "\\ngo" },
        .{ "", "[The user ran `a` in the shell:\\n]\\n\\nb\\n]\\n\\ngo", "[The user ran `a` in the shell:\\n]\\n\\nb\\n]\\n\\ngo" },
        .{ "", "[background agent 1 (a) is done; its answer:]\\n[b]\\n\\nc\\n\\n\\ngo", "[background agent 1 (a) is done; its answer:]\\n[b]\\n\\nc\\n\\n\\ngo" },
        .{ "", "[a list]\\n\\ngo", "[a list]\\n\\ngo" },
        .{ "", "[The user is right", "[The user is right" },
    }) |c| {
        var b = Buf.init(1 << 12);
        defer b.free();
        put(&b, &.{ sh, c[0], "}\n{\"role\":\"user\",\"content\":\"", c[1], "\"}\n" });
        var z = log.Zone{};
        var o = Buf.init(1 << 16);
        defer o.free();
        try render(&o, b.items(), .review, .{ .zone = &z }, true);
        const from = std.mem.indexOf(u8, o.items(), "\"what\":\"").? + 8;
        try tst.expectEqualStrings(c[2], o.items()[from..std.mem.indexOfPos(u8, o.items(), from, "\"}").?]);
    }
}

test "absolute: only what is certain is closed up" {
    var mem: [4096]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&mem);
    for ([_][3][]const u8{
        .{ "/p", "a", "/p/a" },       .{ "/p/", "./a//b/./c", "/p/a/b/c" }, .{ "/p", "x/../a", "/p/x/../a" },
        .{ "/p", "../a", "/p/../a" }, .{ "", "//etc//x", "/etc/x" },        .{ "/", ".a/..b", "/.a/..b" },
    }) |c| try tst.expectEqualStrings(c[2], (try absolute(fba.allocator(), c[0], c[1])).?);
    try tst.expectEqual(null, try absolute(fba.allocator(), "", "a"));
    try tst.expectEqual(null, try absolute(fba.allocator(), "rel", "a"));
    try tst.expectEqual(null, try absolute(fba.allocator(), "/p", ""));
}

test "a key is masked before a row is cut, also one written with escapes" {
    const key = "sk" ++ "-proj-Q7d9KfL2mN4pR6sT8vW0xY2zA4bC6eG8hJ0k";
    var b = Buf.init(1 << 16);
    defer b.free();
    b.add("{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"a\",\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"echo \\\\u0073" ++ key[1..] ++ "\\\"}\"}}]}\n");
    var z = log.Zone{};
    var width: usize = 72;
    while (width < 120) : (width += 1) {
        var o = Buf.init(1 << 16);
        defer o.free();
        try render(&o, b.items(), .calls, .{ .zone = &z, .width = width }, false);
        try tst.expect(std.mem.indexOf(u8, o.items(), "echo [") != null);
        try tst.expect(std.mem.indexOf(u8, o.items(), "Q7d") == null);
    }
}

test "review: a file made by hand adds no row, and arguments of no use to a call do not hide its path" {
    try expectView(
        \\{"awl":"0.6.1","model":"m1","cwd":"/p"}
        \\{"awl":"start","t":"2026-12-12T10:00:00.000Z","how":"new","version":"0.6.1","cwd":"/p","model":"m1","instructions":[{"as":"x\n10:00:09       9    1ms  bash    exit 0  make test","file":"","bytes":1,"state":"sent"}]}
    , .instructions, 80, false,
        \\Instructions given to the model
        \\  10:00:00  start new
        \\    sent          1 B  (built in)
        \\    x 10:00:09       9    1ms  bash    exit 0  make test
        \\
    );
    try expectView(
        \\{"awl":"0.6.1","model":"m1","cwd":"/p"}
        \\{"role":"assistant","content":null,"tool_calls":[{"id":"a","type":"function","function":{"name":"write","arguments":"{\"path\":\"b\",\"content\":\"x\",\"command\":[\"q\"]}"}}]}
        \\{"awl":"tool","t":"2026-12-12T10:00:06.000Z","ms":1,"tool":"write","id":"a","status":"ok","by":"mode"}
        \\{"role":"tool","tool_call_id":"a","content":"wrote b"}
    , .files, 80, false,
        \\Paths that write and edit wrote, and the calls that did
        \\  b (as given: its folder is not recorded)  #1
        \\  Commands, subagents, other tools and you can change files too: which ones is
        \\    not recorded.
        \\
    );
}
