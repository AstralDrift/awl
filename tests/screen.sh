#!/bin/bash
# See what a person would see: awl's real TUI in a tmux pane against the fake model server.
# Usage: tests/screen.sh TURNS.json [KEYS...]
#   TURNS.json  the model's replies in order (format: the top of tests/fake_sse.py)
#   KEYS        each argument goes to `tmux send-keys` as it is: 'fix the bug' Enter, C-c, Escape, /help Enter.
#               wait:2.5 waits that many seconds (the default is 1 s after each key).
# Prints the screen after the last key, then each request awl sent (one JSON line per request).
# AWL=path picks the binary (default zig-out/bin/awl); COLS and ROWS size the pane (100x30);
# DIR=path is the project awl starts in (default: an empty scratch folder).
# awl runs with an empty HOME and none of the caller's AWL_* settings, in a tmux server of its own:
# with the caller's HOME it read the Omarchy gateway key and sent it to the fake server, and the
# requests printed below carried it (and the caller's own skills) into whatever report quoted them.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
AWL=$(realpath -m "${AWL:-$HERE/../zig-out/bin/awl}")
[ $# -ge 1 ] && [ -f "$1" ] || { sed -n '2,12p' "$0"; exit 2; }
command -v tmux >/dev/null || { echo "FAIL tmux is not installed"; exit 2; }
[ -x "$AWL" ] || { echo "FAIL no awl at $AWL (zig build -Doptimize=ReleaseSmall, or AWL=path)"; exit 2; }
# shellcheck disable=SC2086 # one name per word
unset ${!AWL_@} GOOGLE_CLOUD_PROJECT CLOUDSDK_CORE_PROJECT GOOGLE_CLOUD_LOCATION GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_APPLICATION_CREDENTIALS
W=$(mktemp -d)
S=awl-screen-$$
tm() { tmux -S "$W/tmux" -f /dev/null "$@"; } # its own server: the caller's sessions and tmux.conf stay out of it
. "$HERE/lib.sh"
trap 'tm kill-server 2>/dev/null; stop; rm -rf "$W"' EXIT
serve "$1"
shift
dir=${DIR:-$W/proj}
mkdir -p "$dir" "$W/home"
tm new-session -d -s "$S" -x "${COLS:-100}" -y "${ROWS:-30}" -c "$dir" \
  "env -u NO_COLOR HOME=$W/home AWL_URL=$AWL_URL XDG_STATE_HOME=$W/state XDG_CONFIG_HOME=/nonexistent '$AWL'"
sleep 0.5
for k in "$@"; do
  case $k in
  wait:*) sleep "${k#wait:}" ;;
  *) tm send-keys -t "$S" "$k" && sleep 1 ;;
  esac
done
rc=0
echo "--- screen"
tm capture-pane -p -t "$S" || { echo "FAIL awl is not running (it exited or did not start)"; rc=1; }
echo "--- requests"
cat "$LOG"
exit $rc
