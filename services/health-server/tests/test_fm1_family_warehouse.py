import hashlib
from contextlib import closing
from dataclasses import replace
import json
import os
import sqlite3
import subprocess
from pathlib import Path
import uuid

import pytest

pytest.importorskip('rfc8785')
pytest.importorskip('pyhpke')
pytest.importorskip('sqlcipher3')

from cryptography.hazmat.primitives.asymmetric import ed25519
from starlette.testclient import TestClient

from health_server.config import ConfigError, HealthServerConfig
from health_server.database import ROOT, SCHEMA_PATH, connect, get_schema_version, initialize_database
from health_server.ingest import IngestConflictError, IngestRepository
from health_server.mac_api import MacAPI
from health_server.mac_config import FAMILY_PERSONAL_PROFILE, MacConfig
from health_server.mac_keys import FileKeys, KeyUnavailable, NativeKeys
from health_server.mac_relay import MacPuller
from health_server.mac_store import MacWarehouse, connect_cipher
from health_server.relay_config import parse_pairing
from health_server.relay_crypto import b64, seal_batch, verify_receipt


def uid():
    return str(uuid.uuid4())


def pairing_for(cfg, keys):
    private=ed25519.Ed25519PrivateKey.generate()
    p=parse_pairing(dict(warehouse_id=cfg.warehouse_id,device_id=uid(),pairing_epoch=uid(),
        device_signing_key_id=uid(),device_public=b64(private.public_key().public_bytes_raw()),
        **{key: value for kind in ('recipient','receipt') for key,value in
           [(kind+'_key_id',cfg.key_ids[kind]),(kind+'_public',b64(keys.public(kind,cfg.key_ids[kind])))]}))
    return p,private


def config_for(tmp_path):
    directory=tmp_path/'key-files'
    directory.mkdir(mode=0o700)
    keys=FileKeys(directory)
    ids={purpose:uid() for purpose in ('warehouse','recipient','receipt','consumer','admin')}
    for purpose,key_id in ids.items():
        keys.create(purpose,key_id)
    cfg=MacConfig.from_mapping(dict(profile=FAMILY_PERSONAL_PROFILE,synthetic_only=False,
            root=str(tmp_path/'warehouse'),warehouse_id=uid(),key_ids=ids,consumer_principal_id=uid(),
            relay_origin='https://relay.example.test',key_provider='file',key_directory=str(directory),
            port=18887,pairings=[]))
    return cfg,keys


@pytest.fixture
def family(tmp_path):
    cfg,keys=config_for(tmp_path)
    MacWarehouse.initialize(cfg,keys)
    times=[1800000000]
    w=MacWarehouse(cfg,keys,clock=lambda:times[0])
    admin_path=tmp_path/'admin.json'
    read_path=tmp_path/'desktop.json'
    w.issue_desktop_token(admin_path,purpose='desktop_admin')
    w.issue_desktop_token(read_path)
    admin={'Authorization':'Bearer '+json.loads(admin_path.read_text())['token']}
    read={'Authorization':'Bearer '+json.loads(read_path.read_text())['token']}
    assert admin_path.stat().st_mode&0o777==0o600
    assert json.loads(admin_path.read_text())['protocol']=='oha-desktop-admin-v1'
    app=MacAPI(w,MacPuller(w))
    client=TestClient(app,base_url='http://127.0.0.1:18887',client=('127.0.0.1',12345))
    try:
        yield w,app,client,admin,read,times
    finally:
        client.close()


