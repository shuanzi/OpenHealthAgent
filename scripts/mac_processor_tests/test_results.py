from dataclasses import replace
import hashlib
import json
from pathlib import Path
import stat
import sys

from cryptography.hazmat.primitives.asymmetric import ed25519, x25519
import pytest

from health_server.mac_config import MacConfig, MacConfigError, RESULTS_PROFILE
from health_server.mac_jobs import MacJobs, deterministic_result
from health_server.mac_results import MacResultPublisher
from health_server.mac_store import MacConflict, MacWarehouse
from health_server.relay_config import pairing_mapping
from health_server.relay_crypto import b64, canonical, open_result, seal_batch
from test_store import store, uid

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from phone_results_mac_session import current_stage, expect_phone_result, session_origins, write_offer
from rm5_iphone_core import validate_offer
from rm5_mac_evidence import digest, result_snapshot


@pytest.fixture
def result_store(store, tmp_path):
    old, _, keys, clock, device, upstream_pairing, batch = store
    result_recipient = x25519.X25519PrivateKey.generate()
    signing_key = ed25519.Ed25519PrivateKey.generate()
    signing_id = uid()
    pairing = pairing_mapping(upstream_pairing) | {
        'result_recipient_key_id': uid(),
        'result_recipient_public': b64(result_recipient.public_key().public_bytes_raw()),
        'result_signing_key_id': signing_id,
        'result_signing_public': b64(signing_key.public_key().public_bytes_raw()),
    }

    def sign_result(key_id, payload):
        assert key_id == signing_id
        return signing_key.sign(payload)

    keys.sign_result = sign_result
    config_data = vars(old) | {
        'profile': RESULTS_PROFILE, 'synthetic_only': True,
        'root': str(tmp_path/'results-warehouse'), 'helper': str(old.helper),
        'key_ids': old.key_ids | {'result_signing': signing_id}, 'pairings': [pairing],
    }
    config = MacConfig.from_mapping(config_data)
    MacWarehouse.initialize(config, keys)
    warehouse = MacWarehouse(config, keys, clock=lambda: clock[0])
    return old, warehouse, keys, clock, device, result_recipient, batch, config_data


def test_result_profile_requires_a_new_pinned_single_phone_warehouse(result_store):
    old, warehouse, keys, _, _, _, _, data = result_store
    config = warehouse.config
    with pytest.raises(MacConflict):
        MacWarehouse(replace(config, root=old.root), keys)
    with pytest.raises(MacConflict):
        MacWarehouse(replace(old, root=config.root), keys)
    another = data['pairings'][0] | {'device_id': uid()}
    with pytest.raises(MacConfigError):
        MacConfig.from_mapping(data | {'pairings': data['pairings'] + [another]})
    changed = MacConfig.from_mapping(data | {'pairings': [another]})
    with pytest.raises(MacConflict):
        MacWarehouse(changed, keys)


