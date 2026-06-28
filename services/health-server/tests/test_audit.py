from __future__ import annotations

import json
import sqlite3

from health_server.audit import AuditRepository
from health_server.config import HealthServerConfig
from health_server.database import initialize_database


def test_audit_repository_writes_sanitized_metadata(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
    )
    initialize_database(config)
    repository = AuditRepository(config.db_path)

    entry_id = repository.write(
        actor="openclaw",
        action="tool_call",
        resource_type="context",
        resource_id="ctx-1",
        scope={"days": 7},
        metadata={
            "request_id": "req-1",
            "samples": [{"external_uuid": "raw-sample-uuid", "value": 72}],
            "authorization": "Bearer secret-token",
        },
    )

    with sqlite3.connect(config.db_path) as connection:
        row = connection.execute(
            "SELECT id, actor, action, resource_type, scope_json, metadata_json FROM audit_log"
        ).fetchone()

    assert row[:4] == (entry_id, "openclaw", "tool_call", "context")
    assert json.loads(row[4]) == {"days": 7}
    metadata_text = row[5]
    assert "req-1" in metadata_text
    assert "raw-sample-uuid" not in metadata_text
    assert "secret-token" not in metadata_text
    assert json.loads(metadata_text)["samples"] == "[REDACTED]"


def test_audit_repository_redacts_scope_payload(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
    )
    initialize_database(config)
    repository = AuditRepository(config.db_path)

    entry_id = repository.write(
        actor="system",
        action="diagnostics",
        resource_type="health-server",
        scope={"samples": [{"external_uuid": "raw-sample-uuid"}], "days": 7},
    )

    with sqlite3.connect(config.db_path) as connection:
        row = connection.execute(
            "SELECT scope_json FROM audit_log WHERE id = ?", (entry_id,)
        ).fetchone()

    scope_text = row[0]
    assert "raw-sample-uuid" not in scope_text
    assert json.loads(scope_text) == {"days": 7, "samples": "[REDACTED]"}
