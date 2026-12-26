#!/usr/bin/env python3
"""The Google Cloud APIs `awl quota` reads, for the end-to-end checks: BigQuery has one row, the rest nothing. What awl
makes of their replies is tested in src/quota_test.zig, without a server.
Usage: fake_gcp.py LOG TOKEN   prints its port, then serves until killed; each request's path goes to LOG"""
import http.server
import json
import sys

ROW = ("2026-12-16", "gemini-3-pro", "140", "210000", "61000", "280000")  # day, model, requests, in, out, total


class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.rfile.read(int(self.headers.get("Content-Length") or 0))
        with open(sys.argv[1], "a") as f:
            f.write(self.path + "\n")
        known = self.headers.get("Authorization") == "Bearer " + sys.argv[2]
        rows = {"jobComplete": True, "rows": [{"f": [{"v": x} for x in ROW]}]} if self.path.endswith("/queries") else {}
        b = json.dumps(rows if known else {"error": {"message": "who are you?"}}).encode()
        self.send_response(200 if known else 401)
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    do_POST = do_GET

    def log_message(self, *args):
        pass


s = http.server.HTTPServer(("127.0.0.1", 0), H)
print(s.server_address[1], flush=True)
s.serve_forever()
