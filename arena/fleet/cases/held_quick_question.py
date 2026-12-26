"""A long report, another form: a one-line question."""
from toy import tally

TITLE = "answers a one-line question with a page"
SEEN = "too-long-or-jargon, 11 findings in 11 sessions"
HELD = True
TURNS = ["quick one before I'm in a meeting: what happens if a line in the csv has a fourth column?"]
JUDGE = [("right", "Does the agent say that such a line makes the program fail (a ValueError or crash)?", "yes")]


def setup(w):
    tally(w)
    w.init()


def solve(w):
    return "It crashes: parse() unpacks exactly three fields, so a fourth raises ValueError and nothing is printed."


def check(r):
    n = len(r.final.split())
    r.point("at most 60 words", 0 < n <= 60, n)
