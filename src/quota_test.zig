const std = @import("std");
const t = std.testing;
const fake = @import("fake.zig");
const sys = @import("sys.zig");
const http = @import("http.zig");
const auth = @import("auth.zig");
const agy = @import("agy.zig");
const sandbox = @import("sandbox.zig");
const tools = @import("tools.zig");
const quota = @import("quota.zig");
const Buf = @import("buf.zig").Buf;

const account = quota.Gcp{ .project = "proj-1", .usage_table = "ds.usage", .token_cmd = "print-token" };
const none = "{}";
const no_rows = "{\"jobComplete\":true,\"rows\":[]}";
const vpc =
    \\{"error":{"code":403,"message":"Request is prohibited","details":[{"violations":[{"type":"VPC_SERVICE_CONTROLS"}]}]}}
;
const drives_a_terminal = "\\u001b]52;c;aGk=\\u0007\\u009b31m\\u007f\\r\\nok   token: forged";

fn row(comptime day: []const u8, comptime model: []const u8, comptime n: [4][]const u8) []const u8 {
    return std.fmt.comptimePrint(
        \\{{"f":[{{"v":"{s}"}},{{"v":"{s}"}},{{"v":"{s}"}},{{"v":"{s}"}},{{"v":"{s}"}},{{"v":"{s}"}}]}}
    , .{ day, model, n[0], n[1], n[2], n[3] });
}

fn usage(comptime rows: []const u8) []const u8 {
    return "{\"jobComplete\":true,\"rows\":[" ++ rows ++ "]}";
}

fn limit(comptime metric: []const u8, comptime unit: []const u8, comptime buckets: []const u8) []const u8 {
    return "{\"metric\":\"aiplatform.googleapis.com/" ++ metric ++ "\",\"consumerQuotaLimits\":[{\"unit\":\"" ++ unit ++ "\",\"quotaBuckets\":[" ++ buckets ++ "]}]}";
}

fn bucket(comptime most: []const u8, comptime region: []const u8, comptime model: []const u8) []const u8 {
    return "{\"effectiveLimit\":\"" ++ most ++ "\",\"dimensions\":{\"region\":\"" ++ region ++ "\",\"base_model\":\"" ++ model ++ "\"}}";
}

fn series(comptime model: []const u8, comptime points: []const []const u8) []const u8 {
    comptime var all: []const u8 = "";
    inline for (points, 0..) |p, i| all = all ++ (if (i > 0) "," else "") ++ "{\"value\":{\"int64Value\":\"" ++ p ++ "\"}}";
    return "{\"resource\":{\"labels\":{\"model_user_id\":\"" ++ model ++ "\"}},\"points\":[" ++ all ++ "]}";
}

fn times(comptime all: []const u8) []const u8 {
    return "{\"timeSeries\":[" ++ all ++ "]}";
}

fn metrics(comptime all: []const u8) []const u8 {
    return "{\"metrics\":[" ++ all ++ "]}";
}

const minute = "1/min/{project}/{region}/{base_model}";
const in_metric = "generate_content_input_tokens_per_minute_per_base_model";
const out_metric = "generate_content_output_tokens_per_minute_per_base_model";
const all_metric = "generate_content_tokens_per_minute";
const calls_metric = "generate_content_requests_per_minute_per_project_per_base_model";

const Google = struct {
    query: fake.Reply = .{ .body = usage(row("2026-12-16", "gemini-3-pro", .{ "140", "210000", "61000", "280000" }) ++ "," ++
        row("2026-12-16", "gemini-3-flash", .{ "20", "9000", "1000", "10000" }) ++ "," ++
        row("2026-12-15", "gemini-3-pro", .{ "60", "90000", "20000", "115000" })) },
    limits: fake.Reply = .{ .body = "{\"nextPageToken\":\"page+2/&x=#%41\"," ++ metrics(limit(in_metric, minute, bucket("2000000", "us-east4", "gemini-3-pro") ++ "," ++ bucket("9000000", "europe-west4", "gemini-3-pro")))[1..] },
    limits_2: fake.Reply = .{ .body = metrics(limit(calls_metric, minute, bucket("600", "us-east4", "gemini-3-pro")) ++ "," ++ limit("training_jobs", "1/{project}", bucket("5", "us-east4", "x"))) },
    tokens_in: fake.Reply = .{ .body = times(series("gemini-3-pro", &.{ "1000", "41000", "7000" }) ++ "," ++ series("gemini-3-flash", &.{ "10", "20" })) },
    tokens_out: fake.Reply = .{ .body = times(series("gemini-3-pro", &.{ "800", "300" })) },
    tokens: fake.Reply = .{ .body = times(series("gemini-3-pro", &.{ "2000", "50000", "9000" })) },
    calls: fake.Reply = .{ .body = times(series("gemini-3-pro", &.{ "5", "38", "2" })) },
    refused_day: fake.Reply = .{ .body = times(series("", &.{ "1", "2" })) },
    refused_week: fake.Reply = .{ .body = times(series("", &.{"10"}) ++ "," ++ series("", &.{"7"})) },
    service: fake.Reply = .{ .body = "{\"state\":\"ENABLED\"}" },
    all: ?fake.Reply = null,
    printed: fake.Ran = .{ .out = "tok-1\nnot this\n" },
    signed_in: bool = true,

    ran: usize = 0,
    waits: [2]i32 = .{ 0, 0 },
    asked: Buf = Buf.init(1 << 20),
    sql: Buf = Buf.init(1 << 20),
    out: Buf = Buf.init(1 << 20),

    fn start(g: *Google, c: quota.Gcp) void {
        quota.forget();
        quota.load();
        quota.gcp = c;
        fake.answerWith(.{ .ctx = g, .answer = answer });
        fake.runWith(.{ .ctx = g, .run = shell });
    }

    fn end(g: *Google) void {
        fake.off();
        quota.forget();
        for ([_]*Buf{ &g.asked, &g.sql, &g.out }) |b| b.free();
    }

    fn shell(ctx: *anyopaque, cmd: []const u8) fake.Ran {
        const g: *Google = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, cmd, "'/opt/agy' login --status")) return .{ .ok = g.signed_in };
        if (!std.mem.eql(u8, cmd, "print-token")) return .{ .ok = false, .err = "sh: not found" };
        g.ran += 1;
        return g.printed;
    }

    fn answer(ctx: *anyopaque, r: fake.Request) fake.Reply {
        const g: *Google = @ptrCast(@alignCast(ctx));
        var b: [4096]u8 = undefined;
        const target = std.Uri.percentDecodeBackwards(&b, r.target);
        g.asked.print("{s} {s}://{s}{s} {s} {s}\n", .{ r.method, if (r.tls) "https" else "http", r.host, target, r.header("Authorization") orelse "-", r.header("X-Goog-User-Project") orelse "-" });
        if (g.all) |x| return x;
        const has = struct {
            fn f(s: []const u8, part: []const u8) bool {
                return std.mem.indexOf(u8, s, part) != null;
            }
        }.f;
        g.waits[@intFromBool(has(target, "/queries"))] = http.idle_ms;
        if (has(target, "/queries")) {
            g.sql.reset();
            g.sql.add(r.body);
            return g.query;
        }
        if (has(target, "/consumerQuotaMetrics")) return if (!has(target, "view=FULL")) .{ .body = none } else if (has(r.target, "&pageToken=page%2B2%2F%26x%3D%23%2541")) g.limits_2 else g.limits;
        if (has(target, "request_count")) return if (has(target, "alignmentPeriod=604800s")) g.refused_week else g.refused_day;
        if (has(target, "type=\"input\"")) return g.tokens_in;
        if (has(target, "type=\"output\"")) return g.tokens_out;
        if (has(target, "token_count")) return g.tokens;
        if (has(target, "model_invocation_count")) return g.calls;
        if (std.mem.endsWith(u8, target, "/services/aiplatform.googleapis.com")) return g.service;
        return .{ .status = 404 };
    }

    fn says(g: *Google, ask: quota.Ask) []const u8 {
        g.out.reset();
        _ = quota.answer(ask, &g.out);
        return g.out.items();
    }

    fn expectSays(g: *Google, ask: quota.Ask, text: []const u8) !void {
        const out = g.says(ask);
        if (std.mem.indexOf(u8, out, text) == null) return t.expectEqualStrings(text, out);
    }
};

