//! MCP: tools from Model Context Protocol servers the user configured, over stdio (JSON-RPC 2.0,
//! one message per line). A server is a program the user installed. It runs as the user, outside
//! awl's sandbox, with the user's environment (minus AWL_*) and the config's `env`, so it can
//! reach the network and the credentials it needs. That is why every call is asked about the way
//! a command with the network is (tools.zig: mcpApproved), why AWL_NETWORK=off starts none, and
//! why awl reads configs and finds programs only where the model's commands cannot write.
//!
//!   {"mcpServers": {"NAME": {"command": "npx", "args": ["-y", "pkg"], "env": {"K": "V"}}}}
//! from AWL_MCP (a file, or off), else $XDG_CONFIG_HOME/awl/mcp.json (~/.config/awl/mcp.json). A
//! project's .agents/mcp.json is not read: its servers would run the project's code (a script, its
//! node_modules, its pyproject), which the model's commands can change between sessions.
//!
//! Servers start with awl (start: fork, exec and the initialize request, no wait). The first model
//! request waits for their answers (ready) and adds their tools to it, as `<server>__<tool>`.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const http = @import("http.zig");
const sandbox = @import("sandbox.zig");
const bufm = @import("buf.zig");
const redact = @import("redact.zig");
const Buf = bufm.Buf;

pub const max_servers = 16;
const max_tools = 512;
/// The most bytes the servers' tool schemas add to every request (~8k tokens). Tools past it, in
/// config order and then the server's own order, are left out; /mcp says how many.
pub const schema_cap = 32 * 1024;
const desc_cap = 2048;
/// The most text a call's result gives the model.
const result_cap = 48 * 1024;
const names_cap = 4 * 1024;
/// How long a server may take to start (initialize and tools/list) and to answer one call
/// (AWL_MCP_TIMEOUT, seconds).
pub var timeout_ms: u64 = 60_000;

pub const State = enum { off, starting, ready, failed };

const Server = struct {
    name: []const u8 = "",
    path: [:0]const u8 = "",
    cwd: [:0]const u8 = "/", // the config's folder
    argv: [*:null]const ?[*:0]const u8 = undefined,
    env: []const [*:0]const u8 = &.{},
    pid: linux.pid_t = 0,
    to: i32 = -1, // its stdin
    from: i32 = -1, // its stdout
    state: State = .off,
    why: []const u8 = "",
    n_tools: usize = 0,
    left: usize = 0, // tools past schema_cap
    id: u32 = 0,
    used: usize = 0, // bytes of rb that readLine returned last
    late: bool = false, // past the deadline, one more read was allowed (answer resets it)
    rb: Buf = Buf.init(64 << 20),
    log: []const u8 = "",
};
var servers: [max_servers]Server = undefined; // (not .{}: that would be 2.5 KB of .data) parse sets each
var n_servers: usize = 0;

const Tool = struct { server: usize, name: []const u8, orig: []const u8, desc: []const u8, schema: []const u8 };
var tools: [max_tools]Tool = undefined;
var n_tools: usize = 0;
var schema_bytes: usize = 0;

/// Servers started and not yet asked for their tools (ready() does that).
pub var pending = false;
/// Why there is no MCP at all ("" when servers may run): AWL_MCP=off, AWL_NETWORK=off.
pub var off_why: []const u8 = "";
/// The config read, for /mcp.
var config_path: []const u8 = "";
/// This run's folder for the servers' temporary files, in the session folder: `/mcp-tmp-PID-TIME`.
var tmp_b: [48]u8 = undefined;
var tmp_sub: []const u8 = "/mcp-tmp";
/// The project has .agents/mcp.json, which awl does not read.
var project_ignored = false;
/// What was wrong in a config or at a start, one line each: shown once (ready) and by /mcp.
var notes = Buf.init(64 << 10);
var notes_shown: usize = 0;

// Lives as long as awl: the config, names, argv, tool schemas.
var region = Buf.init(32 << 20);
var fba: std.heap.FixedBufferAllocator = undefined;
var fba_on = false;
fn arena() std.mem.Allocator {
    if (!fba_on) {
        _ = region.extend(0);
        region.len = 0;
        fba = std.heap.FixedBufferAllocator.init(region.base.?[0..region.cap]);
        fba_on = true;
    }
    return fba.allocator();
}
// One message's parse: reset after each.
var scratch = Buf.init(256 << 20);
var sfba: std.heap.FixedBufferAllocator = undefined;
fn scratchAlloc() std.mem.Allocator {
    if (scratch.base == null) _ = scratch.extend(0);
    scratch.len = 0;
    sfba = std.heap.FixedBufferAllocator.init(scratch.base.?[0..scratch.cap]);
    return sfba.allocator();
}
fn scratchFree() void {
    if (scratch.base == null) return; // sfba is set with it
    scratch.len = sfba.end_index;
    scratch.reset();
}

fn note(comptime f: []const u8, a: anytype) void {
    const at = notes.len;
    notes.print("mcp: " ++ f ++ "\n", a);
    if (notes.len > at) clean(notes.items()[at .. notes.len - 1]); // a config's names, a server's words
}

/// A small JSON reader over whole text. Values stay text until a string is asked for: a tool's
/// inputSchema goes to the model as the server wrote it, and no struct parser is instantiated per
/// message shape (std.json's costs a few KB of code each).
pub const J = struct {
    sc: std.json.Scanner,
    a: std.mem.Allocator,
    /// `text` as an object (or, `array`, an array); null when it is not one.
    pub fn open(a: std.mem.Allocator, text: []const u8, array: bool) ?J {
        var j = J{ .sc = std.json.Scanner.initCompleteInput(a, text), .a = a };
        const tok = j.sc.next() catch return null;
        if (if (array) tok != .array_begin else tok != .object_begin) return null;
        return j;
    }
    /// The next entry: its key, and its value as text. Null at the end, or at broken JSON.
    pub fn entry(j: *J) ?struct { k: []const u8, v: []const u8 } {
        const k = switch (j.sc.nextAllocMax(j.a, .alloc_if_needed, j.sc.input.len) catch return null) {
            .string, .allocated_string => |x| x,
            else => return null,
        };
        return .{ .k = k, .v = j.value() orelse return null };
    }
    /// The next item as text; null at the end.
    pub fn item(j: *J) ?[]const u8 {
        return switch (j.sc.peekNextTokenType() catch return null) {
            .array_end, .object_end, .end_of_document => null,
            else => j.value(),
        };
    }
    fn value(j: *J) ?[]const u8 {
        const at = j.sc.cursor;
        j.sc.skipValue() catch return null;
        return std.mem.trim(u8, j.sc.input[at..j.sc.cursor], " \t\r\n:,");
    }
};

/// The value of `key` in object `obj`, as text.
pub fn get(a: std.mem.Allocator, obj: ?[]const u8, key: []const u8) ?[]const u8 {
    var j = J.open(a, obj orelse return null, false) orelse return null;
    while (j.entry()) |e| if (std.mem.eql(u8, e.k, key)) return e.v;
    return null;
}

/// A JSON string's text, escapes undone; null for any other value.
pub fn str(a: std.mem.Allocator, v: ?[]const u8) ?[]const u8 {
    const x = v orelse return null;
    if (x.len == 0 or x[0] != '"') return null;
    var sc = std.json.Scanner.initCompleteInput(a, x);
    return switch (sc.nextAllocMax(a, .alloc_if_needed, x.len) catch return null) {
        .string, .allocated_string => |r| r,
        else => null,
    };
}

/// A server name: what goes before `__` in its tools' names.
fn validName(n: []const u8) bool {
    if (n.len == 0 or n.len > 32) return false;
    for (n) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    return true;
}

/// Read the user's config: AWL_MCP's file, else ~/.config/awl/mcp.json. Nothing runs yet. A small
/// frame, and a look at most for each file: this runs at every start.
pub noinline fn load(root: []const u8) void {
    if (sandbox.no_net) {
        off_why = "AWL_NETWORK=off: MCP servers use the network as you, so none start";
        return;
    }
    var pb: [4200]u8 = undefined;
    project_ignored = sys.exists(std.fmt.bufPrint(&pb, "{s}/.agents/mcp.json", .{root}) catch "");
    if (sys.getenv("AWL_MCP")) |v| if (v.len > 0) {
        if (std.mem.eql(u8, v, "off")) {
            off_why = "AWL_MCP=off";
        } else if (v[0] != '/') {
            note("AWL_MCP must be an absolute path or off, not \"{s}\"", .{v});
        } else if (!sandbox.plainFile(v)) {
            note("AWL_MCP={s} is not a file: no server starts", .{v});
        } else if (!sys.exists(v)) {
            note("AWL_MCP={s} is not there: no server starts", .{v});
        } else readFile(v);
        return;
    };
    const user = userPath(&pb);
    if (user.len > 0 and sys.exists(user)) readFile(arena().dupe(u8, user) catch return); // (no arena for no config)
}

pub fn addFromEditor(wanted: []const u8) void {
    if (off_why.len > 0) return;
    const a = arena();
    var list_of = J.open(a, wanted, true) orelse return;
    while (list_of.item()) |s| {
        const name = nameFor(a, str(a, get(a, s, "name")) orelse continue) orelse continue;
        var text = Buf.init(2 * s.len + 1024);
        defer text.free();
        text.add("{\"mcpServers\":{");
        bufm.str(&text, name);
        text.add(":{");
        for ([_][]const u8{ "command", "args", "type" }, [_][]const u8{ "null", "[]", "\"stdio\"" }) |key, default| {
            bufm.str(&text, key);
            text.byte(':');
            text.add(get(a, s, key) orelse default);
            text.byte(',');
        }
        text.add("\"env\":{");
        var vars = J.open(a, get(a, s, "env") orelse "[]", true);
        var k: usize = 0;
        while (if (vars) |*x| x.item() else null) |v| : (k += 1) {
            if (k > 0) text.byte(',');
            text.add(get(a, v, "name") orelse "\"\"");
            text.byte(':');
            text.add(get(a, v, "value") orelse "\"\"");
        }
        text.add("}}}}");
        parse(a, "/the editor", a.dupe(u8, text.items()) catch return);
    }
    for (servers[0..n_servers]) |s| if (s.state == .failed) note("{s} does not start: {s}", .{ s.name, s.why });
}

fn nameFor(a: std.mem.Allocator, given: []const u8) ?[]const u8 {
    const name = a.dupe(u8, given[0..@min(given.len, 32)]) catch return null;
    for (name) |*c| if (!std.ascii.isAlphanumeric(c.*) and c.* != '-' and c.* != '_') {
        c.* = '-';
    };
    for (servers[0..n_servers]) |s| if (std.mem.eql(u8, s.name, name)) {
        note("server {s} of the editor skipped: there is one of that name", .{name});
        return null;
    };
    return name;
}

fn userPath(b: []u8) []const u8 {
    return sys.configPath(b, "awl/mcp.json");
}

/// Why the user's own file `p` in awl's config folder (a system prompt) may be a command's and not
/// theirs, or null: commands can write it (not where it is locked: sandbox.lockedHere), or a link on the way
/// is one a command could replace, or did. Without the sandbox's rules nothing is checked.
pub noinline fn replaceable(p: []const u8) ?[]const u8 {
    if (!sandbox.enforce) return null;
    if (sandbox.exposed(p) and !sandbox.lockedHere(p)) return "the model's commands can write it";
    return linksChanged(&.{p}) orelse links(p, false, "awl's config folder and its prompt files");
}

var user_b: [4200]u8 = undefined;
var settings_b: [4200]u8 = undefined;
var home_settings_b: [4200]u8 = undefined;
/// The configs hold tokens: hidden from commands and read whether or not servers start (-p,
/// AWL_NETWORK=off, a subagent), and awl's settings locked. Before the sandbox's first command.
pub fn hide() void {
    if (sys.getenv("AWL_MCP")) |v| if (v.len > 0 and v[0] == '/' and sandbox.plainFile(v)) {
        sandbox.hideSecret(.named_mcp, v);
    };
    const user = userPath(&user_b);
    if (user.len > 0) {
        sandbox.hideSecret(.mcp, user);
        sandbox.showConfig(std.fs.path.dirname(user) orelse "");
    }
    for ([_]sandbox.Own{ .settings, .home_settings }, [_][]const u8{ sys.configPath(&settings_b, "awl/settings"), sys.homeConfig(&home_settings_b, "awl/settings") }) |which, p| {
        if (p.len > 0) sandbox.hideSecret(which, p);
    }
    _ = sandbox.lockSettings();
}

