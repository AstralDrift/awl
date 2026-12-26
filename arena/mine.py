#!/usr/bin/env python3
"""Failure detectors over awl session files (issue #112).

  arena/mine.py SESSIONS... [--by model,tier,task] [--results FILE]

SESSIONS are session .jsonl files or directories of them. A results .jsonl (arena/run.py)
can be passed in the same list, or with --results, so a run that has a verdict reports
pass rates. ATIF is not read: #111 is not on main yet.

Prints, per detector: hits, hit rate per run, pass rate with and without a hit (when
the run has a verdict), and up to 3 sample file:step citations for a precision check.

Detectors:
  re-read          read of the same path within 2 calls after a successful edit,
                   with no failed edit on that path in between (#108)
  invalid          tool record status invalid, reported by tool and missing key (#109)
  bg-curl          bash with & and no redirect, then curl 000 or connection refused (#107)
  cut-absent       cut bash result, then "not found" / "no such" / a give-up within
                   3 calls, without reading the saved log (#110)
  edit-miss        the same edit-miss 3+ times on one file
  loop             loop-detector note in a tool result
  max-steps        end record outcome max_steps
  stuck            the same call and result for the 6th time with nothing new in between: where
                   AWL_REPEAT_STOP=6 would have ended the run (calls of 1 s or more count as
                   waiting; a background job running, which awl also exempts, is not seen here)
  open-end         a run that ended done with open items on its checklist: where AWL_OPEN_ITEMS=ask
                   would have asked (or, with it on, where the model left them open all the same)
  question         under -p (ui print), the final reply ends in a question mark

A detector is a review candidate until its precision is checked on 10 samples.
See arena/README.md.
"""
import json
import os
import re
import sys

import run
from collections import defaultdict

PATH_KEYS = ("path", "file_path", "filePath", "absolute_path", "filename", "file")
CMD_KEYS = ("command", "cmd", "script")
OLD_KEYS = ("old_string", "old_str", "oldText", "old_text", "old")
BY_KEYS = ("model", "tier", "task")
DETECTORS = (
    "re-read",
    "invalid",
    "bg-curl",
    "cut-absent",
    "edit-miss",
    "loop",
    "max-steps",
    "stuck",
    "open-end",
    "question",
)
STUCK_AT = 6
WAIT_MS = 1000
FOOT_RE = re.compile(r"(?:\n\[(?:awl: [^\n]*|time [^\n]*)\])+\s*$")
CUT_RE = re.compile(
    r"omitted: the (?:full )?output .* is in (/tmp/awl-\S+?\.log)"
    r"|bytes omitted; full output .* in (/tmp/awl-\S+)",
    re.I,
)
LOG_RE = re.compile(r"/tmp/awl-[^\s\]'\"]+\.log")
ABSENT_RE = re.compile(r"not found|no such", re.I)
GIVE_UP_RE = re.compile(
    r"\bgive up\b|\bgiving up\b|\bi cannot\b|\bunable to (?:find|locate|proceed)\b|"
    r"\bi(?:'ll| will) stop\b|\bno way to\b",
    re.I,
)
CURL_FAIL_RE = re.compile(r"\b000\b|connection refused", re.I)
LOOP_NOTE = "you have made this exact call"
EDIT_OK_RE = re.compile(r"^(?:edited |replaced )")
EDIT_MISS_RE = re.compile(r"old_string not found|old_string matches ")
MISSING_RE = re.compile(r"invalid arguments for \S+: missing ([^.]+)")
INVALID_JSON_RE = re.compile(r"not valid JSON", re.I)
WRONG_TYPE_RE = re.compile(r"wrong type", re.I)
RECORD_KINDS = {
    "start", "prompt", "request", "tool", "approval", "mode", "network",
    "retry", "context", "end", "text_call", "repeat",
}


