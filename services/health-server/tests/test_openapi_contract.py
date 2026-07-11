from __future__ import annotations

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
    path, method = OPENCLAW_CONTEXT_ENDPOINT
    assert any(
        "OpenClawTokenHeader" in requirement
        for requirement in contract["paths"][path][method]["security"]
    )


def assert_openclaw_context_schema_fields(contract):
    schema = contract["components"]["schemas"]["OpenClawContext"]
    assert {
        "generated_at",
        "period",
        "allowed_scope",
        "data_quality",
        "daily_metrics",
        "recent_workouts",
        "insights",
    } <= set(schema["required"])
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
    workouts = schema["properties"]["recent_workouts"]["items"]["properties"]
    assert {"date", "type", "duration_min", "distance_km", "avg_heart_rate"} <= set(
        workouts
    )


def test_root_openapi_declares_full_mobile_hmac_header_set():
    contract = load_openapi_contract("contracts/openapi_mvp.yaml")
    assert_mobile_hmac_headers(contract)
    assert_openclaw_context_token_header(contract)
    assert_openclaw_context_schema_fields(contract)


def test_packaged_openapi_declares_full_mobile_hmac_header_set():
    contract = load_openapi_contract("mvp_task_package/contracts/openapi_mvp.yaml")
    assert_mobile_hmac_headers(contract)
    assert_openclaw_context_token_header(contract)
    assert_openclaw_context_schema_fields(contract)
