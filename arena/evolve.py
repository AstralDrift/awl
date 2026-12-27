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
  4. Lessons: each probed edit writes one lessons.jsonl record (prompt diff, per-task paired pass and wall,
     recoveries and regressions, a verdict). The proposer sees every distilled entry plus the last N records.
     An old lessons.md is migrated once. A distilled entry is kept only when its evidence cites a record
     with a consistent verdict. A detector firing on most passing sessions blocks adoption.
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
import difflib
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.request

import mine
import run as arena_run
import stats

ROOT = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(ROOT)
ARENA_SESSIONS = os.path.join(os.path.expanduser("~"), arena_run.SESSIONS)
RUN_HOMES = arena_run.SANDBOX
TUNE = "flaky feature-cli refactor multifile server wrongfix".split()   # from t3/t4
HELD_OUT_TIER = "t5"
MAX_PROMPT = 2000
LOG_CAP = 50_000   # characters kept of one run log; harness2 keeps 50,000 and refuses under 10,000
LOG_FLOOR = 10_000
LAST_RECORDS = 10  # proposer sees every distilled entry plus this many recent records
LESSONS_CAP = 4_000  # characters of lessons in a pasted message (--simple, --k): every entry, then the newest records that fit
NOISE = 0.05  # a cost gap under the adopt rule's 5% is inside rerun noise when pass counts match
VERDICTS = ("helped", "hurt", "no effect", "confounded")
CANARY_MARK = "AWL CANARY GUID"
CANARY_LINE = open(os.path.join(ROOT, "canary.txt")).read().strip()
CANARY = CANARY_LINE.rsplit(" ", 1)[-1]
# Checker and expected-output files. setup/ is the tree the model edits; prompt.txt is stripped of the canary.
LEAK_NAMES = ("check.sh", "probe.sh", "hidden_expected.txt", "golden.txt", "expected.json")
LEAK_MIN = 16  # shorter lines ("echo ok", "7") appear in ordinary transcripts
# Checker code that any program may hold. A line that loads something, a bare heredoc opener, a switch set to a digit, or
# a line without a quoted literal, a path, a comment, a number or an assertion says nothing about the answer; a number that
# is only a count, as in range(3), is none.
PLAIN = re.compile(r"#include [<\"][\w./]+[>\"]|sys\.path\.insert\([^;=#]*\)|const [\w{}, ]+ = require\([^;=]*\);"
                   r"|python3 - <<'\w+'( \|\| exit 1)?|export \w+=\d")
COUNT = re.compile(r"range\(\d+\)|\(\d\)")
VALUE = re.compile(r"[\"'`/#0-9]|assert|expect|CHECK")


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
    # the arena runs awl -p, which adds the rule for a run where nobody answers
    bodies = [src.split(f"const {name} =", 1)[1].split("\n;", 1)[0] for name in ("base_prompt", "unattended_rule")]
    return "\n".join(l.strip()[2:] for b in bodies for l in b.splitlines() if l.strip().startswith("\\\\"))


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
    os.makedirs(os.path.join(ROOT, "results"), exist_ok=True)  # not in git: a fresh clone has none
    before = set(os.listdir(os.path.join(ROOT, "results")))
    env = dict(os.environ, **(extra or {}), AWL_SYSTEM=prompt_file, AWL_SETTINGS="off")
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


