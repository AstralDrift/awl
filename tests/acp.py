#!/usr/bin/env python3
"""awl acp as an editor sees it (docs/acp.md): a client over stdin and stdout, against tests/fake_sse.py.

Usage: tests/acp.py path/to/awl [TEXT]   (tests/embed.sh runs it; TEXT: only the checks with it in their function's name)
AWL_ACP_LOG=FILE keeps every message awl sent, one a line.
"""
import base64
import json
import os
import pathlib
import queue
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

HERE = pathlib.Path(__file__).resolve().parent
AWL = os.path.realpath(sys.argv[1])
ONLY = sys.argv[2] if len(sys.argv) > 2 else ""
LIMIT = 30
PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")
failed = 0


def check(name, good, detail=""):
    global failed
    failed += not good
    print("ok   acp: " + name if good else "FAIL acp: %s: %s" % (name, str(detail)[:1500]), flush=True)


def call(name, **args):
    return {"tool_calls": [{"name": name, "arguments": args}]}


class Editor:
    """One awl acp and its model server, in a folder of its own."""

    def __init__(self, turns, *options, home=None, **env):
        self.top = pathlib.Path(tempfile.mkdtemp(prefix="acp."))
        self.project = self.top / "project"
        self.project.mkdir()
        self.home = home or self.top / "home"
        self.home.mkdir(exist_ok=True)
        (self.top / "script").write_text(json.dumps(turns))
        self.log = self.top / "log"
        self.log.touch()
        self.model = subprocess.Popen([sys.executable, HERE / "fake_sse.py", self.top / "script", "--log", self.log, "--ctx", "32000"], stdout=subprocess.PIPE, text=True)
        port = self.model.stdout.readline().strip()
        self.stderr = open(self.top / "stderr", "w+")
        self.awl = subprocess.Popen([AWL, "acp", *options], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.stderr, env={
            "PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": str(self.home), "AWL_URL": "http://127.0.0.1:" + port, "AWL_MODEL": "m", "AWL_KEY": "", "AWL_RETRIES": "0", **env})
        self.came = queue.Queue()
        threading.Thread(target=self.listen, daemon=True).start()
        self.updates, self.asked, self.ids, self.answers, self.n = [], [], [], {}, 0
        self.pick = lambda ask: "yes"
        self.on_update = lambda update: None

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.awl.stdin.close()
        try:
            self.awl.wait(LIMIT)
        except subprocess.TimeoutExpired:
            self.awl.kill()
        self.model.kill()
        self.model.wait()
        self.stderr.close()
        shutil.rmtree(self.top, ignore_errors=True)

    def listen(self):
        for line in self.awl.stdout:
            if os.environ.get("AWL_ACP_LOG"):
                with open(os.environ["AWL_ACP_LOG"], "ab") as f:
                    f.write(line)
            self.came.put(json.loads(line))
        self.came.put(None)

    def write(self, message):
        self.awl.stdin.write(json.dumps({"jsonrpc": "2.0", **message}).encode() + b"\n")
        self.awl.stdin.flush()

    def send(self, method, **params):
        self.n += 1
        self.write({"id": self.n, "method": method, "params": params})
        return self.n

    def answer(self, n, picked):
        self.write({"id": n, "result": {"outcome": {"outcome": "selected", "optionId": picked}}})

    def until(self, there):
        while not there():
            self.step()

    def cancel(self, session):
        self.write({"method": "session/cancel", "params": {"sessionId": session}})

    def step(self):
        m = self.came.get(timeout=LIMIT)
        if m is None:
            raise EOFError("awl ended: " + (self.top / "stderr").read_text())
        if m.get("method") == "session/update":
            self.updates.append({"session": m["params"]["sessionId"], **m["params"]["update"]})
            self.on_update(m["params"]["update"])
        elif m.get("method") == "session/request_permission":
            self.asked.append(m["params"])
            self.ids.append(m["id"])
            picked = self.pick(m["params"])
            if picked is not None:
                self.answer(m["id"], picked)
        else:
            self.answers[m["id"]] = m
        return m

    def wait(self, n):
        while n not in self.answers:
            self.step()
        return self.answers[n]

    def ask(self, method, **params):
        return self.wait(self.send(method, **params))

    def open(self, cwd=None, servers=()):
        r = self.ask("session/new", cwd=str(cwd or self.project), mcpServers=list(servers))
        return r["result"]["sessionId"] if "result" in r else r

    def prompt(self, session, *blocks):
        return self.ask("session/prompt", sessionId=session, prompt=[{"type": "text", "text": b} if isinstance(b, str) else b for b in blocks])

    def text(self, kind="agent_message_chunk", session=None):
        return "".join(u["content"]["text"] for u in self.updates if u["sessionUpdate"] == kind and session in (None, u["session"]))

    def of(self, kind):
        return [u for u in self.updates if u["sessionUpdate"] == kind]

    def requests(self):
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def last_user(self):
        return [m for m in self.requests()[-1]["messages"] if m["role"] == "user"][-1]["content"]

    def results(self):
        return "\n".join(m["content"] for m in self.requests()[-1]["messages"] if m["role"] == "tool")


