import asyncio
import json
import os

import httpx
import pytest

from health_server.mac_api import MacAPI
from health_server.mac_jobs import MacJobs,deterministic_result
from health_server.mac_relay import MacPuller
from health_server.mac_store import MacWarehouse,MacConflict,MacUnauthorized
from health_server.relay_crypto import b64,canonical,seal_batch
from test_store import store


def test_worker_audits_only_successful_claims(store):
    cfg, warehouse, keys, _, device, pairing, batch = store
    jobs = MacJobs(warehouse)
    token = keys.load('worker', cfg.key_ids['worker'])

    def claim_count():
        with warehouse.transaction() as db:
            return db.execute("SELECT count(*) FROM audit_log WHERE action='worker.task.claim'").fetchone()[0]

    assert jobs.claim(token) is None
    assert claim_count() == 0

    warehouse.accept(seal_batch(batch, pairing, device))
    assert jobs.claim(token) is not None
    assert claim_count() == 1
    assert jobs.claim(token) is None
    assert claim_count() == 1


def test_worker_lease_recovery_and_no_raw_context(store):
    cfg,w,keys,clock,device,p,batch=store
    raw=seal_batch(batch,p,device);w.accept(raw)
    token=keys.load('worker',cfg.key_ids['worker']);jobs=MacJobs(w)
    claim=jobs.claim(token)
    assert claim['context']['daily_metrics'][0]['metrics']['steps']==1234
    encoded=canonical(claim)
    for marker in (b'RM3_PRIVATE_HEALTH_SENTINEL',b'external_uuid',p.device_id.encode(),batch['batch_id'].encode()):assert marker not in encoded
    assert jobs.claim(token) is None
    clock[0]+=120
    new=MacJobs(MacWarehouse(cfg,keys,clock=lambda:clock[0])).claim(token)
    assert new['job_id']==claim['job_id'] and new['lease_id']!=claim['lease_id']
    with pytest.raises(MacConflict):jobs.complete(claim['job_id'],claim['lease_id'],deterministic_result(claim['context']),token)
    result=deterministic_result(new['context'])
    jobs.complete(new['job_id'],new['lease_id'],result,token)
    jobs.complete(new['job_id'],new['lease_id'],result,token)
    assert jobs.claim(token) is None
    assert not (cfg.root/'unused-inbox').exists()


def test_worker_failure_is_retried_but_does_not_delay_a2(store):
    cfg,w,keys,clock,device,p,batch=store
    raw=seal_batch(batch,p,device);w.accept(raw)
    receipt=w.receipt_for(json.loads(raw)['header']['envelope_id'])
    token=keys.load('worker',cfg.key_ids['worker']);jobs=MacJobs(w);claim=jobs.claim(token)
    jobs.release(claim['job_id'],claim['lease_id'],token)
    assert jobs.claim(token) is None
    clock[0]+=300
    assert jobs.claim(token)['job_id']==claim['job_id']
    assert w.receipt_for(json.loads(raw)['header']['envelope_id'])==receipt


def test_worker_role_and_revocation_are_checked_in_write_transaction(store):
    cfg,w,keys,_,device,p,batch=store
    w.accept(seal_batch(batch,p,device));jobs=MacJobs(w)
    with pytest.raises(MacUnauthorized):jobs.claim(keys.load('consumer',cfg.key_ids['consumer']))
    token=keys.load('worker',cfg.key_ids['worker']);claim=jobs.claim(token)
    w.revoke_credential('worker',cfg.key_ids['worker'])
    with pytest.raises(MacUnauthorized):jobs.complete(claim['job_id'],claim['lease_id'],deterministic_result(claim['context']),token)
    with w.transaction() as db:
        assert db.execute('SELECT state FROM rm3_jobs').fetchone()[0]=='leased'
        assert db.execute("SELECT count(*) FROM audit_log WHERE action='relay.credential.revoke'").fetchone()[0]==1


def test_loopback_api_has_only_worker_aggregate_routes(store):
    cfg,w,keys,_,device,p,batch=store
    w.accept(seal_batch(batch,p,device));api=MacAPI(w,MacPuller(w))
    async def run():
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=api),base_url='http://127.0.0.1') as client:
            assert (await client.get('/healthz')).status_code==200
            for path in ('/docs','/api/v1/mobile/ingest-batch','/raw','/admin','/relay/v1/claims'):
                assert (await client.get(path)).status_code==404
            assert (await client.post('/local/v1/tasks/claim',content=b'{}')).status_code==401
            wrong={'Authorization':'Bearer '+b64(keys.load('consumer',cfg.key_ids['consumer']))}
            assert (await client.post('/local/v1/tasks/claim',content=b'{}',headers=wrong)).status_code==401
            auth={'Authorization':'Bearer '+b64(keys.load('worker',cfg.key_ids['worker']))}
            claim=(await client.post('/local/v1/tasks/claim',content=b'{}',headers=auth)).json()
            path='/local/v1/tasks/'+claim['job_id']+'/complete'
            body={'lease_id':claim['lease_id'],'result':{'message':'unexpected health advice'}}
            assert (await client.post(path,content=canonical(body),headers=auth)).status_code==409
            body['result']=deterministic_result(claim['context'])
            assert (await client.post(path,content=canonical(body),headers=auth)).status_code==200
    asyncio.run(run())


def test_worker_key_unavailable_does_not_block_intake_or_later_recovery(store):
    cfg,w,keys,clock,device,p,batch=store
    # Initial worker binding was never available; owner intake must still start.
    with w.transaction() as db:db.execute("DELETE FROM rm3_credentials WHERE purpose='worker'")
    token=keys.values.pop(('worker',cfg.key_ids['worker']))
    owner=MacWarehouse(cfg,keys,clock=lambda:clock[0])
    raw=seal_batch(batch,p,device);owner.accept(raw)
    assert owner.receipt_for(json.loads(raw)['header']['envelope_id'])
    keys.values['worker',cfg.key_ids['worker']]=token
    jobs=MacJobs(owner);claim=jobs.claim(token)
    assert claim
    owner.revoke_credential('worker',cfg.key_ids['worker'])
    restarted=MacWarehouse(cfg,keys)
    with pytest.raises(MacUnauthorized):MacJobs(restarted).claim(token)


def test_worker_bool_cannot_replace_numeric_count(store):
    cfg,w,keys,_,device,p,batch=store
    w.accept(seal_batch(batch,p,device));token=keys.load('worker',cfg.key_ids['worker'])
    jobs=MacJobs(w);claim=jobs.claim(token);result=deterministic_result(claim['context'])
    assert result['processed_days']==1
    result['processed_days']=True
    with pytest.raises(MacConflict):jobs.complete(claim['job_id'],claim['lease_id'],result,token)
    with w.transaction() as db:assert db.execute('SELECT state FROM rm3_jobs').fetchone()[0]=='leased'


@pytest.mark.parametrize('replacement',['changed','consumer_reuse'])
def test_conflicting_worker_key_does_not_prevent_owner_restart(store,replacement):
    cfg,w,keys,clock,device,p,batch=store
    token=os.urandom(32) if replacement=='changed' else keys.load('consumer',cfg.key_ids['consumer'])
    keys.values['worker',cfg.key_ids['worker']]=token
    owner=MacWarehouse(cfg,keys,clock=lambda:clock[0])
    raw=seal_batch(batch,p,device);owner.accept(raw)
    assert owner.receipt_for(json.loads(raw)['header']['envelope_id'])
    with pytest.raises(MacUnauthorized):MacJobs(owner).claim(token)
