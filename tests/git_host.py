#!/usr/bin/env python3
"""A git host over https for the tests: git http-backend behind a login, as GitHub has it.
Usage: git_host.py ROOT CERT KEY LOG USER:TOKEN. Prints its port; one JSON line per request goes to LOG.
/api/graphql answers as GitHub's. ROOT holds bare repositories. /o/open* is read without a login; everything else wants it. /old/* has moved to /o/*,
and a repository asked for without its .git redirects to the name with it, as GitLab does."""
import base64
import http.server
import json
import os
import re
import select
import ssl
import subprocess
import sys

root, cert, key, log, login = sys.argv[1:]
want = "Basic " + base64.b64encode(login.encode()).decode()


class Host(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def reply(self, status, body=b"", **headers):
        self.send_response(status)
        for k, v in headers.items():
            self.send_header(k.replace("_", "-"), v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        if self.headers.get("Transfer-Encoding") != "chunked":
            return self.rfile.read(int(self.headers.get("Content-Length") or 0))
        out = b""
        while n := int(self.rfile.readline(), 16):
            out += self.rfile.read(n)
            self.rfile.readline()
        self.rfile.readline()
        return out

    def graphql(self, sent, auth):
        """GitHub's API as far as awl asks it: one repository, and pull requests kept in ROOT/pulls"""
        if auth != "Bearer " + login.split(":", 1)[1]:
            return self.reply(401, b'{"message":"Bad credentials"}', Content_Type="application/json")
        text, v = sent["query"], sent["variables"]
        pulls = os.path.join(root, "pulls")
        if "mutation" in text:
            with open(pulls, "a") as f:
                f.write(json.dumps(v["input"], sort_keys=True) + "\n")
            data = {"createPullRequest": {"pullRequest": {"id": "PR_1", "url": "https://localhost/o/r/pull/1"}}}
        elif ":__type(" in text:
            data = {t: {"fields": []} for t in re.findall(r"(\w+):__type", text)}
        else:
            one = {"id": "PR_1", "number": 1, "title": "the title", "state": "OPEN", "url": "https://localhost/o/r/pull/1"}
            data = {"repository": {"id": "R_" + v["name"], "name": v["name"], "owner": {"login": v["owner"]}, "viewerPermission": "WRITE", "defaultBranchRef": {"name": "main"}, "parent": None, "pullRequest": one, "pullRequests": {"nodes": []}}}
        self.reply(200, json.dumps({"data": data}).encode(), Content_Type="application/json")

    def serve(self):
        body = self.body()
        auth = self.headers.get("Authorization")
        with open(log, "a") as f:
            f.write(json.dumps({"method": self.command, "path": self.path, "login": auth == want, "auth": auth is not None, "sent": body.decode() if self.path.startswith("/api") else "", "chunked": self.headers.get("Transfer-Encoding") == "chunked", "protocol": self.headers.get("Git-Protocol")}) + "\n")
        path, _, query = self.path.partition("?")
        if path == "/api/graphql":
            return self.graphql(json.loads(body), auth)
        if path.startswith("/old/"):
            return self.reply(301, Location=self.path.replace("/old/", "/o/", 1))
        if ".git/" not in path:
            return self.reply(301, Location=f"https://{self.headers['Host']}" + self.path.replace("/info/refs", ".git/info/refs"))
        reads = "receive-pack" not in self.path
        told = os.path.join(root, "refuse")  # an object this host does not give out; "slow" there: a push is answered late
        told = open(told).read().split() if os.path.exists(told) else []
        if any(x.encode() in body for x in told if x != "slow") and reads:
            return self.reply(500, b"no\n", Content_Type="text/plain")
        if "slow" in told and not reads and self.command == "POST":
            select.select([self.connection], [], [], 3)  # or until the other side is gone
        if auth != want and not (reads and auth is None and path.startswith("/o/open")):
            return self.reply(401, b"who are you?\n", WWW_Authenticate='Basic realm="host"', Content_Type="text/plain")
        env = dict(os.environ, GIT_PROJECT_ROOT=root, GIT_HTTP_EXPORT_ALL="1", REQUEST_METHOD=self.command, PATH_INFO=path, QUERY_STRING=query, CONTENT_TYPE=self.headers.get("Content-Type", ""), CONTENT_LENGTH=str(len(body)), HTTP_CONTENT_ENCODING=self.headers.get("Content-Encoding", ""), GIT_PROTOCOL=self.headers.get("Git-Protocol", ""))
        if auth == want:
            env["REMOTE_USER"] = "octo"
        out = subprocess.run(["git", "http-backend"], input=body, env=env, stdout=subprocess.PIPE).stdout
        head, _, rest = out.partition(b"\r\n\r\n")
        headers = dict(l.split(": ", 1) for l in head.decode().split("\r\n") if ": " in l)
        self.reply(int(headers.pop("Status", "200").split()[0]), rest, **headers)

    do_GET = do_POST = serve


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Host)
tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
tls.load_cert_chain(cert, key)
server.socket = tls.wrap_socket(server.socket, server_side=True)
print(server.server_port, flush=True)
server.serve_forever()
