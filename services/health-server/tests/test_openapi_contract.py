from __future__ import annotations

import hashlib
import json
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[3]
MOBILE_ENDPOINTS = [
    ("/api/v1/mobile/ingest-batch", "post"),
    ("/api/v1/mobile/sync-status", "get"),
]
REQUIRED_HMAC_SCHEMES = {
    "DeviceIdHeader": "X-Device-Id",
    "DeviceTimestampHeader": "X-Timestamp",
    "DeviceHmac": "X-Signature",
}
OPENCLAW_CONTEXT_ENDPOINT = ("/api/v1/openclaw/context", "get")
OPENCLAW_PROTECTED_ENDPOINTS = [
    OPENCLAW_CONTEXT_ENDPOINT,
    ("/api/v1/openclaw/events", "get"),
    ("/api/v1/openclaw/events/{event_id}/ack", "post"),
    ("/api/v1/openclaw/audit", "post"),
    ("/api/v1/openclaw/reports", "post"),
]


def load_openapi_contract(relative_path: str):
    return yaml.safe_load((ROOT / relative_path).read_text(encoding="utf-8"))


def assert_mobile_hmac_headers(contract):
    schemes = contract["components"]["securitySchemes"]
    for scheme_name, header_name in REQUIRED_HMAC_SCHEMES.items():
        scheme = schemes[scheme_name]
        assert scheme["type"] == "apiKey"
        assert scheme["in"] == "header"
        assert scheme["name"] == header_name

    for path, method in MOBILE_ENDPOINTS:
        security = contract["paths"][path][method]["security"]
        assert any(
            all(scheme_name in requirement for scheme_name in REQUIRED_HMAC_SCHEMES)
            for requirement in security
        )


def assert_openclaw_context_token_header(contract):
    schemes = contract["components"]["securitySchemes"]
    scheme = schemes["OpenClawTokenHeader"]
    assert scheme["type"] == "apiKey"
    assert scheme["in"] == "header"
    assert scheme["name"] == "X-OpenClaw-Token"
    for path, method in OPENCLAW_PROTECTED_ENDPOINTS:
        assert any(
            "OpenClawTokenHeader" in requirement
            for requirement in contract["paths"][path][method]["security"]
        )


def assert_openclaw_context_schema_fields(contract):
    schema = contract["components"]["schemas"]["OpenClawContext"]
    assert {
        "generated_at",
        "summary_version",
        "period",
        "allowed_scope",
        "data_quality",
        "daily_metrics",
        "personal_baselines",
        "recent_workouts",
        "insights",
    } <= set(schema["required"])
    assert schema["properties"]["summary_version"] == {"type": "string"}
    assert {"days", "start_date", "end_date"} <= set(
        schema["properties"]["period"]["required"]
    )
    data_quality = schema["properties"]["data_quality"]
    assert {
        "authorization_status",
        "partial_authorization",
        "observed_days",
        "missing_days",
        "low_confidence_reasons",
    } <= set(data_quality["required"])
    daily = schema["properties"]["daily_metrics"]["items"]["properties"]
    assert {
        "date",
        "steps",
        "sleep_duration_h",
        "resting_hr",
        "hrv_ms",
        "active_energy_kcal",
        "exercise_minutes",
        "walking_running_distance_km",
        "stand_hours",
        "heart_rate_avg_bpm",
        "walking_heart_rate_avg_bpm",
        "vo2_max_ml_kg_min",
        "body_mass_kg",
        "bmi",
        "body_fat_percentage",
        "workout_count",
        "workout_duration_min",
        "workout_energy_kcal",
        "workout_distance_km",
    } <= set(daily)
    assert daily["workout_distance_km"] == {"type": "number", "nullable": True}
    baseline = schema["properties"]["personal_baselines"]["items"]
    assert baseline["additionalProperties"] is False
    assert set(baseline["required"]) == {
        "metric",
        "window",
        "count",
        "mean",
        "data_quality",
        "version",
    }
    assert baseline["properties"]["metric"]["enum"] == [
        "steps",
        "sleep_duration_h",
        "workout_count",
    ]
    assert set(baseline["properties"]["window"]["required"]) == {
        "start_date",
        "end_date",
    }
    assert baseline["properties"]["data_quality"]["required"] == ["missing_days"]
    workouts = schema["properties"]["recent_workouts"]["items"]["properties"]
    assert {"date", "type", "duration_min", "distance_km", "avg_heart_rate"} <= set(
        workouts
    )


