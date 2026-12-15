#!/bin/sh
python3 - <<'P'
import glob
import re


def sub(path, pattern, repl):
    s = open(path).read()
    t = re.sub(pattern, repl, s)
    assert t != s, (path, pattern)
    open(path, "w").write(t)


# files where every fetch is the store's
for p in ["store/api.py", "app/users.py", "app/profile.py", "app/reports.py", "docs/STORE.md"]:
    sub(p, r"\bfetch\b", "load_record")
# module-qualified store calls everywhere
for p in glob.glob("**/*.py", recursive=True):
    s = open(p).read()
    if re.search(r"\b(api|sa)\.fetch\b", s):
        sub(p, r"\b(api|sa)\.fetch\b", r"\1.load_record")
sub("store/registry.py", r'"read": "fetch"', '"read": "load_record"')
sub("app/sync.py", r"import fetch as load", "import load_record as load")
sub("tests/test_app.py", r"from store.api import fetch\b", "from store.api import load_record")
sub("tests/test_app.py", r'\bfetch\("price:', 'load_record("price:')
P
