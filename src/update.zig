const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const image = @import("image.zig");
const sandbox = @import("sandbox.zig");
const session = @import("session.zig");
const settings = @import("settings.zig");
const top = @import("main.zig");
const Buf = @import("buf.zig").Buf;

const Ed25519 = std.crypto.sign.Ed25519;
const release_keys = [_][]const u8{
    "6edda9765e38993b932e51d84f262961b58e5bfc0c997ca3c02c573c06723439",
    "13fe0d24e0c67aa258f3400bfe0970f1e5b1e9f016bbe03738119b544c3db56f",
};
const releases = "https://github.com/AstralDrift/awl/releases";
const asset = "awl-linux-" ++ @tagName(@import("builtin").cpu.arch);
const day_s = 24 * 60 * 60;
const LOCK_EX = 2;
const LOCK_NB = 4;
const usage =
    \\usage: awl update [--rollback]
    \\  checks the release signature and SHA-256 before installing the latest awl from GitHub.
    \\  --rollback restores the previous awl without contacting GitHub.
    \\  An awl that is running goes on as it is until it is started again; /update in awl does both.
    \\  exit: 0 success, 1 update or rollback failed, 2 wrong arguments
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

fn selfPath(b: []u8) ?[:0]const u8 {
    const rc = linux.readlink("/proc/self/exe", b.ptr, b.len);
    if (linux.errno(rc) != .SUCCESS or rc == b.len) return null;
    b[rc] = 0;
    const path = b[0..rc :0];
    if (std.mem.endsWith(u8, path, " (deleted)") or std.mem.endsWith(u8, path, ".previous")) return null;
    return path;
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

const curl_flags = [_]?[*:0]const u8{ "-q", "--fail", "--silent", "--show-error", "--proto", "=https", "--proto-redir", "=https", "--connect-timeout", "10" };
const which_is_latest = [_]?[*:0]const u8{"curl"} ++ curl_flags ++ [_:null]?[*:0]const u8{ "-o", "/dev/null", "--max-time", "20", "-w", "%{redirect_url}\n", releases ++ "/latest" };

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

pub const Outcome = enum { updated, latest, failed, restarting };
const Action = union(enum) { update, rollback, restart: Now };

pub fn install(said: *Buf, action: Action) Outcome {
    return tryInstall(said, action) catch return fail(said, "the update was stopped. awl is as it was", .{});
}

fn fail(said: *Buf, comptime f: []const u8, a: anytype) Outcome {
    said.print(f, a);
    return .failed;
}

fn tryInstall(said: *Buf, action: Action) error{Cancel}!Outcome {
    var sb: [4096]u8 = undefined;
    const self = selfPath(&sb) orelse return fail(said, "start the installed awl again before updating it", .{});
    if (ownBuild(self)) return fail(said, "{s} is a build of your own. Update its source and build it again", .{self});
    const folder = std.fs.path.dirname(self) orelse "/";
    var pb: [4096]u8 = undefined;
    const previous = std.fmt.bufPrintSentinel(&pb, "{s}.previous", .{self}, 0) catch return fail(said, "the path of {s} is too long", .{self});
    const dir = sys.open(folder, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return fail(said, "awl cannot open {s}", .{folder});
    defer if (restart.dir != dir) sys.close(dir);
    if (linux.errno(linux.flock(dir, LOCK_EX | LOCK_NB)) != .SUCCESS) return fail(said, "another update of {s} is running", .{self});
    if (!isRunningFile(self)) return fail(said, "{s} has changed. Start awl again", .{self});
    if (action == .rollback) {
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, previous, linux.AT.SYMLINK_NOFOLLOW, linux.STATX.BASIC_STATS, &st)) != .SUCCESS or
            !linux.S.ISREG(st.mode) or st.mode & 0o100 == 0 or st.uid != linux.geteuid())
            return fail(said, "no previous awl to restore from {s}", .{previous});
        if (!restore(dir, previous, self)) return fail(said, "awl cannot restore {s} from {s}", .{ self, previous });
        said.print("restored the previous awl at {s}", .{self});
        return .updated;
    }

    var eb: [600]u8 = undefined;
    const curl = sys.systemTool("curl", &eb) orelse return fail(said, "awl downloads its updates with curl, which is not installed", .{});
    var out = Buf.init(64 << 20);
    defer out.free();
    var ask = which_is_latest;
    ask[0] = curl.ptr;
    const online = try image.capture(&ask, -1, false, true, &out, 4096, 25_000);
    const latest = (if (online) latestIn(out.items()) else null) orelse return fail(said, "GitHub did not say which release is the latest. Is this machine online? ({s})", .{releases});
    const now = mine orelse return fail(said, "awl cannot read its own version", .{});
    if (!latest.newer(now)) {
        said.print("awl {f} is the latest release", .{now});
        return .latest;
    }

    var zb: [4096]u8 = undefined;
    if (linux.errno(linux.access(sys.z(&zb, folder), linux.W_OK | linux.X_OK)) != .SUCCESS)
        return fail(said, "awl {f} is out, and {s} is not yours to replace. Whoever looks after this machine can run sudo {f} update", .{ latest, self, sandbox.Typed{ .s = self } });

    var sums = Buf.init(16 << 10);
    defer sums.free();
    if (!try fetch(curl, latest, "SHA256SUMS", &sums, 16 << 10)) return fail(said, "the checksums of awl {f} could not be downloaded", .{latest});
    if (!try fetch(curl, latest, "SHA256SUMS.sig", &out, Ed25519.Signature.encoded_length) or !signed(sums.items(), out.items()))
        return fail(said, "awl could not verify the signature on SHA256SUMS for awl {f}", .{latest});
    const want = sumOf(sums.items(), asset) orelse return fail(said, "awl {f} has no program for this machine ({s})", .{ latest, asset });
    if (!try fetch(curl, latest, asset, &out, out.cap)) return fail(said, "awl {f} could not be downloaded", .{latest});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(out.items(), &digest, .{});
    if (!std.mem.eql(u8, want, &std.fmt.bytesToHex(digest, .lower))) return fail(said, "the download of awl {f} does not match the signed SHA-256", .{latest});

    var random: [8]u8 = undefined;
    sys.random(&random) catch return fail(said, sys.no_random, .{});
    var nb: [4096]u8 = undefined;
    const new = std.fmt.bufPrintSentinel(&nb, "{s}/.awl-update-{s}", .{ folder, std.fmt.bytesToHex(random, .lower) }, 0) catch return fail(said, "the path of {s} is too long", .{self});
    const fd = sys.open(new, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600) catch return fail(said, "awl cannot write in {s}", .{folder});
    var staged = true;
    defer if (staged) {
        _ = linux.unlink(new);
    };
    {
        defer sys.close(fd);
        sys.writeAll(fd, out.items()) catch return fail(said, "awl cannot write {s}", .{new});
        if (linux.errno(linux.fchmod(fd, 0o755)) != .SUCCESS or linux.errno(linux.fsync(fd)) != .SUCCESS)
            return fail(said, "awl cannot save {s}", .{new});
    }
    if (!try starts(new, latest, &out)) return fail(said, "awl {f} does not start on this machine, so awl is as it was", .{latest});
    if (!isRunningFile(self) or linux.errno(linux.renameat2(linux.AT.FDCWD, new, linux.AT.FDCWD, self, .{ .EXCHANGE = true })) != .SUCCESS)
        return fail(said, "awl cannot replace {s}", .{self});
    staged = false;
    if (linux.errno(linux.rename(new, previous)) != .SUCCESS) {
        if (!restore(dir, new, self)) return fail(said, "awl could not restore {s}. The previous awl is at {s}", .{ self, new });
        return fail(said, "awl cannot save {s}. The previous awl is back in place", .{previous});
    }
    if (linux.errno(linux.fsync(dir)) != .SUCCESS or !(starts(self, latest, &out) catch false)) {
        if (!restore(dir, previous, self)) return fail(said, "awl could not restore {s}. The previous awl is at {s}", .{ self, previous });
        return fail(said, "awl {f} failed to start after installation. Restored the previous awl", .{latest});
    }
    said.print("awl {f} is now {f} ({s}/tag/v{f})", .{ now, latest, releases, latest });
    if (action == .restart) {
        if (restartAs(action.restart, self, previous)) {
            restart.dir = dir;
            return .restarting;
        }
        said.add(". Start awl again to use it");
    }
    return .updated;
}

