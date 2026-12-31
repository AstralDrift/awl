const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const image = @import("image.zig");
const sandbox = @import("sandbox.zig");
const session = @import("session.zig");
const settings = @import("settings.zig");
const top = @import("main.zig");
const Buf = @import("buf.zig").Buf;

const releases = "https://github.com/AstralDrift/awl/releases";
const asset = "awl-linux-" ++ @tagName(@import("builtin").cpu.arch);
const day_s = 24 * 60 * 60;
const LOCK_EX = 2;
const LOCK_NB = 4;
const usage =
    \\usage: awl update
    \\  replaces this awl with the latest release from GitHub, once its SHA-256 matches the release's.
    \\  An awl that is running goes on as it is until it is started again; /update in awl does both.
    \\  exit: 0 awl is the latest release, 1 it could not be updated, 2 wrong arguments
    \\
;

pub const Version = struct {
    n: [3]u32,

    pub fn parse(s: []const u8) ?Version {
        var v: Version = .{ .n = undefined };
        var parts = std.mem.splitScalar(u8, s, '.');
        for (&v.n) |*n| {
            const p = parts.next() orelse return null;
            if (p.len == 0 or p.len > 6 or (p.len > 1 and p[0] == '0')) return null;
            for (p) |c| if (!std.ascii.isDigit(c)) return null;
            n.* = std.fmt.parseInt(u32, p, 10) catch return null;
        }
        return if (parts.next() == null) v else null;
    }

    pub fn newer(v: Version, than: Version) bool {
        for (v.n, than.n) |a, b| if (a != b) return a > b;
        return false;
    }

    pub fn format(v: Version, w: *std.Io.Writer) !void {
        try w.print("{d}.{d}.{d}", .{ v.n[0], v.n[1], v.n[2] });
    }
};

const mine = Version.parse(top.version);

fn latestIn(text: []const u8) ?Version {
    var lines = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, releases ++ "/tag/v")) if (Version.parse(l[releases.len + "/tag/v".len ..])) |v| return v;
    return null;
}

fn selfPath(b: []u8) ?[]const u8 {
    const rc = linux.readlink("/proc/self/exe", b.ptr, b.len);
    if (linux.errno(rc) != .SUCCESS or rc == b.len) return null;
    const replaced_while_it_runs = " (deleted)";
    const p = b[0..rc];
    return if (std.mem.endsWith(u8, p, replaced_while_it_runs)) p[0 .. p.len - replaced_while_it_runs.len] else p;
}

fn ownBuild(self: []const u8) bool {
    return std.mem.indexOf(u8, self, "/zig-out/") != null;
}

pub fn atStart() ?Version {
    if (std.mem.eql(u8, sys.getenv("AWL_UPDATES") orelse "", "off")) return null;
    var sb: [4200]u8 = undefined;
    if (ownBuild(selfPath(&sb) orelse return null)) return null;
    var db: [400]u8 = undefined;
    var pb: [500]u8 = undefined;
    const file = std.fmt.bufPrint(&pb, "{s}/.latest-release", .{session.dirPath(&db) orelse return null}) catch return null;
    const fd = sys.open(file, .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600) catch return null;
    defer sys.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, linux.STATX.BASIC_STATS, &st)) != .SUCCESS) return null;
    var b: [4096]u8 = undefined;
    const known = latestIn(b[0 .. sys.fill(fd, &b) catch 0]);
    const age = sys.wallSec() - st.mtime.sec;
    if (st.size == 0 or age > day_s or age < 0) {
        if (st.size > b.len / 2) _ = linux.ftruncate(fd, 0);
        _ = linux.futimens(fd, null);
        lookInBackground(fd);
    }
    const v = known orelse return null;
    return if (v.newer(mine orelse return null)) v else null;
}

const which_is_latest = [_:null]?[*:0]const u8{ "curl", "-q", "-s", "-o", "/dev/null", "--max-time", "20", "-w", "%{redirect_url}\n", releases ++ "/latest" };