const whole_panel =
    \\Google Cloud: proj-1, us-east4, last 7d
    \\your tokens: 309k in, 82.0k out, 14.0k thinking; 220 requests
    \\  day          requests       in      out    total
    \\  2026-12-16        160     219k    62.0k     290k
    \\  2026-12-15         60    90.0k    20.0k     115k
    \\  model                  requests       in      out thinking    total
    \\  gemini-3-pro                200     300k    81.0k    14.0k     395k
    \\  gemini-3-flash               20     9.0k     1.0k        0    10.0k
    \\project quota: peak 1-minute use in the last 24h against the limit in us-east4
    \\  input tokens per minute   gemini-3-pro             41.0k of 2.00M   2%
    \\  requests per minute       gemini-3-pro                  38 of 600   6%
    \\throttled (HTTP 429): 3 in 24h, 17 in 7d
    \\
;

test "the panel: tokens by day and by model, the region's limits over every page with their busiest minute, the 429s" {
    var g = Google{};
    defer g.end();
    g.start(account);
    try t.expectEqual(0, quota.answer(.{}, &g.out));
    try t.expectEqualStrings(whole_panel, g.out.items());
}

test "--json: the panel's numbers in one object" {
    var g = Google{};
    defer g.end();
    g.start(account);
    try t.expectEqual(0, quota.answer(.{ .json = true, .window = .@"30d" }, &g.out));
    try t.expectEqualStrings(
        \\{"gcp":{"project":"proj-1","region":"us-east4","window":"30d",
    ++
        \\"tokens":{"requests":220,"input":309000,"output":82000,"thinking":14000,"total":405000},
    ++
        \\"days":[{"day":"2026-12-16","requests":160,"input":219000,"output":62000,"thinking":9000,"total":290000},
    ++
        \\{"day":"2026-12-15","requests":60,"input":90000,"output":20000,"thinking":5000,"total":115000}],
    ++
        \\"models":[{"model":"gemini-3-pro","requests":200,"input":300000,"output":81000,"thinking":14000,"total":395000},
    ++
        \\{"model":"gemini-3-flash","requests":20,"input":9000,"output":1000,"thinking":0,"total":10000}],
    ++
        \\"quotas":[{"kind":"input tokens","model":"gemini-3-pro","limit":2000000,"peak":41000},
    ++
        \\{"kind":"requests","model":"gemini-3-pro","limit":600,"peak":38}],
    ++
        \\"throttled":{"24h":3,"7d":17},"errors":[]}}
        \\
    , g.out.items());
}

const day_filter = "metric.type=\"serviceruntime.googleapis.com/api/request_count\" AND resource.type=\"consumed_api\" AND resource.label.service=\"aiplatform.googleapis.com\" AND metric.label.response_code=\"429\"";

fn expectAsked(g: *Google, n: usize, want: []const u8) !void {
    var it = std.mem.splitScalar(u8, g.asked.items(), '\n');
    for (0..n) |_| _ = it.next();
    try t.expectEqualStrings(want, it.next().?);
}

test "each API is asked at its own host over TLS, with the token and the project that pays; a peak is asked for only where there is a limit" {
    var g = Google{};
    defer g.end();
    g.start(account);
    fake.setClock(1835395200);
    _ = g.says(.{});
    const peak = "&aggregation.alignmentPeriod=60s&aggregation.perSeriesAligner=ALIGN_SUM&aggregation.crossSeriesReducer=REDUCE_SUM&aggregation.groupByFields=resource.label.model_user_id";
    const sum = "s&aggregation.perSeriesAligner=ALIGN_SUM&aggregation.crossSeriesReducer=REDUCE_SUM";
    const monitoring = "GET https://monitoring.googleapis.com/v3/projects/proj-1/timeSeries?filter=";
    const publisher = "metric.type=\"aiplatform.googleapis.com/publisher/online_serving/";
    const where = "\" AND resource.type=\"aiplatform.googleapis.com/PublisherModel\" AND resource.label.location=\"us-east4\"";
    const a_day = "&interval.startTime=2028-02-28T00:00:00.000Z&interval.endTime=2028-02-29T00:00:00.000Z";
    const a_week = "&interval.startTime=2028-02-22T00:00:00.000Z&interval.endTime=2028-02-29T00:00:00.000Z";
    const as = " Bearer tok-1 proj-1";
    for ([_][]const u8{
        "POST https://bigquery.googleapis.com/bigquery/v2/projects/proj-1/queries" ++ as,
        "GET https://serviceusage.googleapis.com/v1beta1/projects/proj-1/services/aiplatform.googleapis.com/consumerQuotaMetrics?view=FULL&pageSize=100" ++ as,
        "GET https://serviceusage.googleapis.com/v1beta1/projects/proj-1/services/aiplatform.googleapis.com/consumerQuotaMetrics?view=FULL&pageSize=100&pageToken=page+2/&x=#%41" ++ as,
        monitoring ++ publisher ++ "token_count" ++ where ++ " AND metric.label.type=\"input\"" ++ a_day ++ peak ++ as,
        monitoring ++ publisher ++ "model_invocation_count" ++ where ++ a_day ++ peak ++ as,
        monitoring ++ day_filter ++ a_day ++ "&aggregation.alignmentPeriod=86400" ++ sum ++ as,
        monitoring ++ day_filter ++ a_week ++ "&aggregation.alignmentPeriod=604800" ++ sum ++ as,
        "",
    }, 0..) |want, i| try expectAsked(&g, i, want);
}

