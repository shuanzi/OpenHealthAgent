from __future__ import annotations

import json
import os
import shlex
import sqlite3
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SERVER_ROOT = ROOT / "services" / "health-server"
sys.path.insert(0, str(SERVER_ROOT))

from health_server.config import HealthServerConfig  # noqa: E402
from health_server.database import initialize_database  # noqa: E402


def _load_example_environment():
    result = {}
    for raw_line in (ROOT / ".env.example").read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        parsed = shlex.split(value, comments=False, posix=True)
        result[key] = parsed[0] if parsed else ""
    return result


class HealthzHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/healthz":
            self.send_response(404)
            self.end_headers()
            return
        body = b'{"status":"ok"}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format, *args):
        pass


def test_p6_diagnostics_cli_is_read_only_and_redacted(tmp_path):
    db_path = tmp_path / "health.db"
    initialize_database(
        HealthServerConfig(
            db_path=db_path,
            environment="test",
            encryption_mode="plaintext",
            allow_plaintext_storage=True,
            allowed_devices={"secret-device": "secret"},
        )
    )
    with sqlite3.connect(db_path) as connection:
        connection.execute(
            """
            INSERT INTO ingest_batches(
              id, device_id, source, received_at, status,
              affected_dates_json
            ) VALUES ('accepted', 'secret-device', 'healthkit',
                      '2026-07-14T02:00:00Z', 'accepted', '["2026-07-14"]')
            """
        )
        connection.execute(
            """
            INSERT INTO ingest_batches(
              id, device_id, source, received_at, status,
              affected_dates_json, error_message
            ) VALUES ('failed', 'secret-device', 'healthkit',
                      '2026-07-14T01:00:00Z', 'failed', '[]',
                      'sensitive-health-payload')
            """
        )
        connection.execute(
            """
            INSERT INTO event_outbox(
              id, event_type, payload_json, status, created_at
            ) VALUES ('pending-event', 'summary.updated',
                      '{"sensitive-health-payload": true}', 'pending',
                      '2026-07-14T03:00:00Z')
            """
        )
        connection.execute(
            """
            INSERT INTO health_daily_summary(
              local_date, summary_json, source_window_json,
              data_quality_json, generated_at, version
            ) VALUES ('2026-07-14', '{"sensitive-health-payload": true}', '{}',
                      '{}', '2026-07-14T04:00:00Z', 'v1')
            """
        )
        connection.execute(
            """
            INSERT INTO insights(
              id, insight_type, title, observation, evidence_json,
              explanation, suggestion, confidence, data_range_json,
              status, created_by, created_at
            ) VALUES ('insight', 'today_brief', 'sensitive-health-payload',
                      'sensitive-health-payload', '{}',
                      'sensitive-health-payload', 'sensitive-health-payload',
                      'high', '{}', 'active', 'openclaw',
                      '2026-07-14T05:00:00Z')
            """
        )
        connection.executemany(
            """
            INSERT INTO audit_log(
              id, actor, action, resource_type, resource_id,
              scope_json, metadata_json, created_at
            ) VALUES (?, 'openclaw', 'tool.call', 'health_context', NULL,
                      '{}', ?, ?)
            """,
            [
                ("allowed-audit", '{"status": "allowed"}', "2026-07-14T06:00:00Z"),
                ("blocked-audit", '{"status": "blocked"}', "2026-07-14T07:00:00Z"),
            ],
        )
    before = db_path.read_bytes()

    server = HTTPServer(("127.0.0.1", 0), HealthzHandler)
    server_url = f"http://127.0.0.1:{server.server_port}"
    server_thread = threading.Thread(target=server.serve_forever, daemon=True)
    server_thread.start()
    command = [
        sys.executable,
        str(ROOT / "scripts" / "p6_diagnostics.py"),
        "--db",
        str(db_path),
        "--server-url",
        server_url,
        "--json",
    ]
    try:
        result = subprocess.run(
            command,
            cwd=ROOT,
            check=True,
            capture_output=True,
            text=True,
        )
    finally:
        server.shutdown()
        server.server_close()
        server_thread.join(timeout=2)

    offline_result = subprocess.run(
        command,
        cwd=ROOT,
        check=True,
        capture_output=True,
        text=True,
    )

    assert db_path.read_bytes() == before
    payload = json.loads(result.stdout)
    offline_payload = json.loads(offline_result.stdout)
    assert payload["server_status"] == "ok"
    assert offline_payload["server_status"] == "offline"
    assert offline_payload["repository_status"] == "available"
    assert offline_payload["event_outbox_backlog"] == 1
    assert payload["repository_status"] == "available"
    assert payload["schema_version"] == "schema_contract_v2"
    assert payload["ios_last_sync_at"] == "2026-07-14T02:00:00Z"
    assert payload["ingest_persisted_success_count"] == 1
    assert payload["ingest_persisted_failure_count"] == 1
    assert payload["event_outbox_backlog"] == 1
    assert payload["last_summary_run_at"] == "2026-07-14T04:00:00Z"
    assert payload["openclaw_activity_status"] == "observed"
    assert payload["openclaw_last_activity_at"] == "2026-07-14T07:00:00Z"
    assert payload["last_insight_at"] == "2026-07-14T05:00:00Z"
    assert payload["recent_blocked_or_high_risk_audit_count"] == 1
    assert payload["last_blocked_or_high_risk_audit_at"] == "2026-07-14T07:00:00Z"
    serialized = (result.stdout + offline_result.stdout).lower()
    for forbidden in [
        "sensitive-health-payload",
        "secret-device",
        "external_uuid",
        "sample_value",
    ]:
        assert forbidden not in serialized


