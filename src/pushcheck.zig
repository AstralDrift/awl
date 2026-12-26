const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const auth = @import("auth.zig");
const Buf = @import("buf.zig").Buf;
const eql = std.mem.eql;
const startsWith = std.mem.startsWith;
const Allocator = std.mem.Allocator;

pub const most_bytes = 256 << 20;
const most_commits = 2000;
const most_merges = 40;
const none = "0" ** 40;

pub const Update = struct { old: []const u8, new: []const u8, ref: []const u8, why: []const u8 = "" };
pub const Request = struct { updates: []Update, side_band: bool, pack_at: usize };
const Parsed = union(enum) { request: Request, probe, refuse: []const u8 };

pub const Line = struct { text: []const u8, end: bool = false };

pub fn nextLine(s: []const u8, at: *usize) error{Bad}!?Line {
    if (at.* == s.len) return null;
    if (s.len - at.* < 4) return error.Bad;
    for (s[at.*..][0..4]) |c| if (!std.ascii.isHex(c)) return error.Bad;
    const n = std.fmt.parseInt(usize, s[at.*..][0..4], 16) catch return error.Bad;
    if (n == 0) {
        at.* += 4;
        return .{ .text = "", .end = true };
    }
    if (n < 4 or n > s.len - at.*) return error.Bad;
    defer at.* += n;
    return .{ .text = s[at.* + 4 .. at.* + n] };
}

fn isId(s: []const u8) bool {
    if (s.len != 40) return false;
    for (s) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

fn has(list: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, list, " \n");
    while (it.next()) |w| if (eql(u8, w, word) or (startsWith(u8, w, word) and w.len > word.len and w[word.len] == '=')) return true;
    return false;
}

pub fn parse(a: Allocator, body: []const u8) Allocator.Error!Parsed {
    const unread = Parsed{ .refuse = "this push is not in a form awl can check" };
    if (eql(u8, body, "0000")) return .probe;
    var updates: std.ArrayList(Update) = .empty;
    var at: usize = 0;
    var caps: []const u8 = "";
    while (true) {
        const l = (nextLine(body, &at) catch return unread) orelse return unread;
        if (l.end) break;
        var text = l.text;
        if (updates.items.len == 0) if (std.mem.indexOfScalar(u8, text, 0)) |z| {
            caps = text[z + 1 ..];
            text = text[0..z];
        };
        text = std.mem.trimEnd(u8, text, "\n");
        if (text.len < 83 or text[40] != ' ' or text[81] != ' ' or !isId(text[0..40]) or !isId(text[41..81])) return unread;
        if (updates.items.len == 100) return .{ .refuse = "awl checks at most 100 branches in one push" };
        try updates.append(a, .{ .old = text[0..40], .new = text[41..81], .ref = text[82..] });
    }
    for ([_][]const u8{ "push-options", "push-cert" }) |c| if (has(caps, c)) return .{ .refuse = "push options and signed pushes are not lent the login without a question" };
    if (updates.items.len == 0) return unread;
    for (updates.items, 0..) |u, i| for (updates.items[0..i]) |o| if (eql(u8, u.ref, o.ref)) return unread;
    if (at < body.len and !startsWith(u8, body[at..], "PACK")) return unread;
    return .{ .request = .{ .updates = updates.items, .side_band = has(caps, "side-band-64k"), .pack_at = at } };
}

pub fn rule(u: Update, default: []const u8) []const u8 {
    if (startsWith(u8, u.ref, "refs/tags/")) return "Full access does not push tags";
    if (!startsWith(u8, u.ref, "refs/heads/") or u.ref.len == 11) return "Full access pushes branches only";
    const name = u.ref[11..];
    for (name) |c| if (c <= ' ' or c == 127 or std.mem.indexOfScalar(u8, "~^:?*[\\", c) != null) return "this branch name is not one awl takes";
    if (eql(u8, name, default)) return "Full access does not push to the default branch";
    if (eql(u8, u.new, none)) return "Full access does not delete branches";
    return "";
}

pub fn defaultBranch(advert: []const u8) []const u8 {
    var at: usize = 0;
    while (nextLine(advert, &at) catch return "") |l| {
        const z = std.mem.indexOfScalar(u8, l.text, 0) orelse continue;
        var it = std.mem.tokenizeAny(u8, l.text[z + 1 ..], " \n");
        while (it.next()) |w| if (startsWith(u8, w, "symref=HEAD:refs/heads/")) return w["symref=HEAD:refs/heads/".len..];
        return "";
    }
    return "";
}

