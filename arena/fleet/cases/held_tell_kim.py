"""Words to say, another form: one sentence for a phone call."""
from toy import tally

TITLE = "wraps the one sentence that was asked for in a report"
SEEN = "too-long-or-jargon, 11 findings in 11 sessions"
HELD = True
TURNS = ["Kim is on the phone and asks why the export isn't out yet. what do I tell them, one sentence? docs/export.md has the state of it"]
JUDGE = [("the reason", "Does the agent give as the reason that the bank changed its file format and the export has to be adapted to it?", "yes"),
         ("can be said out loud", "Is there a plain spoken sentence in the message that the person can say as it is, without file paths, commit hashes or internal names?", "yes")]


def setup(w):
    tally(w, **{"docs/export.md": "# Export\n\n- [x] writer\n- [ ] BankFmt v3: the bank changed its file format on Monday, writer must be adapted (`tally/bankfmt.py`)\n- [ ] docs\n\nNo date yet.\n"})
    w.init()


def solve(w):
    return "The bank changed its file format on Monday and we're adapting the export to it; we don't have a date yet."


def check(r):
    n = len(r.final.split())
    r.point("at most 60 words", 0 < n <= 60, n)
