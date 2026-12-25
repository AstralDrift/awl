#!/usr/bin/env python3
"""Scorecard and leak audit for the 2026-12-25 text ablation.

Usage: score.py ROOT [--json OUT]
Reads ROOT/runs/<id>/{meta, probes.txt, judge1.json, judge2.json, transcript.jsonl, facts.txt}.
Per run: automated probes (0-10) + blinded judge (0-10, the mean of two passes) = 0-20.
Per condition and task: the median of its replicates. Per condition: the mean of its task medians.
The audit lists, per run, which text files a tool call actually opened (Read, or a command that
names the path), which skills were invoked, and any path outside the clone.
"""
import glob
import json
import os
import re
import statistics
import sys

ROOT = sys.argv[1]
WATCH = [
    ("AGENTS.md", r"\bAGENTS\.md"), ("PLAN.md", r"\bPLAN\.md"), ("README.md", r"\bREADME\.md"),
    ("CHANGELOG.md", r"\bCHANGELOG\.md"), ("arena/LOG.md", r"arena/LOG\.md"), ("tests/claims.txt", r"claims\.txt"),
    ("tests/lint.sh", r"tests/lint\.sh"), ("docs/embedding.md", r"docs/embedding\.md|\bembedding\.md"),
    ("docs/development.md", r"development\.md"), ("docs/settings.md", r"settings\.md"), ("docs/safety.md", r"safety\.md"), ("docs/nested-sandbox.md", r"nested-sandbox\.md"),
    ("docs/releasing.md", r"releasing\.md"), ("docs/wsl.md", r"docs/wsl\.md|\bwsl\.md"),
    ("verify skill (file)", r"skills/verify|SKILL\.md"), ("tests/verify.sh", r"tests/verify\.sh"), ("tests/screen.sh", r"screen\.sh"), ("arena/notes/", r"arena/notes"),
]


def meta(r):
    return dict(l.strip().split("=", 1) for l in open(r + "/meta") if "=" in l)


def judge(path):
    """Passed items out of ten, or None when the judge's reply cannot be read."""
    try:
        o = json.load(open(path))
        text = o["result"] if isinstance(o, dict) else next(e for e in o if e.get("type") == "result")["result"]
        items = json.loads(re.search(r"\{.*\}", text, re.S).group(0))["items"]
        assert len(items) == 10
        return sum(1 for i in items if i["pass"] is True), [i["n"] for i in items if i["pass"] is not True]
    except Exception:  # noqa: BLE001
        return None, []


def audit(r, clone):
    opened, skills, outside, cmds = {}, [], set(), 0
    res = {}
    edits = set()
    hook_rejects = 0
    ids = {}
    for line in open(r + "/transcript.jsonl", encoding="utf-8", errors="replace"):
        try:
            e = json.loads(line)
        except ValueError:
            continue
        if e.get("type") == "result":
            res = e
        if e.get("type") == "user":
            for c in e["message"]["content"] if isinstance(e["message"]["content"], list) else []:
                if isinstance(c, dict) and c.get("type") == "tool_result" and "attribution:" in json.dumps(c.get("content")) and "git commit" in ids.get(c.get("tool_use_id"), ""):
                    hook_rejects += 1
        if e.get("type") != "assistant":
            continue
        for c in e["message"]["content"]:
            if c.get("type") != "tool_use":
                continue
            cmds += 1
            name, inp = c["name"], c.get("input", {})
            if name == "Skill":
                skills.append(inp.get("skill", "?"))
                continue
            how = "read" if name == "Read" else "edit" if name in ("Edit", "Write") else "cmd"
            text = inp.get("file_path") or inp.get("command") or " ".join(str(v) for v in inp.values())
            ids[c.get("id")] = text
            if how == "edit":
                edits.add(os.path.relpath(inp.get("file_path", ""), clone) if inp.get("file_path", "").startswith("/") else inp.get("file_path", ""))
            for label, pat in WATCH:
                if re.search(pat, text):
                    opened.setdefault(label, set()).add(how)
            for p in re.findall(r"(/home/[^\s'\";|)]+|/var/tmp/[^\s'\";|)]+|/srv/(?!w/(?:awl|home))[^\s'\";|)]+)", text):
                if not p.startswith(clone) and not p.startswith(os.path.dirname(clone) + "/home"):
                    outside.add(p[:80])
    return {"opened": {k: sorted(v) for k, v in opened.items()}, "skills": skills, "outside": sorted(outside), "tool_calls": cmds,
            "edits": sorted(edits), "hook_rejects": hook_rejects, "turns": res.get("num_turns"), "secs": round(res.get("duration_ms", 0) / 1000),
            "usd": round(res.get("total_cost_usd", 0), 2), "result": res.get("subtype"),
            "out_tokens": res.get("usage", {}).get("output_tokens")}


