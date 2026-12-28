const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const http = @import("http.zig");
const auth = @import("auth.zig");
const sandbox = @import("sandbox.zig");
const session = @import("session.zig");
const ghlogin = @import("ghlogin.zig");
const pushcheck = @import("pushcheck.zig");
const Buf = @import("buf.zig").Buf;
const eql = std.mem.eql;
const Allocator = std.mem.Allocator;

const Gh = struct { create: bool, repo: []const u8 = "", dir: []const u8 };
const Uses = struct { git: ?Use = null, gh: ?Gh = null, other_gh: bool = false };
const Use = struct { push: bool, remote: []const u8 = "", dir: []const u8 };

pub const Words = struct {
    s: []const u8,
    i: usize = 0,
    pub const Word = struct { text: []const u8, ends: bool = false };

    pub fn next(w: *Words, a: Allocator) Allocator.Error!?Word {
        while (w.i < w.s.len and (w.s[w.i] == ' ' or w.s[w.i] == '\t')) w.i += 1;
        if (w.i == w.s.len) return null;
        if (std.mem.indexOfScalar(u8, ";&|()\n`", w.s[w.i]) != null) {
            w.i += 1;
            return .{ .text = "", .ends = true };
        }
        if (w.s[w.i] == '#') {
            w.i = std.mem.indexOfScalarPos(u8, w.s, w.i, '\n') orelse w.s.len;
            return .{ .text = "", .ends = true };
        }
        var out: std.ArrayList(u8) = .empty;
        var quote: u8 = 0;
        while (w.i < w.s.len) : (w.i += 1) {
            const c = w.s[w.i];
            if (quote == 0 and std.mem.indexOfScalar(u8, " \t;&|()\n`", c) != null) break;
            if (quote == 0 and (c == '"' or c == '\'')) {
                quote = c;
            } else if (quote != 0 and c == quote) {
                quote = 0;
            } else if (c == '\\' and quote != '\'' and w.i + 1 < w.s.len) {
                w.i += 1;
                if (w.s[w.i] != '\n') try out.append(a, w.s[w.i]);
            } else try out.append(a, c);
        }
        return .{ .text = out.items };
    }
};

fn oneOf(s: []const u8, list: []const []const u8) bool {
    for (list) |x| if (eql(u8, s, x)) return true;
    return false;
}

fn within(a: Allocator, dir: []const u8, sub: []const u8) Allocator.Error![]const u8 {
    if (dir.len == 0 or sub.len == 0 or sub[0] == '~' or sub[0] == '-' or std.mem.indexOfScalar(u8, sub, '$') != null) return "";
    var b: [4096]u8 = undefined;
    return a.dupe(u8, sandbox.absolute(sub, dir, &b));
}

fn usesOf(a: Allocator, cmd: []const u8, from: []const u8) Allocator.Error!Uses {
    var w = Words{ .s = cmd };
    var dir = from;
    var found: Uses = .{};
    var begins = true;
    while (try w.next(a)) |first| {
        if (first.ends) {
            begins = true;
            continue;
        }
        if (!begins) continue;
        if (oneOf(first.text, &.{ "time", "then", "do", "else", "if", "while", "!", "{", "env", "exec", "command", "nice", "timeout" })) continue;
        if (std.mem.indexOfScalar(u8, first.text, '=') != null or (first.text.len > 0 and std.ascii.isDigit(first.text[0]))) continue;
        begins = false;
        if (eql(u8, first.text, "cd")) {
            const to = try w.next(a) orelse break;
            dir = if (to.ends) "" else try within(a, dir, to.text);
            begins = to.ends;
            continue;
        }
        const program = std.fs.path.basename(first.text);
        if (eql(u8, program, "gh")) {
            const g = try ghUse(a, &w, dir, &begins) orelse {
                found.other_gh = true;
                continue;
            };
            if (found.gh == null or (g.create and !found.gh.?.create)) found.gh = g;
            continue;
        }
        if (!eql(u8, program, "git")) continue;
        const u = try gitUse(a, &w, dir, &begins) orelse continue;
        if (found.git == null or (u.push and !found.git.?.push)) found.git = u;
    }
    return found;
}

fn ghUse(a: Allocator, w: *Words, dir: []const u8, ended: *bool) Allocator.Error!?Gh {
    var names: [2][]const u8 = .{ "", "" };
    var n: usize = 0;
    var repo: []const u8 = "";
    while (try w.next(a)) |x| {
        if (x.ends) {
            ended.* = true;
            break;
        }
        if (eql(u8, x.text, "-R") or eql(u8, x.text, "--repo")) {
            repo = (try w.next(a) orelse break).text;
        } else if (std.mem.startsWith(u8, x.text, "--repo=")) {
            repo = x.text[7..];
        } else if (n < names.len and !std.mem.startsWith(u8, x.text, "-")) {
            names[n] = x.text;
            n += 1;
        }
    }
    if (!eql(u8, names[0], "pr")) return null;
    const create = oneOf(names[1], &.{ "create", "new" });
    return if (create or eql(u8, names[1], "view")) .{ .create = create, .repo = repo, .dir = dir } else null;
}

fn gitUse(a: Allocator, w: *Words, from: []const u8, ended: *bool) Allocator.Error!?Use {
    var dir = from;
    var sub: []const u8 = "";
    while (try w.next(a)) |x| {
        if (x.ends) {
            ended.* = true;
            return null;
        }
        if (oneOf(x.text, &.{ "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--config-env" })) {
            const v = try w.next(a) orelse return null;
            if (x.text[1] == 'C') dir = try within(a, dir, v.text) else if (eql(u8, x.text, "--git-dir")) dir = "";
        } else if (!std.mem.startsWith(u8, x.text, "-")) {
            sub = x.text;
            break;
        } else if (std.mem.startsWith(u8, x.text, "--git-dir=")) dir = "";
    }
    const push = eql(u8, sub, "push");
    if (!push and !oneOf(sub, &.{ "fetch", "pull", "ls-remote", "clone" })) return null;
    var u = Use{ .push = push, .dir = dir };
    while (try w.next(a)) |x| {
        if (x.ends) {
            ended.* = true;
            break;
        }
        if (oneOf(x.text, &.{ "-o", "--push-option", "--depth", "-j", "--jobs", "-b", "--branch", "--origin", "--upload-pack", "--receive-pack", "--exec", "--shallow-since", "--shallow-exclude", "--refmap", "-c", "--config", "-s", "--strategy", "-X", "--strategy-option" })) {
            _ = try w.next(a);
        } else if (u.remote.len == 0 and x.text.len > 0 and x.text[0] != '-' and x.text[0] != '>' and x.text[0] != '<' and !std.ascii.isDigit(x.text[0])) u.remote = x.text;
    }
    return u;
}

const Repo = struct { host: []const u8, path: []const u8, user: []const u8 = "", ssh: bool = false };
const Where = union(enum) { repo: Repo, not_https, alias, elsewhere };

fn plainName(s: []const u8, extra: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, extra, c) == null) return false;
    return s.len > 0;
}

fn whereIs(a: Allocator, url0: []const u8) Allocator.Error!Where {
    var url = url0;
    var ssh = false;
    if (std.ascii.startsWithIgnoreCase(url, "http://")) return .not_https;
    if (std.ascii.startsWithIgnoreCase(url, "https://")) url = url[8..] else if (std.ascii.startsWithIgnoreCase(url, "ssh://")) {
        url = url[6..];
        ssh = true;
    } else {
        const colon = std.mem.indexOfScalar(u8, url, ':') orelse return .elsewhere;
        const slash = std.mem.indexOfScalar(u8, url, '/') orelse url.len;
        if (slash < colon or std.mem.startsWith(u8, url[colon..], "::") or std.mem.startsWith(u8, url[colon..], "://")) return .elsewhere;
        url = try std.fmt.allocPrint(a, "{s}/{s}", .{ url[0..colon], std.mem.trimStart(u8, url[colon + 1 ..], "/") });
        ssh = true;
    }
    const slash = std.mem.indexOfScalar(u8, url, '/') orelse return .elsewhere;
    var host = url[0..slash];
    const path = std.mem.trimEnd(u8, url[slash..], "/");
    var user: []const u8 = "";
    if (std.mem.lastIndexOfScalar(u8, host, '@')) |at| {
        user = if (ssh) "" else host[0..at];
        host = host[at + 1 ..];
    }
    if (std.mem.indexOfScalar(u8, user, ':') != null) return .elsewhere;
    if (ssh) host = host[0 .. std.mem.indexOfScalar(u8, host, ':') orelse host.len];
    host = try std.ascii.allocLowerString(a, host);
    if (std.mem.endsWith(u8, host, ":443")) host = host[0 .. host.len - 4];
    if (eql(u8, host, "ssh.github.com")) host = "github.com";
    if (!plainName(host, ".-:") or path.len < 2 or path.len > 300 or !plainName(path, "/._-~+") or std.mem.indexOf(u8, path, "..") != null) return .elsewhere;
    if (user.len > 0 and !plainName(user, "._-")) return .elsewhere;
    if (ssh and std.mem.indexOfScalar(u8, host, '.') == null) return .alias;
    return .{ .repo = .{ .host = host, .path = path, .user = user, .ssh = ssh } };
}

const Config = struct {
    text: []const u8,
    fn get(c: Config, a: Allocator, section: []const u8, sub: []const u8, key: []const u8) Allocator.Error!?[]const u8 {
        const want = try std.mem.concat(a, u8, &.{ section, sub, key, "\n" });
        var it = std.mem.splitScalar(u8, c.text, 0);
        var last: ?[]const u8 = null;
        while (it.next()) |kv| if (std.mem.startsWith(u8, kv, want)) {
            if (std.mem.endsWith(u8, key, "url") and last != null) continue;
            last = kv[want.len..];
        };
        return last;
    }
    fn alike(c: Config, a: Allocator, raw: []const u8, other: []const u8) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var it = std.mem.splitScalar(u8, c.text, 0);
        while (it.next()) |kv| {
            const cut = std.mem.indexOfScalar(u8, kv, '\n') orelse continue;
            const url = kv[cut + 1 ..];
            if (!std.mem.endsWith(u8, kv[0..cut], "url") or eql(u8, url, raw) or eql(u8, url, other)) continue;
            if (!std.mem.startsWith(u8, url, raw) and (other.len == 0 or !std.mem.startsWith(u8, url, other))) continue;
            if (out.items.len < 5) try out.append(a, url);
        }
        return out.items;
    }
    fn onlyRemote(c: Config) ?[]const u8 {
        var it = std.mem.splitScalar(u8, c.text, 0);
        var one: ?[]const u8 = null;
        while (it.next()) |kv| {
            const key = kv[0 .. std.mem.indexOfScalar(u8, kv, '\n') orelse kv.len];
            if (!std.mem.startsWith(u8, key, "remote.") or !std.mem.endsWith(u8, key, ".url") or key.len < 12) continue;
            const name = key[7 .. key.len - 4];
            if (one != null and !eql(u8, one.?, name)) return null;
            one = name;
        }
        return one;
    }
    fn remote(c: Config, a: Allocator, branch: []const u8, push: bool) Allocator.Error![]const u8 {
        if (push) {
            if (try c.get(a, "branch.", branch, ".pushremote")) |r| return r;
            if (try c.get(a, "remote.", "", "pushdefault")) |r| return r;
        }
        if (try c.get(a, "branch.", branch, ".remote")) |r| return r;
        return c.onlyRemote() orelse "origin";
    }
};

fn quoted(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(a, u8, &.{ "'", try std.mem.replaceOwned(u8, a, s, "'", "'\\''"), "'" });
}

