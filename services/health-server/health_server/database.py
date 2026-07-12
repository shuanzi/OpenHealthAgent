from __future__ import annotations

import re
import sqlite3
from datetime import datetime, timezone
from pathlib import Path
from typing import Iterable

from .config import ConfigError, HealthServerConfig


SCHEMA_VERSION = "schema_contract_v2"
ROOT = Path(__file__).resolve().parents[3]
SCHEMA_PATH = ROOT / "contracts" / "schema_contract_v1.sql"
MIGRATION_PATH = ROOT / "contracts" / "schema_contract_v2.sql"
_ADD_COLUMN_MIGRATION_PATTERN = re.compile(
    r"ALTER\s+TABLE\s+(?P<table>[A-Za-z_][A-Za-z0-9_]*)"
    r"\s+ADD\s+COLUMN\s+(?P<column>[A-Za-z_][A-Za-z0-9_]*)\s+.+",
    re.IGNORECASE | re.DOTALL,
)


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).isoformat()


def connect(db_path: Path) -> sqlite3.Connection:
    connection = sqlite3.connect(db_path)
    connection.execute("PRAGMA foreign_keys = ON")
    return connection


def initialize_database(config: HealthServerConfig) -> None:
    config.validate()
    if config.encryption_mode == "sqlcipher":
        raise ConfigError("encrypted storage is not available in P1; refusing plaintext SQLite")
    config.db_path.parent.mkdir(parents=True, exist_ok=True)
    schema_sql = SCHEMA_PATH.read_text(encoding="utf-8")
    with connect(config.db_path) as connection:
        connection.executescript(schema_sql)
        connection.execute("BEGIN IMMEDIATE")
        _ensure_schema_migrations(connection)
        connection.execute(
            """
            INSERT INTO schema_version(version, applied_at)
            VALUES (?, ?)
            ON CONFLICT(version) DO UPDATE SET applied_at = excluded.applied_at
            """,
            (SCHEMA_VERSION, utc_now_iso()),
        )
        _upsert_registered_devices(connection, config.allowed_devices.keys())


def _ensure_schema_migrations(connection: sqlite3.Connection) -> None:
    if not MIGRATION_PATH.is_file():
        raise ConfigError("schema_contract_v2 migration contract is missing")
    _add_column_if_missing(connection, "ingest_batches", "payload_hash", "TEXT")
    _apply_v2_migration_contract(connection, MIGRATION_PATH.read_text(encoding="utf-8"))


def _apply_v2_migration_contract(
    connection: sqlite3.Connection, migration_sql: str
) -> None:
    uncommented_sql = "\n".join(
        line.split("--", 1)[0] for line in migration_sql.splitlines()
    )
    statements = [
        statement.strip()
        for statement in uncommented_sql.split(";")
        if statement.strip()
    ]
    parsed_statements = []
    for statement in statements:
        match = _ADD_COLUMN_MIGRATION_PATTERN.fullmatch(statement)
        if match is None:
            raise ConfigError("unsupported schema_contract_v2 migration statement")
        parsed_statements.append((statement, match.group("table"), match.group("column")))

    for statement, table, column in parsed_statements:
        columns = {
            row[1]
            for row in connection.execute("PRAGMA table_info(%s)" % table).fetchall()
        }
        if column not in columns:
            connection.execute(statement)


def _add_column_if_missing(
    connection: sqlite3.Connection, table: str, column: str, definition: str
) -> None:
    columns = {
        row[1]
        for row in connection.execute("PRAGMA table_info(%s)" % table).fetchall()
    }
    if column not in columns:
        connection.execute("ALTER TABLE %s ADD COLUMN %s %s" % (table, column, definition))


def _upsert_registered_devices(connection: sqlite3.Connection, device_ids: Iterable[str]) -> None:
    for device_id in device_ids:
        connection.execute(
            """
            INSERT INTO registered_devices(device_id, display_name, secret_ref, status, created_at)
            VALUES (?, ?, ?, 'active', ?)
            ON CONFLICT(device_id) DO UPDATE SET
              secret_ref = excluded.secret_ref,
              status = 'active'
            """,
            (device_id, device_id, "env:%s" % device_id, utc_now_iso()),
        )


def get_schema_version(db_path: Path) -> str:
    with connect(db_path) as connection:
        row = connection.execute(
            "SELECT version FROM schema_version WHERE version = ?",
            (SCHEMA_VERSION,),
        ).fetchone()
    return row[0] if row else "unknown"
