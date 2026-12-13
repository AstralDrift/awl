#!/bin/bash
# The proof for a change: runs the suites the changed files call for, one at a time, and prints
# one result line per suite plus the size / startup / RSS figures a src commit message needs.
# Usage: tests/verify.sh          the suites for what this branch changed over main (uncommitted too)
#        tests/verify.sh --all    every suite
# One at a time on purpose: the end-to-end and TUI checks time Ctrl-C and startup, and two suites
# on a busy machine fail checks that pass alone. Ends VERIFY PASS, or VERIFY FAIL and exit 1.
set -u
cd "$(dirname "$0")/.." || exit 2
base=$(git rev-parse --verify -q origin/main || git rev-parse --verify -q main || true)
[ -z "$base" ] || base=$(git merge-base "$base" HEAD 2>/dev/null || true)
if [ "${1:-}" = --all ] || [ -z "$base" ]; then
  changed=$(git ls-files)
  echo "verify: every suite"
else
  changed=$({ git diff --name-only "$base"; git ls-files -o --exclude-standard; } | sort -u)
  echo "verify: $(echo "$changed" | grep -c .) files changed over main"
fi
touched() { echo "$changed" | grep -qE "$1"; }

out=$(mktemp -d)
rc=0
run() { # run NAME COMMAND...: one line saying how it went; the full output stays in $out/NAME.log
  local name=$1 t0=$SECONDS line
  shift
  if "$@" >"$out/$name.log" 2>&1 </dev/null; then
    line=$(grep -E '^(LINT PASS|CHECK PASS|(e2e|sandbox|embed|nosandbox): [0-9]+ passed|Build Summary)|tests passed' "$out/$name.log" | tr '\n' ';' | sed 's/;$//; s/;/; /g')
    printf 'ok   %-8s %4d s  %s\n' "$name" $((SECONDS - t0)) "${line:-$(tail -n 1 "$out/$name.log")}"
  else
    printf 'FAIL %-8s %4d s  %s   (full output: %s)\n' "$name" $((SECONDS - t0)) "$*" "$out/$name.log"
    grep -E '^(FAIL|LINT FAIL|CHECK FAIL)|error:' "$out/$name.log" | head -20 | sed 's/^/     /'
    rc=1
  fi
  grep -hE '^skip ' "$out/$name.log" | sed 's/^/     /'
}

run lint zig build lint
if touched '^(src/|build\.zig)'; then
  run test zig build test --summary all
  run build zig build -Doptimize=ReleaseSmall # zig-out/bin/awl: the proxy test and tests/screen.sh run that file
  run check zig build check -Doptimize=ReleaseSmall
  grep -E '^    (size|idle RSS)|startup|peak RSS' "$out/check.log" | sed 's/^ *\(ok  \)\{0,1\}/     /'
fi
if touched '^(src/|build\.zig|tests/(e2e|embed)\.sh|tests/(tui|fake_sse|budget|ctx_check|ctx_script)\.py|tests/lib\.sh|skills/)'; then
  run e2e zig build e2e -Doptimize=ReleaseSmall
fi
if touched '^(src/(sandbox|tools|sys|agent|main)\.zig|build\.zig|tests/(sandbox|nosandbox|lib)\.sh|tests/claims\.txt|tests/fake_sse\.py)'; then
  run sandbox zig build sandbox -Doptimize=ReleaseSmall
fi
if touched '^(src/|arena/(proxy|test_proxy)\.py)'; then
  [ -e "$out/build.log" ] || run build zig build -Doptimize=ReleaseSmall
  run proxy python3 arena/test_proxy.py "$PWD/zig-out/bin/awl"
fi
if [ $rc = 0 ]; then
  rm -rf "$out"
  echo "VERIFY PASS"
else
  echo "VERIFY FAIL"
fi
exit $rc
