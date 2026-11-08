"""Durability, ownership and quotas: actual SQLite transactions and process exit."""
from contextlib import contextmanager
from dataclasses import replace
import multiprocessing
import os
import sqlite3
from concurrent.futures import ThreadPoolExecutor

import pytest

from health_server.relay_config import RelayConfigError
from health_server.relay_crypto import seal_batch, sign_receipt
from health_server.relay_queue import RelayQueue, RelayError, RETENTION
from test_queue import setup, keys, uid
from test_api import headers


def make_raw(setup, keys, envelope_id=None):
    p=setup[6]
    return seal_batch({'batch_id':uid(),'device_id':p.device_id,'synthetic_sentinel':'RM2_ONLY_ENCRYPTED'},
                      p,keys[0],envelope_id=envelope_id)


@pytest.mark.parametrize('limit,value,status',[
    ('MAX_ACTIVE_COUNT',1,429),('MAX_RECORDS',1,429),('MAX_ACTIVE_BYTES',1,429),('disk',0,507)])
def test_capacity_rejects_new_without_eviction(setup,keys,monkeypatch,limit,value,status):
    import health_server.relay_queue as module
    _,q,_,u,_,raw,*_=setup
    _,first=q.enqueue(u,raw)
    if limit=='disk':q.free_bytes=lambda:0
    else:monkeypatch.setattr(module,limit,value)
    with pytest.raises(RelayError) as err:q.enqueue(u,make_raw(setup,keys))
    assert err.value.status==status
    assert q.status(u,first['envelope_id'])==first
    with sqlite3.connect(q.db_path) as db:
        assert db.execute('SELECT count(*),length(receipt) FROM envelopes').fetchone()==(1,8192)


def test_valid_duplicate_id_conflict_and_cross_owner_hidden(setup,keys):
    config,q,clock,u,_,raw,p,_=setup
    _,a1=q.enqueue(u,raw)
    with pytest.raises(RelayError) as err:q.enqueue(u,make_raw(setup,keys,a1['envelope_id']))
    assert err.value.status==409
    other=replace(p,device_id=uid(),pairing_epoch=uid())
    credential=replace(u,principal_id=uid(),key_id=uid(),device_id=other.device_id,pairing_epoch=other.pairing_epoch,secret=os.urandom(32))
    q=RelayQueue(replace(config,pairings=(p,other),credentials=config.credentials+(credential,)),clock=lambda:clock[0])
    with pytest.raises(RelayError) as err:q.status(credential,a1['envelope_id'])
    assert err.value.status==404
    # A correctly signed original device envelope cannot be submitted by another owner.
    with pytest.raises(RelayError) as err:q.enqueue(credential,raw)
    assert err.value.status==401


def test_terminal_retention_and_ttl_race(setup):
    config,q,clock,u,c,raw,p,rk=setup
    _,a1=q.enqueue(u,raw);claim=q.claim(c)
    receipt=sign_receipt(raw,p,rk,uid())
    clock[0]=a1['expires_at']
    def submit():
        try:q.submit_receipt(c,a1['envelope_id'],claim['lease_id'],receipt)
        except RelayError as err:return err.status
    with ThreadPoolExecutor(max_workers=2) as pool:
        submit_future=pool.submit(submit);sweep_future=pool.submit(q.sweep)
        assert submit_future.result()==410;sweep_future.result()
    with sqlite3.connect(q.db_path) as db:
        assert db.execute('SELECT state,envelope,receipt FROM envelopes').fetchone()==('expired',None,None)
    clock[0]+=RETENTION-1;q.sweep()
    with sqlite3.connect(q.db_path) as db:assert db.execute('SELECT count(*) FROM envelopes').fetchone()[0]==1
    clock[0]+=1;q.sweep()
    with pytest.raises(RelayError) as err:q.status(u,a1['envelope_id'])
    assert err.value.status==404


def test_committed_wins_ttl_and_retains_receipt_thirty_days(setup):
    _,q,clock,u,c,raw,p,rk=setup
    _,a1=q.enqueue(u,raw)
    clock[0]=a1['expires_at']-1;claim=q.claim(c)
    result=q.submit_receipt(c,a1['envelope_id'],claim['lease_id'],sign_receipt(raw,p,rk,uid()))
    clock[0]+=RETENTION-1
    assert q.status(u,a1['envelope_id'])==result
    clock[0]+=1
    with pytest.raises(RelayError) as err:q.status(u,a1['envelope_id'])
    assert err.value.status==404


