const std = @import("std");
const http = @import("http.zig");
const Buf = @import("buf.zig").Buf;
const eql = std.mem.eql;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;

const pr_fields =
    "url,number,title,state,body,author{login,...on User{id,name}},autoMergeRequest{authorEmail,commitBody,commitHeadline,mergeMethod,enabledAt,enabledBy{login,...on User{id,name}}},isDraft,maintainerCanModify,mergeable,additions,deletions,commits{totalCount},baseRefName,headRefName,headRepositoryOwner{id,login,...on User{name}},headRepository{id,name,nameWithOwner},isCrossRepository," ++
    "reviewRequests(first:100){nodes{requestedReviewer{__typename,...on User{login,name},...on Bot{login},...on Team{organization{login}name,slug}}}},reviews(first:100){nodes{id,author{login},authorAssociation,submittedAt,body,state,commit{oid},reactionGroups{content,users{totalCount}}}pageInfo{hasNextPage,endCursor}totalCount},assignees(first:100){nodes{id,login,name,databaseId},totalCount},labels(first:100){nodes{id,name,description,color},totalCount},milestone{number,title,description,dueOn}," ++
    "comments(first:100){nodes{id,author{login,...on User{id,name}},authorAssociation,body,createdAt,includesCreatedEdit,isMinimized,minimizedReason,reactionGroups{content,users{totalCount}},url,viewerDidAuthor},pageInfo{hasNextPage,endCursor},totalCount},reactionGroups{content,users{totalCount}},createdAt," ++
    "statusCheckRollup:commits(last:1){nodes{commit{statusCheckRollup{contexts(first:100){nodes{__typename,...on StatusContext{context,state,targetUrl,createdAt,description},...on CheckRun{name,checkSuite{workflowRun{workflow{name}}},status,conclusion,startedAt,completedAt,detailsUrl}},pageInfo{hasNextPage,endCursor}}}}}},id," ++
    "closed,closedAt,mergedAt,mergedBy{login},mergeCommit{oid},changedFiles,headRefOid,baseRefOid,mergeStateStatus,reviewDecision,updatedAt,potentialMergeCommit{oid},files(first:100){nodes{additions,deletions,path,changeType}},latestReviews(first:100){nodes{author{login},authorAssociation,submittedAt,body,state}},repository{id,name,nameWithOwner,databaseId,viewerPermission}";

const Op = enum { RepositoryInfo, PullRequestForBranch, PullRequestByNumber, PullRequestCreate, Issue_fields, PullRequest_fields, PullRequest_fields2, Repository_fields };

fn fieldsOf(comptime types: []const []const u8) []const u8 {
    comptime var all: []const u8 = "query Fields{";
    inline for (types) |t| all = all ++ t ++ ":__type(name:\"" ++ t ++ "\"){fields(includeDeprecated:true){name}}";
    return all ++ "}";
}

fn queryOf(op: Op) []const u8 {
    return switch (op) {
        .RepositoryInfo => "fragment repo on Repository{id,databaseId,name,owner{login},sshUrl,hasIssuesEnabled,description,hasWikiEnabled,viewerPermission,defaultBranchRef{name}} query RepositoryInfo($owner:String!,$name:String!){repository(owner:$owner,name:$name){...repo parent{...repo}mergeCommitAllowed rebaseMergeAllowed squashMergeAllowed}}",
        .PullRequestForBranch => "query PullRequestForBranch($owner:String!,$name:String!,$headRefName:String!,$states:[PullRequestState!]){repository(owner:$owner,name:$name){pullRequests(headRefName:$headRefName,states:$states,first:30,orderBy:{field:CREATED_AT,direction:DESC}){nodes{" ++ pr_fields ++ "}}defaultBranchRef{name}}}",
        .PullRequestByNumber => "query PullRequestByNumber($owner:String!,$name:String!,$pr_number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$pr_number){" ++ pr_fields ++ "}}}",
        .Issue_fields => comptime fieldsOf(&.{"Issue"}),
        .PullRequest_fields => comptime fieldsOf(&.{ "PullRequest", "StatusCheckRollupContextConnection" }),
        .PullRequest_fields2 => comptime fieldsOf(&.{"WorkflowRun"}),
        .Repository_fields => comptime fieldsOf(&.{"Repository"}),
        .PullRequestCreate => "mutation PullRequestCreate($input:CreatePullRequestInput!){createPullRequest(input:$input){pullRequest{id,url}}}",
    };
}
const id_query = "query RepositoryId($owner:String!,$name:String!){repository(owner:$owner,name:$name){id}}";

