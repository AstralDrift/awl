//! Prompt commands: `/NAME args` sends a saved prompt. Files `NAME.md` in
//! `<project>/.agents/prompts/` (a trusted folder only) and `~/.config/awl/prompts/` (the project's win); `$ARGUMENTS`
//! takes everything after the name, `$1`..`$9` its words; with no placeholder the arguments
//! are added at the end. An optional front matter (`---` … `description: …` … `---`) is not
//! sent; its description shows in /help and the command picker. /review and /init are built in
//! (a file with the same name replaces one). `/skill:NAME args` sends a skill (skills.zig) byte for
//! byte without its front matter, in a `<skill>` block, the arguments after it; so a skill marked
//! disable-model-invocation is reachable, and no skill name can clash with a TUI command.
const std = @import("std");
const sys = @import("sys.zig");
const Buf = @import("buf.zig").Buf;
const skills = @import("skills.zig");

const builtin = [_]struct { name: []const u8, body: []const u8 }{
    .{ .name = "review", .body =
    \\---
    \\description: review the uncommitted changes (reads only)
    \\---
    \\Review the changes in this repository that are not committed yet: run git status and git diff (and git diff --cached), and read new files whole (read with limit 2000). Look for bugs, security problems, broken behavior for existing callers and missing tests. Report what you find ordered by severity, each with file:line and a one-line fix; say plainly if you find nothing. Do not change any files.
    \\$ARGUMENTS
    },
    .{ .name = "init", .body =
    \\---
    \\description: write AGENTS.md, the project notes agents read at the start of every session
    \\---
    \\Write AGENTS.md at the project root for coding agents: how to build, test and run the project, the source layout, conventions you can see in the code, and anything surprising. Facts only, each checked against the files; a new file stays under 60 lines. If AGENTS.md exists, edit it, don't rewrite it: keep its rules and wording, add what is missing, fix only what the files contradict. End with a few lines on what you wrote or changed.
    \\$ARGUMENTS
    },
};

/// The folders searched, project first. `root`: the project root.
fn dirs(root: []const u8, b1: []u8, b2: []u8) [2][]const u8 {
    // A repository's prompt files are text a stranger wrote, and one can replace /review: they
    // load only in a trusted folder, as its skills do (main.zig decides).
    const p = if (skills.project_trusted) (std.fmt.bufPrint(b1, "{s}/.agents/prompts", .{root}) catch "") else "";
    const u = sys.configPath(b2, "awl/prompts");
    return .{ p, u };
}

/// How many prompt commands the files in `dir` give (count() of an untrusted folder's prompts).
pub fn count(dir: []const u8) usize {
    var n: usize = 0;
    const dfd = sys.open(dir, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch return 0;
    defer sys.close(dfd);
    var b: [8192]u8 align(8) = undefined;
    while (true) {
        const linux = std.os.linux;
        const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch break;
        if (got == 0) break;
        var off: usize = 0;
        while (off < got) {
            const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
            off += e.reclen;
            const nm = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off - e.reclen + @offsetOf(linux.dirent64, "name")])), 0);
            if (std.mem.endsWith(u8, nm, ".md") and usable(nm[0 .. nm.len - 3])) n += 1;
        }
    }
    return n;
}

/// Whether `name` can be a prompt command (load() takes it).
fn usable(name: []const u8) bool {
    return name.len > 0 and name.len <= 64 and std.mem.indexOfAny(u8, name, "/.") == null;
}

/// Append file `p` whole to `out`; false when it cannot be opened.
fn readAll(p: []const u8, out: *Buf) bool {
    if (@import("sandbox.zig").userHidden(p)) return false; // AWL_SANDBOX_HIDE: never into a message
    const f = sys.open(p, .{ .CLOEXEC = true }, 0) catch return false;
    defer sys.close(f);
    while (true) {
        const dst = out.extend(1 << 16);
        const got = sys.read(f, dst) catch 0;
        out.truncate(out.len - (dst.len - got));
        if (got == 0) return true;
    }
}

