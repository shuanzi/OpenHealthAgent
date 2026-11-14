#!/usr/bin/env python3
"""Read-only synthetic Mac commit evidence. No owner registration, network or model calls."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'services/health-server'))
from health_server.mac_config import MacConfig, MacConfigError
from health_server.mac_keys import NativeKeys
from health_server.mac_store import driver


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


@contextmanager
def readonly(config, keys):
    root = config.root
    path = root / 'warehouse.db'
    if (root.is_symlink() or not path.is_file() or (root / '.initializing').exists()
            or any(p.is_symlink() for p in root.iterdir())
            or any(p.stat().st_uid != os.getuid() or p.stat().st_mode & 0o077 for p in (root, path))):
        raise MacConfigError('Private initialized warehouse required')
    key = keys.load('warehouse', config.key_ids['warehouse'])
    if not isinstance(key, bytes) or len(key) != 32:
        raise MacConfigError('Native warehouse key required')
    db = driver().connect(path.resolve().as_uri() + '?mode=ro', uri=True, isolation_level=None)
    try:
        db.execute('PRAGMA key = "x\'' + key.hex() + '\'"')
        db.execute('PRAGMA cipher_memory_security=ON')
        db.execute('PRAGMA temp_store=MEMORY')
        db.execute('PRAGMA query_only=ON')
        cipher = db.execute('PRAGMA cipher_version').fetchone()
        if not cipher or db.execute('PRAGMA journal_mode').fetchone()[0] != 'wal':
            raise MacConfigError('SQLCipher WAL required')
        db.execute('BEGIN')
        if db.execute('SELECT version,warehouse_id,db_key_id FROM rm3_identity WHERE singleton=1').fetchone() != (
                2 if config.results_enabled else 1, config.warehouse_id, config.key_ids['warehouse']):
            raise MacConfigError('Warehouse identity mismatch')
        yield db
    finally:
        db.close()


def snapshot(config, keys):
    with readonly(config, keys) as db:
        batches = db.execute('SELECT device_id,batch_id,body_hash,commit_id,ingest_id FROM rm3_batches ORDER BY commit_id').fetchall()
        audits = db.execute("SELECT id,actor,resource_type,resource_id,scope_json,metadata_json,created_at FROM audit_log WHERE action='relay.batch.commit'").fetchall()
        rows = []
        for device, batch, body_hash, commit, ingest in batches:
            jobs = db.execute('SELECT id,state FROM rm3_jobs WHERE commit_id=?', (commit,)).fetchall()
            receipts = db.execute('SELECT envelope_id,envelope_hash,receipt,posted FROM rm3_receipts WHERE commit_id=?', (commit,)).fetchall()
            linked = [a for a in audits if a[3] == commit]
            valid_audit = (len(linked) == 1 and linked[0][1:3] == ('mac-owner', 'relay-commit')
                           and linked[0][4:6] == ('{}', '{}'))
            ingest_exists = db.execute('SELECT 1 FROM ingest_batches WHERE id=?', (ingest,)).fetchone() is not None
            rows.append(dict(device_sha256=digest(device), batch_sha256=digest(batch), body_sha256=body_hash,
                commit_sha256=digest(commit), ingest_sha256=digest(ingest), ingest_present=ingest_exists,
                jobs=[dict(job_sha256=digest(j), state=s) for j,s in jobs],
                receipts=[dict(envelope_id_sha256=digest(e), envelope_sha256=h, receipt_present=r is not None, posted=bool(p))
                          for e,h,r,p in receipts],
                audit=[dict(id_sha256=digest(a[0]), actor=a[1], resource_type=a[2], created_at=a[6]) for a in linked],
                audit_match=valid_audit,
                association_complete=valid_audit and len(jobs)==1 and bool(receipts) and ingest_exists))
        commits = {row[3] for row in batches}
        unlinked = sum(a[3] not in commits for a in audits)
        return dict(protocol='oha-rm5-commit-evidence-v1', data_class='synthetic', model_calls=0,
                    read_only=True, scope='commit_audit_association', batch_count=len(rows), commit_audit_count=len(audits),
                    unlinked_commit_audits=unlinked, records=rows,
                    status='PASS' if rows and not unlinked and all(r['association_complete'] for r in rows) else 'PARTIAL')


def match_queued(evidence, queued):
    """Bind a new isolated warehouse snapshot to the phone's pre-upload records."""
    from rm5_iphone_core import validate_queued_proof
    validate_queued_proof(queued)
    expected = queued.get('records', [])
    actual = evidence['records']
    matched = (queued.get('status') == 'PASS' and queued.get('data_class') == 'synthetic'
               and bool(expected) and queued.get('batch_count') == len(expected) == len(actual)
               and len({r['batch_sha256'] for r in expected}) == len(expected))
    for row in expected:
        candidates = [a for a in actual if all(a[k] == row[k] for k in
                      ('device_sha256', 'batch_sha256', 'body_sha256'))]
        matched = matched and len(candidates) == 1 and any(
            r['envelope_id_sha256'] == row['envelope_id_sha256']
            and r['envelope_sha256'] == row['envelope_sha256']
            for r in candidates[0]['receipts'])
    return evidence | dict(queued_session=queued.get('session'), queued_binding=bool(matched),
                           status='PASS' if matched and evidence['status'] == 'PASS' else 'PARTIAL')


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--owner-config', type=Path, required=True)
    p.add_argument('--output', type=Path, required=True)
    p.add_argument('--queued-evidence', type=Path,
                   help='Read-only phone Outbox snapshot for exact batch/body/envelope binding')
    args = p.parse_args()
    config = MacConfig.read(args.owner_config)
    value = snapshot(config, NativeKeys(config.helper, config.warehouse_id))
    if args.queued_evidence:
        value = match_queued(value, json.loads(args.queued_evidence.read_text()))
    fd = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'w') as stream:
        json.dump(value, stream, indent=2); stream.write('\n')
    print(json.dumps({k:value[k] for k in ('status','batch_count','commit_audit_count','unlinked_commit_audits')}))
    if value['status'] != 'PASS':
        raise SystemExit(1)


if __name__ == '__main__':
    main()
