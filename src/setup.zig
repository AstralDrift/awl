const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const http = @import("http.zig");
const llm = @import("llm.zig");
const auth = @import("auth.zig");
const fit = @import("fit.zig");
const mcp = @import("mcp.zig");
const quota = @import("quota.zig");
const sandbox = @import("sandbox.zig");
const session = @import("session.zig");
const settings = @import("settings.zig");
const tools = @import("tools.zig");
const top = @import("main.zig");
const Buf = @import("buf.zig").Buf;

const usage =
    \\usage: awl setup
    \\  checks what awl needs on this machine, a line each:
    \\    ok   ready
    \\    fix  awl cannot work without it; the lines under it are the step
    \\    tip  awl works without it
    \\  In a terminal it then asks for your model's server, key, model and mode, and keeps them in
    \\  ~/.config/awl/settings. It never runs sudo and installs nothing.
    \\  With no terminal (awl setup </dev/null, a script) it only reports, and changes nothing.
    \\  exit: 0 awl can work here, 1 it cannot yet, 2 wrong arguments
    \\
;

const docs = "https://github.com/AstralDrift/awl/blob/main/docs/";
const default_url = "http://127.0.0.1:12434";
const answer_ms = 10_000;

const flatpak_note = "Flatpak apps use bubblewrap too, and some stop working with this profile. Read this first:";
const other_profile = "First look for a profile that is there already. If this prints a file, read " ++ docs ++ "ubuntu.md instead:";
const ubuntu_steps =
    \\sudo apt update && sudo apt install bubblewrap
    \\cd "$(mktemp -d)" && apt download apparmor-profiles && dpkg-deb -x apparmor-profiles_*.deb .
    \\sudo install -m 644 usr/share/apparmor/extra-profiles/bwrap-userns-restrict /etc/apparmor.d/
    \\sudo apparmor_parser -r /etc/apparmor.d/bwrap-userns-restrict
;

const Mark = enum { ok, fix, tip };

fn put(s: []const u8) void {
    sys.show(sys.stdout, s);
}

fn say(comptime f: []const u8, a: anytype) void {
    var b = Buf.init(64 << 10);
    defer b.free();
    b.print(f, a);
    put(b.items());
}

fn line(mark: Mark, what: []const u8, comptime f: []const u8, a: anytype) void {
    var b = Buf.init(64 << 10);
    defer b.free();
    b.print(f, a);
    fit.oneRow(&b, 0);
    say("{s}{s}{s}{s}{s}\n", .{ @tagName(mark), if (mark == .ok) "   " else "  ", what, ("          ")[@min(what.len, 9)..], b.items() });
}

fn step(s: []const u8) void {
    var lines = std.mem.splitScalar(u8, s, '\n');
    while (lines.next()) |l| say("       {s}\n", .{fit.row(l, std.math.maxInt(usize))});
}