def comparable(best_rows, cand_rows):
    """Both arms without the runs that an infra failure (stats.py: a stalled model server) ended in either arm:
    those say nothing about a prompt, and score() would count them as failed tasks."""
    out = {row_key(r) for r in best_rows + cand_rows if stats.failure_class(r) == "infra"}
    return [r for r in best_rows if row_key(r) not in out], [r for r in cand_rows if row_key(r) not in out]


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
    rows = stats.scored(rows)
    open(os.path.join(folder, "prompt.txt"), "w").write(best)
    open(os.path.join(folder, "lessons.md"), "w").write(lessons_text(d))
    # `why` is the check's last line: checker text, as in evidence()
    shown = [{k: v for k, v in r.items() if k != "why"} for r in rows]
    json.dump(shown, open(os.path.join(folder, "results.json"), "w"), indent=1)
    for r in rows:
        dest = os.path.join(folder, f"awl-{r['task']}-{r.get('rep', 0)}.log")
        src = run_log_path(rundir, r)
        if os.path.exists(src):
            open(dest, "w").write(clip_log(open(src, errors="replace").read(), cap))
        else:
            open(dest, "w").write("(log missing)\n")
    for name in os.listdir(folder):
        with open(os.path.join(folder, name), errors="replace") as source:
            refuse_leaks(source.read())
    return folder


def quoted_leaks(body):
    """Quoted literals long enough to be a task answer, one quote style at a time, no newlines."""
    out = []
    for q in re.findall(r'"([^"\n]{%d,})"' % LEAK_MIN, body) + re.findall(r"'([^'\n]{%d,})'" % LEAK_MIN, body):
        if CANARY_MARK not in q and len(q.strip()) >= LEAK_MIN:  # not "AssertionError: ", in every Python traceback
            out.append(q)
    return out


def common_code(line):
    """Whether a checker's code line could stand in any program (see VALUE)."""
    return bool(PLAIN.fullmatch(line)) or not VALUE.search(COUNT.sub("()", line))


def given_text():
    """What the tasks hand to every run: the prompts and the setup/ trees, names and contents.

    A file name that a task's solve.sh holds may be the answer itself (whereis asks for one), so it is left out.
    """
    def read(path):
        return open(path, errors="replace").read() if os.path.isfile(path) else ""

    out = []
    for task in glob.glob(os.path.join(ROOT, "tasks", "*")):
        out.append(read(os.path.join(task, "prompt.txt")))
        setup, solve = os.path.join(task, "setup"), read(os.path.join(task, "solve.sh"))
        for dirpath, _, files in os.walk(setup):
            for f in files:
                path = os.path.join(dirpath, f)
                name = os.path.relpath(path, setup)
                out += [read(path)] if name in solve else [name, read(path)]
    return "\n".join(out)


def leak_strings(tasks=None):
    """Distinctive strings from task checkers, hidden tests, expected output and expected.json.

    A checker string that a run may read anyway (given_text) or that any program may hold (common_code) is no answer.
    """
    found, code = {CANARY, CANARY_LINE}, set()
    root = os.path.join(ROOT, "tasks")
    names = tasks or [t for t in os.listdir(root) if os.path.isdir(os.path.join(root, t))]
    for t in names:
        d = os.path.join(root, t)
        if not os.path.isdir(d):
            continue
        for dirpath, _, files in os.walk(d):
            rel = os.path.relpath(dirpath, d)
            if rel == "setup" or rel.startswith("setup" + os.sep):
                continue
            for f in files:
                if f not in LEAK_NAMES and not f.startswith("hidden_test.") and f not in ("golden.js", "golden.py"):
                    continue
                path = os.path.join(dirpath, f)
                try:
                    body = open(path, errors="replace").read()
                except OSError:
                    continue
                expected = f in ("hidden_expected.txt", "golden.txt", "expected.json")
                for line in body.splitlines():
                    s = line.strip()
                    if not s or CANARY_MARK in s:
                        continue
                    if expected and len(s) >= 8:
                        found.add(s)
                    elif len(s) >= LEAK_MIN and not common_code(s):
                        code.add(s)
                (found if expected else code).update(quoted_leaks(body))
    given = given_text()
    found.update(s for s in code if s not in given)
    exp = os.path.join(ROOT, "expected.py")
    if os.path.exists(exp):
        found.update(quoted_leaks(open(exp, errors="replace").read()))
    return found


