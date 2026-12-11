# shellcheck shell=bash
# Sourced by the test scripts, which set HERE (this folder) and W (a scratch folder).

# serve SCRIPT [fake_sse.py options]: start a fake model server; sets PORT, LOG and SPID and
# exports AWL_URL. It first stops the server the last serve started, unless `keep` followed it.
serve() {
  stop
  local pf
  pf=$(mktemp "$W/port.XXXXXX")
  LOG=$(mktemp "$W/req.XXXXXX")
  python3 "$HERE/fake_sse.py" "$@" --log "$LOG" >"$pf" &
  SPID=$!
  for _ in $(seq 250); do [ -s "$pf" ] && break; sleep 0.02; done
  PORT=$(cat "$pf")
  [ -n "$PORT" ] || { echo "FAIL fake server did not start for $1"; exit 1; }
  export AWL_URL=http://127.0.0.1:$PORT
}
stop() {
  [ -n "${SPID:-}" ] || return 0
  kill "$SPID" 2>/dev/null
  wait "$SPID" 2>/dev/null
  SPID=
}
# keep: the server just started stays up beside later ones (the script's EXIT trap ends it).
keep() { SPID=; }
