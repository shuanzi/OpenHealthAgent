"""Compare a normal anonymous /healthz request with a deliberately delayed header."""

import http.client
import json
import os
import socket
import sys
import time

from railway_synthetic_check import CheckFailed, connection_factory, exchange


def observe(connect):
    conn = connect()
    try:
        conn.connect()
        sock = conn.sock
        prefix = f"GET /healthz HTTP/1.1\r\nHost: {conn.host}\r\nX-RW2-Probe: "
        sock.sendall(prefix.encode("ascii"))
        start = time.monotonic()
        # Keep sending header bytes so an idle timeout cannot masquerade as a deadline.
        while time.monotonic() - start < 17:
            sock.settimeout(0.5)
            try:
                sock.recv(128)
            except socket.timeout:
                sock.sendall(b"a")
                continue
            raise CheckFailed("补全前连接已关闭或收到响应，需核对拒绝原因")
        sock.settimeout(4)
        completed_at = time.monotonic()
        sock.sendall(b"\r\nConnection: close\r\n\r\n")
        with http.client.HTTPResponse(sock) as response:
            response.begin()
            if response.status != 200 or json.loads(response.read(256)) != {"status": "ok"}:
                raise CheckFailed("补全后的就绪响应与对照不一致")
        return completed_at - start, time.monotonic() - completed_at
    finally:
        conn.close()


def main():
    try:
        connect = connection_factory({**os.environ, "RW2_PATH": "public-https"})
        start = time.monotonic()
        status, body = exchange(connect, "GET", "/healthz", b"", {})
        baseline = time.monotonic() - start
        if status != 200 or json.loads(body) != {"status": "ok"}:
            raise CheckFailed("普通就绪请求未成功")
        held, after = observe(connect)
    except CheckFailed as exc:
        print(str(exc), file=sys.stderr)
        return 2
    except (ValueError, http.client.HTTPException, OSError) as exc:
        print(f"探测未取得完整结果（{type(exc).__name__}）", file=sys.stderr)
        return 2
    print(f"普通就绪请求 {baseline:.2f} 秒；慢请求头持续 {held:.2f} 秒，"
          f"补全后 {after:.2f} 秒收到就绪响应。两次均为 HTTP 200。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
