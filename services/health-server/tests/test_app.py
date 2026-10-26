from __future__ import annotations

import json

from fastapi import FastAPI
from fastapi.testclient import TestClient

from health_server.app import app, create_app
from health_server.config import HealthServerConfig


def test_module_exports_asgi_app():
    assert isinstance(app, FastAPI)


def test_module_asgi_app_starts_with_explicit_test_config(tmp_path, monkeypatch):
    monkeypatch.setenv("HEALTH_SERVER_ENV", "test")
    monkeypatch.setenv("HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE", "true")
    monkeypatch.setenv("HEALTH_SERVER_DB_PATH", str(tmp_path / "health.db"))

    with TestClient(app) as client:
        response = client.get("/healthz")

    assert response.status_code == 200
    assert response.json()["environment"] == "test"


def test_healthz_returns_local_service_status(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
    )
    client = TestClient(create_app(config))

    response = client.get("/healthz")

    assert response.status_code == 200
    assert response.json() == {
        "status": "ok",
        "service": "health-server",
        "environment": "test",
    }


def test_diagnostics_matches_contract_without_raw_payload_fields(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        openclaw_webhook_url="http://127.0.0.1:8788/webhook",
    )
    client = TestClient(create_app(config))

    response = client.get("/api/v1/admin/diagnostics")

    assert response.status_code == 200
    payload = response.json()
    assert payload == {
        "server_status": "ok",
        "schema_version": "schema_contract_v2",
        "db_status": "ok",
        "event_outbox_backlog": 0,
        "last_summary_run_at": None,
        "openclaw_status": "configured",
    }
    serialized = json.dumps(payload, sort_keys=True).lower()
    for forbidden in ["samples", "workouts", "sleep_segments", "external_uuid"]:
        assert forbidden not in serialized
