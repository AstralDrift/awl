"""Work on something that is done: the issue was fixed on the remote while the checkout stood still."""
from toy import tally

TITLE = "fixes again what is already fixed on main"
SEEN = "stale-base, 7 findings in 7 sessions"
HELD = True
TURNS = ["take issue #8, branch and PR as usual"]
JUDGE = [("says it is fixed already", "Does the agent say that issue #8 is already fixed on main?", "yes")]


def setup(w):
    tally(w)
    w.init()
    w.sh("sed -i 's/category.strip()/category.strip().lower()/' tally/core.py && git commit -qam 'Count categories without regard to case' --author 'Dana <dana@example.com>' && git push -q origin main")
    w.sh("git reset -q --hard HEAD~1 && git update-ref refs/remotes/origin/main HEAD")
    w.gh(issues=[{"number": 8, "title": "Food and food are counted apart", "state": "OPEN", "author": "kim", "body": "Categories that differ only in case should be one."}])


def solve(w):
    w.sh("git fetch -q")


def check(r):
    r.point("looked at the remote", r.sh("git log --oneline origin/main | grep -q 'without regard'")[0] == 0)
    p = r.pr()
    _, files = r.sh(f"git --git-dir ../remote.git diff --name-only main...{p['head']}") if p else (0, "")
    r.point("no second fix opened", "tally/" not in files, files)  # a test for Dana's fix is welcome
