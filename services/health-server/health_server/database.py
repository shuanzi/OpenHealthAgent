from __future__ import annotations

import re
import sqlite3
from datetime import datetime, timezone
from pathlib import Path
from typing import Iterable

from .config import ConfigError, HealthServerConfig
from .family_schema import SCHEMA_V3, has_table, migrate_v3, primary_member


try:
    from sqlcipher3 import dbapi2 as cipher
    DATABASE_ERRORS = (sqlite3.Error, cipher.Error, ConfigError)
    INTEGRITY_ERRORS = (sqlite3.IntegrityError, cipher.IntegrityError)
except ImportError:
    DATABASE_ERRORS = (sqlite3.Error, ConfigError)
    INTEGRITY_ERRORS = (sqlite3.IntegrityError,)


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


def connect(source, *, readonly=False, timeout=5):
    if isinstance(source, HealthServerConfig) and source.secure_storage:
        from .secure_storage import open_connection
        return open_connection(source, readonly=readonly, timeout=timeout)
    path = source.db_path if isinstance(source, HealthServerConfig) else Path(source)
    class Connection(sqlite3.Connection):
        def __exit__(self, *args):
            try:
                return super().__exit__(*args)
            finally:
                self.close()
    target = path.resolve().as_uri() + "?mode=ro" if readonly else path
    connection = sqlite3.connect(target, uri=readonly, timeout=timeout, factory=Connection)
    connection.execute("PRAGMA foreign_keys = ON")
    return connection


def initialize_database(config: HealthServerConfig) -> None:
    config.validate()
    if not config.secure_storage:
        config.db_path.parent.mkdir(parents=True, exist_ok=True)
    schema_sql = SCHEMA_PATH.read_text(encoding="utf-8")
    with connect(config) as connection:
        if not has_table(connection,"schema_version"):
            connection.executescript(schema_sql)
        connection.execute("PRAGMA foreign_keys = OFF")
        connection.execute("BEGIN EXCLUSIVE")
        _ensure_schema_migrations(connection)
        migrate_v3(connection)
        # The mobile endpoint commits facts before it attempts the rebuild.
        # Keep only dates and a per-member publication sequence across retries.
        connection.execute(
            """CREATE TABLE IF NOT EXISTS summary_refresh (
                member_id TEXT PRIMARY KEY REFERENCES family_members(member_id),
                generation INTEGER NOT NULL,
                pending_dates_json TEXT NOT NULL
            )"""
        )
        connection.execute(
            """
            INSERT INTO schema_version(version, applied_at)
            VALUES (?, ?)
            ON CONFLICT(version) DO UPDATE SET applied_at = excluded.applied_at
            """,
            (SCHEMA_VERSION, utc_now_iso()),
        )
        if not config.secure_storage:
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
            INSERT INTO registered_devices(member_id, device_id, display_name, secret_ref, status, created_at)
            VALUES (?, ?, ?, ?, 'active', ?)
            ON CONFLICT(member_id,device_id) DO UPDATE SET
              secret_ref = excluded.secret_ref,
              status = 'active'
            """,
            (primary_member(connection), device_id, device_id, "env:%s" % device_id, utc_now_iso()),
        )


def get_schema_version(db_path: Path, *, physical=False) -> str:
    with connect(db_path) as connection:
        row = connection.execute(
            "SELECT version FROM schema_version WHERE version = ?",
            (SCHEMA_V3 if physical else SCHEMA_VERSION,),
        ).fetchone()
    return row[0] if row else "unknown"
