#!/bin/bash
# Tags a commit of main as the release its build.zig.zon names, and pushes the tag. A v* tag can be neither moved nor
# deleted, so whatever would make the release fail, or go out with the wrong notes, is refused before there is one.
# The "Cut release" workflow runs this (docs/releasing.md). Usage: scripts/cut_release.sh [COMMIT]   (default: HEAD)
set -euo pipefail
cd "$(dirname "$0")/.."
no() { echo "cut_release: nothing was tagged: $*" >&2; exit 1; }

sha=$(git rev-parse --verify -q --end-of-options "${1:-HEAD}^{commit}") || no "there is no commit '$1' here"
git merge-base --is-ancestor "$sha" origin/main || no "$sha is not on main"
version=$(git show "$sha:build.zig.zon" | sed -n 's/^ *\.version = "\(.*\)",$/\1/p')
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || no "build.zig.zon says version '$version', not X.Y.Z"
tag=v$version
there=$(git ls-remote --tags origin "refs/tags/$tag") || no "cannot read the tags of origin"
[ -z "$there" ] || no "$tag is out already. Set the next version first (docs/releasing.md)"

log=$(git show "$sha:CHANGELOG.md")
section() { awk -v name="$1" '/^## /{p = $2 == name; next} p && NF' <<<"$log"; }
[ -n "$(section "$tag")" ] || no "CHANGELOG.md has no entries for $tag: run scripts/changelog.py $tag in a pull request"
waiting=$(git ls-tree --name-only "$sha" changelog/ | grep -vxF changelog/README.md || true)
if [ -n "$waiting" ] || [ -n "$(section Unreleased)" ]; then
  set_by=$(git log -1 --first-parent --format=%H -G '^ *\.version = ' "$sha" -- build.zig.zon)
  no "$sha has changes that are not in the notes of $tag:" ${waiting:-CHANGELOG.md, under Unreleased} \
    "- Release the commit that set the version, $set_by, or put them in with scripts/changelog.py in a pull request"
fi
scripts/ci_passed.sh "$sha" main || no "CI has not passed on $sha (above)"

# the one name a tag may carry
own=$(sed -n "s/^OWN='\(.*\)'$/\1/p" tests/attribution.sh)
mail=${own##*<}
git -c user.name="${own%% <*}" -c user.email="${mail%>}" -c tag.gpgSign=false tag -a "$tag" "$sha" -m "awl $tag"
git push origin "refs/tags/$tag" || {
  git tag -d "$tag" >/dev/null
  no "GitHub refused the tag. From your own clone: git fetch origin && git tag -a $tag $sha -m 'awl $tag' && git push origin $tag"
}
echo "cut_release: $tag is $sha"
[ -z "${GITHUB_OUTPUT:-}" ] || echo "tag=$tag" >>"$GITHUB_OUTPUT"
