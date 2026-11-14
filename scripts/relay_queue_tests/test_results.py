"""Local synthetic result transport and protocol gates."""
from dataclasses import replace
import json
from pathlib import Path
import sqlite3

from cryptography.hazmat.primitives.asymmetric import ed25519, x25519
import pytest

from health_server.relay_api import RelayApp
from health_server.relay_config import RelayConfig, RelayConfigError, pairing_mapping, parse_pairing
from health_server.relay_crypto import (RESULT_TTL, ProtocolError, b64, canonical, open_result,
                                       seal_batch, seal_result, sign_receipt, unb64, verify_result)
from health_server.relay_queue import MIN_FREE, RETENTION, RelayQueue
from test_api import call, headers
from test_queue import keys, setup, uid

ROOT = Path(__file__).resolve().parents[2]
DAYS = [
    {'date': '2027-01-12', 'steps_x100': 123400, 'sleep_centi_hours': None},
    {'date': '2027-01-14', 'steps_x100': 0, 'sleep_centi_hours': 100},
]


def public(key):
    return key.public_key().public_bytes_raw()


def new_pairing(warehouse, *, base=None, results=True):
    device = ed25519.Ed25519PrivateKey.generate()
    receipt = ed25519.Ed25519PrivateKey.generate()
    upload_recipient = x25519.X25519PrivateKey.generate()
    result_recipient = x25519.X25519PrivateKey.generate()
    result_signer = ed25519.Ed25519PrivateKey.generate()
    if base:
        base_fields = {key: base[key] for key in ('warehouse_id', 'device_id', 'recipient_key_id', 'recipient_public')}
    else:
        base_fields = dict(warehouse_id=warehouse, device_id=uid(), recipient_key_id=uid(),
                           recipient_public=b64(public(upload_recipient)))
    pairing = dict(base_fields, pairing_epoch=uid(), device_signing_key_id=uid(), receipt_key_id=uid(),
                   device_public=b64(public(device)), receipt_public=b64(public(receipt)))
    if results:
        pairing.update(result_recipient_key_id=uid(), result_signing_key_id=uid(),
                       result_recipient_public=b64(public(result_recipient)),
                       result_signing_public=b64(public(result_signer)))
    return pairing, device, receipt, result_recipient, result_signer


@pytest.fixture
def results(tmp_path):
    from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

    warehouse = uid()
    owner = new_pairing(warehouse)
    scopes = [owner, new_pairing(warehouse), new_pairing(warehouse, base=owner[0]), new_pairing(warehouse, results=False)]
    uploads = [
        dict(warehouse_id=warehouse, device_id=scope[0]['device_id'], pairing_epoch=scope[0]['pairing_epoch'],
             principal_id=uid(), key_id=uid(), role='upload', secret=b64(ChaCha20Poly1305.generate_key()))
        for scope in scopes
    ]
    consumer = dict(warehouse_id=warehouse, principal_id=uid(), key_id=uid(), role='consumer',
                    secret=b64(ChaCha20Poly1305.generate_key()))
    config = RelayConfig.from_mapping(
        dict(profile='relay-results-synthetic', synthetic_only=True, warehouse_id=warehouse,
             volume_id=uid(), pairings=[scope[0] for scope in scopes], credentials=[*uploads, consumer]),
        tmp_path / 'results-queue')
    RelayQueue.initialize(config)
    clock = [1800000000]
    queue = RelayQueue(config, clock=lambda: clock[0])
    return queue, RelayApp(queue), scopes, clock


def commit(queue, scope, index=0):
    pairing = queue.config.pairings[index]
    upload, consumer = queue.config.credentials[index], queue.config.credentials[-1]
    _, device, receipt_signer, *_ = scope
    data = seal_batch({'device_id': pairing.device_id, 'batch_id': uid()}, pairing, device)
    _, a1 = queue.enqueue(upload, data)
    eid = a1['envelope_id']
    lease = queue.claim(consumer)
    assert lease['envelope_id'] == eid
    signed = sign_receipt(data, pairing, receipt_signer, uid())
    a2 = queue.submit_receipt(consumer, eid, lease['lease_id'], signed)
    return a1, a2, signed


def plaintext_vector():
    return json.loads((ROOT / 'fixtures/relay_result_v1_vectors.json').read_text())


def test_common_result_vector_and_binding():
    fixture = plaintext_vector()
    pairing = parse_pairing(fixture['pairing'])
    key = x25519.X25519PrivateKey.from_private_bytes(unb64(fixture['recipient_private_b64u'], 32))
    raw = unb64(fixture['envelope_b64u'])
    expiry = fixture['expires_at']
    binding = fixture['receipt']
    opened = open_result(raw, pairing, key, binding, now=expiry - 1)
    assert opened['daily_metrics'] == fixture['daily_metrics']
    assert opened['completed_at'] == fixture['completed_at']
    assert opened['commit_id'] == binding['commit_id']
    with pytest.raises(ProtocolError):
        open_result(raw, pairing, key, dict(binding, commit_id=uid()), now=expiry - 1)
    with pytest.raises(ProtocolError):
        open_result(raw, pairing, key, binding, now=expiry)
    with pytest.raises(ProtocolError):
        open_result(raw, pairing, x25519.X25519PrivateKey.generate(), binding, now=expiry - 1)
    tampered = json.loads(raw)
    tampered['header']['expires_at'] -= 1
    with pytest.raises(ProtocolError):
        verify_result(canonical(tampered), pairing)


