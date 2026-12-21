#!/usr/bin/env python3
"""Local server for the bats tests: raw answers by path, to HEAD and GET alike. `/chain-html` answers 302
with Content-Type text/html and Location /final-noct, and `/final-noct` answers 200 with 3 bytes and no
Content-Type. Usage: answer-server.py <port> <ready file> [requests]; it exits after that many requests,
two by default, or after 20 seconds without a request."""
import socket
import sys


def answer(status, headers, body, head):
    out = status + b"\r\n" + b"".join(h + b"\r\n" for h in headers) + b"\r\n"
    return out if head else out + body


def route(method, path):
    head = method == "HEAD"
    if path == "/chain-html":
        headers = [b"Location: /final-noct", b"Content-Type: text/html", b"Content-Length: 0"]
        return answer(b"HTTP/1.1 302 Found", headers, b"", head)
    if path == "/final-noct":
        return answer(b"HTTP/1.1 200 OK", [b"Content-Length: 3"], b"abc", head)
    return answer(b"HTTP/1.1 404 Not Found", [b"Content-Length: 0"], b"", head)


def handle(conn):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = conn.recv(4096)
        if not chunk:
            return
        data += chunk
    method, path, _ = data.split(b"\r\n")[0].decode("latin-1").split(" ", 2)
    conn.sendall(route(method, path))


server = socket.socket()
server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(("127.0.0.1", int(sys.argv[1])))
server.listen(16)
server.settimeout(20)
open(sys.argv[2], "w").close()
for _ in range(int(sys.argv[3]) if len(sys.argv) > 3 else 2):
    try:
        conn, _ = server.accept()
    except socket.timeout:
        break
    with conn:
        handle(conn)
server.close()