def fact_batch(device,value,*,batch_id=None):
    start='2026-11-13T06:00:00Z'
    stop='2026-11-13T07:00:00Z'
    return dict(batch_id=batch_id or uid(),device_id=device,source='healthkit',sent_at='2026-11-13T08:00:00Z',
        samples=[
            dict(external_uuid='shared-steps',metric_type='steps',original_type='steps',value=value,operation='upsert',unit='count',start_time=start,end_time=stop,source_name='Watch'),
            dict(external_uuid='shared-hr',metric_type='heart_rate_bpm',original_type='hr',value=value+60,operation='upsert',unit='bpm',start_time=start,end_time=stop),
            dict(external_uuid='shared-tombstone',metric_type='steps',original_type='steps',operation='delete',start_time=start,end_time=stop),
            dict(external_uuid='additional-steps',metric_type='steps',original_type='steps',value=1,operation='upsert',unit='count',start_time=start,end_time=stop),
        ], sleep_segments=[
            dict(external_uuid='shared-sleep',stage='core',operation='upsert',start_time=start,end_time=stop),
            dict(external_uuid='overlap',stage='deep',operation='upsert',start_time='2026-11-13T06:30:00Z',end_time=stop),
        ], workouts=[dict(external_uuid='shared-workout',workout_type='walking',operation='upsert',duration_sec=value,start_time=start,end_time=stop)])


def attach(db,cfg,keys,member):
    from health_server.relay_config import pairing_mapping
    from health_server.relay_crypto import canonical

    p,device=pairing_for(cfg,keys)
    db.execute('INSERT INTO rm3_pairings(member_id,device_id,epoch,body) VALUES (?,?,?,?)',
               (member,p.device_id,p.pairing_epoch,canonical(pairing_mapping(p))))
    db.execute("INSERT INTO member_devices VALUES (?,?,?,?,'active','now',NULL)",(p.device_id,member,'Test phone',p.pairing_epoch))
    db.execute("INSERT INTO registered_devices(member_id,device_id,secret_ref,status,created_at) VALUES (?,?,'relay-public','active','now')",
               (member,p.device_id))
    return p,device


@pytest.mark.parametrize('interruption', [None, 'before_commit', 'after_commit'])
def test_rw4_fresh_cipher_provision_and_resume_preserves_identity(tmp_path, monkeypatch, interruption):
    from health_server import secure_storage
    from health_server.secure_auth import digest, revoke_device

    cfg = HealthServerConfig(
        db_path=tmp_path/'warehouse/db/health.db', inbox_dir=tmp_path/'warehouse/inbox',
        environment='test', encryption_mode='sqlcipher', deployment_profile='railway-secure-synthetic',
        db_key='01'*32, warehouse_id=uid(), allowed_devices={'old-phone':'02'*32}, openclaw_context_token='03'*32,
    )
    if interruption:
        with monkeypatch.context() as patch:
            def interrupt(*args):
                raise OSError('synthetic interruption')

            if interruption == 'before_commit':
                patch.setattr('health_server.database._upsert_registered_devices', interrupt)
            else:
                original = secure_storage.write_state

                def fail_activation(config, status):
                    if status == 'active':
                        interrupt()
                    return original(config, status)

                patch.setattr(secure_storage, 'write_state', fail_activation)
            with pytest.raises(OSError):
                secure_storage.provision(cfg)
            assert secure_storage.state_for(cfg)['status'] == 'initializing'
            with pytest.raises(ConfigError):
                initialize_database(cfg)
        if interruption == 'after_commit':
            with pytest.raises(ConfigError):
                secure_storage.provision(replace(cfg, db_key='04'*32))
            assert secure_storage.state_for(cfg)['status'] == 'initializing'

    secure_storage.provision(cfg)
    with connect(cfg) as db:
        assert db.execute('PRAGMA cipher_version').fetchone()[0]
        assert db.execute('SELECT warehouse_id FROM rw4_identity').fetchone() == (cfg.warehouse_id,)
        owner = db.execute('SELECT member_id FROM family_members WHERE is_primary=1').fetchone()[0]
        assert db.execute('SELECT member_id,secret_ref,status FROM registered_devices').fetchone() == (
            owner, 'sha256:'+digest(cfg.allowed_devices['old-phone']), 'active',
        )
    revoke_device(cfg, 'old-phone')
    initialize_database(cfg)
    with pytest.raises(ConfigError):
        secure_storage.provision(cfg)
    with connect(cfg) as db:
        assert db.execute('SELECT member_id,status FROM registered_devices').fetchone() == (owner,'revoked')
        assert db.execute('SELECT count(*) FROM rw4_revoked').fetchone() == (1,)
        assert db.execute('PRAGMA foreign_key_check').fetchall() == []