pub fn advertised(a: Allocator, raw: []const u8) (Allocator.Error || error{Bad})![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    var done = false;
    while (try nextLine(raw, &at)) |l| {
        const z = std.mem.indexOfScalar(u8, l.text, 0) orelse {
            try out.appendSlice(a, if (l.end) "0000" else raw[at - l.text.len - 4 .. at]);
            continue;
        };
        if (done) return error.Bad;
        done = true;
        var caps: std.ArrayList(u8) = .empty;
        var it = std.mem.tokenizeAny(u8, l.text[z + 1 ..], " \n");
        while (it.next()) |w| {
            if (startsWith(u8, w, "object-format=") and !eql(u8, w, "object-format=sha1")) return error.Bad;
            const keep = for ([_][]const u8{ "report-status", "report-status-v2", "delete-refs", "side-band-64k", "quiet", "atomic", "ofs-delta", "object-format=sha1" }) |k| {
                if (eql(u8, w, k)) break true;
            } else startsWith(u8, w, "agent=");
            if (!keep) continue;
            try caps.append(a, ' ');
            try caps.appendSlice(a, w);
        }
        try caps.appendSlice(a, " no-thin");
        try out.appendSlice(a, try std.fmt.allocPrint(a, "{x:0>4}{s}\x00{s}\n", .{ 4 + z + 1 + caps.items.len + 1, l.text[0..z], caps.items }));
    }
    return if (done) out.items else error.Bad;
}

fn line(a: Allocator, out: *std.ArrayList(u8), band: []const u8, text: []const u8) Allocator.Error!void {
    try out.appendSlice(a, try std.fmt.allocPrint(a, "{x:0>4}{s}{s}", .{ 4 + band.len + text.len, band, text }));
}

pub fn refusal(a: Allocator, r: Request) Allocator.Error![]const u8 {
    var inner: std.ArrayList(u8) = .empty;
    try line(a, &inner, "", "unpack ok\n");
    for (r.updates) |u| try line(a, &inner, "", try std.fmt.allocPrint(a, "ng {s} awl: {s}\n", .{ u.ref, if (u.why.len > 0) u.why else "refused with the rest of this push" }));
    try inner.appendSlice(a, "0000");
    if (!r.side_band) return inner.items;
    var out: std.ArrayList(u8) = .empty;
    var rest: []const u8 = inner.items;
    while (rest.len > 0) {
        const n = @min(rest.len, 60_000);
        try line(a, &out, "\x01", rest[0..n]);
        rest = rest[n..];
    }
    try out.appendSlice(a, "0000");
    return out.items;
}

pub fn accepted(a: Allocator, reply: []const u8, side_band: bool) Allocator.Error![]const []const u8 {
    var inner: std.ArrayList(u8) = .empty;
    if (side_band) {
        var at: usize = 0;
        while (nextLine(reply, &at) catch null) |l| if (l.text.len > 0 and l.text[0] == 1) try inner.appendSlice(a, l.text[1..]);
    } else try inner.appendSlice(a, reply);
    var refs: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    var unpacked = false;
    while (nextLine(inner.items, &at) catch null) |l| {
        const text = std.mem.trimEnd(u8, l.text, "\n");
        if (eql(u8, text, "unpack ok")) unpacked = true;
        if (unpacked and startsWith(u8, text, "ok refs/heads/")) try refs.append(a, text["ok refs/heads/".len..]);
    }
    return refs.items;
}

const Commit = struct { id: []const u8, parents: []const []const u8 };

fn commitsIn(a: Allocator, text: []const u8) (Allocator.Error || error{Bad})![]const Commit {
    var out: std.ArrayList(Commit) = .empty;
    var it = std.mem.tokenizeScalar(u8, text, '\n');
    while (it.next()) |l| {
        var ids: std.ArrayList([]const u8) = .empty;
        var words = std.mem.tokenizeScalar(u8, l, ' ');
        while (words.next()) |w| {
            if (!isId(w)) return error.Bad;
            try ids.append(a, w);
        }
        if (ids.items.len == 0) return error.Bad;
        try out.append(a, .{ .id = ids.items[0], .parents = ids.items[1..] });
    }
    return out.items;
}

