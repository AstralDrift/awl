const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const mcp = @import("mcp.zig");
const ui = @import("ui.zig");
const tools = @import("tools.zig");
const agent = @import("agent.zig");
const session = @import("session.zig");
const sandbox = @import("sandbox.zig");
const personal = @import("personal.zig");
const redact = @import("redact.zig");
const image = @import("image.zig");
const marked = @import("marked.zig");
const prompts = @import("prompts.zig");
const skills = @import("skills.zig");
const tui = @import("tui.zig");
const fit = @import("fit.zig");
const cutUtf8 = @import("agents.zig").cutUtf8;

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Lines = struct {
    fd: sys.fd_t,
    text: Buf = Buf.init(256 << 20),
    from: usize = 0,
    searched: usize = 0,

    pub fn next(l: *Lines) ?[]const u8 {
        const all = l.text.items();
        const end = std.mem.indexOfScalarPos(u8, all, l.searched, '\n') orelse {
            l.searched = all.len;
            return null;
        };
        const line = all[l.from..end];
        l.from = end + 1;
        l.searched = l.from;
        return std.mem.trim(u8, line, " \t\r");
    }

    pub fn more(l: *Lines) bool {
        if (l.from > 0) {
            const rest = l.text.items()[l.from..];
            std.mem.copyForwards(u8, l.text.items(), rest);
            l.text.truncate(rest.len);
            l.searched -= l.from;
            l.from = 0;
        }
        const room = l.text.extend(64 << 10);
        const n = if (room.len == 0) 0 else sys.read(l.fd, room) catch 0;
        l.text.truncate(l.text.len - (room.len - n));
        return n > 0;
    }
};

pub const Message = struct {
    id: ?[]const u8 = null,
    method: []const u8 = "",
    params: ?[]const u8 = null,
    result: ?[]const u8 = null,
    failed: ?[]const u8 = null,

    pub fn read(a: Allocator, line: []const u8) ?Message {
        var j = mcp.J.open(a, line, false) orelse return null;
        var m = Message{};
        while (j.entry()) |e| {
            if (eql(u8, e.k, "id")) {
                m.id = e.v;
            } else if (eql(u8, e.k, "method")) {
                m.method = mcp.str(a, e.v) orelse "";
            } else if (eql(u8, e.k, "params")) {
                m.params = e.v;
            } else if (eql(u8, e.k, "result")) {
                m.result = e.v;
            } else if (eql(u8, e.k, "error")) {
                m.failed = e.v;
            }
        }
        return m;
    }
};

pub const Scratch = struct {
    region: Buf = Buf.init(1 << 30),
    fba: std.heap.FixedBufferAllocator = undefined,

    pub fn fresh(s: *Scratch) Allocator {
        s.region.reset();
        s.fba = std.heap.FixedBufferAllocator.init(s.region.extend(s.region.cap));
        return s.fba.allocator();
    }
};

pub const Code = enum(i32) { parse = -32700, request = -32600, method = -32601, params = -32602, internal = -32603 };

pub fn writeResult(o: *Buf, id: []const u8, result: []const u8) void {
    o.add("{\"jsonrpc\":\"2.0\",\"id\":");
    o.add(id);
    o.add(",\"result\":");
    o.add(result);
    o.add("}\n");
}

pub fn writeError(o: *Buf, id: []const u8, code: Code, why: []const u8) void {
    o.add("{\"jsonrpc\":\"2.0\",\"id\":");
    o.add(id);
    o.print(",\"error\":{{\"code\":{d},\"message\":", .{@intFromEnum(code)});
    bufm.str(o, why);
    o.add("}}\n");
}

pub const Told = enum(u8) { opened = 'S', turn_over = 'E', failed = 'F' };

pub var on = false;
pub var capture: ?*Buf = null;

var in: Lines = .{ .fd = -1 };
var out: sys.fd_t = -1;
var out_b = Buf.init(256 << 20);
var scratch: Scratch = .{};

var id_b: [64]u8 = undefined;
pub var session_id: []const u8 = "";
var opening = Buf.init(4096);
var opens: enum { new, load, @"resume" } = .new;
var resume_b: [512]u8 = undefined;
var editors_servers = Buf.init(4 << 20);

