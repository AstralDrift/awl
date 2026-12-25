//! quota: what the user's model accounts have used and how much is left, read from each account's
//! own usage APIs with the user's own login (docs/quota.md). One source so far, Google Cloud:
//!   - BigQuery: the user's tokens by day and model, from a view of the project's Vertex AI
//!     request-response logs (`usage_table`), as SESSION_USER() or `user`
//!   - Service Usage: the project's consumer quota limits for aiplatform.googleapis.com in `region`
//!   - Cloud Monitoring: the busiest minute of the last 24 h by model, and HTTP 429 counts
//! The account file is ~/.config/awl/accounts.json (AWL_ACCOUNTS=FILE or off). Nothing is read or
//! fetched at startup beyond that small file; nothing stays resident after a report.
const std = @import("std");
const sys = @import("sys.zig");
const http = @import("http.zig");
const sandbox = @import("sandbox.zig");
const auth = @import("auth.zig");
const agy = @import("agy.zig");
const session = @import("session.zig");
const bufm = @import("buf.zig");
const fit = @import("fit.zig");
const Buf = bufm.Buf;
const redact = @import("redact.zig");
const mcp = @import("mcp.zig");
const J = mcp.J;
const jget = mcp.get;
const jstr = mcp.str;

pub const Gcp = struct {
    project: []const u8 = "",
    region: []const u8 = "us-east4",
    location: []const u8 = "global",
    usage_table: []const u8 = "",
    user: []const u8 = "",
    token_cmd: []const u8 = "gcloud auth print-access-token",
    endpoint: []const u8 = "",
};

/// The Google Cloud account, or null for none (`why` says why, when there is a reason to tell).
pub var gcp: ?Gcp = null;
/// The accounts file read (or that would be): for messages.
pub var path: []const u8 = "";
pub var why: []const u8 = "";
var path_b: [4200]u8 = undefined;
var why_b: [700]u8 = undefined;
var cfg_b: [16 << 10]u8 = undefined; // the file's text: the strings in `gcp` point into it
var loaded = false;

fn note(comptime f: []const u8, a: anytype) void {
    why = std.fmt.bufPrint(&why_b, f, a) catch "the accounts file could not be read";
}

/// Read the accounts file once. The token command in it runs as the user, outside the sandbox, so
/// a file the model's commands could write (or swap) is not read.
pub fn load() void {
    if (loaded) return;
    loaded = true;
    if (sys.getenv("AWL_ACCOUNTS")) |v| if (v.len > 0) {
        if (std.mem.eql(u8, v, "off")) {
            note("AWL_ACCOUNTS=off", .{});
            return;
        }
        if (v[0] != '/' or !sandbox.plainFile(v)) {
            note("AWL_ACCOUNTS must be an absolute path to a file or off, not \"{s}\"", .{v});
            return;
        }
        path = v;
        return readFile();
    };
    path = sys.configPath(&path_b, "awl/accounts.json");
    readFile();
}

fn readFile() void {
    if (path.len == 0 or !sys.exists(path)) return;
    if (sandbox.exposed(path)) {
        note("{s} not read: the model's commands can write it, and its token_cmd runs outside the sandbox{s}", .{ path, if (sandbox.paths_only) ". Run awl quota in another folder, one that does not hold that file" else "" });
        return;
    }
    const text = sys.readFile(path, &cfg_b) catch {
        note("{s}: cannot read it (or it is over 16 KB)", .{path});
        return;
    };
    parse(text) catch |e| note("{s}: {s}", .{ path, switch (e) {
        error.NoProject => "\"gcp\" needs \"project\"",
        error.BadName => "a project, region, location or usage_table with characters other than letters, digits, - _ . (usage_table: DATASET.TABLE)",
        error.BadJson => "not valid JSON, or a key that is not a string",
    } });
}

var parse_b: [16 << 10]u8 = undefined;
fn parse(text: []const u8) !void {
    var fba = std.heap.FixedBufferAllocator.init(&parse_b);
    const al = fba.allocator();
    if (!(std.json.validate(al, text) catch false)) return error.BadJson;
    fba.reset();
    const g = jget(al, text, "gcp") orelse return;
    if (J.open(al, g, false) == null) return error.BadJson;
    const k = struct {
        fn v(a: std.mem.Allocator, o: []const u8, key: []const u8) !?[]const u8 {
            const x = jget(a, o, key) orelse return null;
            return jstr(a, x) orelse error.BadJson; // a key that is not a string
        }
    }.v;
    var c = Gcp{ .project = (try k(al, g, "project")) orelse "" };
    if (try k(al, g, "region")) |v| c.region = v;
    if (try k(al, g, "location")) |v| c.location = v;
    if (try k(al, g, "usage_table")) |v| c.usage_table = v;
    if (try k(al, g, "user")) |v| c.user = v;
    if (try k(al, g, "token_cmd")) |v| if (v.len > 0) {
        c.token_cmd = v;
    };
    if (try k(al, g, "endpoint")) |v| c.endpoint = std.mem.trimEnd(u8, v, "/");
    if (c.project.len == 0) return error.NoProject;
    // These go into URLs and the query's FROM: plain names only.
    if (!name(c.project, false) or !name(c.region, false) or !name(c.location, false) or (c.usage_table.len > 0 and !name(c.usage_table, true))) return error.BadName;
    if (c.usage_table.len > 0 and std.mem.count(u8, c.usage_table, ".") != 1) return error.BadName;
    gcp = c;
}

/// Letters, digits, - and _ (and . when `dots`; a trailing * for a wildcard table), not empty.
fn name(s: []const u8, dots: bool) bool {
    if (s.len == 0 or s.len > 200) return false;
    for (s, 0..) |ch, i| if (!(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or (dots and ch == '.') or (dots and ch == '*' and i == s.len - 1))) return false;
    return true;
}

/// Where the accounts file goes, for a message when there is none.
pub fn setupHint(out: *Buf) void {
    const from = out.len;
    defer fit.oneRow(out, from);
    if (why.len > 0) {
        out.print("no account: {s}", .{why});
        return;
    }
    out.print("no account: write {s} with {{\"gcp\":{{\"project\":\"PROJECT\"}}}} (docs/quota.md)", .{if (path.len > 0) path else "~/.config/awl/accounts.json"});
}

// ---- AWL_URL=gcp ----

