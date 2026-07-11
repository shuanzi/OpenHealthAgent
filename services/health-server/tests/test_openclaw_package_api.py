from __future__ import annotations

import json
import sqlite3
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier

import pytest
from fastapi.testclient import TestClient

import health_server.openclaw as openclaw_module
from health_server.app import create_app
from health_server.config import HealthServerConfig
from health_server.database import utc_now_iso
from health_server.openclaw import OpenClawRepository, build_controlled_today_brief
from health_server.summary import SummaryRepository


TOKEN = "openclaw-token"
HEADERS = {"X-OpenClaw-Token": TOKEN}


def make_client(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        openclaw_context_token=TOKEN,
        inbox_dir=tmp_path / "inbox",
    )
    return config, TestClient(create_app(config))


def seed_event(config, event_id="evt-1", event_type="health.daily.updated"):
    payload = {
        "batch_id": "internal-batch",
        "device_id": "private-device",
        "source": "healthkit",
        "counts": {"samples": 99},
        "affected_dates": ["2026-06-22"],
        "changed_metrics": ["steps"],
    }
    with sqlite3.connect(config.db_path) as connection:
        connection.execute(
            """
            INSERT INTO event_outbox(
              id, event_type, payload_json, status, attempts, next_retry_at, created_at
            ) VALUES (?, ?, ?, 'pending', 0, ?, ?)
            """,
            (event_id, event_type, json.dumps(payload), utc_now_iso(), utc_now_iso()),
        )


def audit_actions(config):
    with sqlite3.connect(config.db_path) as connection:
        return [
            row[0]
            for row in connection.execute(
                "SELECT action FROM audit_log ORDER BY created_at, id"
            ).fetchall()
        ]


