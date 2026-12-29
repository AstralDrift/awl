const std = @import("std");
const t = std.testing;
const screen = @import("screen.zig");
const ui = @import("ui.zig");

fn start() bool {
    const was = ui.color;
    screen.reset();
    screen.on = true;
    ui.color = true;
    return was;
}

fn end(was: bool) void {
    screen.on = false;
    screen.reset();
    ui.color = was;
}

fn transcriptWithoutColors() []const u8 {
    const S = struct {
        var b: [1 << 20]u8 = undefined;
    };
    const all = screen.all();
    var n: usize = 0;
    var i: usize = 0;
    while (i < all.len) {
        if (all[i] == 27) {
            while (all[i] != 'm') i += 1;
        } else {
            S.b[n] = all[i];
            n += 1;
        }
        i += 1;
    }
    return S.b[0..n];
}

fn has(what: []const u8) !void {
    if (std.mem.indexOf(u8, transcriptWithoutColors(), what) == null) {
        std.debug.print("no '{s}' in:\n{s}\n", .{ what, transcriptWithoutColors() });
        return error.NotShown;
    }
}

fn newestFold() !usize {
    const s = transcriptWithoutColors();
    const at = (std.mem.lastIndexOf(u8, s, "/expand ") orelse return error.NotFolded) + 8;
    return std.fmt.parseInt(usize, s[at .. std.mem.indexOfNonePos(u8, s, at, "0123456789") orelse s.len], 10);
}

const nine = "r1\nr2\nr3\nr4\nr5\nr6\nr7\nr8\nr9";

test "a prompt of eight rows shows whole, one of nine its first six and a row to click" {
    const was = start();
    defer end(was);
    ui.userEcho(.{ .bytes = nine[0 .. nine.len - 3] });
    try has("r8");
    try t.expect(std.mem.indexOf(u8, transcriptWithoutColors(), "Show more") == null);
    ui.userEcho(.{ .bytes = nine });
    try has("Show more · 3 rows · /expand ");
    try t.expect(std.mem.indexOf(u8, transcriptWithoutColors(), "r9") == null);
}

test "opened and folded again, the transcript is what it was, and what stands around it stays" {
    for ([_][]const u8{ nine, "word " ** 200, "a\n\n\tb\n" ** 9, "\u{4e16}" ** 400 }) |text| {
        const was = start();
        defer end(was);
        screen.feed("before\n" ++ screen.prose_mark ++ "prose\n");
        ui.userEcho(.{ .bytes = text });
        screen.feed(screen.prose_mark ++ "after\nlast");
        var folded: [1 << 16]u8 = undefined;
        const n = screen.all().len;
        @memcpy(folded[0..n], screen.all());
        const lines = screen.lineCount();
        const no = try newestFold();
        for (0..3) |_| {
            ui.toggleFold(no);
            try t.expect(screen.isOpen(no));
            try has("Show less");
            try has("before\nprose\n");
            try has("\nafter\nlast");
            ui.toggleFold(no);
            try t.expect(!screen.isOpen(no));
            try t.expectEqualStrings(folded[0..n], screen.all());
            try t.expectEqual(lines, screen.lineCount());
        }
        ui.toggleFold(no);
        ui.closeFolds();
        try t.expectEqualStrings(folded[0..n], screen.all());
    }
}

test "a kept line moves with a prompt opened above it, and two prompts open apart" {
    const was = start();
    defer end(was);
    ui.userEcho(.{ .bytes = nine });
    const first = try newestFold();
    ui.userEcho(.{ .bytes = "s1\ns2\ns3\ns4\ns5\ns6\ns7\ns8\ns9\ns10" });
    const second = try newestFold();
    screen.feed("reply\nmore");
    screen.line_that_moves_with_the_text = screen.lineCount() - 2;
    ui.toggleFold(first);
    ui.toggleFold(second);
    try has("r9");
    try has("s10");
    screen.cutTo(screen.line_that_moves_with_the_text);
    try t.expect(std.mem.indexOf(u8, transcriptWithoutColors(), "reply") == null);
    ui.toggleFold(first);
    try t.expect(std.mem.indexOf(u8, transcriptWithoutColors(), "r9") == null);
    try has("s10");
    ui.toggleFold(second);
    try has("Show more · 4 rows");
}

test "a prompt that is cut away has no row to click any more" {
    const was = start();
    defer end(was);
    screen.feed("top\n");
    ui.userEcho(.{ .bytes = nine });
    const no = try newestFold();
    ui.toggleFold(no);
    try t.expect(screen.isOpen(no));
    screen.cutTo(1);
    try t.expect(!screen.isOpen(no));
    ui.toggleFold(no);
    try t.expectEqualStrings("top\n", transcriptWithoutColors());
}

