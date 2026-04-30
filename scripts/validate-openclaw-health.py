#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import os
import subprocess
import sys
import urllib.request
from pathlib import Path

BOOTSTRAP = ["AGENTS.md", "SOUL.md", "IDENTITY.md", "TOOLS.md", "USER.md", "HEARTBEAT.md", "MEMORY.md"]
REQUIRED = [
    "skills/openclaw-health/SKILL.md",
    "bin/healthctl.py",
    "openclaw-health/README.md",
    "openclaw-health/workflows/morning-report.prompt.md",
]


def load_env(path: Path) -> None:
    if not path.exists():
        return
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        os.environ.setdefault(k.strip(), os.path.expandvars(v.strip().strip('"').strip("'")))


def check_url(url: str, key: str | None = None) -> bool:
    try:
        req = urllib.request.Request(url)
        if key:
            req.add_header("X-OpenClaw-Health-Key", key)
        with urllib.request.urlopen(req, timeout=5) as resp:
            return 200 <= resp.status < 300
    except Exception as e:
        print(f"WARN: HTTP check failed: {url}: {e}")
        return False


def main() -> int:
    p = argparse.ArgumentParser()
    p.add_argument("--home", default=os.environ.get("OPENCLAW_HOME", str(Path.home() / ".openclaw")))
    p.add_argument("--workspace", default=os.environ.get("OPENCLAW_WORKSPACE", str(Path.home() / ".openclaw" / "workspace")))
    p.add_argument("--agent-id", default=os.environ.get("OPENCLAW_AGENT_ID", "main"))
    p.add_argument("--skip-server", action="store_true")
    args = p.parse_args()

    home = Path(args.home).expanduser()
    workspace = Path(args.workspace).expanduser()

    load_env(home / "openclaw-health.env")
    load_env(workspace / "openclaw-health" / ".env")
    load_env(Path.cwd() / ".env")

    errors: list[str] = []
    if not workspace.exists():
        errors.append(f"Workspace missing: {workspace}")
    else:
        for f in BOOTSTRAP + REQUIRED:
            if not (workspace / f).exists():
                errors.append(f"Missing workspace file: {f}")

    skill = workspace / "skills" / "openclaw-health" / "SKILL.md"
    if skill.exists():
        txt = skill.read_text(encoding="utf-8")
        if not txt.startswith("---") or "name: openclaw-health" not in txt:
            errors.append("SKILL.md frontmatter appears invalid or missing name")

    api_base = os.environ.get("OPENCLAW_HEALTH_API_BASE", "http://127.0.0.1:8787").rstrip("/")
    api_key = os.environ.get("OPENCLAW_HEALTH_API_KEY", "")
    if not api_key or api_key == "change-me":
        errors.append("OPENCLAW_HEALTH_API_KEY missing or still set to change-me")

    if not args.skip_server and api_key and api_key != "change-me":
        check_url(f"{api_base}/health")
        check_url(f"{api_base}/api/v1/openclaw/context?days=1", key=api_key)

    if (workspace / "bin" / "healthctl.py").exists() and api_key and api_key != "change-me":
        try:
            out = subprocess.run(
                [sys.executable, str(workspace / "bin" / "healthctl.py"), "health"],
                cwd=str(workspace),
                env=os.environ.copy(),
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                timeout=8,
            )
            if out.returncode != 0:
                print("WARN: healthctl health failed:", out.stderr.strip())
        except Exception as e:
            print(f"WARN: healthctl check skipped/failed: {e}")

    if errors:
        print("Validation failed:")
        for e in errors:
            print(f"- {e}")
        return 1

    print("Validation passed.")
    print(f"Agent ID:  {args.agent_id}")
    print(f"Workspace: {workspace}")
    print(f"API base:  {api_base}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
