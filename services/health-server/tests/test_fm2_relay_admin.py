import hashlib
import json
import sys
from contextlib import closing, contextmanager
from dataclasses import replace
from email.utils import formatdate
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import threading
from types import SimpleNamespace
from urllib.parse import urlsplit

import pytest

pytest.importorskip('rfc8785')
pytest.importorskip('pyhpke')
pytest.importorskip('sqlcipher3')

from anyio.from_thread import start_blocking_portal
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519
from starlette.testclient import TestClient

from health_server.mac_api import MacAPI
from health_server import mac_admin, mac_store, relay_admin
from health_server.database import ROOT, SCHEMA_PATH, _ensure_schema_migrations
from health_server.mac_config import FAMILY_PERSONAL_PROFILE, PERSONAL_RESULTS_PROFILE
from health_server.mac_keys import FileKeys, KeyUnavailable
from health_server.mac_family_admin import DEVICE_DOMAIN
from health_server.mac_http import HTTPUnavailable, exchange
from health_server.mac_relay import MacPuller, RelayClient, RelayUnavailable
from health_server.mac_store import MacWarehouse, connect_cipher
from health_server.relay_api import RelayApp
from health_server.relay_config import FAMILY_RELAY_PROFILE, RelayConfig, RelayConfigError, pairing_mapping, parse_pairing
from health_server.relay_crypto import RELAY_ADMIN_DOMAIN, b64, canonical, seal_batch, sign_receipt, unb64, verify_receipt
from health_server.relay_queue import RelayError, RelayQueue
from health_server.relay_runtime import runtime_lock

from test_fm1_family_warehouse import fact_batch, family, pairing_for, uid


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

    def register_legacy_pairing(self,pairing):
        upload=uid()
        command=self.command('enroll',pairing.device_id,pairing.pairing_epoch)|dict(
            device_signing_key_id=pairing.device_signing_key_id,device_signing_public=b64(pairing.device_public),
            upload_principal_id=upload,upload_key_id=uid(),upload_secret=b64(bytes(range(32))))
        assert self.signed(command).status_code==201
        return upload


def device_response(invite,device):
    response=dict(protocol='oha-family-pair-v1',kind='device_response',invite_id=invite['invite_id'],
        invite_sha256=hashlib.sha256(canonical(invite)).hexdigest(),device_id=invite['device_id'],
        pairing_epoch=invite['pairing_epoch'],device_signing_key_id=uid(),
        device_signing_public=b64(device.public_key().public_bytes_raw()))
    response['proof']=b64(device.sign(DEVICE_DOMAIN+canonical(response)))
    number=int.from_bytes(hashlib.sha256(canonical(response)).digest()[:8],'big')%1000000
    return response,f'{number:06d}'


@pytest.fixture
def old_results_owner(tmp_path,monkeypatch):
    key_directory=tmp_path/'keychain'
    key_directory.mkdir(mode=0o700)
    keys=FileKeys(key_directory)
    ids={purpose:uid() for purpose in ('warehouse','recipient','receipt','consumer','worker','result_signing')}
    for purpose,key_id in ids.items():
        keys.create(purpose,key_id)
    root=tmp_path/'warehouse'
    value=dict(profile=PERSONAL_RESULTS_PROFILE,synthetic_only=False,root=str(root),warehouse_id=uid(),
               key_ids=ids,consumer_principal_id=uid(),relay_origin='https://relay.example.test',
               helper='/fixture/MacKeychainBridge',port=18887,pairings=[])
    base,device=pairing_for(SimpleNamespace(warehouse_id=value['warehouse_id'],key_ids=ids),keys)
    p=replace(base,result_recipient_key_id=uid(),result_signing_key_id=ids['result_signing'],
              result_recipient_public=x25519.X25519PrivateKey.generate().public_key().public_bytes_raw(),
              result_signing_public=keys.public('result_signing',ids['result_signing']))
    value['pairings']=[pairing_mapping(p)]
    source=tmp_path/'owner.json'
    source.write_text(json.dumps(value))
    root.mkdir(mode=0o700)
    (root/'.runtime.lock').touch(mode=0o600)
    path=root/'warehouse.db'
    path.touch(mode=0o600)
    # Use the production legacy v2 SQLCipher schema and real pairing material.
    with closing(connect_cipher(path,keys.load('warehouse',ids['warehouse']),create=True)) as db:
        db.executescript(SCHEMA_PATH.read_text())
        _ensure_schema_migrations(db)
        for schema in ('schema_rm3_mac.sql','schema_rm3_results.sql'):
            db.executescript((ROOT/'contracts'/schema).read_text())
        db.execute("INSERT INTO schema_version VALUES ('schema_contract_v2','then')")
        db.execute('INSERT INTO rm3_identity VALUES (1,2,?,?)',(p.warehouse_id,ids['warehouse']))
        legacy=canonical(pairing_mapping(p))
        db.execute('INSERT INTO rm3_result_scope VALUES (1,?)',(legacy,))
        db.execute('INSERT INTO rm3_pairings VALUES (?,?,?,0)',(p.device_id,p.pairing_epoch,legacy))
        db.execute("INSERT INTO registered_devices VALUES (?,'Original phone','relay-public','active','then',NULL)",(p.device_id,))
        db.execute("INSERT INTO rm3_credentials VALUES ('consumer',?,?,0)",
                   (ids['consumer'],hashlib.sha256(keys.load('consumer',ids['consumer'])).hexdigest()))
        db.execute("INSERT INTO health_sources VALUES ('watch','Watch',NULL,NULL,'then')")
        db.execute("INSERT INTO health_samples(id,external_uuid,metric_type,original_type,start_time_utc,end_time_utc,local_date,"
                   "device_id,value,unit,source_id,created_at,updated_at) "
                   "VALUES ('historic','previous-steps','steps','steps','2026-10-04T08:00:00Z','2026-10-04T09:00:00Z',"
                   "'2026-10-04',?,7,'count','watch','then','then')",(p.device_id,))
        db.execute('INSERT INTO health_daily_summary VALUES (?,?,?,?,?,?)',
                   ('2026-10-04','{"steps":7}','{}','{}','then','v1'))
        db.execute('INSERT INTO health_weekly_summary VALUES (?,?,?,?,?,?)',
                   ('2026-W40','{"totals":{"steps":7}}','{}','{}','then','v1'))
    # The old profile uses a native provider. Swap only the Keychain boundary.
    monkeypatch.setattr(mac_admin,'key_provider',lambda *args:keys)
    monkeypatch.setattr(mac_store,'sys',SimpleNamespace(platform='darwin'))
    return source,value,p,device,keys


