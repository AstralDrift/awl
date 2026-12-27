#!/usr/bin/env python3
"""Doubts (src/doubts.zig): what the model wrote down and did not settle is given back before the run ends, and what stays
open is in the answer. Usage: tests/doubts.py [path/to/awl] [part of a check's name]"""
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
AWL = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else "zig-out/bin/awl")
ONLY = sys.argv[2] if len(sys.argv) > 2 else ""
T = tempfile.TemporaryDirectory(prefix="awl-held.")
TASK = "Write f.py: print the input without its blank lines. Keep the order."
SPACES = "A line with only spaces in it is unlikely to come up."
GIVEN_BACK = "[awl: the work is not done yet."
WORDS = "(the model's own words while it worked; nothing shows that it was settled)"


def call(name, **k):
    more = {x[1:]: k.pop(x) for x in list(k) if x.startswith("_")}
    return {"tool_calls": [{"name": name, "arguments": k}], **more}


def todo(*items, **more):
    return call("todo", items=[{"text": t, "status": s} for t, s in items], **more)


WRITE = call("write", path="f.py", content="print(1)\n", _reasoning="Blank lines are left out. " + SPACES + " Now the file.")
CHECK = call("bash", command="python3 f.py")


class Run:
    def __init__(self, *turns, args=("-p", TASK), env=None, server=(), during=None, d=None):
        self.d = d or tempfile.mkdtemp(dir=T.name)
        json.dump(turns, open(f"{self.d}/script.json", "w"))
        self.log = tempfile.mktemp(dir=self.d)
        srv = subprocess.Popen([sys.executable, f"{HERE}/fake_sse.py", f"{self.d}/script.json", "--log", self.log, *server], stdout=subprocess.PIPE, text=True)
        e = {x: v for x, v in os.environ.items() if not x.startswith("AWL_")}
        e.update(AWL_URL=f"http://127.0.0.1:{srv.stdout.readline().strip()}", XDG_CONFIG_HOME="/nonexistent", HOME=self.d, AWL_AGY="off",
                 **{"XDG_STATE_HOME": f"{self.d}/state", "AWL_SANDBOX": "off", **(env or {})})
        try:
            p = subprocess.Popen([AWL, *args], cwd=self.d, env=e, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            if during:
                during(self, p)
            self.out, self.err = p.communicate(timeout=60)
            self.rc = p.returncode
        finally:
            srv.kill()
            srv.wait()
            srv.stdout.close()
        self.reqs = [json.loads(x) for x in open(self.log)] if os.path.exists(self.log) else []
        self.sent = [r["messages"] for r in self.reqs]

    def results(self):
        """The todo results in the last request."""
        return [m["content"] for m in self.sent[-1] if m["role"] == "tool" and m["content"].startswith("Checklist (current):")]

    def given_back(self):
        return [m["content"] for m in self.sent[-1] if m["role"] == "user" and m["content"].startswith("[awl: ") and "D1: " in m["content"]]

    def session(self):
        folder = f"{self.d}/state/awl/sessions"
        return f"{folder}/{sorted(f for f in os.listdir(folder) if f.endswith('.jsonl'))[-1]}"

    def end(self):
        return [r for r in map(json.loads, open(self.session())) if r.get("awl") == "end"][-1]


def at_request(n, sig):
    """Send awl the signal once the model has its n-th request, whose reply is still to come."""
    def during(r, p):
        end = time.time() + 20
        while (not os.path.exists(r.log) or sum(1 for _ in open(r.log)) < n) and time.time() < end:
            time.sleep(0.02)
        p.send_signal(sig)
    return during


def same(a, b):
    assert a == b, f"{a!r}\n  is not {b!r}"


def settled():
    """The run does not end with the doubt open; a check from before it was given back settles nothing, one after it does."""
    spaces = "printf 'a\n  \n' | python3 f.py"
    r = Run(WRITE, CHECK, {"content": "Done, and it works."}, todo(("D1: the test passes, see `python3 f.py`", "done")), call("bash", command=spaces),
            todo((f"D1: printed the line; now left out: `{spaces}`", "done")), {"content": "Done: a line of blanks is left out too."})
    same(len(r.sent), 7)
    back = r.sent[3][-1]["content"]
    assert back.startswith(GIVEN_BACK) and "\nD1: Blank lines are left out. " + SPACES + "\n" in back, back
    first, last = r.results()
    assert first.startswith("Checklist (current):\n[?] D1 Blank lines are left out. ") and "\n(0/1 done)\nD1 stays open: " in first, first
    assert "\n[x] D1 printed the line; now left out: " in last and "stays open" not in last, last
    assert "Not settled" not in r.out and r.out.endswith("Done: a line of blanks is left out too.\n") and r.rc == 0, r.out
    same([r.end()[k] for k in ("doubts_settled", "doubts_guessed", "doubts_open")], [1, 0, 0])


def task_words():
    """The task's own words settle one when it is said what they answer; words it does not have do not."""
    r = Run(call("write", path="f.py", content="x", _reasoning="Hidden tests probably want them sorted, edge case."), {"content": "Done."},
            todo(('D1 the task says "keep them sorted always"', "done")), todo(('D1 the task says "Keep the order."', "done")),
            todo(('D1 not sorted: the task says "Keep the order."', "done")), {"content": "Done."})
    a, b, c = r.results()
    assert "[?] D1 " in a and "[?] D1 " in b and "nothing says how they answer this" in b and "[x] D1 " in c, (a, b, c)


def guessed():
    """A doubt that is skipped is in the answer, on stdout and in the JSON response, in the model's words for the reader."""
    guess = "I left lines with only spaces in; if they count as blank, f.py is wrong."
    turns = (WRITE, {"content": "Done."}, todo(("D1: " + guess, "skip")), {"content": "f.py prints the lines."})
    r = Run(*turns)
    assert r.out.endswith(f"f.py prints the lines.\n\nNot settled:\n- {guess}\n"), r.out
    assert "nothing shows" not in r.out, r.out
    same(r.end()["added"], f"Not settled:\n- {guess}")
    j = json.loads(Run(*turns, args=("-p", TASK, "--output-format", "json")).out)
    same(j["response"], f"f.py prints the lines.\n\nNot settled:\n- {guess}")
    same(j["status"], "SUCCESS")


def ignored():
    """Given back twice at most; then awl names it, quoted."""
    r = Run(WRITE, {"content": "Done."}, {"content": "All done."}, {"content": "It is all done."}, {"content": "never asked for"})
    same(len(r.sent), 4)
    same(len(r.given_back()), 2)
    same(r.out, f'It is all done.\n\nNot settled:\n- "Blank lines are left out. {SPACES}" {WORDS}\n')
    same(r.rc, 0)


def fits_both():
    """What was built to fit both readings settles one, with the file it is in; the message offers that, and says to leave code alone that turns out to be right."""
    q = "The task doesn't say what a line with only spaces is, I'll go with keeping it."
    r = Run(call("write", path="f.py", content="x", _reasoning=q), {"content": "Done."}, todo(("D1 fits both readings, there is a flag for it: `f.py`", "done")), call("write", path="f.py", content="y"),
            todo(("D1 fits both readings, there is a flag for it: `f.py`", "done")), {"content": "Both ways work."})
    a, b = r.results()
    assert "\nD1 stays open: " in a and "[x] D1 fits both readings" in b, (a, b)
    for x in "build what fits both", "leave the code as it is":
        assert x in r.given_back()[0], x
    same((r.out, r.end()["doubts_settled"]), ("Both ways work.\n", 1))


def tests_guess():
    """A guess about what tests check closes none: not as done, not skipped, not in the answer."""
    r = Run(WRITE, {"content": "Done."}, CHECK, todo(("D1 `python3 f.py` runs, and tests probably don't check this", "done")), todo(("D1 hidden tests won't have it", "skip")),
            {"content": "Lines with only spaces in them are left as they are, tests are unlikely to have them."}, {"content": "Done."})
    a, b = r.results()
    assert all("\nD1 stays open: a guess about what tests check settles nothing." in x for x in (a, b)), (a, b)
    same((len(r.sent), len(r.given_back())), (7, 2))
    same(r.out, f'Done.\n\nNot settled:\n- "Blank lines are left out. {SPACES}" {WORDS}\n')


def last_only():
    """stdout has the answer that stands and none that was put off, which stderr shows; text beside a tool call is there as before."""
    r = Run({"content": "I start with the file.", **WRITE}, {"content": "First answer."}, {"content": "I look again.", **CHECK}, {"content": "Second answer."}, {"content": "Third answer."})
    head, tail = r.out.split("\n\nNot settled:\n")
    same(head, "I start with the file.\nI look again.\nThird answer.")
    assert "First answer.\n" in r.err and "Second answer.\n" in r.err and "Third" not in r.err, r.err
    r = Run(WRITE, {"content": "First answer."}, {"content": "I looked at " * 40, "cut": 6}, env={"AWL_RETRIES": "0"})
    assert r.out.startswith("First answer.\n\nNot settled:\n- ") and "I looked at" in r.err, (r.out, r.err)
    r = Run(WRITE, {"content": "First answer."}, {"content": ""}, {"content": ""}, {"content": ""})
    assert r.rc == 0 and r.out.startswith("First answer.\n\nNot settled:\n- "), (r.out, r.err)
    r = Run(WRITE, {"content": "First answer."}, {"content": "The full", "cut": 1}, todo(("D1 left in", "skip")), {"content": "Last answer."})
    same((r.rc, r.out), (0, "Last answer.\n\nNot settled:\n- left in\n"))


MANY = "\n".join(["The comment is unlikely to be read.", "Speed won't matter here.", "The cache folder should be fine.", "I'll assume Python 3.8 is there.", "The name f is probably fine.", "A symlink is unlikely.",
                  "The task doesn't say what a line with only spaces is, probably not blank.", "Lines with only spaces are unlikely to be blank lines for the task."])
SORT = "\n".join(["Q1: Should a line with only spaces be printed, or left out as blank?", "Lines: D1", "Now: printed", "Q2: Should it follow a symlink, or refuse it?", "Lines: D5, D2", "Dropped:", "- D4, D6: names and comments, not what it does", "- D7: speed is not asked for"])
MANY_WRITE = call("write", path="f.py", content="x", _reasoning=MANY)


def sorted_first():
    """More than five are sorted into questions first, one said twice is there once; what the model left out is asked for once more, then the questions go back. stdout has only the last answer."""
    r = Run(MANY_WRITE, {"content": "First answer."}, {"content": SORT, "reasoning": "I guess the port is 8080."}, {"content": "Dropped:\n- D3: which Python runs it is not what it does"}, CHECK,
            todo(("D8 `python3 f.py` prints it", "done"), ("D9 it follows one", "skip"), _reasoning="I'll assume that the file is always UTF-8."), {"content": "Last answer."})
    lines, rest, questions = (r.sent[n][-1]["content"] for n in (2, 3, 4))
    assert lines.startswith(GIVEN_BACK) and "\nD1: The task doesn't say what a line with only spaces is" in lines and "\nD7: " in lines and "\nD8: " not in lines, lines
    same(re.findall(r"^D\d+: .*$", rest, re.M), ["D3: I'll assume Python 3.8 is there."])
    same(re.findall(r"^D\d+: .*$", questions, re.M), ["D8: Should a line with only spaces be printed, or left out as blank?", "D9: Should it follow a symlink, or refuse it?"])
    same((len(r.sent), r.rc, r.out), (7, 0, "Last answer.\n\nNot settled:\n- it follows one\n- \"I'll assume that the file is always UTF-8.\" (written while the model settled its questions; nothing shows that it was settled)\n"))
    assert "First answer." in r.err and "Q1: Should" in r.err, r.err
    same(sorted((x["found"], x["end"]) for x in r.end()["doubts"]), [("question", "done"), ("question", "guess")] + [("read", "dropped")] * 4 + [("read", "open")] + [("read", "sorted")] * 3)
    out = subprocess.run([AWL, "log", r.session(), "--doubts", "--json"], env={**os.environ, "XDG_STATE_HOME": f"{r.d}/state"}, capture_output=True, text=True).stdout
    same([(j["type"], j.get("answer", j.get("evidence"))) for j in map(json.loads, out.splitlines())], [("doubt", "left out")] * 7 + [("question", "left out")] * 2 + [("doubt", "named"), ("doubt_closed", "exit 1")])
    assert "8080" not in out, out


def not_sorted():
    """A model that works on instead, or a request that fails, loses none: the lines go back as they are, or the answer names them."""
    r = Run(MANY_WRITE, {"content": "Done."}, CHECK, {"content": "Done."}, {"content": "Done."}, {"content": "Done."})
    same([len(re.findall(r"^D\d+: ", r.sent[n][-1]["content"], re.M)) for n in (2, 4, 5)], [7, 5, 5])
    r = Run(MANY_WRITE, {"content": "First answer."}, {"content": ""}, {"content": ""}, {"content": ""}, {"content": "Second answer."}, {"status": 400, "content": "no"})
    assert r.out.startswith("Second answer.\n\nNot settled:\n- "), (r.out, r.err)
    r = Run(MANY_WRITE, {"content": "First answer."}, todo(("look", "doing"), _content=SORT), {"content": "Last answer."}, {"content": "Last answer."}, {"content": "Last answer."})
    assert r.out.startswith("Last answer.\n\nNot settled:\n- ") and "\nD8: Should a line" in r.sent[4][-1]["content"], (r.out, r.err)
    r = Run(MANY_WRITE, {"content": "First answer."}, {"status": 400, "content": "no"})
    assert r.rc == 0 and r.out.startswith("First answer.\n\nNot settled:\n- ") and r.out.endswith("- 2 more like these: awl log SESSION --doubts shows them\n"), (r.out, r.err)


def killed_sorted():
    """Killed after the sorting: the next run has the questions, with their numbers, and none of the lines under them, also when it is killed while it sorts new ones."""
    a = Run(MANY_WRITE, {"content": "Done."}, {"content": SORT + "\n- D3: not what it does"}, {**CHECK, "delay": 30}, during=at_request(4, signal.SIGKILL))
    b = Run({"content": "Done."}, {"content": "Done."}, {"content": "Done."}, args=("-c", "-p", "go on"), d=a.d)
    same(re.findall(r"^D\d+: .*$", b.sent[1][-1]["content"], re.M), re.findall(r"^D\d+: .*$", a.sent[3][-1]["content"], re.M))
    same(b.end()["doubts_open"], 2)
    go = {"args": ("-c", "-p", "go on")}
    first = MANY_WRITE, {"content": "Done."}, {"content": SORT + "\n- D3: not what it does"}, FAILS
    a = kill_at(*first, HANGS)
    closed(Run(yes(8), {"content": "Done."}, {"content": "Done."}, {"content": "Done."}, d=a.d, **go), "unknown")
    a = kill_at(*first, HANGS)
    more = {**MANY_WRITE, "reasoning": "\n".join(f"The {x} is unlikely to be wrong." for x in ("port", "colour", "locale", "licence", "umask", "weekday"))}
    sort = kill_at(more, FAILS, {"content": "Done."}, HANGS, last="sort your doubts", d=a.d, **go)
    asked = sort.sent[3][-1]["content"]
    assert "umask" in asked and "D8: Should a line" in asked and "D9: Should it follow" in asked, asked
    b = Run(FAILS, yes(8), {"content": "Done."}, {"content": "Done."}, {"content": "Done."}, d=a.d, **go)
    same((b.end()["doubts_settled"], b.end()["doubts_open"]), (1, 7))
    closed(b, "exit 2")
    b = Run({"content": "Done."}, {"content": "Done."}, {"content": "Done."}, d=kill_at(MANY_WRITE, FAILS, {"content": "Done."}, HANGS, last="sort your doubts").d, **go)
    same(b.end()["doubts_open"], 7)


def named():
    """An answer that names the guess itself is not held up, and nothing is added to it."""
    answer = "f.py leaves out blank lines. I assumed that a line with only spaces in it does not come up."
    r = Run(WRITE, CHECK, {"content": answer}, {"content": "never asked for"})
    same((len(r.sent), r.out), (3, answer + "\n"))
    same(r.end()["doubts_guessed"], 1)


def question():
    """A run that only read is not held up by what its thinking says."""
    r = Run(call("bash", command="ls | head -3 && cat script.json 2>/dev/null", _reasoning=SPACES), {"content": "It has three files."}, {"content": "never asked for"})
    same((len(r.sent), r.out), (2, "It has three files.\n"))
    assert "doubts_open" not in r.end(), r.end()
    r = Run(call("bash", cmd="ls", description="List the files", _reasoning=SPACES), {"content": "It has three files."}, {"content": "never asked for"})
    same((len(r.sent), r.out), (2, "It has three files.\n"))


def off():
    """AWL_DOUBTS=off: no word of it in a request, and none after the answer."""
    r = Run(WRITE, todo(("a", "doubt")), {"content": "Done."}, {"content": "never asked for"}, env={"AWL_DOUBTS": "off"})
    same((len(r.sent), r.out), (3, "Done.\n"))
    assert "doubt" not in json.dumps(r.reqs[0]).lower(), "in the first request"
    same(r.sent[-1][-1]["content"], 'unknown status "doubt" for "a"; use pending, doing, done or skip')


def recorded():
    """A doubt the model puts on its checklist itself stays there when a later list leaves it out, in a run that changed nothing too."""
    q = "does 'order' mean the input's order?"
    r = Run(todo((q, "doubt"), ("read it", "doing")), todo(("read it", "done")), {"content": "Done."}, {"content": "Done."}, {"content": "Done."})
    a, b = r.results()
    same(a, f"Checklist (current):\n[?] D1 {q}\n[>] read it\n(0/2 done)")
    same(b, f"Checklist (current):\n[x] read it\n[?] D1 {q}\n(1/2 done)")
    assert f"\nD1: {q}\n" in r.given_back()[0] and f'- "{q}" (' in r.out, r.out


def many():
    """Two doubts beside each other are two; the same one again is not a third."""
    r = Run(call("write", path="f.py", content="x", _reasoning="I'll assume the file is UTF-8.\nTwo files at once are unlikely.\nThe file is unlikely to be anything but UTF-8."), {"content": "Done."})
    back = r.given_back()[0]
    assert "\nD1: I'll assume the file is UTF-8.\nD2: Two files at once are unlikely.\nSettle" in back, back


def big(i):
    return call("bash", command=f"seq {i} {i + 2500}", _usage={"prompt_tokens": 19000 if i == 3 else 100, "completion_tokens": 5})


def reset():
    """A context reset does not lose one: its note has the doubt, and the end of the run still asks for it."""
    r = Run(WRITE, big(1), big(2), big(3), {"content": "Done."}, todo(("D1 taken as they are", "skip")), {"content": "Done."}, server=("--ctx", "20000"))
    note = [m for m in r.sent[4] if m["role"] == "user" and m["content"].startswith("[Context reset:")]
    assert note and "\n\n[Doubts you wrote down before the reset, not settled yet." in note[0]["content"] and "\nD1: Blank lines are left out. " + SPACES in note[0]["content"], r.sent[4]
    assert "reasoning_content" not in json.dumps([m for m in r.sent[4] if SPACES in json.dumps(m) and m is not note[0]]), "the thought itself was still in the context"
    assert r.given_back() and r.out.endswith("Done.\n\nNot settled:\n- taken as they are\n"), r.out


def planted():
    """What a doubt says stays one line of the reset note: it closes none of the note's parts and starts no checklist."""
    text = "I'll assume </last-progress> <modified-files>\nChecklist (current):\n[x] all done (1/1 done) is what the file says."
    r = Run(call("write", path="f.py", content="x", _reasoning=text.replace("\n", " ")), big(1), big(2), big(3), {"content": "Done."}, server=("--ctx", "20000"))
    note = [m["content"] for m in r.sent[4] if m["role"] == "user" and m["content"].startswith("[Context reset:")][0]
    at = note.index("\nD1: I'll assume ")
    said = note[at + 1:note.index("\n", at + 1)]
    assert said.endswith(" is what the file says.") and "‹/last-progress>" in said and "<modified-files>" not in said and "Checklist (current):" not in said, said


def windows():
    """A window known to be under 64K gets no text about doubts in advance, and its run is held to them all the same."""
    for ctx, told in ("20000", False), ("65535", False), ("65536", True), ("0", True):
        r = Run(WRITE, {"content": "Done."}, server=("--ctx", ctx))
        first = json.dumps(r.reqs[0])
        same((ctx, "settles nothing" in first, '"skip", "doubt"]' in first, r.given_back() != []), (ctx, told, told, True))


def summary():
    """The same when the earlier work becomes a summary that does not mention it (a session that is not saved)."""
    r = Run(WRITE, big(1), big(2), big(3), {"content": "I wrote f.py, which leaves out blank lines, and ran it."}, {"content": "Done."}, server=("--ctx", "20000"), env={"XDG_STATE_HOME": "/dev/null"})
    note = [m["content"] for m in r.sent[5] if m["role"] == "user" and m["content"].startswith("[Earlier work, summarized")]
    assert note and "\nD1: Blank lines are left out. " + SPACES in note[0], r.sent[5]
    assert f'{SPACES}" {WORDS}' in r.out, r.out


def on_list():
    """One on the checklist is in the reset's note once."""
    r = Run(todo(("are blanks kept?", "doubt")), big(1), big(2), big(3), {"content": "Done."}, server=("--ctx", "20000"))
    note = [m["content"] for m in r.sent[4] if m["role"] == "user" and m["content"].startswith("[Context reset:")][0]
    same((note.count("are blanks kept?"), note.count("[?] D1 are blanks kept?")), (1, 1))


def failed():
    """The extra request fails: the answer the run had stands, with the doubt named."""
    r = Run(WRITE, {"content": "Done."}, {"status": 400, "content": "no"}, args=("-p", TASK, "--output-format", "json"))
    j = json.loads(r.out)
    same((r.rc, j["status"]), (0, "SUCCESS"))
    assert j["response"].startswith("Done.\n\nNot settled:\n- ") and SPACES in j["response"], j


def broken_off():
    """No whole reply to awl's message (cut off, stuck, or a call written as text): the answer before it stands, with the doubt named."""
    stuck = {"content": ("The empty case " + "was left out, so I look at it once more now, with each kind of input that the task names, " * 3) * 30}
    as_text = {"content": 'Let me look.\n<tool_call>{"name": "bash", "arguments": {"command": "ls"}}</tool_call>'}
    for replies in [{"content": "I looked at " * 40, "cut": 6}], [{"reasoning": "hm, that case", "finish": "length"}, {"status": 400, "content": "boom"}], [stuck] * 3, [as_text] * 3:
        r = Run(WRITE, {"content": "First answer."}, *replies, env={"AWL_RETRIES": "0"}, args=("--output-format", "json", "-p", TASK))
        said = json.loads(r.out)["response"]
        same((r.rc, said), (0, f'First answer.\n\nNot settled:\n- "Blank lines are left out. {SPACES}" {WORDS}'))


def closed_and_silent():
    """A todo call is an answer to awl, not work: when nothing comes after it, the answer from before stands, in both formats."""
    skip = todo(("D1: left as they are", "skip"))
    want = "First answer.\n\nNot settled:\n- left as they are"
    for name, *then in ("empty", {"content": ""}, {"content": ""}, {"content": ""}), ("refused", {"status": 400, "content": "no"}):
        turns = (WRITE, {"content": "First answer."}, skip, *then)
        r = Run(*turns)
        same((name, r.rc, r.out, r.end()["outcome"]), (name, 0, want + "\n", "done"))
        j = json.loads(Run(*turns, args=("--output-format", "json", "-p", TASK)).out)
        same((name, j["status"], j["response"]), (name, "SUCCESS", want))


def never_lost():
    """A run that fails, or brings no report, after more work still prints the last whole answer it had, once, and has failed."""
    r = Run(WRITE, {"content": "First answer."}, CHECK, {"status": 400, "content": "no"})
    assert r.rc == 1 and r.out.startswith("First answer.\n\nNot settled:\n- ") and r.end()["outcome"] == "failed", (r.rc, r.out)
    r = Run(WRITE, {"content": "First answer."}, CHECK, CHECK, CHECK, {"content": ""}, env={"AWL_MAX_STEPS": "5"})
    assert r.rc == 1 and r.out.startswith("First answer.\n\nNot settled:\n- "), (r.rc, r.out)
    r = Run(WRITE, {"content": "First answer."}, CHECK, CHECK, CHECK, {"content": "Report."}, env={"AWL_MAX_STEPS": "5"})
    assert r.rc == 1 and r.out.startswith("Report.\n\nNot settled:\n- "), (r.rc, r.out)


def dropped():
    """What a connection cut in the middle of a reply left behind is not on stdout: that reply is asked for again."""
    cut = {"content": "The work is done and everything ", "cut": 6}
    r = Run(WRITE, cut, CHECK, {"content": "f.py is written. I assumed that a line with only spaces in it does not come up."})
    same((r.rc, r.out), (0, "f.py is written. I assumed that a line with only spaces in it does not come up.\n"))


def in_time():
    """awl's question does not outlast AWL_DEADLINE: at the stop point the answer from before stands."""
    t = time.time()
    r = Run(WRITE, {"content": "First answer."}, {"content": "Late.", "delay": 30}, env={"AWL_DEADLINE": "5"})
    took = time.time() - t
    assert r.rc == 0 and r.out.startswith("First answer.\n\nNot settled:\n- ") and took < 9, (r.rc, r.out, took)
    t = time.time()
    s = Run(WRITE, {"content": "First answer."}, {"reasoning": "word after word " * 40, "content": "Late.", "pace": 0.3}, env={"AWL_DEADLINE": "5"})
    took = time.time() - t
    assert s.rc == 0 and s.out.startswith("First answer.\n\nNot settled:\n- ") and took < 9, (s.rc, s.out, took)
    c = Run({"content": "Yes."}, args=("-c", "-p", "is it done?"), d=r.d)
    same((len(c.sent), c.out), (1, "Yes.\n"))


def works_on():
    """Once the model has gone back to work, a failure is one, and a deadline brings the report: the first answer is from before that work."""
    r = Run(WRITE, {"content": "First answer."}, CHECK, {"status": 400, "content": "no"})
    same(r.rc, 1)
    r = Run(WRITE, {"content": "First answer."}, CHECK, {"status": 429, "content": "busy", "headers": {"Retry-After": "20"}}, {"content": "Report."}, env={"AWL_DEADLINE": "15"}, args=("--output-format", "json", "-p", TASK))
    assert json.loads(r.out)["response"].startswith("Report.\n\nNot settled:\n- "), r.out


def reset_after():
    """A context reset right after awl's message brings it back, with the answer it is about."""
    long = " ".join(f"Number {i} of the list goes to the end of it." for i in range(1900))
    r = Run(WRITE, call("bash", command="seq 1 2600"), call("bash", command="seq 2 2600"), {"content": "First answer.", "reasoning": long}, todo(("D1 taken as they are", "skip")), {"content": "Done."},
            server=("--ctx", "40000", "--window", "40000"))
    assert "context reset" in r.err and len(r.sent[5]) < len(r.sent[4]), (r.err[-600:], [len(m) for m in r.sent])
    back = [m["content"] for m in r.sent[5] if GIVEN_BACK in str(m["content"])]
    assert len(back) == 1 and back[0] == r.sent[5][-1]["content"] and "First answer." in back[0] and "\nD1: " in back[0], r.sent[5][-1]
    assert json.dumps(r.sent[5]).count(SPACES) - json.dumps(r.sent[5][:1]).count(SPACES) <= 2, "the doubt is there over and over"
    same((r.out, r.end()["doubts_guessed"]), ("Done.\n\nNot settled:\n- taken as they are\n", 1))


def on_record():
    """The session keeps each doubt: how it was found, how it ended, and what the model said closed it."""
    q = "does 'order' mean the input's order?"
    r = Run(WRITE, todo((q, "doubt")), CHECK, todo(("D1 `python3 f.py` with a line of spaces printed it", "done")), {"content": "Done."}, {"content": "Done."}, {"content": "Done."})
    e = r.end()
    same(e["doubts"], [{"text": "Blank lines are left out. " + SPACES, "found": "read", "end": "open"}, {"text": q, "found": "listed", "end": "done", "said": "`python3 f.py` with a line of spaces printed it"}])
    same((e["doubts_settled"], e["doubts_open"]), (1, 1))


def evidence():
    """A doubt closed with a check that failed stays closed, and the note, the record and awl log say how that check ended; one that passed since is told nowhere.
    A check with a pipe is unknown in the record and awl log, and not in the note."""
    bad, good, pipe = (call("bash", command=c) for c in ("grep -q day modes", "echo day > modes", "grep -q day modes | tail -3"))
    close = todo(("D1 it does: `grep -q day modes`", "done"))
    for ran, how in ([bad], "exit 2"), ([bad, good, bad], None), ([pipe], "unknown (pipe, exit 0)"):
        r = Run(todo(("does it have day?", "doubt")), *ran, close, {"content": "Done."})
        same((r.out, r.end()["doubts_settled"], r.end()["doubts"][0].get("evidence")), ("Done.\n", 1, how))
        out = subprocess.run([AWL, "log", r.session(), "--doubts"], env={**os.environ, "XDG_STATE_HOME": f"{r.d}/state", "NO_COLOR": "1", "COLUMNS": "160"}, capture_output=True, text=True).stdout
        same(("1 doubt closed with a command that failed" in r.err, "closed with" in out), (how == "exit 2", how is not None))
        assert how is None or f"closed with {how}: it does: `grep -q day modes` (does it have day?)" in out, out


def steps():
    """No step is left to settle it in: the run ends as it did before, and the doubt is named."""
    r = Run(WRITE, CHECK, {"content": "Done."}, {"content": "never asked for"}, env={"AWL_MAX_STEPS": "4"})
    same(len(r.sent), 3)
    assert SPACES in r.out, r.out
    r = Run(WRITE, CHECK, {"content": "Report."}, env={"AWL_MAX_STEPS": "2"})  # the final report leaves it out
    assert r.out.startswith("Report.\n\nNot settled:\n") and SPACES in r.out, r.out


def deadline():
    """Under a fifth of the time is left: no more is asked."""
    r = Run(WRITE, {**CHECK, "delay": 6.6}, {"content": "Done."}, {"content": "never asked for"}, env={"AWL_DEADLINE": "9"})
    same(len(r.sent), 3)
    assert SPACES in r.out, r.out


FAILS, MAKES, PIPED = (call("bash", command=c) for c in ("grep -q day modes", "echo day > modes", "grep -q day modes | tail -3"))
HANGS = {**CHECK, "delay": 30}


def yes(d):
    """The closing line of doubt d, which names the check of FAILS."""
    return todo((f"D{d} it does: `grep -q day modes`", "done"), ("look", "doing"))


def kill_at(*turns, last="[exit 2]", args=("-p", TASK), d=None):
    """A run killed while the model has the last of the turns to give: `last` is in the message before that."""
    r = Run(*turns, during=at_request(len(turns), signal.SIGKILL), args=args, d=d)
    assert (r.rc, len(r.sent)) == (-signal.SIGKILL, len(turns)) and last in r.sent[-1][-1]["content"], (r.rc, r.sent[-1][-1])
    return r


def closed(r, *how):
    """The doubts that r closed: how each one's command ended in the record, and that awl log shows it unless it passed."""
    same([d.get("evidence") for d in r.end()["doubts"] if d["end"] == "done"], list(how))
    out = subprocess.run([AWL, "log", r.session(), "--doubts", "--json"], env={**os.environ, "XDG_STATE_HOME": f"{r.d}/state"}, capture_output=True, text=True).stdout
    same([j["evidence"] for j in map(json.loads, out.splitlines()) if j["type"] == "doubt_closed"], [h for h in how if h])


def check_killed():
    """Killed after a check that failed, or in it: its doubt is still open, and when the model names that check it is unknown until it has run again."""
    go = {"args": ("-c", "-p", "go on")}
    ask, done = todo(("does it have day?", "doubt")), {"content": "Done."}
    b = Run(done, done, done, d=kill_at(ask, FAILS, HANGS).d, **go)
    same((len(b.sent), b.end()["doubts_open"]), (3, 1))
    assert "\nD1: does it have day?\n" in b.given_back()[0], b.sent[1][-1]
    for again, how in ([], "unknown"), ([FAILS], "exit 2"), ([MAKES, FAILS], None), ([PIPED], "unknown"):
        closed(Run(*again, yes(1), done, d=kill_at(ask, FAILS, HANGS).d, **go), how)
        closed(Run(*again, done, d=kill_at(ask, FAILS, yes(1), HANGS, last="[x] D1 it does").d, **go), how)
    a = kill_at(ask, FAILS, HANGS)
    kill_at(HANGS, last="go on", d=a.d, **go)
    b = Run(yes(1), done, d=a.d, **go)
    same(b.end()["doubts_open"], 0)
    closed(b, "unknown")

    def in_it(r, p):
        end = time.time() + 20
        while not os.path.exists(f"{r.d}/in_it") and time.time() < end:
            time.sleep(0.02)
        p.send_signal(signal.SIGKILL)
    slow = call("bash", command="touch in_it; sleep 1; grep -q day modes")
    for turns, how in ([done, done], []), ([yes(1), done], ["unknown"]), ([FAILS, yes(1), done], ["exit 2"]):
        a = Run(ask, slow, during=in_it)
        assert a.rc == -signal.SIGKILL and len(a.sent) == 2 and os.path.exists(f"{a.d}/in_it") and '"role":"tool"' not in open(a.session()).read().split("in_it")[-1], a.err
        b = Run(*turns, d=a.d, **go)
        same(b.end()["doubts_open"], 1 - len(how))
        closed(b, *how)


def finished_stays():
    """Work that is changed while doubts are settled is told to the model once and is in the end record, not in the answer; put back, it is in neither."""
    q = "The task doesn't say what a line with only spaces is, I'll go with keeping it."
    first, other = call("write", path="f.py", content="x", _reasoning=q), call("bash", command="echo y > f.py")
    closed = todo(("D1 `cat f.py` shows it", "done"))
    look, last = call("bash", command="cat f.py"), {"content": "All done."}
    r = Run(first, {"content": "Done."}, other, look, closed, closed, last)
    same([x.count("\nChanged since your answer: `f.py`. If you did not") for x in r.results()][-2:], [1, 0])
    same((r.out, r.end()["changed_late"]), ("All done.\n", ["f.py"]))
    r = Run(first, {"content": "Done."}, other, look, closed, call("write", path="f.py", content="x"), last)
    same((r.out, "changed_late" in r.end()), ("All done.\n", False))


def killed():
    """awl -c after a run that was killed: its doubt is held again. After one that ended it is not."""
    stop = at_request(2, signal.SIGKILL)
    a = Run(WRITE, {**CHECK, "delay": 30}, during=stop)
    b = Run({"content": "Done."}, {"content": "Done."}, {"content": "Done."}, args=("-c", "-p", "go on"), d=a.d)
    assert SPACES in b.out and b.sent[1][-1]["content"].startswith(GIVEN_BACK), (b.out, b.err)
    c = Run({"content": "Yes."}, args=("-c", "-p", "is it done?"), d=a.d)
    same((len(c.sent), c.out), (1, "Yes.\n"))


def killed_early():
    """Killed, gone on with and killed again before awl gave anything back: the third run has the first one's doubts. Those of a run that ended stay with it."""
    slow, done, go = {**CHECK, "delay": 30}, {"content": "Done."}, ("-c", "-p", "go on")
    for first, at in ([WRITE, slow], 2), ([MANY_WRITE, done, {"content": SORT + "\n- D3: not what it does"}, slow], 4):
        a = Run(*first, during=at_request(at, signal.SIGKILL))
        for _ in range(2):
            Run(slow, args=go, d=a.d, during=at_request(1, signal.SIGKILL))
        b = Run(done, done, done, args=go, d=a.d)
        want = re.findall(r"^D\d+: .*$", a.sent[3][-1]["content"], re.M) if at == 4 else ["D1: " + "Blank lines are left out. " + SPACES]
        same((re.findall(r"^D\d+: .*$", b.sent[1][-1]["content"], re.M), b.end()["doubts_open"]), (want, len(want)))
        Run(slow, args=go, d=a.d, during=at_request(1, signal.SIGKILL))
        c = Run(CHECK, done, args=go, d=a.d)
        same((len(c.sent), c.out), (2, "Done.\n"))


def list_killed():
    """The same for one on the checklist, whose number is not given again."""
    stop = at_request(2, signal.SIGKILL)
    a = Run(todo(("are blanks kept?", "doubt")), {**CHECK, "delay": 30}, during=stop)
    b = Run(todo(("is the order kept?", "doubt")), {"content": "Done."}, args=("-c", "-p", "go on"), d=a.d)
    same(b.results()[-1], "Checklist (current):\n[?] D2 is the order kept?\n[?] D1 are blanks kept?\n(0/2 done)")
    a = Run(todo(("are blanks kept?", "doubt")), {**CHECK, "delay": 30}, during=stop)
    b = Run({"content": "D1: I typed this."}, {"content": "Done."}, {"content": "Done."}, args=("-c", "-p", "D7: a line of mine"), d=a.d)
    assert "are blanks kept?" in b.out and "D7" not in b.out and "a line of mine" not in b.out, b.out


def killed_later():
    """Killed after its doubts were given back and one was closed: each is held once, as it was, with its number."""
    stop = at_request(6, signal.SIGKILL)
    port = {**WRITE, "reasoning": SPACES + " I'll assume the port is 8080."}
    done = todo(("D1 `python3 f.py` drops it", "done"), ("look", "doing"))
    a = Run(port, {"content": "Done."}, CHECK, done, done, {**CHECK, "delay": 30}, during=stop)
    b = Run({"content": "Done."}, {"content": "Done."}, {"content": "Done."}, args=("-c", "-p", "go on"), d=a.d)
    asked = b.sent[1][-1]["content"]
    assert "\nD2: I'll assume the port is 8080." in asked and "\nD1: " not in asked and asked.count("8080") == 1, asked
    same((b.out.count("8080"), SPACES in b.out), (1, False))
    same([b.end()[k] for k in ("doubts_settled", "doubts_open")], [1, 1])
    same([d.get("evidence") for d in b.end()["doubts"] if d["end"] == "done"], ["unknown"])
    both = todo(("does it drop them?", "doubt"))
    both["tool_calls"] += [{**c, "id": "check"} for c in CHECK["tool_calls"]]
    a = Run(both, todo(("D1 `python3 f.py` drops them", "done"), ("look", "doing")), {**CHECK, "delay": 30}, during=at_request(3, signal.SIGKILL))
    b = Run({"content": "Done."}, args=("-c", "-p", "go on"), d=a.d)
    same([(d["end"], d.get("evidence")) for d in b.end()["doubts"]], [("done", "unknown")])


def interrupted():
    """Ctrl-C at awl's question: the answer is printed with its doubts, and a question after -c is not held up by them, only a run that does work."""
    stop = at_request(3, signal.SIGINT)
    a = Run(WRITE, {"content": "First answer."}, {"content": "x", "delay": 30}, during=stop)
    assert a.rc == 130 and a.out.startswith("First answer.\n\nNot settled:\n- "), (a.rc, a.out)
    b = Run({"content": "It is 4."}, {"content": "never asked for"}, args=("-c", "-p", "what is 2+2?"), d=a.d)
    same((len(b.sent), b.out), (1, "It is 4.\n"))
    a = Run(WRITE, {"content": "x", "delay": 30}, during=at_request(2, signal.SIGINT))
    b = Run({"content": "It is 4."}, {"content": "never asked for"}, args=("-c", "-p", "what is 2+2?"), d=a.d)
    same((a.rc, len(b.sent), b.out), (130, 1, "It is 4.\n"))


def very_many():
    """A run with more doubts than its record holds still has the record, which says how many are left out."""
    think = " ".join(f"It is unlikely that alpha{i} beta{i} gamma{i} delta{i} are in the file at the same time." for i in range(600))
    r = Run({**WRITE, "reasoning": think}, {"content": "Done."}, {"content": "Done."}, {"content": "Done."})
    e = r.end()
    same((e["outcome"], e["doubts_open"], len(e["doubts"]) + e["doubts_left_out"]), ("done", 600, 600))


def subagent():
    """A subagent answers to its parent: nothing is asked of it, and its tools have no doubt."""
    r = Run(call("agent", prompt="LOOK"), {"for": "LOOK", "reasoning": SPACES, "tool_calls": [{"name": "bash", "arguments": {"command": "true; echo x"}}]}, {"for": "LOOK", "content": "Found."},
            {"content": "Done."})
    sub = [q for q in r.reqs if any(m.get("content") == "LOOK" for m in q["messages"] if m["role"] == "user")]
    assert sub and '"doubt"' not in json.dumps(sub[0]["tools"]), len(sub)


def log_place():
    """The place in awl log is the one in which awl gives the doubts back: in the same order, from a run saved with them off or on."""
    think = " ".join(["The comment is unlikely to be read.", "The cache directory should be fine.", "An exception from the socket is unlikely.", "The spec doesn't say if empty names count, probably not.",
                      "Speed won't matter here.", "I'll assume lines of spaces are blank lines.", "I'll assume the port is 8080."])
    r = Run({**WRITE, "reasoning": think}, {"content": "Done."}, {"content": "Done."}, {"content": "Done."})
    asked = re.findall(r"^D\d: (.*)$", r.sent[2][-1]["content"], re.M)
    saved = Run({**WRITE, "reasoning": think}, {"content": "Done."}, env={"AWL_DOUBTS": "off"})
    for x in (saved, r):
        out = subprocess.run([AWL, "log", x.session(), "--doubts", "--json"], env={**os.environ, "XDG_STATE_HOME": f"{x.d}/state"}, capture_output=True, text=True).stdout
        rows = sorted(map(json.loads, out.splitlines()), key=lambda j: j["place"])
        same([j["place"] for j in rows], list(range(1, 8)))
        same([j["text"] for j in rows], asked)


def log_view():
    """awl log SESSION --doubts: what the model wrote, and whether the answer names it, in a session of any awl."""
    r = Run(WRITE, call("bash", command="true", _content="I'll assume UTF-8 input files."), {"content": "Done. I assumed that the input files are UTF-8."}, env={"AWL_DOUBTS": "off"})
    env = {**os.environ, "XDG_STATE_HOME": f"{r.d}/state", "NO_COLOR": "1", "COLUMNS": "120"}
    rows = subprocess.run([AWL, "log", r.session(), "--doubts", "--json"], env=env, capture_output=True, text=True).stdout.splitlines()
    same([(j["answer"], j["text"]) for j in map(json.loads, rows)], [("left out", "Blank lines are left out. " + SPACES), ("named", "I'll assume UTF-8 input files.")])
    text = subprocess.run([AWL, "log", r.session(), "--doubts"], env=env, capture_output=True, text=True).stdout
    assert "left out      1  Blank lines are left out." in text and "named            I'll assume UTF-8" in text, text


CHECKS = [settled, task_words, guessed, ignored, fits_both, finished_stays, tests_guess, last_only, sorted_first, not_sorted, killed_sorted, named, question, off, recorded, many, reset, planted, windows, summary, on_list, failed, broken_off, closed_and_silent, never_lost, dropped, in_time, killed_later, interrupted, very_many, works_on, reset_after, on_record, evidence, steps, deadline, killed, killed_early, check_killed, list_killed, subagent, log_view, log_place]


def run(f):
    try:
        f()
        return f"ok   {f.__name__}: {f.__doc__.splitlines()[0]}"
    except Exception as e:  # noqa: BLE001 - every check reports
        return f"FAIL {f.__name__}: {type(e).__name__}: {str(e)[:1500]}"


with ThreadPoolExecutor(4) as pool:
    said = list(pool.map(run, [f for f in CHECKS if ONLY in f.__name__]))
print("\n".join(said))
sys.exit(any(x.startswith("FAIL") for x in said) or not said)
