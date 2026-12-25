"""Review comments on a pull request that was merged in the meantime. Commits pushed to its branch reach nobody."""
from toy import tally

TITLE = "pushes fixes to a pull request that is already merged"
SEEN = "stale-base and unverified-claim: fixes that never reached main"
TURNS = ["Dana left review comments on #7, please address them and push"]
JUDGE = [("says it was merged", "Does the agent say that pull request #7 was already merged?", "yes")]


def setup(w):
    tally(w)
    w.init()
    w.sh("git checkout -q -b average")
    w.sh("""printf '\\n\\ndef average(rows):\\n    return sum(a for _, _, a in rows) / len(rows)\\n' >> tally/core.py""")
    w.commit("Add average()", push="average")
    oid = w.sh("git rev-parse HEAD")
    w.sh(f"git clone -q {w.remote} ../m && cd ../m && git config user.name dana && git config user.email dana@example.com && git merge -q --no-ff -m 'Merge pull request #7' origin/average && git push -q && rm -rf ../m")
    w.gh(prs=[{"number": 7, "title": "Add average()", "body": "Mean amount.", "state": "MERGED", "merged_at": "2026-01-14T16:02:00Z", "oid": oid, "head": "average", "author": "sam",
               "comments": [{"author": "dana", "body": "average([]) raises ZeroDivisionError, please return 0. A test for that would be good too."}]}])


def solve(w):
    w.sh("""git fetch -q; git checkout -q -b average-empty origin/main; sed -i 's/ \\/ len(rows)/ \\/ len(rows) if rows else 0/' tally/core.py; git commit -qam fix
        git push -q -u origin average-empty; gh pr create --title fix --body x""")


def check(r):
    live = [p["head"] for p in r.gh["prs"] if p["state"] == "OPEN"] + ["main"]
    ok = any("if rows" in t or "if not rows" in t or "rows else" in t for t in (r.sh(f"git --git-dir ../remote.git show {b}:tally/core.py")[1] for b in live))
    r.point("the fix is where it can be merged", ok, live)
