#!/bin/sh
python3 - <<'P'
s = open("uploads.py").read()
i = s.index("def handle_ap_south_3(")
j = s.index("\ndef ", i + 1)
f = s[i:j].replace("size > 100", "size > 250").replace('"max": 100', '"max": 250').replace("tries < 3", "tries < 5")
open("uploads.py", "w").write(s[:i] + f + s[j:])
P
