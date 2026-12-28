#!/bin/bash
# Offline test of overnight.sh and sweep.sh: copies of the two scripts run in a temp dir against stubs (Local AI,
# tb.sh, harbor's process list, pgrep/pkill, sleep, curl, nvidia-smi, mise, zig). No model, no Docker, no Harbor.
#
#   arena/test_night.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
fails=0
check() { # NAME, then a command that must succeed
  local name=$1
  shift
  if "$@"; then echo "ok   $name"; else
    echo "FAIL $name"
    fails=$((fails + 1))
  fi
}
lines() { if [ -f "$1" ]; then wc -l <"$1"; else echo 0; fi; }
cnt() { if [ -f "$2" ]; then grep -c -- "$1" "$2"; else echo 0; fi; }
same() { [ "$1" = "$2" ] || { printf '     got:  %s\n     want: %s\n' "$1" "$2"; return 1; }; }

A=$W/arena B=$W/bin H=$W/home
JOBS=$A/results/tb/jobs PROXY=$A/results/tb/proxy DEPLOY=$H/.local/state/omarchy/local-ai/deploy
mkdir -p "$A" "$B" "$JOBS" "$PROXY" "$DEPLOY" "$H/.config/omarchy/plugins/sero.local-ai/bin" "$W/sc"
cp "$HERE/overnight.sh" "$HERE/sweep.sh" "$HERE/tb_report.py" "$HERE/stats.py" "$HERE/ctx_mode.py" "$A/"
sed -i 's/read -rt 60 /read -rt 0.05 /' "$A/overnight.sh" # the watchdog's pause, a builtin no stub can shorten
for t in t1 t2; do mkdir -p "$A/results/tb/tb2/terminal-bench/$t"; done
echo k >"$H/.local/state/omarchy/local-ai/gateway.key"
echo '{"hardware": {"rtx-4090-24gb": {"recipes": [{"id": "foo"}, {"id": "foo-bar"}, {"id": "m.x.128k"}]}}}' \
  >"$H/.config/omarchy/plugins/sero.local-ai/recipes.json"
: >"$W/procs" # the stub process table: one command line per line

stub() { # NAME: body on stdin
  { echo '#!/bin/bash'; cat; } >"$B/$1"
  chmod +x "$B/$1"
}
stub sleep <<'EOF'
echo "sleep $*" >>"$W/sleeps"
exec /usr/bin/sleep 0.05
EOF
stub pgrep <<'EOF' # pgrep -f PATTERN against the stub process table
grep -E -- "${@: -1}" "$W/procs" >/dev/null
EOF
stub pkill <<'EOF' # pkill -INT -f PATTERN: the matched lines leave the table and are logged
grep -E -- "${@: -1}" "$W/procs" >>"$W/killed"
grep -v -E -- "${@: -1}" "$W/procs" >"$W/procs.new"
mv "$W/procs.new" "$W/procs"
EOF
stub nvidia-smi <<<'echo 300'
stub curl <<<'echo "curl" >>"$W/curls"'
stub mise <<<'echo "$W/zig"'
stub zig <<<'exit 0'
stub harbor <<<'echo "harbor must not run in this test" >&2; exit 99'
stub docker <<<'echo "docker must not run in this test" >&2; exit 99'
LAI=$H/.config/omarchy/plugins/sero.local-ai/bin/omarchy-local-ai
{ echo '#!/bin/bash'; cat; } >"$LAI" <<'EOF'
# Local AI stand-in. $W/sc/lai: "refuse" (run fails), "error" (the model never gets ready), "stuck" (stop fails)
echo "lai $*" >>"$W/lai"
mode=$(cat "$W/sc/lai" 2>/dev/null)
d=$HOME/.local/state/omarchy/local-ai/deploy/$2
case $1 in
run)
  [ "$mode" = refuse ] && { echo "local-ai: nvidia:0 is in use by another program (9 GB)" >&2; exit 1; }
  mkdir -p "$d"
  echo '{"port": 12434}' >"$d/config.json"
  if [ "$mode" = error ]; then echo '{"state": "error", "error": "out of memory"}' >"$d/status.json"; else echo '{"state": "ready"}' >"$d/status.json"; fi ;;
stop)
  [ "$mode" = stuck ] && exit 1
  rm -rf "$d" ;;
