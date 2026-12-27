#!/bin/bash
# arena/tb.sh says what stopped it when Docker, the key or the model server is not there, and starts the proxy with the
# model and window that the server names. It runs terminus-2 through harbor/host-egress.sh. docker, curl, mise, harbor and
# host-egress.sh are stand-ins: nothing is started.
set -u
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/arena/harbor" "$W/bin" "$W/home/.local/state/omarchy/local-ai"
cp "$(dirname "$0")/tb.sh" "$W/arena/"
cp "$(dirname "$0")/harbor/gateway-net.yaml.in" "$W/arena/harbor/"
KEY=$W/home/.local/state/omarchy/local-ai/gateway.key
echo k >"$KEY"
cat >"$W/bin/docker" <<'S'
#!/bin/bash
[ -z "${NO_DOCKER:-}" ] || { echo "Cannot connect to the Docker daemon" >&2; exit 1; }
case "$1 ${2:-}" in
"ps "*) [ -n "${NO_GATEWAY:-}" ] || echo local-ai-gateway ;;
"inspect local-ai-gateway") echo gwnet ;;
"inspect "*) [[ -n "${PROXY_IP:-}" && "$*" == *IPAddress* ]] || exit 1; echo "$PROXY_IP" ;;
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
printf '#!/bin/bash\necho "direct: $*" >>"$RAN.harbor"\n' >"$W/bin/harbor"
printf '#!/bin/bash\necho "helper: $*" >>"$RAN.harbor"\n' >"$W/arena/harbor/host-egress.sh"
chmod +x "$W"/bin/* "$W/arena/harbor/host-egress.sh"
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
# terminus-2 runs on the host, where only the helper keeps GitHub and Hugging Face away from it
out=$(env -u TB_UPSTREAM -u TB_CTX -u TB_TAG HOME="$W/home" PATH="$W/bin:$PATH" RAN="$W/ran" LIST="$GOOD" PROXY_IP=192.0.2.1 bash "$W/arena/tb.sh" terminus-2 2>&1)
ran=$(cat "$W/ran.harbor" 2>/dev/null)
if [[ $ran == "helper: harbor run "*" -a terminus-2 "* && $ran != *direct:* ]]; then echo "ok   terminus-2 runs through the host egress helper"; else echo "FAIL terminus-2 did not run through the host egress helper: ${ran:-$out}"; fail=1; fi
exit $fail
