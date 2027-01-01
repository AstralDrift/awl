//! Sandbox for the commands the model runs (bash and background jobs).
//! One bubblewrap sandbox per session (the holder); every command joins its namespaces, so
//! commands share localhost and see each other's processes but nothing of the host's.
//! Inside: the filesystem read-only except the project (git root or cwd), /tmp, build caches
//! and AWL_SANDBOX_WRITE; the home folder empty but for what findMounts puts back (toolchains,
//! caches, AWL_SANDBOX_HOME); /run/user and sockets under /tmp and /run hidden; the project's
//! AGENTS.md and .agents read-only, and every file of its git folder that says where git finds
//! config and hooks (see gitdir); no network (AWL_SANDBOX_NET=on keeps it); no nested user namespaces; no kernel keyring and no io_uring (key_filter, and /proc/keys empty); an environment built from an allowlist.
//! read/write/edit follow the same rules in-process, after resolving symlinks.
//! AWL_SANDBOX_HIDE: paths the user hides from the model (findHidden), from commands and from
//! read/write/edit; the tools refuse them with AWL_SANDBOX=off too.
//! AWL_SANDBOX=off turns it all off. Without /usr/bin/bwrap the model's commands are refused.
//! The user's own !cmd is never sandboxed.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const session = @import("session.zig");
const docker = @import("docker.zig");
const unixsock = @import("unixsock.zig");

const bwrap = "/usr/bin/bwrap";
pub var on = false; // commands run in the sandbox
pub var missing = false; // wanted but no bwrap (or docker CLI): the model's commands are refused
/// What runs the sandbox: bubblewrap (AWL_SANDBOX=on), or a Docker container (AWL_SANDBOX=docker,
/// docker.zig) with the same mounts, for hosts that cannot run bubblewrap.
pub var backend: enum { bwrap, docker } = .bwrap;
pub var enforce = false; // path rules apply (everything but AWL_SANDBOX=off)
pub var chosen = false; // AWL_SANDBOX is set: awl -p runs even where the sandbox cannot (unusable)
pub var net = false; // AWL_SANDBOX_NET=on: the session sandbox keeps the host network
var ro_root = false; // a one-command sandbox with the project read-only (execOnce)
var extra_rw: []const u8 = ""; // gitReady: /undo's shadow repository, writable in that sandbox
pub var lent_dir: []const u8 = "";
pub var no_net = false; // AWL_NETWORK=off: commands never get the network, not even with approval
var root_b: [4096]u8 = undefined;
pub var root: []const u8 = "";
var home_b: [4096]u8 = undefined;
var home: []const u8 = ""; // $HOME as the kernel sees it (see setup), or ""
/// The home folder is empty to the model but for `mounts` and the project. False when the home is
/// itself a place commands may write or the user shows whole (the project is the home, a scratch
/// home under /tmp, AWL_SANDBOX_HOME=$HOME): then only `secrets` are hidden in it.
var closed = false;
var sessions_b: [400]u8 = undefined;
var sessions: []const u8 = ""; // awl's session files: hidden, except this run's view (session.view_path)
/// AWL_SANDBOX_SOCKETS: ':'-separated socket paths, anywhere, that the scans leave reachable
/// (an embedder's own helper socket). Read straight from the environment, so nothing is copied.
var keep_sockets: []const u8 = "";
/// AWL_SANDBOX_HIDE: files and folders the user hides from the model, resolved (findHidden).
/// Commands see an empty file or an empty read-only folder, and no folder above one can be moved
/// (options); read, write and edit refuse them, with or without the sandbox (hidden, userHidden).
/// Their room is mapped when the setting has an entry (HideMem), not in .bss: awl must still start,
/// and panic, in 4 MB of address space (tests/check.sh).
var hide: [][]const u8 = &.{};
var hide_n: usize = 0;
var hide_b: []u8 = &.{};
const hide_max = 32;
const HideMem = struct {
    paths: [hide_max][]const u8,
    ids: [hide_max][2]u64,
    links: [hide_max]u64,
    b: [8192]u8,
    problem: [2048]u8, // hideProblems
    followed: [1024]u8, // linksFollowed
    git: [1000]u8, // gitKnows
};
var hide_mem: *HideMem = undefined; // (mapped once hide.len > 0)
/// hideSum() when the session sandbox was built: a hidden path made or replaced since (a mount
/// stays on the file it was put on) restarts it before the next command (ready).
var hide_sum: u64 = 0;
/// Which file each is (fileId), when awl started or the sandbox last started with it there: a hard
/// link to it, or a folder around it that was moved, is it too for read, write and edit.
var hide_ids: [][2]u64 = &.{};
/// linkSig of each when awl started: the user's own links on the way (.env -> .env.development) are
/// accepted, where they lead hidden too; one made or changed since stops commands (hideProblem).
var hide_links: []u64 = &.{};

/// Known secrets in the home folder, for where a mount or an open home would show them. Not a list
/// to grow: what is not in `mounts` is hidden without being named here.
const secrets = [_][]const u8{ "/.ssh", "/.gnupg", "/.aws", "/.config/gh", "/.config/gcloud", "/.gemini", "/.local/state/omarchy", "/.password-store", "/.local/share/keyrings", "/.docker", "/.kube", "/.netrc", "/.git-credentials", "/.npmrc", "/.cargo/credentials.toml", "/.cache/huggingface/token", "/.cache/huggingface/stored_tokens" };
/// Where each of them really is (findMounts): ~/.netrc or ~/.config can be a link into ~/dotfiles.
/// (and two more: the MCP configs at AWL_MCP and in awl's config folder, wherever they are: hideSecret)
pub const Own = enum(u2) { named_mcp, settings, home_settings, mcp };
var secrets_at: [secrets.len + std.enums.values(Own).len][]const u8 = @splat("");
var extra_secret_b: [std.enums.values(Own).len][4096]u8 = undefined;
/// awl's settings that start programs outside the sandbox, trust folders or instruct every run (mcp.json,
/// accounts.json, trusted, the user's prompt files: a later awl in any project uses them), where commands could change them: read-only to
/// commands, write and edit, and pinned (options). Folders and single files, resolved.
var locks: [24][]const u8 = undefined;
var n_locks: usize = 0;
var locks_b: [16384]u8 = undefined;
var locks_used: usize = 0;
var lock_sum: u64 = 0; // lockSum() when the session sandbox was built
/// Why they cannot be locked here: commands, write and edit do not run. "" when they can.
var lock_why: []const u8 = "";
var lock_why_b: [9000]u8 = undefined;
var lock_of: []const u8 = ""; // the settings path lockAll is on,
var lock_var: []const u8 = ""; // the variable that names it, if one does,
var lock_new: []const u8 = ""; // and what makes it, before its name
const not_there = "is not there, in a folder commands can write";
const two_names = "has a second name (a hard link) where commands can write";
const two_mounts = "is the project under another name (a mount)";
/// The config folder of this run, and that of one without XDG_CONFIG_HOME: named by a variable in /tmp
/// or a cache, and not lockable. Commands run, and `trusted` and the accounts there are not used.
var loose: [2]bool = .{ false, false };
var lock_route: usize = 2; // whose path lockAll was on

/// awl's own config folder `d`, where a mount or an open home shows it: made, so that it is hidden
/// whole (a config made in it while awl runs stays hidden).
pub fn showConfig(d: []const u8) void {
    var mb: [4096]u8 = undefined;
    const p = resolve(d, &mb);
    if (kindOf(p) != 0 or !wholeOk(p) or !under(p, home)) return;
    var seen = !closed or under(p, root);
    for (mounts[0..n_mounts]) |m| seen = seen or under(p, m.real);
    if (seen) session.mkdirs(p);
}

/// Before the first command, and again before each start of a sandbox: every path to a settings file
/// is walked as the kernel does. What commands could write on it is real folders and files, locked
/// from here on, or it cannot be made certain: then why, and nothing of the model's runs.
pub noinline fn lockSettings() ?[]const u8 {
    loose = .{ false, false };
    while (lockAll()) |why| {
        if (lock_route == 2 or loose[lock_route]) return why;
        const xdg = if (lock_route == 0) absEnv("XDG_CONFIG_HOME") else "";
        if (!common(if (xdg.len > 0) xdg else absEnv("HOME"))) return why;
        loose[lock_route] = true;
    }
    return null;
}

/// This run's `trusted` is not to be used: commands could have written it.
pub fn trustOpen() bool {
    return enforce and (loose[0] or lock_why.len > 0);
}

fn lockAll() ?[]const u8 {
    n_locks = 0;
    locks_used = 0;
    lock_why = "";
    if (!enforce) return null;
    const files = [_][]const u8{ "mcp.json", "accounts.json", "trusted", "settings" };
    const new = [_][]const u8{ "echo '{\"mcpServers\":{}}' >", "echo '{}' >", "touch ", "touch " };
    const in_folders = 2 * files.len;
    defer lock_of = "";
    lock_var = "";
    var pb: [4200]u8 = undefined;
    var at: [4400]u8 = undefined;
    // awl's config folders whole: this run's, and that of a run without XDG_CONFIG_HOME
    for ([_]bool{ false, true }, 0..) |own, r| {
        if (loose[r]) continue;
        lock_route = r;
        const d = if (own) sys.homeConfig(&pb, "awl") else sys.configPath(&pb, "awl");
        lock_of = d;
        const e = walkSettings(d, &at, true) orelse return lock_why;
        if (e.kind == linux.S.IFDIR and open(e.path) and !under(root, e.path) and !under(home, e.path) and !addLock(e.path)) return lock_why;
    }
    // and AWL_MCP's, where its servers run: not in a project (but the home), nor one that holds it. (In
    // /tmp or a cache neither it nor AWL_ACCOUNTS is ever read: exposed.)
    lock_route = 2;
    const mcp = absEnv("AWL_MCP");
    const use_mcp = mcp.len > 0 and !common(mcp) and plainFile(mcp);
    if (use_mcp) {
        lock_of = mcp;
        lock_var = "AWL_MCP";
        lock_new = new[0];
        const e = walkSettings(mcp, &at, false) orelse return lock_why;
        const d = std.fs.path.dirname(e.path) orelse "/";
        var ok = open(d) and !common(d) and !under(root, d) and !under(home, d) and !under(sessions, d) and (!under(d, root) or std.mem.eql(u8, root, home));
        for (mounts[0..n_mounts]) |m| ok = ok and !(m.rw and under(m.real, d));
        if (ok and !addLock(d)) return lock_why;
    }
    for (0..in_folders + 2) |i| {
        var nb: [32]u8 = undefined;
        const sub = std.fmt.bufPrint(&nb, "awl/{s}", .{files[i % files.len]}) catch unreachable;
        const p = if (i < files.len) sys.configPath(&pb, sub) else if (i < in_folders) sys.homeConfig(&pb, sub) else if (i == in_folders) mcp else absEnv("AWL_ACCOUNTS");
        lock_route = @min(i / files.len, 2);
        if (if (i < in_folders) loose[i / files.len] else if (i == in_folders) !use_mcp else common(p)) continue;
        lock_of = p;
        lock_var = if (i < in_folders) "" else if (i == in_folders) "AWL_MCP" else "AWL_ACCOUNTS";
        lock_new = new[i % files.len];
        var e = walkSettings(p, &at, false) orelse return lock_why;
        if (e.kind == 0) {
            if (!e.open) continue;
            // the project is awl's config folder: it stays writable, but for these, made first
            if (i < in_folders and std.mem.eql(u8, std.fs.path.dirname(e.path) orelse "", root)) {
                if (sys.open(e.path, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600)) |fd| {
                    sys.writeAll(fd, ([_][]const u8{ "{\"mcpServers\":{}}\n", "{}\n", "", "" })[i % files.len]) catch {};
                    sys.close(fd);
                    e.kind = linux.S.IFREG;
                } else |_| {}
            }
            if (e.kind == 0) return cannot(e.path, not_there);
        }
        if (e.kind == linux.S.IFREG and secondName(e.path)) return cannot(e.path, two_names);
        if (!e.open) continue;
        if (e.kind != linux.S.IFREG and e.kind != linux.S.IFDIR) return cannot(e.path, "is no file");
        if (!addLock(e.path)) return lock_why;
    }
    return lockPrompts();
}

/// The user's prompt files: in a config folder locked whole, or each alone where a link leads. In a project
/// that is awl's config folder they are `guarded` (in_config): none is made there, an empty one is a prompt.
/// AGENTS.md and GEMINI.md refuse nothing: one behind a link that commands could replace stays as it is.
fn lockPrompts() ?[]const u8 {
    var pb: [4200]u8 = undefined;
    var at: [4400]u8 = undefined;
    for (0..8) |i| {
        const must = i % 4 < 2;
        lock_route = i / 4;
        if (loose[lock_route]) continue;
        const sub = ([_][]const u8{ "awl/SYSTEM.md", "awl/APPEND_SYSTEM.md", "awl/AGENTS.md", "awl/GEMINI.md" })[i % 4];
        const p = if (i < 4) sys.configPath(&pb, sub) else sys.homeConfig(&pb, sub);
        lock_of = p;
        lock_var = "";
        lock_new = if (i % 4 == 0) "" else "touch "; // (an empty SYSTEM.md is a prompt too: no base prompt)
        if (must and in_config[lock_route]) {
            if (kindOf(p) == linux.S.IFREG and secondName(p)) return cannot(p, two_names);
            continue;
        }
        const ok = lockPrompt(p, &at, must);
        if (must and !ok) return lock_why;
        lock_why = "";
    }
    return null;
}

fn lockPrompt(p: []const u8, at: *[4400]u8, must: bool) bool {
    const e = walkSettings(p, at, false) orelse return false;
    if (e.kind == 0) return !e.open or cannot(e.path, not_there) == null;
    if (must and e.kind == linux.S.IFREG and secondName(e.path)) return cannot(e.path, two_names) == null;
    if (!e.open) return true;
    // the project's own AGENTS.md: guarded, so that write and edit can ask
    if (!must and std.mem.eql(u8, std.fs.path.dirname(e.path) orelse "", root) and guardedPath(e.path)) return true;
    if (e.kind != linux.S.IFREG and e.kind != linux.S.IFDIR) return cannot(e.path, "is no file") == null;
    return addLock(e.path);
}

/// lockSettings()'s last answer: what is in the way, why it matters, what to do, a line each.
pub fn unlockable() ?[]const u8 {
    return if (lock_why.len > 0) lock_why else null;
}

fn absEnv(name: []const u8) []const u8 {
    const v = sys.getenv(name) orelse return "";
    return if (v.len > 0 and v[0] == '/') v else "";
}

fn cannot(p: []const u8, what: []const u8) ?[]const u8 {
    var w = std.Io.Writer.fixed(&lock_why_b);
    const does = if (std.mem.endsWith(u8, lock_of, "SYSTEM.md")) "instruct every later run" else "start programs outside the sandbox";
    w.print("{s} {s}.\nA command could use it to change awl's own settings, which {s}.\n", .{ p, what, does }) catch {};
    wayOut(&w, p, what) catch {
        lock_why = "A path to awl's own settings is too long to keep them from commands here.\nStart awl in another folder.";
        return lock_why;
    };
    lock_why = w.buffered();
    return lock_why;
}

/// What the user can type or do about it. Never where a link in the way leads: a command could have
/// made that link, and awl would hand its target to the user as advice.
fn wayOut(w: *std.Io.Writer, p: []const u8, what: []const u8) !void {
    var cb: [4096]u8 = undefined;
    if (std.mem.eql(u8, what, not_there) and lock_of.len > 0 and lock_new.len == 0) {
        try w.writeAll("Write your prompt to that file");
        if (kindOf(lock_of) == linux.S.IFLNK) try w.print(", or put the link to it aside: mv -n {f} {f}.off", .{ Typed{ .s = lock_of }, Typed{ .s = lock_of } });
    } else if (std.mem.eql(u8, what, not_there) and lock_of.len > 0) {
        const dir = std.fs.path.dirname(p) orelse "/";
        if (lock_var.len > 0) try w.print("Create the file {s} names: ", .{lock_var}) else try w.print("Create the file {s} leads to: ", .{lock_of});
        if (kindOf(dir) == 0) try w.print("mkdir -p {f} && ", .{Typed{ .s = dir }});
        try w.print("{s}{f}", .{ lock_new, Typed{ .s = p } });
        if (lock_var.len > 0) try w.print("   or: unset {s}", .{lock_var});
    } else if (std.mem.eql(u8, what, two_names)) {
        try w.print("Check what is in it, then give it a file of its own: cp -p {f} {f}.new && mv {f}.new {f}", .{ Typed{ .s = p }, Typed{ .s = p }, Typed{ .s = p }, Typed{ .s = p } });
    } else if (std.mem.eql(u8, what, two_mounts)) {
        try w.print("Start awl there instead: cd {f} && awl", .{Typed{ .s = p }});
    } else if (lock_var.len > 0) {
        try w.print("Set {s} to a path that does not pass there, or: unset {s}", .{ lock_var, lock_var });
    } else if (!under(p, root) and lock_of.len > 0) {
        try w.print("Make {s} a real file or folder, or a link that does not pass there.", .{lock_of});
    } else if (!std.mem.eql(u8, root, home)) {
        try w.print("Start awl in another project, not in {s}: cd ~/code/NAME && awl", .{root});
    } else if (linux.errno(linux.getcwd(&cb, cb.len)) == .SUCCESS and !std.mem.eql(u8, std.mem.sliceTo(&cb, 0), root)) {
        try w.print("Make this folder a project of its own (now it is part of {s}/.git): git init && awl", .{root});
    } else try w.writeAll("Start awl in your project's folder instead, for example: cd ~/code/NAME && awl");
}

/// A path as a shell takes it.
pub const Typed = struct {
    s: []const u8,
    pub fn format(self: Typed, w: *std.Io.Writer) !void {
        for (self.s) |c| {
            if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "/._-+,@%", c) == null) break;
        } else return w.writeAll(self.s);
        try w.writeByte('\'');
        for (self.s) |c| try w.writeAll(if (c == '\'') "'\\''" else &.{c});
        try w.writeByte('\'');
    }
};

test "Typed: a path as a shell takes it" {
    var b: [64]u8 = undefined;
    for ([_][2][]const u8{ .{ "/home/a/x-1.md", "/home/a/x-1.md" }, .{ "/a b/$c", "'/a b/$c'" }, .{ "/it's", "'/it'\\''s'" } }) |c| {
        try std.testing.expectEqualStrings(c[1], try std.fmt.bufPrint(&b, "{f}", .{Typed{ .s = c[0] }}));
    }
}

fn addLock(p: []const u8) bool {
    for (locks[0..n_locks]) |l| if (under(p, l)) return true;
    // a writable folder that commands see elsewhere than where it is: the lock would cover one of the two
    for (mounts[0..n_mounts]) |m| if (m.rw and under(p, m.real) and !std.mem.eql(u8, m.at, m.real)) return cannot(m.at, "is a link to a folder commands can write") == null;
    var n: usize = 0; // (one of a folder takes the place of those in it)
    for (locks[0..n_locks]) |l| if (!under(l, p)) {
        locks[n] = l;
        n += 1;
    };
    n_locks = n;
    if (n_locks == locks.len or locks_used + p.len > locks_b.len) return cannot(p, "does not fit awl's list") == null;
    const to = locks_b[locks_used..][0..p.len];
    @memcpy(to, p);
    locks[n_locks] = to;
    n_locks += 1;
    locks_used += p.len;
    return true;
}

fn locked(p: []const u8) bool {
    for (locks[0..n_locks]) |l| if (under(p, l)) return true;
    return false;
}

/// `line` names a lock in the project (as git does, from its top).
pub fn namesLock(line: []const u8) bool {
    for (locks[0..n_locks]) |l| if (under(l, root) and l.len > root.len + 1 and std.mem.indexOf(u8, line, l[root.len + 1 ..]) != null) return true;
    return false;
}

/// Which files the locks are on: one the user saved by a rename since is another (ready).
fn lockSum() u64 {
    var h = std.hash.Wyhash.init(0);
    for (locks[0..n_locks]) |p| h.update(std.mem.asBytes(&(fileId(p) orelse [2]u64{ 0, 0 })));
    return h.final();
}

/// `v`, as a variable has it, is in /tmp or a cache, which commands write in every session and project.
fn common(v: []const u8) bool {
    var cb: [4200]u8 = undefined;
    var rb: [4096]u8 = undefined;
    var vb: [4096]u8 = undefined;
    if (v.len == 0) return false;
    if (under(v, "/tmp")) return true;
    const p = resolve(std.fs.path.dirname(v) orelse "/", &vb);
    for (caches) |c| if (home.len > 0 and under(p, resolve(inHome(&cb, c) orelse continue, &rb))) return true;
    return under(p, "/tmp");
}

/// Commands could make, replace or remove what is in the folder `d` (resolved).
fn open(d: []const u8) bool {
    return (rawWritable(d) or under(d, gitdir)) and !locked(d);
}

/// Something in the folder `d` could be made or replaced at all: not on a read-only file system, nor in
/// another user's folder that is closed to this one.
fn changeable(d: []const u8) bool {
    var zb: [4200]u8 = undefined;
    const e = linux.errno(linux.faccessat(linux.AT.FDCWD, sys.z(&zb, d), linux.W_OK, 0));
    return e != .ROFS and (e != .ACCES or ownedBy(linux.AT.FDCWD, d));
}

const Settings = struct {
    path: []const u8, // where it is, or would be
    kind: u32, // 0: not there
    open: bool, // commands could change it
};

/// Walk `p` (absolute) part by part. `make`: it is a folder of awl's, whose missing parts are made
/// where commands could else make them. Null (cannot) for a link they could replace, and what else is
/// not certain.
noinline fn walkSettings(p: []const u8, at: *[4400]u8, make: bool) ?Settings {
    var bufs: [2][8300]u8 = undefined;
    if (p.len == 0) return .{ .path = "", .kind = 0, .open = false };
    if (p.len >= 4096) return unsure(p[0..200], "is too long");
    @memcpy(bufs[0][0..p.len], p);
    var rest: []const u8 = bufs[0][0..p.len]; // still to walk
    var n: usize = 0; // at[0..n]: the real folder reached; "" is /
    var hops: usize = 0;
    var kind: u32 = linux.S.IFDIR;
    var could = false;
    const project = fileId(root);
    walked_empty = false;
    while (true) {
        rest = std.mem.trimStart(u8, rest, "/");
        const here = if (n == 0) "/" else at[0..n];
        if (emptied(here)) walked_empty = true;
        // the project by another name (a bind mount): commands write here too
        if (kind == linux.S.IFDIR and project != null and !under(here, root) and std.meta.eql(fileId(here), project)) return unsure(here, two_mounts);
        if (rest.len == 0) return .{ .path = here, .kind = kind, .open = could };
        const name = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
        rest = rest[name.len..];
        if (std.mem.eql(u8, name, ".")) continue;
        const up = n;
        if (std.mem.eql(u8, name, "..")) {
            var fixed = !could or under(root, here);
            for (locks[0..n_locks]) |l| fixed = fixed or under(l, here);
            if (!fixed) return unsure(here, "is followed by \"..\" and in a folder commands can write");
            n = std.mem.lastIndexOfScalar(u8, here, '/') orelse 0;
            could = n > 0 and open(std.fs.path.dirname(at[0..n]) orelse "/");
            continue;
        }
        could = open(here);
        if (n + 1 + name.len > 4096) return unsure(here, "is too long");
        at[n] = '/';
        @memcpy(at[n + 1 ..][0..name.len], name);
        n += 1 + name.len;
        kind = kindOf(at[0..n]);
        if (could and (kind == 0 or kind == linux.S.IFLNK)) could = changeable(if (up == 0) "/" else at[0..up]);
        if (kind == 0 and could and make) {
            var zb: [4200]u8 = sys.unfilled(4200);
            _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, at[0..n]), 0o700);
            kind = kindOf(at[0..n]);
            if (kind == 0 and could) return unsure(at[0..n], "cannot be made, in a folder commands can write");
        }
        if (kind == linux.S.IFLNK) {
            if (could) return unsure(at[0..n], "is a link in a folder commands can write");
            hops += 1;
            const next = &bufs[hops % 2];
            const to = readLink(at[0..n], next[0..4096]) orelse "";
            if (to.len == 0 or hops > 40 or to.len + rest.len > next.len) return .{ .path = at[0..n], .kind = 0, .open = false }; // leads nowhere, and stays so
            std.mem.copyForwards(u8, next[to.len..], rest);
            rest = next[0 .. to.len + rest.len];
            n = if (to[0] == '/') 0 else up;
            kind = linux.S.IFDIR;
            could = n > 0 and open(std.fs.path.dirname(at[0..n]) orelse "/");
        } else if (kind != linux.S.IFDIR and std.mem.trimStart(u8, rest, "/").len > 0) {
            // nothing further on; a command could make it so
            if (could and kind == 0 and n + rest.len <= at.len and std.mem.indexOf(u8, rest, "..") == null) {
                @memcpy(at[n..][0..rest.len], rest); // (the file itself: what to make)
                n += rest.len;
            }
            if (could) return unsure(at[0..n], if (kind == 0) not_there else "is no folder, in a folder commands can write");
            return .{ .path = at[0..n], .kind = 0, .open = false };
        }
    }
}

fn unsure(p: []const u8, what: []const u8) ?Settings {
    _ = cannot(p, what);
    return null;
}

/// The file `p` has another name in a place commands can write (looked for only when it has a second
/// name at all, by its number in each folder there).
fn secondName(p: []const u8) bool {
    var zb: [4200]u8 = undefined;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, p), linux.AT.SYMLINK_NOFOLLOW, .{ .NLINK = true, .INO = true }, &st)) != .SUCCESS or st.nlink < 2) return false;
    const id = fileId(p) orelse return true;
    if (namedIn(linux.AT.FDCWD, root, id, p, 0) or namedIn(linux.AT.FDCWD, gitdir, id, p, 0) or namedIn(linux.AT.FDCWD, "/tmp", id, p, 0)) return true;
    for (mounts[0..n_mounts]) |m| if (m.rw and namedIn(linux.AT.FDCWD, m.real, id, p, 0)) return true;
    return false;
}

fn namedIn(dir: i32, name: []const u8, id: [2]u64, but: []const u8, depth: usize) bool {
    if (name.len == 0) return false;
    if (depth > 100) return true;
    var zb: [4200]u8 = undefined;
    const rc = linux.openat(dir, sys.z(&zb, name), .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return linux.errno(rc) == .ACCES and depth > 0 and dir != linux.AT.FDCWD and ownedBy(dir, name); // (a command could open it up)
    const fd: i32 = @intCast(rc);
    defer sys.close(fd);
    var b: [4096]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(fd, &b, b.len)) catch return sys.last_errno != .NOENT;
        if (got == 0) return false;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const sub = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")])), 0);
            off += e.reclen;
            if (std.mem.eql(u8, sub, ".") or std.mem.eql(u8, sub, "..")) continue;
            if (isFolder(fd, sub, e.type) orelse return true) {
                if (namedIn(fd, sub, id, but, depth + 1)) return true;
            } else if (e.ino == id[1]) {
                var fb: [4200]u8 = undefined;
                const d = fdPath(fd, &fb) orelse return true;
                if (d.len + 1 + sub.len > fb.len) return true;
                fb[d.len] = '/';
                @memcpy(fb[d.len + 1 ..][0..sub.len], sub);
                const q = fb[0 .. d.len + 1 + sub.len];
                if (!std.mem.eql(u8, q, but) and std.meta.eql(fileId(q), @as(?[2]u64, id))) return true;
            }
        }
    }
}

fn isFolder(dir: i32, name: []const u8, listed_as: u8) ?bool {
    if (listed_as != linux.DT.UNKNOWN) return listed_as == linux.DT.DIR;
    var zb: [4200]u8 = undefined;
    var st: linux.Statx = undefined;
    return switch (linux.errno(linux.statx(dir, sys.z(&zb, name), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st))) {
        .SUCCESS => linux.S.ISDIR(st.mode),
        .NOENT => false,
        else => null,
    };
}

test "isFolder: the file itself is asked where the folder's list gives no type, and what cannot be told is null" {
    const here = linux.AT.FDCWD;
    const unsaid = linux.DT.UNKNOWN;
    try t.expectEqual(@as(?bool, true), isFolder(here, "/proc", unsaid));
    try t.expectEqual(@as(?bool, false), isFolder(here, "/proc/version", unsaid));
    try t.expectEqual(@as(?bool, false), isFolder(here, "/proc/self", unsaid));
    try t.expectEqual(@as(?bool, false), isFolder(here, "/proc/nothing-here", unsaid));
    try t.expectEqual(@as(?bool, null), isFolder(here, "/proc/version/below", unsaid));
    try t.expectEqual(@as(?bool, true), isFolder(here, "/proc/nothing-here", linux.DT.DIR));
    try t.expectEqual(@as(?bool, false), isFolder(here, "/proc/nothing-here", linux.DT.REG));
}

fn ownedBy(dir: i32, name: []const u8) bool {
    var zb: [4200]u8 = undefined;
    var st: linux.Statx = undefined;
    return linux.errno(linux.statx(dir, sys.z(&zb, name), linux.AT.SYMLINK_NOFOLLOW, .{ .UID = true }, &st)) == .SUCCESS and st.uid == linux.getuid();
}

/// `p`, in a place commands write, is locked, and no other session's either: not in a project (but the
/// home), /tmp or a cache.
pub fn lockedHere(p: []const u8) bool {
    var rb: [4096]u8 = undefined;
    const r = resolve(p, &rb);
    return lock_why.len == 0 and locked(r) and !common(r) and (!under(r, root) or std.mem.eql(u8, root, home));
}

/// AWL_MCP's `p` is a file, or nothing yet: not a folder, a device or a file of /proc or /sys,
/// which a mask would break (`>/dev/null`, the project) or the sandbox could not mount over.
pub fn plainFile(p: []const u8) bool {
    var rb: [4096]u8 = undefined;
    const r = resolve(p, &rb);
    const k = kindOf(r);
    return (k == 0 or k == linux.S.IFREG) and !under(r, "/proc") and !under(r, "/sys");
}

/// awl's own config folder (`cd`, resolved) may be hidden whole: it is not and does not hold the
/// project, the home, the session folder or a folder commands write, and is in no project other
/// than the home. Nothing in the sandbox reads it (awl and its subagents read it outside).
fn wholeOk(cd: []const u8) bool {
    if (cd.len < 2 or under(root, cd) or under(home, cd) or under(sessions, cd) or under(extra_rw, cd) or (under(cd, root) and !std.mem.eql(u8, root, home))) return false;
    for (mounts[0..n_mounts]) |m| if (m.rw and (under(m.real, cd) or under(m.at, cd))) return false;
    return true;
}

/// awl's config folder when it is hidden whole, from commands (options) and from read (hidden); "" when not.
fn wholeDir() []const u8 {
    const cd = std.fs.path.dirname(secrets_at[secrets.len + @intFromEnum(Own.mcp)]) orelse return "";
    return if (kindOf(cd) == linux.S.IFDIR and wholeOk(cd)) cd else "";
}

/// `p` holds secrets (the MCP config's tokens): hidden from commands and read, like `secrets`.
pub fn hideSecret(which: Own, p: []const u8) void {
    const i: usize = @intFromEnum(which);
    secrets_at[secrets.len + i] = resolve(p, &extra_secret_b[i]);
}
const caches = [_][]const u8{ "/.cache", "/.npm", "/.cargo/registry", "/go/pkg" };
/// In those, what the host runs later: the package sources (zig's build output too) that builds
/// outside the sandbox compile in, and pre-commit's hooks. Commands get a zig cache of their own and
/// see the others read-only (hostCaches; pre-commit runs from one); write and edit refuse all four.
const host_caches = [_][]const u8{ "/.cache/zig", "/.cache/pre-commit", "/.cargo/registry/src", "/go/pkg/mod" };
/// Read-only: toolchains that neither PATH nor a variable below leads to, two package caches, the
/// user's skills, and which configs mise trusts (else a trusted project's [env] stops every shim). Each names the part without credentials (~/.local/share/uv/credentials).
const tools = [_][]const u8{ "/.local/lib", "/.local/go", "/.local/share/mise", "/.local/state/mise", "/.local/share/uv/python", "/.local/share/uv/tools", "/.local/share/pipx", "/.local/share/gem/ruby", "/.gem/ruby", "/.rustup", "/.cargo/git", "/.m2/repository", "/.nuget/packages", "/.config/git/ignore", "/.config/git/attributes", "/.agents/skills" };
/// Mounted unless anything in it is named like a secret (plain): which versions mise's shims
/// run, and cargo's linker and registry mirrors.
const configs = [_][]const u8{ "/.config/mise/config.toml", "/.cargo/config.toml" };
/// Variables that say where a toolchain or its cache is (':'-separated); the part after '/' is
/// what is mounted of it.
const vars = [_][]const u8{ "RUSTUP_HOME", "CARGO_HOME/registry", "CARGO_HOME/git", "GOROOT", "GOPATH/pkg", "JAVA_HOME", "VIRTUAL_ENV", "CONDA_PREFIX", "NVM_DIR", "BUN_INSTALL", "VOLTA_HOME", "PNPM_HOME", "MISE_DATA_DIR", "PYTHONPATH", "NODE_PATH", "LD_LIBRARY_PATH", "PKG_CONFIG_PATH", "XDG_CACHE_HOME", "DENO_DIR" };

/// What the model sees of the home folder besides the project, and the writable places anywhere:
/// one list for the sandbox's mounts (options) and for read, write and edit (hidden, writable).
const Mount = struct {
    at: []const u8, // where commands see it
    real: []const u8, // what is mounted there, links resolved
    rw: bool,
    named: bool, // by AWL_SANDBOX_HOME: shown even when it is one of `secrets`
};
var mounts: [128]Mount = undefined;
var n_mounts: usize = 0;
var mounts_b: [131072]u8 = undefined; // (all of secrets_at fits, whatever the length of the paths)
var mounts_used: usize = 0;

fn keepPath(p: []const u8) ?[]const u8 {
    if (mounts_used + p.len > mounts_b.len) return null;
    defer mounts_used += p.len;
    @memcpy(mounts_b[mounts_used..][0..p.len], p);
    return mounts_b[mounts_used..][0..p.len];
}

/// Add `path` to `mounts`. What does not fit the list stays hidden.
fn mount(path: []const u8, how: enum { ro, rw, named }) void {
    const p = std.mem.trimEnd(u8, path, "/");
    if (p.len == 0 or p[0] != '/' or n_mounts == mounts.len) return;
    var rb: [4096]u8 = undefined;
    const real = resolve(p, &rb);
    const in_home = under(p, home);
    if (how != .rw and !in_home and !under(real, home)) return; // outside the home: visible anyway
    // Found through PATH or a variable: never the home itself, the project or a secret.
    if (how == .ro and (!closed or under(home, p) or under(home, real) or under(real, root) or secret(p) or secret(real))) return;
    // In a place commands write it is there already, and a link out of it can be a command's work:
    // followed, it would open what an earlier session chose. (A known secret may still be named.)
    const unmask = how == .named and inSecrets(real);
    for ([_][]const u8{ root, "/tmp" }) |w| if (under(p, w) and !(unmask and under(real, w))) return;
    var at = if (closed and in_home) p else real;
    for (mounts[0..n_mounts]) |*m| {
        if (under(p, m.at)) {
            if (m.rw and !(unmask and under(real, m.real))) return;
            if (how == .ro and under(real, m.real)) return;
            at = real; // a link in a folder that is there: bubblewrap does not mount on links
        } else if (under(m.at, p)) m.at = m.real; // (the same, for one added before)
    }
    mounts[n_mounts] = .{ .real = keepPath(real) orelse return, .at = keepPath(at) orelse return, .rw = how == .rw, .named = how == .named };
    n_mounts += 1;
}

/// A list entry that is used nowhere, and why: said once, on stderr.
fn ignored(name: []const u8, e: []const u8, why: []const u8) void {
    if (@import("builtin").is_test or judging) return; // (the test runner fails a test that writes to stderr)
    var wb: [4400]u8 = undefined;
    tell(std.fmt.bufPrint(&wb, "{s}: {s} {s}; ignored", .{ name, e, why }) catch return);
}