pub fn main(args: []const [*:0]const u8) u8 {
    if (args.len > 0) {
        const a = std.mem.span(args[0]);
        const help = args.len == 1 and (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help"));
        sys.show(if (help) sys.stdout else sys.stderr, usage);
        return if (help) 0 else 2;
    }
    var pipe = linux.sigemptyset();
    linux.sigaddset(&pipe, .PIPE);
    _ = linux.sigprocmask(linux.SIG.BLOCK, &pipe, null);
    const root = @import("agent.zig").projectRoot(tools.workdir());
    settings.load(root);
    sandbox.setup(root);
    mcp.hide();
    http.idle_ms = answer_ms;

    const asks = sys.isatty(sys.stdin) and sys.isatty(sys.stdout);
    put("awl " ++ top.version_line ++ "\n\n");
    const sandbox_ok = checkSandbox();
    const kept_ok = checkSettings();
    var server_ok = checkServer(asks);
    checkPath();
    checkGit();
    checkGitHub();

    if (asks and kept_ok) {
        const written = askAll(server_ok) catch {
            put("\nNothing was written.\n");
            return 130;
        };
        if (written) {
            sys.envp = settings.env_at_start;
            settings.load(root);
            put("\n");
            server_ok = checkServer(false);
        }
    }
    const good = sandbox_ok and kept_ok and server_ok;
    put(if (good) "\nawl can work here. Start it in your project's folder: awl\n" else "\nawl cannot work here yet. Do the step under each `fix`, then run awl setup again.\n");
    return if (good) 0 else 1;
}

fn checkSandbox() bool {
    const what = "sandbox";
    if (!sandbox.enforce) {
        line(.tip, what, "off (AWL_SANDBOX=off): the model's commands run as you, and nothing holds them back", .{});
        step("Right in a container or VM made only for this. Elsewhere, take AWL_SANDBOX out of your settings.");
        return true;
    }
    const b = sandbox.blocked() orelse {
        line(.ok, what, "{s}", .{if (sandbox.backend == .docker) "Docker runs the model's commands (AWL_SANDBOX=docker)" else "bubblewrap starts"});
        return true;
    };
    switch (b.kind) {
        .missing => {
            line(.fix, what, "bubblewrap is not installed; the model's commands run in its sandbox", .{});
            var release: [4096]u8 = undefined;
            const os = osRelease(&release);
            if (sandbox.ubuntuRestricts() and isNoble(os)) profileSteps() else install(os, "bubblewrap");
        },
        .ubuntu => {
            line(.fix, what, "Ubuntu's AppArmor keeps bubblewrap from starting ({s})", .{b.why});
            var release: [4096]u8 = undefined;
            if (isNoble(osRelease(&release))) profileSteps() else step(docs ++ "ubuntu.md");
        },
        .docker => {
            line(.fix, what, "AWL_SANDBOX=docker cannot run commands: {s}", .{b.why});
            step(docs ++ "safety.md#the-docker-sandbox");
        },
        .other => {
            line(.fix, what, "bubblewrap is there and cannot start ({s})", .{b.why});
            step("In a container or VM made only for this, awl can run without it: export AWL_SANDBOX=off");
            step("With Docker, commands can run in a container: export AWL_SANDBOX=docker");
            step(docs ++ "safety.md#running-awl-in-a-benchmark-or-ci-container");
        },
    }
    return false;
}

fn profileSteps() void {
    if (sys.exists("/usr/bin/flatpak")) {
        step(flatpak_note);
        step(docs ++ "ubuntu.md");
    }
    step(other_profile);
    step("  sudo grep -Rln '/usr/bin/bwrap' /etc/apparmor.d/");
    step("If it prints nothing, once:");
    var lines = std.mem.splitScalar(u8, ubuntu_steps, '\n');
    while (lines.next()) |l| say("         {s}\n", .{l});
}

fn osRelease(b: []u8) []const u8 {
    return sys.readFile("/etc/os-release", b) catch "";
}

fn osField(os: []const u8, name: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, os, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, name) and l.len > name.len and l[name.len] == '=') return std.mem.trim(u8, l[name.len + 1 ..], "\"' \r");
    return "";
}

fn isNoble(os: []const u8) bool {
    return std.mem.eql(u8, osField(os, "ID"), "ubuntu") and std.mem.eql(u8, osField(os, "VERSION_ID"), "24.04");
}

fn installer(os: []const u8) ?[]const u8 {
    const by = [_][2][]const u8{
        .{ "arch", "sudo pacman -S --needed " },      .{ "ubuntu", "sudo apt install " },
        .{ "debian", "sudo apt install " },           .{ "fedora", "sudo dnf install " },
        .{ "rhel", "sudo dnf install " },             .{ "suse", "sudo zypper install " },
        .{ "opensuse", "sudo zypper install " },      .{ "alpine", "sudo apk add " },
        .{ "opensuse-leap", "sudo zypper install " }, .{ "void", "sudo xbps-install " },
    };
    for ([_][]const u8{ "ID", "ID_LIKE" }) |field| {
        var words = std.mem.tokenizeScalar(u8, osField(os, field), ' ');
        while (words.next()) |id| for (by) |x| if (std.mem.eql(u8, id, x[0])) return x[1];
    }
    return null;
}

fn install(os: []const u8, package: []const u8) void {
    if (installer(os)) |by| say("       {s}{s}\n", .{ by, package }) else say("       Install your distribution's package {s}\n", .{package});
}

