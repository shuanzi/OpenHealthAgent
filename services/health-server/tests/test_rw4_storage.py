"""RW4 tests require the real SQLCipher wheel in the isolated Linux image."""
import dataclasses
import json
import secrets
import sqlite3
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path

import pytest

from health_server.config import ConfigError, HealthServerConfig
from health_server.database import DATABASE_ERRORS, connect, initialize_database
from health_server.secure_storage import provision, delete_warehouse, runtime_lock
from health_server.secure_auth import PersistentReplayGuard, revoke_device, credential_active, revoke_credential
from health_server.security import AuthenticationError


@pytest.fixture
def secure(tmp_path):
    cfg = HealthServerConfig(db_path=tmp_path/'warehouse/db/health.db', environment='test',
        encryption_mode='sqlcipher', deployment_profile='railway-secure-synthetic',
        db_key=secrets.token_hex(32), warehouse_id=str(uuid.uuid4()),
        allowed_devices={'synthetic-device': secrets.token_hex(32)},
        openclaw_context_token=secrets.token_hex(32), inbox_dir=tmp_path/'warehouse/inbox')
    provision(cfg)
    initialize_database(cfg)
    return cfg


def test_real_cipher_restart_and_wrong_key(secure):
    with connect(secure) as db:
        assert db.execute('PRAGMA cipher_version').fetchone()[0]
        assert db.execute('PRAGMA temp_store').fetchone()[0] == 2
        db.execute('CREATE TABLE probe(value TEXT)')
        db.execute('INSERT INTO probe VALUES (?)', ('synthetic-private-marker',))
    initialize_database(secure)
    with connect(secure, readonly=True) as db:
        assert db.execute('SELECT value FROM probe').fetchone()[0] == 'synthetic-private-marker'
    before = secure.db_path.read_bytes()
    for key in ('', secrets.token_hex(32)):
        with pytest.raises(ConfigError):
            initialize_database(dataclasses.replace(secure, db_key=key))
        assert secure.db_path.read_bytes() == before
    with pytest.raises(sqlite3.DatabaseError), sqlite3.connect(secure.db_path) as db:
        db.execute('SELECT * FROM probe').fetchall()
    assert b'synthetic-private-marker' not in before
    assert secure.db_key not in repr(secure)


def test_missing_identity_missing_database_and_plaintext_refused(secure):
    with pytest.raises(ConfigError):
        initialize_database(dataclasses.replace(secure, warehouse_id=str(uuid.uuid4())))
    secure.db_path.unlink()
    with pytest.raises(ConfigError):
        initialize_database(secure)
    assert not secure.db_path.exists()
    with sqlite3.connect(secure.db_path) as db:
        db.execute('CREATE TABLE plain(x)')
    before = secure.db_path.read_bytes()
    with pytest.raises(ConfigError):
        initialize_database(secure)
    assert secure.db_path.read_bytes() == before


def test_replay_concurrent_restart_revocation(secure):
    def attempt(_):
        try:
            PersistentReplayGuard(secure).check_and_record('synthetic-device',1000,'a'*64,1000,300)
            return True
        except AuthenticationError:
            return False
    with ThreadPoolExecutor(max_workers=8) as pool:
        assert sum(pool.map(attempt,range(8))) == 1
    initialize_database(secure)
    assert not attempt(0)
    revoke_device(secure,'synthetic-device')
    initialize_database(secure)
    with pytest.raises(AuthenticationError):
        PersistentReplayGuard(secure).check_and_record('synthetic-device',1001,'b'*64,1001,300)
    assert not credential_active(secure,secure.allowed_devices['synthetic-device'])
    assert credential_active(secure,secure.openclaw_context_token)
    revoke_credential(secure,secure.openclaw_context_token)
    assert not credential_active(secure,secure.openclaw_context_token)


@pytest.mark.parametrize('role', ['worker', 'reader', 'dispatch'])
def test_service_token_revocation_records_redacted_operator_audit(secure, monkeypatch, capsys, role):
    from health_server import storage_admin
    from health_server.secure_auth import digest
    token = secure.openclaw_context_token if role == 'worker' else secrets.token_hex(32)
    monkeypatch.setattr(HealthServerConfig, 'from_env', classmethod(lambda cls: secure))
    monkeypatch.setenv('RW4_REVOKE_TOKEN', token)
    monkeypatch.setattr('sys.argv', ['storage_admin', 'revoke-token'])

    storage_admin.main()

    assert not credential_active(secure, token)
    with connect(secure, readonly=True) as db:
        audits = db.execute(
            "SELECT actor,action,resource_type,resource_id,scope_json,metadata_json "
            "FROM audit_log WHERE action='credential.revoke'"
        ).fetchall()
    assert audits == [('operator', 'credential.revoke', 'service_credential', None, '{}', '{}')]
    output = capsys.readouterr()
    assert output.out == 'warehouse operation completed\n'
    assert not output.err
    assert token not in repr(audits) and digest(token) not in repr(audits)


