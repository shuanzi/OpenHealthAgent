"""Runs in a disposable test container on the isolated Compose network."""

import hashlib
import hmac
import http.client
import json
import select
import socket
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack


def check(ok, label):
    if not ok:
        sys.exit("probe: " + label)


host = "health-server.railway.internal"
fixture = json.load(sys.stdin)
device, secret = fixture["id"], fixture["key"]
payload = json.dumps(fixture["payload"], separators=(",", ":")).encode()
ingest = "/api/v1/mobile/ingest-batch"
sync = "/api/v1/mobile/sync-status?device_id=" + device


def headers(method, target, body=b"", offset=0):
    stamp = str(int(time.time()) + offset)
    canonical = "\n".join([method, target, stamp, hashlib.sha256(body).hexdigest()])
    return {
        "X-Device-ID": device,
        "X-Timestamp": stamp,
        "X-Signature": hmac.new(
            secret.encode(), canonical.encode(), hashlib.sha256
        ).hexdigest(),
        "Content-Type": "application/json",
    }


def request(method, path, body=b"", signed=None, port=8080):
    conn = http.client.HTTPConnection(host, port, timeout=5)
    try:
        conn.request(method, path, body, headers=signed or {})
        response = conn.getresponse()
        response.read()
        return response.status
    finally:
        conn.close()


check(
    request("GET", "/healthz") == request("GET", "/readyz", port=8787) == 200, "probes"
)
check(
    request("GET", "/readyz") == request("GET", sync, port=8787) == 404, "route split"
)
check(
    request("GET", "/api/v1/openclaw/events?consumer=health-assistant", port=8787)
    == 401,
    "worker token",
)
check(request("GET", sync) == 401, "missing signature")
check(
    request("GET", sync, signed=headers("GET", sync, offset=-400)) == 401,
    "expired signature",
)
valid = headers("POST", ingest, payload)
with ThreadPoolExecutor(2) as pool:
    results = list(
        pool.map(lambda _: request("POST", ingest, payload, valid), range(2))
    )
check(sorted(results) == [202, 401], "concurrent replay")
sync_headers = headers("GET", sync)
check(request("GET", sync, signed=sync_headers) == 200, "signed sync")
check(request("GET", sync, signed=sync_headers) == 401, "sync replay")
time.sleep(0.22)
check(request("GET", sync + "&x=y", signed=headers("GET", sync)) == 401, "raw query")
check(
    request("POST", ingest, payload + b" ", headers("POST", ingest, payload, offset=1))
    == 401,
    "body tamper",
)
# Announce the size without racing a 1 MiB socket write against early close.
check(
    request("POST", ingest, signed={**valid, "Content-Length": str(1024**2 + 1)})
    == 413,
    "declared body limit",
)
chunk_headers = {**valid, "Transfer-Encoding": "chunked"}
conn = http.client.HTTPConnection(host, 8080, timeout=5)
try:
    conn.request(
        "POST",
        ingest,
        [b"x" * (64 * 1024)] * 16 + [b"x"],
        chunk_headers,
        encode_chunked=True,
    )
    check(conn.getresponse().status == 413, "streamed body limit")
finally:
    conn.close()
check(
    request("POST", ingest, signed={**valid, "Content-Length": "invalid"}) == 400,
    "invalid length",
)


def slow_header():
    with socket.create_connection((host, 8080), timeout=20) as conn:
        conn.sendall(b"GET /healthz HTTP/1.1\r\nHost: test\r\nX-Slow: ")
        start = time.monotonic()
        try:
            while not select.select([conn], [], [], 0.5)[0]:
                check(time.monotonic() - start < 17, "slow header stayed open")
                conn.sendall(b"a")
            check(conn.recv(1) == b"", "unexpected slow header response")
        except (ConnectionResetError, BrokenPipeError):
            pass
        check(14 <= time.monotonic() - start < 17, "header deadline")


with ThreadPoolExecutor(1) as pool:
    future = pool.submit(slow_header)
    with socket.create_connection((host, 8080), timeout=3) as conn:
        conn.sendall(b"GET /healthz HTTP/1.1\r\nX-Large: " + b"x" * 17000)
        try:
            check(conn.recv(1) == b"", "header limit")
        except ConnectionResetError:
            pass
    check(
        request("GET", "/readyz", port=8787) == 200, "private probe under slow header"
    )
    future.result()

# Four admitted uploads occupy all mobile slots until their absolute body deadlines.
with ExitStack() as stack:
    readers = []
    for index in range(4):
        sock = stack.enter_context(socket.create_connection((host, 8080), timeout=20))
        reader = stack.enter_context(sock.makefile("rb"))
        h = {
            **headers("POST", ingest, payload, offset=index + 10),
            "Host": host,
            "Content-Length": str(len(payload)),
            "Expect": "100-continue",
        }
        lines = [
            f"POST {ingest} HTTP/1.1",
            *(f"{k}: {v}" for k, v in h.items()),
            "",
            "",
        ]
        sock.sendall("\r\n".join(lines).encode())
        check(
            b" 100 " in reader.readline() and reader.readline() == b"\r\n",
            "admission count",
        )
        readers.append(reader)
    check(request("GET", sync, signed=headers("GET", sync)) == 429, "full admission")
    check(
        request("GET", "/healthz") == request("GET", "/readyz", port=8787) == 200,
        "probe capacity",
    )
    for reader in readers:
        check(b" 408 " in reader.readline(), "slow body deadline")

# A new signature with identical business input is a successful idempotent retry.
check(
    request("POST", ingest, payload, headers("POST", ingest, payload, offset=3)) == 202,
    "batch retry",
)
changed = json.dumps({**fixture["payload"], "workouts": []}).encode()
check(
    request("POST", ingest, changed, headers("POST", ingest, changed, offset=4)) == 409,
    "batch conflict",
)
deleted = {
    **fixture["payload"],
    "batch_id": fixture["payload"]["batch_id"] + "-delete",
    "samples": [
        {
            **fixture["payload"]["samples"][0],
            "operation": "delete",
            "value": None,
            "unit": None,
        }
    ],
    "workouts": [],
    "sleep_segments": [],
}
delete_body = json.dumps(deleted).encode()
check(
    request("POST", ingest, delete_body, headers("POST", ingest, delete_body)) == 202,
    "delete",
)
for method, target, body in [("GET", sync, b""), ("POST", ingest, payload)]:
    fresh = headers(method, target, body, offset=25)
    for invalid in [
        {},
        {**fresh, "X-Device-ID": "unregistered"},
        {**fresh, "X-Signature": "0" * 64},
        headers(method, target, body, offset=-401),
    ]:
        # Pace this auth matrix separately from the burst/admission scenario.
        time.sleep(0.22)
        check(
            request(method, target, body, {**invalid, "X-Forwarded-Host": "private"})
            == 401,
            "mobile auth",
        )
    check(request(method, target, body, port=8787) == 404, "mobile on private port")
for port in (8080, 8787):
    for path in (
        "/docs",
        "/redoc",
        "/openapi.json",
        "/api/v1/admin/diagnostics",
        "/data/db/health.db",
    ):
        check(request("GET", path, port=port) == 404, "forbidden route")
check(request("GET", "/healthz", port=8787) == 404, "public probe on private port")
print(
    "direct HTTP route/auth matrix, replay, body limit, header size and 15s deadline passed"
)
