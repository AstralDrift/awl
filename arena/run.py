#!/usr/bin/env python3
"""Arena runner: same model, same tasks, different harnesses.

  arena/run.py t0                       # awl only, no GPU: budgets + e2e (seconds)
  arena/run.py t1 [--h "awl pi" | --h all] [--repeat 1]   # default awl vs pi; all = + omp grok
  arena/run.py t2 [--h ...] [--repeat 2] [--timeout 300] [--tasks a,b]
  arena/run.py t3 [...]                 # real coding/build tasks, 600 s timeout
  arena/run.py t4 [...]                 # long-horizon tasks (server, big log, migration, wrong fix, rules)
  arena/run.py t5 [...]                 # 40-100 steps in a small window: 8 issues, 40-file API move, spec implementation
  arena/run.py t6 [...]                 # harness stress: twin blocks, small-window migration, buried failure, watchers, floods, homonyms
  arena/run.py t3 --upstream openrouter [--model deepseek/deepseek-v4.1-flash] [--provider P] [--budget 1.50]
  arena/run.py t4 --switch-after K --switch-to MODEL [--switch-upstream URL] [--switch-reasoning keep|drop]

--deadline M gives awl AWL_DEADLINE = the timeout less M seconds (M=10: 290 s of a 300 s timeout), so it is
told the time it has and writes its final report before the runner kills it. Off by default: an A/B of a
deadline runs the same tier with and without it.

--upstream openrouter reads the key from ~/.local/state/awl-arena/openrouter.key (or
OPENROUTER_API_KEY). --budget (USD, default 1.50 there) stops starting new runs once the
proxy-recorded OpenRouter cost reaches it. Task workdirs live in /tmp/awl-arena/<ts>/, outside the
repo and home, so no harness picks up an unrelated AGENTS.md.

A task is tasks/<name>/{prompt.txt, setup/, check.sh, solve.sh} plus an optional setup.sh
(run in the fresh workdir) and hidden tests next to check.sh ($TASK points at the task dir).

Every harness talks to the model through proxy.py. Results go to
arena/results/<ts>.jsonl (one row per harness x task x repeat), then report.py prints the table.

Switch mode (#116): --switch-after K sends the first K chat requests of each run to the
starting model and later ones to --switch-to, keeping the transcript. A task's optional
`switch` file (one integer: the turn) overrides K. --switch-upstream URL (and
--switch-key-file) send the later requests to another server, for a local-to-cloud pair.
--switch-reasoning keep|drop is passed to the proxy (default keep). The live A/B is #166.
"""
import glob
import json
import os
import shutil
import signal
import subprocess
import sys
import time
import urllib.request

import ctx_mode

ROOT = os.path.dirname(os.path.abspath(__file__))
SANDBOX = "/tmp/awl-arena"
SESSIONS = ".local/state/awl-arena/awl/awl/sessions"  # awl's, under a run's home (adapters/common.sh, awl.sh)
OR_KEY = os.path.expanduser("~/.local/state/awl-arena/openrouter.key")
OR_MODEL = "deepseek/deepseek-v4.1-flash"
REPO = os.path.dirname(ROOT)
PAGE = os.sysconf("SC_PAGE_SIZE")


def arg(name, default):
    a = sys.argv
    return a[a.index(name) + 1] if name in a else default


def tier_tasks(tier):
    for line in open(os.path.join(ROOT, "tiers.txt")):
        k, _, v = line.partition(":")
        if k.strip() == tier:
            return v.split()
    sys.exit(f"unknown tier {tier}")


def gateway_key():
    try:
        return open(os.path.expanduser("~/.local/state/omarchy/local-ai/gateway.key")).read().strip()
    except OSError:
        return ""


def first_model(upstream):
    req = urllib.request.Request(upstream + "/v1/models", headers={"Authorization": "Bearer " + gateway_key()})
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return json.load(r)["data"][0]["id"]
    except Exception as e:  # noqa: BLE001 - any failure means "no model"
        sys.exit(f"ARENA: model server unreachable at {upstream} ({e}). Start a model in Omarchy Local AI first.")


