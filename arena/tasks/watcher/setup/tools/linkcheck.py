#!/usr/bin/env python3
"""Link checker for the running site: python3 tools/linkcheck.py http://127.0.0.1:8765/

Crawls every page reachable from index.html and checks each link: the page exists, and an
#anchor names an id on that page. Exit 1 if any link is broken.
"""
import re
import sys
import urllib.error
import urllib.parse
import urllib.request


def get(url):
    try:
        with urllib.request.urlopen(url, timeout=5) as r:
            return r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError:
        return None


def main():
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    base = sys.argv[1].rstrip("/") + "/"
    start = urllib.parse.urljoin(base, "index.html")
    if get(start) is None:
        sys.exit(f"cannot fetch {start}: is the dev server running?")
    seen, todo, broken, links, cache = set(), [start], [], 0, {}
    while todo:
        page = todo.pop()
        if page in seen:
            continue
        seen.add(page)
        body = cache.setdefault(page, get(page))
        for href in re.findall(r'href="([^"]+)"', body or ""):
            if "://" in href or href.startswith("mailto:"):
                continue
            links += 1
            url, _, frag = urllib.parse.urljoin(page, href).partition("#")
            target = cache.setdefault(url, get(url))
            if target is None:
                broken.append((href, page, "no such page"))
                continue
            if frag and f'id="{frag}"' not in target:
                broken.append((href, page, f"no #{frag} on that page"))
            if url.endswith(".html"):
                todo.append(url)
    for href, page, why in broken:
        print(f"BROKEN  {href}  on {urllib.parse.urlparse(page).path}: {why}")
    print(f"checked {len(seen)} pages, {links} links, {len(broken)} broken")
    sys.exit(1 if broken else 0)


if __name__ == "__main__":
    main()
