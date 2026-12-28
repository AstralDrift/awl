#!/usr/bin/env python3
"""What the instruction and maintainer text says about the tree is still true, and AGENTS.md stays small.

Run from the repository root (tests/lint.sh does). tests/textlint_test.sh feeds it each thing it
must reject. Six rules, each one a failure agents and people met as stale prose:

  budget   AGENTS.md is at most CAP bytes. Every byte of it is in every agent's context on every
           turn; an ablation (arena/LOG.md 2026-12-09) found no gain from more.
           A rule a check can hold goes in tests/lint.sh, not here.
  paths    a repository path in backticks (alone or as a word of a command), or a relative
           markdown link, leads to a file, and a link's #part to a heading there.
  settings an AWL_* name is one src/ holds as a string (a setting that was renamed or removed).
  steps    `zig build X` names a step build.zig defines.
  summary  docs/embedding.md's "Run summary" names every key src/summary.zig writes, and no other
           field: the table is the contract embedders read, and a field added in one place only
           is a silent break.
  skills   a skill of this repository has a description, no longer than src/skills.zig's max_desc
           (awl drops a skill without one and cuts a longer one, both without a word), and a
           `name:`, if it has one, that is its folder's.

A rule that finds nothing to check against (no setting in src/, no step in build.zig, no key in
src/summary.zig, or one of those files gone) fails: after a refactor it would otherwise pass
without checking anything.
"""
import glob
import os
import re
import sys

CAP = 400
# Text that tells an agent or a maintainer what to do. History (CHANGELOG.md, arena/LOG.md,
# arena/notes/) names things that are gone on purpose and is not checked.
FILES = ["AGENTS.md", "README.md", "SECURITY.md", "arena/README.md", "arena/adapters/README.md"] + sorted(glob.glob("docs/*.md") + glob.glob(".agents/skills/*/SKILL.md"))
ROOTS = ("src/", "tests/", "scripts/", "arena/", "docs/", ".github/")
OUTPUT = ("arena/results", "arena/recordings")  # written by runs, named in .gitignore
# Named in a design that is not built: the file says so itself.
PROPOSED = {"AWL_EXEC"}  # docs/nested-sandbox.md, option C
RETIRED = {("docs/settings.md", "AWL_CTX_MODE")}  # the one place that says what became of a removed setting
BUILTIN = {"install", "uninstall"}  # steps every build.zig has
ELSEWHERE = {"docs/awl.md"}  # a file of another project (Hearth), named in docs/nested-sandbox.md

bad = []
if os.path.exists("AGENTS.md"):
    n = os.path.getsize("AGENTS.md")
    if n > CAP:
        bad.append("AGENTS.md is %d B, over the %d B cap: move the rule into tests/lint.sh or a test" % (n, CAP))


def read(f):
    return open(f, encoding="utf-8").read() if os.path.exists(f) else ""


# Any helper may read a setting (getenv, main.zig's num): what counts is the name as a string.
settings = set(re.findall(r'"(AWL_[A-Z0-9_]+)"', "".join(read(f) for f in glob.glob("src/*.zig"))))
steps = set(re.findall(r'\.step\("([a-z0-9_-]+)"', read("build.zig")))
if not settings:
    bad.append('no AWL_* setting found in src/ (this check looks for "AWL_NAME" strings in src/*.zig)')
if not steps:
    bad.append('no build step found in build.zig (this check looks for .step("name", ...))')
settings |= PROPOSED
steps |= BUILTIN



