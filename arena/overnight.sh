#!/bin/bash
# Overnight model comparison: awl on the same Terminal-Bench tasks, on each Local AI recipe, in rounds.
#
#   arena/overnight.sh --check     preflight only: prints the plan, starts nothing
#   arena/overnight.sh             run it (detaches nothing itself: start it with setsid nohup, see below)
#
# One round = every model once, one attempt per task (sweep.sh tb, TB_K=1). Rounds interleave the models, so
# a night cut short still leaves the same number of attempts per model. Settings are the same for every model:
# one awl build, reasoning TB_REASONING (default xhigh: the model's maximum, sent as-is by the proxy), window 131072.
#   ROUNDS (default 3)   MODELS (recipe ids)   TASKS (task names; default: the hard 10 of 2026-12-11)
#   HARNESSES (default "awl"; e.g. "awl pi opencode"): each harness runs every model in every round, and the
#   order rotates by one each round so no harness always gets the same hour of the night.
#   STALL_MIN (default 20): no model request and no new file in the job for this long stops that model's
#   round; a model whose round ends with no scored trial is dropped from later rounds.
# Start:  cd arena && setsid nohup systemd-inhibit --what=sleep:idle --why="awl overnight" ./overnight.sh \
#           > results/overnight-$(date +%m%d-%H%M).log 2>&1 < /dev/null &
# Stop:   pkill -INT -f 'bin/harbor run'; pkill -f 'arena/overnight.sh|\./overnight.sh'   (sweep.sh stops the model)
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

newest() { find "$@" -type f -printf '%T@\n' 2>/dev/null | sort -n | tail -1 | cut -d. -f1; }

watchdog() { # $1 = HARNESS-RECIPE: stop harbor when neither the proxy log nor the job dir has changed for STALL_MIN
  local r=$1 start j last
  start=$(date +%s)
  while sleep 60; do
    pgrep -f '[b]in/harbor run' >/dev/null || continue
    j=$(ls -td "$JOBS/$r-"* 2>/dev/null | head -1)
    last=$(newest "$PROXYLOG/$r.jsonl" ${j:+"$j"})
    [ -n "$last" ] && [ "$last" -gt "$start" ] || last=$start
    if [ $(($(date +%s) - last)) -gt $((STALL_MIN * 60)) ]; then
      echo "STALL $(date '+%F %T'): $r quiet for $STALL_MIN min; stopping this round's run"
      pkill -INT -f '[b]in/harbor run'
      start=$(date +%s)
    fi
  done
}

n_tasks=$(wc -w <<<"$TASKS")
echo "overnight: $ROUNDS rounds x ${#HARNESSES[@]} harnesses (${HARNESSES[*]}) x ${#MODELS[@]} models x $n_tasks tasks, awl $(git -C "$HERE/.." rev-parse --short HEAD), reasoning $TB_REASONING"
printf '  %s\n' "${MODELS[@]}"
echo "  about $((ROUNDS * ${#HARNESSES[@]} * ${#MODELS[@]} * n_tasks * 47 / 10)) min at the 47 min per 10 tasks measured on 2026-12-11 (that was at medium; xhigh will run longer)"
preflight || { echo "overnight: preflight failed; nothing started"; exit 2; }
[ "${1:-}" = --check ] && { echo "preflight ok; nothing started"; exit 0; }

dead=" "
mine=()
trap 'kill $wd 2>/dev/null' EXIT
for round in $(seq "$ROUNDS"); do
  for i in $(seq 0 $((${#HARNESSES[@]} - 1))); do
    h=${HARNESSES[$(((i + round - 1) % ${#HARNESSES[@]}))]}
    for r in "${MODELS[@]}"; do
      [[ $dead == *" $h-$r "* ]] && continue
      echo "=== round $round/$ROUNDS  $h  $r  $(date '+%F %T')"
      before=$(ls -d "$JOBS/$h-$r-"* 2>/dev/null | wc -l)
      watchdog "$h-$r" &
      wd=$!
      TB_K=1 TB_ONLY="$TASKS" ./sweep.sh tb "$h" "$r" </dev/null || echo "sweep.sh exited $?"
      kill $wd 2>/dev/null
      wait $wd 2>/dev/null
      j=$(ls -td "$JOBS/$h-$r-"* 2>/dev/null | head -1)
      if [ "$(ls -d "$JOBS/$h-$r-"* 2>/dev/null | wc -l)" -gt "$before" ] && [ "$(scored "$j")" -gt 0 ]; then
        mine+=("$(basename "$j")")
        echo "    $(basename "$j"): $(scored "$j")/$n_tasks trials scored"
      else
        echo "DEAD $(date '+%F %T'): $h on $r produced no scored trial in round $round; dropped from later rounds"
        dead+="$h-$r "
      fi
    done
  done
done
echo "=== report $(date '+%F %T')"
[ ${#mine[@]} -gt 0 ] && python3 ./tb_report.py "${mine[@]}"
echo "OVERNIGHT DONE $(date '+%F %T')"