fn lookInBackground(fd: sys.fd_t) void {
    var eb: [600]u8 = undefined;
    const exe = sys.systemTool("curl", &eb) orelse return;
    const pid = linux.fork();
    if (pid != 0) {
        var status: u32 = 0;
        if (linux.errno(pid) == .SUCCESS) _ = linux.wait4(@intCast(pid), &status, 0, null);
        return;
    }
    _ = linux.setsid();
    if (linux.fork() != 0) linux.exit(0);
    const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    _ = linux.dup2(@intCast(devnull), 0);
    _ = linux.dup2(fd, 1);
    _ = linux.dup2(@intCast(devnull), 2);
    sys.unblockAll();
    var env: [1024]?[*:0]const u8 = undefined;
    _ = linux.execve(exe.ptr, &which_is_latest, sys.childEnvp(sys.envp, &env));
    linux.exit(127);
}

pub const Outcome = enum { updated, latest, failed };

pub fn install(said: *Buf) Outcome {
    return tryInstall(said) catch {
        said.add("the update was stopped; awl is as it was");
        return .failed;
    };
}

fn fail(said: *Buf, comptime f: []const u8, a: anytype) Outcome {
    said.print(f, a);
    return .failed;
}

fn tryInstall(said: *Buf) error{Cancel}!Outcome {
    var sb: [4200]u8 = undefined;
    const self = selfPath(&sb) orelse return fail(said, "awl cannot tell where its own program file is", .{});
    if (ownBuild(self)) return fail(said, "{s} is a build of your own: update its source and build it again", .{self});
    var eb: [600]u8 = undefined;
    const curl = sys.systemTool("curl", &eb) orelse return fail(said, "awl downloads its updates with curl, which is not installed", .{});

    var out = Buf.init(64 << 10);
    defer out.free();
    var ask = which_is_latest;
    ask[0] = curl.ptr;
    _ = try image.capture(&ask, -1, false, true, &out, 4096, 25_000);
    const latest = latestIn(out.items()) orelse return fail(said, "GitHub did not say which release is the latest: is this machine online? ({s})", .{releases});
    const now = mine orelse return fail(said, "awl cannot read its own version", .{});
    if (!latest.newer(now)) {
        said.print("awl {f} is the latest release", .{now});
        return .latest;
    }

    var zb: [4300]u8 = undefined;
    const folder = std.fs.path.dirname(self) orelse "/";
    if (linux.errno(linux.access(sys.z(&zb, folder), linux.W_OK | linux.X_OK)) != .SUCCESS)
        return fail(said, "awl {f} is out, and {s} is not yours to replace. Whoever looks after this machine updates it with: sudo {f} update", .{ latest, self, sandbox.Typed{ .s = self } });
    var nb: [4300]u8 = undefined;
    const new = std.fmt.bufPrintSentinel(&nb, "{s}/.awl-update", .{folder}, 0) catch return fail(said, "the path of {s} is too long", .{self});
    const fd = sys.open(new, .{ .ACCMODE = .RDONLY, .CREAT = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o700) catch return fail(said, "awl cannot write in {s}", .{folder});
    defer sys.close(fd);
    if (linux.errno(linux.flock(fd, LOCK_EX | LOCK_NB)) != .SUCCESS) return fail(said, "another update of {s} is running", .{self});
    var placed = false;
    defer if (!placed) {
        _ = linux.unlink(new);
    };

    var ub: [200]u8 = undefined;
    out.reset();
    if (!try fetch(curl, std.fmt.bufPrintSentinel(&ub, releases ++ "/download/v{f}/SHA256SUMS", .{latest}, 0) catch unreachable, "-", &out)) return fail(said, "the checksums of awl {f} could not be downloaded", .{latest});
    var want_b: [64]u8 = undefined;
    want_b = (sumOf(out.items(), asset) orelse return fail(said, "awl {f} has no program for this machine ({s})", .{ latest, asset })).*;
    out.reset();
    if (!try fetch(curl, std.fmt.bufPrintSentinel(&ub, releases ++ "/download/v{f}/" ++ asset, .{latest}, 0) catch unreachable, new, &out)) return fail(said, "awl {f} could not be downloaded", .{latest});
    if (!std.mem.eql(u8, &want_b, &(hashOf(fd) orelse return fail(said, "awl cannot read what it downloaded", .{})))) return fail(said, "the download of awl {f} does not match the release's SHA-256, so awl is as it was", .{latest});

    if (linux.errno(linux.fchmod(fd, 0o755)) != .SUCCESS) return fail(said, "awl cannot make {s} a program", .{new});
    out.reset();
    const starts = try image.capture(&[_:null]?[*:0]const u8{ new.ptr, "--version" }, -1, false, true, &out, 4096, 10_000);
    var vb: [48]u8 = undefined;
    if (!starts or !std.mem.startsWith(u8, out.items(), std.fmt.bufPrint(&vb, "awl {f} (", .{latest}) catch unreachable)) return fail(said, "awl {f} does not start on this machine, so awl is as it was", .{latest});
    _ = linux.fsync(fd);
    if (linux.errno(linux.rename(new, sys.z(&zb, self))) != .SUCCESS) return fail(said, "awl cannot replace {s}", .{self});
    placed = true;
    said.print("awl {f} is now {f} ({s}/tag/v{f})", .{ now, latest, releases, latest });
    return .updated;
}

fn fetch(curl: [:0]const u8, url: [:0]const u8, to: [:0]const u8, out: *Buf) error{Cancel}!bool {
    return image.capture(&[_:null]?[*:0]const u8{ curl.ptr, "-q", "-fsSL", "--proto", "=https", "--max-time", "300", "-o", to.ptr, url.ptr }, -1, false, true, out, 16 << 10, 305_000);
}

fn sumOf(sums: []const u8, name: []const u8) ?*const [64]u8 {
    var lines = std.mem.splitScalar(u8, sums, '\n');
    while (lines.next()) |l| if (l.len == 66 + name.len and std.mem.eql(u8, l[64..66], "  ") and std.mem.eql(u8, l[66..], name)) return l[0..64];
    return null;
}

fn hashOf(fd: sys.fd_t) ?[64]u8 {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var b: [65536]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &b) catch return null;
        if (n == 0) break;
        h.update(b[0..n]);
    }
    return std.fmt.bytesToHex(h.finalResult(), .lower);
}

