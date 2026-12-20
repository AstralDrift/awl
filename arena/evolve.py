#!/usr/bin/env python3
"""Self-improvement loop for awl's harness (after Harness2's propose / probe / compose, with ground truth).

    arena/evolve.py init  NAME [--objective wall|tokens] [--env AWL_X=V ...]  (fixed for this state)
    arena/evolve.py step  NAME [--steps N] [--tasks a,b] [--upstream URL] [--timeout S] [--k K] [--simple]
    arena/evolve.py heldout NAME [--upstream URL]       held-out tier (t5): best vs the starting prompt, never shown to the proposer
    arena/evolve.py show  NAME
    arena/evolve.py profile NAME                        write the adopted lines as NAME/profile.txt, for AWL_PROFILE

What evolves: the system prompt (AWL_SYSTEM). One step:
  1. Evidence: the best prompt's latest arena results on the TUNE tasks. Each run's log (pass and fail) is written
     to NAME/ctx/STEP/ with the current prompt, lessons.md and the result rows. A log over 50,000 characters keeps
     its head and tail with a marker; the cap is never under 10,000.
  2. Propose: by default awl runs in Plan mode (AWL_MODE=plan, read-only) in that folder, with the proposer prompt
     as its task, and the <rationale> / <prompt> answer is parsed from its final reply. --simple keeps the old
     single-message path (result lines plus a short tail of each log) for small windows. Proposals that name a
     task or a task file are rejected (lessons must be general).
  3. Probe: the candidate runs the tune tasks once. If it passes at least as many and is >= 5% faster in total, both
     run again, and it is adopted only if, over BOTH runs pooled, it passes at least as many and is >= 5% faster
     (one lucky run does not count; with 6 tasks a run, a single noisy failure should not decide either way).
     Rule history: until 2026-10-26 04:05 the rerun alone decided (pass count first); changed after step 1, whose
     decision (rejected) stands as recorded.
  4. Lessons: adopted and rejected edits go to lessons.md with their numbers; the proposer sees them next time.
The held-out tier is never used for decisions inside a step. State lives in arena/evolve/NAME/.

--k K (after Harness2's propose / probe / compose): propose K candidates from the same evidence, probe each once,
then ask for one composed prompt that keeps what the contrasts support. KEEP is a valid composer answer: the best
prompt stays. The composed prompt is probed under the same adoption rule as a single edit. Two proposer roles:
general (how to work: tools, checking, finishing; may go into the shared prompt after its own A/B on a second model)
and model (what this model gets wrong; suffix only, so it can ship as a profile). Each is told what the other owns.
Candidates alternate general, model, ... so K=2 is one of each. K+1 probes per step (the K candidates and the
composition), then the paired rerun if the composition looks better. Without --k, a step still proposes one edit.

--objective tokens (after HarnessMinusMinus, arXiv 2610.32813, which searches a harness for fewer tokens per task at
the same success): "faster" above means >= 5% fewer tokens over the whole run instead of less wall time. Tokens are
every request's prompt plus completion tokens, failed and timed-out tasks included, as the arena proxy counted them
(a reply cut off without a usage event: estimated from its bytes). Both arms must have run every task (equal row
counts and the same tasks), and neither arm may have no tokens recorded (an upstream that sends no usage would
adopt anything). A step whose --tasks differ from the best prompt's last measure measures it again.
A failure that gives up early is cheap: equal passes compare tokens over every run, failures included.
A step keeps the objective it was started with: init records it, and step refuses another (the lessons' numbers
would mix). --env AWL_X=V (repeatable) runs every arm with that setting, to tune the prompt for a feature such as
AWL_THINKING=off; init records it the same way. AWL_* settings in your own shell reach every arm too, unrecorded.

profile: an evolved prompt is tuned on one model. When the best prompt is the starting prompt with lines added at
the end, those lines can ship as that model's profile (AWL_PROFILE=FILE, or an entry in src/prompts.zig after its
own A/B) instead of changing the prompt every model gets. An edit inside the starting prompt cannot be a suffix.
"""
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.request

ROOT = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(ROOT)
TUNE = "flaky feature-cli refactor multifile server wrongfix".split()   # from t3/t4
HELD_OUT_TIER = "t5"
MAX_PROMPT = 2000
LOG_CAP = 50_000   # characters kept of one run log; harness2 keeps 50,000 and refuses under 10,000
LOG_FLOOR = 10_000


