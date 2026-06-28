#!/usr/bin/env python3
"""P1 health-server core store acceptance checks."""

from __future__ import annotations

import json
import sqlite3
import sys
import tempfile
from pathlib import Path

import yaml
from fastapi.testclient import TestClient


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "services" / "health-server"))

from health_server.audit import AuditRepository  # noqa: E402
from health_server.app import create_app  # noqa: E402
from health_server.config import ConfigError, HealthServerConfig  # noqa: E402
from health_server.database import get_schema_version, initialize_database  # noqa: E402
from health_server.logging import redact_for_log  # noqa: E402
from health_server.security import HMACVerifier, ReplayGuard, sign_request  # noqa: E402


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def test_storage_guard(tmp_path: Path) -> None:
    blocked = HealthServerConfig(
        db_path=tmp_path / "prod.db",
        environment="prod",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
    )
    try:
        blocked.validate()
    except ConfigError:
        pass
    else:
        raise AssertionError("production plaintext storage must fail closed")

    encrypted = HealthServerConfig(
        db_path=tmp_path / "encrypted.db",
        environment="prod",
        encryption_mode="sqlcipher",
        allow_plaintext_storage=False,
    )
    try:
        initialize_database(encrypted)
    except ConfigError as exc:
        require("encrypted storage" in str(exc), "sqlcipher failed for wrong reason")
    else:
        raise AssertionError("sqlcipher mode must fail closed until encrypted storage is wired")
    require(not encrypted.db_path.exists(), "sqlcipher mode created a plaintext sqlite database")


def test_database_and_audit(tmp_path: Path) -> HealthServerConfig:
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices={"iphone-1": "device-secret"},
    )
    initialize_database(config)
    initialize_database(config)
    require(get_schema_version(config.db_path) == "schema_contract_v1", "schema version missing")

    audit_id = AuditRepository(config.db_path).write(
        actor="system",
        action="diagnostics",
        resource_type="health-server",
        metadata={"samples": [{"external_uuid": "raw-id"}], "request_id": "req-1"},
    )
    with sqlite3.connect(config.db_path) as connection:
        row = connection.execute(
            "SELECT metadata_json FROM audit_log WHERE id = ?", (audit_id,)
        ).fetchone()
    require(row is not None, "audit row missing")
    metadata = row[0]
    require("req-1" in metadata, "safe audit metadata missing")
    require("raw-id" not in metadata, "raw health payload leaked to audit metadata")
    return config


def test_hmac(config: HealthServerConfig) -> None:
    now = 1_700_000_000
    body = b'{"samples":[{"external_uuid":"raw-id"}]}'
    path = "/api/v1/mobile/ingest-batch"
    signature = sign_request("device-secret", "POST", path, now, body)
    headers = {
        "X-Device-Id": "iphone-1",
        "X-Timestamp": str(now),
        "X-Signature": signature,
    }
    verifier = HMACVerifier(config.allowed_devices, ReplayGuard())
    require(
        verifier.verify("POST", path, body, headers, now).device_id == "iphone-1",
        "valid HMAC rejected",
    )
    try:
        verifier.verify("POST", path, body, headers, now)
    except Exception as exc:
        require("replay" in str(exc), "replay failed for wrong reason")
    else:
        raise AssertionError("replay HMAC accepted")


def test_openapi_hmac_contract() -> None:
    contract = yaml.safe_load(
        (ROOT / "contracts" / "openapi_mvp.yaml").read_text(encoding="utf-8")
    )
    required_schemes = {
        "DeviceIdHeader": "X-Device-Id",
        "DeviceTimestampHeader": "X-Timestamp",
        "DeviceHmac": "X-Signature",
    }
    schemes = contract["components"]["securitySchemes"]
    for scheme_name, header_name in required_schemes.items():
        scheme = schemes.get(scheme_name)
        require(scheme is not None, "OpenAPI missing %s security scheme" % scheme_name)
        require(scheme.get("type") == "apiKey", "%s must be apiKey" % scheme_name)
        require(scheme.get("in") == "header", "%s must be a header" % scheme_name)
        require(scheme.get("name") == header_name, "%s header mismatch" % scheme_name)

    for path, method in [
        ("/api/v1/mobile/ingest-batch", "post"),
        ("/api/v1/mobile/sync-status", "get"),
    ]:
        security = contract["paths"][path][method]["security"]
        require(
            any(
                all(scheme in requirement for scheme in required_schemes)
                for requirement in security
            ),
            "%s %s must require full HMAC header set" % (method.upper(), path),
        )


def test_http(config: HealthServerConfig) -> None:
    client = TestClient(create_app(config))
    healthz = client.get("/healthz")
    require(healthz.status_code == 200, "healthz failed")
    diagnostics = client.get("/api/v1/admin/diagnostics")
    require(diagnostics.status_code == 200, "diagnostics failed")
    payload = diagnostics.json()
    for field in [
        "server_status",
        "schema_version",
        "db_status",
        "event_outbox_backlog",
        "last_summary_run_at",
        "openclaw_status",
    ]:
        require(field in payload, "diagnostics missing %s" % field)
    serialized = json.dumps(payload).lower()
    for forbidden in ["samples", "workouts", "sleep_segments", "external_uuid"]:
        require(forbidden not in serialized, "diagnostics leaked %s" % forbidden)


def test_log_redaction() -> None:
    redacted = redact_for_log(
        {"samples": [{"external_uuid": "raw-id"}], "authorization": "secret", "count": 1}
    )
    serialized = json.dumps(redacted)
    require("raw-id" not in serialized, "log redaction leaked raw id")
    require("secret" not in serialized, "log redaction leaked secret")


def main() -> None:
    with tempfile.TemporaryDirectory() as temp_dir:
        tmp_path = Path(temp_dir)
        test_storage_guard(tmp_path)
        config = test_database_and_audit(tmp_path)
        test_hmac(config)
        test_openapi_hmac_contract()
        test_http(config)
        test_log_redaction()
    print("P1 acceptance passed")


if __name__ == "__main__":
    main()
