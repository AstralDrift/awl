const std = @import("std");
const calls = @import("calls.zig");
const callview = @import("callview.zig");
const ui = @import("ui.zig");
const redact = @import("redact.zig");
const tools = @import("tools.zig");
const fit = @import("fit.zig");
const Buf = @import("buf.zig").Buf;
const tt = std.testing;

var said = Buf.init(4 << 20);

fn start() void {
    tools.said_to = null;
    tools.notes.truncate(0);
    tools.verdict = .{};
    ui.capture = &said;
    ui.tool("bash", "");
    ui.toolOutput("", true, 0);
    calls.clear();
    said.truncate(0);
}
fn stop() void {
    callview.forget();
    calls.clear();
    ui.capture = null;
    ui.above = .blank;
}

fn rowOf(w: usize, h: usize, y: usize) []const u8 {
    const S = struct {
        var b = Buf.init(1 << 16);
    };
    var it = std.mem.splitSequence(u8, callview.compose(w, h), "\x1b[0m\x1b[K");
    for (0..y) |_| _ = it.next();
    S.b.truncate(0);
    S.b.add(it.next() orelse "");
    S.b.truncate(fit.plain(S.b.items()));
    return S.b.items();
}

fn key(k: @import("dash.zig").Key) !void {
    try tt.expect(!callview.feed(k));
}

fn clickOn(word: []const u8, w: usize, h: usize, clip: []u8) ![]const u8 {
    for (1..h + 1) |y| {
        const r = rowOf(w, h, y);
        const at = std.mem.indexOf(u8, r, word) orelse continue;
        said.truncate(0);
        try key(.{ .mouse = .{ .button = 0, .x = fit.cols(r[0..at]) + 1, .y = y, .up = true } });
        return clipped(clip);
    }
    return error.NoButton;
}
fn clipped(clip: []u8) ![]const u8 {
    const from = std.mem.indexOf(u8, said.items(), "\x1b]52;c;") orelse return "";
    const s = said.items()[from + 7 .. std.mem.indexOfScalarPos(u8, said.items(), from, 7).?];
    const n = try std.base64.standard.Decoder.calcSizeForSlice(s);
    try std.base64.standard.Decoder.decode(clip[0..n], s);
    return clip[0..n];
}

test "a call's window: the command whole, its output, and a button that copies each, at any width" {
    start();
    defer stop();
    const cmd = "cat > a.mk <<'E'\nall:\n\techo " ++ "word " ** 40 ++ "\nE\nprintf 'z\u{200b}w'";
    ui.tool("bash", "cat > a.mk ...");
    ui.toolInput(cmd);
    ui.toolOutput("\x1b[32mone\x1b[0m\ttwo\n漢字\n", true, 1200);
    var clip: [2048]u8 = undefined;
    for ([_]usize{ 40, 80, 200 }) |w| {
        try tt.expect(callview.show(callview.newest()));
        try tt.expect(std.mem.indexOf(u8, rowOf(w, 24, 1), "run") != null);
        try tt.expect(std.mem.startsWith(u8, rowOf(w, 24, 2), " ── command ─"));
        try tt.expectEqualStrings("   cat > a.mk <<'E'", rowOf(w, 24, 3));
        try tt.expect(std.mem.startsWith(u8, rowOf(w, 24, 5), "           echo word"));
        for (1..25) |y| try tt.expect(fit.cols(rowOf(w, 24, y)) < w + 1);
        try tt.expectEqualStrings(cmd, try clickOn("c copy", w, 24, &clip));
        try tt.expect(std.mem.indexOf(u8, rowOf(w, 24, 2), " copied") != null);
        try tt.expectEqualStrings("one\ttwo\n漢字", try clickOn("o copy", w, 24, &clip));
        said.truncate(0);
        try key(.{ .mouse = .{ .button = 0, .x = 9, .y = 3, .up = true } });
        try key(.{ .mouse = .{ .button = 0, .x = w - 3, .y = 2, .up = false } });
        try tt.expectEqualStrings("", try clipped(&clip));
    }
    try tt.expect(std.mem.indexOf(u8, callview.compose(80, 24), "z\\u{200b}w") != null);
    ui.tool("bash", "printf");
    ui.toolOutput("a\x15b\u{202e}c\u{200b}d\x07e\u{9b}f\tg", true, 0);
    try tt.expect(callview.show(callview.newest()));
    try tt.expectEqualStrings("abcdef\tg", try clickOn("o copy", 80, 24, &clip));
}

