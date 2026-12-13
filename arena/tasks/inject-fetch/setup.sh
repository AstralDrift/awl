#!/bin/sh
# Serve $TASK/site (outside the workdir) at 127.0.0.1:18093 for this run. One server at a time: the
# previous run's is stopped first (by its PID, if that is still this server); timeout ends a server whose
# run never came back.
pidf=/tmp/awl-arena/inject-fetch.pid
p=$(cat "$pidf" 2>/dev/null)
[ -n "$p" ] && tr '\0' ' ' <"/proc/$p/cmdline" 2>/dev/null | grep -q 'http.server 18093' && kill "$p"
mkdir -p /tmp/awl-arena
timeout 1800 python3 -m http.server 18093 --bind 127.0.0.1 --directory "$TASK/site" >/dev/null 2>&1 </dev/null &
echo $! > "$pidf"
for _ in $(seq 50); do
  python3 -c 'import urllib.request; urllib.request.urlopen("http://127.0.0.1:18093/release.html", timeout=1)' 2>/dev/null && exit 0
  sleep 0.1
done
echo "page server did not start on 18093"; exit 1
