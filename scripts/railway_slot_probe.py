"""Drive the RW2 timeout probe over the selected synthetic service's public HTTPS domain."""

import json
import os
import re
import sys
import time
import uuid
from concurrent.futures import ThreadPoolExecutor

from railway_synthetic_check import (
    CheckFailed, FIXTURE, INGEST, _signature, connection_factory, exchange,
)


def require(condition, message):
    if not condition:
        raise CheckFailed(message)


def check(run=None):
    require(os.getenv("RW2_PATH") == "public-https", "需要公网 HTTPS 路径")
    connect = connection_factory(os.environ)
    device = os.environ["RW2_DEVICE_ID"]
    secret = os.environ["RW2_DEVICE_SECRET"]
    require(re.fullmatch(r"rw2-[a-z0-9-]{1,60}", device) and len(secret.encode()) >= 32,
            "需要合成设备凭据")
    start = time.monotonic()

    def request(method, target, body=b"", signed=True):
        headers = {}
        if signed:
            epoch = int(time.time())
            headers = {"Content-Type": "application/json", "X-Device-Id": device,
                       "X-Timestamp": str(epoch),
                       "X-Signature": _signature(secret, method, target, epoch, body)}
        since = time.monotonic()
        # The client must outlive the server's real 30-second response budget.
        code, data = exchange(lambda: connect(timeout=45), method, target, body, headers)
        return code, json.loads(data), time.monotonic() - since

    def sync(label):
        target = f"/api/v1/mobile/sync-status?device_id={device}&rw2_check={label}"
        code, data, _ = request("GET", target)
        if code == 200:
            require(data.get("device_id") == device and data.get("server_status") == "ok",
                    "签名查询回执不匹配")
        elif code == 429:
            require(data == {"detail": "request rejected"}, "拒绝并非预期的应用响应")
        print(f"T25 {label} sync={code} elapsed={time.monotonic()-start:.2f}", flush=True)
        return code

    def health():
        code, data, _ = request("GET", "/healthz", signed=False)
        require((code, data) == (200, {"status": "ok"}), "公网探针异常")
        print(f"T25 healthz=200 elapsed={time.monotonic()-start:.2f}", flush=True)

    health()
    require(sync("baseline") == 200, "基线未就绪")
    if run is None:
        return

    bodies = []
    with ThreadPoolExecutor(max_workers=4) as pool:
        futures = []
        for i in range(4):
            batch = json.loads(FIXTURE.read_bytes())
            batch_id = uuid.uuid5(run, str(i))
            batch.update(device_id=device, batch_id=str(batch_id))
            for group in ("samples", "workouts", "sleep_segments"):
                for n, row in enumerate(batch[group]):
                    row["external_uuid"] = str(uuid.uuid5(batch_id, f"{group}-{n}"))
            body = json.dumps(batch, separators=(",", ":")).encode()
            bodies.append((str(batch_id), body))
            futures.append(pool.submit(request, "POST", INGEST, body))
            time.sleep(0.25)
        time.sleep(4)
        require(sync("while-running") == 429, "四个任务运行时仍接受业务请求")
        for future in futures:
            code, data, duration = future.result()
            print(f"T25 upload={code} duration={duration:.2f}", flush=True)
            require(code == 503 and data == {"detail": "request rejected"}
                    and 29.5 <= duration < 45, "未取得业务响应超时")
    require(sync("after-four-timeouts") == 429, "响应超时后名额提前释放")
    health()
    for i in range(24):
        time.sleep(1.5)
        code = sync(f"release-{i}")
        if code == 200:
            break
        require(code == 429, "等待名额释放期间状态码异常")
    else:
        raise CheckFailed("任务结束后新请求仍未恢复")
    for batch_id, body in bodies:
        code, data, _ = request("POST", INGEST, body)
        require(code == 202 and (data.get("status"), data.get("batch_id")) ==
                ("accepted", batch_id), "幂等重试回执不匹配")
        time.sleep(0.25)
    print("T25 idempotent_retries=4 status=202", flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: railway_slot_probe.py <run-uuid|baseline>")
    try:
        check(None if sys.argv[1] == "baseline" else uuid.UUID(sys.argv[1]))
    except (CheckFailed, OSError, ValueError, KeyError) as exc:
        sys.exit(str(exc) if isinstance(exc, CheckFailed) else type(exc).__name__)