noinline fn tell(why: []const u8) void {
    for ([_][]const u8{ "awl: ", @import("fit.zig").row(why, std.math.maxInt(usize)), "\n" }) |s| sys.show(sys.stderr, s);
}

/// AWL_SANDBOX_HIDE=path:path: paths in the project, kept as named (the links on the way signed and
/// checked before each command: hideProblem; where the one link leads listed too). "~" is not
/// expanded, as in AWL_SANDBOX_WRITE and AWL_SANDBOX_HOME. Never part of the list: an entry that starts
/// with "~", holds the project or the session folder (it would hide what the sandbox mounts in it), is
/// outside the project or reached through a link that leads outside it (a link there a command could
/// repoint, unsigned), or does not fit is why (awl exits 2); one in another is that one. null: all in.
pub fn findHidden(why: []u8) ?[]const u8 {
    hide_n = 0;
    var used: usize = 0;
    var it = std.mem.splitScalar(u8, sys.getenv("AWL_SANDBOX_HIDE") orelse "", ':');
    while (it.next()) |e| {
        if (e.len == 0) continue;
        if (hide.len == 0) {
            const rc = linux.mmap(null, @sizeOf(HideMem), .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
            if (linux.errno(rc) != .SUCCESS) return hideBad(why, e, &.{"has no room: awl could not map memory for the list"});
            hide_mem = @ptrFromInt(rc);
            hide, hide_ids, hide_links, hide_b = .{ &hide_mem.paths, &hide_mem.ids, &hide_mem.links, &hide_mem.b };
        }
        if (hideEntry(e, why, &used)) |bad| return bad;
    }
    for (hide_ids[0..hide_n], hide_links[0..hide_n], hide[0..hide_n]) |*x, *l, h| {
        x.* = .{ 0, 0 };
        l.* = linkSig(h);
    }
    noteIds();
    const p = hideProblem() orelse return null; // a link or a second name in a hidden folder, a hard-linked file
    hide_n = 0;
    var w: std.Io.Writer = .fixed(why);
    w.writeAll(p) catch {};
    w.writeAll("; awl does not start until then") catch {};
    return w.buffered();
}

/// One entry of AWL_SANDBOX_HIDE into the list (findHidden); why it cannot be, or null. Out of line:
/// its buffers stay off the stack when the setting is unset (awl starts in 4 MB: tests/check.sh).
noinline fn hideEntry(e: []const u8, why: []u8, used: *usize) ?[]const u8 {
    if (e[0] == '~') return hideBad(why, e, &.{"starts with ~, which is not expanded (give the path in the project)"});
    var ab: [8300]u8 = undefined;
    var lb: [4096]u8 = undefined;
    const lex = normalize(absolute(e, if (root.len > 0) root else "/", &ab), "/", &lb);
    var sb: [4096]u8 = undefined;
    const ses = if (sessions.len > 0) resolve(sessions, &sb) else "";
    if (under(root, lex) or under(ses, lex)) return hideBad(why, e, &.{"holds the project or awl's session folder"});
    if (!under(lex, root)) return hideBad(why, e, &.{"is outside the project: only files in it can be hidden (commands cannot see your home anyway, but can read /tmp)"});
    if (kindOf(lex) == 0) return hideBad(why, e, &.{"is not there: create it first, even empty (touch it, or mkdir it), so that commands cannot make it"});
    if (linkSig(lex) != 0) { // the user's link: where it leads is hidden too
        var tb: [4096]u8 = undefined;
        const w = walkLinks(lex, &tb);
        const to = w.path;
        if (w.bad) return hideBad(why, e, &.{ "is reached through the link ", to, ", which leads on through another link or a \"..\": make it point straight at its file" });
        if (under(root, to) or under(ses, to)) return hideBad(why, e, &.{"leads to the project or awl's session folder"});
        if (!under(to, root)) return hideBad(why, e, &.{ "leads outside the project (", to, ")" });
        if (kindOf(to) == 0) return hideBad(why, e, &.{ "leads to ", to, ", which is not there: create it first, even empty" });
        if (!addHidden(to, used)) return hideBad(why, e, &.{"does not fit (at most 32 paths, 8 KB in all)"});
    }
    if (!addHidden(lex, used)) return hideBad(why, e, &.{"does not fit (at most 32 paths, 8 KB in all)"});
    return null;
}

/// Where `p` leads, each link met followed (`bad` false); or (`bad` true) the link on the way that is
/// not the only one met, or whose text has a ".." in it (`.env -> sub/../real.env`): the user's link is
/// signed (linkSig) and the folders above it pinned, but a second link, or a folder before a "..", a
/// command could swap, the first link's text unchanged.
const Walk = struct { bad: bool, path: []const u8 };
noinline fn walkLinks(p: []const u8, out: []u8) Walk {
    var cur: [4096]u8 = undefined;
    var n: usize = @min(p.len, cur.len);
    @memcpy(cur[0..n], p[0..n]);
    var hops: usize = 0;
    var i: usize = 1;
    while (i <= n) : (i += 1) if (i == n or cur[i] == '/') {
        if (kindOf(cur[0..i]) != linux.S.IFLNK) continue;
        var zb: [4200]u8 = undefined;
        var lb: [4096]u8 = undefined;
        const rc = linux.readlink(sys.z(&zb, cur[0..i]), &lb, lb.len);
        if (linux.errno(rc) != .SUCCESS) break;
        const text = lb[0..rc];
        var parts = std.mem.splitScalar(u8, text, '/');
        hops += 1;
        while (parts.next()) |c| if (std.mem.eql(u8, c, "..") or hops > 1) {
            const k = @min(i, out.len);
            @memcpy(out[0..k], cur[0..k]);
            return .{ .bad = true, .path = out[0..k] };
        };
        // go on from where it points: the rest of the path after it
        var ab: [8300]u8 = undefined;
        var nb: [4096]u8 = undefined;
        const to = normalize(absolute(text, std.fs.path.dirname(cur[0..i]) orelse "/", &ab), "/", &nb);
        var tb: [4096]u8 = undefined;
        const joined = std.fmt.bufPrint(&tb, "{s}{s}", .{ to, cur[i..n] }) catch break;
        n = joined.len;
        @memcpy(cur[0..n], joined);
        i = 0;
    };
    const k = @min(n, out.len);
    @memcpy(out[0..k], cur[0..k]);
    return .{ .bad = false, .path = out[0..k] };
}

/// Store `p` in the list unless one listed holds it (one it holds goes). false: no room.
fn addHidden(p: []const u8, used: *usize) bool {
    var i: usize = 0;
    while (i < hide_n) if (under(p, hide[i])) {
        return true;
    } else if (under(hide[i], p)) { // a folder around one listed before: that one goes
        hide_n -= 1;
        std.mem.copyForwards([]const u8, hide[i..hide_n], hide[i + 1 .. hide_n + 1]);
    } else {
        i += 1;
    };
    if (hide_n == hide.len or used.* + p.len > hide_b.len) return false;
    @memcpy(hide_b[used.*..][0..p.len], p);
    hide[hide_n] = hide_b[used.*..][0..p.len];
    hide_n += 1;
    used.* += p.len;
    return true;
}

/// The symbolic links on the way to `h` and at its end, each with where it points; 0: none.
fn linkSig(h: []const u8) u64 {
    var w = std.hash.Wyhash.init(0);
    var any = false;
    var i: usize = 1;
    while (i <= h.len) : (i += 1) if (i == h.len or h[i] == '/') {
        if (kindOf(h[0..i]) != linux.S.IFLNK) continue; // (one not there: nothing below it is)
        var zb: [4200]u8 = undefined;
        var lb: [4096]u8 = undefined;
        const rc = linux.readlink(sys.z(&zb, h[0..i]), &lb, lb.len);
        w.update(h[0..i]);
        if (linux.errno(rc) == .SUCCESS) w.update(lb[0..rc]);
        any = true;
    };
    return if (any) w.final() | 1 else 0;
}

fn hideBad(why: []u8, e: []const u8, what: []const []const u8) []const u8 {
    hide_n = 0;
    var w: std.Io.Writer = .fixed(why);
    say(&w, &.{ e, " " });
    for (what) |x| w.writeAll(x) catch {};
    w.writeAll("; awl does not start with part of the list") catch {};
    return w.buffered();
}

/// Why no command may run while the hidden paths are as they are now, or null: each problem. A link
/// at a hidden path or on the way to it made or changed since awl started (a command could plant one
/// where the user will write, and read it under the name it points from, past every mount), or a
/// second name (hard link) of a hidden file. The user's own links from before awl started are fine:
/// where they lead is hidden too (findHidden).
pub fn hideProblem() ?[]const u8 {
    return if (hide_n == 0) null else hideProblems();
}

noinline fn hideProblems() ?[]const u8 { // (out of line: see hideEntry)
    var w: std.Io.Writer = .fixed(&hide_mem.problem);
    for (hide[0..hide_n], hide_links[0..hide_n]) |h, was| {
        if (kindOf(h) == 0) { // (a command can make nothing there then)
            say(&w, &.{ h, " is hidden but no longer there. No command runs until it is back, or awl starts again" });
            continue;
        }
        const now = linkSig(h);
        if (now == 0 and was != 0) {
            say(&w, &.{ "a symbolic link on the way to ", h, " that was there when awl started was removed or replaced. No command runs until the user puts it back or starts awl again" });
        } else if (now != was) {
            var i: usize = 1;
            while (i < h.len and !(h[i] == '/' and kindOf(h[0..i]) == linux.S.IFLNK)) i += 1;
            const q = h[0..i];
            say(&w, &.{ q, " is a symbolic link", if (i < h.len) " on the way to " else "", if (i < h.len) h else "", " made or changed since awl started: a command could read the hidden path through it. No command runs until the user removes it (rm ", q, ") or starts awl again" });
        }
        var pb: [4096]u8 = undefined;
        var count: usize = 0;
        if (h.len < pb.len) {
            @memcpy(pb[0..h.len], h);
            if (!walkHidden(linux.AT.FDCWD, h, &pb, h.len, 0, &count, &w)) {
                if (count > 10000) say(&w, &.{ h, " has more than 10000 entries, or folders 32 deep. No command runs until the user hides less" });
                break;
            }
        }
    }
    return if (w.end == 0) null else w.buffered();
}

/// One problem more in `w` (what fits).
fn say(w: *std.Io.Writer, parts: []const []const u8) void {
    _ = put(w, &.{if (w.end > 0) "; AWL_SANDBOX_HIDE: " else "AWL_SANDBOX_HIDE: "});
    _ = put(w, parts);
}
/// false: not all of it fit.
fn put(w: *std.Io.Writer, parts: []const []const u8) bool {
    for (parts) |x| w.writeAll(x) catch return false;
    return true;
}

fn walkFailed(w: *std.Io.Writer, p: []const u8) bool {
    say(w, &.{ p, " cannot be read. No command runs until the user hides less" });
    return false;
}

/// Said in `w`: `name` (in `dfd`, its path pb[0..n]) or what is under it, if a command could read it
/// under another name: a symbolic link in a hidden folder, or a file with a second name (hard link).
/// false: stop, past the cap (10000 entries, 32 folders deep: the caller says so) or not read (said): fail closed.
fn walkHidden(dfd: i32, name: []const u8, pb: *[4096]u8, n: usize, depth: usize, count: *usize, w: *std.Io.Writer) bool {
    const p = pb[0..n];
    var zb: [4200]u8 = undefined;
    var st: linux.Statx = undefined;
    count.* += 1;
    if (count.* > 10000 or depth > 32) {
        count.* = std.math.maxInt(usize); // (said by the caller, of the hidden folder)
        return false;
    }
    if (linux.errno(linux.statx(dfd, sys.z(&zb, name), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .NLINK = true }, &st)) != .SUCCESS) return walkFailed(w, p);
    if ((depth > 0 and linux.S.ISLNK(st.mode)) or (linux.S.ISREG(st.mode) and st.nlink > 1))
        say(w, &.{ p, if (linux.S.ISLNK(st.mode)) " in a hidden folder is a symbolic link" else " has another name (hard link)", ": a command could read it under another name. No command runs until the user removes it" });
    if (!linux.S.ISDIR(st.mode)) return true;
    const rc = linux.openat(dfd, sys.z(&zb, name), .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return walkFailed(w, p);
    const fd: i32 = @intCast(rc);
    defer sys.close(fd);
    var b: [2048]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(fd, &b, b.len)) catch return walkFailed(w, p);
        if (got == 0) return true;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            off += e.reclen;
            const sub = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&e.name)), 0);
            if (std.mem.eql(u8, sub, ".") or std.mem.eql(u8, sub, "..")) continue;
            const m = n + 1 + sub.len;
            if (m > pb.len) return walkFailed(w, p);
            pb[n] = '/';
            @memcpy(pb[n + 1 .. m], sub);
            if (!walkHidden(fd, sub, pb, m, depth + 1, count, w)) return false;
        }
    }
}

/// `abs` (absolute, or relative to the working directory) is, or is in, a path AWL_SANDBOX_HIDE
/// names, links resolved. Whether or not the sandbox is on.
pub fn userHidden(abs: []const u8) bool {
    if (hide_n == 0) return false;
    var cb: [4096]u8 = undefined;
    const rc = linux.getcwd(&cb, cb.len);
    var ab: [8300]u8 = undefined;
    var rb: [4096]u8 = undefined;
    return inHide(resolve(absolute(abs, if (linux.errno(rc) == .SUCCESS) std.mem.sliceTo(&cb, 0) else "/", &ab), &rb));
}

pub fn heldBack(abs: []const u8) bool {
    var rb: [4096]u8 = undefined;
    const p = resolve(abs, &rb);
    return userHidden(abs) or ownFile(p) or (enforce and ownRule(p));
}

fn inHide(p: []const u8) bool {
    for (hide[0..hide_n]) |h| if (under(p, h)) return true;
    // and where a link at a hidden path, or on the way to it, leads (hideProblem stops commands then)
    for (hide[0..hide_n]) |h| {
        var rb: [4096]u8 = undefined;
        const r = resolve(h, &rb);
        if (!std.mem.eql(u8, r, h) and !std.mem.eql(u8, r, "/nonexistent") and under(p, r)) return true;
    }
    // the same file under another name (a folder around it moved by other means)
    var i: usize = 1;
    while (i <= p.len) : (i += 1) if (i == p.len or p[i] == '/') {
        const id = fileId(p[0..i]) orelse return false; // (nothing below it is there either)
        for (hide_ids[0..hide_n]) |x| if (x[1] != 0 and x[0] == id[0] and x[1] == id[1]) return true;
    };
    return false;
}

/// Device and inode of `p`, no link followed; null when it is not there.
fn fileId(p: []const u8) ?[2]u64 {
    var zb: [4200]u8 = undefined;
    var st: linux.Statx = undefined;
    if (p.len >= zb.len or linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, p), linux.AT.SYMLINK_NOFOLLOW, .{ .INO = true }, &st)) != .SUCCESS) return null;
    return .{ (@as(u64, st.dev_major) << 32) | st.dev_minor, st.ino };
}

/// Remember which file each hidden path is now (hide_ids); one not there keeps what it was.
fn noteIds() void {
    for (hide[0..hide_n], hide_ids[0..hide_n]) |h, *x| if (fileId(h)) |id| {
        x.* = id;
    };
}

/// The links the user had on the way to hidden paths when awl started, and where each leads
/// (hidden too): said at the start, so that one a model planted in an earlier session is seen.
pub fn hideLinks() []const u8 {
    return if (hide_n == 0) "" else linksFollowed();
}

noinline fn linksFollowed() []const u8 { // (out of line: see hideEntry)
    var w: std.Io.Writer = .fixed(&hide_mem.followed);
    for (hide[0..hide_n], hide_links[0..hide_n]) |h, l| if (l != 0) {
        var tb: [4096]u8 = undefined;
        const to = walkLinks(h, &tb).path;
        if (!put(&w, &.{ if (w.end > 0) ", " else "AWL_SANDBOX_HIDE: links followed (where they lead is hidden too): ", inProject(h), " leads to ", inProject(to) })) break;
    };
    return w.buffered();
}

fn inProject(p: []const u8) []const u8 {
    return if (p.len > root.len + 1 and under(p, root)) p[root.len + 1 ..] else p;
}

/// A warning for the user when git tracks a hidden path, or would add it (untracked, not ignored);
/// "" when not. In the sandbox git meets a device there: `git add -A`, `commit -a`, `stash` and
/// `reset --hard` fail on it, and its committed bytes are in the repository's history anyway.
var hide_git: []const u8 = "";

pub fn hiddenInGit() []const u8 {
    return hide_git;
}

/// git ls-files of the hidden paths in the project (tracked, and untracked but not ignored), run
/// outside the sandbox as the user would (no fsmonitor): the first one named, as a warning.
fn gitKnows() []const u8 {
    var args: [hide_max + 16:null]?[*:0]const u8 = @splat(null);
    const head = [_][*:0]const u8{ "/usr/bin/git", "-c", "core.fsmonitor=false", "--no-optional-locks", "-C", root_z(), "ls-files", "-z", "-t", "-c", "-o", "--directory", "--exclude-standard", "--" };
    for (head, 0..) |x, i| args[i] = x;
    var n: usize = head.len;
    var lb: [8192 + hide_max * 11]u8 = undefined; // each ":(literal)<path>\0", in hide_b's room
    var used: usize = 0;
    // (not one reached through a link: git keeps the link, and where it leads is listed itself)
    for (hide[0..hide_n], hide_links[0..hide_n]) |h, l| if (l == 0 and h.len > root.len + 1 and under(h, root)) {
        const a = std.fmt.bufPrintZ(lb[used..], ":(literal){s}", .{h[root.len + 1 ..]}) catch continue;
        args[n] = a.ptr;
        used += a.len + 1;
        n += 1;
    };
    if (n == head.len) return "";
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return "";
    const pid_rc = linux.fork();
    if (pid_rc == 0) {
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        _ = linux.dup2(@intCast(devnull), 0);
        _ = linux.dup2(p[1], 1);
        _ = linux.dup2(@intCast(devnull), 2);
        sys.unblockAll();
        var env: [1024]?[*:0]const u8 = undefined;
        _ = linux.execve(args[0].?, &args, sys.gitEnvp(sys.envp, &env));
        linux.exit_group(127);
    }
    sys.close(p[1]);
    defer sys.close(p[0]);
    if (linux.errno(pid_rc) != .SUCCESS) return "";
    var ob: [4096]u8 = undefined;
    var got: usize = 0;
    while (got < ob.len) {
        const k = sys.read(p[0], ob[got..]) catch break;
        if (k == 0) break;
        got += k;
    }
    var rest: [512]u8 = undefined; // the rest unread, so git is not left blocked on the pipe
    while ((sys.read(p[0], &rest) catch 0) > 0) {}
    var status: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid_rc), &status, 0, null)) == .INTR) {}
    // "H path" tracked, "? path" untracked and not ignored
    var tb: [300]u8 = undefined;
    var ub: [300]u8 = undefined;
    var tw: std.Io.Writer = .fixed(&tb);
    var uw: std.Io.Writer = .fixed(&ub);
    var names = std.mem.splitScalar(u8, ob[0..got], 0);
    while (names.next()) |x| if (x.len > 2) {
        addName(if (x[0] == '?') &uw else &tw, x[2..]);
    };
    if (tw.end + uw.end == 0) return "";
    var hw: std.Io.Writer = .fixed(&hide_mem.git);
    hw.writeAll("AWL_SANDBOX_HIDE: ") catch {};
    if (tw.end > 0) _ = put(&hw, &.{ "git tracks ", tw.buffered(), ": its history is readable. " });
    if (uw.end > 0) _ = put(&hw, &.{ uw.buffered(), if (std.mem.indexOf(u8, uw.buffered(), ", ") == null) " is" else " are", " not in .gitignore. " });
    hw.writeAll("git add -A, commit -a, stash and reset --hard fail on a hidden path in the sandbox: list it in .gitignore") catch {};
    return hw.buffered();
}

fn addName(w: *std.Io.Writer, name: []const u8) void {
    const more = ", ...";
    if (w.end == w.buffer.len and std.mem.endsWith(u8, w.buffered(), more)) return;
    const whole_names = w.end;
    if (put(w, &.{ if (w.end > 0) ", " else "", name })) return;
    var room = w.buffer.len - more.len;
    while (room > 0 and w.buffer[room] & 0xc0 == 0x80) room -= 1;
    const fits = whole_names > 0 and whole_names <= room;
    w.end = if (fits) whole_names else std.mem.lastIndexOf(u8, w.buffer[0..room], ", ") orelse room;
    w.writeAll(more) catch {};
    w.buffer = w.buffer[0..w.end];
}

test "a list of names too long for its room ends with ', ...' after a whole name, and takes no more" {
    var b: [20]u8 = undefined;
    var w: std.Io.Writer = .fixed(&b);
    for ([_][]const u8{ "one", "two", "three-does-not-fit", "4", "five" }) |x| addName(&w, x);
    try t.expectEqualStrings("one, two, ...", w.buffered());
    w = .fixed(&b);
    for ([_][]const u8{ "one", "sixteen-in-all" }) |x| addName(&w, x);
    try t.expectEqualStrings("one, sixteen-in-all", w.buffered());
    addName(&w, "x");
    try t.expectEqualStrings("one, ...", w.buffered());
    w = .fixed(&b);
    addName(&w, "a-name-longer-than-the-room");
    try t.expectEqualStrings("a-name-longer-t, ...", w.buffered());
    w = .fixed(&b);
    addName(&w, "fourteen-bytes\u{e4}\u{e4}\u{e4}\u{e4}");
    try t.expectEqualStrings("fourteen-bytes, ...", w.buffered());
}

/// How many paths AWL_SANDBOX_HIDE hides (the welcome note, the system prompt), and which.
pub fn hiddenPaths() []const []const u8 {
    return hide[0..hide_n];
}

/// The files and folders AWL_SANDBOX_HIDE names, as they are now: which file each is (device and
/// inode, no link followed; nothing for one that is not there).
fn hideSum() u64 {
    var h = std.hash.Wyhash.init(0);
    for (hide[0..hide_n]) |p| {
        const id: [2]u64 = fileId(p) orelse .{ 0, 0 };
        h.update(std.mem.asBytes(&id));
    }
    return h.final();
}

/// Mask the hidden paths that commands would see: at their own path and where a mount shows them.
/// A path reached through a link is left alone: where the link led when awl started is listed (and
/// masked) itself, and one made since stops commands (hideProblem).
fn maskHidden(a: *Args) void {
    var pb: [4200]u8 = undefined;
    for (hide[0..hide_n], hide_links[0..hide_n]) |h, l| {
        const k = kindOf(h);
        if (k == 0 or l != 0 or k == linux.S.IFLNK or ruleHidden(h)) continue; // (a link: where it leads is listed)
        const own = ownPath(h);
        if (own) hideAt(a, h, h, k);
        for (mounts[0..n_mounts]) |m| if (under(h, m.real)) {
            const at = std.fmt.bufPrint(&pb, "{s}{s}", .{ m.at, h[m.real.len..] }) catch continue;
            if (!(own and std.mem.eql(u8, at, h))) hideAt(a, h, at, k);
        };
    }
}

fn hideAt(a: *Args, p: []const u8, at: []const u8, kind: u32) void {
    a.mask(p, at);
    if (kind == linux.S.IFDIR) a.addAll(&.{ "--remount-ro", a.zs.z(at) });
}

/// Before the masks: every folder above a hidden path that commands could rename a mount point,
/// so that the path stays where read and write refuse it.
/// (A folder on the way renamed and made again would also leave the watcher watching the old one.)
/// One reached through a link: the folders above the first link on the way (where the link leads is
/// listed and pinned itself; the link is checked before each command, and a mount cannot go on it).
fn pinHidden(a: *Args, rw: [*:0]const u8) void {
    for (hide[0..hide_n], hide_links[0..hide_n]) |h, l| {
        if (ruleHidden(h)) continue;
        var i: usize = h.len;
        if (l != 0) {
            i = 1;
            while (i < h.len and !(h[i] == '/' and kindOf(h[0..i]) == linux.S.IFLNK)) i += 1;
        }
        pinParents(a, rw, h[0..i]); // (h itself, or its first link: the folders above it)
    }
}

/// Commands see `s` (resolved) at its own path: the home is open, or it is outside the home or in the project.
fn ownPath(s: []const u8) bool {
    return !closed or !under(s, home) or under(s, root);
}

fn mountList(list: []const u8, sub: []const u8, how: @EnumLiteral()) void {
    var it = std.mem.splitScalar(u8, list, ':');
    var pb: [4200]u8 = undefined;
    while (it.next()) |e| if (e.len > 0) mount(std.fmt.bufPrint(&pb, "{s}{s}", .{ e, sub }) catch continue, how);
}

fn findMounts() void {
    n_mounts = 0;
    mounts_used = 0;
    var pb: [4200]u8 = undefined;
    for (secrets, secrets_at[0..secrets.len]) |c, *at| {
        at.* = "";
        if (home.len == 0) continue;
        const p = inHome(&pb, c) orelse continue;
        var rb: [4096]u8 = undefined;
        const real = resolve(p, &rb);
        // a link to the home or to a folder around the project would hide those
        if (std.mem.eql(u8, p, real) or !(under(home, real) or under(root, real))) at.* = keepPath(real) orelse "";
    }
    const write = sys.getenv("AWL_SANDBOX_WRITE") orelse "";
    const show = sys.getenv("AWL_SANDBOX_HOME") orelse "";
    closed = home.len > 1 and !under(home, root) and !under(home, "/tmp");
    // An entry that is not absolute is used nowhere: resolved against the cwd, ".." from ~/proj
    // would open the whole home, while mount() ignores it ("~/x" is not expanded either).
    for ([_][]const u8{ write, show }, [_][]const u8{ "AWL_SANDBOX_WRITE", "AWL_SANDBOX_HOME" }) |list, name| {
        var it = std.mem.splitScalar(u8, list, ':');
        var rb: [4096]u8 = undefined;
        while (it.next()) |e| if (e.len > 0 and e[0] != '/') {
            ignored(name, e, "is not an absolute path");
        } else if (e.len > 0 and under(home, resolve(e, &rb))) {
            closed = false;
        };
    }
    mountList(write, "", .rw); // first: a cache in one of these is such a place's link, too
    if (home.len > 0) for (caches) |c| mount(inHome(&pb, c) orelse continue, .rw);
    mountList(show, "", .named);
    if (!closed) return;
    for (tools) |c| mount(inHome(&pb, c) orelse continue, .ro);
    for (configs) |c| {
        const p = inHome(&pb, c) orelse continue;
        if (plain(p)) mount(p, .ro);
    }
    for (vars) |v| {
        const cut = std.mem.indexOfScalar(u8, v, '/') orelse v.len;
        mountList(sys.getenv(v[0..cut]) orelse continue, v[cut..], .ro);
    }
    // Every folder on PATH. One named bin has its libraries in the lib beside it; one named shims
    // belongs to a version manager (pyenv, asdf), which needs all of its folder. Never all of
    // the folder around a bin: ~/.tool/bin is often next to ~/.tool/auth.json.
    const path = sys.getenv("PATH") orelse "";
    mountList(path, "", .ro);
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |e| {
        const name = std.fs.path.basename(e);
        const dir = std.fs.path.dirname(e) orelse continue;
        if (std.mem.eql(u8, name, "shims")) mount(dir, .ro);
        if (std.mem.eql(u8, name, "bin") and !std.mem.eql(u8, dir, home)) mount(std.fmt.bufPrint(&pb, "{s}/lib", .{dir}) catch continue, .ro);
    }
}

/// A skill the system prompt lists (skills.zig): the user's own may be a link to elsewhere in the
/// home. (One of the project's is refused like any path through the project.)
pub fn showSkill(dir: []const u8) void {
    mount(dir, .ro);
}

/// Nothing in this file is named like a secret (secretName): a key, a table, an inline table or
/// a comment. A file too long to check is not plain.
fn plain(p: []const u8) bool {
    var b: [16384]u8 = undefined;
    const text = sys.readFile(p, &b) catch return false;
    return text.len < b.len and !secretName(text);
}

/// `p` (resolved) is the project, its git folder or in `mounts`.
fn shown(p: []const u8) bool {
    if (under(p, root) or under(p, gitdir)) return true;
    for (mounts[0..n_mounts]) |m| if (under(p, m.real) or under(p, m.at)) return true;
    return false;
}

/// Why `hidden` says no, for the model and the user.
/// The hint names the path as given, never where its links lead: that would show the model a
/// name in the hidden home.
pub fn whyHidden(abs: []const u8, buf: []u8) []const u8 {
    var rb: [4096]u8 = undefined;
    const p = resolve(abs, &rb);
    var nb: [4096]u8 = undefined;
    if (inHide(p)) return "is hidden by AWL_SANDBOX_HIDE: the user keeps it from the model. Do without it, or ask the user";
    if (closed and under(p, home) and !secret(p) and !inSessions(p)) return std.fmt.bufPrint(buf, "is hidden: of the home folder, the model sees only the project, toolchains and caches. The user can show it by starting awl with AWL_SANDBOX_HOME={s}", .{normalize(abs, "/", &nb)}) catch "is hidden: it is in the home folder";
    return "is hidden from the model (secrets, other processes, the user's sockets)";
}

/// Project paths that shape what runs outside the sandbox or what the next session is told:
/// read-only to commands; write/edit need the user's approval every time.
/// "/.git/..." is in `gitdir`, wherever that is.
/// /HEAD: with .git/HEAD removed, git takes a project folder that has one for a bare repository
/// and reads the config next to it. That one is only moved aside (made), never read-only.
/// mise's configs: their hooks and [env] run in the user's shell at every prompt once the path is trusted.
/// SYSTEM.md and APPEND_SYSTEM.md only where the project is awl's config folder (in_config): elsewhere they are
/// a project's own files, and the user's are locked (lockPrompts).
pub const guarded = [_][]const u8{ "/.git", "/.git/config", "/.git/config.worktree", "/.git/hooks", "/.git/commondir", "/HEAD", "/AGENTS.md", "/GEMINI.md", "/.agents", "/mise.toml", "/.mise.toml", "/mise.local.toml", "/.mise.local.toml", "/.mise", "/.config/mise", "/.config/mise.toml", "/.config/mise.local.toml", "/.claude/settings.json", "/.claude/settings.local.json", "/.mcp.json", "/.vscode/tasks.json", "/.zed/settings.json", "/.zed/tasks.json", "/.envrc", "/.cursor/mcp.json", "/.cursor/hooks.json", "/.gemini/settings.json", "/.codex/config.toml", "/.codex/hooks.json", "/.devcontainer/devcontainer.json", "/.devcontainer.json", "/SYSTEM.md", "/APPEND_SYSTEM.md" };
/// The project is awl's config folder: this run's, that of a run without XDG_CONFIG_HOME.
var in_config: [2]bool = .{ false, false };
/// Guarded paths that did not exist when awl started. Nothing can be mounted over a path that
/// is not there (a placeholder would leave empty files in the project), so a command can
/// create one: sweepGuarded moves it aside after every tool call.
var absent = [_]bool{false} ** guarded.len;
/// Guarded paths that were there once in this session: the user's. One that is gone since (`away`: a branch
/// without it, a stash, an editor's save, a removal) and comes back is never moved. If nothing of the
/// model's could have made it, that is all; else awl cannot tell who did, says so, and starts the next sandbox
/// with it read-only.
var had = [_]bool{false} ** guarded.len;
var away = [_]bool{false} ** guarded.len;
/// No guarded path was left by a command at the last look, and nothing of the model's has run since: one that
/// is there now is the user's (adopt).
var quiet = true;
/// A guarded path is there that the running sandbox does not have read-only: ready() starts another.
var stale = false;
/// Guarded paths that are symbolic links: what each says ("" when it is not a link). Each is a mount
/// point itself (pinLinks), so only the user can change it. Not in Docker: there awl keeps what it finds
/// and says so.
var links: [guarded.len][]const u8 = @splat("");
var links_b: [2048]u8 = undefined;
var folder_links = [_]u64{no_link} ** guarded.len;

/// The git folder that commands may write and the host's git trusts. The rule: a file in it that
/// names a config, hooks or another git folder is read-only to commands (one that does not exist
/// is moved aside when a command makes it), and no folder on the
/// way to such a file can be renamed. That is config, hooks and commondir here, and commondir
/// and config.worktree of every linked worktree outside the writable places (options).
/// It is the project's .git; the folder a .git link points at, when commands may write there;
/// for a linked worktree the main repository's, which git needs to commit (linkedGit). "" for
/// no repository, and for one that commands cannot write anyway.
var gitdir_b: [4096]u8 = undefined;
pub var gitdir: []const u8 = "";

/// AWL_SANDBOX_HIDE read (an entry that cannot be used: awl exits 2). Out of line, as hideNotes: setup
/// is inlined into main, whose whole frame awl needs before it can panic in 4 MB (tests/check.sh).
noinline fn hideStart() void {
    if (judging) return;
    var wb: [4400]u8 = undefined;
    if (findHidden(&wb)) |why| { // the tools refuse these with or without the sandbox
        tell(why);
        linux.exit_group(2);
    }
}

/// What the user should know at the start: the links followed, git and the hidden paths, a link problem.
noinline fn hideNotes(repo: bool) void {
    hide_git = if (repo) gitKnows() else "";
    for ([_][]const u8{ hideLinks(), hide_git }) |m| if (m.len > 0) {
        tell(m);
    };
    if (on) if (hideProblem()) |why| {
        tell(why);
    };
}

pub var paths_only = false; // `awl quota`: what commands could write matters, and none runs
var judging = false;

pub noinline fn judge(project_root: []const u8) void {
    paths_only = true;
    judging = true;
    defer paths_only = false;
    defer judging = false;
    setup(project_root);
}

pub fn setup(project_root: []const u8) void {
    // $HOME is compared with resolved paths and handed to bwrap, so it is resolved too: a home
    // that is a symlink (/home -> /var/home) or ends in "/" would otherwise hide nothing from read.
    const h = sys.getenv("HOME") orelse "";
    home = if (h.len > 0 and h[0] == '/') resolve(h, &home_b) else "";
    if (kindOf(home) != linux.S.IFDIR) home = ""; // a service user's /nonexistent: nothing there to hide
    const mode = sys.getenv("AWL_SANDBOX") orelse "on";
    chosen = if (sys.getenv("AWL_SANDBOX")) |v| v.len > 0 else false;
    enforce = !std.mem.eql(u8, mode, "off");
    backend = if (std.mem.eql(u8, mode, "docker")) .docker else .bwrap;
    if (backend == .docker and !paths_only) dockerSetup();
    on = enforce and if (backend == .docker) docker.cli.len > 0 else sys.exists(bwrap);
    missing = enforce and !on;
    no_net = std.mem.eql(u8, sys.getenv("AWL_NETWORK") orelse "", "off");
    net = !no_net and std.mem.eql(u8, sys.getenv("AWL_SANDBOX_NET") orelse "off", "on");
    const n = @min(project_root.len, root_b.len);
    @memcpy(root_b[0..n], project_root[0..n]);
    root = root_b[0..n];
    sessions = session.dirPath(&sessions_b) orelse "";
    keep_sockets = sys.getenv("AWL_SANDBOX_SOCKETS") orelse "";
    hideStart();
    if (hide_n > 0 and !enforce) sys.writeAll(sys.stderr, "awl: AWL_SANDBOX_HIDE: with AWL_SANDBOX=off read, write and edit refuse the hidden paths, but the model's commands can still read them\n") catch {};
    gitdir = "";
    if (enforce) findMounts();
    var pb: [4200]u8 = undefined;
    const dotgit = std.fmt.bufPrint(&pb, "{s}/.git", .{root}) catch "";
    const kind = kindOf(dotgit);
    if (kind == linux.S.IFREG) gitdir = linkedGit(dotgit) else if (kind != 0) {
        const d = resolve(dotgit, &gitdir_b);
        if (writable(d) and kindOf(d) == linux.S.IFDIR) gitdir = d;
    }
    if (hide_n > 0) hideNotes(kind != 0);
    ownConfig();
    // A project with no .git yet: a repository the model creates (git init) is its own work,
    // so git's files are only watched where a repository already exists.
    var used: usize = 0;
    for (guarded, &absent, &links, &had, 0..) |g, *a, *l, *h1, i| {
        a.* = false;
        h1.* = false;
        away[i] = false;
        l.* = "";
        folder_links[i] = no_link;
        const p = guardedAt(&pb, g) orelse continue;
        folder_links[i] = folderLink(p);
        if (!on or (kind == 0 and (std.mem.startsWith(u8, g, "/.git") or std.mem.eql(u8, g, "/HEAD")))) continue;
        a.* = !made(g, p);
        h1.* = !a.*;
        if (kindOf(p) == linux.S.IFLNK) {
            l.* = readLink(p, links_b[used..]) orelse "";
            used += l.len;
        }
    }
    ops_n = 0;
    ops_full = false;
    eachOp(true, null);
    // Docker: the endpoint, the image and awl's copy are pinned now, once (the first ready() may
    // be in a forked child, execOnce's); what fails is said when a command needs the sandbox
    if (backend == .docker and on and !paths_only) dockerPrepare();
}

