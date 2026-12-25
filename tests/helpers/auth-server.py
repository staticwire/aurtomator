#!/usr/bin/env python3
"""Local https server for the bats tests: each GET gets HTTP 401 with a Basic challenge, and its path
goes to the log. Usage: auth-server.py <port> <ready file> <cert> <key> <log> [<seconds>]; answers wait
the seconds after the request, and it exits after 10 s without a request."""
import http.server
import ssl
import sys
import time


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(sys.argv[5], "a") as log:
            log.write(self.path + "\n")
        time.sleep(float(sys.argv[6]) if len(sys.argv) > 6 else 0)
        self.send_response(401)
        self.send_header("WWW-Authenticate", 'Basic realm="test"')
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass


class Server(http.server.HTTPServer):
    idle = False

    def handle_timeout(self):
        self.idle = True


server = Server(("127.0.0.1", int(sys.argv[1])), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(sys.argv[3], sys.argv[4])
server.socket = context.wrap_socket(server.socket, server_side=True)
server.timeout = 10
open(sys.argv[2], "w").close()
while not server.idle:
    server.handle_request()
server.server_close()
