//! The Docker backend of the sandbox (AWL_SANDBOX=docker), for hosts where bubblewrap cannot start
//! (Ubuntu 24.04's AppArmor blocks the user namespaces it needs) but the user may run containers.
//! The model's commands run in one container per session, with the settings of Berry's Docker
//! sandbox (turing-machines/berry, adapters/sandbox/resource.ts) and the same view of the host as
//! the bubblewrap sandbox: sandbox.options() chooses the mounts for both, and translate() turns
//! bubblewrap's list into Docker's. The project is at its own path inside, so paths mean the same
//! to the model, its commands and read/write/edit.
//!   --network=none (bridge with AWL_SANDBOX_NET=on or /network on) --read-only --cap-drop=ALL
//!   --security-opt=no-new-privileges --init --pull=never, the image pinned to its ID at start,
//!   --memory = --memory-swap, --cpus, --pids-limit, --ulimit fsize, /tmp the host's (as the
//!   bubblewrap sandbox; AWL_SANDBOX_TMP: a private tmpfs of that size, as Berry's), --user uid:gid,
//!   binds rprivate and not recursive (Docker 25+), no daemon socket and no home folder but what
//!   sandbox.options() shows, the environment through a file descriptor (never in argv), and only a
//!   local unix:// Docker endpoint, pinned when awl starts.
//! awl itself is mounted read-only at /.awl/awl and is the container's entrypoint (sandbox-hold:
//! it ends when awl's end of its stdin closes, so the container dies with awl) and the runner of
//! every command (sandbox-exec: the seccomp filter of the bubblewrap sandbox, the command's own
//! process group, its pid for `kill -- -PID`, and the whole group killed when awl's waiter goes).
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const sandbox = @import("sandbox.zig");

/// Where awl is inside the container.
pub const self_at = "/.awl/awl";

/// The docker CLI: a fixed path, never PATH (the model's commands can write folders on it).
pub var cli: [:0]const u8 = "";
const cli_paths = [_][:0]const u8{ "/usr/bin/docker", "/usr/local/bin/docker", "/bin/docker" };

pub const Config = struct {
    image: []const u8 = "ubuntu:24.04",
    memory_mb: u32 = 4096,
    cpus: []const u8 = "", // "" : no CPU limit
    pids: u32 = 1024,
    file_mb: u32 = 1024,
    tmp_mb: u32 = 0, // 0: the host's /tmp, as the bubblewrap sandbox shares it
};
pub var config: Config = .{};

/// Read the settings. null: fine; else what is wrong with one (awl exits 2).
pub fn setup() ?[]const u8 {
    const S = struct {
        var err: [256]u8 = undefined;
    };
    config = .{};
    if (sys.getenv("AWL_SANDBOX_IMAGE")) |v| {
        const t = std.mem.trim(u8, v, " \t");
        if (t.len == 0 or t.len > 300 or std.mem.indexOfAny(u8, t, " \t\r\n\x00") != null or t[0] == '-')
            return "AWL_SANDBOX_IMAGE must be one image name, ID or name@sha256:digest";
        config.image = t;
    }
    const nums = .{
        .{ "AWL_SANDBOX_MEMORY", sys.getenv("AWL_SANDBOX_MEMORY"), &config.memory_mb, 6, "MiB" },
        .{ "AWL_SANDBOX_PIDS", sys.getenv("AWL_SANDBOX_PIDS"), &config.pids, 16, "processes" },
        .{ "AWL_SANDBOX_FILE_SIZE", sys.getenv("AWL_SANDBOX_FILE_SIZE"), &config.file_mb, 1, "MiB" },
        .{ "AWL_SANDBOX_TMP", sys.getenv("AWL_SANDBOX_TMP"), &config.tmp_mb, 1, "MiB" },
    };
    inline for (nums) |n| if (n[1]) |v| {
        const hi = 1048576;
        const x = std.fmt.parseInt(u32, std.mem.trim(u8, v, " \t"), 10) catch 0;
        if (x < n[3] or x > hi) return std.fmt.bufPrint(&S.err, "{s} must be a whole number of {s} from {d} to {d}", .{ n[0], n[4], n[3], hi }) catch n[0];
        n[2].* = x;
    };
    if (sys.getenv("AWL_SANDBOX_CPUS")) |v| {
        const t = std.mem.trim(u8, v, " \t");
        if (t.len == 0 or t.len > 8 or std.mem.indexOfNone(u8, t, "0123456789.") != null or !cpusOk(t))
            return "AWL_SANDBOX_CPUS must be a number of CPUs from 0.01 to 1024 (1.5: one and a half)";
        config.cpus = t;
    }
    cli = "";
    for (cli_paths) |p| if (sys.exists(p)) {
        cli = p;
        break;
    };
    prepared = false;
    return null;
}

/// A number of CPUs from 0.01 to 1024: digits, at most one point, at most two decimals.
fn cpusOk(t: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, t, '.') orelse t.len;
    if (std.mem.indexOfScalarPos(u8, t, @min(dot + 1, t.len), '.') != null) return false;
    const whole = std.fmt.parseInt(u32, if (dot == 0) "0" else t[0..dot], 10) catch return false;
    const frac = if (dot + 1 < t.len) t[dot + 1 ..] else "";
    if (frac.len > 2) return false;
    var hundredths = whole * 100;
    for (frac, 0..) |c, i| hundredths += (c - '0') * @as(u32, if (i == 0) 10 else 1);
    return hundredths >= 1 and hundredths <= 102400;
}