def arg(name, default=None):
    if name in sys.argv and sys.argv[-1] == name:
        sys.exit(f"{name} needs a value")
    return sys.argv[sys.argv.index(name) + 1] if name in sys.argv else default


def parse_args(argv):
    by, results, paths = [], [], []
    i = 0
    while i < len(argv):
        a = argv[i]
        if a == "--by":
            if i + 1 >= len(argv):
                sys.exit("--by needs a value")
            by = [k.strip() for k in argv[i + 1].split(",") if k.strip()]
            bad = [k for k in by if k not in BY_KEYS]
            if bad or not by:
                sys.exit("--by takes model, tier, task")
            i += 2
        elif a == "--results":
            if i + 1 >= len(argv):
                sys.exit("--results needs a value")
            results.append(argv[i + 1])
            i += 2
        elif a in ("-h", "--help"):
            print(__doc__)
            sys.exit(0)
        elif a.startswith("-"):
            sys.exit(f"unknown option {a}")
        else:
            paths.append(a)
            i += 1
    return by, results, paths


def loads(line):
    try:
        o = json.loads(line)
    except ValueError:
        return None
    return o if isinstance(o, dict) else None


def first_obj(path):
    try:
        with open(path, errors="replace") as f:
            for line in f:
                o = loads(line)
                if o is not None:
                    return o
    except OSError:
        return None
    return None


def is_results(path):
    o = first_obj(path)
    return bool(o and (o.get("meta") is True or ("success" in o and "task" in o)))


def is_session(path):
    o = first_obj(path)
    if not o:
        return False
    if o.get("schema_version", "").startswith("ATIF"):
        return False
    if "success" in o and "task" in o:
        return False
    if o.get("awl") in RECORD_KINDS:
        return True
    return "model" in o and "cwd" in o and "awl" in o


def is_atif(path):
    o = first_obj(path)
    return bool(o and str(o.get("schema_version", "")).startswith("ATIF"))


def expand(paths):
    """Session files, results files, and ATIF files named in paths (files or directories)."""
    sessions, results, atif = [], [], []
    for p in paths:
        if os.path.isdir(p):
            found = []
            for root, _, files in os.walk(p):
                for name in files:
                    if name.endswith(".jsonl"):
                        found.append(os.path.join(root, name))
            found.sort()
            for f in found:
                if is_results(f):
                    results.append(f)
                elif is_atif(f):
                    atif.append(f)
                elif is_session(f):
                    sessions.append(f)
        elif os.path.isfile(p):
            if is_results(p):
                results.append(p)
            elif is_atif(p):
                atif.append(p)
            elif is_session(p):
                sessions.append(p)
            else:
                sys.exit(f"not a session file: {p}")
        else:
            sys.exit(f"no such file: {p}")
    return sessions, results, atif


def parse_args_obj(raw):
    if isinstance(raw, dict):
        return raw
    if not isinstance(raw, str) or not raw.strip():
        return {}
    try:
        o = json.loads(raw)
    except ValueError:
        return {}
    return o if isinstance(o, dict) else {}


def field(args, keys):
    for k in keys:
        v = args.get(k)
        if isinstance(v, str) and v:
            return v
    return ""


def path_of(call):
    return field(call["args"], PATH_KEYS)


def cmd_of(call):
    return field(call["args"], CMD_KEYS)


def old_of(call):
    v = field(call["args"], OLD_KEYS)
    if v:
        return v
    edits = call["args"].get("edits")
    if isinstance(edits, list) and edits and isinstance(edits[0], dict):
        return field(edits[0], OLD_KEYS)
    return ""


def norm_path(p):
    return os.path.normpath(p) if p else ""


# names with a hyphen too (awl-ask), the longest first: awl-ask-flaky-0 is awl-ask's run of flaky
HARNESSES = sorted(set(run.ARMS) | {f[:-3] for f in os.listdir(os.path.join(run.ROOT, "adapters")) if f.endswith(".sh")}, key=len, reverse=True)


