"""G03 probes against the real relay HTTP app on a disposable loopback socket."""
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import socket
import time
import uuid

from cryptography.hazmat.primitives.asymmetric import ed25519, x25519
import pytest
import uvicorn

from health_server.relay_api import RelayApp
from health_server.relay_config import RelayConfig, parse_pairing
from health_server.relay_crypto import b64, seal_batch
from health_server.relay_queue import RelayQueue
from health_server.relay_runtime import RelayProtocol
import rm5_boundary_probe as probe


def uid():
    return str(uuid.uuid4())


@pytest.fixture
def ownership_scope(tmp_path, request):
    warehouse, device, epoch = uid(), uid(), uid()
    pairings, credentials, signing_keys = [], [], []
    for owner, generation in ((device, epoch), (uid(), epoch), (device, uid())):
        signing = ed25519.Ed25519PrivateKey.generate()
        signing_keys.append(signing)
        pairings.append(dict(
            warehouse_id=warehouse, device_id=owner, pairing_epoch=generation,
            device_signing_key_id=uid(), receipt_key_id=uid(), recipient_key_id=uid(),
            device_public=b64(signing.public_key().public_bytes_raw()),
            receipt_public=b64(ed25519.Ed25519PrivateKey.generate().public_key().public_bytes_raw()),
            recipient_public=b64(x25519.X25519PrivateKey.generate().public_key().public_bytes_raw()),
        ))
        credentials.append(dict(
            role='upload', warehouse_id=warehouse, device_id=owner, pairing_epoch=generation,
            principal_id=uid(), key_id=uid(), secret=b64(os.urandom(32)),
        ))
    credentials.append(dict(role='consumer', warehouse_id=warehouse, principal_id=uid(), key_id=uid(),
                            secret=b64(os.urandom(32))))
    controls = {}
    for name, pairing, credential, signing in zip(probe.CONTROL_NAMES, pairings, credentials, signing_keys):
        raw = seal_batch({'batch_id': uid(), 'device_id': pairing['device_id']}, parse_pairing(pairing), signing)
        envelope = json.loads(raw)
        controls[name] = dict(upload=credential.copy(), envelope_id=envelope['header']['envelope_id'],
                              envelope_sha256=hashlib.sha256(raw).hexdigest(), seed=envelope)
    plan = dict(mode='g03', local=True, ownership=controls)
    if getattr(request, 'param', None) == 'misbound_epoch':
        # Keep the epoch credential's ID/key valid but register it to the
        # different-device pairing. GET on a missing ID can still authenticate.
        credentials[2].update(device_id=credentials[1]['device_id'], pairing_epoch=epoch)
    config = RelayConfig.from_mapping(dict(profile='relay-synthetic', synthetic_only=True,
        warehouse_id=warehouse, volume_id=uid(), pairings=pairings, credentials=credentials), tmp_path/'relay')
    RelayQueue.initialize(config)
    queue = RelayQueue(config)
    server = uvicorn.Server(uvicorn.Config(RelayApp(queue), http=RelayProtocol,
        log_level='critical', access_log=False, lifespan='off'))
    with socket.create_server(('127.0.0.1', 0)) as listener, ThreadPoolExecutor(1) as pool:
        plan['origin'] = f'http://127.0.0.1:{listener.getsockname()[1]}'
        running = pool.submit(server.run, sockets=[listener])
        try:
            deadline = time.monotonic() + 5
            while not server.started:
                if running.done() or time.monotonic() > deadline:
                    pytest.fail('本地中转探针监听启动失败')
                time.sleep(0.01)
            yield plan, queue
        finally:
            server.should_exit = True
            running.result(timeout=5)


