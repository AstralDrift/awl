const std = @import("std");
const t = std.testing;
const approve = @import("approve.zig");
const Buf = @import("buf.zig").Buf;
const fake = @import("fake.zig");
const http = @import("http.zig");
const sandbox = @import("sandbox.zig");
const tools = @import("tools.zig");

const Fetch = struct {
    said: Buf = Buf.init(1 << 16),
    out: Buf = Buf.init(1 << 16),
    answers: []const tools.Answer,
    questions: usize = 0,
    early: usize = 0,
    slow_ms: u64 = 0,
    reached: Buf = Buf.init(1 << 12),
    late: bool = false,

    var now: *Fetch = undefined;

    fn answer() tools.Answer {
        const f = now;
        if (f.questions == 0) f.early = fake.wire.?.lookups;
        f.said.print("{s}|", .{tools.ask_why});
        fake.pass(f.slow_ms);
        f.questions += 1;
        return f.answers[f.questions - 1];
    }

    fn reply(ctx: *anyopaque, r: fake.Request) fake.Reply {
        const f: *Fetch = @ptrCast(@alignCast(ctx));
        f.reached.print("{d}.{d}.{d}.{d}{s} ", .{ r.ip[0], r.ip[1], r.ip[2], r.ip[3], r.target });
        f.late = f.late or http.tooLate();
        const next = [_][]const u8{ "/1", "/2", "/3", "http://other.example/" };
        return .{ .status = 302, .location = next[std.fmt.parseInt(usize, r.target[1..], 10) catch 0] };
    }

    fn get(f: *Fetch, args: []const u8, leads_to: []const [4]u8) !void {
        now = f;
        const was = .{ tools.ask, tools.mode, tools.approve_safe, sandbox.on, sandbox.net, tools.verdict };
        defer {
            tools.ask = was[0];
            tools.mode = was[1];
            tools.approve_safe = was[2];
            sandbox.on = was[3];
            sandbox.net = was[4];
            tools.verdict = was[5];
        }
        tools.ask = &answer;
        tools.mode = .auto;
        tools.approve_safe = false;
        sandbox.on = true;
        sandbox.net = false;
        tools.verdict = .{};
        fake.answerWith(.{ .ctx = f, .answer = reply, .leads_to = leads_to });
        defer fake.off();
        _ = try tools.run("fetch", args, &f.out);
    }

    fn free(f: *Fetch) void {
        f.said.free();
        f.out.free();
        f.reached.free();
    }
};

const first = "It gets the network, for this call only.|";

test "fetch: a name that leads to an address that is not public is asked about again, each address once, and the address shown is the one reached" {
    var f = Fetch{ .answers = &.{ .yes, .yes, .yes }, .slow_ms = 100_000 };
    defer f.free();
    try f.get("{\"url\":\"http://docs.example.test/0\"}", &.{ .{ 127, 0, 0, 1 }, .{ 192, 168, 1, 7 }, .{ 127, 0, 0, 1 }, .{ 93, 184, 215, 14 } });
    try t.expectEqualStrings(first ++ "docs.example.test is 127.0.0.1: this computer.|docs.example.test is 192.168.1.7: the local network.|", f.said.items());
    try t.expectEqualStrings("127.0.0.1/0 192.168.1.7/1 127.0.0.1/2 93.184.215.14/3 ", f.reached.items());
    try t.expectEqual(0, f.early);
    try t.expect(!f.late);
}

test "fetch: a no to the address reaches nothing" {
    var f = Fetch{ .answers = &.{ .yes, .no } };
    defer f.free();
    try f.get("{\"url\":\"http://docs.example.test/0\"}", &.{.{ 169, 254, 169, 254 }});
    try t.expectEqualStrings(first ++ "docs.example.test is 169.254.169.254: link-local, where a cloud machine's metadata is too.|", f.said.items());
    try t.expectEqualStrings("", f.reached.items());
    try t.expect(std.mem.startsWith(u8, f.out.items(), "The user declined network access"));
}

test "fetch: one question for a name with a public address, and for a URL that says localhost or an address itself" {
    for ([_]struct { []const u8, []const [4]u8 }{
        .{ "{\"url\":\"http://docs.example.test/3\"}", &.{.{ 93, 184, 215, 14 }} },
        .{ "{\"url\":\"http://localhost:8080/3\"}", &.{} },
        .{ "{\"url\":\"http://LOCALHOST:8080/3\"}", &.{} },
        .{ "{\"url\":\"http://192.168.1.7/3\"}", &.{} },
    }) |c| {
        var f = Fetch{ .answers = &.{.yes} };
        defer f.free();
        try f.get(c[0], c[1]);
        try t.expectEqualStrings(first, f.said.items());
        try t.expect(std.mem.endsWith(u8, f.reached.items(), "/3 "));
    }
}

test "whereIp: what an address that is not public leads to" {
    for ([_]struct { [4]u8, []const u8 }{
        .{ .{ 0, 0, 0, 0 }, "this computer" },
        .{ .{ 172, 16, 0, 1 }, "the local network" },
        .{ .{ 100, 64, 0, 1 }, "a VPN's or a provider's own network" },
        .{ .{ 192, 0, 2, 1 }, "not a public address" },
        .{ .{ 224, 0, 0, 1 }, "not a public address" },
    }) |c| try t.expectEqualStrings(c[1], approve.whereIp(c[0]));
}
