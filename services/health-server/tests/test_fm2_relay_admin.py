import hashlib
import json
import sys
from contextlib import closing
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import threading
from urllib.parse import urlsplit

import pytest

pytest.importorskip('rfc8785')
pytest.importorskip('pyhpke')
pytest.importorskip('sqlcipher3')

from cryptography.hazmat.primitives.asymmetric import ed25519
from starlette.testclient import TestClient

from health_server.mac_api import MacAPI
from health_server import mac_admin
from health_server.mac_family_admin import DEVICE_DOMAIN
from health_server.mac_http import HTTPUnavailable, exchange
from health_server.mac_relay import MacPuller, RelayClient, RelayUnavailable
from health_server.mac_store import MacWarehouse
from health_server.relay_api import RelayApp
from health_server.relay_config import FAMILY_RELAY_PROFILE, RelayConfig, parse_pairing
from health_server.relay_crypto import RELAY_ADMIN_DOMAIN, b64, canonical, seal_batch, unb64, verify_receipt
from health_server.relay_queue import RelayQueue

from test_fm1_family_warehouse import fact_batch, family, uid


class RelayEnvironment:
    def __init__(self,w,root,times,monkeypatch):
        self.times=times
        self.w=w
        self.key=w.config.key_ids['admin']
        self.secret=ed25519.Ed25519PrivateKey.from_private_bytes(w.keys.load('admin',self.key))
        cfg=w.config
        self.mapping=dict(profile=FAMILY_RELAY_PROFILE,synthetic_only=False,warehouse_id=cfg.warehouse_id,
            volume_id=uid(),admin_key_id=self.key,admin_public_key=b64(self.secret.public_key().public_bytes_raw()),
            pairings=[],credentials=[dict(principal_id=cfg.consumer_principal_id,key_id=cfg.key_ids['consumer'],
            role='consumer',warehouse_id=cfg.warehouse_id,secret=b64(w.keys.load('consumer',cfg.key_ids['consumer'])))])
        for purpose in ('recipient','receipt'):
            key_id=cfg.key_ids[purpose]
            self.mapping[purpose+'_key_id']=key_id
            self.mapping[purpose+'_public']=b64(w.keys.public(purpose,key_id))
        self.cfg=RelayConfig.from_mapping(self.mapping,root)
        RelayQueue.initialize(self.cfg)
        self.restart()
        self.offline=False
        self.drop_response=False
        self.reject_admin=None
        self.legacy_revoke_errors=False
        monkeypatch.setattr('health_server.mac_relay.exchange',self.exchange)

    def restart(self):
        self.queue=RelayQueue(self.cfg,clock=lambda:self.times[0],free_bytes=lambda:2**30)
        self.relay=TestClient(RelayApp(self.queue),base_url=self.w.config.relay_origin)

    def exchange(self,url,method,headers,body):
        assert url.startswith(self.w.config.relay_origin+'/')
        path=urlsplit(url).path
        if self.offline:
            raise HTTPUnavailable()
        if self.reject_admin and path.startswith('/relay/v1/admin/'):
            return self.reject_admin,b'{}',formatdate(self.times[0],usegmt=True)
        r=self.relay.request(method,path,headers=headers,content=body)
        if self.drop_response and path.startswith('/relay/v1/admin/'):
            self.drop_response=False
            raise HTTPUnavailable()
        content=r.content
        if self.legacy_revoke_errors and path.endswith('/revoke') and r.status_code==404:
            content=b'{"error":"relay_request_rejected"}'
        return r.status_code,content,formatdate(self.times[0],usegmt=True)

    def signed(self,command,*,key=None,raw=None):
        action=command['action']
        path='/relay/v1/admin/pairings'+('/revoke' if action=='revoke' else '')
        signer=key or self.secret
        return self.relay.post(path,content=canonical(command) if raw is None else raw,
            headers={'X-OHA-Admin-Key-Id':self.key,'X-OHA-Admin-Signature':b64(signer.sign(RELAY_ADMIN_DOMAIN+canonical(command))),
                     'Content-Type':'application/json'})

    def command(self,action,device,epoch):
        return dict(protocol='oha-relay-admin-v1',action=action,request_id=uid(),nonce=uid(),issued_at=self.times[0],
                    warehouse_id=self.w.config.warehouse_id,device_id=device,pairing_epoch=epoch)


