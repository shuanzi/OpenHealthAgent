from __future__ import annotations

import json
import logging
import os
import sqlite3
import stat
from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
from datetime import datetime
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
    return today_brief_payload_for_context(context, request_id)


def today_brief_payload_for_context(context, request_id):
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


def test_event_list_claims_with_visibility_lease_and_reclaims_after_expiry(tmp_path):
    config, _ = make_client(tmp_path)
    seed_event(config)
    repository = OpenClawRepository(config.db_path, config.inbox_dir)

    first = repository.list_events("health-assistant", 1)
    immediate = repository.list_events("health-assistant", 1)

    assert [event["event_id"] for event in first] == ["evt-1"]
    assert immediate == []
    with sqlite3.connect(config.db_path) as connection:
        first_claim = connection.execute(
            """
            SELECT status, attempts, next_retry_at, delivered_at, error_message
            FROM event_outbox WHERE id = 'evt-1'
            """
        ).fetchone()
        connection.execute(
            "UPDATE event_outbox SET next_retry_at = ? WHERE id = 'evt-1'",
            ("2000-01-01T00:00:00+00:00",),
        )

    reclaimed = repository.list_events("health-assistant", 1)

    assert [event["event_id"] for event in reclaimed] == ["evt-1"]
    assert first_claim[0] == "pending"
    assert first_claim[1] == 1
    assert first_claim[2]
    assert first_claim[3]
    assert first_claim[4] is None
    assert 59 <= (
        datetime.fromisoformat(first_claim[2])
        - datetime.fromisoformat(first_claim[3])
    ).total_seconds() <= 60
    with sqlite3.connect(config.db_path) as connection:
        second_claim = connection.execute(
            """
            SELECT status, attempts, next_retry_at, delivered_at, error_message
            FROM event_outbox WHERE id = 'evt-1'
            """
        ).fetchone()
    assert second_claim[0] == "pending"
    assert second_claim[1] == 2
    assert second_claim[2] > first_claim[2]
    assert second_claim[3] == first_claim[3]
    assert second_claim[4] is None


def test_concurrent_event_lists_claim_one_event_only_once(tmp_path):
    config, _ = make_client(tmp_path)
    seed_event(config)
    barrier = Barrier(2)

    def list_after_barrier():
        barrier.wait()
        return OpenClawRepository(config.db_path, config.inbox_dir).list_events(
            "health-assistant", 1
        )

    with ThreadPoolExecutor(max_workers=2) as executor:
        results = list(executor.map(lambda _: list_after_barrier(), range(2)))

    assert sum(len(result) for result in results) == 1
    assert [event["event_id"] for result in results for event in result] == ["evt-1"]
    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute(
            "SELECT status, attempts FROM event_outbox WHERE id = 'evt-1'"
        ).fetchone() == ("pending", 1)


def test_event_claim_rolls_back_when_events_list_audit_fails(tmp_path, monkeypatch):
    config, _ = make_client(tmp_path)
    seed_event(config)
    with sqlite3.connect(config.db_path) as connection:
        original_retry_at = connection.execute(
            "SELECT next_retry_at FROM event_outbox WHERE id = 'evt-1'"
        ).fetchone()[0]

    def fail_audit(*args, **kwargs):
        raise RuntimeError("audit unavailable")

    monkeypatch.setattr(openclaw_module, "_insert_audit", fail_audit)

    with pytest.raises(RuntimeError, match="audit unavailable"):
        OpenClawRepository(config.db_path, config.inbox_dir).list_events(
            "health-assistant", 1
        )

    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute(
            """
            SELECT status, attempts, next_retry_at, delivered_at, error_message
            FROM event_outbox WHERE id = 'evt-1'
            """
        ).fetchone() == (
            "pending",
            0,
            original_retry_at,
            None,
            None,
        )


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
    claimed = OpenClawRepository(config.db_path, config.inbox_dir).list_events(
        "health-assistant", 1
    )
    assert [event["event_id"] for event in claimed] == ["evt-1"]
    with sqlite3.connect(config.db_path) as connection:
        connection.execute(
            "UPDATE event_outbox SET error_message = ? WHERE id = 'evt-1'",
            ("stale-processing-error",),
        )
    write_today_brief(client, config, request_id)

    first = client.post(
        "/api/v1/openclaw/events/evt-1/ack",
        headers=HEADERS,
        json={"consumer": "health-assistant", "request_id": request_id},
    )
    with sqlite3.connect(config.db_path) as connection:
        first_terminal_state = connection.execute(
            """
            SELECT status, attempts, next_retry_at, consumed_at, error_message
            FROM event_outbox WHERE id = 'evt-1'
            """
        ).fetchone()
    second = client.post(
        "/api/v1/openclaw/events/evt-1/ack",
        headers=HEADERS,
        json={"consumer": "health-assistant", "request_id": request_id},
    )

    assert first.status_code == second.status_code == 200
    assert first.json() == {"event_id": "evt-1", "status": "acked"}
    with sqlite3.connect(config.db_path) as connection:
        second_terminal_state = connection.execute(
            """
            SELECT status, attempts, next_retry_at, consumed_at, error_message
            FROM event_outbox WHERE id = 'evt-1'
            """
        ).fetchone()
    assert first_terminal_state[:3] == ("consumed", 1, None)
    assert first_terminal_state[3]
    assert first_terminal_state[4] is None
    assert second_terminal_state == first_terminal_state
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


