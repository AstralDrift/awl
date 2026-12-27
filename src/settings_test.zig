const std = @import("std");
const t = std.testing;
const sys = @import("sys.zig");
const settings = @import("settings.zig");

const Env = @TypeOf(sys.envp);

fn expectSetting(name: []const u8, value: []const u8, line: []const u8) !void {
    const s = settings.lineOf(line).setting;
    try t.expectEqualStrings(name, s.name);
    try t.expectEqualStrings(value, s.value);
}

fn with(env: Env, file: []const u8) void {
    settings.trouble = "";
    settings.path = "/c/awl/settings";
    sys.envp = env;
    settings.apply(file);
}

fn expectSet(name: []const u8, value: ?[]const u8) !void {
    const got = sys.getenv(name);
    if (value) |v| try t.expectEqualStrings(v, got orelse return error.NotSet) else try t.expect(got == null);
}

const Clean = struct {
    env: Env,
    fn start() Clean {
        return .{ .env = sys.envp };
    }
    fn end(c: Clean) void {
        sys.envp = c.env;
        settings.trouble = "";
        settings.path = "";
    }
};

test "a line is a setting as a shell's startup file has it, or a comment" {
    try expectSetting("AWL_URL", "http://h:1/v1?a=b#c", "AWL_URL=http://h:1/v1?a=b#c");
    try expectSetting("AWL_KEY_CMD", "pass show 'a b' | head -1", "  export AWL_KEY_CMD=\"pass show 'a b' | head -1\"\r");
    try expectSetting("AWL_KEY_CMD", "gcloud auth print-access-token", "AWL_KEY_CMD=gcloud auth print-access-token  ");
    try expectSetting("AWL_X", "a # b", "AWL_X='a # b'");
    try expectSetting("AWL_SYSTEM", "", "AWL_SYSTEM=");
    for ([_][]const u8{ "", "  ", "# AWL_KEY=x", "\r" }) |l| try t.expect(settings.lineOf(l) == .nothing);
}

test "a line that could be read in two ways is a mistake" {
    for ([_][]const u8{ "AWL_URL", "=x", "AWL_URL = x", "AWL_URL= x", "awl_url=x", "sk-abc=", "AWL_URL=x # mine", "AWL_URL=\"x\" # mine", "AWL_URL=\"x", "AWL_URL=\"", "AWL_URL=a\x1b[2J", "AWL_URL=a\x00b" }) |l| {
        errdefer std.debug.print("{s}\n", .{l});
        try t.expect(settings.lineOf(l) == .wrong);
    }
}

test "every setting awl -h names can stand in the file, and nothing else" {
    const c = Clean.start();
    defer c.end();
    for ([_][]const u8{ "AWL_URL", "AWL_KEY", "AWL_KEY_CMD", "AWL_MODE", "AWL_APPROVE", "AWL_SANDBOX", "AWL_SANDBOX_NET", "NO_COLOR" }) |n| {
        var b: [64]u8 = undefined;
        with(&.{}, try std.fmt.bufPrint(&b, "{s}=1", .{n}));
        try t.expectEqualStrings("", settings.trouble);
        try expectSet(n, "1");
    }
    for ([_][]const u8{ "AWL_UR", "AWL_URLS", "AWL_", "AWL_SETTINGS", "PATH", "HOME", "FILE", "UNIX_TIME", "LD_PRELOAD" }) |n| {
        var b: [64]u8 = undefined;
        with(&.{}, try std.fmt.bufPrint(&b, "{s}=1", .{n}));
        try t.expect(settings.trouble.len > 0);
        try expectSet(n, null);
    }
}

test "what is wrong names the line and never what may be a key, and no line of the file is used" {
    const c = Clean.start();
    defer c.end();
    for ([_][2][]const u8{
        .{ "# mine\n\nsk-secret\n", "/c/awl/settings, line 3: not NAME=value, with no space around the =" },
        .{ "AWL_KEY=sk-secret\nAWL_KEYS=sk-secret", "/c/awl/settings, line 2: AWL_KEYS: awl has no such setting" },
        .{ "AWL_KEY=sk-secret\nAWL_KEY=sk-secret2", "/c/awl/settings, line 2: AWL_KEY: it is set twice" },
    }) |x| {
        with(&.{}, x[0]);
        try t.expectEqualStrings(x[1], settings.trouble);
        try expectSet("AWL_KEY", null);
    }
}