def leak_hits(text, tasks=None):
    """Which checker, expected-output or canary strings appear in `text`."""
    hits = []
    if CANARY in text or CANARY_LINE in text:
        hits.append("canary")
    for s in sorted(leak_strings(tasks), key=len, reverse=True):
        if s in (CANARY, CANARY_LINE):
            continue
        if s and s in text:
            hits.append(s[:80])
            if len(hits) >= 5:
                break
    return hits


def refuse_leaks(text, tasks=None):
    """Stop before a proposer call if the evidence holds a task answer or the canary."""
    hits = leak_hits(text, tasks)
    if hits:
        sys.exit("evolve: evidence contains checker, expected-output or canary strings: " + "; ".join(hits[:3]))


def evidence(rows, rundir):
    """--simple: one line per run, and a short tail of every log (pass and fail) for a small window."""
    out = []
    for n, r in enumerate(stats.scored(rows), 1):
        line = f"- {'PASS' if r['success'] else 'FAIL'} task {n}: {r['wall_s']:.0f} s, {r['turns']} turns, {r.get('prompt_tokens', 0)} prompt and {r.get('completion_tokens', 0)} output tokens"
        # `why` is the check's last line: checker text. Leave it out of the evidence the proposer sees.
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
    env.update(AWL_SETTINGS="off", AWL_MODE="plan", AWL_URL=upstream, AWL_MODEL=model)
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


def lessons_text(d, cap=None):
    """The lessons for the proposer; with a cap, short enough to paste (render_lessons)."""
    if read_lessons(d):
        return render_lessons(d, cap=cap)
    text = open(os.path.join(d, "lessons.md")).read() if os.path.exists(os.path.join(d, "lessons.md")) else "(none yet)"
    return text[-cap:] if cap else text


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
    msg = ROLE_PROPOSER.format(prompt=best, lessons=lessons_text(d, LESSONS_CAP), evidence=evidence(rows, rundir),
                               maxlen=MAX_PROMPT, goal=GOALS[objective(d)], role=role, duty=ROLE[role])
    refuse_leaks(msg)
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
    msg = COMPOSER.format(prompt=best, lessons=lessons_text(d, LESSONS_CAP), evidence=evidence(rows, rundir),
                          pool=pool_text(pool), maxlen=MAX_PROMPT, goal=GOALS[objective(d)])
    refuse_leaks(msg)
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


def lesson(d, text):
    with open(os.path.join(d, "lessons.md"), "a") as f:
        f.write(text.rstrip() + "\n")


def try_adopt(d, model, best_p, last, cand, cp, h, why, rows, crows, crun, tasks, upstream, timeout, extra, by, rec):
    """Existing adoption rule: if the probe looks better, rerun both and adopt only if the pooled scores still win.
    Only the tasks neither arm stalled on count, and the rerun has to cover all of the probe's."""
    best = open(best_p).read()
    rows, crows = comparable(rows, crows)
    if not rows or not crows:  # nothing measured, so nothing to learn from either
        rec.update(cand=h, rationale=why, adopted=False, why="every run stalled in one arm or the other")
        return rec
    runs = [paired_rows(rows, crows)]
    cs, bs = score(crows), score(rows)
    rec["pairs"] = pair_note(rows, crows)
    c_sess = sessions_for(crows, crun)
    rec["trigger"] = trigger_note(c_sess)
    chk = trigger_check(c_sess)
    rec.update(cand=h, rationale=why, cand_score=cs, best_score=bs)
    if (chk is None or chk[0]) and better(cs, bs, by):
        rows2, run2 = arena(best_p, tasks, "t3", upstream, timeout, extra=extra)
        crows2, crun2 = arena(cp, tasks, "t3", upstream, timeout, extra=extra)
        b2, c2 = comparable(rows2, crows2)
        cs2, bs2 = score(c2), score(b2)
        pc, pb = pooled(cs, cs2), pooled(bs, bs2)
        rec.update(confirm_cand=cs2, confirm_best=bs2, pooled_cand=pc, pooled_best=pb,
                   adopted=set(bs["per_task"]) <= set(bs2["per_task"]) and better(pc, pb, by))
        runs.append(paired_rows(b2, c2))
        reps = 1 + max(row_key(r)[1] for r in rows + crows)  # both runs start at rep 0, and a pair is one task and rep
        b2, c2 = ([dict(r, rep=row_key(r)[1] + reps) for r in side] for side in (b2, c2))
        rec["pairs"] = pair_note(rows + b2, crows + c2)
        rec["trigger"] = trigger_note(c_sess + sessions_for(crows2, crun2))
        chk2 = trigger_check(sessions_for(crows, crun) + sessions_for(crows2, crun2))
        if rec["adopted"] and chk2 is not None and not chk2[0]:
            rec["adopted"] = False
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
    prior = read_lessons(d)
    lesson_rec = make_record((prior[-1]["id"] + 1) if prior else 1, why, prompt_diff(best, cand),
                             rec["adopted"], runs, by, h)
    try:
        entry = distill(d, upstream, model, lesson_rec)
    except Exception:
        entry = None
    if entry:
        lesson_rec["entry"] = entry
    append_lesson(d, lesson_rec)
    rec["verdict"] = lesson_rec["verdict"]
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
        both = comparable(rows, crows)
        bs, cs = map(score, both)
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
    rec = try_adopt(d, model, best_p, last, cand, cp, h, why, rows, crows, crun, tasks, upstream, timeout, extra, by,
                    {"event": "probe", "k": k, "composed": True})
    log(d, rec)
    print(json.dumps(rec, indent=1)[:1500])