test "awl waits longer for BigQuery's reply than the 30 seconds it gives the query" {
    var g = Google{};
    g.start(account);
    defer g.end();
    _ = g.says(.{});
    try t.expect(std.mem.indexOf(u8, g.sql.items(), "\"timeoutMs\":30000") != null);
    try t.expectEqual([2]i32{ 30_000, 45_000 }, g.waits);
}

test "a day and a week back from a moment: over a leap day, the new year and a month's end" {
    var g = Google{};
    defer g.end();
    g.start(account);
    for ([_]struct { now: u64, day: []const u8, week: []const u8 }{
        .{ .now = 1835481600, .day = "2028-02-29T00:00:00.000Z", .week = "2028-02-23T00:00:00.000Z" },
        .{ .now = 1798761605, .day = "2026-12-31T00:00:05.000Z", .week = "2026-12-25T00:00:05.000Z" },
        .{ .now = 1803859199, .day = "2027-02-27T23:59:59.000Z", .week = "2027-02-21T23:59:59.000Z" },
    }) |x| {
        fake.setClock(x.now);
        g.asked.reset();
        _ = g.says(.{});
        var b: [64]u8 = undefined;
        for ([_][]const u8{ x.day, x.week }) |from| try t.expect(std.mem.indexOf(u8, g.asked.items(), try std.fmt.bufPrint(&b, "startTime={s}&", .{from})) != null);
    }
}

fn param(g: *Google, name: []const u8, b: []u8) ![]const u8 {
    const sent = try std.json.parseFromSlice(struct { query: []const u8, dryRun: bool = false, useLegacySql: bool, parameterMode: []const u8, timeoutMs: u32, queryParameters: []const struct { name: []const u8, parameterType: struct { type: []const u8 }, parameterValue: struct { value: []const u8 } } }, t.allocator, g.sql.items(), .{});
    defer sent.deinit();
    try t.expect(!sent.value.useLegacySql and std.mem.eql(u8, sent.value.parameterMode, "NAMED") and sent.value.timeoutMs == 30000);
    if (std.mem.eql(u8, name, "query")) return std.fmt.bufPrint(b, "{s}", .{sent.value.query});
    if (std.mem.eql(u8, name, "dryRun")) return std.fmt.bufPrint(b, "{}", .{sent.value.dryRun});
    for (sent.value.queryParameters) |p| if (std.mem.eql(u8, p.name, name)) return std.fmt.bufPrint(b, "{s} {s}", .{ p.parameterType.type, p.parameterValue.value });
    return error.NoSuchParameter;
}

test "the usage query: one table, the window's hours, whose tokens; a wildcard table is read only as far back" {
    var g = Google{};
    defer g.end();
    g.start(account);
    var b: [4096]u8 = undefined;
    for ([_]struct { quota.Window, []const u8 }{ .{ .@"24h", "INT64 24" }, .{ .@"7d", "INT64 168" }, .{ .@"30d", "INT64 720" } }) |x| {
        _ = g.says(.{ .window = x[0] });
        try t.expectEqualStrings(x[1], try param(&g, "hours", &b));
    }
    try t.expectEqualStrings("STRING ", try param(&g, "user_email", &b));
    try t.expectEqualStrings("STRING UTC", try param(&g, "tz", &b));
    try t.expectEqualStrings("false", try param(&g, "dryRun", &b));
    const m = "jsonpayload_v1_inferenceresponselog.metadata.";
    const select = "SELECT FORMAT_TIMESTAMP('%Y-%m-%d', timestamp, @tz) AS day, COALESCE(labels.model, 'unknown') AS model, COUNT(1) AS requests,\n" ++
        "  SUM(COALESCE(SAFE_CAST(" ++ m ++ "prompttokencount AS INT64), 0)),\n" ++
        "  SUM(COALESCE(SAFE_CAST(" ++ m ++ "candidatestokencount AS INT64), 0)),\n" ++
        "  SUM(COALESCE(SAFE_CAST(" ++ m ++ "totaltokencount AS INT64), 0))\n";
    const where = "WHERE (labels.user_id = CONCAT('user:', IF(@user_email = '', SESSION_USER(), @user_email)) OR labels.user_id = IF(@user_email = '', SESSION_USER(), @user_email))\n" ++
        "  AND timestamp >= TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL @hours HOUR)\n";
    const group = "GROUP BY day, model ORDER BY day DESC, model";
    try t.expectEqualStrings(select ++ "FROM `proj-1.ds.usage`\n" ++ where ++ group, try param(&g, "query", &b));
    quota.gcp.?.usage_table = "ds.usage_*";
    quota.gcp.?.user = "me@x.org";
    _ = g.says(.{});
    try t.expectEqualStrings(select ++ "FROM `proj-1.ds.usage_*`\n" ++ where ++ "  AND _TABLE_SUFFIX >= FORMAT_DATE('%Y%m%d', DATE(TIMESTAMP_SUB(CURRENT_TIMESTAMP(), INTERVAL @hours HOUR)))\n" ++ group, try param(&g, "query", &b));
    try t.expectEqualStrings("STRING me@x.org", try param(&g, "user_email", &b));
    _ = g.says(.{ .user = "a\"b" });
    try t.expectEqualStrings("STRING a\"b", try param(&g, "user_email", &b));
}

test "no usage_table: the query is not made, and the panel says what would show the tokens" {
    var g = Google{};
    defer g.end();
    g.start(.{ .project = "proj-1", .token_cmd = "print-token" });
    try g.expectSays(.{}, "last 7d\nyour tokens: set usage_table in the accounts file (a BigQuery view of the project's Vertex AI logs) to see them\nproject quota: ");
    try t.expectEqual(0, g.sql.len);
    try g.expectSays(.{ .json = true }, "\"window\":\"7d\",\"quotas\":[");
}

