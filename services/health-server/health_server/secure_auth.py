"""Persistent synthetic warehouse authorization, with no HTTP management routes."""
import hashlib
import uuid
from .config import HealthServerConfig
from .database import connect, utc_now_iso
from .security import AuthenticationError


def is_secure(source):
    return isinstance(source, HealthServerConfig) and source.secure_storage


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


def credential_active(config, value):
    if not is_secure(config):
        return True
    with connect(config, readonly=True) as db:
        return not db.execute('SELECT 1 FROM rw4_revoked WHERE digest=?',(digest(value),)).fetchone()


def require_device(db, config, device_id):
    row = db.execute('SELECT status,secret_ref FROM registered_devices WHERE device_id=?',(device_id,)).fetchone()
    secret = config.allowed_devices.get(device_id)
    if (not secret or row != ('active', 'sha256:' + digest(secret)) or db.execute(
            'SELECT 1 FROM rw4_revoked WHERE digest=?',(digest(secret),)).fetchone()):
        raise AuthenticationError('device unavailable')


class PersistentReplayGuard:
    def __init__(self, config):
        self.config = config

    def check_and_record(self, device_id, timestamp, signature, now, timestamp_window_seconds):
        with connect(self.config) as db:
            db.execute('BEGIN IMMEDIATE')
            require_device(db, self.config, device_id)
            db.execute('DELETE FROM rw4_replay WHERE stamp < ?', (now-timestamp_window_seconds,))
            result = db.execute('INSERT OR IGNORE INTO rw4_replay VALUES (?,?,?)',
                                (device_id,timestamp,digest(signature)))
            if not result.rowcount:
                raise AuthenticationError('replay detected')


def revoke_credential(config, value):
    if not is_secure(config) or not value:
        raise AuthenticationError('invalid credential revocation')
    with connect(config) as db:
        db.execute('BEGIN IMMEDIATE')
        db.execute('INSERT OR IGNORE INTO rw4_revoked VALUES (?,?)',(digest(value),utc_now_iso()))
        # Record the operator action without the token, digest or health content.
        db.execute("INSERT INTO audit_log(id,actor,action,resource_type,scope_json,metadata_json,created_at) "
                   "VALUES (?,'operator','credential.revoke','service_credential','{}','{}',?)",
                   (str(uuid.uuid4()),utc_now_iso()))


def revoke_device(config, device_id):
    if not is_secure(config):
        raise AuthenticationError("encrypted warehouse required")
    with connect(config) as db:
        db.execute('BEGIN IMMEDIATE')
        row = db.execute('SELECT secret_ref FROM registered_devices WHERE device_id=?',(device_id,)).fetchone()
        if not row or not row[0].startswith('sha256:'):
            raise AuthenticationError('unknown device')
        db.execute('INSERT OR IGNORE INTO rw4_revoked VALUES (?,?)',(row[0][7:],utc_now_iso()))
        db.execute("UPDATE registered_devices SET status='revoked' WHERE device_id=?",(device_id,))
        # No secret, device identifier or health content in the revocation audit.
        db.execute("INSERT INTO audit_log(id,actor,action,resource_type,scope_json,metadata_json,created_at) "
                   "VALUES (?,'operator','credential.revoke','device','{}','{}',?)",(str(uuid.uuid4()),utc_now_iso()))


def enroll_device(config, device_id):
    from .database import _upsert_registered_devices
    secret = config.allowed_devices.get(device_id)
    if not is_secure(config) or not secret:
        raise AuthenticationError('new device credential required')
    with connect(config) as db:
        db.execute('BEGIN IMMEDIATE')
        if db.execute('SELECT 1 FROM rw4_revoked WHERE digest=?',(digest(secret),)).fetchone():
            raise AuthenticationError('revoked credential')
        _upsert_registered_devices(db,[device_id])
        db.execute("UPDATE registered_devices SET secret_ref=? WHERE device_id=?",
                   ("sha256:" + digest(secret), device_id))