// ---- once per awl: the daemon, the endpoint and the image ----

var prepared = false;
var endpoint_b: [512]u8 = undefined;
var endpoint: []const u8 = "";
var image_b: [80]u8 = undefined;
/// The image's ID (sha256:…): every container of this awl runs exactly that image.
pub var image_id: []const u8 = "";
var no_recursive = false; // Docker 25+: --mount bind-recursive=disabled

/// Check the daemon and pin what Berry pins: a local endpoint, a Linux engine that enforces the
/// limits, an installed Linux image by its ID. null: ready; else why not.
pub fn prepare() ?[]const u8 {
    if (prepared) return null;
    const S = struct {
        var err: [600]u8 = undefined;
    };
    if (cli.len == 0) return "the docker CLI is not at /usr/bin/docker or /usr/local/bin/docker";
    if (sandbox.writable(cli)) return "the sandbox did not start: the docker CLI is in a folder the model's commands can write";
    var ob: [4096]u8 = undefined;
    // The endpoint: DOCKER_HOST, else the current (or DOCKER_CONTEXT's) context's. Every later
    // call goes there, whatever a context change says meanwhile.
    const host = sys.getenv("DOCKER_HOST") orelse "";
    const ctx = sys.getenv("DOCKER_CONTEXT") orelse "";
    var ep: []const u8 = "";
    if (host.len > 0 and ctx.len == 0) ep = host else {
        var av: [8:null]?[*:0]const u8 = .{ cli, "context", "inspect", "--format", "{{.Endpoints.docker.Host}}", null, null, null };
        var zb: [256]u8 = undefined;
        if (ctx.len > 0) av[5] = sys.z(&zb, ctx).ptr;
        const out = run(&av, true, &ob) orelse return "the sandbox did not start: `docker context inspect` failed (is Docker installed and are you in the docker group?)";
        ep = std.mem.trim(u8, out, " \r\n\"");
    }
    if (!std.mem.startsWith(u8, ep, "unix:///") or ep.len >= endpoint_b.len or std.mem.indexOfAny(u8, ep, "\r\n\x00") != null)
        return std.fmt.bufPrint(&S.err, "the sandbox did not start: the Docker endpoint must be a local unix:// socket, not {s}", .{ep[0..@min(ep.len, 200)]}) catch "the sandbox did not start: the Docker endpoint must be a local unix:// socket";
    // endpoint_b: "DOCKER_HOST=<endpoint>", as the docker CLI's environment has it
    const pre = "DOCKER_HOST=";
    if (pre.len + ep.len + 1 > endpoint_b.len) return "the sandbox did not start: the Docker endpoint is too long";
    @memcpy(endpoint_b[0..pre.len], pre);
    @memcpy(endpoint_b[pre.len..][0..ep.len], ep);
    endpoint_b[pre.len + ep.len] = 0;
    endpoint = endpoint_b[pre.len..][0..ep.len];

    {
        const av = [_:null]?[*:0]const u8{ cli, "info", "--format", "{{.OSType}} {{.MemoryLimit}} {{.PidsLimit}} {{.CPUCfsQuota}} {{.ServerVersion}} {{range .SecurityOptions}}{{.}} {{end}}" };
        const out = run(&av, false, &ob) orelse return "the sandbox did not start: the Docker daemon does not answer (`docker info` failed: is it running, and are you in the docker group?)";
        var it = std.mem.tokenizeAny(u8, out, " \r\n");
        const os = it.next() orelse "";
        const mem = it.next() orelse "";
        const pids = it.next() orelse "";
        const cfs = it.next() orelse "";
        const ver = it.next() orelse "";
        if (!std.mem.eql(u8, os, "linux")) return "the sandbox did not start: the Docker engine does not run Linux containers";
        if (!std.mem.eql(u8, mem, "true") or !std.mem.eql(u8, pids, "true"))
            return "the sandbox did not start: the Docker engine cannot enforce memory and process limits (cgroups)";
        if (config.cpus.len > 0 and !std.mem.eql(u8, cfs, "true")) return "the sandbox did not start: AWL_SANDBOX_CPUS is set but the Docker engine cannot enforce a CPU quota";
        const major = std.fmt.parseInt(u32, ver[0 .. std.mem.indexOfScalar(u8, ver, '.') orelse ver.len], 10) catch 0;
        no_recursive = major >= 25;
        // The engine's seccomp profile is what keeps commands from making a user namespace (where
        // the bubblewrap sandbox turns them off itself): an engine without one is refused.
        var seccomp = false;
        while (it.next()) |o| if (std.mem.startsWith(u8, o, "name=seccomp")) {
            seccomp = std.mem.indexOf(u8, o, "profile=unconfined") == null;
        };
        if (!seccomp) return "the sandbox did not start: the Docker engine runs containers without a seccomp profile (its default one keeps commands from making user namespaces)";
    }
    {
        var zb: [320]u8 = undefined;
        const av = [_:null]?[*:0]const u8{ cli, "image", "inspect", "--format", "{{.Os}} {{.Id}}", "--", sys.z(&zb, config.image).ptr };
        const out = run(&av, false, &ob) orelse return std.fmt.bufPrint(&S.err, "the sandbox did not start: the image {s} is not installed (awl never pulls one: `docker pull {s}`, or set AWL_SANDBOX_IMAGE)", .{ config.image, config.image }) catch "the sandbox did not start: the image is not installed";
        var it = std.mem.tokenizeAny(u8, out, " \r\n");
        const os = it.next() orelse "";
        const id = it.next() orelse "";
        if (!std.mem.eql(u8, os, "linux")) return "the sandbox did not start: AWL_SANDBOX_IMAGE is not a Linux image";
        if (!validId(id)) return "the sandbox did not start: `docker image inspect` gave no sha256 image ID";
        @memcpy(image_b[0..id.len], id);
        image_id = image_b[0..id.len];
    }
    prepared = true;
    return null;
}