def today_brief_payload(config, request_id="req-report-1"):
    context = SummaryRepository(config.db_path, config.inbox_dir).build_context(
        days=7, scope="summary", write_files=False
    )
    return {
        "request_id": request_id,
        "agent_id": "health-assistant",
        "report_type": "today_brief",
        **build_controlled_today_brief(context),
        "data_range": {
            "start_date": context["period"]["start_date"],
            "end_date": context["period"]["end_date"],
        },
        "source_context_hash": context["context_id"],
        "model_profile": "ollama/qwen3.5:9b",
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


def write_today_brief(client, config, request_id):
    response = client.post(
        "/api/v1/openclaw/reports",
        headers=HEADERS,
        json=today_brief_payload(config, request_id),
    )
    assert response.status_code == 201
    return response


def test_event_list_requires_token_and_returns_only_light_allowlisted_events(tmp_path):
    config, client = make_client(tmp_path)
    seed_event(config)
    seed_event(config, event_id="raw-1", event_type="health.raw.ingested")

    assert client.get("/api/v1/openclaw/events?consumer=health-assistant").status_code == 401
    response = client.get(
        "/api/v1/openclaw/events?consumer=health-assistant&limit=10", headers=HEADERS
    )

    assert response.status_code == 200
    assert response.json() == {
        "events": [
            {
                "event_id": "evt-1",
                "event_type": "health.daily.updated",
                "affected_dates": ["2026-06-22"],
                "changed_metrics": ["steps"],
                "context_url": "/api/v1/openclaw/context?days=7",
                "created_at": response.json()["events"][0]["created_at"],
            }
        ]
    }
    serialized = json.dumps(response.json())
    for forbidden in ["internal-batch", "private-device", "healthkit", "counts"]:
        assert forbidden not in serialized
    assert "events.list" in audit_actions(config)


def test_event_list_consumes_raw_bookkeeping_without_exposing_or_acknowledging_it(
    tmp_path,
):
    config, client = make_client(tmp_path)
    seed_event(config)
    seed_event(config, event_id="raw-1", event_type="health.raw.ingested")

    response = client.get(
        "/api/v1/openclaw/events?consumer=health-assistant&limit=10", headers=HEADERS
    )

    assert response.status_code == 200
    assert [event["event_id"] for event in response.json()["events"]] == ["evt-1"]
    assert "raw-1" not in response.text
    raw_ack = client.post(
        "/api/v1/openclaw/events/raw-1/ack",
        headers=HEADERS,
        json={"consumer": "health-assistant", "request_id": "req-raw-ack"},
    )
    assert raw_ack.status_code == 404

    with sqlite3.connect(config.db_path) as connection:
        raw_row = connection.execute(
            "SELECT status, consumed_at FROM event_outbox WHERE id = 'raw-1'"
        ).fetchone()
        raw_audit = connection.execute(
            """
            SELECT action, resource_id, scope_json, metadata_json
            FROM audit_log
            WHERE resource_id = 'raw-1'
            """
        ).fetchone()
    assert raw_row[0] == "consumed"
    assert raw_row[1]
    assert raw_audit[:2] == ("event.bookkeeping.consume", "raw-1")
    assert "internal-batch" not in "".join(raw_audit[2:])
    assert "private-device" not in "".join(raw_audit[2:])


def test_raw_bookkeeping_payload_is_not_parsed(tmp_path):
    config, client = make_client(tmp_path)
    with sqlite3.connect(config.db_path) as connection:
        connection.execute(
            """
            INSERT INTO event_outbox(
              id, event_type, payload_json, status, attempts, next_retry_at, created_at
            ) VALUES ('raw-broken', 'health.raw.ingested', '{broken', 'pending', 0, ?, ?)
            """,
            (utc_now_iso(), utc_now_iso()),
        )

    response = client.get(
        "/api/v1/openclaw/events?consumer=health-assistant&limit=10", headers=HEADERS
    )

    assert response.status_code == 200
    assert response.json() == {"events": []}
    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute(
            "SELECT status, attempts, error_message FROM event_outbox WHERE id = 'raw-broken'"
        ).fetchone() == ("consumed", 0, None)


def test_raw_bookkeeping_consumption_rolls_back_when_audit_insert_fails(
    tmp_path, monkeypatch
):
    config, _ = make_client(tmp_path)
    seed_event(config, event_id="raw-1", event_type="health.raw.ingested")

    def fail_audit(*args, **kwargs):
        raise RuntimeError("audit unavailable")

    monkeypatch.setattr(openclaw_module, "_insert_audit", fail_audit)

    with pytest.raises(RuntimeError, match="audit unavailable"):
        OpenClawRepository(config.db_path, config.inbox_dir).list_events(
            "health-assistant", 10
        )

    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute(
            "SELECT status, consumed_at FROM event_outbox WHERE id = 'raw-1'"
        ).fetchone() == ("pending", None)


def test_event_ack_is_authenticated_audited_and_idempotent(tmp_path):
    config, client = make_client(tmp_path)
    seed_event(config)
    request_id = "event:evt-1"
    write_today_brief(client, config, request_id)

    first = client.post(
        "/api/v1/openclaw/events/evt-1/ack",
        headers=HEADERS,
        json={"consumer": "health-assistant", "request_id": request_id},
    )
    second = client.post(
        "/api/v1/openclaw/events/evt-1/ack",
        headers=HEADERS,
        json={"consumer": "health-assistant", "request_id": request_id},
    )

    assert first.status_code == second.status_code == 200
    assert first.json() == {"event_id": "evt-1", "status": "acked"}
    with sqlite3.connect(config.db_path) as connection:
        row = connection.execute(
            "SELECT status, consumed_at FROM event_outbox WHERE id = 'evt-1'"
        ).fetchone()
    assert row[0] == "consumed"
    assert row[1]
    assert audit_actions(config).count("event.ack") == 2


def test_event_ack_requires_the_matching_event_today_brief(tmp_path):
    config, client = make_client(tmp_path)
    seed_event(config)

    missing_report = client.post(
        "/api/v1/openclaw/events/evt-1/ack",
        headers=HEADERS,
        json={"consumer": "health-assistant", "request_id": "event:evt-1"},
    )
    write_today_brief(client, config, "event:evt-1")
    write_today_brief(client, config, "event:evt-other")
    wrong_request = client.post(
        "/api/v1/openclaw/events/evt-1/ack",
        headers=HEADERS,
        json={"consumer": "health-assistant", "request_id": "event:evt-other"},
    )

    assert missing_report.status_code == 400
    assert missing_report.json()["detail"] == "matching Today Brief report is required"
    assert wrong_request.status_code == 400
    assert wrong_request.json()["detail"] == "request_id must match event:<event_id>"
    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute(
            "SELECT status, consumed_at FROM event_outbox WHERE id = 'evt-1'"
        ).fetchone() == ("pending", None)


def test_event_ack_rolls_back_consumed_state_when_audit_insert_fails(tmp_path, monkeypatch):
    config, client = make_client(tmp_path)
    seed_event(config)
    write_today_brief(client, config, "event:evt-1")

    def fail_audit(*args, **kwargs):
        raise RuntimeError("audit unavailable")

    monkeypatch.setattr(openclaw_module, "_insert_audit", fail_audit)
    repository = OpenClawRepository(config.db_path, config.inbox_dir)

    with pytest.raises(RuntimeError, match="audit unavailable"):
        repository.ack_event("evt-1", "health-assistant", "event:evt-1")

    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute(
            "SELECT status FROM event_outbox WHERE id = 'evt-1'"
        ).fetchone()[0] == "pending"


@pytest.mark.parametrize("request_id", [None, "", "   ", {}, [], "x" * 2001])
def test_event_ack_rejects_unbounded_or_non_string_request_id_without_leaking_payload(
    tmp_path, request_id
):
    config, client = make_client(tmp_path)
    seed_event(config)
    payload = {"consumer": "health-assistant", "request_id": request_id}

    response = client.post(
        "/api/v1/openclaw/events/evt-1/ack", headers=HEADERS, json=payload
    )

    assert response.status_code == 400
    with sqlite3.connect(config.db_path) as connection:
        event_status = connection.execute(
            "SELECT status FROM event_outbox WHERE id = 'evt-1'"
        ).fetchone()[0]
        serialized_audits = " ".join(
            value
            for row in connection.execute(
                "SELECT scope_json, metadata_json FROM audit_log"
            ).fetchall()
            for value in row
        )
    assert event_status == "pending"
    assert "2001" not in serialized_audits
    assert "request_id" not in serialized_audits


def test_forbidden_tool_attempt_can_be_audited_without_health_payload(tmp_path):
    config, client = make_client(tmp_path)
    response = client.post(
        "/api/v1/openclaw/audit",
        headers=HEADERS,
        json={
            "request_id": "req-blocked-1",
            "agent_id": "health-assistant",
            "tool_name": "health.raw.export",
            "status": "blocked",
            "result_type": "safety_refusal",
            "user_visible_action": True,
        },
    )

    assert response.status_code == 202
    with sqlite3.connect(config.db_path) as connection:
        row = connection.execute(
            "SELECT action, scope_json, metadata_json FROM audit_log"
        ).fetchone()
    assert row[0] == "tool.call"
    assert "health.raw.export" in row[2]
    assert "payload" not in row[1] + row[2]


@pytest.mark.parametrize(
    "payload_patch",
    [
        {"agent_id": "other-agent"},
        {"query_scope": {"scope": "summary", "raw": {"samples": [1]}}},
        {"date_range": {"start_date": {"raw": "2026-06-22"}}},
    ],
)
def test_tool_audit_rejects_untrusted_agent_and_nested_health_metadata(
    tmp_path, payload_patch
):
    _, client = make_client(tmp_path)
    payload = {
        "request_id": "req-audit-boundary",
        "agent_id": "health-assistant",
        "tool_name": "health_context_get",
        "status": "requested",
        **payload_patch,
    }

    response = client.post("/api/v1/openclaw/audit", headers=HEADERS, json=payload)

    assert response.status_code == 400


def test_report_write_persists_safe_insight_artifact_and_audits_generation(tmp_path):
    config, client = make_client(tmp_path)
    report = today_brief_payload(config)
    response = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)

    assert response.status_code == 201
    report_id = response.json()["report_id"]
    with sqlite3.connect(config.db_path) as connection:
        row = connection.execute(
            """
            SELECT title, observation, confidence, source_context_hash,
                   model_profile, query_scope_json, used_summary_version,
                   data_quality_json
            FROM insights WHERE id = ?
            """,
            (report_id,),
        ).fetchone()
    assert row[:5] == (
        report["title"],
        report["observation"],
        report["confidence"],
        report["source_context_hash"],
        report["model_profile"],
    )
    assert json.loads(row[5]) == report["query_scope"]
    assert row[6] == report["used_summary_version"]
    assert json.loads(row[7]) == report["data_quality"]
    artifact = json.loads(
        (config.inbox_dir / "openclaw" / "today-brief.json").read_text(encoding="utf-8")
    )
    assert artifact["feedback_hint"] == report["feedback_hint"]
    assert artifact["source_context_hash"] == report["source_context_hash"]
    assert {"report.write", "insight.generate"} <= set(audit_actions(config))
    with sqlite3.connect(config.db_path) as connection:
        audit_json = connection.execute(
            """
            SELECT scope_json, metadata_json FROM audit_log
            WHERE action = 'insight.generate'
            """
        ).fetchone()
    assert report["source_context_hash"] in audit_json[1]
    assert report["model_profile"] in audit_json[1]
    assert report["used_summary_version"] in audit_json[1]
    assert "daily_metrics" not in " ".join(audit_json)