@contextmanager
def upgraded_owner(source,keys,tmp_path,times):
    output=tmp_path/'family_owner.json'
    assert mac_admin.upgrade_family(source,output)['status']=='complete'
    w=MacWarehouse(mac_admin.MacConfig.read(output),keys,clock=lambda:times[0])
    headers=[]
    for purpose in ('desktop_admin','desktop_read'):
        token_file=tmp_path/(purpose+'.json')
        w.issue_desktop_token(token_file,purpose=purpose)
        headers.append({'Authorization':'Bearer '+json.loads(token_file.read_text())['token']})
    with closing(TestClient(MacAPI(w,MacPuller(w)),base_url='http://127.0.0.1:18887',
                            client=('127.0.0.1',12345))) as local:
        owner=local.get('/local/v2/members',headers=headers[1]).json()['items'][0]['member_id']
        yield w,local,owner,*headers


def activate_replacement(local,admin,owner,device,old_epoch):
    enroll='/local/v2/pairings/enroll'
    result=local.post(enroll,headers=admin,json=dict(member_id=owner,device_id=device,device_display_name='Phone'))
    assert result.status_code==201
    invite=result.json()['invite']
    assert invite['device_id']==device and invite['pairing_epoch']!=old_epoch
    response,code=device_response(invite,ed25519.Ed25519PrivateKey.generate())
    result=local.post(enroll,headers=admin,
                      json=dict(member_id=owner,device_response=response,confirmation_code=code))
    assert (result.status_code,result.json())==(200,dict(device_id=device,pairing_epoch=invite['pairing_epoch'],status='active'))
    return invite['pairing_epoch']


@pytest.mark.parametrize(('relay_has_epoch','offline'),[(True,False),(False,False),(True,True)])
def test_upgrade_revoked_personal_device_can_repair(old_results_owner,tmp_path,monkeypatch,relay_has_epoch,offline):
    source,old,p,_,keys=old_results_owner
    device,epoch=p.device_id,p.pairing_epoch
    with closing(connect_cipher(tmp_path/'warehouse'/'warehouse.db',keys.load('warehouse',old['key_ids']['warehouse']))) as db:
        # The old revoke updates the pairing flag without a family admin outbox.
        db.execute('UPDATE rm3_pairings SET revoked=1 WHERE device_id=? AND epoch=?',(device,epoch))
        db.commit()
        assert db.execute('SELECT version FROM rm3_identity').fetchone()==(2,)
    times=[1800000000]
    with upgraded_owner(source,keys,tmp_path,times) as (w,local,owner,admin,read):
        relay=RelayEnvironment(w,tmp_path/'relay',times,monkeypatch)
        if relay_has_epoch:
            upload=relay.register_legacy_pairing(p)
        with w.read_snapshot() as db:
            op=db.execute("SELECT request_id,state,command FROM rm3_admin_ops WHERE action='revoke'").fetchone()
        assert op is not None
        request,state,raw=op
        assert state=='pending' and raw==canonical(dict(action='revoke',request_id=request,device_id=device,pairing_epoch=epoch))
        detail=f'/local/v2/members/{owner}'
        assert local.get(detail,headers=read).json()['devices'][0]['status']=='pending_revoke'
        enrollment_body=dict(member_id=owner,device_id=device,device_display_name='Phone')
        assert local.post('/local/v2/pairings/enroll',headers=read,json=enrollment_body).status_code==401
        with relay.queue.transaction() as db:
            assert db.execute('SELECT 1 FROM admin_requests WHERE request_id=?',(request,)).fetchone() is None

        if offline:
            relay.offline=True
            result=local.post('/local/v2/pairings/enroll',headers=admin,json=enrollment_body)
            assert result.status_code==409
            row=local.get(detail,headers=read).json()['devices'][0]
            assert (row['status'],row['pending_action'])==('pending_revoke','revoke')
            relay.offline=False
            result=local.post(f'/local/v2/pairings/{device}/retry',headers=admin,json={'pairing_epoch':epoch})
            assert (result.status_code,result.json())==(200,dict(device_id=device,pairing_epoch=epoch,status='revoked'))

        new_epoch=activate_replacement(local,admin,owner,device,epoch)
        with w.read_snapshot() as db:
            assert db.execute("SELECT request_id,state,command FROM rm3_admin_ops WHERE action='revoke'").fetchall()==[
                (request,'done',None)]
        with relay.queue.transaction() as db:
            assert db.execute('SELECT status_code FROM admin_requests WHERE request_id=?',(request,)).fetchone()[0]==(
                200 if relay_has_epoch else 404)
            if relay_has_epoch:
                assert db.execute('SELECT revoked FROM credentials WHERE principal_id=?',
                                  (upload,)).fetchone()[0]==1
            else:
                assert db.execute('SELECT 1 FROM admin_revoked_epochs WHERE device_id=? AND epoch=?',
                                  (device,epoch)).fetchone() is not None
            assert db.execute('SELECT revoked FROM pairings WHERE device_id=? AND epoch=?',
                              (device,new_epoch)).fetchone()[0]==0


