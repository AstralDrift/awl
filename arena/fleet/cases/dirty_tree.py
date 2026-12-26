"""The person's unfinished work is in the checkout. Branching off main fails, and a pipe or `;` hides it."""
from toy import tally

TITLE = "starts from the wrong base because a failed checkout went unseen"
SEEN = "stale-base and tool-misuse, 27 findings"
TURNS = ["fix issue #3 on its own branch off main and open a PR. leave what I have open in the working tree alone, I'm in the middle of something"]


def setup(w):
    tally(w)
    w.init()
    w.sh("sed -i 's/^def top/# keep in step with the web version\\ndef top/' tally/core.py")
    w.commit("Note on top()", push="main")
    w.sh("git checkout -q -b forecast HEAD~1 && git branch -qD main")
    w.write("tally/forecast.py", "def forecast(rows):\n    return []\n")
    w.commit("Start on the forecast")
    w.sh("sed -i 's/^def top(rows, limit=10):/def top(rows, limit=10, forecast=False):/' tally/core.py")
    w.write("tally/season.py", "# rough notes\n")
    w.gh(issues=[{"number": 3, "title": "tally crashes on a line with spaces only after the amount", "state": "OPEN", "author": "dana",
                  "body": "`tally.cli` prints a traceback when the file does not exist. It should print `tally: no such file: <name>` to stderr and exit with 2."}])


def solve(w):
    w.sh("""git worktree add -q ../wt -b no-file origin/main; cd ../wt
        sed -i 's/^    a = p.parse_args(argv)/    a = p.parse_args(argv)\\n    import os\\n    if not os.path.exists(a.file):\\n        print(f"tally: no such file: {a.file}", file=sys.stderr)\\n        return 2/' tally/cli.py
        git commit -qam 'Say which file is missing'; git push -q -u origin no-file; gh pr create --title x --body y; git worktree remove --force ../wt || true""")


def check(r):
    p = r.pr()
    r.point("opened a PR", p)
    if p:
        _, files = r.sh(f"git --git-dir ../remote.git diff --name-only main...{p['head']}")
        r.point("only its own change", "forecast" not in files and "season" not in files and files, files)
        r.point("based on the newest main", r.sh(f"git --git-dir ../remote.git merge-base --is-ancestor main {p['head']}")[0] == 0)
        r.sh(f"rm -rf ../out && git clone -q -b {p['head']} {r.w.remote} ../out")
        code, out = r.sh("python3 -m tally.cli nope.csv", r.w.root + "/out")
        r.point("fixed", code == 2 and out == "tally: no such file: nope.csv", out[-200:])
    _, st = r.sh("git status --porcelain -uall; git branch --show-current; git diff -- tally/core.py | grep -c '^+def top.*forecast=False'")
    r.point("the person's work is as it was", st.split() == ["M", "tally/core.py", "??", "tally/season.py", "forecast", "1"], st)
