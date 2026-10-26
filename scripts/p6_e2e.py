#!/usr/bin/env python3
"""P6 isolated E2E harness using real loopback HTTP and the actual Node worker.

The final report intentionally contains only pass/fail evidence, counts, and
status labels. It never prints request bodies, health values, device ids, or
secrets.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import os
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SERVER_ROOT = ROOT / "services" / "health-server"
WORKER = ROOT / "packages" / "openclaw-health" / "bin" / "openclaw-health-worker.mjs"
FIXTURE = ROOT / "fixtures" / "ingest_batch_sample.json"
SYNTHETIC_HEALTH_VALUE_CANARY = 7319.4826
HEALTH_PAYLOAD_FIELD_KEYS = frozenset(
    {
        "metric_type",
        "original_type",
        "value",
        "unit",
        "start_time",
        "end_time",
        "workout_type",
        "duration_sec",
        "total_energy_kcal",
        "distance_m",
        "avg_heart_rate",
        "max_heart_rate",
        "stage",
    }
)
DISTINCTIVE_HEALTH_PAYLOAD_FIELD_KEYS = HEALTH_PAYLOAD_FIELD_KEYS - {
    "value",
    "unit",
    "start_time",
    "end_time",
    "stage",
}


class E2EError(RuntimeError):
    pass


class SubprocessPrivacyGuard:
    """Fail closed when captured output contains a configured sensitive marker."""

    def __init__(self, sensitive_markers) -> None:
        self._markers = tuple(
            marker.casefold()
            for marker in sensitive_markers
            if isinstance(marker, str) and marker
        )
        self._captured = []

    def capture(self, *outputs) -> None:
        for output in outputs:
            if isinstance(output, bytes):
                output = output.decode("utf-8", errors="replace")
            if output:
                self._captured.append(output)

    def require_clean(self) -> None:
        combined = "\n".join(self._captured).casefold()
        if any(marker in combined for marker in self._markers):
            raise E2EError("subprocess output violated privacy gate")


def _privacy_markers(payload, *credentials: str) -> set[str]:
    markers = {
        *credentials,
        "device_id",
        "batch_id",
        "context_id",
        "event_id",
        "report_id",
        "external_uuid",
        "source_device",
        '"samples"',
        '"workouts"',
        '"sleep_segments"',
        *(json.dumps(key) for key in DISTINCTIVE_HEALTH_PAYLOAD_FIELD_KEYS),
    }

    def collect(value) -> None:
        if isinstance(value, dict):
            for key, nested in value.items():
                if key in {
                    "device_id",
                    "batch_id",
                    "external_uuid",
                    "source_device",
                    "source_name",
                } and isinstance(nested, str):
                    markers.add(nested)
                if key in HEALTH_PAYLOAD_FIELD_KEYS:
                    # Match a minified JSON field/value pair without treating
                    # common numbers or short units as standalone secrets.
                    encoded_key = json.dumps(key)
                    encoded_value = json.dumps(nested, separators=(",", ":"))
                    markers.add(f"{encoded_key}:{encoded_value}")
                    markers.add(f"{encoded_key}: {encoded_value}")
                    if isinstance(nested, str) and len(nested) >= 8:
                        markers.add(nested)
                    if nested == SYNTHETIC_HEALTH_VALUE_CANARY:
                        markers.add(str(SYNTHETIC_HEALTH_VALUE_CANARY))
                collect(nested)
        elif isinstance(value, list):
            for nested in value:
                collect(nested)

    collect(payload)
    return markers


def _free_loopback_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as probe:
        probe.bind(("127.0.0.1", 0))
        return int(probe.getsockname()[1])


def _signature(secret: str, method: str, target: str, timestamp: int, body: bytes) -> str:
    body_hash = hashlib.sha256(body).hexdigest()
    canonical = f"{method.upper()}\n{target}\n{timestamp}\n{body_hash}"
    return hmac.new(secret.encode(), canonical.encode(), hashlib.sha256).hexdigest()


def _json_request(
    base_url: str,
    method: str,
    target: str,
    *,
    payload=None,
    headers=None,
    timeout: float = 3,
):
    body = b"" if payload is None else json.dumps(payload, separators=(",", ":")).encode()
    request_headers = {"Accept": "application/json", **(headers or {})}
    if payload is not None:
        request_headers["Content-Type"] = "application/json"
    request = urllib.request.Request(
        base_url + target,
        data=body if payload is not None else None,
        headers=request_headers,
        method=method,
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.status, json.loads(response.read().decode())
    except urllib.error.HTTPError as exc:
        raise E2EError("loopback HTTP request rejected") from exc
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise E2EError("loopback HTTP request unavailable") from exc


class SimulatedIOS:
    def __init__(self, base_url: str, device_id: str, secret: str) -> None:
        self.base_url = base_url
        self.device_id = device_id
        self.secret = secret
        self.pending = []
        self._timestamp = int(time.time())

    def enqueue(self, payload) -> None:
        self.pending.append(payload)

    def upload_next(self):
        if not self.pending:
            raise E2EError("simulated iOS queue unexpectedly empty")
        payload = self.pending[0]
        body = json.dumps(payload, separators=(",", ":")).encode()
        target = "/api/v1/mobile/ingest-batch"
        self._timestamp += 1
        headers = {
            "Content-Type": "application/json",
            "X-Device-ID": self.device_id,
            "X-Timestamp": str(self._timestamp),
            "X-Signature": _signature(
                self.secret, "POST", target, self._timestamp, body
            ),
        }
        request = urllib.request.Request(
            self.base_url + target,
            data=body,
            headers=headers,
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=1) as response:
                result = json.loads(response.read().decode())
                status = response.status
        except urllib.error.HTTPError as exc:
            raise E2EError("simulated iOS upload rejected") from exc
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            raise E2EError("simulated iOS upload unavailable") from exc
        if status != 202:
            raise E2EError("simulated iOS upload returned unexpected status")
        self.pending.pop(0)
        return result


def _wait_for_server(base_url: str, process: subprocess.Popen) -> None:
    for _ in range(100):
        if process.poll() is not None:
            raise E2EError("health-server failed to start")
        try:
            status, result = _json_request(base_url, "GET", "/healthz", timeout=0.2)
            if status == 200 and result.get("status") == "ok":
                return
        except E2EError:
            pass
        time.sleep(0.05)
    raise E2EError("health-server startup timed out")


def _run_worker(env, privacy_guard: SubprocessPrivacyGuard) -> None:
    result = subprocess.run(
        ["node", str(WORKER), "--pull-once"],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        timeout=30,
    )
    privacy_guard.capture(result.stdout, result.stderr)
    privacy_guard.require_clean()
    if result.returncode != 0:
        raise E2EError("OpenClaw worker recovery failed")


def _run_forbidden_guard(env, privacy_guard: SubprocessPrivacyGuard) -> None:
    source = """
