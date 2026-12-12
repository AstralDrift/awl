#!/bin/bash
# tests/textlint.py rejects what it says it rejects: each case is a throwaway tree holding one
# stale or oversized piece of text. Usage: tests/textlint_test.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
rc=0
tree() { # a small tree every rule passes on, cwd inside it
  rm -rf "$T/r" && mkdir -p "$T/r/src" "$T/r/docs" "$T/r/tests" && cd "$T/r" || exit 2
  printf 'const k = sys.getenv("AWL_URL");\nconst n = num("AWL_CTX", u32, 0);\n' >src/main.zig
  printf 'b.step("test", "Unit tests");\nb.step("lint", "Lint");\n' >build.zig
  echo '- Commit or push only when the user asks.' >AGENTS.md
  # shellcheck disable=SC2016 # the backticks are markdown
  printf 'Set `AWL_URL` and `AWL_CTX`, run `zig build test`. See `src/main.zig:1` and [the guide](docs/guide.md).\n' >README.md
  echo 'Back to [the README](../README.md#top).' >docs/guide.md
  printf 'o.add("{\\"version\\":1,\\"steps\\":");\n' >src/summary.zig
  # shellcheck disable=SC2016
  printf '# Embedding\n\n## Run summary\n\n| Field | Meaning |\n|---|---|\n| `version` | 1 |\n| `steps` | replies |\n\n## Next\n\n`other`\n' >docs/embedding.md
}
expect() { # expect pass|fail NAME [TEXT the output must hold]
  local out got
  out=$(python3 "$HERE/textlint.py" 2>&1)
  got=$?
  if { [ "$1" = pass ] && [ $got = 0 ]; } || { [ "$1" = fail ] && [ $got != 0 ] && case "$out" in *"${3:-}"*) true ;; *) false ;; esac; }; then
    echo "ok  $2"
  else
    echo "FAIL $2: exit $got, output: $out"
    rc=1
  fi
}

tree
expect pass "a tree whose text matches it passes"

tree
head -c 401 /dev/zero | tr '\0' 'x' >AGENTS.md
expect fail "an AGENTS.md over the cap is rejected" "AGENTS.md is 401 B, over the 400 B cap"

tree
head -c 400 /dev/zero | tr '\0' 'x' >AGENTS.md
expect pass "an AGENTS.md at the cap passes"

tree
# shellcheck disable=SC2016
echo 'The loop lives in `src/gone.zig`.' >PLAN.md
expect fail "a path to a file that is gone is rejected" 'PLAN.md names `src/gone.zig`, which does not exist'

tree
echo 'See [setup](setup.md).' >>docs/guide.md
expect fail "a relative link to nothing is rejected" "docs/guide.md links to setup.md, which does not exist"

tree
# shellcheck disable=SC2016
echo 'Set `AWL_COMPACT=summary` for the old path.' >>docs/guide.md
expect fail "a setting src/ does not read is rejected" "docs/guide.md names AWL_COMPACT, which src/ does not read"

tree
# shellcheck disable=SC2016
echo 'Run `zig build bench` first.' >>README.md
expect fail "a build step that does not exist is rejected" 'README.md names `zig build bench`, which build.zig does not define'

tree
# shellcheck disable=SC2016
echo 'Results go to `arena/results/<ts>/` under `arena/results/`; see https://example.com/x.md and `tests/*.sh`.' >>README.md
expect pass "placeholders, globs, web links and run output folders are not paths"

tree
echo 'o.add(",\"duration_ms\":");' >>src/summary.zig
expect fail "a summary field the contract does not name is rejected" 'src/summary.zig writes "duration_ms", which docs/embedding.md'"'"'s Run summary does not name'

tree
# shellcheck disable=SC2016
sed -i 's/^## Next/| `model` | the model |\n\n## Next/' docs/embedding.md
expect fail "a documented summary field the code does not write is rejected" 'lists `model`, which src/summary.zig does not write'

exit $rc
