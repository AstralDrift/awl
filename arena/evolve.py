#!/usr/bin/env python3
"""Self-improvement loop for awl's harness (after Harness2's propose / probe / compose, with ground truth).

    arena/evolve.py init  NAME [--objective wall|tokens] [--env AWL_X=V ...]  (fixed for this state)
    arena/evolve.py step  NAME [--steps N] [--tasks a,b] [--upstream URL] [--timeout S]
    arena/evolve.py heldout NAME [--upstream URL]       held-out tier (t5): best vs the starting prompt, never shown to the proposer
    arena/evolve.py show  NAME
    arena/evolve.py profile NAME                        write the adopted lines as NAME/profile.txt, for AWL_PROFILE

What evolves: the system prompt (AWL_SYSTEM). One step:
  1. Evidence: the best prompt's latest arena results on the TUNE tasks (pass, wall time, turns, the end of each log).
  2. Propose: the model under test reads the prompt, the lessons so far and the evidence, and returns one edited prompt
     with a rationale. Proposals that name a task or a task file are rejected (lessons must be general).
  3. Probe: the candidate runs the tune tasks once. If it passes at least as many and is >= 5% faster in total, both
     run again, and it is adopted only if, over BOTH runs pooled, it passes at least as many and is >= 5% faster
     (one lucky run does not count; with 6 tasks a run, a single noisy failure should not decide either way).
     Rule history: until 2026-10-26 04:05 the rerun alone decided (pass count first); changed after step 1, whose
     decision (rejected) stands as recorded.
  4. Lessons: each probed edit writes one lessons.jsonl record (prompt diff, per-task paired pass and wall,
     recoveries and regressions, a verdict). The proposer sees every distilled entry plus the last N records.
     An old lessons.md is migrated once. A distilled entry is kept only when its evidence cites a record
     whose verdict is not confounded.
The held-out tier is never used for decisions inside a step. State lives in arena/evolve/NAME/.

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
LAST_RECORDS = 10  # proposer sees every distilled entry plus this many recent records
NOISE = 0.05  # a cost gap under the adopt rule's 5% is inside rerun noise when pass counts match
VERDICTS = ("helped", "hurt", "no effect", "confounded")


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


def evidence(rows, rundir):
    out = []
    for r in rows:
        line = f"- {'PASS' if r['success'] else 'FAIL'} task {len(out) + 1}: {r['wall_s']:.0f} s, {r['turns']} turns, {r.get('prompt_tokens', 0)} prompt and {r.get('completion_tokens', 0)} output tokens"
        if r.get("why"):
            line += f" ({r['why']})"
        out.append(line)
        lp = os.path.join(rundir, "logs", f"awl-{r['task']}-{r.get('rep', 0)}.log")
        if os.path.exists(lp) and (not r["success"] or r["turns"] >= 12):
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


def propose(d, upstream, model, best, rows, rundir):
    migrate_lessons(d)
    lessons = render_lessons(d)
    msg = PROPOSER.format(prompt=best, lessons=lessons, evidence=evidence(rows, rundir), maxlen=MAX_PROMPT, goal=GOALS[objective(d)])
    text = ask_model(upstream, model, [{"role": "user", "content": msg}])
    m, why = re.search(r"<prompt>\s*(.*?)\s*</prompt>", text, re.S), re.search(r"<rationale>\s*(.*?)\s*</rationale>", text, re.S)
    if not m:
        return None, "no <prompt> in the answer"
    cand = m.group(1).strip()
    # task names and task file names (with an extension) must not appear; generic words like "tests" may
    files = {f for t in TUNE for _, _, fs in os.walk(os.path.join(ROOT, "tasks", t, "setup")) for f in fs if "." in f}
    common = {"hello", "server", "rules", "rename", "issues", "ledger", "needle", "migrate", "flaky", "calc", "refactor",
              "README.md", "__init__.py", "__main__.py", "setup.py"}
    banned = (set(os.listdir(os.path.join(ROOT, "tasks"))) | files) - set(re.findall(r"[\w.-]+", base_prompt())) - common
    hit = [b for b in banned if len(b) > 3 and re.search(r"(?<![\w.-])" + re.escape(b) + r"(?![\w-])", cand)]
    if hit:
        return None, f"names task material {hit[:3]}"
    if len(cand) > MAX_PROMPT or cand == best:
        return None, "too long or unchanged"
    return (cand, why.group(1).strip() if why else ""), ""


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


def render_lessons(d, n=LAST_RECORDS):
    """Every distilled entry, then the last n records. Replaces the tail of lessons.md."""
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
    recent = records[-n:]
    out.append(f"Last {len(recent)} records:")
    out.extend(render_record(r) for r in recent)
    return "\n".join(out)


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
    except ValueError:
        sys.exit("--timeout and --steps take whole numbers")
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
            if os.path.exists(last) and {r["task"] for r in json.load(open(last))[0]} == set(tasks):
                rows, rundir = json.load(open(last))
            else:
                rows, rundir = arena(best_p, tasks, "t3", upstream, timeout, extra=extra)
                json.dump([rows, rundir], open(last, "w"))
                log(d, {"event": "measure-best", "score": score(rows)})
            got, err = propose(d, upstream, model, best, rows, rundir)
            if not got:
                log(d, {"event": "proposal-rejected", "why": err})
                print("proposal rejected:", err)
                continue
            cand, why = got
            cp, h = save_prompt(d, cand)
            crows, crun = arena(cp, tasks, "t3", upstream, timeout, extra=extra)
            cs, bs = score(crows), score(rows)
            rec = {"event": "probe", "cand": h, "rationale": why, "cand_score": cs, "best_score": bs}
            runs = [paired_rows(rows, crows)]
            if better(cs, bs, by):  # confirm with a fresh paired rerun of both
                rows2, run2 = arena(best_p, tasks, "t3", upstream, timeout, extra=extra)
                crows2, crun2 = arena(cp, tasks, "t3", upstream, timeout, extra=extra)
                cs2, bs2 = score(crows2), score(rows2)
                pc, pb = pooled(cs, cs2), pooled(bs, bs2)
                rec.update(confirm_cand=cs2, confirm_best=bs2, pooled_cand=pc, pooled_best=pb, adopted=better(pc, pb, by))
                runs.append(paired_rows(rows2, crows2))
                if rec["adopted"]:
                    open(best_p, "w").write(cand)
                    json.dump([crows2, crun2], open(last, "w"))
                else:
                    json.dump([rows2, run2], open(last, "w"))
            else:
                rec["adopted"] = False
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
