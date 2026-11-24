"""真实 HealthKit 数据形态的个人密文闭环；数据随机构造，不读取个人健康记录。"""
import asyncio
from copy import deepcopy
from email.utils import formatdate
import errno
from itertools import permutations
import json
import sqlite3
from urllib.parse import urlsplit

import httpx
import pytest

import personal_relay_setup as setup
from test_personal_relay_setup import prepared, uid
from health_server.mac_api import MacAPI
from health_server.mac_config import MacConfig
from health_server.mac_jobs import deterministic_result
from health_server.ingest import IngestRepository
from health_server.mac_keys import KeyUnavailable
from health_server.mac_relay import MacPuller, RelayClient
from health_server.mac_results import MacResultPublisher
from health_server.mac_store import MacWarehouse
from health_server.relay_api import RelayApp
from health_server.relay_config import RelayConfig
from health_server.relay_crypto import b64, canonical, open_result, seal_batch, verify_receipt
from health_server.relay_queue import RelayQueue


def asgi(app, method, path, body=b'', headers=None):
    async def run():
        async with httpx.AsyncClient(transport=httpx.ASGITransport(app=app), base_url='http://127.0.0.1:18787') as client:
            return await client.request(method, path, content=body, headers=headers or {})
    return asyncio.run(run())


@pytest.fixture
def personal_pipeline(prepared, monkeypatch):
    keys, _, _, _, enrollment, final, device, recipient = prepared
    setup.finalize_pairing(final, keys_factory=keys.factory)
    cfg = MacConfig.read(final.output_dir/'owner.json')
    relay_cfg = RelayConfig.from_mapping(json.loads((final.output_dir/'relay-config.json').read_bytes()), final.output_dir/'queue')
    RelayQueue.initialize(relay_cfg)
    clock = [1800000000]
    relay = RelayQueue(relay_cfg, clock=lambda: clock[0])
    app = RelayApp(relay)
    MacWarehouse.initialize(cfg, keys)
    warehouse = MacWarehouse(cfg, keys, clock=lambda: clock[0])
    def exchange(url, method, headers, body):
        assert warehouse.open_connections == 0
        response = asgi(app, method, urlsplit(url).path, body, headers)
        return response.status_code, response.content, formatdate(clock[0], usegmt=True)
    monkeypatch.setattr('health_server.mac_relay.exchange', exchange)
    upload, consumer = relay_cfg.credentials
    client = RelayClient(cfg.relay_origin, cfg.consumer_principal_id, cfg.key_ids['consumer'],
                         lambda: warehouse.credential('consumer'), clock=lambda: clock[0])
    phone = RelayClient(cfg.relay_origin, upload.principal_id, upload.key_id, lambda: upload.secret, clock=lambda: clock[0])
    return keys, device, recipient, warehouse, relay, app, client, phone, clock


def sample(metric, original, value, day, *, external=None, hour='08'):
    return dict(external_uuid=external or uid(), metric_type=metric, original_type=original, operation='upsert',
                value=value, unit='count' if metric == 'steps' else 'count/min',
                start_time=day+'T'+hour+':00:00+08:00', end_time=day+'T'+hour+':10:00+08:00',
                source_name='Apple Watch', source_device='Watch', metadata={'local_test_marker':'PD_S1_PRIVATE_PAYLOAD'})


def batch_for(warehouse):
    return dict(batch_id=uid(), device_id=warehouse.config.pairings[0].device_id, source='healthkit',
                sent_at='2026-11-10T09:00:00+08:00', samples=[
                    sample('steps', 'HKQuantityTypeIdentifierStepCount', 4321, '2026-11-09'),
                    sample('steps', 'HKQuantityTypeIdentifierStepCount', 0, '2026-11-10'),
                    sample('heart_rate_bpm', 'HKQuantityTypeIdentifierHeartRate', 72, '2026-11-09'),
                    sample('heart_rate_bpm', 'HKQuantityTypeIdentifierHeartRate', 88, '2026-11-09', hour='09'),
                ], sleep_segments=[dict(external_uuid=uid(), stage='asleep', operation='upsert',
                    start_time='2026-11-08T23:00:00+08:00', end_time='2026-11-09T07:00:00+08:00',
                    source_name='Apple Watch', metadata={'sleep_summary_date':'2026-11-09'})],
                workouts=[dict(external_uuid=uid(), workout_type='running', operation='upsert',
                    start_time='2026-11-09T18:00:00+08:00', end_time='2026-11-09T18:30:00+08:00',
                    duration_sec=1800, distance_m=5000, total_energy_kcal=300, avg_heart_rate=145)])


