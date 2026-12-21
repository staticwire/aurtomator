#!/usr/bin/env python3
"""Local server for the bats tests: each connection on 127.0.0.1 gets an SSH banner and is closed, so
ssh -v gets as far as loading its identity files. Usage: ssh-banner.py <port> <ready file>; it exits
after 30 seconds."""
import socket
import sys
import time

s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", int(sys.argv[1])))
s.listen(8)
s.settimeout(30)
open(sys.argv[2], "w").close()
end = time.time() + 30
while time.time() < end:
    try:
        c, _ = s.accept()
    except Exception:
        break
    c.sendall(b"SSH-2.0-probe\r\n")
    time.sleep(0.2)
    c.close()
s.close()
