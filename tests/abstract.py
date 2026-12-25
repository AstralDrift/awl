#!/usr/bin/env python3
"""Abstract Unix sockets for tests/sandbox.sh and tests/tui.py.

listen NAME      a stream socket @NAME and a datagram socket @NAME-d, for 60 seconds
try TAG NAME     one line: TAG, then what a connect to @NAME and a datagram to @NAME-d came to: open, refused
                 (EPERM, the Landlock scope) or absent (no such socket in this network namespace)
kernel           exit 0 when this kernel has the Landlock scope for abstract sockets
without CMD...   run CMD where asking for that scope fails with E2BIG, as on a Linux before 6.12
failing WHAT N CMD...   run CMD where the N-th call of a kind fails once, in it or in what it starts:
                 thread (a new thread: EAGAIN, as at a process limit), scope (asking for the scope: ENOMEM),
                 gate (a thread that is not its process's first makes a pipe: EMFILE),
                 channel (such a thread writes 8 bytes, the answer of awl's: EIO),
                 heard (awl's first thread reads those 8 bytes: EIO, when they were written) or
                 killed (the same, but awl gets a SIGKILL there)
                 The last three come half a second late: a command that did not wait for the answer has run by then
"""
import array
import ctypes
import errno
import fcntl
import os
import platform
import select
import socket
import struct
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


class Op(ctypes.Structure):
    _fields_ = [("code", ctypes.c_ushort), ("jt", ctypes.c_ubyte), ("jf", ctypes.c_ubyte), ("k", ctypes.c_uint)]


class Prog(ctypes.Structure):
    _fields_ = [("len", ctypes.c_ushort), ("ops", ctypes.POINTER(Op))]


def without(cmd):
    ops = (Op * 4)(Op(0x20, 0, 0, 0), Op(0x15, 0, 1, CREATE_RULESET), Op(6, 0, 0, 0x50000 | errno.E2BIG), Op(6, 0, 0, 0x7FFF0000))
    libc.prctl(38, 1, 0, 0, 0)
    if libc.prctl(22, 2, ctypes.byref(Prog(4, ops)), 0, 0) != 0 or kernel():
        sys.exit("abstract.py: the seccomp filter does not hold on %s" % platform.machine())
    os.execvp(cmd[0], cmd)


def failing(what, nth, cmd):
    seccomp, clone, write, read, pipe2 = {"x86_64": (317, 56, 1, 0, 293), "aarch64": (277, 220, 64, 63, 59)}[platform.machine()]
    notify, allow = Op(6, 0, 0, 0x7FC00000), Op(6, 0, 0, 0x7FFF0000)
    reads_8 = [Op(0x20, 0, 0, 0), Op(0x15, 0, 3, read), Op(0x20, 0, 0, 32), Op(0x15, 0, 1, 8)]
    code, ops = {
        # clone with CLONE_THREAD in its flags
        "thread": (errno.EAGAIN, [Op(0x20, 0, 0, 0), Op(0x15, 0, 3, clone), Op(0x20, 0, 0, 16), Op(0x45, 0, 1, 0x10000)]),
        "scope": (errno.ENOMEM, [Op(0x20, 0, 0, 0), Op(0x15, 0, 1, CREATE_RULESET)]),
        "channel": (errno.EIO, [Op(0x20, 0, 0, 0), Op(0x15, 0, 3, write), Op(0x20, 0, 0, 32), Op(0x15, 0, 1, 8)]),
        "gate": (errno.EMFILE, [Op(0x20, 0, 0, 0), Op(0x15, 0, 1, pipe2)]),
        "heard": (errno.EIO, reads_8),
        "killed": (errno.EIO, reads_8),
    }[what]
    ops += [notify, allow]
    ours, its = socket.socketpair()
    if os.fork() == 0:
        if os.fork() == 0:
            ours.close()
            answer(its, what, nth, code)
        os._exit(0)
    os.wait()
    its.close()
    libc.prctl(38, 1, 0, 0, 0)
    listener = libc.syscall(seccomp, 1, 8, ctypes.byref(Prog(len(ops), (Op * len(ops))(*ops))))
    if listener < 0:
        sys.exit("abstract.py: no seccomp listener: %s" % os.strerror(ctypes.get_errno()))
    ours.sendmsg([b"x"], [(socket.SOL_SOCKET, socket.SCM_RIGHTS, array.array("i", [listener]))])
    os.close(listener)
    ours.close()
    os.execvp(cmd[0], cmd)


def answer(its, what, nth, code):
    """Answer each call the filter hands over until the last process under it is gone."""
    _, got, _, _ = its.recvmsg(1, socket.CMSG_SPACE(4))
    its.close()
    if not got:
        os._exit(1)
    listener = array.array("i", got[0][2])[0]
    os.setsid()
    for fd in range(3):
        os.dup2(os.open(os.devnull, os.O_RDWR), fd)
    p = select.poll()
    p.register(listener, select.POLLIN)
    seen = 0
    while True:
        if not p.poll()[0][1] & select.POLLIN:
            os._exit(0)
        call = bytearray(80)
        try:
            fcntl.ioctl(listener, 0xC0502100, call)
            ident, tid = struct.unpack_from("QI", call)
            status = open("/proc/%d/status" % tid).read()
            first = "\nTgid:\t%d\n" % tid in status
            counts = True
            if what in ("gate", "channel"):
                counts = not first
            elif what in ("heard", "killed"):
                counts = first and status.startswith("Name:\tawl")
            seen += counts
            hit = counts and seen == nth
            late = hit and what in ("channel", "heard", "killed")
            if late:  # the others' calls do not wait meanwhile
                if os.fork():
                    continue
                time.sleep(0.5)
            try:
                if hit and what == "killed":
                    os.kill(tid, 9)
                fcntl.ioctl(listener, 0xC0182101, struct.pack("QqiI", ident, 0, -code if hit else 0, 0 if hit else 1))
            finally:
                if late:
                    os._exit(0)
        except OSError:  # the caller was killed meanwhile
            continue


what, args = sys.argv[1], sys.argv[2:]
if what == "listen":
    listen(args[0])
elif what == "try":
    print(args[0], attempt(socket.SOCK_STREAM, args[1]), attempt(socket.SOCK_DGRAM, args[1] + "-d"))
elif what == "kernel":
    sys.exit(0 if kernel() else 1)
elif what == "without":
    without(args)
elif what == "failing":
    failing(args[0], int(args[1]), args[2:])
