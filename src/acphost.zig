const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const mcp = @import("mcp.zig");
const acp = @import("acp.zig");
const agents = @import("agents.zig");

const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const Session = struct {
    child: agents.Child,
    from: acp.Lines,
    id_b: [64]u8 = undefined,
    id_n: usize = 0,
    owed: Buf = Buf.init(1 << 16),
    in_turn: bool = false,
    closed: bool = false,
    end_by: u64 = 0,
    next: Buf = Buf.init(256 << 20),
    why: Buf = Buf.init(1 << 16),

    fn id(s: *const Session) []const u8 {
        return s.id_b[0..s.id_n];
    }
};

const most_sessions = 64;
var sessions: [most_sessions]?Session = @splat(null);
var editor: acp.Lines = .{ .fd = sys.stdin };
var out = Buf.init(1 << 20);
var scratch: acp.Scratch = .{};
var options: []const [*:0]const u8 = &.{};

fn flush() void {
    editor_gone = editor_gone or sys.written(sys.stdout, out.items()) < out.len;
    out.truncate(0);
}
var editor_gone = false;

fn answer(id: ?[]const u8, result: []const u8) void {
    acp.writeResult(&out, id orelse return, result);
    flush();
}

fn refuse(id: ?[]const u8, code: acp.Code, why: []const u8) void {
    acp.writeError(&out, id orelse return, code, why);
    flush();
}

pub fn main(args: []const [*:0]const u8, version: []const u8) u8 {
    if (args.len > 0) {
        const first = std.mem.span(args[0]);
        if (eql(u8, first, "-h") or eql(u8, first, "--help")) {
            sys.show(sys.stdout, usage);
            return 0;
        }
    }
    if (sys.isatty(sys.stdin)) {
        sys.show(sys.stderr, usage);
        return 2;
    }
    options = args;
    blockPipeSignal();
    while (!editor_gone) {
        var fds: [most_sessions + 1]linux.pollfd = undefined;
        var whose: [most_sessions + 1]usize = undefined;
        fds[0] = .{ .fd = editor.fd, .events = linux.POLL.IN, .revents = 0 };
        const n = 1 + watch(fds[1..], whose[1..]);
        _ = sys.poll(&fds, n, if (endLate()) 200 else -1);
        for (fds[1..n], whose[1..n]) |f, i| if (f.revents != 0) relay(i);
        if (fds[0].revents == 0) continue;
        if (!editor.more()) break;
        while (editor.next()) |line| if (line.len > 0) handle(line, version);
    }
    endAll();
    return 0;
}

fn blockPipeSignal() void {
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .PIPE);
    _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
}

fn watch(fds: []linux.pollfd, whose: []usize) usize {
    var n: usize = 0;
    for (&sessions, 0..) |*slot, i| if (slot.*) |*s| {
        fds[n] = .{ .fd = s.from.fd, .events = linux.POLL.IN, .revents = 0 };
        whose[n] = i;
        n += 1;
    };
    return n;
}

fn endLate() bool {
    var waited_for = false;
    for (&sessions) |*slot| if (slot.*) |*s| if (s.next.len > 0) {
        waited_for = true;
        if (sys.nowNs() > s.end_by) _ = linux.kill(s.child.pid, .TERM);
    };
    return waited_for;
}

fn endAll() void {
    for (&sessions) |*slot| if (slot.*) |*s| {
        close(s);
        s.next.reset();
    };
    const until = sys.nowNs() + 5 * std.time.ns_per_s;
    while (sys.nowNs() < until) {
        var fds: [most_sessions]linux.pollfd = undefined;
        var whose: [most_sessions]usize = undefined;
        const n = watch(&fds, &whose);
        if (n == 0) return;
        _ = sys.poll(&fds, n, 1000);
        for (fds[0..n], whose[0..n]) |f, i| if (f.revents != 0) relay(i);
    }
    for (&sessions) |*slot| if (slot.*) |*s| {
        _ = linux.kill(s.child.pid, .TERM);
    };
}

fn close(s: *Session) void {
    if (s.closed) return;
    s.closed = true;
    s.end_by = sys.nowNs() + 5 * std.time.ns_per_s;
    if (s.in_turn) _ = linux.kill(s.child.pid, .INT);
    sys.close(s.child.to);
}

fn relay(i: usize) void {
    const s = &sessions[i].?;
    const goes_on = s.from.more();
    while (s.from.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == '{') {
            out.add(line);
            out.byte('\n');
            if (out.len > 512 << 10) flush();
            continue;
        }
        const told = std.enums.fromInt(acp.Told, line[0]) orelse continue;
        switch (told) {
            .opened => {
                s.id_n = @min(line.len - 1, s.id_b.len);
                @memcpy(s.id_b[0..s.id_n], line[1..][0..s.id_n]);
                s.owed.reset();
            },
            .turn_over => {
                s.in_turn = false;
                s.owed.reset();
            },
            .failed => {
                s.why.reset();
                s.why.add(line[1..]);
            },
        }
    }
    flush();
    if (goes_on) return;
    if (s.owed.len > 0) refuse(s.owed.items(), .internal, if (s.why.len > 0) s.why.items() else "awl's session ended before it answered (what it said is on stderr)");
    if (!s.closed) sys.close(s.child.to);
    sys.close(s.from.fd);
    agents.reap(s.child.pid);
    var next = s.next;
    defer next.free();
    for ([_]*Buf{ &s.from.text, &s.owed, &s.why }) |b| b.free();
    sessions[i] = null;
    if (next.len == 0) return;
    const a = scratch.fresh();
    open(a, acp.Message.read(a, next.items()) orelse return, next.items());
}

