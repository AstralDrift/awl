# shellcheck shell=bash
# Sourced by run_one.sh, probe.sh and judge.sh: the environment every replicate, probe and judge
# call gets. A scratch HOME and XDG dirs (no ~/.claude settings or memory, no ~/.agents/skills, no
# global AGENTS.md: the clones live under /tmp, outside the home directory), the pinned tools by
# their install paths, and nothing else from the caller's environment.
MISE=/home/astraldrift/.local/share/mise/installs
TOOLS=$MISE/zig/0.16.0/bin:$MISE/hyperfine/2.0.0/.mise-bins:$MISE/shellcheck/0.11.0/shellcheck-v0.11.0:$MISE/actionlint/1.7.12:$MISE/ruff/0.17.1/.mise-bins
export CLAUDE=/usr/bin/claude
export AGENT_MODEL=claude-opus-5-5
export JUDGE_MODEL=claude-sonnet-5-5
clean_env() { # clean_env HOME_DIR [VAR=value...] -- command...
  local h=$1
  shift
  local extra=()
  while [ "$1" != -- ]; do extra+=("$1") && shift; done
  shift
  env -i HOME="$h" XDG_CONFIG_HOME="$h/.config" XDG_CACHE_HOME="$h/.cache" XDG_STATE_HOME="$h/.state" \
    XDG_DATA_HOME="$h/.data" PATH="$TOOLS:/usr/local/bin:/usr/bin:/bin" TERM=dumb LANG=C.UTF-8 "${extra[@]}" "$@"
}
# The login: the access token only, in the environment of the claude process and nowhere on disk.
# claude does not pass it to the commands it runs (checked: `env` inside a run does not list it).
token() { python3 -c 'import json,os;print(json.load(open(os.path.expanduser("~/.claude/.credentials.json")))["claudeAiOauth"]["accessToken"])'; }
