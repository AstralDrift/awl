#!/usr/bin/env python3
"""Offline test of proxy.py's hosted mode (OpenRouter) against tests/fake_sse.py. No network, no key.

  python3 arena/test_proxy.py [path/to/awl]
"""
import json
import os
import subprocess
import sys
import tempfile
import time
import urllib.request

ROOT = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(ROOT)
AWL = sys.argv[1] if len(sys.argv) > 1 else os.path.join(REPO, "zig-out/bin/awl")
fails = 0


def check(name, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + name + ("" if cond else f": {detail}"))
    fails += not cond


def start(cmd):
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE)
    return p, int(p.stdout.readline())


def record(out, run):
    """The newest proxy record of `run` (written after the reply is sent: wait for it)."""
    f = os.path.join(out, run + ".jsonl")
    for _ in range(100):
        if os.path.exists(f) and open(f).read().endswith("\n"):
            return [json.loads(l) for l in open(f)][-1]
        time.sleep(0.05)
    return {}


with tempfile.TemporaryDirectory() as w:
    script = os.path.join(w, "s.json")
    json.dump([{"status": 429, "content": "slow down"},
               {"reasoning": "hmm", "content": "ok there", "usage": {"prompt_tokens": 50, "completion_tokens": 5, "cost": 0.0012}},
               {"content": "awl ok"},
               {"reasoning": "deep " * 40, "content": "slow reply " * 60, "pace": 0.01, "usage": {"prompt_tokens": 9, "completion_tokens": 999}},
               {"content": "d ok", "usage": {"prompt_tokens": 7, "completion_tokens": 3}},
               {"tool_calls": [{"name": "glob", "arguments": {"pattern": "x" * 4000}}], "pace": 0.01},
               {"content": "r ok"},
               {"content": "resp ok"},
               {"content": "paid", "usage": {"prompt_tokens": 1, "completion_tokens": 1, "cost": 0.0012}}], open(script, "w"))
    keyf = os.path.join(w, "k")
    open(keyf, "w").write("sk-test\n")
    log, out = os.path.join(w, "up.jsonl"), os.path.join(w, "proxy")
    fake, fport = start([sys.executable, os.path.join(REPO, "tests/fake_sse.py"), script, "--log", log, "--comments", "1"])
    proxy, pport = start([sys.executable, os.path.join(ROOT, "proxy.py"), "--upstream", f"http://127.0.0.1:{fport}/api",
                          "--out", out, "--key-file", keyf, "--model", "vendor/model-x", "--ctx", "1234", "--provider", "P"])
    base = f"http://127.0.0.1:{pport}/run/r1"
    try:
        m = json.load(urllib.request.urlopen(base + "/v1/models"))
        check("models answered locally", m["data"] == [{"id": "vendor/model-x", "object": "model", "max_model_len": 1234}], m)

        body = json.dumps({"model": "whatever", "stream": True, "reasoning_effort": "medium", "include_reasoning": True,
                           "messages": [{"role": "user", "content": "hi"}]}).encode()
        req = urllib.request.Request(base + "/v1/chat/completions", body, {"Authorization": "Bearer dummy",
                                                                           "Content-Type": "application/json"})
        t0 = time.time()
        text = urllib.request.urlopen(req).read().decode()
        said = "".join(json.loads(l[5:])["choices"][0]["delta"].get("content", "") for l in text.splitlines()
                       if l.startswith("data: {") and json.loads(l[5:]).get("choices"))
        check("429 retried, then streamed", said == "ok there" and time.time() - t0 >= 1.5, said)
        check("comment lines passed through", ": OPENROUTER PROCESSING" in text)

        ups = [json.loads(l) for l in open(log)]
        u = ups[-1]
        check("path prefix", u["_path"] == "/api/v1/chat/completions", u["_path"])
        check("real key swapped in", u["_auth"] == "Bearer sk-test", u["_auth"])
        check("model forced", u["model"] == "vendor/model-x", u["model"])
        check("reasoning params dropped", "reasoning_effort" not in u and "include_reasoning" not in u, list(u))
        check("provider pinned", u.get("provider") == {"order": ["P"], "allow_fallbacks": False}, u.get("provider"))
        check("usage requested", u.get("stream_options") == {"include_usage": True}, u.get("stream_options"))
        check("no /models sent upstream", all(not x["_path"].endswith("/models") for x in ups))

        rec = record(out, "r1")
        check("record: tokens, cost, retries, reasoning",
              rec["prompt_tokens"] == 50 and rec["cost"] == 0.0012 and rec["retries"] == 1 and rec["reasoning_chars"] == 3, rec)

        env = dict(os.environ, AWL_URL=f"http://127.0.0.1:{pport}/run/r2", AWL_KEY="dummy",
                   XDG_STATE_HOME=os.path.join(w, "state"))
        r = subprocess.run([AWL, "-p", "hi"], capture_output=True, text=True, env=env, cwd=w, timeout=30)
        check("awl end to end through hosted proxy", r.returncode == 0 and r.stdout.strip() == "awl ok", r.stdout + r.stderr)
        sysmsg = [json.loads(l) for l in open(log)][-1]["messages"][0]["content"]
        check("sandbox outside any repo: no AGENTS.md in awl's system prompt", "AGENTS.md" not in sysmsg, sysmsg[-300:])

        # a reply the harness stops mid-stream (awl closes the socket past 16 calls / AWL_THINK_MAX / Ctrl-C): the usage
        # event never arrives, so the record counts the streamed text instead of 0 and marks it
        import socket
        c = socket.create_connection(("127.0.0.1", pport))
        b = json.dumps({"model": "m", "stream": True, "messages": [{"role": "user", "content": "x"}]}).encode()
        c.sendall(b"POST /run/r3/v1/chat/completions HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n" % len(b) + b)
        got = b""
        while b"slow" not in got:
            got += c.recv(4096)
        c.close()
        rec = record(out, "r3")
        check("cut reply: streamed tokens counted, marked as estimated and cut",
              rec.get("cut") is True and rec.get("completion_estimated") is True and 0 < rec["completion_tokens"] < 999 and rec["reasoning_chars"] > 0,
              rec)
        check("cut reply with no usage: its prompt estimated from the request's bytes",
              rec.get("prompt_estimated") is True and rec["prompt_tokens"] == rec["bytes_sent"] // 4 > 0, rec)

        # sweep.sh and tb.sh name a run HARNESS-RECIPE: the dots and dashes of a recipe id stay in the log's name,
        # and two runs whose names share a prefix keep separate logs
        dotted = "awl-m-2-mini.llamacpp.128k.rtx-4090-24gb"
        b = json.dumps({"model": "m", "max_tokens": 77, "messages": [{"role": "user", "content": "x"}]}).encode()
        urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{pport}/run/{dotted}/v1/chat/completions", b,
                                                      {"Content-Type": "application/json"})).read()
        rec = record(out, dotted)
        check("run named HARNESS-RECIPE: its own log, with what was sent", rec.get("prompt_tokens") == 7 and rec.get("sent") == {"max_tokens": 77}
              and not os.path.exists(os.path.join(out, "awl.jsonl")) and not os.path.exists(os.path.join(out, "awl-m.jsonl")), rec)

        # a reply stopped in the middle of a tool call: the call's name and the tail of its arguments are kept
        c = socket.create_connection(("127.0.0.1", pport))
        b = json.dumps({"model": "m", "stream": True, "messages": [{"role": "user", "content": "x"}]}).encode()
        c.sendall(b"POST /run/r4/v1/chat/completions HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n" % len(b) + b)
        got = b""
        while b"xxxxxxx" not in got:
            got += c.recv(4096)
        c.close()
        rec = record(out, "r4")
        cutf = os.path.join(out, "r4.cut.txt")
        kept = open(cutf).read() if os.path.exists(cutf) else ""
        check("cut tool call: name and argument tail saved", rec.get("cut") is True and kept.startswith("--- glob, ") and "xxxxxxx" in kept, (rec, kept[:80]))

        p2, port2 = start([sys.executable, os.path.join(ROOT, "proxy.py"), "--upstream", f"http://127.0.0.1:{fport}",
                           "--out", out, "--key-file", keyf, "--model", "m", "--ctx", "9", "--reasoning", "low",
                           "--set", "temperature=0.7,top_k=20", "--budget", "0.001"])
        try:
            req = urllib.request.Request(f"http://127.0.0.1:{port2}/v1/chat/completions", json.dumps(
                {"model": "m", "reasoning": {"effort": "high"}, "temperature": 0, "messages": [{"role": "user", "content": "x"}]}).encode(),
                {"Content-Type": "application/json", "Authorization": "Bearer harness-key"})
            urllib.request.urlopen(req).read()
            u = [json.loads(l) for l in open(log)][-1]
            check("--reasoning sets one effort for every request", u.get("reasoning_effort") == "low" and "reasoning" not in u, u)
            check("--set overrides the harness's sampling, as numbers", u.get("temperature") == 0.7 and u.get("top_k") == 20, u)
            rec = record(out, "none")
            check("record: the pinned fields as sent", rec.get("sent") == {"reasoning_effort": "low", "temperature": 0.7, "top_k": 20}, rec)
            # the Responses API (Harbor's OpenCode): the same effort, in that API's field
            r2 = urllib.request.Request(f"http://127.0.0.1:{port2}/run/oc/v1/responses", json.dumps(
                {"model": "other", "reasoning": {"effort": "high", "summary": "auto"}, "input": "x"}).encode(), {"Content-Type": "application/json"})
            urllib.request.urlopen(r2).read()
            u = [json.loads(l) for l in open(log)][-1]
            check("--reasoning and --model reach a Responses API request", u["_path"] == "/v1/responses" and u.get("model") == "m"
                  and u.get("reasoning") == {"effort": "low", "summary": "auto"} and "reasoning_effort" not in u, u)
            rec = record(out, "oc")
            check("record: Responses API request, pinned effort as sent", rec.get("sent", {}).get("reasoning") == {"effort": "low", "summary": "auto"}, rec)
            logged = "".join(open(os.path.join(out, f)).read() for f in os.listdir(out))
            check("no key or Authorization header in any proxy file", "sk-test" not in logged and "harness-key" not in logged and "uthorization" not in logged)
            # the script's next turn reports cost 0.0012 > budget 0.001; the one after must be refused
            try:
                urllib.request.urlopen(req).read()
                urllib.request.urlopen(req).read()
                check("--budget refuses requests once spent", False, "second request went through")
            except urllib.error.HTTPError as e:
                check("--budget refuses requests once spent", e.code == 402, e.code)
        finally:
            p2.kill()
    finally:
        proxy.kill()
        fake.kill()

