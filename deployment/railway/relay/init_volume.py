"""One-off RM5 bootstrap for an explicitly allowlisted empty Railway volume."""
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


def initialize():
    require(os.geteuid() == 0)
    for key, value in {'PROJECT_NAME': 'openhealthagent-rm5-synthetic',
                       'ENVIRONMENT_NAME': 'synthetic', 'SERVICE_NAME': 'relay',
                       'VOLUME_MOUNT_PATH': '/data'}.items():
        require(os.environ.get('RAILWAY_' + key) == value)
    for field in ('PROJECT_ID', 'ENVIRONMENT_ID', 'SERVICE_ID', 'VOLUME_ID'):
        expected = os.environ.get('RM5_INIT_EXPECTED_' + field, '')
        require(str(uuid.UUID(expected)) == expected and os.environ.get('RAILWAY_' + field) == expected)
    config = RelayConfig.from_env()
    require(config.warehouse_id == os.environ.get('RM5_INIT_EXPECTED_WAREHOUSE_ID'))
    require(config.volume_id == os.environ.get('RM5_INIT_EXPECTED_QUEUE_VOLUME_ID'))
    mounts = [row.split()[4] for row in Path('/proc/self/mountinfo').read_text().splitlines()]
    require(mounts.count('/data') == 1 and not any(p.startswith('/data/') for p in mounts))
    require(not Path('/data').is_symlink())
    fd = os.open('/data', os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        info = os.fstat(fd)
        require((info.st_uid, info.st_gid) == (0, 0))
        require(stat.S_IMODE(info.st_mode) in (0o700, 0o755) and not os.listdir(fd))
        # No recursive chown, cleanup, or automatic repair of an existing queue.
        os.fchmod(fd, 0o700)
        os.fchown(fd, 10001, 10001)
        os.umask(0o077)
        os.setgroups([])
        os.setgid(10001)
        os.setuid(10001)
        require(os.getresuid() == (10001,) * 3 and os.getresgid() == (10001,) * 3 and not os.getgroups())
        RelayQueue.initialize(config)
        RelayQueue(config)
        print('RM5_VOLUME_INITIALIZED uid=10001 gid=10001', flush=True)
    finally:
        os.close(fd)


if __name__ == '__main__':
    try:
        initialize()
    except Exception:
        sys.exit('RM5 volume initialization refused')