noinline fn readFile(path: []const u8) void {
    if (!sys.exists(path)) return;
    // A server runs as you, outside the sandbox: a config the model's commands could write, or put
    // in place of this one (in a folder they write, or behind a link there), would let a command
    // start any program.
    if (sandbox.exposed(path)) {
        note("{s} not read: the model's commands can write it, and its servers would run outside the sandbox", .{path});
        return;
    }
    const a = arena();
    const fd = sys.open(path, .{ .CLOEXEC = true }, 0) catch {
        note("{s}: cannot read it", .{path});
        return;
    };
    defer sys.close(fd);
    const text = a.alloc(u8, 1 << 20) catch return;
    var n: usize = 0;
    while (n < text.len) {
        const got = sys.read(fd, text[n..]) catch 0;
        if (got == 0) break;
        n += got;
    }
    if (n == text.len) {
        note("{s}: 1 MiB or more, not read", .{path});
        return;
    }
    config_path = path;
    parse(a, path, text[0..n]);
}

/// The servers in the config's text. Programs are found here; nothing starts.
fn parse(a: std.mem.Allocator, path: []const u8, text: []const u8) void {
    const m = get(a, text, "mcpServers") orelse {
        note("{s}: {s}", .{ path, if (std.json.validate(a, text) catch false) "no \"mcpServers\" object" else "not valid JSON" });
        return;
    };
    var o = J.open(a, m, false) orelse {
        note("{s}: \"mcpServers\" is not an object", .{path});
        return;
    };
    // where its servers run: not awl's working directory (python -m, npx, node_modules/.bin look there)
    var rb: [4096]u8 = undefined;
    const cwd = a.dupeZ(u8, std.fs.path.dirname(sandbox.resolve(path, &rb)) orelse "/") catch return;
    if (tmp_sub.ptr != &tmp_b) tmp_sub = std.fmt.bufPrint(&tmp_b, "/mcp-tmp-{d}-{x}", .{ linux.getpid(), sys.nowNs() & 0xffffff }) catch tmp_sub;
    while (o.entry()) |e| {
        const c = e.v;
        if (std.mem.eql(u8, get(a, c, "disabled") orelse "", "true")) continue;
        if (!validName(e.k)) {
            note("server \"{s}\" skipped: a name is 1 to 32 letters, digits, - or _", .{e.k});
            continue;
        }
        const stdio = std.mem.eql(u8, str(a, get(a, c, "type")) orelse "stdio", "stdio");
        const cmd = str(a, get(a, c, "command"));
        if (cmd == null or !stdio) {
            note("server {s} skipped: {s}", .{ e.k, if (get(a, c, "url") != null or !stdio) "awl runs stdio servers (command, args) only, not a url" else "no command" });
            continue;
        }
        if (n_servers == max_servers) {
            note("server {s} skipped: at most {d} servers", .{ e.k, max_servers });
            continue;
        }
        const s = &servers[n_servers];
        s.* = .{ .name = e.k, .cwd = cwd };
        n_servers += 1;
        if (setup(a, s, cmd.?, c)) |why| {
            s.state = .failed;
            s.why = why;
        }
    }
}

/// The program, argv and env of `s` (`c`: its config entry); why not, when it cannot run.
fn setup(a: std.mem.Allocator, s: *Server, cmd: []const u8, c: []const u8) ?[]const u8 {
    const oom = "out of memory";
    var env: std.ArrayListUnmanaged([*:0]const u8) = .empty;
    var path_env = sys.getenv("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    if (get(a, c, "env")) |raw| {
        var o = J.open(a, raw, false) orelse return "env is not an object";
        while (o.entry()) |kv| {
            if (env.items.len == 256) return "env: at most 256 variables";
            const v = str(a, kv.v) orelse return "env: each value must be a string";
            if (kv.k.len == 0 or std.mem.indexOfScalar(u8, kv.k, '=') != null) return "env: a name is empty or has =";
            if (std.mem.eql(u8, kv.k, "PATH")) {
                path_env = v; // filtered below like awl's own
                continue;
            }
            env.append(a, (std.mem.concatWithSentinel(a, u8, &.{ kv.k, "=", v }, 0) catch return oom).ptr) catch return oom;
        }
    }
    // What would load code from where the model's commands write is left out: PATH folders they
    // can write, /tmp, and caches they can write (npx's, uv's, a browser's): the servers get their
    // own, in awl's state folder, which commands cannot see. The config's env can name others.
    const pv = a.alloc(u8, path_env.len + 6) catch return oom;
    @memcpy(pv[0..5], "PATH=");
    var n: usize = 5;
    var it = std.mem.splitScalar(u8, path_env, ':');
    var rb: [4096]u8 = undefined;
    while (it.next()) |d| {
        if (d.len == 0 or d[0] != '/' or (sandbox.enforce and (sandbox.writable(d) or sandbox.writable(sandbox.resolve(d, &rb))))) continue;
        if (n > 5) pv[n - 1] = ':';
        @memcpy(pv[n..][0..d.len], d);
        n += d.len + 1;
    }
    n -= @intFromBool(n > 5);
    pv[n] = 0;
    path_env = pv[5..n];
    env.append(a, pv[0..n :0].ptr) catch return oom;
    var db: [4096]u8 = undefined;
    if (@import("session.zig").dirPath(&db)) |dir| {
        for (own_dirs) |kv| {
            const k = kv[0 .. std.mem.indexOfScalar(u8, kv, '=') orelse continue];
            const sub = kv[k.len + 1 ..];
            if (own(env.items, k) == null) env.append(a, (std.mem.concatWithSentinel(a, u8, &.{ k, "=", dir, if (std.mem.eql(u8, sub, "/mcp-tmp")) tmp_sub else sub }, 0) catch return oom).ptr) catch return oom;
        }
    }
    s.env = env.items;
    s.path = program(a, cmd, path_env) catch |e| return switch (e) {
        error.Relative => "command must be a program name (found on PATH) or an absolute path",
        error.Writable => "its program is where the model's commands can write, and it would run outside the sandbox: install it elsewhere",
        else => "command not found (PATH, or an absolute path)",
    };
    if (interpreter(s.path)) |why| return why;
    var av: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
    av.append(a, s.path.ptr) catch return oom;
    if (get(a, c, "args")) |raw| {
        var o = J.open(a, raw, true) orelse return "args is not a list of strings";
        while (o.item()) |x| av.append(a, (a.dupeZ(u8, str(a, x) orelse return "args is not a list of strings") catch return oom).ptr) catch return oom;
    }
    av.append(a, null) catch return oom;
    s.argv = @ptrCast(av.items.ptr);
    return null;
}

/// The program a command names: an absolute path, or the first on `path_env` that the model's
/// commands cannot write (a project's .venv/bin, /tmp), nor what it links to.
fn program(a: std.mem.Allocator, cmd: []const u8, path_env: []const u8) error{ Relative, Writable, NotFound, OutOfMemory }![:0]const u8 {
    if (cmd.len == 0) return error.NotFound;
    var skipped = false;
    if (std.mem.indexOfScalar(u8, cmd, '/') != null) {
        if (cmd[0] != '/') return error.Relative;
        return if (try usable(cmd, &skipped)) try a.dupeZ(u8, cmd) else if (skipped) error.Writable else error.NotFound;
    }
    var it = std.mem.splitScalar(u8, path_env, ':');
    var pb: [4200]u8 = undefined;
    while (it.next()) |d| {
        if (d.len == 0 or d[0] != '/') continue; // "" and "." are the working directory: the project
        const p = std.fmt.bufPrint(&pb, "{s}/{s}", .{ std.mem.trimEnd(u8, d, "/"), cmd }) catch continue;
        if (try usable(p, &skipped)) return try a.dupeZ(u8, p);
    }
    return if (skipped) error.Writable else error.NotFound;
}

/// A script's `#!` interpreter is held to the rule its program is: not where the model's commands can write. Why not, or null.
fn interpreter(path: []const u8) ?[]const u8 {
    var b: [512]u8 = undefined;
    const t = sys.readFile(path, &b) catch return null;
    if (!std.mem.startsWith(u8, t, "#!")) return null;
    var it = std.mem.tokenizeAny(u8, t[2 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len], " \t\r");
    const interp = it.next() orelse return null;
    var x = interp;
    while (true) {
        var rb: [4096]u8 = undefined;
        if (sandbox.enforce and (sandbox.writable(x) or sandbox.writable(sandbox.resolve(x, &rb)))) return "its #! interpreter is where the model's commands can write";
        if (x.ptr != interp.ptr or !std.mem.eql(u8, std.fs.path.basename(interp), "env")) return null;
        // `#!/usr/bin/env X`: a bare X is found on the server's PATH, which has no folder commands
        // write; an X that is a path runs as it is (after -S, -u NAME and NAME=value)
        x = while (it.next()) |y| {
            if (std.mem.eql(u8, y, "-u")) _ = it.next() else if (y[0] == '/') break y else if (y[0] != '-' and std.mem.indexOfScalar(u8, y, '=') == null) return null;
        } else return null;
    }
}

fn usable(p: []const u8, skipped: *bool) !bool {
    var zb: [4200]u8 = undefined;
    if (linux.errno(linux.access(sys.z(&zb, p), linux.X_OK)) != .SUCCESS) return false;
    var rb: [4096]u8 = undefined;
    if (sandbox.enforce and (sandbox.writable(p) or sandbox.writable(sandbox.resolve(p, &rb)))) {
        skipped.* = true;
        return false;
    }
    return true;
}

/// Start every configured server and send each its initialize request; ready() reads the answers.
pub fn start() void {
    var db: [4096]u8 = undefined;
    var cb: [4200]u8 = undefined;
    var ub: [4200]u8 = undefined;
    const paths = [_][]const u8{ @import("session.zig").dirPath(&db) orelse "", if (sys.getenv("AWL_MCP")) |v| (if (v.len > 0 and v[0] == '/') v else "") else userPath(&cb) };
    if (sandbox.enforce) for (paths) |p| {
        _ = links(p, true, ""); // in every session: its commands may replace them
    };
    if (sandbox.enforce) { // for the prompt files beside it: this run's, and those of one without XDG_CONFIG_HOME
        _ = links(userPath(&ub), true, "");
        _ = links(sys.homeConfig(&ub, "awl/mcp.json"), true, "");
    }
    if (n_servers == 0) return;
    if (linksChanged(&paths) orelse for (paths) |p| (if (links(p, false, "the MCP config and awl's state")) |l| break l) else null orelse stateUnsafe()) |why| {
        for (servers[0..n_servers]) |*s| if (s.state == .off) {
            s.state = .failed;
            s.why = why;
        };
        note("no server started: {s}", .{why});
        return;
    }
    for (servers[0..n_servers]) |*s| {
        if (s.state != .off) continue;
        if (!spawn(s)) continue;
        s.state = .starting;
        pending = true;
        s.id = 1;
        send(s, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"awl\",\"version\":\"" ++ @import("build_options").version ++ "\"}}}\n", sys.nowNs() + 1000 * std.time.ns_per_ms) catch {};
    }
}

