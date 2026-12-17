"""Synthetic ciphertext queue. FULL/WAL transactions own A1, leases, TTL and A2."""
from contextlib import contextmanager
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import time
import uuid
from collections import deque
from threading import Lock

from cryptography.exceptions import InvalidSignature
from cryptography.hazmat.primitives.asymmetric import ed25519

from .relay_config import (FAMILY_RELAY_PROFILE, Credential, RelayConfigError, pairing_mapping,
                           parse_pairing, sync_only_mapping)
from .relay_crypto import (ADMIN_COMMON, ADMIN_ENROLL, RELAY_ADMIN_DOMAIN, RELAY_ADMIN_PROTOCOL,
                           MAX_RESULT, RESULT_TTL, Pairing, ProtocolError, RECEIPT_DOMAIN,
                           RECEIPT_FIELDS, b64, canonical, decode_canonical, decode_object, unb64, validate_signing_public,
                           valid_uuid, verify_envelope, verify_result)

TTL=72*3600
RETENTION=30*86400
LEASE=120
MAX_ACTIVE_BYTES=100*1024*1024
MAX_ACTIVE_COUNT=1000
MAX_RECORDS=10000
MIN_FREE=32*1024*1024
MAX_RESULT_COUNT = 256
MAX_RESULT_BYTES = 2 * 1024 * 1024
BASE_TABLES = {'identity', 'pairings', 'credentials', 'nonces', 'envelopes', 'audit'}
ADMIN_REVOKED_EPOCHS = 'admin_revoked_epochs'
ADMIN_TABLES = {'admin_binding', 'admin_requests', 'admin_upload_secrets', ADMIN_REVOKED_EPOCHS}
SCHEMA='''
CREATE TABLE identity(singleton INTEGER PRIMARY KEY CHECK(singleton=1),version INTEGER NOT NULL,warehouse_id TEXT NOT NULL,volume_id TEXT NOT NULL);
CREATE TABLE pairings(device_id TEXT,epoch TEXT,body BLOB NOT NULL,revoked INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(device_id,epoch));
CREATE TABLE credentials(principal_id TEXT,key_id TEXT,binding BLOB NOT NULL,revoked INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(principal_id,key_id));
CREATE TABLE nonces(principal_id TEXT,key_id TEXT,nonce TEXT,rate_scope TEXT NOT NULL,accepted_at INTEGER NOT NULL,PRIMARY KEY(principal_id,key_id,nonce));
CREATE INDEX nonce_time ON nonces(accepted_at);
CREATE TABLE envelopes(id TEXT PRIMARY KEY,device_id TEXT NOT NULL,epoch TEXT NOT NULL,header BLOB NOT NULL,hash TEXT NOT NULL,envelope BLOB,state TEXT NOT NULL CHECK(state IN ('queued','leased','quarantined','committed','expired')),accepted_at INTEGER NOT NULL,expires_at INTEGER NOT NULL,terminal_at INTEGER,lease_id TEXT UNIQUE,lease_until INTEGER,attempts INTEGER NOT NULL DEFAULT 0,available_at INTEGER NOT NULL,receipt BLOB);
CREATE INDEX queue_state ON envelopes(state,available_at,accepted_at);
CREATE TABLE audit(id INTEGER PRIMARY KEY,action TEXT NOT NULL,principal_id TEXT,key_id TEXT,device_id TEXT,epoch TEXT,at INTEGER NOT NULL);
'''

DAILY_SCHEMA = """
CREATE TABLE IF NOT EXISTS daily_grants(
    grant_id TEXT PRIMARY KEY, device_id TEXT NOT NULL, pairing_epoch TEXT NOT NULL,
    policy_version INTEGER NOT NULL, revoked INTEGER NOT NULL DEFAULT 0,
    daily_signing_public BLOB, daily_signing_key_id TEXT, daily_recipient_key_id TEXT,
    current_rev INTEGER NOT NULL DEFAULT 0, current_hash TEXT, current_exp INTEGER NOT NULL DEFAULT 0,
    current_body BLOB, history_rev INTEGER NOT NULL DEFAULT 0, history_hash TEXT,
    history_exp INTEGER NOT NULL DEFAULT 0, history_body BLOB
)
"""

RESULT_SCHEMA = '''
CREATE TABLE results(
    envelope_id TEXT PRIMARY KEY REFERENCES envelopes(id) ON DELETE CASCADE,
    expires_at INTEGER NOT NULL,
    body_sha256 TEXT NOT NULL,
    body BLOB CHECK(body IS NULL OR length(body) BETWEEN 1 AND 8192)
);
CREATE INDEX results_expiry ON results(expires_at);
'''


ADMIN_REVOKED_EPOCH_SCHEMA = """
CREATE TABLE IF NOT EXISTS admin_revoked_epochs(
    device_id TEXT NOT NULL, epoch TEXT NOT NULL, revoked_at INTEGER NOT NULL,
    PRIMARY KEY(device_id, epoch)
)
"""

ADMIN_SCHEMA = f"""
CREATE TABLE admin_binding(singleton INTEGER PRIMARY KEY CHECK(singleton=1), body BLOB NOT NULL);
CREATE TABLE admin_requests(request_id TEXT PRIMARY KEY, digest TEXT NOT NULL, status_code INTEGER NOT NULL);
CREATE TABLE admin_upload_secrets(
    principal_id TEXT NOT NULL, key_id TEXT NOT NULL, secret BLOB NOT NULL,
    PRIMARY KEY(principal_id,key_id),
    FOREIGN KEY(principal_id,key_id) REFERENCES credentials(principal_id,key_id)
);
{ADMIN_REVOKED_EPOCH_SCHEMA.strip()};
"""