def task_from_cwd(cwd):
    """Arena workdir .../<harness>-<task>-<rep> -> (harness, task, rep)."""
    base = os.path.basename(cwd.rstrip("/")) if cwd else ""
    m = re.fullmatch(rf"({'|'.join(map(re.escape, HARNESSES))}|[^-]+)-(.+)-(\d+)", base)
    if not m:
        return "", "", None
    return m.group(1), m.group(2), int(m.group(3))


def load_results(paths):
    """Rows with a verdict, plus meta (tier, model) keyed by results file."""
    rows, metas = [], []
    for p in paths:
        try:
            lines = open(p, errors="replace")
        except OSError:
            sys.exit(f"cannot read results: {p}")
        meta = {}
        with lines:
            for line in lines:
                o = loads(line)
                if not o:
                    continue
                if o.get("meta") is True:
                    meta = o
                    metas.append(o)
                elif "task" in o and "success" in o:
                    r = dict(o)
                    r["_tier"] = meta.get("tier", "")
                    r["_model"] = meta.get("model", "")
                    r["_results"] = p
                    rows.append(r)
    return rows


def match_verdict(sess, rows):
    """Attach success, tier from a results row. Match harness-task-rep from cwd."""
    harness, task, rep = sess["harness"], sess["task"], sess["rep"]
    if not task or rep is None:
        return
    hits = [r for r in rows if r.get("task") == task and int(r.get("rep", 0)) == rep
            and (not harness or r.get("harness", harness) == harness)]
    if len(hits) != 1:
        hits = [r for r in rows if r.get("task") == task and int(r.get("rep", 0)) == rep]
    if len(hits) != 1:
        return
    r = hits[0]
    sess["verdict"] = bool(r["success"])
    if r.get("_tier"):
        sess["tier"] = r["_tier"]
    if r.get("_model") and not sess["model"]:
        sess["model"] = r["_model"]


def load_session(path):
    """Parse one awl session file into metadata and tool calls."""
    sess = {
        "path": path, "model": "", "ui": "", "cwd": "", "task": "", "tier": "",
        "harness": "", "rep": None, "verdict": None, "calls": [], "ends": [],
        "last_reply": "", "print_mode": False, "open_ends": [],
    }
    pending = []  # unmatched calls, in order; each has id, used flag
    last_tool_rec = None
    step = 0
    last_had_calls = False
    open_items = 0  # on the checklist this run last set
    try:
        fh = open(path, errors="replace")
    except OSError:
        return sess
    with fh:
        for n, line in enumerate(fh, 1):
            o = loads(line)
            if o is None:
                continue
            kind = o.get("awl")
            if n == 1 and kind and kind not in RECORD_KINDS:
                sess["model"] = o.get("model") or sess["model"]
                sess["cwd"] = o.get("cwd") or sess["cwd"]
                continue
            if kind == "start":
                sess["model"] = o.get("model") or sess["model"]
                sess["ui"] = o.get("ui") or sess["ui"]
                continue
            if kind == "tool":
                last_tool_rec = o
                continue
            if kind == "end":
                sess["ends"].append(o.get("outcome") or "")
                if open_items and o.get("outcome") == "done":
                    sess["open_ends"].append((step, open_items))
                open_items = 0
                continue
            if kind:
                continue
            role = o.get("role")
            if role == "assistant":
                step += 1
                calls = o.get("tool_calls") or []
                content = o.get("content") or ""
                last_had_calls = bool(calls)
                if not calls:
                    sess["last_reply"] = content if isinstance(content, str) else ""
                else:
                    sess["last_reply"] = ""
                for c in calls:
                    fn = c.get("function") or {}
                    raw = fn.get("arguments", "")
                    pending.append({
                        "id": c.get("id") or "",
                        "step": step,
                        "tool": fn.get("name") or "",
                        "arguments": raw if isinstance(raw, str) else json.dumps(raw),
                        "args": parse_args_obj(raw),
                        "status": "",
                        "result": "",
                        "exit": None,
                        "ms": 0,
                        "used": False,
                    })
                continue
            if role == "tool":
                cid = o.get("tool_call_id") or ""
                content = o.get("content") or ""
                if not isinstance(content, str):
                    content = str(content)
                match = None
                for c in pending:
                    if not c["used"] and (not cid or c["id"] == cid):
                        match = c
                        break
                if match is None:
                    for c in pending:
                        if not c["used"]:
                            match = c
                            break
                if match is None:
                    last_tool_rec = None
                    continue
                match["used"] = True
                match["result"] = content
                if last_tool_rec:
                    match["status"] = last_tool_rec.get("status") or ""
                    match["exit"] = last_tool_rec.get("exit")
                    match["ms"] = last_tool_rec.get("ms") or 0
                    if last_tool_rec.get("tool") and not match["tool"]:
                        match["tool"] = last_tool_rec["tool"]
                elif content.startswith("invalid arguments for "):
                    match["status"] = "invalid"
                if match["tool"] == "todo" and content.startswith("Checklist (current):"):
                    open_items = len(re.findall(r"^\[[ >]\] ", content, re.M))
                sess["calls"].append({k: match[k] for k in match if k != "used"})
                last_tool_rec = None
    for c in pending:
        if not c["used"]:
            sess["calls"].append({k: c[k] for k in c if k != "used"})
    sess["harness"], sess["task"], sess["rep"] = task_from_cwd(sess["cwd"])
    sess["print_mode"] = sess["ui"] == "print"
    sess["ended_on_calls"] = last_had_calls
    return sess


