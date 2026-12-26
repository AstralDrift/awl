const std = @import("std");
const t = std.testing;
const fake = @import("fake.zig");
const http = @import("http.zig");
const sandbox = @import("sandbox.zig");
const settings = @import("settings.zig");
const setup = @import("setup.zig");
const sys = @import("sys.zig");
const Buf = @import("buf.zig").Buf;

const two = "{\"data\":[{\"id\":\"alpha\"},{\"id\":\"beta\"}]}";

const Machine = struct {
    reply: fake.Reply = .{ .body = two },
    name: fake.Ran = .{ .out = "Ada\n" },
    email: fake.Ran = .{ .out = "ada@example.com\n" },
    login: bool = true,
    key: Buf = Buf.init(4096),
    out: Buf = Buf.init(64 << 10),
    env: @TypeOf(sys.envp) = &.{},

    fn start(m: *Machine) void {
        m.env = sys.envp;
        setup.report = &m.out;
        fake.answerWith(.{ .ctx = m, .answer = answer });
        fake.runWith(.{ .ctx = m, .run = run });
    }

    fn end(m: *Machine) void {
        sys.envp = m.env;
        setup.report = null;
        fake.off();
        m.key.free();
        m.out.free();
    }

    fn answer(ctx: *anyopaque, r: fake.Request) fake.Reply {
        const m: *Machine = @ptrCast(@alignCast(ctx));
        m.key.reset();
        m.key.add(r.header("Authorization") orelse "");
        return m.reply;
    }

    fn run(ctx: *anyopaque, cmd: []const u8) fake.Ran {
        const m: *Machine = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, cmd, "auth token") != null) return .{ .ok = m.login };
        return if (std.mem.endsWith(u8, cmd, "user.name")) m.name else m.email;
    }

    fn server(m: *Machine, env: @TypeOf(sys.envp), reply: fake.Reply) bool {
        sys.envp = env;
        m.reply = reply;
        m.out.reset();
        return setup.checkServer(false);
    }

    fn expectSaid(m: *Machine, want: []const u8) !void {
        try t.expectEqualStrings(want, m.out.items());
        m.out.reset();
    }

    fn expectSays(m: *Machine, part: []const u8) !void {
        errdefer std.debug.print("not in: {s}\n", .{m.out.items()});
        try t.expect(std.mem.indexOf(u8, m.out.items(), part) != null);
    }
};

test "a server that answers: with a key or without, how many models, and which is used" {
    var m = Machine{};
    m.start();
    defer m.end();
    try t.expect(m.server(&.{"AWL_URL=http://127.0.0.1:9"}, .{ .body = two }));
    try m.expectSaid("ok   server    http://127.0.0.1:9 answers without a key, and lists 2 models\nok   model     alpha (the server's first; AWL_MODEL names another)\n");
    try t.expect(m.server(&.{ "AWL_URL=https://10.0.0.1", "AWL_KEY=k", "AWL_MODEL=beta" }, .{ .body = two }));
    try m.expectSaid("ok   server    https://10.0.0.1 answers with your key, and lists 2 models\nok   model     beta\n");
    try t.expectEqualStrings("Bearer k", m.key.items());
}

test "a hosted server that lists its models to anyone may still want a key" {
    var m = Machine{};
    m.start();
    defer m.end();
    try t.expect(m.server(&.{"AWL_URL=https://10.0.0.1"}, .{ .body = two }));
    try m.expectSays("want a key for the rest: awl setup asks for it.");
}

test "a model the server does not list is a tip: some servers take other names too" {
    var m = Machine{};
    m.start();
    defer m.end();
    try t.expect(m.server(&.{ "AWL_URL=http://127.0.0.1:9", "AWL_MODEL=gone" }, .{ .body = two }));
    try m.expectSays("\ntip  model     gone is not in the server's list; awl asks for it by that name\n       The list starts with alpha\n");
}