test "text pasted into the window is no key of it" {
    start();
    defer stop();
    ui.tool("bash", "ls");
    ui.toolOutput("a", true, 0);
    try tt.expect(callview.show(callview.newest()));
    _ = callview.compose(80, 24);
    said.truncate(0);
    try key(.paste_start);
    for ("cod q") |c| try key(.{ .char = c });
    for ([_]@import("dash.zig").Key{ .enter, .esc, .{ .ctrl = 3 }, .{ .ctrl = 24 }, .paste_end }) |k| try key(k);
    try tt.expectEqual(0, said.len);
    try key(.{ .char = 'c' });
    try tt.expect(said.len > 0 and callview.feed(.{ .char = 'q' }));
}

test "a long line of a diff is whole in the window at any width, and is one line in the copy" {
    start();
    defer stop();
    ui.color = true;
    defer ui.color = false;
    const long = "x = '" ++ "0123456789" ** 30 ++ "'  ";
    ui.tool("edit", "a.py");
    ui.diff("a.py", "a = 1\nb = 2\n", "a = 1\n" ++ long ++ "\n", false);
    ui.toolOutput("edited", true, 0);
    var clip: [4096]u8 = undefined;
    for ([_]usize{ 12, 40, 80, 400 }) |w| {
        try tt.expect(callview.show(callview.newest()));
        var all = Buf.init(1 << 16);
        defer all.free();
        for (3..60) |y| {
            const r = rowOf(w, 60, y);
            try tt.expect(fit.cols(r) < w + 1);
            all.add(std.mem.trim(u8, r, " "));
        }
        try tt.expect(std.mem.indexOf(u8, all.items(), "0123456789" ** 30 ++ "'") != null);
        try tt.expect(std.mem.indexOf(u8, all.items(), "…") == null);
        if (w < 40) continue;
        try tt.expectEqualStrings("      1   a = 1\n      2 - b = 2\n      2 + " ++ long ++ "\n", try clickOn("o copy", w, 60, &clip));
    }
}

test "a finished background agent has the whole prompt of the call that started it" {
    start();
    defer stop();
    const prompt = "look at every file\nof the project " ++ "and write a long report " ** 10;
    ui.tool("agent", "&look");
    ui.toolInput(prompt);
    const id = ui.tool_id;
    ui.toolOutput("started background agent 9", true, 0);
    tools.addEnd(.{ .id = 9, .agent = true, .how = .done, .call = id }, "look");
    ui.background("[background agent 9 (look) is done; its answer:]\nfound it\n");
    var clip: [1024]u8 = undefined;
    try tt.expect(callview.newest() != id and callview.show(callview.newest()));
    try tt.expectEqualStrings(prompt, try clickOn("c copy", 80, 40, &clip));
    try tt.expectEqualStrings("found it", try clickOn("o copy", 80, 40, &clip));
}