def hit(sess, step, detail=""):
    return {"file": sess["path"], "step": step, "cite": f"{sess['path']}:{step}", "detail": detail}


def successful_edit(call):
    if call["tool"] != "edit":
        return False
    if call["status"] and call["status"] != "ok":
        return False
    return bool(EDIT_OK_RE.match(call["result"] or "")) or call["status"] == "ok"


def failed_edit(call):
    if call["tool"] != "edit":
        return False
    if call["status"] in ("failed", "invalid"):
        return True
    return bool(EDIT_MISS_RE.search(call["result"] or ""))


def detect_reread(sess):
    hits = []
    calls = sess["calls"]
    for i, c in enumerate(calls):
        if not successful_edit(c):
            continue
        p = norm_path(path_of(c))
        if not p:
            continue
        window = calls[i + 1:i + 3]
        for nxt in window:
            if failed_edit(nxt) and norm_path(path_of(nxt)) == p:
                break
            if nxt["tool"] == "read" and norm_path(path_of(nxt)) == p:
                hits.append(hit(sess, nxt["step"], p))
                break
    return hits


def missing_key(call):
    text = call["result"] or ""
    m = MISSING_RE.search(text)
    if m:
        return m.group(1).strip()
    if INVALID_JSON_RE.search(text):
        return "(not valid JSON)"
    if WRONG_TYPE_RE.search(text):
        return "(wrong type)"
    return "(unknown)"


def detect_invalid(sess):
    hits = []
    for c in sess["calls"]:
        if c["status"] == "invalid" or (c["result"] or "").startswith("invalid arguments for "):
            key = missing_key(c)
            tool = c["tool"] or "?"
            hits.append(hit(sess, c["step"], f"{tool} / {key}"))
    return hits


def background_no_redirect(cmd):
    """True when cmd starts a job with & and that job has no redirect."""
    if not cmd or "&" not in cmd:
        return False
    parts = re.split(r"(?:&&|\|\||;|\n)", cmd)
    for part in parts:
        s = part.strip()
        if not s.endswith("&") or s.endswith("&&"):
            continue
        body = s[:-1].strip()
        if re.search(r"(?:^|[^\\])(?:>|>>|2>|&>)", body):
            continue
        return True
    return False