@pytest.mark.parametrize(
    "payload_patch",
    [
        {"query_scope": {"scope": "raw"}},
        {"query_scope": {"purpose": "diagnosis"}},
        {"query_scope": {"metric": "heart_rate_samples"}},
        {"query_scope": {"granularity": "sample"}},
        {"date_range": {"start_date": "2026-02-30"}},
        {"date_range": {"start_date": "2026-2-03"}},
        {
            "date_range": {
                "start_date": "2026-06-23",
                "end_date": "2026-06-22",
            }
        },
    ],
)
def test_tool_audit_rejects_invalid_scope_enums_and_dates_without_writing_audit(
    tmp_path, payload_patch
):
    config, client = make_client(tmp_path)
    payload = {
        "request_id": "req-audit-contract",
        "agent_id": "health-assistant",
        "tool_name": "health_context_get",
        "status": "requested",
        **payload_patch,
    }

    response = client.post("/api/v1/openclaw/audit", headers=HEADERS, json=payload)

    assert response.status_code == 400
    assert audit_actions(config) == []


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


def test_controlled_today_brief_compares_latest_values_with_personal_baselines():
    context = {
        "period": {"days": 3, "start_date": "2026-06-19", "end_date": "2026-06-21"},
        "daily_metrics": [
            {
                "date": "2026-06-21",
                "steps": 10000,
                "sleep_duration_h": 8,
                "workout_count": 2,
            }
        ],
        "personal_baselines": [
            {
                "metric": "steps",
                "window": {"start_date": "2026-06-19", "end_date": "2026-06-20"},
                "count": 2,
                "mean": 7000,
                "data_quality": {"missing_days": 0},
                "version": "p3_summary_v1",
            },
            {
                "metric": "sleep_duration_h",
                "window": {"start_date": "2026-06-19", "end_date": "2026-06-20"},
                "count": 2,
                "mean": 7.5,
                "data_quality": {"missing_days": 0},
                "version": "p3_summary_v1",
            },
            {
                "metric": "workout_count",
                "window": {"start_date": "2026-06-19", "end_date": "2026-06-20"},
                "count": 2,
                "mean": 1,
                "data_quality": {"missing_days": 0},
                "version": "p3_summary_v1",
            },
        ],
        "data_quality": {},
    }

    brief = build_controlled_today_brief(context)

    assert brief["observation"] == (
        "最近记录显示 10000 步（个人 baseline 均值 7000）、睡眠 8 小时"
        "（个人 baseline 均值 7.5），并有 2 次运动（个人 baseline 均值 1）。"
    )
    assert brief["evidence"] == [
        {"metric": "steps", "period": "2026-06-21..2026-06-21", "value": "10000"},
        {
            "metric": "steps",
            "period": "2026-06-19..2026-06-20",
            "value": "个人 baseline 均值 7000（2 天）",
        },
        {
            "metric": "sleep_duration_h",
            "period": "2026-06-21..2026-06-21",
            "value": "8 h",
        },
        {
            "metric": "sleep_duration_h",
            "period": "2026-06-19..2026-06-20",
            "value": "个人 baseline 均值 7.5 h（2 天）",
        },
        {
            "metric": "workout_count",
            "period": "2026-06-21..2026-06-21",
            "value": "2",
        },
        {
            "metric": "workout_count",
            "period": "2026-06-19..2026-06-20",
            "value": "个人 baseline 均值 1（2 天）",
        },
    ]
    assert brief["explanation"] == (
        "这是当前值与个人聚合 baseline 的非诊断性对比；baseline 不包含最新记录日。"
    )
    assert brief["confidence"] == "medium"