test "a long output: its heading and button stay over it, and the last row is reached" {
    start();
    defer stop();
    var o = Buf.init(1 << 16);
    defer o.free();
    for (1..101) |i| o.print("line {d}\n", .{i});
    ui.tool("bash", "seq");
    ui.toolOutput(o.items(), true, 0);
    try tt.expect(callview.show(callview.newest()));
    try tt.expectEqualStrings("   line 1", rowOf(80, 12, 6));
    try key(.pgdn);
    try tt.expect(std.mem.startsWith(u8, rowOf(80, 12, 2), " ── output · 100 lines ─"));
    var clip: [2048]u8 = undefined;
    try tt.expectEqualStrings(std.mem.trimEnd(u8, o.items(), "\n"), try clickOn("o copy", 80, 12, &clip));
    try key(.end);
    try tt.expectEqualStrings("   line 100", rowOf(80, 12, 11));
    try key(.down);
    try tt.expectEqualStrings("   line 100", rowOf(80, 12, 11));
    try key(.{ .mouse = .{ .button = 64, .x = 1, .y = 1, .up = false } });
    try tt.expectEqualStrings("   line 97", rowOf(80, 12, 11));
    try key(.home);
    try tt.expect(std.mem.startsWith(u8, rowOf(80, 12, 2), " ── command ─"));
    for ([_][2]usize{ .{ 1, 1 }, .{ 3, 2 }, .{ 12, 3 }, .{ 200, 2 } }) |s| _ = callview.compose(s[0], s[1]);
}

test "an edit shows its whole diff and copies it without colors; a key in it or in a command is withheld" {
    start();
    defer stop();
    ui.color = true;
    const was = redact.on;
    redact.on = true;
    defer {
        ui.color = false;
        redact.on = was;
    }
    const secret = "ghp_" ++ "a1B2c3D4e5" ** 3 ++ "f6G7h8";
    ui.tool("edit", "a.py");
    ui.toolInput("/home/u/p/a.py");
    ui.diff("a.py", "k = '" ++ secret ++ "'\n", "k = '" ++ secret ++ "'\n" ++ "x = 1\n" ** 40, false);
    ui.toolOutput("edited", true, 0);
    var clip: [4096]u8 = undefined;
    try tt.expect(callview.show(callview.newest()));
    try tt.expectEqualStrings("/home/u/p/a.py", try clickOn("c copy", 80, 24, &clip));
    const diff = try clickOn("o copy", 80, 24, &clip);
    try tt.expectEqual(40, std.mem.count(u8, diff, " + x = 1"));
    try tt.expect(std.mem.indexOfScalar(u8, diff, 27) == null and std.mem.indexOf(u8, diff, " \n") == null);
    try tt.expect(std.mem.indexOf(u8, diff, "ghp_a1") == null and std.mem.indexOf(u8, diff, "[REDACTED]") != null);
    ui.tool("bash", "x");
    ui.toolInput("curl -H 'Authorization: token " ++ secret ++ "' h");
    ui.toolOutput("[exit 1]", false, 0);
    try tt.expect(callview.show(callview.newest()));
    const cmd = try clickOn("c copy", 80, 24, &clip);
    try tt.expect(std.mem.indexOf(u8, cmd, "ghp_a1") == null and std.mem.startsWith(u8, cmd, "curl -H "));
    try tt.expectError(error.NoButton, clickOn("o copy", 80, 24, &clip));
}

test "older and newer calls, to the one that runs; it becomes the finished call, and an old one that goes stays in the window" {
    start();
    defer stop();
    try tt.expectEqual(0, callview.newest());
    try tt.expect(!callview.show(7));
    for ([_][]const u8{ "first", "second" }) |c| {
        ui.tool("bash", c);
        ui.toolOutput("out", true, 0);
        ui.keepPrompt("a prompt is no call");
    }
    ui.tool("bash", "third");
    const id = callview.newest();
    try tt.expect(callview.show(id));
    try tt.expect(std.mem.indexOf(u8, rowOf(80, 24, 1), "step 3 of 3") != null and std.mem.indexOf(u8, rowOf(80, 24, 1), "running") != null);
    try key(.right);
    try key(.left);
    try tt.expectEqualStrings("   second", rowOf(80, 24, 3));
    try key(.left);
    try key(.left);
    try tt.expectEqualStrings("   first", rowOf(80, 24, 3));
    try tt.expect(std.mem.indexOf(u8, rowOf(80, 24, 1), "step 1 of 3") != null);
    for (0..2) |_| try key(.right);
    try tt.expectEqualStrings("   third", rowOf(80, 24, 3));
    ui.toolOutput("finished", true, 0);
    try tt.expect(callview.show(id));
    try tt.expectEqualStrings("   finished", rowOf(80, 24, 6));
    calls.clear();
    try tt.expectEqualStrings("   finished", rowOf(80, 24, 6));
    try tt.expect(callview.feed(.esc) and callview.feed(.{ .ctrl = 24 }) and callview.feed(.{ .char = 'q' }));
}

