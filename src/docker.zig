//! The Docker backend of the sandbox (AWL_SANDBOX=docker), for hosts where bubblewrap cannot start
//! (Ubuntu 24.04's AppArmor blocks the user namespaces it needs) but the user may run containers.
//! The model's commands run in one container per session, with the settings of Berry's Docker
//! sandbox (turing-machines/berry, adapters/sandbox/resource.ts) and the same view of the host as
//! the bubblewrap sandbox: sandbox.options() chooses the mounts for both, and translate() turns
//! bubblewrap's list into Docker's. The project is at its own path inside, so paths mean the same
//! to the model, its commands and read/write/edit.
//!   --network=none (bridge with AWL_SANDBOX_NET=on or /network on) --read-only --cap-drop=ALL
//!   --memory = --memory-swap, --cpus, --pids-limit, --ulimit fsize, /tmp the host's (as the
//!   bubblewrap sandbox; AWL_SANDBOX_TMP: a private tmpfs of that size, as Berry's), --user uid:gid,
//!   binds rprivate and not recursive (Docker 25+), no daemon socket and no home folder but what
//!   sandbox.options() shows, the environment through a file descriptor (never in argv), and only a
//!   local unix:// Docker endpoint, pinned when awl starts.
//! awl itself (a copy made at start, in awl's own folder) is mounted read-only at /.awl/awl and is the container's entrypoint (sandbox-hold:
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
    if (whole > 1024) return false;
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
var arch_b: [24]u8 = undefined;
/// The image's architecture as Docker names it (amd64); "": not recorded, or not ready.
pub var image_arch: []const u8 = "";
var no_recursive = false; // Docker 25+: --mount bind-recursive=disabled

/// awl's own folder for Docker (`state`/.awl-docker, which no command sees): the docker CLI's
/// config (empty: the user's ~/.docker/config.json would give every container its proxies, with
/// their passwords, past the environment allowlist), and the copy of awl that containers run.
var priv_b: [512]u8 = undefined;
var priv: []const u8 = "";
var config_env: [540]u8 = undefined; // "DOCKER_CONFIG=<priv>\0"
var self_b: [560]u8 = undefined;
/// The copy of awl that containers run (`priv`/awl-PID): made at start, so a rebuild or upgrade
/// of awl's file while awl runs does not take it away.
var self_copy: []const u8 = "";