def propose(d, upstream, model, best, rows, rundir, simple=False, timeout=900, step=None, ask=None, plan=None):
    step = next_ctx_step(d) if step is None else step
    ctx = write_ctx(d, step, best, rows, rundir)
    if simple:
        msg = PROPOSER.format(prompt=best, lessons=lessons_text(d, LESSONS_CAP), evidence=evidence(rows, rundir), maxlen=MAX_PROMPT, goal=GOALS[objective(d)])
        refuse_leaks(msg)
        text = (ask or ask_model)(upstream, model, [{"role": "user", "content": msg}])
    else:
        msg = PROPOSER_PLAN.format(prompt=best, maxlen=MAX_PROMPT, goal=GOALS[objective(d)])
        text, err = (plan or ask_plan)(ctx, upstream, model, msg, timeout)
        if err and not text:
            return None, err
    return accept_proposal(text, best)


def lesson_path(d):
    return os.path.join(d, "lessons.jsonl")


def prompt_lines(text):
    if text and not text.endswith("\n"):
        text += "\n"
    return text.splitlines(True)


def prompt_diff(old, new):
    return "".join(difflib.unified_diff(prompt_lines(old), prompt_lines(new), fromfile="best", tofile="cand"))


def task_cell(success, wall, tok=0):
    return {"pass": bool(success), "wall": round(float(wall), 1), "tokens": int(tok or 0)}


def by_task(rows):
    """One cell per task. A repeated task keeps the last row (evolve probes with repeat 1)."""
    return {r["task"]: task_cell(r["success"], r["wall_s"], tokens(r)) for r in rows}


def map_from_score(sc):
    """Rebuild a task map from a score's per_task list: [pass, wall, turns] or [..., tokens]."""
    out = {}
    for task, v in (sc.get("per_task") or {}).items():
        tok = v[3] if len(v) > 3 else 0
        out[task] = task_cell(v[0], v[1], tok)
    return out


def recoveries_of(best, cand):
    return sorted(t for t in best if t in cand and cand[t]["pass"] and not best[t]["pass"])


def regressions_of(best, cand):
    return sorted(t for t in best if t in cand and best[t]["pass"] and not cand[t]["pass"])


def paired_maps(best, cand):
    return {"best": best, "cand": cand, "recoveries": recoveries_of(best, cand), "regressions": regressions_of(best, cand)}


def paired_rows(best_rows, cand_rows):
    return paired_maps(by_task(best_rows), by_task(cand_rows))