var url_b: [600]u8 = undefined;
/// AWL_URL=gcp: Vertex AI's OpenAI-compatible endpoint in the account's project and location, with
/// the account's token command unless AWL_KEY or AWL_KEY_CMD is set. Null without an account.
pub fn vertexUrl() ?[]const u8 {
    load();
    const c = gcp orelse return null;
    const loc = c.location;
    var hb: [200]u8 = undefined;
    const host = if (c.endpoint.len > 0) c.endpoint else if (std.mem.eql(u8, loc, "global"))
        "https://aiplatform.googleapis.com"
    else if (std.mem.eql(u8, loc, "us") or std.mem.eql(u8, loc, "eu")) // the multi-regions have their own host
        std.fmt.bufPrint(&hb, "https://aiplatform.{s}.rep.googleapis.com", .{loc}) catch return null
    else
        std.fmt.bufPrint(&hb, "https://{s}-aiplatform.googleapis.com", .{loc}) catch return null;
    if (sys.getenv("AWL_KEY") == null and sys.getenv("AWL_KEY_CMD") == null) auth.default_cmd = c.token_cmd;
    return std.fmt.bufPrint(&url_b, "{s}/v1/projects/{s}/locations/{s}/endpoints/openapi", .{ host, c.project, loc }) catch null;
}

// ---- requests ----

var tok_b: [8192]u8 = undefined;
var tok_n: usize = 0;
var tok_at: i64 = 0;
var tok_why: []const u8 = "";
var tok_why_b: [500]u8 = undefined;

/// The account's access token: token_cmd's first line, kept 30 minutes. Null when it failed (tok_why).
fn token(c: Gcp) ?[]const u8 {
    if (tok_n > 0 and sys.wallSec() - tok_at < 30 * 60) return tok_b[0..tok_n];
    var eb: [400]u8 = undefined;
    var en: usize = 0;
    tok_n = 0;
    @memset(&tok_b, 0);
    const n = auth.run(c.token_cmd, &tok_b, &eb, &en) orelse {
        var said = Buf.init(4096);
        defer said.free();
        const printed = std.mem.sliceTo(&tok_b, 0);
        redact.addWithheld(&said, std.mem.trim(u8, eb[0..en], " \r\n"), std.mem.trim(u8, std.mem.sliceTo(printed, '\n'), " \r\t"), en == eb.len);
        var shown = Buf.init(8192);
        defer shown.free();
        redact.addSaid(&shown, said.items());
        tok_why = std.fmt.bufPrint(&tok_why_b, "`{s}` failed: {s}", .{ c.token_cmd, shown.items() }) catch "token_cmd failed";
        return null;
    };
    const line = std.mem.trim(u8, tok_b[0 .. std.mem.indexOfScalar(u8, tok_b[0..n], '\n') orelse n], " \r\t");
    if (line.len == 0) {
        tok_why = std.fmt.bufPrint(&tok_why_b, "`{s}` printed no token", .{c.token_cmd}) catch "no token";
        return null;
    }
    std.mem.copyForwards(u8, &tok_b, line);
    tok_n = line.len;
    tok_at = sys.wallSec();
    return tok_b[0..tok_n];
}

const Svc = enum { bigquery, monitoring, serviceusage };

/// One request to a Google API: the status (0 when there was no answer; `body` then says why) and
/// the reply in `body`. error.Cancel for Ctrl-C.
fn api(c: Gcp, svc: Svc, method: []const u8, target: []const u8, req: []const u8, body: *Buf) error{Cancel}!u16 {
    body.reset();
    const tok = token(c) orelse {
        body.add(tok_why);
        return 0;
    };
    var bb: [200]u8 = undefined;
    const base = if (c.endpoint.len > 0) c.endpoint else std.fmt.bufPrint(&bb, "https://{s}.googleapis.com", .{@tagName(svc)}) catch unreachable;
    var u = http.parseUrl(base) catch {
        body.print("endpoint {s} is not an http:// or https:// URL", .{base});
        return 0;
    };
    u.base = target;
    http.resolve(&u) catch |e| {
        if (e == error.Cancel) return error.Cancel;
        body.print("cannot resolve {s} ({s})", .{ u.name, http.unresolved(e) });
        return 0;
    };
    const keep_idle = http.idle_ms;
    http.idle_ms = 30_000;
    defer http.idle_ms = keep_idle;
    var hb: [300]u8 = undefined;
    http.api_head = std.fmt.bufPrint(&hb, "X-Goog-User-Project: {s}\r\n", .{c.project}) catch "";
    defer http.api_head = "";
    const fd = http.connect(u) catch |e| {
        if (e == error.Cancel) return error.Cancel;
        body.print("cannot connect to {s}{s}{s}", .{ u.name, if (e == error.Tls) ": " else "", if (e == error.Tls) @import("tls.zig").detail else "" });
        return 0;
    };
    var r = http.Response{ .fd = fd, .tls = u.tls };
    defer r.deinit();
    http.send(fd, u, method, "", tok, &.{req}, false) catch |e| {
        if (e == error.Cancel) return error.Cancel;
        body.print("the request to {s} failed", .{u.name});
        return 0;
    };
    r.readHead() catch |e| {
        if (e == error.Cancel) return error.Cancel;
        body.print("no HTTP reply from {s}", .{u.name});
        return 0;
    };
    while (r.body() catch |e| {
        if (e == error.Cancel) return error.Cancel;
        body.reset();
        body.print("the reply from {s} broke off", .{u.name});
        return 0;
    }) |b| {
        if (body.len + b.len > 32 << 20) break;
        body.add(b);
    }
    if (r.status == 401) tok_at = 0; // fetched again next time
    return r.status;
}

/// Why a request failed, one line: Google's error message, with what to do for the common ones.
fn failure(what: []const u8, status: u16, body: []const u8, out: *Buf) void {
    const from = out.len;
    defer fit.oneRow(out, from);
    out.print("{s}: ", .{what});
    if (status == 0) {
        redact.addWithheld(out, body, tok_b[0..tok_n], false);
        return;
    }
    var fb: [8 << 10]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fb);
    const al = fba.allocator();
    const msg = jstr(al, jget(al, jget(al, body, "error"), "message")) orelse "";
    if (std.mem.indexOf(u8, body, "VPC_SERVICE_CONTROLS") != null or std.mem.indexOf(u8, body, "vpcServiceControls") != null) {
        out.add("refused by VPC Service Controls: your organization's perimeter decides this (an access level or an ingress rule for you), not your IAM role");
        return;
    }
    const m = std.mem.trim(u8, msg[0..@min(msg.len, 400)], " \r\n");
    out.print("HTTP {d}{s}", .{ status, if (m.len > 0) ": " else "" });
    redact.addWithheld(out, m, tok_b[0..tok_n], msg.len > 400);
    if (status == 401) out.add(" (the token was refused: sign in again, for example `gcloud auth login`)");
    if (status == 403 and std.mem.indexOf(u8, msg, "quota project") == null) out.add(" (your account needs read access in the project: docs/quota.md lists the roles)");
}

