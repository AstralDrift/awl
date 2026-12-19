#!/bin/bash
# Harness Hub's leaderboard recipe through tb.sh: Terminal-Bench 2.1 and DeepSWE v1.1, three attempts per task,
# one reasoning effort for every agent, the benchmark's own time limits, and each agent's own defaults, so a score
# reads against huggingface.co/spaces/harness-hub/harness-leaderboard (v0.1.19, read 2026-12-19).
#
#   arena/board.sh AGENT [harbor run args...]      AGENT as tb.sh takes it (awl, mini-swe-agent, pi, ...)
#   arena/tb_report.py JOB... --board               the board's numbers: macro average, interval, ties
#
# Datasets, once (folders tb_report.py reads to tell the benchmarks apart):
#   harbor dataset download terminal-bench/terminal-bench-2-1 -o arena/results/tb/tb21
#   harbor dataset download datacurve/deep-swe-1-1 -o arena/results/tb/deepswe
#
# - BOARD_BENCH: tb21, deepswe or both (default both: one job each, TB 2.1 first).
# - BOARD_K: attempts per task (default 3, as the board).
# - TB_REASONING: the effort the proxy sends on every request (default here high: the board's Qwen4 35B-A3B cell
#   and the high cells of GLM-5.3-Flash and DeepSeek-V4.1-Flash). Run one board model to compare with its column,
#   e.g. TB_UPSTREAM=openrouter TB_MODEL=deepseek/deepseek-v4.1-flash-1017.
# - Excluded tasks: arena/board-exclude.txt, one task name per line (# comments; an "org/" prefix is dropped). The board scores 87 of
#   TB 2.1's 89 tasks and 108 of DeepSWE's 113; its page does not name the ones it leaves out, so the file starts
#   empty and a run scores every task until they are added.
# - Not the same as the board yet: the board runs DeepSWE with no internet (since 2026-10-23); tb.sh's task
#   containers keep the network they need to reach the proxy. Harbor's --official-config (a dataset's own
#   timeouts and network) applies only to -d hub datasets, not the -p folders tb.sh runs. Its metering proxy and cheating scan are its own.
# - Cost: a full cell is (87 + 108) x 3 = 585 trials per agent. On a paid upstream, set TB_BUDGET (dollars).
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
AGENT=${1:?usage: board.sh AGENT [harbor run args...]}
shift
TB=$HERE/results/tb
export TB_REASONING=${TB_REASONING:-high}
# The board sets no step, token or cost limit per task and runs each harness with its own defaults. awl's step
# limit (AWL_MAX_STEPS, 10000 model calls) is a runaway guard, out of reach in Terminal-Bench 2.1's longest time
# limit (12000 s) unless a step takes under 1.2 s, so none is set here; one set in the environment still goes to
# awl through the Harbor adapter.
excl=()
if [ -f "$HERE/board-exclude.txt" ]; then
  # With -p, harbor matches -x against task folder names, which carry no "org/" (the board's names may).
  while read -r t; do excl+=(-x "${t##*/}"); done < <(sed 's/#.*//' "$HERE/board-exclude.txt" | tr -d ' \t' | grep -v '^$' || true)
fi
# The folders harbor's download writes: -o DIR puts a dataset in DIR/<last part of its name>.
# TB_TASKS_TB21 / TB_TASKS_DEEPSWE point at another copy (a newer version, say).
dataset() {
  local d
  case $1 in
    tb21) d=${TB_TASKS_TB21:-$TB/tb21/terminal-bench-2-1} ;;
    deepswe) d=${TB_TASKS_DEEPSWE:-$TB/deepswe/deep-swe-1-1} ;;
  esac
  [ -d "$d" ] || { echo "board: no $1 dataset at $d; download it first (see the top of $0)" >&2; return 1; }
  echo "$d"
}
case ${BOARD_K:-3} in '' | *[!0-9]* | 0*) echo "board: BOARD_K is a whole number of attempts, 1 or more" >&2; exit 2 ;; esac
benches=$([ "${BOARD_BENCH:-both}" = both ] && echo "tb21 deepswe" || echo "${BOARD_BENCH}")
[ -n "${benches// /}" ] || { echo "board: BOARD_BENCH is tb21, deepswe or both" >&2; exit 2; }
set -f # BOARD_BENCH='*' is a wrong name, not a glob
for b in $benches; do # every name and dataset checked before hours of trials start
  case $b in tb21 | deepswe) ;; *) echo "board: BOARD_BENCH is tb21, deepswe or both, not $b" >&2; exit 2 ;; esac
  dataset "$b" >/dev/null || exit 2
done
rc=0
for b in $benches; do
  d=$(dataset "$b")
  echo "board: $AGENT on $b ($d), ${BOARD_K:-3} attempts per task, effort $TB_REASONING"
  TB_TASKS=$d "$HERE/tb.sh" "$AGENT" -k "${BOARD_K:-3}" ${excl[@]+"${excl[@]}"} "$@" || rc=$?
done
exit $rc