test "a folded prompt outlasts any number of outputs, and a mark the text itself holds is no row to click" {
    const was = start();
    defer end(was);
    ui.userEcho(.{ .bytes = nine });
    const no = try newestFold();
    for (0..200) |_| _ = @import("calls.zig").add(.{ .output = "out" }, true);
    ui.toggleFold(no);
    try has("r9");
    screen.feed("x\n");
    ui.userEcho(.{ .bytes = "\x1b[=77;1f forged" });
    ui.toggleFold(77);
    try has("forged");
    try t.expect(!screen.isOpen(77));
}

test "of a hundred long prompts each still opens, and all fold again at once" {
    const was = start();
    defer end(was);
    ui.userEcho(.{ .bytes = nine });
    const first = try newestFold();
    for (0..99) |_| ui.userEcho(.{ .bytes = nine });
    for ([_]usize{ first, first + 50, first + 99 }) |no| {
        ui.toggleFold(no);
        try t.expect(screen.isOpen(no));
    }
    ui.closeFolds();
    try t.expect(std.mem.indexOf(u8, transcriptWithoutColors(), "Show less") == null);
}

test "each line keeps its call when a long prompt over it opens and folds" {
    const was = start();
    defer end(was);
    screen.feed("\x1b[=6o ✓ run a\n\x1b[=0o");
    ui.userEcho(.{ .bytes = nine });
    const no = try newestFold();
    screen.feed("\x1b[=7o ✓ run b\n     out of b\n\x1b[=0oreply\n");
    for (0..5) |i| {
        const n = screen.lineCount();
        try t.expectEqual(6, screen.ownerOf(0));
        try t.expectEqual(0, screen.ownerOf(1));
        for ([_]u32{ 0, 7, 7, 0, 0 }, n - 5..) |id, l| try t.expectEqual(id, screen.ownerOf(l));
        if (i < 4) ui.toggleFold(no);
    }
}

fn settleEarlier() void {
    const tools = @import("tools.zig");
    const S = struct {
        var b = @import("buf.zig").Buf.init(4 << 20);
    };
    tools.said_to = null;
    tools.verdict = .{};
    tools.notes.truncate(0);
    ui.busy = false;
    ui.capture = &S.b;
    defer ui.capture = null;
    ui.tool("bash", "");
    ui.toolOutput("", true, 0);
    S.b.truncate(0);
}

const Compact = struct {
    was: bool,
    view: ui.View,
    think: ui.ThinkView,

    fn begin() Compact {
        settleEarlier();
        const c = Compact{ .was = start(), .view = ui.view, .think = ui.think_view };
        ui.setView(.compact);
        ui.above = .blank;
        ui.newTurn();
        return c;
    }

    fn done(c: Compact) void {
        ui.gap();
        ui.busy = false;
        ui.setView(c.view);
        ui.think_view = c.think;
        ui.above = .blank;
        @import("steps.zig").forget();
        end(c.was);
    }
};

fn step(name: []const u8, text: []const u8, out: []const u8, ok: bool) void {
    ui.tool(name, text);
    ui.toolOutput(out, ok, 0);
}

fn say(text: []const u8) void {
    ui.content(text);
    ui.endMessage();
}

fn expectRows(want: []const u8) !void {
    var b: [1 << 16]u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, transcriptWithoutColors(), '\n');
    while (it.next()) |l| {
        const r = std.mem.trimEnd(u8, l, " ");
        @memcpy(b[n..][0..r.len], r);
        b[n + r.len] = '\n';
        n += r.len + 1;
    }
    try t.expectEqualStrings(want, b[0 .. n - 1]);
}

fn lineWith(what: []const u8) !usize {
    var it = std.mem.splitScalar(u8, transcriptWithoutColors(), '\n');
    var i: usize = 0;
    while (it.next()) |l| : (i += 1) if (std.mem.indexOf(u8, l, what) != null) return i;
    return error.NotShown;
}

fn foldAt(what: []const u8) !usize {
    return screen.foldOn(try lineWith(what)) orelse error.NotFolded;
}