def deletion_of(batch):
    deleted = deepcopy(batch)
    deleted['batch_id'] = uid()
    for collection in ('samples', 'workouts', 'sleep_segments'):
        for item in deleted[collection]:
            item['operation'] = 'delete'
    return deleted


def retry_replacement_batches(warehouse, *, cross_timezone=False):
    old = batch_for(warehouse)
    old['samples'] = old['samples'][:1]
    replacement = deepcopy(old)
    replacement.update(batch_id=uid(), sent_at='2026-11-10T01:00:10Z' if cross_timezone else '2026-11-10T09:00:10+08:00')
    for collection in ('samples', 'workouts', 'sleep_segments'):
        replacement[collection][0]['external_uuid'] = uid()
    replacement['samples'][0]['value'] = 123
    replacement['workouts'][0]['distance_m'] = 4000
    deleted = deletion_of(old)
    deleted['sent_at'] = '2026-11-10T09:00:20+08:00'
    return old, replacement, deleted


def assert_retry_replacement(pipeline, old, replacement, *, deleted=False, old_active=False):
    warehouse = pipeline[3]
    facts = {}
    with warehouse.transaction() as db:
        for collection, table in (('samples','health_samples'), ('workouts','health_workouts'),
                                  ('sleep_segments','health_sleep_segments')):
            replacement_id = replacement[collection][0]['external_uuid']
            expected = [(replacement_id,)] + ([(old[collection][0]['external_uuid'],)] if old_active else [])
            assert sorted(db.execute('SELECT external_uuid FROM '+table+' WHERE is_deleted=0').fetchall()) == sorted(expected)
            assert db.execute('SELECT external_uuid FROM '+table+' WHERE is_deleted=1').fetchall() == (
                [(old[collection][0]['external_uuid'],)] if deleted else [])
            facts[table] = db.execute('SELECT * FROM '+table+' WHERE external_uuid=? AND is_deleted=0',
                                      (replacement_id,)).fetchone()
        assert db.execute('SELECT value FROM health_samples WHERE external_uuid=?',
                          (replacement['samples'][0]['external_uuid'],)).fetchone() == (123,)
        assert db.execute('SELECT distance_m FROM health_workouts WHERE external_uuid=?',
                          (replacement['workouts'][0]['external_uuid'],)).fetchone() == (4000,)
        assert db.execute('SELECT stage FROM health_sleep_segments WHERE external_uuid=?',
                          (replacement['sleep_segments'][0]['external_uuid'],)).fetchone() == ('asleep',)
    return facts


def assert_retry_summary(context, result):
    metrics = next(day['metrics'] for day in context['daily_metrics'] if day['date'] == '2026-11-09')
    assert metrics['steps'] == 123 and metrics['workout_distance_km'] == 4 and metrics['sleep_duration_h'] == 8
    day = next(day for day in result['daily_metrics'] if day['date'] == '2026-11-09')
    assert day['steps_x100'] == 12300 and day['sleep_centi_hours'] == 800


