#!/bin/bash
# Terminal-Bench 2.0 through Harbor, on the Local AI model.
#
#   arena/tb.sh AGENT [harbor run args...]    AGENT: awl | terminus-2 | mini-swe-agent | pi | opencode | hermes
#   e.g. arena/tb.sh awl -i fix-git           one task
#        arena/tb.sh awl $(arena/tb.sh --subset)
#        arena/tb.sh awl $(arena/tb.sh --dev)       daytime set, <= ~10 min (also --smoke)
#
# - Tasks: arena/results/tb/tb2/terminal-bench (harbor dataset download terminal-bench@2.0).
# - TB_SET k=v,...: sampling the proxy sets on every request (the model card's), so no harness's defaults differ.
# - Every agent talks to the model through one proxy container (awl-tbproxy) on the
#   gateway's Docker network: it adds the gateway key (agents only see "local"), logs
#   tokens per run to results/tb/proxy/RUN.jsonl, and sets the reasoning effort TB_REASONING
#   (default medium) on every request so all agents run the model the same way.
# - RUN, which also starts the job's name (RUN-MMDD-HHMMSS), is AGENT[-TB_TAG] (each arm of an A/B needs a tag):
#   sweep.sh sets TB_TAG to the recipe id. TB_CTX: the window every agent is told (default: the server's).
# - Task containers join that network through a compose overlay (ufw blocks container ->
#   host); terminus-2 runs on the host and uses the proxy's 127.0.0.1 port.
# - The overlay maps GitHub and Hugging Face hosts to 127.0.0.1 so a trial cannot fetch
#   public tests. terminus-2 runs on the host, so harbor/host-egress.sh maps those names
#   to 127.0.0.1 for that harbor run only. harbor dataset download is host-side setup
#   and is not restricted. The model proxy stays on 127.0.0.1.
#   results/tb/egress/JOB.jsonl keeps the hosts this run configured and, for terminus-2, what host-egress.sh then
#   saw on the host; harbor/awl_agent.py writes what it saw in a task container to the trial's egress.json. The first
#   line also has awl's context strategy ("context", from ctx_mode.py). AWL_CTX_MODE with an awl after v0.8.0: exit 2.
# - TB_N: concurrent trials (default 1: the server answers one request at a time, so a second trial only makes
#   both wait and makes times noisy). Keep the total across agents run at once
#   under ~25: each trial gets its own Docker network and the default address pools run out
#   ("all predefined address pools have been fully subnetted"). TB_TASKS: task directory (default 2.0;
#   2.1 is results/tb/tb21/terminal-bench-2-1 via harbor dataset download terminal-bench/terminal-bench-2-1).
# - AWL_TB_DEADLINE=on (awl only): awl gets AWL_DEADLINE, Harbor's agent timeout less 30 s for its teardown (a number
#   N: less N s), so it reports before Harbor kills it; off by default. Tag such a run (TB_TAG=dl) for an A/B.
# - TB_UPSTREAM=test: the kernel repo's test engine instead of the live server (see the branch below).
# - TB_UPSTREAM=openrouter: same, on OpenRouter instead of the local GPU (key in
#   ~/.local/state/awl-arena/openrouter.key). TB_MODEL (default deepseek/deepseek-v4.1-flash-1017),
#   TB_PROVIDER (pin one provider), TB_BUDGET (USD, default 2: the proxy refuses requests past it).
#   Jobs and proxy logs are named AGENT-or[-TB_TAG] so they never mix with local runs.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")
SUBSET="overfull-hbox cobol-modernization fix-git prove-plus-comm log-summary-date-ranges
multi-source-data-merger regex-log query-optimize build-cython-ext sqlite-db-truncate db-wal-recovery
extract-elf gcode-to-text largest-eigenval crack-7z-hash openssl-selfsigned-cert sanitize-git-repo
git-multibranch nginx-request-logging polyglot-c-py"
# Daytime sets (2026-10-27), one trial at a time, 210 s agent cap, <= ~10 min per harness. The server runs one
# request at a time (~45 agent turns in 10 min), so parallel trials only split that budget.
#   --dev   tasks awl lost to pi on 10-23 (pi passed or was 3-4x faster): what to improve
#   --smoke tasks awl solved fastest on 10-23: catches breakage
#   arena/tb.sh AGENT $(arena/tb.sh --dev)   then arena/tb_report.py JOB...
DEV="sqlite-db-truncate regex-log log-summary-date-ranges"
SMOKE="fix-git prove-plus-comm extract-elf db-wal-recovery"
case "${1:-}" in --dev | --smoke)
  [ "$1" = --dev ] && L=$DEV || L=$SMOKE
  for t in $L; do printf -- '-i %s ' "$t"; done; echo '--agent-timeout-multiplier 0.2333 -n 1'; exit 0 ;;