/// The text of prompt `name` (file or built in) in `out`; false when there is none.
pub fn load(root: []const u8, name: []const u8, out: *Buf) bool {
    if (!usable(name)) return false;
    var b1: [4200]u8 = undefined;
    var b2: [4200]u8 = undefined;
    for (dirs(root, &b1, &b2)) |d| {
        if (d.len == 0) continue;
        var pb: [4400]u8 = undefined;
        const p = std.fmt.bufPrint(&pb, "{s}/{s}.md", .{ d, name }) catch continue;
        if (readAll(p, out)) return true;
    }
    for (builtin) |bi| if (std.mem.eql(u8, bi.name, name)) {
        out.add(bi.body);
        return true;
    };
    return false;
}

pub const Kind = enum { prompt, builtin, skill };

/// `text` ("/name args") as the message to send, in `out`, and the command's description in
/// `desc`; null when `name` is no prompt command. A prompt's placeholders are filled (expand); a
/// skill's text is never touched.
pub fn expandLine(root: []const u8, text: []const u8, out: *Buf, desc: *Buf) error{ UnknownSkill, TooBig, Unreadable }!?Kind {
    const end = std.mem.indexOfAny(u8, text, " \t\n") orelse text.len;
    const name = text[1..end];
    const args = std.mem.trim(u8, text[end..], " \t\n");
    if (std.mem.startsWith(u8, name, "skill:")) {
        const sk = skills.find(name[6..]) orelse return error.UnknownSkill;
        var t = Buf.init(1 << 20);
        defer t.free();
        if (!readAll(sk.path, &t)) return error.Unreadable;
        if (t.full()) return error.TooBig;
        const body = std.mem.trim(u8, split(lf(t.items())).body, " \t\r\n");
        out.add("<skill name=\"");
        xml(out, sk.name);
        out.add("\" location=\"");
        xml(out, sk.path);
        out.add("\">\nReferences are relative to ");
        xml(out, sk.path[0 .. sk.path.len - "/SKILL.md".len]);
        out.add(".\n\n");
        out.add(body);
        out.add("\n</skill>");
        if (args.len > 0) {
            out.add("\n\n");
            out.add(args);
        }
        desc.add(sk.desc);
        return .skill;
    }
    var raw = Buf.init(1 << 20);
    defer raw.free();
    if (!load(root, name, &raw)) return null;
    const s = split(raw.items());
    expand(s.body, args, out);
    desc.add(s.description);
    return if (builtIn(name, raw.items())) .builtin else .prompt;
}

/// `s` for an XML attribute: & < > " as entities.
fn xml(out: *Buf, s: []const u8) void {
    for (s) |c| switch (c) {
        '&' => out.add("&amp;"),
        '<' => out.add("&lt;"),
        '>' => out.add("&gt;"),
        '"' => out.add("&quot;"),
        else => out.byte(c),
    };
}

/// `text` with each CRLF made LF, in place.
fn lf(text: []u8) []u8 {
    var n: usize = 0;
    for (text, 0..) |c, i| {
        if (c == '\r' and i + 1 < text.len and text[i + 1] == '\n') continue;
        text[n] = c;
        n += 1;
    }
    return text[0..n];
}

/// Whether `text` is the built-in prompt `name` (no file replaced it).
pub fn builtIn(name: []const u8, text: []const u8) bool {
    for (builtin) |bi| if (std.mem.eql(u8, bi.name, name)) return std.mem.eql(u8, bi.body, text);
    return false;
}

/// The body without its front matter, and the description from it ("" when none).
pub fn split(text: []const u8) struct { body: []const u8, description: []const u8 } {
    if (!std.mem.startsWith(u8, text, "---\n")) return .{ .body = text, .description = "" };
    const end = std.mem.indexOf(u8, text[4..], "\n---") orelse return .{ .body = text, .description = "" };
    const fm = text[4 .. 4 + end];
    var rest = text[4 + end + 4 ..];
    if (std.mem.startsWith(u8, rest, "\n")) rest = rest[1..];
    var desc: []const u8 = "";
    var it = std.mem.splitScalar(u8, fm, '\n');
    while (it.next()) |l| if (std.mem.startsWith(u8, l, "description:")) {
        desc = std.mem.trim(u8, l[12..], " \"'");
    };
    return .{ .body = rest, .description = desc };
}

