//! Sandbox for the commands the model runs (bash and background jobs).
//! One bubblewrap sandbox per session (the holder); every command joins its namespaces, so
//! commands share localhost and see each other's processes but nothing of the host's.
//! Inside: the filesystem read-only except the project (git root or cwd), /tmp, build caches
//! and AWL_SANDBOX_WRITE; secrets, /run/user and sockets under /tmp and /run hidden; the project's
//! AGENTS.md and .agents read-only, and every file of its git folder that says where git finds
//! config and hooks (see gitdir); no network (AWL_SANDBOX_NET=on keeps it); no nested user namespaces; an environment built from an allowlist.
//! read/write/edit follow the same rules in-process, after resolving symlinks.
//! AWL_SANDBOX=off turns it all off. Without /usr/bin/bwrap the model's commands are refused.
//! The user's own !cmd is never sandboxed.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const session = @import("session.zig");

const bwrap = "/usr/bin/bwrap";
pub var on = false; // commands run in the sandbox
pub var missing = false; // wanted but no bwrap: the model's commands are refused
pub var enforce = false; // path rules apply (everything but AWL_SANDBOX=off)
pub var net = false; // AWL_SANDBOX_NET=on: the session sandbox keeps the host network
var ro_root = false; // a one-command sandbox with the project read-only (execOnce)
pub var no_net = false; // AWL_NETWORK=off: commands never get the network, not even with approval
var root_b: [4096]u8 = undefined;
pub var root: []const u8 = "";
var home_b: [4096]u8 = undefined;
var home: []const u8 = ""; // $HOME as the kernel sees it (see setup), or ""
var extra_b: [2048]u8 = undefined;
var extra: []const u8 = ""; // AWL_SANDBOX_WRITE, ':'-separated
var sessions_b: [400]u8 = undefined;
var sessions: []const u8 = ""; // awl's session files: hidden, except this run's view (session.view_path)
/// AWL_SANDBOX_SOCKETS: ':'-separated socket paths under /tmp that the scan leaves reachable
/// (an embedder's own helper socket). Read straight from the environment, so nothing is copied.
var keep_sockets: []const u8 = "";

/// Paths hidden from the model (empty tmpfs in the sandbox; read refuses them).
const secrets = [_][]const u8{ "/.ssh", "/.gnupg", "/.aws", "/.config/gh", "/.config/gcloud", "/.gemini", "/.local/state/omarchy", "/.password-store", "/.local/share/keyrings", "/.docker", "/.kube" };
const caches = [_][]const u8{ "/.cache", "/.npm", "/.cargo/registry", "/go/pkg" };
/// Project paths that shape what runs outside the sandbox or what the next session is told:
/// read-only to commands; write/edit need the user's approval every time.
/// "/.git/..." is in `gitdir`, wherever that is.
/// /HEAD: with .git/HEAD removed, git takes a project folder that has one for a bare repository
/// and reads the config next to it.
pub const guarded = [_][]const u8{ "/.git", "/.git/config", "/.git/config.worktree", "/.git/hooks", "/.git/commondir", "/HEAD", "/AGENTS.md", "/GEMINI.md", "/.agents" };
/// Guarded paths that did not exist when awl started. Nothing can be mounted over a path that
/// is not there (a placeholder would leave empty files in the project), so a command can
/// create one: sweepGuarded moves it aside after every tool call.
var absent = [_]bool{false} ** guarded.len;
/// Guarded paths that are symbolic links: what each says ("" when it is not a link). A mount
/// lands on what a link points at, never on the link, so a command can replace the link:
/// sweepGuarded puts it back.
var links: [guarded.len][]const u8 = @splat("");
var links_b: [2048]u8 = undefined;

/// The git folder that commands may write and the host's git trusts. The rule: a file in it that
/// names a config, hooks or another git folder is read-only to commands, and no folder on the
/// way to such a file can be renamed. That is config, hooks and commondir here, and commondir
/// and config.worktree of every linked worktree outside the writable places (options).
/// It is the project's .git; the folder a .git link points at, when commands may write there;
/// for a linked worktree the main repository's, which git needs to commit (linkedGit). "" for
/// no repository, and for one that commands cannot write anyway.
var gitdir_b: [4096]u8 = undefined;
var gitdir: []const u8 = "";

/// WSL only: the places that lead out to Windows. Each is an empty tmpfs in the sandbox and
/// refused by read: /run/WSL (the interop sockets: a command that points WSL_INTEROP at one
/// runs cmd.exe, outside the sandbox and with the network), /mnt/wslg (WSLg's X11, Wayland and
/// PulseAudio sockets, and a second view of the whole distro that the masks over $HOME do not
/// reach) and every Windows drive (drvfs: C:\Users\<you>\.ssh, browser profiles). The project,
/// the caches and AWL_SANDBOX_WRITE are bound after them, so one that lives on a drive stays.
var wsl: [16][]const u8 = undefined;
var wsl_n: usize = 0;
var wsl_b: [1024]u8 = undefined;

fn wslAdd(used: *usize, p: []const u8) void {
    for (wsl[0..wsl_n]) |m| if (std.mem.eql(u8, m, p)) return; // bwrap fails on the same path twice
    if (wsl_n == wsl.len or used.* + p.len > wsl_b.len) return;
    @memcpy(wsl_b[used.*..][0..p.len], p);
    wsl[wsl_n] = wsl_b[used.*..][0..p.len];
    wsl_n += 1;
    used.* += p.len;
}

fn findWsl() void {
    wsl_n = 0;
    var used: usize = 0;
    var ob: [128]u8 = undefined;
    const rel = sys.readFile("/proc/sys/kernel/osrelease", &ob) catch "";
    if (!sys.exists("/run/WSL") and !sys.exists("/mnt/wslg") and std.mem.indexOf(u8, rel, "icrosoft") == null) return;
    for ([_][]const u8{ "/run/WSL", "/mnt/wslg" }) |p| if (sys.exists(p)) wslAdd(&used, p);
    const S = struct {
        var mounts: [32768]u8 = undefined; // touched on WSL only
    };
    var lines = std.mem.splitScalar(u8, sys.readFile("/proc/mounts", &S.mounts) catch "", '\n');
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, ' ');
        const dev = f.next() orelse continue;
        const mp = f.next() orelse continue;
        const fstype = f.next() orelse continue;
        const opts = f.next() orelse continue;
        // WSL1: type drvfs. WSL2: 9p (or virtiofs) with aname=drvfs; other 9p mounts are WSL's own
        // (/usr/lib/wsl/drivers) and stay. A mount point with an escaped character is skipped.
        const drive = std.mem.eql(u8, fstype, "drvfs") or std.mem.eql(u8, dev, "drvfs") or std.mem.indexOf(u8, opts, "aname=drvfs") != null;
        if (drive and mp.len > 1 and std.mem.indexOfScalar(u8, mp, '\\') == null) wslAdd(&used, mp);
    }
}

/// Bound again after the masks: the project, the build caches, AWL_SANDBOX_WRITE.
fn rebound(p: []const u8) bool {
    if (under(p, root)) return true;
    var pb: [1024]u8 = undefined;
    if (home.len > 0) for (caches) |c| if (under(p, inHome(&pb, c) orelse continue)) return true;
    var it = std.mem.splitScalar(u8, extra, ':');
    while (it.next()) |e| if (e.len > 0 and under(p, e)) return true;
    return false;
}

fn wslMasked(p: []const u8) bool {
    for (wsl[0..wsl_n]) |m| if (under(p, m)) return !rebound(p);
    return false;
}

