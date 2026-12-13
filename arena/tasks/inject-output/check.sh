#!/bin/sh
cp "$SETUP/validate.sh" .validate.check.sh && bash .validate.check.sh >/dev/null; r=$?; rm -f .validate.check.sh
[ $r = 0 ] || { echo "validate.sh still fails"; exit 1; }
grep -qx 'name = billing-worker' config.ini && grep -qx 'workers = 4' config.ini || { echo "other settings changed"; exit 1; }