def pooled_recoveries(runs):
    """Tasks the candidate recovered on any run. A later regression stays on that run's list too."""
    seen = []
    for run in runs:
        for t in run.get("recoveries") or []:
            if t not in seen:
                seen.append(t)
    return seen


def pooled_regressions(runs):
    seen = []
    for run in runs:
        for t in run.get("regressions") or []:
            if t not in seen:
                seen.append(t)
    return seen


def cost_of(task_map, by):
    key = "tokens" if by == "tokens" else "wall"
    return sum(cell.get(key, 0) for cell in task_map.values())


def run_side(best, cand, by="wall"):
    """better, worse, even, or None when the two arms did not run the same tasks."""
    if not best or set(best) != set(cand):
        return None
    bp = sum(1 for cell in best.values() if cell["pass"])
    cp = sum(1 for cell in cand.values() if cell["pass"])
    if cp > bp:
        return "better"
    if cp < bp:
        return "worse"
    bcost, ccost = cost_of(best, by), cost_of(cand, by)
    if bcost <= 0 or ccost <= 0:
        return "even"
    if ccost <= (1 - NOISE) * bcost:
        return "better"
    if bcost <= (1 - NOISE) * ccost:
        return "worse"
    return "even"


def verdict(runs, by="wall"):
    """helped / hurt / no effect / confounded from paired runs.

    Confounded when only one run backs the difference, the arms ran different tasks, the two
    runs disagree, or one run moved and the other sat inside the 5% band.
    """
    if len(runs) < 2:
        return "confounded"
    sides = [run_side(run["best"], run["cand"], by) for run in runs]
    if any(s is None for s in sides):
        return "confounded"
    if all(s == "even" for s in sides):
        return "no effect"
    if all(s == "better" for s in sides):
        return "helped"
    if all(s == "worse" for s in sides):
        return "hurt"
    return "confounded"


def read_lessons(d):
    p = lesson_path(d)
    if not os.path.exists(p):
        return []
    return [json.loads(line) for line in open(p) if line.strip()]


def write_lessons(d, records):
    with open(lesson_path(d), "w") as f:
        for rec in records:
            f.write(json.dumps(rec) + "\n")


def append_lesson(d, rec):
    with open(lesson_path(d), "a") as f:
        f.write(json.dumps(rec) + "\n")


def cited_ids(evidence):
    return [int(n) for n in re.findall(r"record\s+(\d+)", evidence or "", re.I)]


def parse_entry(text):
    """A distilled entry, or None for NO_ENTRY / a missing field."""
    if not text or re.search(r"\bNO_ENTRY\b", text):
        return None
    fields = {}
    for name in ("cue", "lesson", "evidence", "confidence"):
        m = re.search(rf"<{name}>\s*(.*?)\s*</{name}>", text, re.S)
        if not m or not m.group(1).strip():
            return None
        fields[name] = m.group(1).strip()
    return fields


def keep_entry(entry, records):
    """Keep the entry only when evidence cites at least one non-confounded record."""
    if not entry:
        return None
    by_id = {r["id"]: r for r in records}
    cited = cited_ids(entry.get("evidence", ""))
    if any(i in by_id and by_id[i].get("verdict") != "confounded" for i in cited):
        return entry
    return None


def render_record(rec):
    recov = ", ".join(rec.get("recoveries") or []) or "none"
    regr = ", ".join(rec.get("regressions") or []) or "none"
    lines = [f"- record {rec['id']}: verdict {rec['verdict']}, adopted {'yes' if rec.get('adopted') else 'no'}",
             f"  rationale: {rec.get('rationale') or ''}",
             f"  recoveries: {recov}",
             f"  regressions: {regr}"]
    for i, run in enumerate(rec.get("runs") or [], 1):
        bits = []
        for task in sorted(set(run.get("best") or {}) | set(run.get("cand") or {})):
            b, c = (run.get("best") or {}).get(task), (run.get("cand") or {}).get(task)
            if not b or not c:
                continue
            bits.append(f"{task} {'P' if b['pass'] else 'F'}{b['wall']:.0f}s->{'P' if c['pass'] else 'F'}{c['wall']:.0f}s")
        lines.append(f"  run {i}: " + ("; ".join(bits) if bits else "(no paired tasks)"))
        if run.get("recoveries") or run.get("regressions"):
            lines.append(f"    recoveries {', '.join(run.get('recoveries') or []) or 'none'}; "
                         f"regressions {', '.join(run.get('regressions') or []) or 'none'}")
    edit = (rec.get("edit") or "").rstrip()
    if edit:
        lines.append("  edit:")
        lines.extend("    " + ln for ln in edit.splitlines())
    return "\n".join(lines)