pub fn setup(project_root: []const u8) void {
    // $HOME is compared with resolved paths and handed to bwrap, so it is resolved too: a home
    // that is a symlink (/home -> /var/home) or ends in "/" would otherwise hide nothing from read.
    const h = sys.getenv("HOME") orelse "";
    home = if (h.len > 0 and h[0] == '/') resolve(h, &home_b) else "";
    enforce = !std.mem.eql(u8, sys.getenv("AWL_SANDBOX") orelse "on", "off");
    on = enforce and sys.exists(bwrap);
    missing = enforce and !on;
    no_net = std.mem.eql(u8, sys.getenv("AWL_NETWORK") orelse "", "off");
    net = !no_net and std.mem.eql(u8, sys.getenv("AWL_SANDBOX_NET") orelse "off", "on");
    const n = @min(project_root.len, root_b.len);
    @memcpy(root_b[0..n], project_root[0..n]);
    root = root_b[0..n];
    sessions = session.dirPath(&sessions_b) orelse "";
    keep_sockets = sys.getenv("AWL_SANDBOX_SOCKETS") orelse "";
    if (sys.getenv("AWL_SANDBOX_WRITE")) |w| {
        const m = @min(w.len, extra_b.len);
        @memcpy(extra_b[0..m], w[0..m]);
        extra = extra_b[0..m];
    }
    var pb: [4200]u8 = undefined;
    const dotgit = std.fmt.bufPrint(&pb, "{s}/.git", .{root}) catch "";
    const kind = kindOf(dotgit);
    gitdir = "";
    if (kind == linux.S.IFREG) gitdir = linkedGit(dotgit) else if (kind != 0) {
        const d = resolve(dotgit, &gitdir_b);
        if (writable(d) and kindOf(d) == linux.S.IFDIR) gitdir = d;
    }
    // A project with no .git yet: a repository the model creates (git init) is its own work,
    // so git's files are only watched where a repository already exists.
    var used: usize = 0;
    for (guarded, &absent, &links) |g, *a, *l| {
        a.* = false;
        l.* = "";
        const p = guardedAt(&pb, g) orelse continue;
        if (!on or (kind == 0 and (std.mem.startsWith(u8, g, "/.git") or std.mem.eql(u8, g, "/HEAD")))) continue;
        a.* = kindOf(p) == 0;
        if (kindOf(p) == linux.S.IFLNK) {
            l.* = readLink(p, links_b[used..]) orelse "";
            used += l.len;
        }
    }
    if (enforce) findWsl();
}

/// A path for a scratch file of awl's own (the Ctrl-G prompt, /diff output) where the model's
/// commands cannot plant a link or swap the file: the session folder, an empty tmpfs inside
/// the sandbox. /tmp, which commands share, only when there is no session folder; callers
/// create the file O_EXCL|O_NOFOLLOW either way.
pub fn scratch(buf: []u8, name: []const u8) ?[:0]const u8 {
    const d = if (sessions.len > 0 and sys.exists(sessions)) sessions else "/tmp";
    return std.fmt.bufPrintZ(buf, "{s}/.awl-{d}-{s}", .{ d, linux.getpid(), name }) catch null;
}

/// Where a guarded path is: "/.git/config" in the git folder, the others in the project.
fn guardedAt(buf: []u8, g: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, g, "/.git/")) return std.fmt.bufPrint(buf, "{s}{s}", .{ root, g }) catch null;
    if (gitdir.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}{s}", .{ gitdir, g["/.git".len..] }) catch null;
}

/// What the link `p` says; null when it is no link or does not fit.
fn readLink(p: []const u8, out: []u8) ?[]const u8 {
    var zb: [4200]u8 = undefined;
    if (out.len == 0 or p.len >= zb.len) return null;
    const rc = linux.readlink(sys.z(&zb, p), out.ptr, out.len);
    return if (linux.errno(rc) == .SUCCESS and rc < out.len) out[0..rc] else null;
}

/// A one-line file of git's that names a path, without `prefix`, made absolute against `base`
/// and resolved. null: not there, or not such a file.
fn gitPointer(file: []const u8, prefix: []const u8, base: []const u8, out: []u8) ?[]const u8 {
    if (kindOf(file) != linux.S.IFREG) return null;
    var fb: [4096]u8 = undefined;
    const s = std.mem.trimEnd(u8, sys.readFile(file, &fb) catch return null, "\r\n");
    if (s.len <= prefix.len or !std.mem.startsWith(u8, s, prefix)) return null;
    var ab: [8300]u8 = undefined;
    return resolve(absolute(s[prefix.len..], base, &ab), out);
}

/// The main repository's git folder for a project that is a linked worktree (`dotgit` is a
/// file), or "". The project says which repository that is, and a project can lie, so the
/// repository has to agree: <main>/worktrees/NAME/gitdir names this .git file.
fn linkedGit(dotgit: []const u8) []const u8 {
    var nb: [4096]u8 = undefined;
    const own = gitPointer(dotgit, "gitdir: ", root, &nb) orelse return "";
    var pb: [4200]u8 = undefined;
    var ob: [4096]u8 = undefined;
    const back = gitPointer(std.fmt.bufPrint(&pb, "{s}/gitdir", .{own}) catch return "", "", own, &ob) orelse return "";
    if (!std.mem.eql(u8, back, dotgit)) return "";
    const main = gitPointer(std.fmt.bufPrint(&pb, "{s}/commondir", .{own}) catch return "", "", own, &gitdir_b) orelse return "";
    const trees = std.fs.path.dirname(own) orelse return "";
    if (!std.mem.eql(u8, trees, std.fmt.bufPrint(&pb, "{s}/worktrees", .{main}) catch return "")) return "";
    for ([_][]const u8{ "HEAD", "objects", "refs", "config" }) |f| if (!sys.exists(std.fmt.bufPrint(&pb, "{s}/{s}", .{ main, f }) catch return "")) return "";
    // worktrees kept inside a bare repository's own folder: opening it would open its other worktrees
    if (under(root, main) or secret(main) or inSessions(main)) return "";
    if (writable(own) and !writable(main)) return ""; // a command could have written that gitdir file
    return main;
}

/// Give .git/commondir a harmless value while commands can run: "." is what its absence means.
/// Without it a command creates one, and until the sweep after the call the host's git reads
/// its config and hooks from the folder that names. The shared lock says a running awl relies
/// on the file; the last one to end removes it (a killed awl leaves it for the next).
var held: i32 = -1;

fn holdCommondir() void {
    const i = comptime for (guarded, 0..) |g, k| {
        if (std.mem.eql(u8, g, "/.git/commondir")) break k;
    } else unreachable;
    if (held >= 0 or gitdir.len == 0 or ro_root) return;
    var pb: [4200]u8 = undefined;
    var tb: [4300]u8 = undefined;
    const p = sys.z(&pb, guardedAt(pb[0 .. pb.len - 1], "/.git/commondir") orelse return);
    for (0..4) |_| {
        if (kindOf(p) == 0) {
            absent[i] = true;
            // written whole under another name first: git dies on an empty one
            const tmp = sys.z(&tb, std.fmt.bufPrint(tb[0 .. tb.len - 1], "{s}.awl-{d}", .{ p, linux.getpid() }) catch return);
            const fd = sys.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o644) catch return;
            const wrote = if (sys.writeAll(fd, ".\n")) |_| true else |_| false;
            sys.close(fd);
            // link, not rename: never over one that appeared meanwhile (another awl's is as good)
            if (wrote) _ = linux.link(tmp, p);
            _ = linux.unlink(tmp);
        }
        const fd = sys.open(p, .{ .NOFOLLOW = true, .CLOEXEC = true, .NONBLOCK = true }, 0) catch return;
        var b: [4]u8 = undefined;
        const got = sys.read(fd, &b) catch 0;
        var st: linux.Statx = undefined;
        if (std.mem.eql(u8, b[0..got], ".\n") and linux.errno(linux.flock(fd, 1 | 4)) == .SUCCESS and // LOCK_SH | LOCK_NB
            linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .NLINK = true }, &st)) == .SUCCESS)
        {
            if (st.nlink > 0) {
                held = fd;
                absent[i] = false;
                return;
            }
            sys.close(fd); // another awl ended and removed it just now
            continue;
        }
        sys.close(fd); // the repository's own, or a command's: not ours to remove
        return;
    }
}

