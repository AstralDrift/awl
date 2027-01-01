#!/usr/bin/env python3
"""A small TLS 1.2 and 1.3 server that sends awl damaged messages. awl must report each as an error of that connection.
Usage: bad_tls.py AWL                       the cases below, with `awl -p` and with fetch in the middle of a run
       bad_tls.py AWL --runs N [--seed S]   N runs of `awl -p`, each with messages changed at random from S on
It takes loopback only, and openssl to make its certificates."""
import argparse
import collections
import hashlib
import hmac
import json
import os
import random
import re
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor

SEQUENCE, BIT_STRING, OID = 0x30, 0x03, 0x06
HANDSHAKE, APPLICATION, ALERT, CHANGE_CIPHER = 22, 23, 21, 20
HELLO, TICKET, ENCRYPTED_EXTENSIONS, CERTIFICATE, KEY_EXCHANGE, HELLO_DONE, VERIFY, FINISHED, KEY_UPDATE = 2, 4, 8, 11, 12, 14, 15, 20, 24
VERSIONS = {"1.2": 0x0303, "1.3": 0x0304}
P25519 = 2**255 - 19


def u16(n):
    return struct.pack(">H", n & 0xffff)


def u24(n):
    return struct.pack(">I", n & 0xffffff)[1:]


def message(kind, body):
    return bytes([kind]) + u24(len(body)) + body


# ---- the cryptography, for one cipher: ChaCha20-Poly1305 with SHA-256, x25519 and RSA ----

def x25519(scalar, point):
    k = int.from_bytes(scalar, "little") & ~7 & (2**254 - 1) | 2**254
    x1 = int.from_bytes(point, "little") & (2**255 - 1)
    x2, z2, x3, z3, swap = 1, 0, x1, 1, 0
    for t in range(254, -1, -1):
        bit = k >> t & 1
        if swap ^ bit:
            x2, x3, z2, z3 = x3, x2, z3, z2
        swap = bit
        a, b, c, d = x2 + z2, x2 - z2, x3 + z3, x3 - z3
        aa, bb, da, cb = a * a % P25519, b * b % P25519, d * a % P25519, c * b % P25519
        e = aa - bb
        x3, z3 = (da + cb) ** 2 % P25519, x1 * (da - cb) ** 2 % P25519
        x2, z2 = aa * bb % P25519, e * (aa + 121665 * e) % P25519
    if swap:
        x2, z2 = x3, z3
    return (x2 * pow(z2, P25519 - 2, P25519) % P25519).to_bytes(32, "little")


def chacha(key, count, nonce):
    m = 0xffffffff
    start = [0x61707865, 0x3320646e, 0x79622d32, 0x6b206574, *struct.unpack("<8I", key), count, *struct.unpack("<3I", nonce)]
    s = start[:]
    for i in range(20):
        for q in range(4):
            a, b, c, d = (q, 4 + q, 8 + q, 12 + q) if i % 2 == 0 else (q, 4 + (q + 1) % 4, 8 + (q + 2) % 4, 12 + (q + 3) % 4)
            for left, right in ((16, 12), (8, 7)):
                s[a] = s[a] + s[b] & m
                x = s[d] ^ s[a]
                s[d] = (x << left | x >> 32 - left) & m
                s[c] = s[c] + s[d] & m
                x = s[b] ^ s[c]
                s[b] = (x << right | x >> 32 - right) & m
    return struct.pack("<16I", *(x + y & m for x, y in zip(s, start)))