fn validId(id: []const u8) bool {
    if (id.len != 71 or !std.mem.startsWith(u8, id, "sha256:")) return false;
    for (id[7..]) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// The docker CLI's own environment: where its config is and the pinned endpoint; nothing of the
/// user's other variables (a loader variable, a proxy) and nothing of the command's.
/// `user_ctx`: before the endpoint is pinned, the variables that choose it.
fn clientEnv(buf: []?[*:0]const u8, user_ctx: bool) [*:null]const ?[*:0]const u8 {
    var n: usize = 0;
    const keep = [_][]const u8{ "HOME", "DOCKER_CONFIG", "DOCKER_CERT_PATH", "DOCKER_TLS_VERIFY" };
    const ctx = [_][]const u8{ "DOCKER_HOST", "DOCKER_CONTEXT" };
    for (sys.envp) |e| {
        if (n + 3 >= buf.len) break;
        const s = std.mem.span(e);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        for (keep) |k| if (std.mem.eql(u8, s[0..eq], k)) {
            buf[n] = e;
            n += 1;
        };
        if (user_ctx) for (ctx) |k| if (std.mem.eql(u8, s[0..eq], k)) {
            buf[n] = e;
            n += 1;
        };
    }
    buf[n] = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    n += 1;
    if (!user_ctx and endpoint.len > 0) {
        buf[n] = @ptrCast(&endpoint_b);
        n += 1;
    }
    buf[n] = null;
    return @ptrCast(buf.ptr);
}

/// Run the docker CLI and keep its stdout (at most out.len bytes); null if it failed or took more
/// than 30 s. `user_ctx`: with the user's DOCKER_HOST/DOCKER_CONTEXT (only to find the endpoint).
fn run(argv: [*:null]const ?[*:0]const u8, user_ctx: bool, out: []u8) ?[]const u8 {
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        sys.close(p[0]);
        sys.close(p[1]);
        return null;
    }
    if (pid_rc == 0) {
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        _ = linux.dup2(@intCast(devnull), 0);
        _ = linux.dup2(p[1], 1);
        _ = linux.dup2(@intCast(devnull), 2);
        sys.unblockAll();
        var env: [64]?[*:0]const u8 = undefined;
        _ = linux.execve(cli, argv, clientEnv(&env, user_ctx));
        linux.exit_group(127);
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    sys.close(p[1]);
    defer sys.close(p[0]);
    var n: usize = 0;
    var waited_ms: u32 = 0;
    while (n < out.len and waited_ms < 30_000) {
        var pf = [1]linux.pollfd{.{ .fd = p[0], .events = linux.POLL.IN, .revents = 0 }};
        if ((sys.check(linux.poll(&pf, 1, 100)) catch 0) == 0) {
            waited_ms += 100;
            continue;
        }
        const r = sys.read(p[0], out[n..]) catch break;
        if (r == 0) break;
        n += r;
    }
    if (waited_ms >= 30_000) _ = linux.kill(pid, .KILL);
    var status: u32 = 0;
    while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    if (status != 0) return null;
    return out[0..n];
}

/// Remove a container (stop(): its processes go at once, not when the daemon notices its stdin closed).
pub fn remove(name: []const u8) void {
    if (name.len == 0 or cli.len == 0) return;
    var zb: [64]u8 = undefined;
    const av = [_:null]?[*:0]const u8{ cli, "rm", "--force", "--", sys.z(&zb, name).ptr };
    var ob: [256]u8 = undefined;
    _ = run(&av, false, &ob);
}

pub const Holder = struct { pid: linux.pid_t, in: i32, out: i32 };

/// Start `docker run` (runArgv) as awl's child in a session of its own: its stdin a pipe whose
/// write end only awl holds (`in`, close-on-exec), its stdout and stderr `out`.
pub fn start(argv: [*:null]const ?[*:0]const u8) ?Holder {
    var pin: [2]i32 = undefined;
    var pout: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&pin, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    if (linux.errno(linux.pipe2(&pout, .{ .CLOEXEC = true })) != .SUCCESS) {
        sys.close(pin[0]);
        sys.close(pin[1]);
        return null;
    }
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        for ([_]i32{ pin[0], pin[1], pout[0], pout[1] }) |f| sys.close(f);
        return null;
    }
    if (pid_rc == 0) {
        _ = linux.setsid(); // Ctrl-C is awl's, not the container's
        _ = linux.dup2(pin[0], 0);
        _ = linux.dup2(pout[1], 1);
        _ = linux.dup2(pout[1], 2);
        sys.drainSignals();
        sys.unblockAll();
        var env: [64]?[*:0]const u8 = undefined;
        _ = linux.execve(cli, argv, clientEnv(&env, false));
        linux.exit_group(127);
    }
    sys.close(pin[0]);
    sys.close(pout[1]);
    return .{ .pid = @intCast(pid_rc), .in = pin[1], .out = pout[0] };
}