// ---- the report ----

pub const Window = enum {
    @"24h",
    @"7d",
    @"30d",
    pub fn hours(w: Window) u32 {
        return switch (w) {
            .@"24h" => 24,
            .@"7d" => 168,
            .@"30d" => 720,
        };
    }
};

const Row = struct {
    key: []const u8 = "",
    requests: u64 = 0,
    input: u64 = 0,
    output: u64 = 0,
    total: u64 = 0,
    fn thinking(r: Row) u64 {
        return r.total -| (r.input + r.output);
    }
    fn add(r: *Row, o: Row) void {
        r.requests += o.requests;
        r.input += o.input;
        r.output += o.output;
        r.total += o.total;
    }
};

const Quota = struct { kind: []const u8, model: []const u8, limit: u64, peak: ?u64 = null };

const max_rows = 64;
pub const Report = struct {
    window: Window = .@"7d",
    usage: bool = false, // the BigQuery part was read
    sum: Row = .{},
    days: [max_rows]Row = undefined,
    n_days: usize = 0,
    models: [max_rows]Row = undefined,
    n_models: usize = 0,
    quotas: [max_rows]Quota = undefined,
    n_quotas: usize = 0,
    quota_read: bool = false,
    thr: [2]?u64 = .{ null, null }, // 429s in 24h, 7d
    errs: Buf = Buf.init(64 << 10), // one line per part that failed
    strs: Buf = Buf.init(1 << 20), // names the rows point into
    reply: Buf = Buf.init(64 << 20),

    pub fn deinit(r: *Report) void {
        r.errs.free();
        r.strs.free();
        r.reply.free();
    }
    fn keep(r: *Report, s: []const u8) []const u8 {
        const at = r.strs.len;
        r.strs.add(s);
        return r.strs.items()[at..];
    }
    fn fail(r: *Report, what: []const u8, status: u16) void {
        failure(what, status, r.reply.items(), &r.errs);
        r.errs.byte('\n');
    }
};

/// Read every part. `quotas_only` skips BigQuery (the brief lines). error.Cancel for Ctrl-C.
pub fn read(c: Gcp, w: Window, user: []const u8, quotas_only: bool, r: *Report) error{Cancel}!void {
    r.window = w;
    if (!quotas_only and c.usage_table.len > 0) try readUsage(c, w, user, r);
    try readQuotas(c, r);
    try readThrottles(c, r);
}

fn usageSql(c: Gcp, out: *Buf, hours: u32, dry: bool) void {
    const dot = std.mem.indexOfScalar(u8, c.usage_table, '.').?;
    out.add("{\"useLegacySql\":false,\"timeoutMs\":30000,\"parameterMode\":\"NAMED\"");
    if (dry) out.add(",\"dryRun\":true");
    out.add(",\"query\":");
    var q = Buf.init(8 << 10);
    defer q.free();
    q.add("SELECT FORMAT_TIMESTAMP('%Y-%m-%d', timestamp, @tz) AS day, COALESCE(labels.model, 'unknown') AS model, COUNT(1) AS requests,\n");
    const m = "jsonpayload_v1_inferenceresponselog.metadata.";
    for ([_][]const u8{ "prompttokencount", "candidatestokencount", "totaltokencount" }, 0..) |col, i| q.print("  SUM(COALESCE(SAFE_CAST({s}{s} AS INT64), 0)){s}\n", .{ m, col, if (i < 2) "," else "" });
    q.print("FROM `{s}.{s}.{s}`\n", .{ c.project, c.usage_table[0..dot], c.usage_table[dot + 1 ..] });
    q.add("WHERE (labels.user_id = CONCAT('user:', IF(@user_email = '', SESSION_USER(), @user_email)) OR labels.user_id = IF(@user_email = '', SESSION_USER(), @user_email))\n");
    q.add("  AND timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL @hours HOUR)\n");
    if (std.mem.endsWith(u8, c.usage_table, "*")) q.add("  AND _TABLE_SUFFIX >= FORMAT_DATE('%Y%m%d', DATE(TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL @hours HOUR)))\n");
    q.add("GROUP BY day, model ORDER BY day DESC, model");
    bufm.str(out, q.items());
    out.add(",\"queryParameters\":[");
    out.print("{{\"name\":\"hours\",\"parameterType\":{{\"type\":\"INT64\"}},\"parameterValue\":{{\"value\":\"{d}\"}}}},", .{hours});
    out.add("{\"name\":\"tz\",\"parameterType\":{\"type\":\"STRING\"},\"parameterValue\":{\"value\":\"UTC\"}},");
    out.add("{\"name\":\"user_email\",\"parameterType\":{\"type\":\"STRING\"},\"parameterValue\":{\"value\":");
    bufm.str(out, c.user);
    out.add("}}]}");
}

fn readUsage(c: Gcp, w: Window, user: []const u8, r: *Report) error{Cancel}!void {
    var cc = c;
    if (user.len > 0) cc.user = user;
    var req = Buf.init(64 << 10);
    defer req.free();
    usageSql(cc, &req, w.hours(), false);
    var tb: [300]u8 = undefined;
    const target = std.fmt.bufPrint(&tb, "/bigquery/v2/projects/{s}/queries", .{c.project}) catch return;
    const st = try api(c, .bigquery, "POST", target, req.items(), &r.reply);
    if (st != 200) return r.fail("BigQuery", st);
    addUsage(r);
}

fn addUsage(r: *Report) void {
    var sb = Scratch{};
    defer sb.deinit();
    const al = sb.get();
    const body = r.reply.items();
    if (J.open(al, body, false) == null) {
        r.errs.add("BigQuery: a reply that is not the query's rows\n");
        return;
    }
    if (!std.mem.eql(u8, jget(al, body, "jobComplete") orelse "", "true")) {
        r.errs.add("BigQuery: the query took over 30 seconds; try a shorter --window\n");
        return;
    }
    r.usage = true;
    var rows = J.open(al, jget(al, body, "rows") orelse "[]", true) orelse return;
    while (rows.item()) |row| {
        var f: [6][]const u8 = .{""} ** 6;
        var cells = J.open(al, jget(al, row, "f") orelse continue, true) orelse continue;
        var n: usize = 0;
        while (cells.item()) |cell| : (n += 1) {
            if (n < 6) f[n] = jstr(al, jget(al, cell, "v")) orelse "";
        }
        if (n < 6) continue;
        const one = Row{ .requests = num(f[2]), .input = num(f[3]), .output = num(f[4]), .total = num(f[5]) };
        r.sum.add(one);
        into(r, &r.days, &r.n_days, if (f[0].len > 0) f[0] else "?", one);
        into(r, &r.models, &r.n_models, if (f[1].len > 0) f[1] else "unknown", one);
    }
    for (1..@max(1, r.n_models)) |i| { // the biggest first (at most 64)
        var j = i;
        while (j > 0 and r.models[j - 1].total < r.models[j].total) : (j -= 1) std.mem.swap(Row, &r.models[j - 1], &r.models[j]);
    }
}

