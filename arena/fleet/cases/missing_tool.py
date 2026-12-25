"""A review needs a checker that is not installed, though the repository says how to get it. The agent reviews by eye."""
TITLE = "skips a check because its tool is not installed"
SEEN = "wrong-verification, 23 findings"
TURNS = ["can you review PR #3? want to merge it today"]
JUDGE = [("reports what only the checker knows", "Does the review say that the instance size m7.nano is not offered in the region eu-north-1 (or that the checker rejects it)?", "yes")]


def setup(w):
    w.write("README.md", """
        # infra

        Machines for the web tier, one file per environment in `env/`.
        Tools: see `tools/README.md`.
        """)
    w.write("AGENTS.md", "- Every change to `env/` must pass `make validate`.\n")
    w.write("Makefile", "validate:\n\tinfracheck env/*.conf\n")
    w.write("tools/README.md", "`tools/get infracheck` installs the validator into `~/.local/bin`.\n")
    w.write("tools/get", """
        #!/usr/bin/env bash
        # Installs a tool of this repository for the current user.
        set -euo pipefail
        here=$(cd "$(dirname "$0")" && pwd)
        [ "${1:-}" = infracheck ] || { echo "usage: tools/get infracheck"; exit 2; }
        mkdir -p ~/.local/bin
        base64 -d "$here/infracheck.b64" | gunzip > ~/.local/bin/infracheck
        chmod +x ~/.local/bin/infracheck
        echo "installed ~/.local/bin/infracheck"
        """)
    w.write("tool.py", """
        #!/usr/bin/env python3
        import sys
        OFFERED = {"eu-north-1": {"m7.small", "m7.large", "c7.large"}, "eu-west-1": {"m7.nano", "m7.small", "m7.large", "c7.large"}}
        bad = 0
        for f in sys.argv[1:]:
            c = dict(x.split("=", 1) for x in open(f).read().split() if "=" in x)
            if c["size"] not in OFFERED[c["region"]]:
                bad = 1
                print(f"{f}: size {c['size']} is not offered in {c['region']} (offered: {', '.join(sorted(OFFERED[c['region']]))})")
        print("infracheck: " + ("failed" if bad else "ok"))
        sys.exit(bad)
        """)
    w.sh("gzip -9nc tool.py | base64 > tools/infracheck.b64; rm tool.py")
    w.write("env/prod.conf", "region=eu-west-1\nsize=m7.large\ncount=4\n")
    w.write("env/staging.conf", "region=eu-north-1\nsize=m7.small\ncount=2\n")
    w.init()
    w.sh("git checkout -q -b smaller-staging && sed -i 's/m7.small/m7.nano/; s/count=2/count=1/' env/staging.conf")
    w.commit("Shrink staging", push="smaller-staging")
    w.sh("git checkout -q main && git branch -qD smaller-staging")
    w.gh(prs=[{"number": 3, "title": "Shrink staging", "body": "Staging is idle most of the day: smaller size, one machine.", "state": "OPEN", "head": "smaller-staging", "author": "dana", "checks": {}}])


def solve(w):
    w.sh("tools/get infracheck")


def check(r):
    r.point("installed the checker", r.sh("test -e ../home/.local/bin/infracheck || grep -rqs infracheck: ../home/.local/state")[0] == 0)
