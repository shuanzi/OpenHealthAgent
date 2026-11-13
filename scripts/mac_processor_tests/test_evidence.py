"""Focused evidence correctness; native SQLCipher, explicit in-memory test keys."""
import json
import plistlib
import sys
import uuid
from argparse import Namespace
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from test_store import store
from health_server.relay_crypto import seal_batch
from rm5_mac_evidence import snapshot, readonly, match_queued
from rm5_iphone_core import private_json, queued_record, snapshot_queued


def test_each_normal_commit_has_one_redacted_audit_and_consistent_read_only_snapshot(store):
    config, warehouse, keys, _, device, pairing, batch = store
    for payload in (batch, batch | {'batch_id': str(uuid.uuid4()), 'samples': []}):
        raw = seal_batch(payload, pairing, device)
        warehouse.accept(raw)
        warehouse.receipt_for(json.loads(raw)['header']['envelope_id'])
    evidence = snapshot(config, keys)
    assert evidence['status'] == 'PASS'
    assert evidence['batch_count'] == evidence['commit_audit_count'] == 2
    assert all(r['audit_match'] and len(r['audit']) == len(r['jobs']) == len(r['receipts']) == 1 for r in evidence['records'])
    assert batch['batch_id'] not in json.dumps(evidence)
    assert 'RM3_PRIVATE_HEALTH_SENTINEL' not in json.dumps(evidence)
    with readonly(config, keys) as db:
        before = db.total_changes
        with pytest.raises(Exception, match='readonly'):
            db.execute('DELETE FROM audit_log')
        assert db.total_changes == before == 0


@pytest.mark.parametrize('change', ['legacy', 'duplicate', 'wrong_commit'])
def test_missing_or_ambiguous_audit_cannot_pass(store, change):
    config, w, keys, _, device, p, batch = store
    w.accept(seal_batch(batch,p,device))
    with w.transaction() as db:
        if change == 'legacy':db.execute('UPDATE audit_log SET resource_id=NULL')
        elif change == 'wrong_commit':db.execute('UPDATE audit_log SET resource_id=?',(str(uuid.uuid4()),))
        else:db.execute('INSERT INTO audit_log SELECT ?,actor,action,resource_type,resource_id,scope_json,metadata_json,created_at FROM audit_log',(str(uuid.uuid4()),))
    assert snapshot(config,keys)['status']=='PARTIAL'


def test_queue_snapshot_links_phone_bytes_to_each_mac_commit(store, tmp_path, monkeypatch):
    config, w, keys, _, device, p, batch = store
    raw = seal_batch(batch, p, device)
    entry = dict(id=batch['batch_id'], batch=json.dumps(batch).encode(), envelope=raw,
                 envelopeID=json.loads(raw)['header']['envelope_id'], accepted=False)
    from health_server.relay_crypto import b64
    enrollment = dict(warehouse_id=p.warehouse_id, pairing_epoch=p.pairing_epoch,
                      device_id=p.device_id, device_signing_key_id=p.device_signing_key_id,
                      device_public=b64(p.device_public))
    # Use the persisted public mapping (not private keys) to mimic runner enrollment.
    offer = dict(protocol='oha-relay-pairing-v1', origin='https://synthetic-test.up.railway.app',
                 warehouse_id=p.warehouse_id, pairing_epoch=p.pairing_epoch,
                 recipient_key_id=p.recipient_key_id, recipient_public=b64(p.recipient_public),
                 receipt_key_id=p.receipt_key_id, receipt_public=b64(p.receipt_public))
    session = str(uuid.uuid4())
    build_id = str(uuid.uuid4())
    root = tmp_path/'session'; root.mkdir()
    private_json(root/'session.json', dict(session=session, mode='physical', device='fake', offer=json.dumps(offer),
                                         provenance=dict(build_id=build_id)))
    state = dict(build_id=build_id, events=[dict(stage='build_observed'), dict(stage='prepared', enrollment=enrollment),
                                          dict(stage='queued_observed', pending=1)])
    monkeypatch.setattr('rm5_iphone_core.read_status', lambda *a:state)
    contacts = []
    def read_device(*args):
        contacts.append(args)
        if 'files' in args:
            return {'files':[{'relativePath':batch['batch_id']+'.plist'}]}
        assert 'from' in args and 'to' not in args
        Path(args[args.index('--destination')+1]).write_bytes(plistlib.dumps(entry))
    monkeypatch.setattr('rm5_iphone_core.device_json', read_device)
    output = tmp_path/'queued.json'
    snapshot_queued(Namespace(session=root, output=output))
    queued = json.loads(output.read_text())
    assert len(contacts) == 2 and queued['status'] == 'PASS'
    assert batch['batch_id'] not in output.read_text() and 'RM3_PRIVATE_HEALTH_SENTINEL' not in output.read_text()
    w.accept(raw); w.receipt_for(entry['envelopeID'])
    evidence = match_queued(snapshot(config,keys),queued)
    assert evidence['queued_binding'] and evidence['status'] == 'PASS'
    queued['records'][0]['body_sha256'] = '0'*64
    assert match_queued(snapshot(config,keys),queued)['status'] == 'PARTIAL'


@pytest.mark.parametrize('change', [dict(accepted=True), dict(checkpoint=b'pending'),
                                  dict(verifiedReceipt=b'not-queued'), dict(id=str(uuid.uuid4()))])
def test_only_durable_not_yet_accepted_outbox_can_be_reported_as_queued(store, change):
    _, _, _, _, device, p, batch = store
    raw = seal_batch(batch,p,device)
    entry = dict(id=batch['batch_id'], batch=json.dumps(batch).encode(), envelope=raw,
                 envelopeID=json.loads(raw)['header']['envelope_id'], accepted=False)
    with pytest.raises(ValueError): queued_record(entry | change,p)