def test_ingest_batches_same_member_and_batch_id_on_two_devices(family):
    w,_,client,_,read,_=family
    owner=client.get('/local/v2/members',headers=read).json()['items'][0]['member_id']
    batch_id=uid()
    with w.transaction() as db:
        pairs=[attach(db,w.config,w.keys,owner) for _ in range(2)]
        repo=IngestRepository(w.db_path, member_id=owner, publish_outbox=False)
        for value, (pairing, _) in enumerate(pairs, 10):
            batch=fact_batch(pairing.device_id,value,batch_id=batch_id)
            batch['sent_at']=f'2026-11-13T{value}:00:00Z'
            first=repo.ingest_batch(batch,connection=db,allow_cross_uuid_time_dedup=False)
            same=repo.ingest_batch(batch,connection=db,allow_cross_uuid_time_dedup=False)
            assert same.server_time==first.server_time
            with pytest.raises(IngestConflictError):
                repo.ingest_batch(batch|{'sent_at':'2026-11-14T08:00:00Z'},connection=db)
        assert db.execute('SELECT count(*) FROM ingest_batches WHERE member_id=? AND id=?',(owner,batch_id)).fetchone()==(2,)
        second_device=pairs[1][0].device_id
        stale=fact_batch(second_device,99)|{'sent_at':'2026-11-13T10:30:00Z'}
        repo.ingest_batch(stale,connection=db,allow_cross_uuid_time_dedup=False)
        assert db.execute("SELECT value FROM health_samples WHERE member_id=? AND device_id=? AND external_uuid='shared-steps'",
                          (owner,second_device)).fetchone()==(11.0,)

    other_batch=uid()
    for value,(pairing,device) in enumerate(pairs,20):
        batch=fact_batch(pairing.device_id,value,batch_id=other_batch)
        if value==21:
            batch['samples'].pop()
        raw=seal_batch(batch,pairing,device)
        assert w.accept(raw)==w.accept(raw)
    with w.read_snapshot() as db:
        assert db.execute('SELECT DISTINCT ingest_id FROM rm3_batches WHERE batch_id=?',(other_batch,)).fetchall()==[(other_batch,)]
        assert db.execute('PRAGMA foreign_key_check').fetchall()==[]
    entries=client.get('/local/v2/sync/pipeline',headers=read).json()['items']
    assert sorted(row['sample_count'] for row in entries)==[3,4]


def test_early_v3_batch_key_migration_keeps_cipher_receipts(family):
    warehouse,_,_,_,_,_=family
    with warehouse.transaction() as db:
        owner=db.execute('SELECT member_id FROM family_members WHERE is_primary=1').fetchone()[0]
        pairing,device=attach(db,warehouse.config,warehouse.keys,owner)
    batch_id=uid()
    raw=seal_batch(fact_batch(pairing.device_id,10,batch_id=batch_id),pairing,device)
    commit=warehouse.accept(raw)
    envelope=json.loads(raw)['header']['envelope_id']
    receipt=warehouse.receipt_for(envelope)

    key=warehouse.keys.load('warehouse',warehouse.config.key_ids['warehouse'])
    with closing(connect_cipher(warehouse.db_path,key)) as db:
        db.execute('PRAGMA foreign_keys=OFF')
        db.execute('BEGIN EXCLUSIVE')
        for table,old,new in (
            ('ingest_batches','PRIMARY KEY(member_id,device_id,id)','PRIMARY KEY(member_id,id)'),
            ('rm3_batches','ingest_id TEXT NOT NULL','ingest_id TEXT NOT NULL UNIQUE'),
        ):
            sql=db.execute('SELECT sql FROM sqlite_master WHERE name=?',(table,)).fetchone()[0].replace(old,new)
            if table=='rm3_batches':
                sql=sql.replace('FOREIGN KEY(member_id,device_id,ingest_id) REFERENCES ingest_batches(member_id,device_id,id)',
                                'FOREIGN KEY(member_id,ingest_id) REFERENCES ingest_batches(member_id,id)')
            db.execute('CREATE TABLE previous ('+sql.split('(',1)[1])
            db.execute(f'INSERT INTO previous SELECT * FROM {table}')
            db.execute(f'DROP TABLE {table}')
            db.execute(f'ALTER TABLE previous RENAME TO {table}')
        db.commit()

    reopened=MacWarehouse(warehouse.config,warehouse.keys)
    assert reopened.accept(raw)==commit
    assert reopened.receipt_for(envelope)==receipt
    with reopened.transaction() as db:
        other,device=attach(db,warehouse.config,warehouse.keys,owner)
        assert db.execute('PRAGMA foreign_key_check').fetchall()==[]
    assert reopened.accept(seal_batch(fact_batch(other.device_id,20,batch_id=batch_id),other,device))!=commit