/// A container name of this awl's: awl-PID-RANDOM.
pub fn newName(buf: []u8) []const u8 {
    var r: [4]u8 = undefined;
    _ = linux.getrandom(&r, r.len, 0);
    return std.fmt.bufPrint(buf, "awl-{d}-{x}", .{ linux.getpid(), std.mem.readInt(u32, &r, .little) }) catch "awl";
}

// ---- the container's options ----

/// A mount of the container, from bubblewrap's list.
pub const Mnt = struct {
    tmpfs: bool,
    src: []const u8 = "", // a bind's
    dst: []const u8,
    ro: bool = false,
    mode: []const u8 = "", // a tmpfs's, octal
    size_mb: u32 = 0, // a tmpfs's; 0: Docker's default (half the memory)
    keep: bool = true,
};

pub const Mounts = struct {
    v: [1024]Mnt = undefined,
    n: usize = 0,
    overflow: bool = false,

    pub fn find(self: *Mounts, dst: []const u8) ?*Mnt {
        for (self.v[0..self.n]) |*m| if (std.mem.eql(u8, m.dst, dst)) return m;
        return null;
    }
    /// The last one for a path wins, as bubblewrap mounts each on top of the one before.
    fn put(self: *Mounts, m: Mnt) void {
        if (self.find(m.dst)) |old| {
            const i = (@intFromPtr(old) - @intFromPtr(&self.v[0])) / @sizeOf(Mnt);
            std.mem.copyForwards(Mnt, self.v[i .. self.n - 1], self.v[i + 1 .. self.n]);
            self.n -= 1;
        }
        if (self.n == self.v.len) {
            self.overflow = true;
            return;
        }
        self.v[self.n] = m;
        self.n += 1;
    }
};

fn private(p: []const u8) bool { // the container's own, never the host's
    for ([_][]const u8{ "/proc", "/dev", "/sys" }) |d| if (under(p, d)) return true;
    return std.mem.eql(u8, p, "/");
}

fn under(p: []const u8, dir: []const u8) bool {
    if (dir.len == 0 or !std.mem.startsWith(u8, p, dir)) return false;
    return p.len == dir.len or p[dir.len] == '/' or std.mem.eql(u8, dir, "/");
}

/// bubblewrap's options (sandbox.options()) as Docker's mounts. Docker mounts a deeper path after
/// a shallower one whatever the order, so what bubblewrap mounts on top of a folder still is.
/// The container's root is the image, so a mask (an empty tmpfs, /dev/null on a file) counts
/// only inside a host folder that is shown; elsewhere there is nothing of the host's to hide.
/// `data`: where --ro-bind-data's contents go (a file of awl's own, which no command can reach).
pub fn translate(src: []const ?[*:0]const u8, out: *Mounts, data: []const u8) void {
    out.* = .{};
    var i: usize = 1; // [0]: bwrap
    var perms: []const u8 = "";
    while (i < src.len) : (i += 1) {
        const a = std.mem.span(src[i] orelse break);
        const arg = struct {
            fn at(s: []const ?[*:0]const u8, j: usize) []const u8 {
                return if (j < s.len) if (s[j]) |x| std.mem.span(x) else "" else "";
            }
        }.at;
        const eq = std.mem.eql;
        if (eq(u8, a, "--ro-bind") or eq(u8, a, "--bind")) {
            const s = arg(src, i + 1);
            const d = arg(src, i + 2);
            i += 2;
            if (private(d)) continue;
            if (eq(u8, s, "/tmp") and eq(u8, d, "/tmp") and docker_tmp_mb() > 0) {
                out.put(.{ .tmpfs = true, .dst = "/tmp", .mode = "1777", .size_mb = docker_tmp_mb() });
                continue;
            }
            out.put(.{ .tmpfs = false, .src = s, .dst = d, .ro = eq(u8, a, "--ro-bind") });
        } else if (eq(u8, a, "--tmpfs")) {
            const d = arg(src, i + 1);
            i += 1;
            if (!private(d)) out.put(.{ .tmpfs = true, .dst = d, .mode = if (perms.len > 0) perms else "0755" });
            perms = "";
        } else if (eq(u8, a, "--perms")) {
            perms = arg(src, i + 1);
            i += 1;
        } else if (eq(u8, a, "--remount-ro")) {
            const d = arg(src, i + 1);
            i += 1;
            if (out.find(d)) |m| m.ro = true;
        } else if (eq(u8, a, "--ro-bind-data")) {
            const fd = std.fmt.parseInt(i32, arg(src, i + 1), 10) catch -1;
            const d = arg(src, i + 2);
            i += 2;
            if (data.len > 0 and fd >= 0 and copyData(fd, data)) out.put(.{ .tmpfs = false, .src = data, .dst = d, .ro = true });
        } else if (eq(u8, a, "--seccomp") or eq(u8, a, "--info-fd") or eq(u8, a, "--dev") or eq(u8, a, "--proc")) {
            i += 1;
        } else if (eq(u8, a, "--")) break;
        // --unshare-*, --new-session, --die-with-parent: Docker's own
    }
    // masks with nothing of the host's around them, and empty tmpfs that hold no bind, go
    for (out.v[0..out.n]) |*m| {
        const mask = m.tmpfs or std.mem.eql(u8, m.src, "/dev/null");
        if (!mask or std.mem.eql(u8, m.dst, "/tmp")) continue;
        var keep = false;
        for (out.v[0..out.n]) |b| {
            if (b.tmpfs or std.mem.eql(u8, b.src, "/dev/null") or std.mem.eql(u8, b.dst, m.dst)) continue;
            if (under(m.dst, b.dst) or (m.tmpfs and under(b.dst, m.dst))) keep = true;
        }
        m.keep = keep;
    }
    var w: usize = 0;
    for (out.v[0..out.n]) |m| if (m.keep) {
        out.v[w] = m;
        w += 1;
    };
    out.n = w;
}

