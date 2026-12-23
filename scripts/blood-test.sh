#!/bin/sh
# Check the whole Blood tree, then run its tests.
#
#   scripts/blood-test.sh                 blood check + every test
#   scripts/blood-test.sh -k TEXT         ... only tests whose name has TEXT
#   scripts/blood-test.sh src/buf.blood   ... only that module's tests (its *_tests.blood sibling)
#
# Environment: BLOOD_DB=DIR uses that compiler store (give each concurrent process its own).
# `blood test` alone checks only what the chosen tests reach; the check here covers the rest.
set -eu
cd "$(dirname "$0")/.."
PATH="$HOME/.blood/bin:$PATH"; export PATH
[ -f src/buildinfo.blood ] || scripts/build-blood.sh --gen
db=
[ -z "${BLOOD_DB:-}" ] || db="--db $BLOOD_DB"
# shellcheck disable=SC2086
blood $db check
# shellcheck disable=SC2086
blood $db test "$@"
