#!/bin/bash
# Overnight comparison: each harness on the same Terminal-Bench tasks, on each Local AI recipe, in rounds.
#
#   arena/overnight.sh --check     preflight only: prints the plan, starts nothing
#   arena/overnight.sh             run it (detaches nothing itself: start it with setsid nohup, see below)
#
# One round = every harness on every model once, one attempt per task (sweep.sh tb, TB_K=1). Rounds interleave
# the arms, so a night cut short still leaves about the same number of attempts per arm. Settings are the same for
# every arm: one awl build, reasoning TB_REASONING (default xhigh; the proxy sets it on every request), window 131072.
#   ROUNDS (default 3)   MODELS (recipe ids)   TASKS (task names; default: the hard 10 of 2026-12-11)
#   HARNESSES (default "awl"; e.g. "awl pi opencode"): each harness runs every model in every round, and the
#   order rotates by one each round so no harness always gets the same hour of the night.
#   STALL_MIN (default 20): no model traffic and no new file in the job for this long stops that arm's run
#   (only the Harbor process of that job is interrupted). An arm (harness on model) whose run ends with no
#   scored trial or no answered model request is dropped from later rounds; one whose model did not start is not.
#   The report at the end (also printed when the script is stopped) lists every job of the night.
# Start:  cd arena && setsid nohup systemd-inhibit --what=sleep:idle --why="awl overnight" ./overnight.sh \
#           > results/overnight-$(date +%m%d-%H%M).log 2>&1 < /dev/null &
# Stop:   pkill -f 'arena/overnight.sh|\./overnight.sh'; pkill -INT -f 'bin/harbor run'   (sweep.sh stops the model;
#         in this order, or the script starts the next arm when Harbor ends)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
cd "$HERE" || exit 2
ROUNDS=${ROUNDS:-3}
export TB_REASONING=${TB_REASONING:-xhigh}
STALL_MIN=${STALL_MIN:-20}
read -r -a HARNESSES <<<"${HARNESSES:-awl}"
read -r -a MODELS <<<"${MODELS:-qwen4-35b-a3b.llamacpp.128k.rtx-4090-24gb qwen4-35b-a3b-gsq-iq3s.llamacpp.128k.rtx-4090-24gb swift-qwen4-35b-a3b-gsq-iq3s.llamacpp.256k.rtx-4090-24gb}"
TASKS=${TASKS:-gcode-to-text sanitize-git-repo query-optimize largest-eigenval polyglot-c-py openssl-selfsigned-cert build-cython-ext cobol-modernization overfull-hbox git-multibranch}
JOBS=$HERE/results/tb/jobs
PROXYLOG=$HERE/results/tb/proxy
RECIPES=$HOME/.config/omarchy/plugins/sero.local-ai/recipes.json
DEPLOY=$HOME/.local/state/omarchy/local-ai/deploy
STAMP='[0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]' # tb.sh names a job RUN-MMDD-HHMMSS

preflight() {
  local bad=0 r n
  for r in "${MODELS[@]}"; do
    jq -e --arg r "$r" '.hardware[]?.recipes[]? | select(.id == $r)' "$RECIPES" >/dev/null ||
      { echo "preflight: recipe not in recipes.json: $r"; bad=1; }
  done
  n=$(ls -A "$DEPLOY" 2>/dev/null | wc -l)
  [ "$n" = 0 ] || { echo "preflight: a model is running ($(ls -A "$DEPLOY")); stop it first"; bad=1; }
  n=$(nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits | head -1)
  [ "$n" -lt 2000 ] || { echo "preflight: GPU already has $n MiB in use (Local AI refuses over ~2 GB)"; bad=1; }
  pgrep -f '[b]in/harbor run' >/dev/null && { echo "preflight: a harbor run is already going"; bad=1; }
  for r in $TASKS; do
    [ -d "$HERE/results/tb/tb2/terminal-bench/$r" ] || { echo "preflight: no such task: $r"; bad=1; }
  done
  (cd "$HERE/.." && Z=$(mise where zig) && PATH="$Z:$PATH" zig build -Doptimize=ReleaseSmall) ||
    { echo "preflight: awl does not build"; bad=1; }
  if [ -n "${AWL_CTX_MODE:-}" ]; then # tb.sh would refuse each arm whose awl does not know it, hours into the night
    for r in "${HARNESSES[@]}"; do
      case $r in awl) n=$HERE/.. ;; awl-lean) n=${AWL_LEAN_SRC:-/no/AWL_LEAN_SRC} ;; *) continue ;; esac
      [ "$r" = awl ] || (cd "$n" && Z=$(mise where zig) && PATH="$Z:$PATH" zig build -Doptimize=ReleaseSmall) ||
        { echo "preflight: $r does not build"; bad=1; continue; }
      n=$(python3 ./ctx_mode.py "$n/zig-out/bin/awl" 2>&1 >/dev/null) || { echo "preflight: $n"; bad=1; }
    done
  fi
  return $bad
}

scored() { # trials with a reward in job dir $1
  python3 -I - "$1" <<'PY'
import glob, json, os, sys
n = 0
for f in glob.glob(os.path.join(sys.argv[1], "*", "result.json")):
    try:
        v = json.load(open(f)).get("verifier_result") or {}
    except Exception:
        continue
    n += (v.get("rewards") or {}).get("reward", v.get("reward")) is not None
print(n)
PY
}

