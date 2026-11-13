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
def ownership_scope(tmp_path):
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
    raw = seal_batch({'batch_id': uid(), 'device_id': device}, parse_pairing(pairings[0]), signing_keys[0])
    envelope = json.loads(raw)
    plan = dict(mode='g03', local=True, upload=credentials[0], ownership=dict(
        envelope_id=envelope['header']['envelope_id'], envelope_sha256=hashlib.sha256(raw).hexdigest(),
        seed=envelope, other_device=credentials[1], other_epoch=credentials[2],
    ))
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
    for check in ('seed_accepted', 'owner_can_read_existing_envelope', 'other_device_authenticated',
                  'other_epoch_authenticated', 'other_device_cannot_read', 'other_epoch_cannot_read'):
        assert report['checks'][check] is True
    plan['ownership'].pop('seed')
    report = probe.check(plan)
    assert report['status'] == 'PASS' and report['scope'] == 'g03'
    assert 'seed_accepted' not in report['checks']
    with queue.transaction() as db:
        assert tuple(db.execute('SELECT id,hash,state FROM envelopes').fetchone()) == (
            plan['ownership']['envelope_id'], plan['ownership']['envelope_sha256'], 'queued')
    assert plan['upload']['secret'] not in json.dumps(report)
    assert plan['ownership']['envelope_id'] not in json.dumps(report)


def test_g03_cannot_pass_for_absent_owner_envelope(ownership_scope):
    plan, _ = ownership_scope
    plan['ownership'].pop('seed')
    with pytest.raises(RuntimeError, match='owner_can_read_existing_envelope'):
        probe.check(plan)


def test_g03_cannot_pass_with_unregistered_other_epoch(ownership_scope):
    plan, _ = ownership_scope
    plan['ownership']['other_epoch']['key_id'] = uid()
    with pytest.raises(RuntimeError, match='other_epoch_unknown_id_hidden'):
        probe.check(plan)


def test_smoke_has_no_ownership_claim(ownership_scope):
    plan, _ = ownership_scope
    plan.pop('ownership')
    plan.pop('mode')
    report = probe.check(plan)
    assert report['status'] == 'PASS' and report['scope'] == 'smoke'
    assert 'owner_can_read_existing_envelope' not in report['checks']


def test_g03_refuses_public_seed_before_any_request(ownership_scope, monkeypatch):
    plan, _ = ownership_scope
    plan['origin'] = 'https://synthetic.invalid'
    monkeypatch.setattr(probe, 'request', lambda *args, **kwargs: pytest.fail('public seed opened a request'))
    with pytest.raises(ValueError, match='seed requires'):
        probe.check(plan)