fn checkSettings() bool {
    const what = "settings";
    if (settings.trouble.len > 0) {
        line(.fix, what, "{s}", .{settings.trouble});
        step(if (settings.path.len > 0) "Correct that in the file (" ++ docs ++ "settings.md)" else docs ++ "settings.md");
        return false;
    }
    if (tools.parseMode(sys.getenv("AWL_MODE") orelse "auto") == null) {
        line(.fix, what, "AWL_MODE is ask, edits, auto, full or plan, not \"{s}\"", .{sys.getenv("AWL_MODE").?});
        step("Correct AWL_MODE where you set it");
        return false;
    }
    if (settings.unused.len > 0) {
        line(.tip, what, "{s}", .{settings.unused});
    } else if (settings.current().len == 0) {
        line(.ok, what, "none kept yet: awl's defaults and your environment", .{});
    } else if (openToOthers(settings.path)) {
        line(.tip, what, "other users of this machine can read {s}, and it can hold a key", .{settings.path});
        var b: [4400]u8 = undefined;
        step(std.fmt.bufPrint(&b, "chmod 600 {f}", .{sandbox.Typed{ .s = settings.path }}) catch "chmod 600 it");
    } else line(.ok, what, "{s}", .{settings.path});
    return true;
}

fn openToOthers(p: []const u8) bool {
    var zb: [4200]u8 = undefined;
    var st: linux.Statx = undefined;
    return linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, p), 0, .{ .MODE = true }, &st)) == .SUCCESS and st.mode & 0o077 != 0;
}

const Key = union(enum) { set, none, typed: []const u8 };
const Reply = struct {
    state: enum { up, wants_key, refuses_key, no_model, no_list, down },
    why: []const u8 = "",
    models: []const llm.ModelInfo = &.{},
    keyed: bool = false,
    here: bool = false,
};
var ids = Buf.init(1 << 20);
var listed: [1024]llm.ModelInfo = undefined;
var why_b: [2048]u8 = undefined;

fn because(comptime f: []const u8, a: anytype) []const u8 {
    return std.fmt.bufPrint(&why_b, f, a) catch "it cannot be reached";
}

fn reach(address: []const u8, key: Key) Reply {
    var r = Reply{ .state = .down };
    var url = address;
    if (std.mem.eql(u8, url, "gcp")) {
        quota.load();
        url = quota.vertexUrl() orelse {
            var hint = Buf.init(4096);
            defer hint.free();
            quota.setupHint(&hint);
            r.why = because("{s}", .{hint.items()});
            return r;
        };
    }
    var cfg = llm.Cfg{ .url = http.parseUrl(url) catch {
        r.why = because("{s} is not an address like http://127.0.0.1:12434 or https://host/prefix", .{url});
        return r;
    } };
    http.resolve(&cfg.url) catch |e| {
        r.why = because("cannot resolve {s} ({s})", .{ cfg.url.name, http.unresolved(e) });
        return r;
    };
    r.here = !cfg.url.named and cfg.url.ip[0] == 127;
    var gateway_b: [512]u8 = undefined;
    const gateway = top.gatewayKey(&gateway_b);
    switch (key) {
        .set => if (!auth.init(cfg.url, &cfg.key, gateway)) {
            r.why = because("no token for {s}: {s}", .{ cfg.url.name, auth.detail });
            return r;
        },
        .none => cfg.key = if (r.here) gateway else null,
        .typed => |k| cfg.key = k,
    }
    r.keyed = if (cfg.key) |k| k.len > 0 else false;
    ids.reset();
    llm.last_status = 0;
    if (llm.models(cfg, &ids, &listed)) |found| {
        r.state = .up;
        r.models = found;
        return r;
    } else |e| switch (e) {
        error.Status => {
            const refused = llm.last_status == 401 or llm.last_status == 403;
            r.state = if (refused and r.keyed) .refuses_key else if (refused) .wants_key else if (llm.last_status >= 500) .down else .no_list;
            r.why = because("{s} answers HTTP {d} when asked for its models", .{ address, llm.last_status });
        },
        error.Server => {
            r.state = .no_model;
            r.why = because("the server at {s} answers but lists no model", .{address});
        },
        error.Tls => r.why = because("TLS to {s} failed: {s}. AWL_CA_FILE names another CA bundle", .{ cfg.url.host, @import("tls.zig").detail }),
        error.Timeout => r.why = because("{s} did not answer in {d} s", .{ address, answer_ms / 1000 }),
        else => r.why = because("no model server answers at {s}", .{address}),
    }
    return r;
}

