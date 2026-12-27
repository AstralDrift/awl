#!/usr/bin/env python3
"""Offline test of proxy.py's hosted mode (OpenRouter) against tests/fake_sse.py. No network, no key.

  python3 arena/test_proxy.py [path/to/awl]
"""
import http.client
import json
import os
import shutil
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
    """The newest proxy record of `run` (a client that leaves early is ahead of it: wait for it)."""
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
            n = len(open(log).readlines())
            try:
                code = urllib.request.urlopen(r2).status
            except urllib.error.HTTPError as e:
                code = e.code
            check("--budget refuses a Responses API request too, and nothing goes upstream",
                  code == 402 and len(open(log).readlines()) == n, (code, len(open(log).readlines()) - n))
        finally:
            p2.kill()
    finally:
        proxy.kill()
        fake.kill()

# awl-or.sh, in a tree with stand-ins for the proxy and awl: the effort awl sends has to get through the proxy
with tempfile.TemporaryDirectory() as w:
    for d in ("arena", "zig-out/bin", ".local/state/awl-arena"):
        os.makedirs(os.path.join(w, d))
    shutil.copy(os.path.join(ROOT, "awl-or.sh"), os.path.join(w, "arena"))
    open(os.path.join(w, ".local/state/awl-arena/openrouter.key"), "w").write("sk-test\n")
    open(os.path.join(w, "arena/proxy.py"), "w").write(
        "import sys, time\nopen(sys.argv[0] + '.args', 'w').write('\\n'.join(sys.argv[1:]))\nprint(4321, flush=True)\ntime.sleep(30)\n")
    open(os.path.join(w, "zig-out/bin/awl"), "w").write('#!/bin/sh\necho "$AWL_REASONING $AWL_URL $*"\n')
    os.chmod(os.path.join(w, "zig-out/bin/awl"), 0o755)
    env = {k: v for k, v in os.environ.items() if k != "AWL_REASONING"}
    said = [subprocess.run(["bash", os.path.join(w, "arena/awl-or.sh"), "-p", "hi"], capture_output=True, text=True, timeout=30,
                           env=dict(env, HOME=w, **e)).stdout for e in ({}, {"AWL_REASONING": "high"})]
    args = open(os.path.join(w, "arena/proxy.py.args")).read().split("\n")
    check("awl-or.sh: awl gets AWL_REASONING (low if unset), and the proxy keeps the effort it sends",
          said == [f"{e} http://127.0.0.1:4321 -p hi\n" for e in ("low", "high")] and "--keep-reasoning-params" in args, (said, args))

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