fn flush() void {
    if (capture) |c| c.add(out_b.items()) else sys.writeAll(out, out_b.items()) catch {
        tools.killJobs();
        mcp.stop();
        sys.exit(1);
    };
    out_b.truncate(0);
}

fn tell(what: Told, text: []const u8) void {
    out_b.byte(@intFromEnum(what));
    out_b.add(text);
    out_b.byte('\n');
    flush();
}

fn answer(to: []const u8, result: []const u8) void {
    writeResult(&out_b, to, result);
    flush();
}

fn refuse(to: ?[]const u8, code: Code, why: []const u8) void {
    writeError(&out_b, to orelse return, code, why);
    flush();
}

pub fn failedToStart() void {
    if (on) tell(.failed, std.mem.sliceTo(@import("summary.zig").lastError(), '\n'));
}

pub fn takeRequest() bool {
    in.fd = moved(sys.stdin) orelse return false;
    out = moved(sys.stdout) orelse return false;
    ui.sink = &sink;
    const line = while (true) {
        if (in.next()) |l| break l;
        if (!in.more()) return false;
    };
    const a = scratch.fresh();
    const m = Message.read(a, line) orelse return false;
    opening.add(m.id orelse return false);
    opens = if (eql(u8, m.method, "session/load")) .load else if (eql(u8, m.method, "session/resume")) .@"resume" else .new;
    editors_servers.add(mcp.get(a, m.params, "mcpServers") orelse "");
    if (opens == .new) return true;
    const name = mcp.str(a, mcp.get(a, m.params, "sessionId")) orelse "";
    session_id = fileOf(name, &resume_b) orelse {
        tell(.failed, "sessionId is not one of awl's sessions");
        return false;
    };
    return true;
}

fn moved(fd: sys.fd_t) ?sys.fd_t {
    const kept = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 3);
    if (linux.errno(kept) != .SUCCESS) return null;
    const nothing = linux.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(nothing) != .SUCCESS) return null;
    defer sys.close(@intCast(nothing));
    if (linux.errno(linux.dup2(@intCast(nothing), fd)) != .SUCCESS) return null;
    return @intCast(kept);
}

fn fileOf(name: []const u8, b: []u8) ?[]const u8 {
    if (name.len == 0 or name.len > id_b.len) return null;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return null;
    var db: [400]u8 = undefined;
    const p = std.fmt.bufPrint(b, "{s}/{s}.jsonl", .{ session.dirPath(&db) orelse return null, name }) catch return null;
    return if (sys.exists(p)) p else null;
}

pub fn resumes() ?[]const u8 {
    return if (opens == .new) null else session_id;
}

pub fn addServers() void {
    mcp.addFromEditor(editors_servers.items());
}

pub fn serve() u8 {
    const file = std.fs.path.stem(session.path);
    session_id = if (file.len == 0) std.fmt.bufPrint(&id_b, "unsaved-{d}", .{linux.getpid()}) catch return 1 else blk: {
        const n = @min(file.len, id_b.len);
        @memcpy(id_b[0..n], file[0..n]);
        break :blk id_b[0..n];
    };
    agent.stop = &cancelCame;
    tools.ask = &ask;
    tools.ask_plan = &askPlan;
    tools.ask_question = &askQuestion;
    if (tools.mode == .plan) agent.mode_note = tui.planNote();
    said_mode = tools.mode;
    if (opens == .load) replay();
    tell(.opened, session_id);
    var r = Buf.init(16 << 10);
    defer r.free();
    r.byte('{');
    if (opens == .new) {
        r.add("\"sessionId\":");
        bufm.str(&r, session_id);
        r.byte(',');
    }
    addModes(&r);
    r.byte('}');
    answer(opening.items(), r.items());
    while (true) {
        const line = in.next() orelse if (in.more()) continue else return 0;
        const a = scratch.fresh();
        const m = Message.read(a, line) orelse continue;
        if (eql(u8, m.method, "session/prompt")) {
            turn(a, m);
        } else if (eql(u8, m.method, "session/cancel")) {
            sys.drainSignals();
        } else other(a, m);
    }
}

fn addModes(o: *Buf) void {
    o.add("\"modes\":{\"currentModeId\":");
    bufm.str(o, @tagName(tools.mode));
    o.add(",\"availableModes\":[");
    for (std.enums.values(tools.Mode), 0..) |m, i| {
        if (i > 0) o.byte(',');
        o.add("{\"id\":");
        bufm.str(o, @tagName(m));
        o.add(",\"name\":");
        bufm.str(o, tools.modeName(m));
        o.add(",\"description\":");
        bufm.str(o, tools.modeDesc(m));
        o.byte('}');
    }
    o.add("]}");
}