def test_service_token_revocation_rolls_back_when_audit_write_fails(secure):
    token = secure.openclaw_context_token
    with connect(secure) as db:
        db.execute("""
            CREATE TRIGGER reject_revocation_audit BEFORE INSERT ON audit_log
            WHEN NEW.action='credential.revoke' AND NEW.resource_type='service_credential'
            BEGIN SELECT RAISE(ABORT, 'injected audit failure'); END
        """)
    with pytest.raises(DATABASE_ERRORS, match='injected audit failure'):
        revoke_credential(secure, token)
    assert credential_active(secure, token)
    with connect(secure) as db:
        assert db.execute('SELECT count(*) FROM rw4_revoked').fetchone()[0] == 0
        assert db.execute("SELECT count(*) FROM audit_log WHERE action='credential.revoke'").fetchone()[0] == 0
        db.execute('DROP TRIGGER reject_revocation_audit')
    revoke_credential(secure, token)
    assert not credential_active(secure, token)
    with connect(secure, readonly=True) as db:
        assert db.execute("SELECT count(*) FROM audit_log WHERE action='credential.revoke'").fetchone()[0] == 1


def test_delete_identity_lock_allowlist_and_retry(secure, monkeypatch):
    with pytest.raises(ConfigError):
        delete_warehouse(secure, str(uuid.uuid4()))
    with runtime_lock(secure), pytest.raises(ConfigError):
        delete_warehouse(secure,secure.warehouse_id)
    outside=secure.db_path.parent.parent.parent/'outside'
    outside.write_text('untouched')
    link=secure.inbox_dir/'link'
    secure.inbox_dir.mkdir(exist_ok=True)
    link.symlink_to(outside)
    with pytest.raises(ConfigError):
        delete_warehouse(secure,secure.warehouse_id)
    link.unlink()
    original=Path.unlink
    def fail(path,*a,**kw):
        if path == secure.db_path:
            raise OSError('injected deletion interruption')
        return original(path,*a,**kw)
    with monkeypatch.context() as patch:
        patch.setattr(Path,'unlink',fail)
        with pytest.raises(OSError):
            delete_warehouse(secure,secure.warehouse_id)
    with pytest.raises(ConfigError):
        initialize_database(secure)
    delete_warehouse(secure,secure.warehouse_id)
    delete_warehouse(secure,secure.warehouse_id)
    assert outside.read_text() == 'untouched'
    assert not secure.db_path.exists()
    with pytest.raises(ConfigError):
        provision(secure)


def test_driver_missing_readonly_volume_and_key_loss_delete(secure, monkeypatch):
    from health_server import secure_storage
    def missing():
        raise ConfigError('SQLCipher driver unavailable')
    with monkeypatch.context() as patch:
        patch.setattr(secure_storage,'cipher_driver',missing)
        with pytest.raises(ConfigError):
            initialize_database(secure)
    secure.db_path.chmod(0o400)
    try:
        with pytest.raises(ConfigError):
            initialize_database(secure)
    finally:
        secure.db_path.chmod(0o600)
    delete_warehouse(dataclasses.replace(secure,db_key=''),secure.warehouse_id)
    assert not secure.db_path.exists()


def test_wal_crash_recovery_and_no_plaintext_pages(secure):
    import subprocess
    import sys
    values=dataclasses.asdict(secure)
    values['db_path']=str(secure.db_path);values['inbox_dir']=str(secure.inbox_dir)
    code="""
import json,sys,os
from health_server.config import HealthServerConfig
from health_server.database import connect
c=connect(HealthServerConfig(**json.load(sys.stdin)))
c.execute('PRAGMA journal_mode=WAL')
c.execute('PRAGMA wal_autocheckpoint=0')
c.execute('CREATE TABLE crash_probe(value TEXT)')
c.execute('INSERT INTO crash_probe VALUES (?)',('rw4-synthetic-health-marker',))
c.commit()
os._exit(0)
"""
    result=subprocess.run([sys.executable,'-c',code],input=json.dumps(values),text=True,capture_output=True)
    assert result.returncode==0
    wal=Path(str(secure.db_path)+'-wal')
    assert wal.is_file() and wal.stat().st_size>0
    assert b'rw4-synthetic-health-marker' not in wal.read_bytes()
    with connect(secure) as db:
        assert db.execute('SELECT value FROM crash_probe').fetchone()[0]=='rw4-synthetic-health-marker'
    assert not result.stdout and secure.db_key not in result.stderr