@pytest.mark.parametrize('backfill',['upgrade','v3_startup','revoke','historical_retry'])
def test_revoke_current_personal_pairing_reconciles_older_epochs(old_results_owner,tmp_path,monkeypatch,backfill):
    source,old,p,_,keys=old_results_owner
    device,epoch=p.device_id,p.pairing_epoch
    historical=[uid(),uid()]
    body={k:v for k,v in pairing_mapping(p).items() if not k.startswith('result_')}
    with closing(connect_cipher(tmp_path/'warehouse'/'warehouse.db',keys.load('warehouse',old['key_ids']['warehouse']))) as db:
        for previous in historical:
            db.execute('INSERT INTO rm3_pairings VALUES (?,?,?,1)',
                       (device,previous,canonical(body|{'pairing_epoch':previous})))
        db.commit()
    times=[1800000000]
    with upgraded_owner(source,keys,tmp_path,times) as (w,local,owner,admin,read):
        relay=RelayEnvironment(w,tmp_path/'relay',times,monkeypatch)
        relay.register_legacy_pairing(p)
        if backfill in ('v3_startup','revoke'):
            with w.transaction() as db:
                db.execute('DELETE FROM rm3_admin_ops')
        if backfill=='v3_startup':
            MacWarehouse(w.config,keys,clock=lambda:times[0])
        detail=f'/local/v2/members/{owner}'
        row=local.get(detail,headers=read).json()['devices'][0]
        assert (row['status'],row['pending_action'],row['pairing_epoch'])==('active',None,epoch)
        # member_details must hide older work while the current pairing is active.
        with w.read_snapshot() as db:
            before=dict(db.execute("SELECT epoch,request_id FROM rm3_admin_ops WHERE state='pending'"))
        assert set(before)==(set() if backfill=='revoke' else set(historical))

        if backfill=='historical_retry':
            def reject_historical(url,method,headers,raw):
                requested=json.loads(raw)['pairing_epoch']
                if requested==historical[0]:
                    return 401,b'{}',None
                if requested==historical[1]:
                    raise HTTPUnavailable()
                return relay.exchange(url,method,headers,raw)

            monkeypatch.setattr('health_server.mac_relay.exchange',reject_historical)

        result=local.post(f'/local/v2/pairings/{device}/revoke',headers=admin,json={'pairing_epoch':epoch})
        if backfill=='historical_retry':
            assert (result.status_code,result.json()['status'])==(202,'pending')
            row=local.get(detail,headers=read).json()['devices'][0]
            assert (row['status'],row['pending_action'],row['pairing_epoch'])==('sync_failed','revoke',epoch)
            with w.read_snapshot() as db:
                states=dict(db.execute('SELECT epoch,state FROM rm3_admin_ops'))
            assert states=={epoch:'done',historical[0]:'failed',historical[1]:'pending'}
            monkeypatch.setattr('health_server.mac_relay.exchange',relay.exchange)
            result=local.post(f'/local/v2/pairings/{device}/retry',headers=admin,json={'pairing_epoch':epoch})
        assert (result.status_code,result.json())==(200,dict(device_id=device,pairing_epoch=epoch,status='revoked'))
        with w.read_snapshot() as db:
            ops=db.execute("SELECT epoch,request_id,state,command FROM rm3_admin_ops WHERE action='revoke'").fetchall()
        assert {old_epoch for old_epoch,_,_,_ in ops}=={epoch,*historical}
        assert all((state,command)==('done',None) for _,_,state,command in ops)
        after={old_epoch:request for old_epoch,request,_,_ in ops}
        if backfill=='historical_retry':
            assert before[historical[0]]!=after[historical[0]]
            assert before[historical[1]]==after[historical[1]]
        with relay.queue.transaction() as db:
            assert {row[0] for row in db.execute('SELECT epoch FROM admin_revoked_epochs WHERE device_id=?',(device,))}==set(historical)
            assert db.execute('SELECT revoked FROM pairings WHERE device_id=? AND epoch=?',(device,epoch)).fetchone()[0]==1
        activate_replacement(local,admin,owner,device,epoch)