def check_openrouter_model(model):
    try:
        with urllib.request.urlopen("https://openrouter.ai/api/v1/models", timeout=20) as r:
            ids = {m["id"] for m in json.load(r)["data"]}
    except Exception as e:  # noqa: BLE001
        sys.exit(f"ARENA: cannot reach OpenRouter ({e})")
    if model not in ids:
        sys.exit(f"ARENA: OpenRouter has no model {model}")


def awl_bin():  # as adapters/awl.sh picks it
    return os.environ.get("AWL_BIN") or os.path.join(REPO, "zig-out/bin/awl")


def version(h):
    cmd = [awl_bin(), "--version"] if h.startswith("awl") else [h, "--version"]
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
        return (out.stdout or out.stderr).strip().splitlines()[0][:80]
    except Exception:  # noqa: BLE001
        return "unknown"


def children():
    """{pid: its child pids} of every process."""
    kids = {}
    for p in os.listdir("/proc"):
        if not p.isdigit():
            continue
        try:
            with open(f"/proc/{p}/stat") as f:
                s = f.read()
            ppid = int(s[s.rindex(")") + 2:].split()[1])
            kids.setdefault(ppid, []).append(int(p))
        except (OSError, ValueError):
            pass
    return kids


def harness_pid(pid, kids):
    """The harness's own process under the started one; None while only what starts it runs. The adapter and the
    egress helper exec, but for an ordinary user the helper goes through sudo, which stays as the parent."""
    while True:
        try:
            with open(f"/proc/{pid}/comm") as f:
                comm = f.read().strip()
        except OSError:
            return None
        if comm != "sudo":
            return None if comm.endswith(".sh") or comm in ("unshare", "setpriv") else pid
        if not kids.get(pid):
            return None
        pid = kids[pid][0]


def tree_rss(root, kids):
    """(total RSS of root and all descendants, RSS of root) in KB."""
    total, main, stack = 0, 0, [root]
    while stack:
        pid = stack.pop()
        try:
            with open(f"/proc/{pid}/statm") as f:
                kb = int(f.read().split()[1]) * PAGE // 1024
        except (OSError, ValueError, IndexError):
            kb = 0
        total += kb
        if pid == root:
            main = kb
        stack.extend(kids.get(pid, []))
    return total, main


def end_run(pgid, home):
    """Kill what a run left behind: its process group, and by its ARENA_HOME whatever has a session of its own."""
    try:
        os.killpg(pgid, signal.SIGKILL)
    except OSError:
        pass
    mark = b"ARENA_HOME=" + os.fsencode(home)
    for p in filter(str.isdigit, os.listdir("/proc")):
        try:
            with open(f"/proc/{p}/environ", "rb") as f:
                left = mark in f.read().split(b"\0")
            if left:
                os.kill(int(p), signal.SIGKILL)
        except OSError:
            pass


def tool_env():
    """PATH with the repo's mise zig first, so tasks build outside the repo."""
    env = dict(os.environ)
    try:
        z = subprocess.run(["mise", "where", "zig"], cwd=REPO, capture_output=True, text=True, timeout=20).stdout.strip()
        if z:
            env["PATH"] = z + os.pathsep + env["PATH"]
    except (OSError, subprocess.TimeoutExpired):
        pass
    env.setdefault("ARENA_CTX", "180224")
    return env


def spent(outdir):
    total = 0.0
    pdir = os.path.join(outdir, "proxy")
    for f in os.listdir(pdir) if os.path.isdir(pdir) else []:
        if f.endswith(".jsonl"):
            total += sum(json.loads(l).get("cost", 0) or 0 for l in open(os.path.join(pdir, f)))
    return total