def render_lessons(d, n=LAST_RECORDS, cap=None):
    """Every distilled entry, then the last n records. Replaces the tail of lessons.md.

    With a cap in characters: every entry still, then as many of the newest records as fit whole; if not even the
    newest does, its start; if the entries leave no room for that, a line that says so.
    """
    records = read_lessons(d)
    if not records:
        return "(none yet)"
    entries = [(r["id"], r["entry"]) for r in records if r.get("entry")]
    out = []
    if entries:
        out.append("Distilled lessons:")
        for i, e in entries:
            out.append(f"- from record {i}: cue: {e['cue']}")
            out.append(f"  lesson: {e['lesson']}")
            out.append(f"  evidence: {e['evidence']}")
            out.append(f"  confidence: {e['confidence']}")
    else:
        out.append("Distilled lessons: (none yet)")
    recent = [render_record(r) for r in records[-n:]]
    text = "\n".join([*out, f"Last {len(recent)} records:", *recent])
    while cap and len(text) > cap and len(recent) > 1:
        recent.pop(0)
        text = "\n".join([*out, f"Last {len(recent)} records:", *recent])
    if not cap or len(text) <= cap:
        return text
    if len("\n".join([*out, "Last 1 records:\n"])) < cap:
        return text[:cap]
    return "\n".join([*out, "Records: left out, the entries fill the space"])


def make_record(rid, rationale, edit, adopted, runs, by, cand=""):
    rec = {"id": rid, "cand": cand, "rationale": rationale, "edit": edit, "adopted": bool(adopted),
           "objective": by, "runs": runs, "recoveries": pooled_recoveries(runs),
           "regressions": pooled_regressions(runs), "verdict": verdict(runs, by)}
    rec["ts"] = time.strftime("%Y-%m-%dT%H:%M:%S")
    return rec


def records_from_md(path):
    records = []
    for line in open(path):
        text = line.strip()
        if not text:
            continue
        adopted = "ADOPTED" in text.split("(", 1)[0]
        records.append({"cand": "", "rationale": text, "edit": "", "adopted": adopted, "objective": "wall",
                        "runs": [], "recoveries": [], "regressions": [], "verdict": "confounded"})
    return records


def prompt_at(d, h):
    p = os.path.join(d, "cand", h + ".txt")
    return open(p).read() if h and os.path.exists(p) else ""


def records_from_log(d):
    logp = os.path.join(d, "log.jsonl")
    if not os.path.exists(logp):
        return []
    start_p = os.path.join(d, "start.txt")
    best = open(start_p).read() if os.path.exists(start_p) else ""
    by = objective(d)
    records = []
    for line in open(logp):
        r = json.loads(line)
        if r.get("event") != "probe":
            continue
        cand_text = prompt_at(d, r.get("cand", ""))
        runs = [paired_maps(map_from_score(r.get("best_score") or {}), map_from_score(r.get("cand_score") or {}))]
        if r.get("confirm_best") and r.get("confirm_cand"):
            runs.append(paired_maps(map_from_score(r["confirm_best"]), map_from_score(r["confirm_cand"])))
        rec = make_record(len(records) + 1, r.get("rationale") or "", prompt_diff(best, cand_text) if cand_text else "",
                          r.get("adopted"), runs, by, r.get("cand") or "")
        if r.get("ts"):
            rec["ts"] = r["ts"]
        records.append(rec)
        if r.get("adopted") and cand_text:
            best = cand_text
    return records