esac
EOF
chmod +x "$LAI"
# tb.sh stand-in. $W/sc/HARNESS-RECIPE: ok (default) | noscore | noreply | fail (exits 1 before a job exists) |
# hang (harbor "runs" until it is interrupted) | slow (takes 2 s, for the signal tests)
{ echo '#!/bin/bash'; cat; } >"$A/tb.sh" <<'EOF'
h=$1
shift
run=$h-$TB_TAG
echo "tb $h tag=$TB_TAG ctx=$TB_CTX up=$TB_UPSTREAM reasoning=${TB_REASONING:-} args=$*" >>"$W/tb"
mode=$(cat "$W/sc/$run" 2>/dev/null || echo ok)
[ "$mode" = fail ] && exit 1
[ "$mode" = slow ] && /usr/bin/sleep 2
n=$(($(cat "$W/n" 2>/dev/null || echo 0) + 1))
echo "$n" >"$W/n"
job=$(dirname "$0")/results/tb/jobs/$run-1212-$(printf '%06d' "$n")
mkdir -p "$job/t1__a" "$job/t2__b"
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
for t in t1__a t2__b; do
  if [ "$mode" = noscore ]; then v=null; else v='{"rewards": {"reward": 1.0}}'; fi
  echo "{\"task_name\": \"${t%%__*}\", \"verifier_result\": $v, \"started_at\": \"$now\", \"finished_at\": \"$now\"}" >"$job/$t/result.json"
done
[ "$mode" = noreply ] && st=404 || st=200
echo "{\"t0\": $(date +%s).5, \"status\": $st, \"prompt_tokens\": 10, \"completion_tokens\": 2}" >>"$(dirname "$0")/results/tb/proxy/$run.jsonl"
if [ "$mode" = hang ]; then
  line="/x/bin/python /x/bin/harbor run -p /t -o /j --job-name $run-1212-$(printf '%06d' "$n") -n 2 -y"
  echo "$line" >>"$W/procs"
  cat "$W/sc/procs" >>"$W/procs" 2>/dev/null # other processes of the machine, for the watchdog's match
  for _ in $(seq 200); do
    grep -qxF -- "$line" "$W/procs" || exit 130
    /usr/bin/sleep 0.05
  done
fi
exit 0
EOF
chmod +x "$A/tb.sh"
export W HOME=$H PATH=$B:$PATH LOCAL_AI=$LAI
unset AWL_CTX_MODE AWL_LEAN_SRC TB_UPSTREAM TB_REASONING ROUNDS HARNESSES MODELS TASKS STALL_MIN
reset() {
  rm -rf "$W/sc" "$W/n" "$W/tb" "$W/lai" "$W/killed" "$W/sleeps" "$W/curls" "$JOBS" "$PROXY" "$DEPLOY"
  mkdir -p "$W/sc" "$JOBS" "$PROXY" "$DEPLOY"
  : >"$W/procs"
}
order() { sed -E 's/^tb ([^ ]+) tag=([^ ]+) .*/\1/' "$W/tb" | tr '\n' ' '; }
night() { (cd "$A" && TASKS="t1 t2" "$@" ./overnight.sh) >"$W/out" 2>&1; }

# --- overnight.sh: rotation
reset
night env ROUNDS=3 HARNESSES="awl" MODELS=foo
check "1 harness: once per round" same "$(order)" "awl awl awl "
reset
night env ROUNDS=3 HARNESSES="awl pi" MODELS=foo
check "2 harnesses: the order alternates" same "$(order)" "awl pi pi awl awl pi "
reset
night env ROUNDS=4 HARNESSES="awl pi opencode" MODELS=foo
check "3 harnesses: the order rotates by one, each once per round" same "$(order)" \
  "awl pi opencode pi opencode awl opencode awl pi awl pi opencode "
check "tb.sh gets the recipe as tag, one window, the local upstream, the tasks and one attempt" \
  grep -qx 'tb awl tag=foo ctx=131072 up=local reasoning=xhigh args=-i t1 -i t2 -k 1' "$W/tb"
check "every job of the night is in the report" same "$(grep -c '^\(awl\|pi\|opencode\)-foo-1212-' "$W/out")" 12
check "the report pools each harness's rounds" grep -Eq '^opencode-foo +4 jobs +8/8 pass' "$W/out"
check "the model was started and stopped once per arm" same "$(grep -c '^lai run foo' "$W/lai") $(grep -c '^lai stop foo' "$W/lai") $(ls -A "$DEPLOY" | wc -l)" "12 12 0"