const Names = struct {
    s: []const u8,
    i: usize = 0,

    fn next(n: *Names) ?[]const u8 {
        while (n.i < n.s.len) {
            const c = n.s[n.i];
            if (c == '"') {
                n.i = (std.mem.indexOfScalarPos(u8, n.s, n.i + 1, '"') orelse n.s.len - 1) + 1;
                continue;
            }
            const from = n.i;
            if (!std.ascii.isAlphabetic(c) and c != '_') {
                n.i += 1;
                if (c != '$') continue;
            }
            while (n.i < n.s.len and (std.ascii.isAlphanumeric(n.s[n.i]) or n.s[n.i] == '_')) n.i += 1;
            if (c != '$') return n.s[from..n.i];
        }
        return null;
    }
};

fn opOf(query: []const u8) ?[]const u8 {
    var it = Names{ .s = query };
    while (it.next()) |n| if (eql(u8, n, "query") or eql(u8, n, "mutation")) return it.next();
    return null;
}

const classic_projects = [_][]const u8{ "projectCards", "project", "column" };

fn unknownField(query: []const u8, ours: []const u8) ?[]const u8 {
    var it = Names{ .s = query };
    next: while (it.next()) |n| {
        for (classic_projects) |k| if (eql(u8, n, k)) continue :next;
        var known = Names{ .s = ours };
        while (known.next()) |k| if (eql(u8, n, k)) continue :next;
        return n;
    }
    return null;
}

pub fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var d: u8 = 0;
    for (a, b) |x, y| d |= x ^ y;
    return d == 0;
}

const Plan = union(enum) { refuse: []const u8, send: struct { op: Op, variables: Value } };