def test_controlled_today_brief_uses_fixed_low_confidence_copy_when_baseline_is_insufficient():
    context = {
        "period": {"days": 2, "start_date": "2026-06-20", "end_date": "2026-06-21"},
        "daily_metrics": [{"date": "2026-06-21", "steps": 10000}],
        "personal_baselines": [
            {
                "metric": "steps",
                "window": {"start_date": "2026-06-20", "end_date": "2026-06-20"},
                "count": 1,
                "mean": 7000,
                "data_quality": {"missing_days": 0},
                "version": "p3_summary_v1",
            }
        ],
        "data_quality": {},
    }

    brief = build_controlled_today_brief(context)

    assert brief["explanation"] == (
        "个人 baseline 数据不足，因此暂不进行当前值对比；"
        "这是一份基于可用聚合数据的非诊断性低置信度说明。 "
        "低置信度原因：个人 baseline 数据不足。"
    )
    assert brief["confidence"] == "low"
    assert all("baseline" not in item["value"] for item in brief["evidence"])


def test_controlled_today_brief_lists_all_low_confidence_reasons():
    context = {
        "period": {"days": 2, "start_date": "2026-06-20", "end_date": "2026-06-21"},
        "daily_metrics": [{"date": "2026-06-21", "steps": 10000}],
        "personal_baselines": [
            {
                "metric": "steps",
                "window": {"start_date": "2026-06-20", "end_date": "2026-06-20"},
                "count": 1,
                "mean": 7000,
                "data_quality": {"missing_days": 0},
                "version": "p3_summary_v1",
            }
        ],
        "data_quality": {
            "partial_authorization": True,
            "missing_days": 1,
            "low_confidence_reasons": ["missing steps", "missing days in period"],
        },
    }

    brief = build_controlled_today_brief(context)

    assert brief["confidence"] == "low"
    assert brief["explanation"] == (
        "个人 baseline 数据不足，因此暂不进行当前值对比；"
        "这是一份基于可用聚合数据的非诊断性低置信度说明。 "
        "低置信度原因：个人 baseline 数据不足；部分健康数据授权未完成；"
        "覆盖期缺失 1 天；missing steps；missing days in period。"
    )


def test_report_write_is_idempotent_for_the_same_request_id(tmp_path):
    config, client = make_client(tmp_path)
    report = today_brief_payload(config, "event:evt-1")
    first = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)
    second = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)

    assert first.status_code == second.status_code == 201
    assert first.json()["report_id"] == second.json()["report_id"]
    assert first.json()["status"] == second.json()["status"] == "written"
    with sqlite3.connect(config.db_path) as connection:
        count = connection.execute("SELECT COUNT(*) FROM insights").fetchone()[0]
        stored = connection.execute(
            "SELECT observation, source_context_hash FROM insights"
        ).fetchone()
    assert count == 1
    assert stored == (report["observation"], report["source_context_hash"])


def test_report_write_rejects_unsafe_same_request_id_before_idempotency(tmp_path):
    config, client = make_client(tmp_path)
    report = today_brief_payload(config, "req-unsafe-retry")
    first = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)
    unsafe_retry = dict(report, explanation="你已被诊断为心脏病。")

    second = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=unsafe_retry
    )

    assert first.status_code == 201
    assert second.status_code == 400
    assert audit_actions(config).count("insight.generate") == 1


def test_report_write_conflicts_when_valid_same_id_payload_changes_with_context(
    tmp_path, monkeypatch
):
    config, client = make_client(tmp_path)
    request_id = "req-valid-context-conflict"
    original_context = SummaryRepository(config.db_path, config.inbox_dir).build_context(
        days=7, scope="summary", write_files=False
    )
    original_report = today_brief_payload_for_context(original_context, request_id)
    first = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=original_report
    )
    original_artifact = (
        config.inbox_dir / "openclaw" / "today-brief.json"
    ).read_bytes()

    changed_context = deepcopy(original_context)
    changed_context["daily_metrics"] = [
        {
            "date": changed_context["period"]["end_date"],
            "steps": 4321,
            "sleep_duration_h": 7.5,
            "workout_count": 1,
        }
    ]
    changed_context["context_id"] = "sha256:" + "b" * 64
    changed_report = today_brief_payload_for_context(changed_context, request_id)
    monkeypatch.setattr(
        SummaryRepository,
        "build_context",
        lambda self, days, scope, write_files=False: changed_context,
    )

    second = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=changed_report
    )

    assert first.status_code == 201
    assert second.status_code == 409
    with sqlite3.connect(config.db_path) as connection:
        stored = connection.execute(
            "SELECT observation, source_context_hash FROM insights"
        ).fetchone()
        generated_count = connection.execute(
            "SELECT COUNT(*) FROM audit_log WHERE action = 'insight.generate'"
        ).fetchone()[0]
    assert stored == (
        original_report["observation"],
        original_report["source_context_hash"],
    )
    assert generated_count == 1
    assert (config.inbox_dir / "openclaw" / "today-brief.json").read_bytes() == original_artifact