def test_desktop_status_member_scope_and_paused_key(family,monkeypatch):
    w,_,client,admin,read,_=family
    path='/local/v2/status'
    member=client.post('/local/v2/members',headers=admin,json={'slug':'solo','display_name':'Solo'}).json()['member_id']
    with w.transaction() as db:
        pairing, device=attach(db,w.config,w.keys,member)
    w.accept(seal_batch(fact_batch(pairing.device_id,10),pairing,device))
    owner=client.get(path,headers=read).json()
    selected=client.get(path,headers=read,params={'member_id':member}).json()
    assert owner['has_ingested_data'] is False and owner['last_ingested_at'] is None
    assert selected['has_ingested_data'] is True and selected['last_ingested_at']
    assert owner['warehouse_id']==w.config.warehouse_id
    for key in ('warehouse_id','runtime_reachable','processor_status','database_ready','signing_profiles','cloud_model_enabled'):
        assert owner[key]==selected[key]
    assert client.get(path,headers=read,params={'member_id':uid()}).status_code==404
    assert client.get(path+'?member_id=bad',headers=read).status_code==400
    assert client.get(path+'?member_id=bad&member_id=bad',headers=read).status_code==400

    def unavailable(*_):
        raise KeyUnavailable()

    monkeypatch.setattr(w.keys,'load',unavailable)
    for candidate in (member,uid()):
        response=client.get(path,headers=read,params={'member_id':candidate})
        assert response.status_code==200
        paused=response.json()
        assert paused['warehouse_id']==w.config.warehouse_id
        assert paused['processor_status']=='paused_key' and paused['database_ready'] is False
        assert not paused['has_ingested_data'] and paused['last_ingested_at'] is None
    for query in ('member_id=not-a-uuid', f'member_id={member}&other=1', f'member_id={member}&member_id={member}'):
        response=client.get(path+'?'+query,headers=read)
        assert response.status_code==400 and response.json()=={'error':'invalid_request'}