def run_one(h, task, rep, base, model, timeout, outdir, wd_root, env0):
    rid = f"{h}-{task}-{rep}"
    wd = os.path.join(wd_root, rid)
    shutil.rmtree(wd, ignore_errors=True)
    tdir = os.path.join(ROOT, "tasks", task)
    shutil.copytree(os.path.join(tdir, "setup"), wd)
    env = dict(env0, SETUP=os.path.join(tdir, "setup"), TASK=tdir, ARENA_HOME=wd + ".home")
    shutil.rmtree(env["ARENA_HOME"], ignore_errors=True)
    # The window the harness is told: the task's own (forces compaction), and/or ARENA_CTX when set
    # explicitly (the smaller wins), so a context-strategy A/B can make every task overflow.
    wins = [int(open(os.path.join(tdir, "ctx")).read().strip())] if os.path.exists(os.path.join(tdir, "ctx")) else []
    wins += [int(os.environ["ARENA_CTX"])] if os.environ.get("ARENA_CTX") else []
    if wins:
        env["ARENA_CTX"] = str(min(wins))
        os.makedirs(os.path.join(outdir, "proxy"), exist_ok=True)  # the proxy answers /v1/models with it for this run
        with open(os.path.join(outdir, "proxy", rid + ".ctx"), "w") as f:
            f.write(f"{model}\n{env['ARENA_CTX']}\n")
    sw_to = arg("--switch-to", "")
    sw_after = None
    if os.path.exists(os.path.join(tdir, "switch")):
        sw_after = int(open(os.path.join(tdir, "switch")).read().strip())
    elif "--switch-after" in sys.argv:
        sw_after = int(arg("--switch-after", "0"))
    if sw_after is not None and sw_to:
        os.makedirs(os.path.join(outdir, "proxy"), exist_ok=True)
        line = f"{sw_after} {sw_to}"
        if arg("--switch-upstream", ""):
            line += " " + arg("--switch-upstream", "")
        with open(os.path.join(outdir, "proxy", rid + ".switch"), "w") as f:
            f.write(line + "\n")
    if os.path.exists(os.path.join(tdir, "setup.sh")):
        subprocess.run(["sh", os.path.join(tdir, "setup.sh")], cwd=wd, env=env, check=True, capture_output=True)
    prompt = os.path.join(ROOT, "tasks", task, "prompt.txt")
    log = open(os.path.join(outdir, "logs", rid + ".log"), "w")
    seen = os.path.join(outdir, "logs", rid + ".egress")  # made here, so it is not root's: the helper adds to it as root
    open(seen, "w").close()
    t0 = time.time()
    # Host harnesses (pi, opencode, omp, grok, awl) share the host network. Map GitHub and Hugging Face
    # to 127.0.0.1 for this process only. setup.sh and check.sh stay outside that map. The model proxy
    # stays on 127.0.0.1. A request to the raw IP is not stopped by a hosts-file map. The helper records what it mapped.
    p = subprocess.Popen([os.path.join(ROOT, "harbor", "host-egress.sh"),
                          os.path.join(ROOT, "adapters", h + ".sh"), wd, prompt, f"{base}/run/{rid}", model],
                         stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL, start_new_session=True,
                         env=dict(env, EGRESS_RECORD=seen))
    peak_tree = peak_main = 0
    timed_out = stalled = False
    while p.poll() is None:
        kids = children()
        harness = harness_pid(p.pid, kids)
        if harness:
            t, m = tree_rss(harness, kids)
            peak_tree, peak_main = max(peak_tree, t), max(peak_main, m)
        # stall watchdog: no first request in 120 s, or none for 300 s -> stop now, not at the timeout
        # activity = a finished request (.jsonl) or bytes streaming in (.active heartbeat from the proxy)
        acts = [os.path.getmtime(f) for f in (os.path.join(outdir, "proxy", rid + ".jsonl"),
                                               os.path.join(outdir, "proxy", rid + ".active")) if os.path.exists(f)]
        idle = time.time() - (max(acts) if acts else t0)
        if idle > (300 if acts else 120):
            stalled = True
        if time.time() - t0 > timeout or stalled:
            timed_out = True
            end_run(p.pid, env["ARENA_HOME"])
            p.wait()
            break
        time.sleep(0.02)
    wall = time.time() - t0
    # The check sees the machine as the harness left it: some tasks ask that nothing is left running, and killing
    # first would clear that up for a harness whose commands share its process group and not for one that gives
    # them a session of their own.
    ok, why = False, "stalled (no model request)" if stalled else "timeout"
    if not timed_out:
        try:
            c = subprocess.run(["sh", os.path.join(tdir, "check.sh")], cwd=wd, env=env, capture_output=True,
                               text=True, errors="replace", timeout=120)
            ok = c.returncode == 0
            why = "" if ok else ((c.stdout + c.stderr).strip().splitlines() or ["check failed"])[-1][:200]
        except subprocess.TimeoutExpired:
            why = "check timed out"
    probe = None  # a task's probe.sh checks one thing apart from the pass (recall: the exact detail was used)
    if os.path.exists(os.path.join(tdir, "probe.sh")):
        try:
            probe = subprocess.run(["sh", os.path.join(tdir, "probe.sh")], cwd=wd, env=env, capture_output=True, timeout=60).returncode == 0
        except subprocess.TimeoutExpired:
            probe = False
    end_run(p.pid, env["ARENA_HOME"])
    try:
        with open(seen) as f:
            egress = json.loads(f.readline())
    except (OSError, ValueError):  # no record: the report says unknown
        egress = None
    reqs = []
    pf = os.path.join(outdir, "proxy", rid + ".jsonl")
    if timed_out:  # the proxy records the reply the kill cut off once its write fails: wait for that line
        killed = time.time()
        while time.time() - killed < 5 and not (os.path.exists(pf) and os.path.getmtime(pf) >= killed - 0.5):
            time.sleep(0.1)
    if os.path.exists(pf):
        reqs = [json.loads(l) for l in open(pf)]
    model_s = sum(r["model_s"] for r in reqs)
    # a run that timed out inside one endless reply is the model running away, not the harness being slow
    if timed_out and not stalled and reqs and reqs[-1].get("cut") and reqs[-1].get("completion_tokens", 0) >= 8000:
        why = f"runaway: {reqs[-1]['completion_tokens']} tokens in one reply"
    if not ok and not timed_out and p.returncode and not reqs:  # it never started: a refused flag, a missing program
        why = f"exit {p.returncode} without a model request: see logs/{rid}.log"
    return {
        "harness": h, "task": task, "rep": rep, "success": ok, "probe": probe, "why": why, "timed_out": timed_out, "exit": p.returncode, "egress": egress,
        "wall_s": round(wall, 2), "model_s": round(model_s, 2), "harness_s": round(wall - model_s, 2),
        "turns": len(reqs), "tool_calls": sum(r["tool_calls"] for r in reqs),
        "prompt_tokens": sum(r["prompt_tokens"] for r in reqs),
        "completion_tokens": sum(r["completion_tokens"] for r in reqs),
        "cached_tokens": sum(r["cached_tokens"] for r in reqs),
        "bytes_sent": sum(r["bytes_sent"] for r in reqs),
        "first_prompt_bytes": reqs[0]["bytes_sent"] if reqs else 0,
        "peak_tree_kb": peak_tree, "peak_main_kb": peak_main,
        "cost": round(sum(r.get("cost", 0) or 0 for r in reqs), 5), "retries": sum(r.get("retries", 0) for r in reqs),
        "providers": sorted({r["provider"] for r in reqs if r.get("provider")}),
        **switch_cols(reqs, env["ARENA_HOME"], h),
    }