def test_revoked_device_cannot_be_claimed_or_reactivated(setup):
    config,q,clock,u,c,raw,p,_=setup
    _,a1=q.enqueue(u,raw)
    q.revoke_device(p.device_id,p.pairing_epoch)
    restarted=RelayQueue(config,clock=lambda:clock[0])
    assert restarted.claim(c) is None
    with pytest.raises(RelayError) as err:restarted.status(u,a1['envelope_id'])
    assert err.value.status==401
    changed=replace(config,credentials=(replace(u,secret=os.urandom(32)),c))
    with pytest.raises(RelayConfigError):RelayQueue(changed)


def test_historical_hmac_secret_cannot_be_reassigned_after_revocation(setup):
    config,q,_,u,c,*_=setup
    q.revoke_credential(u.principal_id,u.key_id)
    new_upload=replace(u,key_id=uid(),secret=os.urandom(32))
    reused_consumer=replace(c,key_id=uid(),secret=u.secret)
    with pytest.raises(RelayConfigError):RelayQueue(replace(config,credentials=(new_upload,reused_consumer)))
    # Removing a revoked entry from active configuration does not delete history.
    safe_consumer=replace(c,key_id=uid(),secret=os.urandom(32))
    RelayQueue(replace(config,credentials=(new_upload,safe_consumer)))


def test_quarantine_retry_is_explicit_and_audited(setup):
    _,q,_,u,c,raw,*_=setup
    _,a1=q.enqueue(u,raw);claim=q.claim(c)
    assert q.release(c,claim['lease_id'],'invalid_envelope')['status']=='quarantined'
    assert q.claim(c) is None
    q.retry_quarantined(a1['envelope_id'])
    assert q.claim(c)['envelope_id']==a1['envelope_id']
    with sqlite3.connect(q.db_path) as db:
        assert db.execute('SELECT action FROM audit').fetchone()[0]=='quarantine_retry'


def test_quarantine_retry_rechecks_after_pairing_validation(setup,monkeypatch):
    _,q,clock,u,c,raw,*_=setup
    _,a1=q.enqueue(u,raw);claim=q.claim(c)
    q.release(c,claim['lease_id'],'invalid_envelope')
    clock[0]=a1['expires_at']-1
    original=q._pairing
    def advance(*args):
        result=original(*args);clock[0]+=1;return result
    monkeypatch.setattr(q,'_pairing',advance)
    with pytest.raises(RelayError) as err:q.retry_quarantined(a1['envelope_id'])
    assert err.value.status==410
    with sqlite3.connect(q.db_path) as db:
        assert db.execute('SELECT count(*) FROM audit').fetchone()[0]==0


def test_rate_limit_shared_by_rotated_device_credential(setup):
    config,q,clock,u,c,raw,p,_=setup
    rotated=replace(u,key_id=uid(),secret=os.urandom(32))
    q=RelayQueue(replace(config,credentials=(u,c,rotated)),clock=lambda:clock[0])
    def auth(cred):
        pairs=[(k.lower().encode(),v.encode()) for k,v in headers(cred,'POST','/relay/v1/envelopes',raw,clock[0]).items()]
        return q.authenticate(pairs,'POST',b'/relay/v1/envelopes',raw,'upload')
    for _ in range(60):auth(u)
    with pytest.raises(RelayError) as err:auth(rotated)
    assert err.value.status==429
    clock[0]+=60
    assert auth(rotated)==rotated


@pytest.mark.parametrize('failure',['marker','volume','warehouse','permissions','corrupt','schema','symlink'])
def test_invalid_volume_fails_closed(setup,failure):
    config,q,*_=setup
    if failure=='marker':(config.root/'.initializing').touch()
    elif failure=='volume':config=replace(config,volume_id=uid())
    elif failure=='warehouse':config=replace(config,warehouse_id=uid())
    elif failure=='permissions':q.db_path.chmod(0o644)
    elif failure=='corrupt':q.db_path.write_bytes(b'corrupt synthetic queue')
    elif failure=='schema':
        with sqlite3.connect(q.db_path) as db:db.execute('DROP TABLE audit')
    elif failure=='symlink':(config.root/'alias').symlink_to(q.db_path)
    with pytest.raises((RelayConfigError,sqlite3.Error)):RelayQueue(config)


def test_single_runtime_lock(setup):
    from health_server.relay_runtime import runtime_lock
    config,*_=setup
    with runtime_lock(config.root):
        with pytest.raises(RelayConfigError):
            with runtime_lock(config.root):pass
    with runtime_lock(config.root):pass