def test_ingest_rechecks_revocation_after_signature(secure):
    from health_server.ingest import IngestRepository
    # Minimal valid batch proves rejection before the ingestion transaction can claim it.
    fixture={'device_id':'synthetic-device','batch_id':str(uuid.uuid4()),'source':'healthkit',
             'sent_at':'2026-01-01T00:00:00Z','samples':[],'workouts':[],'sleep_segments':[]}
    revoke_device(secure,'synthetic-device')
    with pytest.raises(AuthenticationError):
        IngestRepository(secure).ingest_batch(fixture)
    with connect(secure) as db:
        assert db.execute('SELECT count(*) FROM ingest_batches').fetchone()[0]==0


def test_reenrollment_requires_new_key_and_preserves_revoked_token(secure):
    from health_server.secure_auth import enroll_device
    revoke_device(secure,'synthetic-device')
    with pytest.raises(AuthenticationError):
        enroll_device(secure,'synthetic-device')
    replacement=dataclasses.replace(secure,allowed_devices={'synthetic-device':secrets.token_hex(32)})
    enroll_device(replacement,'synthetic-device')
    PersistentReplayGuard(replacement).check_and_record('synthetic-device',1000,'c'*64,1000,300)
    with pytest.raises(AuthenticationError):
        PersistentReplayGuard(secure).check_and_record('synthetic-device',1001,'d'*64,1001,300)


def test_unkeyed_cipher_driver_cannot_acknowledge_plaintext_inbox(tmp_path):
    from health_server.database import ROOT
    from health_server.ingest import IngestRepository
    from health_server.secure_storage import cipher_driver
    from health_server.summary import SummaryRepository

    batch = json.loads((ROOT / "fixtures/ingest_batch_sample.json").read_text())
    config = HealthServerConfig(tmp_path / "plain.db", "test", "plaintext", True,
                                {batch["device_id"]: "synthetic-secret"}, inbox_dir=tmp_path / "inbox")
    initialize_database(config)
    accepted = IngestRepository(config).ingest_batch(batch)
    with closing(cipher_driver().connect(str(config.db_path))) as db:
        SummaryRepository(config.db_path, config.inbox_dir, connection=db).build_context()
        pending, = db.execute("SELECT pending_dates_json FROM summary_refresh").fetchone()
        assert json.loads(pending) == accepted.affected_dates
    assert not config.inbox_dir.exists()


@pytest.mark.parametrize("use_path", [False, True], ids=["config", "path"])
def test_borrowed_cipher_connection_never_exports_pending_history(secure, use_path):
    from health_server.database import ROOT
    from health_server.ingest import IngestRepository
    from health_server.summary import SummaryRepository

    batch = json.loads((ROOT / "fixtures/ingest_batch_sample.json").read_text())
    first = batch["samples"][0]
    last = dict(first, external_uuid="latest", start_time="2026-07-09T09:00:00+08:00",
                end_time="2026-07-09T10:00:00+08:00")
    batch.update(device_id="synthetic-device", samples=[first, last], workouts=[], sleep_segments=[])
    IngestRepository(secure).ingest_batch(batch)
    with connect(secure) as db:
        repo = SummaryRepository(secure.db_path if use_path else secure, secure.inbox_dir, connection=db)
        assert repo.build_context()["daily_metrics"][0]["date"] == "2026-07-09"
        assert not db.in_transaction
        assert db.execute("SELECT pending_dates_json FROM summary_refresh").fetchone() == ("[]",)
        assert db.execute("SELECT 1 FROM health_daily_summary WHERE local_date='2026-06-22'").fetchone()
    assert not any(secure.inbox_dir.rglob("*"))


def test_secure_private_reader_revocation_and_fail_closed_readiness(secure, monkeypatch):
    import time
    from fastapi.testclient import TestClient
    from health_server.cloud_apps import RailwayApps
    from health_server.secure_auth import digest
    from health_server.ingest import IngestRepository
    from health_server.summary import SummaryRepository
    from health_server.database import ROOT
    reader=secrets.token_hex(32)
    monkeypatch.setenv('RW3_READER_SHA256',digest(reader))
    monkeypatch.setenv('RW3_READER_EXPIRES_AT',str(int(time.time())+300))
    fixture=json.loads((ROOT/'fixtures/ingest_batch_sample.json').read_text())
    fixture['device_id']='synthetic-device'
    result=IngestRepository(secure).ingest_batch(fixture)
    SummaryRepository(secure,secure.inbox_dir).rebuild_after_ingest(result.affected_dates)
    apps=RailwayApps(secure,lambda:True)
    with TestClient(apps.private) as private, TestClient(apps.public) as public:
        for accept in ['application/json','text/markdown']:
            assert private.get('/api/v1/integrations/summary',headers={
                'Authorization':'Bearer '+reader,'Accept':accept}).status_code==200
        assert not any(secure.inbox_dir.rglob('*'))
        assert public.get('/api/v1/integrations/summary').status_code==404
        revoke_credential(secure,reader)
        assert private.get('/api/v1/integrations/summary',headers={'Authorization':'Bearer '+reader}).status_code==401
        secure.db_path.unlink()
        assert public.get('/healthz').status_code==503
        assert not secure.db_path.exists()