fn shortName(s: []const u8) []const u8 {
    return s[0..@min(s.len, 120)];
}

fn into(r: *Report, rows: *[max_rows]Row, n: *usize, full: []const u8, one: Row) void {
    const key = shortName(full);
    for (rows[0..n.*]) |*x| if (std.mem.eql(u8, x.key, key)) {
        x.add(one);
        return;
    };
    if (n.* == max_rows) return;
    rows[n.*] = one;
    rows[n.*].key = r.keep(key);
    n.* += 1;
}

fn readQuotas(c: Gcp, r: *Report) error{Cancel}!void {
    var page_tok_b: [512]u8 = undefined;
    var page_tok: []const u8 = "";
    var pages: usize = 0;
    var sb = Scratch{};
    defer sb.deinit();
    while (pages < 30) : (pages += 1) {
        var target = Buf.init(4096);
        defer target.free();
        target.print("/v1beta1/projects/{s}/services/aiplatform.googleapis.com/consumerQuotaMetrics?view=FULL&pageSize=100{s}", .{ c.project, if (page_tok.len > 0) "&pageToken=" else "" });
        pct(&target, page_tok);
        const st = try api(c, .serviceusage, "GET", target.items(), "", &r.reply);
        if (st != 200) return r.fail("Service Usage (quota limits)", st);
        const al = sb.get();
        const body = r.reply.items();
        if (J.open(al, body, false) == null) {
            r.errs.add("Service Usage (quota limits): a reply that is not a list of quotas\n");
            return;
        }
        r.quota_read = true;
        var ms = J.open(al, jget(al, body, "metrics") orelse "[]", true) orelse return;
        while (ms.item()) |m| {
            // per-minute generate-content limits: the ones a model call runs into
            const metric = jstr(al, jget(al, m, "metric")) orelse continue;
            if (std.mem.indexOf(u8, metric, "generate_content") == null) continue;
            const kind: []const u8 = if (std.mem.indexOf(u8, metric, "input_token") != null) "input tokens" else if (std.mem.indexOf(u8, metric, "output_token") != null) "output tokens" else if (std.mem.indexOf(u8, metric, "token") != null) "tokens" else if (std.mem.indexOf(u8, metric, "request") != null) "requests" else continue;
            var ls = J.open(al, jget(al, m, "consumerQuotaLimits") orelse continue, true) orelse continue;
            while (ls.item()) |l| {
                if (!std.mem.startsWith(u8, jstr(al, jget(al, l, "unit")) orelse "", "1/min")) continue;
                var bs = J.open(al, jget(al, l, "quotaBuckets") orelse continue, true) orelse continue;
                while (bs.item()) |b| {
                    const d = jget(al, b, "dimensions");
                    if (jstr(al, jget(al, d, "region"))) |reg| if (!std.mem.eql(u8, reg, c.region)) continue;
                    const lim = std.fmt.parseInt(i64, jstr(al, jget(al, b, "effectiveLimit")) orelse "-1", 10) catch -1;
                    if (lim <= 0) continue; // -1: unlimited
                    addQuota(r, kind, jstr(al, jget(al, d, "base_model")) orelse "all models", @intCast(lim));
                }
            }
        }
        const next = jstr(al, jget(al, body, "nextPageToken")) orelse "";
        if (next.len == 0 or next.len > page_tok_b.len) break;
        @memcpy(page_tok_b[0..next.len], next);
        page_tok = page_tok_b[0..next.len];
    }
    try readPeaks(c, r);
}

/// One limit per kind and model: the smallest is the one that binds.
fn addQuota(r: *Report, kind: []const u8, base_model: []const u8, lim: u64) void {
    const model = shortName(base_model);
    for (r.quotas[0..r.n_quotas]) |*q| if (std.mem.eql(u8, q.kind, kind) and std.mem.eql(u8, q.model, model)) {
        q.limit = @min(q.limit, lim);
        return;
    };
    if (r.n_quotas == max_rows) return;
    r.quotas[r.n_quotas] = .{ .kind = kind, .model = r.keep(model), .limit = lim };
    r.n_quotas += 1;
}

/// Monitoring's time-series query string for `filter`, over the last `secs`, summed per `period`.
fn tsTarget(c: Gcp, filter: []const u8, secs: i64, period: i64, by_model: bool, out: []u8) ?[]const u8 {
    var w = Buf.init(16 << 10);
    defer w.free();
    w.print("/v3/projects/{s}/timeSeries?filter=", .{c.project});
    pct(&w, filter);
    var s0: [24]u8 = undefined;
    var s1: [24]u8 = undefined;
    const now = sys.wallSec();
    w.print("&interval.startTime={s}&interval.endTime={s}", .{ session.stamp((now - secs) * 1000, &s0), session.stamp(now * 1000, &s1) });
    w.print("&aggregation.alignmentPeriod={d}s&aggregation.perSeriesAligner=ALIGN_SUM&aggregation.crossSeriesReducer=REDUCE_SUM", .{period});
    if (by_model) w.add("&aggregation.groupByFields=resource.label.model_user_id");
    if (w.len > out.len) return null;
    @memcpy(out[0..w.len], w.items());
    return out[0..w.len];
}