fn checkServer(asked_next: bool) bool {
    const what = "server";
    const url = sys.getenv("AWL_URL") orelse default_url;
    const r = reach(url, .set);
    const want = sys.getenv("AWL_MODEL");
    switch (r.state) {
        .up => {
            line(.ok, what, "{s} answers {s}, and lists {d} model{s}", .{ url, if (r.keyed) "with your key" else "without a key", r.models.len, if (r.models.len == 1) "" else "s" });
            if (!r.keyed and !r.here) step("Some hosted servers list models to anyone and want a key for the rest: awl setup asks for it.");
        },
        .no_list, .no_model => if (want != null) {
            line(.ok, what, "{s} answers{s}, and does not list its models", .{ url, if (r.keyed) " with your key" else "" });
        } else {
            line(.fix, what, "{s}", .{r.why});
            step(if (asked_next) "Load a model there, or name it below." else "Load a model there, or name it: awl setup asks in a terminal (or export AWL_MODEL=NAME)");
            return false;
        },
        .wants_key => {
            line(.fix, what, "{s} wants a key", .{url});
            step(if (asked_next) "Give it below." else "Run awl setup in a terminal: it asks for the key and keeps it (or export AWL_KEY=YOUR_KEY)");
            return false;
        },
        .refuses_key => {
            line(.fix, what, "{s} refuses the key of {s} (HTTP {d})", .{ url, if (sys.getenv("AWL_KEY") != null) "AWL_KEY" else if (sys.getenv("AWL_KEY_CMD") != null) "AWL_KEY_CMD" else "Omarchy Local AI", llm.last_status });
            step(if (asked_next) "Give another below." else "Run awl setup in a terminal to give another (or export AWL_KEY=YOUR_KEY)");
            return false;
        },
        .down => {
            line(.fix, what, "{s}", .{r.why});
            say("       {s}, or say {s}\n", .{ top.startOne(), if (asked_next) "below where yours is." else "where yours is: awl setup asks in a terminal (or export AWL_URL=http://127.0.0.1:8080)" });
            return false;
        },
    }
    if (want) |m| {
        if (r.models.len == 0 or lists(r.models, m)) line(.ok, "model", "{s}", .{m}) else {
            line(.tip, "model", "{s} is not in the server's list; awl asks for it by that name", .{m});
            say("       The list starts with {s}\n", .{fit.row(r.models[0].id, 200)});
        }
    } else line(.ok, "model", "{s} (the server's first; AWL_MODEL names another)", .{r.models[0].id});
    return true;
}

fn lists(models: []const llm.ModelInfo, name: []const u8) bool {
    for (models) |m| if (std.mem.eql(u8, m.id, name)) return true;
    return false;
}

fn find(name: []const u8, out: *[4200]u8) ?[]const u8 {
    var dirs = std.mem.splitScalar(u8, sys.getenv("PATH") orelse "", ':');
    while (dirs.next()) |d| {
        if (d.len == 0 or d[0] != '/') continue;
        const p = std.fmt.bufPrintZ(out, "{s}/{s}", .{ std.mem.trimEnd(u8, d, "/"), name }) catch continue;
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, p, 0, .{ .TYPE = true }, &st)) != .SUCCESS or st.mode & linux.S.IFMT != linux.S.IFREG) continue;
        if (linux.errno(linux.access(p, linux.X_OK)) == .SUCCESS) return p;
    }
    return null;
}

fn onPath(dir: []const u8) bool {
    var dirs = std.mem.splitScalar(u8, sys.getenv("PATH") orelse "", ':');
    while (dirs.next()) |d| if (std.mem.eql(u8, std.mem.trimEnd(u8, d, "/"), dir)) return true;
    return false;
}

