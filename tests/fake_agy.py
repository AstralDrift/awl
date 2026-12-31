#!/usr/bin/env python3
"""A stand-in for `agy acp` (Antigravity CLI 1.6.6), with the messages the real one sends.

$FAKE_AGY_LOG: every message it got, one a line, after a line with its arguments. The prompt says what it does:
  write FILE     asks to write "Hello from agy" there, and does if allowed; a no ends its turn, as agy's does
  outside CMD    asks to run CMD outside its sandbox (and runs nothing)
  hang           never ends its turn
  anything else  answers at once
With any argument but `acp` it exits 2, as an agy too old for it does."""
import json
import os
import signal
import sys

LOG = open(os.environ["FAKE_AGY_LOG"], "a", buffering=1)
LOG.write(json.dumps({"argv": sys.argv[1:], "pid": os.getpid()}) + "\n")
if sys.argv[1:2] != ["acp"]:
    sys.exit(2)
ID = "conv-acp-1"


def send(**m):
    # agy's lines come in pieces of any size
    text = json.dumps({"jsonrpc": "2.0", **m}) + "\n"
    for part in (text[:7], text[7:]):
        sys.stdout.write(part)
        sys.stdout.flush()


def update(**u):
    send(method="session/update", params={"sessionId": ID, "update": u})


def read():
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    LOG.write(line)
    return json.loads(line)


def allowed(**call):
    call = {"sessionUpdate": "tool_call", "toolCallId": "t1", "status": "pending", **call}
    send(id="1", method="session/request_permission", params={"sessionId": ID, "toolCall": call, "options": [
        {"optionId": "always", "name": "Always", "kind": "allow_always"}, {"optionId": "allow", "name": "Allow", "kind": "allow_once"},
        {"optionId": "deny", "name": "Deny", "kind": "reject_once"}]})
    return read()["result"]["outcome"].get("optionId") == "allow"


def turn(prompt):
    what, _, arg = prompt.partition(" ")
    if what == "hang":
        signal.pause()
    if what == "write":
        text = "Hello from agy\n"
        if not allowed(name="write_file", kind="edit", title="File x", rawInput={"Content": text, "Path": arg}, content=[{"type": "diff", "path": arg, "newText": text}]):
            return
        open(arg, "w").write(text)
    if what == "outside" and not allowed(name="run_command", kind="execute", title=arg, rawInput={"CommandLine": arg, "BypassSandbox": True}):
        return
    update(sessionUpdate="agent_message_chunk", content={"type": "text", "text": "agy "}, messageId="s")
    update(sessionUpdate="agent_message_chunk", content={"type": "text", "text": "did it"}, messageId="s")


while True:
    m = read()
    method, result = m.get("method"), {}
    if method == "session/new":
        result = {"sessionId": ID}
    elif method == "session/set_model" and m["params"]["modelId"] == "gem-gone":
        send(id=m["id"], error={"code": -32602, "message": "Unknown model ID: gem-gone"})
        continue
    elif method == "session/prompt":
        turn(m["params"]["prompt"][0]["text"])
        result = {"stopReason": "end_turn", "usage": {"inputTokens": 50, "outputTokens": 9, "thoughtTokens": 1}}
    send(id=m["id"], result=result)
