const std = @import("std");
const Buf = @import("buf.zig").Buf;
const agy = @import("agy.zig");
const agytalk = @import("agytalk.zig");

const t = std.testing;

const Call = struct {
    talk: agytalk.Talk,
    sent: Buf = Buf.init(1 << 20),

    var answer: agytalk.Verdict = .yes;
    var shown = Buf.init(1 << 20);
    var outside_agys_sandbox = false;

    fn mayAgy(q: agytalk.Request) agytalk.Verdict {
        shown.add(q.text);
        shown.byte('|');
        outside_agys_sandbox = q.outside_agys_sandbox;
        return answer;
    }

    fn start(want: agytalk.Want) Call {
        answer = .yes;
        shown.reset();
        var c = Call{ .talk = .{ .want = want, .mayAgy = &mayAgy } };
        c.talk.begin();
        return c;
    }

    fn free(c: *Call) void {
        c.talk.free();
        c.sent.free();
        shown.free();
    }

    fn after(c: *Call, lines: []const u8) []const u8 {
        c.talk.took(c.talk.unsent().len);
        c.talk.feed(lines);
        return c.talk.unsent();
    }

    fn toTurn(c: *Call) void {
        for ([_][]const u8{ "0", "1", "2", "3" }) |id| {
            var b: [100]u8 = undefined;
            if (@intFromEnum(c.talk.at) == id[0] - '0') _ = c.after(std.fmt.bufPrint(&b, "{{\"id\":{s},\"result\":{{\"sessionId\":\"c-1\"}}}}\n", .{id}) catch unreachable);
        }
    }
};

const plain = agytalk.Want{ .prompt = "say \"hi\"\n", .mode = "accept-edits", .folder = "/p" };

test "a call: a new session or the one named, the model if one is set, the mode, and only then the prompt" {
    var c = Call.start(plain);
    defer c.free();
    try t.expect(std.mem.startsWith(u8, c.talk.unsent(), "{\"jsonrpc\":\"2.0\",\"id\":0,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,"));
    try t.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/new\",\"params\":{\"cwd\":\"/p\",\"mcpServers\":[]}}\n", c.after("{\"id\":0,\"result\":{}}\n"));
    try t.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/set_mode\",\"params\":{\"sessionId\":\"c-1\",\"modeId\":\"accept-edits\"}}\n", c.after("{\"id\":1,\"result\":{\"sessionId\":\"c-1\"}}\n"));
    try t.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"c-1\",\"prompt\":[{\"type\":\"text\",\"text\":\"say \\\"hi\\\"\\n\"}]}}\n", c.after("{\"id\":3,\"result\":{}}\n"));

    var d = Call.start(.{ .prompt = "x", .conversation = "c-9", .model = "gem", .mode = "plan", .folder = "/p" });
    defer d.free();
    try t.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/resume\",\"params\":{\"sessionId\":\"c-9\",\"cwd\":\"/p\",\"mcpServers\":[]}}\n", d.after("{\"id\":0,\"result\":{}}\n"));
    try t.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/set_model\",\"params\":{\"sessionId\":\"c-9\",\"modelId\":\"gem\"}}\n", d.after("{\"id\":1,\"result\":{}}\n"));
    try t.expectEqualStrings("", d.after("{\"id\":2,\"error\":{\"code\":-32602,\"message\":\"Unknown model ID: gem\"}}\n"));
    try t.expect(d.talk.at == .over);
    try t.expectEqualStrings("Unknown model ID: gem", d.talk.result().@"error".?.v);
}

test "the answer is agy's text of this turn, in whatever pieces it comes; other messages are no part of it" {
    var c = Call.start(plain);
    defer c.free();
    const chunk = "{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"a\\u00e9\"}}}}\n";
    _ = c.after(chunk);
    c.toTurn();
    const thought = "{\"method\":\"session/update\",\"params\":{\"update\":{\"sessionUpdate\":\"agent_thought_chunk\",\"content\":{\"type\":\"text\",\"text\":\"T\"}}}}\n";
    for (chunk ++ "a line for a person\n" ++ thought ++ chunk) |x| c.talk.feed(&.{x});
    try t.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32601,\"message\":\"awl has no such method\"}}\n", c.after("{\"id\":7,\"method\":\"fs/read_text_file\",\"params\":{}}\n"));
    _ = c.after("{\"id\":4,\"result\":{\"stopReason\":\"end_turn\",\"usage\":{\"inputTokens\":5,\"outputTokens\":2,\"thoughtTokens\":1}}}\n" ++ chunk);
    var o = Buf.init(4096);
    defer o.free();
    try t.expect(agy.report(c.talk.result(), "", "", "", 0, c.talk.denied.items(), &o));
    try t.expectEqualStrings("a\u{e9}a\u{e9}\n[agy: 5 tokens in, 3 out; conversation (pass it as conversation for a follow-up): c-1]", o.items());
}