# report.py: several results files of one tier, model and recipe are pooled; a mix is refused
with tempfile.TemporaryDirectory() as w:
    def results(name, recipe, ok):
        f = os.path.join(w, name)
        rows = [{"meta": True, "tier": "t1", "model": "m", "recipe": recipe}] + [
            {"harness": h, "task": "needle", "rep": 0, "success": ok, "why": "wrong", "wall_s": 1.0} for h in ("awl", "opencode-long")]
        open(f, "w").write("".join(json.dumps(r) + "\n" for r in rows))
        return f
    a, b, c = results("a.jsonl", "r1", True), results("b.jsonl", "r1", False), results("c.jsonl", "r2", True)
    rep = [sys.executable, os.path.join(ROOT, "report.py")]
    r = subprocess.run(rep + [a, b], capture_output=True, text=True)
    check("report: two files of one model pooled, long harness names keep their column",
          r.returncode == 0 and "a.jsonl, b.jsonl" in r.stdout and "needle                  1/2            1/2" in r.stdout, r.stdout + r.stderr)
    r = subprocess.run(rep + [a, c], capture_output=True, text=True)
    check("report: files of different recipes refused", r.returncode != 0 and "different tiers or models" in r.stderr, r.stdout + r.stderr)

print(f"test_proxy: {'all ok' if not fails else f'{fails} failed'}")
sys.exit(1 if fails else 0)
