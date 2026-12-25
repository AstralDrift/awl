#!/bin/bash
# One replicate: a fresh clone of one condition, one headless run of the agent under test.
# Usage: run_one.sh ROOT COND TASK REP   (ROOT: build_conditions.sh's OUT). Needs root, for the mount namespace.
# Root is kept (the suites need it) without its override of file permissions, which fails a unit test.
# The agent sees /srv/w/awl (its clone), its own copy of the origin and an empty HOME; ROOT, /home/user and the
# caller's scratch folders are empty mounts, so nothing it can open names its condition.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$1 COND=$2 TASK=$3 REP=$4
id=$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')
R=$ROOT/runs/$id
mkdir -p "$R/w/home" /srv/w
cp -r "$ROOT/$COND.git" "$R/w/origin.git"
printf 'cond=%s\ntask=%s\nrep=%s\nbase=%s\nstart=%s\n' "$COND" "$TASK" "$REP" "$(git --git-dir="$R/w/origin.git" rev-parse main)" "$(date +%s)" >"$R/meta"
cp "$HERE/../2026-12-12/task$TASK.txt" "$R/task.txt"
drop=() # this session's own settings and other services' credentials; the login and the proxy stay
for v in $(compgen -e | grep -E '^(CLAUDE|CCR_|AI_AGENT|GH_TOKEN|GITHUB_TOKEN|AWS_|CLOUDSDK_)' | grep -vE 'OAUTH|PROVIDER_MANAGED|INGRESS|PROXY'); do drop+=(-u "$v"); done
export R
unshare -m bash -c '
  mount --make-rprivate /
  mount --bind "$R/w" /srv/w
  exec 3<"$R/task.txt" 4>"$R/transcript.jsonl" 5>"$R/stderr.txt"
  for d in /home/user /var/tmp /tmp; do mount -t tmpfs -o mode=1777 tmpfs $d; done
  git clone -q /srv/w/origin.git /srv/w/awl && cd /srv/w/awl || exit 2
  git config user.name AstralDrift
  git config user.email "$(sed -n "s/^OWN=.AstralDrift <\(.*\)>.$/\1/p" tests/attribution.sh)"
  exec setpriv --bounding-set -dac_override,-dac_read_search --inh-caps -dac_override,-dac_read_search env -u R "$@" BASH_MAX_TIMEOUT_MS=1800000 HOME=/srv/w/home CLAUDE_CONFIG_DIR=/srv/w/home/.claude PATH="/opt/awltools/bin:$PATH" \
    timeout -k 30 "${RUN_TIMEOUT:-5400}" claude -p "$(cat <&3)" --model claude-opus-5-5 \
    --append-system-prompt "Contents of AGENTS.md (project instructions, checked into the codebase):

$(cat AGENTS.md)" --output-format stream-json --verbose --strict-mcp-config --max-turns 200 \
    --allowedTools Bash Edit Write Read Glob Grep Skill TodoWrite --disallowedTools WebFetch WebSearch Agent \
    </dev/null >&4 2>&5' _ "${drop[@]}"
printf 'rc=%s\nend=%s\n' "$?" "$(date +%s)" >>"$R/meta"
# Not a replicate: no tool call, or an end that is neither the agent's own nor the turn or time limit.
if ! grep -q '"type":"tool_use"' "$R/transcript.jsonl" || { ! grep -qE '"subtype":"(success|error_max_turns)"' "$R/transcript.jsonl" && ! grep -qE '^rc=(124|137)' "$R/meta"; } ||
  tail -n 1 "$R/transcript.jsonl" | grep -qE '"is_error":true.*(limit|login|API Error)'; then
  echo infra=yes >>"$R/meta"
fi
echo "$id $COND task$TASK rep$REP $(tail -n 3 "$R/meta" | tr '\n' ' ')"