@pytest.mark.parametrize('failure', ['ENOSPC', 'KeyUnavailable'])
@pytest.mark.parametrize('same_sent_at', [False, True])
def test_released_old_batch_after_restart_cannot_overwrite_newer_replacement(personal_pipeline, monkeypatch, failure, same_sent_at):
    keys, device, _, warehouse, _, _, client, phone, clock = personal_pipeline
    old, replacement, deleted = retry_replacement_batches(warehouse)
    if same_sent_at:replacement['sent_at'] = old['sent_at']
    pairing = warehouse.config.pairings[0]
    raw = seal_batch(old, pairing, device)
    old_id = phone.request('POST', '/relay/v1/envelopes', raw)['envelope_id']
    original = MacPuller(warehouse, client)
    with monkeypatch.context() as scope:
        def fail(*args, **kwargs):
            if failure == 'KeyUnavailable':raise KeyUnavailable()
            raise OSError(errno.ENOSPC, 'controlled temporary storage failure')
        scope.setattr(IngestRepository, 'ingest_batch', fail)
        assert original.cycle() == 2
    assert original.state == ('paused_key' if failure == 'KeyUnavailable' else 'storage_backoff')
    assert phone.request('GET', '/relay/v1/envelopes/'+old_id)['status'] == 'queued'
    warehouse = MacWarehouse(warehouse.config, keys, clock=lambda:clock[0])
    pipeline = tuple(warehouse if index == 3 else item for index,item in enumerate(personal_pipeline))
    eid, receipt = upload_and_pull(pipeline, replacement)
    assert phone.request('GET', '/relay/v1/envelopes/'+old_id)['status'] == 'queued'
    confirmed = assert_retry_replacement(pipeline, old, replacement)
    assert_retry_summary(*complete_and_fetch(pipeline, eid, receipt))
    clock[0] += 3
    assert MacPuller(warehouse, client).cycle() == 0
    status = phone.request('GET', '/relay/v1/envelopes/'+old_id)
    assert status['status'] == 'committed'
    verify_receipt(canonical(status['receipt']), raw, pairing)
    # Assert B is preserved before delete A arrives, not merely after it.
    assert assert_retry_replacement(pipeline, old, replacement, old_active=True) == confirmed
    complete_and_fetch(pipeline, old_id, status['receipt'])
    eid, receipt = upload_and_pull(pipeline, deleted)
    assert assert_retry_replacement(pipeline, old, replacement, deleted=True) == confirmed
    assert_retry_summary(*complete_and_fetch(pipeline, eid, receipt))


def test_phone_backoff_order_with_cross_timezone_sent_at_preserves_newer_replacement(personal_pipeline):
    old, replacement, deleted = retry_replacement_batches(personal_pipeline[3], cross_timezone=True)
    confirmed = None
    for batch in (replacement, old, deleted):
        eid, receipt = upload_and_pull(personal_pipeline, batch)
        facts = assert_retry_replacement(personal_pipeline, old, replacement,
                                         old_active=batch is old, deleted=batch is deleted)
        if confirmed is None:confirmed = facts
        else:assert facts == confirmed
        context, result = complete_and_fetch(personal_pipeline, eid, receipt)
        if batch is not old:assert_retry_summary(context, result)


def test_late_same_uuid_batch_cannot_regress_freshness_and_enable_old_replacement(personal_pipeline):
    warehouse = personal_pipeline[3]
    old, replacement, deleted = retry_replacement_batches(warehouse)
    stale_same_uuid = deepcopy(replacement)
    stale_same_uuid.update(batch_id=uid(), sent_at='2026-11-10T08:59:50+08:00')
    stale_same_uuid['samples'][0]['value'] = 1
    stale_same_uuid['workouts'][0]['distance_m'] = 100
    for collection in ('samples', 'workouts', 'sleep_segments'):
        stale_same_uuid[collection][0]['metadata'] = {'stale_same_uuid': True}
    confirmed = None
    for index, batch in enumerate((replacement, stale_same_uuid, old, deleted)):
        # Each submission traverses Relay/MacPuller and independently verifies A2.
        eid, receipt = upload_and_pull(personal_pipeline, batch)
        active = assert_retry_replacement(personal_pipeline, old, replacement, deleted=index == 3, old_active=index == 2)
        with warehouse.transaction() as db:
            for collection, table in (('samples','health_samples'), ('workouts','health_workouts'),
                                      ('sleep_segments','health_sleep_segments')):
                assert db.execute('SELECT b.sent_at FROM '+table+' f JOIN ingest_batches b ON b.id=f.last_seen_batch_id '
                                  'WHERE f.external_uuid=? AND f.is_deleted=0',
                                  (replacement[collection][0]['external_uuid'],)).fetchall() == [('2026-11-10T01:00:10+00:00',)]
        if confirmed is None:
            confirmed = active
        else:
            assert active == confirmed
        context, result = complete_and_fetch(personal_pipeline, eid, receipt)
        if index != 2:assert_retry_summary(context, result)