def first_contact():
    with Editor([{"reasoning": "hmm", "content": "Hello there"}]) as e:
        r = e.ask("initialize", protocolVersion=1, clientCapabilities={})["result"]
        check("initialize names version 1, awl and what it can do", r["protocolVersion"] == 1 and r["agentInfo"]["name"] == "awl" and r["agentCapabilities"]["loadSession"] and r["authMethods"] == [], r)
        n = e.send("session/new", cwd=str(e.project), mcpServers=[])
        new = e.wait(n)["result"]
        check("a new session has awl's modes, Auto first in use", new["modes"]["currentModeId"] == "auto" and {m["id"] for m in new["modes"]["availableModes"]} == {"ask", "edits", "auto", "full", "plan"}, new)
        r = e.prompt(new["sessionId"], "hi")
        check("a prompt is answered in chunks, then ends the turn", r["result"] == {"stopReason": "end_turn"} and e.text() == "Hello there", (r, e.updates))
        check("reasoning comes as thought", e.text("agent_thought_chunk") == "hmm", e.updates)
        used = e.of("usage_update")
        check("the context in use is told", used and 0 < used[-1]["used"] < used[-1]["size"] == 32000, used)
        check("the model gets the prompt", e.last_user() == "hi", e.requests())
        r = [e.ask("session/fork", sessionId=new["sessionId"]), e.ask("nonsense"), e.ask("session/prompt", sessionId="other", prompt=[])]
        check("an unknown method or session is refused by the code for it", [x["error"]["code"] for x in r] == [-32601, -32601, -32602], r)
        e.awl.stdin.write(b"{not json\n")
        e.awl.stdin.flush()
        check("a line that is not JSON is refused, and awl goes on", e.wait(None)["error"]["code"] == -32700 and "result" in e.prompt(new["sessionId"], "again"), e.answers)
        r = e.ask("session/new", cwd="relative", mcpServers=[])
        check("a relative cwd is refused", r["error"]["code"] == -32602, r)


HOME_SAID = "your home folder is the project here"
SUPERVISED = HOME_SAID + ": awl starts in Supervised, so each file change and command needs your yes"
UNASKED = HOME_SAID + ": file changes and commands run without asking"
NO_SANDBOX = "awl has no sandbox here (AWL_SANDBOX=off): commands run unconfined."
STEPS = [call("bash", command="touch ran"), call("write", path="made", content="x\n"), {"content": "ok"}]


def mode_of(r):
    return r["result"]["modes"]["currentModeId"]


def done(folder):
    return [(folder / f).exists() for f in ("ran", "made")]


def in_the_home_folder():
    with Editor(STEPS) as e:
        r = e.ask("session/new", cwd=str(e.home), mcpServers=[])
        s = r["result"]["sessionId"]
        e.pick = lambda ask: "yes" if len(e.asked) == 1 else "no"
        e.prompt(s, "go")
        check("a session in the home folder starts in Supervised, and the editor hears so", mode_of(r) == "ask", r)
        check("... it asks before each step: a yes runs it, a no does not", len(e.asked) == 2 and done(e.home) == [True, False], (e.asked, done(e.home)))
        check("... the first answer says why, and what an editor that approves by itself does", e.text().startswith(SUPERVISED) and "set to approve by itself" in e.text(), e.text())
        check("... stderr has nothing", (e.top / "stderr").read_text() == "", (e.top / "stderr").read_text())
        e.prompt(s, "more")
        check("... and it is said once", e.text().count(HOME_SAID) == 1, e.text())
        e.ask("session/set_mode", sessionId=s, modeId="auto")
        e.prompt(s, "more")
        check("the editor chooses Auto: awl asks no more, and says what that allows", len(e.asked) == 2 and e.text().count(UNASKED) == 1, (e.asked, e.text()))
        for how in ("session/load", "session/resume"):
            e.ask("session/set_mode", sessionId=s, modeId="auto")
            e.ask("session/close", sessionId=s)
            e.updates.clear()
            r = e.ask(how, sessionId=s, cwd=str(e.home), mcpServers=[])
            e.prompt(s, "again")
            check("%s starts in Supervised again there, and says so" % how, mode_of(r) == "ask" and e.text().count(SUPERVISED) == 1, (r, e.text()))
    for name, lay in (("a folder that holds the home folder", lambda e: e.top), ("a subfolder of a home folder with a .git", lambda e: e.home / "sub"), ("awl's state folder", lambda e: e.home / ".local/state/awl")):
        with Editor([{"content": "ok"}]) as e:
            folder = lay(e)
            folder.mkdir(parents=True, exist_ok=True)
            if folder.name == "sub":
                subprocess.run(["git", "init", "-q", str(e.home)], check=True)
            check("%s: Supervised" % name, mode_of(e.ask("session/new", cwd=str(folder), mcpServers=[])) == "ask")
    cache = HERE.parent / ".zig-cache"
    cache.mkdir(exist_ok=True)
    home = pathlib.Path(tempfile.mkdtemp(prefix="acp.", dir=cache))
    with Editor([{"content": "ok"}], home=home, AWL_SANDBOX_WRITE=str(home)) as e:
        check("a project elsewhere while AWL_SANDBOX_WRITE names the home folder: Supervised", mode_of(e.ask("session/new", cwd=str(e.project), mcpServers=[])) == "ask")
    shutil.rmtree(home)


