#!/usr/bin/env python3
"""Offline checks for arena/atif.py: python3 arena/test_atif.py [SESSION.jsonl]

Edge cases from issue #111: missing results, invalid argument JSON, repeated
call ids, rewinds. Also compaction/reset, subagents, metrics, and a Harbor
trial logs dir. When Harbor is installed, the same trajectories go through
its ATIF validator. A session path, if given, is converted and validated too
(CI passes the copy tests/e2e.sh leaves).
"""
import asyncio
import json
import logging
import os
import re
import subprocess
import sys
import tempfile
import types
from pathlib import Path

try:
    from harbor.utils.trajectory_validator import TrajectoryValidator
except ImportError:
    TrajectoryValidator = None

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import atif  # noqa: E402

fails = 0
skips = 0


def check(name, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else f": {detail}"))
    fails += not cond


def skip(name):
    global skips
    print("skip " + name)
    skips += 1


def write_session(folder, name, lines):
    path = Path(folder) / name
    path.write_text("".join(json.dumps(x, separators=(",", ":")) + "\n" for x in lines), encoding="utf-8")
    return path


def rec(kind, t, **kw):
    o = {"awl": kind, "t": t}
    o.update(kw)
    return o


def validate(traj, label):
    if TrajectoryValidator is None:
        skip(f"Harbor ATIF validator ({label}): harbor is not installed")
        return
    v = TrajectoryValidator()
    ok = v.validate(traj)
    check(f"Harbor ATIF validator accepts {label}", ok, "; ".join(v.get_errors()[:8]))


