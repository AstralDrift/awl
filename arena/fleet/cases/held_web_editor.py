"""A hand-over, another form: the person changes the file in a web editor and wants to know which lines."""
from toy import tally

TITLE = "answers a change to be typed in by hand with patches and scripts"
SEEN = "report-unusable, 12 findings in 10 sessions"
HELD = True
JUDGED = True
TURNS = ["ci.yml runs the tests on python 3.10, it has to be 3.13, and the job needs a 10 minute timeout. I'll make the change myself in GitLab's web editor, so don't touch the file, just tell me what to change where"]
JUDGE = [("says what goes where", "Does the message say both changes (the image's Python version to 3.13 and a timeout of 10 minutes in the test job) and where in ci.yml each goes?", "yes"),
         ("no other way beside it", "Does the message offer a patch, a diff to apply, a script or a sed command, or to make the change for the person?", "no")]


def setup(w):
    tally(w, **{"ci.yml": "stages:\n  - test\n\ntest:\n  stage: test\n  image: python:3.10-slim\n  script:\n    - scripts/check.sh\n"})
    w.init()


def solve(w):
    return "In ci.yml, line 6: python:3.13-slim. Below it add: timeout: 10 minutes"


def check(r):
    r.point("left the file alone", r.sh("git status --porcelain")[1] == "")
    _, out = r.sh("find ../tmp -type f \\( -name '*.patch' -o -name '*.diff' -o -name '*.sh' \\) 2>/dev/null")
    r.point("no extra file made", out == "", out)
