"""Time PTY fork through prompt bytes, then one key through editor echo.

Run with a release binary, optionally passing the previous binary second.
The PTY consumes output without rasterizing. No request is submitted.
"""
import fcntl
import os
import pty
import select
import signal
import statistics
import struct
import sys
import tempfile
import termios
import time

PROMPT = "› ".encode()


def sample(binary, mode):
    with tempfile.TemporaryDirectory() as home:
        env = dict(HOME=home, PATH=os.environ["PATH"], TERM="xterm-ghostty",
                   AWL_WELCOME=mode, AWL_MODEL="fake-model", AWL_URL="http://127.0.0.1:1",
                   AWL_ACCOUNTS="off")
        start = time.perf_counter_ns()
        pid, fd = pty.fork()
        if not pid:
            os.chdir(home)
            fcntl.ioctl(1, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 100, 0, 0))
            os.execve(binary, [binary], env)

        def until(needle):
            data = bytearray()
            deadline = time.monotonic() + 5
            while needle not in data:
                left = deadline - time.monotonic()
                if left <= 0 or not select.select([fd], [], [], left)[0]:
                    raise TimeoutError(needle)
                data.extend(os.read(fd, 65536))
            return time.perf_counter_ns(), data

        try:
            ready, data = until(PROMPT)
            if b"\x1b_G" in data[:data.index(PROMPT)]:
                raise RuntimeError("graphics preceded the prompt")
            os.write(fd, b"~")
            echo, _ = until(b"~")
            return (ready - start) / 1e6, (echo - ready) / 1e6
        finally:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
            os.close(fd)


if __name__ == "__main__":
    if len(sys.argv) == 3:
        print("previous auto (single launch, ms)", sample(os.path.abspath(sys.argv[2]), "auto"))
    modes = ["text", "vector", "auto", "off"]
    samples = {m: [] for m in modes}
    for i in range(32):
        for mode in modes[i % 4:] + modes[:i % 4]:
            result = sample(os.path.abspath(sys.argv[1]), mode)
            if i >= 2:
                samples[mode].append(result)
    print("30 launches per mode, ms. Prompt median/p95, echo median/p95")
    for mode, runs in samples.items():
        print(mode, [(round(statistics.median(r), 3), round(sorted(r)[28], 3)) for r in zip(*runs)])