fn other(a: Allocator, m: Message) void {
    if (m.method.len == 0) return;
    if (!eql(u8, m.method, "session/set_mode")) return refuse(m.id, .method, "awl does not have this method");
    const want = mcp.str(a, mcp.get(a, m.params, "modeId")) orelse "";
    const mode = std.meta.stringToEnum(tools.Mode, want) orelse return refuse(m.id, .params, "modeId is none of awl's modes");
    tui.changeMode(mode);
    said_mode = mode;
    if (m.id) |to| answer(to, "{}");
}

var cancelled = false;
var stopped_at_question = false;

fn cancelCame() bool {
    while (waiting(in.fd)) {
        if (!in.more()) return true;
        while (in.next()) |line| _ = during(line);
    }
    return cancelled;
}

fn waiting(fd: sys.fd_t) bool {
    var p = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    const n = sys.poll(&p, 1, 0);
    return linux.errno(n) == .SUCCESS and n > 0;
}

fn during(line: []const u8) ?Message {
    const a = scratch.fresh();
    const m = Message.read(a, line) orelse return null;
    if (m.method.len == 0) return m;
    if (eql(u8, m.method, "session/cancel")) cancelled = true else other(a, m);
    return null;
}

fn turn(a: Allocator, m: Message) void {
    var to = Buf.init(1 << 16);
    defer to.free();
    to.add(m.id orelse return);
    var typed = Buf.init(64 << 20);
    defer typed.free();
    addPrompt(a, mcp.get(a, m.params, "prompt") orelse "", &typed);
    const text = marked.Text{ .bytes = typed.items() };
    if (std.mem.trim(u8, text.bytes, " \n\t").len == 0) {
        tell(.turn_over, "");
        return refuse(to.items(), .params, "the prompt is empty");
    }
    cancelled = false;
    stopped_at_question = false;
    text_open = false;
    warnFirst();
    if (!begin(text)) {
        said(prompts.skill_refusal.items(), true);
        prompts.skill_refusal.reset();
        tell(.turn_over, "");
        return answer(to.items(), "{\"stopReason\":\"end_turn\"}");
    }
    ui.startTurn();
    const o = agent.run();
    ui.endTurn();
    if (call.open) finish("failed", "");
    sayMode();
    sayUsage();
    if (cancelled) sys.drainSignals();
    tell(.turn_over, "");
    const reason = stopReason(o, cancelled, stopped_at_question) orelse
        return refuse(to.items(), .internal, @import("summary.zig").lastError());
    var r: [64]u8 = undefined;
    answer(to.items(), std.fmt.bufPrint(&r, "{{\"stopReason\":\"{s}\"}}", .{reason}) catch unreachable);
}

pub fn stopReason(o: agent.Outcome, by_client: bool, at_question: bool) ?[]const u8 {
    if (by_client) return "cancelled";
    return switch (o) {
        .done => "end_turn",
        .cancelled => if (at_question) "end_turn" else "cancelled",
        .max_steps, .deadline => "max_turn_requests",
        .budget => "max_tokens",
        .failed => null,
    };
}

fn begin(text: marked.Text) bool {
    if (text.bytes.len > 1 and text.bytes[0] == '/') {
        var full = Buf.init(8 << 20);
        defer full.free();
        var desc = Buf.init(4096);
        defer desc.free();
        const kind = prompts.expandLine(agent.projectRoot(tools.workdir()), text, &full, &desc) catch return false;
        if (kind != null) {
            agent.user(full.items(), text);
            return true;
        }
    }
    agent.say(text, "user");
    return true;
}

var warned = false;
var warned_mode: ?tools.Mode = null;

fn warnFirst() void {
    var o = Buf.init(16 << 10);
    defer o.free();
    if (!warned) warnOnce(&o);
    warned = true;
    warnPersonal(&o);
    if (o.len > 0) said(std.mem.trimEnd(u8, o.items(), "\n"), true);
}