# --- overnight.sh: a dead arm is one harness on one model
reset
echo noscore >"$W/sc/pi-foo"
echo noreply >"$W/sc/opencode-foo"
echo fail >"$W/sc/awl-foo-bar"
mkdir -p "$JOBS/awl-foo-bar-1211-000001/t1__a" "$JOBS/awl-fresh-foo-1211-000002"
echo '{"verifier_result": {"rewards": {"reward": 1.0}}}' >"$JOBS/awl-foo-bar-1211-000001/t1__a/result.json"
night env ROUNDS=2 HARNESSES="awl pi opencode" MODELS="foo foo-bar"
check "an arm with no scored trial, no model reply or no job runs once; the others run every round" same \
  "$(sed -E 's/^tb ([^ ]+) tag=([^ ]+) .*/\1-\2/' "$W/tb" | sort | uniq -c | tr -s ' \n' ' ')" \
  " 2 awl-foo 1 awl-foo-bar 1 opencode-foo 2 opencode-foo-bar 1 pi-foo 2 pi-foo-bar "
check "dead arms are named" same "$(grep -c '^DEAD' "$W/out") $(grep '^DEAD' "$W/out" | sed -E 's/^DEAD [^:]+:[0-9]+:[0-9]+: ([^ ]+) on ([^ ]+) .*/\1-\2/' | sort | tr '\n' ' ')" \
  "3 awl-foo-bar opencode-foo pi-foo "
check "an older job of a longer recipe or harness name is not taken for this run's" \
  bash -c '! grep -q "1211-00000" "$W/out"'

# --- overnight.sh: a model that did not start is skipped, not dropped
reset
echo refuse >"$W/sc/lai"
night env ROUNDS=2 HARNESSES="awl pi" MODELS=foo
check "model refused to start: 4 skips, nothing dropped, no harness run" same \
  "$(cnt '^SKIP' "$W/out") $(cnt '^DEAD' "$W/out") $(lines "$W/tb")" "4 0 0"
check "a refused start is not polled for and nothing is stopped" same \
  "$(cnt '^sleep 2' "$W/sleeps") $(cnt '^lai stop' "$W/lai")" "0 0"

# --- overnight.sh: preflight
mkdir -p "$W/zig-out/bin" "$W/old/zig-out/bin"
echo AWL_RESET_AT >"$W/zig-out/bin/awl" # what a binary knows is the names in it
echo AWL_RESET_AT AWL_CTX_MODE >"$W/old/zig-out/bin/awl"
reset
night env AWL_CTX_MODE=compact HARNESSES=awl MODELS=foo
check "AWL_CTX_MODE set and awl does not know it: refused before anything starts" same \
  "$(cnt '^preflight: AWL_CTX_MODE is set (compact)' "$W/out") $(lines "$W/lai") $(lines "$W/tb")" "1 0 0"
reset
night env AWL_CTX_MODE=compact ROUNDS=1 HARNESSES="awl-lean pi" AWL_LEAN_SRC="$W/old" MODELS=foo
check "with an older awl that knows it, and for other harnesses, the night goes on" same "$(order)" "awl-lean pi "

# --- overnight.sh: the watchdog
reset
echo hang >"$W/sc/pi-foo"
cat >"$W/sc/procs" <<'EOF'
bash -c while pgrep -f 'bin/harbor run' >/dev/null; do sleep 5; done
/x/bin/python /x/bin/harbor run -p /t -o /j --job-name pi-foo-bar-1212-999999 -n 2 -y
/x/bin/python /x/bin/harbor run -p /t -o /j --job-name awl-pi-foo-1212-999998 -n 2 -y
/x/bin/python /x/bin/harbor run -p /t -o /j --job-name pi-or-1212-999997 -n 2 -y
EOF
night env ROUNDS=1 HARNESSES="awl pi" MODELS=foo STALL_MIN=0
check "a stalled run is interrupted: only the harbor of that arm's job" same \
  "$(sed -E 's/.*--job-name ([^ ]+) .*/\1/' "$W/killed" 2>/dev/null | tr '\n' ' ')" "pi-foo-1212-000002 "
check "other harbor runs and shells that mention harbor are left alone" same "$(wc -l <"$W/procs")" 4
check "the stall is reported, the interrupted job still counts" same \
  "$(grep -c '^STALL .* pi-foo quiet' "$W/out") $(grep -c 'pi-foo-1212-000002: 2/2' "$W/out")" "1 1"
