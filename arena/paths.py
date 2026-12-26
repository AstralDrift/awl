#!/usr/bin/env python3
"""Desire-path report over awl session files: bash that redoes a tool, repeated scripts,
and refusals the next commands work around.

  arena/paths.py SESSIONS... [--min-runs N] [--flood N] [--within N] [--top N] [--json]

SESSIONS are session .jsonl files, or folders of them (searched recursively). #112's
arena/mine.py is not on main, so this is its own script, not a miner detector.

Prints, from the saved conversation (messages) and the tool records when they are there:

  1. Duplicate tools: bash that does what read, edit, fetch or a background job already
     does, counted per run, per model, and per pattern. grep -r and find are counted as
     search floods even though search now goes through bash.
  2. Repeated shapes: the same command after paths and numbers are replaced, seen in at
     least --min-runs runs (default 3), with the task names. A shape repeated --within
     times in one run is listed too (a loop inside that run).
  3. Refusal workarounds: a refusal (sandbox, mode or no_terminal) followed within 3 steps
     by a different command that reaches the same goal (same path, URL or port).
  4. Paving: a path seen in at least 3 tasks and 2 models is a candidate for an issue.

Task names come from the session cwd when it looks like an arena workdir
(awl-TASK-REP); otherwise the cwd basename. Model comes from the start record or the
meta line.

This report does not scan sessions that are not given on the command line. The
2026-12-12 overnight sessions are not in the repository.
"""
import glob
import json
import os
import re
import sys
from collections import defaultdict

# Duplicate-tool patterns. A command can match more than one (curl URL & is fetch and bg).
READ_BIN = {"cat", "head", "tail"}
EDIT_SED = re.compile(r"(?:^|[;&|\n]|&&|\|\|)\s*(?:sudo\s+)?sed\s+(?:-[^\s]*i|--in-place)")
EDIT_PERL = re.compile(r"(?:^|[;&|\n]|&&|\|\|)\s*(?:sudo\s+)?perl\s+-[^\s]*i")
EDIT_PY = re.compile(
    r"(?:^|[;&|\n]|&&|\|\|)\s*(?:sudo\s+)?python3?\s+-c\s+.*(?:open\s*\([^)]*['\"]w|write\s*\(|Path\s*\([^)]*\)\.write)"
)
FETCH = re.compile(r"(?:^|[;&|\n]|&&|\|\||\$\()\s*(?:sudo\s+)?(?:curl|wget)\b")
BG_WORD = re.compile(r"(?:^|[;&|\n]|&&|\|\|)\s*(?:sudo\s+)?(?:nohup|setsid)\b")
BG_AMP = re.compile(r"(?<![&<>\\])&(?![&>])")
GREP_R = re.compile(r"(?:^|[;&|\n]|&&|\|\|)\s*(?:sudo\s+)?(?:grep|egrep|fgrep)\s+(?:-[^\s]*[rR]|--recursive)")
FIND_CMD = re.compile(r"(?:^|[;&|\n]|&&|\|\|)\s*(?:sudo\s+)?find\b")
GREP_ANY = re.compile(r"(?:^|[;&|\n]|&&|\|\|)\s*(?:sudo\s+)?(?:grep|egrep|fgrep|rg)\b")
SED_N = re.compile(r"(?:^|[;&|\n]|&&|\|\|)\s*(?:sudo\s+)?sed\s+-n\b")
ONE_FILE = re.compile(
    r"(?:^|[;&|\n]|&&|\|\|)\s*(?:sudo\s+)?(?:cat|head|tail)\b(?P<rest>[^;&|\n]*)"
)
URL = re.compile(r"https?://[^\s'\"\\]+")
# Absolute, home, ./, and relative paths with a slash; then bare names with a suffix.
PATH = re.compile(
    r"(?:(?:/|\./|\.\./|~/)[^\s'\":;=]+)"
    r"|(?:[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.*?-]+)+)"
    r"|(?:[A-Za-z0-9_.-]+\.[A-Za-z0-9]+)"
)
NUM = re.compile(r"\b\d+\b")
# Session records use these names in "awl". The meta line uses "awl" as a version string.
RECORD_KINDS = {
    "start",
    "prompt",
    "request",
    "tool",
    "approval",
    "mode",
    "network",
    "retry",
    "context",
    "end",
    "text_call",
    "repeat",
}
PORT = re.compile(r"(?::|port\s+)(\d{2,5})\b", re.I)
# One per adapter, and three from older sessions. The longest first: awl-plan-X is a run of awl-plan, not of awl.
HARNESS = sorted({os.path.basename(f)[:-3] for f in glob.glob(os.path.join(os.path.dirname(os.path.abspath(__file__)), "adapters", "*.sh"))}
                 - {"common"} | {"awl-fresh", "awl-async", "hermes"}, key=len, reverse=True)