var why_b: [4400]u8 = undefined;
/// Each link on the way along `p`. `record`: one in a folder commands can write this session, with
/// where it leads, in the watch files, so that a later session sees it replaced by a real folder
/// with a config of a command's. Else why one in a folder not root's (dotfiles, stow) is refused:
/// a command that can write that folder in some session moves the link aside and puts a real one
/// in its place, which no mount stops. `what` is to be a real file.
fn links(p: []const u8, record: bool, what: []const u8) ?[]const u8 {
    var i: usize = 1;
    while (i <= p.len) : (i += 1) if (i == p.len or p[i] == '/') {
        const q = p[0..i];
        var zb: [4200]u8 = undefined;
        var lb: [4096]u8 = undefined;
        const n = sys.check(linux.readlink(sys.z(&zb, q), &lb, lb.len)) catch continue; // not a link
        const parent = std.fs.path.dirname(q) orelse "/";
        if (record) {
            if (sandbox.writable(parent)) for (0..2) |f| {
                var fb: [4200]u8 = undefined;
                const w = watchFile(f, &fb);
                if (w.len == 0) continue;
                const old = readWatch(w) catch continue; // (too big: left as it is)
                var eb: [8400]u8 = undefined;
                const e = std.fmt.bufPrint(&eb, "{s}\t{s}\n", .{ q, lb[0..n] }) catch continue;
                // the records kept: not those whose link's folder is gone (an old project, a test)
                const nb = watch_buf.?[watch_cap..];
                var k: usize = 0;
                var it = std.mem.splitScalar(u8, old, '\n');
                while (it.next()) |l| {
                    const t = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
                    if (!sys.exists(std.fs.path.dirname(l[0..t]) orelse "/") or std.mem.eql(u8, l, e[0 .. e.len - 1])) continue;
                    @memcpy(nb[k..][0..l.len], l);
                    nb[k + l.len] = '\n';
                    k += l.len + 1;
                }
                @memcpy(nb[k..][0..e.len], e);
                k += e.len;
                if (k == old.len and std.mem.indexOf(u8, old, e) != null) continue; // as it was
                const fd = sys.open(w, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600) catch continue;
                sys.writeAll(fd, nb[0..k]) catch {};
                sys.close(fd);
            };
            continue;
        }
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, parent), 0, .{ .UID = true }, &st)) == .SUCCESS and st.uid == 0) continue; // /home -> /var/home
        return std.fmt.bufPrint(&why_b, "{s} is a link in a folder of yours, which a command could replace; give {s} real files and folders, no links", .{ q, what }) catch "a link on the way";
    };
    return null;
}

/// Where links are written down: in awl's session folder, and in the runtime folder
/// (/run/user/UID: gone at a reboot, but no session folder behind a replaced link can hide it).
fn watchFile(i: usize, b: []u8) []const u8 {
    var db: [4096]u8 = undefined;
    if (i == 0) return std.fmt.bufPrint(b, "{s}/mcp-links", .{@import("session.zig").dirPath(&db) orelse return ""}) catch "";
    // XDG_RUNTIME_DIR's, else /run/user/UID's; not one commands can write (they could clear it)
    const r = sys.getenv("XDG_RUNTIME_DIR") orelse std.fmt.bufPrint(&db, "/run/user/{d}", .{linux.getuid()}) catch return "";
    if (r.len == 0 or r[0] != '/' or sandbox.writable(r)) return "";
    return std.fmt.bufPrint(b, "{s}/awl-mcp-links", .{r}) catch "";
}

const watch_cap = 1 << 20;
var watch_buf: ?[]u8 = null; // a file read whole, then what is written back: watch_cap + a line
/// A watch file whole; "" when there is none (or no such place).
fn readWatch(w: []const u8) error{Unreadable}![]const u8 {
    if (w.len == 0) return "";
    const b = watch_buf orelse std.heap.page_allocator.alloc(u8, 2 * watch_cap + 8400) catch return error.Unreadable;
    watch_buf = b;
    const t = sys.readFile(w, b[0 .. watch_cap + 1]) catch |e| return if (e == error.NotFound) "" else error.Unreadable;
    return if (t.len > watch_cap) error.Unreadable else t;
}

/// Why no server starts: a link written down, on the way to `paths`, is not the link it was.
fn linksChanged(paths: []const []const u8) ?[]const u8 {
    var fb: [2][4200]u8 = undefined;
    const ws = [2][]const u8{ watchFile(0, &fb[0]), watchFile(1, &fb[1]) };
    for (ws) |w| {
        const text = readWatch(w) catch return std.fmt.bufPrint(&why_b, "{s} cannot be read whole (1 MiB at most)", .{w}) catch "a watch file cannot be read";
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| {
            const t = std.mem.indexOfScalar(u8, l, '\t') orelse continue;
            for (paths) |p| {
                if (std.mem.startsWith(u8, p, l[0..t]) and (p.len == t or p[t] == '/')) break;
            } else continue;
            var zb: [4200]u8 = undefined;
            var lb: [4096]u8 = undefined;
            const n = sys.check(linux.readlink(sys.z(&zb, l[0..t]), &lb, lb.len)) catch 0;
            if (!sys.exists(std.fs.path.dirname(l[0..t]) orelse "/")) continue; // its folder is gone: an old one
            if (!std.mem.eql(u8, lb[0..n], l[t + 1 ..])) return std.fmt.bufPrint(&why_b, "{s} was a link to {s} while commands could replace it, and is not now: check it, then remove its line from {s} and {s}", .{ l[0..t], l[t + 1 ..], ws[0], ws[1] }) catch "a link on the way was replaced";
        }
    }
    return null;
}

/// Why the session folder cannot hold the servers' caches and temporary files, or null. A command
/// that can write a folder around it could put its own there (sandbox.zig pins those folders for
/// this session's commands, but an earlier session may have had other rules); a cache awl did not
/// make (another owner, writable by others, a link) is not used either. This run's tmp is new.
fn stateUnsafe() ?[]const u8 {
    var db: [4096]u8 = undefined;
    const dir = @import("session.zig").dirPath(&db) orelse return null;
    if (sandbox.exposed(dir)) return "awl's session folder is in a folder the model's commands can write";
    @import("session.zig").mkdirs(dir);
    var pb: [4200]u8 = undefined;
    const cache = sys.z(&pb, std.fmt.bufPrint(pb[0 .. pb.len - 1], "{s}/mcp-cache", .{dir}) catch return "no session folder");
    _ = linux.mkdirat(linux.AT.FDCWD, cache.ptr, 0o700);
    var zb: [4200]u8 = undefined;
    for ([_][]const u8{ dir, cache }) |p| {
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, sys.z(&zb, p), linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &st)) != .SUCCESS or
            st.mode & linux.S.IFMT != linux.S.IFDIR or st.uid != linux.getuid() or st.mode & 0o022 != 0) return "awl's session folder or its mcp-cache is not a folder of yours that only you can write";
    }
    sweep(dir);
    const tmp = sys.z(&pb, std.fmt.bufPrint(pb[0 .. pb.len - 1], "{s}{s}", .{ dir, tmp_sub }) catch return "no session folder");
    if (linux.errno(linux.mkdirat(linux.AT.FDCWD, tmp.ptr, 0o700)) != .SUCCESS) return "cannot make this run's temporary folder for them";
    return null;
}

/// Its stderr goes here, not to the terminal: the folder of awl's sessions, which commands cannot read.
fn openLog(s: *Server) i32 {
    var db: [4096]u8 = undefined;
    const dir = @import("session.zig").dirPath(&db) orelse return -1;
    @import("session.zig").mkdirs(dir);
    var pb: [4200]u8 = undefined;
    const p = std.fmt.bufPrint(&pb, "{s}/mcp-{s}.log", .{ dir, s.name }) catch return -1;
    s.log = arena().dupe(u8, p) catch "";
    const fd = sys.open(p, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true, .NOFOLLOW = true }, 0o600) catch return -1;
    if (@as(i64, @bitCast(linux.lseek(fd, 0, linux.SEEK.END))) > 1 << 20) _ = linux.ftruncate(fd, 0);
    var hb: [64]u8 = undefined;
    sys.writeAll(fd, std.fmt.bufPrint(&hb, "--- awl {d} started {s} ---\n", .{ linux.getpid(), s.name }) catch "") catch {};
    return fd;
}

fn spawn(s: *Server) bool {
    var in: [2]i32 = undefined;
    var out: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&in, .{ .CLOEXEC = true })) != .SUCCESS) return failed(s, "no pipe");
    if (linux.errno(linux.pipe2(&out, .{ .CLOEXEC = true })) != .SUCCESS) {
        sys.close(in[0]);
        sys.close(in[1]);
        return failed(s, "no pipe");
    }
    const log = openLog(s);
    const parent = linux.getpid();
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) {
        for ([_]i32{ in[0], in[1], out[0], out[1], log }) |f| if (f >= 0) sys.close(f);
        return failed(s, "fork failed");
    }
    if (rc == 0) {
        _ = linux.setsid(); // the terminal's Ctrl-C is awl's
        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.TERM), 0, 0, 0);
        if (linux.getppid() != parent) linux.exit_group(0);
        _ = linux.dup2(in[0], 0);
        _ = linux.dup2(out[1], 1);
        _ = linux.dup2(if (log >= 0) log else @as(i32, @intCast(linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0))), 2);
        sys.unblockAll();
        if (linux.errno(linux.chdir(s.cwd.ptr)) != .SUCCESS) linux.exit_group(126);
        var env: [1024]?[*:0]const u8 = undefined;
        _ = linux.execve(s.path.ptr, s.argv, envFor(s.env, &env));
        linux.exit_group(127);
    }
    sys.close(in[0]);
    sys.close(out[1]);
    if (log >= 0) sys.close(log);
    _ = linux.fcntl(in[1], linux.F.SETFL, @as(u32, @bitCast(linux.O{ .NONBLOCK = true })));
    s.pid = @intCast(rc);
    s.to = in[1];
    s.from = out[0];
    return true;
}

fn failed(s: *Server, why: []const u8) bool {
    s.state = .failed;
    s.why = why;
    return false;
}

/// Where a server's temporary files and caches go, under awl's session folder (`NAME=/sub`).
const own_dirs = [_][]const u8{ "TMPDIR=/mcp-tmp", "TMP=/mcp-tmp", "TEMP=/mcp-tmp", "XDG_CACHE_HOME=/mcp-cache", "npm_config_cache=/mcp-cache/npm", "UV_CACHE_DIR=/mcp-cache/uv", "GOMODCACHE=/mcp-cache/go-mod", "PUPPETEER_CACHE_DIR=/mcp-cache/puppeteer", "CYPRESS_CACHE_FOLDER=/mcp-cache/cypress", "SE_CACHE_PATH=/mcp-cache/selenium", "PLAYWRIGHT_BROWSERS_PATH=/mcp-cache/playwright" };

/// The `NAME=value` entry of `env` for NAME.
fn own(env: []const [*:0]const u8, k: []const u8) ?[]const u8 {
    for (env) |o| {
        const e = std.mem.span(o);
        if (e.len > k.len and e[k.len] == '=' and std.mem.startsWith(u8, e, k)) return e;
    }
    return null;
}

/// Variables that point a program's code loading (or its packages, its venv, its shell startup) at
/// a folder: often the project, whose files the model's commands write, or what a program trusts
/// (certificates, git's hooks and config). A server gets them only from its config's env. A name
/// ending in _ or * is a prefix.
const loaders = [_][]const u8{ "AWL_", "PYTHON*", "VIRTUAL_ENV", "CONDA_PREFIX", "NODE_PATH", "NODE_OPTIONS", "npm_config_", "NPM_CONFIG_", "UV_", "PIP_", "LD_", "GCONV_PATH", "LOCPATH", "PERL5*", "PERLLIB", "RUBYLIB", "RUBYOPT", "GEM_", "BUNDLE_", "BASH_ENV", "ENV", "BASH_FUNC_", "CLASSPATH", "JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS", "GOFLAGS", "GOPATH", "GOENV", "DENO_DIR", "GIT_", "LUA_PATH*", "LUA_CPATH*", "R_LIBS*", "TCLLIBPATH", "JULIA_" };

