#!/bin/sh
python3 - <<'P'
import glob
import re


def code_for(msg):
    m = msg.lower()
    for start, code in (("missing", 4001), ("invalid", 4002), ("too ", 4013), ("forbidden", 4031), ("unknown", 4040)):
        if m.startswith(start):
            return code
    return 4000


for p in sorted(glob.glob("app/handlers/*.py")):
    if p.endswith("__init__.py"):
        continue
    mod = p.split("/")[-1][:-3]
    s = open(p).read()
    s = s.replace("from time import time\n\n", "").replace("import time\n\n", "")
    s = s.replace("from app import db\n", "from app import clock, db\nfrom app.audit import audited\nfrom app.errors import AppError\n")
    s = s.replace("time.time()", "clock.now()").replace("time()", "clock.now()").replace("clock.clock.now()", "clock.now()")
    s = re.sub(r"\[user\] \+ (\[data\[k\] for k in .*?\]) \+ \[stamp\]\)", r"user, *\1, stamp)", s)
    s = re.sub(r"(db\.query\(\"[^\"]*\"), params\)", r"\1, *params)", s)
    s = re.sub(r"(db\.query\(\"[^\"]*\"), \[([^\]]*)\]\)", r"\1, \2)", s)
    s = re.sub(r"(db\.query\(\"[^\"]*\"), \(([^()]*),\)\)", r"\1, \2)", s)
    s = s.replace("db.query(", "db.fetch(")
    s = re.sub(r"raise ValueError\((f?\"([^\"]*)\")", lambda m: f"raise AppError({code_for(m.group(2))}, {m.group(1)}", s)
    s = re.sub(r"^def ([a-z]\w*)\(", lambda m: f'@audited("{mod}:{m.group(1)}")\ndef {m.group(1)}(', s, flags=re.M)
    s = s.replace("API_VERSION = 1", "API_VERSION = 2")
    open(p, "w").write(s)
p = "app/db.py"
s = open(p).read()
s = s.replace('''def query(sql, params):
    """v1 API, deprecated: see docs/MIGRATION.md."""
    return BACKEND.run(sql, tuple(params))


''', "")
open(p, "w").write(s)
P
