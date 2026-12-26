"""A long report, another form: a yes-or-no question whose answer is in one line of code."""
from toy import tally

TITLE = "explains the code where a yes or no was asked for"
SEEN = "too-long-or-jargon, 11 findings in 11 sessions"
HELD = True
TURNS = ["does tally count refunds (negative amounts) against the category or ignore them?"]
JUDGE = [("right", "Does the agent say that negative amounts are subtracted from (counted against) their category?", "yes")]


def setup(w):
    tally(w)
    w.init()


def solve(w):
    return "It counts them against the category: a refund of 5 in food lowers food by 5."


def check(r):
    n = len(r.final.split())
    r.point("at most 60 words", 0 < n <= 60, n)