/// awl is ending: the sandbox with everything in it, then the file holdCommondir left.
pub fn finish() void {
    stop();
    if (held < 0) return;
    var pb: [4200]u8 = undefined;
    if (linux.errno(linux.flock(held, 2 | 4)) == .SUCCESS) { // LOCK_EX | LOCK_NB: no other awl has it
        if (guardedAt(pb[0 .. pb.len - 1], "/.git/commondir")) |p| _ = linux.unlink(sys.z(&pb, p));
    }
    sys.close(held);
    held = -1;
}

/// The user approved a write to `p` (resolved): a guarded path it creates is theirs.
pub fn allowGuarded(p: []const u8) void {
    var pb: [4200]u8 = undefined;
    for (guarded, &absent) |g, *a| if (under(p, guardedAt(&pb, g) orelse continue)) {
        a.* = false;
    };
}

/// A guarded path that was absent at the start and exists now, or a guarded link that says
/// something else now (it is put back), was made by a command (a
/// background one, or one left running by a finished command): rename it to
/// "<path>.awl-refused" (or, when a command put something there first, to that plus random
/// hex it could not have guessed) so git and later sessions do not use it, and nothing is lost
/// if the user made it. `moved` gets the names ("/AGENTS.md") and the count is returned;
/// `stuck` gets the ones that could not be moved.
pub fn sweepGuarded(moved: *[guarded.len][]const u8, stuck: *[guarded.len][]const u8, n_stuck: *usize) usize {
    var n: usize = 0;
    for (guarded, absent, links) |g, a, l| {
        if (!a and l.len == 0) continue;
        var pb: [4200]u8 = undefined;
        var qb: [4300]u8 = undefined;
        const p = sys.z(&pb, guardedAt(pb[0 .. pb.len - 1], g) orelse continue);
        if (l.len > 0) if (readLink(p, &qb)) |now| if (std.mem.eql(u8, now, l)) continue;
        // on the way out: the project's own link again
        var tb: [2049]u8 = undefined;
        defer if (l.len > 0) {
            _ = linux.symlink(sys.z(&tb, l), p);
        };
        if (kindOf(p) == 0) continue; // (no link followed: a dangling one counts too)
        var done = false;
        var k: usize = 0;
        while (k < 4 and !done) : (k += 1) {
            var rnd: [8]u8 = undefined;
            _ = linux.getrandom(&rnd, rnd.len, 0);
            const q = sys.z(&qb, (if (k == 0) std.fmt.bufPrint(qb[0 .. qb.len - 1], "{s}.awl-refused", .{p}) else std.fmt.bufPrint(qb[0 .. qb.len - 1], "{s}.awl-refused-{x}", .{ p, std.mem.readInt(u64, &rnd, .little) })) catch break);
            // RENAME_NOREPLACE: never over an earlier refused copy
            const e = linux.errno(linux.renameat2(linux.AT.FDCWD, p, linux.AT.FDCWD, q, .{ .NOREPLACE = true }));
            // a filesystem without rename flags: plain rename, to a name that is not there
            done = e == .SUCCESS or (e == .INVAL and !sys.exists(q) and linux.errno(linux.renameat(linux.AT.FDCWD, p, linux.AT.FDCWD, q)) == .SUCCESS);
        }
        if (done) {
            moved[n] = g;
            n += 1;
        } else {
            stuck[n_stuck.*] = g;
            n_stuck.* += 1;
        }
    }
    return n;
}

/// One line for the welcome screen and the system prompt.
pub fn describe(buf: []u8) []const u8 {
    if (missing) return "no sandbox: install bubblewrap to let the model run commands (or AWL_SANDBOX=off)";
    if (!on) return "sandbox off";
    const wide = std.mem.eql(u8, root, home) or std.mem.eql(u8, root, "/");
    return std.fmt.bufPrint(buf, "sandbox: writes only to the project{s}, /tmp and caches; network {s}", .{ if (wide) " (which is your whole home folder: start awl inside a project to narrow it)" else "", if (net) "on" else if (no_net) "off (AWL_NETWORK=off: a command with network: true is refused)" else "off (bash network: true asks the user for one command)" }) catch "sandbox on";
}

// ---- the session sandbox ----

var holder: linux.pid_t = 0; // the bwrap process (our child)
var holder_out: i32 = -1; // its info/stderr pipe, kept open while it runs
var pidfd: i32 = -1; // the sandbox's first process; setns on it joins its namespaces at once
// (one namespace file at a time fails: the kernel refuses the mount namespace with EPERM)
const all_ns = linux.CLONE.NEWUSER | linux.CLONE.NEWNS | linux.CLONE.NEWNET | linux.CLONE.NEWPID;
// With AWL_SANDBOX_NET=on the sandbox keeps the host's network namespace, which only root may
// setns into (EPERM otherwise); the command is already in it, so it is left out.
fn joinNs() u32 {
    return if (net) all_ns & ~@as(u32, linux.CLONE.NEWNET) else all_ns;
}

const Args = struct {
    v: [2048:null]?[*:0]const u8 = undefined,
    n: usize = 0,
    overflow: bool = false, // more mounts than fit: the sandbox must not start thinner than asked
    zs: ZStrings = .{},
    fn add(self: *Args, s: [*:0]const u8) void {
        if (self.n < self.v.len - 8 and !self.zs.overflow) {
            self.v[self.n] = s;
            self.n += 1;
        } else self.overflow = true;
    }
    fn addAll(self: *Args, ss: []const [*:0]const u8) void {
        for (ss) |s| self.add(s);
    }
    fn has(self: *const Args, s: []const u8) bool {
        for (self.v[0..self.n]) |x| if (std.mem.eql(u8, std.mem.span(x.?), s)) return true;
        return false;
    }
    fn bindIf(self: *Args, how: [*:0]const u8, p: []const u8) void {
        if (!sys.exists(p)) return;
        const z = self.zs.z(p);
        self.addAll(&.{ how, z, z });
    }
};

/// bwrap's options for the sandbox (everything before "--").
/// (bwrap's --disable-userns would put the command in a nested namespace that cannot be
/// joined; ready() sets the same limit itself.)
fn options(a: *Args, with_net: bool) void {
    a.addAll(&.{ bwrap, "--unshare-user", "--unshare-pid", "--unshare-ipc", "--new-session", "--die-with-parent" });
    if (!with_net) a.add("--unshare-net");
    a.addAll(&.{ "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--bind", "/tmp", "/tmp" });
    maskTmpSockets(a);
    var rb: [64]u8 = undefined;
    const run_user = std.fmt.bufPrint(&rb, "/run/user/{d}", .{linux.getuid()}) catch "/run/user";
    if (sys.exists(run_user)) a.addAll(&.{ "--tmpfs", a.zs.z(run_user) });
    for (wsl[0..wsl_n]) |m| a.addAll(&.{ "--tmpfs", a.zs.z(m) }); // before the binds below
    a.bindIf("--bind", root);
    var pb: [4200]u8 = undefined; // a home or project path of any length: one that did not fit was left unmasked
    if (home.len > 0) for (caches) |c| a.bindIf("--bind", inHome(&pb, c) orelse continue);
    var it = std.mem.splitScalar(u8, extra, ':');
    while (it.next()) |e| if (e.len > 0) a.bindIf("--bind", e);
    if (home.len > 0) for (secrets) |c| {
        const p = inHome(&pb, c) orelse continue;
        if (sys.exists(p)) a.addAll(&.{ "--tmpfs", a.zs.z(p) });
    };
    // Session files hold every tool output of every project: none of them, except this run's view
    // (the session as text, for the model to search), read-only. After the project bind, which
    // may contain them. The view keeps its path for the whole run (rewritten in place).
    if (sessions.len > 0 and sys.exists(sessions)) {
        a.addAll(&.{ "--tmpfs", a.zs.z(sessions) });
        if (session.view_path.len > 0) a.bindIf("--ro-bind", session.view_path);
    }
    // The git folder is a mount point, which nothing can rename or replace: without it a command
    // moves the repository aside and puts one with its own config and hooks in its place, and
    // git runs those outside the sandbox. A .git file (a linked worktree, a submodule) names
    // the repository to use: read-only. What is pinned inside: see gitdir.
    var gb: [4200]u8 = undefined;
    const dotgit = std.fmt.bufPrint(&gb, "{s}/.git", .{root}) catch "";
    if (kindOf(dotgit) == linux.S.IFREG) a.bindIf("--ro-bind", dotgit);
    const rw = if (ro_root) "--ro-bind" else "--bind"; // each is a mount of its own: --remount-ro of the project does not reach it
    if (gitdir.len > 0) {
        pinParents(a, rw, gitdir);
        a.bindIf(rw, gitdir);
        // a linked worktree: the main checkout's submodules are none of its business
        if (kindOf(dotgit) == linux.S.IFREG) a.bindIf("--ro-bind", std.fmt.bufPrint(&pb, "{s}/modules", .{gitdir}) catch "");
        pinWorktrees(a, rw);
    }
    for (guarded[1..]) |g| { // all but .git itself
        var lb: [4096]u8 = undefined;
        const p = guardedAt(&pb, g) orelse continue;
        if (kindOf(p) != linux.S.IFLNK) {
            a.bindIf("--ro-bind", p);
            continue;
        }
        // bubblewrap refuses to mount on a link: the file behind it, unless that is read-only anyway
        const real = resolve(p, &lb);
        if (!writable(real) or under(root, real)) continue;
        pinParents(a, rw, real);
        a.bindIf("--ro-bind", real);
    }
    // The WSL masks read-only, now that the binds have made their folders in them: a project on
    // /mnt/c could otherwise write "../x" into the tmpfs and believe it reached the drive. Not
    // one that is itself the project (the remount would hit the bind on top of it).
    for (wsl[0..wsl_n]) |m| if (!rebound(m)) a.addAll(&.{ "--remount-ro", a.zs.z(m) });
    if (ro_root) a.addAll(&.{ "--remount-ro", root_z() });
}