@pytest.mark.parametrize('days', [[{'date': '2027-02-29', 'steps_x100': 0, 'sleep_centi_hours': None}],
                                  [{'date': '2027-01-01', 'steps_x100': False, 'sleep_centi_hours': None}],
                                  [{'date': '2027-01-01', 'steps_x100': 0, 'sleep_centi_hours': -1}],
                                  [DAYS[1], DAYS[0]], [DAYS[0], DAYS[0]]])
def test_noncanonical_metric_semantics_rejected(days):
    fixture = plaintext_vector()
    key = ed25519.Ed25519PrivateKey.from_private_bytes(unb64(fixture['signing_private_b64u'], 32))
    with pytest.raises(ProtocolError):
        seal_result(fixture['receipt'], fixture['completed_at'], days, parse_pairing(fixture['pairing']),
                    key.sign, expires_at=fixture['expires_at'])


def test_result_http_and_existing_object_scope_gates(results):
    queue, app, scopes, clock = results
    owner, other, other_epoch, old, consumer = queue.config.credentials
    pairing = queue.config.pairings[0]
    now = clock[0]
    a1, a2, signed = commit(queue, scopes[0])
    assert 'receipt_expires_at' not in a1
    assert a2['receipt_expires_at'] == now + RETENTION
    assert a2['expires_at'] == a1['expires_at']
    assert a2['receipt'] == json.loads(signed)
    path = f"/relay/v1/envelopes/{a1['envelope_id']}/result"
    body = seal_result(a2['receipt'], now, DAYS, pairing, scopes[0][-1].sign, expires_at=now + RESULT_TTL)

    assert call(app, 'GET', '/healthz').json() == {'status': 'ok'}
    assert call(app, 'DELETE', path).status_code == 405
    assert call(app, 'PATCH', path.removesuffix('/result')).status_code == 405
    assert call(app, 'GET', path + '?scope=any').status_code == 404
    assert call(app, 'GET', '/relay/v1/results', credential=owner, now=now).status_code == 404
    assert call(app, 'GET', '/local/v1/tasks/claim', credential=owner, now=now).status_code == 404
    assert call(app, 'GET', path, now=now).status_code == 401
    assert call(app, 'GET', path, credential=consumer, now=now).status_code == 401
    assert call(app, 'POST', path, body=body, credential=owner, now=now).status_code == 401
    assert call(app, 'GET', path, credential=owner, now=now).status_code == 404
    assert call(app, 'POST', path, body=b'x' * 8193, credential=consumer, now=now).status_code == 413

    uploaded = call(app, 'POST', path, body=body, credential=consumer, now=now)
    assert uploaded.status_code == 200 and not uploaded.content
    assert uploaded.headers['cache-control'] == 'no-store'
    signed_headers = headers(owner, 'GET', path, b'', now)
    first = call(app, 'GET', path, now=now, extra=signed_headers)
    assert first.status_code == 200 and first.content == body
    assert first.headers['cache-control'] == 'no-store'
    assert call(app, 'GET', path, now=now, extra=signed_headers).status_code == 409
    for unrelated in (other, other_epoch, old):
        denied = call(app, 'GET', path, credential=unrelated, now=now)
        assert denied.status_code == 404 and denied.headers['cache-control'] == 'no-store'
        assert denied.json() == {'error': 'relay_request_rejected'}
    assert call(app, 'GET', path, credential=owner, now=now).content == body
    assert open_result(body, pairing, scopes[0][-2], a2['receipt'], now=now)['daily_metrics'] == DAYS

    old_a1, old_a2, old_receipt = commit(queue, scopes[-1], index=3)
    assert 'receipt_expires_at' not in old_a2
    assert old_a2['receipt'] == json.loads(old_receipt)
    old_path = f"/relay/v1/envelopes/{old_a1['envelope_id']}/result"
    assert call(app, 'POST', old_path, body=body, credential=consumer, now=now).status_code == 404
    assert call(app, 'GET', old_path, credential=old, now=now).status_code == 404

    with sqlite3.connect(queue.db_path) as db:
        assert db.execute('SELECT body FROM results').fetchall() == [(body,)]
        assert db.execute("SELECT count(*) FROM envelopes WHERE state='committed' AND envelope IS NULL").fetchone()[0] == 2


