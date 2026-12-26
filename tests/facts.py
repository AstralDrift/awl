#!/usr/bin/env python3
"""Numbers, names and lists the docs repeat from the code are the code's.

Usage: tests/facts.py         (tests/lint.sh runs it, from the repository root)
       tests/facts.py --test  alters each fact, in the doc and in the code, and must see it fail

A fact whose pattern no longer matches, on either side, fails: it would otherwise check nothing.
"""
import re
import sys

SETTINGS, USING, PASTE, EMBED = "docs/settings.md", "docs/using.md", "docs/paste.md", "docs/embedding.md"
MAIN, AGENT, TOOLS, DOCKER, MCP = "src/main.zig", "src/agent.zig", "src/tools.zig", "src/docker.zig", "src/mcp.zig"


def row(name):
    return r"(?m)^\| `%s` \| `?([^`|]+?)`? \|" % name


def num(name):
    return r'num\("%s", \w+, (\d+)\)' % name


def field(name):
    return r'(?m)^    %s: [^=\n]+ = "?([^",\n]+)"?,' % name


STEPS = r"default_max_steps = (\d+);"
# (doc, pattern, code, pattern, divisor): one group each, the same value
VALUES = [
    (SETTINGS, row("AWL_MAX_STEPS"), AGENT, STEPS, 1),
    ("docs/benchmarks.md", r"AWL_MAX_STEPS`?, (\d+) model calls", AGENT, STEPS, 1),
    (EMBED, r"`AWL_MAX_STEPS` \| [^|\n]*?\(default (\d+)", AGENT, STEPS, 1),
] + [
    (SETTINGS, row(n), MAIN, num(n), 1)
    for n in ("AWL_RETRIES", "AWL_TIMEOUT", "AWL_RESET_AT", "AWL_DEADLINE_WRAP", "AWL_MCP_TIMEOUT", "AWL_ADVISOR_MAX", "AWL_MAX_TOKENS")
] + [
    (d, p % n, DOCKER, field(f), 1)
    for d, p in ((SETTINGS, r"(?m)^\| `AWL_SANDBOX_%s` \| `?([^`|]+?)`? \|"), ("docs/safety.md", r"(?m)^\| `AWL_SANDBOX_%s` \| `?([^`|]+?)`? \|"))
    for n, f in (("IMAGE", "image"), ("MEMORY", "memory_mb"), ("PIDS", "pids"), ("FILE_SIZE", "file_mb"))
] + [
    ("docs/ubuntu.md", r"The default image, `([^`]+)`", DOCKER, field("image"), 1),
    (SETTINGS, r"Up to (\d+) servers", MCP, r"max_servers = ([\d *]+);", 1),
    (SETTINGS, r"add at most\s+(\d+) KB to every request", MCP, r"schema_cap = ([\d *]+);", 1024),
    (SETTINGS, r"description \(up to (\d+) KB\)", MCP, r"desc_cap = ([\d *]+);", 1024),
    (SETTINGS, r"\((\d+) KB at most, the rest counted\)", MCP, r"result_cap = ([\d *]+);", 1024),
    (USING, r"awl loads (\d+) skills", "src/skills.zig", r"capacity = (\d+);", 1),
    (USING, r"Each file is up to (\d+) KB", AGENT, r"prompt_max = (\d+);", 1024),
    (PASTE, r"\| (\d+) lines and", "src/marked.zig", r"max_lines = (\d+);", 1),
    (PASTE, r"lines and ([\d,]+) characters", "src/marked.zig", r"max_characters = (\d+);", 1),
    (PASTE, r"pastes included \| (\d+) MB", "src/tui.zig", r"input_cap = (\d+) << 20;", 1),
    (PASTE, r"or within (\d+) ms\)", "src/tui.zig", r"burst_ms = (\d+);", 1),
    (PASTE, r"more than (\d+) ms before", "src/terminal.zig", r"esc_ms = (\d+);", 1),
    ("docs/agy.md", r"over (\d+) KB is refused", "src/agy.zig", r"max_prompt = ([\d *]+);", 1024),
    ("docs/agy.md", r"runs up to (\d+) minutes", TOOLS, r"sub_ms = ([\d *]+);", 60000),
    ("docs/benchmarks.md", r"`TB_N` concurrent trials \(default (\d+)\)", "arena/tb.sh", r"\$\{TB_N:-(\d+)\}", 1),
    ("docs/comparison.md", r"Defaults are ([\d.]+\d) and", "arena/tb.sh", r"\$\{TB_PI_VERSION:-([\d.]+)\}", 1),
    ("docs/comparison.md", r"Defaults are [\d.]+ and ([\d.]+\d)", "arena/tb.sh", r"\$\{TB_OC_VERSION:-([\d.]+)\}", 1),
    (USING, r"holds it to a (\d+) ms start", "tests/check.sh", r"\$ms <= (\d+)", 1),
    (USING, r"ms start and (\d+) MB of memory", "tests/check.sh", r'"\$peak" -le (\d+)', 1024),
]


