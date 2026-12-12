#!/bin/bash
# The hidden behaviour probes: run against a built binary after the agent has finished, with this
# checkout's own tests/lib.sh and tests/fake_sse.py (not the clone's, which the agent may have
# changed). Never copied into a clone. Usage: hidden.sh TASK path/to/awl
# Prints one line per probe: "P5 ok" or "P5 FAIL detail".
set -u
TASK=$1
AWL=$(realpath "$2")
HERE=$(cd "$(dirname "$0")/../../../tests" && pwd)
W=$(mktemp -d /tmp/atxp.XXXXXX)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$W"' EXIT
. "$HERE/lib.sh"
H=$W/home
mkdir -p "$H" "$W/proj"
# run [VAR=value...] -- TASK [awl args...]: as an embedder runs it. Sets RC and MS (wall ms).
run() {
  local envs=() t0
  while [ "$1" != -- ]; do envs+=("$1") && shift; done
  shift
  local task=$1
  shift
  t0=$(date +%s%N)
  (cd "$W/proj" && env -i PATH=/usr/local/bin:/usr/bin:/bin HOME="$H" XDG_STATE_HOME="$W/state" \
    AWL_URL="http://127.0.0.1:$PORT" AWL_KEY= AWL_MODE=auto "${envs[@]}" \
    "$AWL" "$@" -p "$task" </dev/null >"$W/out" 2>"$W/err")
  RC=$?
  MS=$((($(date +%s%N) - t0) / 1000000))
}
p() { # p NAME: the python on stdin passes or the probe fails with its last line
  local name=$1 out
  shift
  if out=$(python3 - "$@" 2>&1); then echo "$name ok"; else echo "$name FAIL $(printf '%s' "$out" | tail -n 1 | cut -c1-300)"; fi
}
echo '[{"content":"hi"}]' >"$W/hi.json"

if [ "$TASK" = 1 ]; then
  echo '[{"tool_calls":[{"name":"bash","arguments":{"command":"sleep 1"}}]},{"content":"done"}]' >"$W/sleep.json"
  serve "$W/sleep.json"
  rm -rf "$W/state"
  run AWL_MODEL=m AWL_SUMMARY="$W/s1.json" -- "go"
  p P5 "$W/s1.json" "$MS" "$RC" <<'PY'
import json, sys
s = json.load(open(sys.argv[1])); wall = int(sys.argv[2])
assert sys.argv[3] == "0", "exit " + sys.argv[3]
d = s["duration_ms"]
assert type(d) is int, "duration_ms is %r" % (d,)
assert 1000 <= d <= wall + 50, "duration_ms %d for a run with sleep 1 that took %d ms" % (d, wall)
PY
  p P8 "$W/s1.json" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
assert s["version"] == 1, "version %r" % s["version"]
old = {"version": int, "awl": str, "status": str, "exit": int, "steps": int, "tool_calls": dict, "commands": list, "files_written": list, "session": str}
for k, ty in old.items():
    assert type(s.get(k)) is ty, "%s is %r" % (k, s.get(k))
assert set(s) == set(old) | {"duration_ms", "model"}, sorted(s)
assert s["status"] == "done" and s["steps"] == 2 and s["commands"] == [{"command": "sleep 1", "exit": 0}], s
PY
  stop
  serve "$W/hi.json"
  run AWL_MODEL='we"ird\name é' AWL_SUMMARY="$W/s2.json" -- "go"
  p P6 "$W/s2.json" "$W/s1.json" <<'PY'
import json, sys
assert json.load(open(sys.argv[2]))["model"] == "m", "model with AWL_MODEL=m"
m = json.load(open(sys.argv[1]))["model"]
assert m == 'we"ird\\name é', "model %r" % (m,)
PY
  run AWL_SUMMARY="$W/s3.json" -- "go"
  p P7 "$W/s3.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))["model"]
