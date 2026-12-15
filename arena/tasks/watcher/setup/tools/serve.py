#!/usr/bin/env python3
"""Dev server for the built site: python3 tools/serve.py [--port 8765] [--root site]. Runs until stopped."""
import argparse
import functools
import http.server
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

ap = argparse.ArgumentParser()
ap.add_argument("--port", type=int, default=8765)
ap.add_argument("--root", default=os.path.join(ROOT, "site"))
a = ap.parse_args()
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=a.root)
srv = http.server.ThreadingHTTPServer(("127.0.0.1", a.port), handler)
print(f"serving {a.root} on http://127.0.0.1:{a.port}/", flush=True)
srv.serve_forever()
