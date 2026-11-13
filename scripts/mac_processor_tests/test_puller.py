import errno
import hashlib
import json
from email.utils import formatdate
import time

import pytest

from health_server.mac_keys import KeyUnavailable
from health_server.mac_relay import MacPuller,RelayUnavailable
from health_server.mac_store import MacConflict
from health_server.relay_config import RelayConfig,pairing_mapping
from health_server.relay_crypto import b64,canonical,seal_batch,ProtocolError
from health_server.relay_queue import RelayError,RelayQueue
from test_store import store,uid


def local_relay(store,tmp_path):
    cfg,w,keys,clock,_,p,_=store
    relay_cfg=RelayConfig.from_mapping(dict(profile='relay-synthetic',synthetic_only=True,warehouse_id=p.warehouse_id,volume_id=uid(),pairings=[pairing_mapping(p)],credentials=[
        dict(principal_id=uid(),key_id=uid(),role='upload',warehouse_id=p.warehouse_id,device_id=p.device_id,pairing_epoch=p.pairing_epoch,secret=b64(bytes(range(32)))),
        dict(principal_id=cfg.consumer_principal_id,key_id=cfg.key_ids['consumer'],role='consumer',warehouse_id=p.warehouse_id,secret=b64(keys.load('consumer',cfg.key_ids['consumer'])))]),tmp_path/'relay')
    RelayQueue.initialize(relay_cfg)
    return RelayQueue(relay_cfg,clock=lambda:clock[0])


class DirectClient:
    """Protocol/store adapter for deterministic failure injection; wire tested separately."""
    def __init__(self,relay):self.relay=relay;self.lose_reply=False;self.offline=False;self.calls=0;self.server_time=int(relay.clock());self.elapsed=0
    def request(self,method,path,body):
        self.calls+=1
        if self.offline:raise RelayUnavailable()
        c=self.relay.config.credentials[1]
        if path=='/relay/v1/claims':
            self.server_time=int(self.relay.clock())
            return self.relay.claim(c)
        obj=json.loads(body)
        if path.endswith('/receipt'):
            result=self.relay.submit_receipt(c,path.split('/')[-2],obj['lease_id'],canonical(obj['receipt']))
            if self.lose_reply:self.lose_reply=False;raise RelayUnavailable()
            return result
        return self.relay.release(c,path.split('/')[-2],obj['reason'])


def test_a2_lost_reply_recovers_without_duplicate_work(store,tmp_path):
    cfg,w,keys,clock,device,p,batch=store
    relay=local_relay(store,tmp_path);client=DirectClient(relay)
    raw=seal_batch(batch,p,device);_,a1=relay.enqueue(relay.config.credentials[0],raw)
    client.lose_reply=True;puller=MacPuller(w,client)
    assert puller.cycle()==2 and puller.state=='network_backoff'
    assert relay.status(relay.config.credentials[0],a1['envelope_id'])['status']=='committed'
    assert puller.cycle()==0 and puller.pending is None
    with w.transaction() as db:
        assert db.execute('SELECT count(*) FROM health_samples').fetchone()[0]==1
        assert db.execute('SELECT count(*) FROM rm3_jobs').fetchone()[0]==1
        assert db.execute('SELECT posted FROM rm3_receipts').fetchone()[0]==1


def test_protected_data_denial_prevents_claim_and_recovers(store,tmp_path):
    _,w,keys,_,device,p,batch=store
    relay=local_relay(store,tmp_path);client=DirectClient(relay)
    raw=seal_batch(batch,p,device);relay.enqueue(relay.config.credentials[0],raw)
    puller=MacPuller(w,client);keys.unavailable=True
    assert puller.cycle()==2 and puller.state=='paused_key' and client.calls==0
    assert w.open_connections==0
    keys.unavailable=False
    assert puller.cycle()==0 and puller.state=='stored'


def test_network_and_same_day_resume(store,tmp_path):
    _,w,_,clock,device,p,batch=store
    relay=local_relay(store,tmp_path);client=DirectClient(relay)
    relay.enqueue(relay.config.credentials[0],seal_batch(batch,p,device))
    puller=MacPuller(w,client);client.offline=True
    assert puller.cycle()==2
    clock[0]+=8*3600;client.offline=False
    start=time.monotonic()
    assert puller.cycle()==0
    assert time.monotonic()-start<300


def test_precommit_denial_discards_old_claim_and_reclaims(store,tmp_path):
    _,w,_,clock,device,p,batch=store
    relay=local_relay(store,tmp_path);client=DirectClient(relay)
    relay.enqueue(relay.config.credentials[0],seal_batch(batch,p,device))
    puller=MacPuller(w,client);original=w.accept
    def fail(*a,**k):raise KeyUnavailable()
    w.accept=fail
    assert puller.cycle()>0 and puller.pending is None and not puller.committed
    w.accept=original;clock[0]+=121
    assert puller.cycle()==0 and puller.state=='stored'