fn checkPath() void {
    const what = "PATH";
    var self_b: [4096]u8 = undefined;
    const rc = linux.readlink("/proc/self/exe", &self_b, self_b.len);
    const self = if (linux.errno(rc) == .SUCCESS) self_b[0..rc] else "";
    var pb: [4200]u8 = undefined;
    var rb: [4096]u8 = undefined;
    if (find("awl", &pb)) |p| {
        if (self.len == 0 or std.mem.eql(u8, sandbox.resolve(p, &rb), self)) return line(.ok, what, "your shell finds awl at {s}", .{p});
        line(.tip, what, "`awl` is {s}, not the one you just ran ({s})", .{ p, self });
        return;
    }
    line(.tip, what, "your shell does not find `awl`; this one is {s}", .{self});
    const home = std.mem.trimEnd(u8, sys.getenv("HOME") orelse "", "/");
    var hb: [4200]u8 = undefined;
    const bin = std.fmt.bufPrint(&hb, "{s}/.local/bin", .{home}) catch return;
    var profile_b: [16 << 10]u8 = undefined;
    var name_b: [4200]u8 = undefined;
    const profile = sys.readFile(std.fmt.bufPrint(&name_b, "{s}/.profile", .{home}) catch return, &profile_b) catch "";
    const quoted = sandbox.Typed{ .s = self };
    var cb: [9000]u8 = undefined;
    const in_bin = std.mem.eql(u8, std.fs.path.dirname(self) orelse "", bin);
    if (home.len > 0 and onPath(bin)) {
        step(std.fmt.bufPrint(&cb, "install -D {f} ~/.local/bin/awl", .{quoted}) catch return);
    } else if (in_bin and std.mem.indexOf(u8, profile, ".local/bin") != null) {
        step(". ~/.profile\n(for this terminal; the next login has it by itself)");
    } else step(std.fmt.bufPrint(&cb, "sudo ln -s {f} /usr/local/bin/awl", .{quoted}) catch return);
}

const Ran = union(enum) { said: []const u8, failed, unchecked: []const u8, missing };

fn ask(program: []const u8, args: []const u8, out: []u8) Ran {
    const S = struct {
        var path: [4200]u8 = undefined;
    };
    const p = find(program, &S.path) orelse return .missing;
    if (sandbox.exposed(p)) return .{ .unchecked = p };
    var cb: [4096]u8 = undefined;
    const cmd = std.fmt.bufPrint(&cb, "{f} {s}", .{ sandbox.Typed{ .s = p }, args }) catch return .failed;
    var eb: [256]u8 = undefined;
    var en: usize = 0;
    const n = auth.run(cmd, out, &eb, &en) orelse return .failed;
    return .{ .said = std.mem.trim(u8, out[0..n], " \r\n") };
}

fn checkGit() void {
    const what = "git";
    var name_b: [512]u8 = undefined;
    var email_b: [512]u8 = undefined;
    const name = ask("git", "config --get user.name", &name_b);
    const email = ask("git", "config --get user.email", &email_b);
    switch (name) {
        .missing => {
            line(.tip, what, "git is not installed; awl's /diff and the model's commits need it", .{});
            var release: [4096]u8 = undefined;
            install(osRelease(&release), "git");
        },
        .unchecked => |p| line(.tip, what, "{s} not run: the model's commands can write there from this folder", .{p}),
        else => {
            const has_name = name == .said and name.said.len > 0;
            const has_email = email == .said and email.said.len > 0;
            if (has_name and has_email) return line(.ok, what, "commits are by {s} <{s}>", .{ name.said, email.said });
            line(.tip, what, "git has no {s}, so it refuses to commit", .{if (has_name) "email" else if (has_email) "name" else "name and email"});
            if (!has_name) step("git config --global user.name \"Your Name\"");
            if (!has_email) step("git config --global user.email you@example.com");
        },
    }
}

fn checkGitHub() void {
    const what = "GitHub";
    var none: [1]u8 = undefined;
    switch (ask("gh", "auth token --hostname github.com >/dev/null", &none)) {
        .missing => line(.tip, what, "gh, GitHub's command line, is not installed (only for work with GitHub): https://cli.github.com", .{}),
        .unchecked => |p| line(.tip, what, "{s} not run: the model's commands can write there from this folder", .{p}),
        .said => line(.ok, what, "gh is logged in to github.com", .{}),
        .failed => {
            line(.tip, what, "gh is not logged in to github.com", .{});
            step("gh auth login");
        },
    }
}

const Stopped = error{Stopped};
var before_hidden: linux.termios = undefined;

fn showTyping(_: linux.SIG) callconv(.c) void {
    _ = linux.tcsetattr(sys.stdin, .NOW, &before_hidden);
    sys.exit(130);
}

fn typed(buf: []u8) Stopped![]const u8 {
    while (true) {
        const s = top.typedLine(buf) orelse return error.Stopped;
        for (s) |c| {
            if (c < 32 or c == 127) break;
        } else return s;
        put("That had a key in it that is no text. Again › ");
    }
}

