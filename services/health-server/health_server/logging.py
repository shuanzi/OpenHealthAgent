from __future__ import annotations

from typing import Any


RAW_PAYLOAD_KEYS = {
    "payload",
    "raw_payload",
    "raw_sample_dump",
    "samples",
    "workouts",
    "sleep_segments",
}

SENSITIVE_KEYS = {
    "authorization",
    "external_uuid",
    "password",
    "secret",
    "signature",
    "token",
}


def redact_for_log(value: Any) -> Any:
    if isinstance(value, dict):
        redacted = {}
        for key, item in value.items():
            normalized = str(key).lower()
            if normalized in RAW_PAYLOAD_KEYS or normalized in SENSITIVE_KEYS:
                redacted[key] = "[REDACTED]"
            else:
                redacted[key] = redact_for_log(item)
        return redacted
    if isinstance(value, list):
        return [redact_for_log(item) for item in value]
    return value
