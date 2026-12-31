const std = @import("std");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const mcp = @import("mcp.zig");
const acp = @import("acp.zig");
const agy = @import("agy.zig");

const eql = std.mem.eql;

pub const Request = struct {
    text: []const u8,
    outside_agys_sandbox: bool,
};
pub const Verdict = union(enum) { yes, yes_unasked, no: []const u8, stop };

pub const Want = struct {
    prompt: []const u8,
    conversation: ?[]const u8 = null,
    model: []const u8 = "",
    mode: []const u8,
    folder: []const u8,
};

pub const Talk = struct {
    want: Want,
    mayAgy: *const fn (Request) Verdict,
    at: enum(u8) { hello, session, model, mode, turn, over } = .hello,
    stopped: bool = false,
    in: Buf = Buf.init(64 << 20),
    out: Buf = Buf.init(4 << 20),
    sent: usize = 0,
    said: Buf = Buf.init(8 << 20),
    denied: Buf = Buf.init(1 << 20),
    allowed_unasked: Buf = Buf.init(1 << 20),
    failed: Buf = Buf.init(64 << 10),
    id_b: [200]u8 = undefined,
    id: []const u8 = "",
    reason_b: [40]u8 = undefined,
    reason: []const u8 = "",
    used: ?[3]u64 = null,
    scratch: acp.Scratch = .{},

    pub fn begin(k: *Talk) void {
        k.request("initialize");
        k.out.add("{\"protocolVersion\":1,\"clientCapabilities\":{},\"clientInfo\":{\"name\":\"awl\",\"version\":\"1\"}}}\n");
    }

    pub fn free(k: *Talk) void {
        for ([_]*Buf{ &k.in, &k.out, &k.said, &k.denied, &k.allowed_unasked, &k.failed, &k.scratch.region }) |b| b.free();
    }

    pub fn unsent(k: *const Talk) []const u8 {
        return k.out.items()[k.sent..];
    }

    pub fn took(k: *Talk, n: usize) void {
        k.sent += n;
        if (k.sent < k.out.len) return;
        k.out.reset();
        k.sent = 0;
    }

    pub fn feed(k: *Talk, bytes: []const u8) void {
        const searched = k.in.len;
        k.in.add(bytes);
        const all = k.in.items();
        var from: usize = 0;
        while (std.mem.indexOfScalarPos(u8, all, @max(from, searched), '\n')) |end| {
            if (k.at == .over or k.stopped) return;
            k.line(all[from..end]);
            from = end + 1;
        }
        std.mem.copyForwards(u8, all, all[from..]);
        k.in.truncate(all.len - from);
        if (k.in.full() and k.at != .over) k.fail("a message of agy's is longer than awl reads");
    }

    pub fn ended(k: *Talk, why: []const u8) void {
        if (k.at != .over) k.fail(why);
    }

    pub fn result(k: *const Talk) agy.Result {
        const ok = k.failed.len == 0 and eql(u8, k.reason, "end_turn");
        return .{
            .conversation_id = .{ .v = k.id },
            .status = .{ .v = if (ok) "SUCCESS" else if (k.failed.len > 0) "ERROR" else k.reason },
            .response = .{ .v = k.said.items() },
            .@"error" = .{ .v = k.failed.items() },
            .usage = if (k.used) |u| .{ .input_tokens = .{ .v = u[0] }, .output_tokens = .{ .v = u[1] }, .thinking_tokens = .{ .v = u[2] } } else null,
        };
    }

    fn fail(k: *Talk, why: []const u8) void {
        k.failed.reset();
        k.failed.add(why);
        k.at = .over;
    }

    fn request(k: *Talk, method: []const u8) void {
        k.out.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":", .{ @intFromEnum(k.at), method });
    }

    fn ofSession(k: *Talk, method: []const u8) void {
        k.request(method);
        k.out.add("{\"sessionId\":");
        bufm.str(&k.out, k.id);
    }

    fn line(k: *Talk, text: []const u8) void {
        const a = k.scratch.fresh();
        const m = acp.Message.read(a, std.mem.trim(u8, text, " \t\r")) orelse return;
        if (m.method.len == 0) return k.answered(a, m);
        if (m.id) |id| {
            if (eql(u8, m.method, "session/request_permission")) return k.asked(a, id, m.params);
            return acp.writeError(&k.out, id, .method, "awl has no such method");
        }
        if (k.at != .turn or !eql(u8, m.method, "session/update")) return;
        const update = mcp.get(a, m.params, "update");
        if (!eql(u8, mcp.str(a, mcp.get(a, update, "sessionUpdate")) orelse "", "agent_message_chunk")) return;
        k.said.add(mcp.str(a, mcp.get(a, mcp.get(a, update, "content"), "text")) orelse "");
    }

    fn answered(k: *Talk, a: std.mem.Allocator, m: acp.Message) void {
        var b: [8]u8 = undefined;
        if (!eql(u8, m.id orelse return, std.fmt.bufPrint(&b, "{d}", .{@intFromEnum(k.at)}) catch unreachable)) return;
        const r = m.result orelse {
            const why = mcp.str(a, mcp.get(a, m.failed, "message")) orelse "";
            return k.fail(if (why.len > 0) why else "agy refused a request and did not say why");
        };
        sw: switch (k.at) {
            .hello => {
                k.at = .session;
                if (k.want.conversation) |c| {
                    if (!k.keepId(c)) return k.fail("agy cannot go on with this conversation");
                    k.ofSession("session/resume");
                    k.out.add(",\"cwd\":");
                } else {
                    k.request("session/new");
                    k.out.add("{\"cwd\":");
                }
                bufm.str(&k.out, k.want.folder);
                k.out.add(",\"mcpServers\":[]}}\n");
            },
            .session => {
                if (k.want.conversation == null and !k.keepId(mcp.str(a, mcp.get(a, r, "sessionId")) orelse "")) return k.fail("agy started no session");
                k.at = .model;
                if (k.want.model.len == 0) continue :sw .model;
                k.ofSession("session/set_model");
                k.out.add(",\"modelId\":");
                bufm.str(&k.out, k.want.model);
                k.out.add("}}\n");
            },
            .model => {
                k.at = .mode;
                k.ofSession("session/set_mode");
                k.out.print(",\"modeId\":\"{s}\"}}}}\n", .{k.want.mode});
            },
            .mode => {
                k.at = .turn;
                k.ofSession("session/prompt");
                k.out.add(",\"prompt\":[{\"type\":\"text\",\"text\":");
                bufm.str(&k.out, k.want.prompt);
                k.out.add("}]}}\n");
            },
            .turn => {
                const why = mcp.str(a, mcp.get(a, r, "stopReason")) orelse "";
                const n = @min(why.len, k.reason_b.len);
                @memcpy(k.reason_b[0..n], why[0..n]);
                k.reason = k.reason_b[0..n];
                if (mcp.get(a, r, "usage")) |u| {
                    var used: [3]u64 = undefined;
                    for (&used, [_][]const u8{ "inputTokens", "outputTokens", "thoughtTokens" }) |*x, key| x.* = std.fmt.parseInt(u64, mcp.get(a, u, key) orelse "", 10) catch 0;
                    k.used = used;
                }
                k.at = .over;
            },
            .over => {},
        }
    }

    fn keepId(k: *Talk, id: []const u8) bool {
        if (!agy.validConversation(id)) return false;
        @memcpy(k.id_b[0..id.len], id);
        k.id = k.id_b[0..id.len];
        return true;
    }

    fn asked(k: *Talk, a: std.mem.Allocator, id: []const u8, params: ?[]const u8) void {
        const call = mcp.get(a, params, "toolCall");
        var text = Buf.init(8 << 20);
        defer text.free();
        const outside_agys_sandbox = describeAll(a, call, &text);
        const verdict: Verdict = if (text.full()) .{ .no = "too long to show the user" } else k.mayAgy(.{ .text = text.items(), .outside_agys_sandbox = outside_agys_sandbox });
        const why = switch (verdict) {
            .stop => {
                k.stopped = true;
                return;
            },
            .yes, .yes_unasked => if (optionForThisCallOnly(a, params, "allow_once")) |o| {
                if (verdict == .yes_unasked) listed(&k.allowed_unasked, text.items(), "");
                return k.pick(id, o);
            } else "agy offered no yes for this one call",
            .no => |w| w,
        };
        listed(&k.denied, text.items(), why);
        if (optionForThisCallOnly(a, params, "reject_once")) |o| return k.pick(id, o);
        acp.writeResult(&k.out, id, "{\"outcome\":{\"outcome\":\"cancelled\"}}");
    }

    fn pick(k: *Talk, id: []const u8, option_id: []const u8) void {
        var r = Buf.init(4096);
        defer r.free();
        r.add("{\"outcome\":{\"outcome\":\"selected\",\"optionId\":");
        r.add(option_id);
        r.add("}}");
        acp.writeResult(&k.out, id, r.items());
    }
};