def test_full_g03_seed_and_readback_on_loopback(ownership_scope):
    plan, queue = ownership_scope
    report = probe.check(plan)
    assert report['status'] == 'PASS' and report['scope'] == 'g03'
    assert report['transport'] == 'loopback_http'
    for name, control in plan['ownership'].items():
        assert report['checks'][name + '_seed_accepted'] is True
        assert report['checks'][name + '_control_readable'] is True
        assert report['control_envelopes'][name] == {
            key: control[key] for key in ('envelope_id', 'envelope_sha256')}
        control.pop('seed')
    for name in ('other_device_cannot_read', 'other_epoch_cannot_read', 'owner_still_readable'):
        assert report['checks'][name] is True
    readback = probe.check(plan)
    assert readback['status'] == 'PASS' and readback['scope'] == 'g03'
    assert readback['control_envelopes'] == report['control_envelopes']
    assert not any(name.endswith('_seed_accepted') for name in readback['checks'])
    with queue.transaction() as db:
        assert {tuple(row) for row in db.execute('SELECT id,hash,state FROM envelopes')} == {
            (control['envelope_id'], control['envelope_sha256'], 'queued')
            for control in plan['ownership'].values()}
    for control in plan['ownership'].values():
        for key in ('secret', 'principal_id', 'key_id', 'device_id', 'pairing_epoch'):
            assert control['upload'][key] not in json.dumps(report)


def test_g03_cannot_pass_for_absent_owner_envelope(ownership_scope):
    plan, _ = ownership_scope
    for control in plan['ownership'].values():
        control.pop('seed')
    with pytest.raises(RuntimeError, match='owner_control_readable'):
        probe.check(plan)


def test_g03_cannot_pass_with_unregistered_other_epoch(ownership_scope):
    plan, _ = ownership_scope
    plan['ownership']['other_epoch']['upload']['key_id'] = uid()
    with pytest.raises(RuntimeError, match='other_epoch_seed_accepted'):
        probe.check(plan)


def test_smoke_has_no_ownership_claim(ownership_scope):
    plan, _ = ownership_scope
    plan['upload'] = plan.pop('ownership')['owner']['upload']
    plan.pop('mode')
    report = probe.check(plan)
    assert report['status'] == 'PASS' and report['scope'] == 'smoke'
    assert 'control_envelopes' not in report


def test_g03_refuses_public_seed_before_any_request(ownership_scope, monkeypatch):
    plan, _ = ownership_scope
    plan['origin'] = 'https://synthetic.invalid'
    monkeypatch.setattr(probe, 'request', lambda *args, **kwargs: pytest.fail('public seed opened a request'))
    with pytest.raises(ValueError, match='seed requires'):
        probe.check(plan)


@pytest.mark.parametrize('ownership_scope', ['misbound_epoch'], indirect=True)
def test_g03_rejects_actual_server_binding_mismatch(ownership_scope):
    plan, _ = ownership_scope
    upload = plan['ownership']['other_epoch']['upload']
    path = probe.ENVELOPES + '/' + uid()
    fields = probe.signed_headers('GET', path, b'', upload)
    assert probe.request(plan['origin'], 'GET', path, headers=fields, local=True) == (404, probe.REJECTED)
    assert probe.request(plan['origin'], 'GET', path, headers=fields, local=True) == (409, probe.REJECTED)
    with pytest.raises(RuntimeError, match='other_epoch_seed_accepted'):
        probe.check(plan)


def test_g03_rejects_target_disappearing_during_cross_owner_checks(ownership_scope, monkeypatch):
    plan, queue = ownership_scope
    owner_id = plan['ownership']['owner']['envelope_id']
    other_device = plan['ownership']['other_device']['upload']
    request = probe.request

    def expire_before_cross_owner_request(origin, method, path, body, credential, **kwargs):
        if path == probe.ENVELOPES + '/' + owner_id and credential == other_device:
            # Expiry is hidden from other owners. Exercise a real transition
            # between the initial owner read and both cross-owner requests.
            with queue.transaction() as db:
                db.execute('UPDATE envelopes SET expires_at=0 WHERE id=?', (owner_id,))
        return request(origin, method, path, body, credential, **kwargs)

    monkeypatch.setattr(probe, 'request', expire_before_cross_owner_request)
    with pytest.raises(RuntimeError, match='owner_still_readable'):
        probe.check(plan)