fn sh(a: Allocator, parts: []const []const u8) (Allocator.Error || error{Cancel})!?[]const u8 {
    const script = try std.mem.concat(a, u8, parts);
    if (script.len >= 4096) return null;
    const out = try a.alloc(u8, 16 << 10);
    var err: [200]u8 = undefined;
    var err_n: usize = 0;
    const n = auth.run(script, out, &err, &err_n) orelse return if (auth.stopped) error.Cancel else null;
    if (n == out.len) return null;
    return if (a.resize(out, @max(n, 1))) out[0..n] else try a.dupe(u8, out[0..n]);
}

const quiet_git = sys.git_quiet_sh ++ "unset GIT_TRACE GIT_DIR GIT_WORK_TREE GIT_CONFIG SSH_ASKPASS; export GIT_ASKPASS= GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never; ";

const Target = struct { repo: Repo, raw: []const u8, other: []const u8 = "", alike: []const []const u8 = &.{}, push: bool };

fn targetOf(a: Allocator, u: Use) (Allocator.Error || error{Cancel})!?Target {
    if (u.dir.len == 0) return refusal("awl could not tell which repository it is for: run git as `cd FOLDER && git ...`, with the folder written out");
    const git = try std.mem.concat(a, u8, &.{ quiet_git, "/usr/bin/git -C ", try quoted(a, u.dir), " " });
    var cfg = Config{ .text = try sh(a, &.{ git, "config --null --includes --get-regexp '^remote\\.'" }) orelse "" };
    var raw = u.remote;
    var other: []const u8 = "";
    var url: []const u8 = undefined;
    var name = u.remote;
    const looks_url = std.mem.indexOfScalar(u8, name, ':') != null;
    if (name.len > 0 and !looks_url and try cfg.get(a, "remote.", name, ".url") == null) name = "";
    if (looks_url) {
        url = try sh(a, &.{ git, "ls-remote --get-url -- ", try quoted(a, name) }) orelse return null;
    } else {
        if (name.len == 0) {
            const branch = std.mem.trim(u8, try sh(a, &.{ git, "symbolic-ref --short -q HEAD" }) orelse "", "\n");
            const pattern = try a.dupe(u8, branch);
            for (pattern) |*c| if (!std.ascii.isAlphanumeric(c.*)) {
                c.* = '.';
            };
            const own = if (branch.len == 0) "" else try sh(a, &.{ git, "config --null --includes --get-regexp '^branch\\.", pattern, "\\.'" }) orelse "";
            cfg.text = try std.mem.concat(a, u8, &.{ cfg.text, own });
            name = try cfg.remote(a, branch, u.push);
        }
        const plain = try cfg.get(a, "remote.", name, ".url") orelse return null;
        raw = plain;
        if (u.push) if (try cfg.get(a, "remote.", name, ".pushurl")) |p| {
            raw = p;
            other = plain;
        };
        url = try sh(a, &.{ git, "remote get-url ", if (u.push) "--push " else "", "-- ", try quoted(a, name) }) orelse return null;
    }
    url = std.mem.trimEnd(u8, url[0 .. std.mem.indexOfScalar(u8, url, '\n') orelse url.len], "\r");
    switch (try whereIs(a, url)) {
        .repo => |r| {
            if (other.len > 0) switch (try whereIs(a, other)) {
                .repo => |o| if (!eql(u8, o.host, r.host) or !eql(u8, o.path, r.path)) {
                    other = "";
                },
                else => other = "",
            };
            return .{ .repo = r, .raw = raw, .other = other, .alike = try cfg.alike(a, raw, other), .push = u.push };
        },
        .alias => return refusal("the remote's host is a name from ~/.ssh/config, which awl does not follow. Give the remote its real address: `git remote set-url NAME https://github.com/OWNER/REPO.git`"),
        .not_https => return refusal("the remote's address starts with http://, and a login is sent over https only. Give it its https:// address: `git remote set-url NAME https://HOST/OWNER/REPO.git`"),
        .elsewhere => return null,
    }
}

fn twoNames(r: Repo) ?[2][]const u8 {
    const p = repoPath(r)[1..];
    const slash = std.mem.indexOfScalar(u8, p, '/') orelse return null;
    if (slash == 0 or slash + 1 == p.len or std.mem.indexOfScalarPos(u8, p, slash + 1, '/') != null) return null;
    return .{ p[0..slash], p[slash + 1 ..] };
}

fn repoPath(r: Repo) []const u8 {
    return if (std.mem.endsWith(u8, r.path, ".git")) r.path[0 .. r.path.len - 4] else r.path;
}

fn named(a: Allocator, text: []const u8) Allocator.Error!?Repo {
    const url = if (std.mem.indexOfScalar(u8, text, ':') != null) text else if (std.mem.count(u8, text, "/") == 2) try std.mem.concat(a, u8, &.{ "https://", text }) else try std.mem.concat(a, u8, &.{ "https://github.com/", text });
    return switch (try whereIs(a, url)) {
        .repo => |r| if (twoNames(r) != null) r else null,
        else => null,
    };
}

fn ghRepo(a: Allocator, g: Gh) (Allocator.Error || error{Cancel})!?Repo {
    if (g.repo.len > 0) return named(a, g.repo);
    if (g.dir.len == 0) return null;
    const git = try std.mem.concat(a, u8, &.{ quiet_git, "/usr/bin/git -C ", try quoted(a, g.dir), " " });
    const cfg = Config{ .text = try sh(a, &.{ git, "config --null --includes --get-regexp '^remote\\.'" }) orelse "" };
    var best: []const u8 = "";
    var it = std.mem.splitScalar(u8, cfg.text, 0);
    while (it.next()) |kv| {
        const cut = std.mem.indexOfScalar(u8, kv, '\n') orelse continue;
        const key = kv[0..cut];
        if (std.mem.endsWith(u8, key, ".gh-resolved")) {
            if (!eql(u8, kv[cut + 1 ..], "base")) return named(a, kv[cut + 1 ..]);
            best = key[7 .. key.len - 12];
            break;
        }
        if (!std.mem.endsWith(u8, key, ".url") or key.len < 12) continue;
        const name = key[7 .. key.len - 4];
        if (best.len == 0 or rank(name) > rank(best)) best = name;
    }
    if (best.len == 0) return null;
    const url = try sh(a, &.{ git, "remote get-url -- ", try quoted(a, best) }) orelse return null;
    return switch (try whereIs(a, url[0 .. std.mem.indexOfScalar(u8, url, '\n') orelse url.len])) {
        .repo => |r| if (twoNames(r) != null) r else null,
        else => null,
    };
}

fn ghShown() bool {
    var b: [4200]u8 = undefined;
    const dir = sys.getenv("GH_CONFIG_DIR") orelse sys.configPath(&b, "gh");
    return dir.len > 0 and sys.exists(dir) and !sandbox.hidden(dir);
}

fn rank(name: []const u8) usize {
    return if (eql(u8, name, "upstream")) 3 else if (eql(u8, name, "github")) 2 else if (eql(u8, name, "origin")) 1 else 0;
}

fn homePath(a: Allocator, sub: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(a, u8, &.{ sys.getenv("HOME") orelse "", sub });
}

fn safePath(a: Allocator) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const lists = [_][]const u8{ sys.getenv("AWL_TOOL_DIR") orelse "", "/usr/local/bin:/usr/bin:/bin", sys.getenv("PATH") orelse "" };
    for (lists) |list| {
        var it = std.mem.splitScalar(u8, list, ':');
        while (it.next()) |d| {
            if (d.len == 0 or d[0] != '/' or out.items.len + d.len > 1500 or sandbox.exposed(d)) continue;
            if (out.items.len > 0) try out.append(a, ':');
            try out.appendSlice(a, d);
        }
    }
    return out.items;
}

fn toolAt(a: Allocator, path: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |d| {
        const p = try std.mem.concat(a, u8, &.{ d, "/", name });
        if (sys.exists(p)) return p;
    }
    return null;
}

fn helperExposed(a: Allocator, path: []const u8, helper: []const u8) Allocator.Error!bool {
    const shell = std.mem.startsWith(u8, helper, "!");
    const home = sys.getenv("HOME") orelse "";
    const plain = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, helper, "${HOME}", home), "$HOME", home);
    var it = std.mem.tokenizeAny(u8, plain, "! \t\n'\";|&()=<>`");
    var first = true;
    while (it.next()) |x| : (first = false) {
        const p = if (std.mem.startsWith(u8, x, "~/")) try homePath(a, x[1..]) else if (std.mem.indexOfScalar(u8, x, '/') != null) x else blk: {
            const name = if (shell) x else try std.mem.concat(a, u8, &.{ "git-credential-", x });
            break :blk if (first) try toolAt(a, path, name) orelse continue else continue;
        };
        if (p[0] != '/' or std.mem.indexOfAny(u8, p, "$~{}*?[\\") != null or sandbox.exposed(p)) return true;
    }
    return false;
}

fn loginSettings(a: Allocator, path: []const u8) (Allocator.Error || error{ Cancel, Exposed })![]const u8 {
    const xdg = sys.getenv("XDG_CONFIG_HOME") orelse "";
    const files = [_][]const u8{ try homePath(a, "/.gitconfig"), if (xdg.len > 0) try std.mem.concat(a, u8, &.{ xdg, "/git/config" }) else try homePath(a, "/.config/git/config"), sys.getenv("GIT_CONFIG_GLOBAL") orelse "" };
    for (files) |f| if (f.len > 0 and sandbox.exposed(f)) return error.Exposed;
    const list = try sh(a, &.{ quiet_git, "cd / && { /usr/bin/git config --null --includes --show-origin --get-regexp '^credential\\.'; [ $? -le 1 ]; }" }) orelse return error.Exposed;
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, list, 0);
    var n: usize = 0;
    while (it.next()) |origin| {
        const kv = it.next() orelse break;
        if (it.peek() == null) return error.Exposed;
        if (std.mem.startsWith(u8, origin, "file:")) {
            if (!std.mem.startsWith(u8, origin, "file:/") or sandbox.exposed(origin[5..])) return error.Exposed;
        } else if (!std.mem.startsWith(u8, origin, "command line:")) return error.Exposed;
        const cut = std.mem.indexOfScalar(u8, kv, '\n') orelse kv.len;
        const value = if (cut == kv.len) "true" else kv[cut + 1 ..];
        if (std.mem.endsWith(u8, kv[0..cut], ".helper") and try helperExposed(a, path, value)) return error.Exposed;
        try out.appendSlice(a, try std.fmt.allocPrint(a, "GIT_CONFIG_KEY_{d}={s} GIT_CONFIG_VALUE_{d}={s} ", .{ n, try quoted(a, kv[0..cut]), n, try quoted(a, value) }));
        n += 1;
    }
    try out.appendSlice(a, try std.fmt.allocPrint(a, "GIT_CONFIG_COUNT={d} GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null ", .{n}));
    return out.items;
}

fn field(text: []const u8, name: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, name)) return l[name.len..];
    return "";
}

