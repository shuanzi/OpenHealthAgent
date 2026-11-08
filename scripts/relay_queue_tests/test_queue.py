"""RM2 real SQLite and synthetic cryptographic protocol tests (no cloud calls)."""
import hashlib
import json
import sqlite3
import uuid
from concurrent.futures import ThreadPoolExecutor

import pytest
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519

from health_server.relay_crypto import b64, canonical, seal_batch, sign_receipt
from health_server.relay_config import RelayConfig
from health_server.relay_queue import RelayQueue, RelayError


def uid():
    return str(uuid.uuid4())


@pytest.fixture
def keys():
    return ed25519.Ed25519PrivateKey.generate(), ed25519.Ed25519PrivateKey.generate(), x25519.X25519PrivateKey.generate()


@pytest.fixture
def setup(tmp_path, keys):
    device_key, receipt_key, recipient_key = keys
    pairing = dict(warehouse_id=uid(), device_id=uid(), pairing_epoch=uid(),
        recipient_key_id=uid(), device_signing_key_id=uid(), receipt_key_id=uid(),
        device_public=b64(device_key.public_key().public_bytes_raw()),
        receipt_public=b64(receipt_key.public_key().public_bytes_raw()),
        recipient_public=b64(recipient_key.public_key().public_bytes_raw()))
    credentials = [dict(principal_id=uid(), key_id=uid(), role='upload',
        warehouse_id=pairing['warehouse_id'], device_id=pairing['device_id'],
        pairing_epoch=pairing['pairing_epoch'], secret=b64(bytes(range(32)))),
        dict(principal_id=uid(), key_id=uid(), role='consumer', warehouse_id=pairing['warehouse_id'],
             secret=b64(bytes(range(32, 64))))]
    config = RelayConfig.from_mapping(dict(profile='relay-synthetic', synthetic_only=True,
        warehouse_id=pairing['warehouse_id'], volume_id=uid(), pairings=[pairing], credentials=credentials),tmp_path/'queue')
    RelayQueue.initialize(config)
    clock = [1800000000]
    queue = RelayQueue(config, clock=lambda: clock[0])
    upload, consumer = config.credentials
    batch = {'batch_id': uid(), 'device_id': pairing['device_id'], 'synthetic_sentinel': 'RM2_ONLY_ENCRYPTED'}
    pairing_obj = config.pairings[0]
    raw = seal_batch(batch, pairing_obj, device_key)
    return config, queue, clock, upload, consumer, raw, pairing_obj, receipt_key


def test_a1_claim_a2_restart_and_same_receipt_retry(setup):
    config,q,clock,u,c,raw,p,rk=setup
    code,first=q.enqueue(u,raw)
    assert code==202 and first['status']=='queued'
    assert first['envelope_sha256']==hashlib.sha256(raw).hexdigest()
    eid=first['envelope_id']
    clock[0]+=60
    assert q.enqueue(u,raw)==(202,first)
    claim=q.claim(c)
    assert claim['envelope_id']==eid and claim['lease_until']==clock[0]+120
    assert q.claim(c) is None
    receipt=sign_receipt(raw,p,rk,uid())
    result=q.submit_receipt(c,eid,claim['lease_id'],receipt)
    assert result['status']=='committed' and result['receipt']==json.loads(receipt)
    assert q.submit_receipt(c,eid,claim['lease_id'],receipt)==result
    assert RelayQueue(config,clock=lambda:clock[0]).status(u,eid)==result
    assert q.enqueue(u,raw)==(200,result)
    with sqlite3.connect(q.db_path) as db:
        assert db.execute('SELECT envelope FROM envelopes').fetchone()[0] is None
    assert b'RM2_ONLY_ENCRYPTED' not in q.db_path.read_bytes()


def test_atomic_claim_and_stale_lease(setup):
    config,q,clock,u,c,raw,p,rk=setup
    _,first=q.enqueue(u,raw)
    with ThreadPoolExecutor(max_workers=2) as pool:
        claims=list(pool.map(lambda _:q.claim(c),range(2)))
    assert sum(v is not None for v in claims)==1
    old=next(v for v in claims if v)
    clock[0]+=120
    new=q.claim(c)
    assert new['lease_id']!=old['lease_id']
    with pytest.raises(RelayError) as err:
        q.submit_receipt(c,first['envelope_id'],old['lease_id'],sign_receipt(raw,p,rk,uid()))
    assert err.value.status==409