esac
if [ "${1:-}" = --subset ]; then for t in $SUBSET; do printf -- '-i %s ' "$t"; done; echo; exit 0; fi
AGENT=$1
shift
TB=$HERE/results/tb
mkdir -p "$TB/proxy" "$TB/jobs"
docker ps >/dev/null || { echo "tb: Docker does not answer (its reason is above). If awl's model ran this, that is awl's sandbox: run it yourself, in a terminal or with a leading ! at awl's prompt"; exit 2; }
# The first model of a server's list and its window; nothing if the server gives no such list (curl says why it got none).
first_model() { curl -sS -m5 "$@" | python3 -c 'import sys,json; m=json.load(sys.stdin)["data"][0]; print(m["id"], m.get("max_model_len", 0))' 2>/dev/null || true; }
if [ "${TB_UPSTREAM:-local}" = test ]; then
  # The kernel repo's test engine (kl-test-engine, 127.0.0.1:30011) on its own Docker network, never the gateway's.
  # Start it with TE_NETWORK=awl-tb-test. TB_TAG names the engine variant in job/proxy names (default: test).
  PORT=18082 PROXY=awl-tbproxy-test RUN=$AGENT-${TB_TAG:-test} NET=awl-tb-test KEYF=/dev/null
  docker network inspect $NET >/dev/null 2>&1 || docker network create $NET >/dev/null
  read -r MODEL CTX < <(first_model http://127.0.0.1:30011/v1/models) || true # read fails on no line: the next one says so
  [ -n "$MODEL" ] || { echo "tb: no test engine on 127.0.0.1:30011"; exit 2; }
  UPARGS=(--upstream http://kl-test-engine:30000)
elif [ "${TB_UPSTREAM:-local}" = openrouter ]; then
  PORT=18081 PROXY=awl-tbproxy-or RUN=$AGENT-or${TB_TAG:+-$TB_TAG} NET=awl-tb # own network: no local model needed
  docker network inspect $NET >/dev/null 2>&1 || docker network create $NET >/dev/null
  KEYF=$HOME/.local/state/awl-arena/openrouter.key
  [ -s "$KEYF" ] || { echo "tb: no OpenRouter key at $KEYF"; exit 2; }
  MODEL=${TB_MODEL:-deepseek/deepseek-v4.1-flash-1017} CTX=${TB_CTX:-262144}
  UPARGS=(--upstream https://openrouter.ai/api --budget "${TB_BUDGET:-2}" ${TB_PROVIDER:+--provider "$TB_PROVIDER"})
else
  # TB_TAG (sweep.sh sets the recipe) keeps each model's job and proxy log apart.
  PORT=18080 PROXY=awl-tbproxy RUN=$AGENT${TB_TAG:+-$TB_TAG}
  GW=$(docker ps --format '{{.Names}}' | grep -- '-gateway$' | head -1)
  [ -n "$GW" ] || { echo "tb: no Local AI gateway container is running"; exit 2; }
  NET=$(docker inspect "$GW" --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}}{{end}}')
  KEYF=$HOME/.local/state/omarchy/local-ai/gateway.key
  [ -s "$KEYF" ] || { echo "tb: no gateway key at $KEYF"; exit 2; }
  read -r MODEL CTX < <(first_model -H "Authorization: Bearer $(cat "$KEYF")" http://127.0.0.1:12434/v1/models) || true
  [ -n "$MODEL" ] || { echo "tb: the gateway $GW gives no model list on 127.0.0.1:12434. Is the model still loading?"; exit 2; }
  UPARGS=(--upstream "http://$GW:12434")
fi
CTX=${TB_CTX:-$CTX} # the window every agent is told: sweep.sh pins one for all models
# a proxy left from another model sits on that model's network: replace it
docker inspect "$PROXY" --format '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' 2>/dev/null | grep -qw -- "$NET" ||
  docker rm -f "$PROXY" >/dev/null 2>&1 || true
PARGS=(-u /proxy.py "${UPARGS[@]}" --out /out --port "$PORT" --host 0.0.0.0
  --key-file /key --model "$MODEL" --ctx "$CTX" --reasoning "${TB_REASONING:-medium}" ${TB_SET:+--set "$TB_SET"})
# a proxy left by a run that was killed may pin another model, window or effort: replace it, unless a job is using it
have=$(docker inspect "$PROXY" --format '{{join .Args " "}}' 2>/dev/null || true)
if [ -n "$have" ] && [ "$have" != "${PARGS[*]}" ]; then
  if pgrep -f "bin/harbor run" >/dev/null; then
    echo "tb: the proxy of a running job has other settings ($have); wait for that job or use the same settings"
    exit 2
  fi
  docker rm -f "$PROXY" >/dev/null 2>&1 || true
fi
if ! docker ps --format '{{.Names}}' | grep -qx "$PROXY"; then
  docker run -d --rm --name "$PROXY" --network "$NET" -p 127.0.0.1:$PORT:$PORT --user "$(id -u):$(id -g)" \
    -v "$HERE/proxy.py:/proxy.py:ro" -v "$KEYF:/key:ro" -v "$TB/proxy:/out" python:3.13-alpine \
    python3 "${PARGS[@]}" >/dev/null
  sleep 2
fi
PIP=$(docker inspect "$PROXY" --format "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}")
OVERLAY=$TB/net-$NET.yaml
sed "s/@NET@/$NET/" "$HERE/harbor/gateway-net.yaml.in" >"$OVERLAY"
CBASE=http://$PIP:$PORT/run/$RUN # as seen from task containers
HBASE=http://127.0.0.1:$PORT/run/$RUN # as seen from the host
export OPENAI_API_KEY=local
JOB=$RUN-$(date +%m%d-%H%M%S)
ARGS=(-p "${TB_TASKS:-$TB/tb2/terminal-bench}" -o "$TB/jobs" --job-name "$JOB" -n "${TB_N:-1}" -y
  --extra-docker-compose "$OVERLAY")
# The proxy sits on the Local AI gateway's Docker network; left running, it blocks the app from removing that network,
# so the model cannot be restarted ("network ... already exists", 2026-10-27). Stop it when no other job still uses it
# (match the harbor executable, not any shell whose command text mentions "harbor run").
stop_proxy() { pgrep -f "bin/harbor run" >/dev/null || docker stop "$PROXY" >/dev/null 2>&1 || true; }
CONTEXT=null
Z=$(cd "$REPO" && mise where zig) && export PATH="$Z:$PATH"
case $AGENT in
awl|awl-lean)
  # awl-lean: awl built from another checkout (AWL_LEAN_SRC, e.g. a pull request's worktree), for an A/B in one night
  SRC=$REPO; [ "$AGENT" = awl-lean ] && SRC=${AWL_LEAN_SRC:?tb: awl-lean needs AWL_LEAN_SRC, the checkout to build}
  BIN=$TB/awl-$(git -C "$SRC" rev-parse --short HEAD) # frozen copy for this job
  (cd "$SRC" && zig build -Doptimize=ReleaseSmall) && cp "$SRC/zig-out/bin/awl" "$BIN" || exit 2
  CONTEXT=$(python3 "$HERE/ctx_mode.py" "$BIN") || { stop_proxy; exit 2; }
  export AWL_BIN=$BIN AWL_TB_URL=$CBASE AWL_TB_MODEL=$MODEL PYTHONPATH=$REPO AWL_MAX_TOKENS=${TB_MAX_OUT:-65536}
  ARGS+=(-a arena.harbor.awl_agent:Awl) ;;
terminus-2)
  ARGS+=(-a terminus-2 -m "openai/$MODEL" --ak "api_base=$HBASE/v1"
    --ak "model_info={\"max_input_tokens\": $CTX, \"max_output_tokens\": 32768, \"input_cost_per_token\": 0, \"output_cost_per_token\": 0}") ;;
mini-swe-agent)
  export OPENAI_API_BASE=$CBASE/v1 OPENAI_BASE_URL=$CBASE/v1
  export PYTHONPATH=$REPO
  ARGS+=(-a arena.harbor.awl_agent:MiniSweAgentFixed -m "openai/$MODEL") ;;