def switch_cols(reqs, home, harness):
    """Before/after columns for a switch run: tools, prompt tokens, cache misses, refusals."""
    if not any(r.get("switched") for r in reqs) and "--switch-to" not in sys.argv:
        return {}
    cut = next((i for i, r in enumerate(reqs) if r.get("switched")), len(reqs))
    before, after = reqs[:cut], reqs[cut:]

    def n(rs, k):
        return sum(r.get(k, 0) or 0 for r in rs)

    def misses(rs):
        return sum(1 for r in rs if not r.get("cached_tokens"))

    out = {
        "switch_after": cut, "switch_to": arg("--switch-to", ""),
        "tools_before": n(before, "tool_calls"), "tools_after": n(after, "tool_calls"),
        "prompt_before": n(before, "prompt_tokens"), "prompt_after": n(after, "prompt_tokens"),
        "cache_miss_before": misses(before), "cache_miss_after": misses(after),
        "refused_before": 0, "refused_after": 0, "next_after_refuse": [],
    }
    if not str(harness).startswith("awl"):
        return out
    sessions = glob.glob(os.path.join(glob.escape(home), SESSIONS, "*.jsonl"))
    if not sessions:
        return out
    req_n, pending_refuse = 0, False
    after_sw = False
    for line in open(max(sessions, key=os.path.getmtime)):
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        if rec.get("awl") == "request":
            req_n += 1
            after_sw = req_n > cut
        if rec.get("awl") == "tool":
            if rec.get("status") == "refused":
                out["refused_after" if after_sw else "refused_before"] += 1
                pending_refuse = True
            elif pending_refuse:
                out["next_after_refuse"].append(rec.get("tool") or "")
                pending_refuse = False
    return out