def test_expiry_does_not_extend_or_ack_phone(setup):
    _,q,clock,u,c,raw,p,rk=setup
    _,first=q.enqueue(u,raw)
    clock[0]=first['expires_at']-1
    claim=q.claim(c)
    assert claim['lease_until']==first['expires_at']
    clock[0]+=1
    with pytest.raises(RelayError) as err:q.submit_receipt(c,first['envelope_id'],claim['lease_id'],sign_receipt(raw,p,rk,uid()))
    assert err.value.status==410
    with pytest.raises(RelayError) as err:q.enqueue(u,raw)
    assert err.value.status==410
    assert q.claim(c) is None
    with sqlite3.connect(q.db_path) as db:
        assert db.execute('SELECT state,envelope FROM envelopes').fetchone()==('expired',None)


def test_unknown_or_partial_volume_never_initializes_on_start(setup,tmp_path):
    config,*_=setup
    with pytest.raises(Exception):RelayQueue.initialize(config)
    path=config.root/'queue.db'
    path.unlink()
    with pytest.raises(Exception):RelayQueue(config)
    assert not path.exists()


def test_capacity_reserves_receipt_and_preserves_existing(setup,monkeypatch):
    _,q,_,u,_,raw,*_=setup
    import health_server.relay_queue as module
    monkeypatch.setattr(module,'MAX_RECORDS',1)
    _,a1=q.enqueue(u,raw)
    with sqlite3.connect(q.db_path) as db:
        assert db.execute('SELECT length(receipt) FROM envelopes').fetchone()[0]==8192
    # Duplicate retries need no new reservation and do not evict the existing row.
    assert q.enqueue(u,raw)[1]==a1
    q.free_bytes=lambda:0
    assert q.enqueue(u,raw)[1]==a1
    with sqlite3.connect(q.db_path) as db:assert db.execute('SELECT count(*) FROM envelopes').fetchone()[0]==1


def test_revocation_is_persistent_and_audited_without_secret(setup):
    config,q,clock,u,c,raw,p,_=setup
    q.revoke_credential(u.principal_id,u.key_id)
    with pytest.raises(RelayError) as err:RelayQueue(config).enqueue(u,raw)
    assert err.value.status==401
    with sqlite3.connect(q.db_path) as db:
        row=db.execute('SELECT action,principal_id,key_id FROM audit').fetchone()
        assert row==('credential_revoked',u.principal_id,u.key_id)
    assert u.secret not in q.db_path.read_bytes()
    q.revoke_device(p.device_id,p.pairing_epoch)
    with sqlite3.connect(q.db_path) as db:
        assert db.execute("SELECT count(*) FROM audit WHERE action='device_revoked'").fetchone()[0]==1


def test_eight_failures_quarantine_without_confirming(setup):
    _,q,clock,u,c,raw,*_=setup
    _,a1=q.enqueue(u,raw)
    for i in range(8):
        claim=q.claim(c);assert claim is not None
        result=q.release(c,claim['lease_id'],'key_unavailable')
        clock[0]+=300
    assert result['status']=='quarantined' and 'receipt' not in result
    assert q.claim(c) is None
    assert q.status(u,a1['envelope_id'])['status']=='quarantined'


def test_wrong_receipt_does_not_delete_ciphertext(setup):
    _,q,_,u,c,raw,p,rk=setup
    _,a1=q.enqueue(u,raw);claim=q.claim(c)
    receipt=json.loads(sign_receipt(raw,p,rk,uid()));receipt['commit_id']=uid()
    with pytest.raises(RelayError) as err:q.submit_receipt(c,a1['envelope_id'],claim['lease_id'],canonical(receipt))
    assert err.value.status==401
    with sqlite3.connect(q.db_path) as db:assert db.execute('SELECT envelope FROM envelopes').fetchone()[0]==raw


def test_time_crossing_during_receipt_validation_rejects(setup,monkeypatch):
    _,q,clock,u,c,raw,p,rk=setup
    _,a1=q.enqueue(u,raw);claim=q.claim(c)
    verify=q._verify_receipt
    def delayed(*args):
        result=verify(*args);clock[0]=claim['lease_until'];return result
    monkeypatch.setattr(q,'_verify_receipt',delayed)
    with pytest.raises(RelayError) as err:q.submit_receipt(c,a1['envelope_id'],claim['lease_id'],sign_receipt(raw,p,rk,uid()))
    assert err.value.status==409