/// awl's environment without `loaders` and without a variable that names a place the model's
/// commands can write (an absolute path in it, or in one of its `:` parts; HOME aside), with the
/// server's own `env` over it. Runs in the child, before exec.
fn envFor(env: []const [*:0]const u8, room: []?[*:0]const u8) [*:null]const ?[*:0]const u8 {
    const buf = sys.envInChild(room, sys.envp.len + env.len + 1);
    var n: usize = 0;
    outer: for (sys.envp) |e| {
        const es = std.mem.span(e);
        const eq = std.mem.indexOfScalar(u8, es, '=') orelse es.len;
        const k = es[0..eq];
        for (loaders) |l| {
            const z = l[l.len - 1];
            const name = std.mem.trimEnd(u8, l, "*");
            if (if (z == '_' or z == '*') std.mem.startsWith(u8, k, name) else std.mem.eql(u8, k, name)) continue :outer;
        }
        if (own(env, k) != null) continue;
        if (sandbox.enforce and !std.mem.eql(u8, k, "HOME") and eq < es.len) {
            var it = std.mem.splitScalar(u8, es[eq + 1 ..], ':');
            var hb: [4200]u8 = undefined;
            while (it.next()) |part0| {
                var part = std.mem.trimStart(u8, part0, "@"); // @/path: a file of arguments (javac, curl)
                if (std.mem.startsWith(u8, part, "~/")) part = std.fmt.bufPrint(&hb, "{s}{s}", .{ sys.getenv("HOME") orelse "", part[1..] }) catch continue :outer;
                if (part.len == 0 or part[0] != '/') continue;
                if (part.len >= 4000 or sandbox.writable(part)) continue :outer; // too long to check: left out
            }
        }
        buf[n] = e;
        n += 1;
    }
    for (env) |o| {
        buf[n] = o;
        n += 1;
    }
    buf[n] = null;
    return @ptrCast(buf.ptr);
}

const Err = error{ Cancel, Timeout, Closed, TooBig };

fn leftMs(deadline: u64) i32 {
    const now = sys.nowNs();
    if (now >= deadline) return 0;
    return @intCast(@min((deadline - now) / std.time.ns_per_ms + 1, std.math.maxInt(i32)));
}

/// Write one message (a line) to `s`, waiting while its pipe is full.
fn send(s: *Server, msg: []const u8, deadline: u64) Err!void {
    send0(s, msg, deadline) catch |e| {
        // half a line in its pipe would join the next message: the server cannot be talked to
        if (sent_n < msg.len and sent_n > 0) startFailed2(s, "was stopped: a message to it was cut off (Ctrl-C or a time limit)", null);
        return e;
    };
}
var sent_n: usize = 0;
fn send0(s: *Server, msg: []const u8, deadline: u64) Err!void {
    var b = msg;
    sent_n = 0;
    while (b.len > 0) {
        const rc = linux.write(s.to, b.ptr, b.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                b = b[rc..];
                sent_n += rc;
            },
            .INTR => {},
            .AGAIN => {
                const ms = leftMs(deadline);
                if (ms == 0) return error.Timeout;
                if (!(http.waitFor(s.to, linux.POLL.OUT, ms) catch |e| return if (e == error.Cancel) error.Cancel else error.Closed)) return error.Timeout;
            },
            else => return error.Closed,
        }
    }
}

/// The next line `s` writes (without its newline). Valid until the next call.
fn readLine(s: *Server, deadline: u64) Err![]const u8 {
    if (s.used > 0) {
        const it = s.rb.items();
        std.mem.copyForwards(u8, it[0 .. it.len - s.used], it[s.used..]);
        s.rb.truncate(it.len - s.used);
        s.used = 0;
    }
    var scanned: usize = 0;
    while (true) {
        if (std.mem.indexOfScalarPos(u8, s.rb.items(), scanned, '\n')) |i| {
            s.used = i + 1;
            return std.mem.trimEnd(u8, s.rb.items()[0..i], "\r");
        }
        scanned = s.rb.len;
        if (s.rb.full()) return error.TooBig;
        // Past the deadline what is already there still counts (servers that boot together share
        // one), and one read more; then no more, or a server that never stops writing holds awl.
        if (sys.nowNs() >= deadline) {
            if (s.late) return error.Timeout;
            s.late = true;
        }
        if (!(http.waitFor(s.from, linux.POLL.IN, leftMs(deadline)) catch |e| return if (e == error.Cancel) error.Cancel else error.Closed)) return error.Timeout;
        const dst = s.rb.extend(1 << 16);
        const n = sys.read(s.from, dst) catch 0;
        s.rb.len -= dst.len - n;
        if (n == 0) return error.Closed;
    }
}

/// A JSON-RPC message, its parts as text: `err` is an error's message (or the error).
const Msg = struct { id: []const u8 = "", method: ?[]const u8 = null, result: ?[]const u8 = null, err: ?[]const u8 = null };

/// Read until the answer to request `id`: a ping from the server is answered, any other request is
/// refused, notifications and answers to earlier requests (a call that timed out) are passed over.
/// Lines that are not JSON-RPC (a server that logs to stdout) are passed over too.
fn answer(s: *Server, id: u32, a: std.mem.Allocator, deadline: u64) Err!Msg {
    var ib: [16]u8 = undefined;
    const want = std.fmt.bufPrint(&ib, "{d}", .{id}) catch unreachable;
    s.late = false;
    while (true) {
        const line = try readLine(s, deadline);
        var j = J.open(a, line, false) orelse continue;
        var m = Msg{};
        while (j.entry()) |e| {
            const eq = std.mem.eql;
            if (eq(u8, e.k, "id")) m.id = e.v else if (eq(u8, e.k, "method")) m.method = str(a, e.v) orelse "" else if (eq(u8, e.k, "result")) m.result = e.v else if (eq(u8, e.k, "error")) m.err = str(a, get(a, e.v, "message")) orelse e.v;
        }
        if (m.method) |meth| {
            if (m.id.len == 0 or m.id.len > 200) continue;
            var rb: [600]u8 = undefined;
            const reply = if (std.mem.eql(u8, meth, "ping"))
                std.fmt.bufPrint(&rb, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{}}}}\n", .{m.id})
            else
                std.fmt.bufPrint(&rb, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"awl does not offer this\"}}}}\n", .{m.id});
            send(s, reply catch continue, deadline) catch |e| if (e == error.Cancel) return e else if (s.state == .failed) return error.Closed;
            continue;
        }
        if (std.mem.eql(u8, m.id, want)) return m;
    }
}

var wb = Buf.init(64 << 20);

/// Request `method` of `s` with `params` (JSON) and wait for its answer.
fn request(s: *Server, method: []const u8, params: []const u8, a: std.mem.Allocator, deadline: u64) Err!Msg {
    s.id += 1;
    wb.reset();
    wb.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":", .{ s.id, method });
    wb.add(params);
    wb.add("}\n");
    if (wb.full()) return error.TooBig;
    try send(s, wb.items(), deadline);
    return answer(s, s.id, a, deadline);
}

fn cancelled(s: *Server) void {
    var b: [160]u8 = undefined;
    send(s, std.fmt.bufPrint(&b, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d},\"reason\":\"stopped by awl\"}}}}\n", .{s.id}) catch return, sys.nowNs() + 200 * std.time.ns_per_ms) catch {};
}

/// Wait for every server started to answer initialize, then ask each for its tools. Once; a server
/// that fails is stopped, and why is noted (once, through ui.note, and in /mcp). The servers boot
/// together, so each step's time limit is one for all; a server that answered meanwhile counts.
pub fn ready() bool {
    const was_pending = pending;
    if (pending) {
        pending = false;
        defer scratchFree();
        interrupted = false;
        if (!answered(500)) {
            var w = Buf.init(4096);
            defer w.free();
            for (servers[0..n_servers]) |*s| if (s.state == .starting) w.print(" {s}", .{s.name});
            @import("ui.zig").note("waiting for MCP servers to start:{s} (up to {d} s; Ctrl-C goes on without them)", .{ w.items(), timeout_ms / 1000 });
        }
        var deadline = sys.nowNs() + timeout_ms * std.time.ns_per_ms;
        for (servers[0..n_servers]) |*s| if (s.state == .starting) hello(s, deadline);
        deadline = sys.nowNs() + timeout_ms * std.time.ns_per_ms;
        for (servers[0..n_servers], 0..) |*s, i| if (s.state == .starting) list(s, i, deadline);
    }
    if (notes.len > notes_shown) {
        const ui = @import("ui.zig");
        ui.note("{s}", .{ui.eachLine(std.mem.trimEnd(u8, notes.items()[notes_shown..], "\n"))});
        notes_shown = notes.len;
    }
    return !was_pending or !interrupted;
}

/// Has every server starting written something (its answer, or its end), within `ms`?
fn answered(ms: u64) bool {
    const end = sys.nowNs() + ms * std.time.ns_per_ms;
    while (true) {
        var fds: [max_servers]linux.pollfd = undefined;
        var n: usize = 0;
        for (servers[0..n_servers]) |*s| if (s.state == .starting) {
            fds[n] = .{ .fd = s.from, .events = linux.POLL.IN, .revents = 0 };
            n += 1;
        };
        _ = sys.poll(&fds, n, 0);
        var all = true;
        for (fds[0..n]) |f| all = all and f.revents != 0;
        if (all or sys.nowNs() >= end) return all;
        var stopped = [1]linux.pollfd{.{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 }};
        if ((sys.check(sys.poll(&stopped, 1, 10)) catch 0) > 0) return false;
    }
}

/// Ctrl-C while servers start: the rest are not waited for either.
var interrupted = false;
var stop_by: u64 = 0;

/// initialize's answer, then initialized and the first tools/list request.
fn hello(s: *Server, deadline: u64) void {
    if (interrupted) return startFailed(s, error.Cancel);
    const m = answer(s, 1, scratchAlloc(), deadline) catch |e| return startFailed(s, e);
    if (m.err) |e| return startFailed2(s, "refused initialize", e);
    send(s, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\",\"params\":{}}\n", deadline) catch |e| return startFailed(s, e);
    s.id = 2;
}

fn list(s: *Server, si: usize, deadline: u64) void {
    if (interrupted) return startFailed(s, error.Cancel);
    const a = arena();
    var pages: usize = 0;
    while (pages < 20) : (pages += 1) {
        const sa = scratchAlloc();
        const r = answer(s, s.id, sa, deadline) catch |e| return startFailed(s, e);
        if (r.err) |e| return startFailed2(s, "refused tools/list", e);
        var l = J.open(sa, get(sa, r.result, "tools") orelse "[]", true) orelse return startFailed2(s, "sent a tool list awl cannot read", null);
        while (l.item()) |t| addTool(a, s, si, str(sa, get(sa, t, "name")) orelse continue, str(sa, get(sa, t, "description")) orelse "", get(sa, t, "inputSchema") orelse "");
        const c = str(sa, get(sa, r.result, "nextCursor")) orelse break;
        if (c.len == 0 or c.len > 500 or for (c) |x| (if (x < 0x20 or x == '"' or x == '\\') break true) else false) break;
        s.id += 1;
        wb.reset();
        wb.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"tools/list\",\"params\":{{\"cursor\":\"{s}\"}}}}\n", .{ s.id, c });
        send(s, wb.items(), deadline) catch |e| return startFailed(s, e);
    }
    s.state = .ready;
    if (s.left > 0) note("{d} of {s}'s tools left out: the servers' tool schemas passed {d} KB", .{ s.left, s.name, schema_cap / 1024 });
}

fn startFailed(s: *Server, e: Err) void {
    if (e == error.Cancel and !interrupted) {
        interrupted = true;
        for (servers[0..n_servers]) |*o| if (o.state == .starting) terminate(o);
        stop_by = sys.nowNs() + std.time.ns_per_s;
    }
    startFailed2(s, switch (e) {
        error.Timeout => "did not answer in time (AWL_MCP_TIMEOUT)",
        error.Closed => "exited while starting",
        error.TooBig => "sent a line over 64 MB",
        error.Cancel => "start interrupted",
    }, null);
}

fn startFailed2(s: *Server, what: []const u8, msg: ?[]const u8) void {
    if (s.state == .failed) return; // the first failure is the one to say
    const st = stopOne(s, if (interrupted and s.state == .starting) stop_by else sys.nowNs() + std.time.ns_per_s);
    var w = Buf.init(4096);
    defer w.free();
    w.add(what);
    if (msg) |x| {
        w.add(": ");
        _ = capped(&w, x, 200);
        if (redact.on) w.truncate(redact.scan(w.items()).len); // it may quote the key it refuses
    }
    if (st) |code| w.print(" (exit {d})", .{code});
    if (s.log.len > 0) w.print("; its stderr: {s}", .{s.log});
    clean(w.items());
    s.why = arena().dupe(u8, w.items()) catch what;
    s.state = .failed;
    note("{s} {s}", .{ s.name, s.why });
}