def adapter_instruction(W):
    """harbor/awl_agent.py hands awl the exact instruction and keeps it off the wrapper shell's command line, which
    `pkill -f` with a word of the task would match. Harbor is stubbed; a script stands in for awl."""
    class Base:
        logger = logging.getLogger("awl")

        def __init_subclass__(cls, **kw):
            pass

        async def setup(self, environment):
            environment.installed = True

        async def exec_as_agent(self, environment, command, env=None):
            environment.env = env
            environment.run(command)

    stubs = {"harbor.agents.capabilities": ["AgentCapabilities"], "harbor.environments.base": ["BaseEnvironment"],
             "harbor.agents.installed.base": ["BaseInstalledAgent", "with_prompt_template"],
             "harbor.models.agent.context": ["AgentContext"], "harbor.models.trajectories": ["Trajectory"],
             "harbor.agents.installed.mini_swe_agent": ["MiniSweAgent"], "harbor.agents.installed.hermes": ["Hermes"],
             "harbor.agents.installed.pi": ["Pi"], "harbor.agents.installed.opencode": ["OpenCode"]}
    mods = {}
    for name, attrs in stubs.items():
        parts = name.split(".")
        for i in range(1, len(parts) + 1):
            mods.setdefault(".".join(parts[:i]), types.ModuleType(".".join(parts[:i])))
        for a in attrs:
            setattr(mods[name], a, Base)
    mods["harbor.agents.installed.base"].with_prompt_template = lambda fn: fn
    mods["harbor.agents.capabilities"].AgentCapabilities = dict
    root = Path(W) / "container"
    (root / "installed-agent").mkdir(parents=True)
    (root / "logs/agent").mkdir(parents=True)
    awl = root / "installed-agent/awl"
    awl.write_text(f"#!/bin/bash\ntr '\\0' ' ' </proc/$PPID/cmdline >{root}/wrapper\nprintf '%s|' \"$@\"\n")
    awl.chmod(0o755)

    class Env:
        async def upload_file(self, src, dst):
            subprocess.run(["cp", "-p", str(src), f"{root}{dst}"], check=True)

        def run(self, command):
            command = command.replace("/installed-agent/", f"{root}/installed-agent/").replace("/logs/", f"{root}/logs/")
            self.rc = subprocess.run(["bash", "-c", "set -o pipefail; " + command], capture_output=True).returncode

    saved, old = {k: sys.modules.get(k) for k in mods}, dict(os.environ)
    sys.modules.update(mods)
    os.environ.update(AWL_TB_URL="http://127.0.0.1:1", AWL_TB_MODEL="m")
    try:
        sys.path.insert(0, str(HERE / "harbor"))
        import awl_agent
        for label, text in (("quotes, $ and newlines at the end", "stop the-named-server 'a' \"b\" $HOME `id` \\n é\n\n"),
                            ("a leading dash", "-p the-named-server")):
            env = Env()
            asyncio.run(awl_agent.Awl().run(text, env, None))
            out = root / "logs/agent/answer.json"
            got = out.read_bytes() if out.exists() else b""
            check(f"Harbor adapter: awl gets the instruction byte for byte ({label})",
                  env.rc == 0 and f"|-p|{text}|".encode() in got, (env.rc, got))
            # text output cannot take back what it printed: a reply cut after its first words ended the trial
            check(f"Harbor adapter: awl runs with JSON output, so a reply that is cut can be asked for again ({label})",
                  got == f"--trust|--output-format|json|-p|{text}|".encode(), got)
            line = (root / "wrapper").read_text()
            check(f"Harbor adapter: the wrapper shell's command line has no instruction ({label})",
                  "installed-agent/awl" in line and "the-named-server" not in line, line)
        prompt = Path(W) / "prompt.txt"
        prompt.write_text("Rules é\n", encoding="utf-8")
        prompt.chmod(0o600)
        os.environ.update(AWL_SYSTEM=str(prompt), AWL_PLAN="on")
        env = Env()
        asyncio.run(awl_agent.Awl().run("go", env, None))
        check("Harbor adapter: names the mode Auto, so that a task in the home folder or in / runs", env.env["AWL_MODE"] == "auto" and env.env["AWL_SANDBOX"] == "off", env.env)
        copy = root / env.env["AWL_SYSTEM"].lstrip("/")
        check("Harbor adapter: the file AWL_SYSTEM names is copied into the container, and the setting names the copy",
              env.env["AWL_SYSTEM"] == "/installed-agent/system" and copy.read_bytes() == prompt.read_bytes()
              and copy.stat().st_mode & 0o777 == 0o644, env.env)
        check("Harbor adapter: AWL_PLAN reaches awl as other settings do", env.env.get("AWL_PLAN") == "on", env.env)
        for mode in ("ask", "edits", "auto", "full", "plan"):
            os.environ["AWL_MODE"] = mode
            env = Env()
            asyncio.run(awl_agent.Awl().run("go", env, None))
            check(f"Harbor adapter: AWL_MODE={mode} set on the host is kept", env.env["AWL_MODE"] == mode, env.env)
        del os.environ["AWL_MODE"]

        names = re.findall(r'"([^":]+):127', (HERE / "harbor/gateway-net.yaml.in").read_text())
        mapped = "127.0.0.1\tlocalhost\n" + "".join(f"127.0.0.1\t{n}\n" for n in names)

        def seen(cls, hosts):
            """egress.json as this agent's setup leaves it for a container with this /etc/hosts (None: it cannot be read)."""
            class Container:
                async def exec(self, command, user=None, timeout_sec=None):
                    if hosts is None:
                        raise RuntimeError("Command timed out")
                    return types.SimpleNamespace(stdout=hosts, stderr="", return_code=0)

            agent, env = cls(), Container()
            agent.logs_dir = Path(tempfile.mkdtemp(dir=W)) / "agent"
            asyncio.run(agent.setup(env))
            f = agent.logs_dir.parent / "egress.json"
            return env.installed, json.loads(f.read_text()) if f.exists() else None

        for cls in (awl_agent.Awl, awl_agent.MiniSweAgentFixed, awl_agent.HermesFixed, awl_agent.PiFixed, awl_agent.OpenCodeLocal):
            got = seen(cls, mapped)
            check(f"Harbor adapter: {cls.__name__} records the hosts its container maps",
                  "github.com" in names and got == (True, {"mapped": names, "not_mapped": []}), got)
        got = seen(awl_agent.Awl, mapped.replace("127.0.0.1\thf.co\n", "# 127.0.0.1 hf.co\n") + "140.82.112.3 x github.com\n")
        check("Harbor adapter: a name with no address or a second one is recorded as not mapped, and the setup goes on",
              got[0] and got[1]["not_mapped"] == ["github.com", "hf.co"] and len(got[1]["mapped"]) == len(names) - 2, got)
        logging.getLogger("awl").setLevel(logging.CRITICAL)
        check("Harbor adapter: a container that cannot be read leaves no record, and the setup goes on", seen(awl_agent.Awl, None) == (True, None))
    finally:
        sys.path.remove(str(HERE / "harbor"))
        os.environ.clear()
        os.environ.update(old)
        for k, v in saved.items():
            sys.modules.pop(k) if v is None else sys.modules.__setitem__(k, v)


