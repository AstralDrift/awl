#!/bin/bash
# Three bare repositories of one root commit each, from this working tree, that differ only in text.
# Usage: build_conditions.sh OUT
set -eu
OUT=$(realpath -m "$1")
SRC=$(git rev-parse --show-toplevel)
mkdir -p "$OUT"
for c in A B C; do
  t=$OUT/tree-$c
  rm -rf "$t" "$OUT/$c.git"
  mkdir -p "$t"
  (cd "$SRC" && git ls-files -co --exclude-standard -z | xargs -0 cp --parents -P -t "$t")
  cd "$t"
  rm -rf arena/ablation
  COND=$c python3 - <<'PY'
import os, re, shutil
c = os.environ["COND"]
def sub(f, old, new=""):
    t = open(f).read()
    assert old in t, (f, old)
    open(f, "w").write(t.replace(old, new, 1))
t = open("arena/LOG.md").read().splitlines(True)  # rows that describe the tasks or the removed text
kept = [l for l in t if "Which agent-facing text earns its context" not in l]
assert len(t) - len(kept) == 2, len(t) - len(kept)
open("arena/LOG.md", "w").writelines(kept)
if c == "A":
    shutil.copytree(".agents/skills", ".claude/skills")
else:
    shutil.rmtree(".agents")
    shutil.rmtree("arena/notes")
    sub("PLAN.md", " Open A/Bs: `arena/notes/2026-11-01-less-but-better.md`.")
if c == "C":
    os.remove("PLAN.md")
    os.remove("docs/development.md")
    sub("README.md", ", [develop awl](docs/development.md)")
    sub("README.md", ", [plan](PLAN.md)")
    open("AGENTS.md", "w").write("# AGENTS.md — awl\n\n- Commit or push only when the user asks.\n")
PY
  git init -q -b main .
  git config user.name AstralDrift
  git config user.email "$(sed -n "s/^OWN='AstralDrift <\(.*\)>'$/\1/p" tests/attribution.sh)"
  git add -A -f .
  GIT_AUTHOR_DATE='2026-12-25T00:00:00Z' GIT_COMMITTER_DATE='2026-12-25T00:00:00Z' git -c core.hooksPath=/dev/null commit -q -m awl
  git clone -q --bare . "$OUT/$c.git"
  echo "$c $(git rev-parse HEAD) $(git ls-files | wc -l) files, AGENTS.md $(wc -c <AGENTS.md) B"
done
diff -rq "$OUT/tree-A" "$OUT/tree-B" -x .git || true
diff -rq "$OUT/tree-B" "$OUT/tree-C" -x .git || true