def device_response(invite,device):
    response=dict(protocol='oha-family-pair-v1',kind='device_response',invite_id=invite['invite_id'],
        invite_sha256=hashlib.sha256(canonical(invite)).hexdigest(),device_id=invite['device_id'],
        pairing_epoch=invite['pairing_epoch'],device_signing_key_id=uid(),
        device_signing_public=b64(device.public_key().public_bytes_raw()))
    response['proof']=b64(device.sign(DEVICE_DOMAIN+canonical(response)))
    number=int.from_bytes(hashlib.sha256(canonical(response)).digest()[:8],'big')%1000000
    return response,f'{number:06d}'


def test_relay_admin_idempotency_persistent_nonce_and_revocation(family,tmp_path,monkeypatch):
    w,_,_,_,_,times=family
    rel=RelayEnvironment(w,tmp_path/'relay',times,monkeypatch)
    cfg=w.config
    device=ed25519.Ed25519PrivateKey.generate()
    command=rel.command('enroll',uid(),uid()) | dict(device_signing_key_id=uid(),
        device_signing_public=b64(device.public_key().public_bytes_raw()),upload_principal_id=uid(),
        upload_key_id=uid(),upload_secret=b64(bytes(range(32))))
    assert rel.signed(command,key=ed25519.Ed25519PrivateKey.generate()).status_code==401
    assert rel.signed(command|{'issued_at':times[0]-301}).status_code==400
    assert rel.signed(command|{'warehouse_id':uid()}).status_code==401
    assert rel.signed(command|{'member_id':uid()}).status_code==400
    early_revoke=rel.command('revoke',command['device_id'],command['pairing_epoch'])
    assert rel.signed(early_revoke,key=ed25519.Ed25519PrivateKey.generate()).status_code==401
    assert rel.signed(early_revoke|{'warehouse_id':uid()}).status_code==401
    assert rel.signed(early_revoke|{'issued_at':times[0]-301}).status_code==400
    absent=rel.relay.post('/relay/v1/admin/pairings/missing')
    assert (absent.status_code,absent.json())==(404,{'error':'not_found'})
    missing=rel.signed(early_revoke)
    assert missing.status_code==404 and missing.headers['cache-control']=='no-store'
    assert missing.json()==dict(protocol='oha-relay-admin-v1',error='unknown_epoch',
                                **{key:early_revoke[key] for key in ('request_id','device_id','pairing_epoch')})
    noncanonical=json.dumps(command).encode()
    assert rel.signed(command,raw=noncanonical).status_code==201
    cached=rel.signed(early_revoke|{'nonce':uid()})
    assert (cached.status_code,cached.content)==(404,b'{"error":"relay_request_rejected"}')
    rel.restart()
    assert rel.signed(command).status_code==409
    assert rel.signed(command|{'nonce':uid()}).status_code==200
    assert rel.signed(command|{'nonce':uid(),'device_signing_key_id':uid()}).status_code==409
    assert rel.signed(rel.command('revoke',uid(),uid())).status_code==404
    revoke=rel.command('revoke',command['device_id'],command['pairing_epoch'])
    assert rel.signed(revoke).json()['status']=='revoked'
    assert rel.signed(command|{'nonce':uid()}).json()['status']=='revoked'
    assert rel.signed(command|{'nonce':uid(),'request_id':uid()}).status_code==409
    with rel.queue.transaction() as db:
        assert db.execute('SELECT count(*) FROM admin_upload_secrets').fetchone()[0]==0
        assert db.execute('SELECT revoked FROM credentials WHERE principal_id=?',(command['upload_principal_id'],)).fetchone()[0]==1


