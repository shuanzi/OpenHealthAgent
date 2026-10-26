#!/usr/bin/env python3
"""P2 ingest API and event_outbox acceptance checks."""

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
from health_server.security import sign_request  # noqa: E402


DEVICE_ID = "iphone-15-pro-main"
DEVICE_SECRET = "device-secret"
INGEST_TARGET = "/api/v1/mobile/ingest-batch"
SYNC_TARGET = "/api/v1/mobile/sync-status?device_id=%s" % DEVICE_ID
NOW = 1_700_000_000


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def encode_payload(payload):
    return json.dumps(payload, separators=(",", ":"), sort_keys=True).encode()


def signed_headers(
    method: str,
    target: str,
    body: bytes,
    timestamp: int = NOW,
    device_id=DEVICE_ID,
):
    return {
        "Content-Type": "application/json",
        "X-Device-Id": device_id,
        "X-Timestamp": str(timestamp),
        "X-Signature": sign_request(DEVICE_SECRET, method, target, timestamp, body),
    }


def post_ingest(client: TestClient, payload, timestamp: int = NOW):
    body = encode_payload(payload)
    return client.post(
        INGEST_TARGET,
        content=body,
        headers=signed_headers("POST", INGEST_TARGET, body, timestamp),
    )


def fetch_one(db_path: Path, query: str, params=()):
    with sqlite3.connect(db_path) as connection:
        return connection.execute(query, params).fetchone()


def fetch_all(db_path: Path, query: str, params=()):
    with sqlite3.connect(db_path) as connection:
        return connection.execute(query, params).fetchall()


def test_fixture_replay_and_outbox(tmp_path: Path) -> HealthServerConfig:
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices={DEVICE_ID: DEVICE_SECRET},
        hmac_window_seconds=999_999_999,
    )
    client = TestClient(create_app(config))
    payload = json.loads((ROOT / "fixtures" / "ingest_batch_sample.json").read_text())

    first = post_ingest(client, payload)
    second = post_ingest(client, payload, timestamp=NOW + 1)
    conflicting_payload = json.loads(json.dumps(payload))
    conflicting_payload["samples"][0]["external_uuid"] = "sample_conflict"
    conflict = post_ingest(client, conflicting_payload, timestamp=NOW + 2)
    require(first.status_code == 202, "fixture ingest must return 202")
    require(second.status_code == 202, "fixture replay must return 202")
    require(conflict.status_code == 409, "conflicting batch replay must return 409")
    require("sample_conflict" not in conflict.text, "conflict response leaked payload")
    require(first.json()["affected_dates"] == ["2026-06-21", "2026-06-22"], "affected dates")
    require(fetch_one(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == (1,), "batch not idempotent")
    require(fetch_one(config.db_path, "SELECT COUNT(*) FROM health_samples") == (2,), "sample count")
    require(fetch_one(config.db_path, "SELECT COUNT(*) FROM health_workouts") == (1,), "workout count")
    require(
        fetch_one(config.db_path, "SELECT COUNT(*) FROM health_sleep_segments") == (1,),
        "sleep segment count",
    )
    outbox_rows = fetch_all(
        config.db_path,
        "SELECT event_type, payload_json, status, attempts, next_retry_at FROM event_outbox",
    )
    require(
        {row[0] for row in outbox_rows} == {"health.raw.ingested", "health.daily.updated"},
        "missing outbox event type",
    )
    for _, payload_json, status, attempts, next_retry_at in outbox_rows:
        serialized = payload_json.lower()
        require(status == "pending", "outbox status must be pending")
        require(attempts == 0, "outbox attempts must start at zero")
        require(next_retry_at is not None, "outbox retry timestamp missing")
        require("external_uuid" not in serialized, "outbox leaked raw uuid field")
        require("sample_steps_001" not in serialized, "outbox leaked raw sample id")

    sync_headers = signed_headers("GET", SYNC_TARGET, b"", timestamp=NOW + 3)
    sync_response = client.get(SYNC_TARGET, headers=sync_headers)
    require(sync_response.status_code == 200, "sync-status must return 200")
    require(sync_response.json()["pending_outbox_count"] == 2, "sync-status backlog mismatch")
    return config


def test_tombstone(tmp_path: Path) -> None:
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices={DEVICE_ID: DEVICE_SECRET},
        hmac_window_seconds=999_999_999,
    )
    client = TestClient(create_app(config))
    sample = {
        "device_id": DEVICE_ID,
        "batch_id": "batch-p2-upsert",
        "sent_at": "2026-06-22T08:10:00+08:00",
        "source": "healthkit",
        "samples": [
            {
                "external_uuid": "sample-p2-tombstone",
                "metric_type": "steps",
                "original_type": "HKQuantityTypeIdentifierStepCount",
                "operation": "upsert",
                "value": 100,
                "unit": "count",
                "start_time": "2026-06-22T07:00:00+08:00",
                "end_time": "2026-06-22T08:00:00+08:00",
                "source_name": "Apple Watch",
                "source_device": "Apple Watch",
            }
        ],
    }
    tombstone = dict(sample, batch_id="batch-p2-delete")
    tombstone["samples"] = [dict(sample["samples"][0], operation="delete", value=None)]

    require(post_ingest(client, sample, timestamp=NOW).status_code == 202, "upsert failed")
    require(post_ingest(client, tombstone, timestamp=NOW + 1).status_code == 202, "delete failed")
    row = fetch_one(
        config.db_path,
        "SELECT COUNT(*), operation, is_deleted FROM health_samples",
    )
    require(row == (1, "delete", 1), "delete must create a tombstone without physical deletion")


def test_security_errors_do_not_echo_payload(tmp_path: Path) -> None:
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices={DEVICE_ID: DEVICE_SECRET},
        hmac_window_seconds=999_999_999,
    )
    client = TestClient(create_app(config))
    payload = json.loads((ROOT / "fixtures" / "ingest_batch_sample.json").read_text())
    body = encode_payload(payload)
    headers = signed_headers("POST", INGEST_TARGET, body, timestamp=NOW)
    headers["X-Signature"] = "bad"

    response = client.post(INGEST_TARGET, content=body, headers=headers)
    require(response.status_code == 401, "bad HMAC must be rejected")
    require("sample_steps_001" not in response.text, "error response leaked payload")


def main() -> None:
    with tempfile.TemporaryDirectory() as temp_dir:
        tmp_path = Path(temp_dir)
        test_fixture_replay_and_outbox(tmp_path / "fixture")
        test_tombstone(tmp_path / "tombstone")
        test_security_errors_do_not_echo_payload(tmp_path / "security")
    print("P2 acceptance passed")


if __name__ == "__main__":
    main()