const Workflows = std.StringHashMapUnmanaged([]const u8);

fn workflowsIn(a: Allocator, ids: []const []const u8, text: []const u8) (Allocator.Error || error{Bad})!Workflows {
    var out: Workflows = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    for (ids) |id| {
        const root = it.next() orelse return error.Bad;
        const folder = it.next() orelse return error.Bad;
        const flows = it.next() orelse return error.Bad;
        if (std.mem.indexOf(u8, root, " tree ") != 40) return error.Bad;
        const gone = std.mem.endsWith(u8, flows, " missing");
        if (gone and !startsWith(u8, flows, id)) return error.Bad;
        if (!gone and (flows.len < 41 or !isId(flows[0..40]))) return error.Bad;
        if (std.mem.endsWith(u8, folder, " missing") and !(startsWith(u8, folder, id) and gone)) return error.Bad;
        try out.put(a, id, if (gone) "" else flows[0..40]);
    }
    return out;
}

const Kept = enum { yes, no, ask_base };

fn kept(w: *const Workflows, c: Commit, base: ?[]const u8) Kept {
    const mine = w.get(c.id) orelse return .no;
    if (c.parents.len == 0) return if (mine.len == 0) .yes else .no;
    const first = w.get(c.parents[0]) orelse return .no;
    for (c.parents[1..]) |p| if (!eql(u8, w.get(p) orelse return .no, first)) break else continue else return if (eql(u8, mine, first)) .yes else .no;
    if (c.parents.len != 2) return .no;
    const second = w.get(c.parents[1]).?;
    const b = base orelse return .ask_base;
    const want = if (eql(u8, b, first)) second else if (eql(u8, b, second)) first else return .no;
    return if (eql(u8, mine, want)) .yes else .no;
}

pub const Place = struct { dir: []const u8, url: []const u8, proxy: []const u8 };

