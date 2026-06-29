from __future__ import annotations

import sqlite3

import pytest

from health_server.config import ConfigError, HealthServerConfig
from health_server.database import get_schema_version, initialize_database


def test_database_initialization_is_idempotent_and_registers_device_metadata(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices={"iphone-1": "device-secret"},
    )

    initialize_database(config)
    initialize_database(config)

    with sqlite3.connect(config.db_path) as connection:
        tables = {
            row[0]
            for row in connection.execute(
                "SELECT name FROM sqlite_master WHERE type = 'table'"
            ).fetchall()
        }
        device_row = connection.execute(
            "SELECT device_id, secret_ref, status FROM registered_devices WHERE device_id = ?",
            ("iphone-1",),
        ).fetchone()

    assert {"schema_version", "registered_devices", "event_outbox", "audit_log"} <= tables
    assert get_schema_version(config.db_path) == "schema_contract_v1"
    assert device_row == ("iphone-1", "env:iphone-1", "active")


def test_sqlcipher_mode_fails_closed_without_encrypted_store(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "prod.db",
        environment="prod",
        encryption_mode="sqlcipher",
        allow_plaintext_storage=False,
    )

    with pytest.raises(ConfigError, match="encrypted storage"):
        initialize_database(config)

    assert not config.db_path.exists()
