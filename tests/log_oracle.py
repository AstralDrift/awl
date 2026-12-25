#!/usr/bin/env python3
"""`awl log FILE --review` against a second reading of the same file, written from docs/log.md alone.
Usage: log_oracle.py path/to/awl [SESSIONS] [SEED]

It makes sessions (old and new awl versions, resumes from another folder, rewinds, /undo, jobs, subagents, plans,
kills), damages most of them (cut at any byte, lines lost, doubled, swapped, fields missing), and wants of each page

  the records   every line, as text and as --json, is the one this file works out from the records, and no other
  the truth     a result beside a command is the one that command had, and a path the one that call wrote: the
                generator knows both, whatever the damage. Two things leave no trace and are not held against awl:
                a whole start record that is gone (the folder), and a whole line that is gone in a file whose
                tool records do not name their call (awl 0.6.0 and older)
"""
import json
import os
import random
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

DOC = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "docs", "log.md"), encoding="utf-8").read()
UNSAID = [
    "which part of a command failed, in a pipe or a list of commands: there is one exit code",
    "how a background job ended, when awl did not see its end",
    "what a command left running with none of its output open to awl (`cmd >log 2>&1 &`)",
    "what a subagent did, and its tokens: it has a session of its own",
    "whether the model followed an instruction, and whether the work is right",
]
OLDER = "of an awl that did not keep them: instructions, /undo, ! commands, the end of background jobs"
LEGEND = "!  recorded as anything but ok, exit 0, done or background    ?  not recorded"
OTHERS = "  Commands, subagents, other tools and you can change files too: which ones is not recorded."
WROTE = "Paths that write and edit wrote, and the calls that did"
NOTES = ["[Mode is now auto: you may change files and run commands.]", "[The user ran `ls` in the shell:\na\n]", "[The user ran `cat x` in the shell:\n[1]\n\nb\n]"]
ARG = {"bash": "command", "read": "path", "write": "path", "edit": "path", "fetch": "url", "agent": "prompt"}


def dumps(x):
    return json.dumps(x, separators=(",", ":"), ensure_ascii=False)


# ---- sessions ----