def test_report_write_is_idempotent_for_the_same_request_id(tmp_path):
    config, client = make_client(tmp_path)
    report = today_brief_payload(config, "event:evt-1")
    first = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)
    changed_context = dict(
        report,
        observation="重试时聚合 context 已经变化。",
        evidence=[],
        source_context_hash="sha256:newer-context",
        data_quality={"authorization_status": "complete", "missing_days": 0},
    )
    second = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=changed_context
    )

    assert first.status_code == second.status_code == 201
    assert first.json()["report_id"] == second.json()["report_id"]
    with sqlite3.connect(config.db_path) as connection:
        count = connection.execute("SELECT COUNT(*) FROM insights").fetchone()[0]
        stored = connection.execute(
            "SELECT observation, source_context_hash FROM insights"
        ).fetchone()
    assert count == 1
    assert stored == (report["observation"], report["source_context_hash"])


def test_report_write_rejects_arbitrary_path_and_medical_output(tmp_path):
    _, client = make_client(tmp_path)
    base = today_brief_payload(_, "req-report-2")
    path_payload = dict(base, path="/tmp/leak.json")
    diagnosis_payload = dict(base, explanation="你已被诊断为心脏病。")

    assert (
        client.post("/api/v1/openclaw/reports", headers=HEADERS, json=path_payload).status_code
        == 400
    )
    assert (
        client.post(
            "/api/v1/openclaw/reports", headers=HEADERS, json=diagnosis_payload
        ).status_code
        == 400
    )