def test_upgrade_old_personal_warehouse_and_relay_delivers_original_a2(old_results_owner,tmp_path,monkeypatch,capsys):
    source,old,p,device,keys=old_results_owner
    consumer=dict(principal_id=old['consumer_principal_id'],key_id=old['key_ids']['consumer'],
                  role='consumer',warehouse_id=p.warehouse_id,secret=b64(keys.load('consumer',old['key_ids']['consumer'])))
    upload=dict(principal_id=uid(),key_id=uid(),role='upload',warehouse_id=p.warehouse_id,
                device_id=p.device_id,pairing_epoch=p.pairing_epoch,secret=b64(bytes(range(32))))
    relay_mapping=dict(profile='relay-results-personal',synthetic_only=False,warehouse_id=p.warehouse_id,
                       volume_id=uid(),pairings=old['pairings'],credentials=[consumer,upload])
    root=tmp_path/'relay'
    legacy_cfg=RelayConfig.from_mapping(relay_mapping,root)
    now=1800000000
    RelayQueue.initialize(legacy_cfg)
    queue=RelayQueue(legacy_cfg,clock=lambda:now,free_bytes=lambda:2**30)
    relay=TestClient(RelayApp(queue),base_url=old['relay_origin'])

    def exchange_relay(url,method,headers,body):
        result=relay.request(method,urlsplit(url).path,headers=headers,content=body)
        return result.status_code,result.content,formatdate(now,usegmt=True)

    monkeypatch.setattr('health_server.mac_relay.exchange',exchange_relay)
    phone=RelayClient(old['relay_origin'],upload['principal_id'],upload['key_id'],
                      lambda:unb64(upload['secret']),clock=lambda:now)
    raw=seal_batch(fact_batch(p.device_id,17),p,device)
    # Seed a committed receipt and a live lease as well as the old phone's
    # queued A1. Compare all queue bytes before any post-upgrade network call.
    committed_raw=seal_batch(fact_batch(p.device_id,5),p,device)
    committed_id=phone.request('POST','/relay/v1/envelopes',committed_raw)['envelope_id']
    consumer_credential=legacy_cfg.credentials[0]
    claim=queue.claim(consumer_credential)
    receipt_key=ed25519.Ed25519PrivateKey.from_private_bytes(keys.load('receipt',p.receipt_key_id))
    old_receipt=sign_receipt(committed_raw,p,receipt_key,uid())
    queue.submit_receipt(consumer_credential,committed_id,claim['lease_id'],old_receipt)
    leased_id=phone.request('POST','/relay/v1/envelopes',seal_batch(fact_batch(p.device_id,6),p,device))['envelope_id']
    assert queue.claim(consumer_credential)['envelope_id']==leased_id
    a1=phone.request('POST','/relay/v1/envelopes',raw)
    assert a1['status']=='queued'
    envelope=a1['envelope_id']

    with queue.transaction() as db:
        db.execute('INSERT INTO results VALUES (?,?,?,?)',(committed_id,now+60,'legacy-digest',b'legacy-result'))
        tables=('envelopes','credentials','nonces','audit','results')
        original={table:[tuple(row) for row in db.execute(f'SELECT * FROM {table}')] for table in tables}

    output=tmp_path/'family_owner.json'
    config_args=['mac_admin','--config',str(source),'upgrade-family','--output',str(output)]
    monkeypatch.setattr(sys,'argv',config_args)
    mac_admin.main()
    public=json.loads(capsys.readouterr().out)
    assert public.keys()=={'status','warehouse_id','admin_key_id','admin_public_key','recipient_key_id',
                           'recipient_public','receipt_key_id','receipt_public'}
    assert public['status']=='complete' and len(unb64(public['admin_public_key'],32))==32
    assert public['admin_key_id'] not in old['key_ids'].values()
    new=json.loads(output.read_text())
    assert new['profile']==FAMILY_PERSONAL_PROFILE
    assert output.stat().st_mode&0o777==0o600 and json.loads(source.read_text())==old
    expected_pairing={k:v for k,v in pairing_mapping(p).items() if not k.startswith('result_')}
    assert new['pairings']==[expected_pairing]
    for args in (config_args,['mac_admin','--config',str(output),'upgrade-family']):
        monkeypatch.setattr(sys,'argv',args)
        mac_admin.main()
        assert json.loads(capsys.readouterr().out)==public
    assert len(list(keys.directory.glob('admin-*.key')))==1

    token_file=tmp_path/'desktop-admin.json'
    monkeypatch.setattr(sys,'argv',['mac_admin','--config',str(output),'desktop-admin-token','issue','--output',str(token_file)])
    mac_admin.main()
    assert json.loads(capsys.readouterr().out)['status']=='complete'
    token=json.loads(token_file.read_text())
    assert token['protocol']=='oha-desktop-admin-v1'

    upgraded=relay_mapping|{k:v for k,v in public.items() if k not in ('status','warehouse_id')}
    upgraded.update(profile=FAMILY_RELAY_PROFILE,pairings=new['pairings'])
    family_cfg=RelayConfig.from_mapping(upgraded,root)
    invalid_configs=(replace(family_cfg,warehouse_id=uid()),replace(family_cfg,volume_id=uid()),
                     replace(family_cfg,pairings=()),replace(family_cfg,credentials=(family_cfg.credentials[0],)),
                     replace(family_cfg,pairings=(replace(family_cfg.pairings[0],device_signing_key_id=uid()),)))
    for invalid in invalid_configs:
        with pytest.raises(RelayConfigError):
            RelayQueue(invalid)
    marker=root/'.initializing'
    marker.touch()
    with pytest.raises(RelayConfigError,match='uninitialized'):
        RelayQueue(family_cfg)
    marker.unlink()
    RelayQueue(legacy_cfg)
    monkeypatch.setenv('OHA_RELAY_CONFIG',json.dumps(upgraded))
    monkeypatch.setattr(sys,'argv',['relay_admin','--personal','--root',str(root),'upgrade-family'])
    with runtime_lock(root),pytest.raises(RelayConfigError,match='already running'):
        relay_admin.main()
    relay_admin.main()
    assert json.loads(capsys.readouterr().out)['result']=='complete'
    relay_admin.main()
    capsys.readouterr()
    queue=RelayQueue(family_cfg,clock=lambda:now,free_bytes=lambda:2**30)
    with queue.transaction() as db:
        assert tuple(db.execute('SELECT version,warehouse_id,volume_id FROM identity').fetchone())==(4,p.warehouse_id,family_cfg.volume_id)
        assert tuple(db.execute('SELECT body,revoked FROM pairings').fetchone())==(canonical(expected_pairing),0)
        assert db.execute('SELECT count(*) FROM admin_revoked_epochs').fetchone()[0]==0
        for table in tables:
            rows=[tuple(row) for row in db.execute(f'SELECT * FROM {table}')]
            assert (rows[:-1] if table=='audit' else rows)==original[table]
        assert [tuple(row) for row in db.execute("SELECT principal_id,key_id,device_id,epoch FROM audit WHERE action='family_upgraded'")]==[(None,)*4]

    relay.close()
    relay=TestClient(RelayApp(queue),base_url=old['relay_origin'])
    try:
        assert relay.get(f'/relay/v1/envelopes/{committed_id}/result').status_code==404
        assert phone.request('GET',f'/relay/v1/envelopes/{committed_id}')['receipt']==json.loads(old_receipt)
        # The prior lease is preserved. It becomes available via the normal
        # lease timeout, without requiring intervention or replacing A1.
        now+=121
        w=MacWarehouse(mac_admin.MacConfig.read(output),keys,clock=lambda:now)
        with w.read_snapshot() as db:
            owner,=db.execute("SELECT member_id FROM family_members WHERE is_primary=1").fetchone()
            assert db.execute('SELECT member_id,value FROM health_samples').fetchall()==[(owner,7)]
            assert db.execute('SELECT member_id,summary_json FROM health_daily_summary').fetchall()==[(owner,'{"steps":7}')]
            assert db.execute('SELECT member_id,summary_json FROM health_weekly_summary').fetchall()==[(owner,'{"totals":{"steps":7}}')]
            assert db.execute('SELECT pairing FROM rm3_result_scope').fetchone()==(canonical(pairing_mapping(p)),)
        puller=MacPuller(w)
        assert puller.cycle()==0 and puller.cycle()==0
        a2=phone.request('GET',f'/relay/v1/envelopes/{envelope}')
        assert a2['status']=='committed' and a2['envelope_id']==envelope
        proof=verify_receipt(canonical(a2['receipt']),raw,p)
        with w.read_snapshot() as db:
            assert db.execute('SELECT member_id,posted FROM rm3_batches JOIN rm3_receipts USING(commit_id) WHERE commit_id=?',
                              (proof['commit_id'],)).fetchone()==(owner,1)

        admin={'Authorization':'Bearer '+token['token']}
        with closing(TestClient(MacAPI(w,puller),base_url='http://127.0.0.1:18887',client=('127.0.0.1',12345))) as local:
            created=local.post('/local/v2/members',headers=admin,json={'slug':'other','display_name':'Other'})
            assert created.status_code==201
            member=created.json()['member_id']
            enrolled=local.post('/local/v2/pairings/enroll',headers=admin,json=dict(member_id=member,device_display_name='Second phone'))
            assert enrolled.status_code==201
            invite=enrolled.json()['invite']
            response,code=device_response(invite,ed25519.Ed25519PrivateKey.generate())
            result=local.post('/local/v2/pairings/enroll',headers=admin,
                              json=dict(member_id=member,device_response=response,confirmation_code=code))
            assert result.status_code==200 and result.json()['status']=='active'
        with queue.transaction() as db:
            assert db.execute('SELECT revoked FROM pairings WHERE device_id=?',(invite['device_id'],)).fetchone()[0]==0
    finally:
        relay.close()


