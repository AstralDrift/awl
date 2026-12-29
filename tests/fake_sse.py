#!/usr/bin/env python3
"""Deterministic OpenAI-compatible SSE server for tests (stdlib only).

Usage: fake_sse.py SCRIPT.json [--port N] [--log FILE] [--split N] [--mode chunked|length|close] [--comments 1] [--keepalive 1]
SCRIPT is a list of turns, served in order (the last one repeats):
  {"reasoning": "...", "content": "...", "tool_calls": [{"name": "read", "arguments": {...}}],
   "status": 200, "delay": 0.0, "hang": false, "pace": 0.0, "headers": {}, "hold": 0.0, "body": "", "error": {}, "drop": false,
   "cut": N, "for": "...", "page": "..."}
"headers" are added to a non-200 reply (Retry-After); "body" replaces its {"error": {"message": content}}.
"error": a 200 stream whose only event is {"error": that object}, as gateways report a failure mid-stream.
"drop": the connection is closed with no reply. "cut": N, a chunked stream of the first N events (a list
index: -3 keeps all but the finish, usage and [DONE]), then the connection closes mid-reply. With "end": "reset"
both end in a TCP reset (a server or proxy that was killed), and a "cut" with "end": "clean" ends the body as a whole one ends, one with "end": "damaged" with a chunk size that is no number.
"hang": all but the finish, usage and [DONE], and then nothing more on an open connection.
"running": true, a usage chunk with no choices after each piece of the text, as servers that count while they stream send.
"hold": the turn is served again to every request that arrives within that many seconds of its first
serving, like a rate limit window that has not reset.
"until": the reply waits until the file of that name exists.
"page": a 200 whose body is that text, no event stream.
"for": the turn is out of the order above: it answers the request whose first user message is that text (a
subagent's prompt), once. Two awls that run side by side ask in any order.
"pace" (chunked mode) sends one event per chunk with that many seconds between them, like a live model.
Prints the bound port on stdout, then serves until killed.
Each request body is appended to --log as one JSON line, plus "_path" and "_auth" (the
Authorization header), and with --keepalive 1 "_conn" (which connection carried it, from 1:
--keepalive 1 serves request after request on one connection) and "_t" (when it came, in seconds). --caps a,b lists the model's capabilities
as llama.cpp does ("completion", "multimodal"). --comments 1 interleaves OpenRouter-style ": OPENROUTER PROCESSING" lines.
A request with chat_template_kwargs.enable_thinking false and a reasoning_effort other than "off" gets the
HTTP 500 llama.cpp sends when the Qwen4 chat template raises on that pair; it uses up no turn. --pair 1 takes
the pair, as vLLM and OpenAI-shaped servers do. --raw FILE appends each request body as it came, a NUL after each.
A turn with "gemini": true sends its tool calls as Gemini does (whole, no index, empty ids, a
"sig" becomes extra_content.google.thought_signature).
--window N counts each request's tokens itself (`count`: one per digit and capital, one per 3.5 other bytes: near the
densest tokenizer measured), reports that count as its usage, and refuses a
request over N with HTTP 400 and the words of --refuse. --ctx is what the model list says, so the two can differ.
--words 1 counts as a real tokenizer cuts: a word of 8 letters, three digits, a run of blanks or line ends, 16 signs in a row (within a
tenth of o200k_base for code, prose, JSON at any indent, logs and tables padded with blanks; not for base64, hex or Chinese).
--digit N counts N per digit and capital, --bpt N one token per N bytes instead; an image counts --image tokens either way. --usage 0 reports no usage,
--usage some only in every third reply, --usage new only the tokens after what the request shares with the one before (some servers leave cached
tokens out), and --strict 1 also refuses a request whose tokens and max_tokens together pass N.
--refuse TEXT: what a refusal says; {window}, {n} the prompt's tokens, {m} max_tokens, {cut} where a server that counts no further than it must stops.
--shrink K,M: after K requests the window is M (a server started again with less).
With --log each request then has "_tokens" and "_refused".
--alternate 1 refuses, with HTTP 400 and no turn used, what the chat templates of Mistral-Nemo and Ministral-3 (as llama.cpp has them) raise on: user messages and
replies without tool calls that do not take turns, from a user message on ("alternate").
"""
import json
import os
import re
import socket
import struct
import sys
import threading
import time

