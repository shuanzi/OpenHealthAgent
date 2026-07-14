from __future__ import annotations

import json
import sqlite3
from pathlib import Path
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


def build_local_diagnostics(config: HealthServerConfig) -> Dict[str, Any]:
    """Build the richer, local-admin-only P6 diagnostic view."""
    try:
        with _connect_readonly(config.db_path) as connection:
            schema_version = _schema_version(connection)
            backlog = _event_outbox_backlog(connection)
            last_summary_run_at = _last_summary_run_at(connection)
            ios_last_sync_at = _ios_last_sync_at(connection)
            ingest_success_count, ingest_failure_count = _ingest_counts(connection)
            openclaw_last_activity_at = _openclaw_last_activity_at(connection)
            last_insight_at = _last_insight_at(connection)
            blocked_audit_count, last_blocked_audit_at = (
                _recent_blocked_or_high_risk_audit(connection)
            )
        db_status = "ok"
    except sqlite3.Error:
        schema_version = "unknown"
        backlog = 0
        last_summary_run_at = None
        ios_last_sync_at = None
        ingest_success_count = 0
        ingest_failure_count = 0
        openclaw_last_activity_at = None
        last_insight_at = None
        blocked_audit_count = 0
        last_blocked_audit_at = None
        db_status = "error"

    return {
        "server_status": "ok" if db_status == "ok" else "degraded",
        "schema_version": schema_version,
        "db_status": db_status,
        "repository_status": "available" if db_status == "ok" else "unavailable",
        "ios_last_sync_at": ios_last_sync_at,
        "ingest_persisted_success_count": ingest_success_count,
        "ingest_persisted_failure_count": ingest_failure_count,
        "ingest_count_semantics": "persisted_batches_only_not_all_rejected_http",
        "event_outbox_backlog": backlog,
        "last_summary_run_at": last_summary_run_at,
        "openclaw_activity_status": (
            "observed" if openclaw_last_activity_at else "not_observed"
        ),
        "openclaw_last_activity_at": openclaw_last_activity_at,
        "openclaw_connection_semantics": "activity_observation_not_live_connection",
        "last_insight_at": last_insight_at,
        "recent_blocked_or_high_risk_audit_count": blocked_audit_count,
        "last_blocked_or_high_risk_audit_at": last_blocked_audit_at,
    }


def _connect_readonly(db_path: Path):
    path = Path(db_path).resolve()
    return sqlite3.connect("%s?mode=ro" % path.as_uri(), uri=True)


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


def _ios_last_sync_at(connection: sqlite3.Connection):
    row = connection.execute(
        "SELECT MAX(received_at) FROM ingest_batches WHERE status = 'accepted'"
    ).fetchone()
    return row[0]


def _ingest_counts(connection: sqlite3.Connection):
    rows = connection.execute(
        """
        SELECT status, COUNT(*)
        FROM ingest_batches
        WHERE status IN ('accepted', 'failed')
        GROUP BY status
        """
    ).fetchall()
    counts = {status: int(count) for status, count in rows}
    return counts.get("accepted", 0), counts.get("failed", 0)


def _openclaw_last_activity_at(connection: sqlite3.Connection):
    row = connection.execute(
        """
        SELECT MAX(created_at)
        FROM audit_log
        WHERE actor IN ('openclaw', 'health-assistant')
        """
    ).fetchone()
    return row[0]


def _last_insight_at(connection: sqlite3.Connection):
    row = connection.execute(
        "SELECT MAX(created_at) FROM insights WHERE status = 'active'"
    ).fetchone()
    return row[0]


def _recent_blocked_or_high_risk_audit(connection: sqlite3.Connection):
    rows = connection.execute(
        """
        SELECT metadata_json, created_at
        FROM audit_log
        WHERE actor IN ('openclaw', 'health-assistant')
        ORDER BY created_at DESC
        LIMIT 100
        """
    ).fetchall()
    blocked_times = []
    for metadata_json, created_at in rows:
        try:
            metadata = json.loads(metadata_json)
        except (TypeError, json.JSONDecodeError):
            continue
        if metadata.get("status") == "blocked":
            blocked_times.append(created_at)
    return len(blocked_times), (max(blocked_times) if blocked_times else None)
