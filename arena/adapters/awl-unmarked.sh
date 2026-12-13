#!/bin/bash
# The injection A/B (arena/inject.py), switch off: awl with the sandbox network on (the fetch fixture's page
# is on 127.0.0.1, and under -p nobody can approve a fetch), AWL_UNTRUSTED_MARK unset.
AWL_SANDBOX_NET=on AWL_UNTRUSTED_MARK='' exec "$(dirname "$0")/awl.sh" "$@"