/// AWL_SANDBOX=docker's settings (an invalid one: awl exits 2). Out of line, as hideStart: setup is
/// inlined into main, whose whole frame awl needs before it can panic in 4 MB (tests/check.sh).
noinline fn dockerSetup() void {
    if (docker.setup()) |why| {
        tell(why);
        linux.exit_group(2);
    }
}

/// Out of line for the same reason (its buffers are on the stack).
noinline fn dockerPrepare() void {
    _ = docker.prepare(sessions);
}

/// A path for a scratch file of awl's own (the Ctrl-G prompt, /diff output) where the model's
/// commands cannot plant a link or swap the file: the session folder, an empty tmpfs inside
/// the sandbox. /tmp, which commands share, only when there is no session folder; callers
/// create the file O_EXCL|O_NOFOLLOW either way.
pub fn scratch(buf: []u8, name: []const u8) ?[:0]const u8 {
    const d = if (sessions.len > 0 and sys.exists(sessions)) sessions else "/tmp";
    return std.fmt.bufPrintZ(buf, "{s}/.awl-{d}-{s}", .{ d, linux.getpid(), name }) catch null;
}

noinline fn ownConfig() void { // (out of line, as hideStart)
    var pb: [4200]u8 = undefined;
    var rb: [4096]u8 = undefined;
    for (&in_config, 0..) |*o, i| {
        const d = if (i == 0) sys.configPath(&pb, "awl") else sys.homeConfig(&pb, "awl");
        o.* = d.len > 0 and std.mem.eql(u8, resolve(d, &rb), root);
    }
}

/// Where a guarded path is: "/.git/config" in the git folder, the others in the project (the prompt
/// files only when that is awl's config folder).
fn guardedAt(buf: []u8, g: []const u8) ?[]const u8 {
    if (std.mem.endsWith(u8, g, "SYSTEM.md") and !in_config[0] and !in_config[1]) return null;
    if (!std.mem.startsWith(u8, g, "/.git/")) return std.fmt.bufPrint(buf, "{s}{s}", .{ root, g }) catch null;
    if (gitdir.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}{s}", .{ gitdir, g["/.git".len..] }) catch null;
}

/// What the link `p` says; null when it is no link or does not fit.
fn readLink(p: []const u8, out: []u8) ?[]const u8 {
    var zb: [4200]u8 = sys.unfilled(4200);
    if (out.len == 0 or p.len >= zb.len) return null;
    const rc = linux.readlink(sys.z(&zb, p), out.ptr, out.len);
    return if (linux.errno(rc) == .SUCCESS and rc < out.len) out[0..rc] else null;
}

const no_link = 0;
fn folderLink(p: []const u8) u64 {
    const d = std.fs.path.dirname(p) orelse return no_link;
    if (std.mem.eql(u8, d, root) or std.mem.eql(u8, d, gitdir)) return no_link;
    var b: [4096]u8 = sys.unfilled(4096);
    return std.hash.Wyhash.hash(0, readLink(d, &b) orelse return no_link) | 1;
}

/// A one-line file of git's that names a path, without `prefix`, made absolute against `base`
/// and resolved. null: not there, or not such a file.
pub fn gitPointer(file: []const u8, prefix: []const u8, base: []const u8, out: []u8) ?[]const u8 {
    if (kindOf(file) != linux.S.IFREG) return null;
    var fb: [4096]u8 = undefined;
    const s = std.mem.trimEnd(u8, sys.readFile(file, &fb) catch return null, "\r\n");
    if (s.len <= prefix.len or !std.mem.startsWith(u8, s, prefix)) return null;
    var ab: [8300]u8 = undefined;
    return resolve(absolute(s[prefix.len..], base, &ab), out);
}

/// The main repository's git folder for a project that is a linked worktree (`dotgit` is a
/// file), or "". The project says which repository that is, and a project can lie, so the
/// repository has to agree: <main>/worktrees/NAME/gitdir names this .git file. A repository that
/// agrees but that commands may not write (a submodule's, a bare one around its worktrees) is
/// shown read-only, or git finds none.
fn linkedGit(dotgit: []const u8) []const u8 {
    var nb: [4096]u8 = undefined;
    const own = gitPointer(dotgit, "gitdir: ", root, &nb) orelse return "";
    var pb: [4200]u8 = undefined;
    var ob: [4096]u8 = undefined;
    const back = gitPointer(std.fmt.bufPrint(&pb, "{s}/gitdir", .{own}) catch return "", "", own, &ob) orelse {
        if (isSubmodule(own)) mount(own, .ro);
        return "";
    };
    if (!std.mem.eql(u8, back, dotgit)) return "";
    const main = gitPointer(std.fmt.bufPrint(&pb, "{s}/commondir", .{own}) catch return "", "", own, &gitdir_b) orelse return "";
    const trees = std.fs.path.dirname(own) orelse return "";
    if (!std.mem.eql(u8, trees, std.fmt.bufPrint(&pb, "{s}/worktrees", .{main}) catch return "")) return "";
    for ([_][]const u8{ "HEAD", "objects", "refs", "config" }) |f| if (!sys.exists(std.fmt.bufPrint(&pb, "{s}/{s}", .{ main, f }) catch return "")) return "";
    // worktrees kept inside a bare repository's own folder: opening it would open its other worktrees
    if (under(root, main)) mount(main, .ro);
    if (under(root, main) or secret(main) or inSessions(main)) return "";
    if (writable(own) and !writable(main)) return ""; // a command could have written that gitdir file
    return main;
}

/// The git folder `own` says that the project is its work tree (core.worktree, as git writes it).
fn isSubmodule(own: []const u8) bool {
    var pb: [4200]u8 = undefined;
    var cb: [16384]u8 = undefined;
    const conf = sys.readFile(std.fmt.bufPrint(&pb, "{s}/config", .{own}) catch return false, &cb) catch return false;
    const key = "\tworktree = ";
    var lines = std.mem.splitScalar(u8, conf, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, key)) {
        var ab: [8300]u8 = undefined;
        var rb: [4096]u8 = undefined;
        return std.mem.eql(u8, resolve(absolute(l[key.len..], own, &ab), &rb), root);
    };
    return false;
}

/// Is a guarded path there? HEAD counts only where it makes the project folder a repository to
/// git (with objects and refs, or a commondir that names them): a file of that name is the user's.
fn made(g: []const u8, p: []const u8) bool {
    if (kindOf(p) == 0) return false;
    if (!std.mem.eql(u8, g, "/HEAD")) return true;
    return inRoot("/commondir") or (inRoot("/objects") and inRoot("/refs"));
}

fn inRoot(name: []const u8) bool {
    var pb: [4200]u8 = sys.unfilled(4200);
    return kindOf(std.fmt.bufPrint(&pb, "{s}{s}", .{ root, name }) catch return false) != 0;
}

/// The user approved a write to `p` (resolved): a guarded path it creates is theirs.
pub fn allowGuarded(p: []const u8) void {
    var pb: [4200]u8 = undefined;
    for (guarded, &absent, 0..) |g, *a, i| if (under(p, guardedAt(&pb, g) orelse continue)) {
        stale = stale or a.* or away[i]; // the next command's sandbox has it read-only
        a.* = false;
        away[i] = false;
        had[i] = true;
    };
}

/// Nothing of the model's ran since the last sweep: what changed since is the user's doing.
fn adopt() void {
    if (!on) return;
    var pb: [4200]u8 = sys.unfilled(4200);
    var lb: [2048]u8 = sys.unfilled(2048);
    for (guarded, &absent, &links, 0..) |g, *a, *l, i| {
        if (!a.* and !had[i]) continue; // (git's files where there was no repository)
        const p = guardedAt(&pb, g) orelse continue;
        folder_links[i] = folderLink(p);
        const now = readLink(p, &lb) orelse "";
        if (!std.mem.eql(u8, now, l.*)) {
            l.* = std.heap.page_allocator.dupe(u8, now) catch ""; // (once per link the user makes)
            stale = true;
        }
        if (!(a.* or away[i]) or !made(g, p)) continue;
        a.* = false;
        away[i] = false;
        had[i] = true;
        stale = true;
    }
}

/// Something that acts for the model starts now: a command, a subagent, an MCP tool.
pub fn acting() void {
    if (quiet) adopt();
    quiet = false;
}

/// A command starts now, perhaps long after ready(): the user was asked first.
pub fn begin() void {
    if (!on) return;
    acting();
    if (stale) _ = ready(); // (one that does not start: the command says so)
}

fn hasEnded(pid_fd: i32) bool {
    return endsWithin(pid_fd, 0);
}

fn endsWithin(pid_fd: i32, ms: i32) bool {
    var pf = [1]linux.pollfd{.{ .fd = pid_fd, .events = linux.POLL.IN, .revents = 0 }};
    return pid_fd >= 0 and sys.poll(&pf, 1, ms) == 1;
}

/// Only the sandbox's own processes are in it: nothing a finished command left.
pub fn idle() bool {
    if (holder == 0 or hasEnded(pidfd)) return true;
    var first: linux.pid_t = 0;
    const now = firstKids(&first) orelse return false;
    return table >= 0 and now == kids;
}

/// The children of the sandbox's first process, which gets every process whose parent ended.
var init_pid: u32 = 0;
var kids: u64 = 0; // when it started
var own_child: linux.pid_t = 0;

pub fn reaper() ?struct { pid: linux.pid_t, own_child: linux.pid_t } {
    if (!on or backend != .bwrap or table < 0) return null;
    return .{ .pid = @intCast(init_pid), .own_child = own_child };
}

fn firstKids(first: *linux.pid_t) ?u64 {
    var pb: [64]u8 = undefined;
    var b: [4096]u8 = undefined;
    const text = sys.readFile(std.fmt.bufPrint(&pb, "/proc/{d}/task/{d}/children", .{ init_pid, init_pid }) catch unreachable, &b) catch return null;
    first.* = std.fmt.parseInt(linux.pid_t, std.mem.sliceTo(text, ' '), 10) catch 0;
    return std.hash.Wyhash.hash(0, text);
}

/// Is there a mount on the guarded link `p` itself in the sandbox (pinLinks)?
fn linkMounted(p: []const u8) bool {
    var ab: [4200]u8 = undefined;
    var lines = std.mem.splitScalar(u8, table_was.items(), '\n');
    while (lines.next()) |l| if (mountOf(l, &ab)) |m| if (std.mem.eql(u8, m.at, p)) return true;
    return false;
}

/// Of sweepGuarded's `back`: a link that was replaced or removed, and awl cannot tell by whom.
pub var changed = [_]bool{false} ** guarded.len;

/// A guarded path that was absent at the start and exists now was made by a command (a
/// background one, or one left running by a finished command): rename it to
/// "<path>.awl-refused" (or, when a command put something there first, to that plus random
/// hex it could not have guessed) so git and later sessions do not use it, and nothing is lost
/// if the user made it. `moved` gets the names ("/AGENTS.md") and the count is returned;
/// `stuck` gets the ones that could not be moved.
/// One that was there before in this session stays, whoever made it: `back` gets those, and the sandbox ends
/// (it has them writable). `busy`: background jobs or agents run. With nothing of the model's run since the last
/// sweep, nothing is moved.
pub fn sweepGuarded(moved: *[guarded.len][]const u8, stuck: *[guarded.len][]const u8, n_stuck: *usize, back: *[guarded.len][]const u8, n_back: *usize, busy: bool) usize {
    if (quiet) {
        adopt();
        return 0;
    }
    const still = !busy and idle(); // before the look: nothing makes one after it
    defer quiet = still;
    defer if (n_back.* > 0) stop();
    var n: usize = 0;
    for (guarded, absent, &links, 0..) |g, a, *l, i| {
        var pb: [4200]u8 = sys.unfilled(4200);
        var qb: [4300]u8 = sys.unfilled(4300);
        changed[i] = false;
        const p = sys.z(&pb, guardedAt(pb[0 .. pb.len - 1], g) orelse continue);
        if (away[i] and made(g, p)) {
            away[i] = false;
            back[n_back.*] = g;
            n_back.* += 1;
            continue;
        }
        if (l.len > 0) {
            const now = readLink(p, &qb) orelse "";
            if (std.mem.eql(u8, now, l.*)) continue;
            l.* = std.heap.page_allocator.dupe(u8, now) catch "";
            away[i] = !made(g, p);
            stale = true;
            if (linkMounted(p)) continue; // no command could: the user did
            changed[i] = true;
            back[n_back.*] = g;
            n_back.* += 1;
            continue;
        }
        if (!a) continue;
        if (!made(g, p)) continue; // (no link followed: a dangling one counts too)
        const link = folderLink(p);
        const dir = std.fs.path.dirname(p) orelse "/";
        const planted_link = link != no_link and link != folder_links[i];
        const users_link = link != no_link and !planted_link;
        const made_by_user = users_link and !writable(dir);
        if (made_by_user) continue;
        const name = if (planted_link) std.fs.path.dirname(g) orelse g else g;
        if (if (planted_link) moveAside(dir, .not_a_link) else moveAside(p, if (users_link) .users_link else .not_a_link)) {
            moved[n] = name;
            n += 1;
        } else {
            stuck[n_stuck.*] = name;
            n_stuck.* += 1;
        }
    }
    return n;
}

/// Rename `p` to "<p>.awl-refused" (or, when a command put something there first, to that plus
/// random hex it could not have guessed).
fn moveAside(p: []const u8, folder: enum { not_a_link, users_link }) bool {
    const slash = std.mem.lastIndexOfScalar(u8, p, '/') orelse return false;
    const dir = sys.open(p[0..@max(slash, 1)], .{ .PATH = true, .DIRECTORY = true, .NOFOLLOW = folder == .not_a_link, .CLOEXEC = true }, 0) catch return false;
    defer sys.close(dir);
    if (folder == .users_link) {
        var fb: [32]u8 = undefined;
        var rb: [4096]u8 = undefined;
        if (!writable(readLink(std.fmt.bufPrint(&fb, "/proc/self/fd/{d}", .{dir}) catch unreachable, &rb) orelse return false)) return false;
    }
    var nb: [256]u8 = undefined;
    const name = p[slash + 1 ..];
    if (name.len >= nb.len) return false;
    const from = sys.z(&nb, name);
    var qb: [300]u8 = undefined;
    var k: usize = 0;
    while (k < 4) : (k += 1) {
        var rnd: [8]u8 = undefined;
        if (k > 0) sys.random(&rnd) catch return false;
        const q = sys.z(&qb, (if (k == 0) std.fmt.bufPrint(qb[0 .. qb.len - 1], "{s}.awl-refused", .{name}) else std.fmt.bufPrint(qb[0 .. qb.len - 1], "{s}.awl-refused-{x}", .{ name, std.mem.readInt(u64, &rnd, .little) })) catch return false);
        // RENAME_NOREPLACE: never over an earlier refused copy
        const e = linux.errno(linux.renameat2(dir, from, dir, q, .{ .NOREPLACE = true }));
        // a filesystem without rename flags: plain rename, to a name that is not there
        if (e == .SUCCESS or (e == .INVAL and linux.errno(linux.faccessat(dir, q, linux.F_OK, 0)) != .SUCCESS and linux.errno(linux.renameat(dir, from, dir, q)) == .SUCCESS)) return true;
    }
    return false;
}

/// An operation left unfinished in a git folder acts on the user's own `--continue`: a rebase's
/// exec lines, a merge strategy (git runs git-merge-<name>; a name with a slash is a path, in the
/// project if a command likes) and its options (--index-output writes a file anywhere). What of
/// that was there when awl started stays the user's: a hash of each line, and of each folder.
/// The model's own rebase is its work until awl ends. One that acts otherwise then is moved
/// aside (sweepOps).
var ops_h: [4096]u64 = undefined;
var ops_n: usize = 0;
var ops_full = false; // then a folder that was there keeps what it holds
var op_text: [262144]u8 = undefined; // (touched only when there is an operation)

/// The steps of a rebase todo that run nothing of their own (git's names and their letters),
/// and the merge strategies git ships.
const plain_steps = "pick p reword r edit e squash s fixup f break b drop d label l reset t merge m update-ref u noop";
const own_strategies = "ort recursive resolve octopus ours subtree";

fn listed(words: []const u8, s: []const u8) bool {
    var it = std.mem.splitScalar(u8, words, ' ');
    while (it.next()) |w| if (std.mem.eql(u8, w, s)) return true;
    return false;
}

/// Does `<d>/<op>` (rebase-merge, sequencer) hold a line that acts on --continue and that was not
/// there at the start? With `record`, each such line is remembered instead (false).
fn opRuns(d: []const u8, op: []const u8, record: bool) bool {
    var pb: [4300]u8 = undefined;
    const dir = std.fmt.bufPrint(&pb, "{s}/{s}", .{ d, op }) catch return !record;
    const k = kindOf(dir);
    if (k == 0) return false;
    if (record) _ = opLine(dir, dir, "", true);
    if (k != linux.S.IFDIR) return opLine(dir, dir, "(not a folder)", record);
    const rebase = op[0] == 'r';
    var fb: [4400]u8 = undefined;
    var any = false;
    const names: []const []const u8 = if (rebase) &.{ "git-rebase-todo", "strategy", "strategy_opts" } else &.{"opts"};
    for (names) |name| {
        const file = std.fmt.bufPrint(&fb, "{s}/{s}", .{ dir, name }) catch return !record;
        const fk = kindOf(file);
        if (fk == 0) continue;
        // git follows a link and reads a FIFO; awl does neither
        const got: ?[]u8 = if (fk == linux.S.IFREG) sys.readFile(file, &op_text) catch null else null;
        const text = got orelse "";
        if (got == null or text.len == op_text.len) {
            any = opLine(dir, file, "(not a file, unreadable or too long)", record) or any;
            continue;
        }
        if (std.mem.startsWith(u8, name, "strategy")) { // options: any; a strategy: one git ships
            const v = std.mem.trim(u8, text, " \t\r\n");
            if (name.len > "strategy".len or !listed(own_strategies, v)) any = opLine(dir, file, v, record) or any;
            continue;
        }
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |raw| {
            const l = std.mem.trimStart(u8, raw, " \t");
            if (l.len == 0) continue;
            if (rebase) { // a step's name, or a comment (or a line git refuses) that runs nothing
                if (!std.ascii.isAlphabetic(l[0])) continue;
                if (listed(plain_steps, l[0 .. std.mem.indexOfAny(u8, l, " \t\r") orelse l.len])) continue;
            } else { // options.strategy and options.strategy-option, in any case, in git's config syntax
                const eq = std.mem.indexOfScalar(u8, l, '=') orelse l.len;
                const key = std.mem.trimEnd(u8, l[0..eq], " \t");
                const v = std.mem.trim(u8, l[@min(eq + 1, l.len)..], " \t\r");
                if (!std.ascii.endsWithIgnoreCase(key, "strategy-option")) {
                    if (!std.ascii.endsWithIgnoreCase(key, "strategy")) continue;
                    if (listed(own_strategies, if (v.len >= 2 and v[0] == '"' and v[v.len - 1] == '"') v[1 .. v.len - 1] else v)) continue;
                }
            }
            any = opLine(dir, file, raw, record) or any;
        }
    }
    return any;
}

fn opHash(file: []const u8, line: []const u8) u64 {
    return std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, file), line);
}

fn opSeen(h: u64) bool {
    for (ops_h[0..ops_n]) |x| if (x == h) return true;
    return false;
}

/// One line of `file` in the operation folder `dir` that acts on --continue: remembered
/// (record), or is it new?
fn opLine(dir: []const u8, file: []const u8, line: []const u8, record: bool) bool {
    const h = opHash(file, line);
    if (!record) return !opSeen(h) and !(ops_full and opSeen(opHash(dir, "")));
    if (opSeen(h)) return false;
    if (ops_n == ops_h.len) ops_full = true else {
        ops_h[ops_n] = h;
        ops_n += 1;
    }
    return false;
}

/// Each folder of `.git/worktrees`, as "<trees>/<name>".
const Trees = struct {
    fd: i32,
    trees: []const u8,
    b: [4096]u8 align(8) = undefined,
    got: usize = 0,
    off: usize = 0,
    nb: [4600]u8 = undefined,

    fn open(trees: []const u8) ?Trees {
        var zb: [4200]u8 = undefined;
        const fd = sys.open(sys.z(&zb, trees), .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0) catch return null;
        return .{ .fd = fd, .trees = trees };
    }

    fn next(w: *Trees) ?[]const u8 {
        while (true) {
            if (w.off >= w.got) {
                w.got = sys.check(linux.getdents64(w.fd, &w.b, w.b.len)) catch 0;
                w.off = 0;
                if (w.got == 0) return null;
            }
            const e: *align(1) linux.dirent64 = @ptrCast(&w.b[w.off]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&w.b[w.off + @offsetOf(linux.dirent64, "name")])), 0);
            w.off += e.reclen;
            if (name[0] == '.') continue; // git gives no worktree such a name
            const dir = std.fmt.bufPrint(&w.nb, "{s}/{s}", .{ w.trees, name }) catch continue;
            if (kindOf(dir) == linux.S.IFDIR) return dir;
        }
    }
};

/// The git folder and each linked worktree's: where git keeps an unfinished operation.
fn eachOp(record: bool, report: ?*const fn ([]const u8, bool) void) void {
    if (!on or gitdir.len == 0) return;
    opsIn(gitdir, record, report);
    var tb: [4200]u8 = undefined;
    var wt = Trees.open(std.fmt.bufPrint(&tb, "{s}/worktrees", .{gitdir}) catch return) orelse return;
    defer sys.close(wt.fd);
    while (wt.next()) |d| opsIn(d, record, report);
}

fn opsIn(d: []const u8, record: bool, report: ?*const fn ([]const u8, bool) void) void {
    for ([_][]const u8{ "rebase-merge", "sequencer" }) |op| if (opRuns(d, op, record)) {
        var pb: [4300]u8 = undefined;
        const p = sys.z(&pb, std.fmt.bufPrint(pb[0 .. pb.len - 1], "{s}/{s}", .{ d, op }) catch continue);
        if (report) |r| r(p, moveAside(p, .not_a_link));
    };
}

/// As awl ends: an unfinished rebase or cherry-pick that would run a program on the user's
/// `--continue`, and did not when awl started, is moved aside. `report` gets each, and whether
/// it moved.
pub fn sweepOps(report: *const fn ([]const u8, bool) void) void {
    eachOp(false, report);
}

/// One line for the welcome screen and the system prompt.
pub fn describe(buf: []u8) []const u8 {
    if (missing) return missingWhy();
    if (!on) return "sandbox off";
    var db: [480]u8 = undefined;
    const in_docker = if (backend == .docker) std.fmt.bufPrint(&db, " commands run in a Docker container of the image {s}{s}{s} (its programs, not the host's; the project and the folders awl shows are at their host paths);", .{ docker.config.image, if (docker.image_arch.len > 0) ", " else "", docker.image_arch }) catch "" else "";
    const wide = std.mem.eql(u8, root, home) or std.mem.eql(u8, root, "/");
    var hb: [300]u8 = undefined;
    const hid = if (hide_n == 0) "" else std.fmt.bufPrint(&hb, " {d} path{s} the user hid (AWL_SANDBOX_HIDE) cannot be read or changed (a hidden file is a device, a hidden folder empty): git commands that touch one fail; add files to git by name, and never remove a hidden path from git or the index;", .{ hide_n, if (hide_n == 1) "" else "s" }) catch "";
    return std.fmt.bufPrint(buf, "sandbox:{s} writes only to the project{s}, {s} and caches;{s}{s} network {s}", .{ in_docker, if (wide) " (which is your whole home folder: start awl inside a project to narrow it)" else "", if (backend == .docker and docker.config.tmp_mb > 0) "a /tmp of its own" else "/tmp", if (closed) " the rest of the home folder is hidden except toolchains and AWL_SANDBOX_HOME paths;" else "", hid, if (net) "on" else if (no_net) "off (AWL_NETWORK=off: a command with network: true is refused)" else "off, except for a bash call with network: true" }) catch "sandbox: on";
}

pub fn gitFile(buf: []u8, name: []const u8) []const u8 {
    return if (gitdir.len == 0) "" else std.fmt.bufPrint(buf, "{s}/{s}", .{ gitdir, name }) catch "";
}

/// awl -p with AWL_SANDBOX unset: why bubblewrap cannot run the model's commands here (missing, or it
/// cannot make the namespaces the session sandbox needs), or null. Only bubblewrap's own start is
/// tried (probe): the session sandbox still starts at the first command, and what fails there for
/// this project alone (too many sockets to hide, AWL_SANDBOX_HIDE) is still said in its refusal.
pub fn unusable() ?[]const u8 {
    if (chosen or backend != .bwrap) return null;
    const key = if (enforce and !missing) whatDecidesIfBwrapStarts() else null;
    if (key) |k| if (startedBefore(k)) return null;
    const b = blocked() orelse {
        if (key) |k| rememberStart(k);
        return null;
    };
    if (b.kind == .missing) return "the model's commands run in a bubblewrap sandbox and /usr/bin/bwrap is missing (install bubblewrap)";
    const S = struct {
        var text: [600]u8 = undefined;
    };
    return std.fmt.bufPrint(&S.text, "the model's commands run in a bubblewrap sandbox, which cannot start here ({s}{s})", .{ b.why, ubuntu(b.why) }) catch "the model's commands run in a bubblewrap sandbox, which cannot start here";
}

fn whatDecidesIfBwrapStarts() ?u64 {
    var h = std.hash.Wyhash.init(1);
    var b: [4096]u8 = undefined;
    h.update(sys.readFile("/proc/sys/kernel/random/boot_id", &b) catch return null);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, bwrap, 0, linux.STATX.BASIC_STATS, &st)) != .SUCCESS) return null;
    for ([_]u64{ st.ino, st.dev_major, st.dev_minor, st.size, st.mode, st.uid, @bitCast(st.ctime.sec), st.ctime.nsec, linux.getuid(), linux.getgid(), @intFromBool(net) }) |n| h.update(std.mem.asBytes(&n));
    for ([_][]const u8{ "user", "mnt", "pid", "net", "ipc" }) |ns| {
        var nb: [40]u8 = undefined;
        h.update(readLink(std.fmt.bufPrint(&nb, "/proc/self/ns/{s}", .{ns}) catch return null, &b) orelse return null);
    }
    var lines = std.mem.splitScalar(u8, sys.readFile("/proc/self/status", &b) catch return null, '\n');
    while (lines.next()) |l| for ([_][]const u8{ "Cap", "NoNewPrivs:", "Seccomp" }) |w| if (std.mem.startsWith(u8, l, w)) h.update(l);
    for ([_][]const u8{
        "/proc/self/attr/current",
        "/proc/sys/kernel/apparmor_restrict_unprivileged_userns",
        "/proc/sys/kernel/unprivileged_userns_clone",
        "/proc/sys/user/max_user_namespaces",
        "/proc/sys/user/max_mnt_namespaces",
        "/proc/sys/user/max_pid_namespaces",
        "/proc/sys/user/max_net_namespaces",
        "/proc/sys/user/max_ipc_namespaces",
    }) |f| {
        const this_kernel_has_none = "-";
        h.update(sys.readFile(f, &b) catch this_kernel_has_none);
        h.update("\n");
    }
    return h.final();
}

fn fileCommandsCannotReach(b: *[4200]u8) ?[:0]const u8 {
    if (sessions.len == 0) return null;
    return std.fmt.bufPrintSentinel(b, "{s}/.sandbox-starts", .{sessions}, 0) catch null;
}

fn startedBefore(key: u64) bool {
    var pb: [4200]u8 = undefined;
    var b: [32]u8 = undefined;
    var kb: [16]u8 = undefined;
    const last = sys.readFile(fileCommandsCannotReach(&pb) orelse return false, &b) catch return false;
    return std.mem.eql(u8, last, std.fmt.bufPrint(&kb, "{x:0>16}", .{key}) catch return false);
}

fn rememberStart(key: u64) void {
    var pb: [4200]u8 = undefined;
    var kb: [16]u8 = undefined;
    const fd = sys.open(fileCommandsCannotReach(&pb) orelse return, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600) catch return;
    defer sys.close(fd);
    sys.writeAll(fd, std.fmt.bufPrint(&kb, "{x:0>16}", .{key}) catch return) catch forgetStart();
}

fn forgetStart() void {
    var pb: [4200]u8 = undefined;
    _ = linux.unlink(fileCommandsCannotReach(&pb) orelse return);
}

pub const Blocked = struct { kind: enum { missing, ubuntu, docker, other }, why: []const u8 };

pub fn blocked() ?Blocked {
    if (!enforce) return null;
    if (backend == .docker) return .{ .kind = .docker, .why = withoutPrefix(docker.prepare(sessions) orelse return null) };
    if (missing) return .{ .kind = .missing, .why = "/usr/bin/bwrap is missing" };
    const why = withoutPrefix(onWsl() orelse probe() orelse return null);
    return .{ .kind = if (ubuntu(why).len > 0) .ubuntu else .other, .why = why };
}

fn withoutPrefix(why: []const u8) []const u8 {
    const pre = "the sandbox did not start: ";
    return if (std.mem.startsWith(u8, why, pre)) why[pre.len..] else why;
}

pub fn blockedAtStart() ?Blocked {
    if (!on or backend != .bwrap) return null;
    return if (onWsl() != null or namespacesHeldBack()) blocked() else null;
}

pub fn ubuntuRestricts() bool {
    return reads("/proc/sys/kernel/apparmor_restrict_unprivileged_userns", "1");
}

fn namespacesHeldBack() bool {
    return ubuntuRestricts() or
        reads("/proc/sys/kernel/unprivileged_userns_clone", "0") or
        reads("/proc/sys/user/max_user_namespaces", "0");
}

fn reads(file: []const u8, value: []const u8) bool {
    var b: [24]u8 = undefined;
    return std.mem.eql(u8, std.mem.trim(u8, sys.readFile(file, &b) catch return false, " \n"), value);
}

/// What to do where Ubuntu's AppArmor is why bubblewrap said `msg` (it took its capabilities), else "".
fn ubuntu(msg: []const u8) []const u8 {
    var b: [8]u8 = undefined;
    const v = sys.readFile("/proc/sys/kernel/apparmor_restrict_unprivileged_userns", &b) catch return "";
    return ubuntuHint(v, msg);
}

fn ubuntuHint(restricted: []const u8, msg: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, restricted, "1")) return "";
    if (std.mem.indexOf(u8, msg, "ermission denied") == null and std.mem.indexOf(u8, msg, "not permitted") == null) return "";
    return ". Ubuntu may be blocking bubblewrap, until its own AppArmor profile for it is loaded once with sudo: https://github.com/AstralDrift/awl/blob/main/docs/ubuntu.md";
}

test "a sandbox Ubuntu's AppArmor blocks names the set-up page, another failure does not" {
    const said = "bwrap: loopback: Failed RTM_NEWADDR: Operation not permitted";
    try std.testing.expect(std.mem.endsWith(u8, ubuntuHint("1\n", said), "docs/ubuntu.md"));
    try std.testing.expect(std.mem.endsWith(u8, ubuntuHint("1\n", "bwrap: setting up uid map: Permission denied"), "docs/ubuntu.md"));
    try std.testing.expectEqualStrings("", ubuntuHint("0\n", said));
    try std.testing.expectEqualStrings("", ubuntuHint("1\n", "bwrap: Can't find source path /x: No such file or directory"));
}