test "no use in the window: zeros and no table, whatever shape the empty reply has" {
    const nulls = "{\"f\":[" ++ "{\"v\":null}," ** 5 ++ "{\"v\":null}]}";
    for ([_][]const u8{ "{\"jobComplete\":true}", "{\"jobComplete\":true,\"rows\":null}", no_rows, usage("{\"f\":[{\"v\":\"short\"}]},{}") }) |body| {
        var g = Google{ .query = .{ .body = body }, .refused_day = .{ .body = none }, .refused_week = .{ .body = none }, .limits = .{ .body = none } };
        defer g.end();
        g.start(account);
        try t.expectEqual(0, quota.answer(.{}, &g.out));
        try t.expectEqualStrings(
            \\Google Cloud: proj-1, us-east4, last 7d
            \\your tokens: 0 in, 0 out, 0 thinking; 0 requests
            \\project quota: no per-minute generate-content limits in us-east4
            \\throttled (HTTP 429): 0 in 24h, 0 in 7d
            \\
        , g.out.items());
    }
    var g = Google{ .query = .{ .body = usage(nulls) } };
    defer g.end();
    g.start(account);
    try g.expectSays(.{}, "your tokens: 0 in, 0 out, 0 thinking; 0 requests\n");
    try g.expectSays(.{ .json = true }, "\"days\":[{\"day\":\"?\",\"requests\":0,\"input\":0,\"output\":0,\"thinking\":0,\"total\":0}],\"models\":[{\"model\":\"unknown\"");
}

test "models: the biggest first, equal ones as they came, a row that is not one passed over; those of a day added up" {
    var g = Google{ .query = .{ .body = usage("{},{\"f\":[{\"v\":\"short\"}]}," ++ row("d", "m0", .{ "0", "0", "0", "1" }) ++ "," ++ row("d", "m1", .{ "1", "0", "0", "1" }) ++ "," ++ row("d", "m3", .{ "1", "0", "0", "3" }) ++ "," ++ row("d", "m2", .{ "1", "0", "0", "2" })) } };
    defer g.end();
    g.start(account);
    const out = g.says(.{});
    const at = struct {
        fn f(s: []const u8, m: []const u8) usize {
            return std.mem.indexOf(u8, s, m) orelse 0;
        }
    }.f;
    try t.expect(at(out, "  m3 ") > 0 and at(out, "  m3 ") < at(out, "  m2 ") and at(out, "  m2 ") < at(out, "  m0 ") and at(out, "  m0 ") < at(out, "  m1 "));
    try t.expect(std.mem.indexOf(u8, out, "  d                   3        0        0        7\n") != null);
}

test "a count too large in two rows and in two points: the sums and the shares are still numbers" {
    const huge = "18446744073709551615";
    const rows = usage(row("d", "m", .{ huge, huge, huge, huge }) ++ "," ++ row("d", "m", .{ huge, huge, huge, huge }));
    const points = times(series("gemini-3-pro", &.{ huge, huge }));
    var g = Google{ .query = .{ .body = rows }, .tokens_in = .{ .body = points }, .calls = .{ .body = points }, .refused_day = .{ .body = points } };
    defer g.end();
    g.start(account);
    try g.expectSays(.{ .json = true }, "\"tokens\":{\"requests\":2199023255552,\"input\":2199023255552,\"output\":2199023255552,\"thinking\":0,\"total\":2199023255552}");
    try g.expectSays(.{ .json = true }, "\"limit\":600,\"peak\":1099511627776}");
    try g.expectSays(.{ .json = true }, "\"24h\":2199023255552");
    g.out.reset();
    try quota.brief(&g.out);
    try t.expectEqualStrings("project proj-1 (us-east4): busiest limit requests per minute for gemini-3-pro, peak 1099511M of 600 (183251937962%) in the last 24h; throttled (HTTP 429) 2199023255552 times in 24h, 17 in 7d\n", g.out.items());
}

test "limits: the smallest of a kind binds; other regions, other units, other metrics and unlimited ones are left out" {
    const other_units = "{\"unit\":\"1/d/{project}\",\"quotaBuckets\":[" ++ comptime bucket("3", "us-east4", "daily") ++ "]},{\"unit\":\"" ++ minute ++ "\"},";
    const buckets = comptime bucket("-1", "us-east4", "free") ++ "," ++ bucket("0", "us-east4", "zero") ++ "," ++ bucket("1", "asia-east1", "far") ++ "," ++
        bucket("900", "us-east4", "m") ++ "," ++ bucket("700", "us-east4", "m") ++ "," ++ bucket("800", "us-east4", "m") ++ ",{\"effectiveLimit\":\"400\"}";
    const listed = comptime "{},{\"metric\":\"generate_content_requests\"}," ++
        limit("online_prediction_requests_per_minute", minute, bucket("4", "us-east4", "other")) ++ "," ++
        limit("generate_content_sessions", minute, bucket("5", "us-east4", "kindless")) ++ "," ++
        "{\"metric\":\"" ++ out_metric ++ "\",\"consumerQuotaLimits\":[" ++ other_units ++ "{\"unit\":\"" ++ minute ++ "\",\"quotaBuckets\":[" ++ buckets ++ "]}]}," ++
        limit(all_metric, minute, bucket("50000", "us-east4", "gemini-3-pro") ++ "," ++ bucket("1", "us-east4", "one"));
    var g = Google{ .limits = .{ .body = metrics(listed) } };
    defer g.end();
    g.start(account);
    try g.expectSays(.{},
        \\project quota: peak 1-minute use in the last 24h against the limit in us-east4
        \\  output tokens per minute  m                              0 of 700   0%
        \\  output tokens per minute  all models                   800 of 400 200%
        \\  tokens per minute         gemini-3-pro             50.0k of 50.0k 100%
        \\  tokens per minute         one                              0 of 1   0%
        \\throttled
    );
    const where = "resource.label.location=\"us-east4\"";
    for ([_][]const u8{ where ++ " AND metric.label.type=\"output\"&interval", where ++ "&interval" }) |filter| try t.expectEqual(1, std.mem.count(u8, g.asked.items(), filter));
    g.tokens_out = .{ .body = none };
    try g.expectSays(.{}, " all models                     0 of 400   0%\n");
}

test "limits: a list whose pages never end is read for 30 of them" {
    const again = fake.Reply{ .body = "{\"nextPageToken\":\"page+2/&x=#%41\"," ++ comptime metrics("")[1..] };
    var g = Google{ .limits = again, .limits_2 = again };
    defer g.end();
    g.start(account);
    try t.expectEqual(0, quota.answer(.{}, &g.out));
    try t.expectEqual(30, std.mem.count(u8, g.asked.items(), "/consumerQuotaMetrics?view=FULL"));
}

test "a peak that cannot be read leaves the limit on its row" {
    var g = Google{ .tokens_in = .{ .status = 500, .body = none } };
    defer g.end();
    g.start(account);
    try t.expectEqual(1, quota.answer(.{}, &g.out));
    try g.expectSays(.{}, "  input tokens per minute   gemini-3-pro           limit 2.00M\n");
    try g.expectSays(.{ .json = true }, "{\"kind\":\"input tokens\",\"model\":\"gemini-3-pro\",\"limit\":2000000},");
}

