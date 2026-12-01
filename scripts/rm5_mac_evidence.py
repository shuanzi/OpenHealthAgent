#!/usr/bin/env python3
"""Read-only synthetic Mac commit evidence. No owner registration, network or model calls."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import sys

from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PublicKey

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'services/health-server'))
from health_server.mac_config import MacConfig, MacConfigError
from health_server.mac_keys import NativeKeys
from health_server.mac_store import driver
from health_server.mac_jobs import deterministic_result
from health_server.mac_results import _hundredths
from health_server.relay_crypto import (RECEIPT_DOMAIN, RECEIPT_FIELDS, canonical, unb64,
                                        valid_uuid, verify_result)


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
        identity=db.execute('SELECT version,warehouse_id,db_key_id FROM rm3_identity WHERE singleton=1').fetchone()
        if (identity is None or identity[0] not in (2 if config.results_enabled else 1,3)
                or identity[1:]!=(config.warehouse_id,config.key_ids['warehouse'])):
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


def result_snapshot(config, keys, order, envelope_id, queued, relay_receipt, *, published=False):
    """Read one fixed order's durable A2, job and publication without opening a writer."""
    valid_uuid(envelope_id)
    pairing, = config.pairings
    if (not config.results_enabled or not pairing.supports_results or order not in (1, 2)
            or queued['device_sha256'] != digest(pairing.device_id)
            or queued['envelope_id_sha256'] != digest(envelope_id)):
        raise ValueError('Unexpected result scope')
    with readonly(config, keys) as db:
        row = db.execute("""
            SELECT b.batch_id,b.body_hash,b.commit_id,b.ingest_id,r.envelope_hash,r.receipt,r.posted,
                   j.state,j.context,j.result,c.completed_at,d.expires_at,d.ciphertext,d.published
            FROM rm3_receipts r JOIN rm3_batches b ON b.commit_id=r.commit_id AND b.device_id=r.device_id
            JOIN rm3_jobs j ON j.commit_id=b.commit_id
            LEFT JOIN rm3_result_completions c ON c.job_id=j.id
            LEFT JOIN rm3_result_deliveries d ON d.commit_id=b.commit_id AND d.envelope_id=r.envelope_id
            WHERE r.envelope_id=? AND r.device_id=? AND r.epoch=?
        """, (envelope_id,pairing.device_id,pairing.pairing_epoch)).fetchone()
        if row is None or not row[6] or (published and not row[13]):
            return None
        (batch_id,body_hash,commit,ingest,envelope_hash,raw_receipt,_,state,raw_context,worker_result,
         completed_at,deadline,ciphertext,_) = row
        if (digest(batch_id) != queued['batch_sha256'] or body_hash != queued['body_sha256']
                or envelope_hash != queued['envelope_sha256'] or raw_receipt != canonical(relay_receipt)):
            raise ValueError('Mac receipt or batch differs from phone and relay')
        expected = dict(protocol='oha-relay-receipt-v1',status='durably_committed',
                        warehouse_id=pairing.warehouse_id,device_id=pairing.device_id,
                        pairing_epoch=pairing.pairing_epoch,batch_id=batch_id,commit_id=commit,
                        envelope_id=envelope_id,envelope_sha256=envelope_hash,receipt_key_id=pairing.receipt_key_id)
        if set(expected) != RECEIPT_FIELDS or {k:v for k,v in relay_receipt.items() if k!='signature'} != expected:
            raise ValueError('A2 identity mismatch')
        Ed25519PublicKey.from_public_bytes(pairing.receipt_public).verify(
            unb64(relay_receipt['signature'],64), RECEIPT_DOMAIN + canonical(expected))

        def audit_for(action):
            return db.execute('SELECT actor,resource_type,scope_json,metadata_json,created_at '
                              'FROM audit_log WHERE action=? AND resource_id=?',(action,commit)).fetchall()

        audit_expected = ('mac-owner','relay-commit','{}','{}')
        commit_audit = audit_for('relay.batch.commit')
        publish_audit = audit_for('relay.result.publish')
        facts = db.execute('SELECT sample_count,workout_count,sleep_segment_count FROM ingest_batches '
                           'WHERE id=? AND device_id=? AND status=\'accepted\'',(ingest,pairing.device_id)).fetchone()
        sample_rows = db.execute("SELECT count(*) FROM health_samples WHERE device_id=? AND first_seen_batch_id=? "
                                 "AND metric_type='steps' AND value=1234 AND is_deleted=0",
                                 (pairing.device_id,ingest)).fetchone()[0]
        sleep_rows = db.execute("SELECT count(*) FROM health_sleep_segments WHERE device_id=? AND first_seen_batch_id=? "
                                "AND stage='rem' AND is_deleted=0 "
                                "AND unixepoch(end_time_utc)-unixepoch(start_time_utc)=3600",
                                (pairing.device_id,ingest)).fetchone()[0]
        phase_facts = ((1,0,0),1,0) if order==1 else ((0,0,1),0,1)
        if (len(commit_audit)!=1 or commit_audit[0][:4]!=audit_expected
                or (facts,sample_rows,sleep_rows)!=phase_facts):
            raise ValueError('Expected the phase-specific synthetic fact and redacted commit audit')
        proof = dict(commit_sha256=digest(commit),envelope_id_sha256=digest(envelope_id),
                     envelope_sha256=envelope_hash,order=order)
        evidence = dict(anchor=proof,job_state=state,commit_audit=True,
                        samples=facts[0],sleep_segments=facts[2],
                        sqlcipher=db.execute('PRAGMA cipher_version').fetchone()[0])
        if not published:
            if state!='queued' or ciphertext is not None or completed_at is not None or publish_audit:
                raise ValueError('Worker had already processed the current A2')
            return evidence
        context = json.loads(raw_context)
        header = verify_result(ciphertext,pairing)['header']
        if (state!='done' or worker_result != canonical(deterministic_result(context))
                or type(completed_at) is not int or not 0 < completed_at <= deadline
                or header['expires_at'] != deadline or header['envelope_id'] != envelope_id
                or len(publish_audit)!=1 or publish_audit[0][:4]!=audit_expected
                or int(publish_audit[0][4]) < completed_at):
            raise ValueError('Failed to link the deterministic job to a published result')
        daily = [dict(date=d['date'], steps_x100=_hundredths(d['metrics'],'steps'),
                      sleep_centi_hours=_hundredths(d['metrics'],'sleep_duration_h'))
                 for d in context['daily_metrics']]
        # Both fixtures cover the same day. The second completed context
        # includes the steps already present in the warehouse.
        expected_sleep = None if order==1 else 100
        if len(daily)!=1 or daily[0]['steps_x100']!=123400 or daily[0]['sleep_centi_hours']!=expected_sleep:
            raise ValueError('Persisted projection differs from the v2 synthetic fixture')
        evidence.update(proof=proof | dict(ciphertext_sha256=hashlib.sha256(ciphertext).hexdigest(),
                                         completed_at=completed_at,daily_metrics=daily),
                        publish_audit=True,expires_at=deadline)
        return evidence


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