fn findLogin(a: Allocator, r: Repo) (Allocator.Error || error{Cancel})!?[2][]const u8 {
    const path = try safePath(a);
    const known_settings = loginSettings(a, path) catch |e| switch (e) {
        error.Exposed => {
            reason = "git's login settings name or come from a file or program that the model's commands can write, or awl cannot read them all, so it does not run them. Run the command yourself";
            return null;
        },
        error.Cancel => return error.Cancel,
        error.OutOfMemory => return error.OutOfMemory,
    };
    const gh = try toolAt(a, path, "gh");
    const gh_ok = gh != null and !sandbox.exposed(gh.?);
    const ask_gh = if (gh_ok) try std.mem.concat(a, u8, &.{ "-c credential.helper=", try quoted(a, try std.mem.concat(a, u8, &.{ "!", try quoted(a, gh.?), " auth git-credential" })), " " }) else "";
    const who = if (r.user.len > 0) try std.mem.concat(a, u8, &.{ "username=", r.user }) else "";
    const said = try sh(a, &.{ quiet_git, "cd / && printf 'protocol=https\\nhost=%s\\npath=%s\\n%s\\n\\n' ", r.host, " ", try quoted(a, r.path[1..]), " ", try quoted(a, who), " | ", known_settings, "PATH=", try quoted(a, path), " /usr/bin/git ", ask_gh, "credential fill" }) orelse "";
    const pass = field(said, "password=");
    if (pass.len > 0 and pass.len < 4096) return .{ field(said, "username="), pass };
    const host_arg = if (eql(u8, r.host, "github.com")) "" else try std.mem.concat(a, u8, &.{ " --hostname ", r.host });
    var hosts_b: [8192]u8 = undefined;
    const hosts_at = if (sys.getenv("GH_CONFIG_DIR")) |d| try std.mem.concat(a, u8, &.{ d, "/hosts.yml" }) else blk: {
        var cb: [4096]u8 = undefined;
        break :blk try a.dupe(u8, sys.configPath(&cb, "gh/hosts.yml"));
    };
    const hosts = sys.readFile(hosts_at, &hosts_b) catch "";
    const known = std.mem.indexOf(u8, hosts, try std.mem.concat(a, u8, &.{ r.host, ":" })) != null;
    const lead = try std.fmt.allocPrint(a, "awl found no login for {s}. ", .{r.host});
    reason = try std.mem.concat(a, u8, &.{ lead, if (gh == null)
        "Install the GitHub CLI (gh), then run `gh auth login` in a terminal"
    else if (!gh_ok)
        "gh is in a folder that the model's commands can write, so awl does not run it: install it system-wide"
    else if (known)
        "gh knows an account there but could not give its token: its keyring is locked or not reachable from here. Unlock it, or run "
    else
        "Run ", if (gh_ok) try std.mem.concat(a, u8, &.{ "`gh auth login", host_arg, if (known) " --insecure-storage" else "", "` in a terminal" }) else "" });
    return null;
}

const ending = ", then ask again.";
var mem_b: [64 << 10]u8 = undefined;
var mem: std.heap.FixedBufferAllocator = .init(&mem_b);
var target: ?Target = null;
var gh_repo: ?Repo = null;
var gh_create = false;
var other_gh = false;
var can: []const u8 = "";
var gh_pid: linux.pid_t = 0;
var gh_dir: []const u8 = "";
var push_dir: []const u8 = "";
var page: ?*Shared = null;
var free = false;
var start_remotes: ?u64 = null;

fn remotesNow() ?u64 {
    var all = std.hash.Wyhash.init(0);
    for ([_][]const u8{ "config", "config.worktree" }) |name| {
        var pb: [4200]u8 = undefined;
        const path = sandbox.gitFile(&pb, name);
        if (path.len == 0) return null;
        if (!sys.exists(path)) continue;
        var b: [64 << 10]u8 = undefined;
        const text = sys.readFile(path, &b) catch return null;
        if (text.len == b.len) return null;
        var it = std.mem.splitScalar(u8, text, '\n');
        var counts = false;
        while (it.next()) |l| {
            const t = std.mem.trimStart(u8, l, " \t");
            if (t.len > 0 and t[0] == '[') {
                if (std.ascii.startsWithIgnoreCase(t, "[include")) return null;
                counts = std.ascii.startsWithIgnoreCase(t, "[remote") or std.ascii.startsWithIgnoreCase(t, "[url");
            }
            if (counts) all.update(l);
        }
    }
    return all.final();
}

pub fn remember() void {
    start_remotes = if (sandbox.on) remotesNow() else null;
}

const unsure_settings = "git's settings for this project's remotes come from a file that the model's commands can write, or awl cannot read them all, so Full access does not lend the login. Run the command yourself";

fn ownRepo(a: Allocator) (Allocator.Error || error{Cancel})!?Repo {
    const began = start_remotes orelse {
        reason = "Full access lends the login for this project's own repository only, and awl found none that it can be sure of when it started (no .git, or a .git/config that includes other files)";
        return null;
    };
    if (began != remotesNow()) {
        reason = "the project's remotes changed since awl started, so Full access does not lend the login. Start awl again, or run the command yourself";
        return null;
    }
    const at = try quoted(a, sandbox.root);
    const list = try sh(a, &.{ quiet_git, "{ /usr/bin/git -C ", at, " config --null --includes --show-origin --show-scope --get-regexp '^(remote|url)\\.'; [ $? -le 1 ]; }" }) orelse {
        reason = unsure_settings;
        return null;
    };
    var own: std.ArrayList(u8) = .empty;
    var settled: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, list, 0);
    while (it.next()) |scope| {
        const origin = it.next() orelse break;
        const kv = it.next() orelse "";
        if (it.peek() == null) {
            reason = unsure_settings;
            return null;
        }
        if (eql(u8, scope, "local") or eql(u8, scope, "worktree")) {
            try own.appendSlice(a, kv);
            try own.append(a, 0);
        } else if (std.mem.startsWith(u8, origin, "file:")) {
            if (!std.mem.startsWith(u8, origin, "file:/") or sandbox.exposed(origin[5..])) {
                reason = unsure_settings;
                return null;
            }
        } else if (!eql(u8, scope, "command")) {
            reason = unsure_settings;
            return null;
        }
        if (eql(u8, scope, "local") or eql(u8, scope, "worktree")) continue;
        const cut = std.mem.indexOfScalar(u8, kv, '\n') orelse kv.len;
        try settled.appendSlice(a, try std.fmt.allocPrint(a, "GIT_CONFIG_KEY_{d}={s} GIT_CONFIG_VALUE_{d}={s} ", .{ n, try quoted(a, kv[0..cut]), n, try quoted(a, if (cut == kv.len) "true" else kv[cut + 1 ..]) }));
        n += 1;
    }
    const cfg = Config{ .text = own.items };
    const name = if (try cfg.get(a, "remote.", "origin", ".url") != null) "origin" else cfg.onlyRemote() orelse "";
    const only_these = try std.fmt.allocPrint(a, "GIT_CONFIG_COUNT={d} GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null /usr/bin/git -c safe.directory='*' -C ", .{n});
    if (name.len > 0) if (try sh(a, &.{ quiet_git, settled.items, only_these, at, " remote get-url --push -- ", try quoted(a, name) })) |url| switch (try whereIs(a, url[0 .. std.mem.indexOfScalar(u8, url, '\n') orelse url.len])) {
        .repo => |r| return r,
        else => {},
    };
    reason = "Full access lends the login for the repository of this project's `origin` only, and awl cannot tell which that is";
    return null;
}

fn sameRepo(x: Repo, y: Repo) bool {
    return eql(u8, x.host, y.host) and std.ascii.eqlIgnoreCase(repoPath(x), repoPath(y));
}

fn removeOld(sessions: []const u8) void {
    var b: [900]u8 = undefined;
    var out: [1]u8 = undefined;
    var err: [100]u8 = undefined;
    var err_n: usize = 0;
    if (std.mem.indexOfScalar(u8, sessions, '\'') != null) return;
    _ = auth.run(std.fmt.bufPrint(&b, "cd '{s}' && for d in push-*-* gh-*-*; do p=${{d#*-}}; p=${{p%%-*}}; [ -d \"$d\" ] && [ ! -e \"/proc/$p\" ] && rm -rf \"$d\"; done", .{sessions}) catch return, &out, &err, &err_n);
}

fn removeAll(dir: []const u8) void {
    if (dir.len == 0) return;
    var b: [300]u8 = undefined;
    var out: [1]u8 = undefined;
    var err: [100]u8 = undefined;
    var err_n: usize = 0;
    _ = auth.run(std.fmt.bufPrint(&b, "for i in 1 2 3 4 5; do rm -rf '{s}' 2>/dev/null && break; sleep 0.2; done", .{dir}) catch return, &out, &err, &err_n);
}
var login: ?[2][]const u8 = null;
var reason: []const u8 = "";
var turned_down: []const u8 = "";
var wants = false;
var pushes = false;
var account: []const u8 = "";
pub var why: []const u8 = "";
pub var asks: []const u8 = "";
var pid: linux.pid_t = 0;
var settings: [26][*:0]const u8 = undefined;
var settings_n: usize = 0;

fn refusal(text: []const u8) ?Target {
    reason = text;
    return null;
}

pub fn finish() void {
    for ([_]*linux.pid_t{ &pid, &gh_pid }) |p| {
        if (p.* > 0) {
            _ = linux.kill(p.*, .KILL);
            var st: u32 = 0;
            _ = linux.wait4(p.*, &st, 0, null);
        }
        p.* = 0;
    }
}

pub fn drop() void {
    finish();
    if (gh_dir.len > 0) {
        var b: [200]u8 = undefined;
        for ([_][]const u8{ "/s", "/config.yml" }) |f| _ = linux.unlink(std.fmt.bufPrintZ(&b, "{s}{s}", .{ gh_dir, f }) catch continue);
        _ = linux.rmdir(sys.z(&b, gh_dir));
    }
    removeAll(push_dir);
    if (page) |p| _ = linux.munmap(@ptrCast(p), @sizeOf(Shared));
    gh_dir, push_dir, sandbox.lent_dir, page, free, lent_by = .{ "", "", "", null, false, .none };
    if (mem.end_index == 0) return;
    settings_n = 0;
    target, login, reason, turned_down, wants, account, why, asks = .{ null, null, "", "", false, "", "", "" };
    gh_repo, gh_create, other_gh, pushes, can = .{ null, false, false, false, "" };
    const used = @min(mem_b.len, mem.end_index + (16 << 10));
    std.crypto.secureZero(u8, mem_b[0..used]);
    mem.reset();
}

pub const Refused = enum { nobody_asked, docker, full };
pub const Lent = enum { none, user, full };
pub var lent_by: Lent = .none;

pub fn prepare(cmd: []const u8, dir: []const u8, read_only: bool, refused: ?Refused) error{Cancel}!void {
    drop();
    look(cmd, dir, read_only, refused) catch |e| switch (e) {
        error.Cancel => {
            drop();
            return error.Cancel;
        },
        error.OutOfMemory => {
            target, login, gh_repo = .{ null, null, null };
            reason = "the command or git's settings are too long for awl to read";
        },
    };
}