def test_event_report_retry_with_matching_artifact_returns_already_written(tmp_path):
    config, client = make_client(tmp_path)
    seed_event(config, event_id="evt-matching-retry")
    request_id = "event:evt-matching-retry"
    report = today_brief_payload(config, request_id)

    first = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)
    retry = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)

    assert first.status_code == retry.status_code == 201
    assert first.json()["report_id"] == retry.json()["report_id"]
    assert first.json()["status"] == "written"
    assert retry.json()["status"] == "already_written"
    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute("SELECT COUNT(*) FROM insights").fetchone()[0] == 1
        assert connection.execute(
            "SELECT COUNT(*) FROM audit_log WHERE action = 'insight.generate'"
        ).fetchone()[0] == 1


def test_event_report_restart_recovers_existing_artifact_and_allows_ack(
    tmp_path, monkeypatch
):
    config, client = make_client(tmp_path)
    seed_event(config, event_id="evt-restart")
    request_id = "event:evt-restart"
    original_context = SummaryRepository(config.db_path, config.inbox_dir).build_context(
        days=7, scope="summary", write_files=False
    )
    original_report = today_brief_payload_for_context(original_context, request_id)
    first = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=original_report
    )
    destination = config.inbox_dir / "openclaw" / "today-brief.json"
    destination.unlink()

    changed_context = deepcopy(original_context)
    changed_context["daily_metrics"] = [
        {
            "date": changed_context["period"]["end_date"],
            "steps": 4321,
            "sleep_duration_h": 7.5,
            "workout_count": 1,
        }
    ]
    changed_context["context_id"] = "sha256:" + "c" * 64
    restarted_report = today_brief_payload_for_context(changed_context, request_id)
    monkeypatch.setattr(
        SummaryRepository,
        "build_context",
        lambda self, days, scope, write_files=False: changed_context,
    )

    recovered = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=restarted_report
    )
    acked = client.post(
        "/api/v1/openclaw/events/evt-restart/ack",
        headers=HEADERS,
        json={"consumer": "health-assistant", "request_id": request_id},
    )

    assert first.status_code == 201
    assert recovered.status_code == 201
    assert recovered.json() == {
        "report_id": first.json()["report_id"],
        "status": "already_written",
    }
    assert acked.status_code == 200
    restored = json.loads(destination.read_text(encoding="utf-8"))
    assert restored["observation"] == original_report["observation"]
    assert restored["source_context_hash"] == original_report["source_context_hash"]
    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute("SELECT COUNT(*) FROM insights").fetchone()[0] == 1
        assert connection.execute(
            "SELECT COUNT(*) FROM audit_log WHERE action IN ('report.write', 'insight.generate')"
        ).fetchone()[0] == 2


def test_event_report_recovery_rejects_forged_existing_retry(tmp_path):
    config, client = make_client(tmp_path)
    seed_event(config, event_id="evt-forged-retry")
    request_id = "event:evt-forged-retry"
    report = today_brief_payload(config, request_id)
    first = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)
    forged = dict(report, context_id="sha256:" + "f" * 64)

    retry = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=forged
    )

    assert first.status_code == 201
    assert retry.status_code == 400
    assert audit_actions(config).count("insight.generate") == 1


def test_event_shaped_request_without_real_event_keeps_normal_conflict_semantics(
    tmp_path, monkeypatch
):
    config, client = make_client(tmp_path)
    request_id = "event:not-in-outbox"
    original_context = SummaryRepository(config.db_path, config.inbox_dir).build_context(
        days=7, scope="summary", write_files=False
    )
    original_report = today_brief_payload_for_context(original_context, request_id)
    first = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=original_report
    )
    changed_context = deepcopy(original_context)
    changed_context["daily_metrics"] = [
        {"date": changed_context["period"]["end_date"], "steps": 9876}
    ]
    changed_context["context_id"] = "sha256:" + "d" * 64
    changed_report = today_brief_payload_for_context(changed_context, request_id)
    monkeypatch.setattr(
        SummaryRepository,
        "build_context",
        lambda self, days, scope, write_files=False: changed_context,
    )

    retry = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=changed_report
    )

    assert first.status_code == 201
    assert retry.status_code == 409
    assert audit_actions(config).count("insight.generate") == 1


