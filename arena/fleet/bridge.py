#!/usr/bin/env python3
"""The model server awl talks to in a fleet run (stdlib only).

  bridge.py --claude MODEL [--effort E] [--tools FILE] [--log FILE]    headless Claude Code answers
  bridge.py --upstream URL [--model NAME] [--tools FILE] [--log FILE]  any OpenAI-compatible server answers
  bridge.py mcp                                                        (internal) the MCP side of --claude

Prints its port, then serves until killed. --tools is a JSON object {"bash": {"description": "..."}}: those
fields replace the tool's own in every request, so a tool's text can be tried without a build.

--claude: awl's system prompt goes to `claude -p --system-prompt`, awl's tools are the only tools (an MCP server
that hands each call back to awl as its reply's tool call), and awl runs them. So the prompt, the tool texts, the
sandbox and the results are awl's own; only the model behind them is Claude. One awl conversation is one Claude
session, a follow-up (`awl -c -p`) resumes it, and a subagent is a conversation of its own.
"""
import argparse
import hashlib
import http.client
import http.server
import json
import os
import queue
import re
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse

KEEP = re.compile(r"OAUTH|PROVIDER_MANAGED|INGRESS|PROXY")
DROP = re.compile(r"^(CLAUDE|CCR_|AI_AGENT|GH_TOKEN|GITHUB_TOKEN|AWS_|CLOUDSDK_|AWL_)")


def clean_env(home):
    """This process's environment without the caller's own session settings; the login and the proxy stay."""
    env = {k: v for k, v in os.environ.items() if not DROP.match(k) or KEEP.search(k)}
    env.update(HOME=home, CLAUDE_CONFIG_DIR=home + "/.claude", MCP_TOOL_TIMEOUT="3600000", MAX_MCP_OUTPUT_TOKENS="60000",
               DISABLE_AUTOUPDATER="1")
    return env


def text_of(c):
    return c if isinstance(c, str) else "\n".join(p.get("text") or "" for p in c or [])