fn typedHidden(buf: []u8) Stopped![]const u8 {
    if (linux.errno(linux.tcgetattr(sys.stdin, &before_hidden)) != .SUCCESS) return error.Stopped;
    const signals = [_]linux.SIG{ .INT, .TERM, .HUP, .QUIT };
    var were: [signals.len]linux.Sigaction = undefined;
    for (signals, &were) |g, *was| _ = linux.sigaction(g, &.{ .handler = .{ .handler = &showTyping }, .mask = linux.sigemptyset(), .flags = 0 }, was);
    defer for (signals, &were) |g, *was| {
        _ = linux.sigaction(g, was, null);
    };
    var hidden = before_hidden;
    hidden.lflag.ECHO = false;
    if (linux.errno(linux.tcsetattr(sys.stdin, .NOW, &hidden)) != .SUCCESS) return error.Stopped;
    defer _ = linux.tcsetattr(sys.stdin, .NOW, &before_hidden);
    defer put("\n");
    return typed(buf);
}

fn yes(comptime question: []const u8, when_empty: bool) Stopped!bool {
    put(question);
    var b: [256]u8 = undefined;
    const a = try typed(&b);
    return if (a.len == 0) when_empty else a[0] == 'y' or a[0] == 'Y';
}

const Kept = struct { name: []const u8, value: ?[]const u8 };
var url_b: [2048]u8 = undefined;
var key_b: [4096]u8 = undefined;
var model_b: [1024]u8 = undefined;

fn askAll(server_ok: bool) Stopped!bool {
    if (settings.path.len == 0) return false;
    if (mcp.replaceable(settings.path)) |why| {
        if (settings.unused.len == 0) say("\nawl would not use {s}: {s}. Set AWL_URL and AWL_KEY in your environment here.\n", .{ settings.path, why });
        return false;
    }
    if (server_ok and !try yes("\nChange the server, key, model or mode? (y, Enter: no) › ", false)) return false;
    const now = sys.getenv("AWL_URL") orelse default_url;
    var url: []const u8 = now;
    var key: Key = .set;
    var r: Reply = undefined;
    put("\nWhere is your model? Any OpenAI-compatible server works, on this machine or hosted.\n");
    while (true) {
        say("Its address, such as http://127.0.0.1:8080 or https://openrouter.ai/api\n(Enter: {s}) › ", .{now});
        const a = try typed(&url_b);
        url = if (a.len == 0) now else withScheme(a);
        key = if (std.mem.eql(u8, url, now)) .set else .none;
        r = reach(url, key);
        if (r.state == .up and !r.keyed and !r.here) put("It lists its models without a key. Most hosted servers want one for the rest.\n");
        while (r.state == .wants_key or r.state == .refuses_key or r.state == .up and !r.keyed and !r.here) {
            say("{s}Its key (it does not show; Enter: {s}) › ", .{ if (r.state == .refuses_key) "It refuses that key. " else if (r.state == .wants_key) "It wants a key. " else "", if (r.state == .up) "none" else "another address" });
            const k = try typedHidden(&key_b);
            if (k.len == 0) break;
            key = .{ .typed = k };
            r = reach(url, key);
        }
        if (r.state == .wants_key or r.state == .refuses_key) continue;
        if (r.state != .down) break;
        say("{s}\n", .{fit.row(r.why, 600)});
        if (try yes("Keep this address anyway? (y, Enter: no) › ", false)) break;
    }
    const same = std.mem.eql(u8, url, now);
    const model = try askModel(r.models, if (same) sys.getenv("AWL_MODEL") else null);
    const mode = try askMode();
    const typed_key = if (key == .typed) key.typed else null;
    const kept = [_]Kept{
        .{ .name = "AWL_URL", .value = if (same and sys.getenv("AWL_URL") == null) null else url },
        .{ .name = "AWL_KEY", .value = typed_key orelse if (same) sys.getenv("AWL_KEY") else null },
        .{ .name = "AWL_KEY_CMD", .value = if (same and typed_key == null) sys.getenv("AWL_KEY_CMD") else null },
        .{ .name = "AWL_MODEL", .value = model },
        .{ .name = "AWL_MODE", .value = mode },
    };
    return keep(&kept);
}

fn withScheme(a: []const u8) []const u8 {
    const S = struct {
        var b: [2100]u8 = undefined;
    };
    if (std.mem.indexOf(u8, a, "://") != null or std.mem.eql(u8, a, "gcp")) return a;
    const host = a[0 .. std.mem.indexOfScalar(u8, a, '/') orelse a.len];
    const plain = std.mem.indexOfScalar(u8, host, ':') != null or std.mem.indexOfScalar(u8, host, '.') == null or @import("dns.zig").parseIp(host) != null;
    return std.fmt.bufPrint(&S.b, "{s}{s}", .{ if (plain) "http://" else "https://", a }) catch a;
}