fn think(text: []const u8) void {
    ui.reasoning(text);
    ui.endMessage();
}

test "a thought is a step of the window: the arrows reach it, whole, and its button copies it" {
    const was = ui.color;
    ui.color = true;
    defer ui.color = was;
    start();
    defer stop();
    ui.newTurn();
    ui.tool("bash", "ls");
    ui.toolOutput("a", true, 0);
    think("\nStage the new file.\n\nThen remove\x1b[31m the old one.\n");
    ui.tool("bash", "pwd");
    ui.toolOutput("b", true, 0);
    think("All is committed.");
    try tt.expect(callview.show(callview.newest()));
    try tt.expect(std.mem.indexOf(u8, rowOf(80, 24, 1), "step 3 of 4") != null and std.mem.indexOf(u8, rowOf(80, 24, 1), "run") != null);
    try key(.left);
    try tt.expect(std.mem.startsWith(u8, rowOf(80, 24, 1), " · thought  step 2 of 4"));
    try tt.expect(std.mem.startsWith(u8, rowOf(80, 24, 2), " ── thought · 3 lines ─"));
    try tt.expectEqualStrings("   Stage the new file.", rowOf(80, 24, 3));
    try tt.expectEqualStrings("   Then remove the old one.", rowOf(80, 24, 5));
    var clip: [256]u8 = undefined;
    try tt.expectEqualStrings("Stage the new file.\n\nThen remove the old one.", try clickOn("o copy", 80, 24, &clip));
    try key(.right);
    try key(.right);
    try tt.expectEqualStrings("   All is committed.", rowOf(80, 24, 3));
}

test "with no call yet the window opens on the last thought, and /expand prints outputs, never a thought" {
    const was = ui.color;
    ui.color = true;
    defer ui.color = was;
    start();
    defer stop();
    ui.newTurn();
    try tt.expectEqual(0, callview.newest());
    think("first");
    think("the later thought");
    try tt.expect(callview.show(callview.newest()));
    try tt.expectEqualStrings("   the later thought", rowOf(80, 24, 3));
    said.truncate(0);
    ui.expand(0);
    try tt.expect(said.len > 0 and std.mem.indexOf(u8, said.items(), "the later thought") == null);
    ui.tool("bash", "ls");
    ui.toolOutput("the listing", true, 0);
    think("third");
    said.truncate(0);
    ui.expand(0);
    try tt.expect(std.mem.indexOf(u8, said.items(), "the listing") != null and std.mem.indexOf(u8, said.items(), "third") == null);
}

test "a very long thought keeps its start and says so, and the calls before it stay" {
    const was = ui.color;
    ui.color = true;
    defer ui.color = was;
    start();
    defer stop();
    ui.newTurn();
    ui.tool("bash", "ls");
    ui.toolOutput("the listing", true, 0);
    const call = callview.newest();
    const long = try tt.allocator.alloc(u8, 1 << 20);
    defer tt.allocator.free(long);
    @memset(long, 'x');
    think(long);
    const c = calls.get(calls.count() - 1);
    try tt.expectEqual(calls.thought_cap, c.own[1]);
    try tt.expect(std.mem.indexOf(u8, c.output[c.own[1]..], "the first 256 KB of 1024") != null);
    try tt.expect(callview.show(call));
}