def arg(name, default):
    if name in sys.argv and sys.argv[-1] == name:
        sys.exit(f"{name} needs a value")
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default


def args(name):
    """Every value given after `name` (a repeatable option)."""
    if sys.argv[-1] == name:
        sys.exit(f"{name} needs a value")
    return [sys.argv[i + 1] for i, a in enumerate(sys.argv[:-1]) if a == name]


OWNED = {"AWL_SYSTEM", "AWL_URL", "AWL_MODEL", "AWL_KEY", "AWL_BIN"}  # evolve's prompt, the adapter's endpoint, the binary


def env_pairs(pairs):
    """K=V strings to a dict of AWL_* settings; anything else is refused (an arm must differ only by awl's settings)."""
    out = {}
    for p in pairs:
        k, eq, v = p.partition("=")
        if not eq or not re.fullmatch(r"AWL_[A-Z0-9_]+", k) or k in OWNED:
            sys.exit(f"--env takes AWL_NAME=VALUE, not {', '.join(sorted(OWNED))} (evolve or the arena set those): {p!r}")
        if k in out:
            sys.exit(f"--env names {k} twice")
        out[k] = v
    return out


def base_prompt():
    src = open(os.path.join(REPO, "src", "agent.zig")).read()
    body = src.split("const base_prompt =", 1)[1].split("\n;", 1)[0]
    return "\n".join(l.strip()[2:] for l in body.splitlines() if l.strip().startswith("\\\\"))


def state(name):
    d = os.path.join(ROOT, "evolve", name)
    os.makedirs(os.path.join(d, "cand"), exist_ok=True)
    return d


def log(d, rec):
    rec["ts"] = time.strftime("%Y-%m-%dT%H:%M:%S")
    with open(os.path.join(d, "log.jsonl"), "a") as f:
        f.write(json.dumps(rec) + "\n")


def save_prompt(d, text):
    h = hashlib.sha256(text.encode()).hexdigest()[:10]
    p = os.path.join(d, "cand", h + ".txt")
    open(p, "w").write(text)
    return p, h


def arena(prompt_file, tasks, tier, upstream, timeout, repeat=1, extra=None):
    """Run awl on `tasks` with this system prompt (and `extra` settings); return the result rows and the run directory."""
    before = set(os.listdir(os.path.join(ROOT, "results")))
    env = dict(os.environ, **(extra or {}), AWL_SYSTEM=prompt_file)
    cmd = [sys.executable, os.path.join(ROOT, "run.py"), tier, "--h", "awl", "--tasks", ",".join(tasks),
           "--repeat", str(repeat), "--upstream", upstream, "--timeout", str(timeout)]
    subprocess.run(cmd, env=env, check=False)
    new = sorted(f for f in set(os.listdir(os.path.join(ROOT, "results"))) - before if f.endswith(".jsonl"))
    if not new:
        sys.exit("arena run produced no results")
    rows = [json.loads(l) for l in open(os.path.join(ROOT, "results", new[-1]))]
    return [r for r in rows if not r.get("meta")], os.path.join(ROOT, "results", new[-1][:-6])


def tokens(r):
    """A run's tokens, complete-task: every request's prompt and completion, whatever the outcome."""
    return r.get("prompt_tokens", 0) + r.get("completion_tokens", 0)


def score(rows):
    return {"pass": sum(1 for r in rows if r["success"]), "n": len(rows), "wall": round(sum(r["wall_s"] for r in rows), 1),
            "turns": sum(r["turns"] for r in rows), "tokens": sum(tokens(r) for r in rows),
            "per_task": {r["task"]: [r["success"], round(r["wall_s"], 1), r["turns"], tokens(r)] for r in rows}}


def clip_log(text, cap=LOG_CAP):
    """Keep a run log whole, or its head and tail with a marker. cap is never under LOG_FLOOR."""
    if cap < LOG_FLOOR:
        raise ValueError(f"log cap {cap} is under {LOG_FLOOR}: cut that short and the proposer invents defects")
    if len(text) <= cap:
        return text
    omitted = len(text)
    head = tail = 0
    for _ in range(3):
        mark = f"\n[... {omitted} characters omitted ...]\n"
        room = max(LOG_FLOOR, cap - len(mark))
        head, tail = room // 2, room - room // 2
        omitted = len(text) - head - tail
    return text[:head] + f"\n[... {omitted} characters omitted ...]\n" + text[-tail:]


