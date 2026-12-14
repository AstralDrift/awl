//! Where the model server's key comes from, and Gemini Enterprise.
//!
//! A key is fixed (AWL_KEY, the Gemini API's GEMINI_API_KEY, Omarchy's gateway key) or a token that
//! expires and is fetched again before it does, and once more when the server answers 401:
//!   - AWL_KEY_CMD: a shell command that prints a token (any server);
//!   - Google Cloud (Gemini Enterprise Agent Platform: *aiplatform.googleapis.com,
//!     aiplatform.{us,eu}.rep.googleapis.com, or any host with
//!     AWL_AUTH=google): Application Default
//!     Credentials. A user's ADC file (`gcloud auth application-default login`) is refreshed here
//!     over TLS; anything else (service accounts, workload identity, the metadata server on a
//!     Workbench or GCE machine) goes through `gcloud auth [application-default] print-access-token`.
//!
//! AWL_URL=gemini (or running as `agy`) picks the endpoint: GOOGLE_CLOUD_PROJECT / GOOGLE_CLOUD_LOCATION
//! give Gemini Enterprise's OpenAI-compatible endpoint; with no project and a GEMINI_API_KEY (or
//! GOOGLE_API_KEY), the Gemini API's. The project may also come from the ADC file or gcloud's config.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const http = @import("http.zig");
const bufm = @import("buf.zig");
const Buf = bufm.Buf;
const Str = @import("jint.zig").Str;
const Int = @import("jint.zig").Int;

/// The server is Google's (any *.googleapis.com): Gemini thought signatures are checked.
pub var google = false;
/// Gemini Enterprise Agent Platform: OAuth only, and no model list.
pub var platform = false;
/// "AWL_URL=<the endpoint>" when AWL_URL=gemini picked it: background agents get it as is,
/// without finding the project again.
pub var url_env: ?[:0]const u8 = null;

var url_b: [700]u8 = undefined;
var tok_b: [8192]u8 = undefined;
var tok_n: usize = 0;
var expires: i64 = 0; // wall seconds when the token stops working
var source: enum { fixed, cmd, adc_user, gcloud_adc, gcloud } = .fixed;
/// Why the last fetch failed (for messages).
pub var detail: []const u8 = "";
var detail_b: [600]u8 = undefined;

fn fail(comptime f: []const u8, a: anytype) bool {
    detail = std.fmt.bufPrint(&detail_b, f, a) catch "could not get a token";
    return false;
}

/// AWL_URL=gemini: the endpoint, from the environment and Google Cloud's own settings.
pub fn geminiUrl() error{NoProject}![]const u8 {
    var pb: [256]u8 = undefined;
    const env_project = sys.getenv("GOOGLE_CLOUD_PROJECT") orelse sys.getenv("CLOUDSDK_CORE_PROJECT");
    const api_key = sys.getenv("GEMINI_API_KEY") orelse sys.getenv("GOOGLE_API_KEY");
    const u = if (env_project == null and api_key != null)
        "https://generativelanguage.googleapis.com/v1beta/openai"
    else blk: {
        const project = env_project orelse adcProject(&pb) orelse gcloudProject(&pb) orelse return error.NoProject;
        const loc = sys.getenv("GOOGLE_CLOUD_LOCATION") orelse "global";
        var hb: [128]u8 = undefined;
        // global: aiplatform.googleapis.com; the multi-regions us and eu: aiplatform.us.rep.googleapis.com
        // (us-aiplatform.googleapis.com is refused); a region: us-central1-aiplatform.googleapis.com.
        const host = if (std.mem.eql(u8, loc, "global"))
            "aiplatform.googleapis.com"
        else if (std.mem.eql(u8, loc, "us") or std.mem.eql(u8, loc, "eu"))
            std.fmt.bufPrint(&hb, "aiplatform.{s}.rep.googleapis.com", .{loc}) catch unreachable
        else
            std.fmt.bufPrint(&hb, "{s}-aiplatform.googleapis.com", .{loc}) catch return error.NoProject;
        break :blk std.fmt.bufPrint(&url_b, "https://{s}/v1/projects/{s}/locations/{s}/endpoints/openapi", .{ host, project, loc }) catch return error.NoProject;
    };
    var eb: [720]u8 = undefined;
    const e = std.fmt.bufPrintZ(&eb, "AWL_URL={s}", .{u}) catch return u;
    @memcpy(env_b[0 .. e.len + 1], e[0 .. e.len + 1]);
    url_env = env_b[0..e.len :0];
    return u;
}
var env_b: [720]u8 = undefined;

