"""Single Mac owner: encrypted facts, deduplication, tasks and A2 recovery material."""
from contextlib import contextmanager
from dataclasses import dataclass
import hashlib
import hmac
import json
import os
from pathlib import Path
import sys
import threading
import time
import uuid

from cryptography.hazmat.primitives.asymmetric import ed25519,x25519

from .database import SCHEMA_PATH,ROOT,_ensure_schema_migrations,utc_now_iso
from .ingest import IngestRepository
from .mac_config import MacConfigError
from .mac_keys import KeyUnavailable
from .relay_config import pairing_mapping,parse_pairing
from .relay_crypto import (canonical,decode_canonical,open_envelope,verify_envelope,ProtocolError,
                           b64,RECEIPT_DOMAIN,valid_uuid)


class MacConflict(Exception):
    def __init__(self):super().__init__('local warehouse binding or state rejected')


class MacUnauthorized(MacConflict):pass


class LeaseExpired(Exception):pass


@dataclass
class IntakeAttempt:
    """Proof needed before releasing a lease on a failed intake."""

    no_existing_receipt: bool = False
    rolled_back: bool = False

    @property
    def can_release(self):
        return self.no_existing_receipt and self.rolled_back


def driver():
    if sys.platform!='darwin':raise MacConfigError('native Darwin warehouse required')
    try:from sqlcipher3 import dbapi2 as cipher
    except ImportError:raise MacConfigError('native SQLCipher unavailable') from None
    return cipher


def connect_cipher(path,key,*,create=False):
    if not isinstance(key,bytes) or len(key)!=32:raise KeyUnavailable()
    module=driver()
    db=module.connect(path if create else path.resolve().as_uri()+'?mode=rw',uri=not create,timeout=10,isolation_level=None)
    try:
        db.execute('PRAGMA key = "x\''+key.hex()+'\'"')
        if not db.execute('PRAGMA cipher_version').fetchone():raise MacConfigError('SQLCipher required')
        db.execute('PRAGMA cipher_memory_security=ON');db.execute('PRAGMA temp_store=MEMORY')
        db.execute('PRAGMA foreign_keys=ON');db.execute('PRAGMA synchronous=FULL')
        if db.execute('PRAGMA journal_mode=WAL').fetchone()[0]!='wal':raise MacConfigError('WAL required')
        return db
    except BaseException:db.close();raise


def audit(db,action,now,*,commit_id=None,personal=False):
    db.execute("INSERT INTO audit_log(id,actor,action,resource_type,resource_id,scope_json,metadata_json,created_at) VALUES (?,'mac-owner',?,?,?,'{}','{}',?)",
        (str(uuid.uuid4()),action,'relay-commit' if commit_id else ('personal-warehouse' if personal else 'synthetic-warehouse'),commit_id,str(now)))