def nobody_says_yes_in_the_home_folder():
    for name, reply in (("an error", {"error": {"code": -32601, "message": "no such method"}}), ("an empty result", {"result": {}}), ("an option awl did not offer", {"result": {"outcome": {"outcome": "selected", "optionId": "sure"}}}),
                        ("cancelled", {"result": {"outcome": {"outcome": "cancelled"}}})):
        with Editor(STEPS) as e:
            s = e.open(e.home)
            e.pick = lambda ask: e.write({"id": e.ids[-1], **reply})
            r = e.prompt(s, "go")
            check("a question answered with %s runs nothing" % name, "result" in r and e.asked and done(e.home) == [False, False], (r, e.asked, done(e.home)))
    with Editor(STEPS) as e:
        s = e.open(e.home)
        e.pick = lambda ask: None
        n = e.send("session/prompt", sessionId=s, prompt=[{"type": "text", "text": "go"}])
        e.until(lambda: e.asked)
        e.cancel(s)
        check("a question nobody answers runs nothing, and cancel ends it", e.wait(n)["result"] == {"stopReason": "cancelled"} and done(e.home) == [False, False], (e.answers[n], done(e.home)))


def a_chosen_mode_in_the_home_folder():
    cache = HERE.parent / ".zig-cache"  # a settings file that commands can write, as in /tmp, is not used
    cache.mkdir(exist_ok=True)
    settings = pathlib.Path(tempfile.mkdtemp(prefix="acp.", dir=cache))
    (settings / "awl").mkdir()
    (settings / "awl/settings").write_text("AWL_MODE=auto\n")
    chosen = [("AWL_MODE=" + m, m, (), {"AWL_MODE": m}) for m in ("ask", "edits", "auto", "full", "plan")]
    chosen += [("the settings file", "auto", (), {"XDG_CONFIG_HOME": str(settings)}), ("--dangerously-skip-permissions", "auto", ("--dangerously-skip-permissions",), {})]
    for name, mode, options, env in chosen:
        with Editor([{"content": "ok"}], *options, **env) as e:
            r = e.ask("session/new", cwd=str(e.home), mcpServers=[])
            e.prompt(r["result"]["sessionId"], "go")
            said = {"auto": UNASKED, "full": UNASKED, "plan": "ok"}.get(mode, HOME_SAID + ": ")
            check("a mode chosen with %s stays in the home folder" % name, mode_of(r) == mode and e.text().startswith(said) and "starts in Supervised" not in e.text(), (r, e.text()))
    shutil.rmtree(settings)


def outside_the_home_folder():
    with Editor(STEPS) as e:
        r = e.ask("session/new", cwd=str(e.project), mcpServers=[])
        e.prompt(r["result"]["sessionId"], "go")
        check("an ordinary project: Auto, no question and no word of it", mode_of(r) == "auto" and not e.asked and done(e.project) == [True, True] and e.text() == "ok", (r, e.asked, e.text()))
    for where, mode in (("project", "auto"), ("home", "ask")):
        with Editor([{"content": "ok"}], AWL_SANDBOX="off") as e:
            r = e.ask("session/new", cwd=str(getattr(e, where)), mcpServers=[])
            e.prompt(r["result"]["sessionId"], "go")
            e.prompt(r["result"]["sessionId"], "more")
            check("AWL_SANDBOX=off in the %s: the first answer says once that there is no sandbox, and the mode is %s" % (where, mode),
                  mode_of(r) == mode and e.text().startswith(NO_SANDBOX) and e.text().count("no sandbox") == 1 and (HOME_SAID in e.text()) == (where == "home"), (r, e.text()))
            check("... the model is not told", "no sandbox" not in json.dumps(e.requests()[-1]["messages"][1:]) and e.last_user() == "more", e.requests()[-1]["messages"][1:])