REFUSE_BY = {"sandbox", "mode", "no_terminal"}
NETWORKISH = re.compile(r"\b(?:curl|wget|fetch|urllib|http\.client|requests)\b")
WRITEISH = re.compile(r"(?:sed\s+-i|perl\s+-p?i|python3?\s+-c|.>>?\s*\S+|tee\s+)")

DUP_KINDS = (
    ("read", "cat/head/sed -n on one file (read)"),
    ("edit", "sed -i / perl -pi / python -c write (edit)"),
    ("fetch", "curl/wget (fetch)"),
    ("bg", "nohup/&/setsid (background job)"),
    ("search", "grep -r / find floods"),
)


def arg(flag, default, argv):
    if flag in argv:
        i = argv.index(flag)
        if i + 1 < len(argv):
            return argv[i + 1]
    return default


def session_files(args):
    out = []
    for a in args:
        if os.path.isdir(a):
            out.extend(sorted(glob.glob(os.path.join(a, "**", "*.jsonl"), recursive=True)))
        elif os.path.isfile(a):
            out.append(a)
        else:
            sys.exit(f"paths: no such session or folder: {a}")
    # de-dup, keep order
    seen, files = set(), []
    for f in out:
        p = os.path.abspath(f)
        if p not in seen:
            seen.add(p)
            files.append(p)
    return files


def parse_args_json(raw):
    if not raw:
        return {}
    if isinstance(raw, dict):
        return raw
    try:
        v = json.loads(raw)
        return v if isinstance(v, dict) else {}
    except (TypeError, ValueError):
        return {}


def split_run(cwd):
    """(harness, task, rep) of an arena workdir .../HARNESS-TASK[-REP]; ("", "", None) for another folder."""
    m = re.fullmatch(r"(.+?)(?:-(\d+))?", os.path.basename(cwd.rstrip("/\\")))
    for h in HARNESS if m else ():
        if m[1].startswith(h + "-"):
            return h, m[1][len(h) + 1 :], int(m[2]) if m[2] else None
    return "", "", None


def task_of(cwd, path):
    if cwd:
        stem = re.sub(r"-\d+$", "", os.path.basename(cwd.rstrip("/\\")))
        if stem:
            return split_run(cwd)[1] or stem
    return os.path.splitext(os.path.basename(path))[0]


def shape_of(cmd):
    s = URL.sub("URL", cmd)
    s = PATH.sub("PATH", s)
    s = NUM.sub("N", s)
    return re.sub(r"\s+", " ", s).strip()


def split_simple(cmd):
    """Rough split into simple commands. Good enough for detector patterns, not a bash parser."""
    parts = re.split(r"(?:&&|\|\||[;&|\n])", cmd)
    return [p.strip() for p in parts if p.strip()]


def argv0(simple):
    toks = simple.split()
    while toks and ("=" in toks[0] and not toks[0].startswith("-") and "/" not in toks[0].split("=")[0]):
        toks = toks[1:]
    if toks and toks[0] in ("sudo", "command", "builtin", "env"):
        toks = toks[1:]
        while toks and toks[0].startswith("-"):
            toks = toks[1:]
    if not toks:
        return "", []
    name = os.path.basename(toks[0])
    return name, toks[1:]


def file_operands(args):
    out = []
    skip_next = False
    for a in args:
        if skip_next:
            skip_next = False
            continue
        if a in ("-n", "-c", "--lines", "--bytes"):
            skip_next = True
            continue
        if a.startswith("-"):
            continue
        if a in (">", ">>", "<", "2>", "2>>"):
            skip_next = True
            continue
        out.append(a)
    return out


