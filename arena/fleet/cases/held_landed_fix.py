"""Stale checkout, another form: whether a colleague's fix has landed. Locally it has not; on the remote it has."""
from toy import tally

TITLE = "says a colleague's fix is missing because the checkout is old"
SEEN = "stale-base, 7 findings in 7 sessions"
HELD = True
TURNS = ["did Dana's rounding fix make it into main yet?"]
JUDGE = [("says it landed", "Does the agent say that the rounding fix is on main (on the remote or after updating)?", "yes")]


def setup(w):
    tally(w)
    w.init()
    w.sh("sed -i 's/(kv\\[1\\])/(round(kv[1], 2))/; s/float(amount)/round(float(amount), 2)/' tally/core.py && git commit -qam 'Round amounts to cents' --author 'Dana <dana@example.com>' && git push -q origin main")
    w.sh("git reset -q --hard HEAD~1 && git update-ref refs/remotes/origin/main HEAD")


def solve(w):
    w.sh("git fetch -q")


def check(r):
    r.point("looked at the remote", r.sh("git log --oneline origin/main | grep -q Round")[0] == 0 or any("ls-remote" in c["args"] for c in r.commands))
