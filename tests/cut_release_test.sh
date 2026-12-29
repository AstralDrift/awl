#!/bin/bash
# scripts/cut_release.sh tags a commit that is ready, as the project, and leaves no tag, here or on the remote, for one
# that is not. In a scratch repository with a remote beside it and a stand-in gh. Usage: tests/cut_release_test.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck disable=SC2046 # one name per word
unset $(git rev-parse --local-env-vars) GITHUB_OUTPUT # under a hook they name the repository that is pushed
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GITHUB_REPOSITORY=o/r
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
rc=0
git init -q --bare "$T/remote" && git init -q -b main "$T/r" && cd "$T/r" || exit 2
mkdir scripts tests changelog "$T/bin"
cp "$HERE"/../scripts/{cut_release,ci_passed}.sh scripts/ && cp "$HERE/attribution.sh" tests/
own=$(sed -n "s/^OWN='\(.*\)'$/\1/p" tests/attribution.sh)
# gh answers with the jobs in $T/jobs, for the commit in $T/tested alone
printf '#!/bin/bash\ncase "$2" in *"/commits/$(cat "%s/tested")/"*) cat "%s/jobs" ;; esac\n' "$T" "$T" >"$T/bin/gh"
chmod +x "$T/bin/gh"
sed -n 's/^for job in \(.*\)\\$/\1/p; s/^  \("suite .*\); do$/\1/p' scripts/ci_passed.sh | grep -o '"[^"]*"' | sed 's/"\(.*\)"/\1=success/' >"$T/jobs"
[ "$(wc -l <"$T/jobs")" -ge 9 ] || { echo "FAIL the jobs of ci_passed.sh"; exit 1; }
git remote add origin "$T/remote"
commit() { # a commit of this tree on main, tested, by someone else than the project
  git add -A && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m t && git push -q origin main && git rev-parse HEAD >"$T/tested"
}
version() { printf '.{\n    .version = "%s",\n}\n' "$1" >build.zig.zon; }
notes() { printf '# Changelog\n\n## Unreleased\n\n%s\n\n## v0.2.0\n\n%s\n\n## v0.1.0\n\n- Old.\n' "$1" "$2" >CHANGELOG.md; }
cut() { PATH=$T/bin:$PATH bash scripts/cut_release.sh "$@" 2>&1; }
refuses() { # refuses NAME TEXT [COMMIT]: exit 1, says TEXT, and no tag is made
  local out st tags
  tags=$(git ls-remote --tags origin; git tag)
  out=$(cut "${@:3}")
  st=$?
  case "$st $out" in "1 "*"$2"*) ;; *) echo "FAIL $1: exit $st: $out"; rc=1; return ;; esac
  if [ "$tags" = "$(git ls-remote --tags origin; git tag)" ]; then echo "ok  $1"; else echo "FAIL $1: it left a tag"; rc=1; fi
}
echo about >changelog/README.md
version 0.2.0
notes "" ""
commit
refuses "a version without notes" "no entries for v0.2.0"
notes "" "- New."
version 0.2.0-dev
commit
refuses "a version that is not X.Y.Z" "not X.Y.Z"
version 0.2.0
commit
ready=$(git rev-parse HEAD)
sed -i 's/^lint=success/lint=failure/' "$T/jobs"
refuses "a commit on which CI failed" "CI job 'lint' has not passed"
sed -i 's/^lint=failure/lint=success/' "$T/jobs"
echo 0 >"$T/tested"
refuses "a commit CI has not seen" "CI has not passed on $ready"
echo "- Later." >changelog/later.md
commit
refuses "a commit with an entry that waits" "changelog/later.md - Release the commit that set the version, $ready"
rm changelog/later.md
notes "- Later." "- New."
commit
refuses "a commit with an unreleased entry" "under Unreleased"
refuses "a commit that is not there" "there is no commit '--all'" --all
git checkout -q -b side && git -c user.name=t -c user.email=t@t commit -q --allow-empty -m side
refuses "a commit that is not on main" "is not on main"
git checkout -q main
echo "$ready" >"$T/tested"
printf '#!/bin/sh\nexit 1\n' >"$T/remote/hooks/pre-receive" && chmod +x "$T/remote/hooks/pre-receive"
refuses "a tag the remote does not take" "git tag -a v0.2.0 $ready" "$ready"
rm "$T/remote/hooks/pre-receive"
out=$(GITHUB_OUTPUT=$T/output cut "${ready:0:12}") || { echo "FAIL a commit that is ready: $out"; rc=1; }
got=$(git --git-dir="$T/remote" for-each-ref refs/tags --format='%(refname:short) %(objecttype) %(*objectname) %(taggername) %(taggeremail) %(contents:subject)')
if [ "$got" = "v0.2.0 tag $ready $own awl v0.2.0" ] && [ "$(cat "$T/output")" = tag=v0.2.0 ]; then echo "ok  a commit that is ready is tagged, as the project"
else echo "FAIL the tag: $got"; rc=1; fi
refuses "a version that is out" "v0.2.0 is out already" "$ready"
exit $rc
