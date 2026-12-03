"""Private proof that the Mac owner holds its lock and has bound the loopback listener."""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import stat
import tempfile

from .mac_config import MacConfigError


BINDING_FILE = '.runtime-binding.json'
OPEN_PRIVATE = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK


@contextmanager
def _staged_file(path, contents):
    fd, name = tempfile.mkstemp(prefix='.oha-stage-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as file:
            os.fchmod(file.fileno(), 0o600)
            file.write(contents)
            file.flush()
            os.fsync(file.fileno())
            yield file, name
    finally:
        Path(name).unlink(missing_ok=True)


def publish_private(path, contents):
    with _staged_file(path, contents) as (_, name):
        os.replace(name, path)
        directory = os.open(path.parent, os.O_RDONLY)
        try:
            os.fsync(directory)
        finally:
            os.close(directory)


def _private_root(info):
    return (stat.S_ISDIR(info.st_mode) and info.st_uid == os.geteuid()
            and stat.S_IMODE(info.st_mode) == 0o700)


@contextmanager
def publish_binding(config):
    if not _private_root(config.root.lstat()):
        raise MacConfigError('invalid runtime binding directory')
    path = config.root / BINDING_FILE
    contents = json.dumps(dict(warehouse_id=config.warehouse_id, port=config.port, pid=os.getpid())).encode()
    with _staged_file(path, contents) as (file, name):
        # The live process keeps the proof locked. A stale proof left by a crash
        # cannot be accepted, even if an administrative command holds runtime_lock.
        fcntl.flock(file.fileno(), fcntl.LOCK_EX)
        os.replace(name, path)
        try:
            yield
        finally:
            path.unlink(missing_ok=True)


def _held_private_lock(fd, info):
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
            or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1):
        return False
    try:
        fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except BlockingIOError:
        return True
    return False


def live_binding(config):
    """Return the device and inode of a live proof, or None."""
    try:
        directory = os.open(config.root, OPEN_PRIVATE | os.O_DIRECTORY)
        try:
            if not _private_root(os.fstat(directory)):
                return None
            with os.fdopen(os.open('.runtime.lock', OPEN_PRIVATE, dir_fd=directory), 'rb') as lock:
                if not _held_private_lock(lock.fileno(), os.fstat(lock.fileno())):
                    return None
            with os.fdopen(os.open(BINDING_FILE, OPEN_PRIVATE, dir_fd=directory), 'rb') as proof:
                info = os.fstat(proof.fileno())
                if not _held_private_lock(proof.fileno(), info) or not 0 < info.st_size <= 1024:
                    return None
                value = json.loads(proof.read(1025))
                if (isinstance(value, dict) and value.get('warehouse_id') == config.warehouse_id
                        and type(value.get('port')) is int and value['port'] == config.port
                        and type(value.get('pid')) is int and value['pid'] > 1):
                    return info.st_dev, info.st_ino
        finally:
            os.close(directory)
    except (OSError, ValueError, RecursionError):
        pass
    return None