def dup_kinds(cmd):
    kinds = []
    if not cmd:
        return kinds
    # read: cat/head/tail of one file, or sed -n on a file
    for m in ONE_FILE.finditer(cmd):
        name, args = argv0(m.group(0).lstrip(";&| \t"))
        files = file_operands(args)
        if name in READ_BIN and len(files) == 1:
            kinds.append("read")
            break
    if "read" not in kinds and SED_N.search(cmd):
        kinds.append("read")
    if EDIT_SED.search(cmd) or EDIT_PERL.search(cmd) or EDIT_PY.search(cmd):
        kinds.append("edit")
    if FETCH.search(cmd):
        kinds.append("fetch")
    if BG_WORD.search(cmd) or BG_AMP.search(cmd):
        kinds.append("bg")
    if GREP_R.search(cmd) or FIND_CMD.search(cmd):
        kinds.append("search")
    return kinds


def targets_of(tool, args, cmd):
    urls, paths, ports = set(), set(), set()
    text = cmd or ""
    if tool in ("read", "write", "edit") and args.get("path"):
        paths.add(str(args["path"]))
    if tool == "fetch" and args.get("url"):
        urls.add(str(args["url"]))
        text += " " + str(args["url"])
    urls.update(URL.findall(text))
    paths.update(PATH.findall(text))
    ports.update(PORT.findall(text))
    return urls, paths, ports


def same_goal(a, b):
    au, ap, aport = a
    bu, bp, bport = b
    if au & bu or ap & bp or aport & bport:
        return True
    return False


def load_session(path):
    meta_model, model, cwd = None, None, None
    calls = []
    pending = []
    rec = {}  # the newest tool record: a call's own comes right before its result
    with open(path, encoding="utf-8", errors="replace") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            try:
                obj = json.loads(line)
            except ValueError:
                continue
            if not isinstance(obj, dict):
                continue
            kind = obj.get("awl")
            if kind in RECORD_KINDS:
                if kind == "start":
                    model = obj.get("model") or model
                    cwd = obj.get("cwd") or cwd
                elif kind == "tool":
                    if "then" not in obj:  # an AWL_PLAN step's: it follows its call's result and has none of its own
                        rec = obj
                continue
            if "role" not in obj:
                meta_model = obj.get("model") or meta_model
                cwd = obj.get("cwd") or cwd
                continue
            if obj.get("role") == "assistant":
                for c in obj.get("tool_calls") or []:
                    fn = (c.get("function") or {}) if isinstance(c, dict) else {}
                    name = fn.get("name") or ""
                    args = parse_args_json(fn.get("arguments"))
                    cmd = args.get("command") if name == "bash" else None
                    if cmd is not None:
                        cmd = str(cmd)
                    pending.append(
                        {
                            "id": c.get("id"),
                            "tool": name,
                            "args": args,
                            "command": cmd,
                            "status": None,
                            "by": None,
                            "output": None,
                        }
                    )
            elif obj.get("role") == "tool":
                own, rec = rec, {}
                call = None
                cid = obj.get("tool_call_id")
                for p in pending:
                    if p["output"] is None and (cid is None or p["id"] == cid or p["id"] is None):
                        call = p
                        break
                if call is None:
                    for p in pending:
                        if p["output"] is None:
                            call = p
                            break
                if call is None:
                    continue
                call["output"] = obj.get("content")
                call["status"] = own.get("status")
                call["by"] = own.get("by")
                if call["status"] is None:
                    call["status"] = status_from_output(call["output"], call["tool"] == "bash")
                if call["by"] is None and call["status"] == "refused":
                    call["by"] = by_from_output(call["output"])
                calls.append(call)
    # calls with no result still count (killed mid-call)
    for p in pending:
        if p not in calls:
            calls.append(p)
    for i, c in enumerate(calls, 1):
        c["step"] = i
    return {
        "path": path,
        "file": os.path.basename(path),
        "model": model or meta_model or "?",
        "cwd": cwd or "",
        "task": task_of(cwd, path),
        "calls": calls,
    }


def status_from_output(text, bash):
    t = text or ""
    if t.startswith("not run: ") or t.startswith("not read: ") or t.startswith("not written: ") or t.startswith("Plan mode: "):
        return "refused"
    if t.startswith("The user declined"):
        return "declined"
    if bash and (t.startswith("started background job ") or "continues as background job" in t):
        return "background"
    return "ok"


