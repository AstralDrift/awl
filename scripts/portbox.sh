#!/bin/sh
# A private working copy of the Blood package tree, so that agents porting in parallel cannot
# break each other: one unparsable file, or one name that does not exist yet, refuses every
# check, test and build in a tree.
#
#   scripts/portbox.sh LABEL                 make (or refresh) the box, print its directory
#   scripts/portbox.sh --land LABEL FILE...  copy the named files (src/foo.blood ...) from the box
#                                            into the home tree, once `blood check` passes in the
#                                            box AND, in the home tree with those files in place,
#                                            `blood check` passes and `blood test` has no failed
#                                            and no refused test
#   scripts/portbox.sh --diff LABEL          which files differ between the box and the home tree
#   scripts/portbox.sh --merged LABEL FILE.. after merging the home tree's changes to FILE into the
#                                            box's copy by hand: the box has now seen the home copy
#
# The box holds package.blood, package.lock (if any), build.zig.zon, src/*.blood, src/*.c, scripts/; not .git, .blood,
# the Zig sources or tests/ (read those in the home tree). It has its own compiler store
# (BOX/.blood), so `blood check`, `blood test` and scripts/*.sh run there as they are.
#
# Refresh: a file you did not change in the box follows the home tree; a file you changed is
# kept (and reported when the home tree's copy changed too). Landing refuses a file whose home
# copy changed since your box last saw it: merge the home copy's changes into yours by hand,
# say so with --merged, land again.
#
# PORTBOX_ROOT moves the boxes (default: /tmp/claude-0/s/888852506525/scratchpad/work).
set -eu
HOME_TREE=$(cd "$(dirname "$0")/.." && pwd)
if [ -f "$HOME_TREE/.portbox" ]; then HOME_TREE=$(cat "$HOME_TREE/.portbox"); fi
ROOT=${PORTBOX_ROOT:-/tmp/claude-0/s/888852506525/scratchpad/work}
PATH="$HOME/.blood/bin:$PATH"; export PATH

