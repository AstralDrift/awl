#!/usr/bin/env python3
"""Offline checks for arena/paths.py: python3 arena/test_paths.py

The fixtures in arena/fixtures/paths match the five LOG examples named in issue #119,
plus a control session, duplicate edit/fetch/search, and refusal workarounds.
This test does not read saved overnight sessions: those files are not in the repository.
"""
import json
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
FIX = os.path.join(HERE, "fixtures", "paths")
sys.path.insert(0, HERE)
import paths  # noqa: E402

fails = 0


def check(name, cond):
    global fails
    print(("ok   " if cond else "FAIL ") + name)
    fails += not cond


def run_cli(args):
    return subprocess.run(
        [sys.executable, os.path.join(HERE, "paths.py"), *args],
        capture_output=True,
        text=True,
    )


# --- unit: command patterns ---
check("cat of one file is a read duplicate", "read" in paths.dup_kinds("cat -A src/parser.py"))
check("head of one file is a read duplicate", "read" in paths.dup_kinds("head -n 20 README.md"))
check("sed -n is a read duplicate", "read" in paths.dup_kinds("sed -n '1,40p' src/a.py"))
check("cat with no file is not a read duplicate", "read" not in paths.dup_kinds("make test 2>&1 | cat"))
check("sed -i is an edit duplicate", "edit" in paths.dup_kinds("sed -i 's/a/b/' src/app.py"))
check("perl -pi is an edit duplicate", "edit" in paths.dup_kinds("perl -pi -e 's/a/b/' x.py"))
check("python -c write is an edit duplicate", "edit" in paths.dup_kinds("python3 -c \"open('a.py','w').write('x')\""))
check("curl is a fetch duplicate", "fetch" in paths.dup_kinds("curl -s https://example.com"))
check("wget is a fetch duplicate", "fetch" in paths.dup_kinds("wget -q https://example.com/x"))
check("trailing & is a background duplicate", "bg" in paths.dup_kinds("python3 -m http.server 8766 &"))
check("nohup is a background duplicate", "bg" in paths.dup_kinds("nohup python3 -m http.server 9000 >/tmp/s.log 2>&1 &"))
check("setsid is a background duplicate", "bg" in paths.dup_kinds("setsid sleep 30"))
check("&& is not a background duplicate", "bg" not in paths.dup_kinds("make test && ./a.out"))
check("2>&1 is not a background duplicate", "bg" not in paths.dup_kinds("make test 2>&1"))
check("grep -rn is a search flood", "search" in paths.dup_kinds("grep -rn TODO src"))
check("find is a search flood", "search" in paths.dup_kinds("find . -name '*.py'"))
check("plain grep of one name is not grep -r", "search" not in paths.dup_kinds("grep -n Allocator std.zig"))

check("shape replaces paths and numbers", paths.shape_of("python3 /tmp/smoke.sh") == "python3 PATH")
check(
    "shape of a screenshot command",
    paths.shape_of("chromium --headless --screenshot=/tmp/bear-3.png file:///tmp/bears.html")
    == "chromium --headless --screenshot=PATH file:PATH",
)
check("arena cwd yields the task name", paths.task_of("/tmp/awl-arena/t/awl-refactor-0", "x.jsonl") == "refactor")
check("hyphenated task names survive", paths.task_of("/tmp/awl-arena/t/awl-feature-cli-1", "x.jsonl") == "feature-cli")

check("an awl-plan run of a task is that task, not plan-TASK", paths.split_run("/tmp/awl-arena/t/awl-plan-flaky-2") == ("awl-plan", "flaky", 2))
check("a folder that is no arena workdir has no harness", paths.split_run("/home/me/my-project-2") == ("", "", None)
      and paths.task_of("/home/me/my-project-2", "x.jsonl") == "my-project")
adapters = {f[:-3] for f in os.listdir(os.path.join(HERE, "adapters")) if f.endswith(".sh")} - {"common"}
check("every adapter's runs are read", all(paths.split_run(f"/t/{h}-feature-cli-0") == (h, "feature-cli", 0) for h in adapters))

# --- an AWL_PLAN step's record belongs to the call before it and moves no later one ---
with tempfile.TemporaryDirectory() as d:
    def tool(status, **more):
        return {"awl": "tool", "tool": "bash", "status": status, **more}

    def call(i, cmd):
        return {"role": "assistant", "tool_calls": [{"id": i, "function": {"name": "bash", "arguments": json.dumps({"command": cmd})}}]}

    lines = [{"awl": "0.4", "model": "m", "cwd": "/tmp/awl-arena/t/awl-plan-flaky-0"},
             call("a", "make"), tool("ok", id="a"), {"role": "tool", "tool_call_id": "a", "content": "built"}, tool("failed", then=1), tool("ok", then=2),
             call("b", "curl x"), tool("refused", id="b", by="sandbox"), {"role": "tool", "tool_call_id": "b", "content": "no network"},
             call("c", "ls"), tool("ok", id="c"), {"role": "tool", "tool_call_id": "c", "content": "a"}]
    f = os.path.join(d, "plan.jsonl")
    open(f, "w").write("".join(json.dumps(ln) + "\n" for ln in lines))
    got = [(c["command"], c["status"], c["by"]) for c in paths.load_session(f)["calls"]]
    check("planned steps do not shift the status of later calls",
          got == [("make", "ok", None), ("curl x", "refused", "sandbox"), ("ls", "ok", None)])