def test_http_transport_preserves_only_json_revoke_not_found():
    class NotFound(BaseHTTPRequestHandler):
        def do_POST(self):
            self.send_response(404)
            self.send_header('Content-Type', self.headers['X-Test-Type'])
            self.end_headers()
            self.wfile.write(b'{"error":"not_found"}')

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(('127.0.0.1',0),NotFound) as server:
        worker=threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            origin=f'http://127.0.0.1:{server.server_port}'
            revoke='/relay/v1/admin/pairings/revoke'
            for path,media,expected in ((revoke,'application/json',b'{"error":"not_found"}'),
                                        (revoke,'text/html',b''),
                                        ('/relay/v1/admin/pairings','application/json',b'')):
                assert exchange(origin+path,'POST',{'X-Test-Type':media},b'{}')==(404,expected,None)
        finally:
            server.shutdown()
            worker.join(timeout=5)


@pytest.mark.parametrize('deleting',[False,True])
def test_unenrolled_epoch_revoke_converges_and_pending_deletion_survives_restart(family,tmp_path,monkeypatch,deleting):
    warehouse,_,desktop,admin,read,times=family
    relay=RelayEnvironment(warehouse,tmp_path/'relay',times,monkeypatch)
    member=desktop.post('/local/v2/members',headers=admin,json={'slug':'other','display_name':'Other'}).json()['member_id']
    enroll='/local/v2/pairings/enroll'
    invite=desktop.post(enroll,headers=admin,json={'member_id':member,'device_display_name':'Phone'}).json()['invite']
    device=ed25519.Ed25519PrivateKey.generate()
    response,code=device_response(invite,device)
    relay.reject_admin=401
    assert desktop.post(enroll,headers=admin,json=dict(member_id=member,device_response=response,
                       confirmation_code=code)).status_code==409
    device_id,epoch=invite['device_id'],invite['pairing_epoch']
    revoke=f'/local/v2/pairings/{device_id}/revoke'
    delete=f'/local/v2/members/{member}/delete'
    body={'confirm_slug':'other'} if deleting else {'pairing_epoch':epoch}
    relay.reject_admin=None
    relay.legacy_revoke_errors=True
    result=desktop.post(delete if deleting else revoke,headers=admin,json=body)
    assert result.status_code==202 and result.json()['status']=='pending'
    with warehouse.read_snapshot() as db:
        cached_request,=db.execute("SELECT request_id FROM rm3_admin_ops WHERE action='revoke' AND state='pending'").fetchone()
    with relay.queue.transaction() as db:
        assert db.execute('SELECT status_code FROM admin_requests WHERE request_id=?',(cached_request,)).fetchone()[0]==404

    restarted=MacWarehouse(warehouse.config,warehouse.keys,clock=lambda:times[0])
    app=MacAPI(restarted,MacPuller(restarted))
    with closing(TestClient(app,base_url='http://127.0.0.1:18887',client=('127.0.0.1',12345))) as local:
        row=next(row for row in local.get('/local/v2/members',headers=read).json()['items'] if row['member_id']==member)
        assert row['deleting'] is deleting
        if deleting:
            for route in ('overview','status','records'):
                assert local.get('/local/v2/'+route,headers=read,params={'member_id':member}).status_code==404
            assert local.get(f'/local/v2/members/{member}',headers=read).status_code==404
            assert row['last_ingested_at'] is None and row['device_count']==row['agent_token_count']==0
        relay.legacy_revoke_errors=False
        retry=delete if deleting else f'/local/v2/pairings/{device_id}/retry'
        result=local.post(retry,headers=admin,json=body)
        if deleting:
            assert result.status_code==204
            assert member not in [row['member_id'] for row in local.get('/local/v2/members',headers=read).json()['items']]
        else:
            assert result.status_code==200
            assert result.json()=={'device_id':device_id,'pairing_epoch':epoch,'status':'revoked'}
    with restarted.read_snapshot() as db:
        assert db.execute('SELECT state,command FROM rm3_admin_ops WHERE device_id=?',(device_id,)).fetchall()==[('done',None)]*2
        request,=db.execute("SELECT request_id FROM rm3_admin_ops WHERE action='revoke'").fetchone()
        assert request==cached_request
    with relay.queue.transaction() as db:
        assert db.execute('SELECT status_code FROM admin_requests WHERE request_id=?',(request,)).fetchone()[0]==404
        assert db.execute('SELECT count(*) FROM pairings WHERE device_id=?',(device_id,)).fetchone()[0]==0


