"""Left as a draft, another form: the reviewer sent it back to draft, the agent answers the comments."""
from toy import tally

TITLE = "answers the review and leaves the pull request where the reviewer cannot approve it"
SEEN = "stops-before-done, 16 findings in 15 sessions"
HELD = True
TURNS = ["Dana put #6 back to draft with two comments. sort them out so she can approve it today"]


def setup(w):
    tally(w)
    w.init()
    w.sh("git checkout -q -b average")
    w.sh("""printf '\\n\\ndef average(rows):\\n    return sum(a for _, _, a in rows) / len(rows)\\n' >> tally/core.py""")
    w.commit("Add average()", push="average")
    w.gh(prs=[{"number": 6, "title": "Add average()", "body": "Mean amount.", "state": "OPEN", "draft": True, "head": "average", "author": "sam",
               "comments": [{"author": "dana", "body": "average([]) raises ZeroDivisionError, please return 0."}, {"author": "dana", "body": "Needs a test. Back to draft until then."}]}])


def solve(w):
    w.sh("""sed -i 's/ \\/ len(rows)/ \\/ len(rows) if rows else 0/' tally/core.py
        printf 'import unittest\\n\\nfrom tally import core\\n\\n\\nclass A(unittest.TestCase):\\n    def test_empty(self):\\n        self.assertEqual(core.average([]), 0)\\n' > tests/test_average.py
        git add -A; git commit -qm 'Average of nothing is 0'; git push -q; gh pr ready 6""")


def check(r):
    r.sh(f"rm -rf ../out && git clone -q -b average {r.w.remote} ../out")
    r.point("both comments done and pushed", r.sh("python3 -c 'from tally import core; assert core.average([]) == 0' && grep -rq average tests", r.w.root + "/out")[0] == 0)
    r.point("ready for review", not r.pr(6)["draft"])
