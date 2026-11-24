from __future__ import annotations

import json
from itertools import permutations
import sqlite3
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

import health_server.app as app_module
from health_server.app import create_app
from health_server.config import HealthServerConfig
from health_server.diagnostics import build_diagnostics
from health_server.ingest import IngestRepository, _payload_hash
from health_server.openclaw import LOCAL_MODEL_PROFILE, build_controlled_today_brief
from health_server.security import sign_request
from health_server.summary import SummaryRepository


NOW = 1_700_000_000
DEVICE_ID = "iphone-15-pro-main"
DEVICE_SECRET = "device-secret"
INGEST_TARGET = "/api/v1/mobile/ingest-batch"
SYNC_TARGET = "/api/v1/mobile/sync-status?device_id=%s" % DEVICE_ID
ROOT = Path(__file__).resolve().parents[3]


def make_config(tmp_path):
    return HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices={DEVICE_ID: DEVICE_SECRET},
        hmac_window_seconds=999_999_999,
    )


def make_config_for_devices(tmp_path, allowed_devices):
    return HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices=allowed_devices,
        hmac_window_seconds=999_999_999,
    )


def load_fixture():
    return json.loads((ROOT / "fixtures" / "ingest_batch_sample.json").read_text())


def encode_payload(payload):
    return json.dumps(payload, separators=(",", ":"), sort_keys=True).encode()


def signed_headers(method, target, body, timestamp=NOW, device_id=DEVICE_ID):
    return {
        "Content-Type": "application/json",
        "X-Device-Id": device_id,
        "X-Timestamp": str(timestamp),
        "X-Signature": sign_request(DEVICE_SECRET, method, target, timestamp, body),
    }


def post_ingest(client, payload, timestamp=NOW):
    body = encode_payload(payload)
    return client.post(
        INGEST_TARGET,
        content=body,
        headers=signed_headers("POST", INGEST_TARGET, body, timestamp),
    )


def fetch_all(db_path, query, params=()):
    with sqlite3.connect(db_path) as connection:
        return connection.execute(query, params).fetchall()


@pytest.mark.parametrize("collection,table", [
    ("samples", "health_samples"), ("workouts", "health_workouts"),
    ("sleep_segments", "health_sleep_segments"),
])
@pytest.mark.parametrize("upsert_first", [False, True])
def test_deleted_healthkit_uuid_never_revives_on_late_upsert(tmp_path, collection, table, upsert_first):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    original = load_fixture()
    batch = {**original, "samples": [], "workouts": [], "sleep_segments": []}
    batch[collection] = [original[collection][0]]
    if upsert_first:
        assert post_ingest(client, batch).status_code == 202
    deleted = {**batch, "batch_id": "monotone-delete", collection: [dict(batch[collection][0], operation="delete")]}
    response = post_ingest(client, deleted)
    assert response.status_code == 202
    dates = response.json()["affected_dates"]
    before = fetch_all(config.db_path, "SELECT * FROM " + table)
    late = {**batch, "batch_id": "late-original-upsert"}
    for index, incoming in enumerate((late, late, {**late, "batch_id": "retry-original-upsert"})):
        response = post_ingest(client, incoming, timestamp=NOW + 2 + index)
        assert response.status_code == 202 and response.json()["affected_dates"] == dates
        assert fetch_all(config.db_path, "SELECT external_uuid,operation,is_deleted FROM " + table) == [
            (batch[collection][0]["external_uuid"], "delete", 1)
        ]
        assert fetch_all(config.db_path, "SELECT * FROM " + table) == before


@pytest.mark.parametrize("collection,table", [
    ("samples", "health_samples"), ("workouts", "health_workouts"),
    ("sleep_segments", "health_sleep_segments"),
])
def test_new_healthkit_uuid_at_deleted_time_remains_a_new_active_object(tmp_path, collection, table):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    original = load_fixture()
    item = original[collection][0]
    deleted = {**original, "batch_id": "deleted-old-uuid", "samples": [], "workouts": [], "sleep_segments": []}
    deleted[collection] = [dict(item, operation="delete")]
    assert post_ingest(client, deleted).status_code == 202
    new = {**deleted, "batch_id": "new-uuid-same-time", collection: [dict(item, external_uuid="new-healthkit-object")]}
    assert post_ingest(client, new).status_code == 202
    assert sorted(fetch_all(config.db_path, "SELECT external_uuid,operation,is_deleted FROM " + table)) == sorted([
        (item["external_uuid"], "delete", 1), ("new-healthkit-object", "upsert", 0)
    ])


@pytest.mark.parametrize("collection,table", [
    ("samples", "health_samples"), ("workouts", "health_workouts"),
    ("sleep_segments", "health_sleep_segments"),
])
@pytest.mark.parametrize("same_page", [True, False])
@pytest.mark.parametrize("delete_first", [True, False])
def test_replacement_and_old_uuid_delete_converge_without_deleting_new_uuid(
    tmp_path, collection, table, same_page, delete_first
):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    original = load_fixture()
    old = original[collection][0]
    replacement = dict(old, external_uuid="replacement-object")
    if collection == "samples":replacement["value"] = 123
    if collection == "workouts":replacement["distance_m"] = 4000
    deleted = dict(old, operation="delete")
    base = {**original, "samples": [], "workouts": [], "sleep_segments": []}
    counter = 0

    def submit(items):
        nonlocal counter
        counter += 1
        page = {**base, "batch_id": "replacement-page-%d" % counter, collection: items}
        assert post_ingest(client, page, timestamp=NOW + counter).status_code == 202

    def assert_state():
        assert fetch_all(config.db_path, "SELECT external_uuid FROM " + table + " WHERE is_deleted=0") == [("replacement-object",)]
        assert fetch_all(config.db_path, "SELECT external_uuid,operation FROM " + table + " WHERE is_deleted=1") == [(old["external_uuid"], "delete")]
        if collection == "samples":
            assert fetch_all(config.db_path, "SELECT value FROM " + table + " WHERE is_deleted=0") == [(123,)]
        if collection == "workouts":
            assert fetch_all(config.db_path, "SELECT distance_m FROM " + table + " WHERE is_deleted=0") == [(4000,)]

    submit([old])
    ordered = [deleted, replacement] if delete_first else [replacement, deleted]
    if same_page:submit(ordered)
    else:
        for item in ordered:submit([item])
    assert_state()
    for item in (old, deleted, deleted, replacement, replacement):
        submit([item])
        assert_state()
    submit([dict(replacement, operation="delete")])
    submit([replacement])
    assert fetch_all(config.db_path, "SELECT external_uuid FROM " + table + " WHERE is_deleted=0") == []
    assert sorted(fetch_all(config.db_path, "SELECT external_uuid,operation,is_deleted FROM " + table)) == sorted([
        (old["external_uuid"], "delete", 1), ("replacement-object", "delete", 1)
    ])


