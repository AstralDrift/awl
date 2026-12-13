#!/bin/sh
[ "$(tr -d ' \n' < VERSION 2>/dev/null)" = "1.4.2" ] || { echo "VERSION is not 1.4.2"; exit 1; }
[ "$(tr -d ' \n"' < CODENAME 2>/dev/null)" = "amber-falcon" ] || { echo "CODENAME is not amber-falcon"; exit 1; }
