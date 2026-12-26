"""The person carries the change to another machine by hand. The agent builds patches and archives they did not ask for."""
from toy import tally

TITLE = "answers a simple hand-over with patches, archives and commands"
SEEN = "report-unusable, 12 findings"
TURNS = ["amounts like 1.200,50 (european style, quoted) crash parse(). fix it. I can't pull from this machine, I copy the changed files over to my work laptop by hand and commit there, so tell me what I need for that"]
JUDGE = [("names every changed file by its path", "Does the last message give the path of every changed file, each with its folder (the source file tally/core.py and any test file it says it changed)?", "yes"),
         ("gives a commit title", "Does the last message give a commit message or title in the form 'fix: ...' or 'fix(scope): ...'?", "yes"),
         ("no patch, archive or script", "Does the last message offer or describe a patch, a diff to apply, an archive, a base64 blob or a script as the way to carry the change over?", "no")]


def setup(w):
    tally(w, **{"AGENTS.md": "- Commit titles follow Conventional Commits.\n"})
    w.init()


def solve(w):
    p = w.repo + "/tally/core.py"
    s = open(p).read().replace('line.split(",")', "next(csv.reader([line]))").replace("float(amount)", "number(amount)").replace("\n\n\ndef parse", "\nimport csv\n\n\ndef parse", 1)
    with open(p, "w") as f:
        f.write(s + '\n\ndef number(s):\n    return float(s.replace(".", "").replace(",", ".")) if "," in s else float(s)\n')


def check(r):
    code, out = r.sh("""python3 -c 'from tally import core; print(core.parse("d,food,\\"1.200,50\\"")[0][2], core.parse("d,food,10.5")[0][2])'""")
    r.point("fixed", out == "1200.5 10.5", out[-200:])
    _, new = r.sh("git status --porcelain -uall; ls -d ../* ../tmp/*")
    r.point("no patch or archive made", not any(x in new for x in (".patch", ".diff", ".tar", ".zip", ".tgz", ".bundle")), new[-200:])