fn askModel(models: []const llm.ModelInfo, now: ?[]const u8) Stopped!?[]const u8 {
    const shown = models[0..@min(models.len, 20)];
    if (shown.len > 0) put("\nIts models:\n");
    for (shown, 1..) |m, i| say("  {d}  {s}\n", .{ i, fit.row(m.id, 200) });
    if (models.len > shown.len) say("  and {d} more\n", .{models.len - shown.len});
    if (shown.len == 0) say("\nThe model's name (Enter: {s}) › ", .{now orelse "the first that the server lists"}) else say("Model, a number or a name (Enter: {s}) › ", .{fit.row(now orelse "the server's first", 200)});
    const a = try typed(&model_b);
    if (a.len == 0) return now;
    const n = std.fmt.parseInt(usize, a, 10) catch return a;
    return if (n >= 1 and n <= models.len) models[n - 1].id else a;
}

fn askMode() Stopped!?[]const u8 {
    const now = sys.getenv("AWL_MODE");
    put("\nWhat may it do without asking you?\n" ++
        "  auto   edit files and run commands in its sandbox; it asks for the network\n" ++
        "  edits  edit files; it asks before each command\n" ++
        "  ask    read; it asks before each edit and command\n" ++
        "  plan   read, and nothing else\n");
    while (true) {
        say("Mode (Enter: {s}) › ", .{now orelse "auto"});
        var b: [256]u8 = undefined;
        const a = try typed(&b);
        if (a.len == 0) return now;
        const m = tools.parseMode(a) orelse continue;
        return if (m == .auto and now == null) null else @tagName(m);
    }
}

fn keep(kept: []const Kept) Stopped!bool {
    var text = Buf.init(64 << 10);
    defer text.free();
    const old = settings.current();
    if (!compose(&text, old, kept)) {
        put("\nOne of these cannot stand on a line of the settings file. Nothing was written.\n");
        return false;
    }
    var any = false;
    for (kept) |k| any = any or k.value != null;
    if (std.mem.eql(u8, text.items(), old) or !any and old.len == 0) {
        put("\nNothing to write: awl works so by itself.\n");
        return false;
    }
    say("\nTo keep in {s}, which only you can read:\n", .{settings.path});
    for (kept) |k| if (k.value) |v| {
        const secret = std.mem.eql(u8, k.name, "AWL_KEY");
        say("  {s}={s}{s}\n", .{ k.name, if (secret) "(not shown)" else fit.row(v, 400), if (settings.inShell(k.name)) "   (from your shell)" else "" });
    };
    if (!try yes("Write it? (Enter: yes, n: no) › ", true)) {
        put("Nothing was written.\n");
        return false;
    }
    if (!write(text.items())) {
        say("Cannot write {s} ({s}). Nothing was changed.\n", .{ settings.path, @tagName(sys.last_errno) });
        return false;
    }
    say("Written. Every setting of {s}settings.md can go in it, a line each.\n", .{docs});
    var also = false;
    for (kept) |k| if (settings.inShell(k.name)) {
        say("{s}{s}", .{ if (also) ", " else "\nYour shell sets these too, and it wins over the file: ", k.name });
        also = true;
    };
    if (also) put("\nTo use the file, take their lines out of the startup file that has them:\n  grep -ns AWL_ ~/.bashrc ~/.bash_profile ~/.profile ~/.zshrc\n");
    return true;
}

fn compose(out: *Buf, old: []const u8, kept: []const Kept) bool {
    var done: usize = 0;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, old, "\n"), '\n');
    if (old.len == 0) out.add("# awl's settings, NAME=value on a line each (docs/settings.md); your environment wins over them\n") else next: while (lines.next()) |raw| {
        const l = settings.lineOf(raw);
        if (l == .setting) for (kept, 0..) |k, i| if (std.mem.eql(u8, k.name, l.setting.name)) {
            if (k.value) |v| if (!setLine(out, k.name, v)) return false;
            done |= @as(usize, 1) << @intCast(i);
            continue :next;
        };
        out.add(raw);
        out.byte('\n');
    }
    for (kept, 0..) |k, i| if (done & @as(usize, 1) << @intCast(i) == 0) {
        if (k.value) |v| if (!setLine(out, k.name, v)) return false;
    };
    return true;
}