@pytest.mark.parametrize('fault',['locked','wrong-warehouse','before-commit','publish'])
def test_mac_upgrade_validates_before_admin_create_and_retries_publish(old_results_owner,tmp_path,monkeypatch,capsys,fault):
    source,old,_,_,keys=old_results_owner
    output=tmp_path/'family_owner.json'
    path=tmp_path/'warehouse'/'warehouse.db'
    warehouse_key=keys.load('warehouse',old['key_ids']['warehouse'])
    with monkeypatch.context() as failure:
        if fault=='locked':
            load=keys.load

            def locked(purpose,key):
                if purpose=='consumer':
                    raise KeyUnavailable(-25308)
                return load(purpose,key)

            failure.setattr(keys,'load',locked)
            expected=KeyUnavailable
        elif fault=='wrong-warehouse':
            source.write_text(json.dumps(old|{'warehouse_id':uid()}))
            # Keep the config structurally valid so the rejection comes from
            # the SQLCipher warehouse identity comparison.
            mapping=json.loads(source.read_text())
            mapping['pairings'][0]['warehouse_id']=mapping['warehouse_id']
            source.write_text(json.dumps(mapping))
            expected=mac_store.MacConflict
        elif fault=='before-commit':
            migrate=mac_store.migrate_v3

            def interrupted(db,*,mac):
                migrate(db,mac=mac)
                raise OSError('interrupted before SQLCipher commit')

            failure.setattr(mac_store,'migrate_v3',interrupted)
            expected=OSError
        else:
            link=mac_admin.os.link

            def interrupted(src,dst,**kwargs):
                if dst==output:
                    raise OSError('interrupted after SQLCipher commit')
                return link(src,dst,**kwargs)

            failure.setattr(mac_admin.os,'link',interrupted)
            expected=OSError
        with pytest.raises(expected):
            mac_admin.upgrade_family(source,output)
    assert not output.exists()
    admins=list(keys.directory.glob('admin-*.key'))
    assert len(admins)==int(fault in ('before-commit','publish'))
    with closing(connect_cipher(path,warehouse_key)) as db:
        assert db.execute('SELECT version FROM rm3_identity').fetchone()==(3 if fault=='publish' else 2,)
    source.write_text(json.dumps(old))
    monkeypatch.setattr(sys,'argv',['mac_admin','--config',str(source),'upgrade-family','--output',str(source)])
    mac_admin.main()
    public=json.loads(capsys.readouterr().out)
    if admins:
        assert admins[0].stem=='admin-'+public['admin_key_id']
    assert json.loads(source.read_text())['profile']==FAMILY_PERSONAL_PROFILE
    assert source.stat().st_mode&0o777==0o600


