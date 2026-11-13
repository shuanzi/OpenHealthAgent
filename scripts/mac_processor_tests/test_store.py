"""Native Mac synthetic transactions; never part of the ordinary optional-free suite."""
from dataclasses import replace
import json
import os
import sqlite3
import uuid

import pytest
from cryptography.hazmat.primitives.asymmetric import ed25519,x25519

from health_server.relay_crypto import b64,canonical,seal_batch,verify_receipt
from health_server.relay_config import parse_pairing
from health_server.mac_config import MacConfig
from health_server.mac_keys import KeyUnavailable
from health_server.mac_store import MacWarehouse,MacConflict


def uid():return str(uuid.uuid4())


class MemoryKeys:
    """Explicit in-process failure injection. Native gate supplies the signed bridge."""
    def __init__(self,values):self.values=values;self.unavailable=False
    def load(self,purpose,key_id):
        if self.unavailable or (purpose,key_id) not in self.values:raise KeyUnavailable()
        return self.values[purpose,key_id]


@pytest.fixture
def store(tmp_path):
    key_ids={purpose:uid() for purpose in ('warehouse','recipient','receipt','consumer','worker')}
    values={(purpose,key_id):os.urandom(32) for purpose,key_id in key_ids.items()}
    keys=MemoryKeys(values)
    device=ed25519.Ed25519PrivateKey.generate()
    recipient=x25519.X25519PrivateKey.from_private_bytes(keys.load('recipient',key_ids['recipient']))
    receipt=ed25519.Ed25519PrivateKey.from_private_bytes(keys.load('receipt',key_ids['receipt']))
    pairing=dict(warehouse_id=uid(),device_id=uid(),pairing_epoch=uid(),recipient_key_id=key_ids['recipient'],
        receipt_key_id=key_ids['receipt'],device_signing_key_id=uid(),device_public=b64(device.public_key().public_bytes_raw()),
        recipient_public=b64(recipient.public_key().public_bytes_raw()),receipt_public=b64(receipt.public_key().public_bytes_raw()))
    config=MacConfig.from_mapping(dict(profile='relay-mac-synthetic',synthetic_only=True,root=str(tmp_path/'warehouse'),
        warehouse_id=pairing['warehouse_id'],key_ids=key_ids,consumer_principal_id=uid(),
        relay_origin='http://127.0.0.1:18080',helper='/synthetic/test-only-helper',port=18787,pairings=[pairing]))
    MacWarehouse.initialize(config,keys)
    clock=[1800000000]
    warehouse=MacWarehouse(config,keys,clock=lambda:clock[0])
    batch=dict(batch_id=uid(),device_id=pairing['device_id'],source='healthkit',sent_at='2026-11-08T08:00:00Z',samples=[dict(
        external_uuid=uid(),metric_type='steps',original_type='HKQuantityTypeIdentifierStepCount',operation='upsert',
        value=1234,unit='count',start_time='2026-11-08T07:00:00Z',end_time='2026-11-08T08:00:00Z',
        metadata={'synthetic_sentinel':'RM3_PRIVATE_HEALTH_SENTINEL'})])
    return config,warehouse,keys,clock,device,parse_pairing(pairing),batch


def test_atomic_facts_job_receipt_and_new_envelope_dedup(store):
    config,w,keys,clock,device,p,batch=store
    raw=seal_batch(batch,p,device);eid=json.loads(raw)['header']['envelope_id']
    committed=w.accept(raw)
    receipt=w.receipt_for(eid)
    verify_receipt(receipt,raw,p)
    assert json.loads(receipt)['commit_id']==committed
    newer=seal_batch(batch,p,device)
    assert w.accept(newer)==committed
    verify_receipt(w.receipt_for(json.loads(newer)['header']['envelope_id']),newer,p)
    with w.transaction() as db:
        assert db.execute('SELECT count(*) FROM health_samples').fetchone()[0]==1
        assert db.execute('SELECT count(*) FROM rm3_batches').fetchone()[0]==1
        assert db.execute('SELECT count(*) FROM rm3_jobs').fetchone()[0]==1
        assert db.execute('SELECT count(*) FROM rm3_receipts').fetchone()[0]==2
    with pytest.raises(sqlite3.DatabaseError):
        with sqlite3.connect(w.db_path) as db:db.execute('SELECT * FROM health_samples').fetchall()
    assert b'RM3_PRIVATE_HEALTH_SENTINEL' not in w.db_path.read_bytes()


def test_same_batch_changed_content_cannot_overwrite(store):
    _,w,_,_,device,p,batch=store
    w.accept(seal_batch(batch,p,device))
    changed=json.loads(json.dumps(batch));changed['samples'][0]['value']=8888
    with pytest.raises(MacConflict):w.accept(seal_batch(changed,p,device))
    with w.transaction() as db:assert db.execute('SELECT value FROM health_samples').fetchone()[0]==1234


