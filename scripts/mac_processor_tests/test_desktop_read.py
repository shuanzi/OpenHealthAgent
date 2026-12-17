"""PD-S2A: native SQLCipher projections, isolation, negative HTTP and WAL concurrency."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from dataclasses import replace
from datetime import datetime, timedelta, timezone
import asyncio
import hashlib
import http.client
import json
import os
from pathlib import Path
import plistlib
import socket
import threading
import time
from types import SimpleNamespace
from urllib.parse import urlencode

import pytest
import uvicorn
from starlette.testclient import TestClient

from health_server.mac_api import MacAPI
from health_server.mac_config import MacConfigError
from health_server.mac_desktop_read import METRICS, STAGES
from health_server.mac_jobs import MacJobs, deterministic_result
from health_server.mac_keys import KeyUnavailable
from health_server.mac_runtime import MacLocalProtocol,local_server_config
from health_server.mac_store import MacWarehouse, MacUnauthorized,MacConflict,DesktopTokenPublicationError
from health_server.relay_crypto import b64, canonical, seal_batch, unb64
from test_store import store, uid
from test_results import result_store


def get(client, path, **kwargs):
    response = client.get('/local/v2/' + path, **kwargs)
    assert response.headers['cache-control'] == 'no-store'
    assert response.headers['x-content-type-options'] == 'nosniff'
    assert not any(name.lower().startswith('access-control-allow-') for name in response.headers)
    return response


@pytest.fixture
def desktop(store, tmp_path):
    cfg, warehouse, keys, clock, device, pairing, batch = store
    output = tmp_path / 'desktop-read.json'
    warehouse.issue_desktop_token(output)
    config = json.loads(output.read_text())
    api = MacAPI(warehouse, SimpleNamespace(state='ready'))
    client = TestClient(api, base_url=f'http://127.0.0.1:{cfg.port}', headers={'Authorization': 'Bearer ' + config['token']})
    return warehouse, keys, api, client, output, config, device, pairing, batch


def data_batch(batch):
    batch = json.loads(json.dumps(batch))
    samples = []
    for index, (metric, _, _, _, _, _) in enumerate(METRICS):
        unit = {'stand_hours': 'min', 'body_fat_percentage': '%'}.get(metric, METRICS[index][3])
        samples.append(dict(external_uuid=uid(), metric_type=metric, operation='upsert', original_type='synthetic', value=120 if metric == 'stand_hours' else index + 1,
                            unit=unit, start_time='2026-11-08T07:00:00+08:00', end_time='2026-11-08T07:05:00+08:00',
                            source_name='Synthetic Watch', source_device='PRIVATE_DEVICE_SENTINEL', source_bundle_id='PRIVATE_BUNDLE_SENTINEL',
                            metadata={'private': 'PRIVATE_METADATA_SENTINEL'}))
    sleep = [dict(external_uuid=uid(), stage=stage, operation='upsert', start_time='2026-11-07T23:00:00+08:00', end_time='2026-11-08T01:00:00+08:00',
                  source_name='Synthetic Watch', metadata={'private': 'PRIVATE_METADATA_SENTINEL'}) for stage in STAGES]
    workout = dict(external_uuid=uid(), workout_type='running', operation='upsert', start_time='2026-11-08T07:00:00+08:00', end_time='2026-11-08T07:30:00+08:00',
                   duration_sec=1800, total_energy_kcal=240.5, distance_m=3000, avg_heart_rate=130, max_heart_rate=150, source_name='Synthetic Watch')
    batch.update(samples=samples, sleep_segments=sleep, workouts=[workout])
    return batch


def ingest(desktop, batch=None):
    w, _, _, _, _, _, device, pairing, source = desktop
    payload = seal_batch(batch or data_batch(source), pairing, device)
    w.accept(payload)
    return json.loads(payload)['header']['envelope_id']


@pytest.mark.parametrize('metric', [item[0] for item in METRICS])
def test_all_thirteen_metric_catalog_trend_and_samples(desktop, metric):
    ingest(desktop)
    _, _, _, client, _, _, _, _, _ = desktop
    catalog = get(client, 'metrics/catalog').json()['items']
    assert [item['metric_type'] for item in catalog] == [item[0] for item in METRICS]
    item = next(item for item in catalog if item['metric_type'] == metric)
    assert item['has_any_samples'] and item['latest_state'] == 'positive'
    trend = get(client, f'metrics/{metric}/trend', params={'from': '2026-11-08', 'to': '2026-11-09'}).json()
    assert trend['points'][0]['state'] == 'positive'
    assert trend['points'][1] == dict(local_date='2026-11-09', state='missing', value=None, min_value=None, max_value=None, sample_count=0)
    samples = get(client, f'metrics/{metric}/samples').json()
    assert samples['items'][0]['value'] == item['latest_value']
    assert samples['items'][0]['source_name'] == 'Synthetic Watch'
    assert samples['items'][0]['local_start_time'].endswith('+08:00')
    assert trend['normalized_unit'] == samples['items'][0]['normalized_unit'] == item['normalized_unit']


@pytest.mark.parametrize('unit,value,expected', [('min', 90, 1.5), ('h', 1.5, 1.5), ('min', 0, 0), ('h', 0, 0)])
def test_stand_hours_unit_aware_no_double_conversion(desktop, unit, value, expected):
    w, _, _, client, _, _, _, _, source = desktop
    batch = data_batch(source)
    batch['samples'] = [item for item in batch['samples'] if item['metric_type'] == 'stand_hours']
    ingest(desktop, batch)
    # Legacy min rows and already-normalized h rows must both be read correctly.
    with w.transaction() as db:db.execute("UPDATE health_samples SET value=?,unit=? WHERE metric_type='stand_hours'", (value, unit))
    result = get(client, 'metrics/stand_hours/trend', params={'from': '2026-11-08', 'to': '2026-11-08'}).json()
    assert result['points'][0]['value'] == expected
    assert result['points'][0]['state'] == ('natural_zero' if expected == 0 else 'positive')
    assert '二次' in result['raw_unit_note']
    assert get(client, 'metrics/stand_hours/samples').json()['items'][0]['value'] == expected


def test_sleep_seven_stages_overlap_cross_day_timezone_and_deletion(desktop):
    w, _, _, client, _, _, _, _, _ = desktop
    ingest(desktop)
    data = get(client, 'sleep/segments', params={'date': '2026-11-08'}).json()
    assert data['attributed_local_date'] == '2026-11-08'
    assert set(item['stage'] for item in data['segments']) == set(STAGES)
    assert all(item['attributed_local_date'] == '2026-11-08' for item in data['segments'])
    assert data['summary']['asleep_total_minutes'] == 120  # four overlapping true stages, union once
    assert all(value == 120 for value in data['summary']['stage_minutes'].values())
    assert all(item['start_time_local'].endswith('+08:00') for item in data['segments'])
    with w.transaction() as db:db.execute("UPDATE health_sleep_segments SET is_deleted=1 WHERE stage IN ('deep','core','rem','asleep')")
    active = get(client, 'sleep/segments').json()
    assert active['summary']['state'] == 'natural_zero' and active['summary']['asleep_total_minutes'] == 0
    deleted = get(client, 'sleep/segments', params={'include_deleted': 'true'}).json()
    assert len(deleted['segments']) == 7 and deleted['summary']['asleep_total_minutes'] == 0
    with w.transaction() as db:db.execute('UPDATE health_sleep_segments SET is_deleted=1')
    assert get(client, 'sleep/segments').json()['summary']['state'] == 'missing'


def test_overview_days_natural_zero_missing_workouts_and_brief(desktop):
    w, _, _, client, _, _, _, _, batch = desktop
    empty = get(client, 'overview').json()
    assert empty['local_date'] is None and empty['brief'] is None
    assert empty['kpis']['steps']['state'] == 'missing'
    batch['samples'][0]['value'] = 0
    ingest(desktop, batch)
    data = get(client, 'overview').json()
    assert data['kpis']['steps']['state'] == 'natural_zero' and data['kpis']['steps']['value'] == 0
    assert data['kpis']['sleep_hours']['value'] is None and data['kpis']['workouts']['count'] is None
    assert data['brief']['provenance'] == 'local_deterministic' and data['brief']['model_label'] is None
    assert data['kpis']['steps']['seven_day_avg'] == 0
    days = get(client, 'days', params={'from': '2026-11-08', 'to': '2026-11-09'}).json()['items']
    assert days[0]['quality'] == 'no_data'
    assert days[1]['steps'] == 0 and days[1]['sleep_hours'] is None and days[1]['quality'] == 'partial_missing'
    assert not (w.config.root / 'unused-inbox').exists()


def test_workout_full_projection_available_types_and_filter(desktop):
    w, _, _, client, _, _, _, _, _ = desktop
    ingest(desktop)
    data = get(client, 'workouts').json()
    assert data['available_types'] == ['running']
    item = data['items'][0]
    assert item['duration_sec'] == 1800 and item['distance_m'] == 3000 and item['avg_heart_rate_bpm'] == 130
    with w.read_snapshot() as db:assert db.execute('SELECT typeof(duration_sec) FROM health_workouts').fetchone()[0]=='integer'
    assert item['timezone_offset'] == '+08:00' and item['display_name'] == '跑步'
    assert get(client, 'workouts', params={'workout_type': 'swimming'}).json()['items'] == []
    with w.transaction() as db:db.execute('UPDATE health_workouts SET is_deleted=1')
    assert get(client, 'workouts').json()['items'] == []
    assert get(client, 'workouts', params={'include_deleted': 'true'}).json()['items'][0]['is_deleted']


def test_pipeline_and_fixed_audit_summaries_with_encrypted_results(result_store, tmp_path):
    _, w, keys, _, device, _, batch, _ = result_store
    pairing, = w.config.pairings
    output = tmp_path / 'desktop.json';w.issue_desktop_token(output)
    cfg = json.loads(output.read_text())
    api = MacAPI(w, SimpleNamespace(state='ready'))
    client = TestClient(api, base_url='http://127.0.0.1', headers={'Authorization': 'Bearer ' + cfg['token']})
    payload = seal_batch(data_batch(batch), pairing, device);eid = json.loads(payload)['header']['envelope_id']
    w.accept(payload);w.receipt_for(eid);w.mark_posted(eid, receipt_expires_at=int(w.clock()) + 7200)
    worker = keys.load('worker', w.config.key_ids['worker'])
    job = MacJobs(w).claim(worker);MacJobs(w).complete(job['job_id'], job['lease_id'], deterministic_result(job['context']), worker)
    with w.transaction() as db:
        db.execute('UPDATE rm3_result_deliveries SET published=1,ciphertext=?,expires_at=?', (b'PRIVATE_CIPHERTEXT_SENTINEL', int(w.clock()) + 3600))
        db.execute("INSERT INTO audit_log VALUES (?,?,?,?,?,?,?,?)", (uid(), 'other', 'private.action', 'PRIVATE_RESOURCE', uid(), '{}', 'PRIVATE_AUDIT_SENTINEL', '2026-11-08T00:00:00Z'))
    pipeline = get(client, 'sync/pipeline').json()
    assert pipeline['counts'] == dict(committed_batches=1, a2_receipts_posted=1, a2_receipts_pending=0, jobs_done=1, jobs_queued_or_leased=0, encrypted_results_published=1)
    assert pipeline['items'][0]['result_published'] and pipeline['items'][0]['job_state'] == 'done'
    events = get(client, 'audit/events').json()['items']
    assert {event['action'] for event in events} >= {'desktop.token.issue', 'relay.batch.commit', 'worker.task.complete'}
    assert all(event['actor'] == 'mac-owner' and 'PRIVATE' not in event['summary'] for event in events)


@pytest.mark.parametrize('path', ['status', 'overview', 'days', 'metrics/catalog', 'metrics/steps/trend', 'metrics/steps/samples', 'sleep/segments', 'workouts', 'sync/pipeline', 'audit/events'])
def test_all_ten_routes_whitelist_no_sensitive_field_or_sentinel(desktop, path):
    w, _, _, client, _, cfg, _, _, source = desktop
    ingest(desktop)
    result = get(client, path)
    assert result.status_code == 200, result.text
    blocked = {'external_uuid', 'metadata_json', 'source_device', 'source_bundle_id', 'device_id', 'warehouse_id', 'pairing_epoch', 'receipt', 'hash', 'context', 'ciphertext', 'error_message', 'digest', 'token', 'key_id'}
    def check(value):
        if isinstance(value, dict):
            assert not set(value) & blocked
            if 'id' in value:assert set(value) == {'id', 'display_name', 'expires_at', 'days_remaining', 'severity', 'observed_at'}
            for item in value.values():check(item)
        if isinstance(value, list):
            for item in value:check(item)
    body = result.json()
    if path == 'status':
        assert body.pop('warehouse_id') == w.config.warehouse_id
    check(body)
    for secret in ('PRIVATE_', cfg['token'], str(w.db_path), source['device_id'], source['samples'][0]['external_uuid']):
        assert secret not in result.text


@pytest.mark.parametrize('bad', [None, '', b64(os.urandom(32)), 'bad', 'x' * 44])
def test_no_or_wrong_token_rejected(desktop, bad):
    _, _, _, client, _, _, _, _, _ = desktop
    headers = {} if bad is None else {'Authorization': 'Bearer ' + bad}
    client.headers.pop('authorization')
    assert get(client, 'status', headers=headers).status_code == 401


def test_issue_rotate_revoke_digest_only_mode_and_no_stdout(desktop, capsys):
    w, _, _, client, path, cfg, _, _, _ = desktop
    assert path.stat().st_mode & 0o777 == 0o600
    assert set(cfg) == {'protocol', 'origin', 'token', 'token_id', 'issued_at'}
    assert len(unb64(cfg['token'])) == 32 and cfg['issued_at'].endswith('Z')
    with w.read_snapshot() as db:
        row = db.execute("SELECT digest FROM rm3_credentials WHERE purpose='desktop_read'").fetchone()
        assert row == (hashlib.sha256(unb64(cfg['token'])).hexdigest(),)
    with pytest.raises(MacConfigError):w.issue_desktop_token(path)
    w.issue_desktop_token(path, rotate=True)
    newer = json.loads(path.read_text())
    assert newer['token'] != cfg['token'] and get(client, 'status').status_code == 401
    client.headers['Authorization'] = 'Bearer ' + newer['token']
    assert get(client, 'status').status_code == 200
    w.revoke_desktop_tokens()
    assert get(client, 'status').status_code == 401
    assert not list(path.parent.glob('.desktop-read-*'))
    assert capsys.readouterr().out == ''


def test_credentials_both_directions_and_revoke_in_another_owner(desktop):
    w, keys, _, client, _, cfg, _, _, _ = desktop
    worker = b64(keys.load('worker', w.config.key_ids['worker']))
    assert get(client, 'status', headers={'Authorization': 'Bearer ' + worker}).status_code == 401
    assert client.post('/local/v1/tasks/claim', content=b'{}').status_code == 401
    assert client.post('/local/v1/tasks/claim', content=b'{}', headers={'Authorization': 'Bearer ' + worker}).status_code == 204
    assert get(client, 'status').status_code == 200
    second = MacWarehouse(w.config, keys)
    second.revoke_desktop_tokens()
    assert get(client, 'status').status_code == 401
    keys.unavailable = True
    assert get(client, 'status').status_code == 401  # revoked digest removed before key loss


def test_paused_key_status_200_data_503_wrong_401_and_recovery(desktop):
    w, keys, _, client, _, _, _, _, _ = desktop
    ingest(desktop)
    assert get(client, 'status').json()['database_ready']
    keys.unavailable = True
    result = get(client, 'status')
    assert result.status_code == 200 and result.json()['runtime_reachable']
    assert result.json()['processor_status'] == 'paused_key' and not result.json()['database_ready']
    assert get(client, 'overview').status_code == 503
    assert get(client, 'overview').json() == {'error': 'paused_key'}
    assert get(client, 'status', headers={'Authorization': 'Bearer ' + b64(os.urandom(32))}).status_code == 401
    cold = MacWarehouse(w.config, keys, allow_paused=True)
    cold_client = TestClient(MacAPI(cold, SimpleNamespace(state='paused_key')), base_url='http://127.0.0.1', headers=dict(client.headers))
    assert get(cold_client, 'status').status_code == 401
    keys.unavailable = False
    assert get(client, 'overview').status_code == 200 and w.open_connections == 0


@pytest.mark.parametrize('headers', [
    {'Host': 'evil.example'}, {'Host': '127.0.0.1.evil'}, {'Host': '127.0.0.2'}, {'Host': '[::1]'},
    {'Host': 'localhost:0'}, {'Host': 'localhost:65536'}, {'Origin': 'https://evil.example'}, {'Origin': 'null'},
    {'Origin': 'http://localhost:18787'}, {'Origin': 'http://127.0.0.1:1'},
])
def test_host_origin_rebinding_and_cross_origin_rejected(desktop, headers):
    _, _, _, client, _, _, _, _, _ = desktop
    assert get(client, 'status', headers=headers).status_code == 403


@pytest.mark.parametrize('query', ['token=x', 'access_token=x', 'Authorization=x', 't%6fken=x', 'limit=0', 'limit=201', 'limit=-1', 'limit=1&limit=2', 'cursor=invalid', 'cursor=', 'from=2026-99-01', 'from=2020-01-01&to=2026-11-08', 'from=2026-11-09&to=2026-11-08', 'include_deleted=yes', 'unknown=x', 'limit=%ZZ'])
def test_query_and_bounded_parameters_rejected(desktop, query):
    _, _, _, client, _, _, _, _, _ = desktop
    assert get(client, 'metrics/steps/samples?' + query).status_code == 400


@pytest.mark.parametrize('path', ['metrics/not_a_metric/trend', 'metrics/not_a_metric/samples', 'days?limit=91', 'metrics/steps/trend?limit=366', 'sync/pipeline?limit=101', 'audit/events?limit=101', 'workouts?limit=201'])
def test_metric_whitelist_and_each_limit(desktop, path):
    _, _, _, client, _, _, _, _, _ = desktop
    assert get(client, path).status_code == 400


@pytest.mark.parametrize('method', ['POST', 'PUT', 'DELETE', 'PATCH', 'OPTIONS', 'HEAD'])
def test_desktop_get_only(desktop, method):
    _, _, _, client, _, _, _, _, _ = desktop
    response = client.request(method, '/local/v2/overview')
    assert response.status_code == 405
    assert response.headers['cache-control'] == 'no-store'
    assert not any(name.startswith('access-control-') for name in response.headers)


def test_rate_and_concurrency_independent_of_v1_and_healthz(desktop):
    _, _, api, client, _, _, _, _, _ = desktop
    api.desktop_active = 4
    assert get(client, 'overview').status_code == 429
    assert client.get('/healthz').json() == {'status': 'ok', 'processor': 'ready'}
    api.desktop_active = 0
    import time
    api.desktop_requests.extend([time.monotonic()] * 240)
    assert get(client, 'overview').json() == {'error': 'rate_limited'}
    assert client.get('/healthz?token=x').status_code == 404  # legacy contract unchanged


def test_keyset_ties_previous_page_and_cursor_filter_binding(desktop):
    w, _, _, client, _, _, _, _, batch = desktop
    batch = data_batch(batch)
    template = batch['samples'][0]
    batch['samples'] = [template | {'external_uuid': uid(), 'value': index} for index in range(17)]
    ingest(desktop, batch)
    seen = [];params = {'limit': 4}
    first = get(client, 'metrics/steps/samples', params=params).json()
    current = first
    while True:
        seen.extend(item['row_cursor_id'] for item in current['items'])
        if not current['next_cursor']:break
        params['cursor'] = current['next_cursor']
        next_page = get(client, 'metrics/steps/samples', params=params).json()
        previous = get(client, 'metrics/steps/samples', params={'cursor': next_page['prev_cursor'], 'limit': 4}).json()
        assert previous['items'] == current['items']
        current = next_page
    assert len(seen) == len(set(seen)) == 17
    cursor = first['next_cursor']
    assert get(client, 'metrics/heart_rate_bpm/samples', params={'cursor': cursor}).status_code == 400
    assert get(client, 'metrics/steps/samples', params={'cursor': cursor, 'include_deleted': 'true'}).status_code == 400
    tampered = ('A' if cursor[0] != 'A' else 'B') + cursor[1:]
    assert get(client, 'metrics/steps/samples', params={'cursor': tampered}).status_code == 400
    with w.read_snapshot() as db:ids = db.execute('SELECT id,external_uuid FROM health_samples').fetchall()
    raw = unb64(cursor)
    assert all(value.encode() not in raw for row in ids for value in row)


def test_days_keyset_contiguous_calendar_no_duplicates(desktop):
    _, _, _, client, _, _, _, _, _ = desktop
    params = {'from': '2026-10-01', 'to': '2026-11-08', 'limit': 7}
    dates = []
    while True:
        data = get(client, 'days', params=params).json()
        dates.extend(item['local_date'] for item in data['items'])
        if not data['next_cursor']:break
        params['cursor'] = data['next_cursor']
    assert len(dates) == len(set(dates)) == 39 and dates == sorted(dates, reverse=True)


def test_large_heart_rate_uses_sql_aggregation_and_bounded_samples(desktop):
    w, _, _, client, _, _, _, _, batch = desktop
    batch = data_batch(batch);batch['samples'] = [item for item in batch['samples'] if item['metric_type'] == 'heart_rate_bpm']
    ingest(desktop, batch)
    with w.transaction() as db:
        sql = 'INSERT INTO health_samples(id,external_uuid,metric_type,original_type,value,unit,start_time_utc,end_time_utc,local_date,timezone,source_id,device_id,operation,is_deleted,metadata_json,first_seen_batch_id,last_seen_batch_id,created_at,updated_at) SELECT ?,?,metric_type,original_type,?,unit,start_time_utc,end_time_utc,local_date,timezone,source_id,device_id,operation,is_deleted,metadata_json,first_seen_batch_id,last_seen_batch_id,created_at,updated_at FROM health_samples WHERE id=?'
        original = db.execute('SELECT id FROM health_samples').fetchone()[0]
        db.executemany(sql, [(uid(), uid(), 60 + index % 100, original) for index in range(20000)])
    trend = get(client, 'metrics/heart_rate_bpm/trend', params={'from': '2026-11-08', 'to': '2026-11-08'})
    assert trend.status_code == 200
    point = trend.json()['points'][0]
    assert point['sample_count'] == 20001 and point['min_value'] == 6 and point['max_value'] == 159
    samples = get(client, 'metrics/heart_rate_bpm/samples', params={'limit': 200}).json()
    assert len(samples['items']) == 200 and samples['total_visible_hint'] == 20001 and samples['has_more']


def test_read_snapshot_never_blocks_ingest_or_a2_and_is_consistent(desktop):
    w, _, _, _, _, _, device, pairing, batch = desktop
    first = seal_batch(batch, pairing, device);eid = json.loads(first)['header']['envelope_id']
    w.accept(first)
    newer = json.loads(json.dumps(batch));newer['batch_id'] = uid();newer['samples'][0]['external_uuid'] = uid()
    def write():
        w.accept(seal_batch(newer, pairing, device));w.receipt_for(eid);w.mark_posted(eid)
    with ThreadPoolExecutor(max_workers=1) as pool:
        with w.read_snapshot() as db:
            assert db.execute('PRAGMA query_only').fetchone()[0] == 1
            assert db.execute('PRAGMA temp_store').fetchone()[0] == 2
            assert db.execute('PRAGMA busy_timeout').fetchone()[0] == 5000
            assert db.execute('SELECT COUNT(*) FROM rm3_batches').fetchone()[0] == 1
            pool.submit(write).result(timeout=3)
            assert db.execute('SELECT COUNT(*) FROM rm3_batches').fetchone()[0] == 1
            with pytest.raises(Exception):db.execute('DELETE FROM rm3_batches')
    with w.read_snapshot() as db:assert db.execute('SELECT COUNT(*) FROM rm3_batches').fetchone()[0] == 2
    assert w.open_connections == 0


def test_reader_does_not_wait_for_owner_write_lock(desktop):
    w, _, _, client, _, _, _, _, _ = desktop
    with w.transaction() as db:
        # owner RLock + BEGIN IMMEDIATE held by this thread; reader runs in ASGI pool.
        result = get(client, 'overview')
        assert result.status_code == 200
    assert w.open_connections == 0


def test_signing_profile_live_metadata_unknown_and_no_fabrication(desktop, tmp_path):
    w, _, _, client, _, _, _, _, _ = desktop
    unknown = get(client, 'status').json()['signing_profiles']
    assert all(row['expires_at'] is None and row['observed_at'] is None and row['severity'] == 'unknown' for row in unknown)
    path = tmp_path / 'profile.plist'
    expiry = datetime.fromtimestamp(w.clock(), timezone.utc) + timedelta(days=2)
    path.write_bytes(plistlib.dumps({'ExpirationDate': expiry.replace(tzinfo=None)}))
    w.config = replace(w.config, signing_profile_paths={'mac': str(path)})
    row = get(client, 'status').json()['signing_profiles'][0]
    assert row['days_remaining'] == 2 and row['severity'] == 'warning' and row['observed_at']
    path.write_bytes(plistlib.dumps({'ExpirationDate': (expiry - timedelta(days=5)).replace(tzinfo=None)}))
    assert get(client, 'status').json()['signing_profiles'][0]['severity'] == 'expired'
    path.write_bytes(plistlib.dumps({'ExpirationDate': (expiry + timedelta(days=10)).replace(tzinfo=None)}))
    assert get(client, 'status').json()['signing_profiles'][0]['severity'] == 'healthy'


def test_admin_desktop_subcommands_no_plaintext_stdout(store, tmp_path, monkeypatch, capsys):
    import health_server.mac_admin as admin
    cfg, w, keys, _, _, _, _ = store
    monkeypatch.setattr(admin.MacConfig, 'read', lambda _: cfg)
    monkeypatch.setattr(admin, 'NativeKeys', lambda *args, **kwargs: keys)
    monkeypatch.setattr(admin, 'MacWarehouse', lambda *args, **kwargs: w)
    output = tmp_path / 'cli.json'
    for command in ('issue', 'rotate', 'revoke'):
        argv = ['admin', '--config', '/synthetic/owner.json', 'desktop-token', command]
        if command != 'revoke':argv += ['--output', str(output)]
        monkeypatch.setattr('sys.argv', argv);admin.main()
        out = capsys.readouterr().out
        assert json.loads(out)['status'] == 'complete'
        assert json.loads(output.read_text())['token'] not in out


def test_old_snapshot_cannot_restore_revoked_digest_in_paused_cache(desktop):
    w, keys, _, _, _, cfg, _, _, _ = desktop
    token = unb64(cfg['token'])
    with w.read_snapshot() as old:
        second = MacWarehouse(w.config, keys)
        second.revoke_desktop_tokens()
        with w.read_snapshot() as fresh:
            with pytest.raises(MacUnauthorized):w.authorize_desktop(fresh, token)
        # A request that began before revocation may finish its own old snapshot,
        # but must never replace the cache populated by the newer snapshot.
        w.authorize_desktop(old, token)
    keys.unavailable = True
    with pytest.raises(MacUnauthorized):w.authorize_desktop_cached(token)


def test_post_commit_publish_failure_retains_stage_and_rotate_recovers(desktop, monkeypatch):
    w, _, _, client, path, cfg, _, _, _ = desktop
    def fail(*args):raise OSError('synthetic file failure')
    with monkeypatch.context() as patch:
        patch.setattr(os, 'replace', fail)
        with pytest.raises(DesktopTokenPublicationError,match='desktop-token rotate'):
            w.issue_desktop_token(path, rotate=True)
    assert json.loads(path.read_text()) == cfg
    assert get(client, 'status').status_code == 401
    stages=list(path.parent.glob('.desktop-read-*'))
    assert len(stages)==1 and stages[0].stat().st_mode&0o777==0o600
    w.issue_desktop_token(path,rotate=True)
    newer=json.loads(path.read_text())
    assert get(client,'status',headers={'Authorization':'Bearer '+newer['token']}).status_code==200
    assert get(client,'status',headers={'Authorization':'Bearer '+json.loads(stages[0].read_text())['token']}).status_code==401


def test_rotate_rejects_non_desktop_file_and_bad_origin(desktop, tmp_path):
    w, _, _, client, _, _, _, _, _ = desktop
    path = tmp_path / 'owner.json';path.write_text('{"profile":"unrelated"}')
    with pytest.raises(MacConfigError):w.issue_desktop_token(path, rotate=True)
    with pytest.raises(MacConfigError):w.issue_desktop_token(tmp_path / 'wrong-origin.json', origin='https://example.com')
    assert path.read_text() == '{"profile":"unrelated"}'
    assert get(client, 'status').status_code == 200


def test_missing_deleted_sample_values_and_unlabeled_source(desktop):
    w, _, _, client, _, _, _, _, batch = desktop
    ingest(desktop, batch)
    with w.transaction() as db:db.execute('UPDATE health_samples SET value=NULL,is_deleted=1,source_id=NULL')
    assert get(client, 'metrics/steps/samples').json()['items'] == []
    row = get(client, 'metrics/steps/samples', params={'include_deleted': 'true'}).json()['items'][0]
    assert row['value'] is None and row['source_name'] == '未标注来源' and row['is_deleted']
    item = get(client, 'metrics/catalog').json()['items'][0]
    assert item['latest_state'] == 'missing' and item['latest_value'] is None


@pytest.mark.parametrize('headers,expected', [
    ([("Host", "localhost"), ("Host", "127.0.0.1")], 403),
    ([("Origin", "http://127.0.0.1:18787"), ("Origin", "http://127.0.0.1:18787")], 403),
    ([("Host", "localhost")], 200),
    ([("Origin", "http://127.0.0.1:18787")], 200),
])
def test_duplicate_headers_and_exact_native_origin(desktop, headers, expected):
    _, _, _, client, _, _, _, _, _ = desktop
    assert get(client, 'status', headers=headers).status_code == expected


def test_profile_expiry_parsing_happens_after_snapshot_close(desktop, monkeypatch):
    w, _, api, client, _, _, _, _, _ = desktop
    def profiles():
        assert w.open_connections == 0
        return []
    monkeypatch.setattr(api.desktop, 'signing_profiles', profiles)
    assert get(client, 'status').status_code == 200


def test_key_loss_during_snapshot_does_not_return_health_payload(desktop, monkeypatch):
    w, keys, api, client, _, _, _, _, _ = desktop
    ingest(desktop)
    query = api.desktop.query
    def lose_key(db, route, params):
        result = query(db, route, params)
        keys.unavailable = True
        return result
    monkeypatch.setattr(api.desktop, 'query', lose_key)
    response = get(client, 'overview')
    assert response.status_code == 503 and response.json() == {'error': 'paused_key'}
    assert w.open_connections == 0


def test_unexpected_storage_failure_never_uses_paused_cache(desktop, monkeypatch):
    w, _, _, client, _, _, _, _, _ = desktop
    from contextlib import contextmanager
    @contextmanager
    def fail():
        raise OSError('PRIVATE_ERROR_SENTINEL')
        yield
    monkeypatch.setattr(w, 'read_snapshot', fail)
    response = get(client, 'status')
    assert response.status_code == 503 and response.json() == {'error': 'local_storage_unavailable'}


@pytest.mark.parametrize('route', ['overview', 'days', 'metrics/catalog', 'metrics/steps/trend', 'metrics/steps/samples', 'sleep/segments', 'workouts', 'sync/pipeline', 'audit/events'])
def test_all_data_routes_paused_key_remain_unavailable(desktop, route):
    _, keys, _, client, _, _, _, _, _ = desktop
    assert get(client, 'status').status_code == 200
    keys.unavailable = True
    result = get(client, route)
    assert result.status_code == 503 and result.json() == {'error': 'paused_key'}


def test_committed_wire_fixture_is_synthetic_and_redacted():
    fixture = Path(__file__).resolve().parents[2] / 'docs/evidence/pd_s2a_backend_wire_samples.json'
    data = json.loads(fixture.read_text())
    assert len(data) == 15 and data['empty_overview']['local_date'] is None
    assert data['nullable_samples']['items'][0]['value'] is None
    assert data['nullable_workouts']['items'][0]['timezone_offset'] is None
    assert data['paused_status']['processor_status'] == 'paused_key'
    blocked = {'token', 'digest', 'external_uuid', 'metadata_json', 'source_device', 'source_bundle_id', 'device_id', 'warehouse_id', 'receipt', 'hash', 'context', 'ciphertext', 'error_message'}
    def check(value):
        if isinstance(value, dict):
            assert not set(value) & blocked
            for item in value.values():check(item)
        elif isinstance(value, list):
            for item in value:check(item)
    check(data)
    assert '/Users/' not in fixture.read_text() and 'PRIVATE_' not in fixture.read_text()


@pytest.fixture
def historical_desktop(desktop):
    w, _, _, _, _, _, _, _, source = desktop
    batch = data_batch(source)
    template = batch['samples'][0]
    workout = batch['workouts'][0]
    sleep = batch['sleep_segments'][0]
    dates = [f'{year}-11-08' for year in range(2020, 2027)]
    batch.update(samples=[template | {'external_uuid': uid(), 'start_time': stamp + 'T07:00:00+08:00', 'end_time': stamp + 'T07:05:00+08:00'} for stamp in dates],
                 workouts=[workout | {'external_uuid': uid(), 'start_time': stamp + 'T07:00:00+08:00', 'end_time': stamp + 'T07:30:00+08:00'} for stamp in dates],
                 sleep_segments=[sleep | {'external_uuid': uid(), 'start_time': stamp + 'T01:00:00+08:00', 'end_time': stamp + 'T02:00:00+08:00'} for stamp in dates])
    ingest(desktop, batch)
    return desktop, dates


@pytest.mark.parametrize('route,field', [('days', 'local_date'), ('metrics/steps/samples', 'local_date'), ('workouts', 'local_date')])
def test_unbounded_history_keyset_covers_years_without_date_window(historical_desktop, route, field):
    desktop, dates = historical_desktop
    _, _, _, client, _, _, _, _, _ = desktop
    observed = []
    params = {'limit': 2}
    while True:
        result = get(client, route, params=params)
        assert result.status_code == 200, result.text
        page = result.json()
        observed.extend(item[field] for item in page['items'])
        if not page['next_cursor']:break
        params['cursor'] = page['next_cursor']
    assert observed == dates[::-1] and len(observed) == len(set(observed))


@pytest.mark.parametrize('route', ['days', 'metrics/steps/samples', 'workouts', 'metrics/steps/trend'])
def test_one_sided_range_does_not_invent_a_366_day_cutoff(historical_desktop, route):
    desktop, dates = historical_desktop
    _, _, _, client, _, _, _, _, _ = desktop
    response = get(client, route, params={'from': '2019-01-01'})
    assert response.status_code == 200
    rows = response.json().get('items', response.json().get('points'))
    assert {row['local_date'] for row in rows} == set(dates)
    assert get(client, route, params={'from': '2019-01-01', 'to': '2026-12-31'}).status_code == 400


def test_trend_entire_history_returns_latest_ingested_days_not_calendar_window(historical_desktop):
    desktop, dates = historical_desktop
    _, _, _, client, _, _, _, _, _ = desktop
    points = get(client, 'metrics/steps/trend', params={'limit': 3}).json()['points']
    assert [point['local_date'] for point in points] == dates[-3:]
    assert all(point['state'] == 'positive' and point['sample_count'] == 1 for point in points)
    missing = get(client, 'metrics/hrv_ms/trend', params={'limit': 365}).json()['points']
    assert missing == []  # no samples of this metric anywhere; explicit ranges fill missing days


def test_sleep_available_dates_include_old_history_latest_default(historical_desktop):
    desktop, dates = historical_desktop
    _, _, _, client, _, _, _, _, _ = desktop
    result = get(client, 'sleep/segments').json()
    assert result['attributed_local_date'] == dates[-1] and result['available_dates'] == dates[::-1]
    assert len(result['segments']) == 1
    ancient = get(client, 'sleep/segments', params={'date': dates[0]}).json()
    assert ancient['attributed_local_date'] == dates[0] and len(ancient['segments']) == 1


def test_sleep_date_picker_cap_is_disclosed_and_old_dates_remain_queryable(desktop):
    _, _, _, client, _, _, _, _, source = desktop
    batch = data_batch(source)
    template = batch['sleep_segments'][0]
    dates = [(datetime(2020, 1, 1) + timedelta(days=offset)).date().isoformat() for offset in range(370)]
    batch.update(samples=[], workouts=[], sleep_segments=[template | {'external_uuid': uid(), 'start_time': stamp + 'T01:00:00+08:00', 'end_time': stamp + 'T02:00:00+08:00'} for stamp in dates])
    ingest(desktop, batch)
    response = get(client, 'sleep/segments').json()
    assert len(response['available_dates']) == 365 and response['available_dates'] == dates[-365:][::-1]
    assert '最近 365' in response['attribution_rule_note']
    assert get(client, 'sleep/segments', params={'date': dates[0]}).json()['segments'][0]['attributed_local_date'] == dates[0]


def test_daily_quality_complete_and_contains_natural_zero(desktop):
    w, _, _, client, _, _, _, _, _ = desktop
    ingest(desktop)
    assert get(client, 'days').json()['items'][0]['quality'] == 'complete'
    with w.transaction() as db:db.execute("UPDATE health_samples SET value=0 WHERE metric_type='steps'")
    item = get(client, 'days').json()['items'][0]
    assert item['quality'] == 'contains_zero' and item['steps'] == 0 and not item['quality_notes']


def test_sparse_metric_history_is_not_hidden_by_other_metrics_newer_dates(historical_desktop):
    desktop, dates = historical_desktop
    w, _, _, client, _, _, _, _, _ = desktop
    with w.transaction() as db:
        original = db.execute("SELECT id FROM health_samples WHERE metric_type='steps' LIMIT 1").fetchone()[0]
        sql = 'INSERT INTO health_samples(id,external_uuid,metric_type,original_type,value,unit,start_time_utc,end_time_utc,local_date,timezone,source_id,device_id,operation,is_deleted,metadata_json,first_seen_batch_id,last_seen_batch_id,created_at,updated_at) SELECT ?,?,\'heart_rate_bpm\',original_type,60,\'bpm\',start_time_utc,end_time_utc,?,timezone,source_id,device_id,operation,is_deleted,metadata_json,first_seen_batch_id,last_seen_batch_id,created_at,updated_at FROM health_samples WHERE id=?'
        db.executemany(sql, [(uid(), uid(), (datetime(2027, 1, 1) + timedelta(days=offset)).date().isoformat(), original) for offset in range(400)])
    points = get(client, 'metrics/steps/trend', params={'limit': 365}).json()['points']
    assert [point['local_date'] for point in points] == dates


def test_unclassified_sleep_does_not_invent_zero_for_unobserved_stages(desktop):
    _, _, _, client, _, _, _, _, source = desktop
    batch = data_batch(source)
    batch['sleep_segments'] = [row for row in batch['sleep_segments'] if row['stage'] == 'asleep']
    ingest(desktop, batch)
    summary = get(client, 'sleep/segments').json()['summary']
    assert summary['asleep_total_minutes'] == 120 and summary['stage_minutes']['asleep'] == 120
    assert summary['stage_minutes']['deep'] is None and summary['stage_minutes']['rem'] is None
    assert summary['in_bed_minutes'] is None and summary['awake_minutes'] is None
    assert get(client, 'overview').json()['kpis']['sleep_hours']['stages']['deep_min'] is None


class WireClient:
    """Literal request targets and raw response headers over a real TCP socket."""
    def __init__(self,port,token):
        self.port=port;self.token=token

    def request(self,method,path,*,params=None,headers=None,body=None):
        target=path+('?' + urlencode(params) if params else '')
        values={'Authorization':'Bearer '+self.token}|(headers or {})
        connection=http.client.HTTPConnection('127.0.0.1',self.port,timeout=5)
        try:
            connection.request(method,target,body=body,headers=values)
            response=connection.getresponse();raw=response.read()
            return SimpleNamespace(status_code=response.status,headers=response.headers,
                                   text=raw.decode(),json=lambda:json.loads(raw))
        finally:connection.close()

    def get(self,path,**kwargs):return self.request('GET',path,**kwargs)


@contextmanager
def tcp_listener(api,token,*,protocol=None):
    config=local_server_config(api)
    assert config.http is MacLocalProtocol
    if protocol is not None:config.http=protocol
    server=uvicorn.Server(config)
    errors=[]
    with socket.create_server(('127.0.0.1',0)) as listener:
        def run():
            try:asyncio.run(server.serve(sockets=[listener]))
            except BaseException as error:errors.append(error)
        thread=threading.Thread(target=run,daemon=True);thread.start()
        try:
            deadline=time.monotonic()+5
            while not server.started and not errors and time.monotonic()<deadline:time.sleep(.005)
            assert server.started and not errors,'real Mac listener failed to start'
            yield WireClient(listener.getsockname()[1],token)
        finally:
            server.should_exit=True;thread.join(5)
            assert not thread.is_alive() and not errors


@pytest.mark.parametrize('target',[
    'status?', 'overview?date=2026-11-08', 'days?limit=1', 'metrics/catalog?',
    'metrics/steps/trend?from=2026-11-08&to=2026-11-09&limit=2',
    'metrics/steps/samples?include_deleted=true&limit=1', 'sleep/segments?date=2026-11-08&include_deleted=true',
    'workouts?workout_type=running&limit=1&include_deleted=true', 'sync/pipeline?limit=1', 'audit/events?limit=1',
])
def test_real_tcp_all_ten_query_routes_and_exact_v2_headers(desktop,target):
    _,_,api,_,_,cfg,_,_,_=desktop
    ingest(desktop)
    with tcp_listener(api,cfg['token']) as client:
        response=client.get('/local/v2/'+target)
    assert response.status_code==200,response.text
    assert response.headers.get_all('Cache-Control')==['no-store']
    assert response.headers.get_all('X-Content-Type-Options')==['nosniff']
    assert not any(name.lower().startswith('access-control-allow-') for name in response.headers)


@pytest.mark.parametrize('target,expected',[
    ('overview?token=forbidden',400),('status?limit=1',400),('metrics/catalog?limit=1',400),
    ('metrics/steps/samples?limit=201',400),('overview?date=2026-11-08',401),
])
def test_real_tcp_query_reaches_desktop_validation(desktop,target,expected):
    _,_,api,_,_,cfg,_,_,_=desktop
    token=cfg['token'] if expected!=401 else b64(os.urandom(32))
    with tcp_listener(api,token) as client:response=client.get('/local/v2/'+target)
    assert response.status_code==expected
    assert response.json()['error']!='relay_request_rejected'
    assert response.headers.get_all('Cache-Control')==['no-store']
    assert response.headers.get_all('X-Content-Type-Options')==['nosniff']


def test_real_tcp_cursor_limit_deleted_and_ingest_concurrency(desktop):
    w,_,api,_,_,cfg,_,_,source=desktop
    for year in (2020,2023,2026):
        batch=data_batch(source);batch['batch_id']=uid()
        for collection in ('samples','sleep_segments','workouts'):
            for row in batch[collection]:
                for key in ('start_time','end_time'):row[key]=row[key].replace('2026-',str(year)+'-')
        ingest(desktop,batch)
    with w.transaction() as db:db.execute("UPDATE health_samples SET is_deleted=1 WHERE metric_type='steps' AND local_date='2020-11-08'")
    with tcp_listener(api,cfg['token']) as client:
        for route,expected in (('days',3),('metrics/steps/samples',3),('workouts',3),('sync/pipeline',3),('audit/events',4)):
            params={'limit':1}
            if route=='metrics/steps/samples':params['include_deleted']='true'
            seen=[]
            while True:
                response=get(client,route,params=params)
                assert response.status_code==200,response.text
                page=response.json();seen.extend(page['items'])
                assert response.headers.get_all('Cache-Control')==['no-store']
                if not page['next_cursor']:break
                params['cursor']=page['next_cursor']
            assert len(seen)==expected
        assert get(client,'metrics/steps/samples').json()['total_visible_hint']==2
        with w.transaction() as db:
            original=db.execute("SELECT id FROM health_samples WHERE metric_type='heart_rate_bpm' LIMIT 1").fetchone()[0]
            sql='INSERT INTO health_samples(id,external_uuid,metric_type,original_type,value,unit,start_time_utc,end_time_utc,local_date,timezone,source_id,device_id,operation,is_deleted,metadata_json,first_seen_batch_id,last_seen_batch_id,created_at,updated_at) SELECT ?,?,metric_type,original_type,value,unit,start_time_utc,end_time_utc,local_date,timezone,source_id,device_id,operation,is_deleted,metadata_json,first_seen_batch_id,last_seen_batch_id,created_at,updated_at FROM health_samples WHERE id=?'
            db.executemany(sql,[(uid(),uid(),original) for _ in range(250)])
        with ThreadPoolExecutor(max_workers=2) as pool:
            with w.read_snapshot():
                future=pool.submit(ingest,desktop)
                response=pool.submit(get,client,'metrics/heart_rate_bpm/samples',params={'limit':200}).result(timeout=3)
                assert response.status_code==200
                assert len(response.json()['items'])==200 and response.json()['has_more']
                future.result(timeout=3)


def test_real_tcp_legacy_response_headers_and_query_rejection_exact_baseline(desktop):
    from health_server.relay_runtime import RelayProtocol
    w,keys,api,_,_,cfg,_,_,_=desktop
    worker=b64(keys.load('worker',w.config.key_ids['worker']))
    def responses(client):
        return [client.get('/healthz'),client.request('POST','/local/v1/tasks/claim',body=b'{}',headers={'Authorization':'Bearer '+worker}),
                client.get('/healthz?'),client.request('POST','/local/v1/tasks/claim?limit=1',body=b'{}')]
    with tcp_listener(api,cfg['token'],protocol=RelayProtocol) as client:baseline=responses(client)
    with tcp_listener(api,cfg['token']) as client:actual=responses(client)
    for old,new in zip(baseline,actual):
        assert old.status_code==new.status_code and old.text==new.text
        assert [(k.lower(),v) for k,v in old.headers.items() if k.lower()!='date']==[(k.lower(),v) for k,v in new.headers.items() if k.lower()!='date']
        assert not new.headers.get_all('X-Content-Type-Options')
    assert actual[0].headers.get_all('Cache-Control')==['no-store']
    assert actual[1].status_code==204 and actual[1].headers.get_all('Cache-Control')==['no-store']
    assert actual[2].json()==actual[3].json()=={'error':'relay_request_rejected'}
    assert not actual[2].headers.get_all('Cache-Control')


@pytest.mark.parametrize('entry',['v1','v2','puller'])
def test_cold_locked_new_owner_rebinds_before_first_access(store,tmp_path,entry):
    import health_server.mac_store as storage
    old,_,keys,clock,_,_,_=store
    config=replace(old,root=tmp_path/('cold-'+entry))
    MacWarehouse.initialize(config,keys)
    secret=os.urandom(32)
    db=storage.connect_cipher(config.root/'warehouse.db',keys.load('warehouse',config.key_ids['warehouse']))
    db.execute("INSERT INTO rm3_credentials(purpose,key_id,digest) VALUES ('desktop_read',?,?)",(uid(),hashlib.sha256(secret).hexdigest()));db.close()
    keys.unavailable=True
    cold=MacWarehouse(config,keys,clock=lambda:clock[0],allow_paused=True)
    assert not cold._owner_bound
    keys.unavailable=False
    api=MacAPI(cold,SimpleNamespace(state='ready'))
    client=TestClient(api,base_url='http://127.0.0.1',headers={'Authorization':'Bearer '+b64(secret)})
    if entry=='v1':
        worker=b64(keys.load('worker',config.key_ids['worker']))
        assert client.post('/local/v1/tasks/claim',content=b'{}',headers={'Authorization':'Bearer '+worker}).status_code==204
    elif entry=='v2':assert get(client,'status').status_code==200
    else:
        from health_server.mac_relay import MacPuller
        MacPuller(cold).ready()
    assert cold._owner_bound
    assert cold.credential('consumer')==keys.load('consumer',config.key_ids['consumer'])
    with cold.read_snapshot() as db:
        assert db.execute('SELECT COUNT(*) FROM rm3_pairings').fetchone()[0]==len(config.pairings)
        assert db.execute("SELECT COUNT(*) FROM rm3_credentials WHERE purpose='consumer'").fetchone()[0]==1
    assert get(client,'overview').status_code==200


def test_cold_partially_unlocked_owner_does_not_cache_desktop_credentials(desktop, monkeypatch):
    warehouse, keys, _, _, _, token_config, _, _, _ = desktop
    load_key = keys.load

    def load_without_recipient(purpose, key_id):
        if purpose == 'recipient':
            raise KeyUnavailable()
        return load_key(purpose, key_id)

    with monkeypatch.context() as patch:
        patch.setattr(keys, 'load', load_without_recipient)
        cold = MacWarehouse(warehouse.config, keys, allow_paused=True)
        client = TestClient(MacAPI(cold, SimpleNamespace(state='ready')), base_url=token_config['origin'],
                            headers={'Authorization': 'Bearer ' + token_config['token']})
        denied = get(client, 'status')
        assert denied.status_code == 401
        assert denied.json() == {'error': 'unauthorized'}
        assert not cold._owner_bound and cold._desktop_digests == ()

    ready = get(client, 'status')
    assert ready.status_code == 200 and ready.json()['database_ready']
    assert cold._owner_bound

    keys.unavailable = True
    paused = get(client, 'status')
    assert paused.status_code == 200 and paused.json()['processor_status'] == 'paused_key'
    assert not paused.json()['database_ready']


@pytest.mark.parametrize('entry',['v1','v2','puller'])
def test_cold_locked_existing_owner_rechecks_config_after_unlock(store,entry):
    config,_,keys,_,_,_,_=store
    changed=replace(config,pairings=(replace(config.pairings[0],recipient_public=os.urandom(32)),))
    keys.unavailable=True
    cold=MacWarehouse(changed,keys,allow_paused=True)
    keys.unavailable=False
    api=MacAPI(cold,SimpleNamespace(state='ready'))
    client=TestClient(api,base_url='http://127.0.0.1',headers={'Authorization':'Bearer '+b64(os.urandom(32))})
    if entry=='v1':assert client.post('/local/v1/tasks/claim',content=b'{}').status_code==409
    elif entry=='v2':assert get(client,'status').status_code==503
    else:
        from health_server.mac_relay import MacPuller
        with pytest.raises(MacConflict):MacPuller(cold).ready()
    assert not cold._owner_bound
    with pytest.raises(MacConflict):cold.credential('consumer')


@pytest.mark.parametrize('rotate',[False,True])
@pytest.mark.parametrize('failure',['commit','key_recheck'])
def test_token_commit_failure_never_publishes_or_overwrites_config(desktop,tmp_path,monkeypatch,rotate,failure):
    import health_server.mac_store as storage
    w,keys,_,client,original,cfg,_,_,_=desktop
    output=original if rotate else tmp_path/'new-issue.json'
    before=original.read_bytes()
    with monkeypatch.context() as patch:
        if failure=='commit':
            connect=storage.connect_cipher
            class RejectCommit:
                def __init__(self,db):self.db=db
                def __getattr__(self,name):return getattr(self.db,name)
                def commit(self):raise storage.driver().OperationalError('synthetic commit rejected')
            patch.setattr(storage,'connect_cipher',lambda *args,**kwargs:RejectCommit(connect(*args,**kwargs)))
        else:
            load=keys.load;calls=[0]
            def deny_recheck(purpose,key_id):
                if purpose=='warehouse':
                    calls[0]+=1
                    if calls[0]==2:raise KeyUnavailable()
                return load(purpose,key_id)
            patch.setattr(keys,'load',deny_recheck)
        error_type=DesktopTokenPublicationError if failure=='commit' else KeyUnavailable
        with pytest.raises(error_type) as error:
            w.issue_desktop_token(output,rotate=rotate)
    assert original.read_bytes()==before
    if not rotate:assert not output.exists()
    assert get(client,'status').status_code==200
    stages=list(tmp_path.glob('.desktop-read-*'))
    if failure=='commit':
        assert error.value.commit_state=='unknown' and len(stages)==1
        assert stages[0].stat().st_mode&0o777==0o600
    else:assert not stages
    with w.read_snapshot() as db:assert db.execute("SELECT COUNT(*) FROM rm3_credentials WHERE purpose='desktop_read' AND revoked=0").fetchone()[0]==1


@pytest.mark.parametrize('bad',['+QZ:00','Mars/Invalid',{'unexpected':'object'},7,
                              '+01:-2',' +08:00 ','+08: 00','+25:00','+08:60','+0８:00'])
def test_invalid_historical_timezone_does_not_poison_other_rows(desktop,bad):
    w,_,_,client,_,_,_,_,source=desktop
    batch=data_batch(source)
    batch['samples'].append(batch['samples'][0]|{'external_uuid':uid()})
    batch['workouts'].append(batch['workouts'][0]|{'external_uuid':uid()})
    ingest(desktop,batch)
    raw=json.dumps({'_timezone':bad,'_mvp_affected_dates':['2026-11-08']})
    with w.transaction() as db:
        db.execute("UPDATE health_samples SET timezone=?,metadata_json=? WHERE id=(SELECT MIN(id) FROM health_samples WHERE metric_type='steps')",(str(bad),raw))
        db.execute("UPDATE health_sleep_segments SET metadata_json=? WHERE stage<>'awake'",(raw,))
        db.execute('UPDATE health_workouts SET metadata_json=? WHERE id=(SELECT MIN(id) FROM health_workouts)',(raw,))
    sample=get(client,'metrics/steps/samples')
    assert sample.status_code==200 and {row['timezone_offset'] for row in sample.json()['items']}=={None,'+08:00'}
    assert any(row['local_start_time'].endswith('+00:00') for row in sample.json()['items'])
    sleep=get(client,'sleep/segments')
    assert sleep.status_code==200 and any(row['start_time_local'].endswith('+00:00') for row in sleep.json()['segments'])
    assert any(row['start_time_local'].endswith('+08:00') for row in sleep.json()['segments'])
    workout=get(client,'workouts')
    assert workout.status_code==200 and {row['timezone_offset'] for row in workout.json()['items']}=={None,'+08:00'}
    assert any(row['start_time_local'].endswith('+00:00') for row in workout.json()['items'])


@pytest.mark.parametrize('offset',[
    'Z','+08:00','-23:59','+00:00','+23:59',
    '+08:60','+01:-2',' +08:00 ','+08:00\n','+25:00','+0８:00','Asia/Shanghai','',None,
])
def test_days_single_historical_timezone_matches_sample_validation(desktop,offset):
    w,_,_,client,_,_,_,_,_=desktop
    ingest(desktop)
    with w.transaction() as db:db.execute('UPDATE health_samples SET timezone=?',(offset,))
    samples=get(client,'metrics/steps/samples')
    days=get(client,'days',params={'from':'2026-11-08','to':'2026-11-08'})
    assert samples.status_code==days.status_code==200
    expected=offset if offset in ('Z','+08:00','-23:59','+00:00','+23:59') else None
    assert samples.json()['items'][0]['timezone_offset']==expected
    assert days.json()['items'][0]['timezone']==expected


@pytest.mark.parametrize('other',['-07:00','+08:60',None])
def test_days_mixed_historical_timezones_remain_unknown(desktop,other):
    w,_,_,client,_,_,_,_,_=desktop
    ingest(desktop)
    with w.transaction() as db:
        db.execute("UPDATE health_samples SET timezone=? WHERE metric_type='steps'",(other,))
    response=get(client,'days')
    assert response.status_code==200 and response.json()['items'][0]['timezone'] is None


@pytest.mark.parametrize('after_commit',[False,True])
def test_worker_leases_and_intake_ignore_desktop_refresh_failure(desktop,monkeypatch,after_commit):
    w,keys,_,client,_,_,_,_,_=desktop
    ingest(desktop)
    refresh=w._refresh_desktop_credentials
    worker={'Authorization':'Bearer '+b64(keys.load('worker',w.config.key_ids['worker']))}
    def reject_refresh(db):
        if db.in_transaction!=after_commit:
            db.execute('SELECT PRIVATE_REFRESH_FAILURE_SENTINEL FROM rm3_credentials')
        return refresh(db)
    with monkeypatch.context() as patch:
        patch.setattr(w,'_refresh_desktop_credentials',reject_refresh)
        first=client.post('/local/v1/tasks/claim',content=b'{}',headers=worker)
        retry=client.post('/local/v1/tasks/claim',content=b'{}',headers=worker)
        assert (first.status_code,retry.status_code)==(200,204)
        claim=first.json()
        with w.transaction() as db:
            assert db.execute('SELECT state,attempts,lease_id FROM rm3_jobs').fetchall()==[('leased',1,claim['lease_id'])]
        released=client.post('/local/v1/tasks/'+claim['job_id']+'/release',content=canonical({'lease_id':claim['lease_id']}),headers=worker)
        assert released.status_code==200 and released.json()=={'status':'ok'}
        with w.transaction() as db:
            assert db.execute('SELECT state,attempts,lease_id FROM rm3_jobs').fetchall()==[('queued',1,None)]
        now=w.clock();patch.setattr(w,'clock',lambda:now+3)
        second=client.post('/local/v1/tasks/claim',content=b'{}',headers=worker)
        assert second.status_code==200
        claim2=second.json()
        assert claim2['job_id']==claim['job_id'] and claim2['lease_id']!=claim['lease_id']
        completed=client.post('/local/v1/tasks/'+claim2['job_id']+'/complete',
                              content=canonical({'lease_id':claim2['lease_id'],'result':deterministic_result(claim2['context'])}),headers=worker)
        assert completed.status_code==200 and completed.json()=={'status':'ok'}
        assert client.post('/local/v1/tasks/claim',content=b'{}',headers=worker).status_code==204
        ingest(desktop,data_batch(desktop[-1])|{'batch_id':uid()})
    with w.read_snapshot() as db:
        assert db.execute('SELECT state,attempts FROM rm3_jobs ORDER BY state').fetchall()==[('done',2),('queued',0)]
    assert get(client,'status').status_code==200 and w.open_connections==0


@pytest.mark.parametrize('targeted',[False,True])
@pytest.mark.parametrize('after_commit',[False,True])
def test_desktop_revocation_still_propagates_refresh_failure(desktop,monkeypatch,targeted,after_commit):
    import health_server.mac_store as storage
    w,keys,_,client,_,cfg,_,_,_=desktop
    refresh=w._refresh_desktop_credentials
    def reject_refresh(db):
        if db.in_transaction!=after_commit:
            db.execute('SELECT PRIVATE_REFRESH_FAILURE_SENTINEL FROM rm3_credentials')
        return refresh(db)
    with monkeypatch.context() as patch:
        patch.setattr(w,'_refresh_desktop_credentials',reject_refresh)
        with pytest.raises(storage.driver().OperationalError):
            if targeted:w.revoke_credential('desktop_read',cfg['token_id'])
            else:w.revoke_desktop_tokens()
    keys.unavailable=True
    assert get(client,'status').status_code==(401 if after_commit else 200)
    keys.unavailable=False
    assert get(client,'status').status_code==(401 if after_commit else 200)
    with w.read_snapshot() as db:
        assert db.execute("SELECT revoked FROM rm3_credentials WHERE purpose='desktop_read'").fetchone()==(int(after_commit),)


def test_cold_owner_binding_retries_once_under_concurrent_access(store,tmp_path,monkeypatch):
    old,_,keys,_,_,_,_=store
    config=replace(old,root=tmp_path/'serialized-cold')
    MacWarehouse.initialize(config,keys);keys.unavailable=True
    cold=MacWarehouse(config,keys,allow_paused=True);keys.unavailable=False
    bind=cold._bind_owner;calls=[]
    def slow_bind():
        calls.append(1);time.sleep(.02);bind()
    monkeypatch.setattr(cold,'_bind_owner',slow_bind)
    with ThreadPoolExecutor(max_workers=3) as pool:
        futures=[pool.submit(cold.ensure_owner_bound) for _ in range(3)]
        for future in futures:future.result(timeout=3)
    assert len(calls)==1 and cold._owner_bound


@pytest.mark.parametrize('rotate',[False,True])
def test_post_commit_sql_refresh_error_retains_config_and_reports_committed(desktop,tmp_path,monkeypatch,rotate):
    import health_server.mac_store as storage
    w,_,_,client,original,cfg,_,_,_=desktop
    output=original if rotate else tmp_path/'post-refresh-issue.json'
    before=original.read_bytes();refresh=w._refresh_desktop_credentials;calls=[]
    def fail_after_real_commit(db):
        calls.append(1)
        if len(calls)==2:
            assert not db.in_transaction
            # Raise a native SQLCipher OperationalError only after COMMIT has
            # actually completed. Its private SQL text must not reach the CLI.
            db.execute('SELECT PRIVATE_REFRESH_FAILURE_SENTINEL FROM rm3_credentials')
        return refresh(db)
    with monkeypatch.context() as patch:
        patch.setattr(w,'_refresh_desktop_credentials',fail_after_real_commit)
        with pytest.raises(DesktopTokenPublicationError) as error:
            w.issue_desktop_token(output,rotate=rotate)
    assert error.value.commit_state=='committed' and 'DB 已提交' in str(error.value)
    assert 'desktop-token rotate --output' in str(error.value)
    assert all(secret not in str(error.value) for secret in ('PRIVATE_REFRESH_FAILURE_SENTINEL',str(output),cfg['token']))
    assert original.read_bytes()==before
    if not rotate:assert not output.exists()
    stages=list(tmp_path.glob('.desktop-read-*'))
    assert len(stages)==1 and stages[0].stat().st_mode&0o777==0o600
    staged=json.loads(stages[0].read_text())
    assert staged['token'] not in str(error.value)
    assert get(client,'status').status_code==(401 if rotate else 200)
    assert get(client,'status',headers={'Authorization':'Bearer '+staged['token']}).status_code==200
    w.issue_desktop_token(output,rotate=True)
    recovered=json.loads(output.read_text())
    assert get(client,'status',headers={'Authorization':'Bearer '+recovered['token']}).status_code==200
    assert get(client,'status',headers={'Authorization':'Bearer '+staged['token']}).status_code==401


@pytest.mark.parametrize('rotate',[False,True])
def test_commit_acknowledgement_failure_is_unknown_and_retains_stage(desktop,tmp_path,monkeypatch,rotate):
    import health_server.mac_store as storage
    w,_,_,client,original,_,_,_,_=desktop
    output=original if rotate else tmp_path/'uncertain-issue.json'
    before=original.read_bytes();connect=storage.connect_cipher
    class LostAcknowledgement:
        def __init__(self,db):self.db=db
        def __getattr__(self,name):return getattr(self.db,name)
        def commit(self):
            self.db.commit()
            raise storage.driver().OperationalError('PRIVATE_COMMIT_ACK_SENTINEL')
    with monkeypatch.context() as patch:
        patch.setattr(storage,'connect_cipher',lambda *args,**kwargs:LostAcknowledgement(connect(*args,**kwargs)))
        with pytest.raises(DesktopTokenPublicationError) as error:w.issue_desktop_token(output,rotate=rotate)
    assert error.value.commit_state=='unknown' and '提交结果未知' in str(error.value)
    assert 'PRIVATE_COMMIT_ACK_SENTINEL' not in str(error.value) and str(output) not in str(error.value)
    assert original.read_bytes()==before
    if not rotate:assert not output.exists()
    stages=list(tmp_path.glob('.desktop-read-*'))
    assert len(stages)==1
    staged=json.loads(stages[0].read_text())
    assert get(client,'status').status_code==(401 if rotate else 200)
    assert get(client,'status',headers={'Authorization':'Bearer '+staged['token']}).status_code==200


def test_issue_target_created_during_publish_is_never_overwritten(desktop,tmp_path,monkeypatch):
    w,_,_,client,_,cfg,_,_,_=desktop
    output=tmp_path/'racing-target.json';link=os.link
    existing=b'EXISTING_TARGET_BYTES'
    def create_then_link(staged,target):
        Path(target).write_bytes(existing)
        return link(staged,target)
    with monkeypatch.context() as patch:
        patch.setattr(os,'link',create_then_link)
        with pytest.raises(DesktopTokenPublicationError) as error:w.issue_desktop_token(output)
    assert output.read_bytes()==existing and error.value.commit_state=='committed'
    message=str(error.value)
    assert error.value.output_occupied and '目标路径已被占用' in message
    assert '保留现有文件不动' in message and '新的空闲输出路径' in message
    assert 'desktop-token rotate --output' in message and '同一目标路径' not in message
    assert str(output) not in message and cfg['token'] not in message and existing.decode() not in message
    assert get(client,'status').status_code==200  # issue never revokes existing credentials
    assert len(list(tmp_path.glob('.desktop-read-*')))==1


def test_independent_warehouses_issue_same_target_atomically_exclusive(desktop,tmp_path,monkeypatch):
    w,keys,_,_,_,_,_,_,_=desktop
    config=replace(w.config,root=tmp_path/'other-owner')
    MacWarehouse.initialize(config,keys);other=MacWarehouse(config,keys)
    output=tmp_path/'shared-issue.json';barrier=threading.Barrier(2);link=os.link
    def race(staged,target):
        barrier.wait(timeout=3)
        return link(staged,target)
    def issue(owner):
        try:
            owner.issue_desktop_token(output)
            return ('published',owner,None)
        except DesktopTokenPublicationError as error:
            return ('rejected',owner,error)
    with monkeypatch.context() as patch:
        patch.setattr(os,'link',race)
        with ThreadPoolExecutor(max_workers=2) as pool:
            futures=[pool.submit(issue,owner) for owner in (w,other)]
            results=[future.result(timeout=5) for future in futures]
    assert sorted(status for status,_,_ in results)==['published','rejected']
    winner=next(owner for status,owner,_ in results if status=='published')
    error=next(error for status,_,error in results if status=='rejected')
    published=output.read_bytes();value=json.loads(published)
    assert error.output_occupied and '保留现有文件不动' in str(error)
    assert '新的空闲输出路径' in str(error) and '同一目标路径' not in str(error)
    assert 'desktop-token revoke' in str(error) and 'desktop-token issue' in str(error)
    assert str(output) not in str(error) and value['token'] not in str(error)
    with winner.read_snapshot() as db:winner.authorize_desktop(db,unb64(value['token']))
    with pytest.raises(MacConfigError):other.issue_desktop_token(output)
    assert output.read_bytes()==published
    stages=list(tmp_path.glob('.desktop-read-*'))
    assert len(stages)==1 and json.loads(stages[0].read_text())['token']!=value['token']


def test_cross_midnight_stages_and_nap_match_desktop_days(desktop):
    _, _, _, client, _, _, _, _, source = desktop
    batch = data_batch(source)
    template = batch['sleep_segments'][0]
    midnight = datetime.fromisoformat('2026-11-08T00:00:00+08:00')
    batch.update(samples=[], workouts=[], sleep_segments=[
        template | dict(external_uuid=uid(), stage=stage, start_time=(midnight+timedelta(minutes=a)).isoformat(),
                        end_time=(midnight+timedelta(minutes=b)).isoformat())
        for stage, a, b in [('core', -60, -35), ('awake', -35, -15), ('deep', -15, 420),
                            ('in_bed', -65, 425), ('asleep', 800, 830), ('core', 1380, 1410), ('rem', 1410, 1800)]])
    ingest(desktop, batch)
    day = get(client, 'sleep/segments', params={'date':'2026-11-08'}).json()
    assert day['available_dates'] == ['2026-11-09', '2026-11-08']
    assert {row['attributed_local_date'] for row in day['segments']} == {'2026-11-08'}
    assert len(day['segments']) == 5
    assert day['summary']['asleep_total_minutes'] == 490
    assert day['summary']['awake_minutes'] == 20
    assert day['summary']['stage_minutes']['core'] == 25
    assert get(client,'sleep/segments',params={'date':'2026-11-07'}).json()['segments'] == []
    days = get(client, 'days').json()['items']
    assert [(row['local_date'], row['sleep_hours']) for row in days] == [
        ('2026-11-09', 7), ('2026-11-08', 490/60)]