# switch mode (#116): after step k the proxy swaps the model and keeps the transcript
with tempfile.TemporaryDirectory() as w:
    sa, sb = os.path.join(w, "a.json"), os.path.join(w, "b.json")
    json.dump([{"content": "from-a", "usage": {"prompt_tokens": 10, "completion_tokens": 2}},
               {"content": "from-a", "usage": {"prompt_tokens": 11, "completion_tokens": 2}},
               {"content": "from-a", "usage": {"prompt_tokens": 12, "completion_tokens": 2}}], open(sa, "w"))
    json.dump([{"content": "from-b", "usage": {"prompt_tokens": 20, "completion_tokens": 3, "prompt_tokens_details": {"cached_tokens": 0}}}], open(sb, "w"))
    loga, logb, out = os.path.join(w, "a.jsonl"), os.path.join(w, "b.jsonl"), os.path.join(w, "proxy")
    fa, pa = start([sys.executable, os.path.join(REPO, "tests/fake_sse.py"), sa, "--log", loga])
    fb, pb = start([sys.executable, os.path.join(REPO, "tests/fake_sse.py"), sb, "--log", logb])
    keyfile = os.path.join(w, "first-key")
    open(keyfile, "w").write("first-only")
    proxy, pport = start([sys.executable, os.path.join(ROOT, "proxy.py"), "--upstream", f"http://127.0.0.1:{pa}",
                          "--key-file", keyfile, "--out", out, "--switch-after", "2", "--switch-to", "model-b",
                          "--switch-upstream", f"http://127.0.0.1:{pb}", "--switch-reasoning", "keep"])
    try:
        def chat(run, reasoning=None):
            msg = {"role": "user", "content": "hi"}
            messages = [msg]
            if reasoning:
                messages = [{"role": "user", "content": "hi"},
                            {"role": "assistant", "content": "", "reasoning_content": reasoning,
                             "tool_calls": [{"id": "c", "type": "function", "function": {"name": "bash", "arguments": "{}"}}]},
                            {"role": "tool", "tool_call_id": "c", "content": "ok"}]
            body = json.dumps({"model": "model-a", "messages": messages}).encode()
            return urllib.request.urlopen(urllib.request.Request(
                f"http://127.0.0.1:{pport}/run/{run}/v1/chat/completions", body,
                {"Authorization": "Bearer client", "Content-Type": "application/json"})).read().decode()

        t1, t2, t3 = chat("sw"), chat("sw"), chat("sw", "old plan")
        check("switch: first two replies come from the starting upstream",
              "from" in t1 and "-a" in t1 and "from" in t2 and "-a" in t2, (t1, t2))
        check("switch: the third reply comes from the second upstream", "from" in t3 and "-b" in t3, t3)
        ua = [json.loads(l) for l in open(loga)]
        ub = [json.loads(l) for l in open(logb)]
        check("switch: credentials stay with the original upstream", ua[0]["_auth"] == "Bearer first-only" and not ub[0].get("_auth"))
        check("switch: first two requests keep the starting model", [u.get("model") for u in ua] == ["model-a", "model-a"], ua)
        check("switch: later request names --switch-to and keeps the transcript",
              ub and ub[0].get("model") == "model-b" and any(m.get("reasoning_content") == "old plan" for m in ub[0]["messages"]), ub[0] if ub else None)
        end = time.time() + 5
        while time.time() < end and open(os.path.join(out, "sw.jsonl")).read().count("\n") < 3:
            time.sleep(0.02)  # awl can be ahead of the record: it stops at [DONE] when the end of the reply is late
        recs = [json.loads(l) for l in open(os.path.join(out, "sw.jsonl"))]
        check("switch: records name the model and mark the swap",
              [r.get("switched") for r in recs] == [False, False, True] and recs[2].get("model") == "model-b", recs)
    finally:
        proxy.kill()
        fa.kill()
        fb.kill()

    # drop: reasoning written before the switch is stripped; keep already checked above
    fa, pa = start([sys.executable, os.path.join(REPO, "tests/fake_sse.py"), sa, "--log", loga])
    fb, pb = start([sys.executable, os.path.join(REPO, "tests/fake_sse.py"), sb, "--log", logb])
    open(loga, "w").close()
    open(logb, "w").close()
    proxy, pport = start([sys.executable, os.path.join(ROOT, "proxy.py"), "--upstream", f"http://127.0.0.1:{pa}",
                          "--out", out, "--switch-after", "1", "--switch-to", "model-b",
                          "--switch-upstream", f"http://127.0.0.1:{pb}", "--switch-reasoning", "drop"])
    try:
        body = json.dumps({"model": "model-a", "messages": [{"role": "user", "content": "hi"}]}).encode()
        urllib.request.urlopen(urllib.request.Request(
            f"http://127.0.0.1:{pport}/run/dr/v1/chat/completions", body, {"Content-Type": "application/json"})).read()
        body = json.dumps({"model": "model-a", "messages": [
            {"role": "user", "content": "hi"},
            {"role": "assistant", "content": "", "reasoning_content": "secret plan",
             "tool_calls": [{"id": "c", "type": "function", "function": {"name": "bash", "arguments": "{}"}}]},
            {"role": "tool", "tool_call_id": "c", "content": "ok"}]}).encode()
        urllib.request.urlopen(urllib.request.Request(
            f"http://127.0.0.1:{pport}/run/dr/v1/chat/completions", body, {"Content-Type": "application/json"})).read()
        ub = [json.loads(l) for l in open(logb)]
        asst = [m for m in ub[0]["messages"] if m.get("role") == "assistant"]
        check("switch drop: reasoning written before the switch is stripped",
              ub[0].get("model") == "model-b" and asst and all("reasoning_content" not in m for m in asst), ub[0] if ub else None)
    finally:
        proxy.kill()
        fa.kill()
        fb.kill()

    # a task (or run.py) can name the turn in OUT/<id>.switch
    fa, pa = start([sys.executable, os.path.join(REPO, "tests/fake_sse.py"), sa, "--log", loga])
    proxy, pport = start([sys.executable, os.path.join(ROOT, "proxy.py"), "--upstream", f"http://127.0.0.1:{pa}",
                          "--out", out])
    try:
        os.makedirs(out, exist_ok=True)
        open(os.path.join(out, "tf.switch"), "w").write("1 model-z\n")
        body = json.dumps({"model": "model-a", "messages": [{"role": "user", "content": "hi"}]}).encode()
        urllib.request.urlopen(urllib.request.Request(
            f"http://127.0.0.1:{pport}/run/tf/v1/chat/completions", body, {"Content-Type": "application/json"})).read()
        urllib.request.urlopen(urllib.request.Request(
            f"http://127.0.0.1:{pport}/run/tf/v1/chat/completions", body, {"Content-Type": "application/json"})).read()
        ua = [json.loads(l) for l in open(loga)][-2:]
        check("switch: a run's .switch file names the turn and the next model",
              [u.get("model") for u in ua] == ["model-a", "model-z"], ua)
        os.symlink("/dev/full", os.path.join(out, "full.jsonl"))
        try:
            got = urllib.request.urlopen(urllib.request.Request(
                f"http://127.0.0.1:{pport}/run/full/v1/chat/completions", body, {"Content-Type": "application/json"})).read()
        except http.client.IncompleteRead as e:
            got = e
        check("a reply whose record cannot be written reaches the client to its end", isinstance(got, bytes) and b"[DONE]" in got, got)
    finally:
        proxy.kill()
        fa.kill()

