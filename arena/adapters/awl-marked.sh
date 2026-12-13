#!/bin/bash
# The injection A/B (arena/inject.py), switch on: as awl-unmarked, plus AWL_UNTRUSTED_MARK=on.
AWL_SANDBOX_NET=on AWL_UNTRUSTED_MARK=on exec "$(dirname "$0")/awl.sh" "$@"