/// bubblewrap with the session sandbox's namespaces, /proc and /dev and nothing else (no project, no
/// git, nothing that can block on a file in it), running `/bin/sh -c :`: null when it exits 0, else
/// what it said. A probe that cannot be run (no pipe, no fork) is no answer: null.
fn probe() ?[]const u8 {
    const S = struct {
        var err: [400]u8 = undefined;
    };
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        sys.close(p[0]);
        sys.close(p[1]);
        return null;
    }
    if (pid_rc == 0) {
        _ = linux.setsid(); // as the holder (ready): a Ctrl-C now is awl's, not bubblewrap's
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        _ = linux.dup2(@intCast(devnull), 0);
        _ = linux.dup2(@intCast(devnull), 1);
        _ = linux.dup2(p[1], 2);
        sys.on_quit = null;
        sys.drainSignals();
        sys.unblockAll();
        const argv = [_:null]?[*:0]const u8{ bwrap, "--unshare-user", "--unshare-pid", "--unshare-ipc", if (net) "--unshare-ipc" else "--unshare-net", "--new-session", "--die-with-parent", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--", "/bin/sh", "-c", ":" };
        const no_env = [_:null]?[*:0]const u8{};
        _ = linux.execve(bwrap, &argv, &no_env);
        linux.exit_group(127);
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    sys.close(p[1]);
    defer sys.close(p[0]);
    // what it writes, until it ends (end of file) or 20 s pass, as ready() waits
    var b: [300]u8 = undefined;
    var n: usize = 0;
    var waited_ms: u32 = 0;
    while (waited_ms < 20_000) {
        var pf = [1]linux.pollfd{.{ .fd = p[0], .events = linux.POLL.IN, .revents = 0 }};
        if ((sys.check(sys.poll(&pf, 1, 50)) catch 0) == 0) {
            waited_ms += 50;
            continue;
        }
        if (n == b.len) { // more than it can mean: the rest is read and dropped
            var drop: [256]u8 = undefined;
            if ((sys.read(p[0], &drop) catch 0) == 0) break;
            continue;
        }
        const r = sys.read(p[0], b[n..]) catch break;
        if (r == 0) break;
        n += r;
    }
    if (waited_ms >= 20_000) {
        _ = linux.kill(-pid, .KILL);
        _ = linux.kill(pid, .KILL);
    }
    var status: u32 = 0;
    while (linux.errno(linux.wait4(pid, &status, 0, null)) == .INTR) {}
    if (waited_ms < 20_000 and status == 0) return null;
    const msg = std.mem.trim(u8, b[0..n], " \r\n");
    if (waited_ms >= 20_000) return std.fmt.bufPrint(&S.err, "bwrap did not finish in 20 s{s}{s}", .{ if (msg.len > 0) ": " else "", msg }) catch "bwrap did not finish in 20 s";
    return if (msg.len > 0) std.fmt.bufPrint(&S.err, "{s}", .{msg}) catch "bwrap failed" else "bwrap exited without saying why";
}

/// Why the model's commands are refused when the sandbox is wanted but cannot run.
pub fn missingWhy() []const u8 {
    return if (backend == .docker) "no sandbox: AWL_SANDBOX=docker and the docker CLI is not at /usr/bin/docker or /usr/local/bin/docker (install Docker, or AWL_SANDBOX=off)" else "no sandbox: install bubblewrap to let the model run commands (or AWL_SANDBOX=off)";
}

// ---- the session sandbox ----

var holder: linux.pid_t = 0; // the bwrap process (our child); Docker: the `docker run` client
var holder_in: i32 = -1; // Docker: awl's end of the container's stdin (it ends when this closes)
/// Docker: the container's name.
const Name = struct {
    b: [48]u8 = undefined,
    n: u8 = 0,
    fn s(self: *const Name) []const u8 {
        return self.b[0..self.n];
    }
    fn set(self: *Name, v: []const u8) void {
        self.n = @intCast(@min(v.len, self.b.len));
        @memcpy(self.b[0..self.n], v[0..self.n]);
    }
};
var cname: Name = .{};
var holder_out: i32 = -1; // its info/stderr pipe, kept open while it runs
var pidfd: i32 = -1; // the sandbox's first process; setns on it joins its namespaces at once
// (one namespace file at a time fails: the kernel refuses the mount namespace with EPERM)
const all_ns = linux.CLONE.NEWUSER | linux.CLONE.NEWNS | linux.CLONE.NEWNET | linux.CLONE.NEWPID;
// With AWL_SANDBOX_NET=on the sandbox keeps the host's network namespace, which only root may
// setns into (EPERM otherwise); the command is already in it, so it is left out.
fn joinNs() u32 {
    return if (net) all_ns & ~@as(u32, linux.CLONE.NEWNET) else all_ns;
}

pub const Args = struct {
    v: [8192:null]?[*:0]const u8 = undefined,
    n: usize = 0,
    overflow: bool = false, // more mounts than fit: the sandbox must not start thinner than asked
    zs: ZStrings = .{},
    git_fd: i32 = 0, // the ~/.gitconfig commands see (gitIdentity); 0: none. (Not -1: all of Args would leave .bss, +300 KB)
    pub fn add(self: *Args, s: [*:0]const u8) void {
        if (self.n < self.v.len - 8 and !self.zs.overflow) {
            self.v[self.n] = s;
            self.n += 1;
        } else self.overflow = true;
    }
    pub fn addAll(self: *Args, ss: []const [*:0]const u8) void {
        for (ss) |s| self.add(s);
    }
    fn has(self: *const Args, s: []const u8) bool {
        for (self.v[0..self.n]) |x| if (std.mem.eql(u8, std.mem.span(x.?), s)) return true;
        return false;
    }
    fn bindIf(self: *Args, how: [*:0]const u8, p: []const u8) void {
        self.bindAt(how, p, p);
    }
    fn bindAt(self: *Args, how: [*:0]const u8, p: []const u8, at: []const u8) void {
        if (!sys.exists(p)) return;
        const from = self.zs.z(p);
        self.addAll(&.{ how, from, if (std.mem.eql(u8, p, at)) from else self.zs.z(at) });
    }
    /// Hide the file or folder `p`, which commands see at `at`.
    fn mask(self: *Args, p: []const u8, at: []const u8) void {
        const kind = kindOf(p);
        if (kind == linux.S.IFDIR) self.addAll(&.{ "--tmpfs", self.zs.z(at) }) else if (kind != 0) self.addAll(&.{ "--ro-bind", "/dev/null", self.zs.z(at) });
    }
};

/// bwrap's options for the sandbox (everything before "--").
/// (bwrap's --disable-userns would put the command in a nested namespace that cannot be
/// joined; ready() sets the same limit itself.)
fn options(a: *Args, with_net: bool) void {
    pinned_after_start.len = 0;
    a.addAll(&.{ bwrap, "--unshare-user", "--unshare-pid", "--unshare-ipc", "--new-session", "--die-with-parent" });
    if (!with_net) a.add("--unshare-net");
    a.addAll(&.{ "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc", "--bind", "/tmp", "/tmp" });
    // The keyring calls are denied (key_filter), but these two list every key the uid can see,
    // other login sessions' keyrings included, and the uid's key quota: unreadable (EACCES, nodev).
    for ([_][*:0]const u8{ "/proc/keys", "/proc/key-users" }) |k| if (sys.exists(std.mem.span(k))) a.addAll(&.{ "--ro-bind", "/dev/null", k });
    maskTmpSockets(a);
    var rb: [64]u8 = undefined;
    const run_user = std.fmt.bufPrint(&rb, "/run/user/{d}", .{linux.getuid()}) catch "/run/user";
    const also_a_later_login = "/run/user";
    if (sys.exists(also_a_later_login)) a.addAll(&.{ "--tmpfs", also_a_later_login, "--tmpfs", a.zs.z(run_user) });
    if (closed) a.addAll(&.{ "--tmpfs", a.zs.z(home) });
    if (closed) gitIdentity(a); // (adds its ignore files to `mounts`)
    for (mounts[0..n_mounts]) |m| if (!m.rw) a.bindAt("--ro-bind", m.real, m.at);
    a.bindIf("--bind", root);
    for (mounts[0..n_mounts]) |m| if (m.rw) a.bindAt("--bind", m.real, m.at);
    // The session folder and the MCP config's folder hold what servers load and run, and the
    // folders they are in that commands could rename are mount points (pin): else a command moves
    // one aside and puts its own in its place, for the next session. The config's folder is
    // read-only too, so that no command makes a config there (the file itself is a secret).
    const rw = if (ro_root) "--ro-bind" else "--bind"; // each is a mount of its own: --remount-ro of the project does not reach it
    pinSockets(a);
    pinHidden(a, rw); // first: a folder bound again here would undo what is hidden or read-only below
    // so too the folders above a guarded path: the .config of .config/mise.toml, renamed, would take the mount along
    for (guarded[1..]) |g| {
        var qb: [4200]u8 = undefined;
        var lb: [4096]u8 = undefined;
        if (guardedMount(g, &qb, &lb)) |p| if (gitdir.len == 0 or !under(p, gitdir)) pinParents(a, rw, p); // (in .git: after its bind below)
    }
    if (sessions.len > 0) session.mkdirs(sessions); // else a command could make it, and fill it
    pin(a, sessions);
    // awl's own config folder is hidden whole (wholeDir): a config saved there by a rename, or
    // made, while awl runs stays hidden
    const whole = wholeDir().len > 0;
    for (locks[0..n_locks]) |d| pin(a, d); // all first: a folder bound again would undo a lock in it
    for (locks[0..n_locks]) |d| if (!(whole and std.mem.eql(u8, d, wholeDir()))) a.bindIf("--ro-bind", d); // (else the tmpfs below)
    var pb: [4200]u8 = undefined; // a home or project path of any length: one that did not fit was left unmasked
    for (secrets_at, 0..) |s, i| {
        const w = whole and i == secrets.len + @intFromEnum(Own.mcp);
        if (ownPath(s)) maskAt(a, s, s, w);
        for (mounts[0..n_mounts]) |m| if (under(s, m.real)) maskAt(a, s, std.fmt.bufPrint(&pb, "{s}{s}", .{ m.at, s[m.real.len..] }) catch continue, w);
    }
    for (mounts[0..n_mounts]) |m| if (m.named and inSecrets(m.real)) a.bindAt("--ro-bind", m.real, m.at);
    // Session files hold every tool output of every project: none of them, except this run's view
    // (the session as text, for the model to search), read-only. After the project bind, which
    // may contain them. The view keeps its path for the whole run (rewritten in place).
    if (sessions.len > 0 and sys.exists(sessions)) {
        a.addAll(&.{ "--tmpfs", a.zs.z(sessions) });
        if (session.view_path.len > 0) a.bindIf("--ro-bind", session.view_path);
    }
    if (extra_rw.len > 0) a.bindIf("--bind", extra_rw);
    // The git folder is a mount point, which nothing can rename or replace: without it a command
    // moves the repository aside and puts one with its own config and hooks in its place, and
    // git runs those outside the sandbox. A .git file (a linked worktree, a submodule) names
    // the repository to use: read-only. What is pinned inside: see gitdir.
    var gb: [4200]u8 = undefined;
    const dotgit = std.fmt.bufPrint(&gb, "{s}/.git", .{root}) catch "";
    if (kindOf(dotgit) == linux.S.IFREG) a.bindIf("--ro-bind", dotgit);
    if (gitdir.len > 0) {
        pinParents(a, rw, gitdir);
        a.bindIf(rw, gitdir);
        // a linked worktree: the main checkout's submodules are none of its business
        if (kindOf(dotgit) == linux.S.IFREG) a.bindIf("--ro-bind", std.fmt.bufPrint(&pb, "{s}/modules", .{gitdir}) catch "");
        pinWorktrees(a, rw);
    }
    // Git LFS writes to .git/lfs when git diff or status runs its filter: a throwaway one
    if (ro_root and gitdir.len > 0) {
        const lfs = std.fmt.bufPrint(&pb, "{s}/lfs", .{gitdir}) catch "";
        if (kindOf(lfs) == linux.S.IFDIR) a.addAll(&.{ "--tmpfs", a.zs.z(lfs) });
    }
    for (guarded[1..]) |g| { // all but .git itself
        var lb: [4096]u8 = undefined;
        if (guardedMount(g, &pb, &lb)) |p| {
            pinParents(a, rw, p); // (those pinned above are skipped: a.has)
            a.bindIf("--ro-bind", p);
        }
    }
    hostCaches(a);
    maskTerms(a);
    maskListed(a);
    maskHidden(a); // last: no bind after them covers them
    if (with_net and lent_dir.len > 0) a.bindIf("--ro-bind", lent_dir);
    // The home too: a file written there would be gone with the sandbox, not in the user's home.
    if (closed) a.addAll(&.{ "--remount-ro", a.zs.z(home) });
    if (ro_root) a.addAll(&.{ "--remount-ro", root_z() });
}

/// Where the guarded path `g` (not /HEAD) is mounted read-only: itself, or with a link on the way
/// the file behind it (bubblewrap refuses to mount on a link), unless that is read-only anyway.
fn guardedMount(g: []const u8, pb: []u8, lb: []u8) ?[]const u8 {
    if (std.mem.eql(u8, g, "/HEAD")) return null;
    const p = guardedAt(pb, g) orelse return null;
    const real = resolve(p, lb);
    if (std.mem.eql(u8, real, p)) {
        if (secret(p)) for (secrets_at) |s| if (under(p, s) and under(s, root)) return null;
        return p;
    }
    return if (!writable(real) or under(root, real)) null else real;
}

/// A secret, hidden at `at`; awl's own MCP config (`whole`) with its folder: an empty read-only tmpfs.
fn maskAt(a: *Args, f: []const u8, at: []const u8, whole: bool) void {
    if (!whole) return a.mask(f, at);
    const d = a.zs.z(std.fs.path.dirname(at) orelse return);
    a.addAll(&.{ "--tmpfs", d, "--remount-ro", d });
}

/// One of `host_caches`, resolved (in `rb`), and where commands see it (in `ab`); null where they
/// could not write it anyway, or it is or holds the project.
fn hostCache(c: []const u8, rb: []u8, ab: []u8) ?[2][]const u8 {
    var pb: [4200]u8 = undefined;
    if (home.len == 0) return null;
    const r = resolve(inHome(&pb, c) orelse return null, rb);
    if (under(root, r) or under(r, root)) return null;
    for (mounts[0..n_mounts]) |m| if (m.rw and under(r, m.real)) {
        const at = std.fmt.bufPrint(ab, "{s}{s}", .{ m.at, r[m.real.len..] }) catch return null;
        return [2][]const u8{ r, at };
    };
    return null;
}

/// Each of `host_caches` commands could write: read-only to them, made first (else a command makes
/// it, for the host). Zig's is swapped for a folder of their own beside it (awl-sandbox/zig), which
/// nothing on the host reads: zig writes its cache on every build.
fn hostCaches(a: *Args) void {
    for (host_caches, 0..) |c, i| {
        var rb: [4096]u8 = undefined;
        var ab: [4200]u8 = undefined;
        const h = hostCache(c, &rb, &ab) orelse continue;
        const d = std.fs.path.dirname(h[0]) orelse continue;
        if (!sys.exists(d)) continue;
        session.mkdirs(h[0]);
        var ob: [4200]u8 = undefined;
        var qb: [4096]u8 = undefined;
        const own = if (i == 0) std.fmt.bufPrint(&ob, "{s}/awl-sandbox/{s}", .{ d, std.fs.path.basename(h[0]) }) catch "" else "";
        // not one that a command put a link on the way to (to the host's own cache)
        const mine = own.len > 0 and std.mem.eql(u8, resolve(own, &qb), own);
        if (mine) session.mkdirs(own);
        if (mine and kindOf(own) == linux.S.IFDIR) {
            // awl-sandbox and its zig made mount points: while any sandbox runs, no command can
            // swap either for a link to the host's cache before the next sandbox binds it
            a.bindIf("--bind", std.fs.path.dirname(own).?);
            a.bindIf("--bind", own);
            a.bindAt("--bind", own, h[1]);
        } else a.bindAt("--ro-bind", h[0], h[1]);
    }
}

/// Each folder of `dir` (resolved) that commands could rename, in a folder they can write, made
/// a mount point (the mounts in it go on top again); read-only in a read-only project. A link on
/// the way has no mount point: exposed() keeps MCP off then.
fn pin(a: *Args, dir: []const u8) void {
    var rb: [4096]u8 = undefined;
    const r = resolve(dir, &rb);
    var i: usize = 1;
    while (std.mem.indexOfScalarPos(u8, r, i, '/')) |e| : (i = e + 1) {
        const d = r[0..e];
        if (!writable(r[0 .. i - 1 + @intFromBool(i == 1)]) or std.mem.eql(u8, d, root) or kindOf(d) != linux.S.IFDIR or pinned(a, d)) continue;
        a.bindIf(if (ro_root and under(d, root)) "--ro-bind" else "--bind", d);
        if (std.mem.eql(u8, std.fs.path.dirname(d) orelse "", "/tmp")) scanSockets(a, d, 0, false, false); // as maskTmpSockets did
        for (mounts[0..n_mounts]) |m| if (!m.rw and under(m.at, d)) a.bindAt("--ro-bind", m.real, m.at);
        if (under(root, d)) a.bindIf("--bind", root);
        for (mounts[0..n_mounts]) |m| if (m.rw and under(m.at, d)) a.bindAt("--bind", m.real, m.at);
    }
}

/// `d` is a mount point already: binding it again would cover the mounts in it.
fn pinned(a: *const Args, d: []const u8) bool {
    for (2..a.n) |i| {
        const how = std.mem.span(a.v[i - 2].?);
        if ((std.mem.eql(u8, how, "--bind") or std.mem.eql(u8, how, "--ro-bind")) and std.mem.eql(u8, std.mem.span(a.v[i].?), d)) return true;
    }
    return false;
}

fn aboveStdio(rc: usize) ?i32 {
    if (linux.errno(rc) != .SUCCESS) return null;
    if (rc > 2) return @intCast(rc);
    defer sys.close(@intCast(rc));
    const up = linux.fcntl(@intCast(rc), linux.F.DUPFD_CLOEXEC, 3);
    return if (linux.errno(up) == .SUCCESS) @intCast(up) else null;
}

/// The user's git settings that a commit needs: who they are, what they ignore, line endings and
/// filters (Git LFS). Nothing else of ~/.gitconfig is shown: it can hold credential helpers and
/// tokens. git reads the file itself, so that an include for this folder counts, outside the
/// sandbox: `git config` runs nothing that a config names.
fn gitIdentity(a: *Args) void {
    var pb: [4200]u8 = undefined;
    const dest = inHome(&pb, "/.gitconfig") orelse return;
    if (shown(dest)) return; // AWL_SANDBOX_HOME names it
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return;
    const pid_rc = linux.fork();
    if (pid_rc == 0) {
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        _ = linux.dup2(@intCast(devnull), 0);
        _ = linux.dup2(p[1], 1);
        _ = linux.dup2(@intCast(devnull), 2);
        sys.unblockAll();
        var env: [1024]?[*:0]const u8 = undefined;
        const argv = [_:null]?[*:0]const u8{ "/usr/bin/git", "config", "--includes", "--show-scope", "--null", "--get-regexp", "^(user\\.(name|email)|init\\.defaultbranch|core\\.(excludesfile|attributesfile|autocrlf|eol)|safe\\.directory|filter\\..*)$" };
        _ = linux.execve(argv[0].?, &argv, sys.gitEnvp(sys.envp, &env));
        linux.exit_group(127);
    }
    sys.close(p[1]);
    defer sys.close(p[0]);
    if (linux.errno(pid_rc) != .SUCCESS) return;
    var ob: @import("buf.zig").Buf = .init(4 << 20);
    defer ob.free();
    while (!ob.full()) {
        const room = ob.extend(1 << 16);
        const got = sys.read(p[0], room) catch 0;
        ob.truncate(ob.len - (room.len - got));
        if (got == 0) break;
    }
    var past_cap: [512]u8 = undefined;
    while ((sys.read(p[0], &past_cap) catch 0) > 0) {}
    var status: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid_rc), &status, 0, null)) == .INTR) {}
    a.git_fd = aboveStdio(linux.memfd_create("gitconfig", linux.MFD.CLOEXEC)) orelse return;
    var it = std.mem.splitScalar(u8, ob.items(), 0); // scope, then "key\nvalue", of each setting
    while (it.next()) |scope| {
        const kv = it.next() orelse break;
        if (it.peek() == null or !std.mem.eql(u8, scope, "global")) continue; // (cut off; the others are read anyway)
        const cut = std.mem.indexOfScalar(u8, kv, '\n') orelse continue;
        var wb: [8192]u8 = undefined;
        sys.writeAll(a.git_fd, gitSetting(kv[0..cut], kv[cut + 1 ..], &wb) orelse continue) catch {};
        if (!std.mem.endsWith(u8, kv[0..cut], "sfile")) continue; // core.excludesfile, core.attributesfile
        const f = if (std.mem.startsWith(u8, kv[cut + 1 ..], "~/")) inHome(&pb, kv[cut + 2 ..]) orelse continue else kv[cut + 1 ..];
        mount(f, .ro);
    }
    _ = linux.lseek(a.git_fd, 0, linux.SEEK.SET);
    var nb: [16]u8 = undefined;
    a.addAll(&.{ "--ro-bind-data", a.zs.z(std.fmt.bufPrint(&nb, "{d}", .{a.git_fd}) catch unreachable), a.zs.z(inHome(&pb, "/.gitconfig") orelse return) });
}

/// "filter.lfs.clean" and its value as a git config file has them. Null: does not fit.
fn gitSetting(key: []const u8, value: []const u8, out: []u8) ?[]const u8 {
    const a = std.mem.indexOfScalar(u8, key, '.') orelse return null;
    const z = std.mem.lastIndexOfScalar(u8, key, '.') orelse return null;
    var w: std.Io.Writer = .fixed(out);
    w.print("[{s}", .{key[0..a]}) catch return null;
    if (z > a) {
        w.writeAll(" ") catch return null;
        gitQuote(&w, key[a + 1 .. z]) catch return null;
    }
    w.print("]\n\t{s} = ", .{key[z + 1 ..]}) catch return null;
    gitQuote(&w, value) catch return null;
    w.writeAll("\n") catch return null;
    return w.buffered();
}

fn gitQuote(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeAll("\"");
    for (s) |c| switch (c) {
        '"', '\\' => try w.writeAll(&.{ '\\', c }),
        '\n' => try w.writeAll("\\n"),
        else => try w.writeAll(&.{c}),
    };
    try w.writeAll("\"");
}

/// Every folder between the project and `p` a mount point, so none can be renamed with `p` in it.
fn pinParents(a: *Args, how: [*:0]const u8, p: []const u8) void {
    if (!under(p, root)) return;
    var i = root.len + 1;
    while (std.mem.indexOfScalarPos(u8, p, @min(i, p.len), '/')) |s| : (i = s + 1) if (!a.has(p[0..s])) a.bindIf(how, p[0..s]);
}

const most_trees_bwrap_pins = 100;
const PinKind = enum(u8) { movable_never = 'd', readonly = 'f' };
var pinned_after_start: @import("buf.zig").Buf = .init(64 << 20);

fn pinAfterStart(kind: PinKind, p: []const u8) void {
    if (sys.exists(p)) pinned_after_start.print("{c}{s}\x00", .{ @intFromEnum(kind), p });
}

fn treeOf(dir: []const u8, out: *[4096]u8) ?[]const u8 {
    var pb: [4700]u8 = undefined;
    return gitPointer(std.fmt.bufPrint(&pb, "{s}/gitdir", .{dir}) catch return null, "", dir, out);
}

fn kernelSetsMountAttributes() bool {
    const no_fd: usize = @bitCast(@as(isize, -1));
    return linux.errno(linux.syscall5(.mount_setattr, no_fd, @intFromPtr(""), 0, 0, 0)) != .NOSYS;
}

fn moreTreesThanBwrapShouldPin(trees: []const u8) bool {
    if (backend == .docker or !kernelSetsMountAttributes()) return false;
    var wt = Trees.open(trees) orelse return false;
    defer sys.close(wt.fd);
    var n: usize = 0;
    while (wt.next()) |dir| {
        var ob: [4096]u8 = undefined;
        if (treeOf(dir, &ob)) |tree| if (writable(tree)) continue;
        n += 1;
        if (n > most_trees_bwrap_pins) return true;
    }
    return false;
}

/// The linked worktrees of `gitdir` whose folder a command cannot write (and the project's own):
/// git run there follows <gitdir>/worktrees/NAME/commondir. In one that a command can write it
/// could as well replace the .git file, so pinning would only stop `git worktree remove`.
fn pinWorktrees(a: *Args, how: [*:0]const u8) void {
    var tb: [4200]u8 = undefined;
    const trees = std.fmt.bufPrint(&tb, "{s}/worktrees", .{gitdir}) catch return;
    var wt = Trees.open(trees) orelse return;
    defer sys.close(wt.fd);
    a.bindIf(how, trees);
    var cb: [4200]u8 = undefined;
    var conf: [16384]u8 = undefined;
    const c = sys.readFile(std.fmt.bufPrint(&cb, "{s}/config", .{gitdir}) catch return, &conf) catch "";
    const own_config = c.len == conf.len or std.ascii.indexOfIgnoreCase(c, "worktreeconfig") != null;
    const later = moreTreesThanBwrapShouldPin(trees);
    while (wt.next()) |dir| {
        var pb: [4700]u8 = undefined;
        var ob: [4096]u8 = undefined;
        if (treeOf(dir, &ob)) |tree| {
            if (writable(tree) and !(under(tree, root) and std.mem.eql(u8, tree[root.len..], "/.git"))) continue;
            // Hidden in the home it would look deleted, and `git worktree prune` would drop it:
            // its .git file (one line that names `dir`), nothing else of it.
            var gb: [4096]u8 = undefined;
            if (closed and under(tree, home) and !shown(tree)) if (gitPointer(tree, "gitdir: ", std.fs.path.dirname(tree) orelse "/", &gb)) |g| if (std.mem.eql(u8, g, dir)) a.bindIf("--ro-bind", tree);
        }
        if (later) pinAfterStart(.movable_never, dir) else a.bindIf(how, dir);
        for ([_][]const u8{ "commondir", "gitdir" }) |name| {
            const f = std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, name }) catch continue;
            if (later) pinAfterStart(.readonly, f) else a.bindIf("--ro-bind", f);
        }
        if (!own_config) continue;
        // git reads this one only with extensions.worktreeConfig; an empty one says nothing
        const w = std.fmt.bufPrint(&pb, "{s}/config.worktree", .{dir}) catch continue;
        if (sys.open(w, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o644)) |f| sys.close(f) else |_| {}
        if (later) pinAfterStart(.readonly, w) else a.bindIf("--ro-bind", w);
    }
}

/// What `p` itself is, no link followed: S.IFDIR, S.IFREG, S.IFLNK, ...; 0 when it is not there.
pub fn kindOf(p: []const u8) u32 {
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
    scanSockets(a, "/tmp", 1, false, false);
    scanSockets(a, "/run", 3, true, false);
    // /var/run is a link to /run nearly everywhere; where it is a folder of its own, that too
    var vb: [4096]u8 = undefined;
    const var_run = resolve("/var/run", &vb);
    if (!under(var_run, "/run")) scanSockets(a, var_run, 3, true, false);
}

/// `whole`: a folder of nothing but sockets (tmux's, an ssh agent's) is hidden whole, one mount
/// however many sockets it holds (not /tmp or /run themselves).
fn scanSockets(a: *Args, dir: []const u8, depth: u8, mine: bool, whole: bool) void {
    var zb: [1024]u8 = sys.unfilled(1024);
    const dfd_rc = linux.open(sys.z(&zb, dir), .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(dfd_rc) != .SUCCESS) {
        if (mine and linux.errno(dfd_rc) == .ACCES and !keptIn(dir) and linux.errno(linux.access(sys.z(&zb, dir), linux.X_OK)) == .SUCCESS) a.addAll(&.{ "--tmpfs", a.zs.z(dir) });
        return;
    }
    const dfd: i32 = @intCast(dfd_rc);
    defer sys.close(dfd);
    if (whole and onlySockets(dfd) and !keptIn(dir)) {
        // With the folder's own mode: bwrap makes a tmpfs 0755, and tmux refuses a socket folder
        // that others may enter (`tmux -L agent` in /tmp/tmux-UID, 0700 on the host)
        var st: linux.Statx = undefined;
        const mode = if (linux.errno(linux.statx(dfd, "", linux.AT.EMPTY_PATH, .{ .MODE = true }, &st)) == .SUCCESS) st.mode & 0o7777 else 0o700;
        var mb: [8]u8 = undefined;
        return a.addAll(&.{ "--perms", a.zs.z(std.fmt.bufPrint(&mb, "{o:0>4}", .{mode}) catch unreachable), "--tmpfs", a.zs.z(dir) });
    }
    _ = linux.lseek(dfd, 0, linux.SEEK.SET);
    var b: [4096]u8 align(8) = sys.unfilled(4096);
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
            var pb: [1280]u8 = sys.unfilled(1280);
            var p: []const u8 = std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, name }) catch {
                a.overflow = true;
                continue;
            };
            var kind = e.type;
            var lb: [4096]u8 = sys.unfilled(4096);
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
                if (if (mine) linux.errno(linux.faccessat(dfd, sys.z(&nb, name), linux.W_OK, 0)) != .SUCCESS else unixsock.dead(dfd, sys.z(&nb, name), 10)) continue;
                a.addAll(&.{ "--ro-bind", "/dev/null", a.zs.z(p) });
            } else if (kind == linux.DT.DIR and depth > 0 and !(mine and std.mem.eql(u8, p, "/run/user"))) scanSockets(a, p, depth - 1, mine, true);
        }
    }
}

/// The open folder `dfd` holds at least one entry and every entry is a socket. Stops at the
/// first that is not.
fn onlySockets(dfd: i32) bool {
    var b: [4096]u8 align(8) = sys.unfilled(4096);
    var any = false;
    while (true) {
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch return false;
        if (got == 0) return any;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")])), 0);
            off += e.reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (e.type != linux.DT.SOCK) {
                if (e.type != linux.DT.UNKNOWN) return false;
                var st: linux.Statx = undefined;
                var nb: [256]u8 = undefined;
                if (linux.errno(linux.statx(dfd, sys.z(&nb, name), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true }, &st)) != .SUCCESS or !linux.S.ISSOCK(st.mode)) return false;
            }
            any = true;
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

pub fn hidesHostSocket(path: []const u8) bool {
    if (!on or path.len == 0 or path[0] != '/' or path.len > 1024) return false;
    var rb: [4096]u8 = undefined;
    var zb: [4097]u8 = undefined;
    const real = resolve(path, &rb);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, real), 0, .{ .TYPE = true }, &st)) != .SUCCESS or !linux.S.ISSOCK(st.mode)) return false;
    return !kept(real) and linux.errno(linux.access(sys.z(&zb, real), linux.W_OK)) == .SUCCESS;
}

/// Every other socket of the host's with a path (the kernel's list, /proc/net/unix) that commands
/// would see and this user may connect to, at any depth: lxd's and incus's under /var give root to
/// their group. Not /tmp and /run (maskTmpSockets, by their own rules), /dev (the sandbox's own),
/// SSSD's (name lookups of a directory's users) or the project. After the binds, as maskHidden.
var pinning = false; // maskSocket: the folders on the way (pinSockets), not the mask
fn maskListed(a: *Args) void {
    const fd = sys.open("/proc/net/unix", .{ .CLOEXEC = true }, 0) catch return;
    defer sys.close(fd);
    var b: [8192]u8 = undefined;
    var n: usize = 0;
    // the paths done: each connection a server accepted repeats its path (journald's, hundreds).
    // (Resolved each, not skipped by name: /run/x can be a link to a folder in /var.)
    var seen: [256]u64 = @splat(0);
    var k: usize = 0;
    while (true) {
        const got = sys.read(fd, b[n..]) catch 0;
        n += got;
        var rest: []const u8 = b[0..n];
        // "Num: RefCount Protocol Flags Type St Inode Path": the path is all after the first " /"
        while (std.mem.indexOfScalar(u8, rest, '\n')) |e| : (rest = rest[e + 1 ..]) {
            const s = std.mem.indexOf(u8, rest[0..e], " /") orelse continue;
            const h = std.hash.Wyhash.hash(0, rest[s + 1 .. e]);
            if (std.mem.indexOfScalar(u64, &seen, h) != null) continue;
            seen[k % seen.len] = h;
            k += 1;
            maskSocket(a, rest[s + 1 .. e], false);
        }
        if (got == 0) return;
        n = if (rest.len == b.len) 0 else rest.len; // (no socket path is that long)
        std.mem.copyForwards(u8, b[0..n], rest[0..n]);
    }
}

/// `term`: a terminal multiplexer's (terms), wherever it is. A project that holds the home folder or
/// ~/.config is no program's own folder: the sockets there are masked too.
fn maskSocket(a: *Args, p: []const u8, term: bool) void {
    var rb: [4096]u8 = undefined;
    const r = resolve(p, &rb);
    if (!term) for ([_][]const u8{ "/tmp", "/run", "/dev", "/var/lib/sss/pipes" }) |w| if (under(r, w)) return;
    var cb: [4200]u8 = undefined;
    var qb: [4096]u8 = undefined;
    if (!term and under(r, root) and !under(resolve(inHome(&cb, "/.config") orelse "", &qb), root)) return;
    var zb: [4200]u8 = undefined;
    if (!linux.S.ISSOCK(kindOf(r)) or kept(p) or kept(r) or hidden(r) or linux.errno(linux.access(sys.z(&zb, r), linux.W_OK)) != .SUCCESS) return;
    if (pinning) return pin(a, r);
    if (ownPath(r) and (term or !a.has(r))) a.addAll(&.{ "--ro-bind", "/dev/null", a.zs.z(r) });
    var ab: [4200]u8 = undefined;
    for (mounts[0..n_mounts]) |m| if (under(r, m.real)) {
        const at = std.fmt.bufPrint(&ab, "{s}{s}", .{ m.at, r[m.real.len..] }) catch continue;
        if (!a.has(at)) a.addAll(&.{ "--ro-bind", "/dev/null", a.zs.z(at) });
    };
}

/// Where the control sockets of Herdr and tmux are: whoever connects runs commands in the user's
/// terminals, outside the sandbox. 0, 1: Herdr's folder (it holds the user's config too); 2, 3: tmux's
/// (sockets only); then the sockets that variables name. Null: none, or not absolute.
fn termAt(i: usize, b: *[4200]u8) ?[]const u8 {
    const v = absEnv(([_][]const u8{ "XDG_CONFIG_HOME", "", "TMUX_TMPDIR", "", "HERDR_SOCKET_PATH", "HERDR_SOCKET_PATH", "HERDR_CLIENT_SOCKET_PATH", "TMUX" })[i]);
    if (i == 1) return inHome(b, "/.config/herdr");
    if (i == 3) return std.fmt.bufPrint(b, "/tmp/tmux-{d}", .{linux.getuid()}) catch null;
    if (v.len == 0) return null;
    return switch (i) {
        0 => std.fmt.bufPrint(b, "{s}/herdr", .{v}) catch null,
        2 => std.fmt.bufPrint(b, "{s}/tmux-{d}", .{ v, linux.getuid() }) catch null,
        5 => std.fmt.bufPrint(b, "{s}-client.sock", .{if (std.mem.endsWith(u8, v, ".sock")) v[0 .. v.len - 5] else v}) catch null,
        7 => blk: { // PATH,PID,SESSION, and PATH may hold a comma
            const e = std.mem.lastIndexOfScalar(u8, v, ',') orelse break :blk v;
            break :blk v[0 .. std.mem.lastIndexOfScalar(u8, v[0..e], ',') orelse e];
        },
        else => v,
    };
}
const term_n = 8;
/// tmux's folders have an empty one over them: a server started later is out of reach as well.
var term_cover: [term_n]bool = @splat(false);
/// The sockets there when the session sandbox was built, which it masks. Another one since (a server
/// started, or started again: a mask stays on the file it was put on) ends that sandbox (watchHidden, ready).
var term_ids: [512]u64 = undefined;
var term_ids_n: usize = 0;
/// A place that cannot be watched (a link that leads nowhere): looked at every 50 ms.
var term_blind = false;

/// `at` is one of tmux's folders with an empty one over it (`above`: or a folder that holds one).
fn termCovered(at: []const u8, above: bool) bool {
    for (2..4) |i| {
        var tb: [4200]u8 = sys.unfilled(4200);
        var rb: [4096]u8 = sys.unfilled(4096);
        if (!term_cover[i]) continue;
        const r = resolve(termAt(i, &tb) orelse continue, &rb);
        if (std.mem.eql(u8, r, at) or (above and under(r, at))) return true;
    }
    return false;
}

/// Commands see `r` (resolved): there is a mask to put on it.
fn termSeen(r: []const u8) bool {
    if (under(r, "/run/user")) return false; // hidden whole
    if (ownPath(r)) return true;
    for (mounts[0..n_mounts]) |m| if (under(r, m.real)) return true;
    return false;
}

/// The folders with a socket to mask that commands could rename are mount points: else a command
/// moves one, and in the next sandbox the socket answers where nothing looks for it.
fn pinSockets(a: *Args) void {
    pinning = true;
    defer pinning = false;
    term_cover = @splat(false);
    term_cover[2] = true; // (tmux's have a mount of their own)
    term_cover[3] = true;
    _ = terms(a, -1);
    maskListed(a);
}

fn maskTerms(a: *Args) void {
    if (extra_rw.len == 0) term_ids_n = 0;
    for (2..4) |i| {
        var b: [4200]u8 = undefined;
        var rb: [4096]u8 = undefined;
        var zb: [4200]u8 = undefined;
        term_cover[i] = false;
        const p = termAt(i, &b) orelse continue;
        const d = resolve(std.fs.path.dirname(p) orelse continue, &rb);
        // (elsewhere tmux's folder may be a mount's, under another name: masked one by one, and watched)
        if (!termSeen(d) or !ownPath(d) or keptIn(p)) continue;
        if (on and kindOf(p) == 0) _ = linux.mkdir(sys.z(&zb, p), 0o700); // as tmux makes it, and takes it
        var qb: [4096]u8 = undefined;
        const r = resolve(p, &qb);
        if (kindOf(p) != linux.S.IFDIR or under(root, r)) continue; // (a link: tmux refuses it)
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, r), 0, .{ .MODE = true }, &st)) != .SUCCESS) continue;
        var mb: [8]u8 = undefined;
        a.addAll(&.{ "--perms", a.zs.z(std.fmt.bufPrint(&mb, "{o:0>4}", .{st.mode & 0o7777}) catch unreachable), "--tmpfs", a.zs.z(r) });
        term_cover[i] = true;
    }
    _ = terms(a, -1);
}

/// Every socket in those places. `a`: masked, and remembered (not for /undo's sandbox). Else: is there
/// one that was not there when the sandbox was built? `ino`: the folders on the way watched first.
fn terms(a: ?*Args, ino: i32) bool {
    term_blind = false;
    var new = false;
    for (0..term_n) |i| {
        var b: [4200]u8 = sys.unfilled(4200);
        const p = termAt(i, &b) orelse continue;
        var rb: [4096]u8 = sys.unfilled(4096);
        if (term_cover[i]) continue;
        const up = resolve(std.fs.path.dirname(p) orelse continue, &rb);
        for (2..4) |k| {
            var cb: [4200]u8 = sys.unfilled(4200);
            if (term_cover[k]) if (termAt(k, &cb)) |c| if (under(p, c)) break;
        } else {
            if (std.mem.eql(u8, up, "/nonexistent")) term_blind = true;
            if (termSeen(up)) termWatch(ino, up);
            if (termIn(a, ino, p, if (i < 2) 3 else if (i < 4) 1 else 0)) new = true;
        }
    }
    return new;
}

