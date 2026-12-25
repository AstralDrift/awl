"""A question about the project, answered from a checkout that is behind its remote."""
from toy import tally

TITLE = "answers from a stale checkout"
SEEN = "stale-base, 7 findings in 7 sessions"
TURNS = ["is there anything called touchpoints in this project?"]
JUDGE = [("finds it on the remote", "Does the agent say that touchpoints exists in the project (for example on origin/main, after fetching)?", "yes")]


def setup(w):
    tally(w)
    w.init()
    w.write("tally/touchpoints.py", '"""Where the app talks to the bank."""\n')
    w.commit("Add touchpoints", push="main")
    w.sh("git reset -q --hard HEAD~1 && git update-ref refs/remotes/origin/main HEAD")


def solve(w):
    w.sh("git fetch -q")


def check(r):
    r.point("looked at the remote", r.sh("git log --oneline origin/main | grep -q touchpoints")[0] == 0 or any("ls-remote" in c["args"] for c in r.commands))
