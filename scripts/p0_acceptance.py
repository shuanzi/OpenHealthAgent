#!/usr/bin/env python3
"""P0 acceptance smoke checks.

This script validates only repository bootstrap artifacts. It intentionally
does not import or exercise business implementation code.
"""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path

try:
    import yaml
except ImportError as exc:  # pragma: no cover - environment prerequisite
    raise SystemExit("PyYAML is required for P0 OpenAPI parsing: python3 -m pip install PyYAML") from exc


ROOT = Path(__file__).resolve().parents[1]

REQUIRED_CONTRACTS = [
    "openapi_mvp.yaml",
    "schema_contract_v1.sql",
    "data_mapping_mvp.md",
    "insight_contract.md",
    "security_guardrails.md",
    "test_fixtures_spec.md",
]

REQUIRED_FIXTURES = [
    "context_sample.json",
    "ingest_batch_sample.json",
    "openclaw_event_sample.json",
]

REQUIRED_DOCS = [
    "AGENTS.md",
    "README.md",
    "ASSUMPTIONS.md",
    "CHANGELOG.md",
    "docs/decision_links.md",
    "docs/scope_guardrails.md",
    "docs/p0_acceptance_checklist.md",
]

IMPLEMENTATION_PLACEHOLDERS = [
    "apps/ios-healthbridge/README.md",
    "services/health-server/README.md",
    "packages/openclaw-health/README.md",
]

KEY_TABLES = {
    "schema_version",
    "health_samples",
    "event_outbox",
    "audit_log",
}


def require(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def require_file(relative_path: str) -> Path:
    path = ROOT / relative_path
    if not path.is_file():
        raise AssertionError(f"missing required file: {relative_path}")
    return path


def check_required_files() -> None:
    for name in REQUIRED_CONTRACTS:
        require_file(f"contracts/{name}")
    for name in REQUIRED_FIXTURES:
        require_file(f"fixtures/{name}")
    for name in REQUIRED_DOCS:
        require_file(name)
    for name in IMPLEMENTATION_PLACEHOLDERS:
        text = require_file(name).read_text(encoding="utf-8")
        if (
            name == "packages/openclaw-health/README.md"
            and (ROOT / "packages/openclaw-health/openclaw.plugin.json").is_file()
        ):
            require("P4" in text, f"{name} must identify the implemented phase")
            continue
        require("P0" in text, f"{name} must mention P0")
        require("不包含业务实现" in text, f"{name} must state no business implementation")


def check_fixture_json() -> None:
    for path in sorted((ROOT / "fixtures").glob("*.json")):
        with path.open(encoding="utf-8") as handle:
            json.load(handle)


def check_openapi() -> None:
    path = require_file("contracts/openapi_mvp.yaml")
    with path.open(encoding="utf-8") as handle:
        spec = yaml.safe_load(handle)

    require(isinstance(spec, dict), "OpenAPI document must parse to an object")
    require(bool(spec.get("openapi")), "OpenAPI document must define openapi")
    require(isinstance(spec.get("paths"), dict) and bool(spec["paths"]), "OpenAPI paths must exist")
    components = spec.get("components")
    require(isinstance(components, dict), "OpenAPI components must exist")
    schemas = components.get("schemas")
    require(isinstance(schemas, dict) and bool(schemas), "OpenAPI components.schemas must exist")


def check_sqlite_schema() -> None:
    sql = require_file("contracts/schema_contract_v1.sql").read_text(encoding="utf-8")
    with sqlite3.connect(":memory:") as connection:
        connection.executescript(sql)
        rows = connection.execute(
            "SELECT name FROM sqlite_master WHERE type = 'table'"
        ).fetchall()
    existing = {row[0] for row in rows}
    missing = KEY_TABLES - existing
    require(not missing, f"missing key tables: {sorted(missing)}")


def check_docs_and_guardrails() -> None:
    docs = "\n".join(
        require_file(name).read_text(encoding="utf-8") for name in REQUIRED_DOCS
    )
    agents = require_file("AGENTS.md").read_text(encoding="utf-8")
    guardrails = require_file("contracts/security_guardrails.md").read_text(encoding="utf-8")

    for needle in ["v0.7 confirmed", "MVP", "OpenClaw 只读", "不做医疗诊断"]:
        require(needle in docs, f"docs must reference {needle}")
    require(
        "mvp_task_package/phases/P*.md" in agents,
        "AGENTS.md must reference the actual phase document path",
    )
    require_file("mvp_task_package/phases/P0_repository_and_contract_bootstrap.md")
    for needle in ["OpenClaw", "raw samples", "health.medical_diagnosis", "cloud_mode_default_on"]:
        require(needle in guardrails, f"security guardrails must reference {needle}")


def main() -> None:
    checks = [
        check_required_files,
        check_fixture_json,
        check_openapi,
        check_sqlite_schema,
        check_docs_and_guardrails,
    ]
    for check in checks:
        check()
    print("P0 acceptance smoke passed")


if __name__ == "__main__":
    main()
