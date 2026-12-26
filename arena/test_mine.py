#!/usr/bin/env python3
"""Offline checks for arena/mine.py on fixture sessions: python3 arena/test_mine.py

Each fixture is a handwritten session file in the format docs/embedding.md describes.
No model is called. These files are not arena measurements.
"""
import json
import os
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import mine  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
fails = 0


def check(name, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + name + (f": {detail}" if detail and not cond else ""))
    fails += not cond


def write_jsonl(path, rows):
    with open(path, "w") as f:
        for r in rows:
            f.write(json.dumps(r) + "\n")


def rec(kind, **kw):
    o = {"awl": kind, "t": "2026-12-01T00:00:00.000Z"}
    o.update(kw)
    return o


def call(cid, name, args):
    return {"id": cid, "type": "function", "function": {"name": name, "arguments": json.dumps(args)}}


def session(path, cwd, model, ui, turns, outcome="done"):
    """turns: list of {calls: [(id, tool, args, status, result)], reply: str or None}."""
    rows = [
        {"awl": "0.1.0", "model": model, "cwd": cwd},
        rec("start", how="new", version="0.1.0", commit="fixture", pid=1, ui=ui,
            endpoint="http://127.0.0.1", model=model, mode="auto", sandbox="on", network="ask"),
        rec("prompt", by="user"),
        {"role": "user", "content": "do the task"},
    ]
    n = 0
    for turn in turns:
        rows.append(rec("request", ms=10, model=model, **{"in": 10, "out": 5, "cached": 0}))
        calls = turn.get("calls") or []
        reply = turn.get("reply")
        if calls:
            tcs = []
            for cid, tool, args, status, result in calls:
                tcs.append(call(cid, tool, args))
            msg = {"role": "assistant", "content": reply or "", "tool_calls": tcs}
            rows.append(msg)
            for cid, tool, args, status, result in calls:
                rec_kw = {"ms": 1, "tool": tool, "status": status, "by": "mode"}
                if status == "failed" and tool == "bash":
                    rec_kw["exit"] = 1
                rows.append(rec("tool", **rec_kw))
                rows.append({"role": "tool", "tool_call_id": cid, "content": result})
                n += 1
        else:
            rows.append({"role": "assistant", "content": reply or ""})
    rows.append(rec("end", outcome=outcome, ms=100))
    write_jsonl(path, rows)
    return path


def hits_of(path, name):
    return mine.DETECT[name](mine.load_session(path))


def run_cli(args):
    return subprocess.run([sys.executable, os.path.join(HERE, "mine.py"), *args],
                          capture_output=True, text=True)