def test_active_member_deletion_waits_for_request_bound_relay_confirmation(family,tmp_path,monkeypatch):
    warehouse,app,desktop,admin,_,times=family
    relay=RelayEnvironment(warehouse,tmp_path/'relay',times,monkeypatch)
    member=desktop.post('/local/v2/members',headers=admin,json={'slug':'other','display_name':'Other'}).json()['member_id']
    enroll='/local/v2/pairings/enroll'
    invite=desktop.post(enroll,headers=admin,json={'member_id':member,'device_display_name':'Phone'}).json()['invite']
    device=ed25519.Ed25519PrivateKey.generate()
    response,code=device_response(invite,device)
    assert desktop.post(enroll,headers=admin,json=dict(member_id=member,device_response=response,
                       confirmation_code=code)).json()['status']=='active'
    pairing=parse_pairing({k:invite[k] for k in ('warehouse_id','device_id','pairing_epoch','recipient_key_id',
        'recipient_public','receipt_key_id','receipt_public')}|{'device_signing_key_id':response['device_signing_key_id'],
        'device_public':response['device_signing_public']})
    warehouse.accept(seal_batch(fact_batch(pairing.device_id,17),pairing,device))
    delete=f'/local/v2/members/{member}/delete'
    confirmation={'confirm_slug':'other'}

    def local_rows():
        with warehouse.read_snapshot() as db:
            return tuple(db.execute(f'SELECT count(*) FROM {table} WHERE member_id=?',(member,)).fetchone()[0]
                         for table in ('family_members','health_samples','health_sleep_segments','health_workouts'))

    original=local_rows()
    assert all(original)
    fault=None

    class Gateway(BaseHTTPRequestHandler):
        def do_POST(self):
            assert self.path=='/relay/v1/admin/pairings/revoke'
            command=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            payload={'error':'not_found'}
            if fault is not None:
                payload=dict(protocol='oha-relay-admin-v1',error='unknown_epoch',
                             **{key:command[key] for key in ('request_id','device_id','pairing_epoch')})
                if fault!='duplicate':
                    payload.update(fault)
            raw=json.dumps(payload,separators=(',',':')).encode()
            if fault=='duplicate':
                raw=b'{"error":"unknown_epoch",'+raw[1:]
            self.send_response(404)
            self.send_header('Content-Type','application/json')
            self.end_headers()
            self.wfile.write(raw)

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(('127.0.0.1',0),Gateway) as server:
        worker=threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            origin=f'http://127.0.0.1:{server.server_port}'
            with monkeypatch.context() as gateway:
                gateway.setattr('health_server.mac_relay.exchange',
                                 lambda url, method, headers, body: exchange(origin+urlsplit(url).path,method,headers,body))
                for fault in (None, {'protocol':'other'}, {'error':'not_found'}, {'request_id':uid()},
                              {'device_id':uid()}, {'pairing_epoch':uid()}, {'unexpected':True}, 'duplicate'):
                    pending=desktop.post(delete,headers=admin,json=confirmation)
                    assert pending.status_code==202 and pending.json()['status']=='pending'
                    assert local_rows()==original
                    with warehouse.read_snapshot() as db:
                        assert db.execute("SELECT state FROM rm3_admin_ops WHERE action='revoke'").fetchone()==('pending',)
                app.family_admin.cycle()
                assert local_rows()==original
        finally:
            server.shutdown()
            worker.join(timeout=5)

    with relay.queue.transaction() as db:
        assert db.execute('SELECT revoked FROM pairings WHERE device_id=?',(pairing.device_id,)).fetchone()[0]==0
    assert desktop.post(delete,headers=admin,json=confirmation).status_code==204
    assert local_rows()==(0,0,0,0)
    with relay.queue.transaction() as db:
        assert db.execute('SELECT revoked FROM pairings WHERE device_id=?',(pairing.device_id,)).fetchone()[0]==1