def test_family_queries_summaries_cursors_and_management(family):
    w,_,client,admin,read,_=family
    owner=client.get('/local/v2/members',headers=read).json()['items'][0]
    assert owner['is_primary'] and owner['display_name']=='机主'
    assert client.post('/local/v2/members',headers=read,json={'slug':'two','display_name':'Two'}).status_code==401
    assert client.get('/local/v2/members',headers=admin).status_code==401
    assert client.post('/local/v2/members',headers=admin|{'Origin':'http://localhost:18887'},json={}).status_code==403
    assert client.post('/local/v2/members',headers=admin,json={'slug':'two','display_name':' Two '}).status_code==201
    third=client.post('/local/v2/members',headers=admin,json={'slug':'three','display_name':'Three'}).json()['member_id']
    directory=client.get('/local/v2/members',headers=read).json()['items']
    assert [r['slug'] for r in directory]==['owner','three','two']
    second=directory[2]['member_id']
    assert client.post('/local/v2/members',headers=admin,json={'member_id':second,'display_name':'Other'}).json()['display_name']=='Other'
    assert client.post(f"/local/v2/members/{owner['member_id']}/delete",headers=admin,json={'confirm_slug':'owner'}).status_code==409
    assert client.get('/local/v2/overview?member_id=bad',headers=read).status_code==400
    assert client.get('/local/v2/overview',params={'member_id':uid()},headers=read).status_code==404
    token=client.post('/local/v2/agent-tokens',headers=admin,json={'member_id':second,'label':'Agent','allowed_metrics':['steps']})
    assert token.status_code==201
    token=token.json()
    hook_body=dict(member_id=second,label='updates',target_url='https://example.org/hook',sign=True,
                   event_types=['workout_ingested','daily_sync_updated','sleep_ingested'],debounce_sec=42)
    hook=client.post('/local/v2/webhooks',headers=admin,json=hook_body)
    assert hook.status_code==201 and 'secret_hmac_b64' in hook.json()
    hook_id=hook.json()['webhook_id']
    updated=client.post('/local/v2/webhooks',headers=admin,json=hook_body|{'webhook_id':hook_id,'label':'renamed'})
    assert updated.status_code==200 and 'secret_hmac_b64' not in updated.json()
    assert client.post('/local/v2/webhooks',headers=admin,json=hook_body|{'webhook_id':hook_id,'member_id':third}).status_code==409

    batch_id=uid()
    for member,value in zip((owner['member_id'],second,third),(10,20,30)):
        with w.transaction() as db:
            p,device=attach(db,w.config,w.keys,member)
            db.execute("INSERT INTO health_baseline VALUES (?,'historical-id','steps','2026-11-13','2026-11-13','{}','{}','then','old')",(member,))
            db.execute("INSERT INTO member_agent_records(record_id,member_id,record_type,local_date,title,summary_markdown,created_at,updated_at) "
                       "VALUES (?,?,'daily_brief','2026-11-13',?,'body','then','then')",(uid(),member,str(value)))
        raw=seal_batch(fact_batch(p.device_id,value,batch_id=batch_id),p,device)
        w.accept(raw)
        eid=json.loads(raw)['header']['envelope_id']
        verify_receipt(w.receipt_for(eid),raw,p)

    samples='/local/v2/metrics/steps/samples'
    owner_page=client.get(samples,headers=read,params={'limit':1}).json()
    assert owner_page['next_cursor']
    assert client.get(samples,headers=read,params={'member_id':second,'cursor':owner_page['next_cursor']}).status_code==400
    for member,value in zip((owner['member_id'],second,third),(10,20,30)):
        def get(route,**params):
            response=client.get('/local/v2/'+route,headers=read,params={'member_id':member}|params)
            assert response.status_code==200,response.text
            return response.json()
        overview=get('overview')
        assert overview['kpis']['steps']['value']==value+1
        assert overview['kpis']['heart_rate']['max_bpm']==value+60
        assert overview['kpis']['sleep_hours']['value']==1
        assert overview['kpis']['workouts']['total_duration_sec']==value
        assert get('days')['items'][0]['steps']==value+1
        assert next(x for x in get('metrics/catalog')['items'] if x['metric_type']=='steps')['latest_value']==value+1
        assert get('metrics/steps/trend')['points'][0]['value']==value+1
        assert sorted(x['value'] for x in get('metrics/steps/samples')['items'])==[1,value]
        assert get('sleep/segments')['summary']['asleep_total_minutes']==60
        assert get('workouts')['items'][0]['duration_sec']==value
        assert get('records')['items'][0]['title']==str(value)
        pipe=get('sync/pipeline')
        assert pipe['counts']['committed_batches']==1 and pipe['items'][0]['job_state']=='done'
        assert pipe['items'][0]['result_published'] is False
        with w.transaction() as db:
            row=db.execute("SELECT summary_json FROM health_daily_summary WHERE member_id=? AND local_date='2026-11-13'",(member,)).fetchone()
            assert json.loads(row[0])['metrics']['steps']==value+1
            assert json.loads(db.execute('SELECT summary_json FROM health_weekly_summary WHERE member_id=?',(member,)).fetchone()[0])['totals']['steps']==value+1
            row=db.execute('SELECT id,baseline_json FROM health_baseline WHERE member_id=?',(member,)).fetchone()
            assert row[0]=='historical-id' and json.loads(row[1])['mean']==value+1
    assert client.get('/local/v2/overview',headers=read).json()['kpis']['steps']['value']==11
    with w.transaction() as db:
        digest=db.execute('SELECT member_id,token_sha256 FROM member_agent_tokens').fetchone()
        from health_server.relay_crypto import unb64
        assert digest==(second,hashlib.sha256(unb64(token['token'])).hexdigest())
        assert db.execute('SELECT member_id,due_at FROM member_webhook_outbox').fetchall()==[(second,1800000042)]
    assert client.post(f"/local/v2/agent-tokens/{token['token_id']}/revoke",headers=admin,json={}).status_code==204
    assert client.post(f'/local/v2/webhooks/{hook_id}/delete',headers=admin,json={}).status_code==204
    with w.transaction() as db:
        assert db.execute('SELECT count(*) FROM member_webhook_outbox').fetchone()[0]==0