/// `body` with $ARGUMENTS and $1..$9 filled from `args`; with neither, the arguments are added
/// at the end. Trailing blank lines are dropped.
pub fn expand(body: []const u8, args: []const u8, out: *Buf) void {
    var words: [9][]const u8 = .{""} ** 9;
    var it = std.mem.tokenizeAny(u8, args, " \t\n");
    var nw: usize = 0;
    while (it.next()) |w| : (nw += 1) if (nw < 9) {
        words[nw] = w;
    };
    var used = false;
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] == '$') {
            if (std.mem.startsWith(u8, body[i..], "$ARGUMENTS")) {
                out.add(args);
                i += 10;
                used = true;
                continue;
            }
            if (i + 1 < body.len and body[i + 1] >= '1' and body[i + 1] <= '9') {
                out.add(words[body[i + 1] - '1']);
                i += 2;
                used = true;
                continue;
            }
        }
        out.byte(body[i]);
        i += 1;
    }
    while (out.len > 0 and (out.items()[out.len - 1] == '\n' or out.items()[out.len - 1] == ' ')) out.truncate(out.len - 1);
    if (!used and args.len > 0) {
        out.add("\n\n");
        out.add(args);
    }
}

/// Every prompt command, "/name\tdescription" per line, project first, no repeats, then the skills.
pub fn list(root: []const u8, out: *Buf) void {
    var b1: [4200]u8 = undefined;
    var b2: [4200]u8 = undefined;
    for (dirs(root, &b1, &b2)) |d| {
        if (d.len == 0) continue;
        const dfd = sys.open(d, .{ .DIRECTORY = true, .CLOEXEC = true }, 0) catch continue;
        defer sys.close(dfd);
        var b: [8192]u8 align(8) = undefined;
        while (true) {
            const linux = std.os.linux;
            const got = sys.check(linux.getdents64(dfd, &b, b.len)) catch break;
            if (got == 0) break;
            var off: usize = 0;
            while (off < got) {
                const e: *align(1) linux.dirent64 = @ptrCast(&b[off]);
                off += e.reclen;
                const nm = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&b[off - e.reclen + @offsetOf(linux.dirent64, "name")])), 0);
                if (!std.mem.endsWith(u8, nm, ".md") or nm.len < 4) continue;
                add(out, root, nm[0 .. nm.len - 3]);
            }
        }
    }
    for (builtin) |bi| add(out, root, bi.name);
    for (skills.all()) |sk| out.print("/skill:{s}\t{s}\n", .{ sk.name, skills.cut(sk.desc, 80) }); // made clean at load
}

fn add(out: *Buf, root: []const u8, name: []const u8) void {
    var lb: [80]u8 = undefined;
    const line = std.fmt.bufPrint(&lb, "\n/{s}\t", .{name}) catch return;
    if (std.mem.startsWith(u8, out.items(), line[1..]) or std.mem.indexOf(u8, out.items(), line) != null) return; // seen
    var t = Buf.init(1 << 20);
    defer t.free();
    if (!load(root, name, &t)) return;
    const d = split(t.items()).description;
    // A project's prompt is untrusted: its name and description reach /help, so control bytes show as ?.
    var cb: [80]u8 = undefined;
    var db: [80]u8 = undefined;
    out.print("/{s}\t{s}\n", .{ skills.clean(&cb, name), skills.clean(&db, skills.cut(d, 80)) });
}

test "expand fills arguments" {
    var b = Buf.init(4096);
    defer b.free();
    expand("fix $1 in $2, then $ARGUMENTS\n\n", "parse lib.zig", &b);
    try std.testing.expectEqualStrings("fix parse in lib.zig, then parse lib.zig", b.items());
    b.reset();
    expand("review this\n", "focus on errors", &b);
    try std.testing.expectEqualStrings("review this\n\nfocus on errors", b.items());
    b.reset();
    expand("cost $5\n$ARGUMENTS\n", "", &b);
    try std.testing.expectEqualStrings("cost", b.items()); // a missing word is empty; trailing space dropped
}

test "front matter gives the description" {
    const s = split("---\ndescription: \"say hi\"\nx: 1\n---\nhello $ARGUMENTS\n");
    try std.testing.expectEqualStrings("say hi", s.description);
    try std.testing.expectEqualStrings("hello $ARGUMENTS\n", s.body);
    try std.testing.expectEqualStrings("plain", split("plain").body);
}

test "xml attribute escaping" {
    var b = Buf.init(256);
    defer b.free();
    xml(&b, "/a\"b/<c>&d");
    try std.testing.expectEqualStrings("/a&quot;b/&lt;c&gt;&amp;d", b.items());
}

