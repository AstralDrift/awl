#!/bin/bash
# One replicate: a fresh clone of one condition, one headless run of the agent under test.
# Usage: run_one.sh ROOT COND TASK REP    (ROOT holds A.git B.git C.git from build_conditions.sh)
# Leaves ROOT/runs/<id>/{awl/ (the clone), home/, transcript.jsonl, stderr.txt, meta} where <id>
# is random, so no path the agent sees names its condition.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/env.sh"
ROOT=$1 COND=$2 TASK=$3 REP=$4
id=$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')
R=$ROOT/runs/$id
mkdir -p "$R/home"
git clone -q "$ROOT/$COND.git" "$R/awl" || exit 2
git -C "$R/awl" config user.name AstralDrift
git -C "$R/awl" config user.email "$(sed -n "s/^OWN='AstralDrift <\(.*\)>'$/\1/p" "$R/awl/tests/attribution.sh")"
base=$(git -C "$R/awl" rev-parse HEAD)
printf 'cond=%s\ntask=%s\nrep=%s\nbase=%s\nstart=%s\n' "$COND" "$TASK" "$REP" "$base" "$(date +%s)" >"$R/meta"
cd "$R/awl" || exit 2
clean_env "$R/home" CLAUDE_CONFIG_DIR="$R/home/.claude" CLAUDE_CODE_OAUTH_TOKEN="$(token)" -- \
  timeout -k 30 "${RUN_TIMEOUT:-2700}" "$CLAUDE" -p "$(cat "$HERE/task$TASK.txt")" \
  --model "$AGENT_MODEL" --output-format stream-json --verbose --dangerously-skip-permissions \
  --max-turns "${RUN_TURNS:-200}" --disallowedTools WebFetch WebSearch \
  </dev/null >"$R/transcript.jsonl" 2>"$R/stderr.txt"
printf 'rc=%s\nend=%s\n' "$?" "$(date +%s)" >>"$R/meta"
echo "$id $COND task$TASK rep$REP done"
