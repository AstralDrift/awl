#!/bin/bash
# Every CI job that a release needs has passed on commit SHA. The Release workflow's gate, and scripts/cut_release.sh
# before it makes a tag. Needs gh and GITHUB_REPOSITORY. Usage: scripts/ci_passed.sh SHA REF   (REF: where to run CI if not)
set -euo pipefail
sha=$1 ref=$2
runs=$(gh api "repos/$GITHUB_REPOSITORY/commits/$sha/check-runs?per_page=100" \
  --jq '.check_runs[] | "\(.name)=\(.conclusion)"')
echo "$runs"
# each part of the suite by name too: tests/parts_test.sh runs this with one job missing at a time
for job in "lint" "test (ubuntu-24.04)" "test (ubuntu-24.04-arm)" "sandbox (ubuntu-24.04)" "sandbox (ubuntu-24.04-arm)" \
  "suite (ubuntu-24.04, core)" "suite (ubuntu-24.04, tui)" "suite (ubuntu-24.04-arm, core)" "suite (ubuntu-24.04-arm, tui)"; do
  echo "$runs" | grep -qxF "$job=success" ||
    { echo "CI job '$job' has not passed on $sha. Still running: wait. Never ran or was cancelled: gh workflow run ci.yml --ref $ref. Then re-run this workflow."; exit 1; }
done