@pytest.mark.parametrize('order', list(permutations(range(3))))
@pytest.mark.parametrize('delivery', ['same_batch', 'separate_batches', 'clock_rollback'])
def test_strict_uuid_replacements_converge_for_every_order(personal_pipeline, order, delivery):
    old, replacement, deleted = retry_replacement_batches(personal_pipeline[3])
    replacement['sent_at'] = old['sent_at']
    deleted['sent_at'] = old['sent_at']
    if delivery == 'clock_rollback':replacement['sent_at'] = '2026-11-10T08:59:50+08:00'
    changes = (old, replacement, deleted)

    def submit(batch):
        eid, receipt = upload_and_pull(personal_pipeline, batch | {'batch_id':uid()})
        return complete_and_fetch(personal_pipeline, eid, receipt)

    if delivery == 'same_batch':
        page = old | {collection:[changes[index][collection][0] for index in order]
                      for collection in ('samples', 'workouts', 'sleep_segments')}
        context, result = submit(page)
    else:
        for index in order:context, result = submit(changes[index])
    assert_retry_replacement(personal_pipeline, old, replacement, deleted=True)
    assert_retry_summary(context, result)
    # New batches retrying A cannot revive it; B and delete A are idempotent.
    for batch in changes:
        context, result = submit(batch)
        assert_retry_replacement(personal_pipeline, old, replacement, deleted=True)
        assert_retry_summary(context, result)
    context, result = submit(deletion_of(replacement))
    with personal_pipeline[3].transaction() as db:
        for collection, table in (('samples','health_samples'), ('workouts','health_workouts'),
                                  ('sleep_segments','health_sleep_segments')):
            assert db.execute('SELECT external_uuid FROM '+table+' WHERE is_deleted=0').fetchall() == []
            assert sorted(db.execute('SELECT external_uuid FROM '+table+' WHERE is_deleted=1').fetchall()) == sorted([
                (old[collection][0]['external_uuid'],), (replacement[collection][0]['external_uuid'],)])
    assert all(not {'steps','workout_count','sleep_duration_h'}.intersection(day['metrics']) for day in context['daily_metrics'])
    assert all(day['steps_x100'] is None and day['sleep_centi_hours'] is None for day in result['daily_metrics'])


def test_same_second_relay_claim_preserves_enqueue_order_before_delete(personal_pipeline):
    _, device, _, w, relay, _, _, phone, _ = personal_pipeline
    batch = batch_for(w); batch['samples'] = batch['samples'][:1]
    old_id = 'ffffffff-ffff-4fff-bfff-ffffffffffff'
    new_id = '00000000-0000-4000-8000-000000000000'
    pairing = w.config.pairings[0]
    pending = [(old_id, batch), (new_id, deletion_of(batch))]
    raw_batches = [(eid, seal_batch(body, pairing, device, envelope_id=eid)) for eid, body in pending]
    for eid, raw in raw_batches:
        assert phone.request('POST', '/relay/v1/envelopes', raw)['envelope_id'] == eid
    consumer = relay.config.credentials[1]
    for eid, raw in raw_batches:
        claim = relay.claim(consumer)
        assert claim['envelope_id'] == eid
        w.accept(canonical(claim['envelope']))
        receipt = w.receipt_for(eid)
        verify_receipt(receipt, raw, pairing)
        committed = relay.submit_receipt(consumer, eid, claim['lease_id'], receipt)
        assert committed['status'] == 'committed'
    with w.transaction() as db:
        for table in ('health_samples', 'health_workouts', 'health_sleep_segments'):
            assert db.execute('SELECT operation,is_deleted FROM '+table).fetchall() == [('delete', 1)]


