//! awl -p --done-when FILE (AWL_DONE_WHEN): before a run ends, a read-only subagent checks the work
//! against what FILE says done means, and may send it back or fail it (docs/embedding.md).
const std = @import("std");
const Buf = @import("buf.zig").Buf;
const agent = @import("agent.zig");
const agents = @import("agents.zig");
const tools = @import("tools.zig");
const ui = @import("ui.zig");

/// --done-when's last check: `none` when none ran; `error` when the check gave no verdict.
/// `rounds`: the times the work was sent back.
pub const Verdict = enum { none, done, revise, fail, @"error" };
pub var rounds_max: u32 = 2; // AWL_DONE_ROUNDS
pub var last: struct { verdict: Verdict = .none, rounds: u32 = 0 } = .{};

/// The verdict a check's answer starts with (its first line that is not empty, markdown marks
/// left out), and the text after it.
const Said = struct { v: Verdict, why: []const u8 };
fn parseVerdict(answer: []const u8) Said {
    var it = std.mem.tokenizeAny(u8, answer, "\r\n");
    const l = std.mem.trim(u8, it.next() orelse return .{ .v = .@"error", .why = "" }, " \t*#`>");
    inline for (.{ .{ "DONE", Verdict.done }, .{ "REVISE", Verdict.revise }, .{ "FAIL", Verdict.fail } }) |k| {
        if (std.mem.startsWith(u8, l, k[0]) and (l.len == k[0].len or !std.ascii.isAlphanumeric(l[k[0].len]))) {
            const rest = std.mem.trim(u8, l[k[0].len..], " \t:.*");
            // REVISE's text may go on below its first line
            const below = std.mem.trim(u8, answer[@min(answer.len, (std.mem.indexOf(u8, answer, l) orelse 0) + l.len)..], " \r\n\t");
            return .{ .v = k[1], .why = if (k[1] == .revise and below.len > 0 and rest.len == 0) below else rest };
        }
    }
    return .{ .v = .@"error", .why = l };
}

test "done-when verdicts" {
    const t = std.testing;
    try t.expectEqual(Verdict.done, parseVerdict("DONE").v);
    try t.expectEqual(Verdict.done, parseVerdict("\n**DONE**: all three tests pass").v);
    const r = parseVerdict("REVISE: the README still names the old flag\nalso the test");
    try t.expectEqual(Verdict.revise, r.v);
    try t.expectEqualStrings("the README still names the old flag", r.why);
    try t.expectEqualStrings("add a test", parseVerdict("REVISE\nadd a test").why);
    const f = parseVerdict("FAIL: the API it needs does not exist");
    try t.expectEqual(Verdict.fail, f.v);
    try t.expectEqualStrings("the API it needs does not exist", f.why);
    try t.expectEqual(Verdict.@"error", parseVerdict("I think it is mostly done").v);
    try t.expectEqual(Verdict.@"error", parseVerdict("DONEISH").v);
    try t.expectEqual(Verdict.@"error", parseVerdict("").v);
}

const check_prompt =
    \\You check whether a coding task is done, for the person who gave it. You are read-only: read the files
    \\and run commands to check (tests, builds, the program itself), but change nothing. Judge the work
    \\against what done means below, not against your own taste.
    \\
    \\The task:
    \\<task>
    \\{s}
    \\</task>
    \\
    \\What done means:
    \\<done-when>
    \\{s}
    \\</done-when>
    \\
    \\The agent's last reply:
    \\<reply>
    \\{s}
    \\</reply>
    \\
    \\Answer with a first line of exactly one of:
    \\DONE
    \\REVISE: what is missing or wrong, specific enough to fix
    \\FAIL: why it cannot be done as asked
;

/// --done-when: while the run ends with a final reply, a read-only subagent checks the work
/// against the rubric. REVISE sends its words back as a user message, at most AWL_DONE_ROUNDS
/// times; FAIL ends the run with exit 1; DONE, or a check that gives no verdict, ends it as is.
pub fn check(first: agent.Outcome, task: []const u8, rubric: []const u8) agent.Outcome {
    const max = rounds_max;
    var o = first;
    var ans = Buf.init(1 << 22);
    defer ans.free();
    var pr = Buf.init(1 << 24);
    defer pr.free();
    while (o == .done) {
        ans.reset();
        pr.reset();
        pr.print(check_prompt, .{ agents.cutUtf8(task, 8192), rubric, agents.cutUtf8(agent.lastText(), 8192) });
        ui.note("done-when: checking the work against the rubric", .{});
        const ok = tools.askSubagent(pr.items(), &ans) catch return .cancelled;
        const v: Said = if (ok) parseVerdict(ans.items()) else .{ .v = .@"error", .why = std.mem.trim(u8, ans.items()[0..@min(ans.len, 300)], " \r\n") };
        last.verdict = v.v;
        switch (v.v) {
            .revise => if (last.rounds < max) {
                last.rounds += 1;
                ui.note("done-when: sent back ({d}/{d}): {s}", .{ last.rounds, max, v.why[0..@min(v.why.len, 300)] });
                var m = Buf.init(v.why.len + 512);
                defer m.free();
                m.print("[A check of your work against what done means for this task says it is not done yet: {s}\nFix that, then finish.]", .{v.why});
                agent.user(m.items());
                o = agent.run();
            } else {
                ui.note("done-when: still not done after {d} rounds: {s}", .{ max, v.why[0..@min(v.why.len, 300)] });
                break;
            },
            .fail => {
                ui.note("done-when: failed: {s}", .{v.why[0..@min(v.why.len, 300)]});
                break;
            },
            .done => {
                ui.note("done-when: done", .{});
                break;
            },
            else => {
                ui.note("done-when: the check gave no verdict ({s}); finishing as is", .{v.why[0..@min(v.why.len, 200)]});
                break;
            },
        }
    }
    return o;
}