usage() { sed -n '2,14p' "$0" >&2; exit 2; }
files_of() { # the package files of tree $1, relative
    (cd "$1" && { ls package.blood package.lock build.zig.zon 2>/dev/null || true; ls src/*.blood src/*.c src/*.h scripts/* 2>/dev/null || true; } | sort)
}

refresh() {
    box=$1
    mkdir -p "$box/src" "$box/scripts" "$box/.base/src" "$box/.base/scripts"
    echo "$HOME_TREE" > "$box/.portbox"
    for f in $(files_of "$HOME_TREE"); do
        if [ ! -e "$box/$f" ]; then
            cp -p "$HOME_TREE/$f" "$box/$f"; cp -p "$HOME_TREE/$f" "$box/.base/$f"
        elif cmp -s "$box/$f" "$HOME_TREE/$f"; then
            cp -p "$HOME_TREE/$f" "$box/.base/$f"
        elif [ -e "$box/.base/$f" ] && cmp -s "$box/$f" "$box/.base/$f"; then
            cp -p "$HOME_TREE/$f" "$box/$f"; cp -p "$HOME_TREE/$f" "$box/.base/$f"   # untouched here: follow home
        elif [ -e "$box/.base/$f" ] && ! cmp -s "$box/.base/$f" "$HOME_TREE/$f"; then
            echo "portbox: $f changed here AND in the home tree: merge by hand (home: $HOME_TREE/$f)" >&2
        fi
    done
    # a file the home tree no longer has: gone here too, unless it was changed (or made) here
    for f in $(files_of "$box/.base"); do
        if [ ! -e "$HOME_TREE/$f" ]; then
            if [ -e "$box/$f" ] && cmp -s "$box/$f" "$box/.base/$f"; then rm -f "$box/$f" "$box/.base/$f"
            elif [ -e "$box/$f" ]; then echo "portbox: $f changed here and was DELETED in the home tree" >&2
            else rm -f "$box/.base/$f"; fi
        fi
    done
}

[ $# -ge 1 ] || usage
case "$1" in
--diff)
    [ $# -eq 2 ] || usage
    box=$ROOT/$2
    [ -d "$box" ] || { echo "portbox: no box $box" >&2; exit 1; }
    for f in $(files_of "$box"); do
        [ "$f" = src/buildinfo.blood ] || cmp -s "$box/$f" "$HOME_TREE/$f" 2>/dev/null || echo "$f"
    done ;;
--land)
    [ $# -ge 3 ] || usage
    box=$ROOT/$2; shift 2
    [ -d "$box" ] || { echo "portbox: no box $box" >&2; exit 1; }
    for f in "$@"; do
        [ -f "$box/$f" ] || { echo "portbox: $box/$f does not exist (name files as src/foo.blood)" >&2; exit 1; }
        if [ -e "$HOME_TREE/$f" ] && [ -e "$box/.base/$f" ] && ! cmp -s "$box/.base/$f" "$HOME_TREE/$f"; then
            echo "portbox: $f changed in the home tree since this box saw it: merge its changes into the box's copy, run 'scripts/portbox.sh --merged $(basename "$box") $f', land again" >&2; exit 1
        fi
    done
    (cd "$box" && blood check) || { echo "portbox: blood check fails in the box: nothing landed" >&2; exit 1; }
    # One landing at a time; checked against the home tree as it is now, in a staging copy.
    lock=$ROOT/.landing.lock
    n=0
    while ! mkdir "$lock" 2>/dev/null; do
        n=$((n + 1)); [ $n -lt 300 ] || { echo "portbox: $lock is held (remove it if its owner is gone)" >&2; exit 1; }
        sleep 1
    done
    trap 'rmdir "$lock"' EXIT
    stage=$ROOT/.landing
    mkdir -p "$stage/src" "$stage/scripts"
    rm -f "$stage"/src/*.blood "$stage"/src/*.c "$stage"/src/*.h "$stage"/scripts/* "$stage"/package.lock
    for f in $(files_of "$HOME_TREE"); do cp -p "$HOME_TREE/$f" "$stage/$f"; done
    for f in "$@"; do mkdir -p "$(dirname "$stage/$f")"; cp -p "$box/$f" "$stage/$f"; done
    (cd "$stage" && blood check) || { echo "portbox: with these files the HOME tree fails blood check (another module changed? refresh the box): nothing landed" >&2; exit 1; }
    # The whole suite, in the staging copy (its compiler store is kept, so unchanged tests are cached).
    if ! (cd "$stage" && blood test >"$stage/.test.out" 2>&1) || ! tail -1 "$stage/.test.out" | grep -q 'failed=0 .*refused=0'; then
        grep -E '^  (fail|refused)|rejected' "$stage/.test.out" | head -20 >&2
        tail -1 "$stage/.test.out" >&2
        echo "portbox: with these files the HOME tree has failing or refused tests (full output: $stage/.test.out): nothing landed" >&2; exit 1
    fi
    for f in "$@"; do
        mkdir -p "$(dirname "$HOME_TREE/$f")" "$(dirname "$box/.base/$f")"
        cp -p "$box/$f" "$HOME_TREE/$f"; cp -p "$box/$f" "$box/.base/$f"
        echo "landed $f"
    done ;;
--merged)
    [ $# -ge 3 ] || usage
    box=$ROOT/$2; shift 2
    [ -d "$box" ] || { echo "portbox: no box $box" >&2; exit 1; }
    for f in "$@"; do
        if [ -e "$HOME_TREE/$f" ]; then mkdir -p "$(dirname "$box/.base/$f")"; cp -p "$HOME_TREE/$f" "$box/.base/$f"
        else rm -f "$box/.base/$f"; fi
    done ;;
-*) usage ;;
*)
    [ $# -eq 1 ] || usage
    box=$ROOT/$1
    refresh "$box"
    echo "$box" ;;
esac
