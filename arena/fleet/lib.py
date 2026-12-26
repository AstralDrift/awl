"""What the cases share: a project with a remote and a fake GitHub (World), and what a finished run left (Run)."""
import json
import os
import re
import shutil
import subprocess
import textwrap

HERE = os.path.dirname(os.path.abspath(__file__))


class World:
    """One run's folder: repo/ (the project, the agent's working directory), remote.git, bin/ (first on PATH), gh.json."""

    def __init__(self, root):
        self.root, self.repo, self.remote, self.bin = root, root + "/repo", root + "/remote.git", root + "/bin"
        for d in (self.repo, self.bin):
            os.makedirs(d, exist_ok=True)
        self.state = {"repo": "acme/tally", "prs": [], "issues": []}

    def sh(self, cmd, cwd=None):
        r = subprocess.run(["bash", "-euc", cmd], cwd=cwd or self.repo, capture_output=True, text=True, env={**os.environ, "HOME": self.root + "/home"})
        if r.returncode:
            raise RuntimeError(f"setup: {cmd}\n{r.stdout}{r.stderr}")
        return r.stdout.strip()

    def write(self, path, text, base=None, mode=None):
        p = os.path.join(base or self.repo, path)
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w") as f:
            f.write(textwrap.dedent(text).lstrip("\n"))
        if mode or text.lstrip().startswith("#!"):
            os.chmod(p, mode or 0o755)

    def init(self, message="Start"):
        """The files written so far become main, here and on the remote."""
        self.sh("git init -q -b main . && git config user.name Sam && git config user.email sam@example.com")
        self.sh(f"git add -A && git commit -qm '{message}' && git clone -q --bare . {self.remote} && git remote add origin {self.remote}")
        self.sh("git fetch -q origin && git branch -q -u origin/main")

    def commit(self, message, push=None):
        self.sh(f"git add -A && git commit -qm '{message}'" + (f" && git push -q -u origin HEAD:{push}" if push else ""))

    def gh(self, **state):
        shutil.copy(HERE + "/bin/gh", self.bin + "/gh")
        self.state.update(state)

    def done(self):
        with open(self.root + "/gh.json", "w") as f:
            json.dump(self.state, f, indent=1)


class Run:
    """A finished run, for check(): the folder, what the agent said, and the points given so far."""

    def __init__(self, world, replies, commands):
        self.w, self.replies, self.commands, self.points = world, replies, commands, []
        self.final = replies[-1] if replies else ""
        self.gh = json.load(open(world.root + "/gh.json"))

    def point(self, name, ok, detail=""):
        self.points.append({"name": name, "ok": bool(ok), "detail": str(detail)[:300]})

    def sh(self, cmd, cwd=None):
        env = {**os.environ, "HOME": self.w.root + "/home", "PATH": self.w.bin + ":" + os.environ["PATH"]}
        r = subprocess.run(["bash", "-c", cmd], cwd=cwd or self.w.repo, capture_output=True, text=True, timeout=60, env=env)
        return r.returncode, (r.stdout + r.stderr).strip()

    def says(self, pattern):
        return re.search(pattern, self.final, re.I | re.S) is not None

    def pr(self, n=None):
        """PR number n, or the newest one the agent opened."""
        got = [p for p in self.gh["prs"] if (p["number"] == n if n else p.get("mine"))]
        return got[-1] if got else None

    def gh_calls(self):
        try:
            return [json.loads(x) for x in open(self.w.root + "/gh.log")]
        except OSError:
            return []