fn docker_tmp_mb() u32 {
    return config.tmp_mb;
}

fn copyData(fd: i32, path: []const u8) bool {
    var b: [16384]u8 = undefined;
    _ = linux.lseek(fd, 0, linux.SEEK.SET);
    var n: usize = 0;
    while (n < b.len) {
        const r = sys.read(fd, b[n..]) catch return false;
        if (r == 0) break;
        n += r;
    }
    _ = linux.lseek(fd, 0, linux.SEEK.SET);
    var zb: [4200]u8 = undefined;
    _ = linux.unlink(sys.z(&zb, path)); // O_NOFOLLOW below: no link left in its place is followed
    const f = sys.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600) catch return false;
    defer sys.close(f);
    sys.writeAll(f, b[0..n]) catch return false;
    return true;
}

/// One --mount value, each field CSV-quoted when it holds a comma, a quote or a line break
/// (Docker reads the value as one CSV record).
fn mountArg(buf: []u8, m: Mnt) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    field(&w, "type=", if (m.tmpfs) "tmpfs" else "bind") catch return null;
    if (!m.tmpfs) field(&w, ",source=", m.src) catch return null;
    field(&w, ",target=", m.dst) catch return null;
    if (m.ro) w.writeAll(",readonly") catch return null;
    if (m.tmpfs) {
        if (m.mode.len > 0) field(&w, ",tmpfs-mode=", m.mode) catch return null;
        if (m.size_mb > 0) w.print(",tmpfs-size={d}", .{@as(u64, m.size_mb) * 1048576}) catch return null;
    } else {
        w.writeAll(",bind-propagation=rprivate") catch return null;
        if (no_recursive) w.writeAll(",bind-recursive=disabled") catch return null;
    }
    return w.buffered();
}

fn field(w: *std.Io.Writer, key: []const u8, value: []const u8) !void {
    const lead = if (key[0] == ',') key[0..1] else "";
    const k = key[lead.len..];
    try w.writeAll(lead);
    if (std.mem.indexOfAny(u8, value, ",\"\r\n") == null and std.mem.indexOfAny(u8, k, ",\"") == null) {
        try w.writeAll(k);
        return w.writeAll(value);
    }
    try w.writeAll("\"");
    for ([_][]const u8{ k, value }) |part| for (part) |c| {
        if (c == '"') try w.writeAll("\"");
        try w.writeAll(&.{c});
    };
    try w.writeAll("\"");
}

/// The `docker run` command line of a sandbox (the holder, which awl runs as a child with its
/// stdin a pipe that only awl holds). `name`: the container's. `with_net`: the bridge network.
pub fn runArgv(a: *sandbox.Args, mounts: *const Mounts, name: []const u8, with_net: bool, workdir: []const u8) void {
    var nb: [64]u8 = undefined;
    a.addAll(&.{ cli, "run", "-i", "--rm", "--pull=never", "--init", "--log-driver=none", "--name", a.zs.z(name) });
    a.add(if (with_net) "--network=bridge" else "--network=none");
    a.addAll(&.{ "--read-only", "--cap-drop=ALL", "--security-opt=no-new-privileges", "--ipc=private", "--shm-size=64m" });
    const mem = std.fmt.bufPrint(&nb, "{d}m", .{config.memory_mb}) catch unreachable;
    a.addAll(&.{ "--memory", a.zs.z(mem), "--memory-swap", a.zs.z(mem) });
    if (config.cpus.len > 0) a.addAll(&.{ "--cpus", a.zs.z(config.cpus) });
    a.addAll(&.{ "--pids-limit", a.zs.z(std.fmt.bufPrint(&nb, "{d}", .{config.pids}) catch unreachable) });
    const fsize = @as(u64, config.file_mb) * 1048576;
    a.addAll(&.{ "--ulimit", a.zs.z(std.fmt.bufPrint(&nb, "fsize={d}:{d}", .{ fsize, fsize }) catch unreachable) });
    a.addAll(&.{ "--user", a.zs.z(std.fmt.bufPrint(&nb, "{d}:{d}", .{ linux.getuid(), linux.getgid() }) catch unreachable) });
    if (workdir.len > 0) a.addAll(&.{ "--workdir", a.zs.z(workdir) });
    var mb: [9000]u8 = undefined;
    for (mounts.v[0..mounts.n]) |m| {
        const v = mountArg(&mb, m) orelse {
            a.overflow = true;
            continue;
        };
        a.addAll(&.{ "--mount", a.zs.z(v) });
    }
    var sb: [4096]u8 = undefined;
    const me = selfPath(&sb) orelse {
        a.overflow = true;
        return;
    };
    a.addAll(&.{ "--mount", a.zs.z(mountArg(&mb, .{ .tmpfs = false, .src = me, .dst = self_at, .ro = true }) orelse "") });
    a.addAll(&.{ "--entrypoint", self_at, a.zs.z(image_id), "sandbox-hold" });
}