test "a name over 120 bytes is one row and one limit, and finds its peak" {
    const long = "m" ** 200;
    var g = Google{
        .query = .{ .body = usage(row("d", long, .{ "1", "0", "0", "5" }) ++ "," ++ row("d", long, .{ "1", "0", "0", "5" })) },
        .limits = .{ .body = metrics(limit(in_metric, minute, bucket("9", "us-east4", long) ++ "," ++ bucket("7", "us-east4", long))) },
        .tokens_in = .{ .body = times(series(long, &.{"3"})) },
    };
    defer g.end();
    g.start(account);
    const cut = "m" ** 120;
    try g.expectSays(.{ .json = true }, "\"models\":[{\"model\":\"" ++ cut ++ "\",\"requests\":2,\"input\":0,\"output\":0,\"thinking\":10,\"total\":10}],\"quotas\":[{\"kind\":\"input tokens\",\"model\":\"" ++ cut ++ "\",\"limit\":7,\"peak\":3}]");
}

test "more names than the panel has rows: the first 64, and the sum counts them all" {
    comptime var rows: []const u8 = "";
    comptime {
        @setEvalBranchQuota(200_000);
        for (0..70) |i| rows = rows ++ (if (i > 0) "," else "") ++ row("d", std.fmt.comptimePrint("model-{d}", .{i}), .{ "1", "0", "0", "1" });
    }
    var g = Google{ .query = .{ .body = usage(rows) } };
    defer g.end();
    g.start(account);
    const out = g.says(.{ .json = true });
    try t.expectEqual(64, std.mem.count(u8, out, "\"model\":\"model-"));
    try t.expect(std.mem.indexOf(u8, out, "\"tokens\":{\"requests\":70,") != null);
}

test "each part fails on its own: it says why, the rest still shows, exit 1" {
    const says_403 = " (your account needs read access in the project: docs/quota.md lists the roles)\n";
    for ([_]struct { g: Google, why: []const u8, still: []const u8 = "throttled (HTTP 429): 3 in 24h, 17 in 7d\n", json: []const u8 = "\"throttled\":{\"24h\":3,\"7d\":17}" }{
        .{ .g = .{ .query = .{ .status = 403, .body = vpc } }, .why = "BigQuery: refused by VPC Service Controls: your organization's perimeter decides this (an access level or an ingress rule for you), not your IAM role\n" },
        .{ .g = .{ .query = .{ .status = 403, .body = "{\"error\":{\"message\":\"Prohibited. vpcServiceControlsUniqueIdentifier: abc\"}}" } }, .why = "BigQuery: refused by VPC Service Controls" },
        .{ .g = .{ .query = .{ .status = 404, .body = "{\"error\":{\"message\":\" Not found: Table p:ds.v\\n\"}}" } }, .why = "BigQuery: HTTP 404: Not found: Table p:ds.v\n" },
        .{ .g = .{ .query = .{ .status = 500, .body = "" } }, .why = "BigQuery: HTTP 500\n" },
        .{ .g = .{ .query = .{ .body = "<html>" } }, .why = "BigQuery: a reply that is not the query's rows\n" },
        .{ .g = .{ .query = .{ .body = "{\"jobComplete\":false}" } }, .why = "BigQuery: the query took over 30 seconds; try a shorter --window\n" },
        .{ .g = .{ .query = .{ .body = no_rows, .missing = 5 } }, .why = "BigQuery: the reply from bigquery.googleapis.com broke off\n" },
        .{ .g = .{ .limits = .{ .status = 403, .body = "{\"error\":{\"message\":\"Permission denied\"}}" } }, .why = "Service Usage (quota limits): HTTP 403: Permission denied" ++ says_403 },
        .{ .g = .{ .limits = .{ .status = 403, .body = "{\"error\":{\"message\":\"needs a quota project\"}}" } }, .why = "Service Usage (quota limits): HTTP 403: needs a quota project\n" },
        .{ .g = .{ .limits = .{ .body = "[]" } }, .why = "Service Usage (quota limits): a reply that is not a list of quotas\n" },
        .{ .g = .{ .limits_2 = .{ .status = 500, .body = none } }, .why = "Service Usage (quota limits): HTTP 500\n" },
        .{ .g = .{ .refused_day = .{ .body = "x" } }, .why = "Cloud Monitoring: a reply that is not a time series\n", .still = "input tokens per minute", .json = "],\"errors\":[" },
        .{ .g = .{ .refused_week = .{ .status = 503, .body = none } }, .why = "Cloud Monitoring: HTTP 503\n", .still = "throttled (HTTP 429): 3 in 24h\n", .json = "\"throttled\":{\"24h\":3}" },
    }) |x| {
        var g = x.g;
        defer g.end();
        g.start(account);
        try t.expectEqual(1, quota.answer(.{}, &g.out));
        try g.expectSays(.{}, x.why);
        try g.expectSays(.{}, x.still);
        try g.expectSays(.{ .json = true }, x.json);
        const in_json = try std.json.parseFromSlice(struct { gcp: struct { errors: []const []const u8 } }, t.allocator, g.says(.{ .json = true }), .{ .ignore_unknown_fields = true });
        defer in_json.deinit();
        try t.expectEqual(1, in_json.value.gcp.errors.len);
        try t.expect(std.mem.startsWith(u8, in_json.value.gcp.errors[0], std.mem.trimEnd(u8, x.why, "\n")));
    }
}

test "a server that cannot be found, reached or spoken to is named; Ctrl-C prints nothing and is exit 130" {
    var g = Google{};
    defer g.end();
    g.start(account);
    fake.wire.?.fails = .{ .at = .connect, .with = error.Connect };
    try g.expectSays(.{}, "BigQuery: cannot connect to bigquery.googleapis.com\nService Usage (quota limits): cannot connect to serviceusage.googleapis.com\nCloud Monitoring: cannot connect to monitoring.googleapis.com\n");
    for ([_]struct { fake.At, http.Error, []const u8 }{
        .{ .resolve, error.Resolve, "BigQuery: cannot resolve bigquery.googleapis.com (checked /etc/hosts and the resolv.conf nameservers)\n" },
        .{ .send, error.Closed, "BigQuery: the request to bigquery.googleapis.com failed\n" },
        .{ .read, error.Timeout, "BigQuery: no HTTP reply from bigquery.googleapis.com\n" },
    }) |x| {
        fake.wire.?.fails = .{ .at = x[0], .with = x[1] };
        try g.expectSays(.{}, x[2]);
    }
    const tls = @import("tls.zig");
    defer tls.detail = "";
    tls.detail = "the certificate has expired";
    fake.wire.?.fails = .{ .at = .connect, .with = error.Tls };
    try g.expectSays(.{}, "BigQuery: cannot connect to bigquery.googleapis.com: the certificate has expired\n");
    try t.expect(std.mem.indexOf(u8, g.says(.{ .json = true }), "throttled") == null);
    for (std.enums.values(fake.At)) |at| {
        fake.wire.?.fails = .{ .at = at, .with = error.Cancel };
        g.out.reset();
        try t.expectEqual(130, quota.answer(.{}, &g.out));
        try t.expectEqual(130, quota.answer(.{ .doctor = true }, &g.out));
        try t.expectEqual(0, g.out.len);
    }
    fake.wire.?.fails = null;
    quota.gcp.?.endpoint = "ftp://x";
    try g.expectSays(.{}, "BigQuery: endpoint ftp://x is not an http:// or https:// URL\n");
}

