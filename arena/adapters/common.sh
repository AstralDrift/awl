# shellcheck shell=bash disable=SC2034 # sourced; the adapter uses these
# Sourced by adapters. Args: WORKDIR PROMPT_FILE BASE_URL MODEL
# BASE_URL has no /v1 suffix. Config files holding the gateway key live under
# ~/.local/state/awl-arena, never in the repo.
# The settings file of who runs the arena changes no score.
export AWL_SETTINGS=off
WD=$1
# The canary sits in prompt.txt so a leak into a training set is visible. The harness never sees it.
PROMPT=$(grep -v 'AWL CANARY GUID' "$2" || true)
BASE=$3
MODEL=$4
KEY=$(cat "$HOME/.local/state/omarchy/local-ai/gateway.key")
CTX=${ARENA_CTX:-262144}
STATE=$HOME/.local/state/awl-arena
mkdir -p "$STATE"
# ARENA_HOME (set by run.py): an empty home for this run, so no harness reads the user's skills, global
# instructions or settings (awl and pi read ~/.agents/skills). The key comes from the real home; Zig's
# package and build cache stays shared, so a build task does not start cold. STATE moves under
# ARENA_HOME so a concurrent run cannot see this run's sessions, pi config or grok home.
if [ -n "${ARENA_HOME:-}" ]; then
  export ZIG_GLOBAL_CACHE_DIR=${ZIG_GLOBAL_CACHE_DIR:-$HOME/.cache/zig}
  mkdir -p "$ARENA_HOME"
  chmod 700 "$ARENA_HOME"
  printf '[user]\n\tname = arena\n\temail = arena@localhost\n[init]\n\tdefaultBranch = main\n' >"$ARENA_HOME/.gitconfig"
  export HOME=$ARENA_HOME
  STATE=$HOME/.local/state/awl-arena
  mkdir -p "$STATE"
fi
cd "$WD" || exit

pi_models() { # write a pi/omp models.json into $1
  mkdir -p "$1"
  jq -nc --arg u "$BASE/v1" --arg m "$MODEL" --arg k "$KEY" --argjson ctx "$CTX" '
    {providers: {"omarchy-local": {baseUrl: $u, apiKey: $k, api: "openai-completions",
      models: [{id: $m, name: $m, reasoning: true, contextWindow: $ctx, maxTokens: 8192,
        input: ["text"],
        thinkingLevelMap: {minimal: "low", low: "low", medium: "medium", high: "medium", xhigh: "medium", max: null},
        cost: {input: 0, output: 0, cacheRead: 0, cacheWrite: 0},
        compat: {supportsDeveloperRole: false}}]}}}' >"$1/models.json"
}
