import hashlib
import json
import secrets
import sqlite3
import time

import pytest
from fastapi.testclient import TestClient

from health_server.cloud_apps import RailwayApps
from health_server.config import ConfigError, HealthServerConfig
from health_server.database import ROOT, initialize_database
from health_server.ingest import IngestRepository
from health_server.integration_reader import FIELDS, SUMMARY_PATH


@pytest.fixture
def reader(tmp_path, monkeypatch):
    secret, legacy, device = (secrets.token_hex(32) for _ in range(3))
    config = HealthServerConfig(tmp_path / "health.db", "test", "plaintext", True,
                                {"rw3-test": device}, openclaw_context_token=legacy)
    initialize_database(config)
    monkeypatch.setenv("RW3_READER_SHA256", hashlib.sha256(secret.encode()).hexdigest())
    monkeypatch.setenv("RW3_READER_EXPIRES_AT", str(int(time.time()) + 120))
    return config, secret


def test_private_formats_match_openclaw_and_partial_data(reader):
    config, secret = reader
    apps = RailwayApps(config, lambda: True)
    private, public = TestClient(apps.private), TestClient(apps.public)
    headers = {"Authorization": "Bearer " + secret}
    assert public.get(SUMMARY_PATH, headers=headers).status_code == 404
    empty = private.get(SUMMARY_PATH, headers=headers).json()
    assert not empty["daily_metrics"] and empty["data_quality"]["missing_days"] == 7
    fixture = json.loads((ROOT / "fixtures/ingest_batch_sample.json").read_bytes())
    fixture["device_id"] = "rw3-test"
    IngestRepository(config.db_path).ingest_batch(fixture)
    old = private.get("/api/v1/openclaw/context", headers={"X-OpenClaw-Token": config.openclaw_context_token})
    assert old.status_code == 200
    view = private.get(SUMMARY_PATH, headers=headers)
    assert view.status_code == 200 and set(view.json()) == set(FIELDS)
    for field in set(FIELDS) - {"generated_at"}:
        assert view.json()[field] == old.json()[field]
    assert 0 < view.json()["data_quality"]["missing_days"] < 7
    doc = private.get(SUMMARY_PATH, headers={**headers, "Accept": "text/markdown"})
    assert doc.status_code == 200 and doc.headers["content-type"].startswith("text/markdown")
    assert doc.headers["cache-control"] == "no-store"
    for key in ("context_id", "summary_version"):
        assert view.json()[key] in doc.text
    for daily in view.json()["daily_metrics"]:
        assert daily["date"] in doc.text
        assert all(f"{key}: {value}" in doc.text for key, value in daily.items() if key != "date")
    assert "external_uuid" not in doc.text


def test_reader_scope_credentials_and_audit(reader, monkeypatch):
    config, secret = reader
    def client():
        return TestClient(RailwayApps(config, lambda: True).private)

    private = client()
    auth = {"Authorization": "Bearer " + secret}
    assert private.get(SUMMARY_PATH).status_code == 401
    assert private.get(SUMMARY_PATH, headers={"Authorization": "Bearer " + config.openclaw_context_token}).status_code == 401
    assert private.get(SUMMARY_PATH, headers=[*auth.items(), *auth.items()]).status_code == 401
    for suffix in ("?days=90", "?scope=raw", "?context_id=other"):
        assert private.get(SUMMARY_PATH + suffix, headers=auth).status_code == 403
    assert private.get(SUMMARY_PATH, headers={**auth, "Accept": "text/html"}).status_code == 406
    for path in ("/api/v1/openclaw/reports", "/api/v1/openclaw/events/x/ack"):
        assert private.post(path, headers={"X-OpenClaw-Token": secret}, json={}).status_code == 401
    monkeypatch.setenv("RW3_READER_EXPIRES_AT", "1")
    assert client().get(SUMMARY_PATH, headers=auth).status_code == 401
    monkeypatch.setenv("RW3_READER_EXPIRES_AT", str(int(time.time()) + 120))
    replacement = secrets.token_hex(32)
    monkeypatch.setenv("RW3_READER_SHA256", hashlib.sha256(replacement.encode()).hexdigest())
    rotated = client()
    assert rotated.get(SUMMARY_PATH, headers=auth).status_code == 401
    assert rotated.get(SUMMARY_PATH, headers={"Authorization": "Bearer " + replacement}).status_code == 200
    with sqlite3.connect(config.db_path) as db:
        rows = db.execute("SELECT actor,metadata_json FROM audit_log WHERE action='integration.summary.query'").fetchall()
    outcomes = [(actor, json.loads(meta)["outcome"]) for actor, meta in rows]
    assert outcomes.count(("unknown", "denied")) == 5
    assert outcomes.count(("rw3-private-reader", "out-of-scope")) == 3
    assert ("rw3-private-reader", "allowed") in outcomes and secret not in str(rows)
    monkeypatch.setenv("RW3_READER_SHA256", hashlib.sha256(config.openclaw_context_token.encode()).hexdigest())
    with pytest.raises(ConfigError):
        client()


def test_complete_week_markdown_quality(reader):
    from datetime import datetime, timedelta

    config, secret = reader
    for i in range(7):
        batch = json.loads((ROOT / "fixtures/ingest_batch_sample.json").read_bytes())
        batch.update(batch_id=f"rw3-day-{i}", device_id="rw3-test")
        batch["samples"].append({**batch["samples"][0], "external_uuid": "fixture-hrv",
                                 "metric_type": "hrv_ms", "value": 45, "unit": "ms",
                                 "original_type": "HKQuantityTypeIdentifierHeartRateVariabilitySDNN"})
        for key in ("samples", "workouts", "sleep_segments"):
            for row in batch[key]:
                row["external_uuid"] += f"-{i}"
                for field in ("start_time", "end_time"):
                    row[field] = (datetime.fromisoformat(row[field]) + timedelta(days=i)).isoformat()
        IngestRepository(config.db_path).ingest_batch(batch)
    private = TestClient(RailwayApps(config, lambda: True).private)
    response = private.get(SUMMARY_PATH, headers={"Authorization": "Bearer " + secret, "Accept": "text/markdown"})
    assert response.status_code == 200
    assert '- authorization_status: "complete"' in response.text
    assert "- observed_days: 7" in response.text and "- missing_days: 0" in response.text