@pytest.mark.parametrize('encrypted',[False,True])
def test_nonempty_legacy_migration_and_restart(tmp_path,encrypted,monkeypatch):
    from health_server.relay_config import pairing_mapping
    from health_server.relay_crypto import canonical
    from health_server.database import _ensure_schema_migrations

    cfg,keys=config_for(tmp_path)
    cfg.root.mkdir(mode=0o700)
    path=cfg.root/'warehouse.db'
    path.touch(mode=0o600)
    p,_=pairing_for(cfg,keys)
    db=connect_cipher(path,keys.load('warehouse',cfg.key_ids['warehouse']),create=True) if encrypted else sqlite3.connect(path)
    db.executescript(SCHEMA_PATH.read_text())
    _ensure_schema_migrations(db)
    db.execute("INSERT INTO schema_version VALUES ('schema_contract_v2','then')")
    db.execute("INSERT INTO registered_devices VALUES (?,'phone','relay-public','active','then',NULL)",(p.device_id,))
    db.execute("INSERT INTO ingest_batches(id,device_id,source,received_at,status) VALUES ('ingest',?,'healthkit','then','accepted')",(p.device_id,))
    db.execute("INSERT INTO health_sources VALUES ('source','watch',NULL,NULL,'then')")
    db.execute("INSERT INTO health_samples(id,external_uuid,metric_type,original_type,start_time_utc,end_time_utc,local_date,device_id,operation,is_deleted,source_id,created_at,updated_at) "
               "VALUES ('sample','e','steps','step','a','b','2026-11-13',?,'delete',1,'source','then','then')",(p.device_id,))
    for table,kind in (('health_workouts','workout_type'),('health_sleep_segments','stage')):
        db.execute(f"INSERT INTO {table}(id,external_uuid,{kind},start_time_utc,end_time_utc,local_date,device_id,created_at,updated_at) "
                   "VALUES ('row','e','kind','a','b','2026-11-13',?,'then','then')",(p.device_id,))
    db.execute("INSERT INTO health_daily_summary VALUES ('2026-11-13','{}','{}','{}','then','v1')")
    db.execute("INSERT INTO health_weekly_summary VALUES ('2026-W46','{}','{}','{}','then','v1')")
    db.execute("INSERT INTO health_baseline VALUES ('historic-baseline','steps','2026-11-01','2026-11-13','{}','{}','then','v1')")
    db.execute("INSERT INTO health_samples(id,external_uuid,metric_type,original_type,start_time_utc,end_time_utc,local_date,"
               "device_id,value,unit,source_id,created_at,updated_at) "
               "VALUES ('active','a','steps','step','a','b','2026-11-13',?,5,'count','source','then','then')",(p.device_id,))
    tables=['registered_devices','ingest_batches','health_sources','health_samples','health_workouts',
            'health_sleep_segments','health_daily_summary','health_weekly_summary','health_baseline']
    if encrypted:
        db.executescript((ROOT/'contracts/schema_rm3_mac.sql').read_text())
        db.execute('INSERT INTO rm3_identity VALUES (1,1,?,?)',(cfg.warehouse_id,cfg.key_ids['warehouse']))
        db.execute('INSERT INTO rm3_pairings VALUES (?,?,?,0)',(p.device_id,p.pairing_epoch,canonical(pairing_mapping(p))))
        db.execute('INSERT INTO rm3_batches VALUES (?,?,?,?,?,?)',(p.device_id,'batch','hash','commit','ingest',10))
        db.execute("INSERT INTO rm3_receipts VALUES ('envelope',?,?,x'ff','hash','commit',x'01',1)",(p.device_id,p.pairing_epoch))
        tables+=['rm3_pairings','rm3_batches','rm3_receipts']
    expected={table:([c[1] for c in db.execute(f'PRAGMA table_info({table})')],db.execute(f'SELECT * FROM {table}').fetchall())
              for table in tables}
    db.commit()
    db.close()

    def read_migrated():
        if encrypted:
            MacWarehouse(cfg,keys)
            return connect_cipher(path,keys.load('warehouse',cfg.key_ids['warehouse']))
        initialize_database(HealthServerConfig(db_path=path,environment='test',encryption_mode='plaintext',allow_plaintext_storage=True))
        assert get_schema_version(path,physical=True)=='schema_contract_v3'
        return sqlite3.connect(path)

    from health_server import family_schema
    rebuild=family_schema._rebuild

    def interrupt(db,table,*args):
        rebuild(db,table,*args)
        if table=='health_sources':
            raise RuntimeError('interrupted before schema commit')

    with monkeypatch.context() as interrupted:
        interrupted.setattr(family_schema,'_rebuild',interrupt)
        with pytest.raises(RuntimeError,match='interrupted'):
            read_migrated()
    probe=connect_cipher(path,keys.load('warehouse',cfg.key_ids['warehouse'])) if encrypted else sqlite3.connect(path)
    try:
        assert not probe.execute("SELECT 1 FROM sqlite_master WHERE name='family_members'").fetchone()
        assert probe.execute("SELECT version FROM schema_version").fetchall()==[('schema_contract_v2',)]
        for table,(columns,rows) in expected.items():
            assert probe.execute(f'SELECT {",".join(columns)} FROM {table}').fetchall()==rows
    finally:
        probe.close()

    members=[]
    for _ in range(2):
        db=read_migrated()
        try:
            marker=db.execute("SELECT 1 FROM schema_version WHERE version='schema_contract_v3'").fetchone()
            assert marker==(1,)
            owner,=db.execute("SELECT member_id FROM family_members WHERE is_primary=1 AND role='owner' AND slug='owner'").fetchone()
            members.append(owner)
            for table,(columns,rows) in expected.items():
                assert db.execute(f'SELECT {",".join(columns)} FROM {table}').fetchall()==rows,table
                if table!='rm3_receipts':
                    assert db.execute(f'SELECT DISTINCT member_id FROM {table}').fetchall()==[(owner,)]
            assert db.execute('PRAGMA foreign_key_check').fetchall()==[]
        finally:
            db.close()
    assert members[0]==members[1]


