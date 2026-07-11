#!/usr/bin/env python3
"""P3 summary, context API, and file inbox acceptance checks."""

from __future__ import annotations

import json
import sqlite3
import sys
import tempfile
from pathlib import Path

from fastapi.testclient import TestClient


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "services" / "health-server"))

from health_server.app import create_app  # noqa: E402
from health_server.config import HealthServerConfig  # noqa: E402
from health_server.ingest import IngestRepository  # noqa: E402
from health_server.summary import SummaryRepository  # noqa: E402


DEVICE_ID = "iphone-15-pro-main"


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def fetch_one(db_path: Path, query: str, params=()):
    with sqlite3.connect(db_path) as connection:
        return connection.execute(query, params).fetchone()


def make_config(tmp_path: Path) -> HealthServerConfig:
    return HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices={DEVICE_ID: "device-secret"},
        openclaw_context_token="openclaw-token",
        inbox_dir=tmp_path / "inbox",
    )


def load_fixture():
    return json.loads((ROOT / "fixtures" / "ingest_batch_sample.json").read_text())


def test_p3_acceptance(tmp_path: Path) -> None:
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    IngestRepository(config.db_path).ingest_batch(load_fixture())
    repository = SummaryRepository(config.db_path, config.inbox_dir)

    daily = repository.rebuild_daily_summary(
        "2026-06-22", now="2026-06-23T00:00:00+00:00"
    )
    weekly = repository.rebuild_weekly_summary(
        "2026-W26", now="2026-06-23T00:00:00+00:00"
    )
    baseline = repository.rebuild_baseline(
        "steps",
        "2026-06-22",
        "2026-06-22",
        now="2026-06-23T00:00:00+00:00",
    )
    response = client.get(
        "/api/v1/openclaw/context?days=7",
        headers={"X-OpenClaw-Token": "openclaw-token"},
    )
    require(response.status_code == 200, "context API must return 200")
    context = response.json()

    require(daily["summary"]["metrics"]["steps"] == 1234.0, "daily steps mismatch")
    require(
        weekly["summary"]["totals"]["steps"] == 1234.0,
        "weekly steps total mismatch",
    )
    require(baseline["baseline"]["mean"] == 1234.0, "baseline mean mismatch")
    require(context["allowed_scope"] == "summary", "context scope mismatch")
    require(context["period"]["days"] == 7, "context period days mismatch")
    require(context["daily_metrics"][0]["sleep_duration_h"] == 7.17, "sleep summary")
    require(context["data_quality"]["observed_days"] == 1, "observed day count")
    require(context["data_quality"]["missing_days"] == 6, "missing day count")
    require(context["insights"] == [], "P3 must not implement OpenClaw insights")

    serialized = json.dumps(context, sort_keys=True).lower()
    for forbidden in ["external_uuid", "sample_steps_001", "sleep_001", "raw_sample_dump"]:
        require(forbidden not in serialized, "context leaked %s" % forbidden)

    audit_count = fetch_one(
        config.db_path,
        "SELECT COUNT(*) FROM audit_log WHERE actor = 'openclaw' AND action = 'context.query'",
    )[0]
    require(audit_count == 1, "context query must be audited once")

    for relative_path in [
        "latest-health-context.json",
        "daily/2026-06-22.md",
        "weekly/2026-W26.md",
    ]:
        path = config.inbox_dir / relative_path
        require(path.is_file(), "missing inbox file: %s" % relative_path)
        text = path.read_text(encoding="utf-8")
        require("external_uuid" not in text, "%s leaked external_uuid" % relative_path)
        require("sample_steps_001" not in text, "%s leaked raw sample id" % relative_path)


def main() -> None:
    with tempfile.TemporaryDirectory() as temp_dir:
        test_p3_acceptance(Path(temp_dir))
    print("P3 acceptance passed")


if __name__ == "__main__":
    main()