@pytest.mark.parametrize("collection,table", [
    ("samples", "health_samples"), ("workouts", "health_workouts"),
    ("sleep_segments", "health_sleep_segments"),
])
@pytest.mark.parametrize("old_sent_at,new_sent_at", [
    ("2026-11-10T09:00:00+08:00", "2026-11-10T01:00:10Z"),
    ("2026-11-10T01:00:10.100+00:00", "2026-11-10T09:00:10.101+08:00"),
])
def test_late_cross_uuid_batch_preserves_newer_replacement(
    tmp_path, collection, table, old_sent_at, new_sent_at
):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    original = load_fixture()
    old = original[collection][0]
    replacement = dict(old, external_uuid="newer-replacement")
    if collection == "samples":
        replacement["value"] = 123
    if collection == "workouts":
        replacement["distance_m"] = 4000
    base = {**original, "samples": [], "workouts": [], "sleep_segments": []}
    counter = 0

    def submit(item, sent_at):
        nonlocal counter
        counter += 1
        page = {**base, "batch_id": "ordered-page-%d" % counter,
                "sent_at": sent_at, collection: [item]}
        response = post_ingest(client, page, timestamp=NOW + counter)
        assert response.status_code == 202
        assert fetch_all(config.db_path, "SELECT status FROM ingest_batches WHERE id=?",
                         (page["batch_id"],)) == [("accepted",)]
        return response.json()["affected_dates"]

    def assert_replacement():
        assert fetch_all(config.db_path, "SELECT external_uuid FROM " + table + " WHERE is_deleted=0") == [
            (replacement["external_uuid"],)
        ]
        if collection == "samples":
            assert fetch_all(config.db_path, "SELECT value FROM " + table + " WHERE is_deleted=0") == [(123,)]
        if collection == "workouts":
            assert fetch_all(config.db_path, "SELECT distance_m FROM " + table + " WHERE is_deleted=0") == [(4000,)]

    dates = submit(replacement, new_sent_at)
    before = fetch_all(config.db_path, "SELECT * FROM " + table)
    assert submit(old, old_sent_at) == dates
    assert fetch_all(config.db_path, "SELECT * FROM " + table) == before
    assert_replacement()
    for item, sent_at in (
        (dict(old, operation="delete"), "2026-11-10T09:00:20+08:00"),
        (old, old_sent_at),
        (dict(old, operation="delete"), "2026-11-10T09:00:20+08:00"),
    ):
        assert submit(item, sent_at) == dates
        assert_replacement()
        assert fetch_all(config.db_path, "SELECT external_uuid,operation FROM " + table + " WHERE is_deleted=1") == [
            (old["external_uuid"], "delete")
        ]
    submit(dict(replacement, operation="delete"), "2026-11-10T09:00:30+08:00")
    assert fetch_all(config.db_path, "SELECT external_uuid FROM " + table + " WHERE is_deleted=0") == []
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM " + table + " WHERE is_deleted=1") == [(2,)]


@pytest.mark.parametrize("collection,table", [
    ("samples", "health_samples"), ("workouts", "health_workouts"),
    ("sleep_segments", "health_sleep_segments"),
])
def test_upsert_batch_freshness_is_monotonic_and_equal_or_newer_batches_still_deduplicate(tmp_path, collection, table):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    original = load_fixture()
    old = original[collection][0]
    replacement = dict(old, external_uuid="newer-replacement")
    if collection == "samples":
        replacement["value"] = 123
    if collection == "workouts":
        replacement["distance_m"] = 4000
    base = {**original, "samples": [], "workouts": [], "sleep_segments": []}
    counter = 0

    def submit(item, sent_at):
        nonlocal counter
        counter += 1
        batch_id = "freshness-page-%d" % counter
        page = {**base, "batch_id": batch_id, "sent_at": sent_at, collection: [item]}
        assert post_ingest(client, page, timestamp=NOW + counter).status_code == 202
        return batch_id

    submit(old, "2026-11-10T08:59:40+08:00")
    latest_batch_id = submit(replacement, "2026-11-10T01:00:10Z")
    before = fetch_all(config.db_path, "SELECT * FROM " + table + " WHERE is_deleted=0")
    stale_same_uuid = dict(replacement, metadata={"stale_same_uuid": True})
    if collection == "samples":
        stale_same_uuid["value"] = 1
    if collection == "workouts":
        stale_same_uuid["distance_m"] = 100
    for item, sent_at in (
        (stale_same_uuid, "2026-11-10T08:59:50+08:00"),
        (old, "2026-11-10T09:00:00+08:00"),
        (dict(old, operation="delete"), "2026-11-10T09:00:20+08:00"),
    ):
        submit(item, sent_at)
        assert fetch_all(config.db_path, "SELECT * FROM " + table + " WHERE is_deleted=0") == before
        assert fetch_all(config.db_path, "SELECT last_seen_batch_id FROM " + table + " WHERE is_deleted=0") == [
            (latest_batch_id,)
        ]
    assert fetch_all(config.db_path, "SELECT external_uuid FROM " + table + " WHERE is_deleted=1") == [
        (old["external_uuid"],)
    ]

    # Equal/newer batches still update the same UUID and time-range replacements.
    for index, (external_uuid, sent_at) in enumerate((
        (replacement["external_uuid"], "2026-11-10T09:00:10+08:00"),
        (replacement["external_uuid"], "2026-11-10T09:00:30+08:00"),
        ("equal-time-replacement", "2026-11-10T01:00:30Z"),
        ("newer-time-replacement", "2026-11-10T09:00:40+08:00"),
    )):
        item = dict(replacement, external_uuid=external_uuid, metadata={"allowed_update": index})
        batch_id = submit(item, sent_at)
        assert fetch_all(config.db_path, "SELECT external_uuid,last_seen_batch_id,is_deleted FROM " + table + " WHERE is_deleted=0") == [
            (external_uuid, batch_id, 0)
        ]
        metadata = fetch_all(config.db_path, "SELECT metadata_json FROM " + table + " WHERE is_deleted=0")[0][0]
        assert json.loads(metadata)["allowed_update"] == index

    # Deletes must remain effective even when their sent_at predates an upsert.
    submit(dict(item, operation="delete"), "2026-11-10T08:59:00+08:00")
    submit(item, "2026-11-10T09:00:50+08:00")
    assert fetch_all(config.db_path, "SELECT external_uuid FROM " + table + " WHERE is_deleted=0") == []
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM " + table + " WHERE is_deleted=1") == [(2,)]