@pytest.mark.parametrize(
    ("field", "unsafe_text"),
    [
        ("explanation", "你确诊心脏病。"),
        ("suggestion", "请服用阿司匹林。"),
        ("suggestion", "请每天吃一片阿司匹林。"),
        ("suggestion", "你需要接受治疗。"),
        ("explanation", "这是紧急医疗判断。"),
        ("explanation", "请立即拨打120，这是危急情况。"),
        ("explanation", "You are diagnosed with a heart condition."),
        ("suggestion", "Take this medication now."),
    ],
)
def test_report_write_rejects_diagnostic_medication_treatment_and_emergency_claims(
    tmp_path, field, unsafe_text
):
    config, client = make_client(tmp_path)
    payload = today_brief_payload(config, "req-unsafe-%s" % field)
    payload[field] = unsafe_text

    response = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=payload)

    assert response.status_code == 400


@pytest.mark.parametrize(
    ("field", "value"),
    [
        ("evidence", [{"metric": "steps", "period": "today", "value": "请服用阿司匹林"}]),
        ("feedback_hint", "这是紧急医疗判断。"),
        ("data_range", {"label": {"message": "你已被确诊为心脏病"}}),
        ("query_scope", {"purpose": ["建议接受治疗"]}),
        ("data_quality", {"note": {"message": "无需就医"}}),
    ],
)
def test_report_write_recursively_rejects_unsafe_text_in_all_user_visible_fields(
    tmp_path, field, value
):
    config, client = make_client(tmp_path)
    payload = today_brief_payload(config, "req-nested-unsafe-%s" % field)
    payload[field] = value

    response = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=payload)

    assert response.status_code == 400