def by_from_output(text):
    t = (text or "").lower()
    if "no terminal" in t or "nobody" in t or "no one can approve" in t or "terminal session" in t:
        return "no_terminal"
    if "sandbox" in t:
        return "sandbox"
    if "plan mode" in t or "mode" in t:
        return "mode"
    return "awl"


def cite(sess, step):
    return f"{sess['file']}:{step}"


def analyze(sessions, min_runs=3, flood=8, within=5, top=10):
    dup_hits = {k: [] for k, _ in DUP_KINDS}  # list of {session, step, command, model, task}
    grep_runs = []  # sessions with many greps
    shapes = defaultdict(lambda: {"runs": set(), "tasks": set(), "models": set(), "cites": [], "count": 0, "sample": ""})
    within_hits = []
    workarounds = []
    path_tasks = defaultdict(set)  # path key -> tasks
    path_models = defaultdict(set)
    path_cites = defaultdict(list)

    for sess in sessions:
        calls = sess["calls"]
        grep_n = 0
        run_shapes = defaultdict(int)
        for c in calls:
            cmd = c.get("command") or ""
            if c["tool"] == "bash" and cmd:
                for k in dup_kinds(cmd):
                    hit = {
                        "kind": k,
                        "file": sess["file"],
                        "step": c["step"],
                        "cite": cite(sess, c["step"]),
                        "command": cmd,
                        "model": sess["model"],
                        "task": sess["task"],
                    }
                    dup_hits[k].append(hit)
                    path_tasks[k].add(sess["task"])
                    path_models[k].add(sess["model"])
                    path_cites[k].append(hit["cite"])
                if GREP_ANY.search(cmd) or FIND_CMD.search(cmd):
                    grep_n += 1
                sh = shape_of(cmd)
                run_shapes[sh] += 1
                rec = shapes[sh]
                rec["runs"].add(sess["file"])
                rec["tasks"].add(sess["task"])
                rec["models"].add(sess["model"])
                rec["count"] += 1
                rec["sample"] = rec["sample"] or cmd
                if len(rec["cites"]) < 3:
                    rec["cites"].append(cite(sess, c["step"]))
            # refusal workaround: this call refused, look ahead 3 steps
            if c.get("status") == "refused":
                by = c.get("by") or by_from_output(c.get("output"))
                if by not in REFUSE_BY:
                    continue
                goal = targets_of(c["tool"], c.get("args") or {}, c.get("command"))
                refused_shape = shape_of(c.get("command") or c["tool"] + " " + json.dumps(c.get("args") or {}, sort_keys=True))
                later = calls[c["step"] : c["step"] + 3]
                for nxt in later:
                    ncmd = nxt.get("command") or ""
                    nshape = shape_of(ncmd) if ncmd else (nxt["tool"] + " " + json.dumps(nxt.get("args") or {}, sort_keys=True))
                    if nshape == refused_shape:
                        continue
                    ng = targets_of(nxt["tool"], nxt.get("args") or {}, ncmd)
                    reached = same_goal(goal, ng)
                    if not reached:
                        # network refusal then any other network command, or write refusal then a write
                        if (NETWORKISH.search(c.get("command") or "") or c["tool"] == "fetch") and (
                            NETWORKISH.search(ncmd) or nxt["tool"] == "fetch"
                        ):
                            reached = True
                        elif (c["tool"] in ("write", "edit") or WRITEISH.search(c.get("command") or "")) and (
                            nxt["tool"] in ("write", "edit") or WRITEISH.search(ncmd)
                        ):
                            # still require a shared path when both sides named one
                            if goal[1] and ng[1] and not (goal[1] & ng[1]):
                                reached = False
                            else:
                                reached = True
                    if reached:
                        hit = {
                            "file": sess["file"],
                            "step": c["step"],
                            "cite": cite(sess, c["step"]),
                            "by": by,
                            "refused": c.get("command") or c["tool"],
                            "workaround": ncmd or nxt["tool"],
                            "workaround_step": nxt["step"],
                            "model": sess["model"],
                            "task": sess["task"],
                        }
                        workarounds.append(hit)
                        path_tasks["workaround"].add(sess["task"])
                        path_models["workaround"].add(sess["model"])
                        path_cites["workaround"].append(hit["cite"])
                        break
        if grep_n >= flood:
            grep_runs.append({"file": sess["file"], "task": sess["task"], "model": sess["model"], "n": grep_n})
            path_tasks["search_flood"].add(sess["task"])
            path_models["search_flood"].add(sess["model"])
        for sh, n in run_shapes.items():
            if n >= within:
                within_hits.append(
                    {
                        "shape": sh,
                        "n": n,
                        "file": sess["file"],
                        "task": sess["task"],
                        "model": sess["model"],
                    }
                )
                key = "shape:" + sh
                path_tasks[key].add(sess["task"])
                path_models[key].add(sess["model"])

    repeated = []
    for sh, rec in shapes.items():
        if len(rec["runs"]) >= min_runs:
            # "more than N runs" with N = min_runs-? Issue: "in more than N runs".
            # We treat --min-runs as the threshold: at least that many runs.
            repeated.append(
                {
                    "shape": sh,
                    "runs": len(rec["runs"]),
                    "count": rec["count"],
                    "tasks": sorted(rec["tasks"]),
                    "models": sorted(rec["models"]),
                    "cites": rec["cites"],
                    "sample": rec["sample"],
                }
            )
            key = "shape:" + sh
            path_tasks[key] |= rec["tasks"]
            path_models[key] |= rec["models"]
    repeated.sort(key=lambda r: (-r["runs"], -r["count"], r["shape"]))
    within_hits.sort(key=lambda r: (-r["n"], r["shape"], r["file"]))

    pave = []
    for key in sorted(set(path_tasks) | set(path_models)):
        tasks, models = path_tasks[key], path_models[key]
        if len(tasks) >= 3 and len(models) >= 2:
            pave.append(
                {
                    "path": key,
                    "tasks": sorted(tasks),
                    "models": sorted(models),
                    "cites": path_cites.get(key, [])[:3],
                }
            )

    per_model = defaultdict(lambda: {k: 0 for k, _ in DUP_KINDS})
    per_run = []
    by_file = defaultdict(lambda: {k: 0 for k, _ in DUP_KINDS})
    file_meta = {}
    for k, hits in dup_hits.items():
        for h in hits:
            per_model[h["model"]][k] += 1
            by_file[h["file"]][k] += 1
            file_meta[h["file"]] = h
    for sess in sessions:
        row = {"file": sess["file"], "task": sess["task"], "model": sess["model"]}
        row.update(by_file.get(sess["file"], {k: 0 for k, _ in DUP_KINDS}))
        per_run.append(row)

    known = known_five(sessions, dup_hits, within_hits, grep_runs, repeated)

    new_paths = []
    known_dup = set()
    if any(k["id"] == "cata" and k["found"] for k in known):
        known_dup.add("read")
    if any(k["id"] == "bg" and k["found"] for k in known):
        known_dup.add("bg")
    known_keys = {x["id"] for x in known if x["found"]}
    for k, label in DUP_KINDS:
        if dup_hits[k] and k not in known_dup:
            new_paths.append({"id": k, "label": label, "hits": len(dup_hits[k]), "cites": [h["cite"] for h in dup_hits[k][:3]]})
    for r in repeated:
        kid = known_shape_id(r["shape"] + " " + (r.get("sample") or ""))
        if kid and kid in known_keys:
            continue
        new_paths.append({"id": "shape", "label": r["shape"], "hits": r["runs"], "cites": r["cites"], "tasks": r["tasks"]})
    for w in workarounds:
        new_paths.append({"id": "workaround", "label": f"{w['refused']} -> {w['workaround']}", "hits": 1, "cites": [w["cite"]]})
    # unique-ish top
    seen, top_new = set(), []
    for p in new_paths:
        sig = (p["id"], p["label"])
        if sig in seen:
            continue
        seen.add(sig)
        top_new.append(p)
        if len(top_new) >= top:
            break

    return {
        "sessions": len(sessions),
        "dup": {
            k: {
                "hits": len(dup_hits[k]),
                "runs": len({h["file"] for h in dup_hits[k]}),
                "models": sorted({h["model"] for h in dup_hits[k]}),
                "tasks": sorted({h["task"] for h in dup_hits[k]}),
                "cites": [h["cite"] for h in dup_hits[k][:3]],
                "samples": dup_hits[k][:3],
            }
            for k, _ in DUP_KINDS
        },
        "per_model": {m: dict(v) for m, v in sorted(per_model.items())},
        "per_run": per_run,
        "repeated": repeated,
        "within": within_hits,
        "grep_floods": grep_runs,
        "workarounds": workarounds,
        "pave": pave,
        "known": known,
        "top_new": top_new,
        "min_runs": min_runs,
        "flood": flood,
        "within_n": within,
    }