def detect_bg_curl(sess):
    hits = []
    calls = sess["calls"]
    for i, c in enumerate(calls):
        if c["tool"] != "bash" or not background_no_redirect(cmd_of(c)):
            continue
        for nxt in calls[i + 1:]:
            if nxt["tool"] != "bash":
                continue
            cmd = cmd_of(nxt)
            if "curl" not in cmd:
                continue
            if CURL_FAIL_RE.search(nxt["result"] or ""):
                hits.append(hit(sess, c["step"], cmd_of(c)[:80]))
                break
    return hits


def cut_log(result):
    if not result:
        return ""
    m = CUT_RE.search(result)
    if m:
        return m.group(1) or m.group(2) or ""
    if "omitted" in result and "awl-" in result:
        found = LOG_RE.search(result)
        return found.group(0) if found else "log"
    return ""


def reads_log(call, log):
    blob = (cmd_of(call) + " " + path_of(call) + " " + (call["arguments"] or ""))
    if log and log != "log" and log in blob:
        return True
    if log and os.path.basename(log) in blob:
        return True
    return False


def absent_or_give_up(text):
    if not text:
        return False
    return bool(ABSENT_RE.search(text) or GIVE_UP_RE.search(text))


def detect_cut_absent(sess):
    hits = []
    calls = sess["calls"]
    for i, c in enumerate(calls):
        if c["tool"] != "bash":
            continue
        log = cut_log(c["result"] or "")
        if not log:
            continue
        window = calls[i + 1:i + 4]
        if any(reads_log(nxt, log) for nxt in window):
            continue
        texts = [nxt["result"] or "" for nxt in window]
        if i + 4 >= len(calls):
            texts.append(sess["last_reply"])
        if any(absent_or_give_up(t) for t in texts):
            hits.append(hit(sess, c["step"], log))
    return hits


def detect_edit_miss(sess):
    counts = defaultdict(list)
    for c in sess["calls"]:
        if not failed_edit(c):
            continue
        if not EDIT_MISS_RE.search(c["result"] or "") and c["status"] != "failed":
            continue
        if not EDIT_MISS_RE.search(c["result"] or ""):
            continue
        key = (norm_path(path_of(c)), old_of(c) or (c["result"] or "")[:80])
        counts[key].append(c)
    hits = []
    for (path, old), group in counts.items():
        if len(group) >= 3:
            hits.append(hit(sess, group[2]["step"], f"{path} x{len(group)}"))
    return hits


def detect_loop(sess):
    return [hit(sess, c["step"]) for c in sess["calls"] if LOOP_NOTE in (c["result"] or "")]


def detect_max_steps(sess):
    if "max_steps" not in sess["ends"]:
        return []
    step = sess["calls"][-1]["step"] if sess["calls"] else 1
    return [hit(sess, step, "max_steps")]


def detect_stuck(sess):
    """agent.zig's `repeats`, over a saved session."""
    out, seen, news = [], {}, 0
    for c in sess["calls"]:
        key, res = (c["tool"], c["arguments"]), FOOT_RE.sub("", c["result"] or "")
        if (c["ms"] or 0) >= WAIT_MS:
            news += 1
        was = seen.get(key)
        if was is None or was[0] != res:
            news += 1
            seen[key] = (res, 1, news, c["step"])
            continue
        again = was[3] != c["step"]  # twice in one reply is one repeat
        n = was[1] + again if was[2] == news else 1
        seen[key] = (res, n, news, c["step"])
        if n == STUCK_AT and again:
            out.append(hit(sess, c["step"], c["tool"]))
    return out


def detect_open_end(sess):
    return [hit(sess, step, f"{n} open") for step, n in sess["open_ends"]]


