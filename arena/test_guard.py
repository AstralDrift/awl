#!/usr/bin/env python3
"""Offline checks for issue #132: evolve evidence scan, task canaries, run isolation.
Where github.com can be reached, live probes of the host block run too.

  python3 arena/test_guard.py
"""
import glob
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import evolve  # noqa: E402
import run  # noqa: E402
import stats  # noqa: E402

fails = 0


def check(name, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else (f": {detail}" if detail else "")))
    fails += not cond


# --- evolve evidence must refuse checker / expected-output / canary strings ---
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
            if f in ("prompt.txt", "check.sh", "probe.sh", "hidden_expected.txt", "golden.txt", "expected.json") \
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
env | grep '^AWL_SETTINGS='
printf 'PROMPT=%s\\n' "$PROMPT"
ls "$STATE/awl" 2>/dev/null || true
"""
r = subprocess.run(["bash", "-c", script], capture_output=True, text=True)
out = r.stdout
check("adapter HOME is the per-run ARENA_HOME", r.returncode == 0 and f"HOME={arena_home}" in out, r.stderr + out)
check("adapter STATE lives under the per-run HOME", f"STATE={arena_home}/.local/state/awl-arena" in out, out)
check("the user's awl settings file does not reach a run", "AWL_SETTINGS=off\n" in out, out)
for f, start in (("dogfood.sh", "XDG_STATE_HOME=$out/state"), ("qa.sh", "XDG_STATE_HOME=$OUT/state")):
    line = [x for x in open(os.path.join(HERE, f)).read().splitlines() if start in x]
    check(f"{f} starts awl without the user's settings file", len(line) == 1 and "AWL_SETTINGS=off" in line[0], line)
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

# --- run.py on made-up runs: a copy of its layout with small adapters and tasks, no model and no proxy ---
tree = os.path.join(w, "arena")
FILES = {
    "adapters/refused.sh": '#!/bin/bash\necho 1 >"$1/server.pid"\nexit 3\n',  # the check fails: process 1 runs
    # for an ordinary user the real helper goes through sudo, which stays as the parent of the harness
    "harbor/host-egress.sh": '#!/bin/bash\ncase $1 in *big.sh) echo \'{"mapped":["hf.co"],"not_mapped":["github.com"]}\' >>"$EGRESS_RECORD" ;; esac\nexec "$(dirname "$0")/sudo" "$@"\n',
    "harbor/sudo": '#!/bin/bash\n"$@"\nexit $?\n',
    "adapters/big.sh": f"""#!/bin/bash