fn warnPersonal(o: *Buf) void {
    if (warned_mode == tools.mode) return;
    const asks_more = warned_mode != null and tools.mode == .ask;
    warned_mode = tools.mode;
    if (asks_more) return;
    const from = o.len;
    personal.warning(o);
    if (o.len == from) return;
    if (tools.mode == .ask or tools.mode == .edits) o.add(". awl puts its questions to the editor: one that is set to approve by itself answers them without you");
    o.add(".\n\n");
}

fn warnOnce(o: *Buf) void {
    var b: [96]u8 = undefined;
    if (skills.untrusted + skills.untrusted_prompts + skills.untrusted_agents > 0)
        o.print("awl did not load {s} of this repository: the folder is not trusted. To load them, run `awl` here once in a terminal and answer `a`, or start it with `awl acp --trust`.\n\n", .{skills.offText(&b, skills.untrusted, skills.untrusted_prompts, skills.untrusted_agents)});
    if (sandbox.unlockable() orelse sandbox.unusable()) |why| o.print("awl cannot run commands here: {s}. `awl setup` shows what to do.\n\n", .{why});
    if (!sandbox.enforce) o.add("awl has no sandbox here (AWL_SANDBOX=off): commands run unconfined.\n\n");
}

pub fn addPrompt(a: Allocator, blocks: []const u8, o: *Buf) void {
    var j = mcp.J.open(a, blocks, true) orelse return;
    while (j.item()) |b| {
        const kind = mcp.str(a, mcp.get(a, b, "type")) orelse continue;
        if (eql(u8, kind, "text")) {
            enter(o, mcp.str(a, mcp.get(a, b, "text")) orelse "", .typed);
        } else if (eql(u8, kind, "resource_link")) {
            addPath(o, mcp.str(a, mcp.get(a, b, "uri")) orelse continue);
        } else if (eql(u8, kind, "resource")) {
            const r = mcp.get(a, b, "resource");
            const text = mcp.str(a, mcp.get(a, r, "text"));
            const uri = mcp.str(a, mcp.get(a, r, "uri")) orelse "";
            if (text == null) {
                addPath(o, uri);
                continue;
            }
            enter(o, "\n\n[", .pasted);
            addPath(o, uri);
            enter(o, "]\n", .pasted);
            addFenced(o, text.?, .pasted);
            enter(o, "\n\n", .pasted);
        } else if (eql(u8, kind, "image")) {
            addImage(a, o, mcp.str(a, mcp.get(a, b, "data")) orelse "");
        }
    }
}

fn enter(o: *Buf, text: []const u8, source: marked.Source) void {
    const from = o.len;
    o.add(text);
    _ = marked.enter(o.items()[from..], source);
}

fn addPath(o: *Buf, uri: []const u8) void {
    const scheme = "file://";
    if (!std.mem.startsWith(u8, uri, scheme)) return enter(o, uri, .pasted);
    var path = Buf.init(uri.len);
    defer path.free();
    path.add(uri[scheme.len..]);
    enter(o, std.Uri.percentDecodeInPlace(path.items()), .pasted);
}

fn addImage(a: Allocator, o: *Buf, data: []const u8) void {
    if (!image.vision) return enter(o, "[an image was left out: " ++ image.no_vision ++ "]", .pasted);
    const n = hold(a, data) catch |e| return enter(o, switch (e) {
        error.TooLarge => "[an image was left out: it is too large to send]",
        error.TooMany => "[an image was left out: too many in one message]",
        else => "[an image was left out: not a PNG, JPEG, WebP or GIF image]",
    }, .pasted);
    var b: [16]u8 = undefined;
    enter(o, image.marker(n, &b), .pasted);
}

fn hold(a: Allocator, data: []const u8) !usize {
    const d = std.base64.standard.Decoder;
    const bytes = try a.alloc(u8, try d.calcSizeForSlice(data));
    try d.decode(bytes, data);
    return image.add(bytes);
}

fn addFenced(o: *Buf, text: []const u8, source: marked.Source) void {
    var longest: usize = 2;
    var n: usize = 0;
    for (text) |c| {
        n = if (c == '`') n + 1 else 0;
        longest = @max(longest, n);
    }
    for (0..longest + 1) |_| o.byte('`');
    o.byte('\n');
    if (source == .pasted) enter(o, text, .pasted) else o.add(text);
    if (text.len > 0 and text[text.len - 1] != '\n') o.byte('\n');
    for (0..longest + 1) |_| o.byte('`');
}