def run_log_path(rundir, r):
    return os.path.join(rundir, "logs", f"awl-{r['task']}-{r.get('rep', 0)}.log")


def next_ctx_step(d):
    ctx = os.path.join(d, "ctx")
    if not os.path.isdir(ctx):
        return 1
    nums = [int(n) for n in os.listdir(ctx) if n.isdigit()]
    return (max(nums) + 1) if nums else 1


def write_ctx(d, step, best, rows, rundir, cap=LOG_CAP):
    """Write this step's evidence folder: prompt, lessons, result rows, and every run log (pass and fail)."""
    folder = os.path.join(d, "ctx", str(step))
    os.makedirs(folder, exist_ok=True)
    open(os.path.join(folder, "prompt.txt"), "w").write(best)
    lessons = os.path.join(d, "lessons.md")
    open(os.path.join(folder, "lessons.md"), "w").write(open(lessons).read() if os.path.exists(lessons) else "(none yet)\n")
    json.dump(rows, open(os.path.join(folder, "results.json"), "w"), indent=1)
    for r in rows:
        dest = os.path.join(folder, f"awl-{r['task']}-{r.get('rep', 0)}.log")
        src = run_log_path(rundir, r)
        if os.path.exists(src):
            open(dest, "w").write(clip_log(open(src, errors="replace").read(), cap))
        else:
            open(dest, "w").write("(log missing)\n")
    return folder


def evidence(rows, rundir):
    """--simple: one line per run, and a short tail of every log (pass and fail) for a small window."""
    out = []
    for r in rows:
        line = f"- {'PASS' if r['success'] else 'FAIL'} task {len(out) + 1}: {r['wall_s']:.0f} s, {r['turns']} turns, {r.get('prompt_tokens', 0)} prompt and {r.get('completion_tokens', 0)} output tokens"
        if r.get("why"):
            line += f" ({r['why']})"
        out.append(line)
        lp = run_log_path(rundir, r)
        if os.path.exists(lp):
            tail = open(lp, errors="replace").read()[-1800:]
            out.append("  end of that run's transcript:\n" + "\n".join("    " + l for l in tail.splitlines()[-30:]))
    return "\n".join(out)