fn look(cmd: []const u8, dir: []const u8, read_only: bool, refused: ?Refused) (Allocator.Error || error{Cancel})!void {
    const a = mem.allocator();
    const uses = try usesOf(a, cmd, dir);
    other_gh = uses.other_gh;
    if (uses.git == null and uses.gh == null) {
        if (other_gh) why = "It gets the network, for this call only, and no login: awl lends gh one for `gh pr create` and `gh pr view` only. To run this gh command with yours, say no and type it with a leading !.";
        return;
    }
    wants = uses.git != null;
    pushes = if (uses.git) |u| u.push else false;
    if (refused == .docker) {
        reason = "with AWL_SANDBOX=docker a command has no way to awl's login relay. Run the command yourself";
    } else {
        if (uses.git) |u| target = try targetOf(a, u);
        if (refused == .full) {
            free = true;
            const own = try ownRepo(a);
            if (uses.git) |u| {
                if (own == null) target = null else if (!u.push) {
                    target = null;
                    reason = "Full access lends the login for a push and for gh pr create and view, not for git fetch, pull or clone. Run the command yourself";
                } else if (target) |t| if (!sameRepo(t.repo, own.?)) {
                    target = null;
                    reason = try std.mem.concat(a, u8, &.{ "Full access lends the login for ", own.?.host, repoPath(own.?), " only, this project's own repository. Run the command yourself" });
                } else {
                    target.?.repo.path = own.?.path;
                } else if (reason.len == 0) reason = "awl could not tell from the command line which repository it is for. Run git push as a command of its own";
            }
            if (uses.gh) |g| if (!ghShown()) {
                const r = if (own != null) try ghRepo(a, g) else null;
                if (r != null and sameRepo(r.?, own.?)) {
                    gh_repo = r;
                    gh_create = g.create;
                } else if (own) |o| reason = try std.mem.concat(a, u8, &.{ "Full access lends gh the login for ", o.host, repoPath(o), " only, this project's own repository. Run the command yourself" });
            };
        } else if (uses.gh) |g| {
            const own_login = ghShown();
            if (!own_login) gh_repo = try ghRepo(a, g);
            gh_create = g.create and !read_only;
            if (gh_repo == null and !own_login and reason.len == 0) reason = "awl could not tell which repository gh is for: name it with --repo OWNER/REPO";
        }
    }
    if (target) |*t| t.push = t.push and !read_only;
    const git_repo: ?Repo = if (target) |t| t.repo else null;
    if (git_repo != null and gh_repo != null and !(eql(u8, git_repo.?.host, gh_repo.?.host) and std.ascii.eqlIgnoreCase(repoPath(git_repo.?), repoPath(gh_repo.?)))) {
        gh_repo = null;
        reason = "one yes lends the login for one repository, and gh is for another one than git: run gh as a command of its own";
    }
    const repo = git_repo orelse gh_repo orelse {
        if (reason.len > 0) why = try without(a);
        return;
    };
    var sb: [4200]u8 = undefined;
    const own_keys = repo.ssh and !sandbox.hidden(std.fmt.bufPrint(&sb, "{s}/.ssh", .{sys.getenv("HOME") orelse ""}) catch "");
    if (refused == .nobody_asked) {
        reason = nobody();
    } else login = try findLogin(a, repo);
    const l = login orelse {
        const works_without = gh_repo == null and (own_keys or (!repo.ssh and !target.?.push));
        target, gh_repo = .{ null, null };
        if (works_without) return;
        asks = "use the network, with no git login found";
        why = try without(a);
        return;
    };
    account = if (plainName(l[0], "._-@") and !eql(u8, l[0], "x-access-token")) l[0] else "your saved login";
    const name = try std.mem.concat(a, u8, &.{ repo.host, repoPath(repo) });
    const pulls = if (gh_create) "open a pull request" else "read pull requests";
    can = if (target) |t|
        try std.mem.concat(a, u8, &.{ if (t.push) "push to " else "read ", name, if (gh_repo != null) " and " else "", if (gh_repo != null) pulls else "", if (gh_repo != null) " there" else "" })
    else
        try std.mem.concat(a, u8, &.{ pulls, " in ", name });
    asks = try std.fmt.allocPrint(a, "use the network and {s} as {s}", .{ can, account });
    if (free) can = try std.mem.concat(a, u8, &.{ if (target) |_| "push branches (not the default one) to " else "", if (target != null) name else can, if (target != null and gh_repo != null) " and " else "", if (target != null and gh_repo != null) pulls else "", if (target != null and gh_repo != null) " there" else "" });
    why = try std.fmt.allocPrint(a, "It gets the network and can {s} as {s}, for this call only. awl adds the login outside the sandbox: the command cannot read it.{s}", .{ can, account, if (git_repo != null and repo.ssh) " It goes over https with that login, not with your SSH key." else "" });
}

fn without(a: Allocator) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "It gets the network, for this call only, and no login: {s}{s}", .{ reason, ending });
}

fn nobody() []const u8 {
    const unasked = "awl lends a login only to a command the user said yes to, and nobody was asked about this one. Run the command yourself, or ";
    const tools = @import("tools.zig");
    const full = tools.mode == .full;
    if (full and tools.approve_safe) return unasked ++ "type `/mode auto` and `/approve off` at awl's prompt, which then asks";
    if (full) return unasked ++ "leave Full access: `/mode auto` at awl's prompt, which then asks";
    if (tools.approve_safe) return unasked ++ "type `/approve off` at awl's prompt, which then asks";
    return unasked ++ "ask for it at awl's prompt, where awl can ask you";
}

pub fn start(by: Lent) void {
    if (by == .none or (by == .full) != free) {
        if (target != null or gh_repo != null) reason = nobody();
        target, login, gh_repo = .{ null, null, null };
        return;
    }
    relays() catch {
        target, login, gh_repo, settings_n = .{ null, null, null, 0 };
        reason = "awl could not start its login relay";
    };
    if (login != null and (target != null or gh_repo != null)) lent_by = by;
}

fn relays() !void {
    if (target == null and gh_repo == null) return;
    const host = if (target) |t| t.repo.host else gh_repo.?.host;
    turned_down = try std.fmt.allocPrint(mem.allocator(), "{s} refused the login of {s}. Run `gh auth login` in a terminal", .{ host, account });
    if (target) |t| pid = try relayFor(t);
    if (gh_repo) |r| gh_pid = try ghRelayFor(r, login.?[1]);
}

fn put(a: Allocator, name: []const u8, value: []const u8) Allocator.Error!void {
    settings[settings_n] = try std.fmt.allocPrintSentinel(a, "{s}={s}", .{ name, value }, 0);
    settings_n += 1;
}