args = sys.argv[1:]
script = json.load(open(args[0]))
named = [t for t in script if "for" in t]
script = [t for t in script if "for" not in t]
opt = {"--port": "0", "--log": "", "--split": "0", "--mode": "chunked", "--ctx": "0", "--comments": "0", "--models": "",
       "--cert": "", "--key": "", "--keepalive": "0", "--caps": "", "--pair": "0", "--raw": "",
       "--window": "0", "--bpt": "0", "--words": "0", "--digit": "1", "--image": "300", "--usage": "1", "--strict": "0", "--alternate": "0", "--shrink": "", "--refuse": "This model's maximum context length is {window} tokens. Your request has {n} tokens."}  # --cert/--key: serve HTTPS with this certificate
for i in range(1, len(args), 2):
    opt[args[i]] = args[i + 1]
split = int(opt["--split"])
mode = opt["--mode"]
served = 0
cache = b""  # the prompt before this one (--usage new)
held = {}  # script index -> when it was first served ("hold")
lock = threading.Lock()
asked_so_far = 0  # requests that were counted (--shrink)


def shared(a, b):
    """The length of the start that a and b have in common."""
    lo, hi = 0, min(len(a), len(b))
    while lo < hi:
        mid = (lo + hi + 1) // 2
        lo, hi = (mid, hi) if a[:mid] == b[:mid] else (lo, mid - 1)
    return lo


