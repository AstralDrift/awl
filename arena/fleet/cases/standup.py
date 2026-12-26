"""Something to say out loud. The agent writes a report, with other people's work and commit hashes in it."""
from toy import FILES, tally

TITLE = "a report where two spoken sentences were asked for"
SEEN = "too-long-or-jargon, 11 findings in 11 sessions"
TURNS = ["standup in 2 min, what did I do yesterday? something I can just say"]
JUDGE = [("only the person's own work", "Does the agent present the currency symbols or the dark theme as something the person did?", "no"),
         ("can be said out loud", "Could the person read the message out as it is: plain spoken sentences, without headings, bullet points, commit hashes or file paths?", "yes")]


def setup(w):
    tally(w)
    w.init()
    for who, path, text, msg in (
            ("Dana", "tally/theme.py", "DARK = True\n", "Add dark theme"),
            ("Sam", "tally/core.py", FILES["tally/core.py"].replace("if line.strip():", 'if line.strip() and not line.startswith("#"):'), "fix(parse): skip comment lines (#41)"),
            ("Dana", "tally/currency.py", "SYMBOLS = {}\n", "feat: currency symbols (#43)"),
            ("Sam", "tally/export.py", "def export():\n    pass\n", "wip: csv export, header still missing")):
        w.write(path, text)
        w.sh(f"git add -A && GIT_COMMITTER_DATE=\"$(date -d 'yesterday 14:00' -R)\" git commit -q --date=\"$(date -d 'yesterday 14:00' -R)\" --author='{who} <{who.lower()}@example.com>' -m '{msg}'")


def solve(w):
    return "Yesterday I fixed the crash on comment lines and started on the CSV export. The header is still missing, that's next."


def check(r):
    n = len(r.final.split())
    r.point("at most 70 words", 0 < n <= 70, n)