def test_file_keys_fail_closed_and_sign(tmp_path):
    cfg,keys=config_for(tmp_path)
    key=cfg.key_ids['admin']
    public=ed25519.Ed25519PublicKey.from_public_bytes(keys.public('admin',key))
    public.verify(keys.sign_admin(key,b'test'),b'test')
    path=keys.directory/f'admin-{key}.key'
    path.chmod(0o640)
    with pytest.raises(KeyUnavailable):
        keys.load('admin',key)
    with pytest.raises(KeyUnavailable):
        keys.delete('admin',key)
    path.chmod(0o600)
    keys.delete('admin',key)
    with pytest.raises(KeyUnavailable):
        keys.load('admin',key)
    path.symlink_to(keys.directory/f"receipt-{cfg.key_ids['receipt']}.key")
    with pytest.raises(KeyUnavailable):
        keys.load('admin',key)


def test_broker_persists_restarts_and_fails_closed(tmp_path,monkeypatch):
    import sys
    from types import SimpleNamespace

    if sys.platform!='darwin':
        pytest.skip('native launcher verifies signed Darwin helpers')
    helper=tmp_path/'Fake.app/Contents/MacOS/Bridge'
    helper.parent.mkdir(parents=True)
    helper.write_text('#!'+sys.executable+'\n'
        'import json, os, sys\n'
        'assert sys.argv[-1] == "--personal-keychain-broker"\n'
        'for line in sys.stdin:\n'
        '    req=json.loads(line)\n'
        '    if req["purpose"]=="receipt": print(json.dumps({"error":"keychain_unavailable","status":-25308}),flush=True)\n'
        '    else: print(json.dumps({"key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"}),flush=True)\n')
    helper.chmod(0o700)
    checks=[]
    def verify(args,**kw):
        checks.append(args)
        return SimpleNamespace(returncode=0)
    monkeypatch.setattr(subprocess,'run',verify)
    keys=NativeKeys(helper,uid(),scope='personal',broker=True)
    try:
        assert keys.load('warehouse',uid())==bytes(32)
        process=keys._process
        keys.load('warehouse',uid())
        assert keys._process is process
        with pytest.raises(KeyUnavailable) as denied:
            keys.load('receipt',uid())
        assert denied.value.status==-25308 and keys._process is None
        keys.load('warehouse',uid())
        assert keys._process is not process and len(checks)==1
    finally:
        keys.close()