fn isRunningFile(path: [:0]const u8) bool {
    var running: linux.Statx = undefined;
    var installed: linux.Statx = undefined;
    return linux.errno(linux.statx(linux.AT.FDCWD, "/proc/self/exe", 0, linux.STATX.BASIC_STATS, &running)) == .SUCCESS and
        linux.errno(linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, linux.STATX.BASIC_STATS, &installed)) == .SUCCESS and
        installed.ino == running.ino and installed.dev_major == running.dev_major and installed.dev_minor == running.dev_minor;
}

fn restore(dir: sys.fd_t, previous: [*:0]const u8, self: [*:0]const u8) bool {
    if (linux.errno(linux.rename(previous, self)) != .SUCCESS) return false;
    _ = linux.fsync(dir);
    return true;
}

fn starts(path: [:0]const u8, version: Version, out: *Buf) error{Cancel}!bool {
    out.reset();
    var vb: [48]u8 = undefined;
    return try image.capture(&[_:null]?[*:0]const u8{ path.ptr, "--version" }, -1, false, true, out, 4096, 10_000) and
        std.mem.startsWith(u8, out.items(), std.fmt.bufPrint(&vb, "awl {f} (", .{version}) catch unreachable);
}

fn fetch(curl: [:0]const u8, version: Version, comptime file: []const u8, out: *Buf, limit: usize) error{Cancel}!bool {
    var ub: [200]u8 = undefined;
    const url = std.fmt.bufPrintSentinel(&ub, releases ++ "/download/v{f}/" ++ file, .{version}, 0) catch unreachable;
    var lb: [24]u8 = undefined;
    const size = std.fmt.bufPrintSentinel(&lb, "{d}", .{limit}, 0) catch unreachable;
    const args = [_]?[*:0]const u8{curl.ptr} ++ curl_flags ++ [_:null]?[*:0]const u8{ "--location", "--max-redirs", "5", "--max-time", "300", "--max-filesize", size.ptr, "-o", "-", url.ptr };
    out.reset();
    return image.capture(&args, -1, false, true, out, limit, 305_000);
}