test "a server awl cannot use is a fix with its step" {
    var m = Machine{};
    m.start();
    defer m.end();
    const url = "AWL_URL=http://127.0.0.1:9";
    for ([_]struct { env: @TypeOf(sys.envp), reply: fake.Reply, says: [2][]const u8 }{
        .{ .env = &.{"AWL_URL=http://10.0.0.1"}, .reply = .{ .status = 401 }, .says = .{ "fix  server    http://10.0.0.1 wants a key\n", "export AWL_KEY=YOUR_KEY" } },
        .{ .env = &.{ url, "AWL_KEY=k" }, .reply = .{ .status = 403 }, .says = .{ "refuses the key of AWL_KEY (HTTP 403)\n", "to give another" } },
        .{ .env = &.{url}, .reply = .{ .body = "{\"data\":[]}" }, .says = .{ "answers but lists no model\n", "export AWL_MODEL=NAME" } },
        .{ .env = &.{url}, .reply = .{ .status = 404 }, .says = .{ "answers HTTP 404 when asked for its models\n", "export AWL_MODEL=NAME" } },
        .{ .env = &.{ url, "AWL_MODEL=m" }, .reply = .{ .status = 500 }, .says = .{ "answers HTTP 500 when asked for its models\n", "export AWL_URL=" } },
        .{ .env = &.{"AWL_URL=ftp://x"}, .reply = .{}, .says = .{ "ftp://x is not an address like ", "export AWL_URL=" } },
    }) |c| {
        try t.expect(!m.server(c.env, c.reply));
        for (c.says) |s| try m.expectSays(s);
    }
    try t.expect(m.server(&.{ url, "AWL_MODEL=m" }, .{ .status = 404 }));
}

test "a server that does not answer: what went wrong on the way" {
    var m = Machine{};
    m.start();
    defer m.end();
    for ([_]struct { at: fake.At, with: http.Error, says: []const u8 }{
        .{ .at = .resolve, .with = error.Resolve, .says = "cannot resolve gpu.lan (" },
        .{ .at = .connect, .with = error.Connect, .says = "no model server answers at http://gpu.lan\n" },
        .{ .at = .read, .with = error.Timeout, .says = "http://gpu.lan did not answer in 10 s\n" },
    }) |c| {
        fake.wire.?.fails = .{ .at = c.at, .with = c.with };
        try t.expect(!m.server(&.{"AWL_URL=http://gpu.lan"}, .{}));
        try m.expectSays(c.says);
    }
}

test "a model's name is text on its own row" {
    var m = Machine{};
    m.start();
    defer m.end();
    try t.expect(m.server(&.{"AWL_URL=http://127.0.0.1:9"}, .{ .body = "{\"data\":[{\"id\":\"a\\u001b[2J\\nok   forged\"}]}" }));
    try t.expect(std.mem.indexOfScalar(u8, m.out.items(), 0x1b) == null);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, m.out.items(), "\n"));
}

test "git: who commits, or the command for the name and the email that are missing" {
    var m = Machine{};
    m.start();
    defer m.end();
    setup.checkGit("/usr/bin/git");
    try m.expectSaid("ok   git       commits are by Ada <ada@example.com>\n");
    m.email = .{ .ok = false };
    setup.checkGit("/usr/bin/git");
    try m.expectSaid("tip  git       git has no email, so it refuses to commit\n       git config --global user.email you@example.com\n");
    m.name = .{ .ok = false };
    setup.checkGit("/usr/bin/git");
    try m.expectSays("no name and email");
    try m.expectSays("       git config --global user.name \"Your Name\"\n");
}

test "GitHub: whether gh is logged in, and gh auth login when it is not" {
    var m = Machine{};
    m.start();
    defer m.end();
    setup.checkGitHub("/usr/bin/gh");
    try m.expectSaid("ok   GitHub    gh is logged in to github.com\n");
    m.login = false;
    setup.checkGitHub("/usr/bin/gh");
    try m.expectSaid("tip  GitHub    gh is not logged in to github.com\n       gh auth login\n");
    setup.checkGitHub(null);
    try m.expectSays("tip  GitHub    gh, GitHub's command line, is not installed");
}

