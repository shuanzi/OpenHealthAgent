"""HTTP boundary tests use real signature/nonce/store, never a model API."""
import asyncio
import hashlib
import hmac
import json
import uuid

import httpx
import pytest

from health_server.relay_crypto import b64, canonical
from health_server.relay_api import RelayApp
from test_queue import setup, keys


def headers(c,method,path,body,now,nonce=None):
    nonce=nonce or str(uuid.uuid4());stamp=str(now)
    text='\n'.join(['OHA-RELAY-HTTP-v1',method,path,c.principal_id,c.key_id,stamp,nonce,hashlib.sha256(body).hexdigest()])
    return {'X-Relay-Principal-Id':c.principal_id,'X-Relay-Key-Id':c.key_id,
            'X-Relay-Timestamp':stamp,'X-Relay-Nonce':nonce,'X-Relay-Signature':b64(hmac.digest(c.secret,text.encode(),'sha256'))}


def call(app,method,path,*,body=b'',credential=None,now=1800000000,extra=None):
    async def run():
        h=headers(credential,method,path,body,now) if credential else {}
        if extra:h.update(extra)
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app),base_url='http://relay.test') as client:
            return await client.request(method,path,content=body,headers=h)
    return asyncio.run(run())


def test_exact_allowlist_healthz_and_signed_upload(setup):
    config,q,clock,u,c,raw,*_=setup
    app=RelayApp(q)
    assert call(app,'GET','/healthz').json()=={'status':'ok'}
    for path in ['/docs','/api/v1/mobile/ingest-batch','/summary','/relay/v1/envelopes/','/healthz?x=1','/relay%2Fv1/envelopes']:
        assert call(app,'GET',path).status_code==404
    assert call(app,'DELETE','/healthz').status_code==405
    assert call(app,'POST','/relay/v1/envelopes',body=raw).status_code==401
    assert call(app,'POST','/relay/v1/envelopes',body=raw,credential=c).status_code==401
    a1=call(app,'POST','/relay/v1/envelopes',body=raw,credential=u)
    assert a1.status_code==202
    path='/relay/v1/envelopes/'+a1.json()['envelope_id']
    assert call(app,'GET',path,credential=u).json()==a1.json()
    assert call(app,'GET',path,credential=c).status_code==401
    assert call(app,'POST','/relay/v1/claims',body=b'{"limit":1}',credential=c).status_code==200


def test_nonce_persists_restart_duplicate_header_and_clock(setup):
    config,q,clock,u,_,raw,*_=setup
    app=RelayApp(q);path='/relay/v1/envelopes'
    h=headers(u,'POST',path,raw,clock[0])
    async def run():
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app),base_url='http://relay.test') as client:
            assert (await client.post(path,content=raw,headers=h)).status_code==202
        from health_server.relay_queue import RelayQueue
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=RelayApp(RelayQueue(config,clock=lambda:clock[0]))),base_url='http://relay.test') as client:
            assert (await client.post(path,content=raw,headers=h)).status_code==409
            assert (await client.post(path,content=raw,headers=list(h.items())+[('X-Relay-Nonce',str(uuid.uuid4()))])).status_code==401
    asyncio.run(run())
    assert call(app,'POST',path,body=raw,credential=u,now=clock[0]-301).status_code==401
    assert call(app,'POST',path,body=raw,credential=u,extra={'Content-Encoding':'gzip'}).status_code==415


def test_timed_out_jobs_keep_slots_until_execution_finishes(setup,monkeypatch):
    import threading
    import health_server.relay_api as module
    _,q,_,u,_,raw,*_=setup
    app=RelayApp(q);release=threading.Event();original=app._dispatch
    def slow(*args):
        assert release.wait(3)
        return original(*args)
    app._dispatch=slow
    monkeypatch.setattr(module,'RESPONSE_SECONDS',0.03)
    async def run():
        try:
            async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app),base_url='http://relay.test') as client:
                path='/relay/v1/envelopes'
                responses=await asyncio.gather(*(client.post(path,content=raw,headers=headers(u,'POST',path,raw,1800000000)) for _ in range(4)))
                assert [r.status_code for r in responses]==[503]*4
                assert app.in_flight==4
                assert (await client.get('/healthz')).status_code==200
                denied=await client.post(path,content=raw,headers=headers(u,'POST',path,raw,1800000000))
                assert denied.status_code==429 and 'retry-after' in denied.headers
                release.set()
                await asyncio.gather(*app.pending)
                await asyncio.sleep(0)
                assert app.in_flight==0
                assert (await client.post(path,content=raw,headers=headers(u,'POST',path,raw,1800000000))).status_code==202
        finally:release.set()
    asyncio.run(run())


def test_control_body_limits_and_bad_signature_are_redacted(setup):
    _,q,_,u,c,raw,*_=setup
    app=RelayApp(q)
    bad=call(app,'POST','/relay/v1/envelopes',body=raw,credential=u,extra={'X-Relay-Signature':b64(bytes(32))})
    assert bad.status_code==401 and bad.json()=={'error':'relay_request_rejected'}
    assert call(app,'POST','/relay/v1/claims',body=b'x'*8193,credential=c).status_code==413
    assert call(app,'POST','/relay/v1/envelopes',body=b'x'*(1024*1024+1),credential=u).status_code==413
    for body in [b'{"limit":true}',b'{"limit":2}',b'{"limit":1,"extra":1}']:
        assert call(app,'POST','/relay/v1/claims',body=body,credential=c).status_code==400


@pytest.mark.parametrize('changes', [
    {'signature': b64(bytes(64))},
    {'unexpected': 'RM5_SYNTHETIC_INVALID_ENVELOPE'},
], ids=['device_signature', 'envelope_schema'])
def test_authenticated_invalid_envelope_is_not_enqueued(setup, changes):
    _, q, clock, upload, _, raw, *_ = setup
    app = RelayApp(q)
    path = '/relay/v1/envelopes'
    invalid = canonical(json.loads(raw) | changes)
    signed = headers(upload, 'POST', path, invalid, clock[0])
    rejected = call(app, 'POST', path, body=invalid, extra=signed)
    assert rejected.status_code == 401
    assert rejected.json() == {'error': 'relay_request_rejected'}
    # The recorded nonce proves that HMAC and pairing passed before rejection.
    assert call(app, 'POST', path, body=invalid, extra=signed).status_code == 409
    with q.transaction() as db:
        assert db.execute('SELECT count(*) FROM envelopes').fetchone()[0] == 0
    assert call(app, 'POST', path, body=raw, credential=upload).status_code == 202
