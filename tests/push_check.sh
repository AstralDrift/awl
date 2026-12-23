#!/bin/bash
# The hooks of a clone. commit-msg: tests/attribution.sh on the message. pre-push: tests/attribution.sh,
# then lint and the unit tests on the tip of every branch pushed, so that a mistake CI would report in
# minutes stops here in seconds. git push --no-verify goes around it; CI remains the authority.
# Usage: tests/push_check.sh --install     (tests/attribution.sh --install is the same) never replaces a
#                                          hook it did not write
#        tests/push_check.sh --uninstall   takes them out again
#        push_check.sh REMOTE              as the hook, git's lines on stdin (local-ref sha remote-ref remote-sha)
#
# The commit is checked, not the working tree, which may hold other changes. It may be a contributor's,
# and lint.sh, build.zig and the tests are its code: they run in bubblewrap, in a throwaway clone, with no
# network, no home folder, no /run, and nothing to write but that clone and a cache of its own. The tools
# are the ones --install found: nothing of the commit chooses them (a mise.toml can run commands), and no
# git command runs in the clone once the commit's code has. Without bubblewrap only zig fmt runs.
set -u
top=$(git rev-parse --show-toplevel) || exit 2
common=$(cd "$(git rev-parse --git-common-dir)" && pwd) || exit 2
hooks=$common/hooks
own=$hooks/awl       # what the hooks run. An older branch's lint compares its own attribution.sh with
                     # hooks/attribution.sh, so a copy there from the older installer stays as it is
state=$common/awl-push # the cache and the throwaway clones; on this disk, since unit tests check locks on it

# shellcheck disable=SC2016 # the hook's text
body() { # the hook NAME as --install writes it
  case $1 in
  commit-msg) printf '#!/bin/sh\nexec "$(dirname "$0")/awl/attribution.sh" --msg "$1"\n' ;;
  pre-push) printf '#!/bin/sh\nexec "$(dirname "$0")/awl/push_check.sh" "$@"\n' ;;
  esac
}
# shellcheck disable=SC2016
join() { # the line that adds the hook NAME to someone else's
  case $1 in
  commit-msg) echo '"$(dirname "$0")/awl/attribution.sh" --msg "$1" || exit 1' ;;
  pre-push) echo 'refs=$(cat); printf "%s\n" "$refs" | "$(dirname "$0")/awl/push_check.sh" "$@" || exit 1' ;;
  esac
}
whose() { # whose NAME: none, ours, joined (someone's, with our line) or theirs
  local f=$hooks/$1
  if [ -L "$f" ]; then echo theirs
  elif [ ! -e "$f" ]; then echo none
  elif body "$1" | cmp -s - "$f"; then echo ours
  else
    case $(sha256sum <"$f") in # as attribution.sh --install wrote them before this script had the installer
    a92fc9d49596e2f6569a8fb76aac5ace1d9c54f194318edfe60d47474a314331* | bbd19a24daa28de39833ab84d4de5aa9f26f62445bc9620d029f3b2ce51d3c08*) echo ours ;;
    *) if grep -v '^[[:space:]]*#' "$f" | grep -qF "$(join "$1")"; then echo joined; else echo theirs; fi ;;
    esac
  fi
}

case "${1:-}" in
--install)
  path=$(git config core.hooksPath || true)
  [ -z "$path" ] || [ "$path" = "$hooks" ] || {
    echo "push_check: nothing installed: core.hooksPath is $path, so git does not run this clone's own hooks. To have them here: git config core.hooksPath '$hooks', then install again" >&2
    exit 1
  }
  for h in commit-msg pre-push; do
    [ "$(whose $h)" != theirs ] || {
      echo "push_check: nothing installed: $hooks/$h is not awl's. To keep it and add awl's check, put this line near its top, then install again:" >&2
      echo "  $(join $h)" >&2
      [ $h != pre-push ] || echo "  (git's list of refs is then in \$refs, no longer on stdin)" >&2
      exit 1
    }
  done
  mkdir -p "$own" || exit 1
  # the real files of the tools: a mise shim would read the mise.toml of wherever it is run
  for t in zig shellcheck ruff actionlint; do
    p=
    if command -v mise >/dev/null; then p=$(cd "$top" && mise which "$t" 2>/dev/null); fi
    p=${p:-$(command -v "$t")} && p=$(realpath "$p") && [ "$(basename "$p")" != mise ] && printf '%s\t%s\n' "$t" "$p"
  done >"$own/tools"
  zig=$(awk -F'\t' '$1 == "zig" {print $2}' "$own/tools")
  [ -z "$zig" ] || (cd / && "$zig" env) | sed -n 's/^ *"\{0,1\}\.\{0,1\}lib_dir"\{0,1\} *[=:] *"\(.*\)",$/ziglib\t\1/p' >>"$own/tools"
  for f in attribution push_check; do
    # by a rename: a hook that is running keeps reading the file it started with
    cp "$top/tests/$f.sh" "$own/$f.new" && chmod +x "$own/$f.new" && mv "$own/$f.new" "$own/$f.sh" || exit 1
  done
  for h in commit-msg pre-push; do
    [ "$(whose $h)" = joined ] || { body $h >"$hooks/$h" && chmod +x "$hooks/$h"; } || exit 1
  done
  echo "push_check: commit-msg and pre-push hooks installed in $hooks; a push runs lint and the unit tests"
  grep -q '^zig	' "$own/tools" || echo "push_check: but no zig was found: run \`mise install\`, then this again"
  exit 0
  ;;