fn listed(o: *Buf, text: []const u8, why: []const u8) void {
    const until = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    o.print("\n- {s}{s}", .{ text[0..until], if (until < text.len) " …" else "" });
    if (why.len > 0) o.print(" ({s})", .{why});
}

fn optionForThisCallOnly(a: std.mem.Allocator, params: ?[]const u8, kind: []const u8) ?[]const u8 {
    var j = mcp.J.open(a, mcp.get(a, params, "options") orelse return null, true) orelse return null;
    while (j.item()) |o| if (eql(u8, mcp.str(a, mcp.get(a, o, "kind")) orelse "", kind)) return mcp.get(a, o, "optionId");
    return null;
}

fn describeAll(a: std.mem.Allocator, call: ?[]const u8, o: *Buf) bool {
    const args = mcp.get(a, call, "rawInput");
    const name = mcp.str(a, mcp.get(a, call, "name")) orelse mcp.str(a, mcp.get(a, call, "title")) orelse "a tool";
    o.print("{s}: ", .{name});
    if (eql(u8, name, "run_command")) if (mcp.str(a, mcp.get(a, args, "CommandLine"))) |c| {
        o.add(c);
        otherArguments(a, args, &.{ "CommandLine", "BypassSandbox", "WaitMsBeforeAsync", "toolSummary" }, o);
        return eql(u8, mcp.get(a, args, "BypassSandbox") orelse "", "true");
    };
    if ((eql(u8, name, "write_file") or eql(u8, name, "edit_file")) and changes(a, call, o)) {
        otherArguments(a, args, &.{ "Path", "Content", "Target", "Replacement", "toolSummary" }, o);
        return false;
    }
    if (eql(u8, name, "read_file")) if (mcp.str(a, mcp.get(a, args, "Path"))) |p| {
        o.add(p);
        otherArguments(a, args, &.{ "Path", "toolSummary" }, o);
        return false;
    };
    o.add(args orelse "(agy did not say what with)");
    return false;
}

