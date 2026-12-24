#!/usr/bin/env python3
"""Read an AWL_DEBUG_KEYS log and say what the terminal sent for a paste (docs/paste.md).
Usage: scripts/paste-diagnose.py /tmp/awl-keys.log"""
import re
import sys

ESCAPES = {"e": b"\x1b", "r": b"\r", "n": b"\n", "\\": b"\\"}


def unescape(s):
    out, i = bytearray(), 0
    while i < len(s):
        if s[i] == "\\" and i + 1 < len(s):
            if s[i + 1] == "x":
                out.append(int(s[i + 2:i + 4], 16))
                i += 4
                continue
            out += ESCAPES.get(s[i + 1], s[i + 1].encode())
            i += 2
            continue
        out += s[i].encode()
        i += 1
    return bytes(out)


chunks = []  # (ms, bytes): one per read() awl made
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    m = re.match(r"\+(\d+)ms n=(\d+) (.*)\n?$", line)
    if m:
        chunks.append((int(m.group(1)), unescape(m.group(3))))
if not chunks:
    sys.exit("no input chunks in the log: was awl started with AWL_DEBUG_KEYS=<this file>, and was anything typed?")
data = b"".join(c for _, c in chunks)
starts, ends = data.count(b"\x1b[200~"), data.count(b"\x1b[201~")
split = sum(1 for _, c in chunks for k in range(1, 6) if c.endswith(b"\x1b[200~"[:k]) or c.endswith(b"\x1b[201~"[:k]))
csi_u = re.findall(rb"\x1b\[[0-9;:]*u", data)
other_keys = re.findall(rb"\x1b\[27;[0-9;]*~", data)
mouse = re.findall(rb"\x1b\[<(\d+);\d+;\d+M", data)
focus = len(re.findall(rb"\x1b\[[IO]", data))
outside = re.sub(rb"\x1b\[200~.*?(\x1b\[201~|$)", b"", data, flags=re.S)
ctrl_v = outside.count(b"\x16")
bursts = [c for _, c in chunks if b"\x1b" not in c and len(c) > 3 and (b"\r" in c[:-1] or b"\n" in c)]
pasted = sum(len(x) for x in re.findall(rb"\x1b\[200~(.*?)(?:\x1b\[201~|$)", data, flags=re.S))

print(f"{len(chunks)} reads, {len(data)} bytes, over {chunks[-1][0] - chunks[0][0]} ms")
print(f"bracketed paste: {starts} start marker(s) ESC[200~, {ends} end marker(s) ESC[201~, {pasted} bytes between them")
print(f"  markers cut across two reads: {split}")
print(f"kitty keyboard protocol keys (CSI … u): {len(csi_u)}" + (" " + " ".join(sorted({x.decode()[1:] for x in csi_u})) if csi_u else ""))
print(f"modifyOtherKeys keys (CSI 27;…~): {len(other_keys)}")
print(f"mouse reports: {len(mouse)}" + (f" (middle button: {sum(1 for b in mouse if int(b) & 3 == 1 and int(b) < 64)})" if mouse else ""))
print(f"focus reports (ESC[I / ESC[O): {focus}")
print(f"bare Ctrl-V bytes outside a paste: {ctrl_v}")
print(f"multi-line bursts without paste markers: {len(bursts)}")
print()
if starts and starts == ends:
    print("DIAGNOSIS: the terminal sent a complete bracketed paste. If the text did not appear in the prompt, the bug is in awl: attach this log to the issue.")
elif starts > ends:
    print("DIAGNOSIS: a paste started and its end marker never arrived (the terminal or a multiplexer dropped it, or the connection was cut). Attach this log.")
elif bursts:
    print("DIAGNOSIS: text arrived without paste markers: the terminal (or tmux `paste-buffer` without -p, or a clipboard tool typing keys) did not bracket it. awl keeps such a burst as one text, but its last newline sends.")
elif any(int(b) & 3 == 1 and int(b) < 64 for b in mouse):
    print("DIAGNOSIS: the middle click reached awl as a mouse event, so the terminal did not paste. awl --full takes the mouse for the wheel: hold Shift while clicking, or use the keyboard paste.")
elif ctrl_v or any(x.startswith(b"\x1b[118;") or x.startswith(b"\x1b[86;") for x in csi_u) or other_keys:
    print("DIAGNOSIS: the paste shortcut reached awl as a key, so the terminal did not paste: that key is not bound to paste in the terminal (kitty: ctrl+shift+v or shift+insert; awl cannot read the clipboard itself).")
else:
    print("DIAGNOSIS: nothing that looks like a paste reached awl. The terminal, the compositor or a multiplexer kept it: check the paste shortcut outside awl (`cat -v`, then paste).")