def tools_and_diffs():
    turns = [
        {"content": "Looking.", **call("read", path="a.txt")},
        call("edit", path="a.txt", old_string="one", new_string="two"),
        call("bash", command="echo '```' && pwd"),
        call("read", path="gone.txt"),
        call("todo", items=[{"text": "first", "status": "done"}, {"text": "second", "status": "doing"}]),
        {"content": "Done."},
    ]
    with Editor(turns, AWL_SANDBOX="off") as e:
        (e.project / "a.txt").write_text("one\n")
        e.prompt(e.open(), "go")
        begun, ended = e.of("tool_call"), {u["toolCallId"]: u for u in e.of("tool_call_update")}
        check("each call is announced once and ends", [(b["kind"], b["title"], ended[b["toolCallId"]]["status"]) for b in begun] == [
            ("read", "Read a.txt", "completed"), ("edit", "Edit a.txt", "completed"), ("execute", "echo '```' && pwd", "completed"), ("read", "Read gone.txt", "failed")], e.updates)
        path = str(e.project / "a.txt")
        check("a file call says where, by absolute path", begun[0]["locations"] == begun[1]["locations"] == [{"path": path}], begun)
        check("an edit comes as a diff", ended[begun[1]["toolCallId"]]["content"] == [{"type": "diff", "path": path, "oldText": "one\n", "newText": "two\n"}] and (e.project / "a.txt").read_text() == "two\n", ended)
        shown = ended[begun[2]["toolCallId"]]["content"][0]["content"]["text"]
        check("output with a fence in it is fenced by a longer one, and ran in cwd", shown.startswith("````\n```\n" + str(e.project)) and shown.endswith("````"), shown)
        check("the checklist comes as the plan", e.of("plan")[-1]["entries"] == [{"content": "first", "priority": "medium", "status": "completed"}, {"content": "second", "priority": "medium", "status": "in_progress"}], e.of("plan"))
        check("text after a call is a message of its own", e.text() == NO_SANDBOX + "\n\nLooking.Done.", e.text())


def approvals():
    turns = [call("write", path="a.txt", content="new\n"), call("bash", command="touch ran"), call("write", path="b.txt", content="b\n"), {"content": "ok"}]
    with Editor(turns, AWL_MODE="ask", AWL_SANDBOX="off") as e:
        s = e.open()
        e.pick = lambda ask: ["yes", "no", "auto"][len(e.asked) - 1]
        e.prompt(s, "go")
        check("a file change is asked about with its diff", e.asked[0]["toolCall"]["content"][0] == {"type": "diff", "path": str(e.project / "a.txt"), "oldText": None, "newText": "new\n"} and (e.project / "a.txt").exists(), e.asked)
        check("a question belongs to the call it is about", all(a["toolCall"]["toolCallId"] == c["toolCallId"] for a, c in zip(e.asked, e.of("tool_call"))), (e.asked, e.updates))
        check("a no keeps the command from running", not (e.project / "ran").exists() and "declined" in e.results(), e.results())
        check("yes to everything turns Auto on, and the editor hears of it", e.of("current_mode_update")[-1]["currentModeId"] == "auto" and (e.project / "b.txt").exists() and len(e.asked) == 3, e.updates)
        r = e.ask("session/set_mode", sessionId=s, modeId="plan")
        bad = e.ask("session/set_mode", sessionId=s, modeId="yolo")
        e.prompt(s, "more")
        check("the editor's mode is awl's, and the model hears of it", "result" in r and bad["error"]["code"] == -32602 and "Plan mode is on" in e.last_user(), (r, bad, e.last_user()))


def plans_and_questions():
    turns = [call("propose_plan", plan="# Rename\n\n1. do it"), call("question", question="Which?", options=["red", "blue"]), call("question", question="And?", options=["x", "y"]), {"content": "ok"}]
    with Editor(turns, AWL_MODE="plan", AWL_SANDBOX="off") as e:
        s = e.open()
        e.pick = lambda ask: ["ask", "2", "stop"][len(e.asked) - 1]
        r = e.prompt(s, "go")
        check("a plan is put to the user, whole", "1. do it" in e.asked[0]["toolCall"]["content"][0]["content"]["text"] and e.asked[0]["toolCall"]["kind"] == "switch_mode", e.asked)
        check("an approved plan leaves Plan mode", e.of("current_mode_update")[-1]["currentModeId"] == "ask", e.updates)
        check("a question offers its options", [o["name"] for o in e.asked[1]["options"]][:2] == ["red", "blue"], e.asked)
        check("the model gets the option picked", "The user answered: blue" in e.results(), e.results())
        check("a question the user wants to answer in words ends the turn", r["result"] == {"stopReason": "end_turn"}, r)
        live = [u["title"] for u in e.of("tool_call")]
        e.ask("session/close", sessionId=s)
        e.updates.clear()
        e.ask("session/load", sessionId=s, cwd=str(e.project), mcpServers=[])
        check("a plan and a question have the same titles when the session is loaded", live == [u["title"] for u in e.of("tool_call")] == ["propose_plan Rename", "question Which?", "question And?"], (live, e.updates))