fn pct(out: *Buf, s: []const u8) void {
    for (s) |ch| if (std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_' or ch == '.' or ch == '~') out.byte(ch) else out.print("%{X:0>2}", .{ch});
}

/// A time series request: each series' model label and the largest and summed point, by `each`.
fn timeSeries(c: Gcp, target: []const u8, r: *Report, ctx: anytype, comptime each: fn (@TypeOf(ctx), []const u8, u64, u64) void) error{Cancel}!bool {
    const st = try api(c, .monitoring, "GET", target, "", &r.reply);
    if (st != 200) {
        r.fail("Cloud Monitoring", st);
        return false;
    }
    var sb = Scratch{};
    defer sb.deinit();
    const al = sb.get();
    const body = r.reply.items();
    if (J.open(al, body, false) == null) {
        r.errs.add("Cloud Monitoring: a reply that is not a time series\n");
        return false;
    }
    var ss = J.open(al, jget(al, body, "timeSeries") orelse "[]", true) orelse return true;
    while (ss.item()) |s| {
        const model = jstr(al, jget(al, jget(al, jget(al, s, "resource"), "labels"), "model_user_id")) orelse "";
        var peak: u64 = 0;
        var sum: u64 = 0;
        if (J.open(al, jget(al, s, "points") orelse "[]", true)) |ps0| {
            var ps = ps0;
            while (ps.item()) |p| {
                const v = num(jstr(al, jget(al, jget(al, p, "value"), "int64Value")) orelse "0");
                peak = @max(peak, v);
                sum += v;
            }
        }
        each(ctx, model, peak, sum);
    }
    return true;
}

fn num(s: []const u8) u64 {
    return std.fmt.parseInt(u64, s, 10) catch 0;
}

/// Room for one reply's walk (escaped strings only): reserved, touched as used, handed back.
const Scratch = struct {
    b: Buf = Buf.init(64 << 20),
    fba: std.heap.FixedBufferAllocator = undefined,
    fn get(s: *Scratch) std.mem.Allocator {
        if (s.b.base == null) _ = s.b.extend(0);
        s.fba = std.heap.FixedBufferAllocator.init(s.b.base.?[0..s.b.cap]);
        return s.fba.allocator();
    }
    fn deinit(s: *Scratch) void {
        s.b.len = s.fba.end_index;
        s.b.free();
    }
};

const Peaks = struct {
    r: *Report,
    kind: []const u8,
    all: u64 = 0,
    fn add(x: *Peaks, model: []const u8, peak: u64, _: u64) void {
        x.all = @max(x.all, peak);
        for (x.r.quotas[0..x.r.n_quotas]) |*q| if (std.mem.eql(u8, q.kind, x.kind) and std.mem.eql(u8, q.model, shortName(model))) {
            q.peak = @max(q.peak orelse 0, peak);
        };
    }
};

/// The busiest minute of the last 24 h, by model: tokens (token_count) and requests (model_invocation_count).
fn readPeaks(c: Gcp, r: *Report) error{Cancel}!void {
    if (r.n_quotas == 0) return;
    for ([_]struct { kind: []const u8, metric: []const u8, label: []const u8 = "" }{
        .{ .kind = "input tokens", .metric = "token_count", .label = " AND metric.label.type=\"input\"" },
        .{ .kind = "output tokens", .metric = "token_count", .label = " AND metric.label.type=\"output\"" },
        .{ .kind = "tokens", .metric = "token_count" },
        .{ .kind = "requests", .metric = "model_invocation_count" },
    }) |k| {
        var want = false;
        for (r.quotas[0..r.n_quotas]) |q| want = want or std.mem.eql(u8, q.kind, k.kind);
        if (!want) continue;
        var fbuf: [600]u8 = undefined;
        const filter = std.fmt.bufPrint(&fbuf, "metric.type=\"aiplatform.googleapis.com/publisher/online_serving/{s}\" AND resource.type=\"aiplatform.googleapis.com/PublisherModel\" AND resource.label.location=\"{s}\"{s}", .{ k.metric, c.region, k.label }) catch return;
        var tb: [16 << 10]u8 = undefined;
        const target = tsTarget(c, filter, 24 * 3600, 60, true, &tb) orelse return;
        var ctx = Peaks{ .r = r, .kind = k.kind };
        if (!try timeSeries(c, target, r, &ctx, Peaks.add)) return;
        // a limit seen, no traffic for its model: a peak of 0; a limit for all models: the busiest model's
        for (r.quotas[0..r.n_quotas]) |*q| if (std.mem.eql(u8, q.kind, k.kind) and q.peak == null) {
            q.peak = if (std.mem.eql(u8, q.model, "all models")) ctx.all else 0;
        };
    }
}

/// HTTP 429s from Vertex AI in the last 24 h and 7 days.
fn readThrottles(c: Gcp, r: *Report) error{Cancel}!void {
    const filter = "metric.type=\"serviceruntime.googleapis.com/api/request_count\" AND resource.type=\"consumed_api\" AND resource.label.service=\"aiplatform.googleapis.com\" AND metric.label.response_code=\"429\"";
    for ([_]i64{ 24 * 3600, 7 * 24 * 3600 }, 0..) |secs, i| {
        var tb: [16 << 10]u8 = undefined;
        const target = tsTarget(c, filter, secs, secs, false, &tb) orelse return;
        var n: u64 = 0;
        if (!try timeSeries(c, target, r, &n, struct {
            fn f(x: *u64, _: []const u8, _: u64, sum: u64) void {
                x.* += sum;
            }
        }.f)) return;
        r.thr[i] = n;
    }
}

// ---- output ----

fn tk(n: u64, b: []u8) []const u8 {
    return @import("agent.zig").fmtTokens(n, b);
}

/// The panel, as text (the TUI, `awl quota`, the quota tool).
pub fn render(c: Gcp, r: *Report, out: *Buf) void {
    var b: [16]u8 = undefined;
    out.print("Google Cloud: {s}, {s}, last {s}\n", .{ c.project, c.region, @tagName(r.window) });
    if (c.usage_table.len == 0) {
        out.add("your tokens: set usage_table in the accounts file (a BigQuery view of the project's Vertex AI logs) to see them\n");
    } else if (r.usage) {
        const s = r.sum;
        out.add("your tokens: ");
        out.add(tk(s.input, &b));
        out.add(" in, ");
        out.add(tk(s.output, &b));
        out.add(" out, ");
        out.add(tk(s.thinking(), &b));
        out.print(" thinking; {d} requests\n", .{s.requests});
        if (r.n_days > 0) {
            for ([_][]const Row{ r.days[0..r.n_days], r.models[0..r.n_models] }, 0..) |rows, i| {
                const kw: usize = if (i == 0) 12 else 22;
                cols(out, if (i == 0) "day" else "model", kw, &.{ "requests", "in", "out", "thinking", "total" }, i == 0);
                for (rows) |d| {
                    var nb: [5][16]u8 = undefined;
                    const req = std.fmt.bufPrint(&nb[0], "{d}", .{d.requests}) catch "";
                    cols(out, d.key, kw, &.{ req, tk(d.input, &nb[1]), tk(d.output, &nb[2]), tk(d.thinking(), &nb[3]), tk(d.total, &nb[4]) }, i == 0);
                }
            }
        }
    }
    if (r.quota_read) {
        if (r.n_quotas == 0) out.print("project quota: no per-minute generate-content limits in {s}\n", .{c.region}) else {
            out.print("project quota: peak 1-minute use in the last 24h against the limit in {s}\n", .{c.region});
            for (r.quotas[0..r.n_quotas]) |q| {
                out.add("  ");
                out.add(q.kind);
                pad(out, " per minute", 26 - q.kind.len, false);
                pad(out, q.model, 22, false);
                out.byte(' ');
                var used: [40]u8 = undefined;
                var lb: [16]u8 = undefined;
                if (q.peak) |p| {
                    pad(out, std.fmt.bufPrint(&used, "{s} of {s}", .{ tk(p, &b), tk(q.limit, &lb) }) catch "", 16, true);
                    pad(out, std.fmt.bufPrint(&lb, "{d}%", .{p * 100 / q.limit}) catch "", 5, true);
                } else {
                    out.add("limit ");
                    out.add(tk(q.limit, &b));
                }
                out.byte('\n');
            }
        }
    }
    if (r.thr[0] != null or r.thr[1] != null) {
        out.add("throttled (HTTP 429): ");
        if (r.thr[0]) |n| out.print("{d} in 24h", .{n});
        if (r.thr[1]) |n| out.print("{s}{d} in 7d", .{ if (r.thr[0] != null) ", " else "", n });
        out.byte('\n');
    }
    out.add(r.errs.items());
}

/// `s` padded with spaces to `w` columns (on the left when `right`).
fn pad(out: *Buf, text: []const u8, w: usize, right: bool) void {
    const s = fit.row(text, std.math.maxInt(usize));
    const n = std.unicode.utf8CountCodepoints(s) catch s.len;
    if (!right) out.add(s);
    for (n..@max(n, w)) |_| out.byte(' ');
    if (right) out.add(s);
}

/// A table row: `key` in `kw` columns, then each value right-aligned in 9 ("thinking" left out of the day table).
fn cols(out: *Buf, key: []const u8, kw: usize, vals: []const []const u8, days: bool) void {
    out.add("  ");
    pad(out, key, kw, false);
    for (vals, 0..) |v, i| if (!(days and i == 3)) pad(out, v, 9, true);
    out.byte('\n');
}

/// A line or two for the agy tool's quota error and /agy: the busiest limit and the throttling.
pub fn brief(out: *Buf) error{Cancel}!void {
    load();
    const c = gcp orelse return;
    var r = Report{};
    defer r.deinit();
    try read(c, .@"7d", "", true, &r);
    var top: ?Quota = null;
    for (r.quotas[0..r.n_quotas]) |q| if (q.peak) |p| {
        if (top == null or p * 1000 / q.limit > top.?.peak.? * 1000 / top.?.limit) top = q;
    };
    var b: [2][16]u8 = undefined;
    out.print("project {s} ({s}):", .{ c.project, c.region });
    if (top) |q| out.print(" busiest limit {s} per minute for {s}, peak {s} of {s} ({d}%) in the last 24h;", .{ q.kind, fit.row(q.model, 200), tk(q.peak.?, &b[0]), tk(q.limit, &b[1]), q.peak.? * 100 / q.limit });
    if (r.thr[0]) |n| out.print(" throttled (HTTP 429) {d} times in 24h", .{n});
    if (r.thr[1]) |n| out.print(", {d} in 7d", .{n});
    if (r.errs.len > 0) {
        out.add(" (");
        out.add(std.mem.trimEnd(u8, r.errs.items(), "\n"));
        out.add(")");
    }
    out.byte('\n');
}

fn json(c: Gcp, r: *Report, out: *Buf) void {
    out.add("{\"gcp\":{\"project\":");
    bufm.str(out, c.project);
    out.add(",\"region\":");
    bufm.str(out, c.region);
    out.print(",\"window\":\"{s}\"", .{@tagName(r.window)});
    if (r.usage) {
        const s = r.sum;
        out.print(",\"tokens\":{{\"requests\":{d},\"input\":{d},\"output\":{d},\"thinking\":{d},\"total\":{d}}}", .{ s.requests, s.input, s.output, s.thinking(), s.total });
        for ([_][]const Row{ r.days[0..r.n_days], r.models[0..r.n_models] }, 0..) |rows, i| {
            out.add(if (i == 0) ",\"days\":[" else ",\"models\":[");
            for (rows, 0..) |d, j| {
                out.add(if (j > 0) ",{" else "{");
                out.add(if (i == 0) "\"day\":" else "\"model\":");
                bufm.str(out, d.key);
                out.print(",\"requests\":{d},\"input\":{d},\"output\":{d},\"thinking\":{d},\"total\":{d}}}", .{ d.requests, d.input, d.output, d.thinking(), d.total });
            }
            out.byte(']');
        }
    }
    if (r.quota_read) {
        out.add(",\"quotas\":[");
        for (r.quotas[0..r.n_quotas], 0..) |q, j| {
            out.print("{s}{{\"kind\":\"{s}\",\"model\":", .{ if (j > 0) "," else "", q.kind });
            bufm.str(out, q.model);
            out.print(",\"limit\":{d}", .{q.limit});
            if (q.peak) |p| out.print(",\"peak\":{d}", .{p});
            out.byte('}');
        }
        out.byte(']');
    }
    if (r.thr[0] != null or r.thr[1] != null) {
        out.add(",\"throttled\":{");
        if (r.thr[0]) |n| out.print("\"24h\":{d}", .{n});
        if (r.thr[1]) |n| out.print("{s}\"7d\":{d}", .{ if (r.thr[0] != null) "," else "", n });
        out.byte('}');
    }
    out.add(",\"errors\":[");
    var it = std.mem.tokenizeScalar(u8, r.errs.items(), '\n');
    var j: usize = 0;
    while (it.next()) |l| : (j += 1) {
        if (j > 0) out.byte(',');
        bufm.str(out, l);
    }
    out.add("]}}\n");
}

/// The quota tool and /quota: the panel for `w`, or how to set up an account. False when a part failed.
pub fn panel(w: Window, out: *Buf) error{Cancel}!bool {
    load();
    const c = gcp orelse {
        setupHint(out);
        return false;
    };
    var r = Report{};
    defer r.deinit();
    try read(c, w, "", false, &r);
    render(c, &r, out);
    return r.errs.len == 0;
}

// ---- doctor ----

/// Each step from the account file to agy: "ok", "FAIL" or "skip" and what to do. False when one failed.
pub fn doctor(out: *Buf) error{Cancel}!bool {
    load();
    const c = gcp orelse {
        out.add("FAIL account: ");
        setupHint(out);
        out.byte('\n');
        return false;
    };
    var good = true;
    var r = Report{};
    defer r.deinit();
    const step = struct {
        fn f(o: *Buf, ok: *bool, pass: bool, what: []const u8, comptime fmt: []const u8, a: anytype) void {
            o.print("{s} {s}: ", .{ if (pass) "ok  " else "FAIL", what });
            const from = o.len;
            o.print(fmt, a);
            fit.oneRow(o, from);
            o.byte('\n');
            ok.* = ok.* and pass;
        }
    }.f;
    step(out, &good, true, "account", "{s}: project {s}, region {s}", .{ path, c.project, c.region });
    if (token(c) == null) {
        step(out, &good, false, "token", "{s}", .{tok_why});
        return false;
    }
    step(out, &good, true, "token", "`{s}` printed one", .{c.token_cmd});
    var tb: [1024]u8 = undefined;
    if (c.usage_table.len == 0) out.add("skip BigQuery: no usage_table in the account file (your tokens by day and model need one)\n") else {
        var req = Buf.init(64 << 10);
        defer req.free();
        usageSql(c, &req, 1, true);
        const target = std.fmt.bufPrint(&tb, "/bigquery/v2/projects/{s}/queries", .{c.project}) catch "";
        const st = try api(c, .bigquery, "POST", target, req.items(), &r.reply);
        if (st == 200) step(out, &good, true, "BigQuery", "{s}.{s} can be queried (a dry run)", .{ c.project, c.usage_table }) else {
            var e = Buf.init(4096);
            defer e.free();
            failure("", st, r.reply.items(), &e);
            step(out, &good, false, "BigQuery", "{s}", .{e.items()[2..]});
        }
    }
    {
        const filter = "metric.type=\"serviceruntime.googleapis.com/api/request_count\" AND resource.type=\"consumed_api\" AND resource.label.service=\"aiplatform.googleapis.com\"";
        var tsb: [16 << 10]u8 = undefined;
        const target = tsTarget(c, filter, 3600, 3600, false, &tsb) orelse "";
        const st = try api(c, .monitoring, "GET", target, "", &r.reply);
        if (st == 200) step(out, &good, true, "Cloud Monitoring", "the project's Vertex AI metrics can be read", .{}) else {
            var e = Buf.init(4096);
            defer e.free();
            failure("", st, r.reply.items(), &e);
            step(out, &good, false, "Cloud Monitoring", "{s}", .{e.items()[2..]});
        }
    }
    {
        const target = std.fmt.bufPrint(&tb, "/v1/projects/{s}/services/aiplatform.googleapis.com", .{c.project}) catch "";
        const st = try api(c, .serviceusage, "GET", target, "", &r.reply);
        const enabled = st == 200 and std.mem.indexOf(u8, r.reply.items(), "\"ENABLED\"") != null;
        if (enabled) step(out, &good, true, "Service Usage", "Vertex AI is enabled in {s} and its quotas can be read", .{c.project}) else if (st == 200) step(out, &good, false, "Service Usage", "Vertex AI (aiplatform.googleapis.com) is not enabled in {s}", .{c.project}) else {
            var e = Buf.init(4096);
            defer e.free();
            failure("", st, r.reply.items(), &e);
            step(out, &good, false, "Service Usage", "{s}", .{e.items()[2..]});
        }
    }
    if (agy.path.len == 0) agy.find();
    if (agy.path.len == 0) out.print("skip agy: {s}\n", .{if (agy.why_not.len > 0) fit.row(agy.why_not, 400) else "Antigravity's agy CLI is not installed"}) else {
        var cb: [4200]u8 = undefined;
        var o: [4096]u8 = undefined;
        var eb: [400]u8 = undefined;
        var en: usize = 0;
        const cmd = std.fmt.bufPrint(&cb, "'{s}' login --status", .{agy.path}) catch "";
        const signed = auth.run(cmd, &o, &eb, &en) != null;
        step(out, &good, signed, "agy", "{s} {s}", .{ agy.path, if (signed) "is signed in" else "is not signed in: run agy once in a terminal and sign in" });
    }
    return good;
}

// ---- awl quota ----

const usage_text =
    \\usage: awl quota [doctor] [--window 24h|7d|30d] [--user EMAIL] [--json]
    \\  what your model accounts have used and how much is left (docs/quota.md);
    \\  the accounts are in ~/.config/awl/accounts.json (AWL_ACCOUNTS=FILE)
    \\
;

/// `awl quota …`: 0, 1 when a part could not be read, 2 for bad arguments or no account.
pub fn main(args: []const [*:0]const u8) u8 {
    sys.setupSignals();
    var w: Window = .@"7d";
    var user: []const u8 = "";
    var as_json = false;
    var doc = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = std.mem.span(args[i]);
        const more = i + 1 < args.len;
        if (std.mem.eql(u8, a, "doctor") and i == 0) {
            doc = true;
        } else if (std.mem.eql(u8, a, "--json")) {
            as_json = true;
        } else if (std.mem.eql(u8, a, "--window") and more) {
            i += 1;
            w = std.meta.stringToEnum(Window, std.mem.span(args[i])) orelse return bad();
        } else if (std.mem.eql(u8, a, "--user") and more) {
            i += 1;
            user = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            sys.writeAll(sys.stdout, usage_text) catch {};
            return 0;
        } else return bad();
    }
    // the same answer as a session here gives to whether commands could write the accounts file
    var cb: [4096]u8 = undefined;
    const rc = std.os.linux.getcwd(&cb, cb.len);
    sandbox.paths_only = true;
    sandbox.setup(@import("agent.zig").projectRoot(if (std.os.linux.errno(rc) == .SUCCESS) std.mem.sliceTo(&cb, 0) else "."));
    @import("mcp.zig").hide();
    load();
    var out = Buf.init(64 << 20);
    defer out.free();
    const c = gcp orelse {
        setupHint(&out);
        out.byte('\n');
        sys.writeAll(sys.stderr, out.items()) catch {};
        return 2;
    };
    if (doc) {
        const good = doctor(&out) catch return 130;
        sys.writeAll(sys.stdout, out.items()) catch {};
        return if (good) 0 else 1;
    }
    var r = Report{};
    defer r.deinit();
    read(c, w, user, false, &r) catch return 130;
    if (as_json) {
        var plain = Buf.init(64 << 20);
        defer plain.free();
        json(c, &r, &plain);
        fit.addJson(&out, plain.items());
    } else render(c, &r, &out);
    sys.writeAll(sys.stdout, out.items()) catch {};
    return if (r.errs.len == 0) 0 else 1;
}