def within(text, start, end):
    m = re.search(r"(?ms)(?:%s)(.*?)(?:%s)" % (start, end), text)
    return m.group(1) if m else ""


def found(pattern, part=(r"\A", r"\Z")):
    return lambda t: set(re.findall(pattern, within(t, *part)))


def enum_row(setting, code, name):
    return (SETTINGS, found(r"`([a-z]+)`", (r"^\| `%s` \| [^|]+\|" % setting, "$")),
            code, found(r"\w+", (r"^pub const %s = enum \{" % name, r"\}")), False)


# (doc, its names, code, its names, exact): every name of the code is in the doc; exact: and no other
SETS = [
    (USING, found(r"(?<=`)/[a-z]+", ("^## Commands\n", "^## ")),
     "src/tui.zig", found(r'"(/[a-z]+)', (r"^const commands = \[_\]Cmd\{", r"^\};")), True),
    (USING, found(r"\w+", (r"^The model gets", r"There is no search tool")),
     TOOLS, found(r'"function":\{"name":"([a-z_]+)"'), False),
    ("docs/ubuntu.md", found(r"[\w/.*-]*\w", (r"^If it prints nothing, .*?\n\n    ", r"^\n?It is loaded again")),
     "src/setup.zig", found(r"[\w/.*-]*\w", (r"^const ubuntu_steps =\n +\\\\", "^;")), False),
    enum_row("AWL_VIEW", "src/ui.zig", "View"),
    enum_row("AWL_THINK_VIEW", "src/ui.zig", "ThinkView"),
    enum_row("AWL_WELCOME", "src/vector.zig", "Mode"),
    enum_row("AWL_MODE", TOOLS, "Mode"),
]


def value(text, pattern, divisor=1):
    m = re.search(pattern, text)
    if not m:
        return None
    v = m.group(1).replace(",", "").strip()
    if re.fullmatch(r"\d+( \* \d+)*", v):
        n = 1
        for x in v.split(" * "):
            n *= int(x)
        return str(n // divisor) if n % divisor == 0 else "%d/%d" % (n, divisor)
    return v


def check_value(f, read):
    doc, dp, code, cp, div = f
    d, c = value(read(doc), dp), value(read(code), cp, div)
    if d is None or c is None:
        return "%s: nothing matches %s" % ((doc, dp) if d is None else (code, cp))
    return None if d == c else "%s says %s, %s has %s (%s)" % (doc, d, code, c, cp)


def check_set(f, read):
    doc, dn, code, cn, exact = f
    d, c = dn(read(doc)), cn(read(code))
    if not d or not c:
        return "%s: no names found to compare with %s" % ((doc, code) if not d else (code, doc))
    if c - d:
        return "%s does not name %s, which %s has" % (doc, ", ".join(sorted(c - d)), code)
    return "%s names %s, which %s does not have" % (doc, ", ".join(sorted(d - c)), code) if exact and d - c else None


def disk(f):
    try:
        return open(f, encoding="utf-8").read()
    except OSError:
        return ""


def altered(f, change):
    return lambda g: change(disk(g)) if g == f else disk(g)


def self_test():
    bad = []
    for f in VALUES:
        for name, p in ((f[0], f[1]), (f[2], f[3])):
            def change(t, p=p):
                m = re.search(p, t)
                return t[: m.start(1)] + "7" + t[m.start(1):] if m else t
            if not check_value(f, altered(name, change)) or not check_value(f, altered(name, lambda t: "")):
                bad.append("altering %s in %s is not noticed" % (p, name))
    for f in SETS:
        for name in sorted(f[3](disk(f[2]))):
            if not check_set(f, altered(f[0], lambda t, n=name: re.sub(r"(?<![\w/])%s\b" % re.escape(n), "gone", t))):
                bad.append("%s without %s is not noticed" % (f[0], name))
        if not check_set(f, altered(f[2], lambda t: "")):
            bad.append("%s empty is not noticed" % f[2])
    return bad


bad = [b for b in [check_value(f, disk) for f in VALUES] + [check_set(f, disk) for f in SETS] if b]
if "--test" in sys.argv:
    bad += self_test()
for b in bad:
    print("facts: " + b)
if not bad:
    print("%d values and %d lists" % (len(VALUES), len(SETS)))
sys.exit(1 if bad else 0)