class Session:
    """A session file as awl would write it. truth: what each call was (its text is its own) and how it ended."""

    def __init__(self, rng, version):
        self.r, self.version = rng, version
        self.new = version == "0.6.1"
        self.records = version != "0.1.0"
        self.lines, self.truth, self.paths = [], {}, {}
        self.ms, self.n, self.job, self.open_jobs = 1_797_000_000_000 + rng.randrange(10**9), 0, 0, []
        self.folder = "/w"
        self.parent = rng.random() < 0.15
        self.meta()
        self.start("new")

    def meta(self, came=()):
        m = {"awl": self.version, "model": "m0"}
        if came:
            m["from"] = list(came)
        if self.parent:
            m["parent"] = "/s/p.jsonl"
        self.lines.append(dumps({**m, "cwd": self.folder}))

    def record(self, kind, **more):
        if not self.records:
            return
        self.ms += self.r.randrange(1, 90_000)
        import datetime
        t = datetime.datetime.fromtimestamp(self.ms // 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S") + ".%03dZ" % (self.ms % 1000)
        self.lines.append(dumps({"awl": kind, "t": t, **{k.rstrip("_"): v for k, v in more.items() if v is not None}}))

    def start(self, how):
        r = self.r
        given = [{"as": "system", "file": "", "bytes": 305, "state": "sent"}, {"as": "agents", "file": self.folder + "/AG}E\"N]TS.md", "bytes": r.randrange(9000), "state": "sent", "hash": "00"}]
        if r.random() < 0.4:
            given.append({"as": "agents", "file": self.folder + "/b/AGENTS.md", "bytes": 19400, "state": "out", "why": "over the 24 KB limit for all of them"})
        if r.random() < 0.4:
            given.append({"as": "skills", "file": self.folder + "/.agents/skills", "bytes": 300, "state": "sent", "found": 2, "listed": 1, "names": "a b"})
        self.jobs_gone = self.open_jobs
        self.open_jobs, self.job = [], 0
        self.record("start", how=how, version=self.version, ui="tui", cwd=self.folder if self.new else None, model=r.choice(["m1", "m2"]), instructions=given if self.new else None)

    def say(self, role, content, **more):
        self.lines.append(dumps({"role": role, "content": content, **more}))

    def prompt(self, by="user"):
        self.n += 1
        notes = self.r.choice([[], [], [], [NOTES[0]], [NOTES[1]], NOTES[:2], NOTES[2:], NOTES]) if by != "awl" else []
        note = "\n".join(notes) + "\n\n" if notes else ""
        self.record("prompt", by=by, note_lines=note.count("\n") if self.new else None)
        own = "[The user is right]\n\n" if self.new and self.r.random() < 0.1 else ""
        self.say("user", note + own + f"prompt {self.n}\nmore ✓")

    def call(self):
        r = self.r
        self.n += 1
        tool = r.choice(["bash"] * 5 + ["write", "edit", "write", "read", "agent", "fetch", "mcp__x__y"])
        name = r.choice(["a", "src/a", "src//a", "./src/a", "sub/../src/a", "/w/src/a", "/w/./src/b", f"f{self.n}"])
        if tool == "bash":
            args = {r.choice(["command", "command", "cmd"]): f"echo {self.n} | tail\nls"}
        elif tool in ("write", "edit"):
            args = {r.choice(["path", "path", "file_path"]): name, "content": f'"path": "no{self.n}"'}
        else:
            args = {ARG.get(tool, "q"): f"thing {self.n}"}
        return tool, args, name

    def outcome(self, tool):
        r = self.r
        z = r.choice(["ok"] * 6 + ["failed", "failed", "refused", "declined", "invalid", "skipped", "cut", "interrupted", "unknown"] + (["timeout", "background"] if tool == "bash" else []))
        more = {"status": z}
        if tool == "bash" and z in ("ok", "failed"):
            more["exit_"] = 0 if z == "ok" else r.choice([1, 2, 127, 143])
        if z == "background" or (z == "timeout" and r.random() < 0.6) or (tool == "agent" and z == "ok" and self.new and r.random() < 0.5):
            self.job += 1
            more["job"] = self.job
            self.open_jobs.append((self.job, tool == "agent"))
        if z == "refused":
            more["by"] = r.choice(["sandbox", "mode"])
        elif z == "ok" and r.random() < 0.5:
            more["by"] = "mode"
        if tool == "bash" and z == "ok" and r.random() < 0.15:  # it left something running
            self.job += 1
            more["job"] = self.job
        if tool in ("bash", "fetch") and r.random() < 0.2:
            more["net"] = True
        return more

    def turn(self, killed=False):
        r = self.r
        self.prompt(r.choice(["user", "user", "steer"]))
        for _ in range(r.randrange(1, 4)):
            if r.random() < 0.15:
                self.record("request", ms=r.randrange(900), model="m1", error=r.choice(["Status", "Cancel"]), http=r.choice([None, 500]), detail=r.choice([None, "boom"]))
            if r.random() < 0.1:
                self.record("context", action="reset", dropped=3, tokens=2000)
            if r.random() < 0.1:
                self.record(r.choice(["retry", "text_call", "mode"]), mode="auto")
            calls = [self.call() for _ in range(r.randrange(0, 4))]
            same = r.random() < 0.5
            ids = [f"call_{i}" if same else f"c{self.n}_{i}" for i in range(len(calls))]
            self.record("request", ms=r.randrange(90_000), model=r.choice(["m1", "m1", "m3"]), in_=r.choice([None, r.randrange(200_000)]), out=r.randrange(2000), cached=r.randrange(900), estimated=r.choice([None, None, None, True]))
            self.say("assistant", "", reasoning_content="think", **({"tool_calls": [{"id": i, "type": "function", "function": {"name": c[0], "arguments": json.dumps(c[1])}} for i, c in zip(ids, calls)]} if calls else {}))
            for k, (i, (tool, args, name)) in enumerate(zip(ids, calls)):
                what = list(args.values())[0] if tool in ARG else json.dumps(args)
                where = name if name.startswith("/") else self.folder + "/" + name
                key = (tool, what) if tool not in ("write", "edit") else (tool, what, args["content"])
                if killed and r.random() < 0.4:
                    if self.records and r.random() < 0.3:
                        o = self.outcome(tool)
                        self.record("tool", ms=5, tool=tool, id=i if self.new else None, **o)
                        self.truth[key] = (o["status"], o.get("exit_"), o.get("job"))
                        if tool in ("write", "edit"):
                            self.paths.setdefault(what, set()).add(where)
                    return
                if r.random() < 0.2:
                    self.record("approval", ms=r.randrange(9000), for_="command", answer="yes", by="user")
                o = self.outcome(tool)
                self.truth[key] = (o["status"], o.get("exit_"), o.get("job"))
                if tool in ("write", "edit"):
                    self.paths.setdefault(what, set()).add(where)
                self.record("tool", ms=r.randrange(9000), tool=tool, id=i if self.new else None, **o)
                self.say("tool", "x\n[exit 9]", tool_call_id=i)
                if tool == "bash" and r.random() < 0.08:
                    self.record("tool", ms=3, tool="bash", status="ok", exit_=0, then=1)
                if self.open_jobs and self.version != "0.3.0" and r.random() < 0.4:
                    j, agent = self.open_jobs.pop(r.randrange(len(self.open_jobs)))
                    self.record("job", job=j, agent=True if agent else None, **r.choice([{"end": "exited", "exit_": 0}, {"end": "exited", "exit_": 3}, {"end": "stopped"}]))
                    if r.random() < 0.3:
                        self.prompt("awl")
        self.record("end", outcome=r.choice(["done", "done", "done", "cancelled", "failed"]), ms=r.randrange(90_000), error=r.choice([None, None, "Broken"]))

    def build(self):
        r = self.r
        for _ in range(r.randrange(1, 5)):
            x = r.random()
            self.turn(killed=x < 0.2)
            y = r.random()
            if x < 0.2 or y < 0.2:
                self.folder = r.choice(["/w", "/w2"])
                self.start("resume")
            elif y < 0.3 and self.records:
                self.record("undo", files=2)
            elif y < 0.35 and self.records:
                self.record("network", network=r.choice(["on", "off"]), by="user")
            elif y < 0.4 and self.records:
                self.record("shell", ms=12, ok=r.random() < 0.5)
            elif y < 0.5 and self.records:
                rest = self.lines[1: r.randrange(2, len(self.lines))]
                self.lines = []
                self.meta(["20261212-100000-1.jsonl"] * r.randrange(1, 3))
                self.lines += rest
                self.start("rewind")
                if r.random() < 0.5:
                    self.record("undo", files=1)
        return self


DAMAGE = ["none", "cut", "cut", "lost", "lost", "doubled", "swapped", "field", "torn"]


def damaged(rng, lines, how):
    """The file's bytes, and whether a whole line went without a trace (a start record: "start")."""
    lines = list(lines)
    gone = set()
    if how == "lost":
        for _ in range(rng.randrange(1, 5)):
            if len(lines) > 1:
                x = lines.pop(rng.randrange(len(lines)))
                gone.add("start" if x.startswith('{"awl":"start"') or '"cwd"' in x else "line")
    elif how == "doubled":
        i = rng.randrange(len(lines))
        lines.insert(i, lines[i])
        gone.add("order")
    elif how == "swapped" and len(lines) > 2:
        i = rng.randrange(1, len(lines) - 1)
        lines[i], lines[i + 1] = lines[i + 1], lines[i]
        gone.add("order")
    elif how == "field":
        for _ in range(3):
            i = rng.randrange(len(lines))
            o = json.loads(lines[i])
            keys = [k for k in o if k not in ("awl", "role", "t")]
            if keys:
                o.pop(rng.choice(keys))
                lines[i] = dumps(o)
                gone.add("field")
    elif how == "torn":
        i = rng.randrange(1, len(lines))
        lines[i] = lines[i][: rng.randrange(1, len(lines[i]))]
    data = ("\n".join(lines) + "\n").encode()
    return (data[: rng.randrange(len(data))] if how == "cut" else data), gone


# ---- the second reading: docs/log.md, "What the page says, and the record it comes from" ----


def read(data):
    """The file as rows, in the order recorded, and what the head and the lists need."""
    rows, unreadable, first, last = [], 0, None, None
    got = {"meta": {}, "starts": [], "requests": [], "answers": [], "models": []}
    state = {"calls": [], "rec": None, "folder": ""}

    def named(m):
        if m is not None and m not in got["models"]:
            got["models"].append(m)

    def call(c, rec):
        rows.append(("call", rec, c, state["folder"]))

    def settle(all_calls):
        """The tool record that waits for its result, then (all_calls) the calls that have none."""
        rec = state["rec"] if state["rec"] and state["rec"]["awl"] == "tool" else None
        while rec or (all_calls and state["calls"]):
            if rec is None:
                call(state["calls"].pop(0), None)
                continue
            ids = [c["id"] for c in state["calls"]]
            fits = state["calls"] and rec.get("tool", state["calls"][0]["name"]) == state["calls"][0]["name"]
            if "id" in rec and rec["id"] in ids:
                while state["calls"][0]["id"] != rec["id"]:
                    call(state["calls"].pop(0), None)
                call(state["calls"].pop(0), rec)
            elif "id" in rec or not fits:
                rows.append(("record", rec, None, None))
            else:
                call(state["calls"].pop(0), None)
                rows.append(("record", rec, None, None))
            rec = state["rec"] = None
            if not all_calls:
                return

    def alone():
        """A prompt or request record that no message follows."""
        p, state["rec"] = state["rec"], None
        if p and p["awl"] == "prompt":
            rows.append(("prompt", p, None, None))
        elif p and p["awl"] == "request":
            request(p)

    def request(p):
        got["requests"].append(p)
        named(p.get("model"))
        if "error" in p:
            rows.append(("request", p, None, None))

    for raw in data.split(b"\n"):
        if not raw:
            continue
        try:
            o = json.loads(raw.decode("utf-8"))
            assert isinstance(o, dict)
        except (ValueError, AssertionError):
            unreadable += 1
            state["folder"] = ""
            continue
        if next(iter(o), None) == "awl":
            if "t" not in o:
                got["meta"] = o
                continue
            kind = o["awl"]
            first, last = first or o, o
            if kind == "tool" and "then" in o:
                rows.append(("step", o, None, None))
                continue
            waits = state["rec"] and state["rec"]["awl"] == "tool"
            if kind in ("start", "prompt", "request", "end"):
                settle(True)
            elif kind == "tool" and waits:
                settle(False)
            if kind != "approval" and not (state["rec"] and state["rec"]["awl"] == "tool"):
                alone()
            elif kind != "approval":
                state["rec"] = None
            if kind == "start":
                named(o.get("model"))
                state["folder"] = o.get("cwd") or (got["meta"].get("cwd", "") if o.get("how") == "new" and "from" not in got["meta"] else "")
                got["starts"].append(o)
                rows.append((kind, o, None, None))
            elif kind in ("prompt", "tool") or (kind == "request" and "error" not in o):
                state["rec"] = o
            elif kind == "request":
                request(o)
            elif kind == "approval":
                got["answers"].append(o)
            elif kind in ("job", "undo", "shell", "end", "network"):
                rows.append((kind, o, None, None))
            continue
        role = o.get("role")
        if role == "tool":
            i = o.get("tool_call_id") or ""
            theirs = next((c for c in state["calls"] if c["id"] == i or not i), None)
            waits = state["rec"] if state["rec"] and state["rec"]["awl"] == "tool" else {}
            if waits and (waits["id"] != i if "id" in waits else theirs and waits.get("tool", theirs["name"]) != theirs["name"]):
                settle(False)
            rec = state["rec"] if state["rec"] and state["rec"]["awl"] == "tool" else None
            if rec is None:
                alone()
            state["rec"] = None
            at = next((k for k, c in enumerate(state["calls"]) if c["id"] == i), None)
            if at is None and state["calls"] and (not i or not state["calls"][0]["id"]):
                at = 0
            if at is None:
                call(None, rec)
            else:
                for _ in range(at):
                    call(state["calls"].pop(0), None)
                call(state["calls"].pop(0), rec)
        elif role in ("user", "assistant"):
            settle(True)
            want = "prompt" if role == "user" else "request"
            rec = state["rec"] if state["rec"] and state["rec"]["awl"] == want else None
            if rec is None:
                alone()
            state["rec"] = None
            if role == "user":
                rows.append(("prompt", rec, o.get("content") or "", None))
            else:
                if rec:
                    request(rec)
                state["calls"] = [{"id": c.get("id", ""), "name": c["function"].get("name", ""), "args": c["function"].get("arguments", "")} for c in o.get("tool_calls") or []]
        elif role is None:
            unreadable += 1
            state["folder"] = ""
    settle(True)
    alone()
    return rows, got, unreadable, first, last


def duration(ms):
    s = ms // 1000
    if ms < 1000:
        return f"{ms}ms"
    if s < 60:
        return f"{s}.{ms % 1000 // 100}s"
    if s < 3600:
        return f"{s // 60}m{s % 60:02}s"
    return f"{s // 3600}h{s // 60 % 60:02}m" if s < 86400 else f"{s // 86400}d{s // 3600 % 24:02}h"


def argument(c):
    """What a call was given, or None when its arguments do not say it."""
    if c["name"] not in ARG or not c["args"]:
        return None
    a = json.loads(c["args"])
    a = {{"cmd": "command", "file_path": "path"}.get(k, k): v for k, v in a.items()}
    return a.get(ARG[c["name"]])


def result(rec):
    if not rec or "status" not in rec:
        return "not recorded", "?"
    z = rec["status"]
    x = rec.get("exit") if z in ("ok", "failed") else None
    t = f"exit {x}" if x is not None else {"timeout": "timed out", "unknown": "unknown tool"}.get(z, z)
    if rec.get("net"):
        t += ", network"
    if "job" in rec:
        t += f", job {rec['job']}"
    if z == "refused" and rec.get("by"):
        t += " by " + rec["by"]
    return t, " " if z in ("ok", "background") and not rec.get("exit") else "!"


def absolute(folder, path):
    if not path.startswith("/"):
        if not folder:
            return path + " (as given: its folder is not recorded)"
        path = folder + "/" + path
    return "/" + "/".join(x for x in path.split("/") if x not in ("", "."))


def typed(rec, text):
    """What the user typed of a message: without the lines awl put before it."""
    if "note_lines" in (rec or {}):
        lines = text.split("\n")
        return "\n".join(lines[rec["note_lines"]:]) if len(lines) > rec["note_lines"] else text
    return text.partition("]\n\n")[2] if text.startswith(("[Mode is now ", "[The user ")) and text.count("]\n\n") == 1 else text


def pages(data, name):
    """The page as text (400 columns, UTC) and as the objects of --json."""
    rows, got, unreadable, first, last = read(data)
    text, objects, files, n, day = [], [], {}, 0, None
    prompts = calls_ms = 0

    def row(rec, kind, name_, res, mark=" ", ms=None, what="", number=None, **facts):
        nonlocal day
        t = (rec or {}).get("t")
        if t:
            if day and day != t[:10]:
                text.extend([f"── {t[:10]} ──", ""])
            day = t[:10]
        what = re.sub(r"[\n\t]", " ", what.strip(" \r\n\t"))
        text.append(f"{t[11:19] if t else '--:--:--'}  {mark}{number or '':>5}{duration(ms) if ms is not None else '':>7}  {name_:<7} {res:<18} {what}".rstrip())
        objects.append({"type": kind, "t": t, **{k: v for k, v in (("n", number), ("ms", ms), *facts.items()) if v is not None}})

    keys = lambda rec, *ks: {k: (rec or {}).get(k) for k in ks}
    for kind, rec, x, folder in rows:
        r = rec or {}
        if kind == "start":
            row(r, kind, "start", r.get("how", ""), what="awl " + r.get("version", "") + (" in " + r["cwd"] if r.get("cwd") else ""), **keys(r, "how", "version", "cwd"))
        elif kind == "prompt":
            if r.get("by") == "awl":
                continue
            prompts += 1
            t = "(its text is not in the file)" if x is None else typed(rec, x)
            by = "parent" if r.get("by") == "user" and "parent" in got["meta"] else r.get("by")
            row(rec, kind, "prompt", by or "not recorded", " " if by else "?", what=t, by=by)
            objects[-1]["what"] = t
        elif kind == "request":
            row(r, kind, "request", "error", "!", r.get("ms"), f"{r['error']} {r.get('http', '')} {r.get('detail', '')}", **keys(r, "error", "http", "detail"))
        elif kind == "job":
            x = r.get("exit")
            row(r, kind, ("agent " if r.get("agent") else "job ") + str(r.get("job", "?")), f"exit {x}" if x is not None else r.get("end", "not recorded"),
                " " if x == 0 else "!" if "end" in r else "?", **keys(r, "job", "agent", "end", "exit"))
        elif kind == "undo":
            row(r, kind, "undo", f"files {r.get('files', '?')}", what="files put back by /undo or /rewind", files=r.get("files"))
        elif kind == "network":
            row(r, kind, "network", r.get("network", ""), what=f"for every command, by {r.get('by', '')}", **keys(r, "network", "by"))
        elif kind == "shell":
            row(r, kind, "!", "ok" if r.get("ok") else "failed", " " if r.get("ok") else "!", r.get("ms"), "a command of yours: its text is not recorded", ok=bool(r.get("ok")))
        elif kind == "end":
            row(r, kind, "end", r.get("outcome", ""), " " if r.get("outcome") == "done" else "!", r.get("ms"), r.get("error", ""), **keys(r, "outcome", "error"))
        else:
            res, mark = result(rec)
            tool = r.get("tool") or (x["name"] if x else "?")
            c = dict(x, name=tool) if x else None
            if kind == "step":
                tool, what = "bash", f"AWL_PLAN step {r['then']}"
            elif kind == "record":
                what = "(which call: not recorded)"
                tool = r.get("tool", "")
            else:
                what = c and argument(c)
                known, what = what is not None, what if what is not None else c and c["args"] or "(the call is not in the file)"
            if kind != "record":
                n += 1
            if kind != "record" and "ms" in r:
                calls_ms += r["ms"]
            facts = keys(r, "status", "exit", "job", "net")
            row(rec, "record" if kind == "record" else "call", tool, res, mark, r.get("ms"), what, n if kind != "record" else None,
                tool=tool, by=r.get("by") if r.get("status") == "refused" else None, **facts)
            if kind == "record":
                calls_ms += r.get("ms", 0)
            objects[-1]["what"] = what
            if c and known and tool in ("write", "edit") and r.get("status", "ok") == "ok":
                files.setdefault(absolute(folder, what), []).append((n, "status" in r))

    # the head
    q, models = got["requests"], got["models"] or ([got["meta"]["model"]] if "model" in got["meta"] else [])
    total = lambda k, l=None: sum(x.get(k, 0) for x in (q if l is None else l))
    line = lambda k, v: f"{k:<16}{v}".rstrip()
    when = lambda x: "none" if x is None else f"{x['t'][:10]} {x['t'][11:19]} UTC, {x['awl']}" + (f": {x['outcome']}" if "outcome" in x else "")
    head = [f"review of {name}: what its file records", ""]
    if got["meta"].get("cwd"):
        head.append(line("Folder", got["meta"]["cwd"]))
    head += [line("" if i else "Model", m) for i, m in enumerate(models)]
    head += [line("First record", when(first)), line("Last record", when(last)), line("Prompts", prompts)]
    head.append(line("Model requests", f"{len(q)}, {duration(total('ms'))}" if q else "none recorded"))
    head.append(line("Tool calls", f"{n}, {duration(calls_ms)}"))
    if got["answers"]:
        head.append(line("Your answers", f"{len(got['answers'])}, after {duration(total('ms', got['answers']))}"))
    counted = [x for x in q if "in" in x]
    guess = any(x.get("estimated") for x in q)
    head.append(line("Tokens", ("~%s~ in (~%s~ cached), ~%s~ out" % (total("in"), total("cached"), total("out")) + (", some of it estimated by awl" if guess else "")) if counted else "none recorded"))
    session = {"type": "session", "cwd": got["meta"].get("cwd", ""), "models": models, "prompts": prompts, "requests": len(q), "requests_ms": total("ms"), "calls": n, "calls_ms": calls_ms,
               "answers": len(got["answers"]), "answers_ms": total("ms", got["answers"]), "tokens_in": total("in"), "tokens_cached": total("cached"), "tokens_out": total("out")}
    if first:
        session.update(first_record=first["t"], last_record=last["t"], last_record_is=last["awl"])
    if guess:
        session["tokens_estimated"] = True

    page = head + [""]
    if text:
        page += ["time      ! call   took  tool    result             what", *text, LEGEND]
    else:
        page += ["no call recorded"]
    page += ["", WROTE, *(f"  {p} " + "".join(f" #{k}{'' if ok else '?'}" for k, ok in w) for p, w in files.items())]
    page += ([] if files else ["  none recorded"]) + [OTHERS, "", "Instructions given to the model"]
    objects = [session, *objects, *({"type": "file", "path": p, "calls": [k for k, ok in w if ok], "not_recorded": [k for k, ok in w if not ok]} for p, w in files.items())]
    before = None
    for s in got["starts"]:
        lead, given = f"  {s['t'][11:19]}  start {s.get('how', '')}", s.get("instructions")
        if given is not None and given == before:
            page.append(lead + ": the same as at the start before")
        elif given is None:
            page.append(lead + ": not recorded")
        else:
            page.append(lead)
        for g in given or []:
            if given != before:
                end = f": {g['found']} found, {g['listed']} listed" if "found" in g else ""
                page.append(f"    {'left out' if g['state'] == 'out' else g['state']:<8}{g['bytes']:>7} B  {g['file'] or '(built in)'}  {g['as']}{end}" + (f": {g['why']}" if "why" in g else ""))
            objects.append({"type": "instruction", "t": s["t"], **{k: v for k, v in g.items() if k not in ("hash", "names") and v != ""}})
        if given is None:
            objects.append({"type": "instruction", "t": s["t"], "state": None, "why": "not recorded"})
        before = given
    if not got["starts"]:
        page.append("  not recorded")
    unsaid = UNSAID + ([OLDER] if not got["starts"] or any("instructions" not in s for s in got["starts"]) else [])
    page += ["", "Not in the record", *("  " + t for t in unsaid)]
    objects += [{"type": "not_in_the_record", "what": t} for t in unsaid]
    if unreadable:
        page.append(f"  lines of the file that cannot be read: {unreadable}")
        objects.append({"type": "unreadable", "lines": unreadable})
    return page, objects


def tokens_ok(line, want):
    """A line of the page is `want`; the token counts, rounded on the page, are within their rounding."""
    parts = want.split("~")
    if len(parts) == 1:
        return line == want
    m = re.fullmatch("([0-9.]+[kM]?)".join(re.escape(x) for x in parts[::2]), line)
    if not m:
        return False
    for shown, exact in zip(m.groups(), map(int, parts[1::2])):
        unit = {"k": 1000, "M": 10**6}.get(shown[-1], 1)
        last = unit / 10 ** len(shown.rstrip("kM").partition(".")[2])  # one of the last digit shown
        if abs(float(shown.rstrip("kM")) * unit - exact) >= (last if unit > 1 else 1):
            return False
    return True


def awl_says(awl, path, *more):
    p = subprocess.run([awl, "log", path, "--review", *more], capture_output=True, env={"COLUMNS": "400", "TZ": "UTC", "HOME": "/nonexistent"}, timeout=20)
    assert p.returncode == 0 and not p.stderr, (p.returncode, p.stderr[-300:])
    return p.stdout.decode("utf-8")


def against_truth(objects, s, gone):
    """What the page says of a call, against what the generator did. Returns a complaint, or None."""
    if not s.new and gone & {"line", "start", "order", "field"}:
        return None
    if "field" in gone:
        return None
    for o in objects:
        if o["type"] == "call" and o.get("status") and o["tool"] not in ("write", "edit") and not o["what"].startswith(("AWL_PLAN", "(the call")):
            was = s.truth.get((o["tool"], o["what"]))
            if was != (o["status"], o.get("exit"), o.get("job")):
                return f"{o} was {was}"
    if gone & {"start", "order"}:
        return None
    real = {p for ps in s.paths.values() for p in ps}
    clean = lambda p: re.sub(r"/(\./|/)*", "/", p)
    for o in objects:
        if o["type"] == "file" and o["calls"] and not o["path"].endswith("not recorded)") and o["path"] not in map(clean, real):
            return f"{o}: no call wrote there"
    return None


def one(awl, folder, k, seed):
    rng = random.Random(f"{seed}/{k}")
    s = Session(rng, rng.choice(["0.6.1", "0.6.1", "0.6.1", "0.5.1", "0.3.0", "0.1.0"])).build()
    how = rng.choice(DAMAGE)
    data, gone = damaged(rng, s.lines, how)
    return check(awl, os.path.join(folder, f"s{k}.jsonl"), data, s, gone, f"session {k} ({s.version}, {how})")


def check(awl, path, data, s, gone, label):
    open(path, "wb").write(data)
    try:
        page, objects = pages(data, os.path.basename(path)[:-6])
        got, js = awl_says(awl, path), [json.loads(x) for x in awl_says(awl, path, "--json").splitlines()]
    except (AssertionError, subprocess.TimeoutExpired, ValueError) as e:
        return 0, f"{label}: {path}: {e!r}"
    lines = got.rstrip("\n").split("\n")
    for i in range(max(len(lines), len(page))):
        a, b = lines[i] if i < len(lines) else None, page[i] if i < len(page) else None
        if a is None or b is None or not tokens_ok(a, b):
            return 0, f"{label}: {path}: line {i + 1}\n  awl:     {a}\n  records: {b}"
    for i in range(max(len(js), len(objects))):
        a, b = js[i] if i < len(js) else None, objects[i] if i < len(objects) else None
        if a != b:
            return 0, f"{label}: {path}: --json, object {i + 1}\n  awl:     {a}\n  records: {b}"
    lie = against_truth(js, s, gone)
    if lie:
        return 0, f"{label}: {path}: not true: {lie}"
    os.unlink(path)
    return len(lines), None


def main():
    awl = os.path.abspath(sys.argv[1])
    count = int(sys.argv[2]) if len(sys.argv) > 2 else 400
    seed = sys.argv[3] if len(sys.argv) > 3 else "1"
    undocumented = [t for t in [*UNSAID, OLDER, LEGEND, OTHERS.strip(), WROTE] if t not in DOC]
    if undocumented and not os.environ.get("NODOC"):
        sys.exit(f"docs/log.md does not have these sentences of the page: {undocumented}")
    folder = tempfile.mkdtemp()
    small = Session(random.Random(f"{seed}/small"), "0.6.1")
    small.turn()
    small.start("resume")
    small.turn(killed=True)
    whole = ("\n".join(small.lines) + "\n").encode()
    step = max(1, len(whole) // max(1, count)) if count < 5000 else 1
    with ThreadPoolExecutor(os.cpu_count()) as pool:
        jobs = [pool.submit(one, awl, folder, k, seed) for k in range(count)]
        jobs += [pool.submit(check, awl, os.path.join(folder, f"cut{n}.jsonl"), whole[:n], small, set(), f"cut at byte {n}") for n in range(0, len(whole) + 1, step)]
        done = [j.result() for j in jobs]
    wrong = [w for _, w in done if w]
    print("\n".join(wrong[:5]))
    if wrong:
        sys.exit(f"{len(wrong)} of {len(done)} pages are not what their files record")
    print(f"{sum(n for n, _ in done)} lines of {len(done)} pages stand on the records of their files ({count} sessions made, {len(done) - count} cuts of one, seed {seed})")


if __name__ == "__main__":
    main()