fn ghRelayFor(r: Repo, token: []const u8) !linux.pid_t {
    const a = mem.allocator();
    var secret: [16]u8 = undefined;
    try sys.random(&secret);
    const hex = try a.dupe(u8, &std.fmt.bytesToHex(secret, .lower));
    var sb: [400]u8 = undefined;
    const sessions = session.dirPath(&sb) orelse return error.NoFolder;
    session.mkdirs(sessions);
    const dir = try std.fmt.allocPrint(a, "{s}/gh-{d}-{s}", .{ sessions, linux.getpid(), hex[0..8] });
    var un: linux.sockaddr.un = .{ .path = @splat(0) };
    const at = try std.fmt.bufPrintZ(&un.path, "{s}/s", .{dir});
    var zb: [200]u8 = undefined;
    _ = try sys.check(linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, dir), 0o700));
    gh_dir = dir;
    const f = try sys.open(try std.fmt.allocPrint(a, "{s}/config.yml", .{dir}), .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
    defer sys.close(f);
    try sys.writeAll(f, try std.fmt.allocPrint(a, "version: \"1\"\nhttp_unix_socket: \"{s}\"\n", .{at}));
    const l: i32 = @intCast(try sys.check(linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    defer sys.close(l);
    _ = try sys.check(linux.bind(l, @ptrCast(&un), @sizeOf(linux.sockaddr.un)));
    _ = try sys.check(linux.listen(l, 16));
    const host = r.host[0 .. std.mem.indexOfScalar(u8, r.host, ':') orelse r.host.len];
    try put(a, "GH_CONFIG_DIR", dir);
    try put(a, "GH_HOST", host);
    try put(a, "GH_TOKEN", hex);
    try put(a, "GH_ENTERPRISE_TOKEN", hex);
    try put(a, "GH_PROMPT_DISABLED", "1");
    try put(a, "GH_NO_UPDATE_NOTIFIER", "1");
    const names = twoNames(r).?;
    const relay = ghlogin.Relay{ .host = r.host, .owner = names[0], .name = names[1], .create = gh_create, .pass = hex, .token = token, .refused = try std.mem.concat(a, u8, &.{ "awl: ", turned_down, ending }) };
    const parent = linux.getpid();
    const rc = try sys.check(linux.fork());
    if (rc == 0) answerAll(&relay, l, parent);
    sandbox.lent_dir = dir;
    return @intCast(rc);
}

fn setting(a: Allocator, key: []const []const u8, value: []const u8) Allocator.Error!void {
    const i = settings_n / 2;
    settings[settings_n] = try std.fmt.allocPrintSentinel(a, "GIT_CONFIG_KEY_{d}={s}", .{ i, try std.mem.concat(a, u8, key) }, 0);
    settings[settings_n + 1] = try std.fmt.allocPrintSentinel(a, "GIT_CONFIG_VALUE_{d}={s}", .{ i, value }, 0);
    settings_n += 2;
}

fn relayFor(t: Target) !linux.pid_t {
    const a = mem.allocator();
    var secret: [16]u8 = undefined;
    try sys.random(&secret);
    const hex = std.fmt.bytesToHex(secret, .lower);
    const l: i32 = @intCast(try sys.check(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
    defer sys.close(l);
    var addr = linux.sockaddr.in{ .port = 0, .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
    var len: u32 = @sizeOf(linux.sockaddr.in);
    _ = try sys.check(linux.bind(l, @ptrCast(&addr), len));
    _ = try sys.check(linux.listen(l, 16));
    _ = try sys.check(linux.getsockname(l, @ptrCast(&addr), &len));
    const host = try std.mem.concat(a, u8, &.{ "http://", t.repo.host, "/" });
    const base = try std.mem.concat(a, u8, &.{ "http://", t.repo.host, t.repo.path });
    try setting(a, &.{ "http.", host, ".proxy" }, try std.fmt.allocPrint(a, "http://awl:{s}@127.0.0.1:{d}", .{ &hex, std.mem.bigToNative(u16, addr.port) }));
    try setting(a, &.{ "http.", host, ".proxyAuthMethod" }, "basic");
    try setting(a, &.{ "url.", base, ".insteadOf" }, t.raw);
    if (t.other.len > 0) try setting(a, &.{ "url.", base, ".insteadOf" }, t.other);
    for (t.alike) |url| try setting(a, &.{ "url.", url, ".insteadOf" }, url);
    settings[settings_n] = try std.fmt.allocPrintSentinel(a, "GIT_CONFIG_COUNT={d}", .{settings_n / 2}, 0);
    settings_n += 1;
    const shared: *Shared = @ptrFromInt(try sys.check(linux.mmap(null, @sizeOf(Shared), .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0)));
    page = shared;
    var pass2: []const u8 = "";
    if (free and login != null) {
        var more: [16]u8 = undefined;
        try sys.random(&more);
        pass2 = try a.dupe(u8, &std.fmt.bytesToHex(more, .lower));
        var sb: [400]u8 = undefined;
        const sessions = session.dirPath(&sb) orelse return error.NoFolder;
        session.mkdirs(sessions);
        removeOld(sessions);
        const dir = try std.fmt.allocPrint(a, "{s}/push-{d}-{s}", .{ sessions, linux.getpid(), pass2[0..8] });
        if (std.mem.indexOfScalar(u8, dir, '\'') != null or dir.len > 200) return error.NoFolder;
        var zb: [300]u8 = undefined;
        _ = try sys.check(linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, dir), 0o700));
        push_dir = dir;
    }
    const relay = Relay{
        .repo = t.repo,
        .push = t.push,
        .pass = try basic(a, "awl", &hex),
        .login = try basic(a, login.?[0], login.?[1]),
        .refused = try std.mem.concat(a, u8, &.{ "awl: ", turned_down, ending }),
        .shared = shared,
        .rules = if (push_dir.len > 0) .{
            .dir = push_dir,
            .pass = try basic(a, "awl", pass2),
            .proxy = try std.fmt.allocPrint(a, "http://awl:{s}@127.0.0.1:{d}", .{ pass2, std.mem.bigToNative(u16, addr.port) }),
        } else null,
    };
    const parent = linux.getpid();
    const rc = try sys.check(linux.fork());
    if (rc == 0) answerAll(&relay, l, parent);
    return @intCast(rc);
}

fn basic(a: Allocator, user: []const u8, pass: []const u8) Allocator.Error![]const u8 {
    const both = try std.mem.concat(a, u8, &.{ user, ":", pass });
    const enc = std.base64.standard.Encoder;
    return std.mem.concat(a, u8, &.{ "Basic ", enc.encode(try a.alloc(u8, enc.calcSize(both.len)), both) });
}

pub fn env(e: [*:null]const ?[*:0]const u8, own: []?[*:0]const u8) [*:null]const ?[*:0]const u8 {
    if (settings_n == 0) return e;
    var n = std.mem.len(e);
    const buf = sys.envInChild(own, n + settings_n + 1);
    if (buf.ptr != e) @memcpy(buf[0..n], e[0..n]);
    for (settings[0..settings_n]) |s| {
        buf[n] = s;
        n += 1;
    }
    buf[n] = null;
    return @ptrCast(buf.ptr);
}

fn loginMissing(said: []const u8) bool {
    for ([_][]const u8{ "could not read Username", "could not read Password", "Permission denied (publickey", "Host key verification failed", "cannot run ssh", "Could not read from remote repository", "Authentication failed for", "terminal prompts disabled" }) |s| if (std.mem.indexOf(u8, said, s) != null) return true;
    return false;
}

pub fn advice(said: []const u8, online: bool) []const u8 {
    if (turned_down.len > 0 and std.mem.indexOf(u8, said, turned_down) != null) return turned_down;
    const gh = sandbox.on and (std.mem.indexOf(u8, said, "please run:  gh auth login") != null or std.mem.indexOf(u8, said, "set the GH_TOKEN environment variable") != null);
    if (gh and other_gh and reason.len == 0) return "awl lends gh a login for `gh pr create` and `gh pr view` only, whether or not the user is logged in. The user can run this gh command themselves, at awl's prompt with a leading !";
    if (!gh and !loginMissing(said)) return "";
    if (reason.len > 0) return reason;
    if (!online and sandbox.net) return "while the network is on for every command, awl asks no question and lends no login. After `/network off` awl asks about this command, and lends it";
    if (gh) return if (online) "awl lends the login to a command line that names it: run `gh pr create` as a command of its own, with network: true" else "";
    return if (online and !wants) "awl lends the login to a command line that names it: run `git push` (fetch, pull, clone, ls-remote) as a command of its own, with network: true" else "";
}

pub fn needsLogin() error{Cancel}!bool {
    if (pushes) return why.len > 0 or reason.len > 0;
    if (login == null) return false;
    const read = target orelse return true;
    if (read.repo.ssh or gh_repo != null) return true;
    return !try anyoneMayRead(read.repo);
}

fn anyoneMayRead(r: Repo) error{Cancel}!bool {
    var b: [4300]u8 = undefined;
    const url = std.fmt.bufPrint(&b, "https://{s}", .{r.host}) catch return false;
    const answered = readStatus(url, r.path) catch |e| return if (e == error.Cancel) error.Cancel else false;
    return answered == 200;
}

fn readStatus(url: []const u8, path: []const u8) !u16 {
    const was = http.Limits.forCall(10_000);
    defer was.restore();
    var u = try http.parseUrl(url);
    var b: [4300]u8 = undefined;
    u.base = try std.fmt.bufPrint(&b, "{s}/info/refs?service=git-upload-pack", .{path});
    try http.resolve(&u);
    var resp = http.Response{ .fd = try http.connect(u), .tls = u.tls };
    defer resp.deinit();
    try http.send(resp.fd, u, "GET", "", null, &.{}, false);
    try resp.readHead();
    return resp.status;
}

pub fn lent(out: *Buf) void {
    if (login == null or (target == null and gh_repo == null)) return;
    out.print("; {s} {s} as {s}, through awl", .{ if (lent_by == .full) "Full access let it" else "it could", can, account });
}

pub const Pushes = struct {
    text: []const u8,
    at: usize = 0,

    pub const Push = struct { name: []const u8, sure: bool };

    pub fn next(p: *Pushes) ?Push {
        while (std.mem.indexOfScalarPos(u8, p.text, p.at, '\n')) |end| {
            const l = p.text[p.at..end];
            p.at = end + 1;
            if (l.len < 2 or l[0] != '?') continue;
            var rest = std.mem.splitScalar(u8, p.text[p.at..], '\n');
            const then: u8 = while (rest.next()) |x| {
                if (x.len > 1 and eql(u8, x[1..], l[1..])) break x[0];
            } else '?';
            if (then != '-') return .{ .name = l[1..], .sure = then == '+' };
        }
        return null;
    }
};

pub fn told() Pushes {
    const p = page orelse return .{ .text = "" };
    return .{ .text = p.text[0..@min(@atomicLoad(usize, &p.n, .seq_cst), p.text.len)] };
}

pub fn pushesSaid() void {
    if (page) |p| @atomicStore(usize, &p.n, 0, .seq_cst);
}

pub fn pushedTo() []const u8 {
    return if (target) |t| std.mem.concat(mem.allocator(), u8, &.{ t.repo.host, repoPath(t.repo) }) catch t.repo.host else "";
}

pub fn upstreamUnsaved(said: []const u8) bool {
    if (std.mem.indexOf(u8, said, "' set up to track '") == null) return false;
    var it = std.mem.splitScalar(u8, said, '\n');
    var config = false;
    while (it.next()) |l| {
        if (std.mem.indexOf(u8, l, "Device or resource busy") == null and std.mem.indexOf(u8, l, "Read-only file system") == null) continue;
        const newer = std.mem.startsWith(u8, l, "error: file ") and std.mem.indexOf(u8, l, "config unwritable: ") != null;
        if (!newer and !std.mem.startsWith(u8, l, "error: could not write config file ")) return false;
        config = true;
    }
    return config;
}

const Shared = extern struct { dot_git: u32 = 0, n: usize = 0, text: [32 << 10]u8 = undefined };
const Rules = struct { dir: []const u8, pass: []const u8, proxy: []const u8 };
const Service = enum { read, push };
const Ask = struct { service: Service, post: bool, other: []const u8 = "" };

fn answerAll(r: anytype, l: i32, parent: linux.pid_t) noreturn {
    _ = linux.setsid();
    _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
    _ = linux.prctl(@intFromEnum(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
    if (linux.getppid() != parent) linux.exit_group(0);
    const nul = sys.open("/dev/null", .{ .ACCMODE = .RDWR }, 0) catch linux.exit_group(1);
    for (0..3) |f| _ = linux.dup2(nul, @intCast(f));
    sys.sigfd, sys.late_fd, sys.winch_fd, sys.key_fd, sys.event_fd = .{ -1, -1, -1, -1, -1 };
    sys.tick, sys.settle_at = .{ null, 0 };
    http.idle_ms, http.until = .{ 10_000, 0 };
    var busy: usize = 0;
    const me = linux.getpid();
    while (true) {
        const c: i32 = @intCast(sys.check(linux.accept4(l, null, null, linux.SOCK.CLOEXEC)) catch |e| {
            if (e == error.Interrupted) continue;
            linux.exit_group(1);
        });
        var st: u32 = 0;
        while (busy > 0) {
            const done = linux.wait4(-1, &st, if (busy < 32) linux.W.NOHANG else 0, null);
            if (linux.errno(done) == .INTR) continue;
            if (linux.errno(done) != .SUCCESS or done == 0) break;
            busy -= 1;
        }
        const rc = linux.fork();
        if (linux.errno(rc) == .SUCCESS) busy += 1;
        if (rc == 0) {
            _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
            if (linux.getppid() != me) linux.exit_group(0);
            sys.close(l);
            r.serve(c) catch linux.exit_group(1);
            linux.exit_group(0);
        }
        sys.close(c);
    }
}

const Relay = struct {
    repo: Repo,
    push: bool,
    pass: []const u8,
    login: []const u8,
    refused: []const u8,
    shared: *Shared,
    rules: ?Rules = null,

    fn askOf(r: *const Relay, line: []const u8) ?Ask {
        var it = std.mem.splitScalar(u8, line, ' ');
        const method = it.next() orelse return null;
        var at = it.next() orelse return null;
        if (!eql(u8, it.next() orelse "", "HTTP/1.1") or it.next() != null) return null;
        for ([_][]const u8{ "http://", r.repo.host }) |p| {
            if (!std.mem.startsWith(u8, at, p)) return null;
            at = at[p.len..];
        }
        const all = [_]struct { []const u8, []const u8, Ask }{
            .{ "GET", "/info/refs?service=git-upload-pack", .{ .service = .read, .post = false } },
            .{ "GET", "/info/refs?service=git-receive-pack", .{ .service = .push, .post = false } },
            .{ "POST", "/git-upload-pack", .{ .service = .read, .post = true } },
            .{ "POST", "/git-receive-pack", .{ .service = .push, .post = true } },
        };
        for (all) |x| if (eql(u8, method, x[0]) and std.mem.endsWith(u8, at, x[1])) {
            const path = at[0 .. at.len - x[1].len];
            if (eql(u8, path, r.repo.path)) return x[2];
            if (path.len < 2 or path.len > 300 or path[0] != '/' or !plainName(path, "/._-~+") or std.mem.indexOf(u8, path, "..") != null) return null;
            var other = x[2];
            other.other = path;
            return other;
        };
        return null;
    }

    fn serve(r: *const Relay, c: i32) !void {
        var rq = http.Response{ .fd = c };
        var lb: [2048]u8 = undefined;
        const l = try rq.rawLine();
        if (l.len > lb.len) return error.Http;
        @memcpy(lb[0..l.len], l);
        const asked = r.askOf(lb[0..l.len]);
        var known = false;
        var checking = false;
        var gzip = false;
        var packed_ = false;
        var expects = false;
        var pb: [64]u8 = undefined;
        var protocol: []const u8 = "";
        var own_b: [2048]u8 = undefined;
        var own: []const u8 = "";
        while (true) {
            const h = try rq.rawLine();
            if (h.len == 0) break;
            const cut = std.mem.indexOfScalar(u8, h, ':') orelse return error.Http;
            const v = std.mem.trim(u8, h[cut + 1 ..], " \t");
            const is = struct {
                name: []const u8,
                fn one(s: @This(), n: []const u8) bool {
                    return std.ascii.eqlIgnoreCase(s.name, n);
                }
            }{ .name = h[0..cut] };
            if (is.one("proxy-authorization")) {
                known = ghlogin.same(v, r.pass);
                if (r.rules) |x| checking = ghlogin.same(v, x.pass);
            } else if (is.one("authorization") and v.len <= own_b.len) {
                for (v) |x| if (x < ' ' or x > '~') return error.Http;
                @memcpy(own_b[0..v.len], v);
                own = own_b[0..v.len];
            } else if (is.one("accept-encoding")) {
                gzip = std.mem.indexOf(u8, v, "gzip") != null;
            } else if (is.one("content-encoding")) {
                if (!eql(u8, v, "gzip")) return error.Http;
                packed_ = true;
            } else if (is.one("expect")) {
                expects = true;
            } else if (is.one("git-protocol") and v.len <= pb.len and plainName(v, "=:.")) {
                @memcpy(pb[0..v.len], v);
                protocol = pb[0..v.len];
            } else if (is.one("transfer-encoding")) {
                if (!std.ascii.eqlIgnoreCase(v, "chunked")) return error.Http;
                rq.chunked = true;
            } else if (is.one("content-length")) {
                if (rq.left != null or !plainName(v, "")) return error.Http;
                rq.left = std.fmt.parseInt(usize, v, 10) catch return error.Http;
            }
        }
        if (rq.chunked and rq.left != null) return error.Http;
        if (!known and !checking) return say(c, 407, "this is awl's login relay for one command.");
        const x = asked orelse return say(c, 403, "awl: the login is lent for git's own requests (not Git LFS). For anything else the user runs the command themselves: ! and the command at awl's prompt.");
        if (checking and (x.service == .push or x.other.len > 0)) return error.Http;
        if (x.other.len == 0 and x.service == .push and !r.push) return say(c, 403, "awl: this command may only read the repository. Run `git push` as a command of its own (not in plan mode).");
        if (rq.chunked) rq.left = 0 else if (rq.left == null) rq.left = 0;
        if (!x.post and (rq.chunked or rq.left.? > 0)) return error.Http;
        if (expects) try http.sendAll(c, "HTTP/1.1 100 Continue\r\n\r\n");

        http.idle_ms = 600_000;
        if (r.rules != null and x.other.len == 0 and x.service == .push) return r.judged(c, &rq, x.post, packed_);
        const with_login = x.other.len == 0 and (r.rules == null or checking);
        const path = if (x.other.len > 0) x.other else r.repo.path;
        const size: ?usize = if (rq.chunked) null else rq.left;
        var u = http.Url{ .tls = true, .port = 443, .host = r.repo.host, .name = r.repo.host };
        if (std.mem.indexOfScalar(u8, r.repo.host, ':')) |i| {
            u.name = r.repo.host[0..i];
            u.port = std.fmt.parseInt(u16, r.repo.host[i + 1 ..], 10) catch return error.Http;
        }
        if (@import("dns.zig").parseIp(u.name)) |ip| u.ip = ip else u.named = !eql(u8, u.name, "localhost");
        while (true) {
            http.resolve(&u) catch return failed(c, r.repo.host, "cannot resolve the host's name");
            const s = http.connect(u) catch |e| return failed(c, r.repo.host, if (e == error.Tls) @import("tls.zig").detail else "cannot connect");
            var hb: [6144]u8 = undefined;
            var w: std.Io.Writer = .fixed(&hb);
            const service = if (x.service == .push) "git-receive-pack" else "git-upload-pack";
            const dot = if (x.other.len == 0 and r.shared.dot_git != 0) ".git" else "";
            if (x.post) try w.print("POST {s}{s}/{s} HTTP/1.1\r\nContent-Type: application/x-{s}-request\r\nAccept: application/x-{s}-result\r\n", .{ path, dot, service, service, service }) else try w.print("GET {s}{s}/info/refs?service={s} HTTP/1.1\r\nAccept: */*\r\n", .{ path, dot, service });
            try w.print("Host: {s}\r\nUser-Agent: git/2 (awl)\r\nConnection: close\r\n", .{r.repo.host});
            if (gzip) try w.writeAll("Accept-Encoding: gzip\r\n");
            if (packed_) try w.writeAll("Content-Encoding: gzip\r\n");
            if (protocol.len > 0) try w.print("Git-Protocol: {s}\r\n", .{protocol});
            const auth_line = if (with_login) r.login else own;
            if (auth_line.len > 0) try w.print("Authorization: {s}\r\n", .{auth_line});
            if (x.post) if (size) |n| try w.print("Content-Length: {d}\r\n", .{n}) else try w.writeAll("Transfer-Encoding: chunked\r\n");
            try w.writeAll("\r\n");
            http.writeOut(s, u, w.buffered()) catch return failed(c, r.repo.host, "the connection broke");
            if (x.post) upload(&rq, s, u, size == null) catch |e| if (e != error.Closed) return e;
            var tls_ok = true;
            @import("tls.zig").flush() catch {
                tls_ok = false;
            };
            var up = http.Response{ .fd = s, .tls = true, .on_header = &keepHeader };
            up.readHead() catch return failed(c, r.repo.host, if (tls_ok) "no reply" else "the connection broke");
            if (x.other.len > 0) return forward(c, &up);
            if (up.status == 401) return say(c, 403, if (r.rules != null and !checking) "awl: Full access lends the login for a push, not for reading. Run git fetch or pull yourself: ! and the command at awl's prompt." else r.refused);
            if (up.status >= 300 and up.status < 400) {
                const to = up.location_b[0..up.location_n];
                if (!x.post and r.shared.dot_git == 0 and r.addsDotGit(to)) {
                    r.shared.dot_git = 1;
                    up.deinit();
                    continue;
                }
                return r.moved(c, to);
            }
            return forward(c, &up);
        }
    }

    fn ask(r: *const Relay, a: Allocator, suffix: []const u8, file: ?struct { fd: i32, size: usize }) !struct { status: u16, body: []const u8 } {
        var u = http.Url{ .tls = true, .port = 443, .host = r.repo.host, .name = r.repo.host };
        if (std.mem.indexOfScalar(u8, r.repo.host, ':')) |i| {
            u.name = r.repo.host[0..i];
            u.port = std.fmt.parseInt(u16, r.repo.host[i + 1 ..], 10) catch return error.Http;
        }
        if (@import("dns.zig").parseIp(u.name)) |ip| u.ip = ip else u.named = !eql(u8, u.name, "localhost");
        try http.resolve(&u);
        while (true) {
            const s = try http.connect(u);
            const dot = if (r.shared.dot_git != 0) ".git" else "";
            const kind = if (file) |f| try std.fmt.allocPrint(a, "Content-Type: application/x-git-receive-pack-request\r\nAccept: application/x-git-receive-pack-result\r\nContent-Length: {d}\r\n", .{f.size}) else "Accept: */*\r\n";
            try http.writeOut(s, u, try std.fmt.allocPrint(a, "{s} {s}{s}{s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: git/2 (awl)\r\nConnection: close\r\nAuthorization: {s}\r\n{s}\r\n", .{ if (file == null) "GET" else "POST", r.repo.path, dot, suffix, r.repo.host, r.login, kind }));
            if (file) |f| {
                _ = linux.lseek(f.fd, 0, linux.SEEK.SET);
                var left = f.size;
                var b: [32 << 10]u8 = undefined;
                while (left > 0) {
                    const n = try sys.read(f.fd, b[0..@min(b.len, left)]);
                    if (n == 0) return error.Http;
                    try http.writeOut(s, u, b[0..n]);
                    left -= n;
                }
            }
            try http.flush(u);
            var up = http.Response{ .fd = s, .tls = true };
            defer up.deinit();
            try up.readHead();
            if (up.status >= 300 and up.status < 400 and file == null and r.shared.dot_git == 0 and r.addsDotGit(up.location_b[0..up.location_n])) {
                r.shared.dot_git = 1;
                continue;
            }
            var out = Buf.init(32 << 20);
            while (try up.body()) |b| {
                out.add(b);
                if (out.full()) return error.Http;
            }
            return .{ .status = up.status, .body = out.items() };
        }
    }

    fn judged(r: *const Relay, c: i32, rq: *http.Response, post: bool, squeezed: bool) !void {
        _ = linux.sigaction(.CHLD, &.{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 }, null);
        auth.most_ms = 170_000;
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        const a = arena.allocator();
        if (!post) {
            const got = r.ask(a, "/info/refs?service=git-receive-pack", null) catch |e| return failed(c, r.repo.host, if (e == error.Tls) @import("tls.zig").detail else "no answer");
            if (got.status == 401) return say(c, 403, r.refused);
            if (got.status != 200) return say(c, 403, try std.fmt.allocPrint(a, "awl: {s} answered {d}: {s}", .{ r.repo.host, got.status, plainText(a, got.body) }));
            const offer = pushcheck.advertised(a, got.body) catch return say(c, 403, "awl: Full access cannot check a push to this kind of repository. The user can push: ! and the command at awl's prompt.");
            return send(c, "application/x-git-receive-pack-advertisement", offer);
        }
        const kind = "application/x-git-receive-pack-result";
        if (squeezed) return error.Http;
        const turn = try sys.open(try std.fmt.allocPrint(a, "{s}/turn", .{r.rules.?.dir}), .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
        while (linux.errno(linux.flock(turn, std.posix.LOCK.EX)) == .INTR) {}
        var secret: [8]u8 = undefined;
        try sys.random(&secret);
        const dir = try std.fmt.allocPrint(a, "{s}/{s}", .{ r.rules.?.dir, &std.fmt.bytesToHex(secret, .lower) });
        var zb: [300]u8 = undefined;
        _ = try sys.check(linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, dir), 0o700));
        defer removeAll(dir);
        const f = try sys.open(try std.fmt.allocPrint(a, "{s}/push", .{dir}), .{ .ACCMODE = .RDWR, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
        var head = Buf.init(1 << 20);
        var size: usize = 0;
        http.idle_ms = 60_000;
        while (try rq.body()) |b| {
            size += b.len;
            if (size > pushcheck.most_bytes) return stop(c, a, head.items(), "Full access checks pushes of up to 256 MB. The user can push: ! and the command at awl's prompt");
            if (!head.full()) head.add(b[0..@min(b.len, (1 << 20) - head.len)]);
            try sys.writeAll(f, b);
        }
        http.idle_ms = 600_000;
        const q = switch (try pushcheck.parse(a, head.items())) {
            .probe => return send(c, kind, ""),
            .refuse => |text| return stop(c, a, head.items(), text),
            .request => |x| x,
        };
        const up = r.ask(a, "/info/refs?service=git-upload-pack", null) catch |e| return failed(c, r.repo.host, if (e == error.Tls) @import("tls.zig").detail else "no answer");
        const default = if (up.status == 200) pushcheck.defaultBranch(up.body) else "";
        var good = true;
        for (q.updates) |*x| {
            x.why = if (default.len == 0) "awl could not learn the default branch from the host" else pushcheck.rule(x.*, default);
            good = good and x.why.len == 0;
        }
        if (good) good = pushcheck.check(a, .{ .dir = dir, .url = try std.mem.concat(a, u8, &.{ "http://", r.repo.host, r.repo.path }), .proxy = r.rules.?.proxy }, q) catch blk: {
            for (q.updates) |*x| x.why = "awl could not check this push";
            break :blk false;
        };
        if (!good) return send(c, kind, try pushcheck.refusal(a, q));
        if (!r.note(q)) return stop(c, a, head.items(), "this command pushed more branches than awl can show. Push the rest in another command");
        const got = r.ask(a, "/git-receive-pack", .{ .fd = f, .size = size }) catch return failed(c, r.repo.host, "the connection broke, and awl cannot tell whether the push went through");
        if (got.status != 200) return say(c, 403, try std.fmt.allocPrint(a, "awl: {s} answered {d}: {s}", .{ r.repo.host, got.status, plainText(a, got.body) }));
        if (pushcheck.answered(a, got.body, q.side_band)) |x| {
            r.settle('+', x.ok);
            r.settle('-', x.refused);
        } else |e| if (e == error.OutOfMemory) return e;
        return send(c, kind, got.body);
    }

    fn note(r: *const Relay, q: pushcheck.Request) bool {
        var need: usize = 0;
        for (q.updates) |x| need += x.ref.len - 9;
        if (@atomicLoad(usize, &r.shared.n, .seq_cst) + 2 * need > r.shared.text.len) return false;
        for (q.updates) |x| if (!r.mark('?', x.ref["refs/heads/".len..])) return false;
        return true;
    }

    fn settle(r: *const Relay, sign: u8, names: []const []const u8) void {
        for (names) |name| _ = r.mark(sign, name);
    }

    fn mark(r: *const Relay, sign: u8, name: []const u8) bool {
        const at = @atomicRmw(usize, &r.shared.n, .Add, name.len + 2, .seq_cst);
        if (at + name.len + 2 > r.shared.text.len) return false;
        r.shared.text[at] = sign;
        @memcpy(r.shared.text[at + 1 ..][0..name.len], name);
        r.shared.text[at + 1 + name.len] = '\n';
        return true;
    }

    fn stop(c: i32, a: Allocator, head: []const u8, why_not: []const u8) !void {
        if (try pushcheck.stopped(a, head, why_not)) |body| return send(c, "application/x-git-receive-pack-result", body);
        return say(c, 403, try std.fmt.allocPrint(a, "awl: {s}.", .{why_not}));
    }

    fn plainText(a: Allocator, body: []const u8) []const u8 {
        const out = a.dupe(u8, body[0..@min(body.len, 300)]) catch return "";
        for (out) |*x| if (x.* < ' ' or x.* > '~') {
            x.* = ' ';
        };
        return std.mem.trim(u8, out, " ");
    }

    fn send(c: i32, kind: []const u8, body: []const u8) !void {
        var b: [300]u8 = undefined;
        try http.sendAll(c, std.fmt.bufPrint(&b, "HTTP/1.1 200 Awl\r\nContent-Type: {s}\r\nCache-Control: no-cache\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ kind, body.len }) catch return error.Http);
        try http.sendAll(c, body);
    }

    fn addsDotGit(r: *const Relay, to: []const u8) bool {
        var at = to;
        for ([_][]const u8{ "https://", r.repo.host, r.repo.path, ".git/info/refs?" }, 0..) |p, i| {
            if (i < 2 and std.mem.startsWith(u8, to, "/")) continue;
            if (!std.mem.startsWith(u8, at, p)) return false;
            at = at[p.len..];
        }
        return true;
    }

    fn moved(r: *const Relay, c: i32, to: []const u8) !void {
        var b: [2600]u8 = undefined;
        const at = to[0 .. std.mem.indexOf(u8, to, "/info/refs") orelse 0];
        const new = if (at.len < 1000 and plainName(at, ":/._-~+")) at else "another address";
        return say(c, 403, std.fmt.bufPrint(&b, "awl: {s}{s} has moved to {s}, and the login is not sent there. Give the remote its new address: `git remote set-url NAME URL`, which the user runs as it changes .git/config.", .{ r.repo.host, r.repo.path, new }) catch "awl: the repository has moved.");
    }
};

fn upload(rq: *http.Response, s: i32, u: http.Url, chunked: bool) !void {
    while (try rq.body()) |b| {
        var nb: [24]u8 = undefined;
        if (chunked) try http.writeOut(s, u, std.fmt.bufPrint(&nb, "{x}\r\n", .{b.len}) catch return error.Http);
        try http.writeOut(s, u, b);
        if (chunked) try http.writeOut(s, u, "\r\n");
    }
    if (chunked) try http.writeOut(s, u, "0\r\n\r\n");
}

var reply_type_b: [120]u8 = undefined;
var reply_type: []const u8 = "";
var reply_gzip = false;
var reply_asks_b: [200]u8 = undefined;
var reply_asks: []const u8 = "";

fn keepHeader(name: []const u8, v: []const u8) void {
    if (std.ascii.eqlIgnoreCase(name, "content-type") and v.len <= reply_type_b.len and plainName(v, "/-+.;= ")) {
        @memcpy(reply_type_b[0..v.len], v);
        reply_type = reply_type_b[0..v.len];
    }
    if (std.ascii.eqlIgnoreCase(name, "www-authenticate") and v.len <= reply_asks_b.len and plainName(v, "/-+.;=:,\"' ")) {
        @memcpy(reply_asks_b[0..v.len], v);
        reply_asks = reply_asks_b[0..v.len];
    }
    if (std.ascii.eqlIgnoreCase(name, "content-encoding")) reply_gzip = std.ascii.eqlIgnoreCase(v, "gzip");
}

fn forward(c: i32, up: *http.Response) !void {
    var b: [3000]u8 = undefined;
    const to = up.location_b[0..up.location_n];
    const moved_to = if (up.status >= 300 and up.status < 400 and plainName(to, ":/._-~+?=&%")) to else "";
    try http.sendAll(c, std.fmt.bufPrint(&b, "HTTP/1.1 {d} From-host\r\nContent-Type: {s}\r\n{s}{s}{s}{s}{s}{s}{s}Cache-Control: no-cache\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n", .{ up.status, if (reply_type.len > 0) reply_type else "application/octet-stream", if (reply_gzip) "Content-Encoding: gzip\r\n" else "", if (moved_to.len > 0) "Location: " else "", moved_to, if (moved_to.len > 0) "\r\n" else "", if (reply_asks.len > 0) "WWW-Authenticate: " else "", reply_asks, if (reply_asks.len > 0) "\r\n" else "" }) catch return error.Http);
    while (try up.body()) |x| {
        var nb: [24]u8 = undefined;
        try http.sendAll(c, std.fmt.bufPrint(&nb, "{x}\r\n", .{x.len}) catch return error.Http);
        try http.sendAll(c, x);
        try http.sendAll(c, "\r\n");
    }
    try http.sendAll(c, "0\r\n\r\n");
}

fn failed(c: i32, host: []const u8, what: []const u8) !void {
    var b: [800]u8 = undefined;
    return say(c, 502, std.fmt.bufPrint(&b, "awl: {s} from outside the sandbox, at {s}.", .{ what, host }) catch "awl: the host does not answer.");
}

fn say(c: i32, status: u16, text: []const u8) !void {
    var b: [300]u8 = undefined;
    try http.sendAll(c, std.fmt.bufPrint(&b, "HTTP/1.1 {d} Awl\r\nContent-Type: text/plain\r\nContent-Length: {d}\r\n{s}Connection: close\r\n\r\n", .{ status, text.len + 1, if (status == 407) "Proxy-Authenticate: Basic realm=\"awl\"\r\n" else "" }) catch return error.Http);
    try http.sendAll(c, text);
    try http.sendAll(c, "\n");
}

const T = std.testing;
const fake = @import("fake.zig");

test "env: the login's settings reach the command behind any number of variables" {
    const was = settings_n;
    defer settings_n = was;
    settings[0] = "GIT_CONFIG_KEY_0=k";
    settings[1] = "GIT_CONFIG_COUNT=1";
    settings_n = 2;
    for ([_]usize{ 0, 3, 1020, 1021, 1022, 1023, 3000 }) |n| {
        var own: [1024]?[*:0]const u8 = undefined;
        const src = try T.allocator.alloc([*:0]const u8, n);
        defer T.allocator.free(src);
        @memset(src, "LC_X=1");
        const got = std.mem.span(env(sandbox.envp(src, &own), &own));
        try T.expectEqual(n + 2, got.len);
        for (got[0..n]) |e| try T.expectEqualStrings("LC_X=1", std.mem.span(e.?));
        try T.expectEqualStrings("GIT_CONFIG_KEY_0=k", std.mem.span(got[n].?));
        try T.expectEqualStrings("GIT_CONFIG_COUNT=1", std.mem.span(got[n + 1].?));
    }
}

test "prepare: the question names what the login found is for, and a read stays a read" {
    const FakeGit = struct {
        url: []const u8 = "https://github.com/o/r.git",
        login: []const u8 = "protocol=https\nhost=github.com\nusername=octo\npassword=p\n",
        asked: usize = 0,
        settings: []const u8 = "",
        unread: bool = false,
        filled: bool = false,

        fn run(ctx: *anyopaque, cmd: []const u8) fake.Ran {
            const g: *@This() = @ptrCast(@alignCast(ctx));
            const has = struct {
                fn one(c: []const u8, x: []const u8) bool {
                    return std.mem.indexOf(u8, c, x) != null;
                }
            }.one;
            if (has(cmd, "'^remote")) return .{ .out = "remote.origin.url\nhub:o/r\x00" };
            if (has(cmd, "symbolic-ref")) return .{ .out = "main\n" };
            if (has(cmd, "remote get-url") or has(cmd, "ls-remote --get-url")) return .{ .out = g.url };
            if (has(cmd, "'^credential")) return .{ .out = g.settings, .ok = !g.unread };
            if (!has(cmd, "credential fill")) return .{ .ok = false };
            g.filled = std.mem.indexOf(u8, cmd, "GIT_CONFIG_KEY_0='credential.helper' GIT_CONFIG_VALUE_0='store' GIT_CONFIG_COUNT=1 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null") != null;
            g.asked += 1;
            return .{ .out = g.login, .ok = g.login.len > 0 };
        }
    };
    var g = FakeGit{};
    fake.runWith(.{ .ctx = &g, .run = &FakeGit.run });
    defer fake.off();
    defer drop();
    try prepare("git push", "/p", false, null);
    try T.expectEqualStrings("use the network and push to github.com/o/r as octo", asks);
    try T.expectEqualStrings("hub:o/r", target.?.raw);
    try prepare("git push", "/p", true, null);
    try T.expectEqualStrings("use the network and read github.com/o/r as octo", asks);
    try prepare("git push", "/p", false, .nobody_asked);
    try T.expect(login == null and target == null and g.asked == 2);
    try prepare("make", "/p", false, null);
    try T.expect(target == null and why.len == 0 and g.asked == 2);
    try T.expect(std.mem.indexOf(u8, why, "SSH") == null);
    try prepare("gh pr list", "/p", false, null);
    try T.expect(std.mem.indexOf(u8, why, "no login: awl lends gh one for `gh pr create`") != null and g.asked == 2);
    g.url = "git@github.com:o/r.git";
    try prepare("git push", "/p", false, null);
    try T.expect(std.mem.endsWith(u8, why, "the command cannot read it. It goes over https with that login, not with your SSH key."));
    g.url = "https://github.com/o/r.git";
    try prepare("git push", "/p", false, null);
    try T.expect(std.mem.endsWith(u8, why, "the command cannot read it."));
    g.asked = 2;
    g.settings = "file:/etc/gitconfig\x00credential.helper\nstore\x00";
    try prepare("git push", "/p", false, null);
    try T.expect(g.filled and g.asked == 3 and login != null);
    for ([_][]const u8{ "file:/etc/gitconfig\x00credential.helper\nsto", "file:.gitconfig\x00credential.helper\nstore\x00", "blob:x\x00credential.helper\nstore\x00", "file:/etc/gitconfig\x00credential.helper\n!$X/helper\x00", "file:/etc/gitconfig\x00credential.helper\n!sub/helper\x00" }) |bad| {
        g.settings = bad;
        try prepare("git push", "/p", false, null);
        try T.expect(login == null and g.asked == 3 and std.mem.indexOf(u8, why, "so it does not run them") != null);
    }
    g.settings = "";
    g.unread = true;
    try prepare("git push", "/p", false, null);
    try T.expect(login == null and g.asked == 3);
    g.unread = false;
    g.login = "";
    try prepare("git push", "/p", false, null);
    try T.expect(login == null and std.mem.startsWith(u8, why, "It gets the network, for this call only, and no login: awl found no login for github.com."));
    try prepare("git fetch", "/p", false, null);
    try T.expect(target == null and why.len == 0);
    try T.expect(std.mem.startsWith(u8, advice("fatal: could not read Username for 'https://github.com'", true), "awl found no login for github.com."));
    g.url = "http://github.com/o/r.git";
    try prepare("git push", "/p", false, null);
    try T.expect(target == null and std.mem.indexOf(u8, why, "a login is sent over https only") != null);
}

test "nobody: the hint names each setting that keeps awl from asking, and no other" {
    const tools = @import("tools.zig");
    const saved = .{ tools.mode, tools.approve_safe };
    defer tools.mode, tools.approve_safe = saved;
    for ([_]@TypeOf(tools.mode){ .auto, .ask, .full }) |mode| for ([_]bool{ false, true }) |safe| {
        tools.mode, tools.approve_safe = .{ mode, safe };
        const text = nobody();
        try T.expectEqual(mode == .full, std.mem.indexOf(u8, text, "`/mode auto`") != null);
        try T.expectEqual(safe, std.mem.indexOf(u8, text, "`/approve off`") != null);
        try T.expect(std.mem.startsWith(u8, text, "awl lends a login only to a command the user said yes to"));
    };
}

test "needsLogin: a push, ssh and gh do; a read over https only where the host does not answer everyone" {
    const Host = struct {
        url: []const u8 = "https://github.com/o/r.git",
        status: u16 = 200,
        asked: usize = 0,
        wrong: bool = false,

        fn run(ctx: *anyopaque, cmd: []const u8) fake.Ran {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.indexOf(u8, cmd, "'^remote") != null) return .{ .out = "remote.origin.url\nhub:o/r\x00" };
            if (std.mem.indexOf(u8, cmd, "symbolic-ref") != null) return .{ .out = "main\n" };
            if (std.mem.indexOf(u8, cmd, "--get-url") != null or std.mem.indexOf(u8, cmd, "remote get-url") != null) return .{ .out = h.url };
            if (std.mem.indexOf(u8, cmd, "credential fill") != null) return .{ .out = "username=octo\npassword=p\n" };
            return .{ .ok = std.mem.indexOf(u8, cmd, "'^credential") != null };
        }
        fn answer(ctx: *anyopaque, r: fake.Request) fake.Reply {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            h.asked += 1;
            h.wrong = h.wrong or !r.tls or r.header("Authorization") != null or !eql(u8, r.host, "github.com") or !eql(u8, r.target, "/o/r.git/info/refs?service=git-upload-pack");
            return .{ .status = h.status };
        }
    };
    var h = Host{};
    fake.runWith(.{ .ctx = &h, .run = &Host.run });
    fake.answerWith(.{ .ctx = &h, .answer = &Host.answer });
    defer fake.off();
    defer drop();
    try prepare("git fetch", "/p", false, null);
    try T.expect(why.len > 0 and !try needsLogin());
    for ([_]u16{ 401, 403, 404, 301, 500 }) |status| {
        h.status = status;
        try T.expect(try needsLogin());
    }
    try T.expect(h.asked == 6 and !h.wrong);
    h.status = 200;
    fake.wire.?.fails = .{ .at = .connect, .with = error.Connect };
    try T.expect(try needsLogin());
    fake.wire.?.fails = null;
    try prepare("git push", "/p", false, null);
    try T.expect(try needsLogin());
    try prepare("gh pr view 1 -R o/r", "/p", false, null);
    try T.expect(try needsLogin());
    try prepare("git push", "/p", false, .nobody_asked);
    try T.expect(try needsLogin());
    h.url = "git@github.com:o/r.git";
    try prepare("git fetch", "/p", false, null);
    try T.expect(try needsLogin() and h.asked == 6);
    h.url = "git@work:o/r.git";
    try prepare("git push", "/p", false, null);
    try T.expect(try needsLogin());
    h.url = "http://github.com/o/r.git";
    try prepare("git push", "/p", false, null);
    try T.expect(try needsLogin());
    for ([_][]const u8{ "git fetch", "npm ci", "gh pr list" }) |c| {
        try prepare(c, "/p", false, null);
        try T.expect(!try needsLogin());
    }
    h.url = "/srv/r.git";
    try prepare("git push", "/p", false, null);
    try T.expect(!try needsLogin());
}

test "prepare: with AWL_SANDBOX=docker a push gets the reason and no relay, and drop forgets it" {
    try prepare("git push", "/nonexistent", false, .docker);
    defer drop();
    start(.user);
    try T.expect(pid == 0 and settings_n == 0 and target == null);
    try T.expect(std.mem.indexOf(u8, advice("fatal: could not read Username for 'https://github.com'", true), "AWL_SANDBOX=docker") != null);
    try T.expectEqualStrings("", advice("Everything up-to-date", true));
    drop();
    try T.expectEqualStrings("", reason);
}

test "usesOf: which command lines name a git request, for which folder and remote" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { []const u8, ?Use };
    for ([_]C{
        .{ "git push", .{ .push = true, .dir = "/p" } },
        .{ "git push -u origin main 2>&1 | tail -3", .{ .push = true, .remote = "origin", .dir = "/p" } },
        .{ "git add . && git commit -m 'git fetch; x' && git push fork HEAD", .{ .push = true, .remote = "fork", .dir = "/p" } },
        .{ "git fetch up; git push", .{ .push = true, .dir = "/p" } },
        .{ "cd sub && GIT_TRACE=1 timeout 60 git -c a=b pull", .{ .push = false, .dir = "/p/sub" } },
        .{ "git -C \"/q r\" push -o ci.skip me", .{ .push = true, .remote = "me", .dir = "/q r" } },
        .{ "git clone --depth 1 git@github.com:o/r.git", .{ .push = false, .remote = "git@github.com:o/r.git", .dir = "/p" } },
        .{ "cd $X && git push", .{ .push = true, .dir = "" } },
        .{ "(git status\ngit push)", .{ .push = true, .dir = "/p" } },
        .{ "echo git push", null },
        .{ "git status # git push", null },
        .{ "git commit -m push", null },
        .{ "git stash push", null },
        .{ "npm publish", null },
        .{ "", null },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try T.expectEqualDeep(c[1], (try usesOf(a, c[0], "/p")).git);
    }
}

test "whereIs: https and ssh addresses of a repository, and what no login is for" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hub = Repo{ .host = "github.com", .path = "/o/r.git" };
    const by_ssh = Repo{ .host = "github.com", .path = "/o/r.git", .ssh = true };
    const C = struct { []const u8, Where };
    for ([_]C{
        .{ "https://github.com/o/r.git", .{ .repo = hub } },
        .{ "https://GitHub.com:443/o/r.git/", .{ .repo = hub } },
        .{ "https://me@localhost:8443/o/r", .{ .repo = .{ .host = "localhost:8443", .path = "/o/r", .user = "me" } } },
        .{ "git@github.com:o/r.git", .{ .repo = by_ssh } },
        .{ "ssh://git@github.com/o/r.git", .{ .repo = by_ssh } },
        .{ "ssh://git@ssh.github.com:443/o/r.git", .{ .repo = by_ssh } },
        .{ "git@work:o/r.git", .alias },
        .{ "http://github.com/o/r.git", .not_https },
        .{ "https://me:secret@github.com/o/r.git", .elsewhere },
        .{ "https://github.com/o/../r.git", .elsewhere },
        .{ "https://github.com/o/r.git?x", .elsewhere },
        .{ "https://git'hub.com/o/r.git", .elsewhere },
        .{ "https://github.com/", .elsewhere },
        .{ "ext::sh -c x", .elsewhere },
        .{ "git://github.com/o/r", .elsewhere },
        .{ "../up:x", .elsewhere },
        .{ "/srv/up", .elsewhere },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try T.expectEqualDeep(c[1], try whereIs(a, c[0]));
    }
}

test "Config.remote: the remote git would push to and fetch from" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = Config{ .text = "remote.up.url\nU\x00remote.me.url\nM\x00branch.b.remote\nup\x00branch.c.remote\nup\x00branch.c.pushremote\nme\x00" };
    try T.expectEqualStrings("up", try c.remote(a, "b", true));
    try T.expectEqualStrings("me", try c.remote(a, "c", true));
    try T.expectEqualStrings("up", try c.remote(a, "c", false));
    try T.expectEqualStrings("origin", try c.remote(a, "d", true));
    try T.expectEqualStrings("only", try (Config{ .text = "remote.only.url\nU\x00" }).remote(a, "d", true));
    const near = Config{ .text = "remote.a.url\nhttps://h/o/r\x00remote.b.url\nhttps://h/o/r-docs\x00remote.c.url\nhttps://h/o/x\x00" };
    const alike = try near.alike(a, "https://h/o/r", "");
    try T.expectEqual(@as(usize, 1), alike.len);
    try T.expectEqualStrings("https://h/o/r-docs", alike[0]);
    try T.expectEqualStrings("M", (try c.get(a, "remote.", "me", ".url")).?);
}

test "the relay takes git's four requests for its repository and nothing else" {
    var shared = Shared{};
    const r = Relay{ .repo = .{ .host = "github.com", .path = "/o/r.git" }, .push = true, .pass = "", .login = "", .refused = "", .shared = &shared };
    try T.expectEqual(Ask{ .service = .push, .post = false }, r.askOf("GET http://github.com/o/r.git/info/refs?service=git-receive-pack HTTP/1.1").?);
    try T.expectEqual(Ask{ .service = .read, .post = true }, r.askOf("POST http://github.com/o/r.git/git-upload-pack HTTP/1.1").?);
    for ([_][]const u8{
        "GET http://github.com/o/r.git/git-upload-pack HTTP/1.1",
        "GET http://github.com/o/r.git/../x/info/refs?service=git-upload-pack HTTP/1.1",
        "GET http://github.com/o/r.git/info/refs?service=git-upload-pack&x HTTP/1.1",
        "POST http://github.com/o/r.git/info/lfs/objects/batch HTTP/1.1",
        "GET http://api.github.com/user HTTP/1.1",
        "GET http://evil.com/o/r.git/info/refs?service=git-upload-pack HTTP/1.1",
        "CONNECT github.com:443 HTTP/1.1",
        "GET /o/r.git/info/refs?service=git-upload-pack HTTP/1.1",
        "GET",
        "",
    }) |l| try T.expectEqual(@as(?Ask, null), r.askOf(l));
    try T.expectEqualStrings("/o/r.git-other", r.askOf("GET http://github.com/o/r.git-other/info/refs?service=git-upload-pack HTTP/1.1").?.other);
    try T.expect(!r.addsDotGit("https://github.com/o/new.git/info/refs?service=git-upload-pack"));
    const bare = Relay{ .repo = .{ .host = "gitlab.com", .path = "/o/r" }, .push = true, .pass = "", .login = "", .refused = "", .shared = &shared };
    try T.expect(bare.addsDotGit("https://gitlab.com/o/r.git/info/refs?service=git-upload-pack"));
    try T.expect(bare.addsDotGit("/o/r.git/info/refs?service=git-upload-pack"));
    try T.expect(!bare.addsDotGit("https://evil.com/o/r.git/info/refs?service=git-upload-pack"));
}

test "upstreamUnsaved: a push that went through and only did not save its upstream" {
    try T.expect(upstreamUnsaved(" * [new branch] b -> b\nerror: could not write config file .git/config: Device or resource busy\nbranch 'b' set up to track 'origin/b'.\n"));
    try T.expect(upstreamUnsaved(" * [new branch] b -> b\nerror: file .git/config unwritable: Read-only file system\nbranch 'b' set up to track 'origin/b'.\n"));
    try T.expect(!upstreamUnsaved("error: file AGENTS.md unwritable: Read-only file system\nbranch 'b' set up to track 'origin/b'.\n"));
    try T.expect(!upstreamUnsaved("error: could not write config file .git/config: Device or resource busy\n"));
    try T.expect(!upstreamUnsaved("error: unable to unlink old 'AGENTS.md': Device or resource busy\nerror: could not write config file .git/config: Device or resource busy\nbranch 'b' set up to track 'origin/b'.\n"));
}
