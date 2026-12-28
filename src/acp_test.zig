const std = @import("std");
const acp = @import("acp.zig");
const ui = @import("ui.zig");
const mcp = @import("mcp.zig");
const tools = @import("tools.zig");
const redact = @import("redact.zig");
const marked = @import("marked.zig");
const Buf = @import("buf.zig").Buf;
const tt = std.testing;

var sent = Buf.init(4 << 20);

fn start() void {
    sent.truncate(0);
    acp.capture = &sent;
    acp.session_id = "s";
    ui.sink = &acp.sink;
}
fn stop() void {
    ui.sink = null;
    acp.capture = null;
    acp.session_id = "";
}

const Update = struct {
    text: []const u8,

    fn has(u: Update, part: []const u8) !void {
        if (std.mem.indexOf(u8, u.text, part) == null) {
            std.debug.print("no {s} in {s}\n", .{ part, u.text });
            return error.Missing;
        }
    }
};

fn update(n: usize) !Update {
    var it = std.mem.tokenizeScalar(u8, sent.items(), '\n');
    for (0..n) |_| _ = it.next();
    const line = it.next() orelse return error.NoUpdate;
    try tt.expect(try std.json.validate(tt.allocator, line));
    return .{ .text = line };
}

test "a turn's end by its stop reason: a cancel wins, a failure has none" {
    try tt.expectEqualStrings("end_turn", acp.stopReason(.done, false, false).?);
    try tt.expectEqualStrings("cancelled", acp.stopReason(.done, true, false).?);
    try tt.expectEqualStrings("cancelled", acp.stopReason(.failed, true, false).?);
    try tt.expectEqualStrings("cancelled", acp.stopReason(.cancelled, false, false).?);
    try tt.expectEqualStrings("end_turn", acp.stopReason(.cancelled, false, true).?);
    try tt.expectEqualStrings("max_turn_requests", acp.stopReason(.max_steps, false, false).?);
    try tt.expectEqualStrings("max_tokens", acp.stopReason(.budget, false, false).?);
    try tt.expectEqual(null, acp.stopReason(.failed, false, false));
}

test "a call's title says what it does" {
    var b = Buf.init(1 << 16);
    defer b.free();
    for ([_][3][]const u8{
        .{ "bash", "zig build", "zig build" },
        .{ "bash", "&make all", "make all (in the background)" },
        .{ "read", "a.zig", "Read a.zig" },
        .{ "agent", "look", "agent look" },
        .{ "x", "", "x" },
        .{ "", "", "" },
    }) |c| {
        b.truncate(0);
        acp.addTitle(&b, c[0], c[1]);
        try tt.expectEqualStrings(c[2], b.items());
    }
}

test "a call shown again is about what it was about at first" {
    var region = acp.Scratch{};
    defer region.region.free();
    for ([_][3][]const u8{
        .{ "question", "{\"question\":\"Which name?\",\"options\":[\"a\",\"b\"]}", "Which name?" },
        .{ "propose_plan", "{\"plan\":\"# Rename\\n\\n1. do it\"}", "Rename" },
        .{ "advisor", "{\"question\":\"Is it safe?\"}", "Is it safe?" },
        .{ "agent", "{\"prompt\":\"look\",\"background\":true}", "&look" },
        .{ "bash", "{\"command\":\"make\",\"background\":false}", "make" },
        .{ "bash", "{\"cmd\":\"make\"}", "{\"cmd\":\"make\"}" },
        .{ "srv__find", "{\"path\":\"/a\",\"deep\":true}", "{\"path\":\"/a\",\"deep\":true}" },
    }) |c| try tt.expectEqualStrings(c[2], acp.aboutCall(region.fresh(), c[0], c[1]));
}

test "text from a file in a prompt is pasted: no word of it is a command" {
    var region = acp.Scratch{};
    defer region.region.free();
    var b = Buf.init(1 << 16);
    defer b.free();
    acp.addPrompt(region.fresh(), "[{\"type\":\"text\",\"text\":\"/init \"},{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///a%20b\",\"text\":\"/init\"}},{\"type\":\"audio\",\"data\":\"\"}]", &b);
    try tt.expect(b.items()[0] == '/');
    try tt.expectEqual(1, std.mem.count(u8, b.items(), "/"));
    var plain = Buf.init(1 << 16);
    defer plain.free();
    (marked.Text{ .bytes = b.items() }).addPlain(&plain);
    try tt.expectEqualStrings("/init \n\n[/a b]\n```\n/init\n```\n\n", plain.items());
}

test "an answer to a question counts only when it is one of the options" {
    var region = acp.Scratch{};
    defer region.region.free();
    const a = region.fresh();
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"yes\"}}", "yes" },
        .{ "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"root\"}}", null },
        .{ "{\"outcome\":{\"outcome\":\"cancelled\"}}", null },
        .{ "[]", null },
    }) |c| {
        const got = acp.pickedIn(a, c[0], &.{.{ .id = "yes", .name = "Yes", .kind = .allow_once }});
        try tt.expectEqualDeep(c[1], got);
    }
}

test "a call without an end is ended as failed by the next one" {
    start();
    defer stop();
    ui.tool("bash", "one");
    ui.tool("bash", "two");
    ui.toolOutput("out", true, 0);
    try (try update(0)).has("\"title\":\"one\"");
    try (try update(1)).has("\"status\":\"failed\"");
    try (try update(2)).has("\"title\":\"two\"");
    try (try update(3)).has("\"status\":\"completed\"");
    try tt.expectError(error.NoUpdate, update(4));
}

test "a credential does not reach the editor in a title, nor in a diff" {
    start();
    defer stop();
    const secret = "gh" ++ "p_" ++ "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8";
    ui.tool("bash", "curl -H 'Authorization: token " ++ secret ++ "' h");
    ui.toolOutput("ok", true, 0);
    ui.tool("write", "a");
    ui.diff("/a", "k = '" ++ secret ++ "'\n", "k = 1\n", false);
    ui.toolOutput("wrote", true, 0);
    try tt.expect(redact.on);
    try (try update(3)).has("\"type\":\"diff\"");
    try tt.expectEqual(null, std.mem.indexOf(u8, sent.items(), secret));
}

test "lines come whole, however they arrive" {
    var l = acp.Lines{ .fd = -1 };
    defer l.text.free();
    l.text.add("{\"a\"");
    try tt.expectEqual(null, l.next());
    l.text.add(":1}\r\n\n{\"b");
    try tt.expectEqualStrings("{\"a\":1}", l.next().?);
    try tt.expectEqualStrings("", l.next().?);
    try tt.expectEqual(null, l.next());
    l.text.add("\"}\n");
    try tt.expectEqualStrings("{\"b\"}", l.next().?);
}
