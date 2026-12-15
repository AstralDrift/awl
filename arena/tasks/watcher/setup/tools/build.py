#!/usr/bin/env python3
"""Builds the docs site: docs/**/*.md -> site/**/*.html, then watches docs/ and rebuilds on change.

  python3 tools/build.py              build, then keep watching (Ctrl-C to stop)
  python3 tools/build.py --once       build and exit
  python3 tools/build.py --out DIR    write somewhere other than site/
"""
import argparse
import html
import os
import re
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def slug(text):
    return re.sub(r"[^a-z0-9]+", "-", text.lower()).strip("-")


def inline(text):
    text = html.escape(text, quote=False)
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)

    def link(m):
        href = re.sub(r"\.md(#|$)", r".html\1", m.group(2))
        return f'<a href="{html.escape(href)}">{m.group(1)}</a>'
    return re.sub(r"\[([^\]]+)\]\(([^)\s]+)\)", link, text)


def render(md, title):
    out, para = [], []

    def flush():
        if para:
            out.append("<p>" + inline(" ".join(para)) + "</p>")
            para.clear()
    for line in md.splitlines():
        m = re.match(r"(#{1,4}) (.*)", line)
        if m:
            flush()
            n = len(m.group(1))
            out.append(f'<h{n} id="{slug(m.group(2))}">{inline(m.group(2))}</h{n}>')
        elif line.startswith("- "):
            flush()
            out.append("<li>" + inline(line[2:]) + "</li>")
        elif not line.strip():
            flush()
        else:
            para.append(line.strip())
    flush()
    return f"<!doctype html>\n<html><head><meta charset=\"utf-8\"><title>{html.escape(title)}</title></head>\n<body>\n" + "\n".join(out) + "\n</body></html>\n"


def sources(src):
    for d, _, files in os.walk(src):
        for f in sorted(files):
            if f.endswith(".md"):
                yield os.path.relpath(os.path.join(d, f), src)


def build(src, out):
    n = 0
    for rel in sorted(sources(src)):
        md = open(os.path.join(src, rel), encoding="utf-8").read()
        title = next((l[2:] for l in md.splitlines() if l.startswith("# ")), rel)
        dst = os.path.join(out, rel[:-3] + ".html")
        os.makedirs(os.path.dirname(dst), exist_ok=True)
        with open(dst, "w", encoding="utf-8") as f:
            f.write(render(md, title))
        n += 1
    return n


def stamp(src):
    return sorted((rel, os.path.getmtime(os.path.join(src, rel))) for rel in sources(src))


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--once", action="store_true", help="build and exit instead of watching")
    ap.add_argument("--out", default=os.path.join(ROOT, "site"))
    ap.add_argument("--src", default=os.path.join(ROOT, "docs"))
    a = ap.parse_args()
    print(f"built {build(a.src, a.out)} pages into {a.out}", flush=True)
    if a.once:
        return
    print("watching docs/ for changes (Ctrl-C to stop)", flush=True)
    last = stamp(a.src)
    while True:
        time.sleep(1)
        now = stamp(a.src)
        if now != last:
            print(f"[watch] change seen, rebuilt {build(a.src, a.out)} pages", flush=True)
            last = now
        else:
            print(f"[watch] {len(now)} pages up to date", flush=True)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(130)