@pytest.mark.parametrize('operation',['enqueue','status','retry'])
def test_ttl_crossing_between_sweep_and_operation(setup,monkeypatch,operation):
    _,q,clock,u,c,raw,*_=setup
    _,a1=q.enqueue(u,raw)
    if operation=='retry':q.release(c,q.claim(c)['lease_id'],'invalid_envelope')
    clock[0]=a1['expires_at']-1
    original=q.sweep
    def advance():
        original();clock[0]+=1
    monkeypatch.setattr(q,'sweep',advance)
    with pytest.raises(RelayError) as err:
        if operation=='enqueue':q.enqueue(u,raw)
        elif operation=='status':q.status(u,a1['envelope_id'])
        else:q.retry_quarantined(a1['envelope_id'])
    assert err.value.status==410


def test_claim_cannot_deliver_expired_after_sweep(setup,monkeypatch):
    _,q,clock,u,c,raw,*_=setup
    _,a1=q.enqueue(u,raw)
    clock[0]=a1['expires_at']-1
    original=q._sweep
    def advance(db,now):
        original(db,now);clock[0]+=1
    monkeypatch.setattr(q,'_sweep',advance)
    assert q.claim(c) is None


def test_release_rechecks_current_lease_deadline(setup,monkeypatch):
    _,q,clock,u,c,raw,*_=setup
    q.enqueue(u,raw);claim=q.claim(c)
    clock[0]=claim['lease_until']-1
    original=q._sweep
    def advance(db,now):
        original(db,now);clock[0]+=1
    monkeypatch.setattr(q,'_sweep',advance)
    with pytest.raises(RelayError) as err:q.release(c,claim['lease_id'],'transient_storage')
    assert err.value.status==409


def test_periodic_cleanup_removes_expired_nonce_and_minimizes_tombstone(setup):
    _,q,clock,u,_,raw,*_=setup
    h=[(k.lower().encode(),v.encode()) for k,v in headers(u,'POST','/relay/v1/envelopes',raw,clock[0]).items()]
    q.authenticate(h,'POST',b'/relay/v1/envelopes',raw,'upload')
    _,a1=q.enqueue(u,raw)
    clock[0]+=601;q.sweep()
    with sqlite3.connect(q.db_path) as db:assert db.execute('SELECT count(*) FROM nonces').fetchone()[0]==0
    clock[0]=a1['expires_at'];q.sweep()
    with sqlite3.connect(q.db_path) as db:
        assert db.execute('SELECT header,envelope,receipt FROM envelopes').fetchone()==(b'',None,None)


def crash_operation(config,now,operation,raw,lease_id,receipt,after_commit):
    q=RelayQueue(config,clock=lambda:now)
    original=q.transaction
    calls=0
    @contextmanager
    def crashing():
        nonlocal calls
        calls+=1
        target=calls==2  # Operation first commits the expiry sweep, then its write.
        with original() as db:
            yield db
            if target and not after_commit:os._exit(31)
        if target:os._exit(32)
    q.transaction=crashing
    if operation=='a1':q.enqueue(config.credentials[0],raw)
    else:
        import json
        q.submit_receipt(config.credentials[1],json.loads(raw)['header']['envelope_id'],lease_id,receipt)
    os._exit(99)


@pytest.mark.parametrize('operation',['a1','a2'])
@pytest.mark.parametrize('after_commit',[False,True])
def test_actual_process_exit_before_and_after_commit(setup,operation,after_commit):
    config,q,clock,u,c,raw,p,rk=setup
    lease=None;receipt=None
    if operation=='a2':
        q.enqueue(u,raw);lease=q.claim(c)['lease_id'];receipt=sign_receipt(raw,p,rk,uid())
    child=multiprocessing.get_context('spawn').Process(target=crash_operation,
        args=(config,clock[0],operation,raw,lease,receipt,after_commit))
    child.start();child.join(15)
    if child.is_alive():child.kill();child.join();pytest.fail('crash probe exceeded deadline')
    assert child.exitcode==(32 if after_commit else 31)
    restarted=RelayQueue(config,clock=lambda:clock[0])
    with sqlite3.connect(q.db_path) as db:
        rows=db.execute('SELECT state,envelope FROM envelopes').fetchall()
    if operation=='a1':
        assert rows==([('queued',raw)] if after_commit else [])
        assert restarted.enqueue(u,raw)[0]==202
    else:
        assert rows==([('committed',None)] if after_commit else [('leased',raw)])
        result=restarted.submit_receipt(c,__import__('json').loads(raw)['header']['envelope_id'],lease,receipt)
        assert result['status']=='committed'
