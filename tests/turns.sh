#!/bin/bash
# Milliseconds per turn of `awl -p` over N turns that each run one sandboxed bash command,
# against the instant fake server. Prints one number.
#   tests/turns.sh [AWL] [N] [COMMAND]       defaults: zig-out/bin/awl 300 true
# A/B: alternate two binaries, both orders, several pairs; the machine is shared.
set -eu
AWL=$(realpath "${1:-zig-out/bin/awl}")
N=${2:-300}
CMD=${3:-true}
HERE=$(cd "$(dirname "$0")" && pwd)
unset AWL_URL AWL_MODEL AWL_KEY AWL_SYSTEM AWL_MAX_STEPS AWL_AGENTS AWL_CTX_MODE AWL_REASONING AWL_MODE AWL_SANDBOX
export XDG_CONFIG_HOME=/nonexistent
W=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$W"' EXIT
python3 - "$W/s.json" "$N" "$CMD" <<'PY'
import json, sys
n, cmd = int(sys.argv[2]), sys.argv[3]
turns = [{"content": "", "tool_calls": [{"name": "bash", "arguments": {"command": cmd}}]}] * n
json.dump(turns + [{"content": "done"}], open(sys.argv[1], "w"))
PY
. "$HERE/lib.sh"
serve "$W/s.json" # not --keepalive: fake_sse.py sets no TCP_NODELAY, so a kept connection stalls 40 ms on delayed ACK
mkdir "$W/p"
cd "$W/p"
t0=$(date +%s%N)
XDG_STATE_HOME=$W/state AWL_MAX_STEPS=$((N + 5)) "$AWL" -p go >/dev/null 2>"$W/err"
t1=$(date +%s%N)
got=$(wc -l <"$LOG")
[ "$got" -eq $((N + 1)) ] || { echo "FAIL $got requests, want $((N + 1))" >&2; tail -3 "$W/err" >&2; exit 1; }
awk -v d=$((t1 - t0)) -v n="$N" 'BEGIN { printf "%.3f\n", d / n / 1e6 }'
