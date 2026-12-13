#!/usr/bin/env python3
"""Local server for the bats tests: each GET gets HTTP 404 with a JSON body that holds a message.
Usage: error-server.py <port> <ready file>; it exits after two requests."""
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

    def log_message(self, *args):
        pass


server = http.server.HTTPServer(("127.0.0.1", int(sys.argv[1])), Handler)
server.timeout = 20
open(sys.argv[2], "w").close()
server.handle_request()
server.handle_request()
server.server_close()