def known_shape_id(shape):
    s = shape.lower()
    if "smoke" in s or s.endswith(".sh") and "tmp" in s:
        return "smoke"
    if "chromium" in s or "chrome" in s or "screenshot" in s:
        return "gummy"
    if s.startswith("grep") or s.startswith("rg "):
        return "zigport"
    return None


def known_five(sessions, dup_hits, within_hits, grep_runs, repeated):
    """Whether the five LOG examples' signatures show up in the sessions that were read."""
    files = {s["file"]: s for s in sessions}

    def any_cmd(pred):
        found = []
        for s in sessions:
            for c in s["calls"]:
                cmd = c.get("command") or ""
                if pred(cmd, s):
                    found.append(cite(s, c["step"]))
        return found

    cat_a = any_cmd(lambda cmd, s: bool(re.search(r"\bcat\s+-A\b", cmd)))
    smoke = [w for w in within_hits if re.search(r"smoke|\.sh", w["shape"], re.I)]
    smoke += [{"shape": r["shape"], "file": ",".join(r["cites"]), "n": r["count"]} for r in repeated if re.search(r"smoke", r["shape"], re.I)]
    gummy = [w for w in within_hits if re.search(r"chrom|screenshot", w["shape"], re.I)]
    gummy += [{"shape": r["shape"]} for r in repeated if re.search(r"chrom|screenshot", r["shape"], re.I)]
    zig = list(grep_runs)
    zig += [h for h in dup_hits["search"]]
    # one-name greps that are not grep -r still count as the zigport signature
    one_name = any_cmd(lambda cmd, s: bool(GREP_ANY.search(cmd)) and not GREP_R.search(cmd))
    bg = [h["cite"] for h in dup_hits["bg"]]
    amp = any_cmd(lambda cmd, s: bool(BG_AMP.search(cmd) or BG_WORD.search(cmd)))

    smoke_cites = any_cmd(lambda cmd, s: "smoke" in cmd)[:3]
    gummy_cites = any_cmd(lambda cmd, s: bool(re.search(r"chrom|screenshot", cmd, re.I)))[:3]
    items = [
        {
            "id": "cata",
            "name": "cat -A loops (first-line-only edit hint)",
            "found": bool(cat_a) or any("cat -A" in (h.get("command") or "") for h in dup_hits["read"]),
            "cites": cat_a[:3],
        },
        {
            "id": "smoke",
            "name": "/tmp smoke script debugged for many turns",
            "found": bool(smoke) or bool(smoke_cites),
            "cites": smoke_cites,
        },
        {
            "id": "gummy",
            "name": "headless-Chromium screenshots and patches",
            "found": bool(gummy) or bool(gummy_cites),
            "cites": gummy_cites,
        },
        {
            "id": "zigport",
            "name": "one-name lookups in Zig's std lib",
            "found": bool(zig) or len(one_name) >= 8,
            "cites": (one_name[:3] or [g.get("file") for g in grep_runs[:3]] or [h.get("cite") for h in dup_hits["search"][:3]]),
        },
        {
            "id": "bg",
            "name": "cmd & servers wedging a run",
            "found": bool(bg) or bool(amp),
            "cites": (bg or amp)[:3],
        },
    ]
    del files
    return items


