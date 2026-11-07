"""Explicit encrypted warehouse lifecycle; no platform or network operations."""
from dataclasses import replace
import fcntl
import json
import os
import shutil
from contextlib import contextmanager
from pathlib import Path

from .config import ConfigError

MARKER = '.rw4-warehouse.json'
LOCK = '.rw4-runtime.lock'


def root_for(config):
    # Lifecycle deletion must remain possible after key loss; opening still validates the real key.
    replace(config, db_key="0" * 64).validate()
    root = config.db_path.parent.parent
    if (not config.secure_storage or not root.is_absolute() or root == Path('/')
            or config.db_path != root/'db/health.db' or config.inbox_dir != root/'inbox'
            or any(p.is_symlink() for p in [root, *root.parents])):
        raise ConfigError('invalid warehouse layout')
    return root


def state_for(config):
    root = root_for(config)
    try:
        if any(p.is_symlink() for p in [root/MARKER, root/'db', config.db_path, root/'inbox']):
            raise ValueError()
        state = json.loads((root/MARKER).read_text())
        if state['warehouse_id'] != config.warehouse_id:
            raise ValueError()
        return state
    except (OSError, ValueError, KeyError, TypeError):
        raise ConfigError('warehouse identity unavailable') from None


def write_state(config, status):
    root = root_for(config)
    temporary = root/(MARKER+'.tmp')
    if temporary.is_symlink():
        raise ConfigError('invalid state path')
    temporary.unlink(missing_ok=True)
    with temporary.open('x', encoding='utf8') as stream:
        os.chmod(temporary, 0o600)
        json.dump({'warehouse_id': config.warehouse_id, 'status': status}, stream)
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, root/MARKER)
    fd = os.open(root, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def cipher_driver():
    try:
        from sqlcipher3 import dbapi2
        return dbapi2
    except ImportError:
        raise ConfigError('SQLCipher driver unavailable') from None


def open_connection(config, *, readonly=False, creating=False, timeout=5):
    config.validate()
    root_for(config)
    if not creating and state_for(config).get('status') != 'active':
        raise ConfigError('warehouse is not active')
    if not config.db_path.is_file() or any(p.is_symlink() for p in config.db_path.parent.iterdir()):
        raise ConfigError('warehouse file unavailable')
    if not readonly and (not os.access(config.db_path, os.W_OK) or not os.access(config.db_path.parent, os.W_OK)):
        raise ConfigError("warehouse is not writable")
    driver = cipher_driver()

    class Connection(driver.Connection):
        def __exit__(self, *args):
            try:
                return super().__exit__(*args)
            finally:
                self.close()

    db = None
    try:
        db = driver.connect(config.db_path.as_uri() + ('?mode=ro' if readonly else '?mode=rw'),
                            uri=True, timeout=timeout, factory=Connection)
        db.execute('PRAGMA cipher_log_level = NONE')
        db.execute('PRAGMA key = "x\'%s\'"' % config.db_key)
        version = db.execute('PRAGMA cipher_version').fetchone()
        if not version or not version[0]:
            raise ConfigError('SQLCipher unavailable')
        db.execute('PRAGMA temp_store = MEMORY')
        db.execute('PRAGMA foreign_keys = ON')
        db.execute('SELECT count(*) FROM sqlite_master').fetchone()
        if not creating:
            row = db.execute('SELECT warehouse_id FROM rw4_identity WHERE singleton=1').fetchone()
            if row != (config.warehouse_id,):
                raise ConfigError('warehouse identity mismatch')
        return db
    except (driver.Error, ConfigError):
        if db is not None:
            db.close()
        raise ConfigError('encrypted warehouse unavailable') from None


@contextmanager
def runtime_lock(config):
    root = root_for(config)
    # The lock file is never unlinked: every process must lock the same inode.
    try:
        fd = os.open(root/LOCK, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    except OSError:
        raise ConfigError('warehouse lock unavailable') from None
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError:
            raise ConfigError('warehouse is in use') from None
        yield
    finally:
        os.close(fd)


def provision(config):
    from .database import (ROOT, SCHEMA_PATH, SCHEMA_VERSION, _ensure_schema_migrations,
                           _upsert_registered_devices, utc_now_iso)
    config.validate()
    root = root_for(config)
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    with runtime_lock(config):
        if any(p.name not in (LOCK, 'db', 'inbox') or p.is_symlink()
               or (p.name != LOCK and (not p.is_dir() or any(p.iterdir()))) for p in root.iterdir()):
            raise ConfigError('provision requires an empty warehouse')
        (root/'db').mkdir(mode=0o700, exist_ok=True)
        (root/'inbox').mkdir(mode=0o700, exist_ok=True)
        config.db_path.touch(mode=0o600, exist_ok=False)
        # A failed provision remains unusable and is never silently overwritten.
        write_state(config, 'initializing')
        with open_connection(config, creating=True) as db:
            db.executescript(SCHEMA_PATH.read_text())
            db.executescript((ROOT/'contracts/schema_rw4_storage.sql').read_text())
            db.execute('BEGIN IMMEDIATE')
            _ensure_schema_migrations(db)
            db.execute('INSERT INTO schema_version VALUES (?,?)',(SCHEMA_VERSION,utc_now_iso()))
            db.execute('INSERT INTO rw4_identity VALUES (1,?)',(config.warehouse_id,))
            _upsert_registered_devices(db, config.allowed_devices.keys())
            from .secure_auth import digest
            for device_id, secret in config.allowed_devices.items():
                db.execute("UPDATE registered_devices SET secret_ref=? WHERE device_id=?",
                           ("sha256:" + digest(secret), device_id))
        write_state(config, 'active')


def delete_warehouse(config, expected_id):
    root = root_for(config)
    if expected_id != config.warehouse_id:
        raise ConfigError('warehouse confirmation mismatch')
    with runtime_lock(config):
        state = state_for(config)
        if state.get('status') not in ('active','deleting','deleted','initializing'):
            raise ConfigError('invalid deletion state')
        allowed = {MARKER, MARKER+".tmp", LOCK, 'db', 'inbox'}
        db_names = {'health.db','health.db-wal','health.db-shm','health.db-journal'}
        if (any(p.name not in allowed for p in root.iterdir())
                or any(p.is_symlink() for p in root.rglob('*'))
                or ((root/'db').exists() and any(p.name not in db_names or not p.is_file()
                                               for p in (root/'db').iterdir()))):
            raise ConfigError('warehouse deletion allowlist mismatch')
        write_state(config, 'deleting')
        for name in sorted(db_names):
            (root/'db'/name).unlink(missing_ok=True)
        if (root/'inbox').exists():
            shutil.rmtree(root/'inbox')
        if (root/'db').exists():
            (root/'db').rmdir()
        write_state(config, 'deleted')