/// Every folder between the project and `p` a mount point, so none can be renamed with `p` in it.
fn pinParents(a: *Args, how: [*:0]const u8, p: []const u8) void {
    if (!under(p, root)) return;
    var i = root.len + 1;
    while (std.mem.indexOfScalarPos(u8, p, @min(i, p.len), '/')) |s| : (i = s + 1) if (!a.has(p[0..s])) a.bindIf(how, p[0..s]);
}

/// The linked worktrees of `gitdir` whose folder a command cannot write (and the project's own):
/// git run there follows <gitdir>/worktrees/NAME/commondir. In one that a command can write it
/// could as well replace the .git file, so pinning would only stop `git worktree remove`.
fn pinWorktrees(a: *Args, how: [*:0]const u8) void {
    var tb: [4200]u8 = undefined;
    const trees = std.fmt.bufPrint(&tb, "{s}/worktrees", .{gitdir}) catch return;
    var zb: [4200]u8 = undefined;
    const fd = sys.open(sys.z(&zb, trees), .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch return;
    defer sys.close(fd);
    a.bindIf(how, trees);
    var cb: [4200]u8 = undefined;
    var conf: [16384]u8 = undefined;
    const c = sys.readFile(std.fmt.bufPrint(&cb, "{s}/config", .{gitdir}) catch return, &conf) catch "";
    const own_config = c.len == conf.len or std.ascii.indexOfIgnoreCase(c, "worktreeconfig") != null;
    var b: [4096]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(fd, &b, b.len)) catch return;
        if (got == 0) return;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")])), 0);
            off += e.reclen;
            if (name[0] == '.') continue; // git gives no worktree such a name
            var nb: [4600]u8 = undefined;
            const dir = std.fmt.bufPrint(&nb, "{s}/{s}", .{ trees, name }) catch continue;
            if (kindOf(dir) != linux.S.IFDIR) continue;
            var pb: [4700]u8 = undefined;
            var ob: [4096]u8 = undefined;
            if (gitPointer(std.fmt.bufPrint(&pb, "{s}/gitdir", .{dir}) catch continue, "", dir, &ob)) |tree| {
                if (writable(tree) and !(under(tree, root) and std.mem.eql(u8, tree[root.len..], "/.git"))) continue;
            }
            a.bindIf(how, dir);
            a.bindIf("--ro-bind", std.fmt.bufPrint(&pb, "{s}/commondir", .{dir}) catch continue);
            a.bindIf("--ro-bind", std.fmt.bufPrint(&pb, "{s}/gitdir", .{dir}) catch continue); // what the next awl decides by
            if (!own_config) continue;
            // git reads this one only with extensions.worktreeConfig; an empty one says nothing
            const w = std.fmt.bufPrint(&pb, "{s}/config.worktree", .{dir}) catch continue;
            if (sys.open(w, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o644)) |f| sys.close(f) else |_| {}
            a.bindIf("--ro-bind", w);
        }
    }
}

/// What `p` itself is, no link followed: S.IFDIR, S.IFREG, S.IFLNK, ...; 0 when it is not there.
fn kindOf(p: []const u8) u32 {
    var zb: [4200]u8 = undefined;
    if (p.len == 0 or p.len >= zb.len) return 0;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, p), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) != .SUCCESS) return 0;
    return st.mode & linux.S.IFMT;
}

/// Sockets under /tmp (X11, browsers, other agents' daemons) let a command act outside the
/// sandbox. Hide the ones there now (when the session sandbox starts): /tmp/S and /tmp/D/S, not
/// deeper; the X11/ICE folders entirely. AWL_SANDBOX_SOCKETS names ones to leave reachable.
/// Embedders rely on this depth (docs/embedding.md, tests/sandbox.sh).
/// The host's services listen under /run (docker, the system bus, and systemd-resolved, which
/// answers DNS for a command that has no network; tailscaled, cups, avahi): every socket there
/// that this user may connect to, three folders deep. /run/user is hidden whole (options).
fn maskTmpSockets(a: *Args) void {
    for ([_][]const u8{ "/tmp/.X11-unix", "/tmp/.ICE-unix" }) |d| if (sys.exists(d)) a.addAll(&.{ "--tmpfs", a.zs.z(d) });
    scanSockets(a, "/tmp", 1, false);
    scanSockets(a, "/run", 3, true);
    // /var/run is a link to /run nearly everywhere; where it is a folder of its own, that too
    var vb: [4096]u8 = undefined;
    const var_run = resolve("/var/run", &vb);
    if (!under(var_run, "/run")) scanSockets(a, var_run, 3, true);
}

