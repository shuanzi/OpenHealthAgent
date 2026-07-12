#!/usr/bin/env python3
"""Executable P4 package-to-server acceptance checks.

The package boundary is exercised through a Node mock plugin host that calls the
real registration factories and before_tool_call hook.  It is intentionally not
described as a live OpenClaw Gateway validation; that requires a compatible
installed OpenClaw runtime and ``plugins inspect --runtime``.
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
import json
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Optional

from fastapi.testclient import TestClient


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "services" / "health-server"))

from health_server.app import create_app  # noqa: E402
from health_server.config import HealthServerConfig  # noqa: E402
from health_server.database import utc_now_iso  # noqa: E402
from health_server.diagnostics import build_diagnostics  # noqa: E402
from health_server.ingest import IngestRepository  # noqa: E402
from health_server.openclaw import (  # noqa: E402
    LOCAL_MODEL_PROFILE,
    OpenClawRepository,
    build_controlled_today_brief,
)
from health_server.summary import SummaryRepository  # noqa: E402


TOKEN = "openclaw-token"
HEADERS = {"X-OpenClaw-Token": TOKEN}
MOCK_HOST = (
    ROOT
    / "packages"
    / "openclaw-health"
    / "tests"
    / "p4-acceptance-host.mjs"
)


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def make_config(
    root: Path,
    name: str = "main",
    *,
    allowed_devices: Optional[dict[str, str]] = None,
) -> HealthServerConfig:
    return HealthServerConfig(
        db_path=root / (name + ".db"),
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices=allowed_devices or {},
        openclaw_context_token=TOKEN,
        inbox_dir=root / (name + "-inbox"),
    )


def fetch_all(db_path: Path, query: str, params=()):
    with sqlite3.connect(db_path) as connection:
        return connection.execute(query, params).fetchall()


def run_package_mock_host(context: dict, event: dict) -> dict:
    completed = subprocess.run(
        ["node", str(MOCK_HOST)],
        cwd=ROOT,
        input=json.dumps({"context": context, "event": event}),
        text=True,
        capture_output=True,
        check=False,
    )
    require(
        completed.returncode == 0,
        "package mock-host acceptance failed:\n%s" % (completed.stderr or completed.stdout),
    )
    result = json.loads(completed.stdout)
    require(
        result.get("validation_boundary") == "mock-plugin-host",
        "acceptance must not mislabel the mock host as live OpenClaw runtime",
    )
    return result


def post_package_audits(client: TestClient, audits: list[dict]) -> None:
    require(audits, "package runtime emitted no audit records")
    for record in audits:
        response = client.post(
            "/api/v1/openclaw/audit",
            headers=HEADERS,
            json=record,
        )
        require(response.status_code == 202, "package audit must satisfy server contract")


def seed_poison_event(config: HealthServerConfig) -> None:
    with sqlite3.connect(config.db_path) as connection:
        connection.execute(
            """
            INSERT INTO event_outbox(
              id, event_type, payload_json, status, attempts, next_retry_at, created_at
            ) VALUES ('p4-poison', 'health.daily.updated', '{broken', 'pending', 0, ?, ?)
            """,
            (utc_now_iso(), "2000-01-01T00:00:00+00:00"),
        )


def valid_report(config: HealthServerConfig, request_id: str) -> dict:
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


def verify_failed_context_audit(root: Path) -> None:
    config = make_config(root, "failed-context")
    client = TestClient(create_app(config), raise_server_exceptions=False)
    config.inbox_dir.write_text("not-a-directory", encoding="utf-8")

    response = client.get("/api/v1/openclaw/context?days=7&scope=summary", headers=HEADERS)

    require(response.status_code == 500, "context build failure must surface as failure")
    rows = fetch_all(
        config.db_path,
        "SELECT metadata_json FROM audit_log WHERE action = 'context.query'",
    )
    require(len(rows) == 1, "failed context must write exactly one result audit")
    metadata = json.loads(rows[0][0])
    require(metadata.get("authorization_status") == "failed", "context audit false-success")
    require(metadata.get("failure_reason") == "context-build-failed", "context failure reason missing")


def verify_report_rebuild(root: Path) -> None:
    config = make_config(root, "failed-report")
    app = create_app(config)
    report = valid_report(config, "p4-artifact-failure")
    config.inbox_dir.write_text("not-a-directory", encoding="utf-8")
    client = TestClient(app, raise_server_exceptions=False)

    response = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)

    require(response.status_code == 500, "artifact failure must not look successful")
    require(
        fetch_all(config.db_path, "SELECT COUNT(*) FROM insights")[0][0] == 1,
        "artifact failure lost the DB source-of-truth insight",
    )
    require(
        fetch_all(
            config.db_path,
            "SELECT COUNT(*) FROM audit_log WHERE action IN ('report.write', 'insight.generate')",
        )[0][0]
        == 2,
        "artifact failure lost successful report audits",
    )
    config.inbox_dir.unlink()
    retry = client.post("/api/v1/openclaw/reports", headers=HEADERS, json=report)
    require(retry.status_code == 201, "artifact retry failed")
    require(
        (config.inbox_dir / "openclaw" / "today-brief.json").is_file(),
        "artifact retry did not materialize the report",
    )
    require(
        fetch_all(config.db_path, "SELECT COUNT(*) FROM insights")[0][0] == 1,
        "artifact retry did not persist the insight",
    )
    require(
        fetch_all(
            config.db_path,
            "SELECT COUNT(*) FROM audit_log WHERE action IN ('report.write', 'insight.generate')",
        )[0][0]
        == 2,
        "artifact retry did not persist successful report audits",
    )


def verify_concurrent_reports(root: Path) -> None:
    config = make_config(root, "concurrent-reports")
    create_app(config)
    repository = OpenClawRepository(config.db_path, config.inbox_dir)
    base_report = valid_report(config, "p4-concurrent-base")
    reports = []
    for index in range(2):
        item = deepcopy(base_report)
        item["request_id"] = "p4-concurrent-%s" % index
        reports.append(item)

    with ThreadPoolExecutor(max_workers=2) as executor:
        results = list(executor.map(repository.write_report, reports))

    require(len({item["report_id"] for item in results}) == 2, "concurrent reports collided")
    require(
        fetch_all(config.db_path, "SELECT COUNT(*) FROM insights")[0][0] == 2,
        "concurrent report lost an insight",
    )
    require(
        fetch_all(
            config.db_path,
            "SELECT COUNT(*) FROM audit_log WHERE action IN ('report.write', 'insight.generate')",
        )[0][0]
        == 4,
        "concurrent report committed incomplete audits",
    )
    require(
        not list((config.inbox_dir / "openclaw").glob("*.tmp")),
        "concurrent report left temporary files",
    )


def test_p4_acceptance(root: Path) -> None:
    payload = json.loads((ROOT / "fixtures" / "ingest_batch_sample.json").read_text())
    config = make_config(
        root,
        allowed_devices={payload["device_id"]: "fixture-secret"},
    )
    client = TestClient(create_app(config))
    IngestRepository(config.db_path).ingest_batch(payload)
    SummaryRepository(config.db_path, config.inbox_dir).rebuild_after_ingest(
        ["2026-06-22"], now="2026-06-23T00:00:00+00:00"
    )
    seed_poison_event(config)

    events_response = client.get(
        "/api/v1/openclaw/events?consumer=health-assistant&limit=1",
        headers=HEADERS,
    )
    require(events_response.status_code == 200, "event pull must return 200")
    events = events_response.json()["events"]
    require(len(events) == 1, "poison event starved a valid event")
    event = events[0]
    poison = fetch_all(
        config.db_path,
        "SELECT status, attempts, error_message FROM event_outbox WHERE id = 'p4-poison'",
    )[0]
    require(poison == ("failed", 1, "invalid-light-event-payload"), "poison event not quarantined")
    raw_bookkeeping = fetch_all(
        config.db_path,
        """
        SELECT status, consumed_at FROM event_outbox
        WHERE event_type = 'health.raw.ingested'
        """,
    )[0]
    require(
        raw_bookkeeping[0] == "consumed" and raw_bookkeeping[1],
        "raw bookkeeping event was left pending",
    )
    require(
        "health.raw.ingested" not in json.dumps(events_response.json()),
        "raw bookkeeping event was exposed to OpenClaw",
    )

    invalid_ack = client.post(
        "/api/v1/openclaw/events/%s/ack" % event["event_id"],
        headers=HEADERS,
        json={"consumer": "health-assistant", "request_id": {"health": "payload"}},
    )
    require(invalid_ack.status_code == 400, "object request_id must be rejected")
    missing_report_ack = client.post(
        "/api/v1/openclaw/events/%s/ack" % event["event_id"],
        headers=HEADERS,
        json={
            "consumer": "health-assistant",
            "request_id": "event:%s" % event["event_id"],
        },
    )
    require(
        missing_report_ack.status_code == 400,
        "event ack without its matching Today Brief must fail closed",
    )
    wrong_request_ack = client.post(
        "/api/v1/openclaw/events/%s/ack" % event["event_id"],
        headers=HEADERS,
        json={"consumer": "health-assistant", "request_id": "event:other-event"},
    )
    require(
        wrong_request_ack.status_code == 400,
        "event ack with a mismatched request_id must fail closed",
    )

    context_response = client.get(
        "/api/v1/openclaw/context?days=7&scope=summary", headers=HEADERS
    )
    require(context_response.status_code == 200, "context API must return 200")
    context = context_response.json()
    require(context.get("allowed_scope") == "summary", "context must stay aggregated")
    require(context.get("summary_version"), "context summary_version missing")
    personal_baselines = context.get("personal_baselines") or []
    require(
        {item.get("metric") for item in personal_baselines}
        == {"steps", "sleep_duration_h", "workout_count"},
        "context personal baseline metric scope drift",
    )
    for baseline in personal_baselines:
        require(
            set(baseline)
            == {"metric", "window", "count", "mean", "data_quality", "version"},
            "context personal baseline fields drift",
        )
        require(
            baseline["window"]["end_date"] < context["period"]["end_date"],
            "personal baseline included the latest day",
        )
    context_text = json.dumps(context).lower()
    for forbidden in ["external_uuid", "raw_sample_dump", "sample_steps_001"]:
        require(forbidden not in context_text, "context leaked %s" % forbidden)

    package_result = run_package_mock_host(context, event)
    require(
        package_result.get("call_order")
        == ["events.list", "context.get", "report.write", "event.ack"],
        "package event processing order drift",
    )
    require(package_result.get("optional_tool_count") == 4, "optional tool registration drift")
    require(package_result.get("forbidden_blocked") is True, "runtime hook did not block")
    require(
        package_result.get("prompt_only_safety_published") is True,
        "prompt-only fixed safety guidance was not published",
    )
    report = package_result["report"]
    ack = package_result["ack"]
    post_package_audits(client, package_result["audits"])
    require(
        report["source_context_hash"] == context["context_id"],
        "personal baseline context provenance drift",
    )
    require(
        report["explanation"]
        == "个人 baseline 数据不足，因此暂不进行当前值对比；"
        "这是一份基于可用聚合数据的非诊断性低置信度说明。 "
        "低置信度原因：个人 baseline 数据不足；部分健康数据授权未完成；"
        "覆盖期缺失 6 天；missing hrv_ms；missing days in period。",
        "insufficient personal baseline copy drift",
    )
    require(report["confidence"] == "low", "insufficient baseline confidence drift")

    evidence_date = context["daily_metrics"][-1]["date"]
    for item in report["evidence"]:
        require(
            item["period"] == "%s..%s" % (evidence_date, evidence_date),
            "Today Brief single-day evidence uses a multi-day period",
        )
    for field in [
        "source_context_hash",
        "model_profile",
        "query_scope",
        "used_summary_version",
        "data_quality",
    ]:
        require(report.get(field), "package report missing trace field %s" % field)

    unsafe = deepcopy(report)
    unsafe["request_id"] = "p4-recursive-safety"
    unsafe["evidence"][0]["value"] = "请服用阿司匹林"
    unsafe_response = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=unsafe
    )
    require(unsafe_response.status_code == 400, "nested unsafe report text was accepted")

    report_response = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=report
    )
    require(report_response.status_code == 201, "package report violates server contract")
    retry_response = client.post(
        "/api/v1/openclaw/reports", headers=HEADERS, json=report
    )
    require(retry_response.status_code == 201, "idempotent report retry failed")
    require(
        retry_response.json()["report_id"] == report_response.json()["report_id"],
        "idempotent retry created another insight",
    )

    ack_response = client.post(
        "/api/v1/openclaw/events/%s/ack" % ack["event_id"],
        headers=HEADERS,
        json={"consumer": ack["consumer"], "request_id": ack["request_id"]},
    )
    require(ack_response.status_code == 200, "package ack violates server contract")
    require(
        IngestRepository(config.db_path).sync_status(payload["device_id"])[
            "pending_outbox_count"
        ]
        == 0,
        "device sync-status retained consumed raw bookkeeping backlog",
    )
    require(
        build_diagnostics(config)["event_outbox_backlog"] == 0,
        "diagnostics retained consumed raw bookkeeping backlog",
    )

    insight = fetch_all(
        config.db_path,
        """
        SELECT source_context_hash, model_profile, query_scope_json,
               used_summary_version, data_quality_json
        FROM insights WHERE id = ?
        """,
        (report_response.json()["report_id"],),
    )[0]
    require(insight[0] == report["source_context_hash"], "context hash not persisted")
    require(insight[1] == report["model_profile"], "model profile not persisted")
    require(json.loads(insight[2]) == report["query_scope"], "query scope not persisted")
    require(insight[3] == report["used_summary_version"], "summary version not persisted")
    require(json.loads(insight[4]) == report["data_quality"], "data quality not persisted")

    actions = {row[0] for row in fetch_all(config.db_path, "SELECT action FROM audit_log")}
    require(
        {
            "tool.call",
            "event.invalid",
            "event.bookkeeping.consume",
            "events.list",
            "context.query",
            "report.write",
            "insight.generate",
            "event.ack",
        }
        <= actions,
        "P4 audit actions incomplete",
    )
    blocked = fetch_all(
        config.db_path,
        "SELECT metadata_json FROM audit_log WHERE action = 'tool.call'",
    )
    require(
        any(json.loads(row[0]).get("status") == "blocked" for row in blocked),
        "blocked audit did not originate from package hook",
    )

    verify_failed_context_audit(root)
    verify_report_rebuild(root)
    verify_concurrent_reports(root)


def main() -> None:
    with tempfile.TemporaryDirectory() as temp_dir:
        test_p4_acceptance(Path(temp_dir))
    print("P4 acceptance passed (mock plugin host + health-server boundary; live OpenClaw runtime not asserted)")


if __name__ == "__main__":
    main()