test "the environment wins over the file, set to nothing too" {
    const c = Clean.start();
    defer c.end();
    with(&.{ "AWL_MODE=plan", "AWL_SYSTEM=" }, "AWL_URL=http://a\nAWL_MODE=ask\nAWL_SYSTEM=/s\n");
    try expectSet("AWL_URL", "http://a");
    try expectSet("AWL_MODE", "plan");
    try expectSet("AWL_SYSTEM", "");
    try t.expect(@as([*]const ?[*:0]const u8, @ptrCast(sys.envp.ptr))[sys.envp.len] == null);
}

test "a key of the file goes to the server the file names, and to no other the environment does" {
    const c = Clean.start();
    defer c.end();
    const file = "AWL_URL=http://a\nAWL_KEY=k\n";
    const advisor = "AWL_ADVISOR_URL=http://a\nAWL_ADVISOR_KEY=k";
    for ([_]struct { env: Env, file: []const u8, name: []const u8, value: ?[]const u8 }{
        .{ .env = &.{}, .file = file, .name = "AWL_KEY", .value = "k" },
        .{ .env = &.{"AWL_URL=http://a"}, .file = file, .name = "AWL_KEY", .value = "k" },
        .{ .env = &.{"AWL_URL=http://b"}, .file = file, .name = "AWL_KEY", .value = null },
        .{ .env = &.{"AWL_URL=http://b"}, .file = "AWL_KEY=k", .name = "AWL_KEY", .value = null },
        .{ .env = &.{"AWL_URL=http://b"}, .file = "AWL_KEY_CMD=k", .name = "AWL_KEY_CMD", .value = null },
        .{ .env = &.{"AWL_URL=http://127.0.0.1:12434"}, .file = "AWL_KEY=k", .name = "AWL_KEY", .value = "k" },
        .{ .env = &.{}, .file = "AWL_KEY=k", .name = "AWL_KEY", .value = "k" },
        .{ .env = &.{"AWL_URL=http://b"}, .file = "AWL_ADVISOR_KEY=k", .name = "AWL_ADVISOR_KEY", .value = null },
        .{ .env = &.{"AWL_URL=http://b"}, .file = "AWL_URL=http://a\nAWL_ADVISOR_KEY=k", .name = "AWL_ADVISOR_KEY", .value = null },
        .{ .env = &.{"AWL_ADVISOR_URL=http://b"}, .file = "AWL_URL=http://a\nAWL_ADVISOR_KEY=k", .name = "AWL_ADVISOR_KEY", .value = null },
        .{ .env = &.{"AWL_ADVISOR_URL=http://a"}, .file = "AWL_URL=http://a\nAWL_ADVISOR_KEY=k", .name = "AWL_ADVISOR_KEY", .value = "k" },
        .{ .env = &.{}, .file = "AWL_ADVISOR_KEY=k", .name = "AWL_ADVISOR_KEY", .value = "k" },
        .{ .env = &.{"AWL_ADVISOR_URL=http://b"}, .file = advisor, .name = "AWL_ADVISOR_KEY", .value = null },
        .{ .env = &.{"AWL_URL=http://b"}, .file = advisor, .name = "AWL_ADVISOR_KEY", .value = "k" },
    }) |x| {
        with(x.env, x.file);
        try expectSet(x.name, x.value);
    }
}

test "a key command in the environment wins over a key in the file, and a key over a command" {
    const c = Clean.start();
    defer c.end();
    with(&.{"AWL_KEY_CMD=theirs"}, "AWL_KEY=k");
    try expectSet("AWL_KEY", null);
    with(&.{"AWL_KEY="}, "AWL_KEY_CMD=mine");
    try expectSet("AWL_KEY_CMD", null);
}