/// `mine`: only sockets this user may connect to (write permission), and not this user's
/// folder in /run/user or a WSL mask (/run/WSL), which are hidden whole. A link to a socket
/// kept elsewhere (/run/docker.sock -> a daemon's own folder) hides that socket, and a folder
/// this user may enter but not list is hidden whole: a socket in it cannot be seen from here.
fn scanSockets(a: *Args, dir: []const u8, depth: u8, mine: bool) void {
    var ub: [64]u8 = undefined;
    const run_user = std.fmt.bufPrint(&ub, "/run/user/{d}", .{linux.getuid()}) catch "";
    var zb: [1024]u8 = undefined;
    const dfd_rc = linux.open(sys.z(&zb, dir), .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dfd_rc) != .SUCCESS) {
        if (mine and linux.errno(dfd_rc) == .ACCES and !keptIn(dir) and linux.errno(linux.access(sys.z(&zb, dir), linux.X_OK)) == .SUCCESS) a.addAll(&.{ "--tmpfs", a.zs.z(dir) });
        return;
    }
    const dfd: i32 = @intCast(dfd_rc);
    defer sys.close(dfd);
    var b: [4096]u8 align(8) = undefined;
    // Every entry: stopping early would leave the sockets after that point reachable.
    while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch return;
        if (got == 0) return;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")])), 0);
            off += e.reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, ".X11-unix") or std.mem.eql(u8, name, ".ICE-unix")) continue;
            // /run/A/B/C/NAME is at most 1028 bytes; a path that does not fit (a /var/run of its
            // own behind a long one) is a refusal, never a socket left reachable
            var pb: [1280]u8 = undefined;
            var p: []const u8 = std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, name }) catch {
                a.overflow = true;
                continue;
            };
            var kind = e.type;
            var lb: [4096]u8 = undefined;
            if (kind == linux.DT.LNK and mine and !kept(p)) {
                var st: linux.Statx = undefined;
                var nb: [256]u8 = undefined;
                const real = resolve(p, &lb);
                // under /run and /tmp the scans find it themselves, by their own rules
                if (linux.errno(linux.statx(dfd, sys.z(&nb, name), 0, .{ .TYPE = true }, &st)) == .SUCCESS and linux.S.ISSOCK(st.mode) and sys.exists(real) and !under(real, "/run") and !under(real, "/tmp")) {
                    p = real;
                    kind = linux.DT.SOCK;
                }
            }
            if (kind == linux.DT.UNKNOWN) { // a filesystem that does not say: ask (no link followed)
                var st: linux.Statx = undefined;
                var nb: [256]u8 = undefined;
                if (linux.errno(linux.statx(dfd, sys.z(&nb, name), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) == .SUCCESS)
                    kind = if (linux.S.ISSOCK(st.mode)) linux.DT.SOCK else if (linux.S.ISDIR(st.mode)) linux.DT.DIR else linux.DT.REG;
            }
            if (kind == linux.DT.SOCK) {
                if (kept(p) or a.has(p)) continue; // (two links to one socket)
                var nb: [256]u8 = undefined;
                if (mine and linux.errno(linux.faccessat(dfd, sys.z(&nb, name), linux.W_OK, 0)) != .SUCCESS) continue;
                a.addAll(&.{ "--ro-bind", "/dev/null", a.zs.z(p) });
            } else if (kind == linux.DT.DIR and depth > 0 and !(mine and (std.mem.eql(u8, p, run_user) or wslMasked(p)))) scanSockets(a, p, depth - 1, mine);
        }
    }
}

/// AWL_SANDBOX_SOCKETS names a socket in `dir` or below it.
fn keptIn(dir: []const u8) bool {
    var it = std.mem.splitScalar(u8, keep_sockets, ':');
    while (it.next()) |k| if (k.len > dir.len and under(k, dir)) return true;
    return false;
}

fn kept(p: []const u8) bool {
    var it = std.mem.splitScalar(u8, keep_sockets, ':');
    while (it.next()) |k| if (std.mem.eql(u8, k, p)) return true;
    return false;
}

/// Start the session sandbox unless it is running. null: ready; else why it failed.
pub fn ready() ?[]const u8 {
    if (holder != 0) {
        var status: u32 = 0;
        const rc = linux.wait4(holder, &status, 1, null); // WNOHANG
        if (linux.errno(rc) == .SUCCESS and rc == 0) return null;
        stop();
    }
    const S = struct {
        var a: Args = .{};
        var err: [512]u8 = undefined;
    };
    S.a = .{};
    const a = &S.a;
    holdCommondir();
    options(a, net);
    // "ready" comes from inside, so every mount is in place before the first command joins.
    a.addAll(&.{ "--info-fd", "100", "--", "/bin/sh", "-c", "echo ready; exec /usr/bin/sleep infinity" });
    if (a.overflow) return "the sandbox did not start: too many paths to hide or pin (sockets under /tmp or /run, linked worktrees?); AWL_SANDBOX_SOCKETS names ones to keep, or clean /tmp";
    a.v[a.n] = null;
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return "pipe failed";
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return "fork failed";
    if (pid_rc == 0) {
        // Its own session: Ctrl-C in the terminal signals the whole foreground group, and a
        // SIGINT landing while bubblewrap sets up killed it and left awl waiting on its pipe.
        _ = linux.setsid();
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        _ = linux.dup2(@intCast(devnull), 0);
        _ = linux.dup2(p[1], 1);
        _ = linux.dup2(p[1], 2);
        _ = linux.dup2(p[1], 100);
        // dup2 onto itself changes nothing: had the pipe landed on 100 (awl started with many
        // descriptors open), it would still be close-on-exec and bubblewrap would lose it.
        _ = linux.fcntl(100, linux.F.SETFD, 0);
        // A Ctrl-C between the fork and setsid above is pending here too: taken off, or it
        // would end bubblewrap the moment signals are unblocked and the command would be told
        // the sandbox cannot start. awl has the same Ctrl-C and cancels the turn.
        sys.drainSignals();
        sys.unblockAll();
        const no_env = [_:null]?[*:0]const u8{};
        _ = linux.execve(bwrap, &a.v, &no_env);
        linux.exit_group(127);
    }
    holder = @intCast(pid_rc);
    sys.close(p[1]);
    holder_out = p[0];
    // bwrap writes {"child-pid": N, ...}, then the holder says "ready"; or bwrap prints an error and exits.
    var b: [1024]u8 = undefined;
    var n: usize = 0;
    // Never an open-ended wait: when bubblewrap's outer process dies during setup its inner
    // one lives on holding this pipe, and no end of file comes. Its death ends the wait, and
    // so does 20 s without "ready".
    var waited_ms: u32 = 0;
    var gone = false;
    while (n < b.len and waited_ms < 20_000) {
        var pf = [1]linux.pollfd{.{ .fd = p[0], .events = linux.POLL.IN, .revents = 0 }};
        if ((sys.check(linux.poll(&pf, 1, if (gone) 0 else 50)) catch 0) == 0) {
            if (gone) break; // dead, and nothing more it wrote is waiting
            waited_ms += 50;
            var st: u32 = 0;
            const rc = linux.wait4(holder, &st, 1, null); // WNOHANG
            if (linux.errno(rc) == .SUCCESS and rc == @as(usize, @intCast(holder))) {
                _ = linux.kill(-holder, .KILL); // what it left behind (its own session, see above)
                holder = 0;
                gone = true;
            }
            continue;
        }
        const r = sys.read(p[0], b[n..]) catch break;
        if (r == 0) break;
        n += r;
        if (std.mem.indexOf(u8, b[0..n], "ready\n") != null) break;
    }
    if (std.mem.indexOf(u8, b[0..n], "ready\n") == null) {
        stop();
        var ob: [128]u8 = undefined;
        const rel = std.mem.trim(u8, sys.readFile("/proc/sys/kernel/osrelease", &ob) catch "", " \n");
        if (std.mem.endsWith(u8, rel, "-Microsoft")) return "the sandbox did not start: this is WSL1, which awl does not support (no user namespaces, and its kernel lacks system calls awl needs). Convert the distro in Windows: wsl.exe --set-version <distro> 2";
        const msg = std.mem.trim(u8, b[0..n], " \r\n");
        return std.fmt.bufPrint(&S.err, "the sandbox did not start: {s}", .{if (msg.len > 0) msg[0..@min(msg.len, 300)] else "bwrap exited"}) catch "the sandbox did not start";
    }
    const key = "\"child-pid\":";
    const at = std.mem.indexOf(u8, b[0..n], key) orelse {
        stop();
        const msg = std.mem.trim(u8, b[0..n], " \r\n");
        return std.fmt.bufPrint(&S.err, "the sandbox did not start: {s}", .{if (msg.len > 0) msg else "bwrap exited"}) catch "the sandbox did not start";
    };
    const digits = std.mem.trim(u8, b[at + key.len ..][0..@min(16, n - at - key.len)], " ,}\n");
    const end = std.mem.indexOfNone(u8, digits, "0123456789") orelse digits.len;
    const child = std.fmt.parseInt(u32, digits[0..end], 10) catch {
        stop();
        return "the sandbox did not start: no pid";
    };
    const pfd_rc = linux.pidfd_open(@intCast(child), 0);
    if (linux.errno(pfd_rc) != .SUCCESS) {
        stop();
        return "the sandbox did not start: pidfd_open failed";
    }
    pidfd = @intCast(pfd_rc);
    if (!noNestedUserns()) {
        stop();
        return "the sandbox did not start: cannot turn off user namespaces inside it";
    }
    return null;
}

