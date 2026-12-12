#!/bin/bash
# Model sweep: the same harnesses and tasks on each Local AI recipe in turn (one model on the card at a time).
#
#   arena/sweep.sh TIER "HARNESSES" [RECIPE...]    e.g. arena/sweep.sh t1 "awl" (every recipe for this card)
#   arena/sweep.sh tb "HARNESSES" [RECIPE...]      Terminal-Bench 2.0's 20-task subset through tb.sh instead,
#                                                  TB_K attempts per task (default 2); jobs and proxy logs are named
#                                                  HARNESS-RECIPE, so arena/tb_report.py can tell the models apart.
#                                                  TB_ONLY="task task ...": those tasks instead of the subset.
#
# Each recipe is started, answers one warm-up request, runs `run.py TIER` with the same pinned request
# fields, and is stopped. Every run is told the same window (ARENA_CTX, default 131072: what every
# 24 GB recipe serves), so a recipe's larger window does not change what the harnesses do. The recipe
# id goes into each results file. Refuses to start while a model is running; stops only what it started,
# on every way out (a signal is acted on once the run in progress has returned).
# Exit status: 0 every run finished; 1 a harness run failed (the sweep goes on); 2 nothing was started (usage,
# a model already running); 3 a recipe did not start or could not be stopped.
# Extra run.py flags: ARENA_ARGS (default: --repeat 3 --reasoning medium; no output cap, each harness sends its own).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
LAI=${LOCAL_AI:-$HOME/.config/omarchy/plugins/sero.local-ai/bin/omarchy-local-ai}
RECIPES_JSON=$(dirname "$(dirname "$LAI")")/recipes.json
DEPLOY=$HOME/.local/state/omarchy/local-ai/deploy
CARD=${ARENA_CARD:-rtx-4090-24gb}
GPU=${ARENA_GPU:-nvidia:0}
tier=${1:?usage: sweep.sh TIER \"HARNESSES\" [RECIPE...]}
harnesses=${2:?usage: sweep.sh TIER \"HARNESSES\" [RECIPE...]}
shift 2
if [ $# -gt 0 ]; then recipes=("$@"); else mapfile -t recipes < <(jq -r --arg c "$CARD" '.hardware[$c].recipes[].id' "$RECIPES_JSON"); fi
[ ${#recipes[@]} -gt 0 ] || { echo "sweep: no recipes for $CARD"; exit 2; }
running=$(ls -A "$DEPLOY" 2>/dev/null || true)
[ -z "$running" ] || { echo "sweep: a model is running ($running); stop it first"; exit 2; }
read -r -a extra <<<"${ARENA_ARGS:---repeat 3 --reasoning medium}"
export ARENA_CTX=${ARENA_CTX:-131072}

fail=0
worse() { [ "$fail" -ge "$1" ] || fail=$1; }
startlog=$(mktemp)
current=""
cleanup() { # stop the model this sweep started; a stop that fails is said, not swallowed
  [ -n "$current" ] || return 0
  local n
  for n in 1 2 3; do
    if "$LAI" stop "$current" >/dev/null 2>&1 && [ ! -e "$DEPLOY/$current" ]; then
      current=""
      return 0
    fi
    [ "$n" = 3 ] || sleep 5
  done
  echo "sweep: could not stop $current: stop it by hand, nothing else starts while it runs"
  current=""
  worse 3
}
trap 'cleanup; rm -f "$startlog"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

for r in "${recipes[@]}"; do
  echo "== $r"
  running=$(ls -A "$DEPLOY" 2>/dev/null || true)
  if [ -n "$running" ]; then # a model this sweep did not start: leave it alone
    echo "   skipped: a model is running ($running)"
    worse 3
    continue
  fi
  current=$r
  if ! "$LAI" run "$r" "$GPU" >"$startlog" 2>&1; then # refused (card in use, unknown recipe): nothing to wait for
    echo "   skipped: $(tail -n 1 "$startlog")"
    current=""
    worse 3
    continue
  fi
  state=""
  for _ in $(seq 900); do # weights already on disk load in seconds; a first download can take a while
    state=$(jq -r .state "$DEPLOY/$r/status.json" 2>/dev/null || true)
    [[ $state == ready || $state == error ]] && break
    sleep 2
  done
  if [[ $state != ready ]]; then
    echo "   skipped: $(jq -r '.error // .state' "$DEPLOY/$r/status.json" 2>/dev/null || echo "did not start")"
    cleanup
    worse 3
    continue
  fi
  port=$(jq -r .port "$DEPLOY/$r/config.json")
  key=$(cat "$HOME/.local/state/omarchy/local-ai/gateway.key")
  # warm-up: the first request after a load pays for graph capture and caches, not the harness
  curl -fsS -m 300 -H "Authorization: Bearer $key" -H 'Content-Type: application/json' "http://127.0.0.1:$port/v1/chat/completions" \
    -d '{"model":"x","max_tokens":32,"messages":[{"role":"user","content":"Say ok."}]}' >/dev/null || echo "   warm-up failed"
  if [ "$tier" = tb ]; then
    if [ -n "${TB_ONLY:-}" ]; then # a chosen list of task names instead of the 20-task subset
      subset=()
      for t in $TB_ONLY; do subset+=(-i "$t"); done
    else
      read -r -a subset <<<"$("$HERE/tb.sh" --subset)"
    fi
    for h in $harnesses; do
      # TB_UPSTREAM=local: a cloud upstream left in the environment must not turn a model sweep into a paid run
      TB_UPSTREAM=local TB_TAG=$r TB_CTX=$ARENA_CTX "$HERE/tb.sh" "$h" "${subset[@]}" -k "${TB_K:-2}" || {
        echo "   tb.sh $h exited $?"
        worse 1
      }
    done
  else
    python3 "$HERE/run.py" "$tier" --h "$harnesses" --recipe "$r" --upstream "http://127.0.0.1:$port" "${extra[@]}" || {
      echo "   run.py exited $?"
      worse 1
    }
  fi
  cleanup
done
exit "$fail"
