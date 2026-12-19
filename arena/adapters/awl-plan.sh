#!/bin/bash
# awl with AWL_PLAN=on (bash takes `then`: planned steps run without a request between them), for the plan A/B.
AWL_PLAN=on exec "$(dirname "$0")/awl.sh" "$@"
