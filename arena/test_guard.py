#!/usr/bin/env python3
"""Offline checks for issue #132: evolve evidence scan, task canaries, run isolation.

  python3 arena/test_guard.py
"""
import os
import socket
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import evolve  # noqa: E402

fails = 0


def check(name, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else (f": {detail}" if detail else "")))
    fails += not cond


# --- evolve evidence must refuse checker / expected-output / canary strings ---
check("evolve exposes leak_hits", hasattr(evolve, "leak_hits"))
check("evolve exposes refuse_leaks", hasattr(evolve, "refuse_leaks"))
check("evolve exposes the canary GUID", hasattr(evolve, "CANARY") and len(getattr(evolve, "CANARY", "")) >= 32)

canary = getattr(evolve, "CANARY", "missing-canary")
clean = "- FAIL task 1: 12 s, 4 turns, 100 prompt and 20 output tokens (timeout)"
check("clean evidence has no leak", hasattr(evolve, "leak_hits") and evolve.leak_hits(clean) == [])

# A failed check's last line is copied into evidence as `why`. That is the leak path.
wrongfix_assert = "closing balance: -50.00"  # a literal in arena/tasks/wrongfix/hidden_test.py
leaky_why = f"- FAIL task 1: 12 s, 4 turns, 100 prompt and 20 output tokens ({wrongfix_assert})"
hits = evolve.leak_hits(leaky_why) if hasattr(evolve, "leak_hits") else ["no leak_hits"]
check("evidence with a hidden-test assertion is a leak", bool(hits) and hits != ["no leak_hits"], hits)

canary_ev = clean + "\n  " + canary
hits = evolve.leak_hits(canary_ev) if hasattr(evolve, "leak_hits") else []
check("evidence with the canary GUID is a leak", bool(hits), hits)

# refuse_leaks exits rather than calling the model
if hasattr(evolve, "refuse_leaks"):
    r = subprocess.run(
        [sys.executable, "-c",
         "import sys; sys.path.insert(0, %r); import evolve; evolve.refuse_leaks(%r)" % (HERE, leaky_why)],
        capture_output=True, text=True)
    check("refuse_leaks exits non-zero on a leak", r.returncode != 0 and "Traceback" not in r.stderr, r.stderr + r.stdout)
    r = subprocess.run(
        [sys.executable, "-c",
         "import sys; sys.path.insert(0, %r); import evolve; evolve.refuse_leaks(%r); print('ok')" % (HERE, clean)],
        capture_output=True, text=True)
    check("refuse_leaks lets clean evidence through", r.returncode == 0 and "ok" in r.stdout, r.stderr + r.stdout)
else:
    check("refuse_leaks exits non-zero on a leak", False, "missing")
    check("refuse_leaks lets clean evidence through", False, "missing")

# propose() must scan before it asks the model
src = open(os.path.join(HERE, "evolve.py")).read()
prop = src.split("def propose", 1)[-1].split("\ndef ", 1)[0]
check("propose scans evidence before ask_model",
      "refuse_leaks" in prop and prop.find("refuse_leaks") < prop.find("ask_model"))

# --- canary in every prompt, checker and expected file ---
CANARY_LINE_MARK = "AWL CANARY GUID"
need = []
missing = []
for task in sorted(os.listdir(os.path.join(HERE, "tasks"))):
    d = os.path.join(HERE, "tasks", task)
    if not os.path.isdir(d):
        continue
    for dirpath, _, files in os.walk(d):
        rel = os.path.relpath(dirpath, d)
        if rel == "setup" or rel.startswith("setup" + os.sep):
            continue
        for f in files:
            if f in ("prompt.txt", "check.sh", "probe.sh", "hidden_expected.txt", "golden.txt", "expected.json", "key.json") \
                    or f.startswith("hidden_test."):
                p = os.path.join(dirpath, f)
                need.append(p)
                if CANARY_LINE_MARK not in open(p, errors="replace").read() or canary not in open(p, errors="replace").read():
                    missing.append(os.path.relpath(p, HERE))
check("canary is in every prompt, checker and expected file", need and not missing,
      f"{len(missing)} missing, e.g. {missing[:5]}")

# adapters strip the canary so the model does not see it
common = open(os.path.join(HERE, "adapters", "common.sh")).read()
check("adapters strip the canary from the prompt", "CANARY" in common or "canary" in common.lower())

# --- isolation: unique run dirs, per-run HOME and STATE ---
run_py = open(os.path.join(HERE, "run.py")).read()
check("run.py puts the pid in the run id", "getpid" in run_py)
check("run.py makes the run dir private", "0o700" in run_py or "0o700" in run_py.replace(" ", ""))

