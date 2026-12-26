#!/bin/bash
. "$(dirname "$0")/common.sh"
# The provider config the Local AI panel gives OpenCode, with the key from the environment only. Its own
# config, data and state live under $STATE/opencode (the user's ~/.config/opencode and session history
# are neither read nor written). Under run.py $STATE is new for every run, so the cache starts empty each time.
# Runs opencode 1.x (opencode-ai, tried with 1.19.6) and 2.x (@opencode/cli, tried with 2.5.1 and 2.6.7) with the
# flags both have. 2.x needs no --standalone: it joins a background service only if one is registered under its state
# directory, and this one is the run's own (2.0.0 starts one there, which run.py ends with the run). --archived only
# hides a session from 2.x's lists. --title saves the request for a title.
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
  exec opencode run --auto --title arena --model "arena/$MODEL" "$PROMPT"