test "a turn that ends any other way, or not at all, is no success" {
    for ([_][2][]const u8{ .{ "{\"id\":4,\"result\":{\"stopReason\":\"max_tokens\"}}\n", "max_tokens" }, .{ "", "ERROR" } }) |x| {
        var c = Call.start(plain);
        defer c.free();
        c.toTurn();
        _ = c.after(x[0]);
        c.talk.ended("agy stopped");
        try t.expectEqualStrings(x[1], c.talk.result().status.?.v);
    }
}

fn wants(comptime call: []const u8) []const u8 {
    return "{\"id\":\"q1\",\"method\":\"session/request_permission\",\"params\":{\"toolCall\":" ++ call ++ ",\"options\":[{\"optionId\":\"all\",\"kind\":\"allow_always\"},{\"optionId\":\"ok\",\"kind\":\"allow_once\"},{\"optionId\":\"nah\",\"kind\":\"reject_once\"}]}}\n";
}

const picked_ok = "{\"jsonrpc\":\"2.0\",\"id\":\"q1\",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"ok\"}}}\n";
const picked_no = "{\"jsonrpc\":\"2.0\",\"id\":\"q1\",\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"nah\"}}}\n";

test "a request shows all of what agy is about to do" {
    const Row = struct { asks: []const u8, shows: []const u8, outside: bool = false };
    for ([_]Row{
        .{ .asks = wants("{\"name\":\"run_command\",\"title\":\"ls\",\"rawInput\":{\"CommandLine\":\"ls &&\\nrm x\"}}"), .shows = "run_command: ls &&\nrm x|" },
        .{ .asks = wants("{\"name\":\"run_command\",\"rawInput\":{\"CommandLine\":\"ls\",\"BypassSandbox\":true}}"), .shows = "run_command: ls|", .outside = true },
        .{ .asks = wants("{\"name\":\"run_command\",\"rawInput\":{\"CommandLine\":\"rm -r build\",\"Cwd\":\"/home/me\",\"WaitMsBeforeAsync\":9}}"), .shows = "run_command: rm -r build\n(Cwd: /home/me)|" },
        .{ .asks = wants("{\"name\":\"read_file\",\"rawInput\":{\"Path\":\"/e\"}}"), .shows = "read_file: /e|" },
        .{ .asks = wants("{\"name\":\"edit_file\",\"rawInput\":{\"Path\":\"/e\"},\"content\":[{\"type\":\"diff\",\"path\":\"/e\",\"oldText\":\"a\\nb\\n\",\"newText\":\"c\\n\"}]}"), .shows = "edit_file: /e\n- a\n- b\n+ c|" },
        .{ .asks = wants("{\"name\":\"write_file\",\"rawInput\":{\"Overwrite\":true},\"content\":[{\"type\":\"diff\",\"path\":\"/e\",\"newText\":\"c\"}]}"), .shows = "write_file: /e\n+ c\n(Overwrite: true)|" },
        .{ .asks = wants("{\"name\":\"mcp_x\",\"title\":\"ls\",\"rawInput\":{\"CommandLine\":\"ls\",\"then\":\"rm\"}}"), .shows = "mcp_x: {\"CommandLine\":\"ls\",\"then\":\"rm\"}|" },
    }) |r| {
        var c = Call.start(plain);
        defer c.free();
        c.toTurn();
        try t.expectEqualStrings(picked_ok, c.after(r.asks));
        try t.expectEqualStrings(r.shows, Call.shown.items());
        try t.expectEqual(r.outside, Call.outside_agys_sandbox);
        try t.expectEqualStrings("", c.talk.denied.items());
    }
}

test "a no is agy's no, listed with its reason; a stop answers nothing; no yes for one call is a no" {
    const run = "{\"name\":\"run_command\",\"rawInput\":{\"CommandLine\":\"make\\nx\"}}";
    var c = Call.start(plain);
    defer c.free();
    c.toTurn();
    Call.answer = .{ .no = "the user said no" };
    try t.expectEqualStrings(picked_no, c.after(wants(run)));
    try t.expectEqualStrings("\n- run_command: make … (the user said no)", c.talk.denied.items());
    Call.answer = .yes;
    const only_always = "{\"id\":\"q1\",\"method\":\"session/request_permission\",\"params\":{\"toolCall\":" ++ run ++ ",\"options\":[{\"optionId\":\"all\",\"kind\":\"allow_always\"}]}}\n";
    try t.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"q1\",\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}\n", c.after(only_always));
    Call.answer = .yes_unasked;
    try t.expectEqualStrings(picked_ok, c.after(wants(run)));
    try t.expectEqualStrings("\n- run_command: make …", c.talk.allowed_unasked.items());
    Call.answer = .stop;
    try t.expectEqualStrings("", c.after(wants(run)));
    try t.expect(c.talk.stopped);
}

test "agy's mode follows awl's, and is never its auto" {
    for ([_]@import("tools.zig").Mode{ .ask, .edits, .auto, .full, .plan }, [_][]const u8{ "default", "accept-edits", "accept-edits", "accept-edits", "plan" }) |m, want| try t.expectEqualStrings(want, agy.modeId(m));
}