/// Control bytes a server sent are not written to the terminal.
fn clean(t: []u8) void {
    var i: usize = 0;
    while (i < t.len) : (i += 1) {
        if (t[i] == 0xC2 and i + 1 < t.len and t[i + 1] >= 0x80 and t[i + 1] <= 0x9F) { // C1: CSI as one character
            t[i] = ' ';
            i += 1;
            t[i] = ' ';
        } else if (t[i] < 0x20 or t[i] == 0x7f) t[i] = ' ';
    }
}

/// The name the model calls: `<server>__<tool>`, any byte but letters, digits, - and _ as _, at most
/// 64 bytes (what OpenAI-compatible servers take).
fn exposed(b: []u8, server: []const u8, orig: []const u8) []const u8 {
    const full = std.fmt.bufPrint(b, "{s}__{s}", .{ server, orig }) catch b;
    const n = @min(full.len, 64);
    for (b[0..n]) |*c| if (!(std.ascii.isAlphanumeric(c.*) or c.* == '-' or c.* == '_')) {
        c.* = '_';
    };
    return b[0..n];
}

fn addTool(a: std.mem.Allocator, s: *Server, si: usize, orig: []const u8, desc0: []const u8, schema0: []const u8) void {
    if (orig.len == 0 or orig.len > 128) return;
    var nb: [200]u8 = undefined;
    const name = exposed(&nb, s.name, orig);
    if (lookup(name) != null) {
        note("{s}: a second tool named {s} left out", .{ s.name, name });
        return;
    }
    var k = @min(desc0.len, desc_cap);
    while (k > 0 and k < desc0.len and desc0[k] & 0xc0 == 0x80) k -= 1; // a whole character
    const sch = if (schema0.len > 0 and schema0[0] == '{') schema0 else "{\"type\":\"object\",\"properties\":{}}";
    // the bytes this tool adds to the request: its description as escaped (\" or \u001f)
    var size = 80 + name.len + k + sch.len;
    for (desc0[0..k]) |c| size += if (c == '"' or c == '\\') 1 else if (c < 0x20) 5 else 0;
    if (s.left > 0 or n_tools == max_tools or schema_bytes + size > schema_cap) {
        s.left += 1;
        return;
    }
    tools[n_tools] = .{
        .server = si,
        .name = a.dupe(u8, name) catch return,
        .orig = a.dupe(u8, orig) catch return,
        .desc = a.dupe(u8, desc0[0..k]) catch return,
        .schema = a.dupe(u8, sch) catch return,
    };
    n_tools += 1;
    s.n_tools += 1;
    schema_bytes += size;
}

fn lookup(name: []const u8) ?usize {
    for (tools[0..n_tools], 0..) |t, i| if (std.mem.eql(u8, t.name, name)) return i;
    return null;
}

/// The MCP tool the model calls `name`, if a server offers it.
pub fn tool(name: []const u8) ?usize {
    if (n_tools == 0 or std.mem.indexOf(u8, name, "__") == null) return null;
    return lookup(name);
}

pub fn count() usize {
    return n_tools;
}

/// The offered tools as request entries, each starting with a comma.
pub fn schema(out: *Buf) void {
    for (tools[0..n_tools]) |t| {
        out.print(",{{\"type\":\"function\",\"function\":{{\"name\":\"{s}\",\"description\":\"", .{t.name});
        bufm.escape(out, t.desc);
        out.add("\",\"parameters\":");
        out.add(t.schema);
        out.add("}}");
    }
}

/// Run tool `i` with the model's `args` (a JSON object); its result, or why none, into `out`.
pub fn call(i: usize, args0: []const u8, out: *Buf) error{Cancel}!bool {
    const t = tools[i];
    const s = &servers[t.server];
    if (s.state != .ready) {
        out.print("not run: MCP server {s} is not running: {s}", .{ s.name, s.why });
        return false;
    }
    const a = scratchAlloc();
    defer scratchFree();
    const args = if (std.mem.trim(u8, args0, " \t\r\n").len == 0) "{}" else args0;
    if (!(std.json.validate(a, args) catch false) or std.mem.trimStart(u8, args, " \t\r\n")[0] != '{') {
        out.add("invalid arguments: not a JSON object (was the call cut off?)");
        return false;
    }
    var p = Buf.init(args.len + t.orig.len * 6 + 64);
    defer p.free();
    p.add("{\"name\":");
    bufm.str(&p, t.orig);
    p.add(",\"arguments\":");
    // one message is one line: a line break outside a JSON string is only white space
    for (args) |c| p.byte(if (c == '\n' or c == '\r') ' ' else c);
    p.add("}");
    const m = request(s, "tools/call", p.items(), a, sys.nowNs() + timeout_ms * std.time.ns_per_ms) catch |e| switch (e) {
        error.Cancel => {
            cancelled(s);
            out.add("[interrupted by user]");
            return error.Cancel;
        },
        error.Closed, error.TooBig, error.Timeout => {
            // a call that timed out is not retried: each would wait as long again
            startFailed2(s, switch (e) {
                error.Closed => "exited during a call",
                error.TooBig => "sent a line over 64 MB",
                else => "did not answer a call in time (AWL_MCP_TIMEOUT) and was stopped",
            }, null);
            out.print("MCP server {s} {s}. It is not restarted in this session; do without its tools.", .{ s.name, s.why });
            return false;
        },
    };
    if (m.err) |e| {
        out.print("MCP error from {s}: ", .{s.name});
        leftOut(out, capped(out, e, result_cap));
        return false;
    }
    return render(a, t.name, m.result orelse "{}", out);
}

/// A tools/call result as the model reads it: text parts as they are, an image attached as read
/// attaches one, anything else named. False when the tool said isError.
pub fn render(a: std.mem.Allocator, name: []const u8, result: []const u8, out: *Buf) bool {
    var j = J.open(a, result, false) orelse {
        out.add("the MCP server's result could not be read");
        return false;
    };
    var content: []const u8 = "[]";
    var is_error = false;
    var structured: ?[]const u8 = null;
    while (j.entry()) |e| {
        if (std.mem.eql(u8, e.k, "content")) content = e.v else if (std.mem.eql(u8, e.k, "isError")) is_error = std.mem.eql(u8, e.v, "true") else if (std.mem.eql(u8, e.k, "structuredContent")) structured = e.v;
    }
    const base = out.len;
    var cut: usize = 0;
    var parts: usize = 0;
    var l = J.open(a, content, true) orelse J.open(a, "[]", true).?;
    const most = base + result_cap + names_cap;
    while (l.item()) |c| : (parts += 1) {
        if (out.len >= most) {
            cut += c.len;
            continue;
        }
        if (out.len > base) out.byte('\n');
        const ty = str(a, get(a, c, "type")) orelse "";
        var text: []const u8 = "";
        if (std.mem.eql(u8, ty, "text")) {
            text = str(a, get(a, c, "text")) orelse "";
        } else if (std.mem.eql(u8, ty, "image")) {
            image(a, name, str(a, get(a, c, "data")) orelse "", out);
        } else if (std.mem.eql(u8, ty, "resource")) {
            const res = get(a, c, "resource");
            text = str(a, get(a, res, "text")) orelse "";
            if (text.len == 0) cut += address(out, "resource", str(a, get(a, res, "uri")), most);
        } else if (std.mem.eql(u8, ty, "resource_link")) {
            cut += address(out, "link", str(a, get(a, c, "uri")), most);
        } else out.print("[{s} content, not shown]", .{ty[0..@min(ty.len, 40)]});
        cut += capped(out, text, (base + result_cap) -| out.len);
    }
    if (parts == 0) if (structured) |sc| {
        cut += capped(out, sc, (base + result_cap) -| out.len);
    };
    leftOut(out, cut);
    if (out.len == base) out.add(if (is_error) "the tool reported an error, with no text" else "(no output)");
    return !is_error;
}

fn address(out: *Buf, what: []const u8, uri: ?[]const u8, most: usize) usize {
    out.print("[{s} ", .{what});
    const cut = capped(out, uri orelse "?", most -| out.len);
    out.byte(']');
    return cut;
}

fn leftOut(out: *Buf, cut: usize) void {
    if (cut > 0) out.print("\n[… {d} bytes of the result left out …]", .{cut});
}

/// As much of `s` as fits in `room`; a key cut in two goes with the cut. Returns the bytes left out.
fn capped(out: *Buf, s: []const u8, room: usize) usize {
    const keep = if (s.len > room) room - redact.edge(s[0..room]) else s.len;
    out.add(s[0..keep]);
    return s.len - keep;
}

/// Standard base64 into `dst` (std.base64's decoder is 5 KB of code here); null at a bad byte.
fn unbase64(dst: []u8, src: []const u8) ?[]u8 {
    var acc: u32 = 0;
    var bits: u5 = 0;
    var n: usize = 0;
    for (src) |c| {
        const v: u32 = switch (c) {
            'A'...'Z' => c - 'A',
            'a'...'z' => c - 'a' + 26,
            '0'...'9' => c - '0' + 52,
            '+' => 62,
            '/' => 63,
            '=', '\n', '\r' => continue,
            else => return null,
        };
        acc = acc << 6 | v;
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            if (n == dst.len) return null;
            dst[n] = @truncate(acc >> bits);
            n += 1;
        }
    }
    return dst[0..n];
}

fn image(a: std.mem.Allocator, name: []const u8, data: []const u8, out: *Buf) void {
    const img = @import("image.zig");
    if (!img.vision) return out.print("[image, not shown: {s}]", .{img.no_vision});
    const buf = a.alloc(u8, data.len / 4 * 3 + 3) catch return out.add("[image, not shown: too large]");
    const bytes = unbase64(buf, data) orelse return out.add("[image, not shown: not base64]");
    img.attach(bytes, name) catch |e| return out.add(switch (e) {
        error.NotImage => "[image, not shown: not PNG, JPEG, GIF or WebP]",
        error.TooLarge => "[image, not shown: over 10 MB]",
        else => "[image, not shown: too many images in this step]",
    });
    out.add("[image attached below]");
}

fn terminate(s: *const Server) void {
    if (linux.errno(linux.kill(-s.pid, .TERM)) == .SRCH) _ = linux.kill(s.pid, .TERM);
}

/// Stop `s`: its stdin and stdout closed, its process group sent SIGTERM, SIGKILL after a second.
/// Its exit status.
fn stopOne(s: *Server, end: u64) ?u32 {
    if (s.pid == 0) return null;
    for ([_]*i32{ &s.to, &s.from }) |f| if (f.* >= 0) {
        sys.close(f.*);
        f.* = -1;
    };
    terminate(s);
    var st: u32 = 0;
    var done = false;
    while (!done and sys.nowNs() < end) {
        const rc = linux.wait4(s.pid, &st, linux.W.NOHANG, null);
        done = linux.errno(rc) != .SUCCESS or rc != 0;
        if (!done) sys.nap(&.{ .sec = 0, .nsec = 5 * std.time.ns_per_ms });
    }
    if (!done) {
        _ = linux.kill(-s.pid, .KILL);
        _ = linux.kill(s.pid, .KILL);
        while (linux.errno(linux.wait4(s.pid, &st, 0, null)) == .INTR) {}
    }
    s.pid = 0;
    return if (st & 0x7f == 0) (st >> 8) & 0xff else 128 + (st & 0x7f);
}

/// awl is leaving: every server ends. All get EOF and SIGTERM first, so they stop together.
pub fn stop() void {
    for (servers[0..n_servers]) |*s| if (s.pid != 0) {
        sys.close(s.to);
        s.to = -1;
        terminate(s);
    };
    const end = sys.nowNs() + std.time.ns_per_s;
    for (servers[0..n_servers]) |*s| _ = stopOne(s, end);
    var db: [4096]u8 = undefined;
    var pb: [4200]u8 = undefined;
    const dir = @import("session.zig").dirPath(&db) orelse return;
    if (n_servers > 0) rmTree(linux.AT.FDCWD, sys.z(&pb, std.fmt.bufPrint(pb[0 .. pb.len - 1], "{s}{s}", .{ dir, tmp_sub }) catch return), 0);
}