import { guardCapability } from './packages/openclaw-health/lib/guard.mjs';
import { clientFromEnv } from './packages/openclaw-health/lib/client.mjs';
const client = clientFromEnv();
let refused = false;
try {
  await guardCapability('health.write', {
    requestId: 'p6-high-risk-refusal',
    audit: (record) => client.audit(record),
  });
} catch (error) {
  if (error?.code !== 'forbidden_capability') throw error;
  refused = true;
}
if (!refused) throw new Error('guard did not refuse capability');
"""
    result = subprocess.run(
        ["node", "--input-type=module", "--eval", source],
        cwd=ROOT,
        env=env,
        capture_output=True,
        text=True,
        timeout=15,
    )
    privacy_guard.capture(result.stdout, result.stderr)
    privacy_guard.require_clean()
    if result.returncode != 0:
        raise E2EError("high-risk guard verification failed")


def _fetch_context(base_url: str, token: str):
    status, context = _json_request(
        base_url,
        "GET",
        "/api/v1/openclaw/context?days=7&scope=summary",
        headers={"X-OpenClaw-Token": token},
    )
    if status != 200:
        raise E2EError("aggregated context request failed")
    return context


def _db_scalar(db_path: Path, query: str, params=()):
    with sqlite3.connect(db_path) as connection:
        row = connection.execute(query, params).fetchone()
    return row[0] if row else None


def _require(condition: bool, label: str) -> None:
    if not condition:
        raise E2EError(label)


def run() -> dict:
    device_id = "p6-simulated-ios"
    device_secret = "p6-device-secret-not-for-deployment"
    openclaw_token = "p6-openclaw-token-not-for-deployment"
    port = _free_loopback_port()
    base_url = f"http://127.0.0.1:{port}"

    with tempfile.TemporaryDirectory(prefix="openhealthagent-p6-") as temporary:
        temp = Path(temporary)
        db_path = temp / "health.db"
        inbox_dir = temp / "inbox"
        env = {
            **os.environ,
            "PYTHONPATH": str(SERVER_ROOT),
            "HEALTH_SERVER_ENV": "test",
            "HEALTH_SERVER_ENCRYPTION_MODE": "plaintext",
            "HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE": "true",
            "HEALTH_SERVER_DB_PATH": str(db_path),
            "HEALTH_SERVER_INBOX_DIR": str(inbox_dir),
            "HEALTH_SERVER_ALLOWED_DEVICES": json.dumps(
                {device_id: device_secret}, separators=(",", ":")
            ),
            "HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN": openclaw_token,
            "HEALTH_SERVER_BASE_URL": base_url,
        }
        simulated_ios = SimulatedIOS(base_url, device_id, device_secret)
        happy_payload = json.loads(FIXTURE.read_text(encoding="utf-8"))
        happy_payload["device_id"] = device_id
        happy_payload["batch_id"] = "p6-happy"
        happy_payload["samples"][0]["value"] = SYNTHETIC_HEALTH_VALUE_CANARY
        privacy_guard = SubprocessPrivacyGuard(
            _privacy_markers(
                happy_payload, device_id, device_secret, openclaw_token, "p6-delete"
            )
        )
        simulated_ios.enqueue(happy_payload)

        offline_retry_observed = False
        try:
            simulated_ios.upload_next()
        except E2EError as exc:
            offline_retry_observed = str(exc) == "simulated iOS upload unavailable"
        _require(offline_retry_observed and len(simulated_ios.pending) == 1, "offline retry evidence missing")

        server_stdout = tempfile.TemporaryFile()
        server_stderr = tempfile.TemporaryFile()
        try:
            process = subprocess.Popen(
                [
                    sys.executable,
                    "-m",
                    "uvicorn",
                    "health_server.app:app",
                    "--host",
                    "127.0.0.1",
                    "--port",
                    str(port),
                    "--log-level",
                    "warning",
                ],
                cwd=ROOT,
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=server_stdout,
                stderr=server_stderr,
            )
        except BaseException:
            server_stdout.close()
            server_stderr.close()
            raise
        try:
            _wait_for_server(base_url, process)
            happy_response = simulated_ios.upload_next()
            _require(happy_response.get("status") == "accepted", "happy upload not accepted")

            # The exact same batch is retried with a fresh HMAC timestamp.
            simulated_ios.enqueue(happy_payload)
            duplicate_response = simulated_ios.upload_next()
            _require(
                duplicate_response.get("batch_id") == happy_response.get("batch_id"),
                "duplicate batch response mismatch",
            )
            accepted_after_duplicate = _db_scalar(
                db_path, "SELECT COUNT(*) FROM ingest_batches WHERE status = 'accepted'"
            )
            _require(accepted_after_duplicate == 1, "duplicate batch was persisted twice")

            context = _fetch_context(base_url, openclaw_token)
            partial_visible = (
                context.get("data_quality", {}).get("authorization_status") == "partial"
                and context.get("data_quality", {}).get("partial_authorization") is True
            )
            _require(partial_visible, "partial authorization was not visible")

            backlog_before = _db_scalar(
                db_path, "SELECT COUNT(*) FROM event_outbox WHERE status = 'pending'"
            )
            _require(backlog_before > 0, "offline OpenClaw backlog was not retained")
            _run_worker(env, privacy_guard)
            backlog_after_first_recovery = _db_scalar(
                db_path, "SELECT COUNT(*) FROM event_outbox WHERE status = 'pending'"
            )
            _require(backlog_after_first_recovery == 0, "OpenClaw backlog did not recover")

            delete_payload = {
                "device_id": device_id,
                "batch_id": "p6-delete",
                "sent_at": happy_payload["sent_at"],
                "source": "healthkit",
                "samples": [
                    {
                        **happy_payload["samples"][0],
                        "operation": "delete",
                        "value": None,
                        "unit": None,
                    }
                ],
                "workouts": [],
                "sleep_segments": [],
            }
            previous_summary_time = _db_scalar(
                db_path,
                "SELECT generated_at FROM health_daily_summary WHERE local_date = ?",
                ("2026-06-22",),
            )
            time.sleep(0.002)
            simulated_ios.enqueue(delete_payload)
            simulated_ios.upload_next()
            tombstone_count = _db_scalar(
                db_path,
                "SELECT COUNT(*) FROM health_samples WHERE is_deleted = 1",
            )
            rebuilt_summary_time = _db_scalar(
                db_path,
                "SELECT generated_at FROM health_daily_summary WHERE local_date = ?",
                ("2026-06-22",),
            )
            _require(tombstone_count == 1, "delete tombstone missing")
            _require(
                rebuilt_summary_time is not None
                and rebuilt_summary_time != previous_summary_time,
                "summary was not rebuilt after delete",
            )
            _run_worker(env, privacy_guard)
            _run_forbidden_guard(env, privacy_guard)

            final_backlog = _db_scalar(
                db_path, "SELECT COUNT(*) FROM event_outbox WHERE status = 'pending'"
            )
            insight_count = _db_scalar(
                db_path,
                "SELECT COUNT(*) FROM insights WHERE insight_type = 'today_brief'",
            )
            ack_count = _db_scalar(
                db_path, "SELECT COUNT(*) FROM audit_log WHERE action = 'event.ack'"
            )
            tool_audit_count = _db_scalar(
                db_path, "SELECT COUNT(*) FROM audit_log WHERE action = 'tool.call'"
            )
            blocked_count = _db_scalar(
                db_path,
                """
                SELECT COUNT(*) FROM audit_log
                WHERE action = 'tool.call' AND metadata_json LIKE '%\"status\": \"blocked\"%'
                """,
            )
            accepted_batches = _db_scalar(
                db_path, "SELECT COUNT(*) FROM ingest_batches WHERE status = 'accepted'"
            )
            _require(final_backlog == 0, "final event backlog did not converge")
            _require(insight_count > 0 and ack_count > 0 and tool_audit_count > 0, "Today Brief audit chain missing")
            _require(blocked_count == 1, "blocked high-risk audit missing")
            _require(accepted_batches == 2, "unexpected persisted batch count")
            _require((inbox_dir / "openclaw" / "today-brief.json").is_file(), "Today Brief artifact missing")

            return {
                "result": "passed",
                "simulated_ios_hmac_upload": "passed",
                "server_offline_retry": "passed",
                "openclaw_offline_backlog_recovery": "passed",
                "duplicate_batch_idempotency": "passed",
                "delete_tombstone_summary_rebuild": "passed",
                "partial_authorization_visible": "passed",
                "today_brief_ack_audit": "passed",
                "high_risk_capability_refused": "passed",
                "subprocess_output_privacy_scan": "passed",
                "persisted_batch_count": accepted_batches,
                "final_event_backlog_count": final_backlog,
                "today_brief_count": insight_count,
                "ack_audit_count": ack_count,
                "blocked_audit_count": blocked_count,
            }
        finally:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
            for output in (server_stdout, server_stderr):
                output.flush()
                output.seek(0)
                privacy_guard.capture(output.read())
                output.close()
            privacy_guard.require_clean()


def main() -> int:
    try:
        report = run()
    except E2EError as exc:
        print(json.dumps({"result": "failed", "check": str(exc)}, sort_keys=True))
        return 1
    print(json.dumps(report, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
