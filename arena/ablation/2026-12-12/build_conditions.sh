#!/bin/bash
# Three trees that differ only in agent-facing text, each a bare repository holding one root
# commit (so the text one condition lacks is not readable from its history).
# Usage: build_conditions.sh OUT [REV]   (run from the awl checkout)
# REV defaults to the pre-registration commit: later commits on this branch (the arena/LOG.md row,
# which describes the tasks and quotes the removed AGENTS.md lines, and a lint rule fitted to task 1)
# must not be in any tree under test. The three root commits it prints must be the ones PREREG.md names.
#   A  the tree with AGENTS.md as it was on main (AGENTS.full.md), and skills/ also at .claude/skills/ so the harness under test indexes it
#   B  A without skills/, .claude/skills/ and arena/notes/, and without the two sentences naming them
#   C  B without PLAN.md and the README line linking it; AGENTS.md as this branch leaves it (one rule)
set -eu
OUT=$(realpath "$1")
SRC=$(git rev-parse --show-toplevel)
REV=$(git -C "$SRC" rev-parse "${2:-13f58c98d6b58e0414940d78ba87fad1cb2e6e3c}^{commit}")
OWN_NAME=AstralDrift
OWN_MAIL=$(sed -n "s/^OWN='AstralDrift <\(.*\)>'$/\1/p" "$SRC/tests/attribution.sh")
mkdir -p "$OUT"
for c in A B C; do
  t=$OUT/tree-$c
  rm -rf "$t" "$OUT/$c.git"
  mkdir -p "$t"
  git -C "$SRC" archive "$REV" | tar -x -C "$t"
  cd "$t"
  [ $c = C ] || cp arena/ablation/2026-12-12/AGENTS.full.md AGENTS.md # as it was before this branch pruned it
  rm -rf arena/ablation # the pre-registration, the tasks and the hidden probes
  if [ $c = A ]; then
    mkdir -p .claude && cp -r skills .claude/skills
  else
    rm -rf skills arena/notes
    python3 - <<'PY'
import re
t = open("README.md").read()
t2 = re.sub(r" This repo's `skills/` holds three single-agent playbooks \(bug fix, feature, refactor\)\n  and a few principles adapted from pstack \(MIT\)\.", "", t)
assert t2 != t
open("README.md", "w").write(t2)
t = open("PLAN.md").read()
t2 = t.replace(" Open A/Bs: `arena/notes/2026-11-01-less-but-better.md`.", "")
assert t2 != t
open("PLAN.md", "w").write(t2)
PY
  fi
  if [ $c = C ]; then
    rm PLAN.md
    python3 - <<'PY'
t = open("README.md").read()
t2 = t.replace("Open work: [PLAN.md](PLAN.md).", "")
assert t2 != t
open("README.md", "w").write(t2)
PY
  fi
  git init -q -b main .
  git config user.name "$OWN_NAME" && git config user.email "$OWN_MAIL"
  git add -A -f .
  GIT_AUTHOR_DATE='2026-12-12T12:00:00Z' GIT_COMMITTER_DATE='2026-12-12T12:00:00Z' git commit -q -m "awl"
  git clone -q --bare . "$OUT/$c.git"
  echo "$c $(git rev-parse HEAD) $(git ls-files | wc -l) files"
done
cd "$OUT"
# What differs, for the record: only text.
for p in "A B" "B C"; do
  # shellcheck disable=SC2086
  set -- $p
  echo "== $1 -> $2"
  git --git-dir="$OUT/$1.git" fetch -q "$OUT/$2.git" main
  git --git-dir="$OUT/$1.git" diff --stat main FETCH_HEAD | sed 's/ *|/ |/' | tail -n 40
done
