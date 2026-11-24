"""One-off bootstrap of a new queue on an explicitly bound Railway volume."""
import fcntl
import os
from pathlib import Path
import stat
import sys
import uuid

from health_server.relay_config import RelayConfig
from health_server.relay_queue import RelayQueue


def require(condition):
    if not condition:
        raise ValueError('synthetic relay initialization refused')


def validate_environment(config, environ):
    """Pure identity gate; no root, filesystem mutation or cloud access."""
    prefix = 'RM5_INIT_EXPECTED_' if config.synthetic_only else 'OHA_PERSONAL_INIT_EXPECTED_'
    if config.synthetic_only:
        for key, value in {'PROJECT_NAME': 'openhealthagent-rm5-synthetic',
                           'ENVIRONMENT_NAME': 'synthetic', 'SERVICE_NAME': 'relay',
                           'VOLUME_MOUNT_PATH': '/data'}.items():
            require(environ.get('RAILWAY_' + key) == value)
    else:
        for field, forbidden in (
            ('PROJECT_NAME', {'openhealthagent-rm5-synthetic', 'openhealthagent'}),
            ('ENVIRONMENT_NAME', {'synthetic'}), ('SERVICE_NAME', set()),
        ):
            expected = environ.get(prefix + field, '')
            require(isinstance(expected,str) and bool(expected.strip()) and expected not in forbidden
                    and environ.get('RAILWAY_' + field) == expected)
        require(environ.get('RAILWAY_VOLUME_MOUNT_PATH') == '/data')
    for field in ('PROJECT_ID', 'ENVIRONMENT_ID', 'SERVICE_ID', 'VOLUME_ID'):
        expected = environ.get(prefix + field, '')
        require(str(uuid.UUID(expected)) == expected and environ.get('RAILWAY_' + field) == expected)
    require(config.warehouse_id == environ.get(prefix + 'WAREHOUSE_ID'))
    require(config.volume_id == environ.get(prefix + 'QUEUE_VOLUME_ID'))


def initialize(config=None):
    require(os.geteuid() == 0)
    if config is None:
        config = RelayConfig.from_env()
    validate_environment(config, os.environ)
    mounts = [row.split()[4] for row in Path('/proc/self/mountinfo').read_text().splitlines()]
    require(mounts.count('/data') == 1 and not any(p.startswith('/data/') for p in mounts))
    require(not Path('/data').is_symlink())
    fd = os.open('/data', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        info = os.fstat(fd)
        require((info.st_uid, info.st_gid) == (0, 0))
        require(stat.S_IMODE(info.st_mode) in (0o700, 0o755))
        entries = set(os.listdir(fd))
        require(entries <= {'lost+found'})
        if 'lost+found' in entries:
            recovery = os.open('lost+found', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            try:
                recovery_info = os.fstat(recovery)
                require((recovery_info.st_uid, recovery_info.st_gid) == (0, 0))
                require(not recovery_info.st_mode & 0o022 and not os.listdir(recovery))
            finally:
                os.close(recovery)
        # Preserve the platform root and lost+found. Never adopt, migrate, or
        # repair an existing queue; mkdir must create this child exclusively.
        require(config.root == Path('/data/queue'))
        os.mkdir('queue', mode=0o700, dir_fd=fd)
        queue_fd = os.open('queue', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
        try:
            os.fchown(queue_fd, 10001, 10001)
            os.fchmod(queue_fd, 0o700)
            os.fsync(queue_fd)
        finally:
            os.close(queue_fd)
        # A root-owned 0700 mount needs traversal for the non-root runtime.
        # Queue contents remain private; the runtime cannot replace its parent.
        os.fchmod(fd, stat.S_IMODE(info.st_mode) | 0o111)
        os.fsync(fd)
        os.umask(0o077)
        os.setgroups([])
        os.setgid(10001)
        os.setuid(10001)
        require(os.getresuid() == (10001,) * 3 and os.getresgid() == (10001,) * 3 and not os.getgroups())
        RelayQueue.initialize(config)
        RelayQueue(config)
        marker = 'RM5_VOLUME_INITIALIZED' if config.synthetic_only else 'PERSONAL_RELAY_VOLUME_INITIALIZED'
        print(marker + ' uid=10001 gid=10001', flush=True)
    finally:
        os.close(fd)


if __name__ == '__main__':
    config = None
    try:
        config = RelayConfig.from_env()
        initialize(config)
    except Exception:
        sys.exit('personal relay volume initialization refused' if config is not None and not config.synthetic_only
                 else 'RM5 volume initialization refused')