def test_uncommitted_and_revoked_results_are_unavailable(results):
    queue, app, scopes, clock = results
    upload, consumer = queue.config.credentials[0], queue.config.credentials[-1]
    _, device, receipt_signer, _, result_signer = scopes[0]
    pairing = queue.config.pairings[0]
    raw = seal_batch({'device_id': pairing.device_id, 'batch_id': uid()}, pairing, device)
    _, a1 = queue.enqueue(upload, raw)
    eid = a1['envelope_id']
    now = clock[0]
    a2 = json.loads(sign_receipt(raw, pairing, receipt_signer, uid()))
    result = seal_result(a2, now, DAYS, pairing, result_signer, expires_at=now + RESULT_TTL)
    path = f'/relay/v1/envelopes/{eid}/result'
    assert call(app, 'POST', path, body=result, credential=consumer, now=now).status_code == 404
    lease = queue.claim(consumer)
    queue.submit_receipt(consumer, eid, lease['lease_id'], canonical(a2))
    corrupted = json.loads(result)
    corrupted['signature'] = b64(bytes(64))
    assert call(app, 'POST', path, body=canonical(corrupted), credential=consumer, now=now).status_code == 401
    assert call(app, 'POST', path, body=result, credential=consumer, now=now).status_code == 200
    queue.revoke_device(pairing.device_id, pairing.pairing_epoch)
    assert call(app, 'GET', path, credential=upload, now=now).status_code == 401
    assert call(app, 'POST', path, body=result, credential=consumer, now=now).status_code == 401
    with sqlite3.connect(queue.db_path) as db:
        assert db.execute('SELECT count(body) FROM results').fetchone()[0] == 0


def test_result_limits_and_fixed_expiry_do_not_change_a2(results, monkeypatch):
    import health_server.relay_queue as module

    queue, app, scopes, clock = results
    upload, consumer = queue.config.credentials[0], queue.config.credentials[-1]
    pairing = queue.config.pairings[0]
    a1, a2, _ = commit(queue, scopes[0])
    now = clock[0]
    expiry = now + RESULT_TTL
    path = f"/relay/v1/envelopes/{a1['envelope_id']}/result"
    signer = scopes[0][-1]
    too_late = seal_result(a2['receipt'], now, DAYS, pairing, signer, expires_at=expiry + 1)
    assert call(app, 'POST', path, body=too_late, credential=consumer, now=now).status_code == 404
    raw = seal_result(a2['receipt'], now, DAYS, pairing, signer, expires_at=expiry)
    queue.free_bytes = lambda: MIN_FREE
    assert call(app, 'POST', path, body=raw, credential=consumer, now=now).status_code == 507
    queue.free_bytes = lambda: 2**30
    monkeypatch.setattr(module, 'MAX_RESULT_COUNT', 1)
    assert call(app, 'POST', path, body=raw, credential=consumer, now=now).status_code == 200
    other_a1, other_a2, _ = commit(queue, scopes[0])
    other_path = f"/relay/v1/envelopes/{other_a1['envelope_id']}/result"
    other_raw = seal_result(other_a2['receipt'], now, DAYS, pairing, signer, expires_at=expiry)
    assert call(app, 'POST', other_path, body=other_raw, credential=consumer, now=now).status_code == 429
    conflict = seal_result(a2['receipt'], now, DAYS, pairing, signer, expires_at=expiry)
    assert conflict != raw
    assert call(app, 'POST', path, body=conflict, credential=consumer, now=now).status_code == 409
    assert call(app, 'POST', path, body=raw, credential=consumer, now=now).status_code == 200

    clock[0] = expiry
    assert call(app, 'GET', path, credential=upload, now=expiry).status_code == 404
    assert call(app, 'POST', path, body=raw, credential=consumer, now=expiry).status_code == 404
    extended = seal_result(a2['receipt'], now, DAYS, pairing, signer, expires_at=expiry + 1)
    assert call(app, 'POST', path, body=extended, credential=consumer, now=expiry).status_code == 409
    with sqlite3.connect(queue.db_path) as db:
        assert db.execute('SELECT expires_at, body FROM results').fetchall() == [(expiry, None)]
    assert queue.status(upload, a1['envelope_id']) == a2
    assert queue.status(upload, other_a1['envelope_id']) == other_a2


def test_result_profile_fresh_volume_and_strict_pairing(setup, results):
    old, queue, clock, upload, _, raw, *_ = setup
    new, *_ = results
    p = new.config.pairings[0]
    mapping = pairing_mapping(p)
    with pytest.raises(RelayConfigError):
        parse_pairing({**mapping, 'result_signing_key_id': None})
    with pytest.raises(ProtocolError):
        replace(p, result_signing_key_id=p.receipt_key_id).validate()
    with pytest.raises(ProtocolError):
        replace(p, result_recipient_public=p.recipient_public).validate()
    with pytest.raises(RelayConfigError):
        RelayQueue(replace(old, results_enabled=True))
    with pytest.raises(RelayConfigError):
        RelayQueue(replace(new.config, results_enabled=False))
    _, a1 = queue.enqueue(upload, raw)
    old_result = f"/relay/v1/envelopes/{a1['envelope_id']}/result"
    assert call(RelayApp(queue), 'GET', old_result, credential=upload, now=clock[0]).status_code == 404
    assert call(RelayApp(queue), 'POST', old_result, now=clock[0]).status_code == 404