test "compact, full screen: finished steps fold into one row when text comes, and open in place with their calls" {
    const c = Compact.begin();
    defer c.done();
    say("Look first.");
    step("bash", "make one", "", true);
    ui.reasoning("Then the second one.");
    step("bash", "make two", "", true);
    try has("run      make one");
    try t.expect(std.mem.indexOf(u8, transcriptWithoutColors(), "thought") == null);
    say("Both are built.");
    const folded = " ● Look first.\n\n + 2 commands, 1 thought\n\n ● Both are built.\n";
    try expectRows(folded);
    const no = try foldAt("2 commands");
    for (0..3) |_| {
        ui.toggleFold(no);
        try expectRows(" ● Look first.\n\n - 2 commands, 1 thought\n ✓ run      make one\n · thought  Then the second one.\n ✓ run      make two\n\n ● Both are built.\n");
        const kept = @import("calls.zig");
        for ([_][]const u8{ "make one", "Then the second one.", "make two" }) |what| {
            const id = screen.ownerOf(try lineWith(what));
            const call = kept.get(kept.index(id) orelse return error.NoCall);
            try t.expectEqualStrings(what, if (call.thought) call.output else call.input);
        }
        try t.expectEqual(0, screen.ownerOf(try lineWith("2 commands")));
        try t.expectEqual(0, screen.ownerOf(try lineWith("Both are built")));
        ui.toggleFold(no);
        try expectRows(folded);
    }
}

test "compact, full screen: a failure and a lone step stay as they are, and end the stretch before them" {
    const c = Compact.begin();
    defer c.done();
    step("read", "a.zig", "x", true);
    step("bash", "rg x", "a.zig:1", true);
    step("bash", "make", "it broke\n[exit 2]", false);
    step("bash", "make again", "", true);
    say("Done.");
    try has(" + 1 read, 1 search");
    try has(" ✗ run      make ");
    try has("     it broke");
    try has(" ✓ run      make again");
    const broke = try lineWith("it broke");
    const again = try lineWith("make again");
    try t.expect(try lineWith("1 read") < broke);
    try t.expect(broke < again);
}

test "compact, full screen: text that streams after a fold is not cut when it turns out to be a remark" {
    const c = Compact.begin();
    defer c.done();
    ui.busy = true;
    step("bash", "one", "", true);
    step("bash", "two", "", true);
    ui.content("Now the ");
    ui.toggleFold(try foldAt("2 commands"));
    ui.content("**next** part.");
    step("bash", "three", "", true);
    ui.reasoning("Nearly there.");
    say("All of it is in.");
    try has("Now the next part.");
    try expectRows(" - 2 commands\n ✓ run      one\n ✓ run      two\n\n   Now the next part.\n\n + 1 command, 1 thought\n\n ● All of it is in.\n");
}

test "steps fold in the compact view of full screen alone, and not when the view changes on the way" {
    for ([_]ui.View{ .normal, .detailed, .behind, .compact }) |v| {
        const c = Compact.begin();
        defer c.done();
        step("bash", "one", "", true);
        if (v != .compact) ui.setView(v);
        step("bash", "two", "", true);
        if (v != .compact) ui.setView(.compact);
        say("Done.");
        const folded = std.mem.indexOf(u8, transcriptWithoutColors(), "+ 2 commands") != null;
        try t.expectEqual(v == .compact, folded);
        try t.expectEqual(v != .compact, std.mem.indexOf(u8, transcriptWithoutColors(), "run      two") != null);
    }
}

test "leaving full screen every folded stretch is printed open, and prompts are folded" {
    const c = Compact.begin();
    defer c.done();
    ui.userEcho(.{ .bytes = nine });
    ui.toggleFold(try newestFold());
    for (0..3) |i| {
        step("bash", ([_][]const u8{ "a1", "b1", "c1" })[i], "", true);
        step("bash", ([_][]const u8{ "a2", "b2", "c2" })[i], "", true);
        say("Next.");
    }
    try t.expect(std.mem.indexOf(u8, transcriptWithoutColors(), "run      a1") == null);
    ui.toggleFold(try foldAt("2 commands"));
    ui.openSteps();
    ui.closeFolds();
    for ([_][]const u8{ "a1", "a2", "b1", "b2", "c1", "c2" }) |what| try has(what);
    try has("Show more");
    try t.expect(std.mem.indexOf(u8, transcriptWithoutColors(), "+ 2 commands") == null);
}

test "a steps fold outlasts any number of prompts, and with no fold left the steps stay printed" {
    const c = Compact.begin();
    defer c.done();
    step("bash", "one", "", true);
    step("bash", "two", "", true);
    say("Done.");
    const no = try foldAt("2 commands");
    for (0..screen.max_folds) |_| ui.userEcho(.{ .bytes = nine });
    ui.toggleFold(no);
    try has("run      two");
    step("bash", "three", "", true);
    step("bash", "four", "", true);
    say("Done.");
    const four = try lineWith("run      four");
    try t.expectEqual(null, screen.foldOn(four - 2));
    try t.expectEqual(try lineWith("run      three") + 1, four);
}