def test_late_upserts_and_retries_have_valid_a2_without_reviving_deleted_facts(personal_pipeline):
    _, _, _, w, _, _, _, _, _ = personal_pipeline
    old = batch_for(w); old['samples'] = old['samples'][:1]
    deleted = deletion_of(old)
    for batch in (deleted, old, old | {'batch_id':uid()}):
        eid, receipt = upload_and_pull(personal_pipeline, batch)
        context, result = complete_and_fetch(personal_pipeline, eid, receipt)
        # Every unique batch commits and returns independently verified A2,
        # including a late upsert and another batch retrying the old facts.
        for day in context['daily_metrics']:
            assert not {'steps','sleep_duration_h','workout_count'}.intersection(day['metrics'])
        assert all(day['steps_x100'] is None and day['sleep_centi_hours'] is None for day in result['daily_metrics'])
        _, repeated_receipt = upload_and_pull(personal_pipeline, batch)
        assert repeated_receipt['commit_id'] == receipt['commit_id']
    with w.transaction() as db:
        for table in ('health_samples', 'health_workouts', 'health_sleep_segments'):
            assert db.execute('SELECT operation,is_deleted FROM '+table).fetchall() == [('delete', 1)]
        assert db.execute('SELECT count(*) FROM rm3_batches').fetchone() == (3,)
        assert db.execute('SELECT count(*) FROM rm3_receipts').fetchone() == (6,)
        for (raw,) in db.execute('SELECT summary_json FROM health_daily_summary'):
            assert not {'steps','sleep_duration_h','workout_count'}.intersection(json.loads(raw)['metrics'])


def test_new_uuids_at_deleted_times_produce_active_facts_and_encrypted_results(personal_pipeline):
    _, _, _, w, _, _, _, _, _ = personal_pipeline
    old = batch_for(w); old['samples'] = old['samples'][:1]
    eid, receipt = upload_and_pull(personal_pipeline, deletion_of(old))
    complete_and_fetch(personal_pipeline, eid, receipt)
    fresh = deepcopy(old); fresh['batch_id'] = uid()
    for collection in ('samples', 'workouts', 'sleep_segments'):
        for item in fresh[collection]:item['external_uuid'] = uid()
    eid, receipt = upload_and_pull(personal_pipeline, fresh)
    context, result = complete_and_fetch(personal_pipeline, eid, receipt)
    day = next(day for day in context['daily_metrics'] if day['date'] == '2026-11-09')
    assert day['metrics']['steps'] == 4321 and day['metrics']['sleep_duration_h'] == 8
    assert day['metrics']['workout_count'] == 1
    day = next(day for day in result['daily_metrics'] if day['date'] == '2026-11-09')
    assert day['steps_x100'] == 432100 and day['sleep_centi_hours'] == 800
    with w.transaction() as db:
        for table in ('health_samples', 'health_workouts', 'health_sleep_segments'):
            assert sorted(db.execute('SELECT operation,is_deleted FROM '+table).fetchall()) == [('delete', 1), ('upsert', 0)]