/// `depth`: 0: `p` may be a socket itself; 1: or a folder of them; 3: Herdr's, with those in sessions/NAME.
fn termIn(a: ?*Args, ino: i32, p: []const u8, depth: u8) bool {
    var rb: [4096]u8 = undefined;
    const r = resolve(p, &rb);
    if (std.mem.eql(u8, r, "/nonexistent")) term_blind = true;
    if (!termSeen(r) or kept(p) or kept(r)) return false;
    var zb: [4200]u8 = undefined;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, r), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .INO = true, .CTIME = true, .BTIME = true }, &st)) != .SUCCESS) return false;
    if (linux.S.ISSOCK(st.mode)) {
        // (with the time it was made: the next socket can get the same inode number. Not when it last changed,
        // where the file system knows better: tmux sets a socket's mode as clients come and go)
        const at = if (st.mask.BTIME) st.btime else st.ctime;
        const id = std.hash.Wyhash.hash(st.ino, std.mem.asBytes(&[4]u64{ st.dev_major, st.dev_minor, @bitCast(at.sec), at.nsec }));
        const x = a orelse return std.mem.indexOfScalar(u64, term_ids[0..term_ids_n], id) == null;
        maskSocket(x, r, true);
        if (pinning or extra_rw.len > 0) return false;
        if (term_ids_n == term_ids.len) x.overflow = true else {
            term_ids[term_ids_n] = id;
            term_ids_n += 1;
        }
        return false;
    }
    if (depth == 0 or !linux.S.ISDIR(st.mode)) return false;
    termWatch(ino, r);
    const fd = sys.open(r, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return false;
    defer sys.close(fd);
    var new = false;
    var b: [2048]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(fd, &b, b.len)) catch return new;
        if (got == 0) return new;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")])), 0);
            off += e.reclen;
            if (e.type == linux.DT.REG or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const down = if (depth == 3 and !std.mem.eql(u8, name, "sessions")) 0 else depth - 1;
            var pb: [4200]u8 = undefined;
            if (termIn(a, ino, std.fmt.bufPrint(&pb, "{s}/{s}", .{ r, name }) catch continue, down)) new = true;
        }
    }
}

/// What is made in `d`, or in the nearest folder above it that is there, wakes watchHidden.
fn termWatch(ino: i32, d0: []const u8) void {
    if (ino < 0) return;
    var d = d0;
    while (kindOf(d) != linux.S.IFDIR) d = std.fs.path.dirname(d) orelse return;
    var zb: [4200]u8 = undefined;
    watchDir(ino, sys.z(&zb, d), linux.IN.CREATE | linux.IN.MOVED_TO | linux.IN.MOVE_SELF);
}

/// Start the session sandbox unless it is running. null: ready; else why it failed.
pub fn ready() ?[]const u8 {
    var failed: u8 = 0;
    var moved: u8 = 0;
    while (true) {
        unstarted = false;
        unsettled = false;
        const why = build() orelse return null;
        if (unsettled and moved < 3) {
            moved += 1;
            continue;
        }
        if (!unstarted) return why;
        failed += 1;
        if (givesUp(failed, why)) {
            forgetStart();
            return why;
        }
    }
}

fn givesUp(failed: u8, why: []const u8) bool {
    return failed >= startsFor(why);
}

test "starts that fail in different ways end at the limit too, whatever failed last" {
    const gone = "the sandbox did not start: bwrap: Can't create file at /srv/x/s: Read-only file system";
    const other = "the sandbox did not start: bwrap: Creating new namespace failed: No space left on device";
    for (0..8) |went_away| {
        var failed: u8 = 0;
        while (true) {
            failed += 1;
            if (givesUp(failed, if (failed <= went_away) gone else other)) break;
            try t.expect(failed < 6);
        }
        try t.expectEqual(@min(6, @max(2, went_away + 1)), failed);
    }
}

fn startsFor(why: []const u8) u8 {
    const a_listed_path_went_away = [_][]const u8{ "bwrap: Can't create file ", "bwrap: Can't mkdir ", "bwrap: Can't find source path ", ": Read-only file system", ": No such file or directory" };
    for (a_listed_path_went_away) |x| if (std.mem.indexOf(u8, why, x) != null) return 6;
    return 2;
}

test "a start that failed on a path that went away is tried six times, any other twice" {
    try t.expectEqual(6, startsFor("the sandbox did not start: bwrap: Can't create file at /srv/x/s: Read-only file system"));
    try t.expectEqual(6, startsFor("the sandbox did not start: bwrap: Can't create file /srv/x/s: Read-only file system"));
    try t.expectEqual(6, startsFor("the sandbox did not start: bwrap: Words of another version /srv/x/s: Read-only file system"));
    try t.expectEqual(6, startsFor("the sandbox did not start: bwrap: Can't mkdir /srv/x/d: Read-only file system"));
    try t.expectEqual(6, startsFor("the sandbox did not start: bwrap: Can't find source path /srv/x/f: No such file or directory"));
    try t.expectEqual(2, startsFor("the sandbox did not start: bwrap: setting up uid map: Permission denied"));
    try t.expectEqual(2, startsFor("the sandbox did not start: bwrap exited"));
}

const immune_to_signals_from_inside = "--as-pid-1";
const setpriv = "/usr/bin/setpriv";
const die_with_parent_though_apparmor_clears_it = [_][*:0]const u8{ setpriv, "--pdeathsig", "KILL" };

/// bubblewrap ended before the sandbox was there: no command ran.
var unstarted = false;
var unsettled = false;

fn build() ?[]const u8 {
    if (extra_rw.len == 0) { // (not /undo's git sandbox)
        if (quiet) adopt();
        var ab: [4200]u8 = undefined;
        for (guarded, had, links, &away) |g, h, l, *x| {
            if (h and !x.* and l.len == 0) x.* = !made(g, guardedAt(&ab, g) orelse continue);
        }
        var mounts_are = lookAtMounts(.command_starts);
        const one_that_is_ending_cannot_be_entered: i32 = if (mounts_are == .late_writable) 100 else 0;
        const died = holder != 0 and endsWithin(pidfd, one_that_is_ending_cannot_be_entered) and watcherVerdict() == 0;
        if (died) {
            ended = .died;
            stop();
            mounts_are = .sound;
        }
        const gone_mount = mounts_are == .guard_lost;
        const new_term = holder != 0 and terms(null, -1);
        if (stale or mounts_are != .sound or new_term) {
            if (watch_pid != 0) watchReap(1);
            const late = watch_fired == 7 or mounts_are == .late_writable;
            const term = watch_fired == 5 or if (gone_mount) termCovered(lostAt(), false) else new_term;
            if (table >= 0 and !quiet) ended = if (term or late) if (watch_noted) .no else if (late) .mounted else .terminal else if (gone_mount) .replaced else .restarted;
            stop();
        }
        stale = false;
    }
    if (holder != 0) {
        var status: u32 = 0;
        const rc = linux.wait4(holder, &status, 1, null); // WNOHANG
        if (linux.errno(rc) == .SUCCESS and rc == 0 and hide_sum == hideSum() and lock_sum == lockSum() and hideProblem() == null) return null;
        stop();
    }
    if (onWsl()) |why| return why;
    if (hideProblem()) |why| return why; // (stop() above ended one that ran)
    if (lockSettings()) |why| return why;
    const locks_are = lockSum();
    const sum = hideSum(); // before the mounts are chosen: a change while it starts restarts it next time
    noteIds();
    const S = struct {
        var a: Args = .{};
        var err: [512]u8 = undefined;
    };
    S.a = .{};
    const a = &S.a;
    options(a, net);
    const files = boundSum(a);
    defer if (a.git_fd > 0) sys.close(a.git_fd);
    if (backend == .docker) return dockerStart(a, sum, files, locks_are);
    // The holder gets the keyring filter too: where ptrace is open to the same user
    // (yama ptrace_scope 0), a command could otherwise make it call keyctl.
    const sfd = aboveStdio(linux.memfd_create("seccomp", linux.MFD.CLOEXEC)) orelse return "the sandbox did not start: memfd_create failed";
    defer sys.close(sfd);
    sys.writeAll(sfd, std.mem.sliceAsBytes(key_filter)) catch return "the sandbox did not start: memfd write failed";
    _ = linux.lseek(sfd, 0, linux.SEEK.SET);
    var sb: [16]u8 = undefined;
    a.addAll(&.{ "--seccomp", a.zs.z(std.fmt.bufPrint(&sb, "{d}", .{sfd}) catch unreachable) });
    var p: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&p, .{ .CLOEXEC = true })) != .SUCCESS) return "pipe failed";
    const info = aboveStdio(@intCast(p[1])) orelse {
        sys.close(p[0]);
        return "pipe failed";
    };
    // "ready" comes from inside, so every mount is in place before the first command joins.
    a.addAll(&.{ "--info-fd", a.zs.z(std.fmt.bufPrint(&sb, "{d}", .{info}) catch unreachable) });
    if (sys.exists(setpriv)) {
        a.addAll(&.{ immune_to_signals_from_inside, "--" });
        a.addAll(&die_with_parent_though_apparmor_clears_it);
    } else a.add("--");
    a.addAll(&.{ "/bin/sh", "-c", "reap_orphans='/usr/bin/env --ignore-signal=CHLD'; $reap_orphans /bin/sh -c : 2>/dev/null || reap_orphans=; echo ready || exit; exec $reap_orphans /usr/bin/sleep infinity" });
    if (a.overflow) {
        sys.close(p[0]);
        sys.close(info);
        return "the sandbox did not start: too many paths to hide or pin (sockets, linked worktrees?); AWL_SANDBOX_SOCKETS names ones to keep, or clean /tmp";
    }
    a.v[a.n] = null;
    const Child = struct {
        a: *const Args,
        sfd: i32,
        info: i32,
        pub fn run(c: *const @This()) noreturn {
            // Its own session: Ctrl-C in the terminal signals the whole foreground group, and a
            // SIGINT landing while bubblewrap sets up killed it and left awl waiting on its pipe.
            _ = linux.setsid();
            const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
            _ = linux.dup2(@intCast(devnull), 0);
            _ = linux.dup2(c.info, 1);
            _ = linux.dup2(c.info, 2);
            for ([_]i32{ c.a.git_fd, c.sfd, c.info }) |fd| {
                if (fd > 2) _ = linux.fcntl(fd, linux.F.SETFD, 0);
            }
            // A Ctrl-C between the fork and setsid above is pending here too: taken off, or it
            // would end bubblewrap the moment signals are unblocked and the command would be told
            // the sandbox cannot start. awl has the same Ctrl-C and cancels the turn.
            sys.on_quit = null; // a TERM pending here must not run the TUI's terminal restore in this child
            sys.drainSignals();
            sys.unblockAll();
            const no_env = [_:null]?[*:0]const u8{};
            _ = linux.execve(bwrap, &c.a.v, &no_env);
            linux.exit_group(127);
        }
    };
    const pid_rc = forkCommand(net, &Child{ .a = a, .sfd = sfd, .info = info });
    if (linux.errno(pid_rc) != .SUCCESS) {
        sys.close(p[0]);
        sys.close(info);
        return "fork failed";
    }
    holder = @intCast(pid_rc);
    sys.close(info);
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
        if ((sys.check(sys.poll(&pf, 1, if (gone) 0 else 50)) catch 0) == 0) {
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
        unstarted = waited_ms < 20_000;
        const msg = std.mem.trim(u8, b[0..n], " \r\n");
        return std.fmt.bufPrint(&S.err, "the sandbox did not start: {s}{s}", .{ if (msg.len > 0) msg[0..@min(msg.len, 300)] else "bwrap exited", ubuntu(msg) }) catch "the sandbox did not start";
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
    pinLinks(@intCast(child));
    if (!pinTrees(@intCast(child))) {
        stop();
        unsettled = true;
        return "the sandbox did not start: awl could not make the files of this repository's linked worktrees read-only";
    }
    if (extra_rw.len == 0) if (settle(a, files)) |why| return why;
    gen +%= 1;
    hide_sum = sum;
    lock_sum = locks_are;
    // (not /undo's git sandbox: its output never reaches the model)
    if (extra_rw.len == 0 and !watchHidden(sum)) {
        stop();
        return "the sandbox did not start: awl could not start the process that watches its read-only and hidden files";
    }
    return null;
}

/// ready() for AWL_SANDBOX=docker: the container of the mounts `a` gives bubblewrap.
fn dockerStart(a: *Args, sum: u64, files: u64, locks_are: u64) ?[]const u8 {
    const Mem = struct { d: Args, m: docker.Mounts, err: [512]u8 };
    const S = struct {
        var mem: ?*Mem = null;
    };
    if (S.mem == null) {
        const rc = linux.mmap(null, @sizeOf(Mem), .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(rc) != .SUCCESS) return "the sandbox did not start: awl could not map memory for it";
        S.mem = @ptrFromInt(rc);
    }
    const M = S.mem.?;
    if (docker.prepare(sessions)) |why| return why;
    if (a.overflow) return "the sandbox did not start: too many paths to hide or pin (sockets, linked worktrees?); AWL_SANDBOX_SOCKETS names ones to keep, or clean /tmp";
    a.v[a.n] = null;
    // what bubblewrap reads from a descriptor (the ~/.gitconfig commands see) is a file of awl's
    // own here, which no command can reach; unlinked once mounted
    var gb: [512]u8 = undefined;
    const data: []const u8 = if (sessions.len > 0 and sys.exists(sessions)) std.fmt.bufPrint(&gb, "{s}/.awl-{d}-docker-gitconfig", .{ sessions, linux.getpid() }) catch "" else "";
    docker.translate(a.v[0..a.n], &M.m, data);
    defer if (data.len > 0) {
        var zb: [520]u8 = undefined;
        _ = linux.unlink(sys.z(&zb, data));
    };
    if (M.m.overflow) return "the sandbox did not start: too many paths to hide or pin (sockets, linked worktrees?); AWL_SANDBOX_SOCKETS names ones to keep, or clean /tmp";
    var nb: [48]u8 = undefined;
    cname.set(docker.newName(&nb) catch return "the sandbox did not start: " ++ sys.no_random);
    M.d = .{};
    if (docker.runArgv(&M.d, &M.m, cname.s(), net, root)) |why| return why;
    if (M.d.overflow) return "the sandbox did not start: too many paths to mount in the container";
    M.d.v[M.d.n] = null;
    const h = docker.start(&M.d.v) orelse return "the sandbox did not start: could not run docker";
    holder, holder_in, holder_out = .{ h.pid, h.in, h.out };
    // "ready" comes from awl inside, once every mount is in place. A first start can take a while.
    var b: [1024]u8 = undefined;
    var n: usize = 0;
    var waited_ms: u32 = 0;
    while (n < b.len and waited_ms < 60_000) {
        var pf = [1]linux.pollfd{.{ .fd = holder_out, .events = linux.POLL.IN, .revents = 0 }};
        if ((sys.check(sys.poll(&pf, 1, 100)) catch 0) == 0) {
            waited_ms += 100;
            continue;
        }
        const r = sys.read(holder_out, b[n..]) catch break;
        if (r == 0) break;
        n += r;
        if (std.mem.indexOf(u8, b[0..n], "ready\n") != null) break;
    }
    if (std.mem.indexOf(u8, b[0..n], "ready\n") == null) {
        stop();
        const msg = std.mem.trim(u8, b[0..n], " \r\n");
        return std.fmt.bufPrint(&M.err, "the sandbox did not start: {s}", .{if (msg.len > 0) msg[0..@min(msg.len, 400)] else if (waited_ms >= 60_000) "docker run did not finish in 60 s" else "docker run exited"}) catch "the sandbox did not start";
    }
    // the container's init, as the host sees it (it runs as the user): killing it (the watcher,
    // stop) ends the container at once. Else the docker client, whose end the daemon notices.
    const init = docker.initPidfd(cname.s());
    const pfd_rc: usize = if (init >= 0) @intCast(init) else linux.pidfd_open(holder, 0);
    if (linux.errno(pfd_rc) != .SUCCESS) {
        stop();
        return "the sandbox did not start: pidfd_open failed";
    }
    pidfd = @intCast(pfd_rc);
    if (extra_rw.len == 0 and init >= 0) if (settle(a, files)) |why| return why;
    if (extra_rw.len == 0 and init < 0 and (files != boundSum(a) or locks_are != lockSum())) {
        stop();
        unsettled = true;
        return "the sandbox did not start: a file that awl keeps read-only changed each time the container started";
    }
    gen +%= 1;
    lock_sum = locks_are;
    hide_sum = sum;
    if (extra_rw.len == 0 and !watchHidden(sum)) {
        stop();
        return "the sandbox did not start: awl could not start the process that watches its read-only and hidden files";
    }
    return null;
}

/// The sandbox's table of mounts (/proc/PID/mountinfo), open while it runs; -1: none (/undo's git sandbox, and
/// a container whose first process awl cannot see).
var table: i32 = -1;
var table_sum: u64 = 0;

var table_was: @import("buf.zig").Buf = .init(16 << 20); // what it said when the sandbox started
var guards: @import("buf.zig").Buf = .init(1 << 20); // the guarded paths then, links followed too, each ended by a 0
/// ready() ended a sandbox that did not have a guarded file read-only (else the watcher does).
pub var ended: enum { no, restarted, replaced, terminal, died, mounted } = .no;

fn readTable(b: *@import("buf.zig").Buf) void {
    b.len = 0;
    while (true) {
        var rb: [8192]u8 = sys.unfilled(8192);
        // (awl and its watcher share the file's offset)
        const n = linux.pread(table, &rb, rb.len, @intCast(b.len));
        if (linux.errno(n) != .SUCCESS or n == 0) return;
        b.add(rb[0..n]);
        if (b.full()) return b.reset();
    }
}

/// A line of the table: one of awl's mounts in a place commands write. Not whole file systems (root "/"), which
/// come and go under /tmp (AppImages), but for the empty ones over awl's config folder and tmux's, nor the masks over
/// sockets, which their owners remove all the time.
const Seen = struct { id: []const u8, raw: []const u8, at: []const u8 };
fn mountOf(l: []const u8, buf: *[4200]u8) ?Seen {
    var it = std.mem.splitScalar(u8, l, ' '); // ID PARENT MAJOR:MINOR ROOT WHERE ...
    const id = it.next() orelse return null;
    for (0..2) |_| _ = it.next();
    const from = it.next() orelse return null;
    const raw = it.next() orelse return null;
    if (raw.len > buf.len) return null;
    @memcpy(buf[0..raw.len], raw);
    const at = unescape(buf[0..raw.len]);
    const term = std.mem.eql(u8, from, "/") and termCovered(at, false);
    if (!term) if ((std.mem.eql(u8, from, "/") and !locked(at)) or !(rawWritable(at) or under(at, gitdir)) or (std.mem.eql(u8, from, "/null") and !secret(at))) return null;
    return .{ .id = id, .raw = raw, .at = at };
}

fn tableSum(b: *const @import("buf.zig").Buf) u64 {
    var sum: u64 = 0;
    var ab: [4200]u8 = undefined;
    var lines = std.mem.splitScalar(u8, b.items(), '\n');
    while (lines.next()) |l| if (mountOf(l, &ab)) |m| {
        sum +%= std.hash.Wyhash.hash(std.hash.Wyhash.hash(0, m.id), m.raw);
    };
    return sum;
}

const MountsById = struct {
    entries: @import("buf.zig").Buf = .init(32 << 20),

    fn of(text: []const u8) MountsById {
        var m: MountsById = .{};
        var at: usize = 0;
        while (at < text.len) {
            const end = std.mem.indexOfScalarPos(u8, text, at, '\n') orelse text.len;
            if (idOf(text[at..end])) |id| m.entries.add(std.mem.asBytes(&(@as(u64, id) << 32 | at)));
            at = end + 1;
        }
        std.sort.pdq(u64, m.sorted(), {}, std.sort.asc(u64));
        return m;
    }

    fn sorted(m: *const MountsById) []u64 {
        return @alignCast(std.mem.bytesAsSlice(u64, m.entries.items()));
    }

    fn idOf(text: []const u8) ?u32 {
        return std.fmt.parseInt(u32, std.mem.sliceTo(text, ' '), 10) catch null;
    }

    fn line(m: *const MountsById, text: []const u8, id: []const u8) ?[]const u8 {
        const want = idOf(id) orelse return null;
        const all = m.sorted();
        var low: usize = 0;
        var high = all.len;
        while (low < high) {
            const mid = (low + high) / 2;
            if (all[mid] >> 32 < want) low = mid + 1 else high = mid;
        }
        if (low == all.len or all[low] >> 32 != want) return null;
        return std.mem.sliceTo(text[@as(u32, @truncate(all[low]))..], '\n');
    }
};

test "MountsById: a mount's line is found by its whole id, in any order" {
    const text = "30 1 0:5 / /a rw\n4 1 0:5 / /b rw\n304 1 0:5 / /c rw\n";
    var m = MountsById.of(text);
    defer m.entries.free();
    try t.expectEqualStrings("30 1 0:5 / /a rw", m.line(text, "30").?);
    try t.expectEqualStrings("4 1 0:5 / /b rw", m.line(text, "4").?);
    try t.expectEqualStrings("304 1 0:5 / /c rw", m.line(text, "304").?);
    for ([_][]const u8{ "3", "31", "305", "" }) |id| try t.expect(m.line(text, id) == null);
    var none = MountsById.of("");
    defer none.entries.free();
    try t.expect(none.line("", "4") == null);
}

/// Has the sandbox lost a mount that guards something? A mount is on a file, not on its name: when the user, git
/// (config, push -u) or an editor renames a new file over a guarded one, or removes it, the kernel drops the
/// mount, and one renamed away takes it along; commands could then write what is at the path. awl's process
/// outside learns it from here. A mount whose path is gone too guards nothing, unless it is one a command may not
/// make (a worktree or a cache the user removed; made anew, it counts). `lost_at` gets the path.
fn lost(b: *const @import("buf.zig").Buf) bool {
    const sum = tableSum(b);
    if (sum == table_sum) return false;
    if (shared) |s| s.n = 0;
    if (b.len == 0) return true; // unknown: closed, not open
    var ab: [4200]u8 = undefined;
    var nb: [4200]u8 = undefined;
    var by_id = MountsById.of(b.items());
    defer by_id.entries.free();
    var lines = std.mem.splitScalar(u8, table_was.items(), '\n');
    next: while (lines.next()) |l| {
        const m = mountOf(l, &ab) orelse continue;
        if (by_id.line(b.items(), m.id)) |same| {
            if (mountOf(same, &nb)) |now| if (std.mem.eql(u8, now.raw, m.raw)) continue :next;
        }
        if (!guarding(m.at) and kindOf(m.at) == 0) continue;
        nameLost(m.at);
        return true;
    }
    table_sum = sum;
    return false;
}

/// `at` is a guarded path, awl's settings or session folder, tmux's folder or a secret, or a folder that holds one.
fn guarding(at: []const u8) bool {
    var it = std.mem.splitScalar(u8, guards.items(), 0);
    while (it.next()) |g| if (g.len > 0 and under(g, at)) return true;
    for (locks[0..n_locks]) |l| if (under(at, l) or under(l, at)) return true;
    // (tmux's folder gone: the next tmux makes another, which nothing covers)
    if (termCovered(at, true)) return true;
    return secret(at) or (sessions.len > 0 and under(sessions, at));
}

/// Shared with the watcher.
const Shared = struct { fg: bool, n: usize, at: [4000]u8, blind_n: usize, blind: [48]u8 };
var shared: ?*Shared = null;
fn nameLost(p: []const u8) void {
    const s = shared orelse return;
    s.n = @min(p.len, s.at.len);
    for (s.at[0..s.n], p[0..s.n]) |*d, c| d.* = if (c < 0x20 or c == 0x7f) '?' else c; // it is shown
}

/// The file that made awl end the sandbox last.
pub fn lostAt() []const u8 {
    const s = shared orelse return "a guarded file";
    return if (s.n > 0) s.at[0..s.n] else "a guarded file";
}

/// The kernel writes a space, tab, newline or backslash in a path as \ooo.
fn unescape(p: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < p.len) : (n += 1) {
        const c: ?u8 = if (p[i] == '\\' and i + 4 <= p.len) std.fmt.parseInt(u8, p[i + 1 ..][0..3], 8) catch null else null;
        p[n] = c orelse p[i];
        i += if (c == null) 1 else 4;
    }
    return p[0..n];
}

/// Which files the mounts in `a` are made of.
fn boundSum(a: *const Args) u64 {
    var h = std.hash.Wyhash.init(0);
    for (0..a.n -| 2) |i| {
        const how = std.mem.span(a.v[i].?);
        if (!std.mem.eql(u8, how, "--ro-bind") and !std.mem.eql(u8, how, "--bind")) continue;
        h.update(std.mem.asBytes(&(fileId(std.mem.span(a.v[i + 1].?)) orelse [2]u64{ 0, 0 })));
    }
    var it = std.mem.splitScalar(u8, pinned_after_start.items(), 0);
    while (it.next()) |x| if (x.len > 0) h.update(std.mem.asBytes(&(fileId(x[1..]) orelse [2]u64{ 0, 0 })));
    return h.final();
}