test "a skill's body: CRLF front matter dropped, `$` left alone" {
    var raw = "---\r\nname: x\r\n---\r\nawk '{print $1}' \"$2\" $ARGUMENTS\r\n".*;
    const body = std.mem.trim(u8, split(lf(&raw)).body, " \t\r\n");
    try std.testing.expectEqualStrings("awk '{print $1}' \"$2\" $ARGUMENTS", body);
}

// --- Per-model profiles (AWL_PROFILE) ---

pub const Profile = struct {
    match: []const u8,
    prompt: ?[]const u8 = null,
    suffix: []const u8 = "",
    tools: []const ToolDesc = &.{},
    effort: ?[]const u8 = null,
    no_think_effort: ?[]const u8 = null,
    efforts: []const []const u8 = &.{},
    prompt_sets_effort: bool = false,

    pub fn takes(p: *const Profile, effort: []const u8) bool {
        if (p.efforts.len == 0) return true;
        return for (p.efforts) |e| (if (std.mem.eql(u8, e, effort)) break true) else false;
    }
};
pub const ToolDesc = struct { name: []const u8, description: []const u8 };
pub const profiles = [_]Profile{.{
    .match = "muse-glimmer-1.5",
    .prompt = glimmer_prompt,
    .effort = "high",
    .no_think_effort = "low",
    .efforts = &.{ "low", "medium", "high", "xhigh" },
    .prompt_sets_effort = true,
}};

const glimmer_prompt =
    \\You are awl, a coding agent in a terminal.
    \\
    \\## Objective
    \\Do what the user asks in the working directory: change code, answer a question, or only look at something and report.
    \\
    \\## Priority rules
    \\1. Never report a partial result as a complete one. Say that something was checked only if you ran or read it.
    \\2. Do what was asked and no more. If the user only wants an explanation or a look, change no files. For transformations and optimizations, test a boundary case and compare the output that must be preserved directly with the original in the same command.
    \\3. When instructions conflict, the user's latest message wins. When two ways both meet the task, take the smaller change.
    \\
    \\## Tools
    \\Use native tool calls. Read a file or run a command when the answer or the next step depends on it. Do not invent results.
    \\
    \\## Output
    \\Return short plain text: the answer, or what changed and how it was checked.
    \\
    \\## Completion
    \\Before you call the task done, run what can be run within the user's limits to check it. Stop as soon as each requirement of the task has been checked once by running or reading something. Check again only what changed after its check. If a requirement is not met, go on with it, within any limit the user set. If one cannot be met or checked within those limits, stop and say exactly which one and why. If the evidence for an answer is missing, say that it is unknown.
    \\
;

pub fn setsEffort(text: []const u8) bool {
    return std.ascii.indexOfIgnoreCase(text, "reasoning strength:") != null or std.ascii.indexOfIgnoreCase(text, "reasoning effort:") != null;
}

fn names(model: []const u8, match: []const u8) bool {
    if (match.len == 0) return false;
    var at: usize = 0;
    while (at + match.len <= model.len) : (at += 1) {
        const rest = model[at + match.len ..];
        const longer = rest.len > 0 and std.ascii.isDigit(rest[0]) and std.ascii.isDigit(match[match.len - 1]);
        if (longer) continue;
        for (model[at..][0..match.len], match) |c, m| {
            if (std.ascii.toLower(c) != std.ascii.toLower(m) and !(m == '-' and (c == '_' or c == ':'))) break;
        } else return true;
    }
    return false;
}

/// The profile for `model` in `table`: the entry with the longest `match` found in the id.
pub fn pick(table: []const Profile, model: []const u8) ?*const Profile {
    var best: ?*const Profile = null;
    for (table) |*p| {
        if (!names(model, p.match)) continue;
        if (best == null or p.match.len > best.?.match.len) best = p;
    }
    return best;
}