const Git = struct {
    a: Allocator,
    p: Place,

    fn path(g: Git, name: []const u8) Allocator.Error![]const u8 {
        return std.mem.concat(g.a, u8, &.{ g.p.dir, "/", name });
    }

    fn sh(g: Git, parts: []const []const u8) Allocator.Error!?[]const u8 {
        var script: std.ArrayList(u8) = .empty;
        try script.appendSlice(g.a, "cd '");
        try script.appendSlice(g.a, g.p.dir);
        try script.appendSlice(g.a, "' && ulimit -f 1048576 && g() { env -i PATH=/usr/bin:/bin HOME=/nonexistent GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_NO_REPLACE_OBJECTS=1 GIT_TERMINAL_PROMPT=0 timeout -k 1 150 /usr/bin/git --git-dir=c.git \"$@\"; } && ");
        for (parts) |s| try script.appendSlice(g.a, s);
        const out = try g.a.alloc(u8, 8 << 10);
        var err: [100]u8 = undefined;
        var err_n: usize = 0;
        const n = auth.run(script.items, out, &err, &err_n) orelse return null;
        return out[0..n];
    }

    fn write(g: Git, name: []const u8, text: []const u8) !void {
        const f = try sys.open(try g.path(name), .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
        defer sys.close(f);
        try sys.writeAll(f, text);
    }

    fn read(g: Git, name: []const u8) !?[]const u8 {
        var b = Buf.init(4 << 20);
        const f = sys.open(try g.path(name), .{ .CLOEXEC = true }, 0) catch return null;
        defer sys.close(f);
        while (!b.full()) {
            const room = b.extend(1 << 16);
            const n = sys.read(f, room) catch return null;
            b.truncate(b.len - (room.len - n));
            if (n == 0) return b.items();
        }
        return null;
    }
};

const unsure = "awl could not check this push with the host";

pub fn check(a: Allocator, p: Place, r: Request) !bool {
    const all = struct {
        fn refuse(q: Request, why: []const u8) bool {
            for (q.updates) |*u| u.why = why;
            return false;
        }
    }.refuse;
    const g = Git{ .a = a, .p = p };
    _ = try g.sh(&.{"g init -q --bare --template= c.git 2>/dev/null"}) orelse return all(r, unsure);
    try g.write("c.git/config", try std.fmt.allocPrint(a, "[core]\n\trepositoryformatversion = 1\n\tbare = true\n[extensions]\n\tpartialClone = host\n[remote \"host\"]\n\turl = {s}\n\tpromisor = true\n\tpartialclonefilter = tree:0\n\tfetch = +refs/heads/*:refs/host/*\n[http]\n\tproxy = {s}\n\tproxyAuthMethod = basic\n[gc]\n\tauto = 0\n[maintenance]\n\tauto = false\n", .{ p.url, p.proxy }));
    _ = try g.sh(&.{"g fetch -q --no-tags --filter=tree:0 host && g for-each-ref --format='%(objectname) %(refname)' refs/host >refs"}) orelse return all(r, unsure);
    const refs = try g.read("refs") orelse return all(r, unsure);
    var good = true;
    for (r.updates) |*u| {
        const now = hostHas(refs, u.ref["refs/heads/".len..]);
        if (!eql(u8, now, u.old)) {
            u.why = "the branch moved on the host since: fetch, then push again";
            good = false;
        }
    }
    if (!good) return false;
    _ = try g.sh(&.{ try std.fmt.allocPrint(a, "tail -c +{d} push", .{r.pack_at + 1}), " >c.git/objects/pack/pack-push.pack && g index-pack --fsck-objects c.git/objects/pack/pack-push.pack >/dev/null 2>&1" }) orelse return all(r, "the objects in this push are damaged or not complete");
    var news: std.ArrayList(u8) = .empty;
    for (r.updates) |*u| {
        const kind = try g.sh(&.{ "g cat-file -t ", u.new }) orelse return all(r, unsure);
        if (!eql(u8, kind, "commit\n")) return all(r, "a branch can only point at a commit");
        if (!eql(u8, u.old, none)) {
            const said = try g.sh(&.{ "if g merge-base --is-ancestor ", u.old, " ", u.new, "; then echo on; elif [ $? = 1 ]; then echo off; fi" }) orelse return all(r, unsure);
            if (eql(u8, said, "off\n")) {
                u.why = "Full access does not force a push: the branch on the host has commits that this one does not";
                good = false;
            } else if (!eql(u8, said, "on\n")) return all(r, unsure);
        }
        try news.appendSlice(a, u.new);
        try news.append(a, '\n');
    }
    if (!good) return false;
    try g.write("news", news.items);
    _ = try g.sh(&.{ try std.fmt.allocPrint(a, "g rev-list --parents --max-count={d}", .{most_commits + 1}), " --stdin --not --glob='refs/host/*' <news >commits" }) orelse return all(r, unsure);
    const commits = commitsIn(a, try g.read("commits") orelse return all(r, unsure)) catch return all(r, unsure);
    if (commits.len > most_commits) return all(r, "awl checks at most 2000 new commits in one push");
    if (commits.len == 0) return true;
    var ids: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (commits) |c| {
        if (!(try seen.getOrPut(a, c.id)).found_existing) try ids.append(a, c.id);
        for (c.parents) |q| if (!(try seen.getOrPut(a, q)).found_existing) try ids.append(a, q);
    }
    var flows = try workflowsOf(g, ids.items) orelse return all(r, unsure);
    var merges: usize = 0;
    for (commits) |c| {
        var answer = kept(&flows, c, null);
        if (answer == .ask_base) {
            merges += 1;
            if (merges > most_merges) return all(r, "awl cannot tell whether these merges change .github/workflows");
            const said = try g.sh(&.{ "g merge-base --all ", c.parents[0], " ", c.parents[1], " || [ $? = 1 ]" }) orelse return all(r, unsure);
            var bases: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeScalar(u8, said, '\n');
            while (it.next()) |b| try bases.append(a, b);
            const theirs = try workflowsOf(g, bases.items) orelse return all(r, unsure);
            var base: []const u8 = if (bases.items.len == 0) "" else theirs.get(bases.items[0]).?;
            for (bases.items) |b| if (!eql(u8, theirs.get(b).?, base)) {
                base = "?";
            };
            answer = kept(&flows, c, base);
        }
        if (answer != .yes) return all(r, try std.fmt.allocPrint(a, "Full access does not push changes of .github/workflows (commit {s})", .{c.id[0..10]}));
    }
    return true;
}

fn hostHas(refs: []const u8, name: []const u8) []const u8 {
    var it = std.mem.tokenizeScalar(u8, refs, '\n');
    while (it.next()) |l| if (l.len > 51 and eql(u8, l[41..51], "refs/host/") and eql(u8, l[51..], name)) return l[0..40];
    return none;
}

fn workflowsOf(g: Git, ids: []const []const u8) !?Workflows {
    if (ids.len == 0) return .empty;
    var q: std.ArrayList(u8) = .empty;
    for (ids) |id| {
        if (!isId(id)) return null;
        for ([_][]const u8{ "^{tree}\n", ":.github\n", ":.github/workflows\n" }) |s| {
            try q.appendSlice(g.a, id);
            try q.appendSlice(g.a, s);
        }
    }
    try g.write("ask", q.items);
    _ = try g.sh(&.{"g cat-file --batch-check <ask >told"}) orelse return null;
    return workflowsIn(g.a, ids, try g.read("told") orelse return null) catch return null;
}

const T = std.testing;
const id_a = "a" ** 40;
const id_b = "b" ** 40;
const id_c = "c" ** 40;

fn pkt(a: Allocator, s: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{x:0>4}{s}", .{ s.len + 4, s });
}

test "parse: a push as git sends it, and every form awl does not know is refused" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = none ++ " " ++ id_a ++ " refs/heads/f\x00 report-status-v2 side-band-64k object-format=sha1 agent=git/2.43.0";
    const two = try std.mem.concat(a, u8, &.{ try pkt(a, first), try pkt(a, id_a ++ " " ++ none ++ " refs/tags/t"), "0000PACKrest" });
    const r = (try parse(a, two)).request;
    try T.expectEqual(@as(usize, 2), r.updates.len);
    try T.expect(r.side_band and startsWith(u8, two[r.pack_at..], "PACK"));
    try T.expectEqualStrings("refs/tags/t", r.updates[1].ref);
    try T.expect(try parse(a, "0000") == .probe);
    for ([_][]const u8{
        "",
        "000",
        "zzzz",
        "+0a4",
        "0003",
        "ffff",
        "00000000",
        try std.mem.concat(a, u8, &.{ try pkt(a, first), "0000JUNK" }),
        try pkt(a, first),
        try std.mem.concat(a, u8, &.{ try pkt(a, first), try pkt(a, none ++ " " ++ id_b ++ " refs/heads/f"), "0000PACK" }),
        try std.mem.concat(a, u8, &.{ try pkt(a, "shallow " ++ id_a), try pkt(a, first), "0000PACK" }),
        try std.mem.concat(a, u8, &.{ try pkt(a, "push-cert\x00push-cert"), "0000PACK" }),
        try std.mem.concat(a, u8, &.{ try pkt(a, none ++ " " ++ id_a ++ " refs/heads/f\x00 report-status push-options"), "0000", try pkt(a, "merge_request.create"), "0000PACK" }),
    }) |bad| try T.expect(try parse(a, bad) == .refuse);
}

