from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]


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
    combined = (result.stdout + result.stderr).lower()
    for forbidden in [
        "external_uuid",
        "source_device",
        "sleep_segments",
        "resting_heart_rate",
        "health payload",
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