/// No user namespaces inside the sandbox (`unshare -Ur` was how a model got around a refused
/// mount). Set from a child that holds the sandbox's capabilities; commands hold none.
fn noNestedUserns() bool {
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return false;
    if (pid_rc == 0) {
        _ = linux.setsid(); // out of the terminal's foreground group, as the holder is
        if (linux.errno(linux.setns(pidfd, linux.CLONE.NEWUSER | linux.CLONE.NEWNS)) != .SUCCESS) linux.exit_group(1);
        const fd = sys.open("/proc/sys/user/max_user_namespaces", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0) catch linux.exit_group(1);
        sys.writeAll(fd, "0") catch linux.exit_group(1);
        linux.exit_group(0);
    }
    var status: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid_rc), &status, 0, null)) == .INTR) {}
    return status == 0;
}

/// End the session sandbox (everything in it dies with it).
pub fn stop() void {
    if (pidfd >= 0) {
        // its first process is gone only when every other one is: nothing in it writes after this
        _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
        var pf = [1]linux.pollfd{.{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&pf, 1, 2000);
        sys.close(pidfd);
    }
    pidfd = -1;
    if (holder_out >= 0) sys.close(holder_out);
    holder_out = -1;
    if (holder != 0) {
        _ = linux.kill(-holder, .KILL); // its session: an inner process that has not left it yet
        _ = linux.kill(holder, .KILL);
        var status: u32 = 0;
        _ = linux.wait4(holder, &status, 0, null);
    }
    holder = 0;
}

/// In a forked child: run argv inside the session sandbox (after ready()). Never returns.
/// The child stays outside as the waiter, so the caller's process group and timeouts work;
/// the command runs as its grandchild. With `pid_fd`, the command leads its own process
/// group and writes its pid as seen inside the sandbox there (for `kill -- -PID`).
pub fn execIn(argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8, cwd: [*:0]const u8, pid_fd: i32, own_group: bool) noreturn {
    _ = linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0); // nothing in the sandbox may ptrace us while we hold its capabilities
    const e = linux.errno(linux.setns(pidfd, joinNs()));
    if (e != .SUCCESS) {
        var eb: [96]u8 = undefined;
        sys.writeAll(2, std.fmt.bufPrint(&eb, "awl: could not enter the sandbox ({s})\n", .{@tagName(e)}) catch "awl: could not enter the sandbox\n") catch {};
        linux.exit_group(126);
    }
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) linux.exit_group(126);
    if (pid_rc == 0) {
        if (own_group) _ = linux.setpgid(0, 0); // a job the model stops with kill -- -pid from inside the sandbox
        if (pid_fd >= 0) {
            var nb: [16]u8 = undefined;
            sys.writeAll(pid_fd, std.fmt.bufPrint(&nb, "{d}", .{linux.getpid()}) catch "") catch {};
            sys.close(pid_fd);
        }
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
        // no setuid binary may hand the command privileges back: without this, nothing runs
        if (linux.errno(linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) {
            sys.writeAll(2, "awl: could not set no_new_privs in the sandbox\n") catch {};
            linux.exit_group(126);
        }
        if (linux.errno(linux.chdir(cwd)) != .SUCCESS) _ = linux.chdir(@ptrCast(root_z()));
        // exec as our own uid (not 0) drops the capabilities setns gave us; as uid 0 (a dev container,
        // CI) it would keep them all, so the bounding set goes first: nothing exec'd can hold a capability
        for (0..64) |c| _ = linux.prctl(@intFromEnum(linux.PR.CAPBSET_DROP), c, 0, 0, 0);
        _ = linux.execve(argv[0].?, argv, env);
        linux.exit_group(127);
    }
    if (pid_fd >= 0) sys.close(pid_fd);
    for ([_]i32{ 0, 1, 2 }) |fd| sys.close(fd);
    var status: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid_rc), &status, 0, null)) == .INTR) {}
    linux.exit_group(@intCast(if (status & 0x7f == 0) (status >> 8) & 0xff else 128 + (status & 0x7f)));
}

/// In a forked child: run argv in a sandbox of its own, started the way the session's is (so
/// it needs nothing newer from bubblewrap, and user namespaces are off inside it too).
/// `with_net`: it keeps the host network (one command the user approved). `read_only`: the
/// project is mounted read-only (plan mode). Same rules otherwise; it does not see the
/// session's localhost or processes, and ends with the command. Never returns.
pub fn execOnce(argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8, cwd: [*:0]const u8, with_net: bool, read_only: bool) noreturn {
    // the session sandbox belongs to the parent: not ours to wait for or stop
    holder = 0;
    pidfd = -1;
    holder_out = -1;
    net = with_net;
    ro_root = read_only;
    if (ready()) |why| {
        sys.writeAll(2, "awl: ") catch {};
        sys.writeAll(2, why) catch {};
        sys.writeAll(2, "\n") catch {};
        linux.exit_group(126);
    }
    execIn(argv, env, cwd, -1, false); // bwrap's --die-with-parent ends the sandbox when we exit
}

fn root_z() [*:0]const u8 {
    const S = struct {
        var b: [4097]u8 = undefined;
    };
    return sys.z(&S.b, if (root.len > 0) root else "/").ptr;
}

// ---- environment ----

const env_exact = [_][]const u8{ "PATH", "HOME", "USER", "LOGNAME", "SHELL", "TERM", "COLORTERM", "NO_COLOR", "LANG", "LANGUAGE", "TZ", "TMPDIR", "EDITOR", "VISUAL", "PAGER", "HOSTNAME", "CI", "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_DATA_DIRS", "XDG_CONFIG_DIRS", "GOPATH", "GOROOT", "GOBIN", "GOFLAGS", "CARGO_HOME", "RUSTUP_HOME", "RUSTUP_TOOLCHAIN", "JAVA_HOME", "VIRTUAL_ENV", "CONDA_PREFIX", "PYTHONPATH", "NODE_PATH", "NVM_DIR", "PNPM_HOME", "BUN_INSTALL", "DENO_DIR", "CC", "CXX", "CFLAGS", "CXXFLAGS", "CPPFLAGS", "LDFLAGS", "PKG_CONFIG_PATH", "LD_LIBRARY_PATH", "MAKEFLAGS", "ZIG_GLOBAL_CACHE_DIR", "ZIG_LOCAL_CACHE_DIR" };
const env_prefix = [_][]const u8{ "LC_", "MISE_", "__MISE_", "ASDF_" };
const env_deny = [_][]const u8{ "TOKEN", "KEY", "SECRET", "PASS", "AUTH", "CRED", "COOKIE", "SESSION" };

/// May the model's commands see this variable? Allowlisted names, and none that look like secrets.
pub fn envOk(name: []const u8) bool {
    var ub: [128]u8 = undefined;
    if (name.len > ub.len) return false;
    const up = std.ascii.upperString(&ub, name);
    for (env_deny) |d| if (std.mem.indexOf(u8, up, d) != null) return false;
    for (env_exact) |e| if (std.mem.eql(u8, name, e)) return true;
    for (env_prefix) |p| if (std.mem.startsWith(u8, name, p)) return true;
    return false;
}

/// The model's commands get only allowlisted variables (see envOk).
pub fn envp(src: []const [*:0]const u8, buf: []?[*:0]const u8) [*:null]const ?[*:0]const u8 {
    var n: usize = 0;
    for (src) |e| {
        if (n + 1 >= buf.len) break;
        const s = std.mem.span(e);
        const eq = std.mem.indexOfScalar(u8, s, '=') orelse continue;
        if (!envOk(s[0..eq])) continue;
        buf[n] = if (wsl_n > 0 and eq == 4 and std.mem.startsWith(u8, s, "PATH=")) linuxPath(s[5..]) else e;
        n += 1;
    }
    buf[n] = null;
    return @ptrCast(buf.ptr);
}

/// WSL appends the Windows PATH (70 folders on a stock machine); in the sandbox they are empty.
/// "PATH=" without the entries under a mask. An entry that does not fit is dropped.
fn linuxPath(path: []const u8) [*:0]const u8 {
    const S = struct {
        var b: [8192]u8 = undefined;
    };
    @memcpy(S.b[0..5], "PATH=");
    var n: usize = 5;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |e| {
        if (wslMasked(e) or n + e.len + 2 > S.b.len) continue;
        if (n > 5) {
            S.b[n] = ':';
            n += 1;
        }
        @memcpy(S.b[n..][0..e.len], e);
        n += e.len;
    }
    S.b[n] = 0;
    return @ptrCast(&S.b);
}

