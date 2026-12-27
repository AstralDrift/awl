#!/usr/bin/env python3
"""Measuring proxy: every harness talks to the model through this.

  harness --(base URL http://127.0.0.1:PORT/run/<id>/v1)--> proxy --> upstream gateway

Requests and responses pass through unchanged, except that chat requests get
stream_options.include_usage so token counts are always reported. One JSON line
per request goes to OUT/<id>.jsonl: bytes sent, prompt/completion/cached
tokens, tool calls in the reply, model time, time to first byte and HTTP status.

Usage: proxy.py --upstream http://127.0.0.1:12434 --out DIR [--port 0]
       proxy.py --upstream https://openrouter.ai/api --key-file F --model M --ctx N [--provider P]
Prints the bound port on stdout.

Hosted upstreams (--key-file or OPENROUTER_API_KEY): the proxy speaks HTTPS, swaps in
the real key, answers /v1/models itself (just --model, max_model_len = --ctx), drops
reasoning_effort/reasoning/include_reasoning so every harness gets the model's default
(--keep-reasoning-params to keep them), pins --provider, and retries 429/502/503
before any byte reaches the harness, so rate limits never count against one harness.

--reasoning LEVEL sets reasoning_effort=LEVEL on every chat request (after the drop
above) and reasoning.effort=LEVEL on every Responses API request (Harbor's OpenCode
speaks that one), so every harness runs the model at the same effort. --set k=v,k=v sets those
request fields (numbers where they parse) on every chat request the same way, e.g.
--set temperature=1.0,top_p=0.95,top_k=20 for a server that decodes greedily by default. --host ADDR binds there
instead of 127.0.0.1 (e.g. 0.0.0.0 inside a container on the gateway's network).
--budget USD: once the reported cost of the requests so far reaches it, model requests get
HTTP 402 instead of going upstream, so a long run cannot overspend.

Switch mode (issue #116): after step k of a run, later chat requests go to another model
and, if given, another upstream, with the same transcript. --switch-after K --switch-to M
[--switch-upstream URL] [--switch-key-file F] [--switch-reasoning keep|drop]. A run's
OUT/<id>.switch file (`K M [URL]`) overrides the flags, so a task can name its own turn.
keep (default) leaves reasoning_content; drop strips it from assistant turns written
before the switch. Each request record names the model that was asked and switched true
after the swap. Live A/B runs are issue #166, not this proxy's offline tests.
"""
import http.client
import json
import os
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

opt = {"--upstream": "http://127.0.0.1:12434", "--out": "arena/results/proxy", "--port": "0",
       "--key-file": "", "--model": "", "--ctx": "0", "--provider": "",
       "--reasoning": "", "--set": "", "--host": "127.0.0.1", "--budget": "0",
       "--switch-after": "", "--switch-to": "", "--switch-upstream": "", "--switch-key-file": "",
       "--switch-reasoning": "keep"}
FLAGS = {"--keep-reasoning-params"}
a = sys.argv[1:]
i = 0
while i < len(a):
    if a[i] in FLAGS:
        opt[a[i]] = "1"
        i += 1
    else:
        opt[a[i]] = a[i + 1]
        i += 2
UP = urlsplit(opt["--upstream"])
PREFIX = UP.path.rstrip("/")  # e.g. /api for https://openrouter.ai/api
KEY = os.environ.get("OPENROUTER_API_KEY", "")
if opt["--key-file"]:
    KEY = open(os.path.expanduser(opt["--key-file"])).read().strip()
HOSTED = bool(KEY)


def _num(v):
    for t in (int, float):
        try:
            return t(v)
        except ValueError:
            pass
    return v


SET = {k: _num(v) for k, v in (kv.split("=", 1) for kv in opt["--set"].split(",") if "=" in kv)}
RETRY = {429, 502, 503}
PINNED = ("reasoning_effort", "reasoning", "max_tokens", "max_completion_tokens", "max_output_tokens", "temperature", "top_p", "top_k")
OUT = opt["--out"]
os.makedirs(OUT, exist_ok=True)
lock = threading.Lock()
spent = 0.0  # USD reported by the upstream, for --budget
SWITCH_REASONING = opt["--switch-reasoning"] or "keep"
if SWITCH_REASONING not in ("keep", "drop"):
    sys.exit("proxy: --switch-reasoning must be keep or drop")
runs = {}  # run id -> {n, pre, switched}