pub fn main(args: []const [*:0]const u8) u8 {
    if (args.len > 0) {
        const a = std.mem.span(args[0]);
        const help = args.len == 1 and (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help"));
        sys.show(if (help) sys.stdout else sys.stderr, usage);
        return if (help) 0 else 2;
    }
    sys.show(sys.stdout, "Looking for a newer awl…\n");
    var said = Buf.init(16 << 10);
    defer said.free();
    const outcome = install(&said);
    said.add(if (outcome == .updated) ".\nAn awl that is running goes on as it was until you start it again.\n" else "\n");
    if (outcome == .failed) sys.show(sys.stderr, "awl: ");
    sys.show(if (outcome == .failed) sys.stderr else sys.stdout, said.items());
    return @intFromBool(outcome == .failed);
}

pub const Restart = struct {
    exe: [4200]u8 = undefined,
    file: [600]u8 = undefined,
    model: [600]u8 = undefined,
    effort: [100]u8 = undefined,
    argv: [12:null]?[*:0]const u8 = @splat(null),
    n: usize = 0,
    mode: [40]u8 = undefined,
    env: []?[*:0]const u8 = &.{},

    fn arg(r: *Restart, a: [*:0]const u8) void {
        r.argv[r.n] = a;
        r.n += 1;
    }
};
var restart: Restart = .{};
var ready = false;

pub const Now = struct { file: ?[]const u8, model: []const u8, effort: ?[]const u8, mode: []const u8, approve_safe: bool, net: bool, full: bool, trusted: bool };

pub fn restartAs(now: Now) bool {
    const r = &restart;
    var sb: [4200]u8 = undefined;
    _ = std.fmt.bufPrintSentinel(&r.exe, "{s}", .{selfPath(&sb) orelse return false}, 0) catch return false;
    r.n = 0;
    r.arg("awl");
    if (now.file) |f| {
        r.arg("-r");
        r.arg((std.fmt.bufPrintSentinel(&r.file, "{s}", .{f}, 0) catch return false).ptr);
    }
    r.arg("--model");
    r.arg((std.fmt.bufPrintSentinel(&r.model, "{s}", .{now.model}, 0) catch return false).ptr);
    if (now.effort) |e| {
        r.arg("--effort");
        r.arg((std.fmt.bufPrintSentinel(&r.effort, "{s}", .{e}, 0) catch return false).ptr);
    }
    if (now.full) r.arg("--full");
    if (now.trusted) r.arg("--trust");
    const own = [_][*:0]const u8{
        (std.fmt.bufPrintSentinel(&r.mode, "AWL_MODE={s}", .{now.mode}, 0) catch return false).ptr,
        if (now.approve_safe) "AWL_APPROVE=safe" else "AWL_APPROVE=off",
        if (now.net) "AWL_SANDBOX_NET=on" else "AWL_SANDBOX_NET=off",
        if (now.full) "AWL_FULL=1" else "AWL_FULL=0",
    };
    const from = settings.env_at_start;
    r.env = std.heap.page_allocator.alloc(?[*:0]const u8, from.len + own.len + 1) catch return false;
    var n: usize = 0;
    next: for (from) |e| {
        for (own) |o| {
            const name = std.mem.span(o)[0 .. std.mem.indexOfScalar(u8, std.mem.span(o), '=').? + 1];
            if (std.mem.startsWith(u8, std.mem.span(e), name)) continue :next;
        }
        r.env[n] = e;
        n += 1;
    }
    for (own) |o| {
        r.env[n] = o;
        n += 1;
    }
    r.env[n] = null;
    ready = true;
    return true;
}

pub fn restartIfAsked() void {
    if (!ready) return;
    sys.unblockAll();
    _ = linux.execve(@ptrCast(&restart.exe), &restart.argv, @ptrCast(restart.env.ptr));
    sys.show(sys.stderr, "awl is updated and could not start itself again: start it with awl -c\n");
}

const t = std.testing;

test "a version: three plain numbers, compared as numbers" {
    try t.expect(Version.parse("0.13.0").?.newer(Version.parse("0.12.9").?));
    try t.expect(Version.parse("0.10.0").?.newer(Version.parse("0.9.0").?));
    try t.expect(!Version.parse("0.12.0").?.newer(Version.parse("0.12.0").?));
    try t.expect(!Version.parse("0.12.0").?.newer(Version.parse("1.0.0").?));
    for ([_][]const u8{ "", "1", "1.2", "1.2.3.4", "1.2.x", "1.2.3-rc1", "1.2.-3", "1.2.+3", "1..3", "01.2.3", "1.2.3\x1b[2J", "1.2.3/../x", "1.2.1234567" }) |bad| try t.expect(Version.parse(bad) == null);
    try t.expect(mine != null);
}

test "the latest release: the last line that names one, whatever else the file holds" {
    const at = releases ++ "/tag/v";
    try t.expectEqual([3]u32{ 0, 13, 1 }, latestIn(at ++ "0.13.0\n" ++ at ++ "0.13.1\n\n\n").?.n);
    try t.expectEqual([3]u32{ 0, 13, 0 }, latestIn(at ++ "0.13.0\nhttps://login.example/portal\n" ++ at ++ "9.9.9 \n").?.n);
    for ([_][]const u8{ "", "\n", "https://example.com/tag/v9.9.9\n", at, at ++ "9.9\n" }) |none| try t.expect(latestIn(none) == null);
}

test "a release's checksum: the line of exactly this file" {
    const h = "ab" ** 32;
    try t.expectEqualStrings(h, sumOf("00" ** 32 ++ "  awl-linux-x86_64.debug\n" ++ h ++ "  awl-linux-x86_64\n", "awl-linux-x86_64").?);
    for ([_][]const u8{ "", h ++ "  awl-linux-x86_64.debug\n", h ++ " awl-linux-x86_64\n", "ab  awl-linux-x86_64\n", "<html>awl-linux-x86_64" }) |none| try t.expect(sumOf(none, "awl-linux-x86_64") == null);
}