def assert_openclaw_p4_runtime_contract(contract):
    paths = contract["paths"]
    events = paths["/api/v1/openclaw/events"]["get"]
    parameters = {item["name"]: item["schema"] for item in events["parameters"]}
    assert parameters["consumer"] == {
        "type": "string",
        "enum": ["health-assistant"],
    }
    assert parameters["limit"]["minimum"] == 1
    assert {"200", "400", "401"} <= set(events["responses"])

    ack = paths["/api/v1/openclaw/events/{event_id}/ack"]["post"]
    ack_schema = ack["requestBody"]["content"]["application/json"]["schema"]
    assert ack_schema["required"] == ["consumer", "request_id"]
    assert ack_schema["properties"]["consumer"]["enum"] == ["health-assistant"]
    assert ack_schema["properties"]["request_id"]["minLength"] == 1
    assert ack_schema["properties"]["request_id"]["maxLength"] == 2000
    assert ack_schema["properties"]["request_id"]["pattern"] == "^event:.+$"
    assert "event:{event_id}" in ack_schema["properties"]["request_id"]["description"]
    assert "matching Today Brief" in ack["responses"]["400"]["description"]
    assert {"200", "400", "401", "404"} <= set(ack["responses"])

    context_responses = paths["/api/v1/openclaw/context"]["get"]["responses"]
    assert {"200", "400", "401"} <= set(context_responses)
    report_responses = paths["/api/v1/openclaw/reports"]["post"]["responses"]
    assert {"201", "400", "401", "409", "500"} <= set(report_responses)
    audit_success = paths["/api/v1/openclaw/audit"]["post"]["responses"]["202"]
    audit_schema = audit_success["content"]["application/json"]["schema"]
    assert audit_schema["required"] == ["audit_id", "status"]
    assert audit_schema["additionalProperties"] is False
    assert audit_schema["properties"]["status"] == {
        "type": "string",
        "enum": ["accepted"],
    }
    report_success = report_responses["201"]
    report_schema = report_success["content"]["application/json"]["schema"]
    assert report_schema["required"] == ["report_id", "status"]
    assert report_schema["additionalProperties"] is False
    assert report_schema["properties"]["status"] == {
        "type": "string",
        "enum": ["written", "already_written"],
    }

    schemas = contract["components"]["schemas"]
    evidence = schemas["InsightEvidence"]
    assert evidence["additionalProperties"] is False
    assert set(evidence["required"]) == {"metric", "period", "value"}
    assert set(evidence["properties"]) == {"metric", "period", "value"}

    report = schemas["TodayBriefReport"]
    traceability = {
        "context_id",
        "source_context_hash",
        "model_profile",
        "query_scope",
        "used_summary_version",
        "data_quality",
    }
    assert traceability <= set(report["required"])
    assert report["properties"]["source_context_hash"] == {"type": "string"}
    assert report["properties"]["model_profile"] == {
        "type": "string",
        "enum": ["ollama/qwen3.5:9b"],
    }
    assert report["properties"]["query_scope"] == {
        "$ref": "#/components/schemas/TodayBriefQueryScope"
    }
    assert report["properties"]["data_range"] == {
        "$ref": "#/components/schemas/TodayBriefDateRange"
    }
    assert schemas["OpenClawQueryScope"]["additionalProperties"] is False
    assert schemas["OpenClawDateRange"]["additionalProperties"] is False
    assert set(schemas["TodayBriefQueryScope"]["required"]) == {
        "scope",
        "purpose",
        "metric",
        "granularity",
        "days",
    }
    assert set(schemas["TodayBriefDateRange"]["required"]) == {
        "start_date",
        "end_date",
    }
    assert report["properties"]["used_summary_version"] == {"type": "string"}
    assert report["properties"]["data_quality"]["type"] == "object"


def test_root_openapi_declares_full_mobile_hmac_header_set():
    contract = load_openapi_contract("contracts/openapi_mvp.yaml")
    assert_mobile_hmac_headers(contract)
    assert_openclaw_context_token_header(contract)
    assert_openclaw_context_schema_fields(contract)
    assert_openclaw_p4_runtime_contract(contract)


def test_packaged_openapi_declares_full_mobile_hmac_header_set():
    contract = load_openapi_contract("mvp_task_package/contracts/openapi_mvp.yaml")
    assert_mobile_hmac_headers(contract)
    assert_openclaw_context_token_header(contract)
    assert_openclaw_context_schema_fields(contract)
    assert_openclaw_p4_runtime_contract(contract)


def test_openapi_contract_mirror_is_exact():
    assert (ROOT / "contracts/openapi_mvp.yaml").read_bytes() == (
        ROOT / "mvp_task_package/contracts/openapi_mvp.yaml"
    ).read_bytes()


def test_schema_contract_mirror_is_exact():
    assert (ROOT / "contracts/schema_contract_v1.sql").read_bytes() == (
        ROOT / "mvp_task_package/contracts/schema_contract_v1.sql"
    ).read_bytes()
    assert (ROOT / "contracts/schema_contract_v2.sql").read_bytes() == (
        ROOT / "mvp_task_package/contracts/schema_contract_v2.sql"
    ).read_bytes()


def test_context_fixture_matches_openapi_required_fields_and_stable_hash():
    contract = load_openapi_contract("contracts/openapi_mvp.yaml")
    required = set(contract["components"]["schemas"]["OpenClawContext"]["required"])
    root_fixture = json.loads(
        (ROOT / "fixtures/context_sample.json").read_text(encoding="utf-8")
    )
    packaged_fixture = json.loads(
        (ROOT / "mvp_task_package/fixtures/context_sample.json").read_text(
            encoding="utf-8"
        )
    )

    assert root_fixture == packaged_fixture
    assert required <= set(root_fixture)
    assert root_fixture["summary_version"] == "p3_summary_v1"
    stable_context = dict(root_fixture)
    stable_context.pop("generated_at")
    expected_context_id = stable_context.pop("context_id")
    digest = hashlib.sha256(
        json.dumps(
            stable_context,
            sort_keys=True,
            separators=(",", ":"),
            ensure_ascii=False,
        ).encode("utf-8")
    ).hexdigest()
    assert expected_context_id == "sha256:%s" % digest