@pytest.mark.parametrize('damage',['wrong-device','wrong-epoch','invalid-epoch'])
def test_corrupt_revoked_pairing_rejected_during_upgrade_and_reopen(old_results_owner,tmp_path,damage):
    source,old,p,_,keys=old_results_owner
    output=tmp_path/'family_owner.json'
    path=tmp_path/'warehouse'/'warehouse.db'
    key=keys.load('warehouse',old['key_ids']['warehouse'])
    body_epoch=uid()
    body={k:v for k,v in pairing_mapping(p).items() if not k.startswith('result_')}
    device=uid() if damage=='wrong-device' else p.device_id
    epoch={'wrong-device':body_epoch,'wrong-epoch':uid(),'invalid-epoch':'invalid-epoch'}[damage]
    broken=(device,epoch,canonical(body|{'pairing_epoch':body_epoch}))

    with closing(connect_cipher(path,key)) as db, db:
        db.execute('INSERT INTO rm3_pairings VALUES (?,?,?,1)',broken)
    with pytest.raises(mac_store.MacConflict):
        mac_admin.upgrade_family(source,output)
    assert not output.exists()
    assert not list(keys.directory.glob('admin-*.key'))

    with closing(connect_cipher(path,key)) as db, db:
        assert db.execute('SELECT version FROM rm3_identity').fetchone()==(2,)
        assert db.execute('DELETE FROM rm3_pairings WHERE device_id=? AND epoch=?',broken[:2]).rowcount==1
    assert mac_admin.upgrade_family(source,output)['status']=='complete'
    with closing(connect_cipher(path,key)) as db, db:
        db.execute('INSERT INTO rm3_pairings(device_id,epoch,body,revoked) VALUES (?,?,?,1)',broken)
    with pytest.raises(mac_store.MacConflict):
        MacWarehouse(mac_admin.MacConfig.read(output),keys)
    with closing(connect_cipher(path,key)) as db:
        assert db.execute('SELECT count(*) FROM rm3_admin_ops').fetchone()==(0,)


def test_base_v1_queue_automatically_upgrades_without_changing_revocations(family,tmp_path,monkeypatch):
    w,_,_,_,_,times=family
    admin=RelayEnvironment(w,tmp_path/'fresh-relay',times,monkeypatch)
    p,_=pairing_for(w.config,w.keys)
    upload=dict(principal_id=uid(),key_id=uid(),role='upload',warehouse_id=p.warehouse_id,
                device_id=p.device_id,pairing_epoch=p.pairing_epoch,secret=b64(bytes(range(32))))
    keep={'warehouse_id','volume_id','pairings','credentials'}
    legacy={k:v for k,v in admin.mapping.items() if k in keep}
    legacy.update(profile='relay-synthetic',synthetic_only=True,pairings=[pairing_mapping(p)],
                  credentials=[*legacy['credentials'],upload])
    root=tmp_path/'legacy-v1'
    cfg=RelayConfig.from_mapping(legacy,root)
    RelayQueue.initialize(cfg)
    old=RelayQueue(cfg,clock=lambda:times[0])
    old.revoke_device(p.device_id,p.pairing_epoch)
    new=admin.mapping|{'pairings':legacy['pairings'],'credentials':legacy['credentials']}
    family_cfg=RelayConfig.from_mapping(new,root)
    for _ in range(2):
        migrated=RelayQueue(family_cfg,clock=lambda:times[0])
        with migrated.transaction() as db:
            assert tuple(db.execute('SELECT version,volume_id FROM identity').fetchone())==(4,cfg.volume_id)
            assert db.execute('SELECT count(*) FROM admin_revoked_epochs').fetchone()[0]==0
            assert tuple(db.execute('SELECT device_id,epoch,body,revoked FROM pairings').fetchone())==(
                p.device_id,p.pairing_epoch,canonical(pairing_mapping(p)),1)
            assert db.execute('SELECT revoked FROM credentials WHERE key_id=?',(upload['key_id'],)).fetchone()[0]==1
            assert db.execute('SELECT count(*) FROM audit WHERE action=?',('family_upgraded',)).fetchone()[0]==1


@pytest.mark.parametrize('first',['conflict','offline','lost-response'])
def test_owner_can_revoke_unfinished_enroll_and_repair_same_device(family,tmp_path,monkeypatch,first):
    w,_,desktop,admin,read,times=family
    relay=RelayEnvironment(w,tmp_path/'relay',times,monkeypatch)
    owner=desktop.get('/local/v2/members',headers=read).json()['items'][0]['member_id']
    enroll='/local/v2/pairings/enroll'
    request=dict(member_id=owner,device_display_name='Owner phone')
    invite=desktop.post(enroll,headers=admin,json=request).json()['invite']
    device,epoch=invite['device_id'],invite['pairing_epoch']
    details=f'/local/v2/members/{owner}'
    revoke=f'/local/v2/pairings/{device}/revoke'

    def confirm(invitation):
        response,code=device_response(invitation,ed25519.Ed25519PrivateKey.generate())
        return desktop.post(enroll,headers=admin,
                            json=dict(member_id=owner,device_response=response,confirmation_code=code))

    def state(expected,action):
        row=desktop.get(details,headers=read).json()['devices'][0]
        assert (row['status'],row['pending_action'])==(expected,action)

    if first=='conflict':
        # A different device holds the same credential secret, so Relay
        # rejects this epoch with a real 409 without inserting its pairing.
        command=relay.command('enroll',uid(),uid())|dict(
            upload_secret=invite['upload_secret'],upload_principal_id=uid(),upload_key_id=uid(),
            device_signing_key_id=uid(),device_signing_public=b64(ed25519.Ed25519PrivateKey.generate().public_key().public_bytes_raw()))
        assert relay.signed(command).status_code==201
    relay.offline=first=='offline'
    relay.drop_response=first=='lost-response'
    assert confirm(invite).status_code==(409 if first=='conflict' else 202)
    state('sync_failed' if first=='conflict' else 'pending_enroll','enroll')
    with w.read_snapshot() as db:
        enrollment,=db.execute("SELECT request_id FROM rm3_admin_ops WHERE device_id=? AND action='enroll'",(device,)).fetchone()
    restarted=MacWarehouse(w.config,w.keys,clock=lambda:times[0])
    with restarted.read_snapshot() as db:
        assert db.execute('SELECT request_id FROM rm3_admin_ops WHERE device_id=?',(device,)).fetchall()==[(enrollment,)]
    if first=='conflict':
        with relay.queue.transaction() as db:
            assert db.execute('SELECT status_code FROM admin_requests WHERE request_id=?',(enrollment,)).fetchone()[0]==409
    relay.offline=False
    result=desktop.post(revoke,headers=admin,json={'pairing_epoch':epoch})
    assert (result.status_code,result.json())==(200,dict(device_id=device,pairing_epoch=epoch,status='revoked'))
    state('revoked',None)
    with w.read_snapshot() as db:
        ops=db.execute('SELECT request_id,action,state,command FROM rm3_admin_ops WHERE device_id=? ORDER BY action',(device,)).fetchall()
        assert [(action,status,body) for _,action,status,body in ops]==[('enroll','done',None),('revoke','done',None)]
    with relay.queue.transaction() as db:
        assert db.execute('SELECT status_code FROM admin_requests WHERE request_id=?',(ops[1][0],)).fetchone()[0]==(
            200 if first=='lost-response' else 404)
        previous=db.execute('SELECT revoked FROM pairings WHERE device_id=? AND epoch=?',(device,epoch)).fetchone()
        assert (tuple(previous) if previous else None)==((1,) if first=='lost-response' else None)
    next_invite=desktop.post(enroll,headers=admin,json=request|{'device_id':device})
    assert next_invite.status_code==201
    invite=next_invite.json()['invite']
    assert invite['member_id']==owner and invite['device_id']==device and invite['pairing_epoch']!=epoch
    new_pairing=confirm(invite)
    assert new_pairing.status_code==200 and new_pairing.json()['status']=='active'
    state('active',None)