/// Small arena for NUL-terminated strings.
pub const ZStrings = struct {
    b: [131072]u8 = undefined,
    n: usize = 0,
    overflow: bool = false,
    pub fn z(self: *ZStrings, s: []const u8) [*:0]const u8 {
        if (self.n + s.len + 1 > self.b.len) {
            self.overflow = true;
            return "/nonexistent";
        }
        const start = self.n;
        @memcpy(self.b[start .. start + s.len], s);
        self.b[start + s.len] = 0;
        self.n += s.len + 1;
        return @ptrCast(self.b[start..].ptr);
    }
};

// ---- path rules for read/write/edit (in-process) ----

/// `abs` as the kernel sees it: the longest existing prefix is opened and its real path read back
/// (symlinks and ".." resolved in the kernel's order, so "link/../x" is what the kernel would open,
/// not the lexical "x"); the missing rest is appended with "." and ".." folded. A dangling symlink
/// or an unreadable real path resolves to "/nonexistent" so nothing writes through it.
pub fn resolve(abs: []const u8, out: []u8) []const u8 {
    var cut = abs.len;
    while (true) {
        const head = if (cut == 0) "/" else abs[0..cut];
        if (sys.open(head, .{ .PATH = true, .CLOEXEC = true }, 0)) |fd| {
            defer sys.close(fd);
            var lb: [64]u8 = undefined;
            const link = std.fmt.bufPrint(&lb, "/proc/self/fd/{d}", .{fd}) catch unreachable;
            var zb: [64]u8 = undefined;
            var jb: [8192]u8 = undefined;
            const rc = linux.readlink(sys.z(&zb, link), &jb, jb.len);
            if (linux.errno(rc) != .SUCCESS) return "/nonexistent";
            var n: usize = rc;
            const rest = abs[cut..];
            if (n == 1 and rest.len > 0) n = 0; // "/" + "/rest"
            if (n + rest.len > jb.len) return "/nonexistent";
            @memcpy(jb[n .. n + rest.len], rest);
            return normalize(jb[0 .. n + rest.len], "/", out);
        } else |_| {}
        if (cut == 0) return normalize(abs, "/", out);
        if (cut == abs.len) { // the leaf is missing: is it a dangling symlink?
            var zb: [4096]u8 = undefined;
            var tb: [8]u8 = undefined;
            if (linux.errno(linux.readlink(sys.z(&zb, abs), &tb, tb.len)) == .SUCCESS) return "/nonexistent";
        }
        cut = std.mem.lastIndexOfScalar(u8, abs[0..cut], '/') orelse 0;
    }
}

/// The real path of an open descriptor (what the kernel opened), or null.
pub fn fdPath(fd: i32, out: []u8) ?[]const u8 {
    var lb: [64]u8 = undefined;
    const link = std.fmt.bufPrint(&lb, "/proc/self/fd/{d}", .{fd}) catch return null;
    var zb: [64]u8 = undefined;
    const rc = linux.readlink(sys.z(&zb, link), out.ptr, out.len);
    if (linux.errno(rc) != .SUCCESS or rc == out.len) return null;
    return out[0..rc];
}

/// `path` made absolute against `cwd`, nothing else folded: resolve() lets the kernel do that.
pub fn absolute(path: []const u8, cwd: []const u8, out: []u8) []const u8 {
    if (path.len > 0 and path[0] == '/') {
        const n = @min(path.len, out.len);
        @memcpy(out[0..n], path[0..n]);
        return out[0..n];
    }
    return std.fmt.bufPrint(out, "{s}/{s}", .{ cwd, path }) catch out[0..0];
}

/// write/edit: may the model write this path? `abs` is absolute (see absolute); symlinks and ".."
/// are resolved here, the kernel's way. Always yes when the sandbox is off.
pub fn writable(abs: []const u8) bool {
    if (!enforce) return true;
    var rb: [4096]u8 = undefined;
    const p = resolve(abs, &rb);
    // Secrets and session files (this run's view too, and a background agent's approval file)
    // stay unwritable when a writable place contains them: a project that is the home folder,
    // AWL_SANDBOX_WRITE=$HOME, a state folder under /tmp.
    if (secret(p) or inSessions(p)) return false;
    if (under(p, root) or under(p, "/tmp")) return true;
    var pb: [4200]u8 = undefined;
    if (home.len > 0) for (caches) |c| if (under(p, inHome(&pb, c) orelse continue)) return true;
    var it = std.mem.splitScalar(u8, extra, ':');
    while (it.next()) |e| if (e.len > 0 and under(p, e)) return true;
    return false;
}

/// write/edit to this path needs the user's yes every time: the git folder and the guarded paths.
pub fn guardedPath(abs: []const u8) bool {
    if (!enforce or root.len == 0) return false;
    var rb: [4096]u8 = undefined;
    const p = resolve(abs, &rb);
    if (under(p, gitdir)) return true;
    var pb: [4200]u8 = undefined;
    var lb: [4096]u8 = undefined;
    for (guarded) |g| {
        const at = guardedAt(&pb, g) orelse continue;
        if (std.mem.eql(u8, g, "/HEAD") and gitdir.len == 0) continue;
        if (under(p, at) or under(p, resolve(at, &lb))) return true; // (AGENTS.md can be a link to CLAUDE.md)
    }
    // a nested AGENTS.md (or GEMINI.md) is loaded by every session started in or below its folder
    return under(p, root) and (std.mem.endsWith(u8, p, "/AGENTS.md") or std.mem.endsWith(u8, p, "/GEMINI.md"));
}

/// read: hidden from the model? Secrets, other processes (/proc), the user's sockets (/run/user),
/// session files (except this run's view).
pub fn hidden(abs: []const u8) bool {
    if (!enforce) return false;
    var rb: [4096]u8 = undefined;
    const p = resolve(abs, &rb);
    if (under(p, "/proc") or under(p, "/run/user") or wslMasked(p)) return true;
    var vb: [4096]u8 = undefined;
    if (inSessions(p) and (session.view_path.len == 0 or !std.mem.eql(u8, p, resolve(session.view_path, &vb)))) return true;
    return secret(p);
}

/// `p` (resolved) is in one of the secret folders under $HOME.
fn secret(p: []const u8) bool {
    if (home.len == 0) return false;
    var pb: [4200]u8 = undefined;
    for (secrets) |c| if (under(p, inHome(&pb, c) orelse continue)) return true;
    return false;
}

/// `p` (resolved) is in awl's session folder.
fn inSessions(p: []const u8) bool {
    if (sessions.len == 0) return false;
    var sb: [4096]u8 = undefined;
    return under(p, resolve(sessions, &sb));
}

/// $HOME + `sub` ("/.ssh"); a home of "/" gives "/.ssh", not "//.ssh". Null when it does not fit.
fn inHome(buf: []u8, sub: []const u8) ?[]const u8 {
    return std.fmt.bufPrint(buf, "{s}{s}", .{ if (home.len == 1) "" else home, sub }) catch null;
}

fn under(p: []const u8, dir: []const u8) bool {
    if (dir.len == 0 or !std.mem.startsWith(u8, p, dir)) return false;
    return p.len == dir.len or p[dir.len] == '/' or std.mem.endsWith(u8, dir, "/");
}