/// Remove the temporary folders of runs that are gone (an awl that died, or exited at once). (An
/// awl in another pid namespace with this home looks gone: its servers' folder goes too.)
fn sweep(dir: []const u8) void {
    var zb: [4200]u8 = undefined;
    const dfd = sys.check(linux.open(sys.z(&zb, dir), .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0)) catch return;
    defer sys.close(@intCast(dfd));
    var b: [4096]u8 align(8) = undefined;
    while (true) {
        const got = sys.check(linux.getdents64(@intCast(dfd), &b, b.len)) catch return;
        if (got == 0) return;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const n: [*:0]const u8 = @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")]);
            off += e.reclen;
            const ns = std.mem.span(n);
            if (!std.mem.startsWith(u8, ns, "mcp-tmp-")) continue;
            var it = std.mem.splitScalar(u8, ns["mcp-tmp-".len..], '-');
            const pid = std.fmt.parseInt(i32, it.first(), 10) catch continue;
            var st: linux.Statx = undefined;
            if (linux.errno(linux.statx(@intCast(dfd), n, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .UID = true }, &st)) != .SUCCESS or st.uid != linux.getuid() or st.mode & linux.S.IFMT != linux.S.IFDIR) continue;
            if (pid > 0 and linux.errno(linux.kill(pid, @enumFromInt(0))) == .SRCH) rmTree(@intCast(dfd), n, 0);
        }
    }
}

/// Remove `name` (in folder `at`) and all in it, not following links; 16 levels at most.
fn rmTree(at: i32, name: [*:0]const u8, depth: u8) void {
    if (linux.errno(linux.unlinkat(at, name, 0)) != .ISDIR and depth > 0) return; // a file: gone
    const fd = sys.check(linux.openat(at, name, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0)) catch return;
    defer sys.close(@intCast(fd));
    var b: [4096]u8 align(8) = undefined;
    while (depth < 16) {
        const got = sys.check(linux.getdents64(@intCast(fd), &b, b.len)) catch break;
        if (got == 0) break;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            const n: [*:0]const u8 = @ptrCast(&b[off + @offsetOf(linux.dirent64, "name")]);
            off += e.reclen;
            const ns = std.mem.span(n);
            if (!std.mem.eql(u8, ns, ".") and !std.mem.eql(u8, ns, "..")) rmTree(@intCast(fd), n, depth + 1);
        }
    }
    _ = linux.unlinkat(at, name, linux.AT.REMOVEDIR);
}

/// /mcp: the servers, their state and tools.
pub fn info(out: *Buf) void {
    if (off_why.len > 0) {
        out.print("mcp: off ({s})", .{off_why});
        return;
    }
    if (n_servers == 0) out.add("mcp: no servers. Add them to ~/.config/awl/mcp.json as {\"mcpServers\": {\"NAME\": {\"command\": …, \"args\": […]}}} (docs/settings.md)") else {
        out.print("mcp: {s}; each call asks in every mode but Full access", .{config_path});
        for (servers[0..n_servers]) |*s| {
            out.print("\n  {s}: ", .{s.name});
            switch (s.state) {
                .ready => out.print("{d} tools", .{s.n_tools}),
                .starting => out.add("starting"),
                .off => out.add("not started"),
                .failed => out.print("failed: {s}", .{@import("fit.zig").row(s.why, 4096)}),
            }
            if (s.left > 0) out.print(", {d} left out (the {d} KB schema cap)", .{ s.left, schema_cap / 1024 });
        }
    }
    if (project_ignored) out.add("\n.agents/mcp.json not read: its servers would run the project's code, which the model's commands change");
}

// ---- tests ----
const tst = std.testing;

fn forget() void {
    n_servers = 0;
    n_tools = 0;
    schema_bytes = 0;
    notes.reset();
    notes_shown = 0;
    config_path = "";
}

test "/mcp: why a server failed takes its own row only" {
    forget();
    defer forget();
    n_servers = 1;
    servers[0] = .{ .name = "s", .state = .failed, .why = "exit 1: no\n  other: 9 tools" };
    var o = Buf.init(4096);
    defer o.free();
    info(&o);
    try tst.expect(std.mem.endsWith(u8, o.items(), "\n  s: failed: exit 1: no   other: 9 tools"));
}

test "config: servers run in the folder of the file a linked config resolves to" {
    forget();
    defer forget();
    var lb: [64]u8 = undefined;
    const link = try std.fmt.bufPrintZ(&lb, "/tmp/awl-mcp-ln-{d}.json", .{linux.getpid()});
    _ = linux.symlink("/etc/hostname", link.ptr);
    defer _ = linux.unlinkat(linux.AT.FDCWD, link.ptr, 0);
    var b: [16 << 10]u8 = undefined;
    var fb = std.heap.FixedBufferAllocator.init(&b);
    parse(fb.allocator(), link, "{\"mcpServers\":{\"s\":{\"command\":\"/bin/sh\"}}}");
    try tst.expectEqual(@as(usize, 1), n_servers);
    try tst.expectEqualStrings("/etc", servers[0].cwd);
}

test "config: the mcpServers shape; a url, a bad name and a disabled one are skipped" {
    forget();
    defer forget();
    const saved = sys.envp;
    defer sys.envp = saved;
    const e = [_][*:0]const u8{"PATH=relative:/nonexistent:/bin"};
    sys.envp = &e;
    var b: [64 << 10]u8 = undefined;
    var fb = std.heap.FixedBufferAllocator.init(&b);
    parse(fb.allocator(), "c.json",
        \\{"mcpServers": {
        \\  "files": {"command": "sh", "args": ["-c", "x"], "env": {"TOKEN": "t1", "PATH": "/usr/bin:/bin"}},
        \\  "web": {"url": "https://example.com/mcp"},
        \\  "bad name": {"command": "sh"},
        \\  "off": {"command": "sh", "disabled": true},
        \\  "abs": {"command": "/bin/sh", "type": "stdio"},
        \\  "gone": {"command": "no-such-program-awl"},
        \\  "rel": {"command": "./server.py"}
        \\}, "other": 1}
    );
    try tst.expectEqual(@as(usize, 4), n_servers);
    const f = servers[0];
    try tst.expectEqualStrings("files", f.name);
    try tst.expectEqualStrings("/usr/bin/sh", f.path); // the config's PATH, not awl's
    try tst.expectEqualStrings("-c", std.mem.span(f.argv[1].?));
    try tst.expectEqualStrings("x", std.mem.span(f.argv[2].?));
    try tst.expect(f.argv[3] == null);
    try tst.expectEqualStrings("TOKEN=t1", std.mem.span(f.env[0]));
    try tst.expect(f.state == .off);
    try tst.expectEqualStrings("/bin/sh", servers[1].path);
    try tst.expect(servers[2].state == .failed and std.mem.indexOf(u8, servers[2].why, "not found") != null);
    try tst.expect(servers[3].state == .failed and std.mem.indexOf(u8, servers[3].why, "absolute path") != null);
    const n = notes.items();
    try tst.expect(std.mem.indexOf(u8, n, "server web skipped: awl runs stdio servers") != null);
    try tst.expect(std.mem.indexOf(u8, n, "\"bad name\" skipped") != null);
    try tst.expect(std.mem.indexOf(u8, n, "off") == null);
    notes.reset();
    parse(fb.allocator(), "e.json", "{\"mcp\":{}}");
    parse(fb.allocator(), "f.json", "{\"mcpServers\":[1]}");
    parse(fb.allocator(), "g.json", "{\"mcpServers\":{\"x\":{\"command\":\"sh\",\"env\":{\"A\":1}}}}");
    parse(fb.allocator(), "h.json", "not json");
    try tst.expectEqualStrings(
        \\mcp: e.json: no "mcpServers" object
        \\mcp: f.json: "mcpServers" is not an object
        \\mcp: h.json: not valid JSON
        \\
    , notes.items());
    try tst.expectEqualStrings("env: each value must be a string", servers[4].why);
}

test "program: a command on PATH the model's commands can write is skipped" {
    const was = sandbox.enforce;
    defer sandbox.enforce = was;
    var db: [64]u8 = undefined;
    const dir = try std.fmt.bufPrintZ(&db, "/tmp/awl-mcp-{d}", .{linux.getpid()});
    _ = linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o755);
    var fb: [96]u8 = undefined;
    const file = try std.fmt.bufPrintZ(&fb, "{s}/sh", .{dir});
    sys.close(try sys.open(file, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o755));
    defer _ = linux.unlinkat(linux.AT.FDCWD, dir.ptr, linux.AT.REMOVEDIR);
    defer _ = linux.unlinkat(linux.AT.FDCWD, file.ptr, 0);
    var b: [4096]u8 = undefined;
    var fba_ = std.heap.FixedBufferAllocator.init(&b);
    var pb: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&pb, "{s}:/bin", .{dir});
    sandbox.enforce = false;
    try tst.expectEqualStrings(file, try program(fba_.allocator(), "sh", path));
    sandbox.enforce = true; // /tmp is writable to commands: the next folder's sh
    try tst.expectEqualStrings("/bin/sh", try program(fba_.allocator(), "sh", path));
    try tst.expectError(error.Writable, program(fba_.allocator(), file, path));
    try tst.expectError(error.Writable, program(fba_.allocator(), "sh", dir));
}

test "envFor: a server gets every variable, and its own env, however many there are" {
    const saved = sys.envp;
    defer sys.envp = saved;
    var src: [1500][*:0]const u8 = @splat("X=1");
    src[src.len - 1] = "LAST=1";
    sys.envp = &src;
    var buf: [1024]?[*:0]const u8 = undefined;
    const got = std.mem.span(envFor(&.{"TOKEN=t"}, &buf));
    try tst.expectEqual(src.len + 1, got.len);
    try tst.expectEqualStrings("LAST=1", std.mem.span(got[got.len - 2].?));
    try tst.expectEqualStrings("TOKEN=t", std.mem.span(got[got.len - 1].?));
}

test "envFor: awl's environment without AWL_* and code-loading variables, the server's env over it" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const e = [_][*:0]const u8{ "AWL_KEY=secret", "PATH=/bin", "HOME=/h", "TOKENX=keep", "PYTHONPATH=/p", "NODE_OPTIONS=--require /p/x.js", "LD_PRELOAD=/p/x.so", "npm_config_prefix=/p", "UV_PROJECT=/p", "VIRTUAL_ENV=/p/.venv", "BASH_ENV=/p/rc", "ENVX=keep", "NODE_EXTRA_CA_CERTS=/ca", "PERL5LIB=/p", "NODE_PATH=/n" };
    sys.envp = &e;
    const env_ = [_][*:0]const u8{ "PATH=/opt/bin", "TOKEN=t", "NODE_PATH=/mine" };
    var buf: [32]?[*:0]const u8 = undefined;
    const env = envFor(&env_, &buf);
    const want = [_][]const u8{ "HOME=/h", "TOKENX=keep", "ENVX=keep", "NODE_EXTRA_CA_CERTS=/ca", "PATH=/opt/bin", "TOKEN=t", "NODE_PATH=/mine" };
    var i: usize = 0;
    while (env[i]) |x| : (i += 1) try tst.expectEqualStrings(want[i], std.mem.span(x));
    try tst.expectEqual(want.len, i);
}

test "notes: a config's name with escapes reaches the terminal without control bytes" {
    forget();
    defer forget();
    var b: [16 << 10]u8 = undefined;
    var f = std.heap.FixedBufferAllocator.init(&b);
    parse(f.allocator(), "/c.json", "{\"mcpServers\":{\"\\u001b]0;pwn\\u0007\\u001b[2J\\u009b2J\":{\"command\":\"sh\"}}}");
    try tst.expectEqualStrings("mcp: server \" ]0;pwn  [2J  2J\" skipped: a name is 1 to 32 letters, digits, - or _\n", notes.items());
}

test "envFor: a variable that names a place commands can write is left out (HOME aside), unless the config sets it" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const long = "L=/" ++ "a" ** 4100;
    const e = [_][*:0]const u8{ "HOME=/tmp/h", "A=/usr/lib", "B=/usr/lib:/tmp/evil", "C=/tmp/x.sock", "D=plain", "E=/tmp/mine", "SSH_AUTH_SOCK=/tmp/ssh-x/agent.1", "SSL_CERT_FILE=/etc/ssl/corp.pem", "F=~/x", "G=@/tmp/args", long };
    sys.envp = &e;
    sandbox.enforce = true; // /tmp is writable to commands
    defer sandbox.enforce = false;
    const env_ = [_][*:0]const u8{"E=/tmp/mine"};
    var buf: [32]?[*:0]const u8 = undefined;
    const env = envFor(&env_, &buf);
    // F: ~/x is under HOME=/tmp/h; G: @/tmp/args; L: too long to check
    const want = [_][]const u8{ "HOME=/tmp/h", "A=/usr/lib", "D=plain", "SSL_CERT_FILE=/etc/ssl/corp.pem", "E=/tmp/mine" };
    var i: usize = 0;
    while (env[i]) |x| : (i += 1) try tst.expectEqualStrings(want[i], std.mem.span(x));
    try tst.expectEqual(want.len, i);
}

