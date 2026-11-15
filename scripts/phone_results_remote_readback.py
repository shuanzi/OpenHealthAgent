"""Read-only evidence for the allowlisted RM5 result queue, inside its runtime."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import socket
import sqlite3
import sys
import uuid


def need(ok, label):
    if not ok:
        raise ValueError(label)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def uuid_text(value):
    return str(uuid.UUID(value)) == value


def phone_binding(config):
    need(isinstance(config, dict) and config['profile'] == 'relay-results-synthetic'
         and config['synthetic_only'] is True and len(config['pairings']) == 1
         and len(config['credentials']) == 2
         and {item['role'] for item in config['credentials']} == {'upload', 'consumer'},
         'isolated_phone_registration')
    registration = {key: config[key] for key in ('profile', 'warehouse_id', 'volume_id', 'pairings')}
    registration['credentials'] = [{key: value for key, value in item.items() if key != 'secret'}
                                   for item in config['credentials']]
    return sha(json.dumps(registration, sort_keys=True, separators=(',', ':')).encode())


def runtime_environment():
    proc = Path('/proc/1')
    status = dict(line.split(':', 1) for line in proc.joinpath('status').read_text().splitlines()
                  if ':' in line)
    argv = proc.joinpath('cmdline').read_bytes().rstrip(b'\0').split(b'\0')
    need(status['Uid'].split() == status['Gid'].split() == ['10001'] * 4
         and len(argv) == 3 and Path(os.fsdecode(argv[0])).name.startswith('python')
         and argv[1:] == [b'-m', b'health_server.relay_runtime'], 'runtime_identity')
    if os.geteuid() == 0:
        os.setgroups([])
        os.setgid(10001)
        os.setuid(10001)
    need(os.geteuid() == os.getegid() == 10001, 'readback_identity')
    return dict(field.split(b'=', 1) for field in proc.joinpath('environ').read_bytes().split(b'\0') if field)


def readback(scope, phase, sha_expected, phone_config_sha=None, root=Path('/data/queue')):
    require_phone = phase == 'switched'
    revoked = phase in ('revoked', 'switched')
    need(set(scope) == {'warehouse_id', 'volume_id', 'controls', 'consumer'}
         and set(scope['controls']) == {'owner', 'other_device', 'other_epoch'}
         and all(uuid_text(scope[k]) for k in ('warehouse_id', 'volume_id')), 'control_scope')
    environment = runtime_environment()
    live_sha = environment[b'RAILWAY_GIT_COMMIT_SHA'].decode()
    need(re.fullmatch('[0-9a-f]{40}', sha_expected) and live_sha == sha_expected, 'runtime_sha')
    database = root / 'queue.db'
    need(database.is_file() and not root.is_symlink() and not database.is_symlink(), 'queue_path')
    config = json.loads(environment[b'OHA_RELAY_CONFIG'])
    need(config['profile'] == 'relay-results-synthetic' and config['synthetic_only'] is True
         and all(config[k] == scope[k] for k in ('warehouse_id', 'volume_id')), 'runtime_configuration')
    need((phone_binding(config) == phone_config_sha) if require_phone else phone_config_sha is None,
         'phone_registration_binding')
    devices = {(item['device_id'], item['pairing_epoch']) for item in scope['controls'].values()}
    credentials = {(item['principal_id'], item['key_id'])
                   for item in (*scope['controls'].values(), scope['consumer'])}
    envelopes = {item['envelope_id'] for item in scope['controls'].values()}
    need(len(devices) == 3 and len(credentials) == 4 and len(envelopes) == 3
         and all(uuid_text(item) for key in (*devices, *credentials) for item in key)
         and all(uuid_text(item) for item in envelopes), 'isolated_control_owners')
    live_devices = {(item['device_id'], item['pairing_epoch']) for item in config['pairings']}
    live_creds = {(item['principal_id'], item['key_id']) for item in config['credentials']}
    if require_phone:
        need(len(live_devices) == len(config['pairings']) == 1
             and len(live_creds) == len(config['credentials']) == 2
             and {item['role'] for item in config['credentials']} == {'upload', 'consumer'}
             and not live_devices.intersection(devices) and not live_creds.intersection(credentials),
             'isolated_phone_registration')
    else:
        need(live_devices == devices and live_creds == credentials, 'same_control_runtime_scope')

    with sqlite3.connect(database.as_uri() + '?mode=ro', uri=True, timeout=5) as db:
        db.execute('PRAGMA query_only=ON')
        db.execute('BEGIN')
        need(db.execute('SELECT version,warehouse_id,volume_id FROM identity').fetchall()
             == [(2, scope['warehouse_id'], scope['volume_id'])], 'schema_and_queue_identity')
        pairing_rows = set(db.execute('SELECT device_id,epoch,revoked FROM pairings'))
        cred_rows = set(db.execute('SELECT principal_id,key_id,revoked FROM credentials'))
        need(pairing_rows == ({(*device, int(revoked)) for device in devices}
                             | ({(*device, 0) for device in live_devices} if require_phone else set())),
             'durable_pairing_status')
        need(cred_rows == ({(*cred, int(revoked)) for cred in credentials}
                          | ({(*cred, 0) for cred in live_creds} if require_phone else set())),
             'durable_credential_status')
        need({row[0] for row in db.execute('SELECT id FROM envelopes')} == envelopes, 'controls_only')
        results = {}
        for name, item in scope['controls'].items():
            eid = item['envelope_id']
            record = db.execute('SELECT device_id,epoch,state,hash,envelope,receipt FROM envelopes WHERE id=?',
                                (eid,)).fetchone()
            need(record[:5] == (item['device_id'], item['pairing_epoch'], 'committed', item['envelope_sha256'], None)
                 and sha(record[5]) == item['receipt_sha256'], 'durable_a2')
            row = db.execute('SELECT expires_at,body_sha256,body FROM results WHERE envelope_id=?', (eid,)).fetchone()
            if phase == 'private' and name == 'other_epoch':
                need(row is None, 'before_public_result')
            else:
                need(row is not None and row[:2] == (item['expires_at'], item['result_sha256'])
                     and (row[2] is None if revoked else isinstance(row[2], bytes) and sha(row[2]) == row[1]),
                     'durable_result')
            results[name] = {'envelope_id_sha256': sha(eid.encode()), 'receipt_sha256': sha(record[5]),
                             'result_sha256': row[1] if row else None, 'expires_at': row[0] if row else None,
                             'ciphertext_present': bool(row and row[2])}
        if revoked:
            need(db.execute("SELECT count(*) FROM audit WHERE action='credential_revoked'").fetchone() == (4,)
                 and db.execute("SELECT count(*) FROM audit WHERE action='device_revoked'").fetchone() == (3,),
                 'durable_revocation_audit')
    runtime = environment.get(b'RAILWAY_REPLICA_ID') or socket.gethostname().encode()
    deployment = environment.get(b'RAILWAY_DEPLOYMENT_ID')
    return {'status': 'PASS', 'phase': phase, 'sha': live_sha, 'uid': 10001, 'schema': 2,
            'runtime_id_sha256': sha(runtime), 'deployment_id_sha256': sha(deployment) if deployment else None,
            'warehouse_id_sha256': sha(scope['warehouse_id'].encode()),
            'volume_id_sha256': sha(scope['volume_id'].encode()), 'results': results, 'model_calls': 0}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--phase', choices=('private', 'complete', 'revoked', 'switched'))
    parser.add_argument('--reviewed-sha')
    parser.add_argument('--phone-config-sha256')
    parser.add_argument('--fingerprint-phone', action='store_true')
    args = parser.parse_args()
    try:
        raw = sys.stdin.buffer.read(8193)
        need(len(raw) <= 8192, 'bounded_readback_scope')
        value = json.loads(raw)
        if args.fingerprint_phone:
            need(not (args.phase or args.reviewed_sha or args.phone_config_sha256), 'fingerprint_mode')
            print(phone_binding(value))
        else:
            need(args.phase and args.reviewed_sha, 'explicit_readback_mode')
            print(json.dumps(readback(value, args.phase, args.reviewed_sha, args.phone_config_sha256)))
        return 0
    except Exception as error:
        print(json.dumps({'status': 'FAIL', 'error': type(error).__name__}))
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