def test_real_30_second_timeout_retains_encrypted_ingest_slots(secure, monkeypatch):
    import asyncio
    import threading
    import time
    import httpx
    from health_server.cloud_apps import RailwayApps
    from health_server.ingest import IngestRepository
    from health_server.security import sign_request
    from health_server.public_admission import RESPONSE_SECONDS
    assert RESPONSE_SECONDS == 30
    release=threading.Event()
    original=IngestRepository.ingest_batch
    def hold(repo,payload):
        result=original(repo,payload)
        if not release.wait(40):
            raise RuntimeError('test release timeout')
        return result
    monkeypatch.setattr(IngestRepository,'ingest_batch',hold)
    apps=RailwayApps(secure,lambda:True)
    async def scenario():
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=apps.public),base_url='http://test') as client:
            async def upload():
                body=json.dumps({'device_id':'synthetic-device','batch_id':str(uuid.uuid4()),'source':'healthkit',
                    'sent_at':'2026-01-01T00:00:00Z','samples':[],'workouts':[],'sleep_segments':[]}).encode()
                target='/api/v1/mobile/ingest-batch';stamp=int(time.time())
                headers={'X-Device-Id':'synthetic-device','X-Timestamp':str(stamp),'X-Signature':sign_request(
                    secure.allowed_devices['synthetic-device'],'POST',target,stamp,body)}
                return await client.post(target,content=body,headers=headers)
            try:
                start=time.monotonic()
                responses=await asyncio.gather(*(upload() for _ in range(4)))
                assert time.monotonic()-start>=30
                assert [r.status_code for r in responses]==[503]*4
                assert apps.public.in_flight==4 and len(apps.public.pending)==4
                assert (await upload()).status_code==429
                assert (await client.get('/healthz')).status_code==200
            finally:
                release.set()
            for _ in range(100):
                if apps.public.in_flight==0 and not apps.public.pending:
                    break
                await asyncio.sleep(.05)
            assert apps.public.in_flight==0 and not apps.public.pending
            assert (await upload()).status_code==202
    asyncio.run(scenario())
    with connect(secure) as db:
        assert db.execute('SELECT count(*) FROM ingest_batches').fetchone()[0]==5


def test_environment_change_requires_explicit_device_enrollment(secure):
    from health_server.secure_auth import enroll_device
    changed=dataclasses.replace(secure,allowed_devices={'synthetic-device':secrets.token_hex(32)})
    initialize_database(changed)
    with pytest.raises(AuthenticationError):
        PersistentReplayGuard(changed).check_and_record('synthetic-device',1000,'a'*64,1000,300)
    # Revocation must target the enrolled key even if operator config was already edited.
    revoke_device(changed,'synthetic-device')
    enroll_device(changed,'synthetic-device')
    with pytest.raises(AuthenticationError):
        enroll_device(secure,'synthetic-device')


def test_dispatch_token_revocation_survives_new_apps(secure,monkeypatch):
    import time
    from fastapi.testclient import TestClient
    from health_server.secure_auth import digest
    from health_server.cloud_apps import RailwayApps
    token=secrets.token_hex(32)
    monkeypatch.setenv('RW3_READER_SHA256',digest(secrets.token_hex(32)))
    monkeypatch.setenv('RW3_READER_EXPIRES_AT',str(int(time.time())+300))
    monkeypatch.setenv('RW3_DISPATCH_SHA256',digest(token))
    headers={'Authorization':'Bearer '+token}
    route='/api/v1/integrations/deliveries/claim'
    with TestClient(RailwayApps(secure,lambda:True).private) as client:
        assert client.post(route,headers=headers).status_code==204
        revoke_credential(secure,token)
        assert client.post(route,headers=headers).status_code==401
    with TestClient(RailwayApps(secure,lambda:True).private) as client:
        assert client.post(route,headers=headers).status_code==401
