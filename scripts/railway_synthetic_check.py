"""Exercise the RW2 public listener from one explicitly selected network path."""

import http.client
import json
import os
import re
import sys
import time
import uuid
from functools import partial

from p6_e2e import FIXTURE, _signature

INGEST = "/api/v1/mobile/ingest-batch"
MAX_RESPONSE = 64 * 1024


class CheckFailed(Exception):
    """Messages contain only fixed labels and HTTP status codes."""


def connection_factory(env):
    path = env.get("RW2_PATH")
    if path == "private-8080":
        if env.get("RAILWAY_ENVIRONMENT_NAME") != "synthetic":
            raise CheckFailed("私网检查须在 synthetic 环境内运行")
        return partial(
            http.client.HTTPConnection,
            "health-server.railway.internal",
            8080,
            timeout=10,
        )
    if path == "public-https":
        host = env.get("RW2_PUBLIC_HOST", "")
        if not re.fullmatch(
            r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.up\.railway\.app", host
        ):
            raise CheckFailed("公网检查需要从目标服务回读的 Railway HTTPS 主机名")
        return partial(http.client.HTTPSConnection, host, 443, timeout=10)
    raise CheckFailed("请显式选择 RW2_PATH=public-https 或 private-8080")


def exchange(connect, method, target, body, headers):
    # A single request, with default TLS verification and no proxy or redirect handling.
    conn = connect()
    try:
        conn.request(method, target, body=body, headers=headers)
        response = conn.getresponse()
        data = response.read(MAX_RESPONSE + 1)
        if len(data) > MAX_RESPONSE:
            raise CheckFailed("响应超过长度上限")
        return response.status, data
    finally:
        conn.close()


def run_checks(send, device, secret):
    if not re.fullmatch(r"rw2-[a-z0-9-]{1,60}", device) or len(secret.encode()) < 32:
        raise CheckFailed("需要 RW2 专用合成设备 ID 和至少 32 字节的设备密钥")

    def expect(label, status, method, target, body=b"", headers=None):
        actual, response = send(method, target, body, headers or {})
        if actual != status:
            raise CheckFailed(f"{label} 预期 HTTP {status}，实际 {actual}")
        return response

    def signed(method, target, body, offset=0):
        timestamp = int(time.time()) + offset
        return {
            "Content-Type": "application/json",
            "X-Device-Id": device,
            "X-Timestamp": str(timestamp),
            "X-Signature": _signature(secret, method, target, timestamp, body),
        }

    if json.loads(expect("匿名探针", 200, "GET", "/healthz")) != {"status": "ok"}:
        raise CheckFailed("就绪响应不符合合同")
    for path in ("/readyz", "/api/v1/openclaw/context", "/api/v1/admin/diagnostics"):
        expect("公共口路由隔离", 404, "GET", path)

    batch = json.loads(FIXTURE.read_bytes())
    batch.update(device_id=device, batch_id=str(uuid.uuid4()))
    payload = json.dumps(batch, separators=(",", ":")).encode()
    sync = "/api/v1/mobile/sync-status?device_id=" + device
    for method, target, body, success in (
        ("POST", INGEST, payload, 202),
        ("GET", sync, b"", 200),
    ):
        headers = signed(method, target, body)
        for label, invalid in (
            ("缺签", {}),
            ("错设备", {**headers, "X-Device-Id": device + "-unknown"}),
            ("错签", {**headers, "X-Signature": "0" * 64}),
            ("过期", signed(method, target, body, -600)),
        ):
            expect(label, 401, method, target, body, invalid)
            time.sleep(0.25)  # Keep HMAC checks below the public admission rate.
        if method == "POST":
            expect("正文篡改", 401, method, target, body + b" ", headers)
        else:
            expect(
                "查询篡改",
                401,
                method,
                target.replace("=rw2-", "=%72w2-"),
                body,
                headers,
            )
        result = json.loads(expect("合法签名", success, method, target, body, headers))
        if not isinstance(result, dict):
            raise CheckFailed("签名请求的响应格式不符合合同")
        if method == "POST" and (result.get("status"), result.get("batch_id")) != (
            "accepted",
            batch["batch_id"],
        ):
            raise CheckFailed("上传回执未匹配本次合成批次")
        if method == "GET" and (
            result.get("server_status"),
            result.get("device_id"),
        ) != ("ok", device):
            raise CheckFailed("同步回执未匹配本次合成设备")
        expect("原样重放", 401, method, target, body, headers)


def main():
    try:
        connect = connection_factory(os.environ)
        run_checks(
            partial(exchange, connect),
            os.getenv("RW2_DEVICE_ID", ""),
            os.getenv("RW2_DEVICE_SECRET", ""),
        )
    except CheckFailed as exc:
        print(f"RW2 入口检查失败：{exc}", file=sys.stderr)
        return 1
    except (OSError, http.client.HTTPException, ValueError):
        print("RW2 入口检查失败：连接、TLS 或响应格式异常", file=sys.stderr)
        return 1
    print(
        f"RW2 {os.environ['RW2_PATH']}：探针、公共路由、签名上传和查询、篡改与重放检查通过。"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