/// Is this Google's server (sets `google` and `platform`)?
pub fn detect(u: http.Url) void {
    // AWL_AUTH=google: Agent Platform behind another name (Private Service Connect, a gateway).
    const forced = if (sys.getenv("AWL_AUTH")) |v| std.mem.eql(u8, v, "google") else false;
    google = forced or std.mem.endsWith(u8, u.name, ".googleapis.com");
    platform = forced or std.mem.endsWith(u8, u.name, "aiplatform.googleapis.com") or
        (std.mem.startsWith(u8, u.name, "aiplatform.") and std.mem.endsWith(u8, u.name, ".rep.googleapis.com"));
}

/// The key for this server, or null for none. False when a token was needed and could not be had (`detail` says why).
pub fn init(u: http.Url, key: *?[]const u8, gateway: ?[]const u8) bool {
    detect(u);
    if (sys.getenv("AWL_KEY")) |k| {
        key.* = k;
        return true;
    }
    if (sys.getenv("AWL_KEY_CMD") != null) {
        source = .cmd;
    } else if (platform) {
        source = if (adcUser()) .adc_user else if (adcPath(&path_b) != null) .gcloud_adc else .gcloud;
    } else {
        // The gateway key is this machine's: any other server AWL_URL names must not receive it.
        const local = !u.named and u.ip[0] == 127;
        key.* = if (google) (sys.getenv("GEMINI_API_KEY") orelse sys.getenv("GOOGLE_API_KEY")) else if (local) gateway else null;
        return true;
    }
    if (!fetch()) return false;
    key.* = tok_b[0..tok_n];
    return true;
}

/// Before a request: a token about to expire (or refused: `force`) is fetched again. False when
/// that failed (`detail` says why); the key stays as it was.
pub fn fresh(key: *?[]const u8, force: bool) bool {
    if (source == .fixed) return !force;
    if (!force and sys.wallSec() < expires - 300) return true;
    if (!fetch()) return false;
    key.* = tok_b[0..tok_n];
    return true;
}

/// Can a 401 be cured by fetching the token again?
pub fn refreshable() bool {
    return source != .fixed;
}

fn fetch() bool {
    return switch (source) {
        .fixed => true,
        .cmd => fromCmd(sys.getenv("AWL_KEY_CMD").?),
        .adc_user => refreshUser(),
        .gcloud_adc => fromCmd("gcloud auth application-default print-access-token"),
        .gcloud => fromCmd("gcloud auth print-access-token"),
    };
}

/// A token printed by a command: its first line. Taken to last 30 minutes (gcloud's last an hour; a
/// 401 sooner fetches it again).
fn fromCmd(cmd: []const u8) bool {
    var err_out: [400]u8 = undefined;
    var err_n: usize = 0;
    const n = run(cmd, &tok_b, &err_out, &err_n) orelse return fail("`{s}` failed: {s}", .{ cmd, std.mem.trim(u8, err_out[0..err_n], " \r\n") });
    const line = std.mem.trim(u8, tok_b[0 .. std.mem.indexOfScalar(u8, tok_b[0..n], '\n') orelse n], " \r\t");
    if (line.len == 0) return fail("`{s}` printed no token: {s}", .{ cmd, std.mem.trim(u8, err_out[0..err_n], " \r\n") });
    std.mem.copyForwards(u8, &tok_b, line);
    tok_n = line.len;
    expires = sys.wallSec() + 30 * 60;
    return true;
}

// ---- Application Default Credentials ----

var path_b: [4200]u8 = undefined;

/// The ADC file: GOOGLE_APPLICATION_CREDENTIALS, else gcloud's (CLOUDSDK_CONFIG, else ~/.config/gcloud).
fn adcPath(buf: []u8) ?[]const u8 {
    if (sys.getenv("GOOGLE_APPLICATION_CREDENTIALS")) |p| return if (p.len > 0) p else null;
    const p = if (sys.getenv("CLOUDSDK_CONFIG")) |d|
        std.fmt.bufPrint(buf, "{s}/application_default_credentials.json", .{d}) catch return null
    else if (sys.getenv("HOME")) |h|
        std.fmt.bufPrint(buf, "{s}/.config/gcloud/application_default_credentials.json", .{h}) catch return null
    else
        return null;
    return if (sys.exists(p)) p else null;
}