class MacWarehouse:
    def __init__(self,config,keys,*,clock=time.time):
        self.config=config;self.keys=keys;self.clock=clock
        self.db_path=config.root/'warehouse.db';self.lock=threading.RLock();self.open_connections=0
        # Each operation opens and closes its own keyed connection. No session key
        # or decrypted database handle is cached across protected-data rejection.
        with self.transaction() as db:
            if config.results_enabled:
                scope = db.execute('SELECT pairing FROM rm3_result_scope WHERE singleton=1').fetchone()
                if len(config.pairings) != 1 or scope != (canonical(pairing_mapping(config.pairings[0])),):
                    raise MacConflict()
            recipient=x25519.X25519PrivateKey.from_private_bytes(keys.load('recipient',config.key_ids['recipient'])).public_key().public_bytes_raw()
            receipt=ed25519.Ed25519PrivateKey.from_private_bytes(keys.load('receipt',config.key_ids['receipt'])).public_key().public_bytes_raw()
            for p in config.pairings:
                if p.recipient_public!=recipient or p.receipt_public!=receipt:raise MacConflict()
                body=canonical(pairing_mapping(p))
                old=db.execute('SELECT body FROM rm3_pairings WHERE device_id=? AND epoch=?',(p.device_id,p.pairing_epoch)).fetchone()
                if old and old[0]!=body:raise MacConflict()
                db.execute('INSERT OR IGNORE INTO rm3_pairings(device_id,epoch,body) VALUES (?,?,?)',(p.device_id,p.pairing_epoch,body))
                db.execute("INSERT OR IGNORE INTO registered_devices(device_id,display_name,secret_ref,status,created_at) VALUES (?,?,'relay-public','active',?)",
                    (p.device_id,'synthetic relay device' if config.synthetic_only else 'personal relay device',utc_now_iso()))
            for purpose in ('consumer','worker'):
                key_id=config.key_ids[purpose]
                try:digest=hashlib.sha256(keys.load(purpose,key_id)).hexdigest()
                except KeyUnavailable:
                    if purpose=='worker':continue  # Intake is independent of analysis availability.
                    raise
                old=db.execute('SELECT digest FROM rm3_credentials WHERE purpose=? AND key_id=?',(purpose,key_id)).fetchone()
                conflict=(old and old[0]!=digest) or db.execute(
                    'SELECT 1 FROM rm3_credentials WHERE digest=? AND NOT(purpose=? AND key_id=?)',
                    (digest,purpose,key_id)).fetchone()
                if conflict:
                    if purpose=='worker':continue  # Retain the binding; worker auth rejects it.
                    raise MacConflict()
                db.execute('INSERT OR IGNORE INTO rm3_credentials(purpose,key_id,digest) VALUES (?,?,?)',(purpose,key_id,digest))

    @classmethod
    def initialize(cls,config,keys):
        root=config.root
        if root.is_symlink():raise MacConfigError('invalid warehouse directory')
        root.mkdir(mode=0o700,parents=True,exist_ok=True)
        if any(root.iterdir()):raise MacConfigError('initialization requires empty directory')
        root.chmod(0o700)
        key=keys.load('warehouse',config.key_ids['warehouse'])
        marker=root/'.initializing'
        with marker.open('x') as file:
            file.write(config.warehouse_id);file.flush();os.fsync(file.fileno())
        path=root/'warehouse.db'
        fd=os.open(path,os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600);os.close(fd)
        db=connect_cipher(path,key,create=True)
        try:
            db.executescript(SCHEMA_PATH.read_text())
            _ensure_schema_migrations(db)
            db.executescript((ROOT/'contracts/schema_rm3_mac.sql').read_text())
            if config.results_enabled:
                db.executescript((ROOT/'contracts/schema_rm3_results.sql').read_text())
            db.execute('BEGIN IMMEDIATE')
            db.execute('INSERT INTO rm3_identity VALUES (1,?,?,?)',
                       (2 if config.results_enabled else 1,config.warehouse_id,config.key_ids['warehouse']))
            if config.results_enabled:
                db.execute('INSERT INTO rm3_result_scope VALUES (1,?)',(canonical(pairing_mapping(config.pairings[0])),))
            db.commit();db.execute('PRAGMA wal_checkpoint(TRUNCATE)')
        finally:db.close()
        fd=os.open(root/'.runtime.lock',os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600);os.fsync(fd);os.close(fd)
        marker.unlink()
        fd=os.open(root,os.O_RDONLY)
        try:os.fsync(fd)
        finally:os.close(fd)

    def _check_files(self):
        root=self.config.root
        if (root.is_symlink() or not root.is_dir() or not self.db_path.is_file() or (root/'.initializing').exists()
                or any(p.is_symlink() for p in root.iterdir())):raise MacConfigError('invalid or uninitialized warehouse')
        if any(p.stat().st_uid!=os.getuid() or p.stat().st_mode&0o077 for p in (root,self.db_path)):
            raise MacConfigError('private warehouse permissions required')

    @contextmanager
    def transaction(self,*,before_commit=None,attempt=None):
        with self.lock:
            self._check_files()
            key=self.keys.load('warehouse',self.config.key_ids['warehouse'])
            db=connect_cipher(self.db_path,key);self.open_connections+=1
            commit_started=False
            rolled_back=False
            try:
                identity=db.execute('SELECT version,warehouse_id,db_key_id FROM rm3_identity WHERE singleton=1').fetchone()
                version = 2 if self.config.results_enabled else 1
                if identity!=(version,self.config.warehouse_id,self.config.key_ids['warehouse']):raise MacConflict()
                db.execute('BEGIN IMMEDIATE')
                yield db
                # Recheck availability before committing new work. A denial closes
                # the connection and rolls back; it never returns an old cached key.
                if not hmac.compare_digest(key,self.keys.load('warehouse',self.config.key_ids['warehouse'])):raise KeyUnavailable()
                if before_commit:before_commit()
                commit_started=True
                db.commit()
            except BaseException:
                db.rollback()
                # A successful rollback after a failed COMMIT does not establish
                # whether that COMMIT was durable.
                rolled_back=not commit_started
                raise
            finally:
                db.close();self.open_connections-=1
                if attempt is not None:attempt.rolled_back=rolled_back

    def pairing(self,db,device,epoch):
        row=db.execute('SELECT body,revoked FROM rm3_pairings WHERE device_id=? AND epoch=?',(device,epoch)).fetchone()
        if not row or row[1]:raise MacConflict()
        pairing = parse_pairing(json.loads(row[0]))
        if self.config.results_enabled and pairing != self.config.pairings[0]:
            raise MacConflict()
        return pairing

    def require_result_source(self,db,device):
        if device != self.config.pairings[0].device_id:
            raise MacConflict()
        # The fixed context is a warehouse-wide daily aggregate. Check source
        # scope before creating it as well as before preparing a result.
        for table in ('health_samples','health_sleep_segments','health_workouts','ingest_batches'):
            if db.execute(f'SELECT 1 FROM {table} WHERE device_id<>? LIMIT 1',(device,)).fetchone():
                raise MacConflict()

    def credential(self,purpose):
        key_id=self.config.key_ids[purpose]
        secret=self.keys.load(purpose,key_id)
        with self.transaction() as db:
            row=db.execute('SELECT digest,revoked FROM rm3_credentials WHERE purpose=? AND key_id=?',(purpose,key_id)).fetchone()
            if not row or row[1] or not hmac.compare_digest(row[0],hashlib.sha256(secret).hexdigest()):raise MacConflict()
        return secret

    def authorize_worker(self,db,token):
        key_id=self.config.key_ids['worker']
        current=self.keys.load('worker',key_id)
        row=db.execute("SELECT digest,revoked FROM rm3_credentials WHERE purpose='worker' AND key_id=?",(key_id,)).fetchone()
        digest=hashlib.sha256(current).hexdigest()
        if not hmac.compare_digest(current,token):raise MacUnauthorized()
        if row is None:
            if db.execute('SELECT 1 FROM rm3_credentials WHERE digest=?',(digest,)).fetchone():raise MacUnauthorized()
            db.execute("INSERT INTO rm3_credentials(purpose,key_id,digest) VALUES ('worker',?,?)",(key_id,digest))
        elif row[1] or not hmac.compare_digest(row[0],digest):raise MacUnauthorized()

    def accept(self,raw,*,lease_valid=lambda:True,attempt=None):
        def check_lease():
            if not lease_valid():raise LeaseExpired()
        check_lease()
        obj=decode_canonical(raw)
        header=obj.get('header',{})
        if not isinstance(header,dict):raise ProtocolError()
        envelope_id=valid_uuid(header.get('envelope_id'))
        with self.transaction(before_commit=check_lease,attempt=attempt) as db:
            old=db.execute('SELECT envelope_hash,commit_id FROM rm3_receipts WHERE envelope_id=?',(envelope_id,)).fetchone()
            if attempt is not None:attempt.no_existing_receipt=old is None
            p=self.pairing(db,header.get('device_id'),header.get('pairing_epoch'))
            verify_envelope(raw,p)
            private=x25519.X25519PrivateKey.from_private_bytes(self.keys.load('recipient',p.recipient_key_id))
            plain=open_envelope(raw,p,private)
            batch=plain['batch']
            digest=hashlib.sha256(canonical(batch)).hexdigest()
            envelope_hash=hashlib.sha256(raw).hexdigest()
            if old:
                if old[0]!=envelope_hash:raise MacConflict()
                return old[1]
            prior=db.execute('SELECT body_hash,commit_id FROM rm3_batches WHERE device_id=? AND batch_id=?',(p.device_id,header['batch_id'])).fetchone()
            now=int(self.clock())
            if prior:
                if prior[0]!=digest:raise MacConflict()
                commit_id=prior[1]
            else:
                commit_id=str(uuid.uuid4())
                # The legacy facts table has a global batch PK. Keep protocol
                # identity separately and namespace its internal ingest ID.
                ingest_id=str(uuid.uuid5(uuid.UUID(p.warehouse_id),p.device_id+':'+header['batch_id']))
                if not lease_valid():raise LeaseExpired()
                result=IngestRepository(self.db_path).ingest_batch(
                    batch|{'batch_id':ingest_id},connection=db,allow_cross_uuid_time_dedup=False)
                db.execute('INSERT INTO rm3_batches VALUES (?,?,?,?,?,?)',(p.device_id,header['batch_id'],digest,commit_id,ingest_id,now))
                db.execute('INSERT INTO rm3_jobs(id,commit_id,dates,available_at) VALUES (?,?,?,?)',
                    (str(uuid.uuid4()),commit_id,canonical(result.affected_dates),now))
                audit(db,'relay.batch.commit',now,commit_id=commit_id,personal=not self.config.synthetic_only)
                if not lease_valid():raise LeaseExpired()
            db.execute('INSERT INTO rm3_receipts(envelope_id,device_id,epoch,header,envelope_hash,commit_id) VALUES (?,?,?,?,?,?)',
                (header['envelope_id'],p.device_id,p.pairing_epoch,canonical(header),envelope_hash,commit_id))
        return commit_id

    def receipt_for(self,envelope_id):
        valid_uuid(envelope_id)
        # This is a new transaction. accept() must already have committed.
        with self.transaction() as db:
            row=db.execute('SELECT device_id,epoch,header,envelope_hash,commit_id,receipt FROM rm3_receipts WHERE envelope_id=?',(envelope_id,)).fetchone()
            if not row:raise MacConflict()
            p=self.pairing(db,row[0],row[1])
            key=ed25519.Ed25519PrivateKey.from_private_bytes(self.keys.load('receipt',p.receipt_key_id))
            if key.public_key().public_bytes_raw()!=p.receipt_public:raise KeyUnavailable()
            if row[5]:return row[5]
            header=json.loads(row[2])
            body={k:header[k] for k in ('warehouse_id','device_id','pairing_epoch','batch_id','envelope_id')}
            body.update(protocol='oha-relay-receipt-v1',status='durably_committed',envelope_sha256=row[3],receipt_key_id=p.receipt_key_id,commit_id=row[4])
            receipt=canonical(body|{'signature':b64(key.sign(RECEIPT_DOMAIN+canonical(body)))})
            db.execute('UPDATE rm3_receipts SET receipt=? WHERE envelope_id=?',(receipt,envelope_id))
        return receipt

    def mark_posted(self,envelope_id,*,receipt_expires_at=None):
        with self.transaction() as db:
            db.execute('UPDATE rm3_receipts SET posted=1 WHERE envelope_id=? AND receipt IS NOT NULL',(envelope_id,))
            now = int(self.clock())
            if (self.config.results_enabled and type(receipt_expires_at) is int
                    and now < receipt_expires_at <= now + 30 * 86400 + 300):
                # Only the first durably published A2 for a commit can bind a result.
                db.execute(
                    'INSERT INTO rm3_result_deliveries(commit_id,envelope_id,receipt_expires_at) '
                    'SELECT commit_id,envelope_id,? FROM rm3_receipts WHERE envelope_id=? AND posted=1 '
                    'ON CONFLICT(commit_id) DO NOTHING',
                    (receipt_expires_at,envelope_id),
                )

    def revoke_device(self,device_id,epoch):
        valid_uuid(device_id);valid_uuid(epoch)
        with self.transaction() as db:
            if not db.execute('UPDATE rm3_pairings SET revoked=1 WHERE device_id=? AND epoch=?',(device_id,epoch)).rowcount:raise MacConflict()
            if self.config.results_enabled:
                db.execute('UPDATE rm3_result_deliveries SET ciphertext=NULL WHERE envelope_id IN '
                           '(SELECT envelope_id FROM rm3_receipts WHERE device_id=? AND epoch=?)',
                           (device_id,epoch))
            audit(db,'relay.device.revoke',int(self.clock()),personal=not self.config.synthetic_only)

    def revoke_credential(self,purpose,key_id):
        if purpose not in ('consumer','worker'):raise MacConflict()
        valid_uuid(key_id)
        with self.transaction() as db:
            if not db.execute('UPDATE rm3_credentials SET revoked=1 WHERE purpose=? AND key_id=?',(purpose,key_id)).rowcount:raise MacConflict()
            audit(db,'relay.credential.revoke',int(self.clock()),personal=not self.config.synthetic_only)
