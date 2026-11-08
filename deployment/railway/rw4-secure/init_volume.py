"""One-off RW4 synthetic volume initialization. Never starts a network listener."""
import fcntl
import os
from pathlib import Path
import stat
import sys
import uuid


def require(condition):
    if not condition:
        raise ValueError('initialization refused')


def initialize():
    require(os.geteuid() == 0)
    role = os.environ.get('RW4_INIT_ROLE')
    require(role in ('server', 'receiver'))
    mount = '/data' if role == 'server' else '/data/db'
    require(os.environ.get('RAILWAY_PROJECT_NAME') == 'openhealthagent-rw4-synthetic')
    require(os.environ.get('RAILWAY_ENVIRONMENT_NAME') == 'synthetic-secure')
    require(os.environ.get('RAILWAY_SERVICE_NAME') == ('health-server' if role == 'server' else 'rw3-receiver'))
    require(os.environ.get('RAILWAY_VOLUME_MOUNT_PATH') == mount)
    for field in ('PROJECT_ID', 'ENVIRONMENT_ID', 'SERVICE_ID', 'VOLUME_ID'):
        expected = os.environ.get('RW4_INIT_EXPECTED_' + field, '')
        require(str(uuid.UUID(expected)) == expected and os.environ.get('RAILWAY_' + field) == expected)
    if role == 'server':
        from health_server.config import HealthServerConfig
        config = HealthServerConfig.from_env().validate()
        require(config.secure_storage and config.db_path == Path('/data/db/health.db')
                and config.inbox_dir == Path('/data/inbox')
                and config.warehouse_id == os.environ.get('RW4_INIT_EXPECTED_WAREHOUSE_ID'))
    else:
        require(os.environ.get('RW4_METADATA_ONLY') == '1' and not os.environ.get('HEALTH_SERVER_DB_KEY'))
    # An env label alone is not proof of a mounted volume. Reject nested mounts too.
    mounts = [row.split()[4] for row in Path('/proc/self/mountinfo').read_text().splitlines()]
    require(mounts.count(mount) == 1 and not any(p.startswith(mount + '/') for p in mounts))
    require(not any(p.is_symlink() for p in (Path(mount), *Path(mount).parents)))
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    volume = os.open(mount, flags)
    children = []
    try:
        fcntl.flock(volume, fcntl.LOCK_EX | fcntl.LOCK_NB)
        root = os.fstat(volume)
        require((root.st_uid, root.st_gid) == (0, 0) and stat.S_IMODE(root.st_mode) in (0o700, 0o755))
        names = set(os.listdir(volume))
        require(names <= ({'db', 'inbox'} if role == 'server' else set()))
        for name in sorted(names):
            fd = os.open(name, flags, dir_fd=volume)
            children.append(fd)
            info = os.fstat(fd)
            require(info.st_dev == root.st_dev and (info.st_uid, info.st_gid) in ((0, 0), (10001, 10001))
                    and stat.S_IMODE(info.st_mode) in (0o700, 0o755) and not os.listdir(fd))
        # Validate the whole layout before changing anything; never recurse/chown unknown data.
        for fd in children:
            os.fchmod(fd, 0o700)
            os.fchown(fd, 10001, 10001)
        os.fchmod(volume, 0o700)
        os.fchown(volume, 10001, 10001)
        os.umask(0o077)
        os.setgroups([])
        os.setgid(10001)
        os.setuid(10001)
        require(os.getresuid() == (10001,) * 3 and os.getresgid() == (10001,) * 3 and not os.getgroups())
        if role == 'server':
            from health_server.secure_storage import provision
            provision(config)  # Same operation as storage_admin provision, after dropping root.
        else:
            sys.path.insert(0, '/rw3')
            from receiver import initialize as initialize_receiver
            initialize_receiver()
        print('RW4 volume initialized; uid/gid=10001', flush=True)
    finally:
        for fd in children:
            os.close(fd)
        os.close(volume)


if __name__ == '__main__':
    try:
        initialize()
    except Exception:
        sys.exit('RW4 volume initialization refused')
