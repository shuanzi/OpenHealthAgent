import json
import secrets
import sys
import time
import uuid
from email.message import Message
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "deployment/railway/rw3-private"))
import protocol
import receiver


@pytest.fixture
def event():
    return {"event_id": str(uuid.uuid4()), "affected_dates": ["2026-01-01"],
            "type": "health.daily.updated", "context_ref": "summary/7d"}


def test_only_authentic_light_events_are_accepted(monkeypatch, tmp_path, event):
    monkeypatch.setattr(receiver, "DB", str(tmp_path / "receiver.db"))
    receiver.initialize()
    key = secrets.token_hex(32)
    body = json.dumps(event).encode()

    def headers(payload, offset=0):
        msg = Message()
        for name, value in protocol.headers_for(payload, key, int(time.time()) + offset).items():
            msg[name] = value
        return msg

    assert receiver.receive(headers(body), body + b" ", key) == 401
    assert receiver.receive(headers(body, -301), body, key) == 401
    double = headers(body)
    double["X-RW3-Signature"] = double["X-RW3-Signature"]
    assert receiver.receive(double, body, key) == 401
    for extra in ({"value": 42}, {"type": "health.raw.ingested"}, {"context_ref": "http://external.invalid"}):
        invalid = json.dumps({**event, **extra}).encode()
        assert receiver.receive(headers(invalid), invalid, key) == 400
    original = headers(body)
    assert receiver.receive(original, body, key) == 202
    assert receiver.receive(original, body, key) == 409
    assert receiver.receive(headers(body), body, key) == 200
    conflict = json.dumps({**event, "affected_dates": []}).encode()
    assert receiver.receive(headers(conflict), conflict, key) == 409


@pytest.mark.parametrize("status", [202, 302, 401, 429, 503])
def test_one_signed_attempt_per_lease(monkeypatch, event, status):
    nonces = []
    def post(body, headers):
        nonces.append(headers["X-RW3-Nonce"])
        return status

    monkeypatch.setattr(protocol, "post", post)
    secret = secrets.token_hex(32)
    assert protocol.deliver_once(event, secret) == str(status)
    assert len(nonces) == 1


def test_metadata_receiver_rejects_preexisting_health_body(monkeypatch, tmp_path):
    import sqlite3
    path=str(tmp_path/'receipts.db')
    monkeypatch.setattr(receiver,'DB',path)
    receiver.initialize()
    with sqlite3.connect(path) as db:
        db.execute('INSERT INTO receipts VALUES (?,?,?)',('fixture','digest','synthetic health body'))
    monkeypatch.setenv('RW4_METADATA_ONLY','1')
    with pytest.raises(RuntimeError,match='fresh receipt store'):
        receiver.initialize()


@pytest.mark.parametrize("host", ["127.0.0.1", "::1"])
def test_private_receiver_accepts_ipv4_and_ipv6_without_bypassing_auth(host):
    import http.client
    from concurrent.futures import ThreadPoolExecutor
    from contextlib import closing

    with receiver.DualStackHTTPServer(("::", 0), receiver.Handler) as server:
        server.signing_secret = secrets.token_hex(32)
        server.timeout = 3
        with ThreadPoolExecutor(max_workers=1) as pool:
            request = pool.submit(server.handle_request)
            with closing(http.client.HTTPConnection(host, server.server_port, timeout=3)) as client:
                client.request("POST", protocol.HOOK, body=b"{}")
                response = client.getresponse()
                assert response.status == 401
                response.read()
            request.result(timeout=3)