def test_report_write_transaction_existing_check_rejects_mismatched_artifact(
    tmp_path, monkeypatch
):
    config, client = make_client(tmp_path)
    report = today_brief_payload(config, "req-transaction-conflict")
    first = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)
    destination = config.inbox_dir / "openclaw" / "today-brief.json"
    original_artifact = destination.read_bytes()
    with sqlite3.connect(config.db_path) as connection:
        connection.execute(
            "UPDATE insights SET observation = ?",
            ("已持久化的不同正文。",),
        )

    original_load = openclaw_module._load_report_artifact
    load_calls = 0

    def miss_first_existing_check(connection, report_id):
        nonlocal load_calls
        load_calls += 1
        if load_calls == 1:
            return None
        return original_load(connection, report_id)

    monkeypatch.setattr(
        openclaw_module, "_load_report_artifact", miss_first_existing_check
    )

    second = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)

    assert first.status_code == 201
    assert second.status_code == 409
    assert load_calls == 2
    assert destination.read_bytes() == original_artifact
    assert audit_actions(config).count("insight.generate") == 1


def test_report_write_maps_sqlite_errors_to_sanitized_500(
    tmp_path, monkeypatch, caplog
):
    config, client = make_client(tmp_path)
    marker = "SENSITIVE-SQL-MARKER-health-payload"

    def fail_with_sqlite_error(self, payload):
        raise sqlite3.OperationalError(marker)

    monkeypatch.setattr(OpenClawRepository, "write_report", fail_with_sqlite_error)

    with caplog.at_level(logging.ERROR):
        response = client.post(
            "/api/v1/openclaw/reports",
            headers=HEADERS,
            json=today_brief_payload(config, "req-sqlite-failure"),
        )

    assert response.status_code == 500
    assert response.json() == {"detail": "report persistence failed"}
    combined = response.text + caplog.text
    assert marker not in combined
    assert "OperationalError" in caplog.text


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


def test_report_artifact_failure_keeps_db_source_of_truth_and_retry_rebuilds(tmp_path):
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
    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute("SELECT COUNT(*) FROM insights").fetchone()[0] == 1
        assert connection.execute(
            "SELECT COUNT(*) FROM audit_log WHERE action IN ('report.write', 'insight.generate')"
        ).fetchone()[0] == 2


def test_report_commit_failure_does_not_materialize_or_publish_artifact(
    tmp_path, monkeypatch
):
    config, _ = make_client(tmp_path)
    repository = OpenClawRepository(config.db_path, config.inbox_dir)
    payload = today_brief_payload(config, "req-commit-failure")
    original_connect = openclaw_module.connect
    connect_calls = 0

    class CommitFailingConnection:
        def __init__(self, connection):
            self.connection = connection

        def __enter__(self):
            return self.connection

        def __exit__(self, exc_type, exc_value, traceback):
            self.connection.rollback()
            self.connection.close()
            if exc_type is None:
                raise sqlite3.OperationalError("simulated commit failure")
            return False

    def connect_with_failing_write(db_path):
        nonlocal connect_calls
        connect_calls += 1
        connection = original_connect(db_path)
        if connect_calls == 2:
            return CommitFailingConnection(connection)
        return connection

    materialized = []
    monkeypatch.setattr(openclaw_module, "connect", connect_with_failing_write)
    monkeypatch.setattr(
        repository,
        "_materialize_report",
        lambda artifact: materialized.append(artifact),
    )

    with pytest.raises(sqlite3.OperationalError, match="simulated commit failure"):
        repository.write_report(payload)

    assert materialized == []
    assert not (config.inbox_dir / "openclaw" / "today-brief.json").exists()
    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute("SELECT COUNT(*) FROM insights").fetchone()[0] == 0
        assert connection.execute(
            "SELECT COUNT(*) FROM audit_log WHERE action IN ('report.write', 'insight.generate')"
        ).fetchone()[0] == 0


