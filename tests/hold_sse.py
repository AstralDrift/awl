#!/usr/bin/env python3
"""A keep-alive model server for one check (stdlib only): does the server see awl drop a connection
while a sandboxed background job runs? The job's waiter forks without exec, so it holds a copy of the
socket, and only shutdown() ends the connection for the server.

Usage: hold_sse.py   (prints the port, then serves one awl run)
Turn 1 starts a background job, turn 2 runs `sleep 2`; 0.3 s after reply 2 the server sends one stray
byte, so awl drops the connection before its next request. The second line printed is how many seconds
after that byte the connection ended for the server: ~1.7 when awl's drop reaches it, more than 4 when
it ends only with awl (turn 3 runs `sleep 3`).
"""
import json
import socket
import threading
import time

TURNS = [{"command": "sleep 10", "background": True}, {"command": "sleep 2"}, {"command": "sleep 3"}, None]
served = 0


def ev(delta, finish=None):
    return b"data: " + json.dumps({"choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}).encode() + b"\n\n"


def reply(turn, k):
    if turn is None:
        evs = [ev({"content": "Done."}), ev({}, "stop")]
    else:
        call = {"index": 0, "id": "c%d" % k, "type": "function", "function": {"name": "bash", "arguments": json.dumps(turn)}}
        evs = [ev({"tool_calls": [call]}), ev({}, "tool_calls")]
    evs.append(b"data: [DONE]\n\n")
    chunks = b"".join(b"%x\r\n" % len(e) + e + b"\r\n" for e in evs)
    return b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n" + chunks + b"0\r\n\r\n"


def handle(c):
    global served
    buf = b""
    while True:
        while b"\r\n\r\n" not in buf:
            d = c.recv(65536)
            if not d:
                return
            buf += d
        head, _, rest = buf.partition(b"\r\n\r\n")
        n = 0
        for line in head.split(b"\r\n")[1:]:
            if line.lower().startswith(b"content-length:"):
                n = int(line.split(b":")[1])
        while len(rest) < n:
            rest += c.recv(1 << 20)
        buf = rest[n:]
        if head.startswith(b"GET"):
            m = b'{"data":[{"id":"m"}]}'
            c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n" % len(m) + m)
            continue
        k = served
        served += 1
        c.sendall(reply(TURNS[min(k, len(TURNS) - 1)], k))
        if k == 1:
            time.sleep(0.3)
            c.sendall(b"X")
            t0 = time.time()
            c.settimeout(30)
            try:
                while c.recv(1):
                    pass
            except OSError:
                pass
            print("%.1f" % (time.time() - t0), flush=True)
            return


s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(8)
print(s.getsockname()[1], flush=True)
while True:
    conn, _ = s.accept()
    threading.Thread(target=handle, args=(conn,), daemon=True).start()