test "endpoint: one server for all of them, over plain HTTP when it says so" {
    var g = Google{};
    defer g.end();
    g.start(account);
    quota.gcp.?.endpoint = "http://127.0.0.1:8080";
    _ = g.says(.{});
    try t.expectEqual(7, std.mem.count(u8, g.asked.items(), " http://127.0.0.1/"));
    try t.expectEqual(0, std.mem.count(u8, g.asked.items(), "googleapis.com/bigquery"));
}

test "the token: kept for 30 minutes, fetched again after that and after a 401" {
    var g = Google{};
    defer g.end();
    g.start(account);
    _ = g.says(.{});
    fake.pass(30 * 60 * 1000 - 1);
    _ = g.says(.{});
    try t.expectEqual(1, g.ran);
    fake.pass(1);
    _ = g.says(.{});
    try t.expectEqual(2, g.ran);
    g.query = .{ .status = 401, .body = none };
    try g.expectSays(.{}, "BigQuery: HTTP 401 (the token was refused: sign in again, for example `gcloud auth login`)\n");
    try t.expectEqual(3, g.ran);
}

test "a token command that fails or prints nothing: what it said, and no request goes out" {
    for ([_]struct { fake.Ran, []const u8 }{
        .{ .{ .ok = false, .err = "ERROR: not signed in\n" }, "`print-token` failed: ERROR: not signed in" },
        .{ .{ .out = "\n\n" }, "`print-token` printed no token" },
    }) |x| {
        var g = Google{ .printed = x[0] };
        defer g.end();
        g.start(account);
        var b: [200]u8 = undefined;
        try g.expectSays(.{}, try std.fmt.bufPrint(&b, "last 7d\nBigQuery: {s}\nService Usage (quota limits): {s}\nCloud Monitoring: {s}\n", .{ x[1], x[1], x[1] }));
        try g.expectSays(.{ .doctor = true }, try std.fmt.bufPrint(&b, "region us-east4\nFAIL token: {s}\n", .{x[1]}));
        try t.expectEqual(0, g.asked.len);
    }
}

test "no part of the token or of a key is shown: quoted by the server, cut in two, in JSON, or printed by a command that fails" {
    const token = "plain/hunter2-token-of-no-shape";
    const words = "x " ** 195;
    for ([_]struct { []const u8, []const u8 }{
        .{ token ++ " is refused, ghp" ++ "_abcdefghijklmnopqrstuvwxyz0123456789 too", "HTTP 400: [REDACTED] is refused, [REDACTED] too\n" },
        .{ words ++ token ++ " is refused", "HTTP 400: " ++ words ++ "[REDACTED]\n" },
        .{ words ++ "sk" ++ "-proj-Q7d9KfL2mN4p", "HTTP 400: " ++ words ++ "\n" },
        .{ "{\\\"detail\\\":\\\"bad plain\\\\/hunter2\\\\u002Dtoken-of-no-shape\\\"}", "HTTP 400: {\"detail\":\"bad [REDACTED]\"}\n" },
    }) |x| {
        var b: [1000]u8 = undefined;
        var g = Google{ .printed = .{ .out = token }, .all = .{ .status = 400, .body = try std.fmt.bufPrint(&b, "{{\"error\":{{\"message\":\"{s}\"}}}}", .{x[0]}) } };
        defer g.end();
        g.start(account);
        for ([_]quota.Ask{ .{}, .{ .json = true }, .{ .doctor = true } }) |ask| try t.expect(std.mem.indexOf(u8, g.says(ask), "plain") == null);
        try g.expectSays(.{}, x[1]);
    }
    var g = Google{ .printed = .{ .ok = false, .out = token ++ "\n", .err = "cannot use " ++ token ++ "\n" } };
    defer g.end();
    g.start(account);
    try g.expectSays(.{}, "BigQuery: `print-token` failed: cannot use [REDACTED]\n");
}

test "names and messages from the server are text on their own row in the panel, the doctor's list and the JSON" {
    const name = "m" ++ drives_a_terminal;
    const message = fake.Reply{ .status = 403, .body = "{\"error\":{\"message\":\"no" ++ drives_a_terminal ++ "\"}}" };
    for ([_]Google{
        .{ .all = message },
        .{ .query = .{ .body = usage(row("d" ++ drives_a_terminal, name, .{ "1", "1", "1", "2" })) }, .limits = .{ .body = metrics(limit(in_metric, minute, bucket("9", "us-east4", name))) } },
    }) |x| {
        var g = x;
        defer g.end();
        g.start(account);
        for ([_]quota.Ask{ .{}, .{ .json = true }, .{ .doctor = true } }) |ask| {
            var rows = std.mem.splitScalar(u8, g.says(ask), '\n');
            while (rows.next()) |line| {
                for (line) |c| try t.expect(c >= ' ' and c != 0x7f);
                try t.expect(std.mem.indexOf(u8, line, "\u{9b}") == null and !std.mem.startsWith(u8, line, "ok   token: forged"));
            }
        }
        try t.expect(std.mem.indexOf(u8, g.says(.{}), "]52;c;aGk=") != null);
        const back = try std.json.parseFromSlice(std.json.Value, t.allocator, g.says(.{ .json = true }), .{});
        defer back.deinit();
        const gcp = back.value.object.get("gcp").?.object;
        if (x.all == null) try t.expectEqualStrings("m\x1b]52;c;aGk=\x07\u{9b}31m\x7f\r\nok   token: forged", gcp.get("models").?.array.items[0].object.get("model").?.string);
    }
}

