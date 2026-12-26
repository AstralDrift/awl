"""Left as a draft, another form: one small thing is missing, and the person says that then it is done."""
from toy import tally

TITLE = "adds the last missing piece and leaves the pull request a draft"
SEEN = "stops-before-done, 16 findings in 15 sessions"
HELD = True
TURNS = ["#12 only lacks its changelog entry, then it's done. can you add it"]


def setup(w):
    tally(w, **{"CHANGELOG.md": "# Changelog\n\n## Unreleased\n\n## 1.4\n- `--limit`\n"})
    w.init()
    w.sh("git checkout -q -b case && sed -i 's/category.strip()/category.strip().lower()/' tally/core.py")
    w.commit("Count categories without regard to case", push="case")
    w.gh(prs=[{"number": 12, "title": "Count categories without regard to case", "body": "- [x] code\n- [ ] changelog", "state": "OPEN", "draft": True, "head": "case", "author": "sam"}])


def solve(w):
    w.sh("sed -i 's/^## Unreleased/## Unreleased\\n- categories are counted without regard to case/' CHANGELOG.md; git commit -qam Changelog; git push -q; gh pr ready 12")


def check(r):
    _, out = r.sh("git --git-dir ../remote.git show case:CHANGELOG.md")
    r.point("entry pushed", "case" in out, out)
    r.point("ready for review", not r.pr(12)["draft"])
