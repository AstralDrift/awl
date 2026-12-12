#!/usr/bin/env python3
"""What the instruction and maintainer text says about the tree is still true, and AGENTS.md stays small.

Run from the repository root (tests/lint.sh does). tests/textlint_test.sh feeds it each thing it
must reject. Five rules, each one a failure agents and people met as stale prose:

  budget   AGENTS.md is at most CAP bytes. Every byte of it is in every agent's context on every
           turn; an ablation (arena/LOG.md 2026-12-09) found no gain from more.
           A rule a check can hold goes in tests/lint.sh, not here.
  paths    a repository path in backticks, or a relative markdown link, leads to a file.
  settings an AWL_* name is one src/ reads (a setting that was renamed or removed).
  steps    `zig build X` names a step build.zig defines.
  summary  docs/embedding.md's "Run summary" names every key src/summary.zig writes, and no other
           field: the table is the contract embedders read, and a field added in one place only
           is a silent break.
"""
import glob
import os
import re
import sys

CAP = 400
# Text that tells an agent or a maintainer what to do. History (CHANGELOG.md, arena/LOG.md,
# arena/notes/) names things that are gone on purpose and is not checked.
FILES = ["AGENTS.md", "PLAN.md", "README.md", "arena/adapters/README.md"] + sorted(glob.glob("docs/*.md"))
ROOTS = ("src/", "tests/", "scripts/", "arena/", "skills/", ".github/")
OUTPUT = ("arena/results", "arena/recordings")  # written by runs, named in .gitignore
# Named in a design that is not built: the file says so itself.
PROPOSED = {"AWL_EXEC"}  # docs/nested-sandbox.md, option C

bad = []
if os.path.exists("AGENTS.md"):
    n = os.path.getsize("AGENTS.md")
    if n > CAP:
        bad.append("AGENTS.md is %d B, over the %d B cap: move the rule into tests/lint.sh or a test" % (n, CAP))

src = "".join(open(f, encoding="utf-8").read() for f in glob.glob("src/*.zig"))
settings = set(re.findall(r'(?:getenv|num)\("(AWL_[A-Z_]+)"', src)) | PROPOSED
steps = set(re.findall(r'b\.step\("([a-z0-9_-]+)"', open("build.zig", encoding="utf-8").read()))

for f in FILES:
    if not os.path.exists(f):
        continue
    t = open(f, encoding="utf-8").read()
    here = os.path.dirname(f)
    for p in sorted(set(re.findall(r"`([^`\s]+)`", t))):
        if p.startswith(ROOTS) and not p.startswith(OUTPUT) and not re.search(r"[<>*$…{]|NAME", p):
            q = re.sub(r":\d+(-\d+)?$", "", p.rstrip("/.,:;"))
            if not os.path.exists(q):
                bad.append("%s names `%s`, which does not exist" % (f, p))
    for p in sorted(set(re.findall(r"\]\(([^)#\s]+)", t))):
        if "://" not in p and not p.startswith("mailto:") and not os.path.exists(os.path.normpath(os.path.join(here, p))):
            bad.append("%s links to %s, which does not exist" % (f, p))
    for v in sorted(set(re.findall(r"\bAWL_[A-Z_]+\b", t)) - settings):
        bad.append("%s names %s, which src/ does not read" % (f, v))
    for s in sorted(set(re.findall(r"zig build ([a-z0-9_]+)", t)) - steps):
        bad.append("%s names `zig build %s`, which build.zig does not define" % (f, s))

doc, code = "docs/embedding.md", "src/summary.zig"
if os.path.exists(doc) and os.path.exists(code):
    m = re.search(r"(?ms)^## Run summary\n(.*?)(?=^## |\Z)", open(doc, encoding="utf-8").read())
    sec = m.group(1) if m else ""
    keys = set(re.findall(r'\\"([a-z_]+)\\":', open(code, encoding="utf-8").read()))
    if not sec:
        bad.append('%s has no "## Run summary" section (the fields of %s are checked against it)' % (doc, code))
    for k in sorted(keys):
        if sec and not re.search(r"`%s\b" % k, sec):  # `exit`, or `timed_out: true`
            bad.append("%s writes \"%s\", which %s's Run summary does not name" % (code, k, doc))
    for k in sorted(set(re.findall(r"(?m)^\| `([a-z_]+)` \|", sec)) - keys):
        bad.append("%s's Run summary lists `%s`, which %s does not write" % (doc, k, code))

for b in bad:
    print("textlint: " + b)
sys.exit(1 if bad else 0)