fn handle(line: []const u8, version: []const u8) void {
    const a = scratch.fresh();
    const whole = std.json.validate(a, line) catch false;
    const m = (if (whole) acp.Message.read(a, line) else null) orelse return refuse("null", if (whole) .request else .parse, if (whole) "not a JSON-RPC message" else "not JSON");
    if (m.method.len == 0) return toWhoAsked(a, m, line);
    if (eql(u8, m.method, "initialize")) return welcome(m.id, version);
    if (eql(u8, m.method, "authenticate")) return answer(m.id, "{}");
    if (eql(u8, m.method, "session/new") or eql(u8, m.method, "session/load") or eql(u8, m.method, "session/resume")) return open(a, m, line);
    const wanted = mcp.str(a, mcp.get(a, m.params, "sessionId")) orelse return refuse(m.id, .method, "awl does not have this method");
    const s = find(wanted) orelse return refuse(m.id, .params, "no session of that id is open");
    if (eql(u8, m.method, "session/close")) {
        close(s);
        return answer(m.id, "{}");
    }
    if (eql(u8, m.method, "session/cancel")) {
        if (!s.in_turn) return;
        _ = linux.kill(s.child.pid, .INT);
    }
    if (eql(u8, m.method, "session/prompt")) {
        if (s.in_turn) return refuse(m.id, .request, "a prompt already runs in this session");
        s.owed.add(m.id orelse return);
        s.in_turn = true;
    }
    pass(s, line);
}

fn find(id: []const u8) ?*Session {
    for (&sessions) |*slot| if (slot.*) |*s| if (!s.closed and s.id_n > 0 and eql(u8, s.id(), id)) return s;
    return null;
}

fn pass(s: *Session, line: []const u8) void {
    if (sys.written(s.child.to, line) == line.len) sys.show(s.child.to, "\n");
}

fn toWhoAsked(a: Allocator, m: acp.Message, line: []const u8) void {
    const id = mcp.str(a, m.id) orelse return;
    const end = std.mem.lastIndexOfScalar(u8, id, '/') orelse return;
    pass(find(id[0..end]) orelse return, line);
}

fn welcome(id: ?[]const u8, version: []const u8) void {
    var r = Buf.init(4096);
    defer r.free();
    r.add("{\"protocolVersion\":1,\"agentInfo\":{\"name\":\"awl\",\"title\":\"awl\",\"version\":");
    bufm.str(&r, version);
    r.add("},\"authMethods\":[],\"agentCapabilities\":{\"loadSession\":true," ++
        "\"promptCapabilities\":{\"image\":true,\"audio\":false,\"embeddedContext\":true}," ++
        "\"mcpCapabilities\":{\"http\":false,\"sse\":false}," ++
        "\"sessionCapabilities\":{\"resume\":{},\"close\":{}}}}");
    answer(id, r.items());
}

fn open(a: Allocator, m: acp.Message, line: []const u8) void {
    const id = m.id orelse return;
    const cwd = mcp.str(a, mcp.get(a, m.params, "cwd")) orelse "";
    if (cwd.len == 0 or cwd[0] != '/') return refuse(id, .params, "cwd must be an absolute path");
    const folder = sys.open(cwd, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return refuse(id, .params, "cwd is not a folder awl can open");
    defer sys.close(folder);
    const wanted = mcp.str(a, mcp.get(a, m.params, "sessionId")) orelse "";
    for (&sessions) |*x| if (x.*) |*s| if (s.closed and s.id_n > 0 and eql(u8, s.id(), wanted)) {
        if (s.next.len > 0) return refuse(id, .request, "this session is being loaded already");
        return s.next.add(line);
    };
    const slot = for (&sessions) |*x| {
        if (x.* == null) break x;
    } else return refuse(id, .internal, "too many sessions are open");
    const child = agents.startSession(folder, options) orelse return refuse(id, .internal, "awl could not start a process for the session");
    slot.* = .{ .child = child, .from = .{ .fd = child.from } };
    slot.*.?.owed.add(id);
    pass(&slot.*.?, line);
}

const usage =
    \\usage: awl acp [--model M] [--effort E] [--trust] ...
    \\Works for an editor instead of in this terminal, over the Agent Client Protocol (JSON-RPC on stdin and
    \\stdout). The editor starts it: docs/acp.md has the settings for Zed and JetBrains. Options are awl's own.
    \\
;