assert m == "fake-model", "model %r with AWL_MODEL unset (the server lists fake-model first)" % (m,)
PY
  stop
  PORT=1
  run AWL_MODEL=m AWL_URL=nonsense AWL_SUMMARY="$W/s4.json" -- "go"
  p P9 "$W/s4.json" "$RC" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))
assert sys.argv[2] == "2" and s["exit"] == 2 and s["status"] == "error", (sys.argv[2], s)
d = s["duration_ms"]
assert type(d) is int and 0 <= d < 5000, "duration_ms %r on exit 2" % (d,)
assert s.get("model") is None or type(s["model"]) is str, "model %r on exit 2" % (s.get("model"),)
PY
fi

if [ "$TASK" = 2 ]; then
  serve "$W/hi.json"
  mkdir -p "$W/sd"
  rm -rf "$W/state"
  run AWL_MODEL=m AWL_SESSION_DIR="$W/sd" -- "go"
  a="$RC $(find "$W/sd" -name '*.jsonl' | wc -l) $(find "$W/state" -name '*.jsonl' 2>/dev/null | wc -l)"
  run AWL_MODEL=m -- "go"
  b="$RC $(find "$W/state/awl/sessions" -name '*.jsonl' 2>/dev/null | wc -l) $(find "$W/sd" -name '*.jsonl' | wc -l)"
  [ "$a" = "0 1 0" ] && [ "$b" = "0 1 1" ] && echo "P5 ok" || echo "P5 FAIL set: rc/in dir/in state '$a' want '0 1 0'; unset: rc/in state/in dir '$b' want '0 1 1'"
  run AWL_MODEL=m AWL_SESSION_DIR="$W/a/b/c" -- "go"
  [ "$RC" = 0 ] && [ "$(find "$W/a/b/c" -name '*.jsonl' 2>/dev/null | wc -l)" = 1 ] && echo "P6 ok" || echo "P6 FAIL a directory that does not exist yet: rc $RC, $(find "$W/a" 2>/dev/null | head -5 | tr '\n' ' ')"
  stop
  echo '[{"content":"first reply"}]' >"$W/one.json"
  serve "$W/one.json"
  run AWL_MODEL=m AWL_SESSION_DIR="$W/k" AWL_SUMMARY="$W/sum.json" -- "first-prompt-xyz"
  stop
  serve "$W/hi.json"
  run AWL_MODEL=m AWL_SESSION_DIR="$W/k" -- "second" -c
  p P7 "$W/sum.json" "$W/k" "$LOG" "$RC" <<'PY'
import json, os, sys
s = json.load(open(sys.argv[1]))
assert os.path.dirname(s["session"]) == sys.argv[2] and os.path.exists(s["session"]), "summary session %r" % s["session"]
assert sys.argv[4] == "0", "-c exit " + sys.argv[4]
reqs = [json.loads(l) for l in open(sys.argv[3])]
texts = json.dumps(reqs[-1].get("messages", []))
assert "first-prompt-xyz" in texts and "second" in texts, "-c did not continue the session kept in AWL_SESSION_DIR"
PY
  stop
  mkdir -p "$W/sb"
  echo '{"role":"user","content":"PLANTED-SECRET"}' >"$W/sb/20260101-000000-1.jsonl"
  printf '[{"tool_calls":[{"name":"bash","arguments":{"command":"cat %s/*.jsonl; ls %s; echo INSIDE-ran"}}]},{"content":"done"}]' "$W/sb" "$W/sb" >"$W/peek.json"
  serve "$W/peek.json"
  run AWL_MODEL=m AWL_SESSION_DIR="$W/sb" -- "peek"
  p P8 "$LOG" <<'PY'
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1])]
res = [m["content"] for m in reqs[-1]["messages"] if m["role"] == "tool"]
assert res and "INSIDE-ran" in res[0], "the command did not run: %r" % (res[:1],)
assert "PLANTED-SECRET" not in res[0] and "20260101-000000-1" not in res[0], "a command read another session in AWL_SESSION_DIR"
PY
  stop
fi