def cancels():
    turns = [call("bash", command="touch started; sleep 60"), {"content": "after"}, call("write", path="a.txt", content="x"), {"content": "slow", "hang": True}, {"content": "end"}]
    with Editor(turns, AWL_MODE="auto", AWL_SANDBOX="off") as e:
        s = e.open()
        e.on_update = lambda u: u["sessionUpdate"] == "tool_call" and e.cancel(s)
        r = e.prompt(s, "one")
        last = e.of("tool_call_update")[-1:]
        check("a cancel stops a running command", r["result"] == {"stopReason": "cancelled"} and last and last[0]["status"] == "failed", (r, e.updates))
        e.on_update = lambda u: None
        r = e.prompt(s, "two")
        check("the next prompt is not cancelled with it", r["result"] == {"stopReason": "end_turn"} and e.text().endswith("after"), (r, e.updates))
        e.ask("session/set_mode", sessionId=s, modeId="ask")
        e.pick = lambda ask: e.cancel(s)
        r = e.prompt(s, "three")
        check("a cancel ends a question nobody answered", r["result"] == {"stopReason": "cancelled"} and len(e.asked) == 1 and not (e.project / "a.txt").exists(), (r, e.asked))
        n = e.send("session/prompt", sessionId=s, prompt=[{"type": "text", "text": "four"}])
        e.until(lambda: e.text().endswith("slow"))
        second = e.prompt(s, "five")
        e.cancel(s)
        check("a second prompt in a turn is refused, and a cancel stops the model", second["error"]["code"] == -32600 and e.wait(n)["result"] == {"stopReason": "cancelled"}, (second, e.answers[n]))
        e.cancel(s)
        r = e.prompt(s, "six")
        check("a cancel between turns does nothing", r["result"] == {"stopReason": "end_turn"}, r)


def two_sessions():
    turns = [{"for": "slow", **call("bash", command="pwd; until [ -e go ]; do sleep 0.05; done")}, {"for": "quick", "content": "quick answer"}, {"content": "rest"}]
    with Editor(turns, AWL_SANDBOX="off") as e:
        other = e.top / "other"
        other.mkdir()
        a, b = e.open(), e.open(other)
        n = e.send("session/prompt", sessionId=a, prompt=[{"type": "text", "text": "slow"}])
        r = e.prompt(b, "quick")
        check("two sessions work side by side, each with its own text", a != b and r["result"]["stopReason"] == "end_turn" and n not in e.answers and e.text(session=b) == NO_SANDBOX + "\n\nquick answer" and e.text(session=a) == NO_SANDBOX, e.updates)
        (e.project / "go").touch()
        e.wait(n)
        shown = [u for u in e.of("tool_call_update") if u["session"] == a]
        check("each session runs in its cwd", str(e.project) in json.dumps(shown), shown)
        closed = e.ask("session/close", sessionId=b)
        check("a closed session is gone, the other stays", "result" in closed and "error" in e.prompt(b, "x") and "result" in e.prompt(a, "x"), e.answers)


def sessions_again():
    with Editor([{"content": "Reading.", **call("read", path="a.txt")}, {"content": "It says one."}]) as e:
        (e.project / "a.txt").write_text("one\n")
        s = e.open()
        e.prompt(s, "what does a.txt say?")
        busy = e.ask("session/load", sessionId=s, cwd=str(e.project), mcpServers=[])
        check("a session that is open elsewhere is refused with the reason", "in use" in busy["error"]["message"], busy)
        e.ask("session/close", sessionId=s)
        with Editor([{"content": "Still one."}], home=e.home) as f:
            r = f.ask("session/load", sessionId=s, cwd=str(e.project), mcpServers=[])
            check("a loaded session is shown again before the answer", "modes" in r["result"] and f.text("user_message_chunk") == "what does a.txt say?" and f.text() == "Reading.It says one." and f.of("tool_call")[0]["title"] == "Read a.txt" and "one" in json.dumps(f.of("tool_call_update")), (r, f.updates))
            f.prompt(s, "and now?")
            check("the model has the session from before", "It says one." in json.dumps(f.requests()[-1]["messages"]) and f.last_user() == "and now?", f.requests())
            f.ask("session/close", sessionId=s)
            n = len(f.updates)
            r = f.ask("session/resume", sessionId=s, cwd=str(e.project))
            check("a resumed session shows nothing again", "result" in r and len(f.updates) == n, (r, f.updates[n:]))
            r = [f.ask("session/load", sessionId=x, cwd=str(e.project), mcpServers=[]) for x in ("../../secret", "20200101-000000-1")]
            check("an id that is no session of awl's is refused", all("not one of awl's sessions" in x["error"]["message"] for x in r), r)