def test_p6_example_storage_paths_resolve_under_repository_root(monkeypatch):
    example = _load_example_environment()
    for key, value in example.items():
        if key.startswith("HEALTH_SERVER_"):
            monkeypatch.setenv(key, value)
    monkeypatch.chdir(ROOT)

    config = HealthServerConfig.from_env()

    assert (ROOT / config.db_path).resolve() == ROOT / "var/p6/health.db"
    assert (ROOT / config.inbox_dir).resolve() == ROOT / "var/p6/inbox"


def test_p6_local_launcher_pins_relative_paths_to_repository_root(tmp_path):
    env_file = tmp_path / "p6.env"
    env_file.write_text(
        "\n".join(
            [
                "HEALTH_SERVER_ENV=dev",
                "HEALTH_SERVER_ENCRYPTION_MODE=plaintext",
                "HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE=true",
                "HEALTH_SERVER_DB_PATH=./var/p6/health.db",
                "HEALTH_SERVER_INBOX_DIR=inbox",
                "HEALTH_SERVER_ALLOWED_DEVICES='{\"phone\":\"local-device-secret\"}'",
                "HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN=local-openclaw-secret",
                "HEALTH_SERVER_BASE_URL=http://127.0.0.1:8787",
            ]
        )
        + "\n",
        encoding="utf-8",
    )
    fake_bin = tmp_path / "bin"
    fake_bin.mkdir()
    observed_cwd = tmp_path / "observed-cwd"
    fake_python = fake_bin / "python3"
    fake_python.write_text(
        '#!/bin/sh\nprintf "%s" "$PWD" > "$P6_TEST_PWD_FILE"\nexit 1\n',
        encoding="utf-8",
    )
    fake_python.chmod(0o755)

    result = subprocess.run(
        ["sh", str(ROOT / "scripts/run_p6_local.sh")],
        cwd=tmp_path,
        env={
            **os.environ,
            "PATH": f"{fake_bin}:{os.environ['PATH']}",
            "P6_ENV_FILE": str(env_file),
            "P6_TEST_PWD_FILE": str(observed_cwd),
        },
        capture_output=True,
        text=True,
        timeout=5,
    )

    assert result.returncode != 0
    assert observed_cwd.read_text(encoding="utf-8") == str(ROOT)