const Adc = struct {
    type: ?Str = null,
    client_id: ?Str = null,
    client_secret: ?Str = null,
    refresh_token: ?Str = null,
    quota_project_id: ?Str = null,
    token_uri: ?Str = null, // not in gcloud's file; honored when present (tests point it at a fake server)
};

var adc_file: [16384]u8 = undefined;
var adc_fba_b: [32768]u8 = undefined;

fn loadAdc() ?Adc {
    var pb: [4200]u8 = undefined;
    const p = adcPath(&pb) orelse return null;
    const text = sys.readFile(p, &adc_file) catch return null;
    var fba = std.heap.FixedBufferAllocator.init(&adc_fba_b);
    return std.json.parseFromSliceLeaky(Adc, fba.allocator(), text, .{ .ignore_unknown_fields = true }) catch null;
}

fn adcUser() bool {
    const a = loadAdc() orelse return false;
    const t = a.type orelse return false;
    return std.mem.eql(u8, t.v, "authorized_user") and a.refresh_token != null and a.client_id != null and a.client_secret != null;
}

fn adcProject(out: []u8) ?[]const u8 {
    const a = loadAdc() orelse return null;
    const q = (a.quota_project_id orelse return null).v;
    if (q.len == 0 or q.len > out.len) return null;
    @memcpy(out[0..q.len], q);
    return out[0..q.len];
}

fn gcloudProject(out: []u8) ?[]const u8 {
    var eb: [200]u8 = undefined;
    var en: usize = 0;
    const n = run("gcloud config get-value project", out, &eb, &en) orelse return null;
    const p = std.mem.trim(u8, out[0..n], " \r\n\t");
    if (p.len == 0 or std.mem.eql(u8, p, "(unset)")) return null;
    std.mem.copyForwards(u8, out, p);
    return out[0..p.len];
}

/// An authorized_user ADC file: its refresh token for an access token (OAuth 2.0, JSON body).
fn refreshUser() bool {
    const a = loadAdc() orelse return fail("cannot read the Application Default Credentials file", .{});
    const uri = if (a.token_uri) |t| t.v else "https://oauth2.googleapis.com/token";
    // scheme://host[:port] here, the rest is the request's path (parseUrl would add /v1 to it).
    const host_end = if (std.mem.indexOf(u8, uri, "://")) |i| (std.mem.indexOfScalarPos(u8, uri, i + 3, '/') orelse uri.len) else return fail("bad token_uri {s}", .{uri});
    var u = http.parseUrl(uri[0..host_end]) catch return fail("bad token_uri {s}", .{uri});
    u.base = "";
    const path = if (host_end < uri.len) uri[host_end..] else "/";
    http.resolve(&u) catch return fail("cannot resolve {s}", .{u.name});
    var body = Buf.init(16384);
    defer body.free();
    body.add("{\"grant_type\":\"refresh_token\",\"client_id\":");
    bufm.str(&body, a.client_id.?.v);
    body.add(",\"client_secret\":");
    bufm.str(&body, a.client_secret.?.v);
    body.add(",\"refresh_token\":");
    bufm.str(&body, a.refresh_token.?.v);
    body.byte('}');
    const fd = http.connect(u) catch |e| return fail("cannot reach {s} for a token: {s}", .{ u.name, @errorName(e) });
    var r = http.Response{ .fd = fd, .tls = u.tls };
    defer r.deinit();
    http.send(fd, u, "POST", path, null, &.{body.items()}, false) catch |e| return fail("token request failed: {s}", .{@errorName(e)});
    r.readHead() catch |e| return fail("token request failed: {s}", .{@errorName(e)});
    var b = Buf.init(1 << 20);
    defer b.free();
    while (r.body() catch null) |x| b.add(x);
    var fb: [32768]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fb);
    const T = struct { access_token: ?Str = null, expires_in: ?Int(i64) = null, error_description: ?Str = null, @"error": ?Str = null };
    const t = std.json.parseFromSliceLeaky(T, fba.allocator(), b.items(), .{ .ignore_unknown_fields = true }) catch T{};
    const at = t.access_token orelse {
        const why = if (t.error_description) |d| d.v else if (t.@"error") |e| e.v else b.items()[0..@min(b.len, 200)];
        return fail("Google refused the token refresh (HTTP {d}: {s}); run `gcloud auth application-default login`", .{ r.status, why });
    };
    if (at.v.len == 0 or at.v.len > tok_b.len) return fail("Google sent an unusable token", .{});
    @memcpy(tok_b[0..at.v.len], at.v);
    tok_n = at.v.len;
    expires = sys.wallSec() + (if (t.expires_in) |e| e.v else 3600);
    return true;
}