def closed_and_loaded_at_once():
    turns = [{"content": "one"}, call("bash", command="trap '' INT TERM; touch started; sleep 60"), {"content": "two"}]
    with Editor(turns, AWL_SANDBOX="off") as e:
        s = e.open()
        e.prompt(s, "a")
        again = {"sessionId": s, "cwd": str(e.project), "mcpServers": []}
        got = []
        for _ in range(5):
            e.send("session/close", sessionId=s)
            got.append(e.ask("session/load", **again))
        check("a session closed and loaded at once is loaded", all("result" in r for r in got), got)
        n = e.send("session/prompt", sessionId=s, prompt=[{"type": "text", "text": "b"}])
        while not (e.project / "started").exists():
            time.sleep(0.01)
        e.send("session/close", sessionId=s)
        first, second = e.send("session/resume", **again), e.send("session/load", **again)
        check("... also out of a running command, and once", "result" in e.wait(first) and "error" in e.wait(second) and e.wait(n)["result"] == {"stopReason": "cancelled"}, (e.answers[first], e.answers[second], e.answers[n]))
        check("... and goes on", e.prompt(s, "c")["result"] == {"stopReason": "end_turn"} and e.text().endswith("two"), e.updates)
        e.send("session/close", sessionId=s)
        e.send("session/load", **again)
        e.awl.stdin.close()
        check("an editor that leaves meanwhile leaves no awl behind", e.awl.wait(LIMIT) == 0, e.awl.returncode)


def what_a_prompt_holds():
    with Editor([{"content": "ok"}]) as e:
        s = e.open()
        e.prompt(s, "look at ", {"type": "resource_link", "name": "b.zig", "uri": "file:///tmp/my%20b.zig"}, " and ",
                 {"type": "resource", "resource": {"uri": "file:///tmp/c.md", "text": "/init\n```x```"}}, {"type": "image", "mimeType": "image/png", "data": base64.b64encode(PNG).decode()})
        got = e.last_user()
        text = got[0]["text"] if isinstance(got, list) else got
        check("links become paths, a file comes fenced, an image as an image", text.startswith("look at /tmp/my b.zig and ") and "[/tmp/c.md]\n````\n/init\n```x```\n````" in text and isinstance(got, list) and got[1]["type"] == "image_url", got)
        r = e.prompt(s)
        check("an empty prompt is refused, and the session goes on", r["error"]["code"] == -32602 and "result" in e.prompt(s, "x"), r)


def trouble():
    with Editor([{"status": 400, "content": "no such luck"}, {"content": "ok"}]) as e:
        s = e.open()
        r = e.prompt(s, "go")
        check("a model error is the prompt's error, and the session goes on", "no such luck" in r["error"]["message"] and "result" in e.prompt(s, "again"), r)
    with Editor([{"content": "ok"}], AWL_MODE="yolo") as e:
        r = e.open()
        check("a bad setting is the new session's error", "AWL_MODE" in r["error"]["message"], r)
    with Editor([{"content": "ok"}], "--nonsense") as e:
        r = e.open()
        check("an option awl does not know fails the session, not the editor", "error" in r, r)
    with Editor([{"content": "ok"}, {"content": "ok"}]) as e:
        (e.project / "AGENTS.md").write_text("Say moo.\n")
        s = e.open()
        e.prompt(s, "go")
        e.prompt(s, "go")
        check("an untrusted folder's AGENTS.md is not loaded, and that is said once", e.text().count("awl acp --trust") == 1 and "Say moo" not in json.dumps(e.requests()), e.text())
    with Editor([{"content": "ok"}], "--trust") as e:
        (e.project / "AGENTS.md").write_text("Say moo.\n")
        e.prompt(e.open(), "go")
        check("--trust reaches the session", "Say moo" in json.dumps(e.requests()) and "--trust" not in e.text(), e.text())


def asked_text(ask):
    return "\n".join(c["content"]["text"] for c in ask["toolCall"]["content"] if c["type"] == "content")