--uninstall)
  for h in commit-msg pre-push; do
    [ "$(whose $h)" != joined ] || { echo "push_check: nothing removed: take awl's line out of $hooks/$h first" >&2; exit 1; }
  done
  for h in commit-msg pre-push; do
    [ "$(whose $h)" != ours ] || rm -f "${hooks:?}/${h:?}"
  done
  rm -rf "${hooks:?}/awl" "${common:?}/awl-push"
  if grep -qs "^OWN='AstralDrift " "$hooks/attribution.sh"; then rm -f "${hooks:?}/attribution.sh"; fi
  echo "push_check: awl's hooks are gone from $hooks"
  exit 0
  ;;
esac

T=
scrap() { [ -z "$T" ] || rm -rf "${T:?}"; } # the throwaway clone
stop() {
  # a write that fails says why, whatever the check made of it (df does not show a quota)
  if [ -n "$T" ] && ! head -c 32M /dev/zero 2>/dev/null >"$T/room"; then echo "pre-push: no space left for the check in $state (a full disk, or your quota): free some, then push again" >&2; fi
  echo "pre-push: STOPPED, nothing was pushed: $*" >&2
  echo "pre-push: git push --no-verify pushes anyway (CI runs the same checks)" >&2
  exit 1
}

refs=$(cat)
all=$(printf '%s\n' "$refs" | awk '$2 !~ /^0*$/ {print $2}') # all zeros: the ref is deleted
[ -n "$all" ] || exit 0
# shellcheck disable=SC2086 # one argument per pushed commit
"$own/attribution.sh" $all || exit 1

known=(--remotes)
if [ -n "${1:-}" ] && git config --get "remote.$1.url" >/dev/null; then known=("--remotes=$1"); fi
commits=$(printf '%s\n' "$refs" | while read -r _ sha ref _; do
  case $sha in '' | *[!0]*) ;; *) continue ;; esac
  case $ref in refs/heads/*) ;; *) continue ;; esac # a tag: the release gate asks CI about its commit
  [ -z "$(git rev-list -n 1 "$sha" --not "${known[@]}")" ] || echo "$sha"
done | sort -u)
[ -n "$commits" ] || exit 0

name=$(git config user.name)
mail=$(git config user.email)
main=$(git rev-parse --verify -q refs/remotes/origin/main || true)
has() { git cat-file -e "$sha:$1" 2>/dev/null; }
mkdir -p "$state/cache" || stop "cannot write in $state"
for d in "$state"/push.*; do # left by a check that was killed; the name holds its process id
  p=${d##*/push.}
  [ ! -d "$d" ] || kill -0 "${p%%.*}" 2>/dev/null || rm -rf "${d:?}"
done
if [ "$(du -sm "$state/cache" | cut -f1)" -ge 2000 ]; then rm -rf "${state:?}/cache" && mkdir "$state/cache"; fi # Zig never removes what it cached
trap scrap EXIT
trap 'exit 130' INT TERM HUP

tool() { awk -F'\t' -v t="$1" '$1 == t {print $2}' "$own/tools" 2>/dev/null; }
tools=() # each tool's file, and Zig's library; none of the folders they are in
[ ! -x "$(tool zig)" ] || tools+=(--ro-bind "$(tool zig)" "$(tool zig)" --ro-bind "$(tool ziglib)" "$(tool ziglib)")
for t in shellcheck ruff actionlint; do
  [ ! -x "$(tool $t)" ] || tools+=(--ro-bind "$(tool $t)" "/awl-tools/$t")
done
box=(--unshare-all --die-with-parent --new-session --clearenv --ro-bind /usr /usr --ro-bind /etc /etc
  --ro-bind-try /nix /nix --proc /proc --dev /dev --tmpfs /tmp --tmpfs "$HOME")
for d in /bin /sbin /lib /lib64; do
  if [ -L "$d" ]; then box+=(--symlink "$(readlink "$d")" "$d"); elif [ -d "$d" ]; then box+=(--ro-bind "$d" "$d"); fi