def test_only_published_a2_and_done_snapshot_yield_one_immutable_result(result_store):
    _, warehouse, keys, clock, device, recipient, batch, _ = result_store
    cfg = warehouse.config
    pairing, = cfg.pairings
    # A zero measurement stays available; absent sleep must be represented by null.
    batch['samples'][0]['value'] = 0
    payload = seal_batch(batch, pairing, device)
    eid = json.loads(payload)['header']['envelope_id']
    commit_id = warehouse.accept(payload)
    receipt = json.loads(warehouse.receipt_for(eid))
    calls = []

    class Client:
        def request(self, method, path, raw):
            assert warehouse.open_connections == 0
            assert (method, path) == ('POST', f'/relay/v1/envelopes/{eid}/result')
            with warehouse.transaction() as db:
                durable = db.execute('SELECT ciphertext FROM rm3_result_deliveries WHERE commit_id=?',
                                     (commit_id,)).fetchone()[0]
            assert durable == raw
            calls.append(raw)

    publisher = MacResultPublisher(warehouse, Client())
    assert publisher.cycle() == 5 and not calls
    warehouse.mark_posted(eid, receipt_expires_at=clock[0] + 86400)
    assert publisher.cycle() == 5 and not calls
    jobs = MacJobs(warehouse)
    token = keys.load('worker', cfg.key_ids['worker'])
    claim = jobs.claim(token)
    jobs.complete(claim['job_id'], claim['lease_id'], deterministic_result(claim['context']), token)

    alias = seal_batch(batch, pairing, device)
    alias_id = json.loads(alias)['header']['envelope_id']
    assert warehouse.accept(alias) == commit_id
    warehouse.receipt_for(alias_id)
    warehouse.mark_posted(alias_id, receipt_expires_at=clock[0] + 2 * 86400)
    assert publisher.cycle() == 0
    assert publisher.cycle() == 5 and len(calls) == 1
    opened = open_result(calls[0], pairing, recipient, receipt, now=clock[0])
    assert opened['completed_at'] == clock[0]
    assert opened['daily_metrics'] == [
        {'date': '2026-11-08', 'steps_x100': 0, 'sleep_centi_hours': None},
    ]
    assert json.loads(calls[0])['header']['expires_at'] == clock[0] + 86400
    with warehouse.transaction() as db:
        assert db.execute('SELECT envelope_id,published FROM rm3_result_deliveries').fetchall() == [(eid,1)]
        assert db.execute("SELECT resource_id FROM audit_log WHERE action='relay.result.publish'").fetchall() == [(commit_id,)]


def test_missing_result_expiry_does_not_prevent_posted_receipt(result_store):
    _, warehouse, _, _, device, _, batch, _ = result_store
    raw = seal_batch(batch, warehouse.config.pairings[0], device)
    eid = json.loads(raw)['header']['envelope_id']
    warehouse.accept(raw)
    warehouse.receipt_for(eid)
    warehouse.mark_posted(eid)
    with warehouse.transaction() as db:
        assert db.execute('SELECT posted FROM rm3_receipts').fetchone() == (1,)
        assert db.execute('SELECT count(*) FROM rm3_result_deliveries').fetchone() == (0,)


def test_foreign_facts_block_snapshot_without_changing_a2(result_store):
    _, warehouse, keys, clock, device, _, batch, _ = result_store
    raw = seal_batch(batch, warehouse.config.pairings[0], device)
    eid = json.loads(raw)['header']['envelope_id']
    warehouse.accept(raw)
    warehouse.receipt_for(eid)
    warehouse.mark_posted(eid, receipt_expires_at=clock[0] + 86400)
    with warehouse.transaction() as db:
        db.execute('UPDATE health_samples SET device_id=?', (uid(),))
    token = keys.load('worker', warehouse.config.key_ids['worker'])
    with pytest.raises(MacConflict):
        MacJobs(warehouse).claim(token)
    with warehouse.transaction() as db:
        assert db.execute('SELECT posted FROM rm3_receipts').fetchone() == (1,)
        assert db.execute('SELECT state FROM rm3_jobs').fetchone() == ('queued',)


