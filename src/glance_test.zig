const std = @import("std");
const t = std.testing;
const agents = @import("agents.zig");
const diff = @import("diff.zig");
const glance = @import("glance.zig");
const redact = @import("redact.zig");
const tools = @import("tools.zig");
const undo = @import("undo.zig");
const Buf = @import("buf.zig").Buf;

const link = "https://github.com/o/r/pull/";

fn start() bool {
    const was = agents.enabled;
    agents.enabled = true;
    glance.begin(.{});
    return was;
}

fn end(was: bool) void {
    glance.begin(.{});
    agents.enabled = was;
}

test "the checklist: finished, all and the item in work; an empty one clears it" {
    const enabled = start();
    defer end(enabled);
    glance.checklist(tools.todo_marker ++ "\n[x] read\n[-] ask\n[>] add the\ntests\n[ ] ship\n(2/4 done)");
    try t.expectEqual([2]u32{ 2, 4 }, [2]u32{ glance.now().done, glance.now().of });
    try t.expectEqualStrings("add the tests", glance.now().item.get());
    glance.checklist("an output that names [x] items");
    try t.expectEqual(4, glance.now().of);
    glance.newRun();
    try t.expectEqualStrings("", glance.now().item.get());
    try t.expectEqual(4, glance.now().of);
    glance.checklist(tools.todo_marker ++ "\n(0/0 done)");
    try t.expectEqual(0, glance.now().of);
}

test "a key in a checklist item is withheld" {
    const enabled = start();
    defer end(enabled);
    const was = redact.on;
    redact.on = true;
    defer redact.on = was;
    const key = "sk-" ++ "proj-" ++ "A1b2C3d4E5f6G7h8J9k0" ** 2;
    glance.checklist(tools.todo_marker ++ "\n[>] try " ++ key ++ " now\n(0/1 done)");
    try t.expectEqualStrings("try [REDACTED] now", glance.now().item.get());
}

test "changed lines add up over edits, from what an earlier process counted; undone ones go" {
    const enabled = start();
    defer end(enabled);
    glance.begin(.{ .plus = 10, .minus = 5 });
    glance.edited("a\nb\nc\n", "a\nB\nc\nd\n");
    try t.expectEqual([2]u32{ 12, 6 }, [2]u32{ glance.now().plus, glance.now().minus });
    glance.edited("", "one\ntwo\n");
    try t.expectEqual([2]u32{ 14, 6 }, [2]u32{ glance.now().plus, glance.now().minus });
    glance.undone(undo.current());
    try t.expectEqual(14, glance.now().plus);
    undo.newTurn();
    glance.edited("x\n", "");
    try t.expectEqual([2]u32{ 14, 7 }, [2]u32{ glance.now().plus, glance.now().minus });
    glance.undone(undo.current() - 1);
    try t.expectEqual([2]u32{ 14, 6 }, [2]u32{ glance.now().plus, glance.now().minus });
}

test "nothing is counted where no list shows it" {
    const was = start();
    defer end(was);
    agents.enabled = false;
    glance.edited("", "one\n");
    glance.checklist(tools.todo_marker ++ "\n[ ] a\n(0/1 done)");
    glance.commandRan("gh pr create", link ++ "1");
    try t.expectEqual([3]usize{ 0, 0, 0 }, [3]usize{ glance.now().plus, glance.now().of, glance.now().pr.n });
}

test "a pull request is the one a command made, never one it only names" {
    for ([_][3][]const u8{
        .{ "gh pr create --fill", "Creating pull request\n\n" ++ link ++ "528\n", link ++ "528" },
        .{ "git push && gh pr create -f", "remote: " ++ link ++ "new/topic\n" ++ link ++ "9", link ++ "9" },
        .{ "gh pr create", "a pull request already exists:\n" ++ link ++ "7/files", link ++ "7" },
        .{ "gh pr create", "see " ++ link ++ "12.", link ++ "12" },
        .{ "glab mr create", "https://git.example.org/g/s/r/-/merge_requests/31\n", "https://git.example.org/g/s/r/-/merge_requests/31" },
        .{ "gh pr view 12", link ++ "12", "" },
        .{ "gh pr create", link ++ "new/topic", "" },
        .{ "gh pr create", link ++ "12abc", "" },
        .{ "gh pr create", link ++ "1234567890", "" },
        .{ "gh pr create", "https://u:secret@github.com/o/r/pull/3", "" },
        .{ "gh pr create", "http://github.com/o/r/pull/3 \x1b]8;;x", "" },
    }) |c| {
        const was = start();
        defer end(was);
        glance.commandRan(c[0], c[1]);
        errdefer std.debug.print("{s}: {s}\n", .{ c[0], c[1] });
        try t.expectEqualStrings(c[2], glance.now().pr.get());
    }
}

test "facts are read back as they were written; a record without them says nothing" {
    var f = glance.Facts{ .plus = 104, .minus = 4, .done = 4, .of = 7, .ctx = 81_000, .ctx_of = 131_072 };
    inline for (.{ &f.item, &f.branch, &f.pr }, .{ "say \"plus\":9", "topic/a", link ++ "528" }) |to, s| {
        @memcpy(to.b[0..s.len], s);
        to.n = s.len;
    }
    var b = Buf.init(4096);
    defer b.free();
    b.add("{\"awl\":\"end\"");
    f.add(&b, .running);
    b.add("}\n");
    const got = glance.Facts.read(b.items());
    try t.expect(got.known);
    try t.expectEqual([4]u32{ 104, 4, 4, 7 }, [4]u32{ got.plus, got.minus, got.done, got.of });
    try t.expectEqual([2]u64{ 81_000, 131_072 }, [2]u64{ got.ctx, got.ctx_of });
    try t.expectEqualStrings("say \"plus\":9", got.item.get());
    try t.expectEqualStrings("topic/a", got.branch.get());
    try t.expectEqualStrings("528", got.prNumber());
    b.reset();
    f.add(&b, .over);
    try t.expectEqualStrings("", glance.Facts.read(b.items()).item.get());
    const old = glance.Facts.read("{\"awl\":\"end\",\"outcome\":\"done\",\"ms\":5}");
    try t.expect(!old.known and old.of == 0 and old.pr.n == 0);
}

test "diff.count counts the lines that diff.draw shows" {
    var b = Buf.init(1 << 22);
    defer b.free();
    const long = "same line\n" ** 120_000;
    for ([_][2][]const u8{
        .{ "", "" },
        .{ "", "a\nb\n" },
        .{ "a\nb", "" },
        .{ "a\nb\nc\n", "a\nX\nc\nd" },
        .{ "one\ntwo\none\ntwo\n", "two\none\n" },
        .{ "x\n" ** 200, "y\n" ** 300 },
    }) |c| {
        b.reset();
        const drawn = diff.draw(&b, c[0], c[1], .{});
        const n = diff.count(c[0], c[1]);
        try t.expectEqual([2]usize{ drawn.plus, drawn.minus }, [2]usize{ n.plus, n.minus });
    }
    const n = diff.count(long ++ "old\n" ++ long, long ++ "new\nnewer\n" ++ long);
    try t.expectEqual([2]usize{ 2, 1 }, [2]usize{ n.plus, n.minus });
}