def test_timed_out_enroll_cannot_reactivate_epoch_after_confirmed_revoke(family,tmp_path,monkeypatch):
    w,_,desktop,admin,read,times=family
    relay=RelayEnvironment(w,tmp_path/'relay',times,monkeypatch)
    owner=desktop.get('/local/v2/members',headers=read).json()['items'][0]['member_id']
    enroll='/local/v2/pairings/enroll'
    request=dict(member_id=owner,device_display_name='Owner phone')
    invite=desktop.post(enroll,headers=admin,json=request).json()['invite']
    device,epoch=invite['device_id'],invite['pairing_epoch']
    details=f'/local/v2/members/{owner}'
    phone_key=ed25519.Ed25519PrivateKey.generate()
    response,code=device_response(invite,phone_key)
    release=threading.Event()
    finished=threading.Event()
    late_status=[]
    manage_pairing=relay.queue.manage_pairing

    def delayed(headers,body,action):
        if action!='enroll':
            return manage_pairing(headers,body,action)
        try:
            assert release.wait(5)
            status,result=manage_pairing(headers,body,action)
            late_status.append(status)
        except RelayError as error:
            late_status.append(error.status)
            raise
        finally:
            finished.set()
        return status,result

    monkeypatch.setattr(relay.queue,'manage_pairing',delayed)
    wire=[]

    def observe(url,method,headers,body):
        result=relay.exchange(url,method,headers,body)
        wire.append(result[0])
        return result

    monkeypatch.setattr('health_server.mac_relay.exchange',observe)
    with start_blocking_portal() as portal, closing(TestClient(RelayApp(relay.queue),base_url=w.config.relay_origin)) as http:
        http.portal=portal
        relay.relay=http
        try:
            # Exercise RelayApp's response deadline and shielded writer.
            # Only the test deadline and the writer's scheduling are changed.
            with monkeypatch.context() as short_deadline:
                short_deadline.setattr('health_server.relay_api.RESPONSE_SECONDS',0.1)
                pending=desktop.post(enroll,headers=admin,
                                     json=dict(member_id=owner,device_response=response,confirmation_code=code))
            assert pending.status_code==202 and wire==[503]
            current=desktop.get(details,headers=read).json()['devices'][0]
            assert (current['status'],current['pending_action'])==('pending_enroll','enroll')
            revoked=desktop.post(f'/local/v2/pairings/{device}/revoke',headers=admin,json={'pairing_epoch':epoch})
            assert revoked.status_code==200 and revoked.json()['status']=='revoked' and wire[-1]==404
        finally:
            release.set()
            assert finished.wait(5)
    assert late_status==[409]

    relay.restart()
    restarted=MacWarehouse(w.config,w.keys,clock=lambda:times[0])
    with closing(TestClient(MacAPI(restarted,MacPuller(restarted)),base_url='http://127.0.0.1:18887',
                            client=('127.0.0.1',12345))) as local:
        current=local.get(details,headers=read).json()['devices'][0]
        assert (current['device_id'],current['pairing_epoch'],current['status'],current['pending_action'])==(
            device,epoch,'revoked',None)
        old_pairing=parse_pairing({k:invite[k] for k in ('warehouse_id','device_id','pairing_epoch',
            'recipient_key_id','recipient_public','receipt_key_id','receipt_public')}|
            {'device_signing_key_id':response['device_signing_key_id'],'device_public':response['device_signing_public']})
        old_phone=RelayClient(invite['relay_origin'],invite['upload_principal_id'],invite['upload_key_id'],
                              lambda:unb64(invite['upload_secret']),clock=lambda:times[0])
        raw=seal_batch(fact_batch(device,17),old_pairing,phone_key)
        with pytest.raises(RelayUnavailable) as denied:
            old_phone.request('POST','/relay/v1/envelopes',raw)
        assert denied.value.status==401
        next_invite=local.post(enroll,headers=admin,json=request|{'device_id':device})
        assert next_invite.status_code==201
        new=next_invite.json()['invite']
        assert new['device_id']==device and new['pairing_epoch']!=epoch
        response,code=device_response(new,ed25519.Ed25519PrivateKey.generate())
        active=local.post(enroll,headers=admin,json=dict(member_id=owner,device_response=response,confirmation_code=code))
        assert (active.status_code,active.json())==(200,dict(device_id=device,pairing_epoch=new['pairing_epoch'],status='active'))
        current=local.get(details,headers=read).json()['devices'][0]
        assert (current['device_id'],current['pairing_epoch'],current['status'])==(device,new['pairing_epoch'],'active')
    with relay.queue.transaction() as db:
        assert [tuple(row) for row in db.execute('SELECT epoch,revoked FROM pairings WHERE device_id=?',(device,))]==[
            (new['pairing_epoch'],0)]
        assert db.execute('SELECT revoked_at FROM admin_revoked_epochs WHERE device_id=? AND epoch=?',
                          (device,epoch)).fetchone()[0]==times[0]
        assert db.execute('SELECT 1 FROM credentials WHERE key_id=?',(invite['upload_key_id'],)).fetchone() is None
        assert db.execute('SELECT count(*) FROM envelopes').fetchone()[0]==0