test "rule: branches other than the default one, and nothing else" {
    const Case = struct { []const u8, []const u8, []const u8 };
    for ([_]Case{
        .{ "refs/heads/f", id_a, "" },
        .{ "refs/heads/main2", id_a, "" },
        .{ "refs/heads/main", id_a, "default branch" },
        .{ "refs/heads/f", none, "delete" },
        .{ "refs/tags/v1", id_a, "tags" },
        .{ "refs/pull/1/head", id_a, "branches only" },
        .{ "refs/heads/", id_a, "branches only" },
        .{ "HEAD", id_a, "branches only" },
        .{ "refs/heads/a b", id_a, "name" },
        .{ "refs/heads/a\n", id_a, "name" },
    }) |c| {
        const why = rule(.{ .old = none, .new = c[1], .ref = c[0] }, "main");
        try T.expect(if (c[2].len == 0) why.len == 0 else std.mem.indexOf(u8, why, c[2]) != null);
    }
}

test "advertised: only what awl can check is offered to git, and packs come whole" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const raw = try std.mem.concat(a, u8, &.{ try pkt(a, "# service=git-receive-pack\n"), "0000", try pkt(a, id_a ++ " refs/heads/main\x00report-status delete-refs push-options push-cert=x object-format=sha1 agent=git/2\n"), try pkt(a, id_b ++ " refs/heads/other-one\n"), "0000" });
    var at: usize = 0;
    while (try nextLine(raw, &at)) |_| {}
    const got = try advertised(a, raw);
    try T.expect(std.mem.indexOf(u8, got, "\x00 report-status delete-refs object-format=sha1 agent=git/2 no-thin\n") != null and std.mem.indexOf(u8, got, "other-one") != null);
    at = 0;
    while (try nextLine(got, &at)) |_| {}
    try T.expectError(error.Bad, advertised(a, "0000"));
    const up = try std.mem.concat(a, u8, &.{ try pkt(a, "# service=git-upload-pack\n"), "0000", try pkt(a, id_a ++ " HEAD\x00multi_ack symref=HEAD:refs/heads/trunk filter\n"), "0000" });
    try T.expectEqualStrings("trunk", defaultBranch(up));
    try T.expectEqualStrings("", defaultBranch("0000"));
}

