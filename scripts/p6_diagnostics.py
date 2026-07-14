#!/usr/bin/env python3
"""只读输出 P6 本地诊断状态；不输出健康 payload、值、设备标识或 secret。"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.error
import urllib.request
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SERVER_ROOT = ROOT / "services" / "health-server"
if str(SERVER_ROOT) not in sys.path:
    sys.path.insert(0, str(SERVER_ROOT))

from health_server.config import HealthServerConfig  # noqa: E402
from health_server.diagnostics import build_local_diagnostics  # noqa: E402


LABELS = (
    ("server_status", "服务状态"),
    ("repository_status", "本地仓库"),
    ("schema_version", "Schema"),
    ("ios_last_sync_at", "iOS 最近成功同步"),
    ("ingest_persisted_success_count", "已持久化成功 batch 数"),
    ("ingest_persisted_failure_count", "已持久化失败 batch 数"),
    ("event_outbox_backlog", "事件 backlog"),
    ("last_summary_run_at", "最近 summary"),
    ("openclaw_activity_status", "OpenClaw 活动状态"),
    ("openclaw_last_activity_at", "OpenClaw 最近活动"),
    ("last_insight_at", "最近 insight"),
    ("recent_blocked_or_high_risk_audit_count", "最近阻断审计数"),
    ("last_blocked_or_high_risk_audit_at", "最近阻断审计时间"),
)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="OpenHealthAgent 本地只读诊断")
    parser.add_argument("--db", type=Path, required=True, help="本地 health.db 路径")
    parser.add_argument(
        "--server-url",
        default=os.getenv("HEALTH_SERVER_BASE_URL", "http://127.0.0.1:8787"),
        help="health-server 本地地址（默认读取 HEALTH_SERVER_BASE_URL）",
    )
    parser.add_argument("--json", action="store_true", help="输出机器可读 JSON")
    return parser.parse_args()


def probe_server_status(base_url: str) -> str:
    request = urllib.request.Request(
        base_url.rstrip("/") + "/healthz",
        headers={"Accept": "application/json"},
        method="GET",
    )
    try:
        with urllib.request.urlopen(request, timeout=0.3) as response:
            payload = json.loads(response.read().decode("utf-8"))
    except urllib.error.HTTPError:
        return "degraded"
    except (urllib.error.URLError, TimeoutError, OSError):
        return "offline"
    except (UnicodeDecodeError, json.JSONDecodeError):
        return "degraded"
    return "ok" if response.status == 200 and payload.get("status") == "ok" else "degraded"


def main() -> int:
    args = parse_args()
    config = HealthServerConfig(db_path=args.db)
    status = build_local_diagnostics(config)
    status["server_status"] = probe_server_status(args.server_url)
    if args.json:
        print(json.dumps(status, sort_keys=True, ensure_ascii=False))
        return 0 if status["repository_status"] == "available" else 1

    for key, label in LABELS:
        value = status[key]
        print(f"{label}: {value if value is not None else '-'}")
    print("Ingest 计数口径: 仅含已持久化 batch，不代表所有被拒 HTTP 请求")
    print("OpenClaw connected 口径: 仅表示观察到近期活动，不是持续连接探针")
    return 0 if status["repository_status"] == "available" else 1


if __name__ == "__main__":
    raise SystemExit(main())
