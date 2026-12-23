#!/bin/bash
# tests/attribution.sh rejects what it says it rejects: each case below is a throwaway repository
# holding one thing GitHub would count as a contributor or a credit. Usage: tests/attribution_test.sh
set -u
# shellcheck disable=SC2046 # under a hook GIT_DIR names the real repository: the cases would commit there
unset $(git rev-parse --local-env-vars)
# nor do the settings of whoever runs this: a global core.hooksPath or commit signing would decide the result
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
HERE=$(cd "$(dirname "$0")" && pwd)
OWN_NAME=AstralDrift
OWN_MAIL=$(sed -n "s/^OWN='AstralDrift <\(.*\)>'$/\1/p" "$HERE/attribution.sh")
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
rc=0
repo() { # a fresh repository with one clean commit, the check installed, cwd inside it
  rm -rf "$T/r" && git init -q "$T/r" && cd "$T/r" || exit 2
  git config user.name "$OWN_NAME" && git config user.email "$OWN_MAIL"
  mkdir tests && cp "$HERE"/{attribution,push_check}.sh tests/ && git add tests && git commit -qm "start" && tests/attribution.sh --install >/dev/null
}
expect() { # expect pass|fail NAME [TEXT the output must hold]: runs the whole-history check as CI does
  local out
  out=$(CI=true tests/attribution.sh 2>&1)
  local got=$?
  if { [ "$1" = pass ] && [ $got = 0 ]; } || { [ "$1" = fail ] && [ $got != 0 ] && case "$out" in *"${3:-}"*) true ;; *) false ;; esac; }; then
    echo "ok  $2"
  else
    echo "FAIL $2: exit $got, output: $out"
    rc=1
  fi
}
plain() { git -c core.hooksPath=/dev/null commit -q --allow-empty "$@"; } # as a clone without the hooks would

repo
expect pass "a history of the project's own commits passes"

repo
plain -m "feat" --author "Someone Else <someone@example.com>"
expect fail "another author is rejected" "is authored by 'Someone Else <someone@example.com>'"

repo
GIT_COMMITTER_NAME=Bot GIT_COMMITTER_EMAIL=bot@example.com plain -m "feat"
expect fail "another committer is rejected" "is committed by 'Bot <bot@example.com>'"

repo
plain -m "feat" -m "Co-Authored-By: Helper <helper@example.com>"
expect fail "a co-author trailer is rejected" "the message credits someone"

repo
plain -m "feat" -m "co-authored-by: Claude <noreply@anthropic.com>"
expect fail "a lower-case co-author trailer is rejected" "the message credits someone"

repo
plain -m "feat" -m "🤖 Generated with [Claude Code](https://claude.com/claude-code)"
expect fail "a generated-with line is rejected" "the message credits someone"

repo
plain -m "feat" -m "Claude-Session: https://claude.ai/code/session_x"
expect fail "a session link is rejected" "the message credits someone"

repo
plain -m "Co-authoring the docs with the team's notes, no trailer"
expect pass "the words in prose, not as a trailer, pass"

repo
GIT_COMMITTER_NAME=Tagger GIT_COMMITTER_EMAIL=t@example.com git tag -a v9 -m v9
expect fail "another tagger is rejected" "tag v9 is tagged by 'Tagger <t@example.com>'"

# the hooks stop it before it is history
repo
if git commit -q --allow-empty -m "feat" -m "Co-Authored-By: Helper <helper@example.com>" 2>/dev/null; then echo "FAIL commit-msg hook let a co-author trailer through"; rc=1; else echo "ok  the commit-msg hook refuses a co-author trailer"; fi
if git -c user.name="Real Name" commit -q --allow-empty -m "feat" 2>/dev/null; then echo "FAIL commit-msg hook let another identity commit"; rc=1; else echo "ok  the commit-msg hook refuses another identity"; fi
if [ "$(git rev-list --count HEAD)" = 1 ]; then echo "ok  neither refused commit exists"; else echo "FAIL a refused commit exists"; rc=1; fi
if git commit -q --allow-empty -m "fine"; then echo "ok  the commit-msg hook lets a clean commit through"; else echo "FAIL clean commit refused"; rc=1; fi
git init -q --bare "$T/remote.git"
plain -m "feat" --author "Someone Else <someone@example.com>"
if git push -q "$T/remote.git" HEAD:refs/heads/main 2>/dev/null; then echo "FAIL pre-push hook let another author through"; rc=1; else echo "ok  the pre-push hook refuses a push holding another author"; fi
if [ -z "$(git -C "$T/remote.git" for-each-ref)" ]; then echo "ok  nothing reached the remote"; else echo "FAIL the remote has refs"; rc=1; fi
if git reset -q --hard HEAD~1 && git push -q "$T/remote.git" HEAD:refs/heads/main 2>/dev/null; then echo "ok  the pre-push hook lets a clean push through"; else echo "FAIL clean push refused"; rc=1; fi

# the installed hook works on a branch that does not hold the script (an older branch, a worktree)
repo
git rm -q -r tests && git commit -qm "a branch without the script" && git init -q --bare "$T/remote2.git"
if git push -q "$T/remote2.git" HEAD:refs/heads/main 2>/dev/null; then echo "ok  the pre-push hook works where the branch has no tests/attribution.sh"; else echo "FAIL push refused on a branch without the script"; rc=1; fi

# outside CI, a clone without the hooks fails the check
repo
rm "$(git rev-parse --git-common-dir)/hooks/commit-msg"
if out=$(CI='' tests/attribution.sh 2>&1); then
  echo "FAIL a clone without the hooks passed"
  rc=1
else
  case "$out" in *"run tests/attribution.sh --install"*) echo "ok  a clone without the hooks fails and says how to install them" ;; *) echo "FAIL wrong message: $out"; rc=1 ;; esac
fi
exit $rc