fn startUpdate(kind: []const u8) void {
    out_b.add("{\"jsonrpc\":\"2.0\",\"method\":\"session/update\",\"params\":{\"sessionId\":");
    bufm.str(&out_b, session_id);
    out_b.add(",\"update\":{\"sessionUpdate\":");
    bufm.str(&out_b, kind);
}
fn endUpdate() void {
    out_b.add("}}}\n");
    flush();
}

fn chunk(kind: []const u8, text: []const u8) void {
    startUpdate(kind);
    out_b.add(",\"content\":{\"type\":\"text\",\"text\":");
    bufm.str(&out_b, text);
    out_b.byte('}');
    endUpdate();
}

pub const sink = ui.Sink{ .text = &said, .thought = &thought, .call = &called, .input = &input, .change = &changed, .result = &resulted, .note = &noted };

var text_open = false;

fn said(text: []const u8, first: bool) void {
    if (first and text_open) chunk("agent_message_chunk", "\n\n");
    chunk("agent_message_chunk", text);
    text_open = true;
}

fn thought(text: []const u8) void {
    text_open = false;
    chunk("agent_thought_chunk", text);
}

fn noted(text: []const u8) void {
    sys.show(sys.stderr, "awl: ");
    sys.show(sys.stderr, text);
    sys.show(sys.stderr, "\n");
}

const Call = struct {
    open: bool = false,
    announced: bool = false,
    no: usize = 0,
    name_b: [80]u8 = undefined,
    name: []const u8 = "",
    title: Buf = Buf.init(1 << 20),
    path: Buf = Buf.init(1 << 16),
    diff: Buf = Buf.init(16 << 20),
    too_large: bool = false,
};
var call: Call = .{};

pub fn kindOf(name: []const u8) []const u8 {
    const known = [_][2][]const u8{ .{ "read", "read" }, .{ "write", "edit" }, .{ "edit", "edit" }, .{ "bash", "execute" }, .{ "fetch", "fetch" }, .{ "propose_plan", "switch_mode" }, .{ "agent", "think" }, .{ "advisor", "think" } };
    return for (known) |k| (if (eql(u8, k[0], name)) break k[1]) else "other";
}

fn takesPath(name: []const u8) bool {
    return eql(u8, name, "read") or eql(u8, name, "write") or eql(u8, name, "edit");
}

pub fn addTitle(o: *Buf, name: []const u8, text: []const u8) void {
    const most = 1000;
    if (eql(u8, name, "bash")) {
        const back = std.mem.startsWith(u8, text, "&");
        o.add(cutUtf8(if (back) text[1..] else text, most));
        if (back) o.add(" (in the background)");
        return;
    }
    if (takesPath(name)) o.byte(std.ascii.toUpper(name[0])) else o.add(name[0..@min(1, name.len)]);
    o.add(name[@min(1, name.len)..]);
    if (text.len == 0) return;
    o.byte(' ');
    o.add(cutUtf8(text, most));
}

fn conceal(b: *Buf) void {
    if (redact.on) b.truncate(redact.scan(b.items()).len);
}

fn called(name: []const u8, text: []const u8) void {
    if (call.open) finish("failed", "");
    call.open = true;
    call.announced = false;
    call.no += 1;
    const n = @min(name.len, call.name_b.len);
    @memcpy(call.name_b[0..n], name[0..n]);
    call.name = call.name_b[0..n];
    call.title.truncate(0);
    call.path.truncate(0);
    call.diff.truncate(0);
    call.too_large = false;
    var title = Buf.init(text.len + 256);
    defer title.free();
    addTitle(&title, call.name, text);
    conceal(&title);
    ui.spell(&call.title, title.items());
    if (!eql(u8, name, "todo") and !takesPath(name)) announce();
}

fn input(text: []const u8) void {
    if (!call.open or !takesPath(call.name)) return;
    call.path.truncate(0);
    var b: [4096]u8 = undefined;
    call.path.add(sandbox.absolute(text, tools.workdir(), &b));
}

fn addCallId(o: *Buf) void {
    o.print("\"toolCallId\":\"{d}-{d}\"", .{ linux.getpid(), call.no });
}