def test_result_evidence_reconciles_phone_a2_job_ciphertext_and_audits(result_store):
    _, warehouse, keys, clock, device, _, batch, _ = result_store
    pairing, = warehouse.config.pairings
    wire = seal_batch(batch,pairing,device)
    eid = json.loads(wire)['header']['envelope_id']
    commit = warehouse.accept(wire)
    receipt = json.loads(warehouse.receipt_for(eid))
    warehouse.mark_posted(eid,receipt_expires_at=clock[0]+86400)
    queued = dict(device_sha256=digest(pairing.device_id),batch_sha256=digest(batch['batch_id']),
                  body_sha256=hashlib.sha256(canonical(batch)).hexdigest(),
                  envelope_id_sha256=digest(eid),envelope_sha256=receipt['envelope_sha256'])
    before = result_snapshot(warehouse.config,keys,1,eid,queued,receipt)
    assert before['anchor']['commit_sha256']==digest(commit) and before['job_state']=='queued'
    with pytest.raises(ValueError,match='phase-specific synthetic fact'):
        result_snapshot(warehouse.config,keys,2,eid,queued,receipt)
    with pytest.raises(ValueError,match='differs'):
        result_snapshot(warehouse.config,keys,1,eid,queued,receipt | {'commit_id':uid()})
    assert result_snapshot(warehouse.config,keys,1,eid,queued,receipt,published=True) is None

    jobs = MacJobs(warehouse)
    worker_key = keys.load('worker',warehouse.config.key_ids['worker'])
    claim = jobs.claim(worker_key)
    jobs.complete(claim['job_id'],claim['lease_id'],deterministic_result(claim['context']),worker_key)
    published = []

    class Client:
        def request(self, method, path, raw):
            published.append(raw)

    assert MacResultPublisher(warehouse,Client()).cycle()==0
    result = result_snapshot(warehouse.config,keys,1,eid,queued,receipt,published=True)
    assert result['publish_audit'] and result['proof']['ciphertext_sha256']==hashlib.sha256(published[0]).hexdigest()
    assert result['proof']['daily_metrics'][0]['steps_x100']==123400 and result['proof']['completed_at']==clock[0]
    with warehouse.transaction() as db:
        db.execute("DELETE FROM audit_log WHERE action='relay.result.publish'")
    with pytest.raises(ValueError,match='deterministic job'):
        result_snapshot(warehouse.config,keys,1,eid,queued,receipt,published=True)


def test_stale_or_mismatched_phone_evidence_cannot_advance():
    session,build = uid(),uid()
    stage = dict(stage='result_before_offline',proof={'order':1},anchors=[{'order':1},{'order':2}],
                 waiting_for_more_recent=True)
    status = dict(session=session,mode='physical-results',build_id=build,events=[{'stage':'build_observed'},stage])
    evidence = current_stage(status,session,build,'result_before_offline')
    expect_phone_result(evidence,stage['anchors'],stage['proof'],waiting=True)
    with pytest.raises(ValueError,match='scope'):
        current_stage(status,session,uid(),'result_before_offline')
    with pytest.raises(ValueError,match='stage'):
        current_stage(status,session,build,'result_second_offline')
    with pytest.raises(ValueError,match='durable Mac'):
        expect_phone_result(evidence,stage['anchors'],{'order':True},waiting=True)


@pytest.mark.parametrize('origin,mac_origin,lan',[
    ('https://relay.synthetic.test','https://relay.synthetic.test',False),
    ('https://relay.local:18443','http://127.0.0.1:8080',True),
])
def test_mac_offer_bytes_are_accepted_by_the_native_iphone_prepare(result_store,tmp_path,origin,mac_origin,lan):
    _,warehouse,_,_,_,_,_,_ = result_store
    pairing = pairing_mapping(warehouse.config.pairings[0])
    offer = dict(protocol='oha-relay-pairing-v2',origin=origin) | {field:pairing[field] for field in (
        'warehouse_id','pairing_epoch','recipient_key_id','recipient_public','receipt_key_id','receipt_public',
        'result_signing_key_id','result_signing_public',
    )}
    path = tmp_path/'offer.json'
    assert session_origins(origin,lan,mac_origin if lan else None)==(origin,mac_origin)
    write_offer(path,offer,origin,allow_lan_origin=lan)
    assert stat.S_IMODE(path.stat().st_mode)==0o600
    assert validate_offer(path.read_text(),'physical-results',expected_origin=origin,allow_lan_origin=lan)==offer
    with pytest.raises(ValueError,match='schema'):
        validate_offer(json.dumps(offer),'physical-results',expected_origin=origin,allow_lan_origin=lan)
    if lan:
        with pytest.raises(ValueError):
            validate_offer(path.read_text(),'physical-results',expected_origin=origin)


@pytest.mark.parametrize('lan,owner',[
    (False,'http://127.0.0.1:8080'),
    (True,None),
    (True,'http://127.0.0.1:18443'),
    (True,'http://192.168.1.40:8080'),
    (True,'https://relay.synthetic.test'),
])
def test_local_mac_transport_requires_explicit_lan_and_fixed_loopback(lan,owner):
    with pytest.raises(ValueError,match='loopback'):
        session_origins('https://relay.local:18443',lan,owner)