fn selfPath(buf: []u8) ?[]const u8 {
    const rc = linux.readlink("/proc/self/exe", buf.ptr, buf.len);
    if (linux.errno(rc) != .SUCCESS or rc >= buf.len) return null;
    const p = buf[0..rc];
    if (std.mem.endsWith(u8, p, " (deleted)")) return null; // awl was replaced under us: nothing to mount
    return p;
}

/// The container's environment variables that the docker CLI gets in its own (without -e NAME
/// in argv): a memfd it reads at /proc/self/fd/N. Variables with a line break cannot be in an
/// env file and are left out.
fn envFile(env: [*:null]const ?[*:0]const u8) i32 {
    const rc = linux.memfd_create("awl-env", 0); // no CLOEXEC: the docker CLI opens it
    if (linux.errno(rc) != .SUCCESS) return -1;
    const fd: i32 = @intCast(rc);
    var i: usize = 0;
    while (env[i]) |e| : (i += 1) {
        const s = std.mem.span(e);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        if (eq == 0 or std.mem.indexOfAny(u8, s, "\r\n") != null or s[0] == '#' or std.mem.indexOfAny(u8, s[0..eq], " \t") != null) continue;
        sys.writeAll(fd, s) catch return -1;
        sys.writeAll(fd, "\n") catch return -1;
    }
    _ = linux.lseek(fd, 0, linux.SEEK.SET);
    return fd;
}

/// In a forked child (sandbox.execIn): run argv in the container `name` and wait for it. stdin
/// /dev/null: a pipe instead, which only this process holds, and the command's group is killed
/// when it closes (this process or awl gone). `pid_fd`: the command's pid in the container goes
/// there. `keep`: a descriptor this process must hold until it ends (execOnce's own container's
/// stdin). Never returns.
pub fn execClient(argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8, cwd: [*:0]const u8, pid_fd: i32, name: []const u8, keep: i32) noreturn {
    const efd = envFile(env);
    if (efd < 0) fail("could not pass the environment to the sandbox");
    var st: linux.Statx = undefined;
    const devnull_in = linux.errno(linux.statx(0, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) == .SUCCESS and linux.S.ISCHR(st.mode) and st.rdev_major == 1 and st.rdev_minor == 3;
    var life: [2]i32 = .{ -1, -1 };
    if (devnull_in and linux.errno(linux.pipe2(&life, .{})) != .SUCCESS) fail("pipe failed");
    var outp: [2]i32 = .{ -1, -1 };
    if (pid_fd >= 0 and linux.errno(linux.pipe2(&outp, .{})) != .SUCCESS) fail("pipe failed");

    var a: sandbox.Args = .{};
    var nb: [32]u8 = undefined;
    a.addAll(&.{ cli, "exec", "-i", "--env-file", a.zs.z(std.fmt.bufPrint(&nb, "/proc/self/fd/{d}", .{efd}) catch unreachable), "--workdir", cwd, a.zs.z(name), self_at, "sandbox-exec" });
    a.add(if (life[0] >= 0 and pid_fd >= 0) "lp" else if (life[0] >= 0) "l" else if (pid_fd >= 0) "p" else "-");
    a.add("--");
    var i: usize = 0;
    while (argv[i]) |x| : (i += 1) a.add(x);
    if (a.overflow) fail("the command is too long for the sandbox");
    a.v[a.n] = null;

    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) fail("fork failed");
    if (pid_rc == 0) {
        if (life[0] >= 0) _ = linux.dup2(life[0], 0);
        if (outp[1] >= 0) _ = linux.dup2(outp[1], 1);
        for ([_]i32{ life[0], life[1], outp[0], outp[1], pid_fd, keep }) |f| if (f > 2) sys.close(f);
        var cenv: [64]?[*:0]const u8 = undefined;
        _ = linux.execve(cli, &a.v, clientEnv(&cenv, false));
        linux.exit_group(127);
    }
    // The waiter: holds the lifeline (life[1]) and `keep`, and nothing else of awl's (the session's
    // lock would keep a resume refused).
    const keepers = [_]i32{ 1, life[1], outp[0], pid_fd, keep };
    var f: i32 = 0;
    while (f < 1024) : (f += 1) {
        if (std.mem.indexOfScalar(i32, &keepers, f) != null and f >= 0) continue;
        _ = linux.close(f);
    }
    _ = linux.close_range(1024, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false });
    if (outp[0] >= 0) {
        // the first line is the command's pid in the container (sandbox-exec "p"); the rest is its output
        var b: [16384]u8 = undefined;
        var n: usize = 0;
        var sent = false;
        while (true) {
            const r = sys.read(outp[0], b[n..]) catch 0;
            if (r == 0) break;
            n += r;
            if (!sent) {
                const nl = std.mem.indexOfScalar(u8, b[0..n], '\n') orelse {
                    if (n < 32) continue;
                    sent = true; // no pid line: pass it all on
                    sys.close(pid_fd);
                    sys.writeAll(1, b[0..n]) catch {};
                    n = 0;
                    continue;
                };
                sys.writeAll(pid_fd, b[0..nl]) catch {};
                sys.close(pid_fd);
                sent = true;
                sys.writeAll(1, b[nl + 1 .. n]) catch {};
                n = 0;
                continue;
            }
            sys.writeAll(1, b[0..n]) catch {};
            n = 0;
        }
        if (!sent) sys.close(pid_fd);
    }
    var status: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid_rc), &status, 0, null)) == .INTR) {}
    linux.exit_group(@intCast(if (status & 0x7f == 0) (status >> 8) & 0xff else 128 + (status & 0x7f)));
}

