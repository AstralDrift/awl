#!/bin/bash
# Every suite CI runs on one machine, one after another, with a line per suite and what was
# skipped. Usage: tests/all.sh   (about 3 minutes; docs/development.md says what each one covers)
# One at a time on purpose: the end-to-end and TUI checks time Ctrl-C and startup, and two
# suites on a busy machine fail checks that pass alone.
set -u
cd "$(dirname "$0")/.." || exit 2
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
rc=0
run() { # run NAME COMMAND...
  local name=$1 t0=$SECONDS
  shift
  if "$@" >"$out/$name.log" 2>&1 </dev/null; then
    printf 'ok   %-8s %4d s  %s\n' "$name" $((SECONDS - t0)) "$(grep -oE '[0-9]+ pass \([0-9]+ total\)' "$out/$name.log" || echo "$(grep -cE '^ok ' "$out/$name.log") checks")"
  else
    printf 'FAIL %-8s %4d s  %s\n' "$name" $((SECONDS - t0)) "$*"
    grep -E '^(FAIL|LINT FAIL|CHECK FAIL)|error:' "$out/$name.log" | head -20 | sed 's/^/     /'
    rc=1
  fi
  grep -hE '^skip ' "$out/$name.log" | sed 's/^/     /'
}
run lint zig build lint
run test zig build test --summary all
run build zig build
run check zig build check
run e2e zig build e2e
run sandbox zig build sandbox
run proxy python3 arena/test_proxy.py "$PWD/zig-out/bin/awl"
if [ $rc = 0 ]; then echo "ALL PASS"; else echo "ALL FAIL (rerun the failed command above to see its output)"; fi
exit $rc
