#!/bin/bash
# One author. awl's commits, tags and commit messages name the project's own identity and nobody
# else: no other author or committer, no co-author trailer, no "generated with" line, no session
# link. GitHub builds a repository's contributors list from exactly these, and history has to be
# rewritten to take a name back out, so the check runs at three points:
#   the commit-msg hook   tests/attribution.sh --msg FILE   the message and identity about to commit
#   the pre-push hook     tests/attribution.sh REV...       everything reachable from what is pushed
#   lint, so CI           tests/attribution.sh              everything reachable from HEAD, every tag
# tests/attribution.sh --install puts both hooks in this clone (they are shared by its worktrees);
# outside CI the check fails until that is done, or when the installed copy is not this file.
set -u
OWN='AstralDrift <190562877+AstralDrift@users.noreply.github.com>'
AUTHORS=("$OWN" 'dependabot[bot] <49699333+dependabot[bot]@users.noreply.github.com>')
COMMITTERS=("${AUTHORS[@]}" 'GitHub <noreply@github.com>') # merges made on github.com
# Lines no commit message may hold (case ignored): trailers that credit someone, and tool signatures.
BANNED='^[[:space:]]*(co-authored|assisted|generated|written)-by:|^[[:space:]]*claude-session:|generated with \[|@anthropic\.com'

top=$(git rev-parse --show-toplevel) || exit 2
cd "$top" || exit 2
hooks=$(git rev-parse --git-common-dir)/hooks
rc=0
bad() { echo "attribution: $*"; rc=1; }
among() { # among VALUE LIST...
  local v=$1 x
  shift
  for x in "$@"; do [ "$x" = "$v" ] && return 0; done
  return 1
}
identity() { # the identity the next commit here would carry
  local a c
  a=$(git var GIT_AUTHOR_IDENT 2>/dev/null | sed -E 's/ [0-9]+ [-+][0-9]+$//')
  c=$(git var GIT_COMMITTER_IDENT 2>/dev/null | sed -E 's/ [0-9]+ [-+][0-9]+$//')
  [ "$a" = "$OWN" ] || bad "this clone would commit as '$a', not '$OWN' (git config user.name / user.email)"
  [ "$c" = "$OWN" ] || bad "this clone would commit with committer '$c', not '$OWN'"
}

case "${1:-}" in
--install)
  mkdir -p "$hooks"
  cp tests/attribution.sh "$hooks/attribution.sh" && chmod +x "$hooks/attribution.sh"
  cat >"$hooks/commit-msg" <<'HOOK'
#!/bin/sh
exec "$(dirname "$0")/attribution.sh" --msg "$1"
HOOK
  cat >"$hooks/pre-push" <<'HOOK'
#!/bin/sh
# stdin: local-ref local-sha remote-ref remote-sha, one line per ref pushed (all zeros: a deletion)
revs=$(awk '$2 !~ /^0+$/ {print $2}')
# shellcheck disable=SC2086 # one argument per pushed commit
[ -z "$revs" ] || exec "$(dirname "$0")/attribution.sh" $revs
HOOK
  chmod +x "$hooks/commit-msg" "$hooks/pre-push"
  echo "attribution: commit-msg and pre-push hooks installed in $hooks"
  exit 0
  ;;
--msg)
  if grep -inE "$BANNED" "$2"; then bad "the commit message credits someone or carries a tool signature (lines above): remove them"; fi
  identity
  exit $rc
  ;;
esac

if [ $# -gt 0 ]; then
  revs=("$@")
elif [ "${GITHUB_EVENT_NAME:-}" = pull_request ] && git rev-parse -q --verify HEAD^2 >/dev/null; then
  revs=(HEAD^1 HEAD^2) # the merge commit GitHub makes to test a pull request is not part of history
else
  revs=(HEAD)
fi
n=0
while IFS=$'\t' read -r sha author committer; do
  n=$((n + 1))
  among "$author" "${AUTHORS[@]}" || bad "commit ${sha:0:9} is authored by '$author'"
  among "$committer" "${COMMITTERS[@]}" || bad "commit ${sha:0:9} is committed by '$committer'"
done < <(git log --format='%H%x09%an <%ae>%x09%cn <%ce>' "${revs[@]}")
[ $n -gt 0 ] || bad "no commits found from ${revs[*]}"
while read -r line; do
  [ -z "$line" ] || bad "commit $line: the message credits someone or carries a tool signature"
done < <(git log -i -E --grep="$BANNED" --format='%h %s' "${revs[@]}")
while IFS=$'\t' read -r tag tagger; do
  [ "$tagger" = " " ] || [ "$tagger" = "$OWN" ] || bad "tag $tag is tagged by '$tagger'"
done < <(git for-each-ref refs/tags --format='%(refname:short)%09%(taggername) %(taggeremail)')
[ "${CI:-}" = true ] || identity
if [ "${CI:-}" != true ] && [ $# -eq 0 ]; then # the whole-history run, as lint makes it: is this clone guarded?
  cmp -s tests/attribution.sh "$hooks/attribution.sh" && [ -x "$hooks/commit-msg" ] && [ -x "$hooks/pre-push" ] ||
    bad "the commit-msg and pre-push hooks are missing or out of date in this clone: run tests/attribution.sh --install"
fi
[ $rc = 0 ] && echo "attribution: $n commits and every tag name only the project's own identity"
exit $rc