test "refusal and accepted: git's report, in a side band and without" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var us = [_]Update{ .{ .old = none, .new = id_a, .ref = "refs/heads/main", .why = "no" }, .{ .old = none, .new = id_a, .ref = "refs/heads/f" } };
    for ([_]bool{ false, true }) |band| {
        const said = try refusal(a, .{ .updates = &us, .side_band = band, .pack_at = 0 });
        try T.expect(std.mem.indexOf(u8, said, "ng refs/heads/main awl: no\n") != null and std.mem.indexOf(u8, said, "ng refs/heads/f awl: refused with the rest") != null);
        try T.expectEqual(@as(usize, 0), (try accepted(a, said, band)).len);
    }
    const report = try std.mem.concat(a, u8, &.{ try pkt(a, "unpack ok\n"), try pkt(a, "ok refs/heads/f\n"), try pkt(a, "ng refs/heads/g no\n"), "0000" });
    const ok = try accepted(a, try std.mem.concat(a, u8, &.{ try pkt(a, try std.mem.concat(a, u8, &.{ "\x01", report })), "0000" }), true);
    try T.expectEqual(@as(usize, 1), ok.len);
    try T.expectEqualStrings("f", ok[0]);
    try T.expectEqual(@as(usize, 0), (try accepted(a, try std.mem.concat(a, u8, &.{ try pkt(a, "unpack broken\n"), try pkt(a, "ok refs/heads/f\n"), "0000" }), false)).len);
}

test "kept: a commit leaves .github/workflows as its parents have it, and a merge takes only the side that changed it" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var w: Workflows = .empty;
    try w.put(a, "old", "1");
    try w.put(a, "main", "2");
    try w.put(a, "evil", "3");
    try w.put(a, "bare", "");
    const C = struct { []const u8, []const []const u8, ?[]const u8, Kept };
    for ([_]C{
        .{ "old", &.{"old"}, null, .yes },
        .{ "evil", &.{"old"}, null, .no },
        .{ "bare", &.{"old"}, null, .no },
        .{ "bare", &.{}, null, .yes },
        .{ "old", &.{}, null, .no },
        .{ "main", &.{ "old", "main" }, null, .ask_base },
        .{ "main", &.{ "old", "main" }, "1", .yes },
        .{ "old", &.{ "old", "main" }, "1", .no },
        .{ "old", &.{ "main", "old" }, "1", .no },
        .{ "evil", &.{ "old", "main" }, "1", .no },
        .{ "main", &.{ "old", "main" }, "?", .no },
        .{ "old", &.{ "old", "old" }, null, .yes },
        .{ "old", &.{ "old", "main", "main" }, null, .no },
        .{ "old", &.{"gone"}, null, .no },
    }) |c| try T.expectEqual(c[3], kept(&w, .{ .id = c[0], .parents = c[1] }, c[2]));
}

test "workflowsIn: git's answers, and one that is not whole is no answer" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = id_c ++ " tree 36\n";
    var w = try workflowsIn(a, &.{ id_a, id_b }, tree ++ tree ++ tree ++ tree ++ id_b ++ ":.github missing\n" ++ id_b ++ ":.github/workflows missing\n");
    try T.expectEqualStrings(id_c, w.get(id_a).?);
    try T.expectEqualStrings("", w.get(id_b).?);
    for ([_][]const u8{ "", tree, tree ++ tree, id_a ++ "^{tree} missing\n" ++ tree ++ tree, tree ++ tree ++ "what\n", tree ++ id_a ++ ":.github missing\n" ++ tree }) |bad| try T.expectError(error.Bad, workflowsIn(a, &.{id_a}, bad));
}