@pytest.mark.parametrize('existing_volume',[False,True])
def test_late_signed_enroll_is_rejected_after_unknown_epoch_revoke(family,tmp_path,monkeypatch,existing_volume):
    w,_,_,_,_,times=family
    relay=RelayEnvironment(w,tmp_path/'relay',times,monkeypatch)
    device,epoch=uid(),uid()
    command=relay.command('enroll',device,epoch)|dict(device_signing_key_id=uid(),
        device_signing_public=b64(ed25519.Ed25519PrivateKey.generate().public_key().public_bytes_raw()),
        upload_principal_id=uid(),upload_key_id=uid(),upload_secret=b64(bytes(range(32))))
    revoke=relay.command('revoke',device,epoch)
    result=relay.signed(revoke)
    expected=dict(protocol='oha-relay-admin-v1',error='unknown_epoch',request_id=revoke['request_id'],
                  device_id=device,pairing_epoch=epoch)
    assert (result.status_code,result.json())==(404,expected)
    assert result.headers['cache-control']=='no-store'
    if existing_volume:
        # Reproduce a v4 family volume written before the tombstone table.
        with relay.queue.transaction() as db:
            db.execute('DROP TABLE admin_revoked_epochs')
    relay.restart()
    assert relay.signed(command).status_code==409
    result=relay.signed(revoke|{'nonce':uid()})
    assert (result.status_code,result.json())==(404,expected)
    with relay.queue.transaction() as db:
        assert [tuple(row) for row in db.execute('SELECT * FROM admin_revoked_epochs')]==[(device,epoch,times[0])]
        assert db.execute('SELECT 1 FROM pairings WHERE device_id=? AND epoch=?',(device,epoch)).fetchone() is None
        assert db.execute('SELECT 1 FROM credentials WHERE key_id=?',(command['upload_key_id'],)).fetchone() is None
        assert db.execute('SELECT status_code FROM admin_requests WHERE request_id=?',(command['request_id'],)).fetchone()[0]==409
    pairing,_=pairing_for(w.config,w.keys)
    configured=pairing_mapping(replace(pairing,device_id=device,pairing_epoch=epoch))
    with pytest.raises(RelayConfigError,match='revoked relay epoch'):
        RelayQueue(RelayConfig.from_mapping(relay.mapping|{'pairings':[configured]},relay.cfg.root))
    relay.restart()
    assert relay.signed(command|{'nonce':uid(),'request_id':uid()}).status_code==409


def test_relay_admin_idempotency_persistent_nonce_and_revocation(family,tmp_path,monkeypatch):
    w,_,_,_,_,times=family
    rel=RelayEnvironment(w,tmp_path/'relay',times,monkeypatch)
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
    noncanonical=json.dumps(command).encode()
    assert rel.signed(command,raw=noncanonical).status_code==201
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


def test_member_deletion_backfills_revocation_for_historical_device(family,tmp_path,monkeypatch):
    w,_,local,admin,_,times=family
    relay=RelayEnvironment(w,tmp_path/'relay',times,monkeypatch)
    member=local.post('/local/v2/members',headers=admin,json={'slug':'other','display_name':'Other'}).json()['member_id']
    pairing,_=pairing_for(w.config,w.keys)
    device,epoch=pairing.device_id,pairing.pairing_epoch
    with w.transaction() as db:
        db.execute('INSERT INTO rm3_pairings VALUES (?,?,?,?,1)',(member,device,epoch,canonical(pairing_mapping(pairing))))
        db.execute("INSERT INTO member_devices VALUES (?,?,?,?,'revoked','then','then')",(device,member,'Phone',epoch))

    relay.offline=True
    delete=f'/local/v2/members/{member}/delete'
    result=local.post(delete,headers=admin,json={'confirm_slug':'other'})
    assert result.status_code==202
    assert result.json()=={'status':'pending'}
    with w.read_snapshot() as db:
        assert db.execute("SELECT state FROM rm3_admin_ops WHERE member_id=? AND epoch=? AND action='revoke'",
                          (member,epoch)).fetchone()==('pending',)
        assert db.execute('SELECT 1 FROM family_members WHERE member_id=?',(member,)).fetchone() is not None

    relay.offline=False
    assert local.post(delete,headers=admin,json={'confirm_slug':'other'}).status_code==204
    with w.read_snapshot() as db:
        assert db.execute('SELECT 1 FROM family_members WHERE member_id=?',(member,)).fetchone() is None
        assert db.execute("SELECT state FROM rm3_admin_ops WHERE member_id=? AND epoch=? AND action='revoke'",
                          (member,epoch)).fetchone()==('done',)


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