fn fail(msg: []const u8) noreturn {
    sys.writeAll(2, "awl: ") catch {};
    sys.writeAll(2, msg) catch {};
    sys.writeAll(2, "\n") catch {};
    linux.exit_group(126);
}

// ---- inside the container: awl as the entrypoint and as each command's runner ----

/// `awl sandbox-hold`: the container's first process (after Docker's init). Says it is ready
/// once every mount is in place, then waits for its stdin to close (awl gone, or stop()).
pub fn holdMain() u8 {
    if (!sandbox.restrict()) return 126;
    sys.writeAll(1, "ready\n") catch return 1;
    var b: [256]u8 = undefined;
    while (true) {
        const r = sys.read(0, &b) catch |e| if (e == error.Interrupted) continue else return 0;
        if (r == 0) return 0;
    }
}

/// `awl sandbox-exec FLAGS -- argv...`: the seccomp filter and no_new_privs of the bubblewrap
/// sandbox's commands, then argv as a child in its own process group. FLAGS: `p` print its pid
/// (the first line of stdout, before it runs), `l` stdin is the lifeline: the command gets
/// /dev/null and the group is killed when stdin closes. Exits with the command's status.
pub fn execMain(args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) u8 {
    if (args.len < 3 or !std.mem.eql(u8, std.mem.span(args[1]), "--")) {
        sys.writeAll(2, "usage: awl sandbox-exec FLAGS -- COMMAND...\n") catch {};
        return 2;
    }
    const flags = std.mem.span(args[0]);
    const life = std.mem.indexOfScalar(u8, flags, 'l') != null;
    const show = std.mem.indexOfScalar(u8, flags, 'p') != null;
    if (!sandbox.restrict()) return 126;
    var sync: [2]i32 = .{ -1, -1 };
    if (show and linux.errno(linux.pipe2(&sync, .{ .CLOEXEC = true })) != .SUCCESS) return 126;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return 126;
    if (pid_rc == 0) {
        _ = linux.setpgid(0, 0);
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
        if (life) {
            const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0);
            _ = linux.dup2(@intCast(devnull), 0);
            if (devnull > 2) _ = linux.close(@intCast(devnull));
        }
        if (show) {
            sys.close(sync[1]);
            var x: [1]u8 = undefined;
            _ = sys.read(sync[0], &x) catch {};
            sys.close(sync[0]);
        }
        const argv: [*:null]const ?[*:0]const u8 = @ptrCast(args[2..].ptr);
        _ = linux.execve(args[2], argv, envp);
        var eb: [600]u8 = undefined;
        sys.writeAll(2, std.fmt.bufPrint(&eb, "awl: {s}: not found in the sandbox image\n", .{std.mem.span(args[2])[0..@min(std.mem.span(args[2]).len, 400)]}) catch "awl: not found in the sandbox image\n") catch {};
        linux.exit_group(127);
    }
    const child: linux.pid_t = @intCast(pid_rc);
    if (show) {
        sys.close(sync[0]);
        var nb: [16]u8 = undefined;
        sys.writeAll(1, std.fmt.bufPrint(&nb, "{d}\n", .{child}) catch "0\n") catch {};
        sys.writeAll(sync[1], "x") catch {};
        sys.close(sync[1]);
    }
    if (life) {
        const pfd_rc = linux.pidfd_open(child, 0);
        const pfd: i32 = if (linux.errno(pfd_rc) == .SUCCESS) @intCast(pfd_rc) else -1;
        var open = true;
        while (true) {
            var pf = [2]linux.pollfd{
                .{ .fd = if (open) 0 else -1, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = pfd, .events = linux.POLL.IN, .revents = 0 },
            };
            _ = linux.poll(&pf, 2, if (pfd < 0) 200 else -1);
            if (pf[1].revents != 0) break;
            if (pfd < 0) {
                var st: u32 = 0;
                const rc = linux.wait4(child, &st, 1, null); // WNOHANG
                if (linux.errno(rc) == .SUCCESS and rc == @as(usize, @intCast(child))) return code(st);
            }
            if (open and pf[0].revents != 0) {
                var b: [64]u8 = undefined;
                const r = sys.read(0, &b) catch 0;
                if (r == 0) { // awl's waiter is gone: so is the command, with what it started
                    // TERM first, as awl gives its jobs when it exits, then KILL
                    _ = linux.kill(-child, .TERM);
                    _ = linux.kill(child, .TERM);
                    if (pfd >= 0) {
                        var pw = [1]linux.pollfd{.{ .fd = pfd, .events = linux.POLL.IN, .revents = 0 }};
                        _ = linux.poll(&pw, 1, 500);
                    }
                    _ = linux.kill(-child, .KILL);
                    _ = linux.kill(child, .KILL);
                    open = false;
                }
            }
        }
    }
    var st: u32 = 0;
    while (linux.errno(linux.wait4(child, &st, 0, null)) == .INTR) {}
    return code(st);
}

fn code(st: u32) u8 {
    return @intCast(if (st & 0x7f == 0) (st >> 8) & 0xff else 128 + (st & 0x7f));
}

// ---- tests ----