def ask_model(upstream, model, messages):
    body = json.dumps({"model": model, "messages": messages, "max_tokens": 32768, "temperature": 0.7}).encode()
    req = urllib.request.Request(upstream + "/v1/chat/completions", body, {"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=1800) as f:
        return json.load(f)["choices"][0]["message"]["content"] or ""


def first_model(upstream):
    with urllib.request.urlopen(upstream + "/v1/models", timeout=10) as f:
        return json.load(f)["data"][0]["id"]


PROPOSER = """You improve the system prompt of awl, a terminal coding agent. The prompt below is sent to a coding model (you) at the start of every task; awl adds the date, the working directory and project notes after it.
Goal: {goal} Shorter prompts are better: every line costs tokens on every request.

Current prompt:
<prompt>
{prompt}
</prompt>

Lessons from earlier edits (adopted and rejected, with measured results):
{lessons}

Latest results of the current prompt on the tuning tasks:
{evidence}

Propose ONE change (add, rewrite or remove a line) that addresses a pattern you see in the evidence. It must be general advice for any coding task:
never mention specific tasks, file names, languages or test names. Keep the whole prompt under {maxlen} characters.
Answer with exactly:
<rationale>one or two sentences</rationale>
<prompt>the complete new prompt</prompt>"""


PROPOSER_PLAN = """You improve the system prompt of awl, a terminal coding agent. The prompt below is sent to a coding model at the start of every task; awl adds the date, the working directory and project notes after it.
Goal: {goal} Shorter prompts are better: every line costs tokens on every request.

This folder is the evidence for one evolve step. Read every file:
- prompt.txt: the current system prompt
- lessons.md: adopted and rejected edits, with measured results
- results.json: pass or fail, wall time, turns and tokens for each tune run
- awl-TASK-REP.log: the log of that run (a long log keeps its head and its tail)

Read passing runs and failing runs. Contrast a pass with a fail on the same shape of work.
Cite a real step from a log in the rationale.

Current prompt:
<prompt>
{prompt}
</prompt>

Propose ONE change (add, rewrite or remove a line) that addresses a pattern you see in the logs. It must be general advice for any coding task:
never mention specific tasks, file names, languages or test names. Keep the whole prompt under {maxlen} characters.
Do not edit any file. Plan mode is read-only.
Answer with exactly:
<rationale>one or two sentences</rationale>
<prompt>the complete new prompt</prompt>"""


def awl_bin():
    return os.environ.get("AWL_BIN") or os.path.join(REPO, "zig-out", "bin", "awl")


def reply_text(stdout):
    """The proposer's final reply: JSON --output-format's response, or plain stdout."""
    s = (stdout or "").strip()
    if s.startswith("{"):
        try:
            return json.loads(s.splitlines()[-1]).get("response") or stdout
        except json.JSONDecodeError:
            return stdout
    return stdout or ""


def ask_plan(ctx, upstream, model, task, timeout):
    """Run awl in Plan mode in the context folder; return (final reply, error)."""
    binary = awl_bin()
    if not os.path.isfile(binary) or not os.access(binary, os.X_OK):
        return "", f"no awl binary at {binary}: zig build, or set AWL_BIN"
    env = dict(os.environ)
    env.pop("AWL_SYSTEM", None)  # the proposer is not the coding prompt under test
    env.update(AWL_MODE="plan", AWL_URL=upstream, AWL_MODEL=model)
    state = os.path.join(ctx, ".awl-state")
    os.makedirs(state, exist_ok=True)
    env["XDG_STATE_HOME"] = state
    try:
        p = subprocess.run([binary, "-p", task, "--output-format", "json"], cwd=ctx, env=env,
                           capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return "", "proposer timed out"
    except OSError as e:
        return "", f"proposer failed to start: {e}"
    text = reply_text(p.stdout)
    if not text and p.returncode:
        err = (p.stderr or "").strip().splitlines()
        return "", f"proposer exited {p.returncode}" + (f": {err[-1]}" if err else "")
    return text, ""


def lessons_text(d):
    return open(os.path.join(d, "lessons.md")).read() if os.path.exists(os.path.join(d, "lessons.md")) else "(none yet)"


def parse_answer(text):
    m, why = re.search(r"<prompt>\s*(.*?)\s*</prompt>", text, re.S), re.search(r"<rationale>\s*(.*?)\s*</rationale>", text, re.S)
    if not m:
        return None, "no <prompt> in the answer"
    return m.group(1).strip(), (why.group(1).strip() if why else "")


def names_task(cand):
    """Task names and task file names in `cand` (generic words like "tests" may appear)."""
    files = {f for t in TUNE for _, _, fs in os.walk(os.path.join(ROOT, "tasks", t, "setup")) for f in fs if "." in f}
    common = {"hello", "server", "rules", "rename", "issues", "ledger", "needle", "migrate", "flaky", "calc", "refactor",
              "README.md", "__init__.py", "__main__.py", "setup.py"}
    banned = (set(os.listdir(os.path.join(ROOT, "tasks"))) | files) - set(re.findall(r"[\w.-]+", base_prompt())) - common
    return [b for b in banned if len(b) > 3 and re.search(r"(?<![\w.-])" + re.escape(b) + r"(?![\w-])", cand)]


def reject_edit(cand, best):
    """Why this edited prompt cannot be probed, or ""."""
    hit = names_task(cand)
    if hit:
        return f"names task material {hit[:3]}"
    if len(cand) > MAX_PROMPT or cand == best:
        return "too long or unchanged"
    return ""


def model_prefix(start, best):
    """The text a model-role edit must keep: the starting prompt while best is still that prompt plus a suffix."""
    s = start.rstrip()
    return s if best.startswith(s) else best.rstrip()


def accept_proposal(text, best):
    cand, why = parse_answer(text)
    if cand is None:
        return None, why
    err = reject_edit(cand, best)
    if err:
        return None, err
    return (cand, why), ""


ROLE = {
    "general": """You own how awl works: tools, checking, finishing. You do not own what this model gets wrong;
the model role owns that, and those lines go only into this model's profile.
A general edit may later go into the shared prompt, after its own A/B on a second model.
Do not add model-specific quirks.""",
    "model": """You own what this model gets wrong. Your edit goes only into this model's profile: keep the
starting prompt, and add or rewrite lines at the end. You do not own how awl works (tools, checking, finishing);
the general role owns that. Do not change those lines.""",
}

ROLE_PROPOSER = """You improve the system prompt of awl, a terminal coding agent. The prompt below is sent to a coding model (you) at the start of every task; awl adds the date, the working directory and project notes after it.
Goal: {goal} Shorter prompts are better: every line costs tokens on every request.

Your role: {role}
{duty}

Current prompt:
<prompt>
{prompt}
</prompt>

Lessons from earlier edits (adopted and rejected, with measured results):
{lessons}

Latest results of the current prompt on the tuning tasks:
{evidence}

Propose ONE change (add, rewrite or remove a line) that addresses a pattern you see in the evidence. It must be general advice for any coding task:
never mention specific tasks, file names, languages or test names. Keep the whole prompt under {maxlen} characters.
Answer with exactly:
<rationale>one or two sentences</rationale>
<prompt>the complete new prompt</prompt>"""

COMPOSER = """You compose one system prompt for awl from this step's candidates and their probe results.
Goal: {goal} Shorter prompts are better: every line costs tokens on every request.

Current prompt:
<prompt>
{prompt}
</prompt>

Lessons from earlier edits (adopted and rejected, with measured results):
{lessons}

Latest results of the current prompt on the tuning tasks:
{evidence}

Candidates probed once each, with their results against the current prompt:
{pool}

Keep what the contrasts support. You may merge lines from more than one candidate, take one candidate whole, or keep the current prompt.
KEEP is a valid answer: reply with KEEP when the contrasts do not support a change.
Adaptation that the evidence does not argue for is a regression.
The composed prompt must be general advice for any coding task: never mention specific tasks, file names, languages or test names.
Keep the whole prompt under {maxlen} characters.
A general edit (how to work) may later go into the shared prompt after its own A/B on a second model.
A model edit (what this model gets wrong) belongs only in this model's profile, as lines after the starting prompt.

Answer with exactly KEEP, or with:
<rationale>one or two sentences</rationale>
<prompt>the complete composed prompt</prompt>"""


def roles_for(k):
    """K roles, alternating general and model, starting with general."""
    return ["general" if i % 2 == 0 else "model" for i in range(k)]


def is_keep(text):
    """KEEP (or harness2's KEEP_BASE) as the composer answer, with or without a <prompt> wrap."""
    t = text.strip()
    if re.fullmatch(r"KEEP(?:_BASE)?", t, re.I):
        return True
    m = re.search(r"<prompt>\s*(KEEP(?:_BASE)?)\s*</prompt>", t, re.I)
    return bool(m)


def propose_role(d, upstream, model, role, start, best, rows, rundir):
    msg = ROLE_PROPOSER.format(prompt=best, lessons=lessons_text(d)[-4000:], evidence=evidence(rows, rundir),
                               maxlen=MAX_PROMPT, goal=GOALS[objective(d)], role=role, duty=ROLE[role])
    text = ask_model(upstream, model, [{"role": "user", "content": msg}])
    cand, why = parse_answer(text)
    if cand is None:
        return None, why
    err = reject_edit(cand, best)
    if err:
        return None, err
    if role == "model" and not cand.startswith(model_prefix(start, best)):
        return None, "model edit must keep the starting prompt and change only the profile suffix"
    return (cand, why), ""


def pool_text(pool):
    out = []
    for p in pool:
        head = f"- candidate {p['i']} ({p['role']}): {p['status']}"
        if p.get("why"):
            head += f" ({p['why']})"
        if p.get("rationale"):
            head += f"\n  rationale: {p['rationale']}"
        if p.get("score"):
            s, b = p["score"], p["best"]
            head += f"\n  probe: pass {b['pass']}->{s['pass']}, {s['wall']} s vs {b['wall']} s, {s.get('tokens', 0)} tokens vs {b.get('tokens', 0)}"
            for task, row in s.get("per_task", {}).items():
                br = b.get("per_task", {}).get(task)
                if br:
                    head += f"\n  contrast {task}: best {'PASS' if br[0] else 'FAIL'} {br[1]} s; candidate {'PASS' if row[0] else 'FAIL'} {row[1]} s"
        if p.get("prompt"):
            head += f"\n  prompt:\n{p['prompt']}"
        if p.get("evidence"):
            head += f"\n  evidence:\n{p['evidence']}"
        out.append(head)
    return "\n".join(out) if out else "(no candidate was probed)"


def compose(d, upstream, model, best, rows, rundir, pool):
    msg = COMPOSER.format(prompt=best, lessons=lessons_text(d)[-4000:], evidence=evidence(rows, rundir),
                          pool=pool_text(pool), maxlen=MAX_PROMPT, goal=GOALS[objective(d)])
    text = ask_model(upstream, model, [{"role": "user", "content": msg}])
    if is_keep(text):
        why = re.search(r"<rationale>\s*(.*?)\s*</rationale>", text, re.S)
        return "KEEP", (why.group(1).strip() if why else "")
    cand, why = parse_answer(text)
    if cand is None:
        return None, why
    err = reject_edit(cand, best)
    if err:
        return None, err
    return (cand, why), ""


def try_adopt(d, best_p, last, cand, cp, h, why, rows, crows, crun, tasks, upstream, timeout, extra, by, rec):
    """Existing adoption rule: if the probe looks better, rerun both and adopt only if the pooled scores still win."""
    cs, bs = score(crows), score(rows)
    rec.update(cand=h, rationale=why, cand_score=cs, best_score=bs)
    if better(cs, bs, by):
        rows2, run2 = arena(best_p, tasks, "t3", upstream, timeout, extra=extra)
        crows2, crun2 = arena(cp, tasks, "t3", upstream, timeout, extra=extra)
        cs2, bs2 = score(crows2), score(rows2)
        pc, pb = pooled(cs, cs2), pooled(bs, bs2)
        rec.update(confirm_cand=cs2, confirm_best=bs2, pooled_cand=pc, pooled_best=pb, adopted=better(pc, pb, by))
        if rec["adopted"]:
            open(best_p, "w").write(cand)
            json.dump([crows2, crun2], open(last, "w"))
            lesson(d, f"- ADOPTED ({why}) pass {bs['pass']}->{cs['pass']} and {bs2['pass']}->{cs2['pass']}, {cost(bs, by)} -> {cost(cs, by)} and {cost(bs2, by)} -> {cost(cs2, by)}")
        else:
            json.dump([rows2, run2], open(last, "w"))
            lesson(d, f"- rejected on the rerun ({why}): first pass {bs['pass']}->{cs['pass']} {cost(bs, by)} -> {cost(cs, by)}; rerun {bs2['pass']}->{cs2['pass']} {cost(bs2, by)} -> {cost(cs2, by)}")
    else:
        rec["adopted"] = False
        lesson(d, f"- rejected ({why}): pass {bs['pass']}->{cs['pass']}, {cost(bs, by)} -> {cost(cs, by)}")
    return rec


def step_k(d, best_p, last, k, model, best, start, rows, rundir, tasks, upstream, timeout, extra, by):
    """One --k step: K role proposals from the same evidence, one probe each, compose, then the adoption rule."""
    pool = []
    for i, role in enumerate(roles_for(k), 1):
        got, err = propose_role(d, upstream, model, role, start, best, rows, rundir)
        if not got:
            log(d, {"event": "proposal-rejected", "k": k, "i": i, "role": role, "why": err})
            print(f"proposal {i} ({role}) rejected:", err)
            pool.append({"i": i, "role": role, "status": "rejected", "why": err})
            continue
        cand, why = got
        cp, h = save_prompt(d, cand)
        crows, crun = arena(cp, tasks, "t3", upstream, timeout, extra=extra)
        cs, bs = score(crows), score(rows)
        rec = {"event": "probe-cand", "k": k, "i": i, "role": role, "cand": h, "rationale": why, "cand_score": cs, "best_score": bs}
        log(d, rec)
        pool.append({"i": i, "role": role, "status": "probed", "rationale": why, "prompt": cand, "score": cs, "best": bs,
                     "evidence": evidence(crows, crun), "hash": h})
    if not any(p["status"] == "probed" for p in pool):
        log(d, {"event": "compose-skipped", "k": k, "why": "no candidate was probed"})
        print("compose skipped: no candidate was probed")
        return
    got, err = compose(d, upstream, model, best, rows, rundir, pool)
    if got == "KEEP":
        rec = {"event": "keep", "k": k, "rationale": err, "adopted": False}
        lesson(d, f"- KEEP ({err or 'contrasts did not support a change'}): the best prompt stays")
        log(d, rec)
        print(json.dumps(rec, indent=1)[:1500])
        return
    if not got:
        log(d, {"event": "compose-rejected", "k": k, "why": err})
        print("compose rejected:", err)
        return
    cand, why = got
    cp, h = save_prompt(d, cand)
    crows, crun = arena(cp, tasks, "t3", upstream, timeout, extra=extra)
    rec = try_adopt(d, best_p, last, cand, cp, h, why, rows, crows, crun, tasks, upstream, timeout, extra, by,
                    {"event": "probe", "k": k, "composed": True})
    log(d, rec)
    print(json.dumps(rec, indent=1)[:1500])


def propose(d, upstream, model, best, rows, rundir, simple=False, timeout=900, step=None, ask=None, plan=None):
    step = next_ctx_step(d) if step is None else step
    ctx = write_ctx(d, step, best, rows, rundir)
    lessons = open(os.path.join(d, "lessons.md")).read() if os.path.exists(os.path.join(d, "lessons.md")) else "(none yet)"
    if simple:
        msg = PROPOSER.format(prompt=best, lessons=lessons[-4000:], evidence=evidence(rows, rundir), maxlen=MAX_PROMPT, goal=GOALS[objective(d)])
        text = (ask or ask_model)(upstream, model, [{"role": "user", "content": msg}])
    else:
        msg = PROPOSER_PLAN.format(prompt=best, maxlen=MAX_PROMPT, goal=GOALS[objective(d)])
        text, err = (plan or ask_plan)(ctx, upstream, model, msg, timeout)
        if err and not text:
            return None, err
    return accept_proposal(text, best)


def lesson(d, text):
    with open(os.path.join(d, "lessons.md"), "a") as f:
        f.write(text.rstrip() + "\n")


GOALS = {
    "wall": "more tasks solved, then less wall-clock time and fewer turns.",
    "tokens": "more tasks solved, then fewer tokens per task (every request resends the conversation, so each turn saved counts) and fewer turns.",
}


def pooled(a, b):
    return {"pass": a["pass"] + b["pass"], "n": a["n"] + b["n"], "wall": round(a["wall"] + b["wall"], 1),
            "tokens": a.get("tokens", 0) + b.get("tokens", 0)}


def better(c, b, by="wall"):
    """c beats b: both ran every task, and c passes more, or as many with >= 5% less of the objective (wall
    seconds or tokens) than a b that has some (0 tokens: no usage recorded, nothing to compare)."""
    if c["n"] != b["n"] or set(c.get("per_task", {})) != set(b.get("per_task", {})):
        return False
    if c["pass"] > b["pass"]:
        return True
    return c["pass"] == b["pass"] and b.get(by, 0) > 0 and c.get(by, 0) > 0 and c[by] <= 0.95 * b[by]


def setup(d):
    """The objective and settings this state was started with (older states: wall, none)."""
    p = os.path.join(d, "setup.json")
    return json.load(open(p)) if os.path.exists(p) else {"objective": "wall", "env": {}}


def objective(d):
    return setup(d)["objective"]


def cost(s, by):
    return f"{s['wall']} s" if by == "wall" else f"{s.get('tokens', 0)} tokens"


def profile_text(start, best, out, env=None):
    """Write best's lines added after start to out; say what was written, or why nothing was."""
    if best.strip() == start.strip():
        return "no adopted edit: the best prompt is the starting prompt"
    if not best.startswith(start.rstrip()):
        return "the adopted edits change the starting prompt itself, so they cannot be a profile suffix; use AWL_SYSTEM"
    extra = best[len(start.rstrip()):].strip()
    open(out, "w").write(extra + "\n")
    tuned = f", tuned with {' '.join(f'{k}={v}' for k, v in env.items())}" if env else ""
    return f"wrote {out} ({len(extra)} bytes): AWL_PROFILE={out} adds it for this model alone{tuned}"


def main():
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    cmd, name = sys.argv[1], sys.argv[2]
    upstream = arg("--upstream", "http://127.0.0.1:30011")
    tasks = arg("--tasks", ",".join(TUNE)).split(",")
    try:
        timeout, steps = int(arg("--timeout", "900")), int(arg("--steps", "1"))
        k = int(arg("--k", "0")) if "--k" in sys.argv else None
    except ValueError:
        sys.exit("--timeout, --steps and --k take whole numbers")
    if k is not None and cmd != "step":
        sys.exit("--k is for step")
    if k is not None and k < 1:
        sys.exit("--k is at least 1")
    by = arg("--objective", None)
    if by not in (None, "wall", "tokens"):
        sys.exit("--objective is wall or tokens")
    extra = env_pairs(args("--env"))
    if cmd != "init" and not os.path.exists(os.path.join(ROOT, "evolve", name, "best.txt")):
        sys.exit(f"no state {name}: start one with init")
    d = state(name)
    best_p = os.path.join(d, "best.txt")
    if cmd == "init":
        if os.path.exists(best_p):
            sys.exit(f"{d} exists")
        open(best_p, "w").write(base_prompt())
        open(os.path.join(d, "start.txt"), "w").write(base_prompt())
        json.dump({"objective": by or "wall", "env": extra}, open(os.path.join(d, "setup.json"), "w"))
        log(d, {"event": "init", "tasks": tasks, "objective": by or "wall", "env": extra})
        print("initialized", d)
        return
    su = setup(d)
    if (by and by != su["objective"]) or (extra and extra != su["env"]):
        sys.exit(f"{d} was started with objective {su['objective']} and env {su['env']}; start another NAME to change them")
    by, extra = su["objective"], su["env"]
    if cmd == "step":
        model = first_model(upstream)
        for _ in range(steps):
            best = open(best_p).read()
            last = os.path.join(d, "best_rows.json")
            if os.path.exists(last) and {r["task"] for r in json.load(open(last))[0]} == set(tasks):
                rows, rundir = json.load(open(last))
            else:
                rows, rundir = arena(best_p, tasks, "t3", upstream, timeout, extra=extra)
                json.dump([rows, rundir], open(last, "w"))
                log(d, {"event": "measure-best", "score": score(rows)})
            if k:
                start = open(os.path.join(d, "start.txt")).read() if os.path.exists(os.path.join(d, "start.txt")) else best
                step_k(d, best_p, last, k, model, best, start, rows, rundir, tasks, upstream, timeout, extra, by)
                continue
            got, err = propose(d, upstream, model, best, rows, rundir, simple="--simple" in sys.argv, timeout=timeout)
            if not got:
                log(d, {"event": "proposal-rejected", "why": err})
                print("proposal rejected:", err)
                continue
            cand, why = got
            cp, h = save_prompt(d, cand)
            crows, crun = arena(cp, tasks, "t3", upstream, timeout, extra=extra)
            rec = try_adopt(d, best_p, last, cand, cp, h, why, rows, crows, crun, tasks, upstream, timeout, extra, by,
                            {"event": "probe"})
            log(d, rec)
            print(json.dumps(rec, indent=1)[:1500])
    elif cmd == "heldout":
        tiers = open(os.path.join(ROOT, "tiers.txt")).read()
        ho = [l.split(":", 1)[1].split() for l in tiers.splitlines() if l.startswith(HELD_OUT_TIER + ":")][0]
        res = {}
        for label, p in (("start", os.path.join(d, "start.txt")), ("best", best_p)):
            rows, _ = arena(p, ho, HELD_OUT_TIER, upstream, int(arg("--timeout", "1500")), extra=extra)
            res[label] = score(rows)
        log(d, {"event": "heldout", **res})
        print(json.dumps(res, indent=1))
    elif cmd == "profile":
        start, best = open(os.path.join(d, "start.txt")).read(), open(best_p).read()
        print(profile_text(start, best, os.path.join(d, "profile.txt"), extra))
    elif cmd == "show":
        print(open(best_p).read(), "\n---")
        for l in open(os.path.join(d, "log.jsonl")):
            r = json.loads(l)
            print(r["ts"], r["event"], {k: v for k, v in r.items() if k in ("adopted", "why", "rationale")},
                  {k: (v["pass"], v["wall"], v.get("tokens")) for k, v in r.items() if isinstance(v, dict) and "pass" in v})
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
