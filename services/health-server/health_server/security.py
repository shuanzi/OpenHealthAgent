from __future__ import annotations

import hashlib
import hmac
import threading
from dataclasses import dataclass
from typing import Dict, Mapping, Tuple


class AuthenticationError(ValueError):
    """Raised when device authentication fails."""


@dataclass(frozen=True)
class AuthenticatedDevice:
    device_id: str


class ReplayGuard:
    def __init__(self) -> None:
        self._seen: Dict[Tuple[str, int, str], int] = {}
        self._lock = threading.Lock()

    def check_and_record(
        self,
        device_id: str,
        timestamp: int,
        signature: str,
        now: int,
        timestamp_window_seconds: int,
    ) -> None:
        with self._lock:
            self._prune_expired(
                now=now, timestamp_window_seconds=timestamp_window_seconds
            )
            key = (device_id, timestamp, signature)
            if key in self._seen:
                raise AuthenticationError("replay detected")
            self._seen[key] = timestamp

    def _prune_expired(self, now: int, timestamp_window_seconds: int) -> None:
        oldest_acceptable_timestamp = now - timestamp_window_seconds
        self._seen = {
            key: seen_timestamp
            for key, seen_timestamp in self._seen.items()
            if seen_timestamp >= oldest_acceptable_timestamp
        }


class HMACVerifier:
    def __init__(
        self,
        allowed_devices: Mapping[str, str],
        replay_guard: ReplayGuard,
        timestamp_window_seconds: int = 300,
    ) -> None:
        self.allowed_devices = dict(allowed_devices)
        for device_id, secret in self.allowed_devices.items():
            if (
                not isinstance(device_id, str)
                or not isinstance(secret, str)
                or not device_id.strip()
                or not secret.strip()
            ):
                raise AuthenticationError(
                    "allowed device ids and secrets must be non-empty strings"
                )
        self.replay_guard = replay_guard
        self.timestamp_window_seconds = timestamp_window_seconds

    def verify(
        self,
        method: str,
        path: str,
        body: bytes,
        headers: Mapping[str, str],
        now: int,
    ) -> AuthenticatedDevice:
        normalized_headers = _normalize_headers(headers)
        device_id = _required_header(normalized_headers, "x-device-id")
        timestamp_text = _required_header(normalized_headers, "x-timestamp")
        signature = _required_header(normalized_headers, "x-signature")

        if device_id not in self.allowed_devices:
            raise AuthenticationError("unknown device")
        try:
            timestamp = int(timestamp_text)
        except ValueError as exc:
            raise AuthenticationError("invalid timestamp") from exc
        if abs(now - timestamp) > self.timestamp_window_seconds:
            raise AuthenticationError("stale timestamp")

        expected = sign_request(
            secret=self.allowed_devices[device_id],
            method=method,
            request_target=path,
            timestamp=timestamp,
            body=body,
        )
        if not hmac.compare_digest(expected, signature):
            raise AuthenticationError("invalid signature")

        self.replay_guard.check_and_record(
            device_id=device_id,
            timestamp=timestamp,
            signature=signature,
            now=now,
            timestamp_window_seconds=self.timestamp_window_seconds,
        )
        return AuthenticatedDevice(device_id=device_id)


def sign_request(
    secret: str, method: str, request_target: str, timestamp: int, body: bytes
) -> str:
    """Sign the raw HTTP request target, including any query string.

    Callers must pass the exact path-and-query target used on the wire, for
    example ``/api/v1/mobile/sync-status?device_id=iphone-1``. Signing only
    the path would leave HMAC-protected GET query parameters mutable.
    """
    body_hash = hashlib.sha256(body).hexdigest()
    canonical = "%s\n%s\n%s\n%s" % (
        method.upper(),
        request_target,
        timestamp,
        body_hash,
    )
    return hmac.new(
        secret.encode("utf-8"), canonical.encode("utf-8"), hashlib.sha256
    ).hexdigest()


def _normalize_headers(headers: Mapping[str, str]) -> Dict[str, str]:
    return {str(key).lower(): str(value) for key, value in headers.items()}


def _required_header(headers: Mapping[str, str], name: str) -> str:
    value = headers.get(name)
    if not value:
        raise AuthenticationError("missing %s" % name)
    return value