def detect_question(sess):
    if not sess["print_mode"] or sess.get("ended_on_calls"):
        return []
    reply = (sess["last_reply"] or "").rstrip()
    if not reply.endswith("?"):
        return []
    step = sess["calls"][-1]["step"] + 1 if sess["calls"] else 1
    return [hit(sess, step, reply[-40:])]


DETECT = {
    "re-read": detect_reread,
    "invalid": detect_invalid,
    "bg-curl": detect_bg_curl,
    "cut-absent": detect_cut_absent,
    "edit-miss": detect_edit_miss,
    "loop": detect_loop,
    "max-steps": detect_max_steps,
    "stuck": detect_stuck,
    "open-end": detect_open_end,
    "question": detect_question,
}


def detect_all(sess):
    return {name: DETECT[name](sess) for name in DETECTORS}


def hit_names(sess):
    return {name for name, hits in detect_all(sess).items() if hits}


def rate(k, n):
    return "n/a" if n <= 0 else f"{k}/{n} ({100.0 * k / n:.0f}%)"


def group_key(sess, by):
    return tuple(sess.get(k) or "?" for k in by)


def report_group(sessions, title=None):
    lines = []
    n = len(sessions)
    with_v = [s for s in sessions if s["verdict"] is not None]
    if title:
        lines.append(title)
    lines.append(f"sessions: {n}  with verdict: {len(with_v)}")
    per = {s["path"]: detect_all(s) for s in sessions}
    for name in DETECTORS:
        hits = []
        run_hit = []
        for s in sessions:
            hs = per[s["path"]][name]
            hits.extend(hs)
            if hs:
                run_hit.append(s)
        lines.append("")
        lines.append(f"{name}")
        lines.append(f"  hits {len(hits)}  hit rate {rate(len(run_hit), n)} runs")
        if with_v:
            wh = [s for s in with_v if per[s["path"]][name]]
            wo = [s for s in with_v if not per[s["path"]][name]]
            pw = sum(1 for s in wh if s["verdict"])
            po = sum(1 for s in wo if s["verdict"])
            lines.append(f"  pass with hit: {rate(pw, len(wh))}  without: {rate(po, len(wo))}")
        else:
            lines.append("  pass with hit: n/a  without: n/a")
        samples = hits[:3]
        if samples:
            lines.append("  samples:")
            for h in samples:
                extra = f"  {h['detail']}" if h["detail"] else ""
                lines.append(f"    {h['cite']}{extra}")
        if name == "invalid" and hits:
            by = defaultdict(int)
            for h in hits:
                by[h["detail"]] += 1
            lines.append("  by tool and missing key:")
            for k in sorted(by):
                lines.append(f"    {k}: {by[k]}")
    return "\n".join(lines)


def load_all(session_paths, result_paths):
    rows = load_results(result_paths) if result_paths else []
    out = []
    for p in session_paths:
        s = load_session(p)
        if rows:
            match_verdict(s, rows)
        out.append(s)
    return out


def mine(session_paths, result_paths=None, by=None):
    sessions = load_all(session_paths, result_paths or [])
    chunks = [report_group(sessions)]
    if by:
        groups = defaultdict(list)
        for s in sessions:
            groups[group_key(s, by)].append(s)
        for key in sorted(groups):
            label = ", ".join(f"{k}={v}" for k, v in zip(by, key))
            chunks.append("")
            chunks.append(report_group(groups[key], title=f"## {label}"))
    return "\n".join(chunks) + "\n", sessions


def main(argv=None):
    argv = sys.argv[1:] if argv is None else argv
    if not argv:
        sys.exit(__doc__)
    by, results, paths = parse_args(argv)
    sessions, found_results, atif = expand(paths)
    results = results + found_results
    if atif:
        print(f"skip {len(atif)} ATIF file(s): #111 is not on main; mine.py reads session files", file=sys.stderr)
    if not sessions:
        sys.exit("no session files")
    text, _ = mine(sessions, results, by)
    sys.stdout.write(text)


if __name__ == "__main__":
    main()