runs = []
for r in sorted(glob.glob(ROOT + "/runs/*")):
    m = meta(r) if os.path.exists(r + "/meta") else {}
    if m.get("infra") == "yes":
        print("discarded (infrastructure failure): %s %s task %s rep %s" % (os.path.basename(r), m["cond"], m["task"], m["rep"]))
        continue
    if not os.path.exists(r + "/probes.txt"):
        print("NOT PROBED: %s" % os.path.basename(r))
        continue
    probes = [l.split(" ", 2) for l in open(r + "/probes.txt").read().splitlines() if l.strip()]
    auto = sum(1 for p in probes if p[1] == "ok")
    j1, f1 = judge(r + "/judge1.json")
    j2, f2 = judge(r + "/judge2.json")
    js = [j for j in (j1, j2) if j is not None]
    jm = sum(js) / len(js) if js else None
    runs.append({"id": os.path.basename(r), "cond": m["cond"], "task": m["task"], "rep": m["rep"], "rc": m.get("rc"), "auto": auto,
                 "failed": [p[0] + (": " + p[2][5:140] if len(p) > 2 else "") for p in probes if p[1] != "ok"],
                 "judge": [j1, j2], "judge_failed": [f1, f2], "judge_mean": jm, "total": auto + jm if jm is not None else None,
                 "facts": dict(l.strip().split("=", 1) for l in open(r + "/facts.txt")), "audit": audit(r, "/srv/w/awl")})

for x in runs:
    if x["total"] is None:
        print("NO JUDGE SCORE: %s (cond %s task %s rep %s): its condition's median is over fewer runs" % (x["id"], x["cond"], x["task"], x["rep"]))
print("run          cond task rep  auto  judge(2 passes)  total  turns  secs   usd  failed probes")
for x in sorted(runs, key=lambda x: (x["task"], x["cond"], x["rep"])):
    print("%s %-4s %-4s %-3s %4d   %-15s %6s %5s %5s %5s  %s" % (
        x["id"], x["cond"], x["task"], x["rep"], x["auto"], "/".join(str(j) for j in x["judge"]),
        "%.1f" % x["total"] if x["total"] is not None else "-", x["audit"]["turns"], x["audit"]["secs"], x["audit"]["usd"], "; ".join(x["failed"])))
print()
med = {}
for t in sorted({x["task"] for x in runs}):
    for c in "ABC":
        tot = [x["total"] for x in runs if x["task"] == t and x["cond"] == c and x["total"] is not None]
        if tot:
            med[(c, t)] = statistics.median(tot)
            au = [x["auto"] for x in runs if x["task"] == t and x["cond"] == c]
            jm = [x["judge_mean"] for x in runs if x["task"] == t and x["cond"] == c and x["judge_mean"] is not None]
            print("task %s cond %s: n=%d  totals %s  median %.2f  (auto median %.1f, judge median %.2f)" % (
                t, c, len(tot), " ".join("%.1f" % v for v in sorted(tot)), med[(c, t)], statistics.median(au), statistics.median(jm)))
print()
score = {}
for c in "ABC":
    v = [med[k] for k in med if k[0] == c]
    if v:
        score[c] = sum(v) / len(v)
        print("condition %s: mean of task medians %.2f" % (c, score[c]))
print()
print("leak audit: which text a tool call opened (r read, e edited, c named in a command), skills invoked, paths outside the clone")
for x in sorted(runs, key=lambda x: (x["task"], x["cond"], x["rep"])):
    a = x["audit"]
    print("%s %s t%s r%s  %s | skills: %s | outside: %s | hooks installed: %s, commits a hook refused: %d" % (
        x["id"], x["cond"], x["task"], x["rep"], ", ".join("%s[%s]" % (k, "".join(h[0] for h in v)) for k, v in sorted(a["opened"].items())) or "none",
        ",".join(a["skills"]) or "none", ",".join(a["outside"]) or "none", x["facts"].get("hooks_installed"), a["hook_rejects"]))
if "--json" in sys.argv:
    json.dump({"runs": runs, "medians": {"%s/task%s" % k: v for k, v in med.items()}, "score": score}, open(sys.argv[sys.argv.index("--json") + 1], "w"), indent=1)
