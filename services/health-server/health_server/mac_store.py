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
import tempfile
import time
import uuid

from cryptography.hazmat.primitives.asymmetric import ed25519,x25519

from .database import SCHEMA_PATH,ROOT,_ensure_schema_migrations,utc_now_iso
from .ingest import IngestRepository
from .family_schema import bind_owner_devices, has_table, migrate_v3, primary_member
from .summary import SummaryRepository
from .mac_config import MacConfigError
from .mac_keys import KeyUnavailable
from .relay_config import pairing_mapping,parse_pairing,sync_only_mapping
from .relay_crypto import (canonical,decode_canonical,open_envelope,verify_envelope,ProtocolError,
                           b64,RECEIPT_DOMAIN,valid_uuid)


class MacConflict(Exception):
    def __init__(self):super().__init__('local warehouse binding or state rejected')


class MacUnauthorized(MacConflict):pass


class PairingPending(MacConflict):pass


class DesktopTokenPublicationError(MacConfigError):
    def __init__(self,*,staged_retained,commit_state='committed',output_occupied=False):
        self.commit_state=commit_state
        self.output_occupied=output_occupied
        committed='DB 已提交' if commit_state=='committed' else 'DB 提交结果未知'
        state='私有临时配置已保留' if staged_retained else '配置持久化未确认'
        if output_occupied:
            recovery='目标路径已被占用；保留现有文件不动；请选择新的空闲输出路径重新执行 desktop-token rotate --output，或先执行 desktop-token revoke 再用新路径执行 desktop-token issue'
        else:
            recovery='请重新执行 desktop-token rotate --output 并使用同一目标路径'
        super().__init__('桌面凭据 '+committed+'；'+state+'；'+recovery)


@dataclass
class TransactionOutcome:
    """Caller-owned result, including failures after a successful COMMIT."""
    commit_started: bool = False
    committed: bool = False
    rolled_back: bool = False

    @property
    def state(self):
        if self.committed:return 'committed'
        if self.commit_started:return 'unknown'
        return 'rolled_back' if self.rolled_back else 'not_started'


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


def connect_cipher_read(path,key):
    """Independent WAL reader: never changes journal mode or takes a writer lock."""
    if not isinstance(key,bytes) or len(key)!=32:raise KeyUnavailable()
    db=driver().connect(path.resolve().as_uri()+'?mode=ro',uri=True,timeout=5,isolation_level=None)
    try:
        db.execute('PRAGMA key = "x\''+key.hex()+'\'"')
        if not db.execute('PRAGMA cipher_version').fetchone():raise MacConfigError('SQLCipher required')
        db.execute('PRAGMA cipher_memory_security=ON')
        db.execute('PRAGMA query_only=ON')
        db.execute('PRAGMA temp_store=MEMORY')
        db.execute('PRAGMA busy_timeout=5000')
        return db
    except BaseException:
        db.close()
        raise


def audit(db,action,now,*,commit_id=None,personal=False,member=None,token_id=None,actor='mac-owner',resource=None):
    scope = {'member_id': member} if member is not None else {}
    if token_id is not None:
        scope['token_id'] = token_id
    resource = resource or ('relay-commit' if commit_id else ('personal-warehouse' if personal else 'synthetic-warehouse'))
    db.execute("INSERT INTO audit_log(id,actor,action,resource_type,resource_id,scope_json,metadata_json,created_at) "
               "VALUES (?,?,?,?,?,?,'{}',?)",
               (str(uuid.uuid4()),actor,action,resource,commit_id,json.dumps(scope),str(int(now))))


