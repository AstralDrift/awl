#!/usr/bin/env python3
"""Run a program in a tmux pane so that tmux changes its width before it reads a frame drawn for the old one.
Usage, as the pane's command: late_size.py WORD SIZES WHERE program [argument...]
The first frame after WORD was shown is held back at WHERE (0: from its start, 0.5: from its middle, "line end": inside the
end of the last long line that it prints for good; a frame that prints none is not held), tmux takes the
first of SIZES (90x40,120x40), then the frame goes on and the program hears of the new width. The next frame meets the next size."""
import fcntl
import os
import pty
import re
import select
import signal
import subprocess
import sys
import termios
import time
import tty

word, sizes, where = sys.argv[1].encode(), sys.argv[2].split(","), sys.argv[3]
START, END = b"\x1b[?2026h", b"\x1b[?2026l"
size = lambda: fcntl.ioctl(0, termios.TIOCGWINSZ, b"\0" * 8)
pid, f = pty.fork()
if pid == 0:
    time.sleep(0.2)  # until the size below is set
    os.execv(sys.argv[4], sys.argv[4:])
fcntl.ioctl(f, termios.TIOCSWINSZ, size())
tty.setraw(0)


def cut_at(frame):
    """How much of the frame tmux reads at the old width, None: this frame is not held."""
    if where != "line end":
        return int(len(frame) * float(where))
    ends = [m.end() - 1 for m in re.finditer(rb"[^\r\n\x1b]{60}(?:\r+\n|\x1bE)", frame.split(b"\x1b[?7l")[0])]
    return ends[-1] if ends else None


def show(b):
    while b:
        b = b[os.write(1, b):]


seen, rest = b"", b""
while True:
    for r in select.select([0, f], [], [])[0]:
        try:
            b = os.read(r, 65536)
        except OSError:
            b = b""
        if not b:
            sys.exit()
        if r == 0:
            os.write(f, b)
            continue
        rest += b
        while START in rest and END in rest:
            at, end = rest.index(START), rest.index(END) + len(END)
            show(rest[:at])
            frame, rest = rest[at:end], rest[end:]
            cut = cut_at(frame) if sizes and word in seen else None
            if cut is not None:
                os.kill(pid, signal.SIGSTOP)
                show(frame[:cut])
                time.sleep(0.1)  # tmux reads that part at the old width
                was = size()
                subprocess.run(["tmux", "resize-window"] + [x for o in zip(("-x", "-y"), sizes.pop(0).split("x")) for x in o], check=True)
                while size() == was:
                    time.sleep(0.01)
                show(frame[cut:])
                fcntl.ioctl(f, termios.TIOCSWINSZ, size())
                os.kill(pid, signal.SIGCONT)
            else:
                show(frame)
            seen = seen[-4096:] + frame
        if START not in rest:
            show(rest)
            rest = b""
