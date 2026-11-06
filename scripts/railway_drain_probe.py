"""Coordinate an in-flight signed upload with the parent check's SIGTERM."""

import hashlib
import hmac
import json
import socket
import sys
import time

fixture = json.loads(sys.stdin.readline())
body = json.dumps(fixture["payload"]).encode()
stamp = str(int(time.time()))
target = "/api/v1/mobile/ingest-batch"
canonical = "\n".join(["POST", target, stamp, hashlib.sha256(body).hexdigest()])
signature = hmac.new(
    fixture["key"].encode(), canonical.encode(), hashlib.sha256
).hexdigest()
headers = [
    f"POST {target} HTTP/1.1",
    "Host: health-server",
    "Expect: 100-continue",
    f"Content-Length: {len(body)}",
    f"X-Device-Id: {fixture['id']}",
    f"X-Timestamp: {stamp}",
    f"X-Signature: {signature}",
    "",
    "",
]
with (
    socket.create_connection(
        ("health-server.railway.internal", 8080), timeout=12
    ) as sock,
    sock.makefile("rb") as response,
):
    sock.sendall("\r\n".join(headers).encode())
    if b" 100 " not in response.readline() or response.readline() != b"\r\n":
        sys.exit(1)
    print("receiving-body", flush=True)
    if sys.stdin.readline().strip() != "finish":
        sys.exit(1)
    sock.sendall(body)
    if b" 202 " not in response.readline():
        sys.exit(1)