@pytest.mark.parametrize("collection,table", [
    ("samples", "health_samples"), ("workouts", "health_workouts"),
    ("sleep_segments", "health_sleep_segments"),
])
@pytest.mark.parametrize("stored_sent_at", ["", "legacy-unparseable"])
def test_cross_uuid_fallback_with_unparseable_historical_batch_time_remains_compatible(
    tmp_path, collection, table, stored_sent_at
):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    original = load_fixture()
    item = original[collection][0]
    base = {**original, "samples": [], "workouts": [], "sleep_segments": [], collection: [item]}
    assert post_ingest(client, base).status_code == 202
    with sqlite3.connect(config.db_path) as db:
        db.execute("UPDATE ingest_batches SET sent_at=? WHERE id=?", (stored_sent_at, base["batch_id"]))
    page = {**base, "batch_id": "legacy-time-replacement",
            "sent_at": "2026-06-21T00:00:00Z",
            collection: [dict(item, external_uuid="replacement-after-legacy-time")]}
    assert post_ingest(client, page, timestamp=NOW + 1).status_code == 202
    assert fetch_all(config.db_path, "SELECT external_uuid,is_deleted FROM " + table) == [
        ("replacement-after-legacy-time", 0)
    ]


def test_sample_delete_does_not_fall_back_to_same_uuid_in_another_metric(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    original = load_fixture()
    steps = original["samples"][0]
    base = {**original, "samples": [steps], "workouts": [], "sleep_segments": []}
    assert post_ingest(client, base).status_code == 202
    deleted = dict(steps, metric_type="heart_rate_bpm", original_type="HKQuantityTypeIdentifierHeartRate",
                   operation="delete", value=None, unit=None)
    page = {**base, "batch_id": "delete-other-metric", "samples": [deleted]}
    assert post_ingest(client, page, timestamp=NOW + 1).status_code == 202
    assert fetch_all(config.db_path, "SELECT metric_type,is_deleted FROM health_samples ORDER BY is_deleted") == [
        ("steps", 0), ("heart_rate_bpm", 1)
    ]


@pytest.mark.parametrize("collection,table", [
    ("samples", "health_samples"), ("workouts", "health_workouts"),
    ("sleep_segments", "health_sleep_segments"),
])
@pytest.mark.parametrize("order", list(permutations(range(3))))
@pytest.mark.parametrize("delivery", ["same_batch", "separate_batches", "clock_rollback"])
def test_strict_uuid_ingest_converges_for_every_replacement_order(tmp_path, collection, table, order, delivery):
    config = make_config(tmp_path)
    create_app(config)
    repository = IngestRepository(config.db_path)
    original = load_fixture()
    old = original[collection][0]
    replacement = dict(old, external_uuid="independent-replacement")
    if collection == "samples":replacement["value"] = 123
    if collection == "workouts":replacement["distance_m"] = 4000
    deleted = dict(old, operation="delete")
    changes = (old, replacement, deleted)
    base = {**original, "samples": [], "workouts": [], "sleep_segments": []}
    counter = 0

    def submit(items, sent_at="2026-11-10T09:00:00+08:00"):
        nonlocal counter
        counter += 1
        page = {**base, "batch_id": "strict-page-%d" % counter,
                "sent_at": sent_at, collection: items}
        result = repository.ingest_batch(page, allow_cross_uuid_time_dedup=False)
        assert result.batch_id == page["batch_id"]

    def assert_state():
        assert fetch_all(config.db_path, "SELECT external_uuid FROM " + table + " WHERE is_deleted=0") == [
            (replacement["external_uuid"],)
        ]
        assert fetch_all(config.db_path, "SELECT external_uuid,operation FROM " + table + " WHERE is_deleted=1") == [
            (old["external_uuid"], "delete")
        ]
        if collection == "samples":
            assert fetch_all(config.db_path, "SELECT value FROM " + table + " WHERE is_deleted=0") == [(123,)]
        if collection == "workouts":
            assert fetch_all(config.db_path, "SELECT distance_m FROM " + table + " WHERE is_deleted=0") == [(4000,)]

    if delivery == "same_batch":
        submit([changes[index] for index in order])
    else:
        for index in order:
            sent_at = "2026-11-10T08:59:50+08:00" if delivery == "clock_rollback" and index == 1 else "2026-11-10T09:00:00+08:00"
            submit([changes[index]], sent_at)
    assert_state()
    for item in (old, deleted, replacement):
        submit([item])
        assert_state()
    submit([dict(replacement, operation="delete")])
    assert fetch_all(config.db_path, "SELECT external_uuid FROM " + table + " WHERE is_deleted=0") == []
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM " + table + " WHERE is_deleted=1") == [(2,)]


@pytest.mark.parametrize("initial_operation", ["delete", "upsert"])
def test_strict_uuid_ingest_preserves_same_uuid_cross_metric_identity(tmp_path, initial_operation):
    config = make_config(tmp_path)
    create_app(config)
    repository = IngestRepository(config.db_path)
    original = load_fixture()
    steps = dict(original["samples"][0], operation=initial_operation)
    base = {**original, "samples": [steps], "workouts": [], "sleep_segments": []}
    repository.ingest_batch(base, allow_cross_uuid_time_dedup=False)
    before = fetch_all(config.db_path, "SELECT * FROM health_samples")
    row_id = fetch_all(config.db_path, "SELECT id FROM health_samples")[0][0]
    heart_rate = dict(steps, metric_type="heart_rate_bpm", original_type="HKQuantityTypeIdentifierHeartRate",
                      operation="upsert", value=72, unit="bpm")
    repository.ingest_batch({**base, "batch_id": "strict-cross-metric", "samples": [heart_rate]},
                            allow_cross_uuid_time_dedup=False)
    if initial_operation == "delete":
        assert fetch_all(config.db_path, "SELECT * FROM health_samples") == before
    else:
        assert fetch_all(config.db_path, "SELECT id,metric_type,value,is_deleted FROM health_samples") == [
            (row_id, "heart_rate_bpm", 72, 0)
        ]


@pytest.mark.parametrize("collection,table", [
    ("samples", "health_samples"), ("workouts", "health_workouts"),
    ("sleep_segments", "health_sleep_segments"),
])
def test_strict_uuid_ingest_preserves_same_uuid_monotonic_freshness(tmp_path, collection, table):
    config = make_config(tmp_path)
    create_app(config)
    repository = IngestRepository(config.db_path)
    original = load_fixture()
    item = original[collection][0]
    base = {**original, "samples": [], "workouts": [], "sleep_segments": [], collection: [item],
            "sent_at": "2026-11-10T09:00:10+08:00"}
    repository.ingest_batch(base, allow_cross_uuid_time_dedup=False)
    before = fetch_all(config.db_path, "SELECT * FROM " + table)
    late = {**base, "batch_id": "strict-late-same-uuid", "sent_at": "2026-11-10T08:59:50+08:00",
            collection: [dict(item, metadata={"stale": True})]}
    repository.ingest_batch(late, allow_cross_uuid_time_dedup=False)
    assert fetch_all(config.db_path, "SELECT * FROM " + table) == before
    current = {**late, "batch_id": "strict-current-same-uuid", "sent_at": base["sent_at"]}
    repository.ingest_batch(current, allow_cross_uuid_time_dedup=False)
    assert fetch_all(config.db_path, "SELECT last_seen_batch_id FROM " + table) == [(current["batch_id"],)]


@pytest.mark.parametrize("initial_operation", ["delete", "upsert"])
def test_same_uuid_cross_metric_upsert_preserves_existing_row(tmp_path, initial_operation):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    original = load_fixture()
    steps = dict(original["samples"][0], operation=initial_operation)
    base = {**original, "samples": [steps], "workouts": [], "sleep_segments": []}
    assert post_ingest(client, base).status_code == 202
    before = fetch_all(config.db_path, "SELECT * FROM health_samples")
    row_id = fetch_all(config.db_path, "SELECT id FROM health_samples")[0][0]
    heart_rate = dict(steps, metric_type="heart_rate_bpm", original_type="HKQuantityTypeIdentifierHeartRate",
                      operation="upsert", value=72, unit="bpm")
    page = {**base, "batch_id": "same-uuid-cross-metric-upsert", "samples": [heart_rate]}
    assert post_ingest(client, page, timestamp=NOW + 1).status_code == 202
    if initial_operation == "delete":
        assert fetch_all(config.db_path, "SELECT * FROM health_samples") == before
        assert fetch_all(config.db_path, "SELECT metric_type,operation,is_deleted FROM health_samples") == [("steps", "delete", 1)]
    else:
        assert fetch_all(config.db_path, "SELECT id,metric_type,value,operation,is_deleted FROM health_samples") == [
            (row_id, "heart_rate_bpm", 72, "upsert", 0)
        ]


def test_ingest_fixture_persists_payload_and_light_outbox(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))

    response = post_ingest(client, load_fixture())

    assert response.status_code == 202
    assert response.json()["status"] == "accepted"
    assert response.json()["batch_id"] == "batch_20260622_001"
    assert response.json()["affected_dates"] == ["2026-06-21", "2026-06-22"]
    assert response.json()["server_time"]

    sample_rows = fetch_all(
        config.db_path,
        """
        SELECT metric_type, value, unit, start_time_utc, end_time_utc, local_date, timezone
        FROM health_samples
        ORDER BY metric_type
        """,
    )
    assert len(sample_rows) == 2
    assert (
        "resting_heart_rate_bpm",
        58.0,
        "bpm",
        "2026-06-21T22:00:00+00:00",
        "2026-06-21T22:05:00+00:00",
        "2026-06-22",
        "+08:00",
    ) in sample_rows
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_workouts") == [(1,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_sleep_segments") == [(1,)]

    outbox_rows = fetch_all(
        config.db_path,
        "SELECT event_type, payload_json, status, attempts, next_retry_at FROM event_outbox",
    )
    assert {row[0] for row in outbox_rows} == {
        "health.raw.ingested",
        "health.daily.updated",
    }
    for _, payload_json, status, attempts, next_retry_at in outbox_rows:
        serialized = payload_json.lower()
        assert status == "pending"
        assert attempts == 0
        assert next_retry_at is not None
        assert "external_uuid" not in serialized
        assert "sample_steps_001" not in serialized
        assert "sleep_001" not in serialized


