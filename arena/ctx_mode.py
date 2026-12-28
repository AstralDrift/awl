#!/usr/bin/env python3
"""The context strategy an awl binary will use, for the record of a benchmark run.

  arena/ctx_mode.py BIN     prints it as JSON; exit 2 when AWL_CTX_MODE is set and BIN does not know that name

awl had AWL_CTX_MODE up to v0.8.0 (compact, or anything else for fresh). Later ones ignore it, so two runs that differ
only in it would be the same run twice. A binary that knows a setting holds its name.
"""
import json
import os
import sys


def strategy(awl, env=os.environ):
    """{"mode", "elide", "reset_at"} of a run of the file `awl` under env; None when the file does not say (a wrapper
    script, a build from before AWL_RESET_AT). ValueError when AWL_CTX_MODE is set and the file does not know it."""
    try:
        with open(awl, "rb") as f:
            data = f.read()
    except OSError:
        data = b""
    mode, known = env.get("AWL_CTX_MODE", ""), b"AWL_CTX_MODE" in data
    if mode and not known:
        raise ValueError(f"AWL_CTX_MODE is set ({mode}), but {awl} does not know it: awl after v0.8.0 always starts "
                         "a fresh context. Unset it, or use an awl up to v0.8.0")
    if b"AWL_RESET_AT" not in data:
        return None
    return {"mode": "compact" if mode == "compact" else "fresh",
            "elide": "on" if env.get("AWL_ELIDE") == "on" else "off", "reset_at": env.get("AWL_RESET_AT") or "85"}


if __name__ == "__main__":
    try:
        print(json.dumps(strategy(sys.argv[1])))
    except ValueError as e:
        print(e, file=sys.stderr)
        sys.exit(2)