@pytest.mark.parametrize('same_page', [True, False])
@pytest.mark.parametrize('delete_first', [True, False])
@pytest.mark.parametrize('collection', ['samples', 'workouts', 'sleep_segments'])
def test_replacement_uuid_survives_old_delete_with_valid_a2(personal_pipeline, collection, delete_first, same_page):
    _, _, _, w, _, _, _, _, _ = personal_pipeline
    source = batch_for(w)
    old = deepcopy(source[collection][0])
    old_id, replacement_id = old['external_uuid'], uid()
    replacement = old | {'external_uuid':replacement_id}
    if collection == 'samples':replacement['value'] = 123
    if collection == 'workouts':replacement['distance_m'] = 4000
    deleted = old | {'operation':'delete'}
    table = {'samples':'health_samples', 'workouts':'health_workouts', 'sleep_segments':'health_sleep_segments'}[collection]
    base = source | {'samples':[], 'workouts':[], 'sleep_segments':[]}

    def submit(items):
        page = base | {'batch_id':uid(), collection:items}
        eid, receipt = upload_and_pull(personal_pipeline, page)
        assert receipt['batch_id'] == page['batch_id']
        return complete_and_fetch(personal_pipeline, eid, receipt)

    def assert_replacement():
        with w.transaction() as db:
            assert db.execute('SELECT external_uuid FROM '+table+' WHERE is_deleted=0').fetchall() == [(replacement_id,)]
            assert db.execute('SELECT external_uuid FROM '+table+' WHERE is_deleted=1').fetchall() == [(old_id,)]
            assert db.execute('SELECT operation FROM '+table+' WHERE external_uuid=?', (old_id,)).fetchone() == ('delete',)
            if collection == 'samples':
                assert db.execute('SELECT value FROM '+table+' WHERE is_deleted=0').fetchone() == (123,)
            elif collection == 'workouts':
                assert db.execute('SELECT distance_m FROM '+table+' WHERE is_deleted=0').fetchone() == (4000,)
            else:
                assert db.execute('SELECT stage,start_time_utc,end_time_utc FROM '+table+' WHERE is_deleted=0').fetchone() == (
                    'asleep', '2026-11-08T15:00:00+00:00', '2026-11-08T23:00:00+00:00')

    def assert_summary(context, result):
        metrics = next(day['metrics'] for day in context['daily_metrics'] if day['date'] == '2026-11-09')
        key, expected = {'samples':('steps',123), 'workouts':('workout_distance_km',4),
                         'sleep_segments':('sleep_duration_h',8)}[collection]
        assert metrics[key] == expected
        with w.transaction() as db:
            persisted = json.loads(db.execute('SELECT summary_json FROM health_daily_summary WHERE local_date=?',
                                             ('2026-11-09',)).fetchone()[0])
            assert persisted['metrics'][key] == expected
        day = next(day for day in result['daily_metrics'] if day['date'] == '2026-11-09')
        assert day['steps_x100'] == (12300 if collection == 'samples' else None)
        assert day['sleep_centi_hours'] == (800 if collection == 'sleep_segments' else None)

    submit([old])
    ordered = [deleted,replacement] if delete_first else [replacement,deleted]
    if same_page:
        context, result = submit(ordered)
    else:
        for item in ordered:context, result = submit([item])
    assert_replacement()
    assert_summary(context, result)
    # Late A, repeated delete A and repeated upsert B all receive verified A2.
    for item in (old, deleted, replacement):
        context, result = submit([item])
        assert_replacement()
        assert_summary(context, result)
    context, result = submit([replacement | {'operation':'delete'}])
    with w.transaction() as db:
        assert db.execute('SELECT external_uuid FROM '+table+' WHERE is_deleted=0').fetchall() == []
        assert sorted(db.execute('SELECT external_uuid FROM '+table+' WHERE is_deleted=1').fetchall()) == sorted([(old_id,),(replacement_id,)])
    removed_metric = {'samples':'steps','workouts':'workout_distance_km','sleep_segments':'sleep_duration_h'}[collection]
    assert all(removed_metric not in day['metrics'] for day in context['daily_metrics'])
    assert all(day['steps_x100'] is None and day['sleep_centi_hours'] is None for day in result['daily_metrics'])


def upload_and_pull(pipeline, batch, *, offline_first=False):
    keys, device, recipient, w, relay, _, client, phone, clock = pipeline
    pairing = w.config.pairings[0]
    raw = seal_batch(batch, pairing, device)
    a1 = phone.request('POST', '/relay/v1/envelopes', raw)
    eid = a1['envelope_id']
    assert a1['status'] == 'queued' and 'receipt' not in a1
    # Repeated upload is idempotent and A1 has no durable Mac commit.
    assert phone.request('POST', '/relay/v1/envelopes', raw) == a1
    with w.transaction() as db:
        assert db.execute('SELECT 1 FROM rm3_receipts WHERE envelope_id=?', (eid,)).fetchone() is None
    puller = MacPuller(w, client)
    if offline_first:
        from health_server.mac_relay import RelayUnavailable
        request = client.request
        def offline(*args):
            raise RelayUnavailable()
        client.request = offline
        assert puller.cycle() == 2
        client.request = request
        clock[0] += 3600
        # A new owner and puller catch up with durable queued ciphertext.
        w = MacWarehouse(w.config, keys, clock=lambda: clock[0])
        puller = MacPuller(w, client)
    assert puller.cycle() == 0 and puller.state == 'stored'
    status = phone.request('GET', '/relay/v1/envelopes/'+eid)
    assert status['status'] == 'committed'
    receipt = status['receipt']
    verify_receipt(canonical(receipt), raw, pairing)
    return eid, receipt