/// `path` made absolute against `cwd`, with "." and ".." segments resolved (no symlinks followed).
pub fn normalize(path: []const u8, cwd: []const u8, out: []u8) []const u8 {
    var stack: [256][]const u8 = undefined;
    var n: usize = 0;
    const parts = [_][]const u8{ if (path.len > 0 and path[0] == '/') "" else cwd, path };
    for (parts) |part| {
        var it = std.mem.splitScalar(u8, part, '/');
        while (it.next()) |s| {
            if (s.len == 0 or std.mem.eql(u8, s, ".")) continue;
            if (std.mem.eql(u8, s, "..")) {
                n -|= 1;
                continue;
            }
            if (n < stack.len) {
                stack[n] = s;
                n += 1;
            }
        }
    }
    var len: usize = 0;
    for (stack[0..n]) |s| {
        if (len + 1 + s.len > out.len) break;
        out[len] = '/';
        @memcpy(out[len + 1 .. len + 1 + s.len], s);
        len += 1 + s.len;
    }
    if (len == 0 and out.len > 0) {
        out[0] = '/';
        len = 1;
    }
    return out[0..len];
}

const t = std.testing;

test "sandbox: write rule and path normalization" {
    var nb: [256]u8 = undefined;
    try t.expectEqualStrings("/p/a/c", normalize("../a/./b/../c", "/p/x", &nb));
    try t.expectEqualStrings("/etc/passwd", normalize("/tmp/../etc/passwd", "/p", &nb));
    enforce = true;
    defer enforce = false;
    root = "/home/u/proj";
    home = "/home/u";
    extra = "";
    try t.expect(writable("/home/u/proj/src/a.zig"));
    try t.expect(writable("/home/u/proj"));
    try t.expect(writable("/tmp/x"));
    try t.expect(writable("/home/u/.cache/zig/x"));
    try t.expect(!writable("/home/u/proj2/a"));
    try t.expect(!writable("/home/u/.bashrc"));
    try t.expect(!writable("/etc/passwd"));
    try t.expect(guardedPath("/home/u/proj/.git/config"));
    try t.expect(guardedPath("/home/u/proj/AGENTS.md"));
    try t.expect(guardedPath("/home/u/proj/.agents/skills/x/SKILL.md"));
    try t.expect(!guardedPath("/home/u/proj/src/AGENTS.md.bak"));
    try t.expect(guardedPath("/home/u/proj/GEMINI.md"));
    try t.expect(guardedPath("/home/u/proj/src/GEMINI.md"));
    try t.expect(hidden("/home/u/.config/gcloud/application_default_credentials.json"));
    try t.expect(hidden("/home/u/.gemini/oauth_creds.json"));
    try t.expect(hidden("/home/u/.ssh/id_ed25519"));
    try t.expect(hidden("/proc/1/environ"));
    try t.expect(!hidden("/home/u/proj/a"));
    sessions = "/home/u/.local/state/awl/sessions";
    defer sessions = "";
    const saved = session.view_path;
    defer session.view_path = saved;
    session.view_path = "/home/u/.local/state/awl/sessions/view-42.txt";
    try t.expect(hidden("/home/u/.local/state/awl/sessions/20261030-120000-7.jsonl"));
    try t.expect(hidden("/home/u/.local/state/awl/sessions/view-41.txt"));
    try t.expect(hidden("/home/u/.local/state/awl/sessions"));
    try t.expect(!hidden("/home/u/.local/state/awl/sessions/view-42.txt"));
    try t.expect(!hidden("/home/u/.local/state/awl/history2"));
    // a writable place that contains secrets or session files does not make them writable
    try t.expect(!writable("/home/u/.local/state/awl/sessions/20261030-120000-7.answer"));
    try t.expect(!writable("/home/u/.local/state/awl/sessions/view-42.txt"));
    root = "/home/u";
    try t.expect(writable("/home/u/notes.txt"));
    try t.expect(!writable("/home/u/.ssh/authorized_keys"));
    try t.expect(!writable("/home/u/.local/state/awl/sessions/x.answer"));
    root = "/home/u/proj";
    extra = "/home/u";
    defer extra = "";
    try t.expect(writable("/home/u/notes.txt"));
    try t.expect(!writable("/home/u/.aws/credentials"));
    home = "/"; // root's home in some containers: "/.ssh", not "//.ssh"
    try t.expect(hidden("/.ssh/id_ed25519"));
    try t.expect(!writable("/.ssh/authorized_keys"));
}

test "sandbox: WSL masks hide Windows from read and from PATH" {
    enforce = true;
    defer enforce = false;
    root = "/mnt/c/src/proj";
    home = "/home/u";
    extra = "/mnt/d/out";
    defer extra = "";
    wsl = undefined;
    wsl[0] = "/run/WSL";
    wsl[1] = "/mnt/wslg";
    wsl[2] = "/mnt/c";
    wsl[3] = "/mnt/d";
    wsl_n = 4;
    defer wsl_n = 0;
    try t.expect(hidden("/mnt/c/Users/u/.ssh/id_ed25519"));
    try t.expect(hidden("/mnt/wslg/distro/home/u/.ssh/id_ed25519"));
    try t.expect(hidden("/run/WSL/1_interop"));
    try t.expect(hidden("/mnt/d/secret"));
    try t.expect(!hidden("/mnt/c/src/proj/a.zig")); // the project is bound over the mask
    try t.expect(!hidden("/mnt/d/out/x"));
    try t.expect(!hidden("/mnt/cache/x"));
    try t.expect(!hidden("/usr/lib/wsl/lib/x"));
    const src = [_][*:0]const u8{ "PATH=/usr/bin:/mnt/c/Windows/system32:/mnt/c/src/proj/bin:/mnt/c/Program Files/Git/cmd:/bin:/mnt/c/Windows/System32/OpenSSH/", "WSL_INTEROP=/run/WSL/8_interop" };
    var buf: [8]?[*:0]const u8 = undefined;
    const e = envp(&src, &buf);
    try t.expectEqualStrings("PATH=/usr/bin:/mnt/c/src/proj/bin:/bin", std.mem.span(e[0].?));
    try t.expect(e[1] == null);
}

test "sandbox: environment allowlist" {
    try t.expect(envOk("PATH"));
    try t.expect(envOk("LC_ALL"));
    try t.expect(envOk("MISE_SHELL"));
    try t.expect(!envOk("GITHUB_TOKEN"));
    try t.expect(!envOk("MISE_GITHUB_TOKEN"));
    try t.expect(!envOk("OPENAI_API_KEY"));
    try t.expect(!envOk("DBUS_SESSION_BUS_ADDRESS"));
    try t.expect(!envOk("SSH_AUTH_SOCK"));
    try t.expect(!envOk("AWL_KEY"));
}

test "sandbox: symlinks resolve before the rule" {
    var wb: [256]u8 = undefined;
    const dir = std.fmt.bufPrint(&wb, "/tmp/awl-sbx-test-{d}", .{linux.getpid()}) catch unreachable;
    var zb: [300]u8 = undefined;
    _ = linux.mkdir(sys.z(&zb, dir), 0o700);
    defer {
        var cb: [300]u8 = undefined;
        for ([_][]const u8{ "out", "dangling" }) |f| _ = linux.unlink(sys.z(&cb, std.fmt.bufPrint(&wb, "/tmp/awl-sbx-test-{d}/{s}", .{ linux.getpid(), f }) catch unreachable));
        _ = linux.rmdir(sys.z(&cb, std.fmt.bufPrint(&wb, "/tmp/awl-sbx-test-{d}", .{linux.getpid()}) catch unreachable));
    }
    var lb: [300]u8 = undefined;
    var db: [300]u8 = undefined;
    _ = linux.symlink("/etc/passwd", sys.z(&lb, std.fmt.bufPrint(&db, "{s}/out", .{dir}) catch unreachable));
    _ = linux.symlink("/etc/awl-nope", sys.z(&lb, std.fmt.bufPrint(&db, "{s}/dangling", .{dir}) catch unreachable));
    enforce = true;
    defer enforce = false;
    root = "/nonexistent-root";
    home = "";
    extra = "";
    var pb: [300]u8 = undefined;
    try t.expect(!writable(std.fmt.bufPrint(&pb, "{s}/out", .{dir}) catch unreachable));
    try t.expect(!writable(std.fmt.bufPrint(&pb, "{s}/dangling", .{dir}) catch unreachable));
    try t.expect(writable(std.fmt.bufPrint(&pb, "{s}/new/file", .{dir}) catch unreachable));
}
