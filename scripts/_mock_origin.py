#!/usr/bin/env python3
"""Mock origin used by the token-passing test.

It does three things:
  1. sets its own cookie (like a real app session)
  2. echoes back the headers it received, so we can prove the waiting-room
     token reached the origin
  3. echoes the incoming Cookie header, so we can prove the browser sent
     both cookies back on the next request
"""
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        lines = [
            "path=%s" % self.path,
            "x-wr-session=%s" % self.headers.get("X-WR-Session", "-"),
            "cookie=%s" % self.headers.get("Cookie", "-"),
        ]
        for k, v in self.headers.items():
            lines.append("hdr:%s=%s" % (k, v))
        body = ("\n".join(lines) + "\n").encode()
        self.send_response(200)
        self.send_header("Set-Cookie", "up_sid=upstream-abc; Path=/; HttpOnly")
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8901
    HTTPServer(("127.0.0.1", port), Handler).serve_forever()