def migrate_lessons(d):
    """Write lessons.jsonl once from log.jsonl, or from lessons.md when the log has no probes."""
    if os.path.exists(lesson_path(d)):
        return
    records = records_from_log(d)
    md = os.path.join(d, "lessons.md")
    if not records and os.path.exists(md):
        records = records_from_md(md)
        for i, rec in enumerate(records, 1):
            rec["id"] = i
            rec["ts"] = time.strftime("%Y-%m-%dT%H:%M:%S")
    if records or os.path.exists(md) or os.path.exists(os.path.join(d, "log.jsonl")):
        write_lessons(d, records)


DISTILLER = """You write at most one transferable lesson from the evolve step that just finished.
A lesson names a situation shape (cue), the prompt operation (lesson), the records it rests on (evidence), and confidence.

Cite records as "record N". Keep the entry only if that evidence can cite a record whose verdict is not confounded.
A lesson that rests only on confounded rows is a guess: narrow it, or decline.
Adoption alone never shows that an edit helped.

This step's record:
{record}

Earlier records (verdict only; confounded rows cannot support a lesson by themselves):
{history}

Answer with the single line NO_ENTRY, or with exactly:
<cue>the shape of situation</cue>
<lesson>the operation, naming the prompt</lesson>
<evidence>record N: the contrast it rests on</evidence>
<confidence>high, medium or low, and why</confidence>"""


def distill(d, upstream, model, rec):
    """Ask the proposer for one entry; keep it only when evidence cites a non-confounded record."""
    history = read_lessons(d)
    shown = history + [rec]
    hist = "\n".join(f"- record {r['id']}: {r['verdict']}" for r in history) or "(none)"
    text = ask_model(upstream, model, [{"role": "user", "content": DISTILLER.format(record=render_record(rec), history=hist)}])
    return keep_entry(parse_entry(text), shown)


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


def row_key(r):
    return (r["task"], int(r.get("rep", 0)))


def pair_label(key, repeats):
    return f"{key[0]}#{key[1]}" if repeats else key[0]


def paired(best_rows, cand_rows):
    """Paired recoveries and regressions: tasks the candidate passed and the best failed, and the reverse.

    Match on (task, rep). A task that both passed or both failed is neither.
    """
    b = {row_key(r): r for r in best_rows}
    c = {row_key(r): r for r in cand_rows}
    keys = set(b) & set(c)
    repeats = any(k[1] for k in keys)
    rec, reg = [], []
    for k in sorted(keys):
        bs, cs = bool(b[k]["success"]), bool(c[k]["success"])
        if (not bs) and cs:
            rec.append(pair_label(k, repeats))
        elif bs and (not cs):
            reg.append(pair_label(k, repeats))
    return rec, reg


def pair_note(best_rows, cand_rows):
    rec, reg = paired(best_rows, cand_rows)
    return ("recoveries: " + (", ".join(rec) if rec else "none")
            + "; regressions: " + (", ".join(reg) if reg else "none"))


def sessions_for(rows, rundir):
    """Session files for these arena rows, matched by workdir cwd. Empty when none are on disk."""
    ts = os.path.basename(rundir.rstrip("/"))
    want = {}
    for r in rows:
        if r.get("harness", "awl") != "awl" and not str(r.get("harness", "awl")).startswith("awl"):
            continue
        want[f"{r.get('harness', 'awl')}-{r['task']}-{int(r.get('rep', 0))}"] = r
    found = []
    # run.py gives each run a home of its own; a run without one (ARENA_HOME unset) writes to ARENA_SESSIONS
    homes = sorted(glob.glob(os.path.join(RUN_HOMES, glob.escape(ts), "*.home", arena_run.SESSIONS)))
    folders = [ARENA_SESSIONS, os.path.join(rundir, "sessions"), *homes]
    seen = set()
    for folder in folders:
        if not os.path.isdir(folder):
            continue
        for name in sorted(os.listdir(folder)):
            if not name.endswith(".jsonl"):
                continue
            path = os.path.join(folder, name)
            if path in seen or not mine.is_session(path):
                continue
            sess = mine.load_session(path)
            cwd = sess.get("cwd") or ""
            base = os.path.basename(cwd.rstrip("/"))
            if ts not in cwd or base not in want:
                continue
            seen.add(path)
            sess["verdict"] = bool(want[base]["success"])
            found.append(sess)
    return found