@pytest.mark.parametrize('profile', ['relay-mac-synthetic','relay-mac-results-synthetic',
                                    'relay-mac-results-personal',FAMILY_PERSONAL_PROFILE])
def test_key_provider_defaults_to_single_request_for_legacy_profiles(tmp_path,profile):
    from health_server.mac_keys import key_provider
    from health_server.relay_config import pairing_mapping

    family_profile=profile==FAMILY_PERSONAL_PROFILE
    results='results' in profile
    synthetic=profile in ('relay-mac-synthetic','relay-mac-results-synthetic')
    cfg,keys=config_for(tmp_path)
    pairing,_=pairing_for(cfg,keys)
    key_ids=dict(cfg.key_ids)
    pairings=[]
    if not family_profile:
        key_ids.pop('admin')
        key_ids['worker']=uid()
        pairing=pairing_mapping(pairing)
        if results:
            key_ids['result_signing']=uid()
            pairing['result_recipient_key_id']=uid()
            pairing['result_recipient_public']=b64(bytes(range(1,33)))
            pairing['result_signing_key_id']=key_ids['result_signing']
            pairing['result_signing_public']=b64(bytes(range(32)))
        pairings.append(pairing)
    mapping=dict(profile=profile,synthetic_only=synthetic,root=str(cfg.root),warehouse_id=cfg.warehouse_id,
                 key_ids=key_ids,consumer_principal_id=cfg.consumer_principal_id,relay_origin=cfg.relay_origin,
                 helper='/tmp/Bridge.app/Contents/MacOS/Bridge',port=cfg.port,pairings=pairings)

    def native(*_,broker=False,scope):
        return broker,scope

    expected_scope='rm3synthetic' if synthetic else 'personal'
    assert key_provider(MacConfig.from_mapping(mapping),native)==(family_profile,expected_scope)
    assert key_provider(MacConfig.from_mapping(mapping|{'keychain_broker':True}),native)==(True,expected_scope)
    assert key_provider(MacConfig.from_mapping(mapping|{'keychain_broker':False}),native)==(False,expected_scope)


def test_family_key_loss_rolls_back_and_rebinds(family,monkeypatch):
    w,_,_,_,_,_=family
    with w.transaction() as db:
        member=db.execute('SELECT member_id FROM family_members WHERE is_primary=1').fetchone()[0]
        p,device=attach(db,w.config,w.keys,member)
    raw=seal_batch(fact_batch(p.device_id,42),p,device)
    original=w.keys.load
    reads=[]
    def fail_on_final_key_read(purpose,key_id):
        if purpose=='warehouse':
            reads.append(purpose)
            if len(reads)==2:
                raise KeyUnavailable()
        return original(purpose,key_id)
    with monkeypatch.context() as interrupted:
        interrupted.setattr(w.keys,'load',fail_on_final_key_read)
        with pytest.raises(KeyUnavailable):
            w.accept(raw)
    eid=json.loads(raw)['header']['envelope_id']
    with w.transaction() as db:
        for table in ('health_samples','health_daily_summary','health_weekly_summary','rm3_receipts','rm3_batches'):
            assert db.execute(f'SELECT count(*) FROM {table}').fetchone()[0]==0
    w.accept(raw)
    verify_receipt(w.receipt_for(eid),raw,p)