// ---- a command's output ----

/// Run `cmd` with /bin/sh as the user (not the model: no sandbox, awl's own environment), stdin
/// from /dev/null; stdout into `out` (its length is returned), stderr's start into `err`. Null when
/// it could not run, exited non-zero, took over a minute, or Ctrl-C stopped it.
fn run(cmd: []const u8, out: []u8, err: []u8, err_n: *usize) ?usize {
    err_n.* = 0;
    var po: [2]i32 = undefined;
    var pe: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&po, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    if (linux.errno(linux.pipe2(&pe, .{ .CLOEXEC = true })) != .SUCCESS) {
        sys.close(po[0]);
        sys.close(po[1]);
        return null;
    }
    var cb: [4096]u8 = undefined;
    const cz = sys.z(&cb, cmd);
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        for ([_]i32{ po[0], po[1], pe[0], pe[1] }) |f| sys.close(f);
        return null;
    }
    const pid: linux.pid_t = @intCast(pid_rc);
    if (pid == 0) {
        _ = linux.setsid(); // the terminal's Ctrl-C reaches awl, which stops this
        const devnull = linux.open("/dev/null", .{}, 0);
        _ = linux.dup2(@intCast(devnull), 0);
        _ = linux.dup2(po[1], 1);
        _ = linux.dup2(pe[1], 2);
        sys.unblockAll();
        var env: [1024]?[*:0]const u8 = undefined;
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", cz };
        _ = linux.execve("/bin/sh", &argv, sys.childEnvp(sys.envp, &env));
        linux.exit_group(127);
    }
    sys.close(po[1]);
    sys.close(pe[1]);
    defer sys.close(po[0]);
    defer sys.close(pe[0]);
    var n: usize = 0;
    var fds = [2]i32{ po[0], pe[0] }; // -1 once at end of file (poll skips it)
    var ok = true;
    const t0 = sys.nowNs();
    while (fds[0] >= 0 or fds[1] >= 0) {
        const left: i64 = 60_000 - @as(i64, @intCast((sys.nowNs() - t0) / std.time.ns_per_ms));
        if (left <= 0) {
            ok = false;
            break;
        }
        var p = [3]linux.pollfd{
            .{ .fd = fds[0], .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = fds[1], .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = sys.sigfd, .events = linux.POLL.IN, .revents = 0 },
        };
        const rc = sys.check(linux.poll(&p, if (sys.sigfd >= 0) 3 else 2, @intCast(left))) catch |e| {
            if (e == error.Interrupted) continue;
            ok = false;
            break;
        };
        if (rc == 0) continue;
        if (sys.sigfd >= 0 and p[2].revents != 0) {
            sys.drainSignals();
            ok = false;
            break;
        }
        var junk: [512]u8 = undefined;
        if (fds[0] >= 0 and p[0].revents != 0) {
            const k = sys.read(fds[0], if (n < out.len) out[n..] else &junk) catch 0;
            if (k == 0) fds[0] = -1 else if (n < out.len) n += k;
        }
        if (fds[1] >= 0 and p[1].revents != 0) {
            const room = err.len - err_n.*;
            const k = sys.read(fds[1], if (room > 0) err[err_n.*..] else &junk) catch 0;
            if (k == 0) fds[1] = -1 else if (room > 0) err_n.* += k;
        }
    }
    if (!ok) _ = linux.kill(-pid, .KILL);
    var status: u32 = 0;
    _ = linux.wait4(pid, &status, 0, null);
    if (!ok or status != 0) return null;
    return n;
}

