#!/usr/bin/env python3
"""Abstract Unix sockets for tests/sandbox.sh and tests/tui.py.

listen NAME      a stream socket @NAME and a datagram socket @NAME-d, for 60 seconds
try TAG NAME     one line: TAG, then what a connect to @NAME and a datagram to @NAME-d came to: open, refused
                 (EPERM, the Landlock scope) or absent (no such socket in this network namespace)
kernel           exit 0 when this kernel has the Landlock scope for abstract sockets
without CMD...   run CMD where asking for that scope fails with E2BIG, as on a Linux before 6.12
"""
import ctypes
import errno
import os
import platform
import socket
import sys
import time

CREATE_RULESET = 444
libc = ctypes.CDLL(None, use_errno=True)


def attempt(kind, name):
    s = socket.socket(socket.AF_UNIX, kind)
    try:
        s.connect("\0" + name) if kind == socket.SOCK_STREAM else s.sendto(b"x", "\0" + name)
        return "open"
    except OSError as e:
        return {errno.EPERM: "refused", errno.ECONNREFUSED: "absent"}.get(e.errno, str(e))


def listen(name):
    held = []
    for kind, n in ((socket.SOCK_STREAM, name), (socket.SOCK_DGRAM, name + "-d")):
        held.append(socket.socket(socket.AF_UNIX, kind))
        held[-1].bind("\0" + n)
    held[0].listen()
    time.sleep(60)


def kernel():
    ruleset = (ctypes.c_uint64 * 3)(0, 0, 1)
    return libc.syscall(CREATE_RULESET, ruleset, 24, 0) >= 0


def without(cmd):
    class Op(ctypes.Structure):
        _fields_ = [("code", ctypes.c_ushort), ("jt", ctypes.c_ubyte), ("jf", ctypes.c_ubyte), ("k", ctypes.c_uint)]

    class Prog(ctypes.Structure):
        _fields_ = [("len", ctypes.c_ushort), ("ops", ctypes.POINTER(Op))]
    ops = (Op * 4)(Op(0x20, 0, 0, 0), Op(0x15, 0, 1, CREATE_RULESET), Op(6, 0, 0, 0x50000 | errno.E2BIG), Op(6, 0, 0, 0x7FFF0000))
    libc.prctl(38, 1, 0, 0, 0)
    if libc.prctl(22, 2, ctypes.byref(Prog(4, ops)), 0, 0) != 0 or kernel():
        sys.exit("abstract.py: the seccomp filter does not hold on %s" % platform.machine())
    os.execvp(cmd[0], cmd)


what, args = sys.argv[1], sys.argv[2:]
if what == "listen":
    listen(args[0])
elif what == "try":
    print(args[0], attempt(socket.SOCK_STREAM, args[1]), attempt(socket.SOCK_DGRAM, args[1] + "-d"))
elif what == "kernel":
    sys.exit(0 if kernel() else 1)
elif what == "without":
    without(args)
