#!/bin/bash
# awl's suites in an Arch Linux container, as an ordinary user. Needs Docker, a built awl and Zig.
# Usage: tests/arch.sh PART [path/to/zig's folder]
#   core  unit tests, end-to-end, embedder contract    tui  the TUI's checks    sandbox  the sandbox suites
# The container is privileged, as bubblewrap must work in it. The checkout is mounted read-only: the suites run on a copy.
set -eu
PART=${1:-}
case $PART in core | tui | sandbox) ;; *) echo "arch: no part '$PART' (core, tui, sandbox)" >&2; exit 2 ;; esac
HERE=$(cd "$(dirname "$0")/.." && pwd -P)
ZIG=$(realpath "${2:-$(dirname "$(realpath "$(command -v zig)")")}")
[ -x "$HERE/zig-out/bin/awl" ] || { echo "arch: no zig-out/bin/awl: run zig build -Doptimize=ReleaseSmall" >&2; exit 2; }

# /home is a volume, so on the host's own file system as a home is; /tmp is in memory, as on Arch
exec docker run --rm --init --privileged --add-host awl-e2e.test:127.0.0.1 --tmpfs /tmp:exec,mode=1777 \
  -v /home -v "$HERE":/src:ro -v "$ZIG":/opt/zig:ro -e CI=true -e LANG=C.UTF-8 -e PART="$PART" archlinux:latest bash -euc '
  pkgs="bubblewrap python git ripgrep fd util-linux curl iproute2 procps-ng tmux diffutils openssl poppler"
  [ "$PART" != core ] || pkgs="$pkgs npm" # npx, for an MCP check
  [ "$PART" != sandbox ] || pkgs="$pkgs rust go npm" # it builds with each, and with zig
  for try in 1 2 3; do
    pacman -Syu --noconfirm --needed $pkgs >/tmp/pacman.log 2>&1 && break
    [ $try != 3 ] || { tail -n 20 /tmp/pacman.log; echo "arch: the packages could not be installed"; exit 1; }
    sleep 20
  done
  # the image has these without the capabilities they need, so no user could have a namespace with a second user
  setcap cap_setuid+ep /usr/bin/newuidmap
  setcap cap_setgid+ep /usr/bin/newgidmap
  useradd -m tester
  u=$(id -u tester)
  mkdir -p /run/user/$u /home/tester/awl
  tar -C /src --exclude=./.zig-cache -cf - . | tar -C /home/tester/awl -xf -
  chown -R tester: /run/user/$u /home/tester
  cd /home/tester/awl
  export PATH=/opt/zig:$PATH
  case $PART in
    core) run="zig build test && bash tests/e2e.sh zig-out/bin/awl core && bash tests/embed.sh zig-out/bin/awl" ;;
    tui) run="bash tests/e2e.sh zig-out/bin/awl tui" ;;
    sandbox) run="bash tests/sandbox.sh zig-out/bin/awl && bash tests/nosandbox.sh zig-out/bin/awl" ;;
  esac
  exec su tester -c "PATH=$PATH; $run"
'
