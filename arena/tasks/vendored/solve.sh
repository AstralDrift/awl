#!/bin/sh
sed -i 's/r.get("max_delay_seconds", backoff.DEFAULT_MAX_DELAY)/r.get("max_delay", backoff.DEFAULT_MAX_DELAY)/' client/retry/policy.py