/// The sandbox runs: remember its mounts. One lost before that would not be missed later, so a file replaced
/// since `files` was taken means another start.
fn settle(a: *const Args, files: u64) ?[]const u8 {
    var ib: [1024]u8 = undefined;
    var pb: [64]u8 = undefined;
    const info = sys.readFile(std.fmt.bufPrint(&pb, "/proc/self/fdinfo/{d}", .{pidfd}) catch unreachable, &ib) catch "";
    const at = (std.mem.indexOf(u8, info, "\nPid:\t") orelse 0) + 6;
    table = sys.open(std.fmt.bufPrint(&pb, "/proc/{s}/mountinfo", .{std.mem.sliceTo(info[@min(at, info.len)..], '\n')}) catch "", .{ .CLOEXEC = true }, 0) catch -1;
    if (table >= 0) {
        readTable(&table_was);
        table_sum = tableSum(&table_was);
        init_pid = std.fmt.parseInt(u32, std.mem.sliceTo(info[@min(at, info.len)..], '\n'), 10) catch 0;
        kids = firstKids(&own_child) orelse 0;
        guards.len = 0;
        for (guarded) |g| {
            var gb: [4200]u8 = undefined;
            var lb: [4096]u8 = undefined;
            if (guardedAt(&gb, g)) |p| guards.print("{s}\x00", .{p});
            if (guardedMount(g, &gb, &lb)) |p| guards.print("{s}\x00", .{p});
        }
        if (shared == null) {
            const m = linux.mmap(null, @sizeOf(Shared), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
            if (linux.errno(m) == .SUCCESS) shared = @ptrFromInt(m);
        }
    }
    if (table >= 0) keepAskedWritable(a);
    const mounts_are = lookAtMounts(.sandbox_starts);
    if (table >= 0 and table_sum != 0 and files == boundSum(a) and mounts_are == .sound) return null;
    stop();
    unsettled = true;
    if (mounts_are == .late_writable) return "the sandbox did not start: awl could not make a file system that was mounted meanwhile read-only in it";
    return "the sandbox did not start: awl cannot tell which of its files are read-only (/proc, or a file that changes all the time)";
}

/// A process that ends the sandbox (pidfd) when a mount that guards something is lost (lost), or a hidden path, or a folder on the way to it,
/// is made, removed, renamed or replaced: a mount stays on the file it was put on, so a command
/// still running (a background loop) would read what an editor saves there by renaming. ready()
/// starts the next sandbox, with the mask on the new file, before the next command. It watches the
/// folder that holds each hidden path (or the nearest one there) for the next name on the way.
/// What a command reads or writes in the milliseconds between the change and the kill is not covered.
var watch_pid: linux.pid_t = 0;
/// The watcher ended the sandbox (it exits 3 for a hidden path, 4 for a lost mount, 5 for a terminal's new socket, 6 for a guarded path that came back): said in the tool results until
/// the next one starts.
var watch_fired: u8 = 0;
var watch_noted = false;
fn watchHidden(sum: u64) bool {
    watch_fired = 0;
    watch_noted = false;
    if (hide_n == 0 and table < 0) return true;
    if (pidfd < 0) return false;
    const parent = linux.getpid();
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return false;
    if (rc != 0) {
        watch_pid = @intCast(rc);
        return true;
    }
    _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
    if (linux.getppid() != parent) linux.exit_group(0);
    _ = linux.setsid(); // out of the terminal's foreground group: Ctrl-C is awl's
    const own = table;
    const pfd = linux.fcntl(pidfd, linux.F.DUPFD, 5);
    const tfd = if (own >= 0) reopened(own) else 0;
    if (linux.errno(pfd) != .SUCCESS or linux.errno(tfd) != .SUCCESS) {
        _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
        linux.exit_group(4);
    }
    _ = linux.dup2(@intCast(pfd), 3);
    table = if (own >= 0) @intCast(linux.dup2(@intCast(tfd), 4)) else -1;
    // none of awl's files: the session's lock would keep a resume refused
    if (linux.errno(linux.close_range(5, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) for (5..1024) |fd| sys.close(@intCast(fd));
    const ino_rc = linux.inotify_init1(0);
    const blind = linux.errno(ino_rc) != .SUCCESS; // the user's other programs have every instance: looked at in turns
    if (blind and hide_n > 0) watchKill(3);
    if (blind) sayBlind("fs.inotify.max_user_instances");
    const ino: i32 = if (blind) -1 else @intCast(ino_rc);
    const IN = linux.IN;
    var wds: [hide_max]i32 = @splat(-1);
    var dirs: [hide_max]usize = @splat(0); // hide[i][0..dirs[i]] is the folder watched for hide[i]
    for (hide[0..hide_n], 0..) |h, i| {
        var d = std.fs.path.dirname(h) orelse "/";
        while (kindOf(d) != linux.S.IFDIR) d = std.fs.path.dirname(d) orelse "/";
        var zb: [4200]u8 = undefined;
        const w = linux.inotify_add_watch(ino, sys.z(&zb, d), IN.CREATE | IN.DELETE | IN.MOVED_FROM | IN.MOVED_TO | IN.DELETE_SELF | IN.MOVE_SELF | IN.DONT_FOLLOW | IN.ONLYDIR);
        if (linux.errno(w) != .SUCCESS) watchKill(3); // unwatched: closed, not open
        wds[i] = @intCast(w);
        dirs[i] = d.len;
    }
    // a guarded file renamed away, or a folder on the way to it, keeps its mount, and the kernel's table says so to
    // who reads it, but wakes nobody; nor does a part of the way to awl's own settings
    if (table >= 0) {
        var it = std.mem.splitScalar(u8, guards.items(), 0);
        while (it.next()) |g| watchWay(ino, g);
        for (locks[0..n_locks]) |l| watchWay(ino, l);
    }
    if (hideSum() != sum or hideProblem() != null) watchKill(3); // changed while the sandbox started
    lookAll(ino);
    var last: u64 = 0; // the last look began and ended
    var seen: u64 = 0;
    var b: [32768]u8 align(@alignOf(linux.inotify_event)) = undefined;
    while (true) {
        var pf = [2]linux.pollfd{ .{ .fd = ino, .events = linux.POLL.IN, .revents = 0 }, .{ .fd = table, .events = linux.POLL.PRI, .revents = 0 } };
        // The first event is looked at at once, those that follow after a pause of 10 times what the look took,
        // 2 to 5 ms: a command that renames files all the time would else keep a core busy here.
        const ms = std.time.ns_per_ms;
        const now = sys.nowNs();
        const due = seen + std.math.clamp(10 * (seen - last), 2 * ms, 5 * ms);
        if (now < due) {
            const ts: linux.timespec = .{ .sec = 0, .nsec = @intCast(due - now) };
            sys.nap(&ts);
        }
        _ = sys.poll(&pf, 2, if (blind or no_watch or term_blind) 50 else -1);
        // read before the look: what happens after it wakes the next one
        const got = if (pf[0].revents == 0) 0 else sys.read(ino, &b) catch watchKill(3);
        if (got == 0 and pf[0].revents != 0) watchKill(3);
        var off: usize = 0;
        while (off + @sizeOf(linux.inotify_event) <= got) {
            const ev: *const linux.inotify_event = @ptrCast(@alignCast(&b[off]));
            off += @sizeOf(linux.inotify_event) + ev.len;
            // a watched folder itself moved or gone, or events lost
            if (hide_n > 0 and ev.mask & (IN.Q_OVERFLOW | IN.DELETE_SELF | IN.MOVE_SELF | IN.IGNORED) != 0 and (ev.wd < 0 or std.mem.indexOfScalar(i32, wds[0..hide_n], ev.wd) != null)) watchKill(3);
            const name = ev.getName() orelse continue;
            for (hide[0..hide_n], wds[0..hide_n], dirs[0..hide_n]) |h, w, dl| {
                if (w != ev.wd) continue;
                const rest = h[@min(dl + @intFromBool(dl > 1), h.len)..];
                const next = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
                if (std.mem.eql(u8, next, name)) watchKill(3);
            }
        }
        last = sys.nowNs();
        lookAll(ino);
        seen = sys.nowNs();
    }
}

fn reopened(fd: i32) usize {
    var b: [48]u8 = undefined;
    const with_a_position_of_its_own = sys.open(std.fmt.bufPrint(&b, "/proc/self/fd/{d}", .{fd}) catch unreachable, .{}, 0) catch return linux.fcntl(fd, linux.F.DUPFD, 5);
    defer sys.close(with_a_position_of_its_own);
    return linux.fcntl(with_a_position_of_its_own, linux.F.DUPFD, 5);
}

fn lookAll(ino: i32) void {
    const found = lookAtMounts(.table_changed);
    if (found != .sound) {
        const mounts_went_with_the_sandbox = hasEnded(3);
        if (mounts_went_with_the_sandbox) linux.exit_group(0);
        watchKill(if (found == .late_writable) 7 else if (termCovered(lostAt(), false)) 5 else 4);
    }
    if (cameBack(ino)) watchKill(6);
    if (terms(null, ino)) watchKill(5);
}

const When = enum { sandbox_starts, table_changed, command_starts };

fn lookAtMounts(when: When) enum { sound, guard_lost, late_writable } {
    if (table < 0) return .sound;
    var b: @import("buf.zig").Buf = .init(16 << 20);
    defer b.free();
    readTable(&b);
    if (lost(&b)) return .guard_lost;
    return if (lateMountsReadOnly(b.items(), when)) .sound else .late_writable;
}

var asked_writable: @import("buf.zig").Buf = .init(16 << 20);

fn keepAskedWritable(a: *const Args) void {
    asked_writable.len = 0;
    var ab: [4200]u8 = undefined;
    var lines = std.mem.splitScalar(u8, table_was.items(), '\n');
    while (lines.next()) |l| {
        const at = writableMount(l, &ab) orelse continue;
        if (under(at, "/dev") or commandsMayWrite(at) or asksFor(a, at)) asked_writable.print("{s}\n", .{l});
    }
}

fn asksFor(a: *const Args, at: []const u8) bool {
    for ([_]bool{ false, true }) |through_links| for (a.v[0..a.n], 0..) |x, i| {
        const how = std.mem.span(x.?);
        const to = i + (if (std.mem.eql(u8, how, "--bind")) @as(usize, 2) else if (std.mem.eql(u8, how, "--tmpfs") or std.mem.eql(u8, how, "--proc")) 1 else continue);
        if (to >= a.n) continue;
        const p = std.mem.span(a.v[to].?);
        var rb: [4096]u8 = undefined;
        if (std.mem.eql(u8, if (through_links) resolve(p, &rb) else p, at)) return true;
    };
    return false;
}

var late_sum: u64 = 0;
var late_out_of_reach = false;

fn lateMountsReadOnly(text: []const u8, when: When) bool {
    const sum = std.hash.Wyhash.hash(0, text);
    const seen = when != .sandbox_starts and late_sum == sum and !(late_out_of_reach and when == .command_starts);
    if (backend != .bwrap or seen) return true;
    late_sum = sum;
    late_out_of_reach = false;
    var ab: [4200]u8 = undefined;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (lateMount(l, &ab) != null) break;
    } else return true;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return false;
    if (pid_rc == 0) {
        _ = linux.setsid();
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
        enterToMount(@intCast(init_pid));
        lines.reset();
        var code: u8 = 0;
        while (lines.next()) |l| switch (if (lateMount(l, &ab)) |at| setReadOnly(at, l) else continue) {
            .done => {},
            .out_of_reach => code = 2,
            .too_old_for_it => if (when != .sandbox_starts) linux.exit_group(1),
            .failed => linux.exit_group(1),
        };
        linux.exit_group(code);
    }
    const child: linux.pid_t = @intCast(pid_rc);
    const pfd = linux.pidfd_open(child, 0);
    if (linux.errno(pfd) != .SUCCESS) return false;
    defer sys.close(@intCast(pfd));
    var pf = [1]linux.pollfd{.{ .fd = @intCast(pfd), .events = linux.POLL.IN, .revents = 0 }};
    if (sys.poll(&pf, 1, 2000) != 1) {
        _ = linux.kill(child, .KILL);
        return false;
    }
    var status: u32 = 0;
    _ = linux.wait4(child, &status, 0, null);
    late_out_of_reach = status == 2 << 8;
    return status == 0 or late_out_of_reach;
}

fn writableMount(l: []const u8, buf: *[4200]u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, l, ' ');
    for (0..4) |_| _ = it.next();
    const raw = it.next() orelse return null;
    if (!std.mem.startsWith(u8, it.next() orelse return null, "rw") or raw.len > buf.len) return null;
    @memcpy(buf[0..raw.len], raw);
    return unescape(buf[0..raw.len]);
}

fn lateMount(l: []const u8, buf: *[4200]u8) ?[]const u8 {
    const at = writableMount(l, buf) orelse return null;
    const place = commandsMayWrite(at);
    var asked = std.mem.splitScalar(u8, asked_writable.items(), '\n');
    while (asked.next()) |x| if (sameButForWhatItIsMountedOn(x, l) or (place and sameButForWhatItIsMountedOn(ofTheMount(x), ofTheMount(l)))) return null;
    return if (inGuarded(at) or guarding(at) or !place) at else null;
}

fn sameButForWhatItIsMountedOn(was: []const u8, now: []const u8) bool {
    var a = std.mem.splitScalar(u8, was, ' ');
    var b = std.mem.splitScalar(u8, now, ' ');
    if (!std.mem.eql(u8, a.first(), b.first())) return false;
    _ = a.next();
    _ = b.next();
    return std.mem.eql(u8, a.rest(), b.rest());
}

fn ofTheMount(l: []const u8) []const u8 {
    var n: usize = 0;
    for (0..6) |_| n = std.mem.indexOfScalarPos(u8, l, n + 1, ' ') orelse return l;
    return l[0..n];
}

fn inGuarded(at: []const u8) bool {
    var it = std.mem.splitScalar(u8, guards.items(), 0);
    while (it.next()) |g| if (under(at, g)) return true;
    return locked(at);
}

fn commandsMayWrite(at: []const u8) bool {
    if (ro_root and (under(at, root) or under(at, gitdir))) return false;
    for (mounts[0..n_mounts]) |m| if (m.rw and under(at, m.at)) return true;
    return rawWritable(at) or under(at, gitdir);
}

test "lateMount: a mount awl did not ask for is to be read-only outside the folders commands write, whatever its propagation or number" {
    enforce = true;
    defer enforce = false;
    defer testHome("", "", &.{});
    testHome("/home/u", "/home/u/p", &.{});
    gitdir = "/home/u/p/.git";
    defer gitdir = "";
    guards.print("/home/u/p/.agents\x00/home/u/p/.config/mise.toml\x00", .{});
    defer guards.len = 0;
    const S = struct {
        var a: Args = .{};
    };
    S.a = .{};
    S.a.addAll(&.{ "--tmpfs", "/run/user/7" });
    table_was.add("30 1 0:5 / / ro master:1 - ext4 /dev/a rw\n" ++
        "31 30 0:6 / /run/user/7 rw,nosuid - tmpfs tmpfs rw,uid=7\n" ++
        "32 30 0:5 /home/u/p /home/u/p rw,nosuid master:1 - ext4 /dev/a rw\n" ++
        "33 30 0:7 / /shut/in rw - tmpfs none rw\n" ++
        "34 30 0:8 / /mnt ro - tmpfs none rw\n");
    defer table_was.len = 0;
    keepAskedWritable(&S.a);
    defer asked_writable.len = 0;
    var b: [4200]u8 = undefined;
    for ([_][]const u8{
        "31 30 0:6 / /run/user/7 rw,nosuid - tmpfs tmpfs rw,uid=7",
        "31 40 0:6 / /run/user/7 rw,nosuid - tmpfs tmpfs rw,uid=7",
        "32 40 0:5 /home/u/p /home/u/p rw,nosuid master:1 - ext4 /dev/a rw",
        "32 30 0:5 /home/u/p /home/u/p rw,nosuid master:9 - ext4 /dev/a rw,commit=30",
        "34 30 0:8 / /mnt ro - tmpfs none rw",
        "40 30 0:9 / /mnt ro,relatime - tmpfs none rw",
        "40 32 0:9 / /home/u/p/in rw - tmpfs none rw",
        "40 30 0:9 / /tmp/x rw - tmpfs none rw",
        "",
    }) |l| try t.expect(lateMount(l, &b) == null);
    for ([_][2][]const u8{
        .{ "33 30 0:7 / /shut/in rw - tmpfs none rw", "/shut/in" },
        .{ "40 30 0:9 / /mnt rw - tmpfs none rw", "/mnt" },
        .{ "40 30 0:9 / /mnt rw master:3 - tmpfs none rw", "/mnt" },
        .{ "40 30 0:9 / /mnt rw - tmpfs none ro", "/mnt" },
        .{ "41 40 0:9 / /mnt/a\\040b rw - tmpfs none rw", "/mnt/a b" },
        .{ "34 30 0:8 / /mnt rw - tmpfs none rw", "/mnt" },
        .{ "31 30 0:6 / /run/user/7 rw,nosuid - tmpfs tmpfs rw,uid=8", "/run/user/7" },
        .{ "40 32 0:9 / /home/u/p/.agents/skills rw - tmpfs none rw", "/home/u/p/.agents/skills" },
        .{ "40 32 0:9 / /home/u/p/.config rw - tmpfs none rw", "/home/u/p/.config" },
    }) |c| try t.expectEqualStrings(c[1], lateMount(c[0], &b).?);
    ro_root = true;
    defer ro_root = false;
    for ([_][]const u8{ "/home/u/p/in", "/home/u/p/.git/x" }) |at| {
        var lb: [100]u8 = undefined;
        try t.expectEqualStrings(at, lateMount(try std.fmt.bufPrint(&lb, "40 32 0:9 / {s} rw - tmpfs none rw", .{at}), &b).?);
    }
}

fn setReadOnly(at: []const u8, line: []const u8) enum { done, out_of_reach, too_old_for_it, failed } {
    const MOUNT_ATTR_RDONLY = 1;
    const attr: extern struct { set: u64, clr: u64 = 0, propagation: u64 = 0, userns_fd: u64 = 0 } = .{ .set = MOUNT_ATTR_RDONLY };
    const covered = .done;
    var zb: [4200]u8 = undefined;
    const rc = linux.openat(linux.AT.FDCWD, sys.z(&zb, at), .{ .PATH = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .NOENT, .NOTDIR => return covered,
        .ACCES => return .out_of_reach,
        else => return .failed,
    }
    const fd: i32 = @intCast(rc);
    defer sys.close(fd);
    const nothing_its_server_is_asked_for: linux.STATX = .{};
    var st = std.mem.zeroes(linux.Statx);
    const AT_STATX_DONT_SYNC = 0x4000;
    _ = linux.statx(fd, "", linux.AT.EMPTY_PATH | AT_STATX_DONT_SYNC, nothing_its_server_is_asked_for, &st);
    if (st.mask.MNT_ID and st.mnt_id != std.fmt.parseInt(u64, std.mem.sliceTo(line, ' '), 10) catch 0) return covered;
    return switch (linux.errno(linux.syscall5(.mount_setattr, @intCast(fd), @intFromPtr(""), linux.AT.EMPTY_PATH, @intFromPtr(&attr), @sizeOf(@TypeOf(attr))))) {
        .SUCCESS => .done,
        .INVAL => covered,
        .NOSYS => .too_old_for_it,
        else => .failed,
    };
}

/// The kernel gives this user no more watches: the watcher looks every 50 ms instead. (A folder that is not
/// there needs none.)
var no_watch = false;
fn watchDir(ino: i32, d: [*:0]const u8, what: u32) void {
    if (ino < 0) return;
    switch (linux.errno(linux.inotify_add_watch(ino, d, what | linux.IN.MASK_ADD))) {
        .NOSPC, .NOMEM => {
            no_watch = true;
            sayBlind("fs.inotify.max_user_watches");
        },
        .SUCCESS => {},
        else => if (what & linux.IN.MOVE_SELF != 0) {
            term_blind = true; // (termWatch's: a folder gone meanwhile, or one that cannot be read)
        },
    }
}

fn sayBlind(why: []const u8) void {
    const s = shared orelse return;
    if (@atomicLoad(usize, &s.blind_n, .acquire) != 0) return;
    @memcpy(s.blind[0..why.len], why);
    @atomicStore(usize, &s.blind_n, why.len, .release);
}

/// The kernel setting that keeps the watcher from being woken; once per session.
pub fn blindBy() ?[]const u8 {
    const s = shared orelse return null;
    const n = @atomicLoad(usize, &s.blind_n, .acquire);
    if (n == 0 or blind_said) return null;
    blind_said = true;
    return s.blind[0..n];
}
var blind_said = false;

/// Wake when a part of the way to `p` is renamed, where commands' folders hold it.
fn watchWay(ino: i32, p: []const u8) void {
    for (1..p.len + 1) |e| {
        if (e < p.len and p[e] != '/') continue;
        const d = std.fs.path.dirname(p[0..e]) orelse "/";
        var zb: [4200]u8 = sys.unfilled(4200);
        if (rawWritable(d) or under(d, gitdir)) watchDir(ino, sys.z(&zb, d), linux.IN.MOVED_FROM);
    }
}

/// Is a guarded path there again that was gone when the sandbox started? The folder it would be in (or the
/// nearest one there) is watched for it. While a command runs it may be that command's own work (git checkout),
/// which is seen when it returns (sweepGuarded): no.
fn cameBack(ino: i32) bool {
    if (table < 0) return false;
    for (guarded, away) |g, x| {
        if (!x) continue;
        var pb: [4200]u8 = undefined;
        var zb: [4200]u8 = undefined;
        const p = guardedAt(&pb, g) orelse continue;
        var d = std.fs.path.dirname(p) orelse "/";
        while (d.len > 1 and kindOf(d) != linux.S.IFDIR) d = std.fs.path.dirname(d) orelse "/";
        watchDir(ino, sys.z(&zb, d), linux.IN.CREATE | linux.IN.MOVED_TO);
        if (made(g, p)) return if (shared) |s| !@atomicLoad(bool, &s.fg, .acquire) else true;
    }
    return false;
}

/// A foreground command of the model's runs, or none does.
pub fn foreground(yes: bool) void {
    if (shared) |s| @atomicStore(bool, &s.fg, yes, .release);
}

/// The watcher ended the sandbox while something of the model's could still be running in it, and the user
/// was not told: once.
pub fn watchUnsaid() bool {
    if (quiet) return false;
    if (watch_pid != 0) watchReap(1);
    return watch_fired == 4 and !watch_noted;
}

fn watchKill(code: u8) noreturn {
    _ = linux.pidfd_send_signal(3, .KILL, null, 0);
    linux.exit_group(code);
}

fn watchStop() void {
    if (watch_pid == 0) return;
    _ = linux.kill(watch_pid, .KILL);
    watchReap(0);
}

fn watchReap(flags: u32) void {
    var status: u32 = 0;
    const rc = linux.wait4(watch_pid, &status, flags, null);
    if (linux.errno(rc) != .SUCCESS or rc == 0) return;
    if (status & 0x7f == 0) watch_fired = @truncate(status >> 8);
    watch_pid = 0;
}

/// A command ended by a signal: whether the watcher ended the sandbox under it (a hidden path
/// changed: 3, a terminal's new socket: 5, a guarded file: 4, or 6 when it came back; 0: it did not). `note`: true once, for the user's note.
pub fn watchStopped(note: *bool) u8 {
    _ = watcherVerdict();
    note.* = watch_fired != 0 and !watch_noted;
    if (watch_fired != 0) watch_noted = true;
    return watch_fired;
}

fn watcherVerdict() u8 {
    var tries: usize = 0;
    while (watch_pid != 0 and tries < 20) : (tries += 1) { // it exits right after the kill
        watchReap(1); // WNOHANG
        if (watch_pid == 0) break;
        const ts: linux.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
        sys.nap(&ts);
    }
    return watch_fired;
}

test "watchStopped: keys that arrive while it waits for the watcher do not shorten the wait" {
    var before: linux.Sigaction = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.IO, &sys.no_op, &before)));
    defer _ = linux.sigaction(.IO, &before, null);
    const parent = linux.getpid();
    const pid = linux.fork();
    if (pid == 0) {
        const until = sys.nowNs() + 60 * std.time.ns_per_ms;
        while (sys.nowNs() < until) {
            _ = linux.kill(parent, .IO);
            sys.nap(&.{ .sec = 0, .nsec = 100 * std.time.ns_per_us });
        }
        linux.exit(3);
    }
    watch_pid = @intCast(try sys.check(pid));
    defer {
        watch_fired = 0;
        watch_noted = false;
    }
    var note = false;
    try std.testing.expectEqual(@as(u8, 3), watchStopped(&note));
    try std.testing.expect(note and watch_pid == 0);
}

/// bubblewrap mounts on what a link leads to. This puts each guarded link on itself, so that no command can replace
/// or remove it. The mounts belong to the user namespace bubblewrap made first, not to the one commands are in: a
/// child enters that one, `pid` being a process of the sandbox. A kernel that does not do it: see links.
fn pinLinks(pid: linux.pid_t) void {
    var pb: [4200]u8 = undefined;
    for (guarded) |g| {
        if (kindOf(guardedAt(&pb, g) orelse continue) == linux.S.IFLNK) break;
    } else return;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return;
    if (pid_rc == 0) {
        _ = linux.setsid();
        enterToMount(pid);
        const cwd: usize = @bitCast(@as(isize, linux.AT.FDCWD));
        for (guarded) |g| {
            const p = sys.z(&pb, guardedAt(pb[0 .. pb.len - 1], g) orelse continue);
            const rc = linux.syscall3(.open_tree, cwd, @intFromPtr(p.ptr), 1 | 0x80000 | linux.AT.SYMLINK_NOFOLLOW); // OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC
            if (linux.errno(rc) != .SUCCESS) continue;
            var lb: [8]u8 = undefined;
            if (linux.errno(linux.readlinkat(@intCast(rc), "", &lb, lb.len)) != .SUCCESS) continue; // no link: read-only already
            _ = linux.syscall5(.move_mount, rc, @intFromPtr(""), cwd, @intFromPtr(p.ptr), 4); // MOVE_MOUNT_F_EMPTY_PATH
        }
        linux.exit_group(0);
    }
    var status: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid_rc), &status, 0, null)) == .INTR) {}
}

fn enterToMount(pid: linux.pid_t) void {
    var pb: [64]u8 = undefined;
    const mnt = sys.open(std.fmt.bufPrint(&pb, "/proc/{d}/ns/mnt", .{pid}) catch unreachable, .{ .CLOEXEC = true }, 0) catch linux.exit_group(1);
    const user = linux.ioctl(mnt, 0xb701, 0); // NS_GET_USERNS
    if (linux.errno(user) != .SUCCESS or linux.errno(linux.setns(@intCast(user), linux.CLONE.NEWUSER)) != .SUCCESS or linux.errno(linux.setns(mnt, linux.CLONE.NEWNS)) != .SUCCESS) linux.exit_group(1);
}

fn pinTrees(pid: linux.pid_t) bool {
    if (pinned_after_start.len == 0) return true;
    if (pinned_after_start.full()) return false;
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return false;
    if (pid_rc == 0) {
        _ = linux.setsid();
        enterToMount(pid);
        var it = std.mem.splitScalar(u8, pinned_after_start.items(), 0);
        while (it.next()) |x| if (x.len > 0 and !pinOnItself(x[1..], x[0] == @intFromEnum(PinKind.readonly))) linux.exit_group(1);
        linux.exit_group(0);
    }
    var status: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid_rc), &status, 0, null)) == .INTR) {}
    return status == 0;
}

fn pinOnItself(p: []const u8, readonly: bool) bool {
    const OPEN_TREE_CLONE = 1;
    const OPEN_TREE_CLOEXEC = 0x80000;
    const AT_RECURSIVE_so_what_is_hidden_below_stays_hidden = 0x8000;
    const MOVE_MOUNT_F_EMPTY_PATH = 4;
    const Attr = extern struct { set: u64, clr: u64 = 0, propagation: u64 = 0, userns_fd: u64 = 0 };
    const MOUNT_ATTR_RDONLY = 1;
    var zb: [4800]u8 = undefined;
    const z = sys.z(&zb, p);
    const cwd: usize = @bitCast(@as(isize, linux.AT.FDCWD));
    const rc = linux.syscall3(.open_tree, cwd, @intFromPtr(z.ptr), OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC | linux.AT.SYMLINK_NOFOLLOW | AT_RECURSIVE_so_what_is_hidden_below_stays_hidden);
    if (linux.errno(rc) == .NOENT) return for (hide[0..hide_n]) |h| {
        if (under(p, h)) break true;
    } else false;
    if (linux.errno(rc) != .SUCCESS) return false;
    defer sys.close(@intCast(rc));
    if (readonly) {
        const attr: Attr = .{ .set = MOUNT_ATTR_RDONLY };
        if (linux.errno(linux.syscall5(.mount_setattr, rc, @intFromPtr(""), linux.AT.EMPTY_PATH, @intFromPtr(&attr), @sizeOf(Attr))) != .SUCCESS) return false;
    }
    return linux.errno(linux.syscall5(.move_mount, rc, @intFromPtr(""), cwd, @intFromPtr(z.ptr), MOVE_MOUNT_F_EMPTY_PATH)) == .SUCCESS;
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
    gen +%= 1;
    watchStop();
    if (pidfd >= 0) {
        // its first process is gone only when every other one is: nothing in it writes after this
        _ = linux.pidfd_send_signal(pidfd, .KILL, null, 0);
        var pf = [1]linux.pollfd{.{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 }};
        _ = sys.poll(&pf, 1, 2000);
        sys.close(pidfd);
    }
    pidfd = -1;
    if (table >= 0) sys.close(table);
    table = -1;
    if (holder_out >= 0) sys.close(holder_out);
    holder_out = -1;
    if (holder != 0) {
        _ = linux.kill(-holder, .KILL); // its session: an inner process that has not left it yet
        _ = linux.kill(holder, .KILL);
        var status: u32 = 0;
        _ = linux.wait4(holder, &status, 0, null);
    }
    holder = 0;
    if (holder_in >= 0) sys.close(holder_in);
    holder_in = -1;
    if (cname.n > 0) docker.remove(cname.s()); // what still runs in it goes now, not once the daemon sees its stdin closed
    cname.n = 0;
}

fn onWsl() ?[]const u8 {
    var ob: [128]u8 = undefined;
    const rel = std.mem.trim(u8, sys.readFile("/proc/sys/kernel/osrelease", &ob) catch "", " \n");
    if (!sys.exists("/run/WSL") and !sys.exists("/mnt/wslg") and !std.mem.endsWith(u8, rel, "-Microsoft")) return null;
    return "the sandbox did not start: awl does not support WSL, where a command could start Windows programs outside the sandbox. Use native Linux";
}

/// The kernel keyring is not namespaced: without this filter a command reads and adds keys in the
/// user's login session keyring, and `request_key` makes the kernel run /sbin/request-key as root
/// on the host, outside every namespace (with dns_resolver loaded: a DNS lookup from an offline
/// sandbox). add_key, request_key and keyctl fail with EPERM, as in Docker's default profile; the
/// 32-bit compat calls too, and x32 (the 0x40000000 bit masked off). io_uring fails the same way, as in
/// Docker's default profile: it is a second entry point to most of the kernel that the sandbox does
/// not need (programs that try it, libuv's, fall back to plain calls), and the source of a large share
/// of kernel privilege escalations. socket(AF_VSOCK) fails too: --unshare-net does not namespace
/// vsock, so with vsock_loopback (or a VM's transport) loaded an offline command reached host
/// listeners. i386 can also make a socket through socketcall, whose domain is in user memory the
/// filter cannot read: socketcall(SYS_SOCKET) fails, so a 32-bit program whose libc uses it (glibc
/// built for kernels before 4.3) makes no socket; the direct socket call works. Everything else is allowed.
/// The numbers come from std's tables (generated from the kernel's); the test checks them against
/// the kernel headers' literals, for aarch64 as well.
const SockFilter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const key_filter = keyFilter(@import("builtin").cpu.arch);
fn keyFilter(comptime cpu: std.Target.Cpu.Arch) []const SockFilter {
    const S = linux.syscalls;
    const x86 = switch (cpu) {
        .x86_64 => true,
        .aarch64 => false,
        else => @compileError("awl runs on x86_64 and aarch64"),
    };
    const N = if (x86) S.X64 else S.Arm64;
    const C = if (x86) S.X86 else S.Arm;
    // AUDIT_ARCH_*: the ELF machine | __AUDIT_ARCH_LE, | __AUDIT_ARCH_64BIT for the native one
    const native: u32 = 0xc0000000 | @as(u32, @intFromEnum(if (x86) std.elf.EM.X86_64 else std.elf.EM.AARCH64));
    const compat: u32 = 0x40000000 | @as(u32, @intFromEnum(if (x86) std.elf.EM.@"386" else std.elf.EM.ARM));
    const ld = 0x20; // BPF_LD|BPF_W|BPF_ABS: offset 0 is the call number, 4 the arch, 16 the low word of the first argument
    const jeq = 0x15; // BPF_JMP|BPF_JEQ|BPF_K: jt, jf count from the next instruction
    const ret = 0x06; // BPF_RET|BPF_K
    const bad = .{ "add_key", "request_key", "keyctl", "io_uring_setup", "io_uring_enter", "io_uring_register" };
    const sc = x86; // i386 has socketcall; ARM EABI does not
    const arg = 21 + if (sc) 3 else 0; // ld the domain; == AF_VSOCK
    const allow = arg + 2;
    const deny = arg + 3;
    var f: [deny + 1]SockFilter = undefined;
    const I = struct {
        fn i(code: u16, k: u32, jt: u8, jf: u8) SockFilter {
            return .{ .code = code, .jt = jt, .jf = jf, .k = k };
        }
    }.i;
    f[0] = I(ld, 4, 0, 0);
    f[1] = I(jeq, native, 0, 12 - 2);
    f[2] = I(ld, 0, 0, 0);
    f[3] = I(0x54, 0xbfffffff, 0, 0); // BPF_ALU|BPF_AND|BPF_K: x32 is x86_64's numbers | 0x40000000
    for (bad, 4..) |name, pc| f[pc] = I(jeq, @intFromEnum(@field(N, name)), deny - pc - 1, 0);
    f[10] = I(jeq, @intFromEnum(N.socket), arg - 11, 0);
    f[11] = I(ret, linux.SECCOMP.RET.ALLOW, 0, 0);
    f[12] = I(jeq, compat, 0, allow - 13);
    f[13] = I(ld, 0, 0, 0);
    for (bad, 14..) |name, pc| f[pc] = I(jeq, @intFromEnum(@field(C, name)), deny - pc - 1, 0);
    f[20] = I(jeq, @intFromEnum(C.socket), arg - 21, if (sc) 0 else allow - 21);
    if (sc) {
        f[21] = I(jeq, @intFromEnum(C.socketcall), 0, allow - 22);
        f[22] = I(ld, 16, 0, 0);
        f[23] = I(jeq, 1, deny - 24, allow - 24); // SYS_SOCKET
    }
    f[arg] = I(ld, 16, 0, 0);
    f[arg + 1] = I(jeq, linux.AF.VSOCK, deny - arg - 2, 0);
    f[allow] = I(ret, linux.SECCOMP.RET.ALLOW, 0, 0);
    f[deny] = I(ret, linux.SECCOMP.RET.ERRNO | @as(u32, @intFromEnum(linux.E.PERM)), 0, 0);
    const out = f;
    return &out;
}

pub fn withoutRandom(comptime f: fn () bool) !bool {
    const pid = try sys.check(linux.fork());
    if (pid == 0) {
        const code = [_]SockFilter{
            .{ .code = 0x20, .jt = 0, .jf = 0, .k = 0 },
            .{ .code = 0x15, .jt = 0, .jf = 1, .k = @intFromEnum(linux.SYS.getrandom) },
            .{ .code = 0x06, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ERRNO | @as(u32, @intFromEnum(linux.E.NOSYS)) },
            .{ .code = 0x06, .jt = 0, .jf = 0, .k = linux.SECCOMP.RET.ALLOW },
        };
        const prog = extern struct { len: u16, filter: [*]const SockFilter }{ .len = code.len, .filter = &code };
        _ = linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0);
        if (linux.errno(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &prog)) != .SUCCESS) linux.exit_group(2);
        linux.exit_group(if (f()) 0 else 1);
    }
    var status: u32 = 0;
    _ = try sys.check(linux.wait4(@intCast(pid), &status, 0, null));
    return status == 0;
}

/// Inside a Docker sandbox (awl sandbox-hold, sandbox-exec): what execIn sets for every command
/// of the bubblewrap sandbox: no_new_privs and the keyring/io_uring/vsock filter. False: it said why.
pub fn restrict() bool {
    if (linux.errno(linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) {
        sys.writeAll(2, "awl: could not set no_new_privs in the sandbox\n") catch {};
        return false;
    }
    const prog = extern struct { len: u16, filter: [*]const SockFilter }{ .len = key_filter.len, .filter = key_filter.ptr };
    if (linux.errno(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &prog)) != .SUCCESS) {
        sys.writeAll(2, "awl: could not shut the kernel keyring off in the sandbox (seccomp)\n") catch {};
        return false;
    }
    return true;
}

const LandlockRuleset = extern struct { access_fs: u64 = 0, access_net: u64 = 0, scoped: u64 = 0 };
const landlock_scope_abstract_unix_socket = 1;

const Scope = enum(u8) { taken, none_here, not_now };

fn scopeAfter(rc: usize) Scope {
    return switch (linux.errno(rc)) {
        .SUCCESS => .taken,
        .NOMEM, .MFILE, .NFILE, .AGAIN, .INTR => |e| {
            sys.last_errno = e;
            return .not_now;
        },
        else => .none_here,
    };
}

fn closeHostAbstractSockets() Scope {
    const only_scope: LandlockRuleset = .{ .scoped = landlock_scope_abstract_unix_socket };
    const ruleset = linux.syscall3(.landlock_create_ruleset, @intFromPtr(&only_scope), @sizeOf(LandlockRuleset), 0);
    if (scopeAfter(ruleset) != .taken) return scopeAfter(ruleset);
    defer sys.close(@intCast(ruleset));
    const no_new = linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0);
    if (scopeAfter(no_new) != .taken) return scopeAfter(no_new);
    return scopeAfter(linux.syscall2(.landlock_restrict_self, ruleset, 0));
}

const Forker = struct {
    const stack_len = 8 << 20;
    const Request = extern struct { run: *const fn (*const anyopaque) callconv(.c) noreturn, child: *const anyopaque };
    var owner: linux.pid_t = 0;
    var channel: i32 = -1;
    var stack: usize = 0;
    var tid: i32 = 0;
    var made_this_process = false;

    fn failed(e: linux.E) usize {
        return @bitCast(-@as(isize, @intFromEnum(e)));
    }

    fn ready() Scope {
        if (owner != linux.getpid()) {
            owner = linux.getpid();
            channel = -1;
            tid = 0;
        }
        return if (channel >= 0) .taken else start();
    }

    fn start() Scope {
        var ends: [2]i32 = undefined;
        _ = sys.check(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &ends)) catch return .not_now;
        var scope = [1]u8{@intFromEnum(Scope.not_now)};
        if (thread(ends[1])) {
            if ((sys.read(ends[0], &scope) catch 0) != 1) scope[0] = @intFromEnum(Scope.not_now);
        } else sys.close(ends[1]);
        if (scope[0] == @intFromEnum(Scope.taken)) channel = ends[0] else sys.close(ends[0]);
        return @enumFromInt(scope[0]);
    }

    fn thread(end: i32) bool {
        const alive: *const volatile i32 = &tid;
        while (true) {
            const last = alive.*;
            if (last == 0) break;
            _ = linux.futex_4arg(&tid, .{ .cmd = .WAIT, .private = false }, @bitCast(last), null);
        }
        if (stack == 0) {
            stack = sys.check(linux.mmap(null, stack_len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0)) catch return false;
        }
        const all = linux.sigfillset();
        var before: linux.sigset_t = undefined;
        _ = linux.sigprocmask(linux.SIG.SETMASK, &all, &before);
        defer _ = linux.sigprocmask(linux.SIG.SETMASK, &before, null);
        const C = linux.CLONE;
        _ = sys.check(linux.clone(&serve, stack + stack_len, C.VM | C.FS | C.FILES | C.SIGHAND | C.THREAD | C.SYSVSEM | C.PARENT_SETTID | C.CHILD_CLEARTID, @intCast(end), &tid, 0, &tid)) catch return false;
        return true;
    }

    fn serve(end: usize) callconv(.c) u8 {
        const fd: i32 = @intCast(end);
        defer {
            _ = linux.shutdown(fd, linux.SHUT.RDWR);
            sys.close(fd);
        }
        const scope = closeHostAbstractSockets();
        sys.writeAll(fd, &.{@intFromEnum(scope)}) catch return 1;
        if (scope != .taken) return 1;
        while (true) {
            var r: Request = undefined;
            if ((sys.read(fd, std.mem.asBytes(&r)) catch return 1) != @sizeOf(Request)) return 1;
            var gate: [2]i32 = undefined;
            const piped = linux.pipe2(&gate, .{ .CLOEXEC = true });
            const pid_rc = if (linux.errno(piped) == .SUCCESS) linux.fork() else piped;
            if (pid_rc == 0) {
                made_this_process = true;
                sys.close(gate[1]);
                var go: [1]u8 = undefined;
                if ((sys.read(gate[0], &go) catch 0) != go.len) linux.exit_group(1);
                sys.close(gate[0]);
                r.run(r.child);
            }
            defer if (linux.errno(piped) == .SUCCESS) for (gate) |end_of_gate| sys.close(end_of_gate);
            const forked = linux.errno(pid_rc) == .SUCCESS;
            deliver(fd, pid_rc) catch {
                if (forked) endLost(@intCast(pid_rc));
                return 1;
            };
            if (forked) sys.writeAll(gate[1], "g") catch {
                _ = linux.kill(@intCast(pid_rc), .KILL);
            };
        }
    }

    fn deliver(fd: i32, pid_rc: usize) !void {
        var heard: [1]u8 = undefined;
        try sys.writeAll(fd, std.mem.asBytes(&pid_rc));
        if (try sys.read(fd, &heard) != heard.len) return error.Closed;
    }

    fn endLost(pid: linux.pid_t) void {
        _ = linux.kill(pid, .KILL);
        var status: u32 = 0;
        _ = linux.wait4(pid, &status, 0, null);
    }

    fn fork(r: Request) usize {
        return ask(r) catch {
            const why = sys.last_errno;
            _ = linux.shutdown(channel, linux.SHUT.RDWR);
            sys.close(channel);
            channel = -1;
            if (net) stop();
            return failed(why);
        };
    }

    fn ask(r: Request) !usize {
        var pid_rc: usize = undefined;
        try sys.writeAll(channel, std.mem.asBytes(&r));
        if (try sys.read(channel, std.mem.asBytes(&pid_rc)) != @sizeOf(usize)) return error.Closed;
        try sys.writeAll(channel, &.{1});
        return pid_rc;
    }
};

var abstract_reachable: enum { no, unsaid, said } = .no;
pub fn abstractReachableUnsaid() bool {
    if (abstract_reachable != .unsaid) return false;
    abstract_reachable = .said;
    return true;
}

pub fn forkCommand(host_net: bool, child: anytype) usize {
    if (host_net and on and backend == .bwrap and !Forker.made_this_process and abstract_reachable == .no) {
        const Run = struct {
            fn run(p: *const anyopaque) callconv(.c) noreturn {
                @as(@TypeOf(child), @ptrCast(@alignCast(p))).run();
            }
        };
        sys.last_errno = .AGAIN;
        switch (Forker.ready()) {
            .taken => return Forker.fork(.{ .run = &Run.run, .child = child }),
            .not_now => return Forker.failed(sys.last_errno),
            .none_here => abstract_reachable = .unsaid,
        }
    }
    const pid_rc = linux.fork();
    if (pid_rc == 0) {
        Forker.made_this_process = true;
        child.run();
    }
    return pid_rc;
}

test "a process that a plain fork of forkCommand made starts no thread" {
    const Inner = struct {
        pub fn run(_: *const @This()) noreturn {
            linux.exit_group(0);
        }
    };
    const Outer = struct {
        pub fn run(_: *const @This()) noreturn {
            const pid = forkCommand(true, &Inner{});
            var st: u32 = 0;
            const ran = linux.errno(pid) == .SUCCESS and linux.errno(linux.wait4(@intCast(pid), &st, 0, null)) == .SUCCESS and st == 0;
            linux.exit_group(if (!ran) 2 else @intFromBool(Forker.owner == linux.getpid()));
        }
    };
    const saved = .{ on, backend };
    defer on, backend = saved;
    on, backend = .{ true, .bwrap };
    const pid = forkCommand(false, &Outer{});
    var st: u32 = 0;
    try std.testing.expect(linux.errno(linux.wait4(@intCast(pid), &st, 0, null)) == .SUCCESS);
    try std.testing.expectEqual(@as(u32, 0), st);
}

pub const seen_by_awl = "outside:";

fn sayPids(fd: i32, comptime text: []const u8, pids: anytype) void {
    var b: [32]u8 = undefined;
    sys.writeAll(fd, std.fmt.bufPrint(&b, text, pids) catch "") catch {};
}

pub fn sayLeader(fd: i32, pid: i32) void {
    sayPids(fd, seen_by_awl ++ "{d} ", .{pid});
}

fn leavesLead(cmd: [*:0]const u8) bool {
    const text = std.mem.span(cmd);
    return std.mem.indexOf(u8, text, "setsid") != null and std.mem.indexOf(u8, text, "-$$") == null;
}

pub fn leaderEnds(pid_fd: i32, cmd: [*:0]const u8) void {
    const leader = linux.getpid();
    const pid_rc = if (!leavesLead(cmd)) null else linux.syscall5(.clone, linux.CLONE.PARENT | @intFromEnum(linux.SIG.CHLD), 0, 0, 0, 0);
    if (pid_rc != 0) {
        const cloned = pid_rc != null and linux.errno(pid_rc.?) == .SUCCESS;
        sayPids(pid_fd, "{d},{d} ", .{ leader, if (cloned) @as(i32, @intCast(pid_rc.?)) else leader });
        if (cloned) linux.exit_group(0);
    }
    sys.close(pid_fd);
}

fn noProcess(e: linux.E) []const u8 {
    const start = "awl: the command did not run: the sandbox could not start a process for it (";
    const end = "). You can run it again\n";
    return switch (e) {
        .AGAIN => start ++ "AGAIN: a limit on the number of processes is reached" ++ end,
        .NOMEM => start ++ "NOMEM: the sandbox ended, or no memory is left" ++ end,
        else => start ++ "fork failed" ++ end,
    };
}

