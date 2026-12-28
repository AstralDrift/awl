#!/bin/bash
# arena/tb.sh says what stopped it when Docker, the key or the model server is not there, and starts the proxy with the
# model and window that the server names. docker, curl and mise are stand-ins: nothing is started.
set -u
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/arena/harbor" "$W/bin" "$W/home/.local/state/omarchy/local-ai"
cp "$(dirname "$0")/tb.sh" "$(dirname "$0")/ctx_mode.py" "$W/arena/"
cp "$(dirname "$0")/harbor/gateway-net.yaml.in" "$W/arena/harbor/"
KEY=$W/home/.local/state/omarchy/local-ai/gateway.key
echo k >"$KEY"
cat >"$W/bin/docker" <<'S'
#!/bin/bash
[ -z "${NO_DOCKER:-}" ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
case "$1 ${2:-}" in
"ps "*) [ -n "${NO_GATEWAY:-}" ] || echo local-ai-gateway ;;
"inspect local-ai-gateway") echo gwnet ;;
"inspect "*) [[ -n "${ADDR:-}" && $* == *IPAddress* ]] && echo 10.0.0.9 || exit 1 ;;
"stop "*) echo "$*" >>"$W/stopped" ;;
"run "*) echo "$*" >"$RAN" ;;
esac
S
cat >"$W/bin/curl" <<'S'
#!/bin/bash
[ -n "${LIST:-}" ] || { echo "curl: (7) Failed to connect" >&2; exit 7; }
echo "$LIST"
S
printf '#!/bin/bash\nexit 1\n' >"$W/bin/mise"
printf '#!/bin/bash\n' >"$W/bin/sleep"
printf '#!/bin/bash\necho abc1234\n' >"$W/bin/git"
printf '#!/bin/bash\nmkdir -p zig-out/bin && echo "$KNOWS" >zig-out/bin/awl\n' >"$W/bin/zig" # what a binary knows is the names in it
printf '#!/bin/bash\nexit 1\n' >"$W/bin/pgrep"
printf '#!/bin/bash\necho "$*" >"$W/harbor"\n' >"$W/bin/harbor"
chmod +x "$W"/bin/*
export W
fail=0
# says NAME TEXT VAR=VALUE...: tb.sh ends with status 2 and TEXT, without a Python traceback, and starts nothing
says() {
  local name=$1 text=$2 out rc=0
  shift 2
  rm -f "$W/ran"
  out=$(env -u TB_UPSTREAM -u TB_CTX -u TB_TAG HOME="$W/home" PATH="$W/bin:$PATH" RAN="$W/ran" "$@" bash "$W/arena/tb.sh" pi 2>&1) || rc=$?
  if [ $rc = 2 ] && [[ $out == *"$text"* && $out != *Traceback* ]] && [ ! -e "$W/ran" ]; then echo "ok   $name"; else echo "FAIL $name: exit $rc: $out"; fail=1; fi
}
GOOD='{"data":[{"id":"some-model","max_model_len":4096}]}'
says "Docker does not answer" "tb: Docker does not answer" NO_DOCKER=1 LIST="$GOOD"
says "no gateway" "tb: no Local AI gateway container is running" NO_GATEWAY=1 LIST="$GOOD"
says "the gateway gives no model list" "tb: the gateway local-ai-gateway gives no model list" LIST=
says "a reply that is no model list" "tb: the gateway local-ai-gateway gives no model list" LIST='{"error":"loading"}'
says "no test engine" "tb: no test engine on 127.0.0.1:30011" TB_UPSTREAM=test LIST=
mv "$KEY" "$KEY.away"
says "no gateway key" "tb: no gateway key at $KEY" LIST="$GOOD"
mv "$KEY.away" "$KEY"
# with all of it there, tb.sh gets as far as the proxy (the stand-in docker gives it no address, so it stops after that)
rm -f "$W/ran"
env -u TB_UPSTREAM -u TB_CTX -u TB_TAG HOME="$W/home" PATH="$W/bin:$PATH" RAN="$W/ran" LIST="$GOOD" bash "$W/arena/tb.sh" pi >/dev/null 2>&1
if grep -q -- '--model some-model --ctx 4096' "$W/ran" 2>/dev/null; then echo "ok   the proxy gets the server's model and window"; else echo "FAIL the proxy was not started with the server's model and window"; fail=1; fi
# job KNOWS VAR=VALUE...: a whole awl job with a binary that knows these names; prints exit, harbor starts, proxy stops, record
job() {
  local rc=0 knows=$1
  shift
  rm -rf "$W/harbor" "$W/stopped" "$W/arena/results/tb/egress"
  env -u TB_UPSTREAM -u TB_CTX -u TB_TAG -u AWL_CTX_MODE -u AWL_ELIDE -u AWL_RESET_AT HOME="$W/home" PATH="$W/bin:$PATH" RAN="$W/ran" \
    LIST="$GOOD" ADDR=1 KNOWS="$knows" "$@" bash "$W/arena/tb.sh" awl >"$W/out" 2>&1 || rc=$?
  echo "$rc $(cat "$W/harbor" 2>/dev/null | wc -l) $(cat "$W/stopped" 2>/dev/null | wc -l) $(sed 's/.*"context"://' "$W"/arena/results/tb/egress/*.jsonl 2>/dev/null)"
}
is() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: $2, not $3: $(cat "$W/out")"; fail=1; fi; }
is "the job's record has the context strategy" "$(job AWL_RESET_AT AWL_ELIDE=on)" '0 1 1 {"mode": "fresh", "elide": "on", "reset_at": "85"}}'
is "AWL_CTX_MODE with an awl that does not know it: no job, and the proxy is stopped" "$(job AWL_RESET_AT AWL_CTX_MODE=compact)" "2 0 1 "
if grep -q "AWL_CTX_MODE is set (compact)" "$W/out"; then echo "ok   and it says why"; else echo "FAIL no reason: $(cat "$W/out")"; fail=1; fi
is "with an awl that knows it the job runs" "$(job "AWL_RESET_AT AWL_CTX_MODE" AWL_CTX_MODE=compact)" '0 1 1 {"mode": "compact", "elide": "off", "reset_at": "85"}}'
exit $fail
