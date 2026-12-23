// What summary.zig writes for one made-up run: the three files are WANT_1..3 of src/summary_tests.blood.
// Run beside the Zig sources: cp src/*.zig scripts/zigref-summary-run.zig /tmp/ref && cd /tmp/ref && zig run zigref-summary-run.zig && cat sum?.json
const std = @import("std");
const summary = @import("summary.zig");
const Files = struct { buf: [64][200]u8 = undefined, len: [64]u8 = undefined, n: usize = 0 };
pub fn main(init: std.process.Init) !void {
    _ = init;
    var files = Files{};
    for ([_][]const u8{ "src/a.zig", "b \"q\".txt" }) |p| {
        @memcpy(files.buf[files.n][0..p.len], p);
        files.len[files.n] = @intCast(p.len);
        files.n += 1;
    }
    summary.then_step = 9;
    summary.call("bash", "{}", "x"); // off: nothing but then_step cleared
    summary.path = "sum1.json";
    summary.steps = 3;
    summary.call("read", "{\"path\":\"a\"}", "text");
    summary.ran = .{ .exited = 2 };
    summary.call("bash", "{\"command\":\"ls -la\"}", "out");
    summary.then_step = 2;
    summary.ran = .timed_out;
    summary.call("bash", "{\"cmd\":\"a\\\"b\\n\"}", "out");
    summary.ran = .interrupted;
    summary.call("bash", "{\"script\":\"s\",\"x\":1}", "out");
    summary.ran = .{ .background = 7 };
    summary.call("bash", "not json", "out");
    summary.then_step = 1;
    summary.call("bash", "{\"command\":null}", "not run: AWL_NETWORK=off: x\nmore");
    summary.call("read", "{}", "");
    summary.call("a_tool_with_a_name_longer_than_thirty_two_bytes", "{}", "");
    summary.call("a_tool_with_a_name_longer_than_thirty_two_bytes_too", "{}", "");
    var nb: [8]u8 = undefined;
    for (0..20) |i| summary.call(std.fmt.bufPrint(&nb, "t{d}", .{i}) catch unreachable, "{}", "");
    summary.call("t3", "{}", "");
    summary.call("t19", "{}", "");
    summary.write(.done, 0, "/s/one.jsonl", &files, "awl 0.6.0 (abc1234)");
    summary.path = "sum2.json";
    summary.noteError("boom {d}: {s}", .{ 5, "why \"so\"" });
    files.n = 0;
    summary.write(.error_, 2, "", &files, "awl");
    summary.path = "sum3.json";
    summary.write(.step_limit, 1, "s", &files, "awl");
}