@pytest.fixture
def leased_envelope(store,tmp_path,monkeypatch):
    import health_server.mac_relay as module

    cfg,w,_,clock,device,p,batch=store
    relay=local_relay(store,tmp_path)
    raw=seal_batch(batch,p,device)
    upload=relay.config.credentials[0]
    _,a1=relay.enqueue(upload,raw)
    calls=[]
    release_hooks=[]

    def exchange(url,method,headers,body):
        assert url.startswith(cfg.relay_origin)
        path=url.removeprefix(cfg.relay_origin)
        calls.append(path)
        try:
            consumer=relay.authenticate(
                [(name.encode(),value.encode()) for name,value in headers.items()],
                method,path.encode(),body,'consumer')
            if path=='/relay/v1/claims':
                value=relay.claim(consumer)
            elif path.endswith('/release'):
                reason=json.loads(body)['reason']
                value=relay.release(consumer,path.split('/')[-2],reason)
                for hook in release_hooks:
                    value=hook(value,reason)
            else:
                obj=json.loads(body)
                value=relay.submit_receipt(consumer,path.split('/')[-2],obj['lease_id'],canonical(obj['receipt']))
        except RelayError as error:
            return error.status,b'',None
        return (204 if value is None else 200,b'' if value is None else canonical(value),
                formatdate(clock[0],usegmt=True))

    monkeypatch.setattr(module,'exchange',exchange)
    puller=MacPuller(w)
    puller.client.clock=lambda:clock[0]
    return puller,raw,lambda:relay.status(upload,a1['envelope_id']),calls,release_hooks


@pytest.mark.parametrize('failure,state,reason',[
    ('recipient','paused_key','key_unavailable'),
    ('storage','storage_backoff','transient_storage'),
    ('nontransient_storage','storage_backoff',None),
])
def test_precommit_release_uses_fresh_credential_and_fixed_reason(store,leased_envelope,monkeypatch,failure,state,reason):
    import health_server.mac_store as module

    _,w,keys,_,_,_,_=store
    puller,_,relay_status,calls,hooks=leased_envelope
    loads=[]
    original=keys.load

    def load(purpose,key_id):
        loads.append(purpose)
        if purpose=='recipient' and calls and failure=='recipient':
            raise KeyUnavailable()
        return original(purpose,key_id)

    def storage_failure(*args,**kwargs):
        code=errno.ENOSPC if failure=='storage' else errno.EACCES
        raise OSError(code,'synthetic storage unavailable')

    def check_reason(value,reported_reason):
        assert reported_reason==reason
        return value

    hooks.append(check_reason)
    monkeypatch.setattr(keys,'load',load)
    if failure!='recipient':
        monkeypatch.setattr(module.IngestRepository,'ingest_batch',storage_failure)
    assert puller.cycle()==2
    assert puller.state==state and puller.pending is None
    if reason is None:
        assert calls==['/relay/v1/claims'] and loads.count('consumer')==2
        assert relay_status()['status']=='leased'
    else:
        assert len(calls)==2 and calls[-1].endswith('/release')
        assert loads.count('consumer')==3
        assert relay_status()['status']=='queued'
    with w.transaction() as db:
        assert db.execute('SELECT count(*) FROM rm3_receipts').fetchone()[0]==0


@pytest.mark.parametrize('denial',['all_keys','revoked_consumer','storage'])
def test_release_auth_failure_waits_for_lease_expiry(store,leased_envelope,monkeypatch,denial):
    import health_server.mac_store as module

    _,w,keys,clock,_,_,_=store
    puller,_,relay_status,calls,_=leased_envelope
    original=keys.load
    consumer_checks=[]

    def load(purpose,key_id):
        if purpose=='recipient' and calls:
            if denial=='all_keys':
                keys.unavailable=True
            raise KeyUnavailable()
        if purpose=='consumer':
            consumer_checks.append(purpose)
            if denial=='revoked_consumer' and calls:
                w.revoke_credential('consumer',w.config.key_ids['consumer'])
        return original(purpose,key_id)

    monkeypatch.setattr(keys,'load',load)
    if denial=='storage':
        connect=module.connect_cipher

        def connect_with_fault(*args,**kwargs):
            if len(consumer_checks)==3:
                raise OSError(errno.EIO,'synthetic credential storage failure')
            return connect(*args,**kwargs)

        monkeypatch.setattr(module,'connect_cipher',connect_with_fault)
    assert puller.cycle()==2
    assert puller.state=='paused_key' and puller.pending is None
    assert len(consumer_checks)==3 and calls==['/relay/v1/claims']
    assert relay_status()['status']=='leased'
    clock[0]+=121
    assert relay_status()['status']=='queued'