/// Check the daemon and pin what Berry pins: a local endpoint, a Linux engine that enforces the
/// limits, an installed Linux image by its ID. `state`: awl's session folder (its own folder for
/// Docker goes there). null: ready; else why not. sandbox.setup() calls it once at start, so every
/// container of this awl (execOnce's are made in a forked child) uses what it pinned.
pub fn prepare(state: []const u8) ?[]const u8 {
    if (prepared) return null;
    const S = struct {
        var err: [1024]u8 = undefined;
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
    if (privateFolder(state)) |why| return why;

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
        // a version that does not parse (a dev build) is taken as new: an old CLI then refuses
        // bind-recursive, and nothing starts thinner than asked
        const major = std.fmt.parseInt(u32, ver[0 .. std.mem.indexOfScalar(u8, ver, '.') orelse ver.len], 10) catch 99;
        no_recursive = major >= 25;
        // The engine's seccomp profile is what keeps commands from making a user namespace (where
        // the bubblewrap sandbox turns them off itself): an engine without one is refused.
        var seccomp = false;
        while (it.next()) |o| {
            if (std.mem.startsWith(u8, o, "name=seccomp")) seccomp = std.mem.indexOf(u8, o, "profile=unconfined") == null;
            // there --user maps to another host user: commands could not write the project
            if (std.mem.eql(u8, o, "name=rootless") or std.mem.eql(u8, o, "name=userns"))
                return "the sandbox did not start: the Docker engine is rootless or remaps user ids (userns-remap), and AWL_SANDBOX=docker needs one that runs containers as your own user id";
        }
        if (!seccomp) return "the sandbox did not start: the Docker engine runs containers without a seccomp profile (its default one keeps commands from making user namespaces)";
    }
    {
        var zb: [320]u8 = undefined;
        const av = [_:null]?[*:0]const u8{ cli, "image", "inspect", "--format", "{{.Os}} {{.Id}} {{.Architecture}}", "--", sys.z(&zb, config.image).ptr };
        const out = run(&av, false, &ob) orelse return std.fmt.bufPrint(&S.err, "the sandbox did not start: the image {s} is not installed (awl never pulls one: `docker pull {s}`, or set AWL_SANDBOX_IMAGE)", .{ config.image, config.image }) catch "the sandbox did not start: the image is not installed";
        var it = std.mem.tokenizeAny(u8, out, " \r\n");
        const os = it.next() orelse "";
        const id = it.next() orelse "";
        const arch = it.next() orelse ""; // last: an image may have none
        if (!std.mem.eql(u8, os, "linux")) return "the sandbox did not start: AWL_SANDBOX_IMAGE is not a Linux image";
        if (!validId(id)) return "the sandbox did not start: `docker image inspect` gave no sha256 image ID";
        var un: linux.utsname = undefined;
        const machine = if (linux.errno(linux.uname(&un)) == .SUCCESS) std.mem.sliceTo(&un.machine, 0) else "";
        const n = @min(arch.len, arch_b.len);
        if (archRefusal(&S.err, config.image, arch[0..n], machine, std.mem.eql(u8, sys.getenv("AWL_DOCKER_PLATFORM_OK") orelse "", "1"))) |why| return why;
        @memcpy(arch_b[0..n], arch[0..n]);
        image_arch = arch_b[0..n];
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

/// Docker's name for a machine as `uname -m` has it; any other name as it is.
fn dockerArch(machine: []const u8) []const u8 {
    if (std.mem.eql(u8, machine, "x86_64")) return "amd64";
    if (std.mem.eql(u8, machine, "aarch64")) return "arm64";
    return machine;
}

/// Why an image for `arch` does not run on `machine` (`uname -m`), or null. With qemu's binfmt
/// handlers installed it would run, every program 10 to 40 times slower, and nothing would say so.
/// `emulate`: the user wants that (AWL_DOCKER_PLATFORM_OK=1). An architecture that is not recorded
/// ("" or "unknown") is let through: this guards speed, not safety, and nothing says it is wrong.
fn archRefusal(buf: []u8, image: []const u8, arch: []const u8, machine: []const u8, emulate: bool) ?[]const u8 {
    const host = dockerArch(machine);
    if (emulate or host.len == 0 or arch.len == 0 or std.mem.eql(u8, arch, "unknown") or std.mem.eql(u8, arch, host)) return null;
    if (std.mem.eql(u8, host, "amd64") and std.mem.eql(u8, arch, "386")) return null; // runs natively
    return std.fmt.bufPrint(buf, "the sandbox did not start: the image {s} is for {s} and this machine is {s}, so its programs would run under slow emulation or not at all (`docker pull --platform linux/{s} {s}`, or set AWL_SANDBOX_IMAGE; AWL_DOCKER_PLATFORM_OK=1 runs it anyway)", .{ image, arch, host, host, image }) catch "the sandbox did not start: the image is for another architecture than this machine's (AWL_DOCKER_PLATFORM_OK=1 runs it anyway)";
}

/// Make `state`/.awl-docker (0700, awl's own): an empty docker config, and awl's copy, with the
/// copies of awls that have ended removed.
fn privateFolder(state: []const u8) ?[]const u8 {
    if (state.len == 0) return "the sandbox did not start: AWL_SANDBOX=docker needs awl's state folder (HOME or XDG_STATE_HOME)";
    priv = std.fmt.bufPrint(&priv_b, "{s}/.awl-docker", .{state}) catch return "the sandbox did not start: awl's state folder path is too long";
    const session = @import("session.zig");
    session.mkdirs(priv);
    // a folder of this user's, not a link: what is in it is mounted into every container
    const dfd = sys.open(priv, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch return "the sandbox did not start: awl could not make its folder for Docker in its state folder";
    defer sys.close(dfd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(dfd, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &st)) != .SUCCESS or st.uid != linux.getuid() or st.mode & 0o022 != 0)
        return "the sandbox did not start: awl's folder for Docker (.awl-docker in its state folder) is not the user's own, or others may write it";
    if (!writeNew(dfd, "config.json", "{}\n", 0o600)) return "the sandbox did not start: awl could not write its docker config";
    _ = std.fmt.bufPrintZ(&config_env, "DOCKER_CONFIG={s}", .{priv}) catch return "the sandbox did not start: awl's state folder path is too long";
    pruneCopies(dfd);
    // awl's copy: from /proc/self/exe, which is awl as it started even if its file was replaced since
    var nb: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "awl-{d}", .{linux.getpid()}) catch unreachable;
    const src = sys.open("/proc/self/exe", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return "the sandbox did not start: awl could not read its own program file";
    defer sys.close(src);
    if (!copyFd(dfd, name, src)) return "the sandbox did not start: awl could not copy itself to its folder for Docker (a full disk?)";
    self_copy = std.fmt.bufPrint(&self_b, "{s}/{s}", .{ priv, name }) catch return "the sandbox did not start: awl's state folder path is too long";
    return null;
}

/// Write `name` in `dfd` anew (a temporary file renamed over it): true if it is there.
fn writeNew(dfd: i32, name: []const u8, data: []const u8, mode: linux.mode_t) bool {
    var tb: [64]u8 = undefined;
    var nz: [64]u8 = undefined;
    const tmp = std.fmt.bufPrintZ(&tb, ".tmp-{d}", .{linux.getpid()}) catch return false;
    _ = linux.unlinkat(dfd, tmp, 0);
    const rc = linux.openat(dfd, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, mode);
    if (linux.errno(rc) != .SUCCESS) return false;
    const f: i32 = @intCast(rc);
    const ok = if (sys.writeAll(f, data)) true else |_| false;
    sys.close(f);
    if (!ok or linux.errno(linux.renameat(dfd, tmp, dfd, sys.z(&nz, name))) != .SUCCESS) {
        _ = linux.unlinkat(dfd, tmp, 0);
        return false;
    }
    return true;
}

/// Copy `src` to `name` in `dfd` (read-only and executable, the user's): true if done.
fn copyFd(dfd: i32, name: []const u8, src: i32) bool {
    var tb: [64]u8 = undefined;
    var nz: [64]u8 = undefined;
    const tmp = std.fmt.bufPrintZ(&tb, ".tmp-{d}", .{linux.getpid()}) catch return false;
    _ = linux.unlinkat(dfd, tmp, 0);
    const rc = linux.openat(dfd, tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o500);
    if (linux.errno(rc) != .SUCCESS) return false;
    const f: i32 = @intCast(rc);
    var ok = true;
    var b: [65536]u8 = undefined;
    while (true) {
        const n = sys.read(src, &b) catch {
            ok = false;
            break;
        };
        if (n == 0) break;
        sys.writeAll(f, b[0..n]) catch {
            ok = false;
            break;
        };
    }
    sys.close(f);
    if (!ok or linux.errno(linux.renameat(dfd, tmp, dfd, sys.z(&nz, name))) != .SUCCESS) {
        _ = linux.unlinkat(dfd, tmp, 0);
        return false;
    }
    return true;
}

/// Remove the copies (awl-PID) and leftovers (.tmp-PID) of awls that no longer run.
fn pruneCopies(dfd: i32) void {
    var b: [4096]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch return;
        if (got == 0) return;
        var off: usize = 0;
        while (off < got) {
            const d: *align(1) const linux.dirent64 = @ptrCast(&b[off]);
            off += d.reclen;
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&d.name)), 0);
            const at = if (std.mem.startsWith(u8, name, "awl-")) "awl-".len else if (std.mem.startsWith(u8, name, ".tmp-")) ".tmp-".len else continue;
            const pid = std.fmt.parseInt(u32, name[at..], 10) catch continue;
            var pb: [32]u8 = undefined;
            if (pid == linux.getpid() or sys.exists(std.fmt.bufPrint(&pb, "/proc/{d}", .{pid}) catch continue)) continue;
            var zb: [300]u8 = undefined;
            _ = linux.unlinkat(dfd, sys.z(&zb, name), 0);
        }
    }
}