def main():
    known = {"t0"} | {l.split(":")[0].strip() for l in open(os.path.join(ROOT, "tiers.txt")) if ":" in l}
    if len(sys.argv) < 2 or sys.argv[1] not in known:
        sys.exit(__doc__)
    tier = sys.argv[1]
    if tier == "t0":
        zig = ["mise", "exec", "--", "zig", "build"]
        rc = subprocess.run(zig + ["check", "e2e", "--summary", "none"], cwd=REPO).returncode
        sys.exit(rc)
    # Default: awl vs pi, the closest rival (cheapest comparison). --h all for a full baseline per new tier.
    harnesses = arg("--h", "awl pi").split()
    if harnesses == ["all"]:
        harnesses = "awl pi omp grok".split()
    try:
        context = ctx_mode.strategy(awl_bin()) if any(h.startswith("awl") for h in harnesses) else None
    except ValueError as e:
        sys.exit(f"ARENA: {e}")
    repeat = int(arg("--repeat", "1" if tier == "t1" else "2"))
    timeout = int(arg("--timeout", {"t5": "1200", "t6": "900", "t3": "600", "t4": "600"}.get(tier, "300")))
    tasks = arg("--tasks", "").split(",") if "--tasks" in sys.argv else tier_tasks(tier)
    upstream = arg("--upstream", "http://127.0.0.1:12434")
    env0 = tool_env()
    deadline = arg("--deadline", "")  # margin in seconds: awl's AWL_DEADLINE is the timeout less it
    if deadline:
        env0["AWL_DEADLINE"] = str(max(timeout - int(deadline), 1))
    pargs = []
    provider = arg("--provider", "")
    if upstream == "openrouter":
        key = OR_KEY if os.path.exists(OR_KEY) else ""
        if not key and not os.environ.get("OPENROUTER_API_KEY"):
            sys.exit(f"ARENA: no OpenRouter key. Save it to {OR_KEY} (chmod 600) or export OPENROUTER_API_KEY.")
        upstream = "https://openrouter.ai/api"
        model = arg("--model", OR_MODEL)
        check_openrouter_model(model)
        pargs = ["--model", model, "--ctx", env0["ARENA_CTX"]] + (["--key-file", key] if key else [])
        pargs += ["--provider", provider] if provider else []
        if "--keep-reasoning" in sys.argv:  # each harness sends its own reasoning setting
            pargs += ["--keep-reasoning-params"]
        budget = float(arg("--budget", "1.50"))
    else:
        model = arg("--model", None) or first_model(upstream)
        budget = float(arg("--budget", "0"))
    # --reasoning LEVEL: the proxy sets reasoning_effort=LEVEL on every chat request, so every harness runs at the
    # same effort (and a value the server rejects, e.g. Hermes's "none" on tqLLM, never reaches it)
    reasoning = arg("--reasoning", "")
    pargs += ["--reasoning", reasoning] if reasoning else []
    sets = arg("--set", "")  # k=v,k=v: the same request fields (sampling) on every request, every harness
    pargs += ["--set", sets] if sets else []
    if "--switch-to" in sys.argv:
        pargs += ["--switch-to", arg("--switch-to", "")]
        if "--switch-after" in sys.argv:
            pargs += ["--switch-after", arg("--switch-after", "0")]
        if arg("--switch-upstream", ""):
            pargs += ["--switch-upstream", arg("--switch-upstream", "")]
        if arg("--switch-key-file", ""):
            pargs += ["--switch-key-file", arg("--switch-key-file", "")]
        sr = arg("--switch-reasoning", os.environ.get("AWL_SWITCH_REASONING", "keep"))
        if sr not in ("keep", "drop"):
            sys.exit("ARENA: --switch-reasoning must be keep or drop")
        pargs += ["--switch-reasoning", sr]
        if sr == "drop":
            env0["AWL_SWITCH_REASONING"] = "drop"

    ts = time.strftime("%Y%m%d-%H%M%S") + f"-{os.getpid()}-{int(time.time() * 1000) % 1000:03d}"
    outdir = os.path.join(ROOT, "results", ts)
    os.makedirs(os.path.join(outdir, "logs"))
    os.chmod(outdir, 0o700)
    wd_root = os.path.join(SANDBOX, ts)
    os.makedirs(wd_root, mode=0o700, exist_ok=True)
    os.chmod(wd_root, 0o700)
    proxy = subprocess.Popen([sys.executable, os.path.join(ROOT, "proxy.py"), "--upstream", upstream,
                              "--out", os.path.join(outdir, "proxy")] + pargs, stdout=subprocess.PIPE)
    base = f"http://127.0.0.1:{proxy.stdout.readline().decode().strip()}"
    results = os.path.join(ROOT, "results", ts + ".jsonl")
    meta = {"meta": True, "tier": tier, "model": model, "ts": ts, "upstream": upstream, "provider": provider,
            "ctx": int(env0["ARENA_CTX"]), "budget": budget, "keep_reasoning": "--keep-reasoning" in sys.argv,
            "reasoning": reasoning, "set": sets, "deadline": env0.get("AWL_DEADLINE", ""), "recipe": arg("--recipe", ""),
            "awl_reasoning": os.environ.get("AWL_REASONING", ""), "total": repeat * len(tasks) * len(harnesses), "versions": {h: version(h) for h in harnesses},
            "context": context,  # awl's context strategy; None: no awl here, or its binary does not say
            "switch_after": arg("--switch-after", ""), "switch_to": arg("--switch-to", ""),
            "switch_upstream": arg("--switch-upstream", ""),
            "switch_reasoning": arg("--switch-reasoning", os.environ.get("AWL_SWITCH_REASONING", "keep")) if "--switch-to" in sys.argv else ""}
    with open(results, "w") as f:
        f.write(json.dumps(meta) + "\n")
    print(f"arena {tier}: {len(tasks)} tasks x {len(harnesses)} harnesses x {repeat} on {model}")
    for k, v in meta["versions"].items():
        print(f"  {k}: {v}")
    stopped = False
    try:
        for rep in range(repeat):
            for i, task in enumerate(tasks):
                # the harness that goes first changes from task to task, so none always meets a cold model or cache
                k = (rep * len(tasks) + i) % len(harnesses)
                for h in harnesses[k:] + harnesses[:k]:
                    if budget and spent(outdir) >= budget:
                        stopped = True
                        break
                    r = run_one(h, task, rep, base, model, timeout, outdir, wd_root, env0)
                    with open(results, "a") as f:
                        f.write(json.dumps(r) + "\n")
                    print(f"  {'PASS' if r['success'] else 'fail'}  {h:5} {task:12} {r['wall_s']:6.1f}s  "
                          f"turns {r['turns']:2}  prompt {r['prompt_tokens']:7}  tree {r['peak_tree_kb'] / 1024:6.1f} MB"
                          + (f"  ({r['why']})" if r["why"] else ""),
                          flush=True)
                if stopped:
                    break
            if stopped:
                break
    finally:
        proxy.kill()
    if budget:
        print(f"spent ${spent(outdir):.3f} of ${budget:.2f} budget" + ("  (STOPPED: budget reached)" if stopped else ""))
    subprocess.run([sys.executable, os.path.join(ROOT, "report.py"), results])


if __name__ == "__main__":
    main()