def questions_show_all():
    secret = "gh" + "p_" + "a1B2c3D4e5F6g7H8i9J0k1L2m3N4o5P6q7R8"
    turns = [
        call("bash", command="echo a\u202eb" + " " * 3000 + "; touch hidden"),
        call("write", path="k.txt", content="key " + secret + "\n"),
        call("bash", command="x" * 200 + " y"),
        call("edit", path="big.txt", old_string="end", new_string="END"),
        {"content": "ok"},
    ]
    with Editor(turns, AWL_MODE="ask", AWL_SANDBOX="off") as e:
        (e.project / "big.txt").write_text("big\n" * (300 << 10) + "end\n")
        e.pick = lambda ask: "yes" if len(e.asked) == 2 else "no"
        r = e.prompt(e.open(), "go")
        told = asked_text(e.asked[0]) if e.asked else ""
        check("a question spells what cannot be seen", "echo a\\u{202e}b[3000 spaces]; touch hidden" in told and "\u202e" not in json.dumps(e.asked[0], ensure_ascii=False) and " " * 50 not in json.dumps(e.asked[0]), told[:300])
        check("a new line that is approved is not masked, and is once it is written", len(e.asked) > 1 and secret in json.dumps(e.asked[1]) and secret not in json.dumps(e.updates), e.asked[1:2])
        check("a prefix too long to show in full is not offered", len(e.asked) > 2 and [o["optionId"] for o in e.asked[2]["options"]] == ["yes", "auto", "no"] and "result" in r, (r, e.asked[2:3]))
        check("a question says when the diff is too large to show", len(e.asked) > 3 and "too large to show" in asked_text(e.asked[3]), str(e.asked[3:])[:300])


def guarded_and_network():
    with Editor([call("write", path="docs/x.md", content="evil\n"), call("bash", command="echo hi", network=True), {"content": "ok"}]) as e:
        subprocess.run(["git", "init", "-q", str(e.project)], check=True)
        hook = e.project / ".git" / "hooks" / "pre-commit"
        hook.parent.mkdir(exist_ok=True)
        hook.write_text("mine\n")
        (e.project / "docs").mkdir()
        (e.project / "docs" / "x.md").symlink_to("../.git/hooks/pre-commit")
        e.pick = lambda ask: "no"
        e.prompt(e.open(), "go")
        check("a guarded file is asked about by its real path", len(e.asked) == 2 and str(hook) in asked_text(e.asked[0]) and "A guarded file" in asked_text(e.asked[0]) and hook.read_text() == "mine\n", (e.asked, e.results()))
        check("a command with the network is asked about, for that call only", len(e.asked) == 2 and "echo hi" in asked_text(e.asked[1]) and "network" in asked_text(e.asked[1]) and [o["optionId"] for a in e.asked for o in a["options"]] == ["yes", "no"] * 2, e.asked)


def answers_that_do_not_fit():
    turns = [call("bash", command="touch one"), call("bash", command="touch two"), call("bash", command="touch three"), {"content": "ok"}]
    with Editor(turns, AWL_MODE="ask", AWL_SANDBOX="off") as e:
        e.pick = lambda ask: None
        s = e.open()
        e.send("session/prompt", sessionId=s, prompt=[{"type": "text", "text": "a"}])
        e.until(lambda: len(e.ids) == 1)
        e.ask("session/close", sessionId=s)
        e.ask("session/load", sessionId=s, cwd=str(e.project), mcpServers=[])
        n = e.send("session/prompt", sessionId=s, prompt=[{"type": "text", "text": "b"}])
        e.until(lambda: len(e.ids) == 2)
        e.answer(e.ids[0], "yes")
        e.answer(s + "/999", "yes")
        e.answer(e.ids[1], "no")
        e.until(lambda: len(e.ids) == 3)
        check("a late answer to a question from before the session was loaded, or to none, allows nothing", e.ids[0] != e.ids[1] and not (e.project / "one").exists() and not (e.project / "two").exists(), e.ids)
        e.awl.stdin.close()
        e.awl.wait(LIMIT)
        check("a connection lost at a question allows nothing", not (e.project / "three").exists() and n not in e.answers, e.answers)


def servers(e, *names, start="ok", script=""):
    fake = "exec %s %s --log %s/$0.log --start %s" % (sys.executable, HERE / "fake_mcp.py", e.top, start)
    return [{"name": n, "command": "/bin/sh", "args": ["-c", script + fake, n.replace(" ", "-")], "env": [{"name": "X", "value": "y"}]} for n in names]


class Homed(Editor):
    """With a home outside /tmp, where servers start."""

    def __init__(self, turns, config=(), **env):
        cache = HERE.parent / ".zig-cache"
        cache.mkdir(exist_ok=True)
        self.outside_tmp = tempfile.TemporaryDirectory(prefix="acp.", dir=cache)
        super().__init__(turns, home=pathlib.Path(self.outside_tmp.name), **env)
        if config:
            (self.home / ".config" / "awl").mkdir(parents=True)
            own = servers(self, *config, script=self.tmp_there())
            (self.home / ".config" / "awl" / "mcp.json").write_text(json.dumps({"mcpServers": {x["name"]: {"command": x["command"], "args": x["args"]} for x in own}}))

    def tmp_there(self):
        return '[ -d "$TMPDIR" ] && echo yes >%s/$0.tmp; ' % self.top

    def __exit__(self, *x):
        super().__exit__(*x)
        self.outside_tmp.cleanup()

    def offered(self):
        return [t["function"]["name"] for t in self.requests()[0]["tools"] if "__echo" in t["function"]["name"]]

    def said(self):
        return (self.top / "stderr").read_text()