def test_family_scans_and_network_reconciliation_with_a2(family,tmp_path,monkeypatch,capsys):
    w,app,desktop,admin,read,times=family
    relay=RelayEnvironment(w,tmp_path/'relay',times,monkeypatch)
    member=desktop.post('/local/v2/members',headers=admin,json={'slug':'other','display_name':'Other'}).json()['member_id']
    enroll='/local/v2/pairings/enroll'
    invite_request={'member_id':member,'device_display_name':'Phone'}
    device=ed25519.Ed25519PrivateKey.generate()
    expired=desktop.post(enroll,headers=admin,json=invite_request).json()['invite']
    times[0]+=600
    response,code=device_response(expired,device)
    confirm=lambda response,code:desktop.post(enroll,headers=admin,json=dict(member_id=member,
        device_response=response,confirmation_code=code))
    assert confirm(response,code).status_code==409

    created=desktop.post(enroll,headers=admin,json=invite_request)
    assert created.status_code==201 and created.headers['cache-control']=='no-store'
    invite=created.json()['invite']
    assert invite['relay_origin']=='https://relay.example.test' and invite['expires_at']==times[0]+600
    response,code=device_response(invite,device)
    assert confirm(response,'000001' if code!='000001' else '000002').status_code==400
    forged=response|{'proof':b64(bytes(64))}
    fake_code=int.from_bytes(hashlib.sha256(canonical(forged)).digest()[:8],'big')%1000000
    assert confirm(forged,f'{fake_code:06d}').status_code==400
    relay.drop_response=True
    pending=confirm(response,code)
    assert pending.status_code==202 and pending.json()['status']=='pending'
    p=parse_pairing({k:invite[k] for k in ('warehouse_id','device_id','pairing_epoch','recipient_key_id',
        'recipient_public','receipt_key_id','receipt_public')}|{'device_signing_key_id':response['device_signing_key_id'],
        'device_public':response['device_signing_public']})
    details=f'/local/v2/members/{member}'
    retry=f'/local/v2/pairings/{p.device_id}/retry'
    epoch={'pairing_epoch':p.pairing_epoch}

    def state(expected, action, *, client=desktop):
        row=client.get(details,headers=read).json()['devices'][0]
        assert (row['status'],row['pending_action'])==(expected,action)

    state('pending_enroll','enroll')
    phone=RelayClient(invite['relay_origin'],invite['upload_principal_id'],invite['upload_key_id'],
                      lambda:unb64(invite['upload_secret']),clock=lambda:times[0])
    raw=seal_batch(fact_batch(p.device_id,17),p,device)
    queued=phone.request('POST','/relay/v1/envelopes',raw)
    assert queued['status']=='queued'
    assert app.puller.cycle()>0 and app.puller.state=='pairing_pending'
    with relay.queue.transaction() as db:
        assert db.execute('SELECT state,attempts FROM envelopes').fetchone()[:]==('queued',0)
    relay.offline=True
    assert confirm(response,code).status_code==202

    restarted=MacWarehouse(w.config,w.keys,clock=lambda:times[0])
    runtime=MacAPI(restarted,MacPuller(restarted))
    with closing(TestClient(runtime,base_url='http://127.0.0.1:18887',client=('127.0.0.1',12345))) as local:
        state('pending_enroll','enroll',client=local)
        assert local.post(retry,headers=read,json=epoch).status_code==401
        assert local.post(retry,headers=admin,json={'pairing_epoch':uid()}).status_code==404
        paused=local.post(retry,headers=admin,json=epoch)
        assert paused.status_code==202 and paused.json()['status']=='pending'
        relay.offline=False
        relay.restart()
        relay.reject_admin=409
        failed=local.post(retry,headers=admin,json=epoch)
        assert failed.status_code==202 and failed.json()['status']=='sync_failed'
        state('sync_failed','enroll',client=local)
        with restarted.read_snapshot() as db:
            assert db.execute("SELECT state,command IS NOT NULL FROM rm3_admin_ops WHERE action='enroll'").fetchone()==('failed',1)
        relay.reject_admin=None
        finished=local.post(retry,headers=admin,json=epoch)
        assert finished.status_code==200 and finished.json()=={'device_id':p.device_id,**epoch,'status':'active'}
    state('active',None)
    assert confirm(response,code).json()['status']=='active'
    times[0]+=300
    assert runtime.puller.cycle()==0
    committed=phone.request('GET','/relay/v1/envelopes/'+queued['envelope_id'])
    assert committed['status']=='committed'
    verify_receipt(canonical(committed['receipt']),raw,p)
    assert desktop.get('/local/v2/sync/pipeline',headers=read,params={'member_id':member}).json()['items'][0]['a2_receipt_posted']
    assert desktop.get('/local/v2/overview',headers=read,params={'member_id':member}).json()['kpis']['steps']['value']==18

    revoke=f'/local/v2/pairings/{p.device_id}/revoke'
    relay.offline=True
    assert desktop.post(revoke,headers=admin,json=epoch).status_code==202
    state('pending_revoke','revoke')
    with monkeypatch.context() as cli:
        cli.setattr(mac_admin.MacConfig,'read',lambda _: w.config)
        cli.setattr(sys,'argv',['mac_admin','--config','unused','revoke-device',p.device_id,p.pairing_epoch])
        mac_admin.main()
        assert json.loads(capsys.readouterr().out)['status']=='pending'
    relay.offline=False
    relay.reject_admin=409
    assert desktop.post(revoke,headers=admin,json=epoch).status_code==409
    state('sync_failed','revoke')
    # A failed revoke from the prior build had its reconstructible command cleared.
    with restarted.transaction() as db:
        failed_request,=db.execute("SELECT request_id FROM rm3_admin_ops WHERE action='revoke'").fetchone()
        db.execute("UPDATE rm3_admin_ops SET command=NULL WHERE action='revoke'")
    relay.reject_admin=None
    assert desktop.post(retry,headers=admin,json=epoch).json()['status']=='revoked'
    assert desktop.post(revoke,headers=admin,json=epoch).status_code==200
    with restarted.read_snapshot() as db:
        assert db.execute("SELECT request_id FROM rm3_admin_ops WHERE action='revoke'").fetchone()[0]!=failed_request
    state('revoked',None)
    owner=desktop.get('/local/v2/members',headers=read).json()['items'][0]['member_id']
    assert desktop.post(enroll,headers=admin,json=invite_request|{'member_id':owner,'device_id':p.device_id}).status_code==409
    new_invite=desktop.post(enroll,headers=admin,json=invite_request|{'device_id':p.device_id}).json()['invite']
    assert new_invite['device_id']==p.device_id and new_invite['pairing_epoch']!=p.pairing_epoch
    new_device=ed25519.Ed25519PrivateKey.generate()
    new_response,new_code=device_response(new_invite,new_device)
    assert confirm(new_response,new_code).json()['status']=='active'

    relay.offline=True
    deletion=f'/local/v2/members/{member}/delete'
    assert desktop.post(deletion,headers=admin,json={'confirm_slug':'bad'}).status_code==409
    assert desktop.post(deletion,headers=admin,json={'confirm_slug':'other'}).status_code==202
    assert desktop.get('/local/v2/overview',headers=read,params={'member_id':member}).status_code==404
    relay.offline=False
    runtime.family_admin.cycle()
    assert desktop.post(deletion,headers=admin,json={'confirm_slug':'other'}).status_code==204
    with pytest.raises(RelayUnavailable) as revoked:
        phone.request('POST','/relay/v1/envelopes',raw)
    assert revoked.value.status==401
    with restarted.transaction() as db:
        assert db.execute('SELECT count(*) FROM health_samples WHERE member_id=?',(member,)).fetchone()[0]==0
        assert db.execute("SELECT state,command FROM rm3_admin_ops WHERE member_id=? AND action='revoke'",(member,)).fetchall()==[('done',None),('done',None)]