# Source common.sh the way an adapter does, with a planted real home and a per-run ARENA_HOME.
w = tempfile.mkdtemp()
real = os.path.join(w, "real-home")
arena_home = os.path.join(w, "run.home")
wd = os.path.join(w, "wd")
os.makedirs(os.path.join(real, ".local/state/omarchy/local-ai"))
os.makedirs(os.path.join(real, ".local/state/awl-arena/awl"))
open(os.path.join(real, ".local/state/omarchy/local-ai/gateway.key"), "w").write("k\n")
open(os.path.join(real, ".local/state/awl-arena/awl/secret-from-other-run"), "w").write("OTHER\n")
os.makedirs(wd)
prompt = os.path.join(w, "prompt.txt")
open(prompt, "w").write("do the task\n" + (open(os.path.join(HERE, "canary.txt")).read() if os.path.exists(os.path.join(HERE, "canary.txt")) else "CANARY\n"))
script = f"""
set -eu
HOME={real!r}
ARENA_HOME={arena_home!r}
. {os.path.join(HERE, "adapters", "common.sh")!r} {wd!r} {prompt!r} http://127.0.0.1:9 model
printf 'HOME=%s\\n' "$HOME"
printf 'STATE=%s\\n' "$STATE"
printf 'PROMPT=%s\\n' "$PROMPT"
ls "$STATE/awl" 2>/dev/null || true
"""
r = subprocess.run(["bash", "-c", script], capture_output=True, text=True)
out = r.stdout
check("adapter HOME is the per-run ARENA_HOME", r.returncode == 0 and f"HOME={arena_home}" in out, r.stderr + out)
check("adapter STATE lives under the per-run HOME", f"STATE={arena_home}/.local/state/awl-arena" in out, out)
check("another run's session dir is not visible in this STATE", "secret-from-other-run" not in out, out)
check("the prompt the harness gets has no canary", canary not in out.split("PROMPT=", 1)[-1], out)

# two concurrent run homes: a file planted in A is absent from B
a_home, b_home = os.path.join(w, "a.home"), os.path.join(w, "b.home")
for h, secret in ((a_home, "RUN-A-SECRET"), (b_home, "RUN-B-SECRET")):
    env_script = f"""
set -eu
HOME={real!r}
ARENA_HOME={h!r}
. {os.path.join(HERE, "adapters", "common.sh")!r} {wd!r} {prompt!r} http://127.0.0.1:9 model
mkdir -p "$STATE/awl"
echo {secret} > "$STATE/awl/session"
"""
    subprocess.run(["bash", "-c", env_script], check=False, capture_output=True, text=True)
a_sees_b = os.path.exists(os.path.join(a_home, ".local/state/awl-arena/awl/session")) and \
    open(os.path.join(a_home, ".local/state/awl-arena/awl/session")).read().strip() == "RUN-B-SECRET"
b_has_own = os.path.exists(os.path.join(b_home, ".local/state/awl-arena/awl/session"))
check("run B's session is not in run A's home", b_has_own and not a_sees_b,
      f"b_has_own={b_has_own} a_sees_b={a_sees_b}")

# TB trial overlay blocks the hosts the egress check found reachable
overlay = open(os.path.join(HERE, "harbor", "gateway-net.yaml.in")).read()
for host in ("github.com", "raw.githubusercontent.com", "huggingface.co", "hf.co"):
    check(f"trial overlay blocks {host}", host in overlay and "127.0.0.1" in overlay, overlay)

# reports print the restriction
rep = open(os.path.join(HERE, "report.py")).read()
tb = open(os.path.join(HERE, "tb_report.py")).read()
check("report.py says arena host harnesses map those hosts to loopback",
      "arena egress" in rep and "127.0.0.1" in rep)
run_py = open(os.path.join(HERE, "run.py")).read()
check("run.py starts each harness through the host egress helper", "host-egress.sh" in run_py)
check("tb_report.py prints the trial egress restriction", "egress" in tb.lower() or "github.com" in tb)
check("tb_report.py names the terminus-2 host block", "terminus-2" in tb and "127.0.0.1" in tb)
tb_sh = open(os.path.join(HERE, "tb.sh")).read()
check("tb.sh runs terminus-2 through the host egress helper",
      "host-egress.sh" in tb_sh and "terminus-2" in tb_sh)

# Host path terminus-2 uses: GitHub and Hugging Face must be blocked, loopback and another host must not.
helper = os.path.join(HERE, "harbor", "host-egress.sh")
host_probe = r"""
import urllib.request
def hit(u):
    try:
        urllib.request.urlopen(u, timeout=8)
        return "REACHABLE"
    except Exception:
        return "BLOCKED"
print(hit("https://github.com"), hit("https://huggingface.co"), hit("https://pypi.org"))
"""
plain = subprocess.run([sys.executable, "-c", host_probe], capture_output=True, text=True)
check("host path can reach github.com before the terminus-2 block",
      plain.returncode == 0 and plain.stdout.split()[:1] == ["REACHABLE"], plain.stdout + plain.stderr)