def complete_and_fetch(pipeline, eid, receipt):
    keys, _, recipient, w, _, _, client, phone, clock = pipeline
    app = MacAPI(w, MacPuller(w, client))
    token = b64(keys.load('worker', w.config.key_ids['worker']))
    headers = {'Authorization':'Bearer '+token, 'Content-Type':'application/json'}
    assert asgi(app, 'POST', '/local/v1/tasks/claim', b'{}').status_code == 401
    claim = asgi(app, 'POST', '/local/v1/tasks/claim', b'{}', headers)
    assert claim.status_code == 200
    job = claim.json(); context = job['context']
    assert set(context) == {'protocol','allowed_scope','daily_metrics'}
    assert b'PD_S1_PRIVATE_PAYLOAD' not in canonical(context)
    assert b'external_uuid' not in canonical(context) and b'source_name' not in canonical(context)
    path = '/local/v1/tasks/'+job['job_id']+'/complete'
    # Cross-mode completion cannot be accepted by the personal owner.
    wrong = {'lease_id':job['lease_id'], 'result':deterministic_result(context)}
    assert asgi(app, 'POST', path, canonical(wrong), headers).status_code == 409
    correct = wrong | {'result':deterministic_result(context, personal=True)}
    assert asgi(app, 'POST', path, canonical(correct), headers).status_code == 200
    assert asgi(app, 'POST', path, canonical(correct), headers).status_code == 200
    publisher = MacResultPublisher(w, client)
    assert publisher.cycle() == 0 and publisher.cycle() == 5
    # Result body is ciphertext; authenticated phone read and independent open.
    upload = pipeline[4].config.credentials[0]
    import hashlib
    import hmac
    result_path = '/relay/v1/envelopes/'+eid+'/result'
    stamp = str(clock[0]); nonce = uid()
    message = '\n'.join(['OHA-RELAY-HTTP-v1','GET',result_path,upload.principal_id,upload.key_id,stamp,nonce,hashlib.sha256(b'').hexdigest()])
    signed = {'X-Relay-Principal-Id':upload.principal_id,'X-Relay-Key-Id':upload.key_id,
              'X-Relay-Timestamp':stamp,'X-Relay-Nonce':nonce,'X-Relay-Signature':b64(hmac.digest(upload.secret,message.encode(),'sha256'))}
    response = asgi(pipeline[5], 'GET', result_path, headers=signed)
    assert response.status_code == 200 and response.headers['cache-control'] == 'no-store'
    assert b'PD_S1_PRIVATE_PAYLOAD' not in response.content and b'daily_metrics' not in response.content
    opened = open_result(response.content, w.config.pairings[0], recipient, receipt, now=clock[0])
    return context, opened


def test_personal_full_encrypted_healthkit_shapes_zero_missing_and_restart(personal_pipeline):
    keys, device, _, w, relay, _, client, phone, clock = personal_pipeline
    batch = batch_for(w)
    eid, receipt = upload_and_pull(personal_pipeline, batch, offline_first=True)
    context, result = complete_and_fetch(personal_pipeline, eid, receipt)
    metrics = {row['date']:row['metrics'] for row in context['daily_metrics']}
    assert metrics['2026-11-09']['steps'] == 4321
    assert metrics['2026-11-09']['heart_rate_avg_bpm'] == 80
    assert metrics['2026-11-09']['sleep_duration_h'] == 8
    assert metrics['2026-11-09']['workout_count'] == 1
    assert metrics['2026-11-09']['workout_duration_min'] == 30
    assert metrics['2026-11-10']['steps'] == 0 and 'sleep_duration_h' not in metrics['2026-11-10']
    days = {row['date']:row for row in result['daily_metrics']}
    assert days['2026-11-09'] == {'date':'2026-11-09','steps_x100':432100,'sleep_centi_hours':800}
    assert days['2026-11-10'] == {'date':'2026-11-10','steps_x100':0,'sleep_centi_hours':None}
    # A different encrypted envelope of the same batch retains one commit/job.
    alias, second_receipt = upload_and_pull(personal_pipeline, batch)
    assert alias != eid and second_receipt['commit_id'] == receipt['commit_id']
    with w.transaction() as db:
        assert db.execute('SELECT count(*) FROM health_samples').fetchone() == (4,)
        assert db.execute('SELECT count(*) FROM health_workouts').fetchone() == (1,)
        assert db.execute('SELECT count(*) FROM health_sleep_segments').fetchone() == (1,)
        assert db.execute('SELECT count(*) FROM rm3_jobs').fetchone() == (1,)
        assert db.execute('SELECT count(*) FROM rm3_result_completions').fetchone() == (1,)
        assert db.execute('SELECT count(*) FROM rm3_result_deliveries').fetchone() == (1,)
        assert db.execute('SELECT display_name FROM registered_devices').fetchone() == ('personal relay device',)
        assert set(db.execute("SELECT resource_type FROM audit_log WHERE action LIKE 'worker.%'").fetchall()) == {('personal-warehouse',)}
        assert set(db.execute("SELECT resource_type FROM audit_log WHERE action IN ('relay.batch.commit','relay.result.publish')").fetchall()) == {('relay-commit',)}
    with pytest.raises(sqlite3.DatabaseError):
        with sqlite3.connect(w.db_path) as plain:
            plain.execute('SELECT * FROM health_samples').fetchall()
    for path in w.config.root.iterdir():
        if path.is_file():
            assert b'PD_S1_PRIVATE_PAYLOAD' not in path.read_bytes()
    assert w.open_connections == 0