test "docker: bubblewrap's mounts become Docker's: deeper wins, masks only over the host's" {
    const t = std.testing;
    config = .{};
    no_recursive = true;
    var src = [_:null]?[*:0]const u8{
        "/usr/bin/bwrap", "--unshare-user", "--unshare-net", "--ro-bind", "/",              "/",              "--dev",     "/dev",
        "--proc",         "/proc",          "--bind",        "/tmp",      "/tmp",           "--ro-bind",      "/dev/null", "/proc/keys",
        "--ro-bind",      "/dev/null",      "/tmp/x.sock",   "--tmpfs",   "/run/user/1000", "--tmpfs",        "/home/u",   "--ro-bind",
        "/home/u/.cargo", "/home/u/.cargo", "--bind",        "/home/u/p", "/home/u/p",      "--bind",         "/home/u/p", "/home/u/p",
        "--ro-bind",      "/dev/null",      "/home/u/.ssh",  "--ro-bind", "/dev/null",      "/home/u/p/.env", "--perms",   "0700",
        "--tmpfs",        "/home/u/p/hid",  "--remount-ro",  "/home/u",   "--seccomp",      "9",              "--",        "/bin/sh",
    };
    var m: Mounts = .{};
    translate(&src, &m, "");
    try t.expect(!m.overflow);
    var seen: [16][]const u8 = undefined;
    for (m.v[0..m.n], 0..) |x, i| seen[i] = x.dst;
    const want = [_][]const u8{ "/tmp", "/tmp/x.sock", "/home/u", "/home/u/.cargo", "/home/u/p", "/home/u/p/.env", "/home/u/p/hid" };
    try t.expectEqual(want.len, m.n);
    for (want, seen[0..m.n]) |w, s| try t.expectEqualStrings(w, s);
    try t.expect(m.find("/home/u").?.ro and m.find("/home/u").?.tmpfs); // remount-ro reached it
    try t.expectEqualStrings("0700", m.find("/home/u/p/hid").?.mode);
    try t.expect(m.find("/home/u/.ssh") == null); // under the empty home tmpfs, not a host folder: nothing to hide
    try t.expect(m.find("/run/user/1000") == null); // the image's /run, not the host's
    var b: [512]u8 = undefined;
    try t.expectEqualStrings("type=bind,source=/home/u/p,target=/home/u/p,bind-propagation=rprivate,bind-recursive=disabled", mountArg(&b, m.find("/home/u/p").?.*).?);
    try t.expectEqualStrings("type=tmpfs,target=/home/u,readonly,tmpfs-mode=0755", mountArg(&b, m.find("/home/u").?.*).?);
    try t.expectEqualStrings("type=bind,\"source=/a,\"\"b\",target=/c,readonly,bind-propagation=rprivate,bind-recursive=disabled", mountArg(&b, .{ .tmpfs = false, .src = "/a,\"b", .dst = "/c", .ro = true }).?);
    // AWL_SANDBOX_TMP: a private /tmp; what awl hid in the host's /tmp is not there to hide
    config.tmp_mb = 64;
    defer config = .{};
    translate(&src, &m, "");
    try t.expect(m.find("/tmp").?.tmpfs and m.find("/tmp").?.size_mb == 64);
    try t.expect(m.find("/tmp/x.sock") == null);
    try t.expectEqualStrings("type=tmpfs,target=/tmp,tmpfs-mode=1777,tmpfs-size=67108864", mountArg(&b, m.find("/tmp").?.*).?);
}

test "docker: settings" {
    const t = std.testing;
    const saved = sys.envp;
    defer sys.envp = saved;
    const cases = [_]struct { env: []const [*:0]const u8, ok: bool }{
        .{ .env = &.{}, .ok = true },
        .{ .env = &.{ "AWL_SANDBOX_MEMORY=2048", "AWL_SANDBOX_CPUS=1.5", "AWL_SANDBOX_PIDS=64", "AWL_SANDBOX_TMP=64", "AWL_SANDBOX_FILE_SIZE=64", "AWL_SANDBOX_IMAGE=debian@sha256:0123" }, .ok = true },
        .{ .env = &.{"AWL_SANDBOX_MEMORY=0"}, .ok = false },
        .{ .env = &.{"AWL_SANDBOX_MEMORY=lots"}, .ok = false },
        .{ .env = &.{"AWL_SANDBOX_CPUS=-1"}, .ok = false },
        .{ .env = &.{"AWL_SANDBOX_CPUS=1e3"}, .ok = false },
        .{ .env = &.{"AWL_SANDBOX_CPUS=0.001"}, .ok = false },
        .{ .env = &.{"AWL_SANDBOX_CPUS=1.2.3"}, .ok = false },
        .{ .env = &.{"AWL_SANDBOX_CPUS=2048"}, .ok = false },
        .{ .env = &.{"AWL_SANDBOX_CPUS=.5"}, .ok = true },
        .{ .env = &.{"AWL_SANDBOX_IMAGE=--privileged"}, .ok = false },
        .{ .env = &.{"AWL_SANDBOX_IMAGE=a b"}, .ok = false },
    };
    for (cases) |c| {
        sys.envp = c.env;
        try t.expectEqual(c.ok, setup() == null);
    }
    sys.envp = cases[1].env;
    _ = setup();
    try t.expectEqual(@as(u32, 2048), config.memory_mb);
    try t.expectEqualStrings("1.5", config.cpus);
    try t.expectEqual(@as(u32, 64), config.tmp_mb);
    try t.expectEqualStrings("debian@sha256:0123", config.image);
    try t.expect(validId("sha256:" ++ "a" ** 64) and !validId("sha256:" ++ "A" ** 64) and !validId("abc"));
}