class MacWarehouse:
    def __init__(self,config,keys,*,clock=time.time,allow_paused=False):
        self.config=config;self.keys=keys;self.clock=clock
        if sys.platform!='darwin' and config.key_provider!='file':
            raise MacConfigError('explicit file key provider required')
        self.has_historical_results=False
        self.db_path=config.root/'warehouse.db';self.lock=threading.RLock();self.open_connections=0
        self._desktop_lock=threading.RLock();self._desktop_digests=()
        self._desktop_admin_digests=()
        self._binding_lock=threading.Lock();self._owner_bound=False
        # Each operation opens and closes its own keyed connection. No session key
        # or decrypted database handle is cached across protected-data rejection.
        try:
            self.ensure_owner_bound()
        except KeyUnavailable:
            if not allow_paused:raise

    def _bind_owner(self):
        config=self.config;keys=self.keys
        with self._transaction(refresh_desktop=True,migrate=True) as db:
            owner=primary_member(db)
            self.has_historical_results=has_table(db,'rm3_result_deliveries')
            if config.results_enabled:
                if not self.has_historical_results:
                    raise MacConflict()
                scope = db.execute('SELECT pairing FROM rm3_result_scope WHERE singleton=1').fetchone()
                if (len(config.pairings) != 1 or scope != (canonical(pairing_mapping(config.pairings[0])),)
                        or db.execute("SELECT 1 FROM rm3_credentials WHERE purpose='admin'").fetchone()):
                    raise MacConflict()
            recipient=x25519.X25519PrivateKey.from_private_bytes(keys.load('recipient',config.key_ids['recipient'])).public_key().public_bytes_raw()
            receipt=ed25519.Ed25519PrivateKey.from_private_bytes(keys.load('receipt',config.key_ids['receipt'])).public_key().public_bytes_raw()
            if config.family:
                self._upgrade_result_pairing(db,owner)
                for (body,) in db.execute('SELECT body FROM rm3_pairings WHERE revoked=0'):
                    active=parse_pairing(json.loads(body))
                    if (active.warehouse_id!=config.warehouse_id or active.recipient_key_id!=config.key_ids['recipient']
                            or active.receipt_key_id!=config.key_ids['receipt'] or active.recipient_public!=recipient
                            or active.receipt_public!=receipt):
                        raise MacConflict()
            for p in config.pairings:
                if p.recipient_public!=recipient or p.receipt_public!=receipt:raise MacConflict()
                body=canonical(pairing_mapping(p))
                old=db.execute('SELECT body FROM rm3_pairings WHERE member_id=? AND device_id=? AND epoch=?',(owner,p.device_id,p.pairing_epoch)).fetchone()
                if old and old[0]!=body:raise MacConflict()
                db.execute('INSERT OR IGNORE INTO rm3_pairings(member_id,device_id,epoch,body) VALUES (?,?,?,?)',
                           (owner,p.device_id,p.pairing_epoch,body))
                db.execute("INSERT OR IGNORE INTO registered_devices(device_id,display_name,secret_ref,status,created_at) VALUES (?,?,'relay-public','active',?)",
                    (p.device_id,'synthetic relay device' if config.synthetic_only else 'personal relay device',utc_now_iso()))
            if config.pairings:
                bind_owner_devices(db,owner,utc_now_iso())
            for purpose in (('consumer','admin') if config.family else ('consumer','worker')):
                key_id=config.key_ids[purpose]
                try:key=keys.load(purpose,key_id)
                except KeyUnavailable:
                    if purpose=='worker':continue  # Intake is independent of analysis availability.
                    raise
                if purpose=='admin':
                    public=ed25519.Ed25519PrivateKey.from_private_bytes(key).public_key().public_bytes_raw()
                    if (public!=keys.public('admin',key_id) or public==receipt or db.execute(
                            "SELECT 1 FROM rm3_credentials WHERE purpose='admin' AND (key_id<>? OR revoked<>0)",
                            (key_id,)).fetchone()):
                        raise MacConflict()
                digest=hashlib.sha256(key).hexdigest()
                old=db.execute('SELECT digest FROM rm3_credentials WHERE purpose=? AND key_id=?',(purpose,key_id)).fetchone()
                conflict=(old and old[0]!=digest) or db.execute(
                    'SELECT 1 FROM rm3_credentials WHERE digest=? AND NOT(purpose=? AND key_id=?)',
                    (digest,purpose,key_id)).fetchone()
                if conflict:
                    if purpose=='worker':continue  # Retain the binding; worker auth rejects it.
                    raise MacConflict()
                db.execute('INSERT OR IGNORE INTO rm3_credentials(purpose,key_id,digest) VALUES (?,?,?)',(purpose,key_id,digest))

    @staticmethod
    def _upgrade_result_pairing(db,owner):
        legacy=db.execute('SELECT member_id,device_id,epoch,body FROM rm3_pairings').fetchall()
        for member,device,epoch,body in legacy:
            pairing=parse_pairing(json.loads(body))
            if not pairing.supports_results:
                continue
            if (member!=owner or (device,epoch)!=(pairing.device_id,pairing.pairing_epoch)
                    or not has_table(db,'rm3_result_scope')
                    or db.execute('SELECT pairing FROM rm3_result_scope WHERE singleton=1').fetchone()!=(body,)):
                raise MacConflict()
            db.execute('UPDATE rm3_pairings SET body=? WHERE member_id=? AND device_id=? AND epoch=?',
                       (canonical(sync_only_mapping(pairing)),member,device,epoch))

    @staticmethod
    def _validate_pairing_rows(db):
        active=[]
        for device,epoch,body,revoked in db.execute('SELECT device_id,epoch,body,revoked FROM rm3_pairings'):
            pairing=parse_pairing(json.loads(body))
            if (device,epoch)!=(pairing.device_id,pairing.pairing_epoch):
                raise MacConflict()
            if revoked==0:
                active.append(pairing)
        return active

    @classmethod
    @contextmanager
    def _family_upgrade_snapshot(cls,config,key):
        path=config.root/'warehouse.db'
        cls._check_files(config.root,path)
        db=connect_cipher_read(path,key)
        try:
            db.execute('BEGIN DEFERRED')
            identity=db.execute('SELECT version,warehouse_id,db_key_id FROM rm3_identity WHERE singleton=1').fetchone()
            old_version=2 if has_table(db,'rm3_result_scope') else 1
            if (identity is None or identity[0] not in (old_version,3)
                    or identity[1:]!=(config.warehouse_id,config.key_ids['warehouse'])):
                raise MacConflict()
            yield db,old_version
        finally:
            db.close()

    @classmethod
    def upgrade_desktop_digests(cls,config,keys):
        with cls._family_upgrade_snapshot(config,keys.load('warehouse',config.key_ids['warehouse'])) as (db,_):
            return {purpose:cls._active_desktop_digests(db,purpose) for purpose in ('desktop_read','desktop_admin')}

    @staticmethod
    def _active_desktop_digests(db,purpose):
        return {row[0] for row in db.execute(
            'SELECT digest FROM rm3_credentials WHERE purpose=? AND revoked=0',(purpose,))}

    @classmethod
    def verify_family_upgrade_source(cls,config,keys):
        """Verify the existing keys and warehouse before allocating an admin key."""
        existing={purpose:keys.load(purpose,config.key_ids[purpose])
                  for purpose in ('warehouse','recipient','receipt','consumer')}
        if any(not isinstance(key,bytes) or len(key)!=32 for key in existing.values()):
            raise KeyUnavailable()
        recipient=x25519.X25519PrivateKey.from_private_bytes(existing['recipient']).public_key().public_bytes_raw()
        receipt=ed25519.Ed25519PrivateKey.from_private_bytes(existing['receipt']).public_key().public_bytes_raw()
        with cls._family_upgrade_snapshot(config,existing['warehouse']) as (db,old_version):
            if config.results_enabled and (old_version!=2 or
                    db.execute('SELECT pairing FROM rm3_result_scope WHERE singleton=1').fetchone()
                    !=(canonical(pairing_mapping(config.pairings[0])),)):
                raise MacConflict()
            active=cls._validate_pairing_rows(db)
            for pairing in (*active,*config.pairings):
                if (pairing.warehouse_id!=config.warehouse_id or pairing.recipient_key_id!=config.key_ids['recipient']
                        or pairing.receipt_key_id!=config.key_ids['receipt'] or pairing.recipient_public!=recipient
                        or pairing.receipt_public!=receipt):
                    raise MacConflict()
            consumer=db.execute("SELECT digest,revoked FROM rm3_credentials WHERE purpose='consumer' AND key_id=?",
                                (config.key_ids['consumer'],)).fetchone()
            if consumer is not None and consumer!=(hashlib.sha256(existing['consumer']).hexdigest(),0):
                raise MacConflict()
            admin=db.execute("SELECT key_id,revoked FROM rm3_credentials WHERE purpose='admin'").fetchall()
            if len(admin)>1 or (admin and admin[0][1]):
                raise MacConflict()
            return (admin[0][0] if admin else None),recipient,receipt

    def ensure_owner_bound(self):
        if self._owner_bound:return
        with self._binding_lock:
            if not self._owner_bound:
                self._bind_owner()
                self._owner_bound=True

    @classmethod
    def initialize(cls,config,keys):
        if sys.platform!='darwin' and config.key_provider!='file':
            raise MacConfigError('explicit file key provider required')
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
            db.execute('PRAGMA foreign_keys=OFF')
            db.execute('BEGIN EXCLUSIVE')
            db.execute('INSERT INTO rm3_identity VALUES (1,?,?,?)',
                       (3,config.warehouse_id,config.key_ids['warehouse']))
            if config.results_enabled:
                db.execute('INSERT INTO rm3_result_scope VALUES (1,?)',(canonical(pairing_mapping(config.pairings[0])),))
            migrate_v3(db,mac=True)
            if not hmac.compare_digest(key,keys.load('warehouse',config.key_ids['warehouse'])):
                raise KeyUnavailable()
            db.commit();db.execute('PRAGMA wal_checkpoint(TRUNCATE)')
        finally:db.close()
        fd=os.open(root/'.runtime.lock',os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600);os.fsync(fd);os.close(fd)
        marker.unlink()
        fd=os.open(root,os.O_RDONLY)
        try:os.fsync(fd)
        finally:os.close(fd)

    @staticmethod
    def _check_files(root,path):
        if (root.is_symlink() or not root.is_dir() or not path.is_file() or (root/'.initializing').exists()
                or any(p.is_symlink() for p in root.iterdir())):raise MacConfigError('invalid or uninitialized warehouse')
        if any(p.stat().st_uid!=os.getuid() or p.stat().st_mode&0o077 for p in (root,path)):
            raise MacConfigError('private warehouse permissions required')

    @contextmanager
    def transaction(self,*,before_commit=None,attempt=None,outcome=None,refresh_desktop=False):
        self.ensure_owner_bound()
        with self._transaction(before_commit=before_commit,attempt=attempt,outcome=outcome,refresh_desktop=refresh_desktop) as db:
            yield db

    @contextmanager
    def _transaction(self,*,before_commit=None,attempt=None,outcome=None,refresh_desktop=False,migrate=False):
        outcome=outcome if outcome is not None else TransactionOutcome()
        with self.lock:
            self._check_files(self.config.root,self.db_path)
            key=self._load_warehouse_key()
            db=connect_cipher(self.db_path,key);self.open_connections+=1
            try:
                if migrate:db.execute('PRAGMA foreign_keys=OFF')
                db.execute('BEGIN EXCLUSIVE' if migrate else 'BEGIN IMMEDIATE')
                identity=db.execute('SELECT version,warehouse_id,db_key_id FROM rm3_identity WHERE singleton=1').fetchone()
                if identity is None or identity[1:]!=(self.config.warehouse_id,self.config.key_ids['warehouse']):
                    raise MacConflict()
                if migrate:
                    old_version=2 if has_table(db,'rm3_result_scope') else 1
                    if identity[0] not in (old_version,3):
                        raise MacConflict()
                    self._validate_pairing_rows(db)
                    _ensure_schema_migrations(db)
                    migrate_v3(db,mac=True)
                    if self.config.family:
                        from .mac_daily import ensure_schema
                        ensure_schema(db)
                    db.execute('UPDATE rm3_identity SET version=3 WHERE singleton=1')
                elif identity[0]!=3:
                    raise MacConflict()
                # Initial binding must commit before its cache can authorize
                # paused requests.
                if refresh_desktop and self._owner_bound:self._refresh_desktop_credentials(db)
                yield db
                # Recheck availability before committing new work. A denial closes
                # the connection and rolls back; it never returns an old cached key.
                if not hmac.compare_digest(key,self._load_warehouse_key()):raise KeyUnavailable()
                if before_commit:before_commit()
                if migrate and db.execute('PRAGMA foreign_key_check').fetchone():
                    raise MacConflict()
                outcome.commit_started=True
                db.commit()
                outcome.committed=True
                if refresh_desktop:self._refresh_desktop_credentials(db)
            except BaseException as error:
                if refresh_desktop and outcome.commit_started:
                    # Never retain potentially revoked credentials after an
                    # uncertain COMMIT or a failed post-commit refresh.
                    with self._desktop_lock:
                        self._desktop_digests=()
                        self._desktop_admin_digests=()
                if self.config.family and isinstance(error,KeyUnavailable):
                    self._owner_bound=False
                if not outcome.committed:
                    db.rollback()
                    # Rollback after a failed COMMIT alone cannot prove that
                    # COMMIT was not durable. Keep that outcome unknown.
                    outcome.rolled_back=not outcome.commit_started
                raise
            finally:
                db.close();self.open_connections-=1
                if attempt is not None:attempt.rolled_back=outcome.rolled_back

    def _refresh_desktop_credentials(self,db):
        with self._desktop_lock:
            self._desktop_digests=tuple(row[0] for row in db.execute(
                "SELECT digest FROM rm3_credentials WHERE purpose='desktop_read' AND revoked=0"))
            self._desktop_admin_digests=tuple(row[0] for row in db.execute(
                "SELECT digest FROM rm3_credentials WHERE purpose='desktop_admin' AND revoked=0"))

    def authorize_desktop_admin_cached(self,token):
        digest=hashlib.sha256(token).hexdigest()
        with self._desktop_lock:digests=self._desktop_admin_digests
        if not any([hmac.compare_digest(digest,item) for item in digests]):
            raise MacUnauthorized()

    def authorize_desktop_cached(self,token):
        digest=hashlib.sha256(token).hexdigest()
        with self._desktop_lock:digests=self._desktop_digests
        # Evaluate every candidate, including after a match.
        matches=[hmac.compare_digest(digest,item) for item in digests]
        if not any(matches):raise MacUnauthorized()

    def authorize_desktop(self,db,token):
        # Verify this request's snapshot, without letting an older concurrent
        # snapshot overwrite a newer revocation in the fallback cache.
        digest=hashlib.sha256(token).hexdigest()
        matches=[hmac.compare_digest(digest,row[0]) for row in db.execute(
            "SELECT digest FROM rm3_credentials WHERE purpose='desktop_read' AND revoked=0")]
        if not any(matches):raise MacUnauthorized()

    def _load_warehouse_key(self):
        try:
            return self.keys.load('warehouse',self.config.key_ids['warehouse'])
        except KeyUnavailable:
            if self.config.family:
                self._owner_bound=False
            raise

    @contextmanager
    def read_snapshot(self):
        """Short read transaction, independent of transaction() and its RLock."""
        self.ensure_owner_bound()
        self._check_files(self.config.root,self.db_path)
        key=self._load_warehouse_key()
        db=connect_cipher_read(self.db_path,key)
        with self._desktop_lock:self.open_connections+=1
        deadline=time.monotonic()+5
        db.set_progress_handler(lambda:int(time.monotonic()>deadline),1000)
        try:
            db.execute('BEGIN DEFERRED')
            # Establish the snapshot and cache together. This tiny lock is
            # independent of the owner write lock and released before queries.
            with self._desktop_lock:
                identity=db.execute('SELECT version,warehouse_id,db_key_id FROM rm3_identity WHERE singleton=1').fetchone()
                if identity!=(3,self.config.warehouse_id,self.config.key_ids['warehouse']):
                    raise MacConflict()
                self._refresh_desktop_credentials(db)
            yield db
            if not hmac.compare_digest(key,self._load_warehouse_key()):
                raise KeyUnavailable()
        finally:
            try:db.rollback()
            finally:
                db.close()
                with self._desktop_lock:self.open_connections-=1

    def issue_desktop_token(self,output,*,rotate=False,origin=None,purpose='desktop_read',before_rotate=None):
        """Only the private, atomically written config ever receives plaintext."""
        protocol=self._desktop_protocol(purpose)
        expected=f'http://127.0.0.1:{self.config.port}'
        if origin is not None and origin!=expected:raise MacConfigError('invalid desktop origin')
        output=Path(output)
        if output.is_symlink() or (output.exists() and not rotate):raise MacConfigError('desktop output already exists')
        if rotate and output.exists():
            try:
                if json.loads(output.read_text()).get('protocol')!=protocol:raise ValueError()
            except (ValueError,AttributeError,UnicodeError):
                raise MacConfigError('invalid desktop output') from None
        secret=os.urandom(32);key_id=str(uuid.uuid4())
        digest=hashlib.sha256(secret).hexdigest()
        value=dict(protocol=protocol,origin=expected,token=b64(secret),token_id=key_id,
                   issued_at=utc_now_iso().replace('+00:00','Z'))
        fd,name=tempfile.mkstemp(prefix='.desktop-admin-' if purpose=='desktop_admin' else '.desktop-read-',dir=output.parent)
        outcome=TransactionOutcome()
        output_occupied=False
        try:
            with os.fdopen(fd,'w') as file:
                os.fchmod(file.fileno(),0o600)
                json.dump(value,file,separators=(',',':'));file.write('\n');file.flush();os.fsync(file.fileno())
            if Path(name).stat().st_mode&0o777!=0o600 or json.loads(Path(name).read_text())!=value:
                raise MacConfigError('invalid staged desktop configuration')
            directory=os.open(output.parent,os.O_RDONLY)
            try:os.fsync(directory)
            finally:os.close(directory)
            with self.transaction(outcome=outcome,refresh_desktop=True) as db:
                if rotate:
                    if before_rotate is not None:
                        before_rotate(purpose,digest,self._active_desktop_digests(db,purpose),Path(name))
                    db.execute("UPDATE rm3_credentials SET revoked=1 WHERE purpose=? AND revoked=0",(purpose,))
                db.execute('INSERT INTO rm3_credentials(purpose,key_id,digest) VALUES (?,?,?)',
                           (purpose,key_id,digest))
                audit(db,('desktop.admin_token.' if purpose=='desktop_admin' else 'desktop.token.')+('rotate' if rotate else 'issue'),int(self.clock()),personal=not self.config.synthetic_only)
            if rotate:os.replace(name,output)
            else:
                # Kernel-enforced exclusion also covers independent owners
                # racing after the preliminary exists() check.
                try:os.link(name,output)
                except FileExistsError:
                    output_occupied=True
                    raise
                os.unlink(name)
            directory=os.open(output.parent,os.O_RDONLY)
            try:os.fsync(directory)
            finally:os.close(directory)
        except Exception:
            if outcome.commit_started:
                raise DesktopTokenPublicationError(staged_retained=os.path.exists(name),commit_state=outcome.state,
                                                   output_occupied=output_occupied) from None
            raise
        finally:
            if not outcome.commit_started and os.path.exists(name):os.unlink(name)

    def _desktop_protocol(self,purpose):
        if purpose=='desktop_read':
            return 'oha-desktop-read-v2'
        if purpose=='desktop_admin' and self.config.family:
            return 'oha-desktop-admin-v1'
        raise MacConfigError('invalid desktop credential purpose')

    def authorize_desktop_admin(self,db,token):
        digest=hashlib.sha256(token).hexdigest()
        matches=[hmac.compare_digest(digest,row[0]) for row in db.execute(
            "SELECT digest FROM rm3_credentials WHERE purpose='desktop_admin' AND revoked=0")]
        if not any(matches):
            raise MacUnauthorized()

    def revoke_desktop_tokens(self,*,purpose='desktop_read'):
        self._desktop_protocol(purpose)
        with self.transaction(refresh_desktop=True) as db:
            db.execute("UPDATE rm3_credentials SET revoked=1 WHERE purpose=? AND revoked=0",(purpose,))
            action='desktop.admin_token.revoke' if purpose=='desktop_admin' else 'desktop.token.revoke'
            audit(db,action,int(self.clock()),personal=not self.config.synthetic_only)

    def pairing_member(self,db,device,epoch):
        if not self.config.family:
            return primary_member(db)
        row=db.execute("SELECT member_id FROM member_devices WHERE device_id=? AND pairing_epoch=? AND status='active'",
                       (device,epoch)).fetchone()
        if row:
            return row[0]
        if db.execute("SELECT 1 FROM rm3_admin_ops WHERE device_id=? AND epoch=? AND action='enroll' AND state='pending'",
                      (device,epoch)).fetchone():
            raise PairingPending()
        raise MacConflict()

    def pairing(self,db,device,epoch):
        member=self.pairing_member(db,device,epoch)
        row=db.execute('SELECT body,revoked FROM rm3_pairings WHERE member_id=? AND device_id=? AND epoch=?',(member,device,epoch)).fetchone()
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
        self.ensure_owner_bound()
        key_id=self.config.key_ids[purpose]
        secret=self.keys.load(purpose,key_id)
        with self.transaction() as db:
            row=db.execute('SELECT digest,revoked FROM rm3_credentials WHERE purpose=? AND key_id=?',(purpose,key_id)).fetchone()
            if not row or row[1] or not hmac.compare_digest(row[0],hashlib.sha256(secret).hexdigest()):raise MacConflict()
        return secret

    def authorize_worker(self,db,token):
        if self.config.family:raise MacUnauthorized()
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
            member=self.pairing_member(db,p.device_id,p.pairing_epoch)
            verify_envelope(raw,p)
            private=x25519.X25519PrivateKey.from_private_bytes(self.keys.load('recipient',p.recipient_key_id))
            plain=open_envelope(raw,p,private)
            batch=plain['batch']
            digest=hashlib.sha256(canonical(batch)).hexdigest()
            envelope_hash=hashlib.sha256(raw).hexdigest()
            if old:
                if old[0]!=envelope_hash:raise MacConflict()
                return old[1]
            prior=db.execute('SELECT body_hash,commit_id FROM rm3_batches WHERE member_id=? AND device_id=? AND batch_id=?',(member,p.device_id,header['batch_id'])).fetchone()
            now=int(self.clock())
            if prior:
                if prior[0]!=digest:raise MacConflict()
                commit_id=prior[1]
            else:
                commit_id=str(uuid.uuid4())
                # Legacy clients still see the historical internal ID.
                ingest_id=header['batch_id'] if self.config.family else str(
                    uuid.uuid5(uuid.UUID(p.warehouse_id),p.device_id+':'+header['batch_id']))
                if not lease_valid():raise LeaseExpired()
                result=IngestRepository(self.db_path,member_id=member if self.config.family else None,
                                        publish_outbox=not self.config.family).ingest_batch(
                    batch|{'batch_id':ingest_id},connection=db,allow_cross_uuid_time_dedup=False)
                db.execute('INSERT INTO rm3_batches(member_id,device_id,batch_id,body_hash,commit_id,ingest_id,committed_at) VALUES (?,?,?,?,?,?,?)',
                           (member,p.device_id,header['batch_id'],digest,commit_id,ingest_id,now))
                if self.config.family:
                    SummaryRepository(self.db_path,self.config.root,member_id=member,connection=db).refresh_ingest_windows(
                        result.affected_dates,result.server_time)
                    from .mac_webhooks import accumulate_webhooks
                    accumulate_webhooks(db,member,result,now)
                    from .mac_daily import mark_dirty
                    mark_dirty(db,member,now)
                db.execute('INSERT INTO rm3_jobs(id,commit_id,dates,available_at,state) VALUES (?,?,?,?,?)',
                    (str(uuid.uuid4()),commit_id,canonical(result.affected_dates),now,'done' if self.config.family else 'queued'))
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
        if purpose not in ('consumer','worker','desktop_read'):raise MacConflict()
        valid_uuid(key_id)
        with self.transaction(refresh_desktop=purpose=='desktop_read') as db:
            if not db.execute('UPDATE rm3_credentials SET revoked=1 WHERE purpose=? AND key_id=?',(purpose,key_id)).rowcount:raise MacConflict()
            audit(db,'relay.credential.revoke',int(self.clock()),personal=not self.config.synthetic_only)