/// In the tools JSON from `from` on (tools.schema's), replace tool `name`'s description with
/// `desc`. False when that tool is not there (a subagent has no agent tool).
pub fn overrideTool(j: *Buf, from: usize, name: []const u8, desc: []const u8) bool {
    var kb: [96]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "\"name\":\"{s}\",\"description\":\"", .{name}) catch return false;
    const it = j.items();
    const at = from + (std.mem.indexOf(u8, it[from..], key) orelse return false) + key.len;
    var end = at;
    while (end < it.len and it[end] != '"') end += if (it[end] == '\\') 2 else 1;
    if (end >= it.len) return false;
    var tail = Buf.init(it.len);
    defer tail.free();
    tail.add(it[end..]);
    j.len = at;
    @import("buf.zig").escape(j, desc);
    j.add(tail.items());
    return true;
}

test "profiles: the longest match wins, case ignored; none for another model" {
    const t = [_]Profile{
        .{ .match = "qwen", .suffix = "a" },
        .{ .match = "Qwen4-35B", .suffix = "b" },
        .{ .match = "", .suffix = "never" },
    };
    try std.testing.expectEqualStrings("b", pick(&t, "local/qwen4-35b-a3b").?.suffix);
    try std.testing.expectEqualStrings("a", pick(&t, "qwen3.8-27b").?.suffix);
    try std.testing.expect(pick(&t, "deepseek-v4.1-flash") == null);
    try std.testing.expect(pick(&profiles, "any-model") == null);
}

test "profiles: a match that ends in a digit is a whole number, also at a later place in the id" {
    const t = [_]Profile{.{ .match = "m-1.5", .suffix = "a" }};
    try std.testing.expect(pick(&t, "m-1.50") == null);
    try std.testing.expectEqualStrings("a", pick(&t, "m-1.50/m-1.5").?.suffix);
    try std.testing.expectEqualStrings("a", pick(&t, "M_1.5b").?.suffix);
}

test "profiles: Muse Glimmer 1.5 by the names servers give it, and no other model" {
    for ([_][]const u8{ "muse-glimmer-1.5", "Muse-Glimmer-1.5-30B", "meta/muse-glimmer-1.5", "Muse-Glimmer-1.5-30B-Q4_K_M.gguf", "/models/muse-glimmer-1.5-30b.safetensors", "muse-glimmer:1.5", "muse_glimmer_1.5", "Muse_Glimmer-1.5:30b" }) |id| {
        const p = pick(&profiles, id).?;
        try std.testing.expectEqualStrings("high", p.effort.?);
        try std.testing.expectEqualStrings("low", p.no_think_effort.?);
        for ([_][]const u8{ "low", "medium", "high", "xhigh" }) |e| try std.testing.expect(p.takes(e));
        for ([_][]const u8{ "minimal", "none", "max", "High", "" }) |e| try std.testing.expect(!p.takes(e));
    }
    for ([_][]const u8{ "muse-glimmer-1.0", "Muse-Glimmer-1.0-30B", "muse-glimmer", "Muse-Glimmer-30B-1.5bpw", "muse-glimmer-1.50", "muse-glimmer-1.55-30b", "muse-glimmer1.5", "muse-glimmer-1", "qwen3.8-27b" }) |id| try std.testing.expect(pick(&profiles, id) == null);
}

test "setsEffort: the words Glimmer's template looks for, in any case" {
    for ([_][]const u8{ "Reasoning strength: 32", "x\n- REASONING EFFORT: low", "reasoning effort:high" }) |s| try std.testing.expect(setsEffort(s));
    for ([_][]const u8{ "reasoning effort is high", "strength: 3", "" }) |s| try std.testing.expect(!setsEffort(s));
}

test "profiles: a tool's description is replaced and escaped; the rest is untouched" {
    var j = Buf.init(4096);
    defer j.free();
    j.add("x[{\"type\":\"function\",\"function\":{\"name\":\"read\",\"description\":\"Old \\\"one\\\".\",\"parameters\":{}}},{\"type\":\"function\",\"function\":{\"name\":\"bash\",\"description\":\"Run.\",\"parameters\":{}}}]");
    try std.testing.expect(overrideTool(&j, 1, "read", "New \"two\"\nlines."));
    try std.testing.expectEqualStrings("x[{\"type\":\"function\",\"function\":{\"name\":\"read\",\"description\":\"New \\\"two\\\"\\nlines.\",\"parameters\":{}}},{\"type\":\"function\",\"function\":{\"name\":\"bash\",\"description\":\"Run.\",\"parameters\":{}}}]", j.items());
    try std.testing.expect(!overrideTool(&j, 1, "agent", "x"));
}