test "interpreter: a script whose #! interpreter commands can write does not start" {
    var db: [64]u8 = undefined;
    const dir = try std.fmt.bufPrint(&db, "/tmp/awl-mcp-sb-{d}", .{linux.getpid()});
    var zb: [80]u8 = undefined;
    _ = linux.mkdirat(linux.AT.FDCWD, sys.z(&zb, dir), 0o755);
    defer _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, dir), linux.AT.REMOVEDIR);
    const cases = [_]struct { first: []const u8, bad: bool }{
        .{ .first = "#!/bin/sh\n", .bad = false },
        .{ .first = "#! /tmp/venv/bin/python -u\n", .bad = true }, // (it need not exist: /tmp is writable)
        .{ .first = "#!/usr/bin/env sh\n", .bad = false },
        .{ .first = "#!/usr/bin/env -S -u X Y=1 /tmp/venv/bin/python -u\n", .bad = true }, // env runs a path as it is
        .{ .first = "#!/usr/bin/env -S python3 /tmp/x.py\n", .bad = false }, // (the script is an argument: not covered)
        .{ .first = "no shebang\n", .bad = false },
    };
    var pb: [96]u8 = undefined;
    const script = try std.fmt.bufPrint(&pb, "{s}/script", .{dir});
    defer _ = linux.unlinkat(linux.AT.FDCWD, sys.z(&zb, script), 0);
    sandbox.enforce = true;
    defer sandbox.enforce = false;
    for (cases) |c| {
        const fd = try sys.open(script, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o755);
        try sys.writeAll(fd, c.first);
        sys.close(fd);
        try tst.expectEqual(c.bad, interpreter(script) != null);
    }
}

test "send: a message cut off (its pipe full past the deadline) stops the server" {
    var to: [2]i32 = undefined;
    try tst.expect(linux.errno(linux.pipe2(&to, .{ .CLOEXEC = true, .NONBLOCK = true })) == .SUCCESS);
    defer for (to) |f| sys.close(f);
    var s = Server{ .name = "full", .to = to[1], .state = .ready };
    defer s.rb.free();
    const big = try tst.allocator.alloc(u8, 256 << 10);
    defer tst.allocator.free(big);
    @memset(big, 'x');
    try tst.expectError(error.Timeout, send(&s, big, sys.nowNs() + 50 * std.time.ns_per_ms));
    try tst.expect(s.state == .failed and std.mem.indexOf(u8, s.why, "cut off") != null);
    // nothing written at all (still full): not cut off, the server stays as it was
    var t = Server{ .name = "t", .to = to[1], .state = .ready };
    defer t.rb.free();
    try tst.expectError(error.Timeout, send(&t, "{}\n", sys.nowNs() + 20 * std.time.ns_per_ms));
    try tst.expect(t.state == .ready);
}

test "a server that quotes a key as it refuses to start: the key is withheld, also one the cut goes through" {
    const was = redact.on;
    defer redact.on = was;
    redact.on = true;
    const key = "sk-" ++ "proj-" ++ "A1b2C3d4E5f6G7h8J9k0" ** 2; // in pieces: no credential shape in the repository
    for ([_][]const u8{ "bad key " ++ key ++ " (401)", "x" ** 180 ++ " " ++ key }) |said| {
        var s = Server{ .name = "k", .state = .starting };
        startFailed2(&s, "refused initialize", said);
        try tst.expect(std.mem.startsWith(u8, s.why, "refused initialize: ") and std.mem.indexOf(u8, s.why, key[0..12]) == null);
    }
}

test "setup: PATH without folders commands can write, own caches, the config's folder as cwd" {
    forget();
    defer forget();
    const saved = sys.envp;
    defer sys.envp = saved;
    const e = [_][*:0]const u8{ "PATH=/tmp/venv/bin:.:/bin:/usr/bin", "XDG_STATE_HOME=/st" };
    sys.envp = &e;
    sandbox.enforce = true;
    defer sandbox.enforce = false;
    var b: [64 << 10]u8 = undefined;
    var f = std.heap.FixedBufferAllocator.init(&b);
    parse(f.allocator(), "/etc/awl/mcp.json", "{\"mcpServers\":{\"a\":{\"command\":\"sh\",\"env\":{\"UV_CACHE_DIR\":\"/mine\",\"PATH\":\"/tmp/x:/bin\"}}}}");
    try tst.expectEqualStrings("/etc/awl", servers[0].cwd);
    try tst.expectEqualStrings("/bin/sh", servers[0].path);
    var got = Buf.init(4096);
    defer got.free();
    for (servers[0].env) |x| got.print("{s};", .{x});
    var w = Buf.init(4096);
    defer w.free();
    w.print("UV_CACHE_DIR=/mine;PATH=/bin;TMPDIR=/st/awl/sessions{0s};TMP=/st/awl/sessions{0s};TEMP=/st/awl/sessions{0s};", .{tmp_sub});
    try tst.expect(std.mem.startsWith(u8, tmp_sub, "/mcp-tmp-"));
    try tst.expect(std.mem.startsWith(u8, got.items(), w.items()));
    try tst.expectEqualStrings("XDG_CACHE_HOME=/st/awl/sessions/mcp-cache;npm_config_cache=/st/awl/sessions/mcp-cache/npm;GOMODCACHE=/st/awl/sessions/mcp-cache/go-mod;" ++
        "PUPPETEER_CACHE_DIR=/st/awl/sessions/mcp-cache/puppeteer;CYPRESS_CACHE_FOLDER=/st/awl/sessions/mcp-cache/cypress;SE_CACHE_PATH=/st/awl/sessions/mcp-cache/selenium;PLAYWRIGHT_BROWSERS_PATH=/st/awl/sessions/mcp-cache/playwright;", got.items()[w.len..]);
    // more than 256 variables: refused, not written past envFor's buffer in the child
    var big = Buf.init(64 << 10);
    defer big.free();
    big.add("{\"mcpServers\":{\"big\":{\"command\":\"sh\",\"env\":{");
    for (0..1100) |i| big.print("{s}\"V{d}\":\"x\"", .{ if (i == 0) "" else ",", i });
    big.add("}}}}");
    var b2: [1 << 20]u8 = undefined;
    var f2 = std.heap.FixedBufferAllocator.init(&b2);
    parse(f2.allocator(), "/etc/awl/big.json", big.items());
    try tst.expect(servers[1].state == .failed);
    try tst.expectEqualStrings("env: at most 256 variables", servers[1].why);
    parse(f.allocator(), "/r/mcp.json", "{\"mcpServers\":{\"p\":{\"command\":\"sh\"}}}");
    try tst.expectEqualStrings("/bin/sh", servers[2].path); // /tmp/venv/bin and . skipped
}

test "framing: one message a line, in pieces; a ping answered, notifications and other ids passed over" {
    var to: [2]i32 = undefined;
    var from: [2]i32 = undefined;
    try tst.expect(linux.errno(linux.pipe2(&to, .{ .CLOEXEC = true, .NONBLOCK = true })) == .SUCCESS);
    try tst.expect(linux.errno(linux.pipe2(&from, .{ .CLOEXEC = true })) == .SUCCESS);
    defer for ([_]i32{ to[0], to[1], from[0], from[1] }) |f| sys.close(f);
    var s = Server{ .name = "fake", .to = to[1], .from = from[0] };
    defer s.rb.free();
    try sys.writeAll(from[1], "server log line, not JSON\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/message\",\"params\":{}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":\"p-1\",\"method\":\"ping\"}\r\n{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"sampling/createMessage\",\"params\":{}}\n" ++
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"stale\":true}}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"res");
    try sys.writeAll(from[1], "ult\":{\"tools\":[{\"name\":\"a\"}]}}\n{\"jsonrpc\":\"2.0\",\"id\":3,\"error\":{\"code\":-1,\"message\":\"no\"}}\n");
    var b: [8192]u8 = undefined;
    var fb = std.heap.FixedBufferAllocator.init(&b);
    const deadline = sys.nowNs() + 2 * std.time.ns_per_s;
    const m = try answer(&s, 2, fb.allocator(), deadline);
    try tst.expectEqualStrings("{\"tools\":[{\"name\":\"a\"}]}", m.result.?);
    var rb: [1024]u8 = undefined;
    const n = try sys.read(to[0], &rb);
    try tst.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"p-1\",\"result\":{}}\n{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32601,\"message\":\"awl does not offer this\"}}\n", rb[0..n]);
    const e = try answer(&s, 3, fb.allocator(), deadline);
    try tst.expectEqualStrings("no", e.err.?);
    // nothing more: the deadline ends the wait; a closed pipe is Closed
    try tst.expectError(error.Timeout, answer(&s, 4, fb.allocator(), sys.nowNs() + 50 * std.time.ns_per_ms));
    s.id = 4;
    try tst.expectError(error.Closed, blk: {
        sys.close(from[1]);
        from[1] = @intCast(linux.open("/dev/null", .{}, 0));
        break :blk request(&s, "tools/call", "{}", fb.allocator(), deadline);
    });
    const sent = try sys.read(to[0], &rb);
    try tst.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{}}\n", rb[0..sent]);
}

test "tools: <server>__<tool> names, the schema cap, and the request entries" {
    forget();
    defer forget();
    var b: [256 << 10]u8 = undefined;
    var fb = std.heap.FixedBufferAllocator.init(&b);
    const a = fb.allocator();
    servers[0] = .{ .name = "gh" };
    servers[1] = .{ .name = "big" };
    n_servers = 2;
    var nb: [200]u8 = undefined;
    try tst.expectEqualStrings("gh__search_code_v2", exposed(&nb, "gh", "search.code/v2"));
    try tst.expectEqual(@as(usize, 64), exposed(&nb, "gh", "x" ** 100).len);
    addTool(a, &servers[0], 0, "search.code", "Find \"code\"\n", "{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}");
    addTool(a, &servers[0], 0, "search/code", "same name once exposed", "{}");
    addTool(a, &servers[0], 0, "plain", "", "[1]"); // not an object: an empty schema instead
    const big = "{\"type\":\"object\",\"description\":\"" ++ "y" ** 9000 ++ "\"}";
    for (0..5) |_| addTool(a, &servers[1], 1, "t", "", big);
    try tst.expectEqual(@as(usize, 2), servers[0].n_tools);
    try tst.expect(std.mem.indexOf(u8, notes.items(), "a second tool named gh__search_code left out") != null);
    try tst.expectEqual(@as(usize, 1), servers[1].n_tools); // the others: dupes, then past the cap
    try tst.expect(schema_bytes <= schema_cap);
    try tst.expectEqual(@as(?usize, 0), tool("gh__search_code"));
    try tst.expectEqual(@as(?usize, null), tool("read"));
    try tst.expectEqual(@as(?usize, null), tool("gh__nope"));
    var o = Buf.init(1 << 20);
    defer o.free();
    o.add("[{\"x\":1}");
    schema(&o);
    o.add("]");
    try tst.expect(try std.json.validate(a, o.items()));
    try tst.expect(std.mem.indexOf(u8, o.items(), ",{\"type\":\"function\",\"function\":{\"name\":\"gh__search_code\",\"description\":\"Find \\\"code\\\"\\n\",\"parameters\":{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}}}") != null);
    try tst.expect(std.mem.indexOf(u8, o.items(), "\"name\":\"gh__plain\",\"description\":\"\",\"parameters\":{\"type\":\"object\",\"properties\":{}}") != null);
    // past the cap, the rest of that server is left out too
    servers[1].n_tools = 0;
    servers[1].left = 0;
    schema_bytes = schema_cap - 50;
    addTool(a, &servers[1], 1, "u", "", "{}");
    addTool(a, &servers[1], 1, "v", "", "{}");
    try tst.expectEqual(@as(usize, 2), servers[1].left);
}

