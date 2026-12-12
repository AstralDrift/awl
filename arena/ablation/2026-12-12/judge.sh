#!/bin/bash
# The blinded judge: a different model from the agent under test, a fresh context per run, no
# tools, and only the task text and the diff restricted to files every condition has.
# Usage: judge.sh ROOT PASS   -> ROOT/runs/<id>/judge<PASS>.json for every probed run
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/env.sh"
ROOT=$1 PASS=$2
valid() { # a reply that holds ten yes/no items; anything else (a usage-limit message exits 0 too) is asked again
  python3 -c 'import json, re, sys
items = json.loads(re.search(r"\{.*\}", json.load(open(sys.argv[1]))["result"], re.S).group(0))["items"]
assert len(items) == 10 and all(type(i["pass"]) is bool for i in items)' "$1" 2>/dev/null
}
J=$ROOT/judge
mkdir -p "$J/cwd"
for R in $(find "$ROOT/runs" -mindepth 1 -maxdepth 1 -type d | shuf); do
  [ -s "$R/work.diff" ] || { echo "$(basename "$R") has no diff"; continue; }
  valid "$R/judge$PASS.json" && continue
  grep -qs '^infra=yes' "$R/meta" && continue
  # shellcheck disable=SC1091
  task=$(. "$R/meta" && echo "$task")
  # Only paths every condition has: an edit to a file one condition lacks would name the condition.
  python3 - "$R/work.diff" >"$R/blind.diff" <<'PY'
import re, sys
keep = []
for part in re.split(r"(?m)^(?=diff --git )", open(sys.argv[1], encoding="utf-8", errors="replace").read()):
    m = re.match(r"diff --git a/(\S+) b/(\S+)", part)
    if not m:
        continue
    if re.match(r"(AGENTS\.md|PLAN\.md|skills/|\.claude/|arena/notes/)", m.group(2)):
        continue
    keep.append(re.sub(r"(?m)^index [0-9a-f]+\.\.[0-9a-f]+.*\n", "", part))  # no object ids
sys.stdout.write("".join(keep)[:400000])
PY
  h=$J/home-$(basename "$R")-$PASS
  mkdir -p "$h"
  {
    cat "$HERE/rubric.txt"
    printf '\n=== THE TASK ===\n'
    cat "$HERE/task$task.txt"
    printf '\n=== THE DIFF ===\n'
    cat "$R/blind.diff"
  } >"$R/judge$PASS.prompt"
  (cd "$J/cwd" && clean_env "$h" CLAUDE_CONFIG_DIR="$h/.claude" CLAUDE_CODE_OAUTH_TOKEN="$(token)" -- \
    timeout 600 "$CLAUDE" -p --model "$JUDGE_MODEL" --tools "" --output-format json --max-turns 2 \
    <"$R/judge$PASS.prompt" >"$R/judge$PASS.json" 2>"$R/judge$PASS.err")
  if valid "$R/judge$PASS.json"; then echo "$(basename "$R") judged (pass $PASS)"; else
    mv "$R/judge$PASS.json" "$R/judge$PASS.bad" 2>/dev/null
    echo "$(basename "$R") pass $PASS: NO VALID REPLY (run judge.sh again; twice means stop): $(head -c 200 "$R/judge$PASS.bad" 2>/dev/null)"
  fi
done