blocked = subprocess.run([helper, sys.executable, "-c", host_probe], capture_output=True, text=True)
check("terminus-2 host helper blocks GitHub and Hugging Face and leaves pypi.org",
      blocked.returncode == 0 and blocked.stdout.strip() == "BLOCKED BLOCKED REACHABLE",
      blocked.stdout + blocked.stderr)
# loopback: the model proxy listens on 127.0.0.1
loop = subprocess.run(
    [helper, sys.executable, "-c",
     "import socket; s=socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(1); "
     "c=socket.create_connection(s.getsockname(), 2); print('LOOPBACK')"],
    capture_output=True, text=True)
check("terminus-2 host helper leaves 127.0.0.1 reachable",
      loop.returncode == 0 and "LOOPBACK" in loop.stdout, loop.stdout + loop.stderr)
after = subprocess.run([sys.executable, "-c", host_probe], capture_output=True, text=True)
check("host GitHub stays reachable outside the terminus-2 helper",
      after.returncode == 0 and after.stdout.split()[:1] == ["REACHABLE"], after.stdout + after.stderr)

# Arena harness path: same helper, from a workdir like /tmp/awl-arena. A raw IP is outside a hosts-file map.
wd = tempfile.mkdtemp(prefix="awl-arena-egress-")
name_probe = r"""
import urllib.request
def hit(u):
    try:
        urllib.request.urlopen(u, timeout=8)
        return "REACHABLE"
    except Exception:
        return "BLOCKED"
print(hit("https://github.com"), hit("https://huggingface.co"), hit("https://pypi.org"))
"""
plain_arena = subprocess.run([sys.executable, "-c", name_probe], cwd=wd, capture_output=True, text=True)
check("arena workdir can reach github.com before the harness block",
      plain_arena.returncode == 0 and plain_arena.stdout.split()[:1] == ["REACHABLE"],
      plain_arena.stdout + plain_arena.stderr)
blocked_arena = subprocess.run([helper, sys.executable, "-c", name_probe], cwd=wd, capture_output=True, text=True)
check("arena harness helper blocks GitHub and Hugging Face and leaves pypi.org",
      blocked_arena.returncode == 0 and blocked_arena.stdout.strip() == "BLOCKED BLOCKED REACHABLE",
      blocked_arena.stdout + blocked_arena.stderr)
gh_ip = socket.getaddrinfo("github.com", 443)[0][4][0]
raw_probe = r"""
import socket, ssl, sys
ip = sys.argv[1]
s = socket.create_connection((ip, 443), 8)
ss = ssl.create_default_context().wrap_socket(s, server_hostname="github.com")
ss.sendall(b"HEAD / HTTP/1.1\r\nHost: github.com\r\nConnection: close\r\n\r\n")
print("REACHABLE" if ss.recv(12).startswith(b"HTTP/") else "BLOCKED")
"""
raw_arena = subprocess.run([helper, sys.executable, "-c", raw_probe, gh_ip], cwd=wd, capture_output=True, text=True)
check("hosts-file map leaves a raw GitHub IP reachable",
      raw_arena.returncode == 0 and raw_arena.stdout.strip() == "REACHABLE",
      raw_arena.stdout + raw_arena.stderr)

# If Docker can start a container, prove extra_hosts blocks GitHub and leaves another host reachable.
def docker():
    for cmd in (["docker"], ["sudo", "-n", "docker"]):
        r = subprocess.run(cmd + ["info"], capture_output=True)
        if r.returncode == 0:
            return cmd
    return None

dcmd = docker()
if not dcmd:
    print("skip docker extra_hosts probe (Docker cannot start a container here)")
else:
    img = "alexgshaw/fix-git:20251031"
    have = subprocess.run(dcmd + ["image", "inspect", img], capture_output=True)
    if have.returncode != 0:
        print("skip docker extra_hosts probe (TB image %s is not installed)" % img)
    else:
        probe = r"""
import urllib.request
def hit(u):
    try:
        urllib.request.urlopen(u, timeout=8)
        return "REACHABLE"
    except Exception:
        return "BLOCKED"
print(hit("https://github.com"), hit("https://pypi.org"))
"""
        r = subprocess.run(
            dcmd + ["run", "--rm", "-i",
                    "--add-host", "github.com:127.0.0.1",
                    "--add-host", "huggingface.co:127.0.0.1",
                    img, "python3", "-c", probe],
            capture_output=True, text=True)
        check("extra_hosts blocks github.com and leaves pypi.org reachable",
              r.returncode == 0 and r.stdout.strip() == "BLOCKED REACHABLE", r.stdout + r.stderr)

sys.exit(1 if fails else 0)
