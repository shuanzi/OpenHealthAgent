from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
from pathlib import Path

import pytest


ROOT = Path(__file__).resolve().parents[1]


def _load_script_module(name: str, relative_path: str):
    spec = importlib.util.spec_from_file_location(name, ROOT / relative_path)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


P6_ACCEPTANCE = _load_script_module("p6_acceptance_script", "scripts/p6_acceptance.py")
P6_E2E = _load_script_module("p6_e2e_script", "scripts/p6_e2e.py")


def test_p6_e2e_runs_real_http_server_and_worker_without_payload_output():
    result = subprocess.run(
        [sys.executable, str(ROOT / "scripts" / "p6_e2e.py")],
        cwd=ROOT,
        check=True,
        capture_output=True,
        text=True,
        timeout=60,
    )

    report = json.loads(result.stdout)
    assert report["result"] == "passed"
    assert report["simulated_ios_hmac_upload"] == "passed"
    assert report["server_offline_retry"] == "passed"
    assert report["openclaw_offline_backlog_recovery"] == "passed"
    assert report["duplicate_batch_idempotency"] == "passed"
    assert report["delete_tombstone_summary_rebuild"] == "passed"
    assert report["partial_authorization_visible"] == "passed"
    assert report["today_brief_ack_audit"] == "passed"
    assert report["high_risk_capability_refused"] == "passed"
    assert report["subprocess_output_privacy_scan"] == "passed"
    combined = (result.stdout + result.stderr).lower()
    for forbidden in [
        "external_uuid",
        "source_device",
        "sleep_segments",
        "resting_heart_rate",
        "health payload",
        str(P6_E2E.SYNTHETIC_HEALTH_VALUE_CANARY),
    ]:
        assert forbidden not in combined


def test_p6_static_acceptance_checks_release_and_privacy_gates():
    result = subprocess.run(
        [sys.executable, str(ROOT / "scripts" / "p6_acceptance.py")],
        cwd=ROOT,
        check=True,
        capture_output=True,
        text=True,
    )

    assert result.stdout.strip() == "P6 acceptance checks passed"


@pytest.mark.parametrize(
    "old,new",
    [("结论：**NOT READY**。", "结论：**READY**。")]
    + [
        (f"- [ ] {blocker}", f"- [x] {blocker}")
        for blocker in P6_ACCEPTANCE.PRIVATE_BETA_BLOCKERS
    ],
)
def test_private_beta_gate_fails_closed_when_status_or_blocker_is_mutated(
    tmp_path, monkeypatch, old, new
):
    source = (ROOT / "docs" / "p6_release_gate_checklist.md").read_text(
        encoding="utf-8"
    )
    assert old in source
    release_gate = tmp_path / "docs" / "p6_release_gate_checklist.md"
    release_gate.parent.mkdir()
    release_gate.write_text(source.replace(old, new, 1), encoding="utf-8")
    monkeypatch.setattr(P6_ACCEPTANCE, "ROOT", tmp_path)

    with pytest.raises(AssertionError):
        P6_ACCEPTANCE.require_private_beta_not_ready(
            "docs/p6_release_gate_checklist.md"
        )


def test_private_beta_gate_rejects_additional_ready_conclusion(tmp_path, monkeypatch):
    source = (ROOT / "docs" / "p6_release_gate_checklist.md").read_text(
        encoding="utf-8"
    )
    marker = "\n## Public release gate"
    assert marker in source
    release_gate = tmp_path / "docs" / "p6_release_gate_checklist.md"
    release_gate.parent.mkdir()
    release_gate.write_text(
        source.replace(
            marker,
            "\n补充结论：**Private Beta READY**。\n" + marker,
            1,
        ),
        encoding="utf-8",
    )
    monkeypatch.setattr(P6_ACCEPTANCE, "ROOT", tmp_path)

    with pytest.raises(AssertionError):
        P6_ACCEPTANCE.require_private_beta_not_ready(
            "docs/p6_release_gate_checklist.md"
        )


@pytest.mark.parametrize("location", ["public_section", "document_end"])
def test_private_beta_gate_rejects_ready_declaration_outside_canonical_section(
    tmp_path, monkeypatch, location
):
    source = (ROOT / "docs" / "p6_release_gate_checklist.md").read_text(
        encoding="utf-8"
    )
    ready_declaration = "\n补充结论：**Private Beta READY**。\n"
    if location == "public_section":
        marker = "\n以下逐项映射"
        assert marker in source
        mutated = source.replace(marker, ready_declaration + marker, 1)
    else:
        mutated = source + ready_declaration
    release_gate = tmp_path / "docs" / "p6_release_gate_checklist.md"
    release_gate.parent.mkdir()
    release_gate.write_text(mutated, encoding="utf-8")
    monkeypatch.setattr(P6_ACCEPTANCE, "ROOT", tmp_path)

    with pytest.raises(AssertionError):
        P6_ACCEPTANCE.require_private_beta_not_ready(
            "docs/p6_release_gate_checklist.md"
        )


def test_private_beta_gate_allows_markdown_blank_lines(tmp_path, monkeypatch):
    source = (ROOT / "docs" / "p6_release_gate_checklist.md").read_text(
        encoding="utf-8"
    )
    marker = "结论：**NOT READY**。\n\n"
    assert marker in source
    release_gate = tmp_path / "docs" / "p6_release_gate_checklist.md"
    release_gate.parent.mkdir()
    release_gate.write_text(
        source.replace(marker, "结论：**NOT READY**。\n\n\n\n", 1),
        encoding="utf-8",
    )
    monkeypatch.setattr(P6_ACCEPTANCE, "ROOT", tmp_path)

    P6_ACCEPTANCE.require_private_beta_not_ready(
        "docs/p6_release_gate_checklist.md"
    )