answered() { # model requests in proxy log $1 that got HTTP 200 at or after time $2
  python3 -I - "$1" "$2" <<'PY'
import json, sys
n = 0
try:
    for l in open(sys.argv[1]):
        try:
            r = json.loads(l)
        except ValueError:
            continue
        n += r.get("status") == 200 and r.get("t0", 0) >= float(sys.argv[2])
except OSError:
    pass
print(n)
PY
}

newest() { find "$@" -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -1 | cut -d. -f1; }

jobs_of() { # the job dirs of exactly HARNESS-RECIPE $1, one per line: never those of a longer harness or recipe name
  local d
  for d in "$JOBS/$1"-$STAMP; do
    [ -d "$d" ] && echo "$d"
  done
  return 0
}

# pgrep/pkill pattern for the Harbor process of this arm's job only (tb.sh passes --job-name RUN-MMDD-HHMMSS)
harbor_of() { printf '%s' "[b]in/harbor run .*--job-name $1-[0-9]{4}-[0-9]{6}( |\$)"; }

watchdog() { # $1 = HARNESS-RECIPE: stop its harbor when neither the proxy log nor the job dir has changed for STALL_MIN
  # No TERM trap: bash 5.2 can run one while it parses a $(...); the trap then fails to parse, its exit is lost and
  # the main script waits for this loop for ever. The pause is a read of a pipe nobody writes to, so that there is
  # no sleep to leave behind.
  local r=$1 start j last tick
  exec {tick}<> <(:)
  start=$(date +%s)
  while :; do
    read -rt 60 -u "$tick"
    # no harbor yet (model load, warm-up, awl build) or any more: the clock starts when harbor does
    pgrep -f "$(harbor_of "$r")" >/dev/null || { start=$(date +%s); continue; }
    j=$(jobs_of "$r" | xargs -r -d '\n' ls -td | head -1)
    last=$(newest "$PROXYLOG/$r.jsonl" "$PROXYLOG/$r.active" ${j:+"$j"})
    [ -n "$last" ] && [ "$last" -gt "$start" ] || last=$start
    if [ $(($(date +%s) - last)) -gt $((STALL_MIN * 60)) ]; then
      echo "STALL $(date '+%F %T'): $r quiet for $STALL_MIN min; stopping this arm's run"
      pkill -INT -f "$(harbor_of "$r")"
      start=$(date +%s)
    fi
  done
}

n_tasks=$(wc -w <<<"$TASKS")
echo "overnight: $ROUNDS rounds x ${#HARNESSES[@]} harnesses (${HARNESSES[*]}) x ${#MODELS[@]} models x $n_tasks tasks, awl $(git -C "$HERE/.." rev-parse --short HEAD), reasoning $TB_REASONING"
printf '  %s\n' "${MODELS[@]}"
echo "  about $((ROUNDS * ${#HARNESSES[@]} * ${#MODELS[@]} * n_tasks * 47 / 10)) min at the 47 min per 10 tasks measured on 2026-12-11 (awl at medium; other harnesses and a higher effort differ)"
preflight || { echo "overnight: preflight failed; nothing started"; exit 2; }
[ "${1:-}" = --check ] && { echo "preflight ok; nothing started"; exit 0; }

dead=" "
mine=()
wd=""
finish() { # also when the script is stopped: no watchdog left behind, and the report of what did run
  [ -z "$wd" ] || kill "$wd" 2>/dev/null
  echo "=== report $(date '+%F %T')"
  [ ${#mine[@]} -eq 0 ] || python3 ./tb_report.py "${mine[@]}"
  echo "OVERNIGHT ${1:-STOPPED} $(date '+%F %T')"
}
trap finish EXIT
for round in $(seq "$ROUNDS"); do
  for i in $(seq 0 $((${#HARNESSES[@]} - 1))); do
    h=${HARNESSES[$(((i + round - 1) % ${#HARNESSES[@]}))]}
    for r in "${MODELS[@]}"; do
      [[ $dead == *" $h-$r "* ]] && continue
      echo "=== round $round/$ROUNDS  $h  $r  $(date '+%F %T')"
      before=$(jobs_of "$h-$r")
      t0=$(date +%s)
      watchdog "$h-$r" &
      wd=$!
      rc=0
      TB_K=1 TB_ONLY="$TASKS" ./sweep.sh tb "$h" "$r" </dev/null || rc=$?
      [ $rc = 0 ] || echo "sweep.sh exited $rc"
      kill "$wd" 2>/dev/null
      wait "$wd" 2>/dev/null
      wd=""
      j=$(comm -13 <(sort <<<"$before") <(jobs_of "$h-$r" | sort) | tail -1) # the job this run made, if any
      [ -z "$j" ] || mine+=("$(basename "$j")")
      if [ -z "$j" ] && { [ $rc = 2 ] || [ $rc = 3 ]; }; then # sweep.sh: refused, or the model did not start
        echo "SKIP $(date '+%F %T'): $h on $r did not run in round $round (the model did not start); kept for later rounds"
      elif [ -n "$j" ] && [ "$(scored "$j")" -gt 0 ] && [ "$(answered "$PROXYLOG/$h-$r.jsonl" "$t0")" -gt 0 ]; then
        echo "    $(basename "$j"): $(scored "$j")/$n_tasks trials scored"
      else
        echo "DEAD $(date '+%F %T'): $h on $r produced no scored trial or no model reply in round $round; dropped from later rounds"
        dead+="$h-$r "
      fi
    done
  done
done
trap - EXIT
finish DONE