def crypt(key, nonce, text):
    pad = b"".join(chacha(key, 1 + i, nonce) for i in range((len(text) + 63) // 64))[:len(text)]
    return (int.from_bytes(text, "little") ^ int.from_bytes(pad, "little")).to_bytes(len(text), "little")


def tag(key, nonce, sealed, extra):
    once = chacha(key, 0, nonce)[:32]
    r, total = int.from_bytes(once[:16], "little") & 0x0ffffffc0ffffffc0ffffffc0fffffff, 0
    text = extra + bytes(-len(extra) % 16) + sealed + bytes(-len(sealed) % 16) + struct.pack("<QQ", len(extra), len(sealed))
    for i in range(0, len(text), 16):
        total = (total + int.from_bytes(text[i:i + 16] + b"\1", "little")) * r % (2**130 - 5)
    return (total + int.from_bytes(once[16:], "little") & 2**128 - 1).to_bytes(16, "little")


def sha(b):
    return hashlib.sha256(b).digest()


def mac(key, b):
    return hmac.new(key, b, hashlib.sha256).digest()


def expand(secret, label, context, n):
    info = u16(n) + bytes([6 + len(label)]) + b"tls13 " + label + bytes([len(context)]) + context
    return mac(secret, info + b"\1")[:n]


def prf(secret, seed, n):
    out, a = b"", seed
    while len(out) < n:
        a = mac(secret, a)
        out += mac(secret, a + seed)
    return out[:n]


class Rsa:
    def __init__(self, der):
        self.n, _, self.d, self.p, self.q = (int.from_bytes(x[1], "big") for x in tree(der)[0][1][1:6])
        self.size = (self.n.bit_length() + 7) // 8

    def raw(self, b):
        c = int.from_bytes(b, "big")
        mp, mq = pow(c, self.d % (self.p - 1), self.p), pow(c, self.d % (self.q - 1), self.q)
        return (mq + (mp - mq) * pow(self.q, -1, self.p) % self.p * self.q).to_bytes(self.size, "big")

    def pkcs1(self, b):
        t = bytes.fromhex("3031300d060960864801650304020105000420") + sha(b)
        return self.raw(b"\0\1" + b"\xff" * (self.size - len(t) - 3) + b"\0" + t)

    def pss(self, b):
        salt = b"s" * 32
        h = sha(bytes(8) + sha(b) + salt)
        block = bytes(self.size - 32 - 32 - 2) + b"\1" + salt
        mask = b"".join(sha(h + struct.pack(">I", i)) for i in range(len(block) // 32 + 1))
        masked = bytes(x ^ y for x, y in zip(block, mask))
        return self.raw(bytes([masked[0] & 0x7f]) + masked[1:] + h + b"\xbc")


# ---- DER: a tree of [tag, content or children], so that a change deep inside keeps the lengths around it right ----

def tree(b):
    out, i = [], 0
    while i < len(b):
        kind, n, i = b[i], b[i + 1], i + 2
        if n & 0x80:
            k = n & 0x7f
            n, i = int.from_bytes(b[i:i + k], "big"), i + k
        body, i = b[i:i + n], i + n
        if len(body) != n:
            raise ValueError("cut short")
        out.append([kind, tree(body) if kind & 0x20 else body])
    return out


def der_len(n):
    if n < 0x80:
        return bytes([n])
    b = n.to_bytes((n.bit_length() + 7) // 8, "big")
    return bytes([0x80 | len(b)]) + b


def der(nodes):
    out = b""
    for node in nodes:
        body = der(node[1]) if isinstance(node[1], list) else node[1]
        out += bytes([node[0]]) + (node[2] if len(node) > 2 else der_len(len(body))) + body
    return out


def every(nodes):
    for node in nodes:
        yield nodes, node
        if isinstance(node[1], list):
            yield from every(node[1])


def certificate(b, change):
    t = tree(b)
    change(t[0][1])
    return der(t)


# ---- one connection ----

class Over(Exception):
    pass


class Sealed:
    """One direction's keys, for either version"""

    def __init__(self, version, key, iv, secret=b""):
        self.version, self.key, self.iv, self.seq, self.secret = version, key, iv, 0, secret

    def nonce(self):
        n = int.from_bytes(self.iv, "big") ^ self.seq
        self.seq += 1
        return n.to_bytes(12, "big")

    def seal(self, kind, text, inner=None):
        if self.version == "1.3":
            text = text + bytes([kind]) if inner is None else inner
            head = bytes([APPLICATION]) + b"\3\3" + u16(len(text) + 16)
            extra = head
        else:
            head = bytes([kind]) + b"\3\3" + u16(len(text) + 16)
            extra = struct.pack(">Q", self.seq) + head[:3] + u16(len(text))
        nonce = self.nonce()
        sealed = crypt(self.key, nonce, text)
        return head + sealed + tag(self.key, nonce, sealed, extra)

    def renew(self):
        """A key update: the record, after which these keys are the next ones"""
        b = self.seal(HANDSHAKE, message(KEY_UPDATE, b"\0"))
        secret = expand(self.secret, b"traffic upd", b"", 32)
        self.__init__(self.version, expand(secret, b"key", b"", 32), expand(secret, b"iv", b"", 12), secret)
        return b

    def open(self, body):
        text = crypt(self.key, self.nonce(), body[:-16])
        return text.rstrip(b"\0")[:-1] if self.version == "1.3" else text


class Connection:
    """`plan` changes what is sent: plan.chain the certificates, plan.message a message before it goes into the transcript,
    plan.record the record it is sent in (or many, one after the other), plan.wire the bytes at the end, and plan.after gives
    records to send after the handshake and between the parts of the answer"""

    def __init__(self, sock, version, keys, plan):
        self.sock, self.version, self.keys, self.plan = sock, version, keys, plan
        self.left, self.said = b"", b""

    def take(self, n):
        while len(self.left) < n:
            b = self.sock.recv(65536)
            if not b:
                raise Over
            self.left += b
        out, self.left = self.left[:n], self.left[n:]
        return out

    def record(self):
        head = self.take(5)
        return head[0], self.take(struct.unpack(">H", head[3:])[0])

    def send(self, b):
        for part in [b] if isinstance(b, bytes) else b:
            self.sock.sendall(self.plan.wire(part))

    def flight(self, *parts):
        """(name, kind of message, body) each through the plan and into the transcript"""
        out = []
        for name, kind, body in parts:
            m = self.plan.message(name, message(kind, body))
            self.said += m
            out.append((name, m))
        return out

    def run(self, answer):
        kind, hello = self.record()
        if kind != HANDSHAKE:
            raise Over
        self.said = hello
        self.random, self.session = hello[6:38], hello[39:39 + hello[38]]
        self.server_random = b"R" * 32
        inward, outward = (self.tls13 if self.version == "1.3" else self.tls12)(hello)
        for b in self.plan.after(outward):
            self.send(b)
        got = b""
        while b"\r\n\r\n" not in got:
            _, body = self.record()
            got += inward.open(body)
        head, _, body = got.partition(b"\r\n\r\n")
        size = int((re.search(rb"(?i)content-length: (\d+)", head) or [0, 0])[1])
        while len(body) < size:
            body += inward.open(self.record()[1])
        text = answer(head)
        for i in range(0, len(text), 400):
            for b in self.plan.after(outward):
                self.send(b)
            self.send(self.plan.record("answer", lambda t=text[i:i + 400]: outward.seal(APPLICATION, t), outward))
        self.send(outward.seal(ALERT, b"\1\0"))

    def server_hello(self, suite, extensions):
        return b"\3\3" + self.server_random + bytes([len(self.session)]) + self.session + suite + b"\0" + u16(len(extensions)) + extensions

    def tls13(self, hello):
        secret = b"k" * 32
        at = hello.index(b"\0\x1d\0\x20", hello.index(b"\0\x33"))
        shared = x25519(secret, hello[at + 4:at + 36])
        share = b"\0\x1d\0\x20" + x25519(secret, (9).to_bytes(32, "little"))
        ((name, m),) = self.flight(("hello", HELLO, self.server_hello(b"\x13\x03", b"\0\x2b\0\2\3\4" + b"\0\x33" + u16(len(share)) + share)))
        self.send(self.plan.record(name, lambda: bytes([HANDSHAKE]) + b"\3\3" + u16(len(m)) + m) + bytes([CHANGE_CIPHER]) + b"\3\3\0\1\1")
        early = mac(b"\0", bytes(32))
        handshake = mac(expand(early, b"derived", sha(b""), 32), shared)
        master = mac(expand(handshake, b"derived", sha(b""), 32), bytes(32))

        def keys(secret):
            return Sealed("1.3", expand(secret, b"key", b"", 32), expand(secret, b"iv", b"", 12), secret)
        client, server = (expand(handshake, side + b" hs traffic", sha(self.said), 32) for side in (b"c", b"s"))
        inward, outward = keys(client), keys(server)
        chain = b"".join(u24(len(c)) + c + b"\0\0" for c in self.plan.chain(self.keys.chain))
        for name, kind, body in (
            ("extensions", ENCRYPTED_EXTENSIONS, lambda: b"\0\0"),
            ("certificate", CERTIFICATE, lambda: b"\0" + u24(len(chain)) + chain),
            ("verify", VERIFY, lambda: self.signed(b"\x08\x04", self.keys.rsa.pss(b" " * 64 + b"TLS 1.3, server CertificateVerify\0" + sha(self.said)))),
            ("finished", FINISHED, lambda: mac(expand(server, b"finished", b"", 32), sha(self.said))),
        ):
            for name, m in self.flight((name, kind, body())):
                self.send(self.plan.record(name, lambda m=m: outward.seal(HANDSHAKE, m), outward))
        done = sha(self.said)
        while True:
            kind, body = self.record()
            if kind == APPLICATION:
                inward.open(body)
                break
            if kind != CHANGE_CIPHER:
                raise Over
        return tuple(keys(expand(master, side + b" ap traffic", done, 32)) for side in (b"c", b"s"))

    def signed(self, scheme, signature):
        return scheme + u16(len(signature)) + signature

    def tls12(self, hello):
        secret = b"k" * 32
        chain = b"".join(u24(len(c)) + c for c in self.plan.chain(self.keys.chain))
        share = b"\3\0\x1d\x20" + x25519(secret, (9).to_bytes(32, "little"))
        for name, m in self.flight(
            ("hello", HELLO, self.server_hello(b"\xcc\xa8", b"")),
            ("certificate", CERTIFICATE, u24(len(chain)) + chain),
            ("key exchange", KEY_EXCHANGE, share + self.signed(b"\x04\x01", self.keys.rsa.pkcs1(self.random + self.server_random + share))),
            ("hello done", HELLO_DONE, b""),
        ):
            self.send(self.plan.record(name, lambda m=m: bytes([HANDSHAKE]) + b"\3\3" + u16(len(m)) + m))
        inward = None
        while True:
            kind, body = self.record()
            if kind == ALERT:
                raise Over
            if kind == CHANGE_CIPHER:
                continue
            if inward:
                self.said += inward.open(body)
                break
            self.said += body
            shared = x25519(secret, body[5:37])
            master = prf(shared, b"master secret" + self.random + self.server_random, 48)
            block = prf(master, b"key expansion" + self.server_random + self.random, 88)
            inward, outward = Sealed("1.2", block[:32], block[64:76]), Sealed("1.2", block[32:64], block[76:88])
        ((name, m),) = self.flight(("finished", FINISHED, prf(master, b"server finished" + sha(self.said), 12)))
        self.send(bytes([CHANGE_CIPHER]) + b"\3\3\0\1\1" + self.plan.record(name, lambda: outward.seal(HANDSHAKE, m), outward))
        return inward, outward


class Plan:
    """Nothing is changed"""

    def __init__(self, certificate=None, record=None, after=None):
        self.one, self.in_place, self.extra = certificate, record or {}, after

    def chain(self, chain):
        return chain if self.one is None else [self.one(chain[0])]

    def message(self, _name, m):
        return m

    def record(self, name, seal, keys=None):
        return self.in_place[name](keys) if name in self.in_place else seal()

    def wire(self, b):
        return b

    def after(self, keys):
        extra, self.extra = self.extra, None
        return extra(keys) if extra else []


# ---- the cases ----

def parts(change):
    """A certificate with one part of what is signed changed: 3 issuer, 4 validity, 5 subject, 6 public key, 7 extensions"""
    return lambda b: certificate(b, lambda c: change(c[0][1]))


def put(node, i, value):
    node[i] = value


CERTIFICATES = {
    "empty": lambda b: b"",
    "one byte": lambda b: b[:1],
    "cut in its head": lambda b: b[:3],
    "cut in the middle": lambda b: b[:60],
    "without its last byte": lambda b: b[:-1],
    "a length past its end": lambda b: b"\x30\x84\xff\xff\xff\xff" + b[4:],
    "a length of too many bytes": lambda b: b"\x30\xff" + b[4:],
    "nothing in it": lambda b: b"\x30\0",
    "a public key without bytes": parts(lambda c: put(c[6][1], 1, [BIT_STRING, b""])),
    "a public key cut short": parts(lambda c: put(c[6][1], 1, [BIT_STRING, c[6][1][1][1][:9]])),
    "a validity without times": parts(lambda c: put(c, 4, [SEQUENCE, []])),
    "extensions without end": parts(lambda c: c[7][1][0][1].append([SEQUENCE, [[OID, b"\x55\x1d\x11"]]])),
    "another key than it is signed with": parts(lambda c: put(c[6][1][1], 1, bytes(200))),
}
ZEROS = bytes(20)
SHORT = bytes([APPLICATION]) + b"\3\3\0\3abc"
RECORDS = {
    "1.2": {
        "a finished message without its content": dict(record={"finished": lambda keys: keys.seal(HANDSHAKE, message(FINISHED, b""))}),
    },
    "1.3": {
        "a certificate record of zeros": dict(record={"certificate": lambda keys: keys.seal(HANDSHAKE, b"", ZEROS)}),
        "a certificate record of nothing": dict(record={"certificate": lambda keys: keys.seal(HANDSHAKE, b"", b"")}),
    },
}
AFTER = {
    "1.2": {
        "a record shorter than its tag": lambda keys: [SHORT],
        "an empty handshake record": lambda keys: [keys.seal(HANDSHAKE, b"")],
        "a key update, which TLS 1.2 has not": lambda keys: [keys.seal(HANDSHAKE, message(KEY_UPDATE, b"\0"))],
    },
    "1.3": {
        "a record shorter than its tag": lambda keys: [SHORT],
        "a record of zeros": lambda keys: [keys.seal(APPLICATION, b"", ZEROS)],
        "an empty handshake record": lambda keys: [keys.seal(HANDSHAKE, b"")],
        "a handshake record of two bytes": lambda keys: [keys.seal(HANDSHAKE, b"\4\0")],
        "a key update without its byte": lambda keys: [keys.seal(HANDSHAKE, message(KEY_UPDATE, b""))],
    },
}


class Endless(Plan):
    """Records without a byte of the answer, for as long as awl listens: `where` a record of the handshake, or how many times
    plan.after is asked before (0 after the handshake, 1 before the answer, 2 in it)"""

    def __init__(self, where, piece, pause, sent):
        super().__init__()
        self.where, self.piece, self.pause, self.sent, self.asked = where, piece, pause, sent, -1

    def again(self, keys):
        while True:
            yield self.piece(keys) if self.pause else b"".join(self.piece(keys) for _ in range(100))
            self.sent.append(1)
            time.sleep(self.pause)

    def record(self, name, seal, keys=None):
        return self.again(keys) if name == self.where else seal()

    def after(self, keys):
        self.asked += 1
        return self.again(keys) if self.asked == self.where else []


def without_text(keys):
    return keys.seal(APPLICATION, b"")


class Slow(Plan):
    """The answer in one record whose four parts take 3.2 s to arrive"""
    pace = .8

    def record(self, name, seal, keys=None):
        return self.trickle(seal()) if name == "answer" else seal()

    def trickle(self, b):
        for i in range(0, len(b), len(b) // 4 + 1):
            time.sleep(self.pace)
            yield b[i:i + len(b) // 4 + 1]


ENDLESS = [
    ("in the handshake, records without a message", "1.2", "certificate", lambda _: bytes([HANDSHAKE]) + b"\3\3\0\0"),
    ("in the handshake, records without a message", "1.3", "extensions", lambda keys: keys.seal(HANDSHAKE, b"")),
    ("after the handshake, records without text", "1.2", 0, without_text),
    ("after the handshake, records without text", "1.3", 0, without_text),
    ("before the answer, new keys", "1.3", 1, lambda keys: keys.renew()),
    ("before the answer, tickets", "1.3", 1, lambda keys: keys.seal(HANDSHAKE, message(TICKET, b"t" * 40))),
    ("in the answer, records without text", "1.2", 2, without_text),
    ("in the answer, records without text", "1.3", 2, without_text),
]


def cases():
    """(name, version, what makes its plan, whether the handshake is what fails)"""
    for v in VERSIONS:
        for name, change in CERTIFICATES.items():
            yield name, v, lambda c=change: Plan(certificate=c), True
        for name, how in RECORDS[v].items():
            yield name, v, lambda h=how: Plan(**h), True
        for name, change in AFTER[v].items():
            yield name, v, lambda c=change: Plan(after=c), False


# ---- changes at random ----

class Changed(Plan):
    """A few changes in one or two of the places, chosen by `r`"""

    def __init__(self, r, keys):
        super().__init__()
        self.r, self.keys = r, keys
        self.where = set(r.sample(["chain", "message", "record", "wire", "after"], r.choice([1, 1, 1, 2]), counts=[4, 3, 2, 2, 3]))
        self.which = r.choice(["hello", "extensions", "certificate", "verify", "key exchange", "hello done", "finished", "answer"])

    def bytes(self, b):
        r, b = self.r, bytearray(b)
        for _ in range(r.choice([1, 1, 2, 4])):
            k = r.randrange(len(b) + 1)
            how = r.randrange(5)
            if how == 0 or k == len(b):
                b[k:k] = r.choice([b"\0", b"\xff\xff\xff\xff", r.randbytes(r.randrange(1, 40))])
            elif how == 1:
                del b[k:k + r.choice([1, 2, 3, 40, 1 << 20])]
            else:
                b[k] = r.choice([0, 1, 0x7f, 0x80, 0x81, 0x82, 0x84, 0xff, b[k] ^ 1 << r.randrange(8), b[k] + 1 & 255, b[k] - 1 & 255])
        return bytes(b)

    def node(self, nodes, node):
        r, how, body = self.r, self.r.randrange(9), der([node])
        if how == 0:
            node[1] = b""
        elif how == 1:
            inner = der(node[1]) if isinstance(node[1], list) else node[1]
            node[1] = inner[:r.randrange(len(inner) + 1)]
        elif how == 2:
            node[0] = r.choice([node[0] ^ 1 << r.randrange(8), SEQUENCE, BIT_STRING, OID, 0xa0, 0xa3, 4, 2, 0x17, 0x18, 0x1f])
        elif how == 3:
            nodes.remove(node)
        elif how == 4:
            nodes.append(node[:])
        elif how == 5:
            node[1] = r.randbytes(r.choice([0, 1, 2, 3, 9, 32, 65, 256, 600, 700]))
        elif how == 6:
            node[2:] = [r.choice([b"\0", b"\1", b"\x7f", b"\x80", b"\x81", b"\x82\xff\xff", b"\x84\xff\xff\xff\xff", b"\x84\0\0\0\1", b"\x85\1\0\0\0\0", b"\xff"])]
        elif how == 7:
            node[2:] = [der_len(max(0, len(body) - 2 + r.choice([-3, -1, 1, 2, 200])))]
        else:
            node[1] = self.bytes(der(node[1]) if isinstance(node[1], list) else node[1])

    def chain(self, chain):
        if "chain" not in self.where:
            return chain
        r = self.r
        if r.random() < .5:
            chain = [r.choice(self.keys.strangers)] * r.choice([2, 2, 3])
        chain = [c if r.random() < .4 and len(chain) > 1 else self.der(c) for c in chain]
        return chain + [b""] * (r.random() < .05)

    def der(self, c):
        if self.r.random() < .2:
            return self.bytes(c)

        def change(_):
            for _ in range(self.r.choice([1, 1, 2, 3])):
                self.node(*self.r.choice(list(every(t))))
        t = tree(c)
        change(t)
        return der(t)

    def message(self, name, m):
        if "message" not in self.where or name != self.which:
            return m
        return message(m[0], self.bytes(m[4:])) if self.r.random() < .7 else self.bytes(m)

    def odd(self, keys):
        r = self.r
        kind = r.choice([HANDSHAKE, HANDSHAKE, HANDSHAKE, APPLICATION, ALERT, CHANGE_CIPHER, 24, 0, 255])
        text = r.choice([
            b"", bytes(r.randrange(1, 9)), b"\1", b"\1\0", b"\2\x28", b"\1\x5a", r.randbytes(r.randrange(30)),
            message(KEY_UPDATE, r.choice([b"", b"\0", b"\1", b"\2", b"\0\0"])), message(TICKET, r.randbytes(r.randrange(60))),
            message(TICKET, b"") + r.randbytes(r.randrange(5)), message(r.randrange(256), b""), b"\4\xff\xff\xff", b"\x18\0\0\5\0",
        ])
        how = r.randrange(8)
        if how == 0:
            n = r.choice([0, 1, 7, 8, 15, 16, 17, 23, 24, 25])
            return bytes([r.choice([HANDSHAKE, APPLICATION, ALERT])]) + b"\3\3" + u16(n) + r.randbytes(n)
        if how == 1:
            return bytes([APPLICATION]) + b"\3\3" + u16(r.choice([16384, 16640, 16641, 65535])) + r.randbytes(r.choice([9, 16700]))
        if how == 2 and keys.version == "1.3":
            return keys.seal(APPLICATION, b"", bytes(r.randrange(40)))
        return keys.seal(kind, text)

    def record(self, name, seal, keys=None):
        if "record" not in self.where or name != self.which:
            return seal()
        r, how = self.r, self.r.randrange(4)
        if keys and how < 2:
            return self.odd(keys) + (seal() if r.random() < .5 else b"")
        b = seal()
        if how == 2:
            return b[:3] + u16(r.choice([0, 1, len(b) - 6, len(b) - 4, 16640, 65535])) + b[5:]
        return bytes([r.choice([HANDSHAKE, APPLICATION, ALERT, CHANGE_CIPHER])]) + b[1:]

    def wire(self, b):
        return self.bytes(b) if "wire" in self.where and self.r.random() < .4 else b

    def after(self, keys):
        return [self.odd(keys) for _ in range(self.r.choice([0, 1, 1, 2]))] if "after" in self.where else []


# ---- awl against it ----

class Keys:
    def __init__(self, folder):
        self.ca = os.path.join(folder, "ca.pem")
        key = os.path.join(folder, "key")

        def made(name, *algorithm):
            subprocess.run(["openssl", "req", "-x509", *algorithm, "-nodes", "-keyout", key, "-out", self.ca + name, "-days", "2",
                            "-subj", "/CN=localhost" + name, "-addext", "subjectAltName=DNS:localhost"], check=True, stderr=subprocess.DEVNULL)
            return subprocess.run(["openssl", "x509", "-in", self.ca + name, "-outform", "DER"], check=True, capture_output=True).stdout
        self.strangers = [made(".rsa", "-newkey", "rsa:2048"), made(".rsa512", "-newkey", "rsa:3072", "-sha512"),
                          made(".p256", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:prime256v1"),
                          made(".p384", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:secp384r1", "-sha384")]
        self.chain = [made("", "-newkey", "rsa:2048")]
        self.rsa = Rsa(subprocess.run(["openssl", "rsa", "-in", key, "-traditional", "-outform", "DER"], check=True, capture_output=True).stdout)


def http(body, kind):
    return b"HTTP/1.1 200 OK\r\nContent-Type: " + kind + b"\r\nConnection: close\r\nContent-Length: %d\r\n\r\n" % len(body) + body


def model(head):
    if head.startswith(b"GET"):
        return http(b'{"data":[{"id":"m","context_length":32768}]}', b"application/json")
    piece = json.dumps({"choices": [{"index": 0, "delta": {"content": "all is well"}, "finish_reason": "stop"}]})
    return http(f"data: {piece}\n\ndata: [DONE]\n\n".encode(), b"text/event-stream")


def two_pieces(head):
    if head.startswith(b"GET"):
        return model(head)
    piece = json.dumps({"choices": [{"index": 0, "delta": {"content": "x" * 600}}]})
    return http(f"data: {piece}\n\ndata: {piece}\n\n".encode(), b"text/event-stream")


class Server:
    """Listens on a port of its own; every connection gets a new plan. `whole` counts the answers sent to their end."""

    def __init__(self, version, keys, plan, answer=model, patience=5):
        self.sock = socket.create_server(("127.0.0.1", 0))
        self.port, self.met, self.whole = self.sock.getsockname()[1], 0, 0
        self.how = version, keys, plan, answer, patience
        threading.Thread(target=self.serve, daemon=True).start()

    def serve(self):
        version, keys, plan, answer, patience = self.how
        while True:
            try:
                c, _ = self.sock.accept()
            except OSError:
                return
            self.met += 1
            with c:
                c.settimeout(patience)
                try:
                    Connection(c, version, keys, plan()).run(answer)
                    self.whole += 1
                except (Over, OSError, ValueError, IndexError, struct.error):
                    pass

    def close(self):
        self.sock.shutdown(socket.SHUT_RDWR)
        self.sock.close()


def run(awl, folder, keys, url, limit=60, **settings):
    env = dict(PATH=os.environ["PATH"], HOME=folder, AWL_URL=url, AWL_CA_FILE=keys.ca, AWL_RETRIES="0", AWL_SANDBOX="off", AWL_TIMEOUT="2", AWL_MODEL="m", **{"AWL_MODE": "auto", **settings})
    p = subprocess.run([awl, "-p", "hi"], cwd=folder, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=limit)
    return p.returncode, p.stdout.decode(errors="replace"), p.stderr.decode(errors="replace")


bad = 0


def check(good, name, seen):
    global bad
    bad += not good
    print(f"{'ok  ' if good else 'FAIL'} {name}{'' if good else ': ' + repr(seen)}", flush=True)


def with_p(awl, folder, keys):
    for v in VERSIONS:
        s = Server(v, keys, Plan)
        code, out, err = run(awl, folder, keys, f"https://localhost:{s.port}")
        s.close()
        check(code == 0 and out.strip() == "all is well", f"TLS {v}: unchanged, awl -p has its answer", (code, out, err))
    for v in VERSIONS:
        s = Server(v, keys, Slow)
        code, out, err = run(awl, folder, keys, f"https://localhost:{s.port}")
        s.close()
        check(code == 0 and out.strip() == "all is well", f"TLS {v}: a record that arrives slowly, in more than AWL_TIMEOUT: awl -p has its answer", (code, out, err))
    for name, v, plan, in_handshake in cases():
        s = Server(v, keys, plan)
        code, out, err = run(awl, folder, keys, f"https://localhost:{s.port}")
        s.close()
        want = 2, f"TLS to localhost:{s.port} failed: "
        if not in_handshake:
            want = 1, f"the model server at localhost:{s.port} closed the connection"
        check(code == want[0] and want[1] in err and s.met > 0, f"TLS {v}: {name}: awl -p says so and ends as for any error", (code, out, err))


def without_end(awl, folder, keys):
    """AWL_TIMEOUT is 2 s here, for the list of models and for the request: each run has to end by itself, soon after 4 s"""

    def one(case):
        name, v, where, what, pause = case
        sent = []
        s = Server(v, keys, lambda: Endless(where, what, pause, sent), two_pieces)
        began = time.monotonic()
        try:
            code, out, err = run(awl, folder, keys, f"https://localhost:{s.port}", 20)
        except subprocess.TimeoutExpired:
            code, out, err = "no end", "", ""
        s.close()
        return f"TLS {v}: {name}, {'one by one' if pause else 'without a pause'}: awl -p gives up after AWL_TIMEOUT", (code, round(time.monotonic() - began, 1), len(sent), out[-300:], err)
    with ThreadPoolExecutor(4) as pool:
        for name, seen in pool.map(one, [(*c, pause) for pause in (.05, 0) for c in ENDLESS]):
            check(seen[0] == 1 and seen[1] < 12 and seen[2] > 9 and "no data from the model" in seen[4], name, seen)


def with_fetch(awl, folder, keys):
    every_case = [(f"TLS {v}: {name}", Server(v, keys, plan, lambda _: http(b"a page", b"text/plain")), failing) for name, v, plan, failing in cases()]
    every_case += [(f"TLS {v}: unchanged", Server(v, keys, Plan, lambda _: http(b"a page", b"text/plain")), None) for v in VERSIONS]
    turns = [{"tool_calls": [{"name": "fetch", "arguments": {"url": f"https://localhost:{s.port}/"}}]} for _, s, _ in every_case]
    script, log = os.path.join(folder, "turns.json"), os.path.join(folder, "requests")
    with open(script, "w") as f:
        json.dump(turns + [{"content": "finished"}], f)
    here = os.path.dirname(os.path.abspath(__file__))
    with subprocess.Popen([sys.executable, os.path.join(here, "fake_sse.py"), script, "--log", log], stdout=subprocess.PIPE, text=True) as fake:
        port = fake.stdout.readline().split()[-1]
        code, out, err = run(awl, folder, keys, f"http://127.0.0.1:{port}", AWL_MODE="full", AWL_MAX_STEPS="99")
        fake.kill()
    requests = []
    if os.path.exists(log):
        with open(log) as f:
            requests = [json.loads(line) for line in f]
    told = [m["content"] for m in requests[-1]["messages"] if m["role"] == "tool"] if requests else []
    check(code == 0 and out.strip() == "finished" and len(told) == len(every_case), "a run with a failed fetch at every step goes on to its end", (code, len(told), out[-300:], err[-600:]))
    for (name, s, failing), text in zip(every_case, told):
        want = "a page" if failing is None else "not fetched: "
        check(want in text and s.met > 0, f"{name}: fetch says so", text)


def at_random(awl, folder, keys, runs, seed):
    codes, ends, worst = collections.Counter(), collections.Counter(), []
    met = whole = 0
    for i in range(seed, seed + runs):
        r = random.Random(i)
        s = Server(r.choice(list(VERSIONS)), keys, lambda r=r: Changed(r, keys), patience=.3)
        try:
            code, _, err = run(awl, folder, keys, f"https://localhost:{s.port}")
        except subprocess.TimeoutExpired:
            code, err = "no end in 60 s", ""
        s.close()
        met, whole = met + s.met, whole + s.whole
        codes[code] += 1
        said = (re.findall(r"failed: ([^(.]*(?:\([^)]*\))?)|(closed the connection|no data from the model|awl: panic: .*)", err) or [("", "")])[-1]
        ends[re.sub(r"\d+", "N", said[0] or said[1] or ("an answer" if code == 0 else err[-80:]))] += 1
        if code not in (0, 1, 2) or "panic" in err:
            worst.append((i, code, err[-200:]))
    print(f"{runs} runs from {seed}: {met} connections, {whole} answers to their end; exit codes {dict(codes)}")
    for text, n in ends.most_common():
        print(f"  {n:6} {text}")
    for i, code, err in worst[:20]:
        check(False, f"run {i} ended by itself", (code, err))
    check(not worst, "no run ended by a panic or a signal, and each ended", len(worst))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("awl", type=os.path.abspath)
    ap.add_argument("--runs", type=int, default=0)
    ap.add_argument("--seed", type=int, default=0)
    o = ap.parse_args()
    with tempfile.TemporaryDirectory() as folder:
        keys = Keys(folder)
        if o.runs:
            at_random(o.awl, folder, keys, o.runs, o.seed)
        else:
            with_p(o.awl, folder, keys)
            without_end(o.awl, folder, keys)
            with_fetch(o.awl, folder, keys)
    sys.exit(bad > 0)


if __name__ == "__main__":
    main()
