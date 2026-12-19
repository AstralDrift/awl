#!/bin/bash
# Run a command with GitHub and Hugging Face mapped to loopback.
# terminus-2 and arena harnesses run on the host, so the Harbor compose overlay does not cover them.
# The host /etc/hosts is left alone: harbor dataset download, arena setup and check stay unchanged.
# The model proxy stays on 127.0.0.1. A request to the raw IP is not stopped by this map.
#
#   arena/harbor/host-egress.sh harbor run ...
#   arena/harbor/host-egress.sh arena/adapters/pi.sh ...
set -eu

HOSTS_BLOCK='127.0.0.1 github.com www.github.com api.github.com gist.github.com raw.githubusercontent.com gist.githubusercontent.com objects.githubusercontent.com codeload.github.com huggingface.co www.huggingface.co hf.co cdn-lfs.hf.co cdn-lfs.huggingface.co cas-bridge.xethub.hf.co'

inside() {
  local uid=$1 gid=$2 hosts
  shift 2
  [ "${1:-}" = -- ] && shift
  hosts=$(mktemp)
  cat /etc/hosts >"$hosts"
  printf '%s\n' "$HOSTS_BLOCK" >>"$hosts"
  chmod 644 "$hosts"
  mount --bind "$hosts" /etc/hosts
  rm -f "$hosts"
  if [ "$(id -u)" -eq 0 ] && [ "$uid" -ne 0 ]; then
    exec setpriv --reuid="$uid" --regid="$gid" --init-groups -- "$@"
  fi
  exec "$@"
}

if [ "${1:-}" = --inside ]; then
  shift
  inside "$@"
  exit 0
fi

[ $# -gt 0 ] || { echo "host-egress: need a command" >&2; exit 2; }

uid=$(id -u)
gid=$(id -g)
if [ "$uid" -eq 0 ]; then
  exec unshare -m --propagation private "$0" --inside "$uid" "$gid" -- "$@"
fi
if sudo -n -E true >/dev/null 2>&1; then
  exec sudo -n -E unshare -m --propagation private "$0" --inside "$uid" "$gid" -- "$@"
fi
echo "host-egress: cannot map GitHub and Hugging Face to 127.0.0.1 for this host trial (need a mount namespace)" >&2
exit 2