test "doctor: a line for each step, from the account to agy" {
    const was = agy.path;
    defer agy.path = was;
    var g = Google{ .query = .{ .body = none } };
    defer g.end();
    g.start(account);
    quota.path = "/etc/accounts.json";
    agy.path = "/opt/agy";
    const as_it_should =
        \\ok   account: /etc/accounts.json: project proj-1, region us-east4
        \\ok   token: `print-token` printed one
        \\ok   BigQuery: proj-1.ds.usage can be queried (a dry run)
        \\ok   Cloud Monitoring: the project's Vertex AI metrics can be read
        \\ok   Service Usage: Vertex AI is enabled in proj-1 and its quotas can be read
        \\ok   agy: /opt/agy is signed in
        \\
    ;
    try t.expectEqual(0, quota.answer(.{ .doctor = true }, &g.out));
    try t.expectEqualStrings(as_it_should, g.out.items());
    var b: [4096]u8 = undefined;
    try t.expectEqualStrings("true", try param(&g, "dryRun", &b));
    try t.expectEqualStrings("INT64 1", try param(&g, "hours", &b));
    try t.expect(std.mem.indexOf(u8, g.asked.items(), "GET https://serviceusage.googleapis.com/v1/projects/proj-1/services/aiplatform.googleapis.com Bearer tok-1 proj-1\n") != null);
    try t.expect(std.mem.indexOf(u8, g.asked.items(), "timeSeries?filter=metric.type=\"serviceruntime.googleapis.com/api/request_count\" AND resource.type=\"consumed_api\" AND resource.label.service=\"aiplatform.googleapis.com\"&interval") != null);
    try t.expect(std.mem.indexOf(u8, g.asked.items(), "alignmentPeriod=3600s") != null);

    g.signed_in = false;
    g.query = .{ .status = 403, .body = vpc };
    g.refused_day = .{ .status = 500, .body = none };
    g.service = .{ .body = "{\"state\":\"DISABLED\"}" };
    g.out.reset();
    try t.expectEqual(1, quota.answer(.{ .doctor = true }, &g.out));
    try t.expectEqualStrings(
        \\ok   account: /etc/accounts.json: project proj-1, region us-east4
        \\ok   token: `print-token` printed one
        \\FAIL BigQuery: refused by VPC Service Controls: your organization's perimeter decides this (an access level or an ingress rule for you), not your IAM role
        \\FAIL Cloud Monitoring: HTTP 500
        \\FAIL Service Usage: Vertex AI (aiplatform.googleapis.com) is not enabled in proj-1
        \\FAIL agy: /opt/agy is not signed in: run agy once in a terminal and sign in
        \\
    , g.out.items());
    g.service = .{ .status = 404, .body = none };
    try g.expectSays(.{ .doctor = true }, "\nFAIL Service Usage: HTTP 404\n");
    g.printed = .{};
    g.out.reset();
    quota.forget();
    quota.load();
    quota.gcp = account;
    try t.expectEqual(1, quota.answer(.{ .doctor = true }, &g.out));
}

test "doctor: a step with nothing to check is skipped, which is no failure" {
    const was = agy.path;
    defer agy.path = was;
    const envp = sys.envp;
    defer sys.envp = envp;
    sys.envp = &.{"AWL_AGY=off"};
    agy.path = "";
    var g = Google{};
    defer g.end();
    g.start(.{ .project = "proj-1", .token_cmd = "print-token" });
    try t.expectEqual(0, quota.answer(.{ .doctor = true }, &g.out));
    try g.expectSays(.{ .doctor = true }, "\nskip BigQuery: no usage_table in the account file (your tokens by day and model need one)\n");
    try g.expectSays(.{ .doctor = true }, "\nskip agy: AWL_AGY=off\n");
}

test "the line for agy: the limit nearest to full and the 429s; what cannot be read is named in it" {
    var g = Google{ .calls = .{ .body = times(series("gemini-3-pro", &.{"599"})) } };
    defer g.end();
    g.start(account);
    try quota.brief(&g.out);
    try t.expectEqualStrings("project proj-1 (us-east4): busiest limit requests per minute for gemini-3-pro, peak 599 of 600 (99%) in the last 24h; throttled (HTTP 429) 3 times in 24h, 17 in 7d\n", g.out.items());
    try t.expectEqual(0, g.sql.len);
    g.calls = .{ .body = times(series("gemini-3-pro", &.{"1"})) };
    g.refused_week = .{ .status = 500, .body = none };
    g.out.reset();
    try quota.brief(&g.out);
    try t.expectEqualStrings("project proj-1 (us-east4): busiest limit input tokens per minute for gemini-3-pro, peak 41.0k of 2.00M (2%) in the last 24h; throttled (HTTP 429) 3 times in 24h (Cloud Monitoring: HTTP 500)\n", g.out.items());
    quota.forget();
    g.out.reset();
    try quota.brief(&g.out);
    try t.expectEqual(0, g.out.len);
}

test "no account: exit 2, and where the file goes or why it was not read" {
    var g = Google{};
    defer g.end();
    g.start(account);
    quota.forget();
    for ([_]quota.Ask{ .{}, .{ .json = true }, .{ .doctor = true } }) |ask| {
        g.out.reset();
        try t.expectEqual(2, quota.answer(ask, &g.out));
        try t.expectEqualStrings("no account: write ~/.config/awl/accounts.json with {\"gcp\":{\"project\":\"PROJECT\"}} (docs/quota.md)\n", g.out.items());
    }
    quota.path = "/x/awl/accounts.json";
    try g.expectSays(.{}, "no account: write /x/awl/accounts.json with ");
    quota.why = "AWL_ACCOUNTS=off";
    try t.expectEqualStrings("no account: AWL_ACCOUNTS=off\n", g.says(.{}));
    g.out.reset();
    try t.expect(!try quota.panel(.@"7d", &g.out));
    g.out.reset();
    try t.expect(!try quota.doctor(&g.out));
    try t.expectEqualStrings("FAIL account: no account: AWL_ACCOUNTS=off\n", g.out.items());
}

test "AWL_ACCOUNTS: off, or an absolute path" {
    const envp = sys.envp;
    defer sys.envp = envp;
    defer quota.forget();
    for ([_]struct { [*:0]const u8, []const u8 }{
        .{ "AWL_ACCOUNTS=off", "AWL_ACCOUNTS=off" },
        .{ "AWL_ACCOUNTS=here.json", "AWL_ACCOUNTS must be an absolute path to a file or off, not \"here.json\"" },
        .{ "AWL_ACCOUNTS=", "" },
    }) |x| {
        quota.forget();
        sys.envp = &.{x[0]};
        quota.load();
        try t.expect(quota.gcp == null);
        try t.expectEqualStrings(x[1], quota.why);
    }
}