MAILBOX_TABLE = 'pairing_mailboxes'
MAILBOX_SCHEMA = """
CREATE TABLE IF NOT EXISTS pairing_mailboxes(
    mailbox_id TEXT PRIMARY KEY, submit_token_sha256 TEXT NOT NULL,
    expires_at INTEGER NOT NULL, state TEXT NOT NULL CHECK(state IN ('waiting_device','responded','completed')),
    response_sha256 TEXT, sealed_response TEXT, device_id TEXT, pairing_epoch TEXT,
    admin_key_id TEXT, activation_signature TEXT, created_at INTEGER NOT NULL
)
"""
MAILBOX_ACTIVATION = ('device_id','pairing_epoch','response_sha256','admin_key_id','activation_signature')
MAILBOX_READ = ('mailbox_id','expires_at','response_sha256','sealed_response')
MAILBOX_ADMIN_FIELDS = {
    'status': set(),
    'create_mailbox': {'mailbox_id','submit_token_sha256','expires_at'},
    'read_mailbox': {'mailbox_id'},
    'complete_mailbox': {'mailbox_id', *MAILBOX_ACTIVATION},
}


def daily_initialized(db):
    # The preceding family release requires an exact set of tables on launch.
    return db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='daily_grants'").fetchone() is not None


def mailbox_digest(value):
    if not isinstance(value,str) or not re.fullmatch('[0-9a-f]{64}',value):
        raise RelayError(400)
    return value


def admin_binding(config):
    return canonical({'admin_key_id':config.admin_key_id,'admin_public_key':b64(config.admin_public_key)}
        | {k:(b64(v) if isinstance(v,bytes) else v) for k,v in config.warehouse_public.items()})


class RelayError(Exception):
    def __init__(self,status):
        super().__init__('relay request rejected')
        self.status=status


class AdminPairingNotFound(RelayError):
    """An authenticated revoke found no pairing at the requested epoch."""

    def __init__(self,request_id,device_id,pairing_epoch):
        super().__init__(404)
        self.body=dict(protocol=RELAY_ADMIN_PROTOCOL,error='unknown_epoch',request_id=request_id,
                       device_id=device_id,pairing_epoch=pairing_epoch)


