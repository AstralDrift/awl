#!/bin/bash
# scripts/changelog.py loses no entry and changes no released section, in a scratch repository.
# Usage: tests/changelog_test.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC2046 # one name per word
unset $(git rev-parse --local-env-vars) # under a hook they name the repository that is pushed
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
rc=0
mkdir "$T/scripts" "$T/changelog" && cp "$HERE/../scripts/changelog.py" "$T/scripts/" && cd "$T" || exit 2
git init -q . && git -c user.name=t -c user.email=t@t -c core.hooksPath=/dev/null commit -q --allow-empty -m t && git tag v0.1.0 || exit 2
echo "about" >changelog/README.md
run() { python3 -B scripts/changelog.py "$1" 2>&1; }
same() { # same NAME WANT GOT
  if [ "$2" = "$3" ]; then echo "ok  $1"; else echo "FAIL $1: got: $3"; rc=1; fi
}
refuses() { # refuses NAME ARG TEXT: exit 1, says TEXT, and no file differs
  local out st before
  before=$(cat CHANGELOG.md changelog/*)
  out=$(run "$2")
  st=$?
  case "$st $out" in "1 "*"$3"*) ;; *) echo "FAIL $1: exit $st: $out"; rc=1; return ;; esac
  same "$1" "$before" "$(cat CHANGELOG.md changelog/*)"
}
old=$'## v0.1.0 (2026-01-01)\n\n- Old.'
printf '# Changelog\n\n## Unreleased\n\n- Waiting.\n  More.\n\n%s\n' "$old" >CHANGELOG.md
printf -- '- From b.\n' >changelog/b.md
printf -- '- From a.\n  Its second line.\n- Also a.' >changelog/a.md # no newline at the end
refuses "a version that has its tag" v0.1.0 "has its tag"
echo "## A heading" >changelog/c.md
refuses "a file that starts with a heading" --check "changelog/c.md: want"
refuses "a release with a file that cannot go in" v0.2.0 "changelog/c.md: want"
printf -- '- One.\nNot indented.\n' >changelog/c.md
refuses "a line at the left margin" --check "changelog/c.md: line 2"
rm changelog/c.md && echo "- x" >changelog/c.txt
refuses "a file that is not Markdown" --check "changelog/c.txt: want a file NAME.md"
rm changelog/c.txt
run --check >/dev/null
same "entries pass" 0 $?
run v0.2.0 >/dev/null
two=$'- Waiting.\n  More.\n- From a.\n  Its second line.\n- Also a.\n- From b.'
same "a new version holds every entry" $'# Changelog\n\n## Unreleased\n\n## v0.2.0\n\n'"$two"$'\n\n'"$old" "$(cat CHANGELOG.md)"
same "the files are gone, the README stays" "changelog/README.md" "$(ls changelog/*)"
refuses "nothing to move" v0.2.0 "nothing to move"
echo "- Late." >changelog/late.md
run v0.2.0 >/dev/null
same "a late entry joins its version" $'# Changelog\n\n## Unreleased\n\n## v0.2.0\n\n- Late.\n'"$two"$'\n\n'"$old" "$(cat CHANGELOG.md)"
[ $rc = 0 ] && echo "CHANGELOG TEST PASS"
exit $rc