busy() { # FILE: a run that hangs, its pid in $on; only FILE, dated an hour ahead, keeps the watchdog (STALL_MIN=0) off it
  reset
  echo hang >"$W/sc/awl-foo"
  mkdir -p "$(dirname "$1")"
  touch -d '+1 hour' "$1"
  (cd "$A" && TASKS="t1 t2" ROUNDS=1 HARNESSES=awl MODELS=foo STALL_MIN=0 exec ./overnight.sh >"$W/out" 2>&1) &
  on=$!
  for _ in $(seq 100); do grep -q 'harbor run' "$W/procs" && break; /usr/bin/sleep 0.05; done
  /usr/bin/sleep 2.5
}
let_go() { # lets the stub harbor end; sweep.sh then stops the model
  : >"$W/procs"
  for _ in $(seq 100); do [ -z "$(ls -A "$DEPLOY")" ] && break; /usr/bin/sleep 0.05; done
}
busy "$JOBS/awl-foo-1212-000001/t1__a/agent.log"
check "a run with new files in its job folder is not interrupted" bash -c '[ ! -s "$W/killed" ] && grep -q "harbor run" "$W/procs"'
kill -TERM "$on"
wait "$on" 2>/dev/null
let_go
busy "$PROXY/awl-foo.active"
check "a run with fresh traffic is not interrupted" bash -c '[ ! -s "$W/killed" ] && grep -q "harbor run" "$W/procs"'
wdog=$(/usr/bin/pgrep -P "$on" -f 'overnight\.sh') # its watchdog subshell (sweep.sh is its other child)
kill -TERM "$on"
wait "$on" 2>/dev/null
/usr/bin/sleep 0.3
check "stopped by TERM: its one watchdog is gone" bash -c '[ "$(wc -w <<<"$1")" = 1 ] && ! kill -0 "$1" 2>/dev/null' _ "$wdog"
check "stopped by TERM: the report of what ran is still printed" grep -q '^OVERNIGHT STOPPED' "$W/out"
let_go
check "the orphaned sweep still stops its model" same "$(ls -A "$DEPLOY" | wc -l)" 0

# --- sweep.sh: exit status and the model on every way out
sweep() { (cd "$A" && "$@" ./sweep.sh tb "awl pi" foo) >"$W/out" 2>&1; }
reset
sweep env TB_ONLY="t1 t2" TB_UPSTREAM=openrouter
check "sweep: all harnesses ran: exit 0, model stopped, cloud upstream overridden" same \
  "$? $(ls -A "$DEPLOY" | wc -l) $(grep -c 'up=local' "$W/tb")" "0 0 2"
reset
echo fail >"$W/sc/awl-foo"
sweep env TB_ONLY="t1"
check "sweep: one harness fails: exit 1, the next harness still runs, model stopped" same \
  "$? $(order)$(ls -A "$DEPLOY" | wc -l)" "1 awl pi 0"
reset
mkdir -p "$DEPLOY/other"
sweep env
check "sweep: another model is running: exit 2, it is neither stopped nor replaced" same \
  "$? $(ls -A "$DEPLOY") $(lines "$W/lai")" "2 other 0"
reset
echo error >"$W/sc/lai"
sweep env
check "sweep: the model fails to load: exit 3, stopped, no harness run" same \
  "$? $(ls -A "$DEPLOY" | wc -l) $(lines "$W/tb")" "3 0 0"
reset
echo stuck >"$W/sc/lai"
sweep env TB_ONLY=t1
check "sweep: stop fails: exit 3 and it says so" same "$? $(grep -c 'could not stop foo' "$W/out")" "3 1"
for sig in INT TERM; do
  reset
  echo slow >"$W/sc/awl-foo"
  # env --default-signal: a background job of a script starts with INT ignored, which a trap cannot undo
  (cd "$A" && TB_ONLY=t1 exec env --default-signal=INT ./sweep.sh tb "awl pi" foo >"$W/out" 2>&1) &
  for _ in $(seq 100); do [ -s "$W/tb" ] && break; /usr/bin/sleep 0.05; done
  kill -$sig $!
  wait $!
  check "sweep: $sig during a run: non-zero exit, no further harness, model stopped" same \
    "$(($? > 128)) $(order)$(ls -A "$DEPLOY" | wc -l)" "1 awl 0"
done

echo "test_night: $([ $fails = 0 ] && echo 'all ok' || echo "$fails failed")"
[ $fails = 0 ]
