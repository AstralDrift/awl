#!/bin/bash
# The proof for a change: runs the suites the changed files call for, one at a time, and prints
# one result line per suite plus the size / startup / RSS figures.
# Usage: tests/verify.sh          the suites for what this branch changed over main (uncommitted too)
#        tests/verify.sh --all    every suite, the lint self-test too (not CI's arena/test_night.sh)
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
  changed=$({ git diff --no-renames --name-only "$base"; git ls-files -o --exclude-standard; } | sort -u)
  echo "verify: $(echo "$changed" | grep -c .) files changed over main"
fi
# A script that starts, sources or imports a changed file of tests/ counts as changed too: a suite runs for each
# of its helpers, and no helper is listed below.
uses() { # uses BEFORE PATHSPEC...: the scripts there with one of $names in quotes, BEFORE in front of it, or an import of it
  local mods=${names//.py/}
  git grep --no-color --untracked -lE "$1($names)[\"']|(^|[\"';]) *(import ([A-Za-z0-9_., ]*[, ])?($mods)|from ($mods) import)\b" -- "${@:2}"
}
new=$changed
while names=$(echo "$new" | sed -nE 's,^tests/([^/]+\.(py|sh))$,\1,p' | paste -sd'|') && [ -n "$names" ]; do
  new=$({ uses "[\"'/]" 'tests/*.sh' 'tests/*.py'; uses tests/ 'arena/*.py'; } | grep -vxF "$changed")
  changed+=$'\n'$new
done
touched() { echo "$changed" | grep -qE "$1"; }

out=$(mktemp -d)
rc=0
run() { # run NAME COMMAND...: one line saying how it went; the full output stays in $out/NAME.log
  local name=$1 t0=$SECONDS line
  shift
  if "$@" >"$out/$name.log" 2>&1 </dev/null; then
    line=$(grep -E '^(LINT PASS|CHECK PASS|TEST REPORT PASS|(e2e|sandbox|embed|nosandbox): [0-9]+ passed|Build Summary)|tests passed|^PUSH CHECK TEST PASS' "$out/$name.log" | tr '\n' ';' | sed 's/;$//; s/;/; /g')
    printf 'ok   %-8s %4d s  %s\n' "$name" $((SECONDS - t0)) "${line:-$(tail -n 1 "$out/$name.log")}"
  else
    printf 'FAIL %-8s %4d s  %s   (full output: %s)\n' "$name" $((SECONDS - t0)) "$*" "$out/$name.log"
    grep -E '^(FAIL|LINT FAIL|CHECK FAIL)|error:' "$out/$name.log" | head -20 | sed 's/^/     /'
    rc=1
  fi
  grep -hE '^skip ' "$out/$name.log" | sed 's/^/     /'
}

if [ "${1:-}" = --all ]; then
  run lint env AWL_LINT_TEST=1 zig build lint # without its self-test, which is the next line
  run lintself bash tests/lint_test.sh
else
  run lint zig build lint # runs the self-test when the lint files changed
fi
# mise.toml pins the Zig version: a change to it is a change to every build
if touched '^(src/|build\.zig|mise\.toml|tests/(runner\.zig|system_tests\.txt|test_report\.py)$)'; then
  run test zig build test --summary all
  run report zig build test-report
  run build zig build -Doptimize=ReleaseSmall # zig-out/bin/awl: the proxy test and tests/screen.sh run that file
  run check zig build check -Doptimize=ReleaseSmall
  grep -E '^    (size|idle RSS)|startup|peak RSS' "$out/check.log" | sed 's/^ *\(ok  \)\{0,1\}/     /'
elif touched '^tests/check\.sh'; then
  run check zig build check -Doptimize=ReleaseSmall
fi
if touched '^(src/|build\.zig|mise\.toml|tests/(e2e|embed)\.sh)'; then
  run e2e zig build e2e -Doptimize=ReleaseSmall
fi
if touched '^(tests/(push_check|push_check_test|attribution)\.sh|\.claude/settings\.json)'; then
  run hooks bash tests/push_check_test.sh
fi
# any src file: the suite takes seconds, and the session view, the skills and the background agents
# it probes live outside the five files this line used to name
if touched '^(src/|build\.zig|mise\.toml|tests/((sandbox|nosandbox)\.sh|claims\.txt))'; then
  run sandbox zig build sandbox -Doptimize=ReleaseSmall
fi
if touched '^(src/|build\.zig|mise\.toml|arena/((proxy|test_proxy)\.py|awl-or\.sh))'; then
  [ -e "$out/build.log" ] || run build zig build -Doptimize=ReleaseSmall
  run proxy python3 arena/test_proxy.py "$PWD/zig-out/bin/awl"
fi
if touched '^arena/(evolve|test_evolve|test_guard|canary|expected|run|report|tb_report|tb|test_tb|ctx_mode|ctx_ab)\.|^arena/(adapters|harbor|tasks)/'; then
  run evolve python3 arena/test_evolve.py
  run guard python3 arena/test_guard.py
  run tbreport python3 arena/test_tb_report.py
  run tbstart bash arena/test_tb.sh
fi
if touched '^arena/((dogfood|test_dogfood)\.sh|proxy\.py)'; then run dogfood bash arena/test_dogfood.sh; fi
if touched '^arena/(gaps/|fleet/|(test_gaps|stats)\.py)'; then
  [ -x zig-out/bin/awl ] || run build zig build -Doptimize=ReleaseSmall
  run gaps python3 arena/test_gaps.py "$PWD/zig-out/bin/awl"
fi
if touched '^arena/(judge/|(test_judge|stats)\.py)'; then run judge python3 arena/test_judge.py; fi
if touched '^(arena/(atif|test_atif)\.py|arena/harbor/awl_agent\.py|tests/e2e\.sh)'; then
  sess=""
  [ -f .zig-cache/atif-e2e-session.jsonl ] && sess=.zig-cache/atif-e2e-session.jsonl
  run atif python3 arena/test_atif.py $sess
fi
for t in stats frontier mine paths; do
  if touched "^arena/($t|test_$t)\.py|^arena/fixtures/"; then run "$t" python3 "arena/test_$t.py"; fi
done
if [ $rc = 0 ]; then
  rm -rf "$out"
  echo "VERIFY PASS"
else
  echo "VERIFY FAIL"
fi
exit $rc
