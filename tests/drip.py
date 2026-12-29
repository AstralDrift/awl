#!/usr/bin/env python3
"""A server that never stops sending and never says anything new (stdlib only). Usage: drip.py KIND
Prints its port. The model list is whole, but for the kind list. A model request, or any other GET (fetch), gets by KIND:
  ping   an SSE comment every 0.2 s and no token
  late   one word, then comments
  empty  one word, then empty deltas
  slow   comments for 3 s, then a whole reply
  done   a whole reply, comments after its [DONE]
  usage  a word and a usage count, comments for 3 s, then the rest of the reply
  calls  one word, then empty pieces of a tool call
  big    a whole long reply at once
  words  one word every 0.7 s, six of them, then the end
  error  HTTP 500 with a body that comes byte by byte
  head   header lines without end
  flood  header lines without end and without a pause
  line   one header line without end, a byte every 0.2 s
  rush   one word, then comments without a pause
  last   no word, and after the last chunk header lines without end and without a pause
  dead   the first request's connection takes no packet any more, as after a lost NAT entry; the next one gets a reply
  page   (GET) a line of text every 0.2 s
  list   the model list byte by byte
"""
import ctypes
import fcntl
import json
import socket
import struct
import sys
import threading
import time

kind = sys.argv[1]
asked = 0
OK = b"HTTP/1.1 200 OK\r\nContent-Type: %s\r\nTransfer-Encoding: chunked\r\n\r\n"


def handle(c):
    global asked
    def chunk(s):
        c.sendall(b"%x\r\n%s\r\n" % (len(s), s))

    def delta(d, fin=None):
        chunk(b"data: " + json.dumps({"choices": [{"index": 0, "delta": d, "finish_reason": fin}]}).encode() + b"\n\n")

    def forever(what):
        while True:
            what()
            time.sleep(0.2)

    def ping():
        chunk(b": ping\n\n")

    head = b""
    while b"\r\n\r\n" not in head:
        head += c.recv(65536) or b"\r\n\r\n"
    if not head.strip():  # closed without a request: awl's look whether the server takes a connection
        return
    get = head.startswith(b"GET ")
    if get and b"/models" in head.split(b"\r\n")[0]:
        body = b'{"data":[{"id":"m"}]}'
        c.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: %d\r\n\r\n" % (9999 if kind == "list" else len(body)))
        if kind == "list":
            forever(lambda: c.sendall(b" "))
        c.sendall(body)
        return
    def headers():
        c.sendall(b"HTTP/1.1 200 OK\r\n")
        if kind == "line":
            forever(lambda: c.sendall(b"x"))
        while kind == "flood":
            c.sendall(b"X-More: 1\r\n" * 2000)
        forever(lambda: c.sendall(b"X-More: 1\r\n"))

    if get:
        if kind in ("head", "flood"):
            headers()
        c.sendall(OK % b"text/plain")
        forever(lambda: chunk(b"tick\n"))
    n = int(next(x for x in head.split(b"\r\n") if x.lower().startswith(b"content-length:")).split(b":")[1])
    n -= len(head) - head.index(b"\r\n\r\n") - 4
    while n > 0:
        n -= len(c.recv(65536))
    asked += 1
    if kind == "dead" and asked == 1:
        none = ctypes.create_string_buffer(struct.pack("HBBI", 6, 0, 0, 0))  # BPF: keep no byte of any packet
        c.setsockopt(socket.SOL_SOCKET, 26, struct.pack("HP", 1, ctypes.addressof(none)))  # SO_ATTACH_FILTER
        time.sleep(600)
    if kind == "error":
        c.sendall(b"HTTP/1.1 500 Err\r\nContent-Length: 4000\r\n\r\n")
        forever(lambda: c.sendall(b"x"))
    if kind in ("head", "flood", "line"):
        headers()
    c.sendall(OK % b"text/event-stream")
    if kind == "last":
        c.sendall(b"0\r\n")
        while True:
            c.sendall(b"X-More: 1\r\n" * 2000)
    if kind == "slow":
        for _ in range(15):
            ping()
            time.sleep(0.2)
    if kind == "words":
        for i in range(6):
            delta({"content": f"w{i} "})
            time.sleep(0.7)
    if kind != "ping":
        delta({"content": "hello"})
    if kind == "usage":
        chunk(b'data: {"choices":[],"usage":{"prompt_tokens":5,"completion_tokens":2}}\n\n')
        for _ in range(15):
            ping()
            time.sleep(0.2)
        delta({"content": " again"})
    if kind == "big":
        for i in range(8000):
            delta({"content": f"line {i} of a long reply\n"})
    if kind in ("dead", "slow", "done", "words", "usage", "big"):
        delta({}, "stop")
        chunk(b"data: [DONE]\n\n")
        if kind != "done":
            c.sendall(b"0\r\n\r\n")
            return
    while kind == "rush":
        c.sendall(b"8\r\n: ping\n\n\r\n" * 500)
    if kind == "empty":
        forever(lambda: delta({"content": ""}))
    if kind == "calls":
        forever(lambda: delta({"tool_calls": [{"index": 0, "function": {"arguments": ""}}]}))
    forever(ping)


def quiet(c):
    try:
        handle(c)
    except OSError:
        pass
    c.close()


if kind == "dead":  # runs in a network of its own, whose loopback is down
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as u:
        fcntl.ioctl(u, 0x8914, struct.pack("16sH22x", b"lo", 1))  # SIOCSIFFLAGS, IFF_UP
s = socket.create_server(("127.0.0.1", 0))
print(s.getsockname()[1], flush=True)
while True:
    threading.Thread(target=quiet, args=(s.accept()[0],), daemon=True).start()