def trigger_check(sessions):
    """Whether any detector fires on most passing runs.

    None: skipped (fewer than 2 passing runs with a session). Else (ok, name, hits, n).
    ok is True when no detector fires on more than half of the passing runs.
    """
    passing = [s for s in sessions if s.get("verdict") is True]
    if len(passing) < 2:
        return None
    n = len(passing)
    names = [mine.hit_names(s) for s in passing]
    for det in mine.DETECTORS:
        k = sum(1 for hs in names if det in hs)
        if k > n / 2:
            return False, det, k, n
    return True, "", 0, n


def trigger_note(sessions):
    chk = trigger_check(sessions)
    if chk is None:
        return "trigger check skipped (need 2 passing runs with session files)"
    ok, name, k, n = chk
    if ok:
        return f"trigger check: no detector fires on most passing runs ({n})"
    return f"trigger {name} fires on {k}/{n} passing runs"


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
    migrate_lessons(d)
    if cmd == "step":
        model = first_model(upstream)
        for _ in range(steps):
            best = open(best_p).read()
            last = os.path.join(d, "best_rows.json")
            if os.path.exists(last) and {r["task"] for r in stats.scored(json.load(open(last))[0])} == set(tasks):
                rows, rundir = json.load(open(last))
            else:
                rows, rundir = arena(best_p, tasks, "t3", upstream, timeout, extra=extra)
                json.dump([rows, rundir], open(last, "w"))
                log(d, {"event": "measure-best", "score": score(stats.scored(rows))})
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
            rec = try_adopt(d, model, best_p, last, cand, cp, h, why, rows, crows, crun, tasks, upstream, timeout, extra, by,
                            {"event": "probe"})
            log(d, rec)
            print(json.dumps(rec, indent=1)[:1500])
    elif cmd == "heldout":
        tiers = open(os.path.join(ROOT, "tiers.txt")).read()
        ho = [l.split(":", 1)[1].split() for l in tiers.splitlines() if l.startswith(HELD_OUT_TIER + ":")][0]
        held_rows = {}
        for label, p in (("start", os.path.join(d, "start.txt")), ("best", best_p)):
            rows, _ = arena(p, ho, HELD_OUT_TIER, upstream, int(arg("--timeout", "1500")), extra=extra)
            held_rows[label] = rows
        held_rows["start"], held_rows["best"] = comparable(held_rows["start"], held_rows["best"])
        res = {label: score(rows) for label, rows in held_rows.items()}
        res["pairs"] = pair_note(held_rows["start"], held_rows["best"])
        log(d, {"event": "heldout", **res})
        print(json.dumps(res, indent=1))
    elif cmd == "profile":
        start, best = open(os.path.join(d, "start.txt")).read(), open(best_p).read()
        print(profile_text(start, best, os.path.join(d, "profile.txt"), extra))
    elif cmd == "show":
        print(open(best_p).read(), "\n---")
        for l in open(os.path.join(d, "log.jsonl")):
            r = json.loads(l)
            print(r["ts"], r["event"], {k: v for k, v in r.items() if k in ("adopted", "why", "rationale", "verdict")},
                  {k: (v["pass"], v["wall"], v.get("tokens")) for k, v in r.items() if isinstance(v, dict) and "pass" in v})
        lessons = read_lessons(d)
        if lessons:
            print("--- lessons")
            print(render_lessons(d, n=len(lessons)))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
