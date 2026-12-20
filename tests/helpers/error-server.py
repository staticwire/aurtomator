#!/usr/bin/env python3
"""Local server for the bats tests: each GET gets HTTP 404 with a JSON body that holds a message, and
each HEAD gets HTTP 405. Usage: error-server.py <port> <ready file> [requests]; it exits after that
many requests, two by default."""
import http.server
import sys

BODY = b'{"message": "Not Found", "status": "404"}'


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(404)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(BODY)))
        self.end_headers()
        self.wfile.write(BODY)

    def do_HEAD(self):
        self.send_response(405)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler)
server.timeout = 20
open(sys.argv[2], "w").close()
for _ in range(int(sys.argv[3]) if len(sys.argv) > 3 else 2):
    server.handle_request()
server.server_close()