class Meter:
    """Scans SSE (chat or responses API) or a plain JSON body for usage and tool calls."""

    def __init__(self):
        self.line = b""
        self.prompt = self.completion = self.cached = 0
        self.cost = 0.0
        self.provider = ""
        self.tool_ids = set()
        self.tool_idx = set()
        self.raw = b""
        self.think = []  # reasoning text
        self.content_chars = 0
        self.call_chars = 0  # tool-call argument text
        self.call_name = ""  # the newest tool call's name and the last 4 KB of its arguments (what a runaway wrote)
        self.call_tail = ""

    def usage(self, u):
        if not isinstance(u, dict):
            return
        self.prompt = u.get("prompt_tokens", u.get("input_tokens", self.prompt)) or self.prompt
        self.completion = u.get("completion_tokens", u.get("output_tokens", self.completion)) or self.completion
        d = u.get("prompt_tokens_details") or u.get("input_tokens_details") or {}
        self.cached = d.get("cached_tokens", self.cached) or self.cached
        if isinstance(u.get("cost"), (int, float)):
            self.cost = u["cost"]

    def event(self, obj):
        self.usage(obj.get("usage"))
        if isinstance(obj.get("provider"), str):
            self.provider = obj["provider"]
        if obj.get("type") == "response.completed":
            self.usage((obj.get("response") or {}).get("usage"))
        if obj.get("type") == "response.output_item.added" and (obj.get("item") or {}).get("type") == "function_call":
            self.tool_ids.add(obj["item"].get("call_id") or obj["item"].get("id"))
        for ch in obj.get("choices") or []:
            d = ch.get("delta") or ch.get("message") or {}
            r = d.get("reasoning_content") or d.get("reasoning")
            if isinstance(r, str):
                self.think.append(r)
            if isinstance(d.get("content"), str):
                self.content_chars += len(d["content"])
            for tc in d.get("tool_calls") or []:
                self.tool_idx.add(tc.get("index", len(self.tool_idx)))
                fn = tc.get("function") or {}
                self.call_chars += len(fn.get("arguments") or "")
                if fn.get("name"):
                    self.call_name, self.call_tail = fn["name"], ""
                self.call_tail = (self.call_tail + (fn.get("arguments") or ""))[-4096:]

    def feed(self, data):
        if len(self.raw) < 4 << 20:
            self.raw += data
        self.line += data
        while b"\n" in self.line:
            l, self.line = self.line.split(b"\n", 1)
            l = l.strip()
            if l.startswith(b"data:"):
                p = l[5:].strip()
                if p and p != b"[DONE]":
                    try:
                        self.event(json.loads(p))
                    except ValueError:
                        pass

    def finish(self):
        if not self.tool_idx and not self.tool_ids and self.raw[:1] == b"{":
            try:
                self.event(json.loads(self.raw))
            except ValueError:
                pass
        return len(self.tool_idx) + len(self.tool_ids)


def switch_plan(run):
    """(after, to, upstream) for this run, or None when switch mode is off."""
    f = os.path.join(OUT, f"{run}.switch")
    if os.path.exists(f):
        parts = open(f).read().split()
        if len(parts) >= 2:
            return int(parts[0]), parts[1], (parts[2] if len(parts) > 2 else opt["--switch-upstream"])
    if opt["--switch-after"] and opt["--switch-to"]:
        return int(opt["--switch-after"]), opt["--switch-to"], opt["--switch-upstream"]
    return None


def apply_switch(run, req):
    """Rewrite model (and drop pre-switch reasoning) once this run has reached the switch step.
    Returns (switched, model asked)."""
    plan = switch_plan(run)
    asked = req.get("model") or opt["--model"]
    if not plan:
        return False, asked
    after, to, _up = plan
    with lock:
        st = runs.setdefault(run, {"n": 0, "pre": None, "switched": False})
        n = st["n"]
    if n < after:
        return False, asked
    req["model"] = to
    msgs = req.get("messages")
    if isinstance(msgs, list):
        asst = [m for m in msgs if isinstance(m, dict) and m.get("role") == "assistant"]
        with lock:
            st = runs.setdefault(run, {"n": 0, "pre": None, "switched": False})
            if st["pre"] is None:
                st["pre"] = len(asst)
            pre = st["pre"]
            st["switched"] = True
        if SWITCH_REASONING == "drop":
            i = 0
            for m in msgs:
                if isinstance(m, dict) and m.get("role") == "assistant":
                    if i < pre:
                        m.pop("reasoning_content", None)
                        m.pop("reasoning", None)
                    i += 1
    else:
        with lock:
            runs.setdefault(run, {"n": 0, "pre": None, "switched": False})["switched"] = True
    return True, to