class Conv:
    """One awl conversation and the Claude session that answers it."""

    def __init__(self, opt, home):
        self.opt, self.home = opt, home
        self.sid = None
        self.proc = None
        self.out = queue.Queue()  # ("text", s) | ("call", name, args, reply queue) | ("end", result event)
        self.pending = None
        self.tools = []
        self.seen = 0  # messages of the request before this one

    def start(self, system, prompt, key, port):
        os.makedirs(self.home + "/cwd", exist_ok=True)
        cfg = {"mcpServers": {"awl": {"command": sys.executable, "args": [os.path.abspath(__file__), "mcp"],
                                      "env": {"FLEET_PORT": str(port), "FLEET_CONV": key, "NO_PROXY": "127.0.0.1"}}}}
        cmd = ["claude", "-p", "--model", self.opt.claude, "--system-prompt", system, "--tools", "",
               "--mcp-config", json.dumps(cfg), "--strict-mcp-config", "--setting-sources", "",
               "--allowedTools", "mcp__awl", "--disable-slash-commands",
               "--output-format", "stream-json", "--verbose", "--max-turns", "150"]
        if self.opt.effort:
            cmd += ["--effort", self.opt.effort]
        if self.sid:
            cmd += ["--resume", self.sid]
        self.proc = subprocess.Popen(cmd, cwd=self.home + "/cwd", env=clean_env(self.home), text=True,
                                     stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        self.proc.stdin.write(prompt)
        self.proc.stdin.close()
        threading.Thread(target=self.read, args=(self.proc,), daemon=True).start()

    def read(self, proc):
        ended = False
        for line in proc.stdout:
            try:
                e = json.loads(line)
            except ValueError:
                self.opt.note({"claude": line.strip()})
                continue
            self.sid = e.get("session_id") or self.sid
            if e.get("type") == "assistant":
                self.opt.note({"served": e["message"].get("model")})
                for b in e["message"].get("content") or []:
                    if b.get("type") == "text":
                        self.out.put(("text", b["text"]))
            elif e.get("type") == "result":
                ended = True
                self.out.put(("end", e))
        if not ended:
            self.out.put(("end", {"is_error": True, "result": f"claude ended with {proc.wait()} and no result"}))


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def body(self):
        return json.loads(self.rfile.read(int(self.headers.get("Content-Length") or 0)) or b"{}")

    def reply(self, obj, status=200):
        b = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if self.path.startswith("/mcp/tools/"):
            return self.reply(self.server.convs[self.path.rsplit("/", 1)[1]].tools)
        opt = self.server.opt
        if opt.upstream and not opt.model:
            return self.forward(None)
        self.reply({"object": "list", "data": [{"id": opt.model or opt.claude, "object": "model", "context_length": opt.ctx}]})

    def do_POST(self):
        req = self.body()
        if self.path == "/mcp/call":
            back = queue.Queue()
            self.server.convs[req["conv"]].out.put(("call", req["name"], req["arguments"], back))
            return self.reply({"text": back.get()})
        opt = self.server.opt
        for t in req.get("tools") or []:
            t["function"].update(opt.overrides.get(t["function"]["name"], {}))
        opt.note({"request": req})
        (self.forward if opt.upstream else self.claude)(req)

    # -- an OpenAI-compatible server
    def forward(self, req):
        opt = self.server.opt
        if req and opt.model:
            req["model"] = opt.model
        u = urllib.parse.urlsplit(opt.upstream)
        cls = http.client.HTTPSConnection if u.scheme == "https" else http.client.HTTPConnection
        c = cls(u.hostname, u.port, timeout=1800)
        h = {"Content-Type": "application/json"}
        if os.environ.get("FLEET_KEY"):
            h["Authorization"] = "Bearer " + os.environ["FLEET_KEY"]
        try:
            c.connect()
        except OSError as e:
            opt.note({"unreachable": f"{type(e).__name__}: {e}"})
            raise
        c.request("POST" if req else "GET", re.sub(r"/v1/?$", "", u.path).rstrip("/") + ("/v1/chat/completions" if req else self.path), json.dumps(req) if req else None, h)
        r = c.getresponse()
        self.send_response(r.status)
        self.send_header("Content-Type", r.getheader("Content-Type") or "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        head, named = b"", r.status != 200  # what the server says of itself: its models with their windows, or who replies
        while True:
            b = r.read1(65536)
            if not b:
                break
            if not named:
                head += b
                m = req and re.search(rb'"model"\s*:\s*("[^"]+")', head)
                if m:
                    opt.note({"served": json.loads(m[1])})
                named = bool(m) or req and len(head) > 100000
            self.wfile.write(b)
            self.wfile.flush()
        if not req and not named:
            try:
                opt.note({"listed": {m["id"]: m.get("max_model_len") or m.get("context_length") for m in json.loads(head)["data"]}})
            except (ValueError, KeyError, TypeError):
                pass
        self.close_connection = True

    # -- headless Claude Code
    def claude(self, req):
        srv, opt = self.server, self.server.opt
        msgs = req["messages"]
        system = "\n".join(text_of(m["content"]) for m in msgs if m["role"] == "system")
        users = [text_of(m["content"]) for m in msgs if m["role"] == "user"]
        key = hashlib.sha256((users[0] if users else "").encode()).hexdigest()[:16]
        with srv.lock:
            conv = srv.convs.get(key) or srv.convs.setdefault(key, Conv(opt, tempfile.mkdtemp(prefix="claude-", dir=srv.home)))
        last = max([i for i, m in enumerate(msgs) if m["role"] == "assistant"], default=-1)
        new = [text_of(m["content"]) for m in msgs[last + 1:] if m["role"] in ("tool", "user")]
        conv.tools = [t["function"] for t in req.get("tools") or []]
        if conv.pending:
            conv.pending.put("\n\n".join(new))
            conv.pending = None
        else:
            try:
                conv.start(system, "\n\n".join(new), key, srv.server_address[1])
            except OSError as e:
                opt.note({"unreachable": f"claude did not start: {type(e).__name__}: {e}"})
                raise
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

        def ev(delta, finish=None):
            self.wfile.write(b"data: " + json.dumps({"id": "x", "object": "chat.completion.chunk", "model": req.get("model"),
                             "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}).encode() + b"\n\n")
            self.wfile.flush()
        ev({"role": "assistant"})
        said, usage = [], {"prompt_tokens": 1000, "completion_tokens": 1}
        while True:
            try:
                x = conv.out.get(timeout=10)
            except queue.Empty:
                self.wfile.write(b": waiting\n\n")
                self.wfile.flush()
                continue
            if x[0] == "text":
                ev({"content": ("\n\n" if said else "") + x[1]})
                said.append(x[1])
            elif x[0] == "call":
                conv.pending = x[3]
                ev({"tool_calls": [{"index": 0, "id": f"call_{time.time_ns()}", "type": "function",
                                    "function": {"name": x[1], "arguments": json.dumps(x[2])}}]})
                ev({}, "tool_calls")
                break
            else:
                r = x[1]
                opt.note({"result": {k: r.get(k) for k in ("is_error", "subtype", "num_turns", "total_cost_usd", "usage", "modelUsage", "errors")},
                          "error": r.get("result") if r.get("is_error") else None})
                if not said:
                    ev({"content": r.get("result") or "(no reply)"})
                ev({}, "stop")
                u = r.get("usage") or {}
                usage = {"prompt_tokens": sum(u.get(k) or 0 for k in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens")),
                         "completion_tokens": u.get("output_tokens") or 1}
                break
        self.wfile.write(b"data: " + json.dumps({"id": "x", "choices": [], "usage": usage}).encode() + b"\n\ndata: [DONE]\n\n")


def mcp():
    """A stdio MCP server whose tools are the conversation's awl tools."""
    port, key = int(os.environ["FLEET_PORT"]), os.environ["FLEET_CONV"]

    def ask(method, path, obj=None):
        c = http.client.HTTPConnection("127.0.0.1", port)
        c.request(method, path, json.dumps(obj) if obj else None, {"Content-Type": "application/json"})
        return json.loads(c.getresponse().read())
    for line in sys.stdin:
        m = json.loads(line)
        if "id" not in m:
            continue
        if m["method"] == "initialize":
            res = {"protocolVersion": m["params"]["protocolVersion"], "capabilities": {"tools": {}}, "serverInfo": {"name": "awl", "version": "1"}}
        elif m["method"] == "tools/list":
            res = {"tools": [{"name": t["name"], "description": t["description"], "inputSchema": t["parameters"],
                              "_meta": {"anthropic/alwaysLoad": True}} for t in ask("GET", "/mcp/tools/" + key)]}
        elif m["method"] == "tools/call":
            p = m["params"]
            res = {"content": [{"type": "text", "text": ask("POST", "/mcp/call", {"conv": key, "name": p["name"], "arguments": p.get("arguments") or {}})["text"]}]}
        else:
            res = {}
        print(json.dumps({"jsonrpc": "2.0", "id": m["id"], "result": res}), flush=True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--claude")
    ap.add_argument("--effort")
    ap.add_argument("--upstream")
    ap.add_argument("--model")
    ap.add_argument("--tools")
    ap.add_argument("--log")
    ap.add_argument("--ctx", type=int, default=200000)
    opt = ap.parse_args()
    if bool(opt.claude) == bool(opt.upstream):
        ap.error("give one of --claude and --upstream")
    opt.overrides = json.load(open(opt.tools)) if opt.tools else {}
    log = open(opt.log, "a") if opt.log else None

    def note(o):
        if log:
            log.write(json.dumps(o) + "\n")
            log.flush()
    opt.note = note
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    srv.daemon_threads = True
    srv.opt, srv.convs, srv.lock, srv.home = opt, {}, threading.Lock(), tempfile.mkdtemp(prefix="fleet-bridge-")
    print(srv.server_address[1], flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    mcp() if sys.argv[1:] == ["mcp"] else main()
