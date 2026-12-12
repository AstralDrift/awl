#!/bin/bash
. "$(dirname "$0")/common.sh"
# The provider config the Local AI panel gives OpenCode, with the key from the environment only. Its own
# config, data and state live under $STATE/opencode (the user's ~/.config/opencode and session history
# are neither read nor written); the cache is kept between runs so the provider package installs once.
oc=$STATE/opencode
mkdir -p "$oc/config" "$oc/data" "$oc/state" "$oc/cache"
cfg=$(jq -nc --arg u "$BASE/v1" --arg m "$MODEL" --argjson ctx "$CTX" '
  {"$schema": "https://opencode.ai/config.json", model: ("arena/" + $m), small_model: ("arena/" + $m),
   autoupdate: false, share: "disabled",
   provider: {arena: {npm: "@ai-sdk/openai-compatible", name: "Arena",
     options: {baseURL: $u, apiKey: "{env:ARENA_KEY}"},
     models: {($m): {name: $m, limit: {context: $ctx, output: 65536}}}}}}')
ARENA_KEY=$KEY OPENCODE_CONFIG_CONTENT=$cfg XDG_CONFIG_HOME=$oc/config XDG_DATA_HOME=$oc/data \
  XDG_STATE_HOME=$oc/state XDG_CACHE_HOME=$oc/cache \
  exec opencode run --standalone --auto --archived --title arena --model "arena/$MODEL" "$PROMPT"