class RelayQueue:
    def __init__(self,config,*,clock=time.time,free_bytes=None):
        self.config=config
        self.root=config.root
        self.db_path=self.root/'queue.db'
        self.clock=clock
        self.free_bytes=free_bytes or (lambda:shutil.disk_usage(self.root).free)
        self.mailbox_rate_lock=Lock()
        self.mailbox_requests={'respond':deque(),'poll':deque()}
        self._check_volume()
        with self.transaction() as db:
            if db.execute('PRAGMA quick_check').fetchone()[0]!='ok':raise RelayConfigError('invalid relay database')
            tables={r[0] for r in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            expected_tables = BASE_TABLES.copy()
            if config.results_enabled or (config.family and 'results' in tables):
                expected_tables.add('results')
            if config.admin_key_id:
                expected_tables.update(ADMIN_TABLES)
            if config.family and MAILBOX_TABLE in tables:
                expected_tables.add(MAILBOX_TABLE)
            if config.family and 'daily_grants' in tables:
                expected_tables.add('daily_grants')
            legacy_admin_schema=config.admin_key_id and tables==expected_tables-{ADMIN_REVOKED_EPOCHS}
            identity=db.execute('SELECT version,warehouse_id,volume_id FROM identity WHERE singleton=1').fetchone()
            if identity is None or tuple(identity)[1:]!=(config.warehouse_id,config.volume_id):
                raise RelayConfigError('relay volume identity mismatch')
            if config.family and ((identity[0]==1 and tables==BASE_TABLES)
                                  or (identity[0]==3 and tables==BASE_TABLES|{'results'})):
                self._upgrade_family(db)
            elif identity[0]!=config.version:
                raise RelayConfigError('relay volume identity mismatch')
            elif tables!=expected_tables and not legacy_admin_schema:
                raise RelayConfigError('invalid relay schema')
            if config.admin_key_id:
                binding=db.execute('SELECT body FROM admin_binding WHERE singleton=1').fetchone()
                if binding is None or binding[0]!=admin_binding(config):
                    raise RelayConfigError('relay admin binding mismatch')
                if legacy_admin_schema:
                    db.execute(ADMIN_REVOKED_EPOCH_SCHEMA)
                    # Older builds retained the verified 404 in audit. Keep
                    # those absent epochs fenced even without a Mac retry.
                    db.execute('INSERT OR IGNORE INTO admin_revoked_epochs(device_id,epoch,revoked_at) '
                               'SELECT a.device_id,a.epoch,MIN(a.at) FROM audit a '
                               "WHERE a.action='admin.revoke.404' AND a.key_id=? AND a.device_id IS NOT NULL AND a.epoch IS NOT NULL "
                               'AND NOT EXISTS (SELECT 1 FROM pairings p WHERE p.device_id=a.device_id AND p.epoch=a.epoch) '
                               'GROUP BY a.device_id,a.epoch',(config.admin_key_id,))
            if config.family:
                db.execute(MAILBOX_SCHEMA)
            if not config.synthetic_only and not config.admin_key_id:
                pairing = config.pairings[0]
                bound = db.execute('SELECT device_id,epoch,body FROM pairings').fetchall()
                expected = (pairing.device_id,pairing.pairing_epoch,canonical(pairing_mapping(pairing)))
                if bound and [tuple(row) for row in bound] != [expected]:
                    raise RelayConfigError('personal relay volume pairing binding mismatch')
            for p in config.pairings:
                body=canonical(pairing_mapping(p))
                old=db.execute('SELECT body FROM pairings WHERE device_id=? AND epoch=?',(p.device_id,p.pairing_epoch)).fetchone()
                if old is not None and old[0]!=body:raise RelayConfigError('pairing binding changed')
                if config.admin_key_id and db.execute(
                    'SELECT 1 FROM admin_revoked_epochs WHERE device_id=? AND epoch=?',(p.device_id,p.pairing_epoch),
                ).fetchone():
                    raise RelayConfigError('revoked relay epoch binding')
                if config.admin_key_id and old is None and db.execute(
                    'SELECT 1 FROM pairings WHERE device_id=? AND revoked=0',(p.device_id,),
                ).fetchone():
                    raise RelayConfigError('active relay device binding conflict')
                db.execute('INSERT OR IGNORE INTO pairings(device_id,epoch,body) VALUES (?,?,?)',(p.device_id,p.pairing_epoch,body))
            historical=[json.loads(row[0]) for row in db.execute('SELECT binding FROM credentials')]
            for c in config.credentials:
                if any(item['secret_digest']==c.binding['secret_digest'] and
                       (item['principal_id'],item['key_id'])!=(c.principal_id,c.key_id) for item in historical):
                    raise RelayConfigError('historical credential secret cannot be reused')
                body=canonical(c.binding)
                old=db.execute('SELECT binding FROM credentials WHERE principal_id=? AND key_id=?',(c.principal_id,c.key_id)).fetchone()
                if old is not None and old[0]!=body:raise RelayConfigError('credential binding changed')
                db.execute('INSERT OR IGNORE INTO credentials(principal_id,key_id,binding) VALUES (?,?,?)',(c.principal_id,c.key_id,body))

    def _upgrade_family(self,db):
        cfg=self.config
        bindings={(p.device_id,p.pairing_epoch):pairing_mapping(p) for p in cfg.pairings}
        active=set()
        for device,epoch,body,revoked in db.execute('SELECT device_id,epoch,body,revoked FROM pairings').fetchall():
            pairing=parse_pairing(decode_canonical(body))
            identity=(device,epoch)
            normalized=sync_only_mapping(pairing)
            configured=bindings.get(identity)
            if ((pairing.device_id,pairing.pairing_epoch)!=identity or pairing.warehouse_id!=cfg.warehouse_id
                    or (not revoked and configured is None)
                    or (configured is not None and normalized!=configured)):
                raise RelayConfigError('legacy relay pairing binding mismatch')
            if not revoked:
                if device in active:
                    raise RelayConfigError('active relay device binding conflict')
                active.add(device)
            if configured is not None and pairing.supports_results:
                db.execute('UPDATE pairings SET body=? WHERE device_id=? AND epoch=?',
                           (canonical(normalized),device,epoch))
        # Legacy secrets are supplied by the environment. Preserve active
        # credentials as usable bindings, as well as every historical row.
        credentials={(c.principal_id,c.key_id):canonical(c.binding) for c in cfg.credentials}
        for principal,key_id,body in db.execute('SELECT principal_id,key_id,binding FROM credentials WHERE revoked=0'):
            if credentials.get((principal,key_id))!=body:
                raise RelayConfigError('legacy relay credential binding missing or changed')
        # executescript() would implicitly commit the caller's transaction.
        for statement in ADMIN_SCHEMA.strip().rstrip(';').split(';'):
            db.execute(statement)
        db.execute(MAILBOX_SCHEMA)
        db.execute('INSERT INTO admin_binding VALUES (1,?)',(admin_binding(cfg),))
        db.execute('UPDATE identity SET version=? WHERE singleton=1',(cfg.version,))
        db.execute('INSERT INTO audit(action,at) VALUES (?,?)',('family_upgraded',int(self.clock())))

    @classmethod
    def initialize(cls,config):
        root=config.root
        if root.is_symlink():raise RelayConfigError('invalid relay volume')
        root.mkdir(mode=0o700,parents=True,exist_ok=True)
        if any(root.iterdir()):raise RelayConfigError('relay initialization requires an empty volume')
        root.chmod(0o700)
        marker=root/'.initializing'
        # The marker remains on any failure, and startup never repairs it automatically.
        with marker.open('x') as file:
            file.write(config.volume_id);file.flush();os.fsync(file.fileno())
        path=root/'queue.db'
        fd=os.open(path,os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600);os.close(fd)
        db=sqlite3.connect(path)
        try:
            db.execute('PRAGMA journal_mode=WAL');db.execute('PRAGMA synchronous=FULL')
            db.executescript(SCHEMA)
            if config.results_enabled:
                db.executescript(RESULT_SCHEMA)
            if config.admin_key_id:
                db.executescript(ADMIN_SCHEMA)
                db.execute('INSERT INTO admin_binding VALUES (1,?)',(admin_binding(config),))
            if config.family:
                db.execute(MAILBOX_SCHEMA)
            version = config.version
            db.execute('INSERT INTO identity VALUES (1,?,?,?)',(version,config.warehouse_id,config.volume_id))
            db.commit();db.execute('PRAGMA wal_checkpoint(TRUNCATE)')
        finally:db.close()
        lock_fd=os.open(root/'.runtime.lock',os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600)
        os.fsync(lock_fd);os.close(lock_fd)
        marker.unlink()
        fd=os.open(root,os.O_RDONLY)
        try:os.fsync(fd)
        finally:os.close(fd)

    def _check_volume(self):
        if (not self.root.is_dir() or self.root.is_symlink() or (self.root/'.initializing').exists()
                or not self.db_path.is_file() or any(p.is_symlink() for p in self.root.iterdir())):
            raise RelayConfigError('uninitialized or invalid relay volume')
        if any(p.stat().st_uid!=os.geteuid() or p.stat().st_mode & 0o077 for p in (self.root,self.db_path)):
            raise RelayConfigError('private relay volume permissions required')

    @contextmanager
    def transaction(self,*,write=True):
        self._check_volume()
        db=sqlite3.connect(f'{self.db_path.resolve().as_uri()}?mode=rw',uri=True,timeout=10,isolation_level=None)
        db.row_factory=sqlite3.Row
        try:
            if db.execute('PRAGMA journal_mode').fetchone()[0]!='wal':raise RelayConfigError('WAL required')
            db.execute('PRAGMA foreign_keys=ON')
            db.execute('PRAGMA synchronous=FULL')
            db.execute('BEGIN IMMEDIATE' if write else 'BEGIN')
            yield db
            db.commit()
        except BaseException:
            db.rollback();raise
        finally:db.close()

    def _pairing(self,db,device,epoch):
        row=db.execute('SELECT body,revoked FROM pairings WHERE device_id=? AND epoch=?',(device,epoch)).fetchone()
        if row is None or row['revoked']:raise RelayError(401)
        return parse_pairing(json.loads(row['body']))

    def _authorize(self,db,c,role):
        if c.role!=role or c.warehouse_id!=self.config.warehouse_id:raise RelayError(401)
        row=db.execute('SELECT binding,revoked FROM credentials WHERE principal_id=? AND key_id=?',(c.principal_id,c.key_id)).fetchone()
        if row is None or row['revoked'] or row['binding']!=canonical(c.binding):raise RelayError(401)
        if c.role=='upload':self._pairing(db,c.device_id,c.pairing_epoch)

    def authenticate(self,headers,method,path,body,role):
        names=[b'x-relay-principal-id',b'x-relay-key-id',b'x-relay-timestamp',b'x-relay-nonce',b'x-relay-signature']
        try:
            if any(sum(k.lower()==n for k,_ in headers)!=1 for n in names):raise ValueError()
            values={k.lower():v.decode('ascii') for k,v in headers if k.lower() in names}
            principal,key_id,stamp,nonce,signature=[values[n] for n in names]
            valid_uuid(principal);valid_uuid(key_id);valid_uuid(nonce)
            if not re.fullmatch(r'[1-9][0-9]{0,11}',stamp):raise ValueError()
            now=int(self.clock())
            if abs(now-int(stamp))>300:raise ValueError()
            message='\n'.join(['OHA-RELAY-HTTP-v1',method,path.decode('ascii'),principal,key_id,stamp,nonce,hashlib.sha256(body).hexdigest()]).encode()
            incoming=unb64(signature,32)
        except (ValueError,UnicodeError,StopIteration,KeyError):raise RelayError(401) from None
        with self.transaction() as db:
            c=next((c for c in self.config.credentials if (c.principal_id,c.key_id)==(principal,key_id)),None)
            if c is None and role=='upload' and self.config.admin_key_id:
                dynamic=db.execute('SELECT c.binding,s.secret FROM credentials c JOIN admin_upload_secrets s '
                                   'USING(principal_id,key_id) WHERE c.principal_id=? AND c.key_id=? AND c.revoked=0',
                                   (principal,key_id)).fetchone()
                if dynamic:
                    binding=json.loads(dynamic[0])
                    c=Credential(**{k:v for k,v in binding.items() if k!='secret_digest'},secret=dynamic[1])
            if c is None or not hmac.compare_digest(incoming,hmac.digest(c.secret,message,'sha256')):
                raise RelayError(401)
            self._authorize(db,c,role)
            now=int(self.clock())
            if abs(now-int(stamp))>300:raise RelayError(401)
            rate_scope=role+':'+(c.device_id if role=='upload' else c.warehouse_id)
            db.execute('DELETE FROM nonces WHERE accepted_at<?',(now-600,))
            if db.execute('SELECT 1 FROM nonces WHERE principal_id=? AND key_id=? AND nonce=?',(principal,key_id,nonce)).fetchone():raise RelayError(409)
            count=db.execute('SELECT count(*) FROM nonces WHERE rate_scope=? AND accepted_at>?',(rate_scope,now-60)).fetchone()[0]
            if count >= (60 if role=='upload' else 120):raise RelayError(429)
            db.execute('INSERT INTO nonces VALUES (?,?,?,?,?)',(principal,key_id,nonce,rate_scope,now))
        return c

    @staticmethod
    def _auth_header(headers,name):
        values=[v for k,v in headers if k.lower()==name]
        if len(values)!=1:
            raise RelayError(401)
        try:
            return values[0].decode('ascii')
        except UnicodeError:
            raise RelayError(401) from None

    def _admin_command(self,headers,raw,action,fields,limit,*,protocol=RELAY_ADMIN_PROTOCOL,domain=RELAY_ADMIN_DOMAIN):
        cfg=self.config
        obj=decode_object(raw,limit)
        if (set(obj)!=fields or obj['protocol']!=protocol
                or obj['action']!=action or type(obj['issued_at']) is not int
                or abs(int(self.clock())-obj['issued_at'])>300):
            raise RelayError(400)
        for field in ('request_id','nonce','warehouse_id'):
            valid_uuid(obj[field])
        try:
            if (self._auth_header(headers,b'x-oha-admin-key-id')!=cfg.admin_key_id
                    or obj['warehouse_id']!=cfg.warehouse_id):
                raise RelayError(401)
            signature=unb64(self._auth_header(headers,b'x-oha-admin-signature'),64)
            ed25519.Ed25519PublicKey.from_public_bytes(cfg.admin_public_key).verify(
                signature,domain+canonical(obj))
        except (ValueError,InvalidSignature):
            raise RelayError(401) from None
        return obj

    def manage_pairing(self, headers, raw, action):
        cfg=self.config
        extras=ADMIN_ENROLL if action=='enroll' else set()
        obj=self._admin_command(headers,raw,action,ADMIN_COMMON|extras,8192)
        for field in ('device_id','pairing_epoch'):
            valid_uuid(obj[field])
        if action=='enroll':
            for field in ('device_signing_key_id','upload_principal_id','upload_key_id'):
                valid_uuid(obj[field])
            device_public=unb64(obj['device_signing_public'],32)
            validate_signing_public(device_public)
            secret=unb64(obj['upload_secret'],32)
        request=obj['request_id'];device=obj['device_id'];epoch=obj['pairing_epoch']
        digest=hashlib.sha256(canonical({k:v for k,v in obj.items() if k not in ('nonce','issued_at')})).hexdigest()
        with self.transaction() as db:
            now=int(self.clock())
            if abs(now-obj['issued_at'])>300:
                raise RelayError(400)
            db.execute('DELETE FROM nonces WHERE accepted_at<?',(now-600,))
            nonce_key=(cfg.warehouse_id,cfg.admin_key_id,obj['nonce'])
            if db.execute('SELECT 1 FROM nonces WHERE principal_id=? AND key_id=? AND nonce=?',nonce_key).fetchone():
                raise RelayError(409)
            db.execute('INSERT INTO nonces VALUES (?,?,?,?,?)',(*nonce_key,'admin',now))
            prior=db.execute('SELECT digest,status_code FROM admin_requests WHERE request_id=?',(request,)).fetchone()
            row=db.execute('SELECT body,revoked FROM pairings WHERE device_id=? AND epoch=?',(device,epoch)).fetchone()
            code=200
            if action=='enroll' and db.execute('SELECT 1 FROM admin_revoked_epochs WHERE device_id=? AND epoch=?',
                                               (device,epoch)).fetchone():
                code=409
            elif prior:
                if prior[0]!=digest:
                    code=409
                elif prior[1]>=400:
                    code=prior[1]
            elif action=='revoke':
                if row is None:
                    code=404
                else:
                    self._revoke_pairing(db,device,epoch)
            else:
                p=Pairing(warehouse_id=cfg.warehouse_id,device_id=device,pairing_epoch=epoch,
                          device_signing_key_id=obj['device_signing_key_id'],device_public=device_public,
                          **cfg.warehouse_public)
                p.validate()
                c=Credential(obj['upload_principal_id'],obj['upload_key_id'],'upload',cfg.warehouse_id,secret,device,epoch)
                bindings=[json.loads(r[0]) for r in db.execute('SELECT binding FROM credentials')]
                clash=any(c.binding['secret_digest']==b['secret_digest'] or
                          (c.principal_id,c.key_id)==(b['principal_id'],b['key_id']) for b in bindings)
                if row or clash or db.execute('SELECT 1 FROM pairings WHERE device_id=? AND revoked=0',(device,)).fetchone():
                    code=409
                else:
                    db.execute('INSERT INTO pairings(device_id,epoch,body) VALUES (?,?,?)',
                               (device,epoch,canonical(pairing_mapping(p))))
                    db.execute('INSERT INTO credentials(principal_id,key_id,binding) VALUES (?,?,?)',
                               (c.principal_id,c.key_id,canonical(c.binding)))
                    db.execute('INSERT INTO admin_upload_secrets VALUES (?,?,?)',(c.principal_id,c.key_id,secret))
                    code=201
            if code==404 and action=='revoke' and row is None:
                db.execute('INSERT OR IGNORE INTO admin_revoked_epochs(device_id,epoch,revoked_at) VALUES (?,?,?)',
                           (device,epoch,now))
            if prior is None:
                db.execute('INSERT INTO admin_requests VALUES (?,?,?)',(request,digest,code))
            db.execute('INSERT INTO audit(action,key_id,device_id,epoch,at) VALUES (?,?,?,?,?)',
                       ('admin.'+action+'.'+str(code),cfg.admin_key_id,device,epoch,now))
        if code==404 and action=='revoke' and row is None:
            raise AdminPairingNotFound(request,device,epoch)
        if code>=400:
            raise RelayError(code)
        return code,dict(request_id=request,device_id=device,pairing_epoch=epoch,
                         status='revoked' if action=='revoke' or (row and row['revoked']) else 'active')

    @staticmethod
    def _mailbox_row(db,mailbox,now):
        row=db.execute('SELECT * FROM pairing_mailboxes WHERE mailbox_id=? AND expires_at>?',
                       (mailbox,now)).fetchone()
        if row is None:
            raise RelayError(404)
        return row

    def manage_mailbox(self,headers,raw,action):
        cfg=self.config
        if not cfg.family:
            raise RelayError(404)
        fields=ADMIN_COMMON-{'device_id','pairing_epoch'}|MAILBOX_ADMIN_FIELDS[action]
        obj=self._admin_command(headers,raw,action,fields,4096)
        if action=='status':
            return dict(status='ok',warehouse_id=cfg.warehouse_id,
                        profile=FAMILY_RELAY_PROFILE,mailbox_supported=True)
        mailbox=valid_uuid(obj['mailbox_id'])
        if action=='read_mailbox':
            with self.transaction(write=False) as db:
                row=self._mailbox_row(db,mailbox,int(self.clock()))
                return dict(status=row['state'],**{field:row[field] for field in MAILBOX_READ})

        if action=='create_mailbox':
            mailbox_digest(obj['submit_token_sha256'])
            if type(obj['expires_at']) is not int:
                raise RelayError(400)
        else:
            for field in ('device_id','pairing_epoch','admin_key_id'):
                valid_uuid(obj[field])
            mailbox_digest(obj['response_sha256'])
            unb64(obj['activation_signature'],64)
            if obj['admin_key_id']!=cfg.admin_key_id:
                raise RelayError(401)

        request=obj['request_id']
        digest=hashlib.sha256(canonical({k:v for k,v in obj.items() if k not in ('nonce','issued_at')})).hexdigest()
        with self.transaction() as db:
            now=int(self.clock())
            if abs(now-obj['issued_at'])>300:
                raise RelayError(400)
            db.execute('DELETE FROM nonces WHERE accepted_at<?',(now-600,))
            nonce=(cfg.warehouse_id,cfg.admin_key_id,obj['nonce'])
            if db.execute('SELECT 1 FROM nonces WHERE principal_id=? AND key_id=? AND nonce=?',nonce).fetchone():
                raise RelayError(409)
            prior=db.execute('SELECT digest,status_code FROM admin_requests WHERE request_id=?',(request,)).fetchone()
            if prior is not None and tuple(prior)!=(digest,200):
                raise RelayError(409)
            if action=='create_mailbox':
                expires=obj['expires_at']
                if prior is not None:
                    self._mailbox_row(db,mailbox,now)
                else:
                    if not now<expires<=now+660:
                        raise RelayError(400)
                    db.execute('DELETE FROM pairing_mailboxes WHERE expires_at<=?',(now,))
                    if db.execute('SELECT 1 FROM pairing_mailboxes WHERE mailbox_id=?',(mailbox,)).fetchone():
                        raise RelayError(409)
                    if db.execute('SELECT COUNT(*) FROM pairing_mailboxes').fetchone()[0]>=16:
                        raise RelayError(429)
                    db.execute("INSERT INTO pairing_mailboxes(mailbox_id,submit_token_sha256,expires_at,state,created_at) "
                               "VALUES (?,?,?,'waiting_device',?)",(mailbox,obj['submit_token_sha256'],expires,now))
                result=dict(status='waiting_device',mailbox_id=mailbox,expires_at=expires)
            else:
                row=self._mailbox_row(db,mailbox,now)
                if row['response_sha256']!=obj['response_sha256'] or row['state']=='waiting_device':
                    raise RelayError(409)
                if row['state']=='completed':
                    if any(row[field]!=obj[field] for field in MAILBOX_ACTIVATION):
                        raise RelayError(409)
                else:
                    db.execute("UPDATE pairing_mailboxes SET state='completed',sealed_response=NULL,"
                               "device_id=?,pairing_epoch=?,admin_key_id=?,activation_signature=? WHERE mailbox_id=?",
                               (obj['device_id'],obj['pairing_epoch'],obj['admin_key_id'],obj['activation_signature'],mailbox))
                result=dict(status='completed')
            db.execute('INSERT INTO nonces(principal_id,key_id,nonce,rate_scope,accepted_at) VALUES (?,?,?,?,?)',
                       (*nonce,'mailbox_admin',now))
            if prior is None:
                db.execute('INSERT INTO admin_requests VALUES (?,?,200)',(request,digest))
            return result

    def phone_mailbox(self,headers,raw,action):
        if not self.config.family:
            raise RelayError(404)
        with self.mailbox_rate_lock:
            now=time.monotonic()
            window=self.mailbox_requests[action]
            while window and window[0]<=now-60:
                window.popleft()
            if len(window)>=(30 if action=='respond' else 60):
                raise RelayError(429)
            window.append(now)
        obj=decode_object(raw,4096)
        fields={'mailbox_id','response_sha256','sealed_response'} if action=='respond' else {'mailbox_id'}
        if set(obj)!=fields:
            raise RelayError(400)
        mailbox=valid_uuid(obj['mailbox_id'])
        if action=='respond':
            digest=mailbox_digest(obj['response_sha256'])
            if not 29<=len(unb64(obj['sealed_response']))<=2048:
                raise RelayError(400)
        try:
            token=unb64(self._auth_header(headers,b'x-oha-mailbox-token'),32)
        except ProtocolError:
            raise RelayError(401) from None
        with self.transaction(write=action=='respond') as db:
            row=self._mailbox_row(db,mailbox,int(self.clock()))
            if not hmac.compare_digest(hashlib.sha256(token).hexdigest(),row['submit_token_sha256']):
                raise RelayError(401)
            state=row['state']
            if action=='poll':
                activation={field:row[field] for field in MAILBOX_ACTIVATION} if state=='completed' else None
                return dict(status=state,mailbox_id=mailbox,expires_at=row['expires_at'],activation=activation)
            sealed=obj['sealed_response']
            if state=='waiting_device':
                db.execute("UPDATE pairing_mailboxes SET state='responded',response_sha256=?,sealed_response=? WHERE mailbox_id=?",
                           (digest,sealed,mailbox))
            elif row['response_sha256']!=digest or (state=='responded' and row['sealed_response']!=sealed):
                raise RelayError(409)
            return dict(status='responded')

    def _revoke_pairing(self,db,device,epoch):
        if self.config.family and daily_initialized(db):
            db.execute("""UPDATE daily_grants SET revoked=1,current_body=NULL,history_body=NULL
                          WHERE device_id=? AND pairing_epoch=?""",(device,epoch))
        db.execute('UPDATE pairings SET revoked=1 WHERE device_id=? AND epoch=?',(device,epoch))
        keys=[(r[0],r[1]) for r in db.execute(
            "SELECT principal_id,key_id FROM credentials WHERE json_extract(CAST(binding AS TEXT),'$.device_id')=? "
            "AND json_extract(CAST(binding AS TEXT),'$.pairing_epoch')=?",(device,epoch))]
        db.executemany('UPDATE credentials SET revoked=1 WHERE principal_id=? AND key_id=?',keys)
        if self.config.admin_key_id:
            db.executemany('DELETE FROM admin_upload_secrets WHERE principal_id=? AND key_id=?',keys)

    def revoke_credential(self,principal_id,key_id):
        valid_uuid(principal_id);valid_uuid(key_id)
        with self.transaction() as db:
            updated=db.execute('UPDATE credentials SET revoked=1 WHERE principal_id=? AND key_id=?',(principal_id,key_id)).rowcount
            if not updated:raise RelayError(404)
            db.execute('INSERT INTO audit(action,principal_id,key_id,at) VALUES (?,?,?,?)',('credential_revoked',principal_id,key_id,int(self.clock())))

    def revoke_device(self,device_id,epoch):
        valid_uuid(device_id);valid_uuid(epoch)
        with self.transaction() as db:
            updated=db.execute('UPDATE pairings SET revoked=1 WHERE device_id=? AND epoch=?',(device_id,epoch)).rowcount
            if not updated:raise RelayError(404)
            self._revoke_pairing(db,device_id,epoch)
            if self.config.results_enabled:
                db.execute('UPDATE results SET body=NULL WHERE body IS NOT NULL AND envelope_id IN '
                           '(SELECT id FROM envelopes WHERE device_id=? AND epoch=?)', (device_id, epoch))
            db.execute('INSERT INTO audit(action,device_id,epoch,at) VALUES (?,?,?,?)',('device_revoked',device_id,epoch,int(self.clock())))

    def _sweep(self,db,now):
        if self.config.family and daily_initialized(db):
            db.execute('UPDATE daily_grants SET current_body=NULL WHERE current_body IS NOT NULL AND current_exp<=?',(now,))
            db.execute('UPDATE daily_grants SET history_body=NULL WHERE history_body IS NOT NULL AND history_exp<=?',(now,))
        if self.config.family:
            db.execute('DELETE FROM pairing_mailboxes WHERE expires_at<=?',(now,))
        db.execute('DELETE FROM nonces WHERE accepted_at<?',(now-600,))
        db.execute("UPDATE envelopes SET state='expired',envelope=NULL,receipt=NULL,header=x'',terminal_at=expires_at,lease_id=NULL,lease_until=NULL WHERE state IN ('queued','leased','quarantined') AND expires_at<=?",(now,))
        db.execute("DELETE FROM envelopes WHERE state IN ('committed','expired') AND terminal_at<=?",(now-RETENTION,))
        if self.config.results_enabled:
            db.execute('UPDATE results SET body=NULL WHERE body IS NOT NULL AND expires_at<=?', (now,))
        # A timed-out claim is an unsuccessful delivery, even without a release.
        db.execute("UPDATE envelopes SET state=CASE WHEN attempts>=8 THEN 'quarantined' ELSE 'queued' END,lease_id=NULL,lease_until=NULL WHERE state='leased' AND lease_until<=?",(now,))

    def sweep(self):
        with self.transaction() as db:self._sweep(db,int(self.clock()))

    def _status(self, row, *, result_capability=False):
        value=dict(protocol='oha-relay-status-v1',envelope_id=row['id'],envelope_sha256=row['hash'],
                   status=row['state'],first_accepted_at=row['accepted_at'],expires_at=row['expires_at'])
        if row['state']=='committed':
            value['receipt']=json.loads(row['receipt'])
            if self.config.results_enabled and result_capability:
                value['receipt_expires_at'] = row['terminal_at'] + RETENTION
        return value

    @staticmethod
    def _owned(row,c):
        if row is None or (c.role=='upload' and (row['device_id'],row['epoch'])!=(c.device_id,c.pairing_epoch)):
            raise RelayError(404)
        return row

    def enqueue(self,c,raw):
        # Sweep commits even when a later admission/request is rejected.
        self.sweep()
        with self.transaction() as db:
            self._authorize(db,c,'upload')
            p=self._pairing(db,c.device_id,c.pairing_epoch)
            try:env=verify_envelope(raw,p)
            except ProtocolError:raise RelayError(401) from None
            now=int(self.clock());self._sweep(db,now)
            eid=env['header']['envelope_id'];digest=hashlib.sha256(raw).hexdigest()
            old=db.execute('SELECT * FROM envelopes WHERE id=?',(eid,)).fetchone()
            if old is not None:
                self._owned(old,c)
                if old['hash']!=digest:raise RelayError(409)
                if old['state']=='expired':raise RelayError(410)
                return (200 if old['state']=='committed' else 202),self._status(old, result_capability=p.supports_results)
            active,used=db.execute('SELECT count(*),coalesce(sum(length(envelope)),0) FROM envelopes WHERE envelope IS NOT NULL').fetchone()
            total=db.execute('SELECT count(*) FROM envelopes').fetchone()[0]
            if active>=MAX_ACTIVE_COUNT or used+len(raw)>MAX_ACTIVE_BYTES or total>=MAX_RECORDS:raise RelayError(429)
            if self.free_bytes()<MIN_FREE+2*(len(raw)+8192):raise RelayError(507)
            db.execute('INSERT INTO envelopes(id,device_id,epoch,header,hash,envelope,state,accepted_at,expires_at,available_at,receipt) VALUES (?,?,?,?,?,?,\'queued\',?,?,?,zeroblob(8192))',
                       (eid,c.device_id,c.pairing_epoch,canonical(env['header']),digest,raw,now,now+TTL,now))
            row=db.execute('SELECT * FROM envelopes WHERE id=?',(eid,)).fetchone()
            result=self._status(row)
        return 202,result

    def status(self,c,eid):
        valid_uuid(eid);self.sweep()
        with self.transaction() as db:
            self._authorize(db,c,'upload')
            self._sweep(db,int(self.clock()))
            row=self._owned(db.execute('SELECT * FROM envelopes WHERE id=?',(eid,)).fetchone(),c)
            if row['state']=='expired':raise RelayError(410)
            p = self._pairing(db, c.device_id, c.pairing_epoch)
            return self._status(row, result_capability=p.supports_results)

    def claim(self,c):
        with self.transaction() as db:
            now=int(self.clock())
            self._authorize(db,c,'consumer');self._sweep(db,now)
            if db.execute("SELECT 1 FROM envelopes WHERE state='leased'").fetchone():return None
            now=int(self.clock())
            scope = ''
            params = (now,now)
            if not self.config.synthetic_only and not self.config.admin_key_id:
                pairing = self.config.pairings[0]
                scope = ' AND e.device_id=? AND e.epoch=?'
                params += (pairing.device_id,pairing.pairing_epoch)
            row=db.execute("SELECT e.* FROM envelopes e JOIN pairings p ON p.device_id=e.device_id AND p.epoch=e.epoch WHERE e.state='queued' AND e.available_at<=? AND e.expires_at>? AND p.revoked=0"+scope+" ORDER BY e.accepted_at,e.rowid,e.id LIMIT 1",params).fetchone()
            if row is None:return None
            now=int(self.clock())
            if row['expires_at']<=now:
                self._sweep(db,now)
                return None
            lease=str(uuid.uuid4());until=min(now+LEASE,row['expires_at'])
            db.execute("UPDATE envelopes SET state='leased',lease_id=?,lease_until=?,attempts=attempts+1 WHERE id=?",(lease,until,row['id']))
            row=db.execute('SELECT * FROM envelopes WHERE id=?',(row['id'],)).fetchone()
            return self._status(row)|{'envelope':json.loads(row['envelope']),'lease_id':lease,'lease_until':until}

    def _verify_receipt(self,raw,row,p):
        try:
            obj=decode_canonical(raw,8192)
            if set(obj)!=RECEIPT_FIELDS|{'signature'}:raise ProtocolError()
            header=json.loads(row['header'])
            expected={k:header[k] for k in ('warehouse_id','device_id','pairing_epoch','batch_id','envelope_id')}
            expected.update(protocol='oha-relay-receipt-v1',status='durably_committed',envelope_sha256=row['hash'],receipt_key_id=p.receipt_key_id)
            if any(obj[k]!=v for k,v in expected.items()):raise ProtocolError()
            valid_uuid(obj['commit_id'])
            body={k:v for k,v in obj.items() if k!='signature'}
            ed25519.Ed25519PublicKey.from_public_bytes(p.receipt_public).verify(unb64(obj['signature'],64),RECEIPT_DOMAIN+canonical(body))
            return obj
        except Exception:raise RelayError(401) from None

    def submit_receipt(self,c,eid,lease_id,receipt):
        valid_uuid(eid);valid_uuid(lease_id);self.sweep()
        with self.transaction() as db:
            now=int(self.clock())
            self._authorize(db,c,'consumer')
            self._sweep(db,now)
            row=self._owned(db.execute('SELECT * FROM envelopes WHERE id=?',(eid,)).fetchone(),c)
            # Recheck time in the same write transaction as receipt commit.
            if row['state']=='expired' or (row['state']!='committed' and row['expires_at']<=now):raise RelayError(410)
            p=self._pairing(db,row['device_id'],row['epoch'])
            obj=self._verify_receipt(receipt,row,p)
            if row['state']=='committed':
                old=json.loads(row['receipt'])
                if {k:v for k,v in old.items() if k!='signature'}!={k:v for k,v in obj.items() if k!='signature'}:raise RelayError(409)
                return self._status(row, result_capability=p.supports_results)
            now=int(self.clock())
            if row['expires_at']<=now:raise RelayError(410)
            if row['state']!='leased' or row['lease_id']!=lease_id or row['lease_until']<=now:raise RelayError(409)
            db.execute("UPDATE envelopes SET state='committed',receipt=?,envelope=NULL,terminal_at=?,lease_id=NULL,lease_until=NULL WHERE id=?",(receipt,now,eid))
            return self._status(db.execute('SELECT * FROM envelopes WHERE id=?',(eid,)).fetchone(),
                                result_capability=p.supports_results)

    def _result_parent(self, db, credential, envelope_id):
        row = self._owned(db.execute('SELECT * FROM envelopes WHERE id=?', (envelope_id,)).fetchone(), credential)
        if row['state'] != 'committed':
            raise RelayError(404)
        pairing = self._pairing(db, row['device_id'], row['epoch'])
        if not pairing.supports_results or pairing not in self.config.pairings:
            raise RelayError(404)
        self._verify_receipt(row['receipt'], row, pairing)
        return row, pairing

    def publish_result(self, credential, envelope_id, raw):
        if not self.config.results_enabled:
            raise RelayError(404)
        valid_uuid(envelope_id)
        self.sweep()
        with self.transaction() as db:
            self._authorize(db, credential, 'consumer')
            parent, pairing = self._result_parent(db, credential, envelope_id)
            try:
                envelope = verify_result(raw, pairing)
            except ProtocolError:
                raise RelayError(401) from None
            header = envelope['header']
            if header['envelope_id'] != envelope_id:
                raise RelayError(404)
            expiry = header['expires_at']
            now = int(self.clock())
            if not now < expiry <= min(now + RESULT_TTL, parent['terminal_at'] + RETENTION):
                raise RelayError(404)
            existing = db.execute('SELECT expires_at,body_sha256,body FROM results WHERE envelope_id=?',
                                  (envelope_id,)).fetchone()
            digest = hashlib.sha256(raw).hexdigest()
            if existing is not None:
                if (existing['expires_at'] != expiry or existing['body_sha256'] != digest
                        or existing['body'] != raw):
                    raise RelayError(409)
                return
            count, size = db.execute('SELECT count(body), coalesce(sum(length(body)),0) FROM results').fetchone()
            if count >= MAX_RESULT_COUNT or size + len(raw) > MAX_RESULT_BYTES:
                raise RelayError(429)
            if self.free_bytes() < MIN_FREE + 2 * (MAX_RESULT + len(raw)):
                raise RelayError(507)
            db.execute('INSERT INTO results VALUES (?,?,?,?)', (envelope_id, expiry, digest, raw))

    def get_result(self, credential, envelope_id):
        if not self.config.results_enabled:
            raise RelayError(404)
        valid_uuid(envelope_id)
        self.sweep()
        with self.transaction() as db:
            self._authorize(db, credential, 'upload')
            parent, pairing = self._result_parent(db, credential, envelope_id)
            row = db.execute('SELECT expires_at,body_sha256,body FROM results WHERE envelope_id=?',
                             (envelope_id,)).fetchone()
            if row is None or row['body'] is None:
                raise RelayError(404)
            if hashlib.sha256(row['body']).hexdigest() != row['body_sha256']:
                raise RelayError(401)
            try:
                header = verify_result(row['body'], pairing)['header']
            except ProtocolError:
                raise RelayError(401) from None
            now = int(self.clock())
            if (header['envelope_id'] != envelope_id or header['expires_at'] != row['expires_at']
                    or not now < row['expires_at'] <= parent['terminal_at'] + RETENTION):
                raise RelayError(404)
            return row['body']

    def release(self,c,lease_id,reason):
        valid_uuid(lease_id)
        retry_reasons={'transient_storage','key_unavailable'}
        pending=bool(self.config.admin_key_id and reason=='pairing_pending')
        if reason not in retry_reasons|{'invalid_envelope','revoked_device','batch_conflict'} and not pending:
            raise RelayError(400)
        with self.transaction() as db:
            now=int(self.clock())
            self._authorize(db,c,'consumer');self._sweep(db,now)
            row=db.execute("SELECT * FROM envelopes WHERE state='leased' AND lease_id=?",(lease_id,)).fetchone()
            if row is None:raise RelayError(409)
            now=int(self.clock())
            if row['expires_at']<=now:raise RelayError(410)
            if row['lease_until']<=now:raise RelayError(409)
            quarantine=not pending and (reason not in retry_reasons or row['attempts']>=8)
            db.execute('UPDATE envelopes SET state=?,lease_id=NULL,lease_until=NULL,available_at=?,attempts=? WHERE id=?',
                       ('quarantined' if quarantine else 'queued',now+(300 if pending else min(300,2**row['attempts'])),
                        row['attempts']-int(pending),row['id']))
            return self._status(db.execute('SELECT * FROM envelopes WHERE id=?',(row['id'],)).fetchone())

    def retry_quarantined(self,eid):
        valid_uuid(eid)
        self.sweep()
        with self.transaction() as db:
            self._sweep(db,int(self.clock()))
            row=db.execute('SELECT * FROM envelopes WHERE id=?',(eid,)).fetchone()
            if row is None:raise RelayError(404)
            if row['state']=='expired':raise RelayError(410)
            if row['state']!='quarantined':raise RelayError(409)
            self._pairing(db,row['device_id'],row['epoch'])
            now=int(self.clock())
            if row['expires_at']<=now:raise RelayError(410)
            db.execute("UPDATE envelopes SET state='queued',attempts=0,available_at=? WHERE id=?",(now,eid))
            db.execute('INSERT INTO audit(action,device_id,epoch,at) VALUES (?,?,?,?)',('quarantine_retry',row['device_id'],row['epoch'],now))