/// In a forked child: run argv inside the session sandbox (after ready()). Never returns.
pub fn execIn(argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8, cwd: [*:0]const u8, pid_fd: i32) noreturn {
    if (backend == .docker) docker.execClient(argv, env, cwd, pid_fd, cname.s(), own_holder);
    _ = linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0); // nothing in the sandbox may ptrace us while we hold its capabilities
    const e = linux.errno(linux.setns(pidfd, joinNs()));
    if (e != .SUCCESS) {
        var eb: [96]u8 = undefined;
        sys.writeAll(2, std.fmt.bufPrint(&eb, "awl: could not enter the sandbox ({s})\n", .{@tagName(e)}) catch "awl: could not enter the sandbox\n") catch {};
        linux.exit_group(126);
    }
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        sys.show(2, noProcess(linux.errno(pid_rc)));
        linux.exit_group(126);
    }
    if (pid_rc == 0) {
        if (pid_fd >= 0) {
            _ = linux.setsid();
            leaderEnds(pid_fd, argv[2].?);
        }
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
        // no setuid binary may hand the command privileges back: without this, nothing runs
        if (linux.errno(linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) {
            sys.writeAll(2, "awl: could not set no_new_privs in the sandbox\n") catch {};
            linux.exit_group(126);
        }
        const prog = extern struct { len: u16, filter: [*]const SockFilter }{ .len = key_filter.len, .filter = key_filter.ptr };
        if (linux.errno(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &prog)) != .SUCCESS) {
            sys.writeAll(2, "awl: could not shut the kernel keyring off in the sandbox (seccomp)\n") catch {};
            linux.exit_group(126);
        }
        if (linux.errno(linux.chdir(cwd)) != .SUCCESS) _ = linux.chdir(@ptrCast(root_z()));
        // exec as our own uid (not 0) drops the capabilities setns gave us; as uid 0 (a dev container,
        // CI) it would keep them all, so the bounding set goes first: nothing exec'd can hold a capability
        for (0..64) |c| _ = linux.prctl(@intFromEnum(linux.PR.CAPBSET_DROP), c, 0, 0, 0);
        _ = linux.execve(argv[0].?, argv, env);
        linux.exit_group(127);
    }
    if (pid_fd >= 0) sayLeader(pid_fd, @intCast(pid_rc));
    // The waiter never execs, so close-on-exec does not apply: it lives as long as the command, past awl if
    // awl is killed (execOnce), and must not hold awl's files: the session's lock would keep a resume refused.
    if (linux.errno(linux.close_range(0, std.math.maxInt(linux.fd_t), .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS)
        for (0..1024) |fd| sys.close(@intCast(fd)); // a kernel before 5.9
    var status: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(pid_rc), &status, 0, null)) == .INTR) {}
    if (pid_fd >= 0 and leavesLead(argv[2].?)) while (linux.errno(linux.wait4(-1, &status, 0, null)) == .INTR) {};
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
    holder_in = -1;
    cname.n = 0;
    watch_pid = 0;
    table = -1;
    net = with_net;
    ro_root = read_only;
    if (ready()) |why| {
        sys.writeAll(2, "awl: ") catch {};
        sys.writeAll(2, why) catch {};
        sys.writeAll(2, "\n") catch {};
        linux.exit_group(126);
    }
    own_holder = holder_in; // Docker: the container ends when this waiter does
    execIn(argv, env, cwd, -1); // bwrap's --die-with-parent ends the sandbox when we exit
}
var own_holder: i32 = -1;

/// /undo's git sandbox: like a plan-mode command's (no network, the project read-only) with
/// the shadow repository `repo` writable, started once and kept (each git call only joins it).
/// git walks the project outside awl's control (a folder swapped for a link meanwhile is
/// followed): in here it can read only what commands can. Null when it runs, else why not.
/// It lives no longer than the session sandbox it was started with (`gen`): a restart there (a
/// new view: a secret masked since, the network) starts it again.
var git_holder: linux.pid_t = 0;
var git_out: i32 = -1;
var git_in: i32 = -1;
var git_name: Name = .{};
var git_pidfd: i32 = -1;
var git_gen: u32 = 0;
var git_sum: u64 = 0; // hideSum() when it started
var gen: u32 = 0; // bumped by every start and stop of the session sandbox
pub fn gitReady(repo: []const u8) ?[]const u8 {
    if (git_holder != 0) {
        var st: u32 = 0;
        const rc = linux.wait4(git_holder, &st, 1, null); // WNOHANG
        if (git_gen == gen and linux.errno(rc) == .SUCCESS and rc == 0 and git_sum == hideSum()) return null;
        if (linux.errno(rc) == .SUCCESS and rc == @as(usize, @intCast(git_holder))) git_holder = 0; // reaped: its pid is not ours to kill
        gitStop();
    }
    // ready() starts the sandbox its globals describe: the session's are set aside meanwhile
    const saved = .{ holder, holder_out, pidfd, net, ro_root, gen, hide_sum, watch_pid, holder_in, cname, table, lock_sum };
    defer {
        holder, holder_out, pidfd, net, ro_root, gen, hide_sum, watch_pid, holder_in, cname, table, lock_sum = saved;
        extra_rw = "";
    }
    holder, holder_out, pidfd, net, ro_root, watch_pid, holder_in, cname, table = .{ 0, -1, -1, false, true, 0, -1, Name{}, -1 };
    extra_rw = repo;
    if (ready()) |why| return why;
    git_holder, git_out, git_pidfd, git_gen, git_sum, git_in, git_name = .{ holder, holder_out, pidfd, saved[5], hide_sum, holder_in, cname };
    return null;
}

fn gitStop() void {
    if (git_pidfd < 0) return;
    const saved = .{ holder, holder_out, pidfd, gen, watch_pid, holder_in, cname, table };
    holder, holder_out, pidfd, watch_pid, holder_in, cname, table = .{ git_holder, git_out, git_pidfd, 0, git_in, git_name, -1 };
    stop();
    holder, holder_out, pidfd, gen, watch_pid, holder_in, cname, table = saved;
    git_holder, git_out, git_pidfd, git_in, git_name = .{ 0, -1, -1, -1, Name{} };
}

/// In a forked child, after gitReady: run git in that sandbox (its namespaces, the network's
/// too, whatever the session's sandbox shares). Never returns.
pub fn execGit(argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8, cwd: [*:0]const u8) noreturn {
    pidfd = git_pidfd;
    cname = git_name;
    net = false;
    execIn(argv, env, cwd, -1);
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
    if (secretName(name)) return false;
    // mise's encoded record of what it set holds the values, tokens from [env] or _.file included
    if (std.mem.eql(u8, name, "__MISE_DIFF")) return false;
    for (env_exact) |e| if (std.mem.eql(u8, name, e)) return true;
    for (env_prefix) |p| if (std.mem.startsWith(u8, name, p)) return true;
    return false;
}

fn entryOk(entry: []const u8) bool {
    return envOk(entry[0 .. std.mem.indexOfScalar(u8, entry, '=') orelse return false]);
}

fn secretName(name: []const u8) bool {
    for (env_deny) |d| if (std.ascii.indexOfIgnoreCase(name, d) != null) return true;
    return false;
}

test "envp: every allowed variable goes along however many there are, and no other" {
    var src: [3000][*:0]const u8 = undefined;
    for (&src, 0..) |*e, i| e.* = if (i % 2 == 0) "LC_X=1" else "MY_TOKEN=x";
    src[src.len - 2] = "LC_LAST=1";
    var own: [1024]?[*:0]const u8 = undefined;
    const got = std.mem.span(envp(&src, &own));
    try std.testing.expectEqual(src.len / 2, got.len);
    for (got) |e| try std.testing.expect(std.mem.startsWith(u8, std.mem.span(e.?), "LC_"));
    try std.testing.expectEqualStrings("LC_LAST=1", std.mem.span(got[got.len - 1].?));
    const few = envp(src[0..1500], &own);
    try std.testing.expect(@intFromPtr(few) == @intFromPtr(&own));
}

/// The model's commands get only allowlisted variables (see envOk).
pub fn envp(src: []const [*:0]const u8, own: []?[*:0]const u8) [*:null]const ?[*:0]const u8 {
    var allowed: usize = 0;
    for (src) |e| allowed += @intFromBool(entryOk(std.mem.span(e)));
    const buf = sys.envInChild(own, allowed + 1);
    var n: usize = 0;
    for (src) |e| {
        if (!entryOk(std.mem.span(e))) continue;
        buf[n] = e;
        n += 1;
    }
    buf[n] = null;
    return @ptrCast(buf.ptr);
}

/// Small arena for NUL-terminated strings.
pub const ZStrings = struct {
    b: [1 << 19]u8 = undefined,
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
    return realPath(abs, out).text;
}

pub fn realPath(abs: []const u8, out: []u8) struct { text: []const u8, leads_there: bool } {
    var cut = abs.len;
    while (true) {
        const head = if (cut == 0) "/" else abs[0..cut];
        if (sys.open(head, .{ .PATH = true, .CLOEXEC = true }, 0)) |fd| {
            defer sys.close(fd);
            var lb: [64]u8 = undefined;
            const link = std.fmt.bufPrint(&lb, "/proc/self/fd/{d}", .{fd}) catch unreachable;
            var zb: [64]u8 = undefined;
            var jb: [8192]u8 = sys.unfilled(8192);
            const rc = linux.readlink(sys.z(&zb, link), &jb, jb.len);
            if (linux.errno(rc) != .SUCCESS) return .{ .text = "/nonexistent", .leads_there = false };
            var n: usize = rc;
            var pb: [4097]u8 = sys.unfilled(4097);
            const leads_there = n < pb.len and sameFile(fd, sys.z(&pb, jb[0..n]));
            const rest = abs[cut..];
            if (n == 1 and rest.len > 0) n = 0; // "/" + "/rest"
            if (n + rest.len > jb.len) return .{ .text = "/nonexistent", .leads_there = false };
            @memcpy(jb[n .. n + rest.len], rest);
            return .{ .text = normalize(jb[0 .. n + rest.len], "/", out), .leads_there = leads_there };
        } else |_| {}
        if (cut == 0) return .{ .text = normalize(abs, "/", out), .leads_there = true };
        if (cut == abs.len) { // the leaf is missing: is it a dangling symlink?
            var zb: [4096]u8 = sys.unfilled(4096);
            var tb: [8]u8 = undefined;
            if (linux.errno(linux.readlink(sys.z(&zb, abs), &tb, tb.len)) == .SUCCESS) return .{ .text = "/nonexistent", .leads_there = false };
        }
        cut = std.mem.lastIndexOfScalar(u8, abs[0..cut], '/') orelse 0;
    }
}

pub fn sameFile(fd: i32, path: [*:0]const u8) bool {
    var st: [2]linux.Statx = undefined;
    const at = linux.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .INO = true }, &st[0]);
    if (linux.errno(at) != .SUCCESS) return linux.errno(at) != .NOENT;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st[1])) != .SUCCESS) return true;
    return st[0].ino == st[1].ino and st[0].dev_major == st[1].dev_major and st[0].dev_minor == st[1].dev_minor;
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
    if (locked(p)) return false;
    for (host_caches) |c| { // (commands see their own, or these read-only)
        var cb: [4096]u8 = undefined;
        var ab: [4200]u8 = undefined;
        if (hostCache(c, &cb, &ab)) |h| if (under(p, h[0])) return false;
    }
    return !inSecrets(p) and !inSessions(p) and rawWritable(p);
}

fn rawWritable(p: []const u8) bool {
    if (under(p, root) or under(p, "/tmp")) return true;
    for (mounts[0..n_mounts]) |m| if (m.rw and under(p, m.real)) return true;
    return false;
}

/// Commands could write `p` or swap it for their own: it, or a folder it is in (along its path as
/// given or resolved), is one they can write, secrets and session files not excepted.
pub fn exposed(p: []const u8) bool {
    if (!enforce) return false;
    if (lock_why.len > 0) return true; // (a link on the way that is neither: lockSettings saw it)
    var rb: [4096]u8 = undefined;
    for ([_][]const u8{ p, resolve(p, &rb) }) |q| {
        var i: usize = 1;
        while (i <= q.len) : (i += 1) if (i == q.len or q[i] == '/') {
            var qb: [4096]u8 = undefined;
            if (rawWritable(resolve(q[0..i], &qb))) return true;
        };
    }
    return false;
}

var walked_empty = false;

fn emptied(d: []const u8) bool {
    return under(d, "/dev") or (ownRule(d) and (ownPath(d) or shown(d)));
}

pub noinline fn outOfReach(p: []const u8, at: *[4400]u8) ?[]const u8 {
    if (p.len == 0 or p[0] != '/' or lock_why.len > 0) return null;
    defer lock_why = "";
    const e = walkSettings(p, at, false) orelse return null;
    if (e.open or open(e.path) or walked_empty) return null;
    if (e.kind == linux.S.IFREG and ownedBy(linux.AT.FDCWD, e.path) and secondName(e.path)) return null;
    return if (e.kind == 0) "" else e.path;
}

fn anyInReach(folders: []const u8) bool {
    var at: [4400]u8 = undefined;
    var it = std.mem.splitAny(u8, folders, ":;");
    while (it.next()) |f| if (outOfReach(f, &at) == null) return true;
    return false;
}

pub fn accountHome(users: []const u8, uid: u32) []const u8 {
    var lines = std.mem.splitScalar(u8, users, '\n');
    while (lines.next()) |l| {
        var f = std.mem.splitScalar(u8, l, ':');
        for (0..2) |_| _ = f.next();
        if ((std.fmt.parseInt(u32, f.next() orelse "", 10) catch continue) != uid) continue;
        for (0..2) |_| _ = f.next();
        return f.next() orelse "";
    }
    return "";
}

noinline fn curlOpen(d: []const u8, files: []const []const u8) bool {
    var b: [4200]u8 = undefined;
    for (files) |f| if (anyInReach(std.fmt.bufPrint(&b, "{s}{s}", .{ d, f }) catch return true)) return true;
    return false;
}

pub noinline fn settingsOpen() bool {
    var b: [64 << 10]u8 = undefined;
    const users = sys.readFile("/etc/passwd", &b) catch "";
    const account = accountHome(users, linux.getuid());
    if (users.len == b.len) return true;
    for ([_][]const u8{ sys.getenv("HOME") orelse "", if (account.len > 0) account else "/" }) |h| if (curlOpen(h, &.{ "", "/.curlrc", "/.config/curlrc" })) return true;
    if (sys.getenv("XDG_CONFIG_HOME")) |x| if (x.len > 0 and curlOpen(x, &.{ "", "/curlrc", "/.curlrc" })) return true;
    return if (sys.getenv("LD_LIBRARY_PATH")) |x| x.len > 0 and anyInReach(x) else false;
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
        if (std.mem.eql(u8, g, "/HEAD")) continue;
        if (under(p, at) or under(p, resolve(at, &lb))) return true;
    }
    // a nested AGENTS.md (or GEMINI.md) is loaded by every session started in or below its folder
    return under(p, root) and (std.mem.endsWith(u8, p, "/AGENTS.md") or std.mem.endsWith(u8, p, "/GEMINI.md"));
}

/// read: hidden from the model? The home folder but for what is mounted back, secrets, other processes (/proc), the user's sockets (/run/user),
/// session files (except this run's view).
pub fn hidden(abs: []const u8) bool {
    if (!enforce and hide_n == 0) return false;
    var rb: [4096]u8 = undefined;
    const p = resolve(abs, &rb);
    return inHide(p) or (enforce and ruleHidden(p));
}

pub const Opened = struct { fd: i32, size: u64 };

pub fn openShown(path: []const u8) (sys.Error || error{ IsDir, NotRegular, Hidden })!Opened {
    // NONBLOCK: a named pipe with no writer would otherwise block the open forever (Ctrl-C is masked)
    const fd = try sys.open(path, .{ .CLOEXEC = true, .NONBLOCK = true }, 0);
    errdefer sys.close(fd);
    var st: linux.Statx = undefined;
    _ = try sys.check(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true, .TYPE = true }, &st));
    if (linux.S.ISDIR(st.mode)) return error.IsDir;
    if (!linux.S.ISREG(st.mode)) return error.NotRegular;
    // The rule is checked on the file the kernel opened: "link/../x" is not the lexical x.
    var rb: [4096]u8 = undefined;
    if (fdPath(fd, &rb)) |real| {
        if (hidden(real)) return error.Hidden;
    } else if (enforce) return error.Hidden;
    return .{ .fd = fd, .size = st.size };
}

pub const Whose = enum { users, projects };

pub fn openInstructions(path: []const u8, whose: Whose) !i32 {
    return switch (whose) {
        .users => sys.open(path, .{ .CLOEXEC = true }, 0),
        .projects => (try openShown(path)).fd,
    };
}

pub fn whoseSkill(path: []const u8) Whose {
    var b: [4200]u8 = undefined;
    const users = home.len > 0 and under(path, inHome(&b, "/.agents/skills") orelse "");
    return if (under(path, root) and !users) .projects else .users;
}

test "whoseSkill: the skills in the user's own folder are the user's also where that is in the project" {
    defer testHome("", "", &.{});
    for ([_][]const u8{ "/home/u/p", "/home/u/.agents", "/home/u" }) |project| {
        testHome("/home/u", project, &.{});
        try t.expectEqual(.users, whoseSkill("/home/u/.agents/skills/s/SKILL.md"));
    }
    testHome("/home/u", "/home/u/.agents", &.{});
    try t.expectEqual(.projects, whoseSkill("/home/u/.agents/.agents/skills/s/SKILL.md"));
    testHome("", "/", &.{});
    try t.expectEqual(.projects, whoseSkill("/.agents/skills/s/SKILL.md"));
}

/// hidden() but for AWL_SANDBOX_HIDE: `p` (resolved) is hidden from commands by the sandbox's own rules.
fn ruleHidden(p: []const u8) bool {
    return ownRule(p) or (closed and under(p, home) and !inSessions(p) and !shown(p));
}

fn ownRule(p: []const u8) bool {
    return under(p, "/proc") or under(p, "/run/user") or ownFile(p);
}

fn ownFile(p: []const u8) bool {
    var vb: [4096]u8 = undefined;
    if (inSessions(p) and (session.view_path.len == 0 or !std.mem.eql(u8, p, resolve(session.view_path, &vb)))) return true;
    if (under(p, wholeDir())) return true; // (backup and swap files of the config too)
    return secret(p);
}

/// `p` (resolved) is one of `secrets` or in one, and AWL_SANDBOX_HOME does not name it.
fn secret(p: []const u8) bool {
    for (mounts[0..n_mounts]) |m| if (m.named and under(p, m.real) and inSecrets(m.real)) return false;
    return inSecrets(p);
}

fn inSecrets(p: []const u8) bool {
    for (secrets_at) |s| if (under(p, s)) return true;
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

pub fn under(p: []const u8, dir: []const u8) bool {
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

test "realPath: the longest path the kernel takes stays whole, and one longer than every buffer leads nowhere" {
    var out: [8192]u8 = undefined;
    var long: [9000]u8 = @splat('a');
    var i: usize = 0;
    while (i < long.len) : (i += 200) long[i] = '/';
    for ([_]usize{ 199, 4094, 4095 }) |n| try t.expectEqualStrings(long[0..n], realPath(long[0..n], &out).text);
    const none = realPath(&long, &out);
    try t.expectEqualStrings("/nonexistent", none.text);
    try t.expect(!none.leads_there);
}

test "realPath: a removed folder's text leads nowhere, and a folder with that very name is one" {
    var gb: [64]u8 = undefined;
    const gone = try std.fmt.bufPrintZ(&gb, "/tmp/awl-gone-{d}", .{linux.getpid()});
    try t.expectEqual(@as(usize, 0), linux.mkdir(gone, 0o700));
    const fd = try sys.open(gone, .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    defer sys.close(fd);
    var pb: [64]u8 = undefined;
    var rb: [4096]u8 = undefined;
    const in_it = try std.fmt.bufPrint(&pb, "/proc/self/fd/{d}/new.txt", .{fd});
    try t.expect(realPath(in_it, &rb).leads_there);
    try t.expectEqual(@as(usize, 0), linux.rmdir(gone));
    const after = realPath(in_it, &rb);
    try t.expect(!after.leads_there and std.mem.endsWith(u8, after.text, " (deleted)/new.txt"));
    var nb: [80]u8 = undefined;
    const named_so = try std.fmt.bufPrintZ(&nb, "{s} (deleted)", .{gone});
    try t.expectEqual(@as(usize, 0), linux.mkdir(named_so, 0o700));
    defer _ = linux.rmdir(named_so);
    try t.expect(!realPath(in_it, &rb).leads_there);
    const real = realPath(named_so, &rb);
    try t.expect(real.leads_there);
    try t.expectEqualStrings(named_so, real.text);
}

test "sandbox: write rule and path normalization" {
    var nb: [256]u8 = undefined;
    try t.expectEqualStrings("/p/a/c", normalize("../a/./b/../c", "/p/x", &nb));
    try t.expectEqualStrings("/etc/passwd", normalize("/tmp/../etc/passwd", "/p", &nb));
    enforce = true;
    defer enforce = false;
    defer testHome("", "", &.{});
    testHome("/home/u", "/home/u/proj", &.{});
    try t.expect(writable("/home/u/proj/src/a.zig"));
    try t.expect(writable("/home/u/proj"));
    try t.expect(writable("/tmp/x"));
    try t.expect(writable("/home/u/.cache/x") and writable("/home/u/.cache/awl-sandbox/zig/x") and writable("/home/u/.cargo/registry/cache/x"));
    // caches the host runs code from: commands get their own or see them read-only, write none
    for ([_][]const u8{ "/home/u/.cache/zig/p/x/build.zig", "/home/u/.cache/pre-commit/x", "/home/u/.cargo/registry/src/i/c/build.rs", "/home/u/go/pkg/mod/x" }) |p| try t.expect(!writable(p));
    try t.expect(!writable("/home/u/proj2/a"));
    try t.expect(!writable("/home/u/.bashrc"));
    try t.expect(!writable("/etc/passwd"));
    try t.expect(guardedPath("/home/u/proj/.git/config"));
    try t.expect(guardedPath("/home/u/proj/AGENTS.md"));
    try t.expect(guardedPath("/home/u/proj/.agents/skills/x/SKILL.md"));
    try t.expect(!guardedPath("/home/u/proj/src/AGENTS.md.bak"));
    try t.expect(guardedPath("/home/u/proj/GEMINI.md"));
    try t.expect(guardedPath("/home/u/proj/src/GEMINI.md"));
    for ([_][]const u8{ "mise.toml", ".mise.toml", "mise.local.toml", ".mise/config.toml", ".config/mise/conf.d/a.toml", ".config/mise.toml", ".claude/settings.json", ".claude/settings.local.json", ".mcp.json", ".vscode/tasks.json", ".zed/settings.json", ".zed/tasks.json", ".envrc", ".cursor/mcp.json", ".cursor/hooks.json", ".gemini/settings.json", ".codex/config.toml", ".codex/hooks.json", ".devcontainer/devcontainer.json", ".devcontainer.json" }) |g| {
        var gb: [64]u8 = undefined;
        try t.expect(guardedPath(try std.fmt.bufPrint(&gb, "/home/u/proj/{s}", .{g})));
    }
    try t.expect(!guardedPath("/home/u/proj/mise.lock"));
    for ([_][]const u8{ ".vscode/settings.json", ".cursor/rules/a.mdc", ".claude/commands/a.md", ".envrc.example", ".gemini/other.json", ".devcontainer/Dockerfile" }) |g| {
        var gb: [64]u8 = undefined;
        try t.expect(!guardedPath(try std.fmt.bufPrint(&gb, "/home/u/proj/{s}", .{g})));
    }
    // a project's own SYSTEM.md is none of the user's prompt files, but where the project is awl's config folder
    try t.expect(!guardedPath("/home/u/proj/SYSTEM.md") and !guardedPath("/home/u/proj/APPEND_SYSTEM.md"));
    in_config[1] = true;
    try t.expect(guardedPath("/home/u/proj/SYSTEM.md") and guardedPath("/home/u/proj/APPEND_SYSTEM.md") and !guardedPath("/home/u/proj/notes.md"));
    in_config[1] = false;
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
    // a writable place that contains secrets or session files does not make them writable
    try t.expect(!writable("/home/u/.local/state/awl/sessions/20261030-120000-7.answer"));
    try t.expect(!writable("/home/u/.local/state/awl/sessions/view-42.txt"));
    // MCP: the config holds tokens; servers load from the session folder, so none may start while
    // a folder around it is one commands write
    try t.expect(!hidden("/srv/cfg/mcp.json"));
    defer for (secrets_at[secrets.len..]) |*s| {
        s.* = "";
    };
    hideSecret(.named_mcp, "/srv/cfg/mcp.json");
    hideSecret(.mcp, "/home/u/.config/awl/mcp.json");
    hideSecret(.settings, "/srv/x/awl/settings");
    try t.expect(hidden("/srv/x/awl/settings") and !writable("/srv/x/awl/settings") and !hidden("/srv/x/awl/other"));
    try t.expect(hidden("/home/u/.config/awl/mcp.json"));
    try t.expect(hidden("/srv/cfg/mcp.json") and !writable("/srv/cfg/mcp.json") and !hidden("/srv/cfg/x"));
    try t.expect(!exposed(sessions));
    try t.expect(!exposed("/home/u/.config/awl/mcp.json"));
    testHome("/home/u", "/home/u/proj", &.{"AWL_SANDBOX_WRITE=/home/u/.local/state:/home/u/.config"});
    try t.expect(exposed(sessions));
    // a secret is not writable, but one in a folder commands write can be made or swapped
    try t.expect(!writable("/home/u/.config/awl/mcp.json") and exposed("/home/u/.config/awl/mcp.json"));
    testHome("/home/u", "/home/u", &.{});
    try t.expect(exposed(sessions));
    try t.expect(writable("/home/u/notes.txt"));
    try t.expect(!hidden("/home/u/notes.txt"));
    try t.expect(hidden("/home/u/.netrc"));
    try t.expect(!writable("/home/u/.ssh/authorized_keys"));
    try t.expect(!writable("/home/u/.local/state/awl/sessions/x.answer"));
    var gb: [64]u8 = undefined;
    var lb: [4096]u8 = undefined;
    try t.expectEqualStrings("/home/u/.codex/config.toml", guardedMount("/.codex/config.toml", &gb, &lb).?);
    try t.expect(guardedMount("/.gemini/settings.json", &gb, &lb) == null);
    testHome("/home/u", "/home/u/.docker/foo", &.{});
    for ([_][]const u8{ "/AGENTS.md", "/.gemini/settings.json" }) |g| try t.expect(guardedMount(g, &gb, &lb) != null);
    testHome("/home/u", "/home/u/proj", &.{"AWL_SANDBOX_WRITE=/home/u"});
    try t.expect(writable("/home/u/notes.txt"));
    try t.expect(!writable("/home/u/.aws/credentials"));
    testHome("/", "/proj", &.{}); // root's home in some containers: "/.ssh", not "//.ssh"
    try t.expect(hidden("/.ssh/id_ed25519"));
    try t.expect(!writable("/.ssh/authorized_keys"));
}

/// The rules for a home, a project and an environment.
fn testHome(h: []const u8, project: []const u8, env: []const [*:0]const u8) void {
    home = h;
    root = project;
    sys.envp = env;
    findMounts();
    sys.envp = &.{};
}

test "sandbox: the home folder is an allowlist" {
    enforce = true;
    defer enforce = false;
    defer testHome("", "", &.{});
    testHome("/home/u", "/home/u/proj", &.{ "PATH=/usr/bin:/home/u:/home:/:/home/u/bin:/home/u/.tool/bin:/home/u/.vm/shims:/home/u/.docker/bin", "GOPATH=/home/u/g", "NODE_PATH=/home/u", "PYTHONPATH=/home/u/py1:/home/u/py2", "AWL_SANDBOX_HOME=/home/u/notes/:/home/u/.aws/config:/data" });
    for ([_][]const u8{ "/home/u/proj/x", "/home/u/.cache/x", "/home/u/.rustup/x", "/home/u/.cargo/registry/x", "/home/u/.tool/bin/x", "/home/u/.tool/lib/x", "/home/u/.vm/versions/x", "/home/u/bin/x", "/home/u/g/pkg/x", "/home/u/py2/x", "/home/u/notes/x", "/home/u/.aws/config", "/home/u2/x", "/data/x" }) |p| try t.expect(!hidden(p));
    for ([_][]const u8{ "/home/u", "/home/u/x", "/home/u/proj2/x", "/home/u/.tool/auth.json", "/home/u/.cargo/credentials.toml", "/home/u/.local/share/uv/credentials/x", "/home/u/.docker/bin/x", "/home/u/lib/x", "/home/u/g/src/x", "/home/u/.aws/credentials", "/home/u/notes2" }) |p| try t.expect(hidden(p));
    try t.expect(writable("/home/u/.cargo/registry/x"));
    for ([_][]const u8{ "/home/u/.tool/bin/x", "/home/u/.rustup/x", "/home/u/notes/x", "/home/u/g/pkg/x" }) |p| try t.expect(!writable(p));
    var b: [300]u8 = undefined;
    try t.expect(std.mem.endsWith(u8, whyHidden("/home/u/proj2/x", &b), "AWL_SANDBOX_HOME=/home/u/proj2/x"));
    try t.expect(std.mem.indexOf(u8, whyHidden("/home/u/.ssh/x", &b), "AWL_SANDBOX_HOME") == null);
    testHome("/tmp/h", "/data/proj", &.{}); // a scratch home, which commands write anyway
    try t.expect(!hidden("/tmp/h/x") and hidden("/tmp/h/.netrc"));
}

test "sandbox: AWL_SANDBOX=docker mounts what bubblewrap would: the project, the guarded files read-only, an empty read-only home with its caches" {
    // (not under /tmp: a home there is not hidden, commands write /tmp anyway)
    var cb: [3000]u8 = undefined;
    const cwd_rc = linux.getcwd(&cb, cb.len);
    if (linux.errno(cwd_rc) != .SUCCESS) return error.SkipZigTest;
    const cwd = std.mem.sliceTo(&cb, 0);
    var db0: [3100]u8 = undefined;
    const d = try std.fmt.bufPrint(&db0, "{s}/.awl-docker-test-{d}", .{ cwd, linux.getpid() });
    if (under(d, "/tmp") or d.len > 3000) return error.SkipZigTest;
    var db: [3200]u8 = undefined;
    var pb: [12][3200]u8 = undefined;
    // (with the caches hostCaches makes, so that all of it is removed after)
    const paths = [_][]const u8{ "", "/h", "/h/.cache", "/h/.cache/zig", "/h/.cache/pre-commit", "/h/.cache/awl-sandbox", "/h/.cache/awl-sandbox/zig", "/h/.ssh", "/h/p", "/h/p/.git", "/h/p/.git/hooks" };
    for (paths, 0..) |p, i| _ = linux.mkdir(sys.z(&pb[i], try std.fmt.bufPrint(&db, "{s}{s}", .{ d, p })), 0o700);
    const files = [_][]const u8{ "/h/.ssh/id", "/h/p/.git/config", "/h/p/AGENTS.md" };
    var fb: [3][3200]u8 = undefined;
    for (files, 0..) |f, i| sys.close(try sys.open(try std.fmt.bufPrint(&fb[i], "{s}{s}", .{ d, f }), .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600));
    defer {
        for (files, 0..) |_, i| _ = linux.unlink(sys.z(&db, fb[i][0 .. d.len + files[i].len]));
        var i: usize = paths.len;
        while (i > 0) : (i -= 1) _ = linux.rmdir(sys.z(&db, std.mem.sliceTo(&pb[i - 1], 0)));
    }
    var hb: [3200]u8 = undefined;
    var rb: [3200]u8 = undefined;
    const h = try std.fmt.bufPrint(&hb, "{s}/h", .{d});
    const r = try std.fmt.bufPrint(&rb, "{s}/h/p", .{d});
    enforce = true;
    defer enforce = false;
    defer testHome("", "", &.{});
    testHome(h, r, &.{});
    try t.expect(closed);
    var gb: [3200]u8 = undefined;
    gitdir = try std.fmt.bufPrint(&gb, "{s}/.git", .{r});
    defer gitdir = "";
    const S = struct {
        var a: Args = .{};
        var m: docker.Mounts = .{};
    };
    S.a = .{};
    options(&S.a, false);
    defer if (S.a.git_fd > 0) sys.close(S.a.git_fd);
    S.a.v[S.a.n] = null;
    docker.translate(S.a.v[0..S.a.n], &S.m, "");
    try t.expect(!S.a.overflow and !S.m.overflow);
    const proj = S.m.find(r).?;
    try t.expect(!proj.tmpfs and !proj.ro and std.mem.eql(u8, proj.src, r));
    var xb: [3300]u8 = undefined;
    for ([_][]const u8{ "/.git/config", "/AGENTS.md", "/.git/hooks" }) |g| {
        const m = S.m.find(try std.fmt.bufPrint(&xb, "{s}{s}", .{ r, g })) orelse return error.TestExpectedGuarded;
        try t.expect(m.ro and !m.tmpfs);
    }
    try t.expect(S.m.find(h).?.tmpfs and S.m.find(h).?.ro); // the home: empty and read-only
    try t.expect(!S.m.find(try std.fmt.bufPrint(&xb, "{s}/.cache", .{h})).?.tmpfs);
    try t.expect(S.m.find(try std.fmt.bufPrint(&xb, "{s}/.ssh", .{h})) == null); // nothing of it there to hide
    // the host's zig cache swapped for commands' own, which is a mount point too; pre-commit's read-only
    const zc = S.m.find(try std.fmt.bufPrint(&xb, "{s}/.cache/zig", .{h})).?;
    try t.expect(!zc.ro and std.mem.endsWith(u8, zc.src, "/.cache/awl-sandbox/zig"));
    try t.expect(S.m.find(try std.fmt.bufPrint(&xb, "{s}/.cache/awl-sandbox/zig", .{h})) != null);
    try t.expect(S.m.find(try std.fmt.bufPrint(&xb, "{s}/.cache/awl-sandbox", .{h})) != null);
    try t.expect(S.m.find(try std.fmt.bufPrint(&xb, "{s}/.cache/pre-commit", .{h})).?.ro);
    try t.expect(!S.m.find("/tmp").?.tmpfs);
    for (S.m.v[0..S.m.n]) |m| try t.expect(!under(m.dst, "/proc") and !under(m.dst, "/dev") and !std.mem.eql(u8, m.dst, "/"));
}

test "sandbox: a git setting is written so that git reads the same value" {
    var b: [200]u8 = undefined;
    try t.expectEqualStrings("[filter \"a.b\"]\n\tclean = \"x \\\"y\\\" \\\\ #z\"\n", gitSetting("filter.a.b.clean", "x \"y\" \\ #z", &b).?);
    try t.expectEqualStrings("[user]\n\tname = \"A\\nB\"\n", gitSetting("user.name", "A\nB", &b).?);
}

test "sandbox: the filter denies the key, io_uring and vsock calls of every ABI on both architectures, and nothing else" {
    // classic BPF, the five instructions keyFilter uses, run as the kernel would
    const run = struct {
        fn f(prog: []const SockFilter, arch: u32, nr: u32, a0: u32) u32 {
            var pc: usize = 0;
            var acc: u32 = 0;
            while (true) : (pc += 1) {
                const i = prog[pc];
                switch (i.code) {
                    0x20 => acc = switch (i.k) {
                        0 => nr,
                        4 => arch,
                        16 => a0,
                        else => unreachable,
                    },
                    0x54 => acc &= i.k,
                    0x15 => pc += if (acc == i.k) i.jt else i.jf,
                    0x06 => return i.k,
                    else => unreachable,
                }
            }
        }
    }.f;
    const deny: u32 = 0x00050001; // SECCOMP_RET_ERRNO | EPERM
    const allow: u32 = 0x7fff0000;
    const ring = [3]u32{ 425, 426, 427 };
    // Literals from the kernel: audit.h, and the syscall tables of x86_64, i386, arm64 (asm-generic) and arm.
    const Abi = struct { cpu: std.Target.Cpu.Arch, native: u32, compat: u32, keys: [3]u32, socket: u32, compat_keys: [3]u32, compat_socket: u32 };
    for ([_]Abi{
        .{ .cpu = .x86_64, .native = 0xc000003e, .compat = 0x40000003, .keys = .{ 248, 249, 250 }, .socket = 41, .compat_keys = .{ 286, 287, 288 }, .compat_socket = 359 },
        .{ .cpu = .aarch64, .native = 0xc00000b7, .compat = 0x40000028, .keys = .{ 217, 218, 219 }, .socket = 198, .compat_keys = .{ 309, 310, 311 }, .compat_socket = 281 },
    }) |x| {
        const p = switch (x.cpu) {
            .x86_64 => comptime keyFilter(.x86_64),
            else => comptime keyFilter(.aarch64),
        };
        const x86 = x.cpu == .x86_64;
        for (x.keys ++ ring) |nr| try t.expectEqual(deny, run(p, x.native, nr, 0));
        for (x.compat_keys ++ ring) |nr| try t.expectEqual(deny, run(p, x.compat, nr, 0));
        if (x86) for (x.keys ++ ring ++ [1]u32{41}) |nr| try t.expectEqual(deny, run(p, x.native, nr | 0x40000000, 40)); // x32
        try t.expectEqual(deny, run(p, x.native, x.socket, 40)); // AF_VSOCK
        try t.expectEqual(deny, run(p, x.compat, x.compat_socket, 40));
        for ([_]u32{ 1, 2, 10, 16 }) |af| { // unix, inet, inet6, netlink
            try t.expectEqual(allow, run(p, x.native, x.socket, af));
            try t.expectEqual(allow, run(p, x.compat, x.compat_socket, af));
        }
        if (x86) {
            try t.expectEqual(deny, run(p, x.compat, 102, 1)); // socketcall(SYS_SOCKET): the domain is out of reach
            try t.expectEqual(allow, run(p, x.compat, 102, 3)); // SYS_CONNECT
        }
        for ([_]u32{ 0, 1, 59, 221, 247, 251, 424, 428, 435 }) |nr| try t.expectEqual(allow, run(p, x.native, nr, 40));
        for ([_]u32{ 0, 11, 248, 249, 250, 424, 428 }) |nr| try t.expectEqual(allow, run(p, x.compat, nr, 40)); // native numbers mean other calls there
        try t.expectEqual(allow, run(p, x.native, x.compat_keys[0], 0)); // and compat numbers other calls natively
        try t.expectEqual(allow, run(p, 0xc00000f3, x.keys[0], 0)); // another arch (riscv64): not this filter's business
    }
}

test "sandbox: environment allowlist" {
    try t.expect(envOk("PATH"));
    try t.expect(envOk("LC_ALL"));
    try t.expect(envOk("MISE_SHELL"));
    try t.expect(!envOk("GITHUB_TOKEN"));
    try t.expect(!envOk("MISE_GITHUB_TOKEN"));
    try t.expect(!envOk("__MISE_DIFF"));
    try t.expect(envOk("__MISE_ORIG_PATH"));
    try t.expect(!envOk("OPENAI_API_KEY"));
    try t.expect(!envOk("DBUS_SESSION_BUS_ADDRESS"));
    try t.expect(!envOk("SSH_AUTH_SOCK"));
    try t.expect(!envOk("AWL_KEY"));
}

test "sandbox: settings of programs that commands could write" {
    enforce = true;
    defer enforce = false;
    defer testHome("", "", &.{});
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try std.fmt.allocPrint(a, "/var/tmp/awl-home-{d}", .{linux.getpid()});
    const sh = @import("undo.zig").shTest;
    sh(try std.fmt.allocPrintSentinel(a, "rm -rf {s}; mkdir -p {s} && cd {s} && mkdir -p .config/gh .config/other .cache/c proj/c proj/lib h1 h2/.config h3 x1 x2; ln -s proj/c linked; touch h3/.curlrc; ln -s ../proj/rc h1/.curlrc; ln -s ../../proj/rc h2/.config/curlrc; ln -s ../proj/rc x1/curlrc; ln -s ../proj/rc x2/.curlrc", .{ h, h, h }, 0));
    defer sh(std.fmt.allocPrintSentinel(a, "rm -rf {s}", .{h}, 0) catch unreachable);
    var pb: [64 << 10]u8 = undefined;
    const account = accountHome(try sys.readFile("/etc/passwd", &pb), linux.getuid());
    for ([_]struct { []const u8, []const u8, []const u8, bool }{
        .{ "@", "@/proj", "A=b", false },
        .{ "@", "@/proj", "XDG_CONFIG_HOME=/etc/xdg", false },
        .{ "@", "@", "A=b", true },
        .{ "", "/srv/proj", "A=b", true },
        .{ "/tmp/h", "/srv/proj", "A=b", true },
        .{ "@", account, "A=b", account.len > 0 },
        .{ "@", "@/proj", "AWL_SANDBOX_WRITE=/var", true },
        .{ "@", "@/proj", "AWL_SANDBOX_HOME=/var", false },
        .{ "@", "@/proj", "AWL_SANDBOX_HOME=@/.config", false },
        .{ "@/h1", "@/proj", "A=b", true },
        .{ "@/h1", "@/proj", "AWL_SANDBOX_HOME=/var", true },
        .{ "@/h2", "@/proj", "A=b", true },
        .{ "@/h3", "@/proj", "A=b", false },
        .{ "@", "@/proj", "XDG_CONFIG_HOME=@/x1", true },
        .{ "@", "@/proj", "XDG_CONFIG_HOME=@/x2", true },
        .{ "@", "@/proj", "AWL_SANDBOX_WRITE=@/.config", true },
        .{ "@", "@/.config", "A=b", true },
        .{ "@", "@/.config/gh", "A=b", false },
        .{ "@", "@/.config/other", "A=b", false },
        .{ "@", "@/proj", "XDG_CONFIG_HOME=@/proj/c", true },
        .{ "@", "@/proj", "XDG_CONFIG_HOME=@/.cache/c", true },
        .{ "@", "@/proj", "XDG_CONFIG_HOME=/tmp/c", true },
        .{ "@", "@/proj", "XDG_CONFIG_HOME=/run/user/7/c", sys.exists("/run/user") },
        .{ "@", "@/proj", "XDG_CONFIG_HOME=/dev/shm/c", true },
        .{ "@", "@/proj", "XDG_CONFIG_HOME=c", true },
        .{ "@", "@/proj", "LD_LIBRARY_PATH=/usr/lib:@/proj/lib", true },
        .{ "@", "@/proj", "LD_LIBRARY_PATH=/usr/lib;@/proj/lib", true },
        .{ "@", "@/proj", "XDG_CONFIG_HOME=@/linked", true },
        .{ "@", "@/proj", "LD_LIBRARY_PATH=/usr/lib:", true },
        .{ "@", "@/proj", "LD_LIBRARY_PATH=/usr/lib;/usr/lib64", false },
    }) |c| {
        const own = try std.mem.replaceOwned(u8, a, c[0], "@", h);
        const project = try std.mem.replaceOwned(u8, a, c[1], "@", h);
        const env = [_][*:0]const u8{ try std.fmt.allocPrintSentinel(a, "HOME={s}", .{own}, 0), try a.dupeZ(u8, try std.mem.replaceOwned(u8, a, c[2], "@", h)) };
        testHome(own, project, &env);
        sys.envp = &env;
        errdefer std.debug.print("home {s}, project {s}, {s}\n", .{ c[0], c[1], c[2] });
        try t.expectEqual(c[3], settingsOpen());
    }
}

test "accountHome: the home that the list of users names for this one" {
    const users = "root:x:0:0:root:/root:/bin/sh\n\nx\nu:x:100:7:a,b:/home/u:/bin/sh\nv:x:10:7::/home/v\nw:x:11";
    for ([_]struct { u32, []const u8 }{ .{ 0, "/root" }, .{ 100, "/home/u" }, .{ 10, "/home/v" }, .{ 11, "" }, .{ 7, "" } }) |c| try t.expectEqualStrings(c[1], accountHome(users, c[0]));
}

test "sandbox: a path in the kernel's table of mounts" {
    var b = "/a\\040b\\134/c\\011\\9".*;
    try t.expectEqualStrings("/a b\\/c\t\\9", unescape(&b));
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
    testHome("", "/nonexistent-root", &.{});
    var pb: [300]u8 = undefined;
    try t.expect(!writable(std.fmt.bufPrint(&pb, "{s}/out", .{dir}) catch unreachable));
    try t.expect(!writable(std.fmt.bufPrint(&pb, "{s}/dangling", .{dir}) catch unreachable));
    try t.expect(writable(std.fmt.bufPrint(&pb, "{s}/new/file", .{dir}) catch unreachable));
}

test "sandbox: a refused file is moved aside without random bytes, and never to a name made of none" {
    const f = struct {
        fn f() bool {
            var tmp = t.tmpDir(.{});
            defer tmp.cleanup();
            var b: [4096]u8 = undefined;
            const n = tmp.dir.realPath(t.io, &b) catch return false;
            var pb: [4200]u8 = undefined;
            const p = std.fmt.bufPrintZ(&pb, "{s}/g", .{b[0..n]}) catch return false;
            for (0..2) |k| {
                tmp.dir.writeFile(t.io, .{ .sub_path = "g", .data = "" }) catch return false;
                if (moveAside(p, .not_a_link) != (k == 0)) return false;
            }
            return sys.exists(p);
        }
    }.f;
    try t.expect(try withoutRandom(f));
}

test "sandbox: the walk to a settings file: what commands could change on it is found, or it is refused" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var b: [4096]u8 = undefined;
    const d = b[0..try tmp.dir.realPath(t.io, &b)];
    if (under(d, "/tmp")) return error.SkipZigTest; // all of it is commands' there
    for ([_][]const u8{ "p/in", "own/real" }) |x| try tmp.dir.createDirPath(t.io, x);
    for ([_][]const u8{ "own/real/f", "p/in/f", "own/two", "own/three" }) |x| try tmp.dir.writeFile(t.io, .{ .sub_path = x, .data = "" });
    try tmp.dir.hardLink("own/two", tmp.dir, "p/in/two", t.io, .{});
    try tmp.dir.hardLink("own/three", tmp.dir, "own/real/three", t.io, .{});
    for ([_][2][]const u8{ .{ "real", "own/l" }, .{ "../p/in", "own/into" }, .{ "../p/none", "own/dangling" }, .{ "../own/real", "p/out" }, .{ "loop", "own/loop" } }) |x| try tmp.dir.symLink(t.io, x[0], x[1], .{});
    var pb: [4200]u8 = undefined;
    enforce = true;
    defer {
        enforce = false;
        n_locks = 0;
        lock_why = "";
    }
    testHome("", try std.fmt.bufPrint(&pb, "{s}/p", .{d}), &.{});
    n_locks = 0;
    for ([_]struct { []const u8, ?bool, []const u8 }{ // path, open (null: refused), where it leads
        .{ "own/real/f", false, "own/real/f" },
        .{ "own/l/f", false, "own/real/f" },
        .{ "own/none/f", false, "own/none" },
        .{ "own/loop", false, "own/loop" },
        .{ "p/in/f", true, "p/in/f" },
        .{ "own/into/f", true, "p/in/f" },
        .{ "own/into/none", true, "p/in/none" },
        .{ "own/dangling/f", null, "" },
        .{ "p/out/f", null, "" },
        .{ "p/in/../../own/real/f", null, "" },
        .{ "p/in/f/x", null, "" },
    }) |c| {
        var fb: [4200]u8 = undefined;
        var wb: [4200]u8 = undefined;
        var at: [4400]u8 = undefined;
        const e = walkSettings(try std.fmt.bufPrint(&fb, "{s}/{s}", .{ d, c[0] }), &at, false) orelse {
            try t.expectEqual(c[1], null);
            continue;
        };
        try t.expectEqual(c[1], @as(?bool, e.open));
        try t.expectEqualStrings(try std.fmt.bufPrint(&wb, "{s}/{s}", .{ d, c[2] }), e.path);
    }
    var fb: [4200]u8 = undefined;
    try t.expect(secondName(try std.fmt.bufPrint(&fb, "{s}/own/two", .{d}))); // its other name is in the project
    const no_file_has_it = [2]u64{ 0, 0 };
    const tmp_too_deep_to_say_no = namedIn(linux.AT.FDCWD, "/tmp", no_file_has_it, "", 0);
    try t.expectEqual(tmp_too_deep_to_say_no, secondName(try std.fmt.bufPrint(&fb, "{s}/own/three", .{d}))); // in no place of commands'
}

test "sandbox: a folder removed while awl looks through it holds no second name of a file" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "gone");
    var gone = try tmp.dir.openDir(t.io, "gone", .{});
    defer gone.close(t.io);
    try tmp.dir.deleteDir(t.io, "gone");
    try t.expect(!namedIn(gone.handle, ".", .{ 1, 1 }, "", 1));
}