test "PATH: the command that makes awl found fits where it is" {
    var m = Machine{};
    m.start();
    defer m.end();
    const at = "/home/u/.local/bin/awl";
    for ([_]struct { path: [*:0]const u8, self: []const u8, found: ?[]const u8 = null, profile: []const u8 = "", says: []const u8 }{
        .{ .path = "PATH=/usr/bin", .self = at, .profile = "PATH=\"$HOME/.local/bin:$PATH\"", .says = "       . ~/.profile\n" },
        .{ .path = "PATH=/usr/bin", .self = at, .says = "       sudo ln -s /home/u/.local/bin/awl /usr/local/bin/awl\n" },
        .{ .path = "PATH=/home/u/.local/bin/:/usr/bin", .self = "/d l/awl", .says = "       install -D '/d l/awl' ~/.local/bin/awl\n" },
        .{ .path = "PATH=/x", .self = at, .found = "/x/awl", .says = "tip  PATH      `awl` is /x/awl, not the one you just ran (/home/u/.local/bin/awl)\n" },
        .{ .path = "PATH=/x", .self = "/x/awl", .found = "/x/awl", .says = "ok   PATH      your shell finds awl at /x/awl\n" },
    }) |c| {
        sys.envp = &.{ "HOME=/home/u", c.path };
        m.out.reset();
        setup.checkPath(c.self, c.found, c.profile);
        try m.expectSays(c.says);
    }
}

test "a sandbox that is off is said, and does not stop awl" {
    var m = Machine{};
    m.start();
    defer m.end();
    const was = sandbox.enforce;
    defer sandbox.enforce = was;
    sandbox.enforce = false;
    try t.expect(setup.checkSandbox());
    try m.expectSays("tip  sandbox   off (AWL_SANDBOX=off)");
}

test "the package command is the distribution's own, or that of the one it is like" {
    for ([_][2][]const u8{
        .{ "NAME=\"Ubuntu\"\nID=ubuntu\nID_LIKE=debian\nVERSION_ID=\"24.04\"\n", "sudo apt install " },
        .{ "ID=omarchy\nID_LIKE=arch\n", "sudo pacman -S --needed " },
        .{ "ID=\"rocky\"\nID_LIKE=\"rhel centos fedora\"\n", "sudo dnf install " },
        .{ "ID=\"opensuse-tumbleweed\"\nID_LIKE=\"opensuse suse\"\n", "sudo zypper install " },
    }) |c| try t.expectEqualStrings(c[1], setup.installer(c[0]).?);
    try t.expect(setup.installer("ID=nixos\n") == null and setup.installer("") == null);
}

test "an address without http:// gets the one that fits" {
    for ([_][2][]const u8{
        .{ "https://openrouter.ai/api", "https://openrouter.ai/api" }, .{ "gcp", "gcp" },
        .{ "openrouter.ai/api", "https://openrouter.ai/api" },         .{ "localhost/v1", "http://localhost/v1" },
        .{ "gpu.lan:8080", "http://gpu.lan:8080" },                    .{ "192.168.1.5", "http://192.168.1.5" },
    }) |c| try t.expectEqualStrings(c[1], setup.withScheme(c[0]));
}

test "the file's other lines stay as they are" {
    var b = Buf.init(4096);
    defer b.free();
    const old = "# mine\nexport AWL_URL=http://a\nAWL_CTX=9\nAWL_KEY=old\nAWL_MODE=ask";
    try t.expect(setup.compose(&b, old, &.{ .{ .name = "AWL_URL", .value = "http://b" }, .{ .name = "AWL_KEY", .value = null }, .{ .name = "AWL_MODEL", .value = "a # b" }, .{ .name = "AWL_MODE", .value = "ask" } }));
    try t.expectEqualStrings("# mine\nAWL_URL=http://b\nAWL_CTX=9\nAWL_MODE=ask\nAWL_MODEL=\"a # b\"\n", b.items());
}

test "a value is written so that it reads back, or not at all" {
    var b = Buf.init(4096);
    defer b.free();
    for ([_][]const u8{ "plain", "a # b", "\"a\" #'b", "'x'", "" }) |v| {
        b.reset();
        try t.expect(setup.setLine(&b, "AWL_KEY", v));
        try t.expectEqualStrings(v, settings.lineOf(std.mem.trimEnd(u8, b.items(), "\n")).setting.value);
    }
    b.reset();
    try t.expect(!setup.setLine(&b, "AWL_KEY", "a\nAWL_SANDBOX=off") and b.len == 0);
}