@pytest.mark.parametrize('point',['prior_receipt','commit','rollback','close','expired'])
def test_release_requires_certain_precommit_rollback(store,leased_envelope,monkeypatch,point):
    import health_server.mac_store as module

    _,w,keys,_,_,_,_=store
    puller,raw,relay_status,calls,_=leased_envelope
    if point=='prior_receipt':
        w.accept(raw)
    original=keys.load

    def load(purpose,key_id):
        if purpose=='recipient' and calls:
            if point=='expired':
                puller.remaining=0
            if point in ('prior_receipt','rollback','close','expired'):
                raise KeyUnavailable()
        return original(purpose,key_id)

    with monkeypatch.context() as patch:
        patch.setattr(keys,'load',load)
        if point in ('commit','rollback','close'):
            connect=module.connect_cipher

            class ConnectionFault:
                def __init__(self,db):
                    self.db=db

                def __getattr__(self,name):
                    return getattr(self.db,name)

                def commit(self):
                    self.db.commit()
                    if point=='commit':
                        raise OSError(errno.EIO,'synthetic commit result unavailable')

                def rollback(self):
                    if point=='rollback':
                        raise OSError(errno.EIO,'synthetic rollback failed')
                    self.db.rollback()

                def close(self):
                    self.db.close()
                    if point=='close':
                        raise OSError(errno.EIO,'synthetic close result unavailable')

            def connect_with_fault(*args,**kwargs):
                db=connect(*args,**kwargs)
                return ConnectionFault(db) if calls else db

            patch.setattr(module,'connect_cipher',connect_with_fault)

        assert puller.cycle()==2
    assert puller.pending is None and calls==['/relay/v1/claims']
    assert relay_status()['status']=='leased'
    with w.transaction() as db:
        assert db.execute('SELECT count(*) FROM rm3_receipts').fetchone()[0]==int(point in ('prior_receipt','commit'))


@pytest.mark.parametrize('error',[KeyUnavailable,MacConflict])
def test_postcommit_error_does_not_release_accepted_batch(store,leased_envelope,monkeypatch,error):
    _,w,_,_,_,_,_=store
    puller,_,relay_status,calls,_=leased_envelope

    def unavailable(envelope_id):
        raise error()

    monkeypatch.setattr(w,'receipt_for',unavailable)
    assert puller.cycle()==2
    assert puller.state!='quarantined'
    assert calls==['/relay/v1/claims'] and relay_status()['status']=='leased'
    with w.transaction() as db:
        assert db.execute('SELECT count(*) FROM rm3_receipts').fetchone()[0]==1


@pytest.mark.parametrize('response',['confirmed','wrong_hash','receipt','lost'])
def test_permanent_rejection_reports_only_confirmed_quarantine(store,leased_envelope,monkeypatch,response):
    import health_server.mac_store as module

    puller,_,relay_status,calls,hooks=leased_envelope

    def invalid(*args,**kwargs):
        raise ProtocolError('synthetic invalid envelope')

    def reply(value,reason):
        assert reason=='invalid_envelope'
        if response=='lost':
            raise RelayUnavailable()
        if response=='wrong_hash':
            return value|{'envelope_sha256':'0'*64}
        if response=='receipt':
            return value|{'receipt':{}}
        return value

    monkeypatch.setattr(module,'verify_envelope',invalid)
    hooks.append(reply)
    assert puller.cycle()==2 and puller.pending is None
    assert len(calls)==2 and calls[-1].endswith('/release')
    assert (puller.state=='quarantined')==(response=='confirmed')
    assert relay_status()['status']=='quarantined'


def test_revoked_pending_claim_does_not_block_next_claim(store,tmp_path):
    _,w,_,clock,device,p,batch=store
    relay=local_relay(store,tmp_path);client=DirectClient(relay)
    relay.enqueue(relay.config.credentials[0],seal_batch(batch,p,device))
    original=client.request;claims=[];deny=[True]
    def request(method,path,body):
        if path=='/relay/v1/claims':claims.append(path)
        if path.endswith('/receipt') and deny[0]:raise RelayUnavailable(401)
        return original(method,path,body)
    client.request=request;puller=MacPuller(w,client)
    assert puller.cycle()>0 and puller.pending is None
    clock[0]+=121;deny[0]=False
    assert puller.cycle()==0 and len(claims)==2


def test_mac_clock_skew_does_not_invalidate_relative_relay_lease(store,tmp_path,monkeypatch):
    import health_server.mac_relay as module
    _,w,_,clock,device,p,batch=store
    relay=local_relay(store,tmp_path);client=DirectClient(relay)
    relay.enqueue(relay.config.credentials[0],seal_batch(batch,p,device))
    monkeypatch.setattr(module.time,'time',lambda:clock[0]+200)
    assert MacPuller(w,client).cycle()==0


def test_malformed_claims_back_off_then_valid_claim_recovers(store,tmp_path):
    import copy
    _,w,_,clock,device,p,batch=store
    relay=local_relay(store,tmp_path);client=DirectClient(relay)
    relay.enqueue(relay.config.credentials[0],seal_batch(batch,p,device))
    original=client.request;claim=original('POST','/relay/v1/claims',b'{}')
    bad=[]
    for value in (None,{}, {'header':None}):
        entry=copy.deepcopy(claim);entry['envelope']=value;bad.append(entry)
    entry=copy.deepcopy(claim);entry['lease_until']='bad';bad.append(entry)
    puller=MacPuller(w,client)
    for entry in bad:
        client.request=lambda *args:entry
        assert puller.cycle()>0 and puller.state=='network_backoff' and puller.pending is None
    client.request=original;clock[0]+=121
    assert puller.cycle()==0