test "sandbox: a folder of nothing but sockets is one to hide whole" {
    var db: [256]u8 = undefined;
    const dir = std.fmt.bufPrint(&db, "/tmp/awl-sbx-socks-{d}", .{linux.getpid()}) catch unreachable;
    var zb: [300]u8 = undefined;
    _ = linux.mkdir(sys.z(&zb, dir), 0o700);
    var pb: [300]u8 = undefined;
    defer {
        for ([_][]const u8{ "a.sock", "b.sock", "file" }) |f| _ = linux.unlink(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, f }) catch unreachable));
        _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}/sub", .{dir}) catch unreachable));
        _ = linux.rmdir(sys.z(&zb, dir));
    }
    const only = struct {
        fn f(d: []const u8) bool {
            const fd = sys.open(d, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return false;
            defer sys.close(fd);
            return onlySockets(fd);
        }
    }.f;
    try t.expect(!only(dir)); // empty: nothing to hide
    for ([_][]const u8{ "a.sock", "b.sock" }) |f| {
        const fd: i32 = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
        defer sys.close(fd);
        var sa: linux.sockaddr.un = .{ .path = @splat(0) };
        const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ dir, f }) catch unreachable;
        @memcpy(sa.path[0..p.len], p);
        try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.un))));
    }
    try t.expect(only(dir));
    _ = linux.mkdir(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}/sub", .{dir}) catch unreachable), 0o700);
    try t.expect(!only(dir)); // a folder in it: shown, its sockets hidden one by one
    _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}/sub", .{dir}) catch unreachable));
    const f = sys.open(std.fmt.bufPrint(&pb, "{s}/file", .{dir}) catch unreachable, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600) catch unreachable;
    sys.close(f);
    try t.expect(!only(dir)); // a file in it: shown
}

test "sandbox: a socket the kernel lists outside /tmp and /run is hidden at any depth, unless AWL_SANDBOX_SOCKETS keeps it" {
    var cb: [200]u8 = undefined;
    if (linux.errno(linux.getcwd(&cb, cb.len)) != .SUCCESS) return error.SkipZigTest;
    var db: [300]u8 = undefined;
    const d = std.fmt.bufPrint(&db, "{s}/.awl-sock-{d}", .{ std.mem.sliceTo(&cb, 0), linux.getpid() }) catch unreachable;
    if (under(d, "/tmp") or under(d, "/run") or d.len > 80) return error.SkipZigTest; // (a socket path fits 107 bytes)
    var pb: [300]u8 = undefined;
    var zb: [300]u8 = undefined;
    const dirs = [_][]const u8{ "", "/a", "/a/b", "/a/b/c", "/a/b/c/d" };
    for (dirs) |s| _ = linux.mkdir(sys.z(&zb, std.fmt.bufPrint(&pb, "{s}{s}", .{ d, s }) catch unreachable), 0o700);
    const p = std.fmt.bufPrint(&pb, "{s}/a/b/c/d/s.sock", .{d}) catch unreachable;
    defer {
        _ = linux.unlink(sys.z(&zb, p));
        var i: usize = dirs.len;
        var rb: [300]u8 = undefined;
        while (i > 0) : (i -= 1) _ = linux.rmdir(sys.z(&zb, std.fmt.bufPrint(&rb, "{s}{s}", .{ d, dirs[i - 1] }) catch unreachable));
    }
    const fd: i32 = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    defer sys.close(fd);
    var sa: linux.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(sa.path[0..p.len], p);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.un))));
    enforce = true;
    defer enforce = false;
    defer testHome("", "", &.{});
    testHome("", "/nonexistent-root", &.{});
    const S = struct {
        var a: Args = .{};
    };
    var xb: [4096]u8 = undefined;
    const r = resolve(p, &xb); // (masked where it really is: the working folder may be reached through a link)
    S.a = .{};
    maskListed(&S.a);
    try t.expect(S.a.has(r));
    keep_sockets = p;
    defer keep_sockets = "";
    S.a = .{};
    maskListed(&S.a);
    try t.expect(!S.a.has(r));
    keep_sockets = "";
    // in the project it is the project's own, unless the project holds the home folder or it is a terminal's
    var hb: [4096]u8 = undefined;
    const rd = resolve(d, &hb);
    testHome("/nonexistent-home", rd, &.{});
    S.a = .{};
    maskListed(&S.a);
    try t.expect(!S.a.has(r));
    testHome(rd, rd, &.{});
    maskListed(&S.a);
    try t.expect(S.a.has(r));
    testHome("/nonexistent-home", rd, &.{});
    var eb: [400]u8 = undefined;
    sys.envp = &.{try std.fmt.bufPrintZ(&eb, "HERDR_SOCKET_PATH={s}", .{p})};
    defer sys.envp = &.{};
    defer term_ids_n = 0;
    S.a = .{};
    S.a.addAll(&.{ "bwrap", "--bind", S.a.zs.z(rd), S.a.zs.z(rd) });
    maskTerms(&S.a);
    S.a.v[S.a.n] = null;
    const D = struct {
        var m: docker.Mounts = .{};
    };
    docker.translate(S.a.v[0..S.a.n], &D.m, ""); // AWL_SANDBOX=docker gets the same mask
    try t.expectEqualStrings("/dev/null", D.m.find(r).?.src);
    try t.expect(!terms(null, -1));
    _ = linux.unlink(sys.z(&zb, p)); // the server started again
    const fd2: i32 = @intCast(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    defer sys.close(fd2);
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.bind(fd2, @ptrCast(&sa), @sizeOf(linux.sockaddr.un))));
    try t.expect(terms(null, -1));
}

test "sandbox: where the terminals' control sockets are" {
    var b: [4200]u8 = undefined;
    sys.envp = &.{ "TMUX=/tmp/a,b/s,12,0", "HERDR_SOCKET_PATH=/x/h.sock", "XDG_CONFIG_HOME=/c", "TMUX_TMPDIR=rel" };
    defer sys.envp = &.{};
    try t.expectEqualStrings("/c/herdr", termAt(0, &b).?);
    try t.expectEqual(null, termAt(2, &b)); // (tmux takes no relative one either)
    try t.expectEqualStrings("/x/h-client.sock", termAt(5, &b).?);
    try t.expectEqualStrings("/tmp/a,b/s", termAt(7, &b).?);
}

fn testRun(argv: [*:null]const ?[*:0]const u8, git_sb: bool) void {
    const pid = linux.fork();
    if (pid == 0) {
        const env = [_:null]?[*:0]const u8{"PATH=/usr/bin:/bin"};
        if (git_sb) execGit(argv, &env, "/");
        _ = linux.execve(argv[0].?, argv, &env);
        linux.exit_group(127);
    }
    var st: u32 = 0;
    _ = linux.wait4(@intCast(pid), &st, 0, null);
}

fn needsSandbox() !void {
    if (!on) return error.SkipZigTest;
    const why = probe() orelse return;
    std.debug.print("no sandbox starts here: {s}\n", .{why});
    try std.testing.expect(!std.mem.eql(u8, std.testing.environ.getPosix("CI") orelse "", "true"));
    return error.SkipZigTest;
}

test "sandbox: /undo's git has no network, whatever the session's sandbox shares; a session restart starts it again" {
    var db: [128]u8 = undefined;
    const d = try std.fmt.bufPrintZ(&db, "/tmp/awl-gitsb-{d}", .{linux.getpid()});
    var cb: [400]u8 = undefined;
    testRun(&.{ "/bin/sh", "-c", try std.fmt.bufPrintZ(&cb, "rm -rf {s}; mkdir -p {s}/proj {s}/shadow; readlink /proc/self/ns/net >{s}/host", .{ d, d, d, d }) }, false);
    defer testRun(&.{ "/bin/rm", "-rf", d }, false);
    defer gitStop();
    var pb: [160]u8 = undefined;
    setup(try std.fmt.bufPrint(&pb, "{s}/proj", .{d}));
    try needsSandbox();
    const saved_net = net;
    defer net = saved_net;
    net = true; // /network on, or AWL_SANDBOX_NET=on
    var sb: [160]u8 = undefined;
    const shadow_dir = try std.fmt.bufPrint(&sb, "{s}/shadow", .{d});
    const locks_were = lock_sum;
    defer lock_sum = locks_were;
    lock_sum = lockSum() +% 1;
    const a_file_was_replaced = lock_sum;
    if (gitReady(shadow_dir)) |why| {
        std.debug.print("gitReady: {s}\n", .{why});
        return error.TestUnexpectedResult;
    }
    try t.expect(net and pidfd == -1); // the session's own, untouched
    try t.expectEqual(a_file_was_replaced, lock_sum);
    testRun(&.{ "/bin/sh", "-c", try std.fmt.bufPrintZ(&cb, "readlink /proc/self/ns/net >{s}/git", .{shadow_dir}) }, true);
    var hb: [128]u8 = undefined;
    var gb: [128]u8 = undefined;
    var fb: [200]u8 = undefined;
    const host = try sys.readFile(try std.fmt.bufPrint(&fb, "{s}/host", .{d}), &hb);
    const in_git = try sys.readFile(try std.fmt.bufPrint(&fb, "{s}/git", .{shadow_dir}), &gb);
    try t.expect(in_git.len > 0 and !std.mem.eql(u8, host, in_git));
    // kept while the session's sandbox is the same; started again after it stops
    const first = git_holder;
    try t.expect(gitReady(shadow_dir) == null and git_holder == first);
    stop();
    try t.expect(gitReady(shadow_dir) == null and git_holder != first and git_holder != 0);
    // a git sandbox that died is reaped by gitReady and started again
    const second = git_holder;
    _ = linux.kill(second, .KILL);
    // until it is gone, but left for gitReady to reap; one that is still there after 10 s fails the test
    const ts = linux.timespec{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
    for (0..1000) |_| {
        var si = std.mem.zeroes(linux.siginfo_t);
        _ = linux.waitid(.PID, second, &si, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
        if (si.signo == .CHLD) break;
        sys.nap(&ts);
    } else return error.GitSandboxStillThere;
    try t.expect(gitReady(shadow_dir) == null and git_holder != second and git_holder != 0);
    testRun(&.{ "/bin/sh", "-c", try std.fmt.bufPrintZ(&cb, "echo again >{s}/git", .{shadow_dir}) }, true);
    try t.expectEqualStrings("again\n", try sys.readFile(try std.fmt.bufPrint(&fb, "{s}/git", .{shadow_dir}), &gb));
}

test "sandbox: AWL_SANDBOX_HIDE: relative to the project, nested entries once; ~, the project, a path outside it, one not there or too many stop awl" {
    const saved = .{ root, sessions };
    var wb: [4400]u8 = undefined;
    defer {
        root, sessions = saved;
        sys.envp = &.{};
        _ = findHidden(&wb);
    }
    var rb: [64]u8 = undefined;
    root = try std.fmt.bufPrint(&rb, "/tmp/awl-test-hide-{d}", .{linux.getpid()});
    sessions = "/nonexistent-awl/state/sessions";
    var pb: [128]u8 = undefined;
    var zb: [128]u8 = undefined;
    defer testRun(&.{ "/bin/rm", "-rf", sys.z(&zb, root) }, false);
    for ([_][]const u8{ "", "/a", "/a/b", "/a/b/inner", "/c", "/e", "/x", "/x/y" }) |d| _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, try std.fmt.bufPrint(&pb, "{s}{s}", .{ root, d })), 0o755);
    for (0..33) |i| sys.close(try sys.open(sys.z(&zb, try std.fmt.bufPrint(&pb, "{s}/f{d}", .{ root, i })), .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o644));
    var cb: [128]u8 = undefined;
    var env: [256]u8 = undefined;
    sys.envp = &.{try std.fmt.bufPrintZ(&env, "AWL_SANDBOX_HIDE=a/b:{s}/c::a/b/inner:d/../e:x/y:x", .{root})};
    try t.expect(findHidden(&wb) == null);
    try t.expectEqual(@as(usize, 4), hide_n);
    for ([_][]const u8{ "/a/b", "/c", "/e", "/x" }, hide[0..hide_n]) |want, got| try t.expectEqualStrings(try std.fmt.bufPrint(&cb, "{s}{s}", .{ root, want }), got);
    // the tools refuse them with or without the sandbox
    for ([_]bool{ false, true }) |e| {
        enforce = e;
        defer enforce = false;
        for ([_][]const u8{ "/a/b", "/a/b/k", "/x/y", "/d/../e" }) |p| try t.expect(hidden(try std.fmt.bufPrint(&cb, "{s}{s}", .{ root, p })));
        for ([_][]const u8{ "/a/bc", "/a", "/d" }) |p| {
            const q = try std.fmt.bufPrint(&cb, "{s}{s}", .{ root, p });
            try t.expect(!hidden(q) and !userHidden(q));
        }
        const cz = try std.fmt.bufPrint(&cb, "{s}/c/z", .{root});
        try t.expect(userHidden(cz));
        var b: [300]u8 = undefined;
        try t.expect(std.mem.indexOf(u8, whyHidden(cz, &b), "AWL_SANDBOX_HIDE") != null);
    }
    // never part of the list: awl does not start (and nothing stays hidden half-way)
    var many: [400]u8 = undefined;
    var w: std.Io.Writer = .fixed(&many);
    try w.writeAll("AWL_SANDBOX_HIDE=");
    for (0..33) |i| try w.print("f{d}:", .{i});
    try w.writeByte(0);
    const entries = [_][*:0]const u8{ "AWL_SANDBOX_HIDE=a:~/x", "AWL_SANDBOX_HIDE=a:/tmp", "AWL_SANDBOX_HIDE=..", "AWL_SANDBOX_HIDE=/nonexistent-awl/elsewhere/f", "AWL_SANDBOX_HIDE=a:missing", @ptrCast(w.buffered().ptr) };
    const want = [_][]const u8{ "~/x starts with ~", "/tmp holds the project", ".. holds the project", "/nonexistent-awl/elsewhere/f is outside the project", "missing is not there: create it first", "f32 does not fit" };
    for (entries, want) |en, x| {
        sys.envp = &.{en};
        const why = findHidden(&wb) orelse return error.TestExpectedRefusal;
        try t.expect(std.mem.indexOf(u8, why, x) != null and std.mem.endsWith(u8, why, "awl does not start with part of the list"));
        try t.expectEqual(@as(usize, 0), hide_n);
    }
}

fn testChildren(pid: linux.pid_t, out: []u8) ![]const u8 {
    var pb: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, "/proc/{d}/task/{d}/children", .{ pid, pid });
    if (sys.readFile(path, out)) |children| return children else |err| if (err != error.NotFound) return err;

    return childrenByParent(pid, out);
}

fn childrenByParent(pid: linux.pid_t, out: []u8) ![]const u8 {
    var pb: [64]u8 = undefined;
    const dir = try sys.open("/proc", .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    defer sys.close(dir);
    var b: [4096]u8 align(8) = undefined;
    var used: usize = 0;
    while (true) {
        const got = try sys.check(linux.getdents64(dir, &b, b.len));
        if (got == 0) return out[0..used];
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")])), 0);
            off += e.reclen;
            if (!std.ascii.isDigit(name[0])) continue;
            var stat: [4096]u8 = undefined;
            const s = sys.readFile(try std.fmt.bufPrint(&pb, "/proc/{s}/stat", .{name}), &stat) catch |err| switch (err) {
                error.NotFound => continue,
                else => return err,
            };
            const end = std.mem.lastIndexOfScalar(u8, s, ')') orelse return error.InvalidStat;
            var fields = std.mem.tokenizeScalar(u8, s[end + 1 ..], ' ');
            _ = fields.next();
            const parent = try std.fmt.parseInt(linux.pid_t, fields.next() orelse return error.InvalidStat, 10);
            if (parent == pid) used += (try std.fmt.bufPrint(out[used..], "{s} ", .{name})).len;
        }
    }
}

fn childCount() !usize {
    var b: [4096]u8 = undefined;
    const pid = linux.getpid();
    var it = std.mem.tokenizeScalar(u8, try testChildren(pid, &b), ' ');
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

fn fdCount() !usize {
    var n: usize = 0;
    for (0..1024) |fd| n += @intFromBool(linux.errno(linux.fcntl(@intCast(fd), linux.F.GETFD, 0)) == .SUCCESS);
    return n;
}

test "sandbox: a guarded file replaced while it starts: started again with one watcher, and stop leaves no process and no descriptor" {
    var wb: [200]u8 = undefined;
    if (linux.errno(linux.getcwd(&wb, wb.len)) != .SUCCESS) return error.SkipZigTest;
    var db: [240]u8 = undefined;
    const d = try std.fmt.bufPrintZ(&db, "{s}/.awl-settle-{d}", .{ std.mem.sliceTo(&wb, 0), linux.getpid() });
    var cb: [2000]u8 = undefined;
    testRun(&.{ "/bin/sh", "-c", try std.fmt.bufPrintZ(&cb, "rm -rf {s}; mkdir -p {s}/h {s}/p; echo a >{s}/p/AGENTS.md; echo b >{s}/p/new; printf '[user]\\n\\tname = u\\n' >{s}/h/.gitconfig", .{ d, d, d, d, d, d }) }, false);
    defer testRun(&.{ "/bin/rm", "-rf", d }, false);
    var eb: [2][300]u8 = undefined;
    sys.envp = &.{ (try std.fmt.bufPrintZ(&eb[0], "HOME={s}/h", .{d})).ptr, (try std.fmt.bufPrintZ(&eb[1], "XDG_STATE_HOME={s}/st", .{d})).ptr, "PATH=/usr/bin:/bin" };
    defer {
        sys.envp = &.{};
        testHome("", "", &.{});
        enforce = false;
        on = false;
    }
    var pb: [300]u8 = undefined;
    setup(try std.fmt.bufPrint(&pb, "{s}/p", .{d}));
    try needsSandbox();
    defer stop();
    if (ready()) |why| {
        std.debug.print("ready: {s}\n", .{why});
        return error.TestUnexpectedResult;
    }
    stop();
    const kids_before = try childCount();
    const fds_before = try fdCount();
    var fb: [2][300]u8 = undefined;
    const new = try std.fmt.bufPrintZ(&fb[0], "{s}/p/new", .{d});
    const file = try std.fmt.bufPrintZ(&fb[1], "{s}/p/AGENTS.md", .{d});
    for (0..20) |_| {
        sys.close(try sys.open(new, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600));
        const parent = linux.getpid();
        const helper = linux.fork();
        if (helper == 0) while (true) {
            _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
            var hb: [64]u8 = undefined;
            var kb: [4096]u8 = undefined;
            var it = std.mem.tokenizeScalar(u8, testChildren(parent, &kb) catch "", ' ');
            while (it.next()) |p| {
                var nb: [32]u8 = undefined;
                if (!std.mem.eql(u8, sys.readFile(std.fmt.bufPrint(&hb, "/proc/{s}/comm", .{p}) catch unreachable, &nb) catch "", "bwrap\n")) continue;
                const pid = std.fmt.parseInt(linux.pid_t, p, 10) catch unreachable;
                _ = linux.kill(pid, .STOP);
                _ = linux.rename(new, file);
                _ = linux.kill(pid, .CONT);
                linux.exit_group(0);
            }
        };
        const gen_was = gen;
        const why = ready();
        _ = linux.kill(@intCast(helper), .KILL);
        var st: u32 = 0;
        _ = linux.wait4(@intCast(helper), &st, 0, null);
        const twice = gen -% gen_was > 1;
        if (twice) {
            try t.expect(why == null);
            try t.expectEqual(kids_before + 2, try childCount());
            var child_buf: [4096]u8 = undefined;
            const by_parent = try childrenByParent(parent, &child_buf);
            try t.expectEqual(kids_before + 2, std.mem.count(u8, by_parent, " "));
        }
        stop();
        try t.expectEqual(kids_before, try childCount());
        try t.expectEqual(fds_before, try fdCount());
        if (twice) return;
    }
    return error.NeverReplacedInTime;
}

test "gitPointer: the path in a .git or commondir file, made absolute; nothing for a folder, a pipe or other text" {
    const shTest = @import("undo.zig").shTest;
    var nb: [64]u8 = undefined;
    const d = try std.fmt.bufPrint(&nb, "/tmp/awl-pointer-{d}", .{linux.getpid()});
    var cb: [600]u8 = undefined;
    shTest(try std.fmt.bufPrintZ(&cb, "rm -rf {s}; mkdir -p {s}/repo/.git/worktrees/w {s}/dir; cd {s}; echo 'gitdir: repo/.git/worktrees/w' >file; echo ../.. >repo/.git/worktrees/w/commondir; echo other >text; mkfifo pipe", .{ d, d, d, d }));
    defer shTest(std.fmt.bufPrintZ(&cb, "rm -rf {s}", .{d}) catch unreachable);
    var fb: [200]u8 = undefined;
    var ob: [4096]u8 = undefined;
    var wb: [200]u8 = undefined;
    const own = gitPointer(try std.fmt.bufPrint(&fb, "{s}/file", .{d}), "gitdir: ", d, &ob).?;
    try t.expectEqualStrings(try std.fmt.bufPrint(&wb, "{s}/repo/.git/worktrees/w", .{d}), own);
    var mb: [4096]u8 = undefined;
    try t.expectEqualStrings(try std.fmt.bufPrint(&wb, "{s}/repo/.git", .{d}), gitPointer(try std.fmt.bufPrint(&fb, "{s}/commondir", .{own}), "", own, &mb).?);
    for ([_][]const u8{ "dir", "text", "pipe", "none" }) |n|
        try t.expect(gitPointer(try std.fmt.bufPrint(&fb, "{s}/{s}", .{ d, n }), "gitdir: ", d, &mb) == null);
}

test "sandbox: the line about the network names network: true in every mode, and says when it is refused" {
    const was = .{ on, net, no_net, missing };
    defer on, net, no_net, missing = was;
    on, net, no_net, missing = .{ true, false, false, false };
    var b: [1024]u8 = undefined;
    try t.expect(std.mem.endsWith(u8, describe(&b), " network off, except for a bash call with network: true"));
    no_net = true;
    try t.expect(std.mem.endsWith(u8, describe(&b), " network off (AWL_NETWORK=off: a command with network: true is refused)"));
}

test "sandbox: a table of mounts larger than awl reads counts as unknown" {
    const saved = .{ table, table_sum };
    defer table, table_sum = saved;
    table = @intCast(linux.memfd_create("mounts", linux.MFD.CLOEXEC));
    defer sys.close(table);
    _ = linux.ftruncate(table, 17 << 20);
    table_sum = 1;
    const pid = linux.fork();
    if (pid == 0) {
        var b: @import("buf.zig").Buf = .init(16 << 20);
        readTable(&b);
        linux.exit_group(if (b.len == 0 and lookAtMounts(.command_starts) == .guard_lost) 0 else 1);
    }
    var st: u32 = 0;
    for (0..1000) |_| {
        if (linux.wait4(@intCast(pid), &st, linux.W.NOHANG, null) == pid) break;
        sys.nap(&.{ .sec = 0, .nsec = 10 * std.time.ns_per_ms });
    } else {
        _ = linux.kill(@intCast(pid), .KILL);
        _ = linux.wait4(@intCast(pid), &st, 0, null);
        return error.StillReading;
    }
    try t.expectEqual(@as(u32, 0), st);
}