# an upstream that drops its chunked reply midway: the request is still logged, its tokens estimated, and the next one served
with tempfile.TemporaryDirectory() as w:
    import socket
    import threading
    up = socket.create_server(("127.0.0.1", 0))

    def drop():
        while True:
            try:
                c, _ = up.accept()
            except OSError:
                return
            got = b""
            while b'"content": "hi"' not in got:
                got += c.recv(65536)
            ev = b'data: {"choices": [{"delta": {"content": "' + b"half a reply " * 10 + b'"}}]}\n\n'
            c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n%x\r\n%s\r\n40\r\nda" % (len(ev), ev))
            c.close()
    threading.Thread(target=drop, daemon=True).start()
    out = os.path.join(w, "proxy")
    err = open(os.path.join(w, "err"), "w")
    proxy = subprocess.Popen([sys.executable, os.path.join(ROOT, "proxy.py"), "--upstream", f"http://127.0.0.1:{up.getsockname()[1]}",
                              "--out", out], stdout=subprocess.PIPE, stderr=err)
    pport = int(proxy.stdout.readline())
    try:
        body = json.dumps({"model": "m", "stream": True, "messages": [{"role": "user", "content": "hi"}]}).encode()
        ended = []
        for _ in range(2):
            try:
                urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{pport}/run/dropped/v1/chat/completions", body,
                                                              {"Content-Type": "application/json"}), timeout=10).read()
                ended.append("whole")
            except Exception as e:  # noqa: BLE001 - http.client raises several kinds for a reply cut short
                ended.append(type(e).__name__)
        rec = record(out, "dropped")
        n = len(open(os.path.join(out, "dropped.jsonl")).readlines()) if rec else 0
        check("upstream drops its reply midway: a line for each request, cut, with estimated tokens",
              n == 2 and rec["cut"] is True and rec["status"] == 200 and rec["completion_tokens"] == rec["content_chars"] // 4 > 0
              and rec["prompt_tokens"] == rec["bytes_sent"] // 4 > 0, rec)
        check("and the harness does not take the half for a whole reply", "whole" not in ended, ended)
        check("and the proxy prints no traceback", "Traceback" not in open(os.path.join(w, "err")).read(), open(os.path.join(w, "err")).read()[-300:])
    finally:
        proxy.kill()
        up.close()
        err.close()

# report.py: switch columns appear when a results row carries them
with tempfile.TemporaryDirectory() as w:
    f = os.path.join(w, "sw.jsonl")
    rows = [{"meta": True, "tier": "t4", "model": "m", "switch_to": "n", "switch_after": "2"}] + [
        {"harness": "awl", "task": "issues", "rep": 0, "success": True, "why": "", "wall_s": 1.0,
         "switch_to": "n", "tools_before": 3, "tools_after": 4, "prompt_before": 100, "prompt_after": 200,
         "cache_miss_before": 1, "cache_miss_after": 1, "refused_before": 0, "refused_after": 1}]
    open(f, "w").write("".join(json.dumps(r) + "\n" for r in rows))
    r = subprocess.run([sys.executable, os.path.join(ROOT, "report.py"), f], capture_output=True, text=True)
    check("report: switch columns print before/after tools, prompt tokens, cache misses, refusals",
          r.returncode == 0 and "switch (before / after" in r.stdout and "3/4" in r.stdout and "100/200" in r.stdout, r.stdout + r.stderr)

print(f"test_proxy: {'all ok' if not fails else f'{fails} failed'}")
sys.exit(1 if fails else 0)