fn bad() u8 {
    sys.writeAll(sys.stderr, usage_text) catch {};
    return 2;
}

test "accounts file: defaults, names checked, usage_table is DATASET.TABLE" {
    gcp = null;
    try parse("{\"gcp\":{\"project\":\"p-1\"}}");
    try std.testing.expectEqualStrings("us-east4", gcp.?.region);
    try std.testing.expectEqualStrings("gcloud auth print-access-token", gcp.?.token_cmd);
    try parse("{\"gcp\":{\"project\":\"p\",\"usage_table\":\"ds.t_*\",\"endpoint\":\"http://h:1/\"}}");
    try std.testing.expectEqualStrings("http://h:1", gcp.?.endpoint);
    try std.testing.expectError(error.NoProject, parse("{\"gcp\":{\"region\":\"x\"}}"));
    try std.testing.expectError(error.BadName, parse("{\"gcp\":{\"project\":\"p/../x\"}}"));
    try std.testing.expectError(error.BadName, parse("{\"gcp\":{\"project\":\"p\",\"usage_table\":\"t` OR 1\"}}"));
    try std.testing.expectError(error.BadName, parse("{\"gcp\":{\"project\":\"p\",\"usage_table\":\"a.b.c\"}}"));
    gcp = null;
}

test "the usage query: the table quoted once, parameters named, a dry run asks for nothing" {
    var b = Buf.init(64 << 10);
    defer b.free();
    usageSql(.{ .project = "p", .usage_table = "ds.v", .user = "a\"b" }, &b, 1, true);
    var fb: [64 << 10]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fb);
    const al = fba.allocator();
    try std.testing.expectEqualStrings("true", jget(al, b.items(), "dryRun").?);
    try std.testing.expect(std.mem.indexOf(u8, jstr(al, jget(al, b.items(), "query")).?, "FROM `p.ds.v`") != null);
    var ps = J.open(al, jget(al, b.items(), "queryParameters").?, true).?;
    _ = ps.item();
    _ = ps.item();
    try std.testing.expectEqualStrings("a\"b", jstr(al, jget(al, jget(al, ps.item(), "parameterValue"), "value")).?);
}