exec {sys.executable} -c 'import subprocess, time; b = bytearray(60 << 20); subprocess.run(["sleep", "0.6"])'
""",
    # what a harness's command leaves behind: in the harness's process group, in a session of its own, or stopped
    "adapters/group.sh": '#!/bin/bash\ncd "$1"\nsleep 300 &\necho $! >server.pid\n',
    "adapters/session.sh": "#!/bin/bash\ncd \"$1\"\nsetsid sh -c 'echo $$ >server.pid; exec sleep 300' &\nuntil [ -s server.pid ]; do sleep 0.01; done\n",
    "adapters/stopped.sh": '#!/bin/bash\ncd "$1"\nsleep 300 &\necho $! >server.pid\nkill $!\nwait\n',
    "adapters/late.sh": "#!/bin/bash\ncd \"$1\"\nsetsid sh -c 'echo $$ >server.pid; exec sleep 300' &\nexec sleep 300\n",
    "tasks/t/setup/a": "",
    "tasks/t/prompt.txt": "x\n",
    "tasks/t/check.sh": "[ -f server.pid ] || exit 0\n"
                        "case $(cut -d' ' -f3 /proc/$(cat server.pid)/stat 2>/dev/null) in '' | Z) ;; *) echo left running; exit 1 ;; esac\n",
}
for f, text in FILES.items():
    os.makedirs(os.path.dirname(os.path.join(tree, f)), exist_ok=True)
    open(os.path.join(tree, f), "w").write(text)
    os.chmod(os.path.join(tree, f), 0o755)
os.makedirs(os.path.join(tree, "logs"))


def go(harness, timeout=30):
    return run.run_one(harness, "t", 0, "http://127.0.0.1:9", "m", timeout, tree, os.path.join(tree, "wd"), dict(os.environ))


def alive(harness):
    """Whether the process the harness left still runs, after a moment for the kill to land."""
    for _ in range(40):
        try:
            if open(f"/proc/{open(os.path.join(tree, 'wd', harness + '-t-0', 'server.pid')).read().strip()}/stat").read().rsplit(")", 1)[1].split()[0] == "Z":
                return False
        except OSError:
            return False
        time.sleep(0.05)
    return True


was, run.ROOT = run.ROOT, tree
try:
    r = go("big")
    check("peak memory is the harness's when sudo stays as its parent", r["success"] and r["peak_main_kb"] > 60 << 10
          and r["peak_tree_kb"] > r["peak_main_kb"], r)
    check("a run's row holds what the helper saw, and a failed check there does not fail the run",
          r["success"] and r.get("egress") == {"mapped": ["hf.co"], "not_mapped": ["github.com"]}, r)
    r = {h: go(h) for h in ("group", "session", "stopped")}
    check("a process left running fails the check whichever process group the harness gave it",
          [(r[h]["success"], r[h]["why"]) for h in r] == [(False, "left running"), (False, "left running"), (True, "")], r)
    check("and is gone after the check", not alive("group") and not alive("session"))
    r = go("late", timeout=1)
    check("a run stopped at its time limit leaves nothing for the next one", r["timed_out"] and not alive("late"), r)
    r = go("refused")
    check("a harness that exits without a model request is named with its exit code, and stays an infra failure",
          r["why"] == "exit 3 without a model request: see logs/refused-t-0.log" and stats.failure_class(r) == "infra", r)
    check("a run without a record of the helper says so", r.get("egress", "") is None, r)
finally:
    run.ROOT = was

# the opencode adapter: a stand-in that refuses, as opencode does, a flag that 1.x or 2.x lacks
stub = os.path.join(w, "stub")
os.makedirs(stub)
open(os.path.join(stub, "opencode"), "w").write("""#!/bin/bash
[ "$1" = run ] || exit 1
shift
while [ $# -gt 1 ]; do
  case $1 in --auto) shift ;; --title | --model) shift 2 ;; *) echo "unknown flag $1"; exit 1 ;; esac