/// A pidfd of the container's first process (Docker's init), or -1: killing it ends the container
/// at once, where killing the `docker run` client leaves it to the daemon to notice. Only a process
/// in the container's own cgroup counts: a daemon in a VM or in another container (Docker Desktop,
/// a mounted socket) reports a PID of its own namespace, which here is some other process.
pub fn initPidfd(name: []const u8) i32 {
    var zb: [64]u8 = undefined;
    const av = [_:null]?[*:0]const u8{ cli, "inspect", "--type", "container", "--format", "{{.Id}} {{.State.Pid}}", "--", sys.z(&zb, name).ptr };
    var ob: [160]u8 = undefined;
    const out = run(&av, false, &ob) orelse return -1;
    var it = std.mem.tokenizeAny(u8, out, " \r\n");
    const id = it.next() orelse return -1;
    const pid = std.fmt.parseInt(linux.pid_t, it.next() orelse return -1, 10) catch return -1;
    if (id.len != 64 or pid <= 0) return -1;
    const rc = linux.pidfd_open(pid, 0);
    if (linux.errno(rc) != .SUCCESS) return -1;
    const pfd: i32 = @intCast(rc);
    var pb: [32]u8 = undefined;
    var cb: [4096]u8 = undefined;
    const cg = sys.readFile(std.fmt.bufPrint(&pb, "/proc/{d}/cgroup", .{pid}) catch "", &cb) catch "";
    // read after the pidfd, and the pidfd's process still there: the cgroup was that process's,
    // not a later one's with the same PID
    if (std.mem.indexOf(u8, cg, id) == null or linux.errno(linux.pidfd_send_signal(pfd, @enumFromInt(0), null, 0)) != .SUCCESS) {
        sys.close(pfd);
        return -1;
    }
    return pfd;
}