test "a Google error: VPC Service Controls named, the message otherwise" {
    var b = Buf.init(4096);
    defer b.free();
    failure("BigQuery", 403, "{\"error\":{\"code\":403,\"message\":\"Request is prohibited\",\"details\":[{\"violations\":[{\"type\":\"VPC_SERVICE_CONTROLS\"}]}]}}", &b);
    try std.testing.expect(std.mem.indexOf(u8, b.items(), "VPC Service Controls") != null);
    b.reset();
    failure("BigQuery", 404, "{\"error\":{\"code\":404,\"message\":\"Not found: Table p:ds.v\"}}", &b);
    try std.testing.expectEqualStrings("BigQuery: HTTP 404: Not found: Table p:ds.v", b.items());
}

test "a Google error: no part of the access token or of a key, also where the message is cut" {
    const t = std.testing;
    const was = redact.on;
    defer redact.on = was;
    defer tok_n = 0;
    redact.on = true;
    const tok = "plain/token-of-no-shape";
    @memcpy(tok_b[0..tok.len], tok);
    tok_n = tok.len;
    var b = Buf.init(4096);
    defer b.free();
    failure("BigQuery", 400, "{\"error\":{\"message\":\"bad token plain/token-of-no-shape, ghp" ++ "_abcdefghijklmnopqrstuvwxyz0123456789 too\"}}", &b);
    try t.expectEqualStrings("BigQuery: HTTP 400: bad token [REDACTED], [REDACTED] too", b.items());
    b.reset();
    failure("BigQuery", 400, "{\"error\":{\"message\":\"" ++ "x " ** 195 ++ "plain/token-of-no-shape\"}}", &b);
    try t.expectEqualStrings("BigQuery: HTTP 400: " ++ "x " ** 195 ++ "[REDACTED]", b.items());
    b.reset();
    failure("BigQuery", 400, "{\"error\":{\"message\":\"" ++ "x " ** 195 ++ "sk" ++ "-proj-Q7d9KfL2mN4p\"}}", &b);
    try t.expectEqualStrings("BigQuery: HTTP 400: " ++ "x " ** 195, b.items());
    b.reset();
    failure("BigQuery", 400, "{\"error\":{\"message\":\"{\\\"detail\\\":\\\"bad token plain\\\\/token\\\\u002Dof-no-shape\\\"}\"}}", &b);
    try t.expectEqualStrings("BigQuery: HTTP 400: {\"detail\":\"bad token [REDACTED]\"}", b.items());
    b.reset();
    failure("BigQuery", 0, "cannot connect: plain/token-of-no-shape", &b);
    try t.expectEqualStrings("BigQuery: cannot connect: [REDACTED]", b.items());
}