# --- fixtures load ---
cata = paths.load_session(os.path.join(FIX, "known-cata-loops.jsonl"))
check("fixture meta cwd is kept (meta line is not a record)", cata["cwd"].endswith("awl-refactor-0"))
check("fixture task is refactor", cata["task"] == "refactor")
check("fixture model is nanbeige", cata["model"] == "nanbeige-4.3-33b")
check("cat -A fixture has 12 bash calls", len(cata["calls"]) == 12)

ctrl = paths.load_session(os.path.join(FIX, "control-uses-tools.jsonl"))
ctrl_bash = [c["command"] for c in ctrl["calls"] if c["tool"] == "bash"]
check("control uses the read tool", any(c["tool"] == "read" for c in ctrl["calls"]))
check("control bash is make test, not a duplicate tool", ctrl_bash == ["make test"] and paths.dup_kinds("make test") == [])

# --- report over the fixture folder ---
files = paths.session_files([FIX])
sessions = [paths.load_session(f) for f in files]
rep = paths.analyze(sessions)

known = {k["id"]: k for k in rep["known"]}
check("known: cat -A loops", known["cata"]["found"] and any("known-cata-loops.jsonl" in str(c) for c in known["cata"]["cites"]))
check("known: /tmp smoke script", known["smoke"]["found"] and any("known-smoke-script" in str(c) for c in known["smoke"]["cites"]))
check("known: gummy Chromium screenshots", known["gummy"]["found"] and any("known-gummy-screenshots.jsonl" in str(c) for c in known["gummy"]["cites"]))
check("known: zigport one-name lookups", known["zigport"]["found"] and any("known-zigport-lookups.jsonl" in str(c) for c in known["zigport"]["cites"]))
check("known: cmd & server", known["bg"]["found"] and any("known-cmd-bg-server.jsonl" in str(c) for c in known["bg"]["cites"]))

check("dup read counts the cat -A loop", rep["dup"]["read"]["hits"] >= 12)
check("dup edit counts sed -i and python write", rep["dup"]["edit"]["hits"] >= 2)
check("dup fetch counts curl and wget", rep["dup"]["fetch"]["hits"] >= 2)
check("dup search counts grep -rn and find", rep["dup"]["search"]["hits"] >= 2)
check("counts per model include nanbeige cat loops", rep["per_model"]["nanbeige-4.3-33b"]["read"] >= 12)

smoke_shapes = [r for r in rep["repeated"] if "python3 PATH" == r["shape"]]
check("smoke script shape is in 3 runs", smoke_shapes and smoke_shapes[0]["runs"] >= 3)
check(
    "smoke script shape names the tasks",
    smoke_shapes and set(smoke_shapes[0]["tasks"]) >= {"refactor", "feature-cli", "wrongfix"},
)
check("gummy screenshots repeat inside one run", any("chrom" in w["shape"] and w["n"] >= 5 for w in rep["within"]))
check("zigport run is a search flood", any(g["file"] == "known-zigport-lookups.jsonl" and g["n"] >= 8 for g in rep["grep_floods"]))

check("sandbox refusal then a write workaround", any(w["file"] == "refusal-workaround.jsonl" and w["by"] == "sandbox" for w in rep["workarounds"]))
check("no_terminal refusal then curl", any(w["file"] == "refusal-no-terminal.jsonl" and w["by"] == "no_terminal" for w in rep["workarounds"]))
check("mode refusal then sed -i", any(w["file"] == "refusal-mode.jsonl" and w["by"] == "mode" for w in rep["workarounds"]))

bg_pave = next((p for p in rep["pave"] if p["path"] == "bg"), {"tasks": [], "models": []})
check("paving bg names 3 tasks", len(bg_pave["tasks"]) >= 3)
check("paving bg names 2 models", len(bg_pave["models"]) >= 2)

# control session must not add duplicate-tool hits
ctrl_row = next(r for r in rep["per_run"] if r["file"] == "control-uses-tools.jsonl")
check("control run has no duplicate-tool hits", all(ctrl_row[k] == 0 for k, _ in paths.DUP_KINDS))

# --- CLI ---
cli = run_cli([FIX])
check("CLI exits 0 on the fixture folder", cli.returncode == 0)
check("CLI prints the five known examples as found", cli.stdout.count("found    ") >= 5 and "missing" not in cli.stdout.split("known five")[-1].split("top ")[0])
check("CLI report starts with the session count", cli.stdout.startswith("desire paths:"))

js = run_cli([FIX, "--json"])
check("CLI --json exits 0", js.returncode == 0)
payload = json.loads(js.stdout)
check("CLI --json reports all five known examples", all(k["found"] for k in payload["known"]))

missing = run_cli(["/no/such/sessions.jsonl"])
check("CLI rejects a missing path", missing.returncode != 0)

help_ = run_cli([])
check("CLI with no args prints usage", help_.returncode != 0 and "arena/paths.py" in (help_.stderr + help_.stdout))

# old session with no records: status read off the result text
old = os.path.join(HERE, "fixtures", "paths", "old-no-records.jsonl")
# written beside the others only if missing; the committed file is the source of truth
check("old session fixture exists", os.path.isfile(old))
if os.path.isfile(old):
    old_s = paths.load_session(old)
    old_rep = paths.analyze([old_s] + [paths.load_session(os.path.join(FIX, "refusal-workaround.jsonl"))])
    check(
        "old session: no_terminal inferred from the result",
        any(w["file"] == "old-no-records.jsonl" and w["by"] == "no_terminal" for w in old_rep["workarounds"]),
    )

sys.exit(1 if fails else 0)
