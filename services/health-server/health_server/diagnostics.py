from __future__ import annotations

import sqlite3
from typing import Any, Dict

from .config import HealthServerConfig
from .database import SCHEMA_VERSION, connect


def build_diagnostics(config: HealthServerConfig) -> Dict[str, Any]:
    try:
        with connect(config.db_path) as connection:
            schema_version = _schema_version(connection)
            backlog = _event_outbox_backlog(connection)
            last_summary_run_at = _last_summary_run_at(connection)
        db_status = "ok"
    except sqlite3.Error:
        schema_version = "unknown"
        backlog = 0
        last_summary_run_at = None
        db_status = "error"

    return {
        "server_status": "ok" if db_status == "ok" else "degraded",
        "schema_version": schema_version,
        "db_status": db_status,
        "event_outbox_backlog": backlog,
        "last_summary_run_at": last_summary_run_at,
        "openclaw_status": "configured" if config.openclaw_webhook_url else "disabled",
    }


def _schema_version(connection: sqlite3.Connection) -> str:
    row = connection.execute(
        "SELECT version FROM schema_version WHERE version = ?",
        (SCHEMA_VERSION,),
    ).fetchone()
    return row[0] if row else "unknown"


def _event_outbox_backlog(connection: sqlite3.Connection) -> int:
    row = connection.execute(
        "SELECT COUNT(*) FROM event_outbox WHERE status = 'pending'"
    ).fetchone()
    return int(row[0])


def _last_summary_run_at(connection: sqlite3.Connection):
    row = connection.execute("SELECT MAX(generated_at) FROM health_daily_summary").fetchone()
    return row[0]