fn addCallHead(o: *Buf) void {
    addCallId(o);
    o.add(",\"title\":");
    bufm.str(o, call.title.items());
    o.add(",\"kind\":");
    bufm.str(o, kindOf(call.name));
    if (call.path.len == 0) return;
    o.add(",\"locations\":[{\"path\":");
    bufm.str(o, call.path.items());
    o.add("}]");
}

fn announce() void {
    if (call.announced) return;
    call.announced = true;
    text_open = false;
    startUpdate("tool_call");
    out_b.byte(',');
    addCallHead(&out_b);
    out_b.add(",\"status\":\"in_progress\"");
    endUpdate();
}

const most_in_diff = 1 << 20;

fn changed(path: []const u8, old: ?[]const u8, new: []const u8, for_approval: bool) void {
    if (!call.open) return;
    call.diff.truncate(0);
    call.too_large = new.len + (if (old) |o| o.len else 0) > most_in_diff;
    if (call.too_large) return;
    var b: [4096]u8 = undefined;
    call.diff.add("{\"type\":\"diff\",\"path\":");
    bufm.str(&call.diff, sandbox.absolute(path, tools.workdir(), &b));
    for ([_][]const u8{ ",\"oldText\":", ",\"newText\":" }, [_]?[]const u8{ old, new }, [_]bool{ false, for_approval }) |key, text, as_it_is| {
        call.diff.add(key);
        var shown = Buf.init(most_in_diff);
        defer shown.free();
        shown.add(text orelse {
            call.diff.add("null");
            continue;
        });
        if (!as_it_is) conceal(&shown);
        bufm.str(&call.diff, shown.items());
    }
    call.diff.byte('}');
}

fn resulted(text: []const u8, ok: bool) void {
    if (!call.open) return;
    if (eql(u8, call.name, "todo")) {
        call.open = false;
        if (ok) plan(text);
        return;
    }
    finish(if (ok) "completed" else "failed", text);
}