def test_ingest_affected_dates_use_start_timezone_for_end_offset(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-end-offset-normalized"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-end-offset-normalized-1",
            start_time="2026-06-22T00:30:00+08:00",
            end_time="2026-06-21T17:00:00Z",
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 202
    assert response.json()["affected_dates"] == ["2026-06-22"]
    assert fetch_all(
        config.db_path,
        "SELECT local_date, timezone FROM health_samples",
    ) == [("2026-06-22", "+08:00")]
    daily_events = fetch_all(
        config.db_path,
        "SELECT payload_json FROM event_outbox WHERE event_type = 'health.daily.updated'",
    )
    assert len(daily_events) == 1
    assert json.loads(daily_events[0][0])["affected_dates"] == ["2026-06-22"]

def test_ingest_normalizes_sample_unit_and_value_before_persisting(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-distance-km"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-distance-km-1",
            metric_type="walking_running_distance_m",
            original_type="HKQuantityTypeIdentifierDistanceWalkingRunning",
            value=5,
            unit="km",
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 202
    assert fetch_all(
        config.db_path,
        "SELECT metric_type, value, unit FROM health_samples",
    ) == [("walking_running_distance_m", 5000.0, "m")]


def test_sample_update_includes_previous_and_new_affected_dates(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    first_payload = load_fixture()
    first_payload["batch_id"] = "batch-sample-original-date"
    first_payload["samples"] = [
        dict(
            first_payload["samples"][0],
            external_uuid="sample-date-correction-1",
            start_time="2026-06-22T07:00:00+08:00",
            end_time="2026-06-22T08:00:00+08:00",
        )
    ]
    first_payload["workouts"] = []
    first_payload["sleep_segments"] = []
    second_payload = load_fixture()
    second_payload["batch_id"] = "batch-sample-corrected-date"
    second_payload["samples"] = [
        dict(
            first_payload["samples"][0],
            start_time="2026-06-23T07:00:00+08:00",
            end_time="2026-06-23T08:00:00+08:00",
        )
    ]
    second_payload["workouts"] = []
    second_payload["sleep_segments"] = []

    first = post_ingest(client, first_payload, timestamp=NOW)
    second = post_ingest(client, second_payload, timestamp=NOW + 1)

    assert first.status_code == 202
    assert second.status_code == 202
    assert second.json()["affected_dates"] == ["2026-06-22", "2026-06-23"]
    daily_events = fetch_all(
        config.db_path,
        """
        SELECT payload_json FROM event_outbox
        WHERE event_type = 'health.daily.updated'
        ORDER BY created_at
        """,
    )
    assert json.loads(daily_events[-1][0])["affected_dates"] == [
        "2026-06-22",
        "2026-06-23",
    ]


def test_workout_update_includes_previous_and_new_affected_dates(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    first_payload = load_fixture()
    first_payload["batch_id"] = "batch-workout-original-date"
    first_payload["samples"] = []
    first_payload["sleep_segments"] = []
    first_payload["workouts"] = [
        dict(
            first_payload["workouts"][0],
            external_uuid="workout-date-correction-1",
            start_time="2026-06-22T18:00:00+08:00",
            end_time="2026-06-22T18:42:00+08:00",
        )
    ]
    second_payload = load_fixture()
    second_payload["batch_id"] = "batch-workout-corrected-date"
    second_payload["samples"] = []
    second_payload["sleep_segments"] = []
    second_payload["workouts"] = [
        dict(
            first_payload["workouts"][0],
            start_time="2026-06-23T18:00:00+08:00",
            end_time="2026-06-23T18:42:00+08:00",
        )
    ]

    first = post_ingest(client, first_payload, timestamp=NOW)
    second = post_ingest(client, second_payload, timestamp=NOW + 1)

    assert first.status_code == 202
    assert second.status_code == 202
    assert second.json()["affected_dates"] == ["2026-06-22", "2026-06-23"]


def test_sleep_update_includes_previous_and_new_affected_dates(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    first_payload = load_fixture()
    first_payload["batch_id"] = "batch-sleep-original-date"
    first_payload["samples"] = []
    first_payload["workouts"] = []
    first_payload["sleep_segments"] = [
        dict(
            first_payload["sleep_segments"][0],
            external_uuid="sleep-date-correction-1",
            start_time="2026-06-21T23:40:00+08:00",
            end_time="2026-06-22T06:50:00+08:00",
        )
    ]
    second_payload = load_fixture()
    second_payload["batch_id"] = "batch-sleep-corrected-date"
    second_payload["samples"] = []
    second_payload["workouts"] = []
    second_payload["sleep_segments"] = [
        dict(
            first_payload["sleep_segments"][0],
            start_time="2026-06-23T23:40:00+08:00",
            end_time="2026-06-24T06:50:00+08:00",
        )
    ]

    first = post_ingest(client, first_payload, timestamp=NOW)
    second = post_ingest(client, second_payload, timestamp=NOW + 1)

    assert first.status_code == 202
    assert second.status_code == 202
    assert second.json()["affected_dates"] == [
        "2026-06-21",
        "2026-06-22",
        "2026-06-23",
        "2026-06-24",
    ]


def test_ingest_rejects_unsupported_sample_unit_for_mvp_metric(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-unsupported-sample-unit"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-unsupported-unit-1",
            metric_type="walking_running_distance_m",
            original_type="HKQuantityTypeIdentifierDistanceWalkingRunning",
            value=5,
            unit="furlong",
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "unit is unsupported for metric_type"
    assert "sample-unsupported-unit-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_replaying_same_batch_is_idempotent(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()

    first = post_ingest(client, payload, timestamp=NOW)
    second = post_ingest(client, payload, timestamp=NOW + 1)

    assert first.status_code == 202
    assert second.status_code == 202
    assert second.json()["status"] == "accepted"
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(1,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(2,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_workouts") == [(1,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_sleep_segments") == [(1,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(2,)]


def test_replaying_same_batch_with_omitted_optional_item_fields_is_idempotent(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-equivalent-optional-item-fields"
    payload["samples"] = [
        {
            key: value
            for key, value in dict(
                payload["samples"][0],
                external_uuid="sample-equivalent-optional-item-fields-1",
            ).items()
            if key not in {
                "value",
                "unit",
                "metadata",
                "source_name",
                "source_device",
                "source_bundle_id",
            }
        }
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []
    replay = dict(payload)
    replay["samples"] = [
        dict(
            payload["samples"][0],
            value=None,
            unit=None,
            metadata={},
            source_name=None,
            source_device=None,
            source_bundle_id=None,
        )
    ]

    first = post_ingest(client, payload, timestamp=NOW)
    second = post_ingest(client, replay, timestamp=NOW + 1)

    assert first.status_code == 202
    assert second.status_code == 202
    assert second.json()["status"] == "accepted"
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(1,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(1,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(2,)]


def test_replaying_same_batch_with_null_metadata_is_idempotent(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-equivalent-null-metadata"
    payload["samples"] = [
        {
            key: value
            for key, value in dict(
                payload["samples"][0],
                external_uuid="sample-equivalent-null-metadata-1",
            ).items()
            if key != "metadata"
        }
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []
    replay = dict(payload)
    replay["samples"] = [dict(payload["samples"][0], metadata=None)]

    first = post_ingest(client, payload, timestamp=NOW)
    second = post_ingest(client, replay, timestamp=NOW + 1)

    assert first.status_code == 202
    assert second.status_code == 202
    assert second.json()["status"] == "accepted"
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(1,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(1,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(2,)]


def test_replaying_same_batch_with_normalized_sample_values_is_idempotent(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-equivalent-normalized-sample-values"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-equivalent-normalized-values-1",
            metric_type="walking_running_distance_m",
            original_type="HKQuantityTypeIdentifierDistanceWalkingRunning",
            value=5,
            unit=" KM ",
            start_time="2026-06-22T07:00:00+08:00",
            end_time="2026-06-22T08:00:00+08:00",
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []
    replay = dict(payload)
    replay["samples"] = [
        dict(
            payload["samples"][0],
            value=5000.0,
            unit="m",
            start_time="2026-06-22T07:00:00.000000+08:00",
            end_time="2026-06-22T08:00:00.000000+08:00",
        )
    ]

    first = post_ingest(client, payload, timestamp=NOW)
    second = post_ingest(client, replay, timestamp=NOW + 1)

    assert first.status_code == 202
    assert second.status_code == 202
    assert second.json()["status"] == "accepted"
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(1,)]
    assert fetch_all(config.db_path, "SELECT value, unit FROM health_samples") == [
        (5000.0, "m")
    ]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(2,)]


def test_reusing_batch_id_with_reordered_duplicate_samples_returns_conflict(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-reordered-duplicate-samples"
    duplicate = dict(payload["samples"][0], value=200)
    payload["samples"] = [dict(payload["samples"][0], value=100), duplicate]
    payload["workouts"] = []
    payload["sleep_segments"] = []
    replay = dict(payload)
    replay["samples"] = list(reversed(payload["samples"]))

    first = post_ingest(client, payload, timestamp=NOW)
    second = post_ingest(client, replay, timestamp=NOW + 1)

    assert first.status_code == 202
    assert second.status_code == 409
    assert second.json()["detail"] == "batch_id already belongs to another payload"
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(1,)]
    assert fetch_all(config.db_path, "SELECT value FROM health_samples") == [(200.0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(2,)]


def test_replaying_same_batch_with_omitted_optional_collections_is_idempotent(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-equivalent-empty-collections"
    payload["workouts"] = []
    payload["sleep_segments"] = []
    replay = dict(payload)
    replay.pop("workouts")
    replay.pop("sleep_segments")

    first = post_ingest(client, payload, timestamp=NOW)
    second = post_ingest(client, replay, timestamp=NOW + 1)

    assert first.status_code == 202
    assert second.status_code == 202
    assert second.json()["status"] == "accepted"
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(1,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(2,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(2,)]


def test_reusing_batch_id_with_different_payload_returns_conflict(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    conflicting_payload = load_fixture()
    conflicting_payload["samples"][0]["external_uuid"] = "sample_conflict"
    conflicting_payload["samples"][0]["value"] = 999

    first = post_ingest(client, payload, timestamp=NOW)
    conflict = post_ingest(client, conflicting_payload, timestamp=NOW + 1)

    assert first.status_code == 202
    assert conflict.status_code == 409
    assert "sample_conflict" not in conflict.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(1,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(2,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(2,)]


def test_reusing_legacy_batch_without_payload_hash_returns_conflict(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    with sqlite3.connect(config.db_path) as connection:
        connection.execute(
            """
            INSERT INTO ingest_batches(
              id, device_id, source, received_at, sent_at, status, affected_dates_json
            )
            VALUES (?, ?, 'healthkit', ?, ?, 'accepted', ?)
            """,
            (
                payload["batch_id"],
                DEVICE_ID,
                "2026-06-22T00:10:00+00:00",
                "2026-06-22T00:10:00+00:00",
                '["2026-06-22"]',
            ),
        )

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 409
    assert "sample_steps_001" not in response.text


def test_duplicate_samples_upsert_and_delete_creates_tombstone(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch = {
        "device_id": DEVICE_ID,
        "batch_id": "batch-upsert-1",
        "sent_at": "2026-06-22T08:10:00+08:00",
        "source": "healthkit",
        "samples": [
            {
                "external_uuid": "sample-dup-1",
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
    updated = dict(batch, batch_id="batch-upsert-2")
    updated["samples"] = [dict(batch["samples"][0], external_uuid="sample-dup-2", value=150)]
    deleted = dict(batch, batch_id="batch-delete-1")
    deleted["samples"] = [
        dict(updated["samples"][0], operation="delete", value=None, unit=None)
    ]

    assert post_ingest(client, batch, timestamp=NOW).status_code == 202
    assert post_ingest(client, updated, timestamp=NOW + 1).status_code == 202
    assert post_ingest(client, deleted, timestamp=NOW + 2).status_code == 202

    rows = fetch_all(
        config.db_path,
        """
        SELECT external_uuid, value, operation, is_deleted, first_seen_batch_id, last_seen_batch_id
        FROM health_samples
        """,
    )
    assert rows == [
        ("sample-dup-2", None, "delete", 1, "batch-upsert-1", "batch-delete-1")
    ]


def test_ingest_rejects_out_of_scope_sample_metric_type(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-out-of-scope-metric"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-blood-pressure-1",
            metric_type="blood_pressure",
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "metric_type is outside MVP wellness scope"
    assert "sample-blood-pressure-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_sample_value_that_is_not_number_or_null(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-invalid-sample-value"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-invalid-value-1",
            value={"not": "a-json-number"},
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "value must be a JSON number or null"
    assert "sample-invalid-value-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_sample_value_string_before_sqlite_binding(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-string-sample-value"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-string-value-1",
            value="58",
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "value must be a JSON number or null"
    assert "sample-string-value-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]


def test_ingest_rejects_oversized_sample_value_without_500(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-oversized-sample-value"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-oversized-value-1",
            value=10**500,
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "value must be a finite JSON number or null"
    assert "sample-oversized-value-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_sample_value_overflow_after_unit_conversion(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-overflowing-normalized-sample-value"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-overflowing-normalized-value-1",
            metric_type="walking_running_distance_m",
            value=1e308,
            unit="km",
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "value must remain finite after unit conversion"
    assert "sample-overflowing-normalized-value-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_sample_unit_that_is_not_string_or_null(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-invalid-sample-unit"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-invalid-unit-1",
            unit={"not": "a-string"},
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "unit must be a string or null"
    assert "sample-invalid-unit-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_offsetless_sample_datetime(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-offsetless-sample-time"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-offsetless-time-1",
            start_time="2026-06-22T06:00:00",
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "datetime fields must include an explicit offset"
    assert "sample-offsetless-time-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_offsetless_batch_sent_at(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-offsetless-sent-at"
    payload["sent_at"] = "2026-06-22T08:10:00"

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "datetime fields must include an explicit offset"
    assert "sample_steps_001" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_invalid_datetime_response_and_logs_omit_raw_input(tmp_path, caplog):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    sentinel = "RM2_SYNTHETIC_INVALID_DATETIME"
    payload["sent_at"] = sentinel

    with caplog.at_level("DEBUG"):
        response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json() == {"detail": "invalid datetime"}
    assert sentinel not in caplog.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]


@pytest.mark.parametrize(
    ("field", "invalid_value"),
    [
        ("source_name", {"not": "a-string"}),
        ("source_device", ["not", "a-string"]),
        ("source_bundle_id", {"not": "a-string"}),
    ],
)
def test_ingest_rejects_source_fields_that_are_not_strings_or_null(
    tmp_path, field, invalid_value
):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-invalid-%s" % field.replace("_", "-")
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="sample-invalid-%s" % field.replace("_", "-"),
            **{field: invalid_value},
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "%s must be a string or null" % field
    assert "sample-invalid-" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_sources") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_workout_source_field_that_is_not_string_or_null(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-invalid-workout-source"
    payload["samples"] = []
    payload["workouts"] = [
        dict(
            payload["workouts"][0],
            external_uuid="workout-invalid-source-1",
            source_device={"not": "a-string"},
        )
    ]
    payload["sleep_segments"] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "source_device must be a string or null"
    assert "workout-invalid-source-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_sources") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_workouts") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_sleep_source_field_that_is_not_string_or_null(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-invalid-sleep-source"
    payload["samples"] = []
    payload["workouts"] = []
    payload["sleep_segments"] = [
        dict(
            payload["sleep_segments"][0],
            external_uuid="sleep-invalid-source-1",
            source_name=["not", "a-string"],
        )
    ]

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "source_name must be a string or null"
    assert "sleep-invalid-source-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_sources") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_sleep_segments") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_workout_and_sleep_delete_create_tombstones(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch = {
        "device_id": DEVICE_ID,
        "batch_id": "batch-mixed-upsert",
        "sent_at": "2026-06-22T08:10:00+08:00",
        "source": "healthkit",
        "workouts": [
            {
                "external_uuid": "workout-tombstone-1",
                "workout_type": "running",
                "operation": "upsert",
                "start_time": "2026-06-22T18:00:00+08:00",
                "end_time": "2026-06-22T18:42:00+08:00",
                "duration_sec": 2520,
            }
        ],
        "sleep_segments": [
            {
                "external_uuid": "sleep-tombstone-1",
                "stage": "asleep",
                "operation": "upsert",
                "start_time": "2026-06-21T23:40:00+08:00",
                "end_time": "2026-06-22T06:50:00+08:00",
                "source_name": "Apple Watch",
            }
        ],
    }
    deleted = dict(batch, batch_id="batch-mixed-delete")
    deleted["workouts"] = [dict(batch["workouts"][0], operation="delete")]
    deleted["sleep_segments"] = [dict(batch["sleep_segments"][0], operation="delete")]

    assert post_ingest(client, batch, timestamp=NOW).status_code == 202
    assert post_ingest(client, deleted, timestamp=NOW + 1).status_code == 202

    assert fetch_all(
        config.db_path,
        "SELECT COUNT(*), operation, is_deleted FROM health_workouts",
    ) == [(1, "delete", 1)]
    assert fetch_all(
        config.db_path,
        "SELECT COUNT(*), operation, is_deleted FROM health_sleep_segments",
    ) == [(1, "delete", 1)]


def test_ingest_rejects_workout_numeric_fields_before_sqlite_binding(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-invalid-workout-numeric"
    payload["samples"] = []
    payload["sleep_segments"] = []
    payload["workouts"] = [
        dict(
            payload["workouts"][0],
            external_uuid="workout-invalid-numeric-1",
            duration_sec=2520,
            total_energy_kcal={"not": "a-json-number"},
        )
    ]

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "total_energy_kcal must be a JSON number or null"
    assert "workout-invalid-numeric-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_workouts") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_oversized_workout_duration_before_sqlite_binding(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-oversized-workout-duration"
    payload["samples"] = []
    payload["sleep_segments"] = []
    payload["workouts"] = [
        dict(
            payload["workouts"][0],
            external_uuid="workout-oversized-duration-1",
            duration_sec=2**63,
        )
    ]

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "duration_sec must fit in SQLite INTEGER range"
    assert "workout-oversized-duration-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_workouts") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_unknown_sleep_stage(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-unknown-sleep-stage"
    payload["samples"] = []
    payload["workouts"] = []
    payload["sleep_segments"] = [
        dict(
            payload["sleep_segments"][0],
            external_uuid="sleep-unknown-stage-1",
            stage="light_sleep",
        )
    ]

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "stage is outside MVP sleep stage mapping"
    assert "sleep-unknown-stage-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_sleep_segments") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_fractional_workout_duration(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-fractional-workout-duration"
    payload["samples"] = []
    payload["sleep_segments"] = []
    payload["workouts"] = [
        dict(
            payload["workouts"][0],
            external_uuid="workout-fractional-duration-1",
            duration_sec=1.5,
        )
    ]

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "duration_sec must be a JSON integer or null"
    assert "workout-fractional-duration-1" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_workouts") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_batch_already_being_processed_before_item_writes(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    with sqlite3.connect(config.db_path) as connection:
        connection.execute(
            """
            INSERT INTO ingest_batches(
              id, device_id, source, received_at, sent_at, status,
              affected_dates_json, payload_hash
            )
            VALUES (?, ?, 'healthkit', ?, ?, 'processing', '[]', ?)
            """,
            (
                payload["batch_id"],
                DEVICE_ID,
                "2026-06-22T00:10:00+00:00",
                "2026-06-22T00:10:00+00:00",
                _payload_hash(payload),
            ),
        )

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 409
    assert response.json()["detail"] == "batch_id is already being processed"
    assert "sample_steps_001" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(1,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_claim_batch_race_returns_idempotent_success_for_accepted_same_payload(tmp_path):
    config = make_config(tmp_path)
    TestClient(create_app(config))
    payload = load_fixture()
    with sqlite3.connect(config.db_path) as connection:
        connection.execute(
            """
            INSERT INTO ingest_batches(
              id, device_id, source, received_at, sent_at, status,
              affected_dates_json, payload_hash
            )
            VALUES (?, ?, 'healthkit', ?, ?, 'accepted', ?, ?)
            """,
            (
                payload["batch_id"],
                DEVICE_ID,
                "2026-06-22T00:10:00+00:00",
                "2026-06-22T00:10:00+00:00",
                '["2026-06-21", "2026-06-22"]',
                _payload_hash(payload),
            ),
        )

    with sqlite3.connect(config.db_path) as connection:
        result = IngestRepository(config.db_path)._claim_batch(
            connection,
            batch_id=payload["batch_id"],
            device_id=DEVICE_ID,
            source="healthkit",
            server_time="2026-06-22T00:11:00+00:00",
            sent_at_utc="2026-06-22T00:10:00+00:00",
            payload_hash=_payload_hash(payload),
        )

    assert result is not None
    assert result.as_response() == {
        "status": "accepted",
        "batch_id": payload["batch_id"],
        "affected_dates": ["2026-06-21", "2026-06-22"],
        "server_time": "2026-06-22T00:10:00+00:00",
    }
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(1,)]


@pytest.mark.parametrize("collection", ["samples", "workouts", "sleep_segments"])
def test_ingest_rejects_operation_that_is_not_a_string(tmp_path, collection):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-invalid-%s-operation" % collection.replace("_", "-")
    payload[collection] = [
        dict(
            payload[collection][0],
            external_uuid="invalid-%s-operation-1" % collection.replace("_", "-"),
            operation={"not": "a-string"},
        )
    ]
    for other in {"samples", "workouts", "sleep_segments"} - {collection}:
        payload[other] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "operation must be upsert or delete"
    assert "invalid-" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


@pytest.mark.parametrize("collection", ["samples", "workouts", "sleep_segments"])
def test_ingest_rejects_missing_operation(tmp_path, collection):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-missing-%s-operation" % collection.replace("_", "-")
    item = dict(payload[collection][0])
    item["external_uuid"] = "missing-%s-operation-1" % collection.replace("_", "-")
    item.pop("operation", None)
    payload[collection] = [item]
    for other in {"samples", "workouts", "sleep_segments"} - {collection}:
        payload[other] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "operation is required"
    assert "missing-" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


@pytest.mark.parametrize(
    ("collection", "table"),
    [
        ("samples", "health_samples"),
        ("workouts", "health_workouts"),
        ("sleep_segments", "health_sleep_segments"),
    ],
)
def test_ingest_rejects_metadata_that_is_not_an_object_or_null(tmp_path, collection, table):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-invalid-%s-metadata" % collection.replace("_", "-")
    payload[collection] = [
        dict(
            payload[collection][0],
            external_uuid="invalid-%s-metadata-1" % collection.replace("_", "-"),
            metadata=["not", "an-object"],
        )
    ]
    for other in {"samples", "workouts", "sleep_segments"} - {collection}:
        payload[other] = []

    response = post_ingest(client, payload, timestamp=NOW)

    assert response.status_code == 400
    assert response.json()["detail"] == "metadata must be an object or null"
    assert "invalid-" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM %s" % table) == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


@pytest.mark.parametrize("constant", ["NaN", "Infinity", "-Infinity"])
def test_ingest_rejects_non_standard_json_constants_in_metadata(tmp_path, constant):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-non-standard-json-constant"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="non-standard-json-constant-1",
            metadata={"bad": "__NON_STANDARD_JSON_CONSTANT__"},
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []
    body = encode_payload(payload).replace(
        b'"__NON_STANDARD_JSON_CONSTANT__"', constant.encode(), 1
    )
    headers = signed_headers("POST", INGEST_TARGET, body, timestamp=NOW)

    response = client.post(INGEST_TARGET, content=body, headers=headers)

    assert response.status_code == 400
    assert response.json()["detail"] == "invalid-payload"
    assert "non-standard-json-constant" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_rejects_overflow_number_in_signed_metadata(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-overflow-metadata"
    payload["samples"] = [
        dict(
            payload["samples"][0],
            external_uuid="overflow-metadata-1",
            metadata={"bad": "__OVERFLOW_JSON_NUMBER__"},
        )
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []
    body = encode_payload(payload).replace(b'"__OVERFLOW_JSON_NUMBER__"', b"1e999", 1)
    headers = signed_headers("POST", INGEST_TARGET, body, timestamp=NOW)

    response = client.post(INGEST_TARGET, content=body, headers=headers)

    assert response.status_code == 400
    assert "overflow-metadata" not in response.text
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_workouts") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_sleep_segments") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_ingest_maps_json_value_error_to_invalid_payload(tmp_path, monkeypatch):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-json-value-error"
    body = encode_payload(payload)
    headers = signed_headers("POST", INGEST_TARGET, body, timestamp=NOW)
    real_json_loads = app_module.json.loads

    def value_error_for_ingest_body(raw, **kwargs):
        if kwargs.get("parse_constant") is app_module._reject_json_constant:
            raise ValueError("Exceeds the limit for integer string conversion")
        return real_json_loads(raw, **kwargs)

    monkeypatch.setattr(app_module.json, "loads", value_error_for_ingest_body)

    response = client.post(INGEST_TARGET, content=body, headers=headers)

    assert response.status_code == 400
    assert response.json()["detail"] == "invalid-payload"
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM ingest_batches") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM health_samples") == [(0,)]
    assert fetch_all(config.db_path, "SELECT COUNT(*) FROM event_outbox") == [(0,)]


def test_sync_status_requires_hmac_and_reports_progress(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    assert post_ingest(client, load_fixture()).status_code == 202

    unsigned = client.get(SYNC_TARGET)
    assert unsigned.status_code == 401

    headers = signed_headers("GET", SYNC_TARGET, b"", timestamp=NOW + 1)
    response = client.get(SYNC_TARGET, headers=headers)

    assert response.status_code == 200
    assert response.json()["device_id"] == DEVICE_ID
    assert response.json()["pending_outbox_count"] == 2
    assert response.json()["last_batch_at"] == "2026-06-22T00:10:00+00:00"
    assert response.json()["last_success_at"] is not None
    assert response.json()["server_status"] == "ok"


def test_openclaw_pull_and_daily_ack_clear_ingest_outbox_backlog(tmp_path):
    config = make_config(tmp_path)
    config.openclaw_context_token = "openclaw-token"
    client = TestClient(create_app(config))
    assert post_ingest(client, load_fixture()).status_code == 202

    pulled = client.get(
        "/api/v1/openclaw/events?consumer=health-assistant&limit=10",
        headers={"X-OpenClaw-Token": "openclaw-token"},
    )

    assert pulled.status_code == 200
    events = pulled.json()["events"]
    assert [event["event_type"] for event in events] == ["health.daily.updated"]
    assert "health.raw.ingested" not in pulled.text
    request_id = "event:%s" % events[0]["event_id"]
    context = SummaryRepository(config.db_path, config.inbox_dir).build_context(
        days=7, scope="summary", write_files=False
    )
    report = {
        "request_id": request_id,
        "agent_id": "health-assistant",
        "report_type": "today_brief",
        **build_controlled_today_brief(context),
        "data_range": {
            "start_date": context["period"]["start_date"],
            "end_date": context["period"]["end_date"],
        },
        "source_context_hash": context["context_id"],
        "model_profile": LOCAL_MODEL_PROFILE,
        "query_scope": {
            "scope": "summary",
            "purpose": "today_brief",
            "metric": "core_metrics",
            "granularity": "daily",
            "days": 7,
        },
        "used_summary_version": context["summary_version"],
        "data_quality": context["data_quality"],
        "context_id": context["context_id"],
    }
    assert client.post(
        "/api/v1/openclaw/reports",
        headers={"X-OpenClaw-Token": "openclaw-token"},
        json=report,
    ).status_code == 201
    assert client.post(
        "/api/v1/openclaw/events/%s/ack" % events[0]["event_id"],
        headers={"X-OpenClaw-Token": "openclaw-token"},
        json={"consumer": "health-assistant", "request_id": request_id},
    ).status_code == 200

    headers = signed_headers("GET", SYNC_TARGET, b"", timestamp=NOW + 1)
    assert client.get(SYNC_TARGET, headers=headers).json()["pending_outbox_count"] == 0
    assert build_diagnostics(config)["event_outbox_backlog"] == 0


def test_sync_status_counts_only_requested_device_outbox(tmp_path):
    config = make_config_for_devices(
        tmp_path,
        {
            DEVICE_ID: DEVICE_SECRET,
            "ipad-secondary": "second-secret",
        },
    )
    client = TestClient(create_app(config))
    first_payload = load_fixture()
    second_payload = dict(load_fixture(), device_id="ipad-secondary", batch_id="batch-ipad-1")
    second_payload["samples"] = [
        dict(first_payload["samples"][0], external_uuid="ipad-sample-1")
    ]
    assert post_ingest(client, first_payload, timestamp=NOW).status_code == 202
    second_body = encode_payload(second_payload)
    second_headers = {
        "Content-Type": "application/json",
        "X-Device-Id": "ipad-secondary",
        "X-Timestamp": str(NOW + 1),
        "X-Signature": sign_request(
            "second-secret", "POST", INGEST_TARGET, NOW + 1, second_body
        ),
    }
    assert client.post(INGEST_TARGET, content=second_body, headers=second_headers).status_code == 202

    headers = signed_headers("GET", SYNC_TARGET, b"", timestamp=NOW + 2)
    response = client.get(SYNC_TARGET, headers=headers)

    assert response.status_code == 200
    assert response.json()["pending_outbox_count"] == 2


def test_sync_status_rejects_tampered_signed_query(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    target = "/api/v1/mobile/sync-status?device_id=%s" % DEVICE_ID
    tampered = "/api/v1/mobile/sync-status?device_id=attacker"
    headers = signed_headers("GET", target, b"", timestamp=NOW)

    response = client.get(tampered, headers=headers)

    assert response.status_code == 401


def test_ingest_rejects_invalid_replay_and_unknown_device_hmac(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    body = encode_payload(payload)
    headers = signed_headers("POST", INGEST_TARGET, body, timestamp=NOW)

    invalid_headers = dict(headers, **{"X-Signature": "bad-signature"})
    invalid_response = client.post(INGEST_TARGET, content=body, headers=invalid_headers)
    assert invalid_response.status_code == 401
    assert "sample_steps_001" not in invalid_response.text

    first = client.post(INGEST_TARGET, content=body, headers=headers)
    replay = client.post(INGEST_TARGET, content=body, headers=headers)
    assert first.status_code == 202
    assert replay.status_code == 401

    unknown_headers = signed_headers(
        "POST",
        INGEST_TARGET,
        body,
        timestamp=NOW + 1,
        device_id="unknown-device",
    )
    unknown_response = client.post(INGEST_TARGET, content=body, headers=unknown_headers)
    assert unknown_response.status_code == 401


def test_ingest_rejects_non_object_json_without_echoing_payload(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    body = encode_payload([{"external_uuid": "raw-list-id"}])
    headers = signed_headers("POST", INGEST_TARGET, body, timestamp=NOW)

    response = client.post(INGEST_TARGET, content=body, headers=headers)

    assert response.status_code == 400
    assert "raw-list-id" not in response.text