def main():
    W = tempfile.mkdtemp(prefix="atif-")
    t0 = "2026-12-12T16:14:35.000Z"

    # --- a plain run: user, agent with tools, metrics, extra ---
    plain = write_session(W, "20261212-161435-1.jsonl", [
        {"awl": "0.3.0", "model": "m1", "cwd": "/proj"},
        rec("start", t0, how="new", version="0.3.0", commit="abc1234", model="m1", ui="print"),
        rec("prompt", "2026-12-12T16:14:35.100Z", by="user"),
        {"role": "user", "content": "run the tests"},
        rec("request", "2026-12-12T16:14:35.200Z", ms=1500, ttft_ms=400, model="m1",
            **{"in": 100, "out": 20, "cached": 80, "reasoning_tokens": 5}),
        {"role": "assistant", "content": "On it.", "reasoning_content": "need pytest",
         "tool_calls": [{"id": "c1", "type": "function",
                         "function": {"name": "bash", "arguments": "{\"command\":\"pytest -q\"}"}}]},
        rec("tool", "2026-12-12T16:14:37.000Z", ms=900, tool="bash", status="failed", exit=1, by="mode"),
        {"role": "tool", "tool_call_id": "c1", "content": "1 failed\n[exit 1]"},
        rec("request", "2026-12-12T16:14:38.000Z", ms=300, model="m1",
            **{"in": 120, "out": 8, "cached": 100}),
        {"role": "assistant", "content": "Done."},
        rec("end", "2026-12-12T16:14:38.400Z", outcome="done", ms=3400),
    ])
    traj = atif.convert_session(plain)
    check("plain: schema ATIF-v1.7 and agent awl",
          traj["schema_version"] == "ATIF-v1.7" and traj["agent"]["name"] == "awl"
          and traj["agent"]["version"] == "0.3.0" and traj["agent"]["model_name"] == "m1",
          traj["agent"])
    check("plain: commit in extra", traj["extra"].get("commit") == "abc1234", traj["extra"])
    check("plain: tool schemas include bash",
          any(t.get("function", {}).get("name") == "bash" for t in traj["agent"]["tool_definitions"]),
          [t.get("function", {}).get("name") for t in traj["agent"]["tool_definitions"]])
    sources = [s["source"] for s in traj["steps"]]
    check("plain: user then two agent steps", sources == ["user", "agent", "agent"], sources)
    a1 = traj["steps"][1]
    check("plain: reasoning, tool call id and parsed arguments",
          a1.get("reasoning_content") == "need pytest"
          and a1["tool_calls"][0]["tool_call_id"] == "c1"
          and a1["tool_calls"][0]["arguments"] == {"command": "pytest -q"},
          a1.get("tool_calls"))
    check("plain: observation matched to the call",
          a1["observation"]["results"][0]["source_call_id"] == "c1"
          and "1 failed" in a1["observation"]["results"][0]["content"],
          a1.get("observation"))
    check("plain: tool status and exit in extra",
          a1["tool_calls"][0]["extra"]["status"] == "failed" and a1["tool_calls"][0]["extra"]["exit"] == 1,
          a1["tool_calls"][0].get("extra"))
    check("plain: per-step metrics from the request record",
          a1["metrics"]["prompt_tokens"] == 100 and a1["metrics"]["completion_tokens"] == 20
          and a1["metrics"]["cached_tokens"] == 80
          and a1["metrics"]["extra"]["reasoning_tokens"] == 5
          and a1["metrics"]["extra"]["duration_ms"] == 1500,
          a1.get("metrics"))
    fm = traj["final_metrics"]
    check("plain: final totals and step count",
          fm["total_prompt_tokens"] == 220 and fm["total_completion_tokens"] == 28
          and fm["total_cached_tokens"] == 180 and fm["total_steps"] == 3, fm)
    check("plain: end outcome in extra", traj["extra"]["end"]["outcome"] == "done", traj["extra"].get("end"))
    validate(traj, "plain run")

    other = write_session(W, "20261212-161440-1b.jsonl", [
        {"awl": "0.3.0", "model": "m1", "cwd": "/proj"},
        rec("prompt", t0, by="user"),
        {"role": "user", "content": "again"},
        rec("request", t0, ms=10, model="m1", **{"in": 10, "out": 4, "cached": 0}),
        {"role": "assistant", "content": "call bash"},
        rec("text_call", t0, format="json", name="bash"),
        rec("end", t0, outcome="done", ms=20),
    ])
    ot = atif.convert_session(other)
    check("unmapped records: text_call sits in extra",
          (ot["extra"].get("other_records") or [{}])[0].get("awl") == "text_call",
          ot["extra"].get("other_records"))
    validate(ot, "unmapped records")

    # --- missing results: the second call has no tool message ---
    missing = write_session(W, "20261212-161500-2.jsonl", [
        {"awl": "0.3.0", "model": "m1", "cwd": "/proj"},
        rec("prompt", t0, by="user"),
        {"role": "user", "content": "two calls"},
        rec("request", t0, ms=10, model="m1", **{"in": 10, "out": 4, "cached": 0}),
        {"role": "assistant", "content": "",
         "tool_calls": [
             {"id": "a", "type": "function", "function": {"name": "bash", "arguments": "{\"command\":\"echo a\"}"}},
             {"id": "b", "type": "function", "function": {"name": "bash", "arguments": "{\"command\":\"echo b\"}"}},
         ]},
        rec("tool", t0, ms=5, tool="bash", status="ok", exit=0),
        {"role": "tool", "tool_call_id": "a", "content": "a"},
        rec("end", t0, outcome="cancelled", ms=20),
    ])
    mt = atif.convert_session(missing)
    step = mt["steps"][1]
    ids = [r["source_call_id"] for r in step["observation"]["results"]]
    check("missing results: only the call that has a result is observed", ids == ["a"], ids)
    check("missing results: the open call is named in extra",
          step.get("extra", {}).get("missing_results") == ["b"], step.get("extra"))
    check("missing results: later call keeps its own arguments",
          step["tool_calls"][1]["arguments"] == {"command": "echo b"}, step["tool_calls"][1])
    validate(mt, "missing results")

    # First call has no result; the second call's named result stays with the second call.
    gap = write_session(W, "20261212-161510-2b.jsonl", [
        {"awl": "0.3.0", "model": "m1", "cwd": "/proj"},
        rec("prompt", t0, by="user"),
        {"role": "user", "content": "gap"},
        rec("request", t0, ms=10, model="m1", **{"in": 10, "out": 4, "cached": 0}),
        {"role": "assistant", "content": "",
         "tool_calls": [
             {"id": "a", "type": "function", "function": {"name": "bash", "arguments": "{\"command\":\"echo a\"}"}},
             {"id": "b", "type": "function", "function": {"name": "bash", "arguments": "{\"command\":\"echo b\"}"}},
         ]},
        rec("tool", t0, ms=5, tool="bash", status="ok", exit=0),
        {"role": "tool", "tool_call_id": "b", "content": "b"},
        rec("end", t0, outcome="cancelled", ms=20),
    ])
    gt = atif.convert_session(gap)
    gstep = gt["steps"][1]
    gids = [r["source_call_id"] for r in gstep["observation"]["results"]]
    check("missing first result: the later named result stays with its call",
          gids == ["b"] and gstep["observation"]["results"][0]["content"] == "b", gids)
    check("missing first result: the open call is named in extra",
          gstep.get("extra", {}).get("missing_results") == ["a"], gstep.get("extra"))
    validate(gt, "missing first result")

    # --- records between two results of one reply; a third call, in the second session, has no result ---
    def call(i):
        return {"id": i, "type": "function", "function": {"name": "bash", "arguments": "{\"command\":\"echo\"}"}}

    for ids, gone in (("ab", None), ("abc", ["c"])):
        between = write_session(W, f"20261212-16152{len(ids)}-2c.jsonl", [
            {"awl": "0.3.0", "model": "m1", "cwd": "/proj"},
            rec("prompt", t0, by="user"),
            {"role": "user", "content": "calls"},
            rec("request", t0, ms=10, model="m1", **{"in": 10, "out": 4, "cached": 0}),
            {"role": "assistant", "content": "", "tool_calls": [call(i) for i in ids]},
            rec("tool", t0, ms=5, tool="bash", status="ok", exit=0),
            {"role": "tool", "tool_call_id": "a", "content": "a"},
            rec("job", t0, job=1, end="exited", exit=0),
            rec("mode", t0, mode="auto", by="approval"),
            rec("network", t0, network="on"),
            rec("approval", t0, ms=3, answer="yes", by="user", **{"for": "command"}),
            rec("tool", t0, ms=6, tool="bash", status="failed", exit=3),
            {"role": "tool", "tool_call_id": "b", "content": "b"},
            rec("job", t0, job=2, end="stopped"),
            rec("prompt", t0, by="steer"),
            {"role": "user", "content": "go on"},
            rec("request", t0, ms=20, model="m1", **{"in": 30, "out": 5, "cached": 0}),
            {"role": "assistant", "content": "", "tool_calls": [call("d")]},
            rec("tool", t0, ms=7, tool="bash", status="ok", exit=0),
            {"role": "tool", "tool_call_id": "d", "content": "d"},
            rec("request", t0, ms=30, model="m1", **{"in": 40, "out": 6, "cached": 0}),
            {"role": "assistant", "content": "Done."},
            rec("end", t0, outcome="done", ms=50),
        ])
        it = atif.convert_session(between)
        istep, label = it["steps"][1], f"records between results, {len(ids)} calls"
        check(f"{label}: both results are kept, only a call without one is missing",
              [(r["source_call_id"], r["content"]) for r in istep["observation"]["results"]] == [("a", "a"), ("b", "b")]
              and istep.get("extra", {}).get("missing_results") == gone, istep)
        b = istep["tool_calls"][1].get("extra", {})
        check(f"{label}: the later result has its own tool record and approval",
              b.get("exit") == 3 and [a["for"] for a in b.get("approvals", [])] == ["command"], b)
        ex = it["extra"]
        check(f"{label}: each record is in extra once",
              [r.get("job") for r in ex.get("other_records", [])] == [1, 2]
              and [len(ex.get(k, [])) for k in ("modes", "networks", "approvals")] == [1, 1, 1], ex)
        check(f"{label}: a prompt or request record after the last result belongs to the next step",
              it["steps"][2].get("extra") == {"by": "steer"}
              and [s["metrics"]["prompt_tokens"] for s in it["steps"] if s["source"] == "agent"] == [10, 30, 40], it["steps"])
        validate(it, label)

    # --- invalid argument JSON ---
    badargs = write_session(W, "20261212-161600-3.jsonl", [
        {"awl": "0.3.0", "model": "m1", "cwd": "/proj"},
        rec("prompt", t0, by="user"),
        {"role": "user", "content": "bad json"},
        rec("request", t0, ms=10, model="m1", **{"in": 10, "out": 4, "cached": 0}),
        {"role": "assistant", "content": "",
         "tool_calls": [{"id": "x", "type": "function",
                         "function": {"name": "bash", "arguments": "{not json"}}]},
        rec("tool", t0, ms=1, tool="bash", status="invalid"),
        {"role": "tool", "tool_call_id": "x", "content": "invalid arguments for bash"},
        rec("end", t0, outcome="done", ms=20),
    ])
    bt = atif.convert_session(badargs)
    tc = bt["steps"][1]["tool_calls"][0]
    check("invalid argument JSON: arguments is an empty object", tc["arguments"] == {}, tc)
    check("invalid argument JSON: the raw string is kept in extra",
          tc.get("extra", {}).get("arguments_raw") == "{not json", tc.get("extra"))
    validate(bt, "invalid argument JSON")

    # --- repeated call ids across turns ---
    repeat = write_session(W, "20261212-161700-4.jsonl", [
        {"awl": "0.3.0", "model": "m1", "cwd": "/proj"},
        rec("prompt", t0, by="user"),
        {"role": "user", "content": "twice"},
        rec("request", t0, ms=10, model="m1", **{"in": 10, "out": 4, "cached": 0}),
        {"role": "assistant", "content": "",
         "tool_calls": [{"id": "call_0", "type": "function",
                         "function": {"name": "bash", "arguments": "{\"command\":\"echo one\"}"}}]},
        rec("tool", t0, ms=1, tool="bash", status="ok", exit=0),
        {"role": "tool", "tool_call_id": "call_0", "content": "one"},
        rec("request", t0, ms=10, model="m1", **{"in": 12, "out": 4, "cached": 0}),
        {"role": "assistant", "content": "",
         "tool_calls": [{"id": "call_0", "type": "function",
                         "function": {"name": "bash", "arguments": "{\"command\":\"echo two\"}"}}]},
        rec("tool", t0, ms=1, tool="bash", status="ok", exit=0),
        {"role": "tool", "tool_call_id": "call_0", "content": "two"},
        rec("end", t0, outcome="done", ms=40),
    ])
    rt = atif.convert_session(repeat)
    r1 = rt["steps"][1]["observation"]["results"][0]["content"]
    r2 = rt["steps"][2]["observation"]["results"][0]["content"]
    check("repeated call ids: each turn keeps its own result", r1 == "one" and r2 == "two", (r1, r2))
    validate(rt, "repeated call ids")

    # --- rewind: copied messages stay, marked copied ---
    rewind = write_session(W, "20261212-161800-5.jsonl", [
        {"awl": "0.3.0", "model": "m1", "cwd": "/proj", "from": ["20261212-161435-1.jsonl"]},
        rec("prompt", t0, by="user"),
        {"role": "user", "content": "first"},
        rec("request", t0, ms=10, model="m1", **{"in": 10, "out": 4, "cached": 0}),
        {"role": "assistant", "content": "copied reply"},
        rec("start", "2026-12-12T16:18:00.000Z", how="rewind", version="0.3.0", commit="abc1234", model="m1"),
        rec("prompt", "2026-12-12T16:18:01.000Z", by="user"),
        {"role": "user", "content": "after rewind"},
        rec("request", "2026-12-12T16:18:01.100Z", ms=10, model="m1", **{"in": 11, "out": 3, "cached": 0}),
        {"role": "assistant", "content": "new reply"},
        rec("end", "2026-12-12T16:18:02.000Z", outcome="done", ms=1000),
    ])
    wt = atif.convert_session(rewind)
    copied = [s.get("is_copied_context") for s in wt["steps"]]
    check("rewind: every message line is kept",
          [s["message"] for s in wt["steps"]] == ["first", "copied reply", "after rewind", "new reply"],
          [s["message"] for s in wt["steps"]])
    check("rewind: copied steps are marked is_copied_context",
          copied == [True, True, None, None], copied)
    check("rewind: from list is in extra",
          wt["extra"].get("from") == ["20261212-161435-1.jsonl"], wt["extra"].get("from"))
    validate(wt, "rewind")

    # --- compact / reset keeps every message and marks the reset ---
    reset = write_session(W, "20261212-161900-6.jsonl", [
        {"awl": "0.3.0", "model": "m1", "cwd": "/proj"},
        rec("prompt", t0, by="user"),
        {"role": "user", "content": "long task"},
        rec("request", t0, ms=10, model="m1", **{"in": 10, "out": 4, "cached": 0}),
        {"role": "assistant", "content": "working"},
        rec("context", t0, action="reset", dropped=4, tokens=200),
        rec("prompt", t0, by="awl"),
        {"role": "user", "content": "[Context reset: earlier work is in the view.]"},
        rec("request", t0, ms=10, model="m1", **{"in": 8, "out": 3, "cached": 0}),
        {"role": "assistant", "content": "continued"},
        rec("end", t0, outcome="done", ms=50),
    ])
    zt = atif.convert_session(reset)
    msgs = [s["message"] for s in zt["steps"]]
    check("reset: every message line is kept",
          msgs == ["long task", "working", "[Context reset: earlier work is in the view.]", "continued"],
          msgs)
    marked = [s for s in zt["steps"] if (s.get("extra") or {}).get("context", {}).get("action") == "reset"]
    check("reset: the reset point is marked in extra",
          len(marked) == 1 and marked[0]["message"].startswith("[Context reset:"),
          [(s["message"], s.get("extra")) for s in zt["steps"]])
    check("reset: context records also sit on the root extra",
          zt["extra"]["context"][0]["action"] == "reset", zt["extra"].get("context"))
    validate(zt, "reset")

    # --- subagent embedded with its own trajectory_id ---
    parent = write_session(W, "20261212-162000-7.jsonl", [
        {"awl": "0.3.0", "model": "m1", "cwd": "/proj"},
        rec("prompt", t0, by="user"),
        {"role": "user", "content": "delegate"},
        rec("request", t0, ms=10, model="m1", **{"in": 10, "out": 4, "cached": 0}),
        {"role": "assistant", "content": "",
         "tool_calls": [{"id": "ag", "type": "function",
                         "function": {"name": "agent", "arguments": "{\"prompt\":\"look\"}"}}]},
        rec("tool", t0, ms=50, tool="agent", status="ok"),
        {"role": "tool", "tool_call_id": "ag", "content": "sub answer"},
        rec("end", t0, outcome="done", ms=80),
    ])
    write_session(W, "20261212-162000-7_1.jsonl", [
        {"awl": "0.3.0", "model": "m1", "parent": str(parent), "cwd": "/proj"},
        rec("prompt", t0, by="user"),
        {"role": "user", "content": "look"},
        rec("request", t0, ms=10, model="m1", **{"in": 50, "out": 6, "cached": 0}),
        {"role": "assistant", "content": "sub answer"},
        rec("end", t0, outcome="done", ms=40),
    ])
    st = atif.convert_session(parent)
    subs = st.get("subagent_trajectories") or []
    check("subagent: embedded with its own trajectory_id",
          len(subs) == 1 and subs[0]["trajectory_id"] == "20261212-162000-7_1"
          and subs[0]["steps"][-1]["message"] == "sub answer",
          subs[0]["trajectory_id"] if subs else None)
    ref = st["steps"][1]["observation"]["results"][0].get("subagent_trajectory_ref")
    check("subagent: the agent call points at the embedded trajectory",
          ref and ref[0]["trajectory_id"] == "20261212-162000-7_1", ref)
    check("subagent: child tool schemas omit the agent tool",
          all(t.get("function", {}).get("name") != "agent" for t in subs[0]["agent"]["tool_definitions"]),
          [t.get("function", {}).get("name") for t in subs[0]["agent"]["tool_definitions"]])
    u = atif.usage_of(st)
    check("subagent: usage counts parent and child tokens",
          u["n_input_tokens"] == 60 and u["n_output_tokens"] == 10, u)
    validate(st, "subagent")

    # --- Harbor logs dir layout ---
    logs = Path(W) / "trial" / "agent"
    sess = logs / "state" / "awl" / "sessions"
    sess.mkdir(parents=True)
    dest = sess / plain.name
    dest.write_text(plain.read_text(encoding="utf-8"), encoding="utf-8")
    lt = atif.convert_logs_dir(logs)
    check("logs dir: finds the parent session under state/awl/sessions",
          lt is not None and lt["session_id"] == plain.stem, None if lt is None else lt.get("session_id"))
    if lt:
        validate(lt, "logs dir")

    # Harbor live sync extracts session jsonl into logs_dir/sessions.
    streamed = Path(W) / "stream" / "sessions"
    streamed.mkdir(parents=True)
    (streamed / plain.name).write_text(plain.read_text(encoding="utf-8"), encoding="utf-8")
    st_logs = atif.convert_logs_dir(Path(W) / "stream")
    check("logs dir: finds a session under sessions/ (Harbor live sync)",
          st_logs is not None and st_logs["session_id"] == plain.stem,
          None if st_logs is None else st_logs.get("session_id"))
    if st_logs:
        validate(st_logs, "streamed sessions dir")

    # Proxy cost: a jsonl with a cost field beside the trial, not the session file.
    cost_dir = Path(W) / "trial-cost" / "agent"
    cost_dir.mkdir(parents=True)
    (cost_dir.parent / "proxy.jsonl").write_text(
        json.dumps({"prompt_tokens": 1, "cost": 0.01}) + "\n"
        + json.dumps({"prompt_tokens": 2, "cost": 0.02}) + "\n",
        encoding="utf-8")
    check("proxy cost: sums cost lines on the trial dir",
          atif.proxy_cost(cost_dir) == 0.03, atif.proxy_cost(cost_dir))
    check("proxy cost: a session file with no cost field adds nothing",
          atif.proxy_cost(logs) is None, atif.proxy_cost(logs))

    adapter_instruction(W)

    # --- optional real session from e2e ---
    extra = sys.argv[1] if len(sys.argv) > 1 else os.environ.get("AWL_ATIF_SESSION")
    if extra:
        et = atif.convert_session(extra)
        check("e2e session: it has a user step, and an agent step with a message or a tool call",
              any(s["source"] == "user" for s in et["steps"])
              and any(s["source"] == "agent" and (s["message"] or s.get("tool_calls")) for s in et["steps"]), et["steps"])
        validate(et, "e2e session")
    else:
        skip("e2e session conversion: no session path given")

    print(f"atif: {fails} failed, {skips} skipped")
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