def test_personal_delete_tombstones_recompute_results_and_remain_idempotent(personal_pipeline):
    _, _, _, w, _, _, _, _, _ = personal_pipeline
    batch = batch_for(w)
    eid, receipt = upload_and_pull(personal_pipeline, batch)
    complete_and_fetch(personal_pipeline, eid, receipt)
    deleted = deepcopy(batch)
    deleted['batch_id'] = uid()
    deleted['samples'] = [deleted['samples'][0]]
    for items in ('samples', 'sleep_segments', 'workouts'):
        for item in deleted[items]:
            item['operation'] = 'delete'
    eid, receipt = upload_and_pull(personal_pipeline, deleted)
    context, result = complete_and_fetch(personal_pipeline, eid, receipt)
    metrics = {row['date']:row['metrics'] for row in context['daily_metrics']}
    assert 'steps' not in metrics['2026-11-09'] and 'sleep_duration_h' not in metrics['2026-11-09']
    assert 'workout_count' not in metrics['2026-11-09']
    day = next(day for day in result['daily_metrics'] if day['date'] == '2026-11-09')
    assert day['steps_x100'] is None and day['sleep_centi_hours'] is None
    upload_and_pull(personal_pipeline, deleted)
    with w.transaction() as db:
        for table in ('health_samples','health_sleep_segments','health_workouts'):
            assert db.execute('SELECT count(*) FROM '+table+" WHERE operation='delete' AND is_deleted=1").fetchone() == (1,)
        assert db.execute('SELECT count(*) FROM rm3_batches').fetchone() == (2,)
        assert db.execute('SELECT count(*) FROM rm3_jobs').fetchone() == (2,)
    w.revoke_device(w.config.pairings[0].device_id, w.config.pairings[0].pairing_epoch)
    w.revoke_credential('worker', w.config.key_ids['worker'])
    with w.transaction() as db:
        assert set(db.execute("SELECT resource_type FROM audit_log WHERE action LIKE 'relay.%revoke'").fetchall()) == {('personal-warehouse',)}


def test_personal_publisher_rechecks_exact_deterministic_result(personal_pipeline):
    from health_server.mac_jobs import MacJobs
    keys, _, _, w, _, _, client, _, clock = personal_pipeline
    batch = batch_for(w)
    eid, receipt = upload_and_pull(personal_pipeline, batch)
    jobs = MacJobs(w)
    token = keys.load('worker', w.config.key_ids['worker'])
    claim = jobs.claim(token)
    jobs.release(claim['job_id'], claim['lease_id'], token)
    clock[0] += 5
    claim = jobs.claim(token)
    good = deterministic_result(claim['context'], personal=True)
    jobs.complete(claim['job_id'], claim['lease_id'], good, token)
    with w.transaction() as db:
        assert db.execute("SELECT resource_type FROM audit_log WHERE action='worker.task.release'").fetchone() == ('personal-warehouse',)
        db.execute('UPDATE rm3_jobs SET result=?', (canonical(deterministic_result(claim['context'])),))
    publisher = MacResultPublisher(w, client)
    assert publisher.cycle() == 2
    with w.transaction() as db:
        assert db.execute('SELECT published,ciphertext FROM rm3_result_deliveries').fetchone() == (0, None)
        db.execute('UPDATE rm3_jobs SET result=?', (canonical(good),))
    assert publisher.cycle() == 0
