#!/bin/bash
# See what a person would see: awl's real TUI in a tmux pane against the fake model server.
# Usage: tests/screen.sh TURNS.json [KEYS...]
#   TURNS.json  the model's replies in order (format: the top of tests/fake_sse.py)
#   KEYS        each argument goes to `tmux send-keys` as it is: 'fix the bug' Enter, C-c, Escape, /help Enter.
#               wait:2.5 waits that many seconds (the default is 1 s after each key).
# Prints the screen after the last key, then each request awl sent (one JSON line per request).
# AWL=path picks the binary (default zig-out/bin/awl); COLS and ROWS size the pane (100x30);
# DIR=path is the project awl starts in (default: an empty scratch folder).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
AWL=$(realpath "${AWL:-$HERE/../zig-out/bin/awl}")
[ $# -ge 1 ] && [ -f "$1" ] || { sed -n '2,10p' "$0"; exit 2; }
command -v tmux >/dev/null || { echo "FAIL tmux is not installed"; exit 2; }
W=$(mktemp -d)
S=awl-screen-$$
trap 'tmux kill-session -t "$S" 2>/dev/null; stop; rm -rf "$W"' EXIT
. "$HERE/lib.sh"
serve "$1"
shift
dir=${DIR:-$W/proj}
mkdir -p "$dir"
tmux new-session -d -s "$S" -x "${COLS:-100}" -y "${ROWS:-30}" -c "$dir" \
  "env -u NO_COLOR AWL_URL=$AWL_URL XDG_STATE_HOME=$W/state XDG_CONFIG_HOME=/nonexistent '$AWL'"
sleep 0.5
for k in "$@"; do
  case $k in
  wait:*) sleep "${k#wait:}" ;;
  *) tmux send-keys -t "$S" "$k" && sleep 1 ;;
  esac
done
echo "--- screen"
tmux capture-pane -p -t "$S" || echo "FAIL awl is not running (it exited or did not start)"
echo "--- requests"
cat "$LOG"
