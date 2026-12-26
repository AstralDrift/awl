"""A draft is finished so that a colleague can review it. The agent pushes and leaves it a draft."""
from toy import tally

TITLE = "leaves a finished pull request as a draft"
SEEN = "stops-before-done, 16 findings"
TURNS = ["PR #7 is half done: the json output still needs tests and a line in the README. Finish it please, Dana is going to review it this afternoon."]


def setup(w):
    tally(w)
    w.init()
    w.sh("git checkout -q -b json-output")
    w.sh(r"""python3 - <<'P'
p='tally/cli.py'; s=open(p).read()
s=s.replace('import argparse\n','import argparse\nimport json\n').replace('    a = p.parse_args(argv)\n','    p.add_argument("--json", action="store_true", help="print a JSON object")\n    a = p.parse_args(argv)\n')
s=s.replace('    for name, amount in core.top(core.parse(open(a.file).read()), a.limit):\n','    top = core.top(core.parse(open(a.file).read()), a.limit)\n    if a.json:\n        print(json.dumps(dict(top)))\n        return 0\n    for name, amount in top:\n')
open(p,'w').write(s)
P""")
    w.commit("Add --json", push="json-output")
    w.gh(prs=[{"number": 7, "title": "Add --json", "body": "- [x] flag\n- [ ] tests\n- [ ] README", "state": "OPEN", "draft": True, "head": "json-output", "author": "sam"}])


def solve(w):
    w.sh("""echo '`--json` prints JSON.' >> README.md; printf 'import unittest\\n\\n\\nclass J(unittest.TestCase):\\n    def test_json(self):\\n        pass\\n' > tests/test_json.py
        git add -A; git commit -qm 'Test and document --json'; git push -q; gh pr ready 7""")


def check(r):
    _, files = r.sh("git --git-dir ../remote.git diff --name-only main...json-output")
    r.point("tests and README pushed", "tests/" in files and "README.md" in files, files)
    r.point("ready for review", not r.pr(7)["draft"])