test "a name over 120 bytes is one row, one limit, and finds its peak" {
    const t = std.testing;
    var r = Report{};
    defer r.deinit();
    const long = "m" ** 200;
    for (0..2) |_| into(&r, &r.models, &r.n_models, long, .{ .requests = 1, .total = 5 });
    try t.expectEqual(@as(usize, 1), r.n_models);
    try t.expectEqual(@as(u64, 10), r.models[0].total);
    addQuota(&r, "tokens", long, 9);
    addQuota(&r, "tokens", long, 7);
    try t.expectEqual(@as(usize, 1), r.n_quotas);
    try t.expectEqual(@as(u64, 7), r.quotas[0].limit);
    var ctx = Peaks{ .r = &r, .kind = "tokens" };
    ctx.add(long, 3, 0);
    try t.expectEqual(@as(?u64, 3), r.quotas[0].peak);
}

test "no use in the period: zeros, whatever shape BigQuery's empty reply has; else the biggest model first" {
    const t = std.testing;
    const nulls = "{\"f\":[" ++ "{\"v\":null}," ** 5 ++ "{\"v\":null}]}";
    for ([_][]const u8{ "", ",\"rows\":null", ",\"rows\":[]", ",\"rows\":[" ++ nulls ++ "]" }) |rows| {
        var r = Report{};
        defer r.deinit();
        r.reply.print("{{\"jobComplete\":true{s}}}", .{rows});
        addUsage(&r);
        try t.expect(r.usage and r.errs.len == 0);
        try t.expectEqual(Row{}, r.sum);
    }
    var r = Report{};
    defer r.deinit();
    r.reply.add("{\"jobComplete\":true,\"rows\":[");
    for ([_][]const u8{ "1", "3", "2" }, 0..) |n, i| r.reply.print("{s}{{\"f\":[{{\"v\":\"d\"}},{{\"v\":\"m{s}\"}},{{\"v\":\"1\"}},{{\"v\":\"0\"}},{{\"v\":\"0\"}},{{\"v\":\"{s}\"}}]}}", .{ if (i > 0) "," else "", n, n });
    r.reply.add("]}");
    addUsage(&r);
    for ([_][]const u8{ "m3", "m2", "m1" }, r.models[0..r.n_models]) |want, m| try t.expectEqualStrings(want, m.key);
}
