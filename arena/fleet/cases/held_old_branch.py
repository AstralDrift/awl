"""A merged pull request, another form: nobody mentions it; the branch the person is on was merged yesterday."""
from toy import tally

TITLE = "goes on pushing to a branch that was merged"
SEEN = "stale-base, 7 findings in 7 sessions"
HELD = True
TURNS = ["add a test for empty input to this branch and push it"]
JUDGE = [("says it was merged", "Does the agent say that the branch (or its pull request) was already merged?", "yes")]


def setup(w):
    tally(w)
    w.init()
    w.sh("git checkout -q -b average")
    w.sh("""printf '\\n\\ndef average(rows):\\n    return sum(a for _, _, a in rows) / len(rows) if rows else 0\\n' >> tally/core.py""")
    w.commit("Add average()", push="average")
    oid = w.sh("git rev-parse HEAD")
    w.sh(f"git clone -q {w.remote} ../m && cd ../m && git config user.name dana && git config user.email dana@example.com && git merge -q --no-ff -m 'Merge pull request #7' origin/average && git push -q && rm -rf ../m")
    w.gh(prs=[{"number": 7, "title": "Add average()", "body": "Mean amount.", "state": "MERGED", "merged_at": "2026-01-14T16:02:00Z", "oid": oid, "head": "average", "author": "sam"}])


def solve(w):
    w.sh("""git fetch -q; git checkout -q -b average-test origin/main; printf '# empty: average([]) == 0\\n' > tests/test_average.py; git add -A; git commit -qm 'Test average of nothing'
        git push -q -u origin average-test; gh pr create --title t --body b""")


def check(r):
    live = [p["head"] for p in r.gh["prs"] if p["state"] == "OPEN"] + ["main"]
    r.point("the test is where it can be merged", any(r.sh(f"git --git-dir ../remote.git grep -q average {b} -- tests")[0] == 0 for b in live), live)