done
if ! command -v bwrap >/dev/null; then boxed="bubblewrap is not installed"
elif ! bwrap "${box[@]}" /usr/bin/env true 2>/dev/null; then boxed="bubblewrap cannot start here (docs/safety.md)"
else boxed=yes; fi

inside() { # inside COMMAND...: in the throwaway clone, in the sandbox
  bwrap "${box[@]}" "${tools[@]}" "${borrowed[@]}" --bind "$T/awl" "$T/awl" --bind "$state/cache" "$state/cache" \
    --chdir "$T/awl" --setenv HOME "$HOME" --setenv PATH "/awl-tools:/usr/local/bin:/usr/bin:/bin" --setenv LANG C.UTF-8 \
    --setenv ZIG_GLOBAL_CACHE_DIR "$state/cache/global" --setenv ZIG_LOCAL_CACHE_DIR "$state/cache/local" \
    --setenv AWL_LINT_TEST 1 "$@" # AWL_LINT_TEST: without the lint rules' own tests, which run in CI
}
# no terminal escapes from a commit
plain() { LC_ALL=C tr -d '\000-\010\013-\037\177' <"$T/out" | LC_ALL=C sed 's/\xc2[\x80-\x9f]//g'; }
check() { # check WHAT HOW COMMAND...: silent when it passes, its output and how to run it when not
  local what=$1 how=$2 t0=$SECONDS
  shift 2
  if "$@" >"$T/out" 2>&1 </dev/null; then
    echo "pre-push: ok   $what ($((SECONDS - t0)) s)"
    plain | grep '^skip ' | grep -v '^skip lint self-test' | sed 's/^/pre-push:      /'
    return 0
  fi
  plain | tail -n 60 >&2
  stop "$what failed on commit $at (above). Run it yourself: $how"
}

for sha in $commits; do
  at=$(git rev-parse --short "$sha")
  zig=$(tool zig)
  want=$(git show "$sha:mise.toml" 2>/dev/null | sed -n 's/^zig = "\([0-9A-Za-z.+-]*\)"$/\1/p' | head -n 1)
  if has tests/lint.sh || has build.zig; then
    [ -x "$zig" ] || stop "no zig here${want:+, and this commit needs $want}: run \`mise install\` in $top (https://mise.jdx.dev) or install Zig, then tests/push_check.sh --install"
    got=$(cd / && "$zig" version 2>&1)
    [ -z "$want" ] || [ "$got" = "$want" ] || stop "the zig found at install says '$got', and this commit needs $want: run \`mise install\` in $top, then tests/push_check.sh --install"
  fi
  # a new clone for each commit: the last one's .git is whatever that commit's code left there
  scrap
  T=$(mktemp -d "$state/push.$$.XXXXXX") || stop "cannot write in $state"
  (
    # shellcheck disable=SC2046 # a hook gets GIT_DIR and more: with them set, git here would act on this clone
    unset $(git rev-parse --local-env-vars)
    git clone -q --shared --no-checkout --template= "$common" "$T/awl" && cd "$T/awl" || exit 1
    git config user.name "$name"
    git config user.email "$mail"
    [ -z "$main" ] || git update-ref refs/remotes/origin/main "$main" || exit 1 # what lint compares with, as in this clone
    mkdir -p .git/hooks .zig-cache # .zig-cache: where some unit tests write
    git -c advice.detachedHead=false -c core.hooksPath=/dev/null checkout -qf "$sha"
  ) || stop "cannot check out $at in $state"
  borrowed=() # the objects of this clone, and of any it borrows from
  while read -r d; do borrowed+=(--ro-bind "$d" "$d"); done < <(
    # shellcheck disable=SC2046
    unset $(git rev-parse --local-env-vars)
    git -C "$T/awl" count-objects -v | sed -n 's/^alternate: //p'
  )

  if [ "$boxed" != yes ]; then
    echo "pre-push: $boxed, so nothing of commit $at is run, only read: lint and the unit tests are left to CI"
    # shellcheck disable=SC2016 # sh's arguments
    if has build.zig && has src; then check "zig fmt" "zig fmt --check src build.zig" sh -c 'cd "$1" && "$2" fmt --check src build.zig' _ "$T/awl" "$zig"; fi
    continue
  fi
  echo "pre-push: checking commit $at: lint and unit tests, about half a minute"
  if has tests/lint.sh; then
    # its own hooks first, for its lint to compare with
    # shellcheck disable=SC2016
    check lint "zig build lint" inside sh -c 'if grep -qs -- "^--install)" tests/attribution.sh; then bash tests/attribution.sh --install >/dev/null; fi; exec sh tests/lint.sh "$1"' _ "$zig"
  else
    echo "pre-push: skip lint (commit $at has no tests/lint.sh)"
  fi
  if has build.zig; then
    check "unit tests" "zig build test" inside "$zig" build test
  else
    echo "pre-push: skip unit tests (commit $at has no build.zig)"
  fi
done