fn setLine(out: *Buf, name: []const u8, value: []const u8) bool {
    const from = out.len;
    for ([_][]const u8{ "", "\"", "'" }) |quote| {
        out.print("{s}={s}{s}{s}", .{ name, quote, value, quote });
        const l = settings.lineOf(out.items()[from..]);
        if (l == .setting and std.mem.eql(u8, l.setting.value, value) and std.mem.indexOfScalar(u8, value, '\n') == null) {
            out.byte('\n');
            return true;
        }
        out.truncate(from);
    }
    return false;
}

fn write(text: []const u8) bool {
    var rb: [4096]u8 = undefined;
    var tb: [4200]u8 = undefined;
    var zb: [4200]u8 = undefined;
    session.mkdirs(std.fs.path.dirname(settings.path) orelse return false);
    const real = sandbox.resolve(settings.path, &rb);
    const temp = std.fmt.bufPrintZ(&tb, "{s}.{d}.new", .{ real, linux.getpid() }) catch return false;
    const fd = sys.open(temp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600) catch return false;
    var ok = if (sys.writeAll(fd, text)) true else |_| false;
    if (ok) ok = if (sys.check(linux.fsync(fd))) |_| true else |_| false;
    sys.close(fd);
    if (ok) ok = if (sys.check(linux.renameat(linux.AT.FDCWD, temp, linux.AT.FDCWD, sys.z(&zb, real)))) |_| true else |_| false;
    if (!ok) _ = linux.unlinkat(linux.AT.FDCWD, temp, 0);
    return ok;
}

const t = std.testing;

test "the package command is the distribution's own, or that of the one it is like" {
    const cases = [_][2][]const u8{
        .{ "NAME=\"Ubuntu\"\nID=ubuntu\nID_LIKE=debian\nVERSION_ID=\"24.04\"\n", "sudo apt install " },
        .{ "ID=omarchy\nID_LIKE=arch\n", "sudo pacman -S --needed " },
        .{ "ID=\"rocky\"\nID_LIKE=\"rhel centos fedora\"\n", "sudo dnf install " },
        .{ "ID=\"opensuse-tumbleweed\"\nID_LIKE=\"opensuse suse\"\n", "sudo zypper install " },
    };
    for (cases) |c| try t.expectEqualStrings(c[1], installer(c[0]).?);
    try t.expect(installer("ID=nixos\n") == null and installer("") == null);
    try t.expect(isNoble(cases[0][0]) and !isNoble("ID=ubuntu\nVERSION_ID=\"26.04\"\n") and !isNoble(cases[1][0]));
}

test "an address without http:// gets the one that fits" {
    for ([_][2][]const u8{
        .{ "https://openrouter.ai/api", "https://openrouter.ai/api" }, .{ "gcp", "gcp" },
        .{ "openrouter.ai/api", "https://openrouter.ai/api" },         .{ "localhost/v1", "http://localhost/v1" },
        .{ "gpu.lan:8080", "http://gpu.lan:8080" },                    .{ "192.168.1.5", "http://192.168.1.5" },
    }) |c| try t.expectEqualStrings(c[1], withScheme(c[0]));
}

test "the file's other lines stay as they are, and what is written reads back" {
    var b = Buf.init(4096);
    defer b.free();
    const old = "# mine\nexport AWL_URL=http://a\nAWL_CTX=9\nAWL_KEY=old\nAWL_MODE=ask";
    try t.expect(compose(&b, old, &.{ .{ .name = "AWL_URL", .value = "http://b" }, .{ .name = "AWL_KEY", .value = null }, .{ .name = "AWL_MODEL", .value = "a # b" }, .{ .name = "AWL_MODE", .value = "ask" } }));
    try t.expectEqualStrings("# mine\nAWL_URL=http://b\nAWL_CTX=9\nAWL_MODE=ask\nAWL_MODEL=\"a # b\"\n", b.items());
    b.reset();
    try t.expect(setLine(&b, "AWL_KEY", "\"a\" #'b"));
    try t.expectEqualStrings("\"a\" #'b", settings.lineOf(std.mem.trimEnd(u8, b.items(), "\n")).setting.value);
    b.reset();
    try t.expect(!setLine(&b, "AWL_KEY", "a\nAWL_SANDBOX=off") and b.len == 0);
}