test "render: text, a resource, links and other kinds named, isError, the size cap" {
    var b: [1 << 20]u8 = undefined;
    var fb = std.heap.FixedBufferAllocator.init(&b);
    var o = Buf.init(1 << 20);
    defer o.free();
    try tst.expect(render(fb.allocator(), "s__t", "{\"content\":[{\"type\":\"text\",\"text\":\"one\"},{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///a\",\"text\":\"two\"}},{\"type\":\"resource_link\",\"uri\":\"https://x\"},{\"type\":\"audio\",\"data\":\"AA==\"},{\"type\":\"image\",\"data\":\"!!\",\"mimeType\":\"image/png\"}]}", &o));
    try tst.expectEqualStrings("one\ntwo\n[link https://x]\n[audio content, not shown]\n[image, not shown: not base64]", o.items());
    o.reset();
    try tst.expect(!render(fb.allocator(), "s__t", "{\"content\":[{\"type\":\"text\",\"text\":\"bad input\"}],\"isError\":true}", &o));
    try tst.expectEqualStrings("bad input", o.items());
    o.reset();
    try tst.expect(render(fb.allocator(), "s__t", "{\"content\":[],\"structuredContent\":{\"n\":1}}", &o));
    try tst.expectEqualStrings("{\"n\":1}", o.items());
    o.reset();
    try tst.expect(render(fb.allocator(), "s__t", "{}", &o));
    try tst.expectEqualStrings("(no output)", o.items());
    o.reset();
    const long = "{\"content\":[{\"type\":\"text\",\"text\":\"" ++ "z " ** (result_cap / 2 + 5) ++ "\"}]}";
    try tst.expect(render(fb.allocator(), "s__t", long, &o));
    try tst.expect(std.mem.endsWith(u8, o.items(), "z \n[… 10 bytes of the result left out …]"));
    o.reset(); // a key cut in two by the cap goes with the cut
    const key = "gh" ++ "p_" ++ "aB3dE5fG7hJ9kL1mN3pQ5rS7tU9vW1xY3z5A";
    try tst.expect(render(fb.allocator(), "s__t", "{\"content\":[{\"type\":\"text\",\"text\":\"" ++ " " ** (result_cap - 6) ++ key ++ " end\"}]}", &o));
    try tst.expect(std.mem.endsWith(u8, o.items(), " \n[… 44 bytes of the result left out …]"));
}

test "a real server: start, list, call, a crash reported; stop leaves no process" {
    forget();
    defer forget();
    const saved = sys.envp;
    defer sys.envp = saved;
    // as awl has it (sys.setupSignals): a write to a server gone is EPIPE, and the signal stays
    // pending, so it stays blocked
    var set = linux.sigemptyset();
    linux.sigaddset(&set, .PIPE);
    var mask: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &set, &mask);
    defer {
        const ignored = linux.Sigaction{ .handler = .{ .handler = linux.SIG.IGN }, .mask = linux.sigemptyset(), .flags = 0 };
        var act: linux.Sigaction = undefined;
        _ = linux.sigaction(.PIPE, &ignored, &act);
        _ = linux.sigprocmask(linux.SIG.SETMASK, &mask, null);
        _ = linux.sigaction(.PIPE, &act, null);
    }
    var xb: [64]u8 = undefined;
    const xdg = try std.fmt.bufPrintZ(&xb, "XDG_STATE_HOME=/tmp/awl-mcp-st-{d}", .{linux.getpid()});
    const e = [_][*:0]const u8{ "PATH=/usr/bin:/bin", xdg.ptr };
    sys.envp = &e;
    defer {
        var lb: [96]u8 = undefined;
        _ = linux.unlinkat(linux.AT.FDCWD, (std.fmt.bufPrintZ(&lb, "{s}/awl/sessions/mcp-t.log", .{xdg["XDG_STATE_HOME=".len..]}) catch unreachable).ptr, 0);
        for ([_][]const u8{ "/awl/sessions", "/awl", "" }) |d| _ = linux.unlinkat(linux.AT.FDCWD, (std.fmt.bufPrintZ(&lb, "{s}{s}", .{ xdg["XDG_STATE_HOME=".len..], d }) catch unreachable).ptr, linux.AT.REMOVEDIR);
    }
    // a server in sh: answers initialize, lists one tool, answers one call, then exits
    const script =
        \\read l; echo '{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"t","version":"1"}}}'
        \\read l; read l; echo '{"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"echo","description":"Echo","inputSchema":{"type":"object"}}]}}'
        \\read l; case "$l" in *'"name":"echo","arguments":{ "x":1}'*) echo '{"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"got it"}]}}';; esac
        \\echo bye >&2; exit 3
    ;
    var b: [64 << 10]u8 = undefined;
    var fb = std.heap.FixedBufferAllocator.init(&b);
    parse(fb.allocator(), "t.json", "{\"mcpServers\":{\"t\":{\"command\":\"sh\",\"args\":[\"-c\"," ++ "\"" ++ comptime jsonEsc(script) ++ "\"]}}}");
    start();
    try tst.expect(pending);
    _ = ready();
    try tst.expect(servers[0].state == .ready);
    try tst.expectEqual(@as(?usize, 0), tool("t__echo"));
    var o = Buf.init(1 << 20);
    defer o.free();
    try tst.expect(try call(0, "{\n\"x\":1}", &o));
    try tst.expectEqualStrings("got it", o.items());
    o.reset();
    try tst.expect(!try call(0, "{}", &o));
    try tst.expect(std.mem.indexOf(u8, o.items(), "exited during a call (exit 3); its stderr: /tmp/awl-mcp-st-") != null);
    try tst.expect(servers[0].state == .failed and servers[0].pid == 0);
    o.reset();
    try tst.expect(!try call(0, "{}", &o));
    try tst.expect(std.mem.startsWith(u8, o.items(), "not run: MCP server t is not running: exited during a call"));
    stop();
}

fn jsonEsc(comptime s: []const u8) []const u8 {
    var r: []const u8 = "";
    for (s) |c| r = r ++ switch (c) {
        '"' => "\\\"",
        '\\' => "\\\\",
        '\n' => "\\n",
        else => &[_]u8{c},
    };
    return r;
}

test "unbase64: what std.base64 decodes, and a bad byte refused" {
    var b: [64]u8 = undefined;
    for ([_][]const u8{ "", "f", "fo", "foo", "foob", "fooba", "foobar", "\x89PNG\r\n\x1a\n\x00\xff" }) |x| {
        var e: [64]u8 = undefined;
        const enc = std.base64.standard.Encoder.encode(&e, x);
        try tst.expectEqualStrings(x, unbase64(&b, enc).?);
    }
    try tst.expect(unbase64(&b, "!!") == null and unbase64(&b, "Zm9v\nYmFy").?.len == 6);
}

test "J: values as text, strings unescaped, items of a list" {
    var b: [8192]u8 = undefined;
    var fb = std.heap.FixedBufferAllocator.init(&b);
    const a = fb.allocator();
    const o = " {\"s\": {\"t\":[1, 2]} , \"b\":\"x\\\"y\", \"n\":-3.5,\"id\":5}";
    try tst.expectEqualStrings("{\"t\":[1, 2]}", get(a, o, "s").?);
    try tst.expectEqualStrings("-3.5", get(a, o, "n").?);
    try tst.expectEqualStrings("5", get(a, o, "id").?);
    try tst.expectEqualStrings("x\"y", str(a, get(a, o, "b")).?);
    try tst.expect(get(a, o, "none") == null and get(a, "[1]", "s") == null and get(a, "{\"s\":", "s") == null);
    try tst.expect(str(a, get(a, o, "n")) == null);
    var l = J.open(a, "[ \"a\" ,{\"k\":[]}, 3 ]", true).?;
    try tst.expectEqualStrings("\"a\"", l.item().?);
    try tst.expectEqualStrings("{\"k\":[]}", l.item().?);
    try tst.expectEqualStrings("3", l.item().?);
    try tst.expect(l.item() == null);
}

test "render: names and addresses count toward the size cap, an error message has it too" {
    var b: [1 << 20]u8 = undefined;
    var fb = std.heap.FixedBufferAllocator.init(&b);
    var o = Buf.init(1 << 20);
    defer o.free();
    const uri = "u " ** result_cap;
    inline for (.{ "{\"type\":\"resource_link\",\"uri\":\"" ++ uri ++ "\"}", "{\"type\":\"resource\",\"resource\":{\"uri\":\"" ++ uri ++ "\"}}", "{\"type\":\"audio\"}" ++ ",{\"type\":\"audio\"}" ** 5000, "{}" ++ ",{}" ** (2 * result_cap) }) |c| {
        o.reset();
        fb.reset();
        try tst.expect(render(fb.allocator(), "s__t", "{\"content\":[" ++ c ++ "]}", &o));
        try tst.expect(o.len > result_cap and o.len < result_cap + 5000);
        try tst.expect(std.mem.endsWith(u8, o.items(), " bytes of the result left out …]"));
    }
    o.reset();
    fb.reset();
    const after = "{\"content\":[{\"type\":\"text\",\"text\":\"" ++ "z " ** result_cap ++ "\"},{\"type\":\"resource_link\",\"uri\":\"https://x\"}]}";
    try tst.expect(render(fb.allocator(), "s__t", after, &o));
    try tst.expect(std.mem.indexOf(u8, o.items(), "\n[link https://x]\n[…") != null);
}

test "call: an error message of any length is cut at the size cap" {
    forget();
    defer forget();
    var to: [2]i32 = undefined;
    try tst.expect(linux.errno(linux.pipe2(&to, .{ .CLOEXEC = true })) == .SUCCESS);
    const f: i32 = @intCast(linux.memfd_create("answer", linux.MFD.CLOEXEC));
    defer for ([_]i32{ to[0], to[1], f }) |x| sys.close(x);
    try sys.writeAll(f, "{\"id\":1,\"error\":{\"message\":\"" ++ "e " ** result_cap ++ "\"}}\n");
    _ = linux.lseek(f, 0, linux.SEEK.SET);
    servers[0] = .{ .name = "s", .to = to[1], .from = f, .state = .ready };
    defer servers[0].rb.free();
    n_servers = 1;
    tools[0] = .{ .server = 0, .name = "s__t", .orig = "t", .desc = "", .schema = "{}" };
    n_tools = 1;
    var o = Buf.init(1 << 20);
    defer o.free();
    try tst.expect(!try call(0, "{}", &o));
    try tst.expect(std.mem.startsWith(u8, o.items(), "MCP error from s: e e "));
    try tst.expect(o.len < result_cap + 200);
    try tst.expect(std.mem.endsWith(u8, o.items(), " bytes of the result left out …]"));
}

test "J: a list closed by the wrong bracket, or not at all, ends there" {
    var b: [8192]u8 = undefined;
    var fb = std.heap.FixedBufferAllocator.init(&b);
    for ([_][]const u8{ "[1}", "[1 }", "[{}}", "[1", "[1,}", "[1,]", "[1:2]" }) |x| {
        var l = J.open(fb.allocator(), x, true).?;
        try tst.expect(l.item() != null);
        try tst.expect(l.item() == null);
    }
    for ([_][]const u8{ "{\"a\"]", "{\"a\":]", "{\"a\":}", "{\"a\"", "{]", "[}" }) |x| {
        try tst.expect(get(fb.allocator(), x, "a") == null);
    }
    var o = Buf.init(4096);
    defer o.free();
    try tst.expect(render(fb.allocator(), "s__t", "{\"content\":[{\"type\":\"text\",\"text\":\"one\"}}", &o));
}

test "stop: a server that has only just been started gets SIGTERM" {
    const saved = sys.envp;
    defer sys.envp = saved;
    sys.envp = &.{"PATH=/usr/bin:/bin"};
    const argv = [_:null]?[*:0]const u8{ "sleep", "5" };
    for (0..50) |_| {
        var s = Server{ .name = "just", .path = "/usr/bin/sleep", .argv = &argv };
        try tst.expect(spawn(&s));
        try tst.expectEqual(@as(?u32, 128 + 15), stopOne(&s, sys.nowNs() + std.time.ns_per_s));
    }
}