# pi and opencode get what awl gets: the window, a 65536-token reply cap, a reasoning model at TB_REASONING, the chat
# completions API, and a fixed version (TB_PI_VERSION, TB_OC_VERSION), set in their own model config (harbor/awl_agent.py).
pi)
  export OPENAI_BASE_URL=$CBASE/v1 PYTHONPATH=$REPO TB_AGENT_CTX=$CTX
  ARGS+=(-a arena.harbor.awl_agent:PiFixed -m "openai/$MODEL" --ak model_api=openai-completions
    --ak "thinking=${TB_REASONING:-medium}" --ak "version=${TB_PI_VERSION:-1.10.0}") ;;
opencode)
  export OPENAI_BASE_URL=$CBASE/v1 PYTHONPATH=$REPO TB_AGENT_CTX=$CTX
  ARGS+=(-a arena.harbor.awl_agent:OpenCodeLocal -m "openai/$MODEL" --ak "version=${TB_OC_VERSION:-1.19.6}") ;;
hermes)
  export OPENAI_BASE_URL=$CBASE/v1 PYTHONPATH=$REPO
  ARGS+=(-a arena.harbor.awl_agent:HermesFixed -m "openai/$MODEL") ;;
*) echo "tb: unknown agent $AGENT"; exit 2 ;;
esac
# Not in the job's folder: Harbor takes one that is there for a job to resume. No record only means that the report says unknown.
EGRESS=$TB/egress/$JOB.jsonl
{ mkdir -p "$TB/egress" && printf '{"agent":"%s","configured":[%s],"context":%s}\n' "$AGENT" \
  "$(sed -n 's/^ *- \("[^":]*\):127\.0\.0\.1"$/\1"/p' "$OVERLAY" | paste -sd,)" "$CONTEXT" >"$EGRESS"; } || true
rc=0
if [ "$AGENT" = terminus-2 ]; then
  EGRESS_RECORD=$EGRESS "$HERE/harbor/host-egress.sh" harbor run "${ARGS[@]}" "$@" </dev/null || rc=$?
else
  harbor run "${ARGS[@]}" "$@" </dev/null || rc=$?
fi
stop_proxy
exit $rc
