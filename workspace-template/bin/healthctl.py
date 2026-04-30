#!/usr/bin/env python3
"""Small dependency-free client for openclaw-health server.

This script is intended to be called by OpenClaw via exec from the agent workspace.
It reads configuration from environment, ~/.openclaw/openclaw-health.env, and
<workspace>/openclaw-health/.env.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any


def load_env_file(path: Path) -> None:
    if not path.exists():
        return
    try:
        for raw in path.read_text(encoding="utf-8").splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            key = key.strip()
            value = value.strip().strip('"').strip("'")
            os.environ.setdefault(key, os.path.expandvars(value))
    except Exception:
        return


def bootstrap_env() -> None:
    home = Path(os.environ.get("OPENCLAW_HOME", str(Path.home() / ".openclaw"))).expanduser()
    load_env_file(home / "openclaw-health.env")
    cwd = Path.cwd()
    load_env_file(cwd / "openclaw-health" / ".env")
    load_env_file(cwd / ".env")


def config() -> tuple[str, str]:
    bootstrap_env()
    base = os.environ.get("OPENCLAW_HEALTH_API_BASE", "http://127.0.0.1:8787").rstrip("/")
    key = os.environ.get("OPENCLAW_HEALTH_API_KEY", "")
    if not key or key == "change-me":
        print("ERROR: OPENCLAW_HEALTH_API_KEY missing or still set to change-me", file=sys.stderr)
        sys.exit(2)
    return base, key


def request_json(method: str, path: str, *, params: dict[str, Any] | None = None, body: Any | None = None) -> Any:
    base, key = config()
    url = base + path
    if params:
        qs = urllib.parse.urlencode({k: v for k, v in params.items() if v is not None})
        url += "?" + qs
    data = None
    headers = {"X-OpenClaw-Health-Key": key}
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method.upper(), headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            raw = resp.read().decode("utf-8")
            if not raw.strip():
                return {"ok": True, "status": resp.status}
            return json.loads(raw)
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        print(json.dumps({"ok": False, "status": e.code, "error": raw}, ensure_ascii=False), file=sys.stderr)
        sys.exit(1)
    except Exception as e:
        print(json.dumps({"ok": False, "error": str(e)}, ensure_ascii=False), file=sys.stderr)
        sys.exit(1)


def dump(obj: Any) -> None:
    print(json.dumps(obj, ensure_ascii=False, indent=2, sort_keys=True))


def main() -> int:
    parser = argparse.ArgumentParser(prog="healthctl")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("context")
    p.add_argument("--days", type=int, default=7)

    p = sub.add_parser("daily")
    p.add_argument("--date", required=True)

    p = sub.add_parser("trend")
    p.add_argument("--metric", required=True)
    p.add_argument("--start", required=True)
    p.add_argument("--end", required=True)

    p = sub.add_parser("workouts")
    p.add_argument("--days", type=int, default=7)

    p = sub.add_parser("aggregate")
    p.add_argument("--date", required=True)

    sub.add_parser("sync-status")
    sub.add_parser("goals")
    sub.add_parser("health")

    args = parser.parse_args()

    if args.cmd == "context":
        dump(request_json("GET", "/api/v1/openclaw/context", params={"days": args.days}))
    elif args.cmd == "daily":
        dump(request_json("GET", f"/api/v1/daily/{args.date}"))
    elif args.cmd == "trend":
        dump(request_json("GET", "/api/v1/trend", params={"metric": args.metric, "start": args.start, "end": args.end}))
    elif args.cmd == "workouts":
        dump(request_json("GET", "/api/v1/workouts", params={"days": args.days}))
    elif args.cmd == "aggregate":
        dump(request_json("POST", f"/api/v1/aggregate/{args.date}"))
    elif args.cmd == "sync-status":
        dump(request_json("GET", "/api/v1/sync/status"))
    elif args.cmd == "goals":
        dump(request_json("GET", "/api/v1/goals"))
    elif args.cmd == "health":
        base, _key = config()
        url = base + "/health"
        with urllib.request.urlopen(url, timeout=5) as resp:
            raw = resp.read().decode("utf-8")
            print(raw)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
