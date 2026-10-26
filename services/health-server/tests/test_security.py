from __future__ import annotations

import threading

import pytest

from health_server.security import (
    AuthenticationError,
    HMACVerifier,
    ReplayGuard,
    sign_request,
)


BODY = b'{"samples":[{"external_uuid":"raw-id","value":72}]}'
NOW = 1_700_000_000
PATH = "/api/v1/mobile/ingest-batch"


def signed_headers(
    secret: str,
    timestamp: int = NOW,
    device_id: str = "iphone-1",
    method: str = "POST",
    request_target: str = PATH,
    body: bytes = BODY,
):
    signature = sign_request(secret, method, request_target, timestamp, body)
    return {
        "X-Device-Id": device_id,
        "X-Timestamp": str(timestamp),
        "X-Signature": signature,
    }


def verifier():
    return HMACVerifier(
        allowed_devices={"iphone-1": "device-secret"},
        replay_guard=ReplayGuard(),
        timestamp_window_seconds=300,
    )


def test_hmac_verifier_accepts_valid_signature():
    authenticated = verifier().verify(
        method="POST",
        path=PATH,
        body=BODY,
        headers=signed_headers("device-secret"),
        now=NOW,
    )

    assert authenticated.device_id == "iphone-1"


@pytest.mark.parametrize(
    "allowed_devices",
    [{"iphone-1": ""}, {"": "device-secret"}, {"iphone-1": None}, {None: "device-secret"}],
)
def test_hmac_verifier_rejects_empty_device_ids_and_secrets(allowed_devices):
    with pytest.raises(AuthenticationError, match="allowed device"):
        HMACVerifier(
            allowed_devices=allowed_devices,
            replay_guard=ReplayGuard(),
            timestamp_window_seconds=300,
        )


@pytest.mark.parametrize(
    ("headers", "message"),
    [
        (signed_headers("wrong-secret"), "invalid signature"),
        (signed_headers("device-secret", timestamp=NOW - 301), "stale timestamp"),
        (signed_headers("device-secret", device_id="unknown"), "unknown device"),
    ],
)
def test_hmac_verifier_rejects_invalid_stale_and_unknown_devices(headers, message):
    with pytest.raises(AuthenticationError, match=message):
        verifier().verify(
            method="POST",
            path=PATH,
            body=BODY,
            headers=headers,
            now=NOW,
        )


def test_hmac_verifier_rejects_replay_in_same_process():
    guard = ReplayGuard()
    verifier_instance = HMACVerifier(
        allowed_devices={"iphone-1": "device-secret"},
        replay_guard=guard,
        timestamp_window_seconds=300,
    )
    headers = signed_headers("device-secret")

    verifier_instance.verify(method="POST", path=PATH, body=BODY, headers=headers, now=NOW)
    with pytest.raises(AuthenticationError, match="replay"):
        verifier_instance.verify(method="POST", path=PATH, body=BODY, headers=headers, now=NOW)


def test_replay_guard_records_duplicate_requests_atomically():
    guard = ReplayGuard()
    start = threading.Barrier(8)
    accepted = []
    rejected = []

    def record_duplicate() -> None:
        start.wait()
        try:
            guard.check_and_record(
                device_id="iphone-1",
                timestamp=NOW,
                signature="duplicate-signature",
                now=NOW,
                timestamp_window_seconds=300,
            )
        except AuthenticationError:
            rejected.append(True)
        else:
            accepted.append(True)

    threads = [threading.Thread(target=record_duplicate) for _ in range(8)]
    for thread in threads:
        thread.start()
    for thread in threads:
        thread.join()

    assert len(accepted) == 1
    assert len(rejected) == 7
    assert len(guard._seen) == 1


def test_replay_guard_prunes_entries_older_than_hmac_window():
    guard = ReplayGuard()
    verifier_instance = HMACVerifier(
        allowed_devices={"iphone-1": "device-secret"},
        replay_guard=guard,
        timestamp_window_seconds=300,
    )
    first_headers = signed_headers("device-secret", timestamp=NOW)
    second_headers = signed_headers("device-secret", timestamp=NOW + 301)

    verifier_instance.verify(
        method="POST", path=PATH, body=BODY, headers=first_headers, now=NOW
    )
    assert len(guard._seen) == 1

    verifier_instance.verify(
        method="POST", path=PATH, body=BODY, headers=second_headers, now=NOW + 301
    )

    assert len(guard._seen) == 1
    assert next(iter(guard._seen.values())) == NOW + 301


def test_hmac_verifier_signs_query_string_for_get_requests():
    target = "/api/v1/mobile/sync-status?device_id=iphone-1"
    tampered_target = "/api/v1/mobile/sync-status?device_id=attacker"
    headers = signed_headers(
        "device-secret", method="GET", request_target=target, body=b""
    )

    authenticated = verifier().verify(
        method="GET",
        path=target,
        body=b"",
        headers=headers,
        now=NOW,
    )
    assert authenticated.device_id == "iphone-1"

    with pytest.raises(AuthenticationError, match="invalid signature"):
        verifier().verify(
            method="GET",
            path=tampered_target,
            body=b"",
            headers=headers,
            now=NOW,
        )