test "geminiUrl: a project gives Gemini Enterprise's endpoint, global or regional" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const e1 = [_][*:0]const u8{ "GOOGLE_CLOUD_PROJECT=acme", "GEMINI_API_KEY=k" };
    sys.envp = &e1;
    try std.testing.expectEqualStrings("https://aiplatform.googleapis.com/v1/projects/acme/locations/global/endpoints/openapi", try geminiUrl());
    try std.testing.expectEqualStrings("AWL_URL=https://aiplatform.googleapis.com/v1/projects/acme/locations/global/endpoints/openapi", url_env.?);
    const e2 = [_][*:0]const u8{ "GOOGLE_CLOUD_PROJECT=acme", "GOOGLE_CLOUD_LOCATION=us-central1" };
    sys.envp = &e2;
    try std.testing.expectEqualStrings("https://us-central1-aiplatform.googleapis.com/v1/projects/acme/locations/us-central1/endpoints/openapi", try geminiUrl());
    // The multi-regions have their own host shape: us-aiplatform.googleapis.com is refused.
    const e4 = [_][*:0]const u8{ "GOOGLE_CLOUD_PROJECT=acme", "GOOGLE_CLOUD_LOCATION=us" };
    sys.envp = &e4;
    try std.testing.expectEqualStrings("https://aiplatform.us.rep.googleapis.com/v1/projects/acme/locations/us/endpoints/openapi", try geminiUrl());
    const e5 = [_][*:0]const u8{ "GOOGLE_CLOUD_PROJECT=acme", "GOOGLE_CLOUD_LOCATION=eu" };
    sys.envp = &e5;
    try std.testing.expectEqualStrings("https://aiplatform.eu.rep.googleapis.com/v1/projects/acme/locations/eu/endpoints/openapi", try geminiUrl());
    const e3 = [_][*:0]const u8{"GEMINI_API_KEY=k"};
    sys.envp = &e3;
    try std.testing.expectEqualStrings("https://generativelanguage.googleapis.com/v1beta/openai", try geminiUrl());
}

test "init: Gemini API key, AWL_KEY first, gateway key elsewhere" {
    const saved = sys.envp;
    defer sys.envp = saved;
    var key: ?[]const u8 = null;
    const e1 = [_][*:0]const u8{"GEMINI_API_KEY=gk"};
    sys.envp = &e1;
    try std.testing.expect(init(try http.parseUrl("https://generativelanguage.googleapis.com/v1beta/openai"), &key, "gw"));
    try std.testing.expectEqualStrings("gk", key.?);
    try std.testing.expect(google and !platform and !refreshable());
    try std.testing.expect(init(try http.parseUrl("http://127.0.0.1:12434"), &key, "gw"));
    try std.testing.expectEqualStrings("gw", key.?);
    try std.testing.expect(!google);
    const e2 = [_][*:0]const u8{ "AWL_KEY=mine", "GEMINI_API_KEY=gk" };
    sys.envp = &e2;
    try std.testing.expect(init(try http.parseUrl("https://aiplatform.googleapis.com/v1/projects/p/locations/global/endpoints/openapi"), &key, null));
    try std.testing.expectEqualStrings("mine", key.?);
    try std.testing.expect(platform);
    // A multi-region host is Agent Platform too: OAuth tokens, no model list.
    try std.testing.expect(init(try http.parseUrl("https://aiplatform.us.rep.googleapis.com/v1/projects/p/locations/us/endpoints/openapi"), &key, null));
    try std.testing.expect(google and platform);
}

test "init: the gateway key goes to this machine only" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const none = [_][*:0]const u8{};
    sys.envp = &none;
    for ([_][]const u8{ "http://127.0.0.1:12434", "http://localhost:9", "http://127.0.0.2:9" }) |u| {
        var key: ?[]const u8 = null;
        try std.testing.expect(init(try http.parseUrl(u), &key, "gw"));
        try std.testing.expectEqualStrings("gw", key.?);
    }
    for ([_][]const u8{ "https://api.example.com", "http://127.0.0.1.example.com", "http://192.168.1.5:12434" }) |u| {
        var key: ?[]const u8 = null;
        try std.testing.expect(init(try http.parseUrl(u), &key, "gw"));
        try std.testing.expect(key == null);
    }
}

test "AWL_KEY_CMD: the first line, fetched again on force" {
    const saved = sys.envp;
    defer sys.envp = saved;
    const e1 = [_][*:0]const u8{ "AWL_KEY_CMD=printf 'tok-1\\nignored\\n'", "PATH=/usr/bin:/bin" };
    sys.envp = &e1;
    var key: ?[]const u8 = null;
    try std.testing.expect(init(try http.parseUrl("http://127.0.0.1:9"), &key, null));
    try std.testing.expectEqualStrings("tok-1", key.?);
    try std.testing.expect(refreshable());
    try std.testing.expect(fresh(&key, true));
    try std.testing.expectEqualStrings("tok-1", key.?);
    const e2 = [_][*:0]const u8{ "AWL_KEY_CMD=echo oops >&2; exit 3", "PATH=/usr/bin:/bin" };
    sys.envp = &e2;
    try std.testing.expect(!fresh(&key, true));
    try std.testing.expect(std.mem.indexOf(u8, detail, "oops") != null);
    source = .fixed;
}