/// The docker CLI's own environment: HOME, a fixed PATH, awl's empty config and the pinned
/// endpoint; nothing of the user's other variables (a loader variable, a proxy) and nothing of the
/// command's. `user_ctx`: to find the endpoint, the user's config and the variables that choose it.
fn clientEnv(buf: []?[*:0]const u8, user_ctx: bool) [*:null]const ?[*:0]const u8 {
    var n: usize = 0;
    const user = [_][]const u8{ "DOCKER_CONFIG", "DOCKER_HOST", "DOCKER_CONTEXT", "DOCKER_CERT_PATH", "DOCKER_TLS_VERIFY" };
    for (sys.envp) |e| {
        if (n + 4 >= buf.len) break;
        const s = std.mem.span(e);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        var take = std.mem.eql(u8, s[0..eq], "HOME");
        if (user_ctx) for (user) |k| {
            take = take or std.mem.eql(u8, s[0..eq], k);
        };
        if (take) {
            buf[n] = e;
            n += 1;
        }
    }
    buf[n] = "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
    n += 1;
    if (!user_ctx and endpoint.len > 0) {
        buf[n] = @ptrCast(&endpoint_b);
        n += 1;
    }
    if (!user_ctx and priv.len > 0) {
        buf[n] = @ptrCast(&config_env);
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
        _ = linux.setsid(); // Ctrl-C is awl's: a docker call it interrupts would read as Docker failing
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
    var spill: [512]u8 = undefined;
    while (waited_ms < 30_000) {
        var pf = [1]linux.pollfd{.{ .fd = p[0], .events = linux.POLL.IN, .revents = 0 }};
        if ((sys.check(sys.poll(&pf, 1, 100)) catch 0) == 0) {
            waited_ms += 100;
            continue;
        }
        const r = sys.read(p[0], if (n < out.len) out[n..] else &spill) catch break; // past out: read on, so it can end
        if (r == 0) break;
        if (n < out.len) n += r;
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
        sys.on_quit = null;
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
pub fn newName(buf: []u8) error{NoRandom}![]const u8 {
    var r: [4]u8 = undefined;
    try sys.random(&r);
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
    v: [4096]Mnt = undefined,
    n: usize = 0,
    overflow: bool = false,

    pub fn find(self: *Mounts, dst: []const u8) ?*Mnt {
        for (self.v[0..self.n]) |*m| if (std.mem.eql(u8, m.dst, dst)) return m;
        return null;
    }
    /// The last one for a path wins, as bubblewrap mounts each on top of the one before; and it
    /// hides what was mounted under its path before it (a folder hidden after its files were
    /// pinned read-only is empty), where Docker would mount those deeper paths on top of it.
    fn put(self: *Mounts, m: Mnt) void {
        var w: usize = 0;
        for (self.v[0..self.n]) |x| if (!under(x.dst, m.dst)) {
            self.v[w] = x;
            w += 1;
        };
        self.n = w;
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

/// A tmpfs as `--tmpfs PATH:OPTIONS`, which (unlike --mount) takes the user as its owner: a folder
/// awl empties (a socket folder like /tmp/tmux-UID) stays the user's, as with bubblewrap, and
/// programs run from it (exec), as they do from bubblewrap's. null: the path cannot be written
/// there (a ':' or ','); mountArg then, whose tmpfs is root's.
fn tmpfsArg(buf: []u8, m: Mnt) ?[]const u8 {
    if (!m.tmpfs or std.mem.indexOfAny(u8, m.dst, ":,") != null) return null;
    var w: std.Io.Writer = .fixed(buf);
    w.print("{s}:{s}exec,mode={s}", .{ m.dst, if (m.ro) "ro," else "", if (m.mode.len > 0) m.mode else "0755" }) catch return null;
    // the private /tmp (1777) stays root's, as /tmp is everywhere
    if (!std.mem.eql(u8, m.mode, "1777")) w.print(",uid={d},gid={d}", .{ linux.getuid(), linux.getgid() }) catch return null;
    if (m.size_mb > 0) w.print(",size={d}m", .{m.size_mb}) catch return null;
    return w.buffered();
}

/// One --mount value, each field CSV-quoted when it holds a comma or a quote (Docker reads the
/// value as one CSV record). A path with a line break is refused before (runArgv): Docker's CSV
/// reader turns CR LF into LF, even quoted, which would mount on another path.
fn mountArg(buf: []u8, m: Mnt) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    field(&w, "type=", if (m.tmpfs) "tmpfs" else "bind") catch return null;
    if (!m.tmpfs) field(&w, ",source=", m.src) catch return null;
    field(&w, ",target=", m.dst) catch return null;
    if (m.ro) w.writeAll(",readonly") catch return null;
    if (m.tmpfs) {
        w.writeAll(",tmpfs-mode=") catch return null;
        w.writeAll(if (m.mode.len > 0) m.mode else "0755") catch return null;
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
/// null: done (a.overflow: too long); else why it cannot start.
pub fn runArgv(a: *sandbox.Args, mounts: *const Mounts, name: []const u8, with_net: bool, workdir: []const u8) ?[]const u8 {
    for (mounts.v[0..mounts.n]) |m| if (std.mem.indexOfAny(u8, m.dst, "\r\n") != null or std.mem.indexOfAny(u8, m.src, "\r\n") != null)
        return "the sandbox did not start: a path it would show or hide has a line break in its name (Docker cannot mount it); rename it";
    if (self_copy.len == 0 or !sys.exists(self_copy)) return "the sandbox did not start: awl's copy of itself for Docker (in .awl-docker in its state folder) is gone; restart awl";
    var nb: [64]u8 = undefined;
    a.addAll(&.{ cli, "run", "-i", "--rm", "--pull=never", "--log-driver=none", "--name", a.zs.z(name) });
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
        if (tmpfsArg(&mb, m)) |v| {
            a.addAll(&.{ "--tmpfs", a.zs.z(v) });
            continue;
        }
        const v = mountArg(&mb, m) orelse {
            a.overflow = true;
            continue;
        };
        a.addAll(&.{ "--mount", a.zs.z(v) });
    }
    a.addAll(&.{ "--mount", a.zs.z(mountArg(&mb, .{ .tmpfs = false, .src = self_copy, .dst = self_at, .ro = true }) orelse "") });
    a.addAll(&.{ "--entrypoint", self_at, a.zs.z(image_id), "sandbox-hold" });
    return null;
}

/// The container's environment variables that the docker CLI gets in its own (without -e NAME
/// in argv): a memfd it reads at /proc/self/fd/N. Variables an env file cannot hold (a line
/// break, bytes that are not UTF-8, a line over 60 KB: Docker refuses the whole file) are left out.
fn envFile(env: [*:null]const ?[*:0]const u8) i32 {
    const rc = linux.memfd_create("awl-env", 0); // no CLOEXEC: the docker CLI opens it
    if (linux.errno(rc) != .SUCCESS) return -1;
    const fd: i32 = @intCast(rc);
    var i: usize = 0;
    while (env[i]) |e| : (i += 1) {
        const s = std.mem.span(e);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        if (eq == 0 or s.len > 60_000 or std.mem.indexOfAny(u8, s, "\r\n") != null or s[0] == '#' or std.mem.indexOfAny(u8, s[0..eq], " \t") != null or !std.unicode.utf8ValidateSlice(s)) continue;
        sys.writeAll(fd, s) catch return -1;
        sys.writeAll(fd, "\n") catch return -1;
    }
    _ = linux.lseek(fd, 0, linux.SEEK.SET);
    return fd;
}

/// In a forked child (sandbox.execIn): run argv in the container `name` and wait for it. The exec's
/// stdin is a pipe only this process holds (the lifeline): when it closes (this process or awl
/// gone) the command's group is killed. A command with input (not /dev/null) gets it through that
/// pipe in frames (a 4-byte length, then the bytes; 0 ends it), copied by a child of this process
/// that dies with it. `pid_fd`: the command's pid in the container goes there. `keep`: a
/// descriptor this process must hold until it ends (execOnce's own container's stdin). Never returns.
pub fn execClient(argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8, cwd: [*:0]const u8, pid_fd: i32, name: []const u8, keep: i32) noreturn {
    const efd = envFile(env);
    if (efd < 0) fail("could not pass the environment to the sandbox");
    var st: linux.Statx = undefined;
    const devnull_in = linux.errno(linux.statx(0, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) == .SUCCESS and linux.S.ISCHR(st.mode) and st.rdev_major == 1 and st.rdev_minor == 3;
    const framed = !devnull_in;
    var life: [2]i32 = .{ -1, -1 };
    if (linux.errno(linux.pipe2(&life, .{})) != .SUCCESS) fail("pipe failed");
    var outp: [2]i32 = .{ -1, -1 };
    if (pid_fd >= 0 and linux.errno(linux.pipe2(&outp, .{})) != .SUCCESS) fail("pipe failed");

    var a: sandbox.Args = .{};
    var nb: [32]u8 = undefined;
    a.addAll(&.{ cli, "exec", "-i", "--env-file", a.zs.z(std.fmt.bufPrint(&nb, "/proc/self/fd/{d}", .{efd}) catch unreachable), "--workdir", cwd, a.zs.z(name), self_at, "sandbox-exec" });
    a.add(if (framed and pid_fd >= 0) "lfp" else if (framed) "lf" else if (pid_fd >= 0) "lp" else "l");
    a.add("--");
    var i: usize = 0;
    while (argv[i]) |x| : (i += 1) a.add(x);
    if (a.overflow) fail("the command is too long for the sandbox");
    a.v[a.n] = null;

    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) fail("fork failed");
    if (pid_rc == 0) {
        _ = linux.dup2(life[0], 0);
        if (outp[1] >= 0) _ = linux.dup2(outp[1], 1);
        for ([_]i32{ life[0], life[1], outp[0], outp[1], pid_fd, keep }) |f| if (f > 2) sys.close(f);
        var cenv: [64]?[*:0]const u8 = undefined;
        _ = linux.execve(cli, &a.v, clientEnv(&cenv, false));
        linux.exit_group(127);
    }
    // The waiter: holds the lifeline (life[1]) and `keep`, and nothing else of awl's (the session's
    // lock would keep a resume refused).
    const keepers = [_]i32{ 1, life[1], outp[0], pid_fd, keep, if (framed) 0 else -1 };
    var f: i32 = 0;
    while (f < 1024) : (f += 1) {
        if (std.mem.indexOfScalar(i32, &keepers, f) != null and f >= 0) continue;
        _ = linux.close(f);
    }
    _ = linux.close_range(1024, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false });
    if (framed) {
        const me = linux.getpid();
        const c = linux.fork();
        if (c == 0) {
            _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
            if (linux.getppid() != me) linux.exit_group(0);
            for ([_]i32{ outp[0], pid_fd, keep }) |x| if (x > 2) sys.close(x);
            blockPipe();
            var b: [65536]u8 = undefined;
            while (true) {
                const n = sys.read(0, b[4..]) catch 0;
                std.mem.writeInt(u32, b[0..4], @intCast(n), .little);
                sys.writeAll(life[1], b[0 .. 4 + n]) catch linux.exit_group(0);
                if (n == 0) break;
            }
            sys.close(0);
            // the lifeline stays open until the waiter is gone (SET_PDEATHSIG)
            while (true) {
                const ts: linux.timespec = .{ .sec = 3600, .nsec = 0 };
                sys.nap(&ts);
            }
        }
        if (linux.errno(c) != .SUCCESS) fail("fork failed");
        sys.close(life[1]);
        sys.close(0);
    }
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

fn letKernelReapOrphans() bool {
    const ignore: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
    return linux.errno(linux.sigaction(.CHLD, &ignore, null)) == .SUCCESS;
}

pub fn holdMain() u8 {
    _ = linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
    if (!letKernelReapOrphans()) return 126;
    if (!sandbox.restrict()) return 126;
    sys.writeAll(1, "ready\n") catch return 1;
    var b: [256]u8 = undefined;
    while (true) {
        const r = sys.read(0, &b) catch |e| if (e == error.Interrupted) continue else return 0;
        if (r == 0) return 0;
    }
}

fn takesTextNow(fd: i32) bool {
    var pf = [1]linux.pollfd{.{ .fd = fd, .events = linux.POLL.OUT, .revents = 0 }};
    return (sys.check(sys.poll(&pf, 1, 0)) catch 0) > 0 and pf[0].revents & linux.POLL.OUT != 0;
}

const most_unread_input = 256 << 20;
fn forward(out_fd: i32, cut_fd: i32) noreturn {
    var out = out_fd;
    _ = linux.fcntl(out, linux.F.SETFL, @as(u32, @bitCast(linux.O{ .ACCMODE = .WRONLY, .NONBLOCK = true })));
    const q_rc = linux.mmap(null, most_unread_input, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
    if (linux.errno(q_rc) != .SUCCESS) linux.exit_group(0);
    const q: [*]u8 = @ptrFromInt(q_rc);
    var head: usize = 0;
    var tail: usize = 0;
    var hdr: [4]u8 = undefined;
    var got: usize = 0; // bytes of the current frame's header
    var left: usize = 0; // bytes of the current frame's data still to come
    var ended = false; // the 0 frame came (or a bad one): no more input
    var b: [65536]u8 = undefined;
    while (true) {
        if (out >= 0 and ended and head == tail) {
            sys.close(out);
            out = -1;
        }
        var pf = [_]linux.pollfd{ .{ .fd = 0, .events = linux.POLL.IN, .revents = 0 }, .{ .fd = if (out >= 0 and head < tail) out else -1, .events = linux.POLL.OUT, .revents = 0 } };
        if (linux.errno(sys.poll(&pf, 2, -1)) != .SUCCESS) continue;
        if (pf[1].revents != 0) {
            const at = head % most_unread_input;
            const rc = linux.write(out, q + at, @min(tail - head, most_unread_input - at));
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    head += rc;
                    if (head == tail) head, tail = .{ 0, 0 };
                },
                .AGAIN, .INTR => {},
                else => { // the command closed its input: what is left goes nowhere
                    sys.close(out);
                    out = -1;
                    head, tail = .{ 0, 0 };
                },
            }
        }
        if (pf[0].revents == 0) continue;
        const r = sys.read(0, &b) catch 0;
        if (r == 0) linux.exit_group(0); // the lifeline closed: awl is gone
        var d = b[0..r];
        while (d.len > 0 and !ended) {
            if (got < 4) {
                const k = @min(4 - got, d.len);
                @memcpy(hdr[got..][0..k], d[0..k]);
                got += k;
                d = d[k..];
                if (got < 4) break;
                left = std.mem.readInt(u32, &hdr, .little);
                if (left == 0 or left > 65536) ended = true;
                continue;
            }
            const k = @min(left, d.len);
            if (out >= 0) {
                if (tail + k - head > most_unread_input) {
                    if (takesTextNow(2)) sys.writeAll(2, "awl: the command left more than 256 MB of its input unread, which is all that awl keeps for it in the container: it was ended, without the rest\n") catch linux.exit_group(0);
                    sys.writeAll(cut_fd, "x") catch linux.exit_group(0);
                    ended = true;
                    head, tail = .{ 0, 0 };
                    out = -1;
                    break;
                }
                const at = tail % most_unread_input;
                const before_the_end = @min(k, most_unread_input - at);
                @memcpy(q[at..][0..before_the_end], d[0..before_the_end]);
                @memcpy(q[0 .. k - before_the_end], d[before_the_end..k]);
                tail += k;
            }
            left -= k;
            d = d[k..];
            if (left == 0) got = 0;
        }
    }
}

/// `awl sandbox-exec FLAGS -- argv...`: the seccomp filter and no_new_privs of the bubblewrap
/// sandbox's commands, then argv as a child in its own process group. FLAGS: `p` print its pid
/// (the first line of stdout, before it runs), `l` stdin is the lifeline: the command gets
/// /dev/null and the group is killed when stdin closes, `f` with `l`: the command's input comes
/// first on stdin, in frames (execClient). Exits with the command's status.
pub fn execMain(args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) u8 {
    if (args.len < 3 or !std.mem.eql(u8, std.mem.span(args[1]), "--")) {
        sys.writeAll(2, "usage: awl sandbox-exec FLAGS -- COMMAND...\n") catch {};
        return 2;
    }
    const flags = std.mem.span(args[0]);
    const life = std.mem.indexOfScalar(u8, flags, 'l') != null;
    const framed = life and std.mem.indexOfScalar(u8, flags, 'f') != null;
    const show = std.mem.indexOfScalar(u8, flags, 'p') != null;
    _ = linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0); // a command may not ptrace its runner
    if (!sandbox.restrict()) return 126;
    var sync: [2]i32 = .{ -1, -1 };
    if (show and linux.errno(linux.pipe2(&sync, .{ .CLOEXEC = true })) != .SUCCESS) return 126;
    // framed: a child takes the input out of the frames into a pipe (the command's stdin); it
    // ends when stdin closes, and that is the lifeline (`watch`)
    var data: [2]i32 = .{ -1, -1 };
    var done: [2]i32 = .{ -1, -1 };
    var watch: i32 = 0;
    if (framed) {
        if (linux.errno(linux.pipe2(&data, .{ .CLOEXEC = true })) != .SUCCESS or linux.errno(linux.pipe2(&done, .{ .CLOEXEC = true })) != .SUCCESS) return 126;
        const me = linux.getpid();
        const fw = linux.fork();
        if (linux.errno(fw) != .SUCCESS) return 126;
        if (fw == 0) {
            _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
            if (linux.getppid() != me) linux.exit_group(0);
            sys.close(data[0]);
            sys.close(done[0]);
            blockPipe(); // a command that stops reading its input is no reason to end
            forward(data[1], done[1]);
        }
        sys.close(data[1]);
        sys.close(done[1]);
        watch = done[0];
    }
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return 126;
    if (pid_rc == 0) {
        _ = linux.setpgid(0, 0);
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
        if (framed) {
            _ = linux.dup2(data[0], 0);
        } else if (life) {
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
    if (data[0] >= 0) sys.close(data[0]);
    if (show) {
        sys.close(sync[0]);
        var nb: [16]u8 = undefined;
        sys.writeAll(1, std.fmt.bufPrint(&nb, "{d}\n", .{child}) catch "0\n") catch {};
        sys.writeAll(sync[1], "x") catch {};
        sys.close(sync[1]);
    }
    var cut = false;
    if (life) {
        const pfd_rc = linux.pidfd_open(child, 0);
        const pfd: i32 = if (linux.errno(pfd_rc) == .SUCCESS) @intCast(pfd_rc) else -1;
        var open = true;
        while (true) {
            var pf = [2]linux.pollfd{
                .{ .fd = if (open) watch else -1, .events = linux.POLL.IN, .revents = 0 },
                .{ .fd = pfd, .events = linux.POLL.IN, .revents = 0 },
            };
            _ = sys.poll(&pf, 2, if (pfd < 0) 200 else -1);
            if (pf[1].revents != 0) break;
            if (pfd < 0) {
                var st: u32 = 0;
                const rc = linux.wait4(child, &st, 1, null); // WNOHANG
                if (linux.errno(rc) == .SUCCESS and rc == @as(usize, @intCast(child))) return if (cut) 126 else code(st);
            }
            if (open and pf[0].revents != 0) {
                var b: [64]u8 = undefined;
                const r = sys.read(watch, &b) catch 0;
                cut = framed and r > 0;
                if (r == 0 or cut) { // awl's waiter is gone: so is the command, with what it started
                    // TERM first, as awl gives its jobs when it exits, then KILL
                    _ = linux.kill(-child, .TERM);
                    _ = linux.kill(child, .TERM);
                    if (pfd >= 0) {
                        var pw = [1]linux.pollfd{.{ .fd = pfd, .events = linux.POLL.IN, .revents = 0 }};
                        _ = sys.poll(&pw, 1, 500);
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
    return if (cut) 126 else code(st);
}

fn readFull(fd: i32, buf: []u8) bool {
    var n: usize = 0;
    while (n < buf.len) {
        const r = sys.read(fd, buf[n..]) catch return false;
        if (r == 0) return false;
        n += r;
    }
    return true;
}

fn blockPipe() void {
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .PIPE);
    _ = linux.sigprocmask(linux.SIG.BLOCK, &set, null);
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
    try t.expectEqualStrings("/tmp:exec,mode=1777,size=64m", tmpfsArg(&b, m.find("/tmp").?.*).?);
    // a folder emptied by awl is the user's (tmux's socket folder must be), unless its path cannot be said there
    var ub: [64]u8 = undefined;
    try t.expectEqualStrings(try std.fmt.bufPrint(&ub, "/tmp/tmux-1:exec,mode=0700,uid={d},gid={d}", .{ linux.getuid(), linux.getgid() }), tmpfsArg(&b, .{ .tmpfs = true, .dst = "/tmp/tmux-1", .mode = "0700" }).?);
    try t.expect(tmpfsArg(&b, .{ .tmpfs = true, .dst = "/a:b" }) == null and tmpfsArg(&b, .{ .tmpfs = true, .dst = "/a,b" }) == null);
}

test "docker: a folder hidden after its files were pinned is empty, as with bubblewrap" {
    const t = std.testing;
    config = .{};
    var src = [_:null]?[*:0]const u8{
        "/usr/bin/bwrap", "--bind",        "/p",        "/p",           "--ro-bind",    "/p/.git/config", "/p/.git/config", "--ro-bind",
        "/p/.git/hooks",  "/p/.git/hooks", "--ro-bind", "/p/AGENTS.md", "/p/AGENTS.md", "--perms",        "0000",           "--tmpfs",
        "/p/.git",        "--",
    };
    var m: Mounts = .{};
    translate(&src, &m, "");
    try t.expectEqual(@as(usize, 3), m.n);
    try t.expect(m.find("/p/.git").?.tmpfs and m.find("/p/.git/config") == null and m.find("/p/.git/hooks") == null);
    try t.expect(m.find("/p/AGENTS.md") != null);
}

test "docker: no container name without random bytes" {
    const f = struct {
        fn f() bool {
            var b: [48]u8 = undefined;
            return if (newName(&b)) |_| false else |e| e == error.NoRandom;
        }
    }.f;
    try std.testing.expect(try @import("sandbox.zig").withoutRandom(f));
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
        .{ .env = &.{"AWL_SANDBOX_CPUS=42949673"}, .ok = false },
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

test "docker: an image of another architecture is refused, naming both" {
    const t = std.testing;
    var b: [1024]u8 = undefined;
    const cases = [_]struct { image: []const u8, host: []const u8, emulate: bool = false, ok: bool }{
        .{ .image = "amd64", .host = "x86_64", .ok = true },
        .{ .image = "arm64", .host = "aarch64", .ok = true },
        .{ .image = "arm64", .host = "x86_64", .ok = false },
        .{ .image = "amd64", .host = "aarch64", .ok = false },
        .{ .image = "386", .host = "x86_64", .ok = true }, // the processor runs it itself
        .{ .image = "386", .host = "aarch64", .ok = false },
        .{ .image = "arm64", .host = "x86_64", .emulate = true, .ok = true },
        // a name awl does not know is compared as it is
        .{ .image = "riscv64", .host = "x86_64", .ok = false },
        .{ .image = "riscv64", .host = "riscv64", .ok = true },
        // no architecture recorded: nothing says it is the wrong one
        .{ .image = "", .host = "x86_64", .ok = true },
        .{ .image = "unknown", .host = "x86_64", .ok = true },
        .{ .image = "arm64", .host = "", .ok = true },
    };
    for (cases) |c| try t.expectEqual(c.ok, archRefusal(&b, "img:1", c.image, c.host, c.emulate) == null);
    try t.expectEqualStrings("the sandbox did not start: the image img:1 is for arm64 and this machine is amd64, so its programs would run under slow emulation or not at all (`docker pull --platform linux/amd64 img:1`, or set AWL_SANDBOX_IMAGE; AWL_DOCKER_PLATFORM_OK=1 runs it anyway)", archRefusal(&b, "img:1", "arm64", "x86_64", false).?);
    // the longest image name AWL_SANDBOX_IMAGE takes still gets the whole message
    try t.expect(std.mem.endsWith(u8, archRefusal(&b, "a" ** 300, "arm64", "x86_64", false).?, "runs it anyway)"));
}

test "docker: prepare refuses the other architecture's image that `docker image inspect` names" {
    const t = std.testing;
    // a docker that answers as an engine with one riscv64 image; in memory, where no command could write it
    const rc = linux.memfd_create("awl-test-docker", 0);
    try t.expect(linux.errno(rc) == .SUCCESS);
    const fd: i32 = @intCast(rc);
    defer sys.close(fd);
    try sys.writeAll(fd, "#!/bin/sh\ncase $1 in\ninfo) echo 'linux true true true 28.0.0 name=seccomp,profile=builtin' ;;\nimage) echo 'linux sha256:" ++ "a" ** 64 ++ " riscv64' ;;\n*) exit 1 ;;\nesac\n");
    var cb: [32]u8 = undefined;
    var sb: [64]u8 = undefined;
    const saved = .{ cli, sys.envp, sandbox.enforce, config, prepared };
    defer {
        cli = saved[0];
        sys.envp = saved[1];
        sandbox.enforce = saved[2];
        config = saved[3];
        prepared = saved[4];
    }
    cli = try std.fmt.bufPrintZ(&cb, "/proc/self/fd/{d}", .{fd});
    sandbox.enforce = true;
    config = .{ .image = "img:1" };
    prepared = false;
    const state = try std.fmt.bufPrint(&sb, "/tmp/awl-test-docker-{d}", .{linux.getpid()});
    defer std.Io.Dir.cwd().deleteTree(t.io, state) catch {}; // it holds a copy of this program
    sys.envp = &.{"DOCKER_HOST=unix:///nowhere.sock"};
    const why = prepare(state) orelse return error.NotRefused;
    if (std.mem.indexOf(u8, why, "the image img:1 is for riscv64 and this machine is ") == null) try t.expectEqualStrings("the image img:1 is for riscv64", why);
    try t.expect(!prepared);
    sys.envp = &.{ "DOCKER_HOST=unix:///nowhere.sock", "AWL_DOCKER_PLATFORM_OK=1" };
    try t.expectEqual(@as(?[]const u8, null), prepare(state));
    try t.expect(prepared);
    try t.expectEqualStrings("riscv64", image_arch);
}
