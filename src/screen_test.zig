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
        var b: [1 << 16]u8 = undefined;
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
