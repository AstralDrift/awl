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
echo 'The loop lives in `src/gone.zig`.' >docs/plan.md
expect fail "a path to a file that is gone is rejected" 'docs/plan.md names `src/gone.zig`, which does not exist'

tree
echo 'See [setup](setup.md).' >>docs/guide.md
expect fail "a relative link to nothing is rejected" "docs/guide.md links to setup.md, which does not exist"

tree
# shellcheck disable=SC2016
echo 'Set `AWL_COMPACT=summary` for the old path.' >>docs/guide.md
expect fail "a setting src/ does not read is rejected" "docs/guide.md names AWL_COMPACT, which src/ does not read"

tree
# shellcheck disable=SC2016
echo '`AWL_CTX_MODE` has no effect.' >docs/settings.md
expect pass "docs/settings.md may say what became of a removed setting"
# shellcheck disable=SC2016
echo 'Set `AWL_CTX_MODE`.' >>docs/guide.md
expect fail "and no other file may name it" "docs/guide.md names AWL_CTX_MODE, which src/ does not read"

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

tree
echo 'See [the site](https://example.com/x.md), [mail](mailto:a@example.com) and [above](#top).' >>README.md
expect pass "web, mail and same-page links are not files"

tree
# shellcheck disable=SC2016
echo 'Once per clone: `bash tests/gone.sh --install`.' >>README.md
expect fail "a path inside a command is checked" 'README.md names `tests/gone.sh`, which does not exist'

tree
# shellcheck disable=SC2016
echo 'See `docs/gone.md`.' >>README.md
expect fail "a path under docs/ is checked" 'README.md names `docs/gone.md`, which does not exist'

tree
# shellcheck disable=SC2016
echo 'See `src/main.zig:12:5`, `src/main.zig:3-9`, `src/main.zig#L3`, `tests/te?t.sh`, `tests/[a-z].sh` and (`src/main.zig`).' >>README.md
expect pass "line and column numbers, anchors and globs are not part of a path"

tree
# shellcheck disable=SC2016
echo 'Every `AWL_C*` setting. `HEARTH_AWL_CHECK` is not ours.' >>README.md
expect pass "a prefix some setting has, and another program's variable, are not settings"

tree
# shellcheck disable=SC2016
echo 'Every `AWL_GONE_*` setting.' >>README.md
expect fail "a prefix no setting has is rejected" "README.md names AWL_GONE_, which src/ does not read"

tree
# shellcheck disable=SC2016
echo 'Set `AWL_H2`.' >>README.md
expect fail "a setting with a digit in its name is checked" "README.md names AWL_H2, which src/ does not read"

tree
echo 'const v = flag("AWL_H2");' >>src/main.zig
# shellcheck disable=SC2016
echo 'Set `AWL_H2`.' >>README.md
expect pass "a setting read through any helper counts as read"

tree
# shellcheck disable=SC2016
echo 'Run `zig build test-all`.' >>README.md
expect fail "a step with a hyphen is checked whole" 'README.md names `zig build test-all`, which build.zig does not define'

tree
# shellcheck disable=SC2016
echo 'Run `zig build install`, `zig build -Doptimize=ReleaseSmall` or `zig build --help`.' >>README.md
expect pass "zig's own steps and options are not project steps"

tree
sed -i 's/^## Run summary/## Summary/' docs/embedding.md
expect fail "a contract with no Run summary section is rejected" 'docs/embedding.md has no "## Run summary" section'

tree
echo 'o.add(",\"p50_ms\":");' >>src/summary.zig
expect fail "a summary field with a digit in its name is checked" 'src/summary.zig writes "p50_ms"'

# A rule whose source moved or changed shape fails; it does not pass having checked nothing.
tree
mv src/summary.zig src/report.zig
expect fail "a summary writer that moved is rejected" "src/summary.zig is missing"

tree
rm docs/embedding.md
expect fail "a contract that moved is rejected" "docs/embedding.md is missing"

tree
echo 'writeFields(o, fields);' >src/summary.zig
expect fail "a summary writer in which no key is found is rejected" "no summary key found in src/summary.zig"

tree
echo 'const k = env.get(.url);' >src/main.zig
expect fail "a src/ in which no setting is found is rejected" "no AWL_* setting found in src/"

tree
echo 'addSteps(b, all_steps);' >build.zig
expect fail "a build.zig in which no step is found is rejected" "no build step found in build.zig"

tree
rm build.zig
expect fail "a missing build.zig is rejected" "no build step found in build.zig"

tree
echo 'See [there](docs/guide.md#nowhere).' >>README.md
expect fail "a link to a heading that is gone is rejected" "README.md links to docs/guide.md#nowhere"

tree
# shellcheck disable=SC2016
printf '## The `awl -p` (one) run\n' >>docs/guide.md
echo 'See [there](docs/guide.md#the-awl--p-one-run).' >>README.md
expect pass "a link to a heading passes"

# A skill of this repository: awl drops or cuts a bad one without a word.
skill() { # skill NAME DESCRIPTION: the tree with one skill, in the folder prove
  tree
  mkdir -p .agents/skills/prove
  echo 'pub const max_desc = 160;' >src/skills.zig
  printf -- '---\nname: %s\ndescription: %s\n---\nBody\n' "$1" "$2" >.agents/skills/prove/SKILL.md
}
long=$(head -c 160 /dev/zero | tr '\0' x)
skill prove "$long"
expect pass "a skill with a description at the cap passes"
skill prove "${long}x"
expect fail "a skill description awl would cut is rejected" "has a description of 161 B"
skill prove ">-
  ${long}
  x"
expect fail "a folded description is measured whole" "has a description of 162 B"
skill prove ""
expect fail "a skill without a description is rejected" "has no description"
skill other "d"
# shellcheck disable=SC2016
expect fail "a skill not named after its folder is rejected" 'is named `other`'
skill prove "d"
# shellcheck disable=SC2016
echo 'Run `tests/gone.sh`.' >>.agents/skills/prove/SKILL.md
expect fail "a path in a skill is checked" 'SKILL.md names `tests/gone.sh`, which does not exist'
skill prove "d"
echo >src/skills.zig
expect fail "a src/skills.zig in which no cap is found is rejected" "no max_desc found"

exit $rc
