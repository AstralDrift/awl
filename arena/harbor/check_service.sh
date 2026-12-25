#!/bin/bash
# Proves the service-survives task without a model: a scripted server plays one that writes the service, starts it as
# a background job and ends. Needs Docker and harbor.
#
#   arena/harbor/check_service.sh NEW_AWL [OLD_AWL]    NEW must pass; OLD, a build from before c1d600d, must fail
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
IP=$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}')
python3 - "$HERE/tasks/service-survives/solution/service.py" "$W/script.json" <<'PY'
import json, sys
def call(name, **a): return {"tool_calls": [{"name": name, "arguments": a}]}
json.dump([call("write", path="/app/service.py", content=open(sys.argv[1]).read()),
           call("bash", command="python3 /app/service.py", background=True),
           call("bash", command="sleep 1; python3 -c \"import urllib.request as u; print(u.urlopen('http://127.0.0.1:8231/health').read())\""),
           {"content": "The service runs on port 8231."}, {"content": "It is still running."}], open(sys.argv[2], "w"))
PY
trial() { # trial NAME BINARY WANT
  local got srv why
  python3 "$REPO/tests/fake_sse.py" "$W/script.json" --host "$IP" --log "$W/$1.log" >"$W/$1.port" &
  srv=$!
  for _ in $(seq 100); do [ -s "$W/$1.port" ] && break; sleep 0.05; done
  AWL_BIN=$(realpath "$2") AWL_TB_URL=http://$IP:$(cat "$W/$1.port") AWL_TB_MODEL=scripted PYTHONPATH=$REPO \
    harbor run -p "$HERE/tasks/service-survives" -a arena.harbor.awl_agent:Awl -o "$W/jobs" --job-name "$1" -n 1 -y >"$W/$1.out" 2>&1 </dev/null || true
  kill "$srv" 2>/dev/null || true
  wait "$srv" 2>/dev/null || true
  got=$(cat "$W/jobs/$1"/*/verifier/reward.txt 2>/dev/null || echo none)
  why=$(tail -n 1 "$W/jobs/$1"/*/verifier/test-stdout.txt 2>/dev/null || true)
  if [ "$got" = "$3" ]; then echo "ok   $1: reward $got${why:+ ($why)}"; else
    echo "FAIL $1: reward $got, not $3${why:+ ($why)}"; tail -n 30 "$W/$1.out"; tail -n 5 "$W/jobs/$1"/*/agent/awl.log 2>/dev/null; return 1
  fi
}
trial new "$1" 1 &
new=$!
rc=0
[ -z "${2:-}" ] || trial old "$2" 0 || rc=1
wait "$new" || rc=1
exit $rc
