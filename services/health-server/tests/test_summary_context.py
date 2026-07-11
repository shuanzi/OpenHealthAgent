from __future__ import annotations

import json
import sqlite3
from pathlib import Path

from fastapi.testclient import TestClient

from health_server.app import create_app
from health_server.config import HealthServerConfig
from health_server.ingest import IngestRepository
from health_server.security import sign_request
from health_server.summary import SummaryRepository


DEVICE_ID = "iphone-15-pro-main"
DEVICE_SECRET = "device-secret"
INGEST_TARGET = "/api/v1/mobile/ingest-batch"
NOW = 1_700_000_000
ROOT = Path(__file__).resolve().parents[3]


def make_config(tmp_path):
    return HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices={DEVICE_ID: DEVICE_SECRET},
        inbox_dir=tmp_path / "inbox",
        hmac_window_seconds=999_999_999,
        openclaw_context_token="openclaw-token",
    )


def load_fixture():
    return json.loads((ROOT / "fixtures" / "ingest_batch_sample.json").read_text())


def fetch_all(db_path, query, params=()):
    with sqlite3.connect(db_path) as connection:
        return connection.execute(query, params).fetchall()


def encode_payload(payload):
    return json.dumps(payload, separators=(",", ":"), sort_keys=True).encode()


def signed_headers(method, target, body, timestamp=NOW):
    return {
        "Content-Type": "application/json",
        "X-Device-Id": DEVICE_ID,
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


def openclaw_headers(token="openclaw-token"):
    return {"X-OpenClaw-Token": token}


def get_context(client, query="days=7", token="openclaw-token"):
    return client.get(
        "/api/v1/openclaw/context?%s" % query,
        headers=openclaw_headers(token),
    )


def ingest_fixture(config, **overrides):
    payload = load_fixture()
    payload.update(overrides)
    IngestRepository(config.db_path).ingest_batch(payload)
    return payload


def test_daily_and_weekly_summary_builders_are_deterministic_for_fixture(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    ingest_fixture(config)
    repository = SummaryRepository(config.db_path, config.inbox_dir)

    daily = repository.rebuild_daily_summary("2026-06-22", now="2026-06-23T00:00:00+00:00")
    weekly = repository.rebuild_weekly_summary("2026-W26", now="2026-06-23T00:00:00+00:00")

    assert daily["summary"] == {
        "date": "2026-06-22",
        "metrics": {
            "resting_hr": 58.0,
            "sleep_duration_h": 7.17,
            "steps": 1234.0,
            "workout_count": 1,
            "workout_distance_km": 6.2,
            "workout_duration_min": 42.0,
            "workout_energy_kcal": 420.0,
        },
        "recent_workouts": [
            {
                "date": "2026-06-22",
                "type": "running",
                "duration_min": 42.0,
                "distance_km": 6.2,
                "avg_heart_rate": 148.0,
            }
        ],
    }
    assert daily["data_quality"]["authorization_status"] == "partial"
    assert daily["data_quality"]["partial_authorization"] is True
    assert daily["data_quality"]["low_confidence_reasons"] == ["missing hrv_ms"]
    assert weekly["summary"]["week_id"] == "2026-W26"
    assert weekly["summary"]["period"] == {
        "start_date": "2026-06-22",
        "end_date": "2026-06-28",
    }
    assert weekly["summary"]["totals"]["steps"] == 1234.0
    assert weekly["summary"]["averages"]["sleep_duration_h"] == 7.17


def test_baseline_builder_uses_requested_window(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    repository = SummaryRepository(config.db_path, config.inbox_dir)
    for local_date, steps in [
        ("2026-06-19", 6000),
        ("2026-06-20", 8000),
        ("2026-06-21", 10000),
    ]:
        payload = load_fixture()
        payload["batch_id"] = "batch-%s" % local_date
        payload["sent_at"] = "%sT08:10:00+08:00" % local_date
        payload["samples"] = [
            {
                "external_uuid": "sample-steps-%s" % local_date,
                "metric_type": "steps",
                "original_type": "HKQuantityTypeIdentifierStepCount",
                "operation": "upsert",
                "value": steps,
                "unit": "count",
                "start_time": "%sT07:00:00+08:00" % local_date,
                "end_time": "%sT08:00:00+08:00" % local_date,
            }
        ]
        payload["workouts"] = []
        payload["sleep_segments"] = []
        IngestRepository(config.db_path).ingest_batch(payload)
        repository.rebuild_daily_summary(local_date, now="2026-06-23T00:00:00+00:00")

    baseline = repository.rebuild_baseline(
        "steps",
        "2026-06-20",
        "2026-06-21",
        now="2026-06-23T00:00:00+00:00",
    )

    assert baseline["baseline"] == {
        "metric": "steps",
        "window": {"start_date": "2026-06-20", "end_date": "2026-06-21"},
        "count": 2,
        "mean": 9000.0,
        "min": 8000.0,
        "max": 10000.0,
    }
    assert baseline["data_quality"]["missing_days"] == 0


def test_openclaw_context_includes_personal_baselines_excluding_latest_day(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    repository = SummaryRepository(config.db_path, config.inbox_dir)
    for local_date, steps in [
        ("2026-06-19", 6000),
        ("2026-06-20", 8000),
        ("2026-06-21", 10000),
    ]:
        payload = load_fixture()
        payload["batch_id"] = "context-baseline-%s" % local_date
        payload["sent_at"] = "%sT08:10:00+08:00" % local_date
        payload["samples"] = [
            {
                "external_uuid": "context-baseline-steps-%s" % local_date,
                "metric_type": "steps",
                "original_type": "HKQuantityTypeIdentifierStepCount",
                "operation": "upsert",
                "value": steps,
                "unit": "count",
                "start_time": "%sT07:00:00+08:00" % local_date,
                "end_time": "%sT08:00:00+08:00" % local_date,
            }
        ]
        payload["workouts"] = []
        payload["sleep_segments"] = []
        IngestRepository(config.db_path).ingest_batch(payload)

    context = repository.build_context(
        days=3,
        now="2026-06-22T00:00:00+00:00",
        write_files=False,
    )

    assert context["personal_baselines"] == [
        {
            "metric": "steps",
            "window": {"start_date": "2026-06-19", "end_date": "2026-06-20"},
            "count": 2,
            "mean": 7000.0,
            "data_quality": {"missing_days": 0},
            "version": "p3_summary_v1",
        },
        {
            "metric": "sleep_duration_h",
            "window": {"start_date": "2026-06-19", "end_date": "2026-06-20"},
            "count": 0,
            "mean": None,
            "data_quality": {"missing_days": 2},
            "version": "p3_summary_v1",
        },
        {
            "metric": "workout_count",
            "window": {"start_date": "2026-06-19", "end_date": "2026-06-20"},
            "count": 0,
            "mean": None,
            "data_quality": {"missing_days": 2},
            "version": "p3_summary_v1",
        },
    ]
    assert context["daily_metrics"][-1]["date"] == "2026-06-21"
    assert context["personal_baselines"][0]["mean"] != 10000


def test_openclaw_context_is_aggregated_redacted_and_audited(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    ingest_fixture(config)

    response = get_context(client)

    assert response.status_code == 200
    payload = response.json()
    assert payload["summary_version"] == "p3_summary_v1"
    assert payload["context_id"].startswith("sha256:")
    assert payload["allowed_scope"] == "summary"
    assert payload["period"]["days"] == 7
    assert payload["period"]["start_date"] == "2026-06-16"
    assert payload["period"]["end_date"] == "2026-06-22"
    assert payload["daily_metrics"] == [
        {
            "date": "2026-06-22",
            "steps": 1234.0,
            "sleep_duration_h": 7.17,
            "resting_hr": 58.0,
            "workout_count": 1,
            "workout_duration_min": 42.0,
            "workout_energy_kcal": 420.0,
            "workout_distance_km": 6.2,
        }
    ]
    assert payload["data_quality"]["authorization_status"] == "partial"
    assert payload["data_quality"]["partial_authorization"] is True
    assert payload["data_quality"]["observed_days"] == 1
    assert payload["data_quality"]["missing_days"] == 6
    assert payload["data_quality"]["low_confidence_reasons"] == [
        "missing hrv_ms",
        "missing days in period",
    ]
    assert payload["insights"] == []
    assert payload["recent_workouts"][0]["type"] == "running"
    serialized = json.dumps(payload, sort_keys=True).lower()
    for forbidden in ["external_uuid", "sample_steps_001", "sleep_001", "raw_sample_dump"]:
        assert forbidden not in serialized

    audit_rows = fetch_all(
        config.db_path,
        """
        SELECT actor, action, resource_type, scope_json, metadata_json
        FROM audit_log
        """,
    )
    assert len(audit_rows) == 1
    assert audit_rows[0][:3] == ("openclaw", "context.query", "openclaw_context")
    assert json.loads(audit_rows[0][3]) == {
        "query_scope": {
            "scope": "summary",
            "purpose": "interactive_context",
            "metric": "core_metrics",
            "granularity": "daily",
            "days": 7,
        },
        "date_range": {"start_date": "2026-06-16", "end_date": "2026-06-22"},
    }
    assert "sample_steps_001" not in audit_rows[0][4]


def test_context_marks_missing_days_as_low_confidence(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-complete-day-with-missing-window-day"
    payload["samples"].append(
        {
            "external_uuid": "sample-hrv-complete-day",
            "metric_type": "hrv_ms",
            "original_type": "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
            "operation": "upsert",
            "value": 40,
            "unit": "ms",
            "start_time": "2026-06-22T06:10:00+08:00",
            "end_time": "2026-06-22T06:15:00+08:00",
        }
    )
    IngestRepository(config.db_path).ingest_batch(payload)

    response = get_context(client, query="days=2")

    assert response.status_code == 200
    data_quality = response.json()["data_quality"]
    assert data_quality["authorization_status"] == "complete"
    assert data_quality["partial_authorization"] is False
    assert data_quality["observed_days"] == 1
    assert data_quality["missing_days"] == 1
    assert data_quality["low_confidence_reasons"] == ["missing days in period"]


def test_weekly_summary_marks_sparse_period_without_changing_authorization(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    payload = load_fixture()
    payload["batch_id"] = "batch-complete-day-with-sparse-week"
    payload["samples"].append(
        {
            "external_uuid": "sample-hrv-complete-sparse-week",
            "metric_type": "hrv_ms",
            "original_type": "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
            "operation": "upsert",
            "value": 40,
            "unit": "ms",
            "start_time": "2026-06-22T06:10:00+08:00",
            "end_time": "2026-06-22T06:15:00+08:00",
        }
    )
    IngestRepository(config.db_path).ingest_batch(payload)
    repository = SummaryRepository(config.db_path, config.inbox_dir)

    weekly = repository.rebuild_weekly_summary(
        "2026-W26",
        now="2026-06-23T00:00:00+00:00",
    )
    repository.build_context(days=7, now="2026-06-23T00:00:00+00:00")

    assert weekly["data_quality"] == {
        "authorization_status": "complete",
        "partial_authorization": False,
        "observed_days": 1,
        "missing_days": 6,
        "low_confidence_reasons": ["missing days in period"],
    }
    weekly_file = config.inbox_dir / "weekly" / "2026-W26.md"
    assert weekly_file.read_text().count("missing days in period") == 1


def test_openclaw_context_includes_available_hrv_metric(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-with-hrv"
    payload["samples"].append(
        {
            "external_uuid": "sample-hrv-001",
            "metric_type": "hrv_ms",
            "original_type": "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
            "operation": "upsert",
            "value": 42,
            "unit": "ms",
            "start_time": "2026-06-22T06:10:00+08:00",
            "end_time": "2026-06-22T06:15:00+08:00",
            "source_name": "Apple Watch",
            "source_device": "Apple Watch",
        }
    )
    IngestRepository(config.db_path).ingest_batch(payload)

    response = get_context(client, query="days=1")

    assert response.status_code == 200
    body = response.json()
    assert body["daily_metrics"][0]["hrv_ms"] == 42.0
    assert "missing hrv_ms" not in body["data_quality"]["low_confidence_reasons"]


def test_daily_summary_includes_activity_samples_without_steps(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-activity-only"
    payload["samples"] = [
        {
            "external_uuid": "sample-active-energy-001",
            "metric_type": "active_energy_kcal",
            "original_type": "HKQuantityTypeIdentifierActiveEnergyBurned",
            "operation": "upsert",
            "value": 210,
            "unit": "kcal",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T08:00:00+08:00",
        },
        {
            "external_uuid": "sample-exercise-minutes-001",
            "metric_type": "exercise_minutes",
            "original_type": "HKQuantityTypeIdentifierAppleExerciseTime",
            "operation": "upsert",
            "value": 30,
            "unit": "min",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T08:00:00+08:00",
        },
        {
            "external_uuid": "sample-distance-001",
            "metric_type": "walking_running_distance_m",
            "original_type": "HKQuantityTypeIdentifierDistanceWalkingRunning",
            "operation": "upsert",
            "value": 2500,
            "unit": "m",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T08:00:00+08:00",
        },
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []
    IngestRepository(config.db_path).ingest_batch(payload)

    response = get_context(client, query="days=1")

    assert response.status_code == 200
    body = response.json()
    assert body["data_quality"]["observed_days"] == 1
    assert body["daily_metrics"] == [
        {
            "date": "2026-06-22",
            "active_energy_kcal": 210.0,
            "exercise_minutes": 30.0,
            "walking_running_distance_km": 2.5,
        }
    ]
    assert "no health data in period" not in body["data_quality"]["low_confidence_reasons"]


def test_context_includes_remaining_core_sample_metrics(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-remaining-core-metrics"
    payload["samples"] = [
        {
            "external_uuid": "sample-stand-hours-001",
            "metric_type": "stand_hours",
            "original_type": "HKQuantityTypeIdentifierAppleStandTime",
            "operation": "upsert",
            "value": 2,
            "unit": "h",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T09:00:00+08:00",
        },
        {
            "external_uuid": "sample-heart-rate-001",
            "metric_type": "heart_rate_bpm",
            "original_type": "HKQuantityTypeIdentifierHeartRate",
            "operation": "upsert",
            "value": 80,
            "unit": "bpm",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T07:01:00+08:00",
        },
        {
            "external_uuid": "sample-walking-hr-001",
            "metric_type": "walking_heart_rate_avg_bpm",
            "original_type": "HKQuantityTypeIdentifierWalkingHeartRateAverage",
            "operation": "upsert",
            "value": 92,
            "unit": "bpm",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T08:00:00+08:00",
        },
        {
            "external_uuid": "sample-vo2-001",
            "metric_type": "vo2_max_ml_kg_min",
            "original_type": "HKQuantityTypeIdentifierVO2Max",
            "operation": "upsert",
            "value": 38,
            "unit": "ml/kg/min",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T07:10:00+08:00",
        },
        {
            "external_uuid": "sample-body-mass-001",
            "metric_type": "body_mass_kg",
            "original_type": "HKQuantityTypeIdentifierBodyMass",
            "operation": "upsert",
            "value": 72,
            "unit": "kg",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T07:01:00+08:00",
        },
        {
            "external_uuid": "sample-bmi-001",
            "metric_type": "bmi",
            "original_type": "HKQuantityTypeIdentifierBodyMassIndex",
            "operation": "upsert",
            "value": 22.5,
            "unit": "count",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T07:01:00+08:00",
        },
        {
            "external_uuid": "sample-body-fat-001",
            "metric_type": "body_fat_percentage",
            "original_type": "HKQuantityTypeIdentifierBodyFatPercentage",
            "operation": "upsert",
            "value": 18,
            "unit": "%",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T07:01:00+08:00",
        },
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []
    IngestRepository(config.db_path).ingest_batch(payload)

    response = get_context(client, query="days=1")

    assert response.status_code == 200
    body = response.json()
    assert body["data_quality"]["observed_days"] == 1
    assert body["daily_metrics"] == [
        {
            "date": "2026-06-22",
            "stand_hours": 2.0,
            "heart_rate_avg_bpm": 80.0,
            "walking_heart_rate_avg_bpm": 92.0,
            "vo2_max_ml_kg_min": 38.0,
            "body_mass_kg": 72.0,
            "bmi": 22.5,
            "body_fat_percentage": 18.0,
        }
    ]
    assert "no health data in period" not in body["data_quality"]["low_confidence_reasons"]

def test_weekly_summary_totals_include_activity_samples_without_steps(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    payload = load_fixture()
    payload["batch_id"] = "batch-weekly-activity-only"
    payload["samples"] = [
        {
            "external_uuid": "sample-weekly-active-energy-001",
            "metric_type": "active_energy_kcal",
            "original_type": "HKQuantityTypeIdentifierActiveEnergyBurned",
            "operation": "upsert",
            "value": 210,
            "unit": "kcal",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T08:00:00+08:00",
        },
        {
            "external_uuid": "sample-weekly-exercise-minutes-001",
            "metric_type": "exercise_minutes",
            "original_type": "HKQuantityTypeIdentifierAppleExerciseTime",
            "operation": "upsert",
            "value": 30,
            "unit": "min",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T08:00:00+08:00",
        },
        {
            "external_uuid": "sample-weekly-distance-001",
            "metric_type": "walking_running_distance_m",
            "original_type": "HKQuantityTypeIdentifierDistanceWalkingRunning",
            "operation": "upsert",
            "value": 2500,
            "unit": "m",
            "start_time": "2026-06-22T07:00:00+08:00",
            "end_time": "2026-06-22T08:00:00+08:00",
        },
    ]
    payload["workouts"] = []
    payload["sleep_segments"] = []
    IngestRepository(config.db_path).ingest_batch(payload)
    repository = SummaryRepository(config.db_path, config.inbox_dir)

    weekly = repository.rebuild_weekly_summary(
        "2026-W26",
        now="2026-06-23T00:00:00+00:00",
    )

    assert weekly["summary"]["totals"] == {
        "active_energy_kcal": 210.0,
        "exercise_minutes": 30.0,
        "walking_running_distance_km": 2.5,
    }


def test_file_inbox_outputs_are_rebuilt_without_sensitive_fields(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    ingest_fixture(config)

    response = get_context(client)

    assert response.status_code == 200
    latest = config.inbox_dir / "latest-health-context.json"
    daily = config.inbox_dir / "daily" / "2026-06-22.md"
    weekly = config.inbox_dir / "weekly" / "2026-W26.md"
    assert latest.is_file()
    assert daily.is_file()
    assert weekly.is_file()
    latest_payload = json.loads(latest.read_text())
    assert latest_payload["daily_metrics"][0]["date"] == "2026-06-22"
    for text in [latest.read_text(), daily.read_text(), weekly.read_text()]:
        assert "sample_steps_001" not in text
        assert "external_uuid" not in text
        assert "raw_sample_dump" not in text
    assert "# Daily Health Summary - 2026-06-22" in daily.read_text()
    assert "# Weekly Health Summary - 2026-W26" in weekly.read_text()


def test_partial_authorization_reports_low_confidence_reasons(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-partial-authorization"
    payload["samples"] = [payload["samples"][0]]
    payload["workouts"] = []
    payload["sleep_segments"] = []
    IngestRepository(config.db_path).ingest_batch(payload)

    response = get_context(client, query="days=1")

    assert response.status_code == 200
    data_quality = response.json()["data_quality"]
    assert data_quality["authorization_status"] == "partial"
    assert data_quality["partial_authorization"] is True
    assert data_quality["low_confidence_reasons"] == [
        "missing sleep_duration_h",
        "missing resting_hr",
        "missing hrv_ms",
        "missing workouts",
    ]


def test_missing_steps_marks_partial_authorization(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-missing-steps-only"
    payload["samples"] = [
        sample for sample in payload["samples"] if sample["metric_type"] != "steps"
    ]
    payload["samples"].append(
        {
            "external_uuid": "sample-hrv-missing-steps-test",
            "metric_type": "hrv_ms",
            "original_type": "HKQuantityTypeIdentifierHeartRateVariabilitySDNN",
            "operation": "upsert",
            "value": 40,
            "unit": "ms",
            "start_time": "2026-06-22T06:10:00+08:00",
            "end_time": "2026-06-22T06:15:00+08:00",
        }
    )
    IngestRepository(config.db_path).ingest_batch(payload)

    response = get_context(client, query="days=1")

    assert response.status_code == 200
    data_quality = response.json()["data_quality"]
    assert data_quality["authorization_status"] == "partial"
    assert data_quality["partial_authorization"] is True
    assert data_quality["low_confidence_reasons"] == ["missing steps"]


def test_context_rebuilds_after_delayed_sleep_correction(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    first = load_fixture()
    first["batch_id"] = "batch-sleep-short"
    first["samples"] = []
    first["workouts"] = []
    first["sleep_segments"] = [
        dict(
            first["sleep_segments"][0],
            external_uuid="sleep-delayed-correction",
            start_time="2026-06-21T23:40:00+08:00",
            end_time="2026-06-22T05:40:00+08:00",
        )
    ]
    second = load_fixture()
    second["batch_id"] = "batch-sleep-corrected"
    second["samples"] = []
    second["workouts"] = []
    second["sleep_segments"] = [
        dict(
            first["sleep_segments"][0],
            start_time="2026-06-21T23:40:00+08:00",
            end_time="2026-06-22T07:40:00+08:00",
        )
    ]

    IngestRepository(config.db_path).ingest_batch(first)
    initial = get_context(client, query="days=1").json()
    IngestRepository(config.db_path).ingest_batch(second)
    corrected = get_context(client, query="days=1").json()

    assert initial["daily_metrics"][0]["sleep_duration_h"] == 6.0
    assert corrected["daily_metrics"][0]["sleep_duration_h"] == 8.0


def test_sleep_duration_excludes_in_bed_and_merges_true_sleep_stages(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    payload = load_fixture()
    payload["batch_id"] = "batch-sleep-stages-with-in-bed"
    payload["samples"] = []
    payload["workouts"] = []
    payload["sleep_segments"] = [
        {
            "external_uuid": "sleep-in-bed",
            "stage": "in_bed",
            "operation": "upsert",
            "start_time": "2026-06-21T23:00:00+08:00",
            "end_time": "2026-06-22T07:00:00+08:00",
            "source_name": "Apple Watch",
        },
        {
            "external_uuid": "sleep-core",
            "stage": "core",
            "operation": "upsert",
            "start_time": "2026-06-21T23:30:00+08:00",
            "end_time": "2026-06-22T02:30:00+08:00",
            "source_name": "Apple Watch",
        },
        {
            "external_uuid": "sleep-deep",
            "stage": "deep",
            "operation": "upsert",
            "start_time": "2026-06-22T02:00:00+08:00",
            "end_time": "2026-06-22T04:00:00+08:00",
            "source_name": "Apple Watch",
        },
        {
            "external_uuid": "sleep-awake",
            "stage": "awake",
            "operation": "upsert",
            "start_time": "2026-06-22T04:00:00+08:00",
            "end_time": "2026-06-22T04:30:00+08:00",
            "source_name": "Apple Watch",
        },
        {
            "external_uuid": "sleep-rem",
            "stage": "rem",
            "operation": "upsert",
            "start_time": "2026-06-22T04:30:00+08:00",
            "end_time": "2026-06-22T06:00:00+08:00",
            "source_name": "Apple Watch",
        },
    ]
    IngestRepository(config.db_path).ingest_batch(payload)
    repository = SummaryRepository(config.db_path, config.inbox_dir)

    daily = repository.rebuild_daily_summary("2026-06-22")

    assert daily["summary"]["metrics"]["sleep_duration_h"] == 6.0


def test_ingest_scheduled_rebuild_refreshes_inbox_after_workout_correction(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    first = load_fixture()
    first["batch_id"] = "batch-workout-short"
    first["samples"] = []
    first["sleep_segments"] = []
    first["workouts"] = [
        dict(
            first["workouts"][0],
            external_uuid="workout-delayed-correction",
            duration_sec=2520,
        )
    ]
    second = load_fixture()
    second["batch_id"] = "batch-workout-corrected"
    second["samples"] = []
    second["sleep_segments"] = []
    second["workouts"] = [
        dict(
            first["workouts"][0],
            duration_sec=3600,
        )
    ]

    assert post_ingest(client, first, timestamp=NOW).status_code == 202
    latest = config.inbox_dir / "latest-health-context.json"
    assert latest.is_file()
    assert json.loads(latest.read_text())["daily_metrics"][0]["workout_duration_min"] == 42.0

    assert post_ingest(client, second, timestamp=NOW + 1).status_code == 202

    refreshed = json.loads(latest.read_text())
    assert refreshed["daily_metrics"][0]["workout_duration_min"] == 60.0


def test_ingest_rebuild_refreshes_affected_files_outside_latest_context_window(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    old = load_fixture()
    old["batch_id"] = "batch-old-workout-short"
    old["samples"] = []
    old["sleep_segments"] = []
    old["workouts"] = [
        dict(
            old["workouts"][0],
            external_uuid="old-workout-delayed-correction",
            duration_sec=2520,
        )
    ]
    newer = load_fixture()
    newer["batch_id"] = "batch-newer-observed-date"
    newer["sent_at"] = "2026-07-09T08:10:00+08:00"
    newer["samples"] = [
        dict(
            newer["samples"][0],
            external_uuid="sample-steps-2026-07-09",
            start_time="2026-07-09T07:00:00+08:00",
            end_time="2026-07-09T08:00:00+08:00",
        )
    ]
    newer["workouts"] = []
    newer["sleep_segments"] = []
    corrected = load_fixture()
    corrected["batch_id"] = "batch-old-workout-corrected"
    corrected["samples"] = []
    corrected["sleep_segments"] = []
    corrected["workouts"] = [
        dict(
            old["workouts"][0],
            duration_sec=3600,
        )
    ]

    assert post_ingest(client, old, timestamp=NOW).status_code == 202
    assert post_ingest(client, newer, timestamp=NOW + 1).status_code == 202
    daily = config.inbox_dir / "daily" / "2026-06-22.md"
    weekly = config.inbox_dir / "weekly" / "2026-W26.md"
    assert "workout_duration_min: 42.0" in daily.read_text()

    assert post_ingest(client, corrected, timestamp=NOW + 2).status_code == 202

    assert "workout_duration_min: 60.0" in daily.read_text()
    assert "workout_duration_min: 60.0" in weekly.read_text()


def test_ingest_stays_accepted_when_summary_rebuild_fails(tmp_path):
    config = make_config(tmp_path)
    config.inbox_dir.write_text("not a directory", encoding="utf-8")
    client = TestClient(create_app(config), raise_server_exceptions=False)
    payload = load_fixture()

    first = post_ingest(client, payload, timestamp=NOW)
    retry = post_ingest(client, payload, timestamp=NOW + 1)
    config.inbox_dir.unlink()
    recovered = post_ingest(client, payload, timestamp=NOW + 2)

    assert first.status_code == 202
    assert retry.status_code == 202
    assert recovered.status_code == 202
    assert first.json()["status"] == "accepted"
    assert retry.json()["status"] == "accepted"
    assert (config.inbox_dir / "latest-health-context.json").is_file()
    assert (config.inbox_dir / "daily" / "2026-06-22.md").is_file()
    assert fetch_all(
        config.db_path,
        "SELECT status FROM ingest_batches WHERE id = ?",
        (payload["batch_id"],),
    ) == [("accepted",)]


def test_openclaw_context_audits_failed_result_after_inbox_failure(tmp_path):
    config = make_config(tmp_path)
    app = create_app(config)
    ingest_fixture(config)
    config.inbox_dir.write_text("not a directory", encoding="utf-8")
    client = TestClient(app, raise_server_exceptions=False)

    response = get_context(client)

    assert response.status_code == 500
    audit_rows = fetch_all(
        config.db_path,
        """
        SELECT metadata_json FROM audit_log
        WHERE actor = 'openclaw' AND action = 'context.query'
        """,
    )
    assert len(audit_rows) == 1
    metadata = json.loads(audit_rows[0][0])
    assert metadata["authorization_status"] == "failed"
    assert metadata["failure_reason"] == "context-build-failed"
    assert "not a directory" not in json.dumps(metadata)


def test_openclaw_context_requires_read_only_token(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    ingest_fixture(config)

    missing = client.get("/api/v1/openclaw/context?days=7")
    invalid = get_context(client, token="wrong-token")
    malformed = get_context(client, query="days=abc")
    valid = get_context(client)

    assert missing.status_code == 401
    assert invalid.status_code == 401
    assert malformed.status_code == 400
    assert valid.status_code == 200
    audit_rows = fetch_all(
        config.db_path,
        """
        SELECT metadata_json FROM audit_log
        WHERE actor = 'openclaw' AND action = 'context.query'
        ORDER BY created_at
        """,
    )
    assert [
        json.loads(row[0])["authorization_status"]
        for row in audit_rows
    ] == ["denied", "denied", "rejected", "success"]


def test_recent_workout_omits_unknown_optional_values(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-workout-unknown-optionals"
    payload["samples"] = []
    payload["sleep_segments"] = []
    payload["workouts"] = [
        {
            "external_uuid": "workout-unknown-optionals",
            "workout_type": "running",
            "operation": "upsert",
            "start_time": "2026-06-22T18:00:00+08:00",
            "end_time": "2026-06-22T18:42:00+08:00",
        }
    ]
    assert post_ingest(client, payload, timestamp=NOW).status_code == 202

    workout = get_context(client, query="days=1").json()["recent_workouts"][0]

    assert workout == {"date": "2026-06-22", "type": "running"}


def test_context_id_is_stable_across_generation_timestamps(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    ingest_fixture(config)
    repository = SummaryRepository(config.db_path, config.inbox_dir)

    first = repository.build_context(
        days=7, now="2026-06-22T01:00:00+00:00", write_files=False
    )
    second = repository.build_context(
        days=7, now="2026-06-22T02:00:00+00:00", write_files=False
    )

    assert first["generated_at"] != second["generated_at"]
    assert first["context_id"] == second["context_id"]