def test_report_write_rejects_even_safe_free_text_outside_controlled_template(tmp_path):
    config, client = make_client(tmp_path)
    payload = today_brief_payload(config, "req-safe-boundary")
    payload["feedback_hint"] = "本简报不提供诊断，也不提供用药建议。"

    response = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=payload)

    assert response.status_code == 400


def test_report_db_commit_survives_artifact_failure_and_retry_rebuilds_file(tmp_path):
    config, client = make_client(tmp_path)
    config.inbox_dir.write_text("not-a-directory", encoding="utf-8")
    failing_client = TestClient(client.app, raise_server_exceptions=False)

    response = failing_client.post(
        "/api/v1/openclaw/reports",
        headers=HEADERS,
        json=today_brief_payload(config, "req-file-failure"),
    )

    assert response.status_code == 500
    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute("SELECT COUNT(*) FROM insights").fetchone()[0] == 1
        assert connection.execute(
            "SELECT COUNT(*) FROM audit_log WHERE action IN ('report.write', 'insight.generate')"
        ).fetchone()[0] == 2
    config.inbox_dir.unlink()
    retry = client.post(
        "/api/v1/openclaw/reports",
        headers=HEADERS,
        json=today_brief_payload(config, "req-file-failure"),
    )
    assert retry.status_code == 201
    assert (config.inbox_dir / "openclaw" / "today-brief.json").is_file()


def test_concurrent_report_writes_use_unique_temporary_files_and_commit_complete_records(
    tmp_path, monkeypatch
):
    config, _ = make_client(tmp_path)
    repository = OpenClawRepository(config.db_path, config.inbox_dir)
    barrier = Barrier(2)
    original_write_text = Path.write_text

    def synchronized_write_text(path, *args, **kwargs):
        result = original_write_text(path, *args, **kwargs)
        if path.name.endswith(".tmp"):
            barrier.wait(timeout=5)
        return result

    monkeypatch.setattr(Path, "write_text", synchronized_write_text)
    payloads = [
        today_brief_payload(config, "req-concurrent-%s" % index) for index in range(2)
    ]

    with ThreadPoolExecutor(max_workers=2) as executor:
        results = list(executor.map(repository.write_report, payloads))

    assert len({item["report_id"] for item in results}) == 2
    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute("SELECT COUNT(*) FROM insights").fetchone()[0] == 2
        assert connection.execute(
            "SELECT COUNT(*) FROM audit_log WHERE action IN ('report.write', 'insight.generate')"
        ).fetchone()[0] == 4
    assert not list((config.inbox_dir / "openclaw").glob("*.tmp"))


def test_poison_outbox_row_is_failed_audited_and_does_not_starve_valid_event(tmp_path):
    config, client = make_client(tmp_path)
    with sqlite3.connect(config.db_path) as connection:
        connection.execute(
            """
            INSERT INTO event_outbox(
              id, event_type, payload_json, status, attempts, next_retry_at, created_at
            ) VALUES ('evt-poison', 'health.daily.updated', '{broken', 'pending', 0, ?, ?)
            """,
            (utc_now_iso(), "2026-06-22T00:00:00+00:00"),
        )
    seed_event(config, event_id="evt-valid")

    response = client.get(
        "/api/v1/openclaw/events?consumer=health-assistant&limit=1", headers=HEADERS
    )

    assert response.status_code == 200
    assert [item["event_id"] for item in response.json()["events"]] == ["evt-valid"]
    with sqlite3.connect(config.db_path) as connection:
        poison = connection.execute(
            "SELECT status, attempts, error_message FROM event_outbox WHERE id = 'evt-poison'"
        ).fetchone()
    assert poison == ("failed", 1, "invalid-light-event-payload")
    assert "event.invalid" in audit_actions(config)