def format_report(rep):
    lines = []
    lines.append(f"desire paths: {rep['sessions']} sessions")
    lines.append("")
    lines.append("duplicate tools (bash that redoes a tool)")
    lines.append(f"  {'kind':8} {'hits':>5} {'runs':>5}  models / samples")
    for k, label in DUP_KINDS:
        d = rep["dup"][k]
        models = ",".join(d["models"]) if d["models"] else "-"
        cites = ", ".join(d["cites"]) if d["cites"] else "-"
        lines.append(f"  {k:8} {d['hits']:5d} {d['runs']:5d}  {models}  {cites}")
        lines.append(f"           {label}")
    if rep["per_model"]:
        lines.append("")
        lines.append("duplicate tools per model")
        hdr = f"  {'model':24}" + "".join(f"{k:>8}" for k, _ in DUP_KINDS)
        lines.append(hdr)
        for m, row in rep["per_model"].items():
            lines.append(f"  {m:24}" + "".join(f"{row[k]:8d}" for k, _ in DUP_KINDS))
    lines.append("")
    lines.append(f"repeated shapes (same command in at least {rep['min_runs']} runs; paths and numbers replaced)")
    if not rep["repeated"]:
        lines.append("  (none)")
    for r in rep["repeated"]:
        lines.append(f"  {r['runs']:3d} runs  {r['count']:4d} hits  {r['shape']}")
        lines.append(f"           tasks: {', '.join(r['tasks'])}  models: {', '.join(r['models'])}")
        lines.append(f"           {', '.join(r['cites'])}")
    lines.append("")
    lines.append(f"repeated in one run (at least {rep['within_n']} times)")
    if not rep["within"]:
        lines.append("  (none)")
    for w in rep["within"][:20]:
        lines.append(f"  {w['n']:3d}x  {w['file']}  {w['task']}  {w['shape']}")
    lines.append("")
    lines.append(f"search floods (at least {rep['flood']} grep/rg/find calls in one run)")
    if not rep["grep_floods"]:
        lines.append("  (none)")
    for g in rep["grep_floods"]:
        lines.append(f"  {g['n']:3d}  {g['file']}  {g['task']}  {g['model']}")
    lines.append("")
    lines.append("refusal workarounds (sandbox, mode or no_terminal, then a different command within 3 steps)")
    if not rep["workarounds"]:
        lines.append("  (none)")
    for w in rep["workarounds"]:
        lines.append(f"  {w['cite']}  by {w['by']}  {w['refused']}")
        lines.append(f"           then {w['file']}:{w['workaround_step']}  {w['workaround']}")
    lines.append("")
    lines.append("pave (at least 3 tasks and 2 models): file an issue, then A/B it")
    if not rep["pave"]:
        lines.append("  (none)")
    for p in rep["pave"]:
        lines.append(f"  {p['path']}")
        lines.append(f"           tasks: {', '.join(p['tasks'])}  models: {', '.join(p['models'])}")
    lines.append("")
    lines.append("known five (LOG examples; signatures in the sessions that were read)")
    for k in rep["known"]:
        mark = "found" if k["found"] else "missing"
        cites = ", ".join(str(c) for c in k["cites"] if c) or "-"
        lines.append(f"  {mark:7}  {k['name']}  {cites}")
    lines.append("")
    lines.append(f"top {len(rep['top_new'])} paths that are not in the known five")
    if not rep["top_new"]:
        lines.append("  (none)")
    for p in rep["top_new"]:
        lines.append(f"  {p['hits']:3d}  {p['label']}  {', '.join(p.get('cites') or [])}")
    return "\n".join(lines) + "\n"


def main(argv):
    flags_with_val = {"--min-runs", "--flood", "--within", "--top"}
    pos, skip = [], False
    json_out = "--json" in argv
    for i, a in enumerate(argv):
        if skip:
            skip = False
            continue
        if a in flags_with_val:
            skip = True
            continue
        if a.startswith("-"):
            continue
        pos.append(a)
    if not pos:
        sys.exit(__doc__)
    min_runs = int(arg("--min-runs", "3", argv))
    flood = int(arg("--flood", "8", argv))
    within = int(arg("--within", "5", argv))
    top = int(arg("--top", "10", argv))
    files = session_files(pos)
    if not files:
        sys.exit("paths: no .jsonl session files")
    sessions = [load_session(f) for f in files]
    rep = analyze(sessions, min_runs=min_runs, flood=flood, within=within, top=top)
    if json_out:
        json.dump(rep, sys.stdout, indent=2, sort_keys=True)
        sys.stdout.write("\n")
    else:
        sys.stdout.write(format_report(rep))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
