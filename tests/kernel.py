#!/usr/bin/env python3
"""Run awl under a kernel that fails, or that is slow at one call. No root: seccomp filters.

  kernel.py norandom AWL [ARG...]        getrandom fails with ENOSYS; exits as awl does
  kernel.py norandom:ERRNO AWL [ARG...]  ... with that number; 0: it answers with no bytes
  kernel.py orphan WHICH AWL [ARG...]    awl's child WHICH loses its parent just before it asks to be killed with it;
                                         prints "gone" or "stays". WHICH: agent or watcher
"""
import ctypes
import os
import pathlib
import platform
import select
import signal
import socket
import struct
import sys
import time

libc = ctypes.CDLL(None, use_errno=True)
arm = platform.machine() == "aarch64"
GETRANDOM, PRCTL, SECCOMP = (278, 167, 277) if arm else (318, 157, 317)
NO_NEW_PRIVS, PDEATHSIG = 38, 1
ALLOW, ERRNO, NOTIFY = 0x7FFF0000, 0x00050000, 0x7FC00000
RECV, SEND = 0xC0502100, 0xC0182101


def confine(rules, flags):
    """Install RULES, (code, jt, jf, k) each; the listener's descriptor when FLAGS ask for one."""
    code = b"".join(struct.pack("HBBI", *r) for r in rules)
    buf = ctypes.create_string_buffer(code)
    prog = ctypes.create_string_buffer(struct.pack("HxxxxxxP", len(rules), ctypes.addressof(buf)))
    if libc.prctl(NO_NEW_PRIVS, 1, 0, 0, 0):
        sys.exit("kernel.py: no_new_privs")
    fd = libc.syscall(SECCOMP, 1, flags, prog)
    if fd < 0:
        sys.exit("kernel.py: seccomp: " + os.strerror(ctypes.get_errno()))
    return fd


def norandom(argv, errno):
    confine([(0x20, 0, 0, 0), (0x15, 0, 1, GETRANDOM), (6, 0, 0, ERRNO | errno), (6, 0, 0, ALLOW)], 0)
    os.execv(argv[0], argv)


def ids(pid):
    """(parent, state) of PID, or None when it is gone."""
    try:
        rest = pathlib.Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()
    except OSError:
        return None
    return None if rest[0] in "ZX" else (int(rest[1]), rest[0])


def orphan(which, argv):
    ours, theirs = socket.socketpair()
    awl = os.fork()
    if awl == 0:
        os.setsid()
        listener = confine(
            [(0x20, 0, 0, 0), (0x15, 0, 3, PRCTL), (0x20, 0, 0, 16), (0x15, 0, 1, PDEATHSIG), (6, 0, 0, NOTIFY), (6, 0, 0, ALLOW)], 8)
        socket.send_fds(theirs, [b"x"], [listener])
        os.close(listener)
        null = os.open(os.devnull, os.O_RDWR)
        os.dup2(null, 0)
        os.execv(argv[0], argv)
    listener = socket.recv_fds(ours, 1, 1)[1][0]
    end = time.time() + 20
    verdict = "never started"
    while time.time() < end:
        if not select.select([listener], [], [], 0.2)[0]:
            continue
        note = ctypes.create_string_buffer(80)
        if libc.ioctl(listener, ctypes.c_ulong(RECV), note):
            continue
        cookie, pid = struct.unpack_from("QI", note.raw)
        sig = struct.unpack_from("Q", note.raw, 40)[0]
        name = pathlib.Path(f"/proc/{pid}/comm").read_text().strip()
        parent = (ids(pid) or (0,))[0]
        hit = parent == awl and name == os.path.basename(argv[0])[:15] and which == ("agent" if sig == signal.SIGINT else "watcher")
        if hit:
            os.kill(awl, signal.SIGKILL)
            os.waitpid(awl, 0)
        libc.ioctl(listener, ctypes.c_ulong(SEND), ctypes.create_string_buffer(struct.pack("QqiI", cookie, 0, 0, 1)))
        if hit:
            for _ in range(20):
                time.sleep(0.1)
                if not ids(pid):
                    break
            verdict = "stays" if ids(pid) else "gone"
            if verdict == "stays":
                os.kill(pid, signal.SIGKILL)
            break
    else:
        os.kill(awl, signal.SIGKILL)
    print(verdict)


if sys.argv[1].startswith("norandom"):
    norandom(sys.argv[2:], int(sys.argv[1].partition(":")[2] or 38))
else:
    orphan(sys.argv[2], sys.argv[3:])