def test_public_release_gate_accepts_canonical_not_ready_section():
    P6_ACCEPTANCE.require_public_release_not_ready(
        "docs/p6_release_gate_checklist.md"
    )


@pytest.mark.parametrize(
    "mutation",
    [
        "replace_conclusion",
        "duplicate_heading",
        "duplicate_not_ready_conclusion",
        "ready_in_section",
        "ready_at_document_end",
        "bare_ready_conclusion_in_section",
        "chinese_public_ready_conclusion_in_section",
        "chinese_public_ready_at_document_end",
    ],
)
def test_public_release_gate_fails_closed_when_canonical_gate_is_bypassed(
    tmp_path, monkeypatch, mutation
):
    source = (ROOT / "docs" / "p6_release_gate_checklist.md").read_text(
        encoding="utf-8"
    )
    heading = "## Public release gate"
    conclusion = "结论：**NOT READY — 禁止标记 public release**。"
    ready_declaration = "补充结论：**Public release READY**。"
    if mutation == "replace_conclusion":
        mutated = source.replace(conclusion, ready_declaration, 1)
    elif mutation == "duplicate_heading":
        mutated = source + f"\n\n{heading}\n"
    elif mutation == "duplicate_not_ready_conclusion":
        mutated = source + f"\n\n{conclusion}\n"
    elif mutation == "ready_in_section":
        marker = "\n以下逐项映射"
        assert marker in source
        mutated = source.replace(marker, f"\n{ready_declaration}\n" + marker, 1)
    elif mutation == "bare_ready_conclusion_in_section":
        marker = "\n以下逐项映射"
        assert marker in source
        mutated = source.replace(marker, "\n结论：**READY**。\n" + marker, 1)
    elif mutation == "chinese_public_ready_conclusion_in_section":
        marker = "\n以下逐项映射"
        assert marker in source
        mutated = source.replace(
            marker, "\n结论：**公开发布 READY**。\n" + marker, 1
        )
    elif mutation == "chinese_public_ready_at_document_end":
        mutated = source + "\n\n补充结论：**公开发布 READY**。\n"
    else:
        mutated = source + f"\n\n{ready_declaration}\n"
    release_gate = tmp_path / "docs" / "p6_release_gate_checklist.md"
    release_gate.parent.mkdir()
    release_gate.write_text(mutated, encoding="utf-8")
    monkeypatch.setattr(P6_ACCEPTANCE, "ROOT", tmp_path)

    with pytest.raises(AssertionError):
        P6_ACCEPTANCE.require_public_release_not_ready(
            "docs/p6_release_gate_checklist.md"
        )


def test_e2e_gate_rejects_sensitive_output_from_real_child_process(
    tmp_path, monkeypatch
):
    sensitive_value = "test-sensitive-child-secret"
    leaking_worker = tmp_path / "leaking-worker.mjs"
    leaking_worker.write_text(
        "console.error(process.env.TEST_SENSITIVE_VALUE);\n", encoding="utf-8"
    )
    monkeypatch.setattr(P6_E2E, "WORKER", leaking_worker)
    guard = P6_E2E.SubprocessPrivacyGuard([sensitive_value])

    with pytest.raises(P6_E2E.E2EError, match="subprocess output violated privacy gate"):
        P6_E2E._run_worker(
            {**os.environ, "TEST_SENSITIVE_VALUE": sensitive_value}, guard
        )


@pytest.mark.parametrize(
    "output_form",
    ["json", "metric_type", "value", "unit", "start_time", "end_time"],
)
def test_e2e_gate_rejects_synthetic_health_values_from_real_child_process(
    tmp_path, monkeypatch, output_form
):
    synthetic_health_canary = {
        "metric_type": "p6_synthetic_metric_canary",
        "value": P6_E2E.SYNTHETIC_HEALTH_VALUE_CANARY,
        "unit": "p6_synthetic_unit_canary",
        "start_time": "2099-12-30T23:58:57+00:00",
        "end_time": "2099-12-31T23:58:57+00:00",
    }
    if output_form == "json":
        child_output = json.dumps(synthetic_health_canary, separators=(",", ":"))
    else:
        child_output = str(synthetic_health_canary[output_form])

    leaking_worker = tmp_path / "health-value-leaking-worker.mjs"
    leaking_worker.write_text(
        "console.error(process.env.TEST_HEALTH_OUTPUT);\n", encoding="utf-8"
    )
    monkeypatch.setattr(P6_E2E, "WORKER", leaking_worker)
    guard = P6_E2E.SubprocessPrivacyGuard(
        P6_E2E._privacy_markers(synthetic_health_canary)
    )

    with pytest.raises(P6_E2E.E2EError, match="subprocess output violated privacy gate"):
        P6_E2E._run_worker(
            {**os.environ, "TEST_HEALTH_OUTPUT": child_output}, guard
        )


def test_e2e_privacy_guard_does_not_treat_generic_json_keys_as_health_leak(
    tmp_path, monkeypatch
):
    synthetic_health_canary = {
        "metric_type": "p6_synthetic_metric_canary",
        "value": P6_E2E.SYNTHETIC_HEALTH_VALUE_CANARY,
        "unit": "p6_synthetic_unit_canary",
        "start_time": "2099-12-30T23:58:57+00:00",
    }
    benign_worker = tmp_path / "benign-worker.mjs"
    benign_worker.write_text(
        'console.error(\'{"value":"ok","unit":"records","start_time":"startup"}\');\n',
        encoding="utf-8",
    )
    monkeypatch.setattr(P6_E2E, "WORKER", benign_worker)
    guard = P6_E2E.SubprocessPrivacyGuard(
        P6_E2E._privacy_markers(synthetic_health_canary)
    )

    P6_E2E._run_worker(os.environ.copy(), guard)