def anchors(f):
    """The ids GitHub gives a file's headings."""
    seen, out = {}, {"top"}
    for h in re.findall(r"(?m)^#{1,6} +(.+?)\s*$", re.sub(r"(?ms)^```.*?^```", "", read(f))):
        s = re.sub(r"[^\w\- ]", "", re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", h).lower()).replace(" ", "-")
        out.add("%s-%d" % (s, seen[s]) if s in seen else s)
        seen[s] = seen.get(s, 0) + 1
    return out


for f in FILES:
    if not os.path.exists(f):
        continue
    t = open(f, encoding="utf-8").read()
    here = os.path.dirname(f)
    words = set(w.lstrip("(") for span in re.findall(r"`([^`\n]+)`", t) for w in span.split())
    for p in sorted(words):
        if p.startswith(ROOTS) and not p.startswith(OUTPUT) and not re.search(r"[<>*?\[$…{]|NAME", p):
            # src/x.zig:12, :12:5, :3-9, #L12, and the punctuation of the sentence around it
            q = re.sub(r"(:\d+(-\d+)?(:\d+)?|#.*)$", "", p.rstrip("/.,:;)"))
            if not os.path.exists(q) and q not in ELSEWHERE:
                bad.append("%s names `%s`, which does not exist" % (f, q))
    for p in sorted(set(re.findall(r"\]\(([^)#\s]+)", t))):
        if "://" not in p and not p.startswith("mailto:") and not os.path.exists(os.path.normpath(os.path.join(here, p))):
            bad.append("%s links to %s, which does not exist" % (f, p))
    for p, part in sorted(set(re.findall(r"\]\(([^)#\s:]*)#([^)\s]+)\)", t))):
        to = os.path.normpath(os.path.join(here, p)) if p else f
        if to.endswith(".md") and os.path.exists(to) and part not in anchors(to):
            bad.append("%s links to %s#%s, and no heading there has that id" % (f, to, part))
    for v in sorted(set(re.findall(r"\bAWL_[A-Z0-9_]+\*?", t)) - settings):
        if v.endswith("*") and any(s.startswith(v[:-1]) for s in settings):  # `AWL_SANDBOX_*`: a family
            continue
        if (f, v) in RETIRED:
            continue
        bad.append("%s names %s, which src/ does not read" % (f, v.rstrip("*")))
    for s in sorted(set(re.findall(r"zig build ([a-z0-9_][a-z0-9_-]*)", t)) - steps):
        bad.append("%s names `zig build %s`, which build.zig does not define" % (f, s))

doc, code = "docs/embedding.md", "src/summary.zig"
for f in (doc, code):
    if not os.path.exists(f):
        bad.append("%s is missing (the Run summary of %s is checked against the keys %s writes)" % (f, doc, code))
if os.path.exists(doc) and os.path.exists(code):
    m = re.search(r"(?ms)^## Run summary\n(.*?)(?=^## |\Z)", read(doc))
    sec = m.group(1) if m else ""
    keys = set(re.findall(r'\\"([a-z0-9_]+)\\":', read(code)))
    if not keys:
        bad.append('no summary key found in %s (this check looks for \\"key\\": in its strings)' % code)
    if not sec:
        bad.append('%s has no "## Run summary" section (the fields of %s are checked against it)' % (doc, code))
    for k in sorted(keys):
        if sec and not re.search(r"`%s\b" % k, sec):  # `exit`, or `timed_out: true`
            bad.append("%s writes \"%s\", which %s's Run summary does not name" % (code, k, doc))
    for k in sorted(set(re.findall(r"(?m)^\| `([a-z0-9_]+)` \|", sec)) - keys):
        bad.append("%s's Run summary lists `%s`, which %s does not write" % (doc, k, code))

skills = sorted(glob.glob(".agents/skills/*/SKILL.md"))
cap = re.search(r"\bmax_desc = (\d+);", read("src/skills.zig"))
if skills and not cap:
    bad.append("no max_desc found in src/skills.zig (the skills' descriptions are held to it)")
for f in skills:
    m = re.match(r"---\n(.*?)^---$", read(f), re.S | re.M)
    head = m.group(1) if m else ""
    name = re.search(r"^name:[ \t]*(.*)$", head, re.M)
    desc = re.search(r"^description:[ \t]*(.*(?:\n[ \t]+.*)*)", head, re.M)
    text = " ".join(re.sub(r"^[>|][-+]?(?=\s|$)", "", desc.group(1)).split()).strip("\"'") if desc else ""
    folder = os.path.basename(os.path.dirname(f))
    if name and name.group(1).strip().strip("\"'") != folder:
        bad.append("%s is named `%s`, not after its folder" % (f, name.group(1).strip()))
    if not text:
        bad.append("%s has no description: awl drops it" % f)
    elif cap and len(text.encode()) > int(cap.group(1)):
        bad.append("%s has a description of %d B: awl cuts it at %s" % (f, len(text.encode()), cap.group(1)))

for b in bad:
    print("textlint: " + b)
sys.exit(1 if bad else 0)