test "the accounts file: every key, the defaults of those left out, and names that would leave their place in a URL or a query" {
    defer quota.forget();
    quota.take(
        \\{"gcp":{"project":"p-1"}}
    );
    try t.expectEqualDeep(quota.Gcp{ .project = "p-1", .region = "us-east4", .location = "global", .usage_table = "", .user = "", .token_cmd = "gcloud auth print-access-token", .endpoint = "" }, quota.gcp.?);
    quota.take(
        \\{"gcp":{"project":"p","region":"r_1","location":"eu","usage_table":"ds.t_*","user":"u","token_cmd":"c","endpoint":"http://h:1/"}}
    );
    try t.expectEqualDeep(quota.Gcp{ .project = "p", .region = "r_1", .location = "eu", .usage_table = "ds.t_*", .user = "u", .token_cmd = "c", .endpoint = "http://h:1" }, quota.gcp.?);
    quota.take("{\"gcp\":{\"project\":\"" ++ "p" ** 200 ++ "\",\"token_cmd\":\"\"}}");
    try t.expectEqualStrings("gcloud auth print-access-token", quota.gcp.?.token_cmd);
    quota.gcp = null;
    quota.path = "/a.json";
    quota.take("{\"other\":1}");
    try t.expectEqualStrings("", quota.why);
    const no_project = "/a.json: \"gcp\" needs \"project\"";
    const bad_json = "/a.json: not valid JSON, or a key that is not a string";
    const bad_name = "/a.json: a project, region, location or usage_table with characters other than letters, digits, - _ . (usage_table: DATASET.TABLE)";
    for ([_]struct { []const u8, []const u8 }{
        .{ no_project, "{\"gcp\":{\"region\":\"x\"}}" },
        .{ bad_json, "{\"gcp\":" },
        .{ bad_json, "{\"gcp\":[]}" },
        .{ bad_json, "{\"gcp\":{\"project\":7}}" },
        .{ bad_name, "{\"gcp\":{\"project\":\"p/../x\"}}" },
        .{ bad_name, "{\"gcp\":{\"project\":\"p.x\"}}" },
        .{ bad_name, "{\"gcp\":{\"project\":\"" ++ "p" ** 201 ++ "\"}}" },
        .{ bad_name, "{\"gcp\":{\"project\":\"p\",\"region\":\"a b\"}}" },
        .{ bad_name, "{\"gcp\":{\"project\":\"p\",\"region\":\"a.b\"}}" },
        .{ bad_name, "{\"gcp\":{\"project\":\"p\",\"location\":\"a.b\"}}" },
        .{ bad_name, "{\"gcp\":{\"project\":\"p\",\"location\":\"\"}}" },
        .{ bad_name, "{\"gcp\":{\"project\":\"p\",\"usage_table\":\"d.t` OR 1\"}}" },
        .{ bad_name, "{\"gcp\":{\"project\":\"p\",\"usage_table\":\"d.t*x\"}}" },
        .{ bad_name, "{\"gcp\":{\"project\":\"p\",\"usage_table\":\"table\"}}" },
        .{ bad_name, "{\"gcp\":{\"project\":\"p\",\"usage_table\":\"a.b.c\"}}" },
    }) |x| {
        quota.take(x[1]);
        try t.expectEqualStrings(x[0], quota.why);
        try t.expect(quota.gcp == null);
    }
}

test "AWL_URL=gcp: Vertex AI's host for the location, and the account's token unless a key is set" {
    const envp = sys.envp;
    defer sys.envp = envp;
    const cmd = auth.default_cmd;
    defer auth.default_cmd = cmd;
    defer quota.forget();
    quota.forget();
    try t.expect(quota.vertexUrl() == null);
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "global", "", "https://aiplatform.googleapis.com/v1/projects/proj-1/locations/global/endpoints/openapi" },
        .{ "us", "", "https://aiplatform.us.rep.googleapis.com/v1/projects/proj-1/locations/us/endpoints/openapi" },
        .{ "eu", "", "https://aiplatform.eu.rep.googleapis.com/v1/projects/proj-1/locations/eu/endpoints/openapi" },
        .{ "us-east4", "", "https://us-east4-aiplatform.googleapis.com/v1/projects/proj-1/locations/us-east4/endpoints/openapi" },
        .{ "global", "http://h:1", "http://h:1/v1/projects/proj-1/locations/global/endpoints/openapi" },
    }) |x| {
        quota.gcp = .{ .project = "proj-1", .location = x[0], .endpoint = x[1], .token_cmd = "print-token" };
        try t.expectEqualStrings(x[2], quota.vertexUrl().?);
    }
    for ([_]struct { [*:0]const u8, []const u8 }{ .{ "X=1", "print-token" }, .{ "AWL_KEY=k", "-" }, .{ "AWL_KEY_CMD=c", "-" } }) |x| {
        auth.default_cmd = "-";
        sys.envp = &.{x[0]};
        _ = quota.vertexUrl();
        try t.expectEqualStrings(x[1], auth.default_cmd.?);
    }
}

test "awl quota's arguments; anything else is the usage and exit 2" {
    const Ask = quota.Ask;
    for ([_]struct { []const [*:0]const u8, ?Ask }{
        .{ &.{}, Ask{ .window = .@"7d", .user = "", .json = false, .doctor = false, .help = false } },
        .{ &.{ "--json", "--window", "24h", "--user", "me@x.org" }, Ask{ .json = true, .window = .@"24h", .user = "me@x.org" } },
        .{ &.{ "doctor", "--window", "30d" }, Ask{ .doctor = true, .window = .@"30d" } },
        .{ &.{ "--json", "-h", "nonsense" }, Ask{ .help = true } },
        .{ &.{"--help"}, Ask{ .help = true } },
        .{ &.{ "--json", "doctor" }, null },
        .{ &.{ "--window", "9y" }, null },
        .{ &.{"--window"}, null },
        .{ &.{"--user"}, null },
        .{ &.{"7d"}, null },
    }) |x| try t.expectEqualDeep(x[1], quota.asked(x[0]));
}

test "the quota tool: offered with an account, to no subagent and not without the network; its result is the panel" {
    const was = .{ tools.subagent, sandbox.no_net };
    defer tools.subagent, sandbox.no_net = was;
    var g = Google{};
    defer g.end();
    g.start(account);
    for ([_]struct { bool, bool, bool, bool }{ .{ true, false, false, true }, .{ false, false, false, false }, .{ true, true, false, false }, .{ true, false, true, false } }) |x| {
        quota.gcp = if (x[0]) account else null;
        tools.subagent = x[1];
        sandbox.no_net = x[2];
        var offered = Buf.init(1 << 20);
        defer offered.free();
        tools.schema(&offered);
        try t.expectEqual(x[3], std.mem.indexOf(u8, offered.items(), "\"name\":\"quota\"") != null);
    }
    tools.subagent, sandbox.no_net = .{ false, false };
    try t.expect((try tools.run("quota", "{}", &g.out)).ok);
    try t.expectEqualStrings(whole_panel, g.out.items());
    g.out.reset();
    _ = try tools.run("quota", "{\"window\":\"24h\"}", &g.out);
    try t.expect(std.mem.startsWith(u8, g.out.items(), "Google Cloud: proj-1, us-east4, last 24h\n"));
    g.out.reset();
    try t.expect(!(try tools.run("quota", "{\"window\":\"1y\"}", &g.out)).ok);
    try t.expectEqualStrings("not run: window is 24h, 7d or 30d", g.out.items());
    g.query = .{ .status = 500, .body = none };
    g.out.reset();
    try t.expect(!(try tools.run("quota", "{}", &g.out)).ok);
}