fn otherArguments(a: std.mem.Allocator, args: ?[]const u8, shown_or_harmless: []const []const u8, o: *Buf) void {
    var j = mcp.J.open(a, args orelse return, false) orelse return;
    next: while (j.entry()) |e| {
        for (shown_or_harmless) |k| if (eql(u8, k, e.k)) continue :next;
        o.print("\n({s}: {s})", .{ e.k, mcp.str(a, e.v) orelse e.v });
    }
}

fn changes(a: std.mem.Allocator, call: ?[]const u8, o: *Buf) bool {
    var j = mcp.J.open(a, mcp.get(a, call, "content") orelse return false, true) orelse return false;
    var n: usize = 0;
    while (j.item()) |c| {
        if (!eql(u8, mcp.str(a, mcp.get(a, c, "type")) orelse "", "diff")) continue;
        if (n > 0) o.byte('\n');
        n += 1;
        o.add(mcp.str(a, mcp.get(a, c, "path")) orelse "");
        side(o, "\n- ", mcp.str(a, mcp.get(a, c, "oldText")) orelse "");
        side(o, "\n+ ", mcp.str(a, mcp.get(a, c, "newText")) orelse "");
    }
    return n > 0;
}

fn side(o: *Buf, mark: []const u8, text: []const u8) void {
    if (text.len == 0) return;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (it.next()) |l| {
        o.add(mark);
        o.add(l);
    }
}