def test_idempotent_retry_artifact_failure_does_not_add_success_audit(
    tmp_path, monkeypatch
):
    config, client = make_client(tmp_path)
    payload = today_brief_payload(config, "req-retry-materialize-failure")
    first = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=payload)
    original_chmod = os.chmod

    def reject_openclaw_chmod(path, mode):
        if Path(path).name == "openclaw":
            raise PermissionError("permission hardening unavailable")
        return original_chmod(path, mode)

    monkeypatch.setattr(os, "chmod", reject_openclaw_chmod)
    failing_client = TestClient(client.app, raise_server_exceptions=False)

    retry = failing_client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=payload
    )

    assert first.status_code == 201
    assert retry.status_code == 500
    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute("SELECT COUNT(*) FROM insights").fetchone()[0] == 1
        assert connection.execute(
            "SELECT COUNT(*) FROM audit_log WHERE action IN ('report.write', 'insight.generate')"
        ).fetchone()[0] == 2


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


def test_report_artifact_permissions_are_explicit_under_permissive_umask(
    tmp_path, monkeypatch
):
    config, client = make_client(tmp_path)
    report_dir = config.inbox_dir / "openclaw"
    report_dir.mkdir(parents=True)
    os.chmod(report_dir, 0o777)
    temporary_modes = []
    original_replace = Path.replace

    def capture_temporary_mode(path, target):
        if path.name.endswith(".tmp"):
            temporary_modes.append(stat.S_IMODE(path.stat().st_mode))
        return original_replace(path, target)

    monkeypatch.setattr(Path, "replace", capture_temporary_mode)
    previous_umask = os.umask(0)
    try:
        response = client.post(
            "/api/v1/openclaw/reports",
            headers=HEADERS,
            json=today_brief_payload(config, "req-permissions"),
        )
    finally:
        os.umask(previous_umask)

    destination = report_dir / "today-brief.json"
    assert response.status_code == 201
    assert stat.S_IMODE(report_dir.stat().st_mode) == 0o700
    assert temporary_modes == [0o600]
    assert stat.S_IMODE(destination.stat().st_mode) == 0o600
    assert not list(report_dir.glob("*.tmp"))


def test_report_artifact_fails_closed_when_directory_permissions_cannot_be_tightened(
    tmp_path, monkeypatch
):
    config, client = make_client(tmp_path)
    original_chmod = os.chmod

    def reject_openclaw_chmod(path, mode):
        if Path(path).name == "openclaw":
            raise PermissionError("permission hardening unavailable")
        return original_chmod(path, mode)

    monkeypatch.setattr(os, "chmod", reject_openclaw_chmod)
    safe_client = TestClient(client.app, raise_server_exceptions=False)

    response = safe_client.post(
        "/api/v1/openclaw/reports",
        headers=HEADERS,
        json=today_brief_payload(config, "req-permission-failure"),
    )

    assert response.status_code == 500
    assert not (config.inbox_dir / "openclaw" / "today-brief.json").exists()
    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute("SELECT COUNT(*) FROM insights").fetchone()[0] == 1
        assert connection.execute(
            "SELECT COUNT(*) FROM audit_log WHERE action IN ('report.write', 'insight.generate')"
        ).fetchone()[0] == 2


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
            """
            SELECT status, attempts, next_retry_at, error_message
            FROM event_outbox WHERE id = 'evt-poison'
            """
        ).fetchone()
    assert poison == ("failed", 1, None, "invalid-light-event-payload")
    assert "event.invalid" in audit_actions(config)


def test_poison_outbox_transition_rolls_back_when_audit_insert_fails(
    tmp_path, monkeypatch
):
    config, _ = make_client(tmp_path)
    retry_at = "2026-06-22T00:00:00+00:00"
    with sqlite3.connect(config.db_path) as connection:
        connection.execute(
            """
            INSERT INTO event_outbox(
              id, event_type, payload_json, status, attempts, next_retry_at,
              error_message, created_at
            ) VALUES (
              'evt-poison', 'health.daily.updated', '{broken', 'pending', 2, ?, ?, ?
            )
            """,
            (retry_at, "prior-error", retry_at),
        )

    def fail_audit(*args, **kwargs):
        raise RuntimeError("audit unavailable")

    monkeypatch.setattr(openclaw_module, "_insert_audit", fail_audit)

    with pytest.raises(RuntimeError, match="audit unavailable"):
        OpenClawRepository(config.db_path, config.inbox_dir).list_events(
            "health-assistant", 1
        )

    with sqlite3.connect(config.db_path) as connection:
        assert connection.execute(
            """
            SELECT status, attempts, next_retry_at, error_message
            FROM event_outbox WHERE id = 'evt-poison'
            """
        ).fetchone() == ("pending", 2, retry_at, "prior-error")