pub const Relay = struct {
    host: []const u8,
    owner: []const u8,
    name: []const u8,
    create: bool,
    pass: []const u8,
    token: []const u8,
    refused: []const u8,

    fn string(v: ?Value) ?[]const u8 {
        return if (v) |x| if (x == .string) x.string else null else null;
    }

    fn plan(r: *const Relay, a: Allocator, body: []const u8) Allocator.Error!Plan {
        const unread = Plan{ .refuse = "awl: this request of gh's is not one awl can read." };
        const all = std.json.parseFromSliceLeaky(Value, a, body, .{}) catch return unread;
        if (all != .object) return unread;
        const query = string(all.object.get("query")) orelse return unread;
        const name = opOf(query) orelse return unread;
        if (eql(u8, name, "PullRequestProjectItems")) return .{ .refuse = "Field 'projectItems' doesn't exist on type 'PullRequest'" };
        const op = std.meta.stringToEnum(Op, name) orelse return .{ .refuse = try std.fmt.allocPrint(a, "awl: gh gets the login for `gh pr create` and `gh pr view` only, and this needs more ({s}). The user can run it themselves: ! and the command at awl's prompt.", .{name}) };
        switch (op) {
            .Issue_fields, .PullRequest_fields, .PullRequest_fields2, .Repository_fields => return .{ .send = .{ .op = op, .variables = .{ .object = .empty } } },
            else => {},
        }
        if (op != .RepositoryInfo) if (unknownField(query, queryOf(op))) |f| return .{ .refuse = try std.fmt.allocPrint(a, "awl: gh asked for {s}, which awl does not pass on. Leave it out, or the user runs the command themselves: ! and the command at awl's prompt.", .{f}) };
        const sent = all.object.get("variables") orelse return unread;
        if (sent != .object) return unread;
        var vars: std.json.ObjectMap = .empty;
        if (op == .PullRequestCreate) {
            if (!r.create) return .{ .refuse = "awl: this command may only read pull requests. Run `gh pr create` as a command of its own (not in plan mode)." };
            const input = sent.object.get("input") orelse return unread;
            if (input != .object) return unread;
            var clean: std.json.ObjectMap = .empty;
            var it = input.object.iterator();
            while (it.next()) |e| {
                const k = e.key_ptr.*;
                if (eql(u8, k, "repositoryId")) continue;
                const text = eql(u8, k, "title") or eql(u8, k, "body") or eql(u8, k, "baseRefName") or eql(u8, k, "headRefName");
                const flag = eql(u8, k, "draft") or eql(u8, k, "maintainerCanModify");
                if (!(text and e.value_ptr.* == .string) and !(flag and e.value_ptr.* == .bool)) return .{ .refuse = try std.fmt.allocPrint(a, "awl: gh asked to set {s}, which awl does not pass on. Leave it out, or the user runs the command themselves: ! and the command at awl's prompt.", .{k}) };
                try clean.put(a, k, e.value_ptr.*);
            }
            try vars.put(a, "input", .{ .object = clean });
            return .{ .send = .{ .op = op, .variables = .{ .object = vars } } };
        }
        const owner = string(sent.object.get("owner")) orelse return unread;
        const repo = string(sent.object.get("repo") orelse sent.object.get("name")) orelse return unread;
        if (!std.ascii.eqlIgnoreCase(owner, r.owner) or !std.ascii.eqlIgnoreCase(repo, r.name)) return .{ .refuse = try std.fmt.allocPrint(a, "awl: the login is lent for {s}/{s}, the repository in the question, and gh asked about {s}/{s}. Name the repository with --repo.", .{ r.owner, r.name, owner, repo }) };
        try vars.put(a, "owner", .{ .string = r.owner });
        try vars.put(a, "name", .{ .string = r.name });
        if (op == .PullRequestByNumber) {
            const n = sent.object.get("pr_number") orelse return unread;
            if (n != .integer) return unread;
            try vars.put(a, "pr_number", n);
        }
        if (op == .PullRequestForBranch) {
            const head = sent.object.get("headRefName") orelse return unread;
            if (head != .string) return unread;
            try vars.put(a, "headRefName", head);
            const states = sent.object.get("states") orelse .null;
            if (states == .array) {
                for (states.array.items) |s| if (s != .string) return unread;
            } else if (states != .null) return unread;
            try vars.put(a, "states", states);
        }
        return .{ .send = .{ .op = op, .variables = .{ .object = vars } } };
    }

    const Answer = struct { status: u16, body: []const u8 };

    fn ask(r: *const Relay, a: Allocator, query: []const u8, variables: Value) !Answer {
        var u = http.Url{ .tls = true, .port = 443, .host = r.host, .name = r.host };
        const hub = eql(u8, r.host, "github.com");
        if (hub) u.name = "api.github.com" else if (std.mem.indexOfScalar(u8, r.host, ':')) |i| {
            u.name = r.host[0..i];
            u.port = std.fmt.parseInt(u16, r.host[i + 1 ..], 10) catch return error.Http;
        }
        if (@import("dns.zig").parseIp(u.name)) |ip| u.ip = ip else u.named = !eql(u8, u.name, "localhost");
        const body = try std.json.Stringify.valueAlloc(a, .{ .query = query, .variables = variables }, .{});
        try http.resolve(&u);
        const s = try http.connect(u);
        try http.writeOut(s, u, try std.fmt.allocPrint(a, "POST {s} HTTP/1.1\r\nHost: {s}\r\nUser-Agent: awl\r\nAccept: application/json\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\nAuthorization: Bearer {s}\r\n\r\n", .{ if (hub) "/graphql" else "/api/graphql", if (hub) u.name else r.host, body.len, r.token }));
        try http.writeOut(s, u, body);
        try http.flush(u);
        var up = http.Response{ .fd = s, .tls = true };
        defer up.deinit();
        try up.readHead();
        var out = Buf.init(16 << 20);
        while (try up.body()) |b| {
            out.add(b);
            if (out.full()) return error.Http;
        }
        return .{ .status = up.status, .body = out.items() };
    }

    fn refusal(a: Allocator, text: []const u8) Allocator.Error!Answer {
        return .{ .status = 200, .body = try std.json.Stringify.valueAlloc(a, .{ .data = null, .errors = .{.{ .message = text }} }, .{}) };
    }

    fn answer(r: *const Relay, a: Allocator, body: []const u8) Allocator.Error!Answer {
        const p = switch (try r.plan(a, body)) {
            .refuse => |text| return refusal(a, text),
            .send => |s| s,
        };
        return r.passOn(a, p.op, p.variables) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            return refusal(a, try std.fmt.allocPrint(a, "awl: {s} from outside the sandbox, at {s}.", .{ if (e == error.Resolve) "cannot resolve the host's name" else if (e == error.Tls) @import("tls.zig").detail else "no answer", r.host }));
        };
    }

    fn passOn(r: *const Relay, a: Allocator, op: Op, variables: Value) !Answer {
        var vars = variables;
        if (op == .PullRequestCreate) {
            var where: std.json.ObjectMap = .empty;
            try where.put(a, "owner", .{ .string = r.owner });
            try where.put(a, "name", .{ .string = r.name });
            const got = try r.ask(a, id_query, .{ .object = where });
            const id = idIn(a, got.body) orelse return r.known(a, got);
            try vars.object.getPtr("input").?.object.put(a, "repositoryId", .{ .string = id });
        }
        return r.known(a, try r.ask(a, queryOf(op), vars));
    }

    fn known(r: *const Relay, a: Allocator, got: Answer) Allocator.Error!Answer {
        return if (got.status == 401) refusal(a, r.refused) else got;
    }

    fn idIn(a: Allocator, body: []const u8) ?[]const u8 {
        const got = std.json.parseFromSliceLeaky(struct { data: ?struct { repository: ?struct { id: []const u8 } = null } = null }, a, body, .{ .ignore_unknown_fields = true }) catch return null;
        const data = got.data orelse return null;
        const repository = data.repository orelse return null;
        return repository.id;
    }

    pub fn serve(r: *const Relay, c: i32) !void {
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var rq = http.Response{ .fd = c };
        const line = try rq.rawLine();
        const graph = eql(u8, line, "POST /graphql HTTP/1.1") or eql(u8, line, "POST /api/graphql HTTP/1.1");
        var known_gh = false;
        while (true) {
            const h = try rq.rawLine();
            if (h.len == 0) break;
            const cut = std.mem.indexOfScalar(u8, h, ':') orelse return error.Http;
            const v = std.mem.trim(u8, h[cut + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(h[0..cut], "authorization")) known_gh = std.mem.startsWith(u8, v, "token ") and same(v[6..], r.pass);
            if (std.ascii.eqlIgnoreCase(h[0..cut], "transfer-encoding")) return error.Http;
            if (std.ascii.eqlIgnoreCase(h[0..cut], "content-length")) rq.left = std.fmt.parseInt(usize, v, 10) catch return error.Http;
        }
        if (!known_gh) return write(c, .{ .status = 401, .body = "{\"message\":\"awl: this is awl's relay for one gh command.\"}" });
        if (!graph) return write(c, .{ .status = 403, .body = "{\"message\":\"awl: gh gets the login for `gh pr create` and `gh pr view` only. The user can run this themselves: ! and the command at awl's prompt.\"}" });
        http.idle_ms = 600_000;
        if (rq.left == null or rq.left.? > 1 << 20) return error.Http;
        var body = Buf.init(1 << 20);
        while (try rq.body()) |b| body.add(b);
        return write(c, try r.answer(a, body.items()));
    }

    fn write(c: i32, x: Answer) !void {
        var b: [200]u8 = undefined;
        try http.sendAll(c, std.fmt.bufPrint(&b, "HTTP/1.1 {d} Awl\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ x.status, x.body.len }) catch return error.Http);
        try http.sendAll(c, x.body);
    }
};

const T = std.testing;
const fake = @import("fake.zig");

const test_relay = Relay{ .host = "github.com", .owner = "o", .name = "r", .create = true, .pass = "p", .token = "tok", .refused = "awl: turned down" };

fn planned(r: *const Relay, body: []const u8, refused: ?[]const u8) !bool {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    return switch (try r.plan(arena.allocator(), body)) {
        .refuse => |text| std.mem.indexOf(u8, text, refused orelse return false) != null,
        .send => refused == null,
    };
}

test "plan: gh's requests for the repository in the question, and what is refused" {
    const r = test_relay;
    try T.expect(try planned(&r, "{\"query\":\"query RepositoryInfo($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { id parent { id } } }\",\"variables\":{\"owner\":\"O\",\"name\":\"r\"}}", null));
    try T.expect(try planned(&r, "{\"query\":\"query PullRequestForBranch{repository(owner: $owner, name: $repo){pullRequests{nodes{url}}}}\",\"variables\":{\"owner\":\"o\",\"repo\":\"r\",\"headRefName\":\"b\",\"states\":[\"OPEN\"]}}", null));
    try T.expect(try planned(&r, "{\"query\":\"query PullRequestByNumber{repository{pullRequest{title}}}\",\"variables\":{\"owner\":\"o\",\"repo\":\"r\",\"pr_number\":7}}", null));
    try T.expect(try planned(&r, "{\"query\":\"query RepositoryInfo{repository{id}}\",\"variables\":{\"owner\":\"o\",\"name\":\"other\"}}", "gh asked about o/other"));
    try T.expect(try planned(&r, "{\"query\":\"query PullRequestByNumber{repository{owner{repositories{nodes{id}}}}}\",\"variables\":{\"owner\":\"o\",\"repo\":\"r\",\"pr_number\":1}}", "gh asked for repositories"));
    try T.expect(try planned(&r, "{\"query\":\"{viewer{login}}\",\"variables\":{}}", "not one awl can read"));
    try T.expect(try planned(&r, "{\"query\":\"mutation RepositoryDelete{deleteRepository{id}}\",\"variables\":{}}", "only, and this needs more (RepositoryDelete)"));
    try T.expect(try planned(&r, "{\"query\":\"query PullRequestByNumber{repository{id}}\",\"variables\":{\"owner\":\"o\",\"repo\":\"r\",\"pr_number\":\"7\"}}", "not one awl can read"));
    try T.expect(try planned(&r, "{\"query\":\"query PullRequestForBranch{repository{id}}\",\"variables\":{\"owner\":\"o\",\"repo\":\"r\",\"headRefName\":\"b\",\"states\":[{}]}}", "not one awl can read"));
    try T.expect(try planned(&r, "{\"query\":\"mutation PullRequestCreate{createPullRequest{id}}\",\"variables\":{\"input\":{\"title\":\"t\",\"headRepositoryId\":\"X\"}}}", "asked to set headRepositoryId"));
    try T.expect(try planned(&r, "{\"query\":\"mutation PullRequestCreate{createPullRequest{id}}\",\"variables\":{\"input\":{\"title\":{\"a\":1}}}}", "asked to set title"));
    for ([_][]const u8{ "", "[]", "{", "{\"query\":7}", "{\"query\":\"\"}", "{\"query\":\"query\"}", "{\"query\":\"query \\\"\"}", "{\"query\":\"query RepositoryInfo{id}\"}", "{\"query\":\"query RepositoryInfo{id}\",\"variables\":[]}", "{\"query\":\"mutation PullRequestCreate{id}\",\"variables\":{\"input\":[]}}" }) |bad| try T.expect(try planned(&r, bad, "not one awl can read"));
    try T.expect(try planned(&r, "{\"query\":\"query Issue_fields{Issue: __type(name: \\\"Issue\\\"){fields{name}}}\"}", null));
    try T.expectEqualStrings("query Fields{Issue:__type(name:\"Issue\"){fields(includeDeprecated:true){name}}}", queryOf(.Issue_fields));
    try T.expect(try planned(&r, "{\"query\":\"query PullRequestByNumber{repository{pullRequest{title,projectCards(first:100){nodes{project{name}column{name}},totalCount}}}}\",\"variables\":{\"owner\":\"o\",\"repo\":\"r\",\"pr_number\":7}}", null));
    var reads = test_relay;
    reads.create = false;
    try T.expect(try planned(&reads, "{\"query\":\"mutation PullRequestCreate{createPullRequest{id}}\",\"variables\":{\"input\":{\"title\":\"t\"}}}", "may only read pull requests"));
}

test "answer: a pull request goes to the repository awl looked up, whatever id gh sent, in awl's own words" {
    const Hub = struct {
        seen: [3]Buf = @splat(Buf.init(1 << 16)),
        n: usize = 0,
        status: u16 = 200,
        fn answer(ctx: *anyopaque, q: fake.Request) fake.Reply {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            h.seen[h.n].print("{s} {s} {s} {s}", .{ q.host, q.target, q.header("Authorization") orelse "-", q.body });
            h.n += 1;
            return .{ .status = h.status, .body = if (h.n == 1) "{\"data\":{\"repository\":{\"id\":\"REAL\"}}}" else "{\"data\":{\"createPullRequest\":{}}}" };
        }
    };
    var hub = Hub{};
    defer for (&hub.seen) |*b| b.free();
    fake.answerWith(.{ .ctx = &hub, .answer = &Hub.answer });
    defer fake.off();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const create = "{\"query\":\"mutation PullRequestCreate($input: CreatePullRequestInput!) { createPullRequest(input: $input) { pullRequest { id url } } }\",\"variables\":{\"input\":{\"repositoryId\":\"EVIL\",\"title\":\"t\",\"draft\":true}}}";
    const got = try test_relay.answer(a, create);
    try T.expectEqualStrings("{\"data\":{\"createPullRequest\":{}}}", got.body);
    try T.expectEqual(@as(usize, 2), hub.n);
    try T.expect(std.mem.startsWith(u8, hub.seen[0].items(), "api.github.com /graphql Bearer tok {\"query\":\"query RepositoryId("));
    const sent = hub.seen[1].items();
    try T.expect(std.mem.indexOf(u8, sent, "\"repositoryId\":\"REAL\"") != null and std.mem.indexOf(u8, sent, "EVIL") == null and std.mem.indexOf(u8, sent, "\"draft\":true") != null);
    hub.status = 401;
    hub.n = 1;
    const no = try test_relay.answer(a, "{\"query\":\"query RepositoryInfo{repository{id,aNewField,owner{repositories{id}}}}\",\"variables\":{\"owner\":\"o\",\"name\":\"r\"}}");
    const own = hub.seen[1].items()[sent.len..];
    try T.expect(std.mem.indexOf(u8, own, "sshUrl") != null and std.mem.indexOf(u8, own, "aNewField") == null and std.mem.indexOf(u8, own, "repositories") == null);
    try T.expect(no.status == 200 and std.mem.indexOf(u8, no.body, "\"message\":\"awl: turned down\"") != null);
}