fn signed(sums: []const u8, raw: []const u8) bool {
    if (raw.len != Ed25519.Signature.encoded_length) return false;
    const signature = Ed25519.Signature.fromBytes(raw[0..Ed25519.Signature.encoded_length].*);
    for (release_keys) |hex| {
        var bytes: [Ed25519.PublicKey.encoded_length]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, hex) catch continue;
        const key = Ed25519.PublicKey.fromBytes(bytes) catch continue;
        signature.verifyStrict(sums, key) catch continue;
        return true;
    }
    return false;
}

fn sumOf(sums: []const u8, name: []const u8) ?*const [64]u8 {
    var lines = std.mem.splitScalar(u8, sums, '\n');
    while (lines.next()) |l| if (l.len == 66 + name.len and std.mem.eql(u8, l[64..66], "  ") and std.mem.eql(u8, l[66..], name)) return l[0..64];
    return null;
}

pub fn main(args: []const [*:0]const u8) u8 {
    const rollback = args.len == 1 and std.mem.eql(u8, std.mem.span(args[0]), "--rollback");
    if (args.len > 0 and !rollback) {
        const a = std.mem.span(args[0]);
        const help = args.len == 1 and (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help"));
        sys.show(if (help) sys.stdout else sys.stderr, usage);
        return if (help) 0 else 2;
    }
    if (!rollback) sys.show(sys.stdout, "Looking for a newer awl…\n");
    var said = Buf.init(16 << 10);
    defer said.free();
    const outcome = install(&said, if (rollback) .rollback else .update);
    said.add(if (outcome == .updated) ".\nAn awl that is running goes on as it was until you start it again.\n" else "\n");
    if (outcome == .failed) sys.show(sys.stderr, "awl: ");
    sys.show(if (outcome == .failed) sys.stderr else sys.stdout, said.items());
    return @intFromBool(outcome == .failed);
}

const Restart = struct {
    dir: sys.fd_t = -1,
    exe: [4096]u8 = undefined,
    previous: [4096]u8 = undefined,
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

pub const Now = struct { file: ?[]const u8, model: []const u8, effort: ?[]const u8, mode: []const u8, approve_safe: bool, net: bool, full: bool, trusted: bool };

fn restartAs(now: Now, self: [:0]const u8, previous: [:0]const u8) bool {
    const r = &restart;
    _ = sys.z(&r.exe, self);
    _ = sys.z(&r.previous, previous);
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
    return true;
}

pub fn restartIfAsked() void {
    if (restart.dir < 0) return;
    sys.unblockAll();
    _ = linux.execve(@ptrCast(&restart.exe), &restart.argv, @ptrCast(restart.env.ptr));
    if (restore(restart.dir, @ptrCast(&restart.previous), @ptrCast(&restart.exe))) {
        sys.show(sys.stderr, "awl could not restart. Restored the previous awl. Run awl -c to continue.\n");
    } else sys.show(sys.stderr, "awl could not restart or restore the previous awl. The backup is beside awl with .previous after its name.\n");
    sys.exit(1);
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