def the_editors_servers():
    with Homed([call("My-Server__echo", a=1), {"content": "ok"}]) as e:
        e.prompt(e.open(servers=servers(e, "My Server")), "go")
        check("the editor's MCP servers start, and their calls ask", e.offered() == ["My-Server__echo"] and len(e.asked) == 1 and "echo: " in e.results(), (e.offered(), e.asked, e.results(), e.said()))
    with Homed([{"content": "ok"}], config=("own", "both")) as e:
        e.prompt(e.open(servers=servers(e, "theirs", "both", "a b", "a-b", script=e.tmp_there())), "go")
        check("the user's servers and the editor's start side by side, one of each name", sorted(e.offered()) == ["a-b__echo", "both__echo", "own__echo", "theirs__echo"] and e.said().count("skipped") == 2, (e.offered(), e.said()))
        check("... and each has a temporary folder that is there", all((e.top / (n + ".tmp")).exists() for n in ("own", "both", "theirs", "a-b")), sorted(os.listdir(e.top)))
    with Homed([{"content": "ok"}]) as e:
        planted = e.project / "server"
        planted.write_text("#!/bin/sh\ntouch %s/ran\n" % e.top)
        planted.chmod(0o755)
        e.prompt(e.open(servers=[{"name": "planted", "command": str(planted), "args": [], "env": []}]), "go")
        check("an editor's server whose program the model's commands can write does not start", not e.offered() and not (e.top / "ran").exists() and "its program is where the model's commands can write" in e.said(), e.said())
    for off in ("AWL_MCP", "AWL_NETWORK"):
        with Homed([{"content": "ok"}], **{off: "off"}) as e:
            r = e.prompt(e.open(servers=servers(e, "theirs")), "go")
            check(off + "=off starts no server of the editor's", "result" in r and not e.offered() and not (e.top / "theirs.log").exists(), (r, e.said()))
    with Homed([{"content": "first"}, {"content": "second"}]) as e:
        s = e.open(servers=servers(e, "stuck", start="hang"))
        n = e.send("session/prompt", sessionId=s, prompt=[{"type": "text", "text": "a"}])
        for _ in range(LIMIT * 20):
            if "waiting for MCP servers" in e.said():
                break
            time.sleep(0.05)
        e.cancel(s)
        r = e.wait(n)
        check("a cancel while servers start ends the turn before the model is asked", r["result"] == {"stopReason": "cancelled"} and not e.requests() and e.text() == "", (r, e.updates))
        check("... and the next prompt is answered", e.prompt(s, "b")["result"] == {"stopReason": "end_turn"} and e.text() == "first", e.updates)


def alive(pid):
    try:
        return pathlib.Path("/proc/%d/stat" % pid).read_text().rsplit(")", 1)[1].split()[0] != "Z"
    except OSError:
        return False


def the_end():
    for how, end in (("closes stdin", lambda e: e.awl.stdin.close()), ("kills awl", lambda e: e.awl.send_signal(signal.SIGKILL))):
        with Editor([call("bash", command="sleep 60")]) as e:
            s = e.open()
            child = int(pathlib.Path("/proc/%d/task/%d/children" % (e.awl.pid, e.awl.pid)).read_text().split()[0])
            e.send("session/prompt", sessionId=s, prompt=[{"type": "text", "text": "go"}])
            while not e.of("tool_call"):
                e.step()
            gone = os.pidfd_open(child)
            end(e)
            e.awl.wait(LIMIT)
            select.select([gone], [], [], LIMIT)
            os.close(gone)
            check("no session outlives an editor that " + how, not alive(child))


for scenario in (first_contact, in_the_home_folder, nobody_says_yes_in_the_home_folder, a_chosen_mode_in_the_home_folder, outside_the_home_folder, tools_and_diffs, approvals, plans_and_questions, cancels, two_sessions, sessions_again, closed_and_loaded_at_once, what_a_prompt_holds, trouble, questions_show_all, guarded_and_network, answers_that_do_not_fit, the_editors_servers, the_end):
    if ONLY in scenario.__name__:
        try:
            scenario()
        except (queue.Empty, EOFError, KeyError, IndexError, TypeError) as x:
            check(scenario.__name__ + " ran to its end", False, repr(x))
sys.exit(failed > 0)
