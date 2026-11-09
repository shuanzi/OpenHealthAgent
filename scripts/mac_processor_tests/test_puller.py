import hashlib
import json
import time

from health_server.mac_relay import MacPuller,RelayUnavailable
from health_server.relay_config import RelayConfig,pairing_mapping
from health_server.relay_crypto import b64,canonical,seal_batch
from health_server.relay_queue import RelayQueue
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
    from health_server.mac_keys import KeyUnavailable
    _,w,_,clock,device,p,batch=store
    relay=local_relay(store,tmp_path);client=DirectClient(relay)
    relay.enqueue(relay.config.credentials[0],seal_batch(batch,p,device))
    puller=MacPuller(w,client);original=w.accept
    def fail(*a,**k):raise KeyUnavailable()
    w.accept=fail
    assert puller.cycle()>0 and puller.pending is None and not puller.committed
    w.accept=original;clock[0]+=121
    assert puller.cycle()==0 and puller.state=='stored'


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
