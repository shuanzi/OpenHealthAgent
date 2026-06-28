from __future__ import annotations

import json

from health_server.logging import redact_for_log


def test_log_redaction_removes_raw_payload_and_sensitive_values():
    redacted = redact_for_log(
        {
            "message": "accepted",
            "samples": [{"external_uuid": "raw-sample-uuid", "value": 72}],
            "metadata": {
                "token": "secret-token",
                "external_uuid": "another-raw-id",
                "safe_count": 2,
            },
        }
    )

    serialized = json.dumps(redacted, sort_keys=True)
    assert "accepted" in serialized
    assert "safe_count" in serialized
    assert "raw-sample-uuid" not in serialized
    assert "another-raw-id" not in serialized
    assert "secret-token" not in serialized
    assert redacted["samples"] == "[REDACTED]"
    assert redacted["metadata"]["token"] == "[REDACTED]"
