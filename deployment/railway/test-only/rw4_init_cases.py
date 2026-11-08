"""Runs only inside a disposable, offline root container with a fresh /data mount."""
import hashlib
import json
import os
from pathlib import Path
import secrets
import shutil
import stat
import subprocess
import sys
import uuid

ROOT = Path('/data')
ROLE = sys.argv[1]
MODE = sys.argv[2] if len(sys.argv) > 2 else 'full'
MOUNT = '/data' if ROLE == 'server' else '/data/db'
assert os.getuid() == 0 and os.environ.get('RW4_INIT_TEST_ONLY') == '1'
mounted = any(row.split()[4] == MOUNT for row in Path('/proc/self/mountinfo').read_text().splitlines())
assert mounted == (MODE != 'probe-no-mount')
target = Path(MOUNT)
env = dict(os.environ, RW4_INIT_ROLE=ROLE, RAILWAY_PROJECT_NAME='openhealthagent-rw4-synthetic',
           RAILWAY_ENVIRONMENT_NAME='synthetic-secure',
           RAILWAY_SERVICE_NAME='health-server' if ROLE == 'server' else 'rw3-receiver',
           RAILWAY_VOLUME_MOUNT_PATH=MOUNT, RW4_METADATA_ONLY='1')
for name in ('PROJECT_ID', 'ENVIRONMENT_ID', 'SERVICE_ID', 'VOLUME_ID'):
    env['RAILWAY_' + name] = env['RW4_INIT_EXPECTED_' + name] = str(uuid.uuid4())
if ROLE == 'server':
    env.update(HEALTH_SERVER_ENV='test', HEALTH_SERVER_DEPLOYMENT_PROFILE='railway-secure-synthetic',
        HEALTH_SERVER_ENCRYPTION_MODE='sqlcipher', HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE='false',
        HEALTH_SERVER_DB_KEY=secrets.token_hex(32), HEALTH_SERVER_DB_PATH='/data/db/health.db',
        HEALTH_SERVER_INBOX_DIR='/data/inbox', HEALTH_SERVER_WAREHOUSE_ID=str(uuid.uuid4()))
    env['RW4_INIT_EXPECTED_WAREHOUSE_ID'] = env['HEALTH_SERVER_WAREHOUSE_ID']


def reset():
    for p in target.iterdir():
        if p.is_symlink() or not p.is_dir():
            p.unlink()
        else:
            shutil.rmtree(p)
    os.chown(target, 0, 0)
    os.chmod(target, 0o755)


def snapshot():
    result = []
    for p in [target, *sorted(target.rglob('*'))]:
        s = p.lstat()
        content = os.readlink(p) if p.is_symlink() else hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else ''
        result.append((str(p), s.st_uid, s.st_gid, stat.S_IMODE(s.st_mode), content))
    return result


def run(changes=None, uid=None):
    config = dict(env, **(changes or {}))
    def drop():
        os.setgroups([])
        os.setgid(uid)
        os.setuid(uid)
    return subprocess.run([sys.executable, '/opt/rw4/init_volume.py'], env=config,
        text=True, capture_output=True, timeout=15, preexec_fn=drop if uid else None)


if MODE == 'reset-only':
    reset()
    sys.exit(0)
if MODE in ('probe-no-mount', 'probe-readonly'):
    before = snapshot()
    r = run()
    assert r.returncode != 0 and r.stderr.strip() == 'RW4 volume initialization refused'
    assert snapshot() == before
    print(f'PASS {ROLE}: {MODE} refused without mutation')
    sys.exit(0)

count = 0
def reject(label, changes=None, prepare=None, uid=None):
    global count
    reset()
    if prepare:
        prepare()
    before = snapshot()
    r = run(changes, uid)
    assert r.returncode != 0 and r.stderr.strip() == 'RW4 volume initialization refused', label
    assert snapshot() == before, label + ': rejection changed volume'
    assert not env.get('HEALTH_SERVER_DB_KEY', 'never-present') in r.stdout + r.stderr
    count += 1


for field in ('PROJECT_ID', 'ENVIRONMENT_ID', 'SERVICE_ID', 'VOLUME_ID'):
    reject('wrong ' + field, {'RAILWAY_' + field: str(uuid.uuid4())})
    reject('missing expected ' + field, {'RW4_INIT_EXPECTED_' + field: ''})
for field in ('PROJECT_NAME', 'ENVIRONMENT_NAME', 'SERVICE_NAME', 'VOLUME_MOUNT_PATH'):
    reject('wrong ' + field, {'RAILWAY_' + field: 'wrong'})
reject('non-root', uid=10001)
reject('unsafe mode', prepare=lambda: os.chmod(target, 0o777))
reject('wrong owner', prepare=lambda: os.chown(target, 10002, 10002))
reject('unknown file', prepare=lambda: (target/'unexpected').write_text('synthetic'))
reject('platform directory requires review', prepare=lambda: (target/'lost+found').mkdir())
reject('symlink', prepare=lambda: (target/'db').symlink_to('/tmp'))
reject('old warehouse', prepare=lambda: (target/'.rw4-warehouse.json').write_text('{}'))
if ROLE == 'server':
    reject('wrong warehouse', {'RW4_INIT_EXPECTED_WAREHOUSE_ID': str(uuid.uuid4())})
    reject('missing key', {'HEALTH_SERVER_DB_KEY': ''})
    reject('plaintext', {'HEALTH_SERVER_ENCRYPTION_MODE': 'plaintext'})
    reject('production', {'HEALTH_SERVER_ENV': 'production'})
    reject('wrong db path', {'HEALTH_SERVER_DB_PATH': '/tmp/health.db'})
    def old_db():
        (target/'db').mkdir()
        (target/'db/health.db').write_text('synthetic old database')
    reject('existing db', prepare=old_db)
else:
    reject('body retention', {'RW4_METADATA_ONLY': '0'})
    reject('db key in receiver', {'HEALTH_SERVER_DB_KEY': secrets.token_hex(32)})
    reject('existing receipts', prepare=lambda: (target/'receipts.db').write_text('old synthetic receipt'))

reset()
r = run()
assert r.returncode == 0, 'fresh initialization failed: ' + r.stderr
assert r.stdout.strip() == 'RW4 volume initialized; uid/gid=10001', 'unexpected receipt'
assert target.stat().st_uid == 10001 and stat.S_IMODE(target.stat().st_mode) == 0o700
for p in target.rglob('*'):
    assert p.stat().st_uid == p.stat().st_gid == 10001, 'root-owned output'
if ROLE == 'server':
    assert json.loads((target/'.rw4-warehouse.json').read_text())['status'] == 'active'
    assert (target/'db/health.db').read_bytes()[:16] != b'SQLite format 3\x00'
    script = "from health_server.config import HealthServerConfig; from health_server.database import connect; c=connect(HealthServerConfig.from_env()); c.close()"
    def drop():
        os.setgroups([]); os.setgid(10001); os.setuid(10001)
    assert subprocess.run([sys.executable, '-c', script], env=env, preexec_fn=drop, capture_output=True).returncode == 0
else:
    assert (target/'receipts.db').is_file()
before = snapshot()
r = run()
assert r.returncode != 0 and snapshot() == before, 'repeat initialized an existing volume'
if ROLE == 'server':
    reset()
    for name in ('db', 'inbox'):
        (target/name).mkdir(mode=0o755)
    assert run().returncode == 0
    assert all((target/name).stat().st_uid == 10001 for name in ('db', 'inbox'))
print(f'PASS {ROLE}: fresh root mount, non-root output/readback, repeat refused; {count} unchanged-volume negative cases')
