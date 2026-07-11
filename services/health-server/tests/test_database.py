from __future__ import annotations

import sqlite3

import pytest

from health_server import database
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
    assert get_schema_version(config.db_path) == "schema_contract_v2"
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


def test_database_initialization_migrates_p4_insight_traceability_columns(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "legacy.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
    )
    with sqlite3.connect(config.db_path) as connection:
        connection.execute(
            """
            CREATE TABLE insights (
              id TEXT PRIMARY KEY,
              insight_type TEXT NOT NULL,
              title TEXT NOT NULL,
              observation TEXT NOT NULL,
              evidence_json TEXT NOT NULL,
              explanation TEXT NOT NULL,
              suggestion TEXT NOT NULL,
              confidence TEXT NOT NULL,
              data_range_json TEXT NOT NULL,
              source_context_hash TEXT,
              status TEXT NOT NULL DEFAULT 'active',
              created_by TEXT NOT NULL DEFAULT 'openclaw',
              created_at TEXT NOT NULL
            )
            """
        )

    initialize_database(config)

    with sqlite3.connect(config.db_path) as connection:
        columns = {
            row[1] for row in connection.execute("PRAGMA table_info(insights)").fetchall()
        }
    assert {
        "model_profile",
        "query_scope_json",
        "used_summary_version",
        "data_quality_json",
    } <= columns


def test_database_initialization_executes_v2_migration_contract(tmp_path, monkeypatch):
    migration_path = tmp_path / "schema_contract_v2.sql"
    migration_path.write_text(
        "ALTER TABLE insights ADD COLUMN migration_probe TEXT;\n",
        encoding="utf-8",
    )
    monkeypatch.setattr(database, "MIGRATION_PATH", migration_path)
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
    )

    initialize_database(config)

    with sqlite3.connect(config.db_path) as connection:
        columns = {
            row[1] for row in connection.execute("PRAGMA table_info(insights)").fetchall()
        }
    assert "migration_probe" in columns


def test_database_initialization_rejects_unsupported_v2_migration_statement(
    tmp_path, monkeypatch
):
    migration_path = tmp_path / "schema_contract_v2.sql"
    migration_path.write_text(
        "CREATE TABLE unsupported_migration (id TEXT);\n",
        encoding="utf-8",
    )
    monkeypatch.setattr(database, "MIGRATION_PATH", migration_path)
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
    )

    with pytest.raises(
        ConfigError, match="unsupported schema_contract_v2 migration statement"
    ):
        initialize_database(config)


def test_database_initialization_rolls_back_v2_migrations_on_execution_failure(
    tmp_path, monkeypatch
):
    migration_path = tmp_path / "schema_contract_v2.sql"
    migration_path.write_text(
        """
        ALTER TABLE insights ADD COLUMN migration_probe TEXT;
        ALTER TABLE missing_table ADD COLUMN impossible TEXT;
        """,
        encoding="utf-8",
    )
    monkeypatch.setattr(database, "MIGRATION_PATH", migration_path)
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
    )

    with pytest.raises(sqlite3.OperationalError, match="no such table"):
        initialize_database(config)

    with sqlite3.connect(config.db_path) as connection:
        columns = {
            row[1] for row in connection.execute("PRAGMA table_info(insights)").fetchall()
        }
        version_row = connection.execute(
            "SELECT version FROM schema_version WHERE version = ?",
            (database.SCHEMA_VERSION,),
        ).fetchone()
    assert version_row is None
    assert "migration_probe" not in columns