def target_for(run, switched):
    """(urlsplit, path prefix, key, hosted) for this request."""
    plan = switch_plan(run) if switched else None
    up_s = (plan[2] if plan and plan[2] else "") or ""
    if switched and up_s:
        up = urlsplit(up_s)
        key = KEY if (up.scheme, up.netloc) == (UP.scheme, UP.netloc) else ""
        if opt["--switch-key-file"] and up_s == opt["--switch-upstream"]:
            key = open(os.path.expanduser(opt["--switch-key-file"])).read().strip()
        return up, up.path.rstrip("/"), key, bool(key) or up.scheme == "https"
    return UP, PREFIX, KEY, HOSTED


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def do_GET(self):
        self.forward()

    def do_POST(self):
        self.forward()

    def models(self, model=None, ctx=None):
        body = json.dumps({"object": "list", "data": [{"id": model or opt["--model"], "object": "model",
                                                       "max_model_len": int(ctx or opt["--ctx"])}]}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def rewrite(self, req):
        if req.get("stream"):
            req.setdefault("stream_options", {})["include_usage"] = True
        if HOSTED:
            if opt["--model"]:
                req["model"] = opt["--model"]
            if not opt.get("--keep-reasoning-params"):
                for k in ("reasoning_effort", "reasoning", "include_reasoning"):
                    req.pop(k, None)
            if opt["--provider"]:
                # comma list = ordered set of allowed providers, nothing else
                req["provider"] = {"order": opt["--provider"].split(","), "allow_fallbacks": False}
        if opt["--reasoning"]:
            for k in ("reasoning_effort", "reasoning", "include_reasoning"):
                req.pop(k, None)
            req["reasoning_effort"] = opt["--reasoning"]
        req.update(SET)  # --set: the same sampling on every request, whatever each harness sends
        return req

    def rewrite_responses(self, req):
        """The Responses API: the model, effort and sampling pins of rewrite(), in that API's field names."""
        if HOSTED and opt["--model"]:
            req["model"] = opt["--model"]
        if opt["--reasoning"]:
            req.pop("reasoning_effort", None)
            had = req.get("reasoning")
            req["reasoning"] = dict(had if isinstance(had, dict) else {}, effort=opt["--reasoning"])
        req.update(SET)
        return req

    def forward(self):
        global spent
        run, path = "none", self.path
        parts = self.path.split("/")
        if len(parts) > 3 and parts[1] == "run":
            run, path = parts[2], "/" + "/".join(parts[3:])
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
        if path.rstrip("/").endswith("/models"):
            cf = os.path.join(OUT, f"{run}.ctx")  # task-specific window written by run.py
            if os.path.exists(cf):
                model, ctx = open(cf).read().split()[:2]
                return self.models(model, ctx)
            if HOSTED:
                return self.models()
        if path.endswith(("/chat/completions", "/responses")) and float(opt["--budget"]) and spent >= float(opt["--budget"]):
            msg = json.dumps({"error": {"message": f"arena budget of ${opt['--budget']} reached (spent ${spent:.4f})"}}).encode()
            self.send_response(402)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(msg)))
            self.end_headers()
            self.wfile.write(msg)
            return
        sent = {}  # the fields that decide how hard and how long the model works, as they went upstream
        switched, asked = False, opt["--model"]
        if path.endswith(("/chat/completions", "/responses")) and body:
            try:
                req = (self.rewrite if path.endswith("/chat/completions") else self.rewrite_responses)(json.loads(body))
                switched, asked = apply_switch(run, req)
                body = json.dumps(req).encode()
                sent = {k: req[k] for k in PINNED if k in req}
            except ValueError:
                pass
        UP_NOW, PREFIX_NOW, KEY_NOW, HOSTED_NOW = target_for(run, switched)
        hdrs = {k: v for k, v in self.headers.items() if k.lower() not in ("host", "content-length", "connection", "accept-encoding")}
        hdrs["Content-Length"] = str(len(body))
        if HOSTED_NOW or (UP_NOW.scheme, UP_NOW.netloc) != (UP.scheme, UP.netloc):
            hdrs = {k: v for k, v in hdrs.items() if k.lower() not in ("authorization", "x-api-key", "api-key")}
        if KEY_NOW:
            hdrs["Authorization"] = "Bearer " + KEY_NOW
            hdrs["HTTP-Referer"] = "https://github.com/AstralDrift/awl"
            hdrs["X-Title"] = "awl arena"
        t0 = time.time()
        meter = Meter()
        status = 0
        retries = 0
        ttfb = None  # first byte of the reply: on a server that does not report cached tokens, a prefix-cache hit shows here
        answered = False
        cut = False  # the reply never ended: the harness closed its side (awl stops one past 16 calls, past AWL_THINK_MAX, on Ctrl-C) or the upstream did
        beat_path = os.path.join(OUT, f"{run}.active")  # heartbeat for the runners' stall watchdogs
        last_beat = 0.0

        def beat():
            nonlocal last_beat
            if time.time() - last_beat >= 2:
                last_beat = time.time()
                with open(beat_path, "a"):
                    os.utime(beat_path)
        beat()
        try:
            while True:
                if UP_NOW.scheme == "https":
                    up = http.client.HTTPSConnection(UP_NOW.hostname, UP_NOW.port or 443, timeout=900)
                else:
                    up = http.client.HTTPConnection(UP_NOW.hostname, UP_NOW.port or 80, timeout=900)
                up.request(self.command, PREFIX_NOW + path, body=body if self.command == "POST" else None, headers=hdrs)
                r = up.getresponse()
                status = r.status
                if status in RETRY and HOSTED_NOW and retries < 6:
                    wait = min(60.0, float(r.getheader("Retry-After") or 0) or 2.0 * 2 ** retries)
                    r.read()
                    up.close()
                    retries += 1
                    time.sleep(wait)
                    continue
                break
            self.send_response(r.status)
            for k, v in r.getheaders():
                if k.lower() not in ("transfer-encoding", "content-length", "connection"):
                    self.send_header(k, v)
            self.send_header("Transfer-Encoding", "chunked")
            self.send_header("Connection", "close")
            self.end_headers()
            while True:
                chunk = r.read1(65536)
                if not chunk:
                    break
                if ttfb is None:
                    ttfb = time.time() - t0
                meter.feed(chunk)
                beat()
                self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                self.wfile.flush()
        except (OSError, http.client.HTTPException):  # HTTPException: the upstream dropped its reply midway (IncompleteRead)
            answered = status == 200  # the upstream's reply had begun (not a retried 429 or 5xx): its prompt was read
            status = status or 599
            cut = True
        self.close_connection = True
        if path.endswith("/models"):
            return self.end_reply(cut)
        try:
            calls = meter.finish()  # first: a plain JSON reply's usage is read here
            rec = {"t0": t0, "model_s": round(time.time() - t0, 3), "ttfb_s": round(ttfb, 3) if ttfb is not None else None, "path": path, "status": status,
                   "bytes_sent": len(body), "prompt_tokens": meter.prompt, "completion_tokens": meter.completion,
                   "cached_tokens": meter.cached, "tool_calls": calls, "cost": meter.cost, "retries": retries, "provider": meter.provider,
                   "reasoning_chars": sum(map(len, meter.think)), "content_chars": meter.content_chars, "cut": cut, "sent": sent,
                   "model": asked, "switched": switched}
            if cut and not meter.completion and (meter.think or meter.content_chars or meter.call_chars):
                # No usage event arrives for a reply cut short: count what streamed (~4 chars per token) instead of 0.
                rec["completion_tokens"] = (rec["reasoning_chars"] + meter.content_chars + meter.call_chars) // 4
                rec["completion_estimated"] = True
                if meter.call_tail:  # a reply stopped mid tool call: keep what it was writing
                    with open(os.path.join(OUT, f"{run}.cut.txt"), "a") as f:
                        f.write(f"--- {meter.call_name}, {meter.call_chars} chars of arguments, last 4 KB:\n{meter.call_tail}\n")
            if cut and answered and not meter.prompt and path.endswith(("/chat/completions", "/responses")):
                # nor a prompt count for a reply that started: a run's last request (a timeout) is its largest, so
                # not 0 either (~4 bytes per token). A request the upstream never answered spent nothing.
                rec["prompt_tokens"] = len(body) // 4
                rec["prompt_estimated"] = True
            with lock:
                spent += meter.cost
                if path.endswith(("/chat/completions", "/responses")):
                    runs.setdefault(run, {"n": 0, "pre": None, "switched": False})["n"] += 1
                with open(os.path.join(OUT, f"{run}.jsonl"), "a") as f:
                    f.write(json.dumps(rec) + "\n")
                # debugging aids: the newest request (whole history) and every turn's reasoning
                with open(os.path.join(OUT, f"{run}.last.json"), "wb") as f:
                    f.write(body)
                with open(os.path.join(OUT, f"{run}.think.txt"), "a") as f:
                    f.write(f"=== turn ({meter.completion} tok)\n" + "".join(meter.think) + "\n")
        finally:  # only now: the next request finds this one counted, in the cost and in the run's turns
            self.end_reply(cut)

    def end_reply(self, cut):
        if not cut:
            try:
                self.wfile.write(b"0\r\n\r\n")
            except OSError:  # the client has gone
                pass


srv = ThreadingHTTPServer((opt["--host"], int(opt["--port"])), H)
srv.daemon_threads = True
print(srv.server_address[1], flush=True)
srv.serve_forever()
