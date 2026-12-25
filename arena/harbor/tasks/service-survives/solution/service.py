import http.server
import urllib.parse


class Service(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(url.query)
        if url.path == "/health":
            self.reply(200, "ready")
        elif url.path == "/sum":
            self.reply(200, str(int(q["a"][0]) + int(q["b"][0])))
        else:
            self.reply(404, "not found")

    def reply(self, status, text):
        self.send_response(status)
        self.send_header("Content-Length", str(len(text)))
        self.end_headers()
        self.wfile.write(text.encode())


http.server.ThreadingHTTPServer(("0.0.0.0", 8231), Service).serve_forever()