def test_failed_transaction_has_no_facts_job_or_receipt(store,monkeypatch):
    _,w,_,_,device,p,batch=store
    import health_server.mac_store as module
    original=module.IngestRepository.ingest_batch
    def fail(*args,**kwargs):
        original(*args,**kwargs);raise OSError('synthetic crash before commit')
    monkeypatch.setattr(module.IngestRepository,'ingest_batch',fail)
    with pytest.raises(OSError):w.accept(seal_batch(batch,p,device))
    with w.transaction() as db:
        for table in ('health_samples','rm3_batches','rm3_jobs','rm3_receipts'):
            assert db.execute('SELECT count(*) FROM '+table).fetchone()[0]==0


def test_keychain_unavailable_does_not_use_cached_database_key(store):
    _,w,keys,_,device,p,batch=store
    w.accept(seal_batch(batch,p,device))
    keys.unavailable=True
    with pytest.raises(KeyUnavailable):w.accept(seal_batch(batch,p,device))
    assert w.open_connections==0
    keys.unavailable=False
    assert w.accept(seal_batch(batch,p,device))


def test_receipt_key_loss_after_commit_preserves_recovery_material(store):
    config,w,keys,_,device,p,batch=store
    raw=seal_batch(batch,p,device);eid=json.loads(raw)['header']['envelope_id']
    commit=w.accept(raw)
    lost=keys.values.pop(('receipt',config.key_ids['receipt']))
    with pytest.raises(KeyUnavailable):w.receipt_for(eid)
    keys.values['receipt',config.key_ids['receipt']]=lost
    restarted=MacWarehouse(config,keys)
    assert json.loads(restarted.receipt_for(eid))['commit_id']==commit


def test_local_device_revocation_is_persistent_and_blocks_receipt(store):
    config,w,keys,_,device,p,batch=store
    raw=seal_batch(batch,p,device);eid=json.loads(raw)['header']['envelope_id']
    w.accept(raw);w.revoke_device(p.device_id,p.pairing_epoch)
    restarted=MacWarehouse(config,keys)
    with pytest.raises(MacConflict):restarted.accept(raw)
    with pytest.raises(MacConflict):restarted.receipt_for(eid)


def test_receipt_key_wrong_bytes_same_id_cannot_poison_retry(store):
    cfg,w,keys,_,device,p,batch=store
    raw=seal_batch(batch,p,device);eid=json.loads(raw)['header']['envelope_id'];commit=w.accept(raw)
    original=keys.values['receipt',cfg.key_ids['receipt']]
    keys.values['receipt',cfg.key_ids['receipt']]=os.urandom(32)
    with pytest.raises(KeyUnavailable):w.receipt_for(eid)
    with w.transaction() as db:assert db.execute('SELECT receipt FROM rm3_receipts').fetchone()[0] is None
    keys.values['receipt',cfg.key_ids['receipt']]=original
    receipt=w.receipt_for(eid);verify_receipt(receipt,raw,p)
    assert json.loads(receipt)['commit_id']==commit


def test_lease_expiring_during_final_key_read_rolls_back(store):
    from health_server.mac_store import LeaseExpired
    cfg,w,keys,_,device,p,batch=store
    original=keys.load;available=[True];reads=[0]
    def load(purpose,key_id):
        if purpose=='warehouse':
            reads[0]+=1
            if reads[0]==2:available[0]=False
        return original(purpose,key_id)
    keys.load=load
    with pytest.raises(LeaseExpired):w.accept(seal_batch(batch,p,device),lease_valid=lambda:available[0])
    keys.load=original
    assert w.open_connections==0
    with w.transaction() as db:
        for table in ('health_samples','rm3_batches','rm3_jobs','rm3_receipts'):
            assert db.execute('SELECT count(*) FROM '+table).fetchone()[0]==0


@pytest.mark.parametrize('outcome',['denied','changed'])
def test_final_key_check_rolls_back_batch_and_commit_audit(store,monkeypatch,outcome):
    import health_server.mac_store as module

    _,w,keys,_,device,p,batch=store
    original_load=keys.load
    original_audit=module.audit
    audited=[]

    def audit(db,action,now,**fields):
        original_audit(db,action,now,**fields)
        if action=='relay.batch.commit':
            audited.append(fields['commit_id'])

    def load(purpose,key_id):
        key=original_load(purpose,key_id)
        if purpose=='warehouse' and audited:
            if outcome=='denied':
                raise KeyUnavailable()
            return bytes([key[0]^1])+key[1:]
        return key

    with monkeypatch.context() as patch:
        patch.setattr(module,'audit',audit)
        patch.setattr(keys,'load',load)
        with pytest.raises(KeyUnavailable):
            w.accept(seal_batch(batch,p,device))
    assert len(audited)==1 and w.open_connections==0
    with w.transaction() as db:
        for table in ('health_samples','ingest_batches','rm3_batches','rm3_jobs','rm3_receipts'):
            assert db.execute('SELECT count(*) FROM '+table).fetchone()[0]==0
        assert db.execute("SELECT count(*) FROM audit_log WHERE action='relay.batch.commit'").fetchone()[0]==0