done
printf '%s\\n' "$1" "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME" "$XDG_CACHE_HOME"
""")
os.chmod(os.path.join(stub, "opencode"), 0o755)
oc_home = os.path.join(w, "oc.home")
r = subprocess.run([os.path.join(HERE, "adapters", "opencode.sh"), wd, prompt, "http://127.0.0.1:9", "m"], capture_output=True, text=True,
                   env=dict(os.environ, HOME=real, ARENA_HOME=oc_home, PATH=stub + os.pathsep + os.environ["PATH"]))
out = r.stdout.splitlines()
check("the opencode adapter uses only flags that opencode 1.x and 2.x both have", r.returncode == 0 and out[:1] == ["do the task"], r.stdout + r.stderr)
check("and gives opencode directories in the run's own home", len(out) == 5 and all(d.startswith(oc_home + os.sep) for d in out[1:]), out)

# a switch run's refusals are read from the session in the run's own home, not from another's
home = os.path.join(w, "sw.home")
for h, statuses in ((home, ["refused", "ok", "refused", "refused"]), (real, ["ok"] * 4)):
    os.makedirs(os.path.join(h, run.SESSIONS))
    with open(os.path.join(h, run.SESSIONS, "s.jsonl"), "w") as f:
        f.write("".join('{"awl":"request"}\n{"awl":"tool","tool":"bash","status":"%s"}\n' % s for s in statuses))
reqs = [{"switched": i >= 2, "tool_calls": 1, "prompt_tokens": 1} for i in range(4)]
was = os.environ.get("HOME")
os.environ["HOME"] = real
try:
    cols = run.switch_cols(reqs, home, "awl")
finally:
    os.environ["HOME"] = was or "/"
check("switch run: refusals before and after come from the run's own home", (cols["refused_before"], cols["refused_after"]) == (1, 2), cols)

# the results file names the binary the adapters run
other = os.path.join(w, "other-awl")
open(other, "w").write("#!/bin/sh\necho awl 9.9.9-other\n")
os.chmod(other, 0o755)
was = os.environ.get("AWL_BIN")
os.environ["AWL_BIN"] = other
try:
    check("the recorded version is AWL_BIN's", run.version("awl") == run.version("awl-plan") == "awl 9.9.9-other", run.version("awl"))
finally:
    del os.environ["AWL_BIN"]
    if was is not None:
        os.environ["AWL_BIN"] = was

# the overlay of the TB trials and the helper for the host map every host that serves benchmark data, and the same ones
helper = os.path.join(HERE, "harbor", "host-egress.sh")
HOSTS = """github.com www.github.com api.github.com gist.github.com codeload.github.com raw.githubusercontent.com
gist.githubusercontent.com objects.githubusercontent.com huggingface.co www.huggingface.co cdn-lfs.huggingface.co hf.co cdn-lfs.hf.co
cas-bridge.xethub.hf.co""".split()
extra = re.search(r'^    extra_hosts:\n((?:      - .*\n)+)', open(os.path.join(HERE, "harbor", "gateway-net.yaml.in")).read(), re.M)
overlay = dict(re.findall(r'^      - "([^":]+):([^"]+)"$', extra[1] if extra else "", re.M))
block = re.search(r"^HOSTS_BLOCK='(\S+) (.*)'$", open(helper).read(), re.M)
block = dict.fromkeys(block[2].split(), block[1]) if block else {}
for name, where in (("trial overlay", overlay), ("host helper", block)):
    missing = [h for h in HOSTS if where.get(h) != "127.0.0.1"]
    check(f"the {name} maps every benchmark host to 127.0.0.1", not missing, missing)
check("the trial overlay and the host helper map the same names", overlay == block, sorted(set(overlay.items()) ^ set(block.items())))

# the context strategy: run.py records it and refuses a mode that the binary does not know; ctx_ab.py names its rows by it
arena = os.path.join(w, "ctx", "arena")
for d in ("adapters", "harbor", "tasks/t/setup"):
    os.makedirs(os.path.join(arena, d))
for f in ("run.py", "ctx_mode.py", "proxy.py", "report.py", "stats.py", "frontier.py"):
    shutil.copy(os.path.join(HERE, f), arena)
text = open(os.path.join(arena, "run.py")).read()
open(os.path.join(arena, "run.py"), "w").write(text.replace('SANDBOX = "/tmp/awl-arena"', f"SANDBOX = {os.path.join(w, 'ctx', 'wd')!r}"))
for f, text in {"adapters/awl.sh": "#!/bin/bash\n", "harbor/host-egress.sh": '#!/bin/bash\nexec "$@"\n',
                "tasks/t/prompt.txt": "x\n", "tasks/t/check.sh": "exit 0\n", "tiers.txt": "t1: t\n"}.items():
    open(os.path.join(arena, f), "w").write(text)
    os.chmod(os.path.join(arena, f), 0o755)


def arena_run(knows, **env):
    """(run.py's exit, stderr, the results file or None) with a stand-in awl that holds the names `knows`."""
    awl = os.path.join(w, "ctx", "awl")
    open(awl, "w").write(f"#!/bin/sh\n# {knows}\necho awl 9.9.9\n")
    os.chmod(awl, 0o755)
    shutil.rmtree(os.path.join(arena, "results"), ignore_errors=True)
    clean = {k: v for k, v in os.environ.items() if k not in ("AWL_CTX_MODE", "AWL_ELIDE", "AWL_RESET_AT")}
    r = subprocess.run([sys.executable, os.path.join(arena, "run.py"), "t1", "--h", "awl", "--model", "m", "--upstream",
                        "http://127.0.0.1:9"], capture_output=True, text=True, env=dict(clean, AWL_BIN=awl, **env))
    files = glob.glob(os.path.join(arena, "results", "*.jsonl"))
    return r.returncode, r.stderr, [json.loads(l) for l in open(files[0])] if files else [{}]


NOW, OLD = "AWL_RESET_AT AWL_ELIDE", "AWL_RESET_AT AWL_ELIDE AWL_CTX_MODE"
FRESH = {"mode": "fresh", "elide": "off", "reset_at": "85"}
rc, err, rows = arena_run(NOW, AWL_CTX_MODE="compact")
check("run.py refuses AWL_CTX_MODE before the first run when awl does not know it",
      rc == 1 and "AWL_CTX_MODE is set (compact)" in err and rows == [{}], (rc, err, rows))
for name, knows, env, want in (("no setting is fresh", NOW, {}, FRESH),
                               ("the other two settings", NOW, {"AWL_ELIDE": "on", "AWL_RESET_AT": "70"}, dict(FRESH, elide="on", reset_at="70")),
                               ("an awl that knows compact runs, as compact", OLD, {"AWL_CTX_MODE": "compact"}, dict(FRESH, mode="compact")),
                               ("a file that names no setting is not guessed at", "", {}, None)):
    rc, err, rows = arena_run(knows, **env)
    check(f"run.py records the context strategy: {name}", rc == 0 and len(rows) == 2 and rows[0].get("context", "") == want, (rc, err, rows))


def ctx_ab(*metas):
    files = []
    for i, m in enumerate(metas):
        files.append(os.path.join(w, f"ab{i}.jsonl"))
        row = {"harness": "awl", "task": "t", "rep": 0, "success": True, "why": "", "wall_s": 1, "turns": 1, "prompt_tokens": 1, "completion_tokens": 1}
        open(files[-1], "w").write("".join(json.dumps(r) + "\n" for r in ({"meta": True, **m}, row, dict(row, harness="pi"))))
    r = subprocess.run([sys.executable, os.path.join(HERE, "ctx_ab.py"), *files, "--engine", "none"], capture_output=True, text=True)
    return r.returncode, [l.split(" | ")[0].strip("| ") for l in r.stdout.splitlines()[2:]], r.stderr


V8, V9 = {"versions": {"awl": "awl 0.8.0"}}, {"versions": {"awl": "awl 0.9.0"}}
got = ctx_ab(dict(V8, context=FRESH), dict(V8, context=dict(FRESH, mode="compact")))
check("ctx_ab.py names each row by its recorded strategy", got[:2] == (0, [
    "awl: compact, elide off, reset at 85% (awl 0.8.0)", "awl: fresh, elide off, reset at 85% (awl 0.8.0)", "pi"]), got)
got = ctx_ab(V8, V9)
check("ctx_ab.py says what an older file does not record", got[:2] == (0, ["awl: not recorded (awl 0.8.0)", "awl: not recorded (awl 0.9.0)", "pi"]), got)
got = ctx_ab(dict(V8, context=FRESH), dict(V9, context=FRESH))
check("ctx_ab.py compares no rows of the same strategy", got[0] == 1 and not got[1] and "the same context strategy" in got[2], got)

# report.py states the map only from the runs' own records (tb_report.py: test_tb_report.py)
GOOD, BAD = {"mapped": ["github.com", "hf.co"], "not_mapped": []}, {"mapped": ["hf.co"], "not_mapped": ["github.com"]}
for name, records, want in (
        ("a results file from before the records is unknown", [{}, {}], "unknown"),
        ("runs that left no record are unknown", [{"egress": None}], "unknown"),
        ("runs that saw the map are verified", [{"egress": GOOD}] * 2, "verified for 2 of 2 runs"),
        ("runs that differ are counted apart, and a failed one is named", [{"egress": GOOD}, {"egress": BAD}, {}],
         "verified for 1 of 3 runs; failed for 1 of 3 runs (pi-t-1: 1 of 2 names not mapped); unknown for 1 of 3 runs")):
    f = os.path.join(w, "egress.jsonl")
    open(f, "w").write("".join(json.dumps(r) + "\n" for r in [{"meta": True, "tier": "t1", "model": "m"}] + [
        {"harness": "pi", "task": "t", "rep": i, "success": True, **r} for i, r in enumerate(records)]))
    r = subprocess.run([sys.executable, os.path.join(HERE, "report.py"), f], capture_output=True, text=True)
    line = r.stdout.splitlines()[0] if r.stdout else ""
    note = " (the map: GitHub and Hugging Face hosts at 127.0.0.1 in /etc/hosts; a raw IP is not blocked)" if want != "unknown" else ""
    check(f"report.py: {name}", line == f"arena egress: {want}{note}", line + r.stderr)
run_py = open(os.path.join(HERE, "run.py")).read()
check("run.py starts each harness through the host egress helper", "host-egress.sh" in run_py)

# Host path terminus-2 uses: GitHub and Hugging Face must be blocked, loopback and another host must not.
names = sorted(overlay)
seen = subprocess.run([helper, sys.executable, "-c", """import socket, sys  # not getent: without a network it finds no address
for h in sys.argv[1:]:
    print(h, *{a[4][0] for a in socket.getaddrinfo(h, 443)})
print()
print(open("/etc/hosts").read())""", *HOSTS], capture_output=True, text=True)
found, _, hosts_file = seen.stdout.partition("\n\n")
check("under the helper each benchmark host resolves to 127.0.0.1 alone", found.splitlines() == [h + " 127.0.0.1" for h in HOSTS],
      found + seen.stderr)
check("and pypi.org is not in its hosts file", hosts_file != "" and "pypi.org" not in hosts_file.split(), hosts_file + seen.stderr)


def recorded(cmd, path=None, **env):
    """(what the helper wrote to EGRESS_RECORD, the command's output)"""
    path = path or os.path.join(tempfile.mkdtemp(dir=w), "record")
    p = subprocess.run([*cmd, "sh", "-c", 'echo "ran${EGRESS_RECORD+ with EGRESS_RECORD}"'], capture_output=True, text=True,
                       env=dict(os.environ, EGRESS_RECORD=path, **env))
    return json.loads(open(path).read()) if os.path.isfile(path) else p.stderr, p.stdout


rec, out = recorded([helper])
check("the helper records that every name of the trial overlay is mapped where the command runs",
      out == "ran\n" and isinstance(rec, dict) and sorted(rec["mapped"]) == names and rec["not_mapped"] == [], (rec, out))
nomount = os.path.join(w, "nomount")  # a mount that does nothing: /etc/hosts stays the host's own
os.makedirs(nomount)
open(os.path.join(nomount, "mount"), "w").write("#!/bin/sh\n")
os.chmod(os.path.join(nomount, "mount"), 0o755)
inside = [helper, "--inside", str(os.getuid()), str(os.getgid()), "-", "--"]
rec, out = recorded(inside, PATH=nomount + os.pathsep + os.environ["PATH"])
check("the helper records names that are not mapped, and the command runs", out == "ran\n" and isinstance(rec, dict)
      and sorted(rec["not_mapped"]) == names and rec["mapped"] == [], (rec, out))
rec, out = recorded(inside, path=os.path.join(w, "no", "such", "folder"), PATH=nomount + os.pathsep + os.environ["PATH"])
check("a record that cannot be written does not stop the command", out == "ran\n", (rec, out))
# sudo-rs: says that it ignores -E, drops the environment and stays as the parent. id, unshare and mount stand in for a user who is not root.
rs = os.path.join(w, "sudo-rs")
os.makedirs(rs)
for name, text in {
        "id": "echo 1000", "mount": "", "unshare": 'while [ "${1##*/}" != host-egress.sh ]; do shift; done; exec "$@"',
        "sudo": f"""for a; do [ "$a" != -E ] || echo "sudo: preserving the entire environment is not supported, '-E' is ignored" >&2; done
while case $1 in -*) ;; *) false ;; esac; do shift; done
printf '%s\\n' "$*" >>{rs}/commands
env -i PATH="$PATH" SUDO_USER=u "$@"
exit $?"""}.items():
    open(os.path.join(rs, name), "w").write(f"#!/bin/bash\n{text}\n")
    os.chmod(os.path.join(rs, name), 0o755)
env = {"PATH": rs + os.pathsep + os.environ["PATH"], "HOME": "/h", "MODEL_KEY": "k-1 'x' $y\nsecond line", "EMPTY": "", "UID": "1000", "EGRESS_RECORD": os.path.join(rs, "record")}
p = subprocess.run([helper, sys.executable, "-c", "import json, os; print(json.dumps(dict(os.environ))); raise SystemExit(7)"], capture_output=True, text=True, env=env)
got = {k: v for k, v in json.loads(p.stdout or "{}").items() if k not in ("_", "PWD", "OLDPWD", "SHLVL", "LC_CTYPE")}
del env["EGRESS_RECORD"], env["UID"]  # bash keeps UID to itself
check("with a sudo that drops the environment, the command still gets all of it, the record is made and its exit code comes back",
      got == env and p.returncode == 7 and p.stderr == "" and os.path.isfile(os.path.join(rs, "record")), (p.returncode, got, p.stderr))
keeps = os.path.join(rs, "sudo")  # and one that keeps it, says something all the same and runs the command in its own place
open(keeps, "w").write("#!/bin/bash\necho 'sudo: unable to resolve host x' >&2\nwhile case $1 in -*) ;; *) false ;; esac; do shift; done\nSUDO_USER=u exec \"$@\"\n")
p = subprocess.run([helper, sys.executable, "-c", "import os; print(os.environ.get('MODEL_KEY') == \"k-1 'x' $y\\nsecond line\", os.environ.get('SUDO_USER'))"],
                   capture_output=True, text=True, env=env)
check("a sudo that keeps the environment is used as before, whatever it says", p.returncode == 0 and p.stdout == "True u\n", (p.returncode, p.stdout, p.stderr))
text = open(keeps).read()
open(keeps, "w").write(text.replace("SUDO_USER=u", '[ "$1" != sh ] || exit 1\nSUDO_USER=u'))
p = subprocess.run([helper, "echo", "ran"], capture_output=True, text=True, env=env)
check("also one whose rules allow only true and unshare", p.returncode == 0 and p.stdout == "ran\n", (p.returncode, p.stdout, p.stderr))
check("and no value of it is on a command line", "k-1" not in open(os.path.join(rs, "commands")).read())
big = os.path.join(w, "hosts")  # a long blocklist, read by a copy of the helper: the record is made on the harness's time
open(big, "w").write("".join(f"0.0.0.0 ads{i}.example.com\n" for i in range(150000)) + "140.82.112.3 x github.com # hf.co\n"
                     + "".join(f"127.0.0.1 {n}\n" for n in names))
copy = os.path.join(w, "host-egress.sh")
open(copy, "w").write(open(helper).read().replace("/etc/hosts", big))
os.chmod(copy, 0o755)
t = time.time()
rec, out = recorded([copy, *inside[1:]], PATH=nomount + os.pathsep + os.environ["PATH"])
t = time.time() - t
check("a hosts file of 150,000 lines is recorded right, and in under 3 s", t < 3 and out == "ran\n" and isinstance(rec, dict)
      and rec["not_mapped"] == ["github.com"] and sorted(rec["mapped"] + ["github.com"]) == names, (round(t, 2), rec, out))

# loopback: the model proxy listens on 127.0.0.1
loop = subprocess.run(
    [helper, sys.executable, "-c",
     "import socket; s=socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(1); "
     "c=socket.create_connection(s.getsockname(), 2); print('LOOPBACK')"],
    capture_output=True, text=True)
check("terminus-2 host helper leaves 127.0.0.1 reachable",
      loop.returncode == 0 and "LOOPBACK" in loop.stdout, loop.stdout + loop.stderr)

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
online = plain.stdout.split()[:1] == ["REACHABLE"]
if not online:
    print("skip live probes of the host block (github.com cannot be reached here)")
else:
    blocked = subprocess.run([helper, sys.executable, "-c", host_probe], capture_output=True, text=True)
    check("terminus-2 host helper blocks GitHub and Hugging Face and leaves pypi.org",
          blocked.returncode == 0 and blocked.stdout.strip() == "BLOCKED BLOCKED REACHABLE",
          blocked.stdout + blocked.stderr)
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
if not online:
    print("skip docker extra_hosts probe (github.com cannot be reached here)")
elif not dcmd:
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