fn addText(o: *Buf, text: []const u8) void {
    var fenced = Buf.init(text.len * 2 + 64);
    defer fenced.free();
    addFenced(&fenced, text, .typed);
    o.add("{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
    bufm.str(o, fenced.items());
    o.add("}}");
}

fn finish(status: []const u8, text: []const u8) void {
    call.open = false;
    if (eql(u8, call.name, "todo")) return;
    announce();
    startUpdate("tool_call_update");
    out_b.byte(',');
    addCallId(&out_b);
    out_b.add(",\"status\":");
    bufm.str(&out_b, status);
    const shows_diff = eql(u8, status, "completed") and call.diff.len > 0;
    if (shows_diff or text.len > 0) {
        out_b.add(",\"content\":[");
        if (shows_diff) out_b.add(call.diff.items()) else addText(&out_b, text);
        out_b.byte(']');
    }
    endUpdate();
    sayMode();
}

fn plan(text: []const u8) void {
    startUpdate("plan");
    out_b.add(",\"entries\":[");
    const marks = [_][2][]const u8{ .{ "[ ] ", "pending" }, .{ "[>] ", "in_progress" }, .{ "[x] ", "completed" } };
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| for (marks) |m| {
        if (!std.mem.startsWith(u8, line, m[0])) continue;
        if (n > 0) out_b.byte(',');
        n += 1;
        out_b.add("{\"content\":");
        bufm.str(&out_b, line[m[0].len..]);
        out_b.print(",\"priority\":\"medium\",\"status\":\"{s}\"}}", .{m[1]});
    };
    out_b.byte(']');
    endUpdate();
}

var said_mode: tools.Mode = .auto;
fn sayMode() void {
    if (said_mode == tools.mode) return;
    said_mode = tools.mode;
    startUpdate("current_mode_update");
    out_b.add(",\"currentModeId\":");
    bufm.str(&out_b, @tagName(tools.mode));
    endUpdate();
}

fn sayUsage() void {
    if (agent.ctx_limit == 0) return;
    startUpdate("usage_update");
    out_b.print(",\"used\":{d},\"size\":{d}", .{ agent.ctxTokens(), agent.ctx_limit });
    endUpdate();
}

const Option = struct { id: []const u8, name: []const u8, kind: enum { allow_once, allow_always, reject_once } };
var asked: usize = 0;
var picked_b: [16]u8 = undefined;

fn askClient(why: []const u8, text: []const u8, fenced: bool, options: []const Option) ?[]const u8 {
    if (call.open) announce();
    asked += 1;
    out_b.add("{\"jsonrpc\":\"2.0\",\"id\":");
    var want = Buf.init(4096);
    defer want.free();
    want.print("\"{s}/{d}-{d}\"", .{ session_id, linux.getpid(), asked });
    out_b.add(want.items());
    out_b.add(",\"method\":\"session/request_permission\",\"params\":{\"sessionId\":");
    bufm.str(&out_b, session_id);
    out_b.add(",\"toolCall\":{");
    addCallHead(&out_b);
    out_b.add(",\"status\":\"pending\",\"content\":[");
    if (call.diff.len > 0) {
        out_b.add(call.diff.items());
        out_b.byte(',');
    }
    var body = Buf.init((text.len + why.len) * 16 + 1024);
    defer body.free();
    var spelled = Buf.init(text.len * 8 + 256);
    defer spelled.free();
    ui.spell(&spelled, text);
    ui.spell(&body, why);
    if (call.too_large) body.add(" The change is too large to show here.");
    if (why.len > 0 and text.len > 0) body.add("\n\n");
    if (fenced and text.len > 0) addFenced(&body, spelled.items(), .typed) else body.add(spelled.items());
    out_b.add("{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":");
    bufm.str(&out_b, body.items());
    out_b.add("}}]},\"options\":[");
    for (options, 0..) |o, i| {
        if (i > 0) out_b.byte(',');
        out_b.add("{\"optionId\":");
        bufm.str(&out_b, o.id);
        out_b.add(",\"name\":");
        bufm.str(&out_b, o.name);
        out_b.print(",\"kind\":\"{s}\"}}", .{@tagName(o.kind)});
    }
    out_b.add("]}}\n");
    flush();
    return awaitPick(want.items(), options);
}

fn awaitPick(want: []const u8, options: []const Option) ?[]const u8 {
    while (true) {
        while (in.next()) |line| {
            if (during(line)) |m| if (m.id != null and eql(u8, m.id.?, want)) return pickedIn(scratch.fba.allocator(), m.result, options);
            if (cancelled) return null;
        }
        var p = [_]linux.pollfd{
            .{ .fd = in.fd, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 },
        };
        _ = sys.poll(&p, 2, -1);
        if (p[1].revents != 0) {
            sys.drainSignals();
            return null;
        }
        if (p[0].revents != 0 and !in.more()) return null;
    }
}

pub fn pickedIn(a: Allocator, result: ?[]const u8, options: []const Option) ?[]const u8 {
    const picked = mcp.str(a, mcp.get(a, mcp.get(a, result, "outcome"), "optionId")) orelse return null;
    return for (options) |o| (if (eql(u8, o.id, picked)) break o.id) else null;
}

fn ask() tools.Answer {
    const first = if (tools.asking_once) "" else tools.sessionPrefix(tools.ask_command);
    const pre = if (first.len <= 40 and ui.plainAscii(first)) first else "";
    var options: [4]Option = undefined;
    options[0] = .{ .id = "yes", .name = "Yes", .kind = .allow_once };
    var n: usize = 1;
    var b: [128]u8 = undefined;
    if (pre.len > 0) {
        options[n] = .{ .id = "prefix", .name = std.fmt.bufPrint(&b, "Yes, and every `{s}` command in this session", .{pre}) catch unreachable, .kind = .allow_always };
        n += 1;
    }
    if (!tools.asking_once and (tools.mode == .ask or tools.mode == .edits)) {
        options[n] = .{ .id = "auto", .name = "Yes, and stop asking (Auto mode)", .kind = .allow_always };
        n += 1;
    }
    options[n] = .{ .id = "no", .name = "No, go on without it", .kind = .reject_once };
    const picked = askClient(tools.ask_why, tools.ask_text, true, options[0 .. n + 1]) orelse return .cancel;
    if (eql(u8, picked, "no")) return .no;
    if (eql(u8, picked, "auto")) return .always;
    if (eql(u8, picked, "prefix") and !tools.allowPrefix(pre)) ui.note("no room to keep `{s}`: it asks again next time", .{pre});
    return .yes;
}

fn askPlan(text: *Buf, _: *Buf) tools.PlanAnswer {
    const picked = askClient("", text.items(), false, &.{
        .{ .id = "auto", .name = "Carry it out in Auto", .kind = .allow_always },
        .{ .id = "ask", .name = "Carry it out, and ask before each change and command", .kind = .allow_once },
        .{ .id = "no", .name = "Keep planning", .kind = .reject_once },
    }) orelse return .cancel;
    return if (eql(u8, picked, "auto")) .yes_in_auto else if (eql(u8, picked, "ask")) .yes_in_supervised else .again;
}

fn askQuestion(text: []const u8, choices: []const []const u8, reply: *Buf) bool {
    const names = [_][]const u8{ "1", "2", "3", "4" };
    comptime std.debug.assert(names.len == tools.max_options);
    var options: [tools.max_options + 2]Option = undefined;
    for (choices, 0..) |c, i| options[i] = .{ .id = names[i], .name = c, .kind = .allow_once };
    options[choices.len] = .{ .id = "you", .name = "Decide yourself", .kind = .allow_once };
    options[choices.len + 1] = .{ .id = "stop", .name = "Stop: I will answer in a message", .kind = .reject_once };
    const picked = askClient("", text, false, options[0 .. choices.len + 2]) orelse return false;
    if (eql(u8, picked, "stop")) {
        stopped_at_question = true;
        return false;
    }
    reply.add(if (eql(u8, picked, "you")) "Decide yourself." else choices[picked[0] - '1']);
    return true;
}

fn replay() void {
    var calls: []const u8 = "";
    var region = Scratch{};
    defer region.region.free();
    for (0..agent.n_msgs) |i| {
        const a = region.fresh();
        const m = agent.message(i);
        const role = mcp.str(a, mcp.get(a, m, "role")) orelse continue;
        const content = mcp.get(a, m, "content");
        if (eql(u8, role, "user")) {
            if (agent.byAwl(i)) continue;
            var text = Buf.init(64 << 20);
            defer text.free();
            agent.promptOf(i).addPlain(&text);
            if (text.len == 0) text.add(textIn(a, content));
            if (text.len > 0) chunk("user_message_chunk", text.items());
            text_open = false;
        } else if (eql(u8, role, "assistant")) {
            const text = textIn(a, content);
            if (std.mem.trim(u8, text, " \n").len > 0) said(text, true);
            calls = mcp.get(a, m, "tool_calls") orelse "";
        } else if (eql(u8, role, "tool")) replayCall(a, calls, mcp.str(a, mcp.get(a, m, "tool_call_id")) orelse "", textIn(a, content));
    }
}

fn textIn(a: Allocator, content: ?[]const u8) []const u8 {
    if (mcp.str(a, content)) |s| return s;
    var parts = mcp.J.open(a, content orelse return "", true) orelse return "";
    return mcp.str(a, mcp.get(a, parts.item(), "text")) orelse "";
}

pub fn aboutCall(a: Allocator, name: []const u8, args: []const u8) []const u8 {
    const shown = [_][2][]const u8{
        .{ "read", "path" },         .{ "write", "path" },       .{ "edit", "path" },
        .{ "bash", "command" },      .{ "fetch", "url" },        .{ "agent", "prompt" },
        .{ "agy", "prompt" },        .{ "advisor", "question" }, .{ "question", "question" },
        .{ "propose_plan", "plan" },
    };
    const key = for (shown) |s| (if (eql(u8, s[0], name)) break s[1]) else return args;
    const text = mcp.str(a, mcp.get(a, args, key)) orelse return args;
    if (eql(u8, name, "propose_plan")) return @import("propose.zig").title(text);
    if (eql(u8, name, "question")) return fit.row(text, std.math.maxInt(usize));
    const back = mcp.get(a, args, "background") orelse return text;
    return if (eql(u8, back, "true")) std.mem.concat(a, u8, &.{ "&", text }) catch text else text;
}

fn replayCall(a: Allocator, calls: []const u8, wanted: []const u8, text: []const u8) void {
    var j = mcp.J.open(a, calls, true) orelse return;
    while (j.item()) |c| {
        if (!eql(u8, mcp.str(a, mcp.get(a, c, "id")) orelse "", wanted)) continue;
        const f = mcp.get(a, c, "function");
        const name = mcp.str(a, mcp.get(a, f, "name")) orelse return;
        const args = mcp.str(a, mcp.get(a, f, "arguments")) orelse "";
        const about = aboutCall(a, name, args);
        called(name, about);
        input(about);
        return resulted(text, true);
    }
}