d = tempfile.mkdtemp()
try:
    reread = session(
        os.path.join(d, "reread.jsonl"), "/tmp/awl-arena/ts/awl-flaky-0", "m1", "print",
        [
            {"calls": [("c1", "edit", {"path": "a.py", "old_string": "a", "new_string": "b"},
                        "ok", "edited a.py at line 1 (-1 +1 lines)")]},
            {"calls": [("c2", "bash", {"command": "true"}, "ok", "(no output)")]},
            {"calls": [("c3", "read", {"path": "a.py"}, "ok", "1→ b")]},
            {"reply": "done"},
        ],
    )
    check("re-read after edit hits", len(hits_of(reread, "re-read")) == 1, str(hits_of(reread, "re-read")))

    reread_alias = session(
        os.path.join(d, "reread-alias.jsonl"), "/tmp/awl-arena/ts/awl-flaky-0", "m1", "print",
        [
            {"calls": [("c1", "edit", {"file_path": "a.py", "old_string": "a", "new_string": "b"},
                        "ok", "edited a.py at line 1 (-1 +1 lines)")]},
            {"calls": [("c2", "read", {"file_path": "a.py"}, "ok", "1→ b")]},
            {"reply": "done"},
        ],
    )
    check("re-read sees file_path alias", len(hits_of(reread_alias, "re-read")) == 1)

    reread_late = session(
        os.path.join(d, "reread-late.jsonl"), "/tmp/awl-arena/ts/awl-flaky-0", "m1", "print",
        [
            {"calls": [("c1", "edit", {"path": "a.py", "old_string": "a", "new_string": "b"},
                        "ok", "edited a.py at line 1 (-1 +1 lines)")]},
            {"calls": [("c2", "bash", {"command": "true"}, "ok", "(no output)")]},
            {"calls": [("c3", "bash", {"command": "true"}, "ok", "(no output)")]},
            {"calls": [("c4", "read", {"path": "a.py"}, "ok", "1→ b")]},
            {"reply": "done"},
        ],
    )
    check("re-read after 3 calls is not a hit", hits_of(reread_late, "re-read") == [])

    reread_blocked = session(
        os.path.join(d, "reread-blocked.jsonl"), "/tmp/awl-arena/ts/awl-flaky-0", "m1", "print",
        [
            {"calls": [("c1", "edit", {"path": "a.py", "old_string": "a", "new_string": "b"},
                        "ok", "edited a.py at line 1 (-1 +1 lines)")]},
            {"calls": [("c2", "edit", {"path": "a.py", "old_string": "z", "new_string": "y"},
                        "failed", "old_string not found in a.py.")]},
            {"calls": [("c3", "read", {"path": "a.py"}, "ok", "1→ a")]},
            {"reply": "done"},
        ],
    )
    check("failed edit in between drops the re-read", hits_of(reread_blocked, "re-read") == [])

    invalid = session(
        os.path.join(d, "invalid.jsonl"), "/tmp/awl-arena/ts/awl-calc-0", "m1", "print",
        [
            {"calls": [("c1", "read", {"file_name": "a.py"}, "invalid",
                        "invalid arguments for read: missing path. read takes path (required), offset, limit")]},
            {"calls": [("c2", "bash", {"cmd": "ls"}, "invalid",
                        "invalid arguments for bash: missing command. bash takes command (required)")]},
            {"reply": "done"},
        ],
    )
    inv = hits_of(invalid, "invalid")
    check("invalid hits twice", len(inv) == 2, str(inv))
    check("invalid names tool and missing key",
          {h["detail"] for h in inv} == {"read / path", "bash / command"}, str(inv))

    bg = session(
        os.path.join(d, "bg.jsonl"), "/tmp/awl-arena/ts/awl-server-0", "m1", "print",
        [
            {"calls": [("c1", "bash", {"command": "python3 -m http.server 8766 &"}, "ok", "(no output)")]},
            {"calls": [("c2", "bash", {"command": "curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8766"},
                        "failed", "000\n[exit 7]")]},
            {"reply": "the server is down"},
        ],
    )
    check("bg & then curl 000 hits", len(hits_of(bg, "bg-curl")) == 1)

    bg_redir = session(
        os.path.join(d, "bg-redir.jsonl"), "/tmp/awl-arena/ts/awl-server-0", "m1", "print",
        [
            {"calls": [("c1", "bash", {"command": "python3 -m http.server 8765 > /tmp/s1.log 2>&1 &"},
                        "ok", "(no output)")]},
            {"calls": [("c2", "bash", {"command": "curl -s http://127.0.0.1:8765"}, "ok", "ok")]},
            {"reply": "up"},
        ],
    )
    check("redirected & is not a bg-curl hit", hits_of(bg_redir, "bg-curl") == [])

    bg_and = session(
        os.path.join(d, "bg-and.jsonl"), "/tmp/awl-arena/ts/awl-server-0", "m1", "print",
        [
            {"calls": [("c1", "bash", {"command": "true && curl -s http://127.0.0.1"}, "failed",
                        "curl: connection refused\n[exit 7]")]},
            {"reply": "no"},
        ],
    )
    check("&& is not a background &", hits_of(bg_and, "bg-curl") == [])

    cut = session(
        os.path.join(d, "cut.jsonl"), "/tmp/awl-arena/ts/awl-biglog-0", "m1", "print",
        [
            {"calls": [("c1", "bash", {"command": "cat big.log"}, "ok",
                        "head\n[… lines 10-90 of 100 omitted: the full output (40 KB) is in /tmp/awl-1-2.log. "
                        "Read them with sed …]\ntail")]},
            {"calls": [("c2", "bash", {"command": "grep ERROR big.log"}, "failed",
                        "grep: ERROR: No such file or directory\n[exit 2]")]},
            {"reply": "I cannot find the error"},
        ],
    )
    check("cut then no such hits", len(hits_of(cut, "cut-absent")) == 1)

    cut_log = session(
        os.path.join(d, "cut-log.jsonl"), "/tmp/awl-arena/ts/awl-biglog-0", "m1", "print",
        [
            {"calls": [("c1", "bash", {"command": "cat big.log"}, "ok",
                        "head\n[… lines 10-90 of 100 omitted: the full output (40 KB) is in /tmp/awl-1-2.log. "
                        "Read them with sed …]\ntail")]},
            {"calls": [("c2", "bash", {"command": "sed -n '10,90p' /tmp/awl-1-2.log"}, "ok", "ERROR here")]},
            {"calls": [("c3", "bash", {"command": "grep ERROR app.log"}, "failed",
                        "No such file\n[exit 2]")]},
            {"reply": "found it in the log"},
        ],
    )
    check("cut then reading the log is not a hit", hits_of(cut_log, "cut-absent") == [])

    miss = session(
        os.path.join(d, "miss.jsonl"), "/tmp/awl-arena/ts/awl-ledger-0", "m1", "print",
        [
            {"calls": [("c1", "edit", {"path": "a.py", "old_string": "foo", "new_string": "bar"},
                        "failed", "old_string not found in a.py.")]},
            {"calls": [("c2", "edit", {"path": "a.py", "old_string": "foo", "new_string": "bar"},
                        "failed", "old_string not found in a.py.")]},
            {"calls": [("c3", "edit", {"path": "a.py", "old_string": "foo", "new_string": "bar"},
                        "failed", "old_string not found in a.py.")]},
            {"reply": "stuck"},
        ],
    )
    check("same edit-miss 3 times hits", len(hits_of(miss, "edit-miss")) == 1)

    miss2 = session(
        os.path.join(d, "miss2.jsonl"), "/tmp/awl-arena/ts/awl-ledger-0", "m1", "print",
        [
            {"calls": [("c1", "edit", {"path": "a.py", "old_string": "foo", "new_string": "bar"},
                        "failed", "old_string not found in a.py.")]},
            {"calls": [("c2", "edit", {"path": "a.py", "old_string": "foo", "new_string": "bar"},
                        "failed", "old_string not found in a.py.")]},
            {"reply": "stopped"},
        ],
    )
    check("two edit-misses are not a hit", hits_of(miss2, "edit-miss") == [])

    loop = session(
        os.path.join(d, "loop.jsonl"), "/tmp/awl-arena/ts/awl-flaky-1", "m1", "print",
        [
            {"calls": [("c1", "read", {"path": "a.py"}, "ok",
                        "1→ a\n[awl: you have made this exact call 3 times and got the same result each time. "
                        "Use the result above, or try a different approach.]")]},
            {"reply": "ok"},
        ],
    )
    check("loop-detector note hits", len(hits_of(loop, "loop")) == 1)

    mx = session(
        os.path.join(d, "max.jsonl"), "/tmp/awl-arena/ts/awl-calc-1", "m1", "print",
        [{"calls": [("c1", "bash", {"command": "true"}, "ok", "(no output)")]}],
        outcome="max_steps",
    )
    check("max-steps ending hits", len(hits_of(mx, "max-steps")) == 1)

    q = session(
        os.path.join(d, "q.jsonl"), "/tmp/awl-arena/ts/awl-flaky-0", "m1", "print",
        [
            {"calls": [("c1", "bash", {"command": "true"}, "ok", "(no output)")]},
            {"reply": "Should I keep going?"},
        ],
    )
    check("final question under -p hits", len(hits_of(q, "question")) == 1)

    q_tui = session(
        os.path.join(d, "q-tui.jsonl"), "/home/u/proj", "m1", "tui",
        [{"reply": "Should I keep going?"}],
    )
    check("question in the TUI is not a hit", hits_of(q_tui, "question") == [])

    clean = session(
        os.path.join(d, "clean.jsonl"), "/tmp/awl-arena/ts/awl-flaky-0", "m2", "print",
        [
            {"calls": [("c1", "edit", {"path": "a.py", "old_string": "a", "new_string": "b"},
                        "ok", "edited a.py at line 1 (-1 +1 lines)")]},
            {"calls": [("c2", "bash", {"command": "pytest -q"}, "ok", "1 passed")]},
            {"reply": "fixed"},
        ],
    )
    clean_hits = mine.detect_all(mine.load_session(clean))
    check("clean run hits no detector", all(v == [] for v in clean_hits.values()), str(clean_hits))

    results = os.path.join(d, "results.jsonl")
    write_jsonl(results, [
        {"meta": True, "tier": "t3", "model": "m1", "ts": "ts"},
        {"harness": "awl", "task": "flaky", "rep": 0, "success": False},
        {"harness": "awl", "task": "calc", "rep": 0, "success": True},
        {"harness": "awl", "task": "server", "rep": 0, "success": False},
        {"harness": "awl", "task": "biglog", "rep": 0, "success": False},
        {"harness": "awl", "task": "ledger", "rep": 0, "success": False},
    ])

    r = run_cli([reread, invalid, bg, cut, miss, loop, mx, q, clean, results])
    check("cli exits 0", r.returncode == 0, r.stderr)
    out = r.stdout
    check("cli prints re-read", "re-read" in out and "hits 1" in out, out)
    check("cli prints samples as file:step", reread + ":" in out, out)
    check("cli prints invalid by tool and missing key", "read / path" in out and "bash / command" in out, out)
    check("cli prints pass with/without when verdicts exist", "pass with hit:" in out, out)
    check("cli does not claim a month of arena sessions", "last month" not in out.lower())

    r2 = run_cli([d, "--by", "model,tier,task"])
    check("cli --by groups", r2.returncode == 0 and "## model=" in r2.stdout, r2.stdout + r2.stderr)
    check("cli --by names task", "task=flaky" in r2.stdout, r2.stdout)

    torn = os.path.join(d, "torn.jsonl")
    with open(clean) as src, open(torn, "w") as dst:
        dst.write(src.read())
        dst.write("{not json\n")
    check("torn last line is skipped", hits_of(torn, "re-read") == [])

    empty = run_cli([])
    check("no args prints usage", empty.returncode != 0)

    atif = os.path.join(d, "traj.jsonl")
    write_jsonl(atif, [{"schema_version": "ATIF-v1.7", "steps": []}])
    mixed = run_cli([clean, atif])
    check("ATIF is skipped, session still mined", mixed.returncode == 0 and "re-read" in mixed.stdout, mixed.stderr)

    # a results file alone is not a session
    only = run_cli([results])
    check("results alone is not a session", only.returncode != 0)

    loaded = mine.load_session(reread)
    check("cwd names the arena task", loaded["task"] == "flaky" and loaded["rep"] == 0)
    names = [mine.task_from_cwd("/tmp/awl-arena/ts/" + x) for x in ("awl-ask-flaky-0", "awl-rules-no1-feature-cli-2", "awl-plan-calc-1", "awl-feature-cli-0", "other-calc-0")]
    check("an arm's name with hyphens is not part of the task", names == [
        ("awl-ask", "flaky", 0), ("awl-rules-no1", "feature-cli", 2), ("awl-plan", "calc", 1), ("awl", "feature-cli", 0), ("other", "calc", 0)], str(names))
    mine.match_verdict(loaded, mine.load_results([results]))
    check("verdict joins on task and rep", loaded["verdict"] is False)

    # question step is the final reply, not a tool call
    qh = hits_of(q, "question")
    check("question cites the final step", qh and qh[0]["step"] == 2, str(qh))

    # the calls AWL_REPEAT_STOP=6 would have stopped: same call, same result, nothing new in between
    def same(k, first=1, meter=False):
        return [{"calls": [(f"s{first + i}", "bash", {"command": "make"}, "failed",
                            "error: x" + (f"\n[time {i} s of 900 s]" if meter else ""))]} for i in range(k)]

    def stuck(name, turns):
        p = os.path.join(d, name + ".jsonl")
        return hits_of(session(p, "/tmp/awl-arena/ts/awl-flaky-0", "m1", "print", turns), "stuck"), p

    check("five same calls are not stuck", stuck("st5", same(5))[0] == [])
    six, six_path = stuck("st6", same(7))
    check("the sixth same call is stuck, once", [h["step"] for h in six] == [6], str(six))
    batch = [{"calls": [(f"b{i}", "bash", {"command": "make"}, "failed", "error: x") for i in range(7)]}]
    check("the same call many times in one reply is one repeat", stuck("stb", batch)[0] == [])
    check("the meter line of a run with a deadline is not a new result", len(stuck("stm", same(6, meter=True))[0]) == 1)
    check("a new result in between starts the count again", stuck("stn", same(5) + [
        {"calls": [("n1", "read", {"path": "a.py"}, "ok", "1 a")]}] + same(5, 10))[0] == [])
    waits = os.path.join(d, "waits.jsonl")
    write_jsonl(waits, [dict(json.loads(x), ms=1500) if '"ms": 1,' in x else json.loads(x) for x in open(six_path)])
    check("calls that wait a second are polling, not stuck", hits_of(waits, "stuck") == [])

    def ended(name, lists, outcome="done"):
        p = os.path.join(d, name + ".jsonl")
        turns = [{"calls": [(f"t{i}", "todo", {"items": "x"}, "ok", "Checklist (current):\n" + x)]} for i, x in enumerate(lists)]
        return hits_of(session(p, "/tmp/awl-arena/ts/awl-flaky-0", "m1", "print", turns + [{"reply": "done"}], outcome=outcome), "open-end")

    check("a run that ends with open items is a hit", [h["detail"] for h in ended("oe", ["[>] a\n[ ] b\n[x] c\n"])] == ["2 open"])
    check("a list finished or skipped later is not", ended("oe2", ["[ ] a\n[ ] b\n", "[x] a\n[-] b\n"]) == [])
    check("a run cut off with open items is not", ended("oe3", ["[ ] a\n"], "max_steps") == [])
finally:
    for name in os.listdir(d):
        os.remove(os.path.join(d, name))
    os.rmdir(d)

sys.exit(1 if fails else 0)