def events(turn, model, parts=False):
    def ev(delta, finish=None):
        return {"id": "x", "object": "chat.completion.chunk", "model": model,
                "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
    if turn.get("error"):
        e = b"data: " + json.dumps({"error": turn["error"]}).encode() + b"\n\n"
        return [e] if parts else e
    out = [ev({"role": "assistant"})]
    r = turn.get("reasoning", "")
    for i in range(0, len(r), 5):
        out.append(ev({"reasoning_content": r[i:i + 5]}))
    c = turn.get("content", "")
    for i in range(0, len(c), 4):
        out.append(ev({"content": c[i:i + 4]}))
        if turn.get("running"):
            out.append({"id": "x", "choices": [], "usage": {"prompt_tokens": 100, "completion_tokens": i // 4 + 1}})
    if turn.get("gemini"):  # Gemini's way: whole calls in one delta, no index, ids empty, a signature on calls that have "sig"
        calls = []
        for tc in turn.get("tool_calls", []):
            c = {"id": "", "type": "function", "function": {"name": tc["name"], "arguments": json.dumps(tc["arguments"])}}
            if tc.get("sig"):
                c["extra_content"] = {"google": {"thought_signature": tc["sig"]}}
            calls.append(c)
        if calls:
            out.append(ev({"tool_calls": calls}))
    for idx, tc in enumerate([] if turn.get("gemini") else turn.get("tool_calls", [])):
        a = tc["arguments"] if isinstance(tc["arguments"], str) else json.dumps(tc["arguments"])
        out.append(ev({"tool_calls": [{"index": idx, "id": f"call_{idx}", "type": "function",
                                       "function": {"name": tc["name"], "arguments": ""}}]}))
        for i in range(0, len(a), 7):
            out.append(ev({"tool_calls": [{"index": idx, "function": {"arguments": a[i:i + 7]}}]}))
    out.append(ev({}, turn.get("finish") or ("tool_calls" if turn.get("tool_calls") else "stop")))
    if opt["--usage"] == "0" or opt["--usage"] == "some" and served % 3 != 1:
        out.append({"id": "x", "choices": []})
    else:
        out.append({"id": "x", "choices": [], "usage": turn.get("usage") or {"prompt_tokens": 100 + served, "completion_tokens": 10}})
    sep = b": OPENROUTER PROCESSING\n\n" if int(opt["--comments"]) else b""
    if parts:
        return [b"data: " + json.dumps(e).encode() + b"\n\n" for e in out] + [b"data: [DONE]\n\n"]
    body = sep + b"".join(b"data: " + json.dumps(e).encode() + b"\n\n" + sep for e in out)
    return body + b"data: [DONE]\n\n"


def count(body):
    """The tokens this server counts in a request body (its prompt: tools and messages)."""
    r = json.loads(body)
    b = json.dumps([r.get("tools"), r.get("messages")], ensure_ascii=False).encode()
    b, images = re.subn(rb"data:image/[^\"]*", b"", b)
    if float(opt["--bpt"]):
        return int(len(b) / float(opt["--bpt"])) + images * int(opt["--image"])
    if int(opt["--words"]):
        t = "\n".join([json.dumps(r.get("tools"))] + [(m.get("content") or "") + json.dumps(m.get("tool_calls") or "") for m in r["messages"]])
        return (sum((len(x) + 6) // 8 for x in re.findall(r" ?[A-Za-z]+", t)) + len(re.findall(r"[0-9]{1,3}| {2,}|\n+", t))
                + sum((len(x) + 15) // 16 for x in re.findall(r"[^A-Za-z0-9 \n]+", t)))
    dense = len(re.findall(rb"[0-9A-Z]", b))
    return int(dense * float(opt["--digit"])) + (len(b) - dense) * 2 // 7 + images * int(opt["--image"])


def alternate(messages):
    """Whether the roles take turns as those templates count them: tool results, replies with calls and a first system message are left out."""
    m = messages[messages[0]["role"] == "system":]
    roles = [x["role"] for x in m if x["role"] == "user" or x["role"] == "assistant" and not x.get("tool_calls")]
    return all((r == "user") == (i % 2 == 0) for i, r in enumerate(roles))


def fill(turn, body):
    """Placeholders in a turn, taken from the request's tool results and user messages: "$VIEW" (the
    session view's path, the newest mention), "$ELIDED_OFFSET" / "$ELIDED_LIMIT" (from the first elided tool output),
    "$CUT_OFFSET" / "$CUT_LIMIT" (from the first result with a part left out) and "$NOTED" (the command a note names for
    a long message, up to the number of its first byte)."""
    t = json.dumps(turn)
    def text(c):  # content is a string, or a list of parts (text and images)
        return c if isinstance(c, str) else "\n".join(p.get("text") or "" for p in c or [])
    outs = "\n".join(text(x.get("content")) for x in json.loads(body).get("messages", []) if x.get("role") in ("tool", "user"))
    if "$VIEW" in t:
        m = re.findall(r'(/[^\s"\\]*/view-\d+\.txt)', outs)
        t = t.replace("$VIEW", m[-1] if m else "/no-view-in-request")
    if "$ELIDED_" in t:
        m = re.search(r"\(offset=(\d+), limit=(\d+)\)", outs)
        t = t.replace('"$ELIDED_OFFSET"', m.group(1) if m else "0").replace('"$ELIDED_LIMIT"', m.group(2) if m else "0")
    if "$CUT_" in t:
        m = re.search(r"left out here.*?\(offset=(\d+), limit=(\d+)\)", outs)
        t = t.replace('"$CUT_OFFSET"', m.group(1) if m else "0").replace('"$CUT_LIMIT"', m.group(2) if m else "0")
    if "$NOTED" in t:
        m = re.search(r"use bash, (sed .*? \| tail -c )\+1 ", outs)
        t = t.replace("$NOTED", json.dumps(m.group(1))[1:-1] if m else "false no-command-in-request ")
    return json.loads(t)


def send(conn, data):
    if split <= 0:
        conn.sendall(data)
        return
    for i in range(0, len(data), split):
        conn.sendall(data[i:i + split])
        time.sleep(0.0005)


def handle(conn, cid=0):
    """Serve one request; False when the client closed the connection first."""
    global served, cache, asked_so_far
    try:
        buf = b""
        while b"\r\n\r\n" not in buf:
            chunk = conn.recv(65536)
            if not chunk:
                return False
            buf += chunk
        head, rest = buf.split(b"\r\n\r\n", 1)
        lines = head.decode().split("\r\n")
        method, path, _ = lines[0].split(" ", 2)
        hdrs = {l.split(":", 1)[0].lower(): l.split(":", 1)[1].strip() for l in lines[1:] if ":" in l}
        n = int(hdrs.get("content-length", "0"))
        while len(rest) < n:
            rest += conn.recv(65536)
        if path.endswith("/models"):
            m = {"id": "fake-model"}
            if int(opt["--ctx"]):
                m["max_model_len"] = int(opt["--ctx"])
            extra = [{"id": x, "context_length": 64000} for x in opt["--models"].split(",") if x]
            listing = {"data": [m] + extra}
            if opt["--caps"]:  # llama.cpp's "models" list beside "data": what the model takes
                listing["models"] = [{"name": "fake-model", "model": "fake-model", "capabilities": opt["--caps"].split(",")}]
            body = json.dumps(listing).encode()
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
            return
        req = json.loads(rest)
        if opt["--raw"]:
            with lock, open(opt["--raw"], "ab") as f:
                f.write(rest + b"\0")
        if opt["--pair"] != "1" and (req.get("chat_template_kwargs") or {}).get("enable_thinking") is False and req.get("reasoning_effort") not in (None, "off"):
            with lock:
                if opt["--log"]:
                    with open(opt["--log"], "a") as f:
                        f.write(json.dumps(dict(req, _path=path, _auth=hdrs.get("authorization", ""))) + "\n")
            msg = ("\n------------\nWhile executing CallExpression at line 116, column 28 in source:\n"
                   "...{{- raise_exception('Conflicting thinking settings: enable_...\n                ^\n"
                   "Error: Jinja Exception: Conflicting thinking settings: enable_thinking=false with reasoning_effort="
                   + str(req["reasoning_effort"]) + ".")
            body = json.dumps({"error": {"code": 500, "message": msg, "type": "server_error"}}).encode()
            conn.sendall(b"HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
            return True
        with lock:
            asked = next((m.get("content") for m in req.get("messages", []) if m.get("role") == "user"), None)
            mine = next((t for t in named if t["for"] == asked), None)
            if mine:
                named.remove(mine)
            while not mine:
                k = min(served, len(script) - 1)
                first = held.setdefault(k, time.time())
                if not script[k].get("hold") or time.time() - first < script[k]["hold"] or k == len(script) - 1:
                    break
                served += 1  # the window is over: this request gets the next turn
            extra, window = {}, int(opt["--window"])
            asked_so_far += 1
            if opt["--shrink"]:
                after, less = map(int, opt["--shrink"].split(","))
                window = less if asked_so_far > after else window
            n = count(rest) if window else 0
            if window:
                asked_for = req.get("max_tokens") or 0
                over = n + asked_for * int(opt["--strict"]) > window
                extra = {"_tokens": n, "_refused": over}
            if opt["--alternate"] == "1" and not alternate(req["messages"]):
                turn = {"status": 400, "content": "After the optional system message, conversation roles must alternate user/assistant/user/assistant/..."}
                if mine:
                    named.append(mine)
            elif window and over:  # refused: no turn used
                turn = {"status": 400, "content": opt["--refuse"].format(window=window, n=n, m=asked_for, cut=min(n, window - asked_for + 1))}
                if mine:
                    named.append(mine)
            else:
                turn = fill(mine or script[k], rest.decode("utf-8", "replace"))
                if window:
                    prompt = json.dumps([req.get("tools"), req.get("messages")]).encode()
                    new = 1 - shared(cache, prompt) / len(prompt) if opt["--usage"] == "new" else 1
                    cache = prompt
                    turn.setdefault("usage", {"prompt_tokens": max(int(n * new), 1), "completion_tokens": 10})
                if not mine and not script[k].get("hold"):
                    served += 1
            if opt["--log"]:
                with open(opt["--log"], "a") as f:
                    f.write(json.dumps(dict(req, _path=path, _auth=hdrs.get("authorization", ""), **extra, **({"_conn": cid, "_t": time.monotonic()} if keepalive else {}))) + "\n")
        if turn.get("delay"):
            time.sleep(turn["delay"])
        while turn.get("until") and not os.path.exists(turn["until"]):
            time.sleep(0.005)
        if turn.get("end") == "reset":
            conn.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        if turn.get("drop"):
            conn.close()
            return False
        status = turn.get("status", 200)
        if status != 200:
            body = turn["body"].encode() if turn.get("body") else json.dumps({"error": {"message": turn.get("content", "boom")}}).encode()
            extra = "".join(f"{h}: {v}\r\n" for h, v in turn.get("headers", {}).items()).encode()
            conn.sendall(b"HTTP/1.1 %d Err\r\n%sContent-Length: %d\r\n\r\n" % (status, extra, len(body)) + body)
            return
        if "page" in turn:
            body = turn["page"].encode()
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
            return
        if "cut" in turn:
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
            for part in events(turn, req.get("model", ""), parts=True)[:turn["cut"]]:
                conn.sendall(b"%x\r\n" % len(part) + part + b"\r\n")
            if turn.get("end") == "clean":
                conn.sendall(b"0\r\n\r\n")
            if turn.get("end") == "damaged":
                conn.sendall(b"zz\r\n")
            if turn.get("end") == "reset":
                time.sleep(0.2)  # the client reads what was sent before the reset throws it away
            conn.close()
            return False
        if turn.get("hang"):
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" + b"".join(events(turn, req.get("model", ""), parts=True)[:-3]))
            time.sleep(60)
            return False
        if turn.get("pace") and mode == "chunked":
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
            for part in events(turn, req.get("model", ""), parts=True):
                conn.sendall(b"%x\r\n" % len(part) + part + b"\r\n")
                time.sleep(turn["pace"])
            conn.sendall(b"0\r\n\r\n")
            return
        data = events(turn, req.get("model", ""))
        if mode == "chunked":
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
            wire = bytearray()  # grown in place: a reply of megabytes stays quick
            for i in range(0, len(data), 61):
                part = data[i:i + 61]
                wire += b"%x\r\n" % len(part) + part + b"\r\n"
            send(conn, wire + b"0\r\n\r\n")
        elif mode == "length":
            send(conn, b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: %d\r\n\r\n" % len(data) + data)
        else:
            send(conn, b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" + data)
        return True
    except (BrokenPipeError, ConnectionResetError):
        return False
    finally:
        if not keepalive:
            conn.close()


keepalive = opt["--keepalive"] == "1"
conns = 0


def quiet(c, cid):
    try:
        while handle(c, cid) is not False and keepalive and mode != "close":
            pass
        c.close()
    except OSError:  # the client closed first (awl stops at [DONE]); over TLS that is an SSLEOFError
        pass


s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(opt["--port"])))
s.listen(16)
print(s.getsockname()[1], flush=True)
while True:
    c, _ = s.accept()
    if opt["--cert"]:
        import ssl
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(opt["--cert"], opt["--key"])
        try:
            c = ctx.wrap_socket(c, server_side=True)
        except ssl.SSLError:
            c.close()
            continue
    conns += 1
    threading.Thread(target=quiet, args=(c, conns), daemon=True).start()
