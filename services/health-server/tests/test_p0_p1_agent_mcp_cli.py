"""Exercise Agent insights, scoped Markdown memory and P1 logs over all transports."""

from contextlib import contextmanager
from dataclasses import replace
from datetime import date, datetime, timedelta
import json
import os
import socket
from threading import Thread
import time

import pytest
import uvicorn

from health_server.family_schema import P1_METRIC_UNITS, SCHEMA_V4
from health_server.mac_family_admin import uid
from health_server.mac_keys import KeyUnavailable
from health_server.memory_store import MarkdownMemoryStore, MemoryPathError
from health_server.relay_crypto import seal_batch

from test_fm1_family_warehouse import attach, fact_batch, family
from test_fm3_personal_agent import API, DAY, SAMPLE_WINDOW, get, issue, make_member, rpc, run_cli


NEW_TOOLS = {
    'get_longevity_summary', 'get_member_memory', 'upsert_memory_entry', 'archive_memory_entry',
    'compact_member_memory', 'resolve_memory_proposal', 'list_experiments', 'log_behavior',
    'get_experiment_impacts',
    'get_weekly_review_context',
}
TODAY = date.fromisoformat(DAY)
FACT = 'synthetic-memory-only'
LOG_TEXT = 'synthetic-behavior-only'


@pytest.fixture
def agent_family(family, tmp_path, monkeypatch):
    warehouse, app, client, admin, _, clock = family
    config = replace(warehouse.config, timezone='Asia/Shanghai', memory_root=str(tmp_path / 'memory'))
    monkeypatch.setattr(warehouse, 'config', config)
    monkeypatch.setattr(app.agent, 'config', config)
    # The repository-local date is one day ahead of UTC at this instant.
    clock[0] = datetime.fromisoformat('2026-11-12T20:00:00+00:00').timestamp()
    member = make_member(client, admin, 'profile-test')
    other = make_member(client, admin, 'other-test')
    _, writer = issue(client, admin, member, can_write_memory=True,
                      allow_l3_samples=True, allowed_metrics=['hrv_ms', 'resting_heart_rate_bpm',
                        'heart_rate_bpm', 'steps', *P1_METRIC_UNITS])
    issued, reader = issue(client, admin, member, allow_l3_samples=True)
    _, limited = issue(client, admin, member, allowed_metrics=['steps'], scopes=['read:l1'])
    _, other_reader = issue(client, admin, other)
    return warehouse, app, client, member, other, writer, reader, issued, limited, other_reader


def write(client, headers, path, body, status):
    response = client.post(API + path, headers=headers, json=body)
    assert response.status_code == status, response.text
    assert response.headers['Cache-Control'] == 'no-store'
    return response.json()


def entry(etag, *, doc_type='profile', section='goals', fact=FACT, **options):
    return dict(doc_type=doc_type, section=section, fact=fact, expected_etag=etag, **options)


def tool_result(client, headers, name, args=None, *, error=False):
    response = rpc(client, headers, 'tools/call', {'name': name, 'arguments': args or {}})
    assert response.status_code == 200, response.text
    result = response.json()['result']
    projection = json.loads(result['content'][0]['text'])
    assert result['isError'] is error
    if error:
        assert 'structuredContent' not in result
    else:
        assert projection == result['structuredContent']
    return projection


def test_memory_lifecycle_scope_conflicts_and_projection(agent_family):
    warehouse, _, client, member, _, writer, reader, issued, limited, other = agent_family
    profile = get(client, reader, 'profile')
    assert len(profile['allowed_metrics']) == 13
    assert profile['capabilities']['memory_read'] is True and profile['capabilities']['memory_write'] is False
    assert get(client, writer, 'profile')['capabilities']['memory_write'] is True
    assert client.get(API + 'memory', headers=limited).status_code == 403
    memory = get(client, reader, 'memory')
    assert set(memory) == {'member_slug', 'etag', 'profile', 'active_context', 'expired_pending_count',
                           'freeform_notes_present', 'byte_sizes', 'parse_warnings'}
    assert memory['member_slug'] == 'profile-test'
    assert write(client, reader, 'memory/entries', entry(memory['etag']), 403) == {'error': 'forbidden'}
    created = write(client, writer, 'memory/entries', entry(memory['etag']), 201)
    ident = created['entry']['entry_id']
    assert ident.startswith('mem_20261113_')
    assert created['entry']['source'] == 'agent:Synthetic_agent'
    assert get(client, other, 'memory')['profile']['sections']['goals'] == []
    assert write(client, writer, 'memory/entries', entry(memory['etag']), 409) == {
        'error': 'memory_etag_conflict', 'current_etag': created['new_etag']}
    updated = write(client, writer, 'memory/entries',
                    entry(created['new_etag'], entry_id=ident, fact=FACT + '-updated'), 200)
    archived = write(client, writer, f'memory/entries/{ident}/archive',
                     {'expected_etag': updated['new_etag'], 'reason': 'verified synthetic'}, 200)
    assert set(archived) == {'archived_entry_id', 'archive_file', 'new_etag', 'revision'}
    assert archived['archive_file'] == 'archive/2026-11.md' and archived['archived_entry_id'] == ident
    expired = entry(archived['new_etag'], doc_type='active_context', section='events',
                    valid_from='2026-11-10', expires_at='2026-11-12')
    added = write(client, writer, 'memory/entries', expired, 201)
    default = get(client, reader, 'memory')
    assert default['expired_pending_count'] == 1 and default['active_context']['sections']['events'] == []
    including = get(client, reader, 'memory', include_expired='true')
    assert including['active_context']['sections']['events'][0]['fact'] == FACT
    compacted = write(client, writer, 'memory/compact', {'expected_etag': added['new_etag']}, 200)
    assert compacted['archived_count'] == 1
    for action in ('accept', 'dismiss'):
        etag = get(client, reader, 'memory')['etag']
        proposal = entry(etag, doc_type='active_context', section='proposed', status='proposed')
        proposed = write(client, writer, 'memory/entries', proposal, 201)
        proposal_id = proposed['entry']['entry_id']
        resolved = write(client, writer, f'memory/proposals/{proposal_id}/resolve',
                         {'expected_etag': proposed['new_etag'], 'action': action}, 200)
        assert resolved['action'] == action
    assert get(client, reader, 'memory')['profile']['sections']['goals'][0]['status'] == 'confirmed'
    with warehouse.read_snapshot() as db:
        audit = list(db.execute("SELECT action,scope_json,metadata_json FROM audit_log WHERE actor='agent-token'"))
    assert any(action == 'agent.memory/entries.409' for action, *_ in audit)
    assert any(action == 'agent.memory/entries/{entry_id}/archive.200' for action, *_ in audit)
    assert all(FACT not in json.dumps(row) and ident not in json.dumps(row)
               and str(warehouse.config.memory_root) not in json.dumps(row) for row in audit)


def test_memory_validation_and_audit_failure(agent_family, monkeypatch):
    warehouse, _, client, _, _, writer, _, _, _, _ = agent_family
    etag = get(client, writer, 'memory')['etag']
    body = entry(etag)
    for key in ('member_id', 'device_id', 'warehouse_id', 'source', 'full_markdown'):
        assert write(client, writer, 'memory/entries', body | {key: 'disallowed'}, 400) == {'error': 'invalid_request'}
    for query in ('include_expired=yes', 'include_expired=true&include_expired=false', 'member_id=other-test'):
        assert client.get(API + 'memory?' + query, headers=writer).status_code == 400
    duplicate = json.dumps(body)[:-1] + ', "fact":"duplicate"}'
    response = client.post(API + 'memory/entries', content=duplicate, headers=writer | {'Content-Type': 'application/json'})
    assert response.status_code == 400
    assert write(client, writer, 'memory/entries', body | {'fact': 'x' * 161}, 400) == {
        'error': 'invalid_entry_length'}
    root = warehouse.config.resolve_memory_root()
    profile = root / 'profile-test' / 'profile.md'
    original = profile.read_bytes()
    profile.write_bytes(original + b'\n' + b'x' * 16384)
    etag = get(client, writer, 'memory')['etag']
    assert write(client, writer, 'memory/entries', entry(etag), 400) == {'error': 'memory_budget_exceeded'}
    profile.write_bytes(original)
    etag = get(client, writer, 'memory')['etag']
    from health_server import mac_agent_api

    def audit_failure(*args, **kwargs):
        raise OSError('synthetic private failure')

    monkeypatch.setattr(mac_agent_api, 'audit', audit_failure)
    assert write(client, writer, 'memory/entries', entry(etag), 503) == {'error': 'local_storage_unavailable'}
    assert profile.read_bytes() == original


@pytest.mark.parametrize('document', ['profile', 'active_context'])
def test_corrupted_memory_fails_closed_for_agent_and_is_read_only_for_desktop(agent_family, family, document):
    warehouse, _, client, member, _, writer, _, _, _, other_reader = agent_family
    _, _, _, _, read, _ = family
    get(client, writer, 'memory')
    get(client, other_reader, 'memory')
    root = warehouse.config.resolve_memory_root()
    source = root / 'other-test' / f'{document}.md'
    other_text = source.read_text().replace('revision: 0', 'revision: [') + '\nOTHER_MEMBER_NOTE\n'
    (root / 'profile-test' / f'{document}.md').write_text(other_text)

    result = client.get(API + 'memory', headers=writer)
    assert result.status_code == 422
    assert result.json() == {'error': 'memory_format_corrupted'}
    assert result.headers['Cache-Control'] == 'no-store'
    assert tool_result(client, writer, 'get_member_memory', error=True) == result.json()

    desktop = client.get('/local/v2/memory', headers=read, params={'member_id': member})
    assert desktop.status_code == 200
    memory = desktop.json()
    assert memory['parse_warnings']
    assert memory[document]['read_only'] is True
    assert memory[document]['ownership_unverified'] is True
    assert memory[document]['raw_text'] == other_text
    assert write(client, writer, 'memory/entries', entry(memory['etag']), 422) == result.json()


def seed_observations(warehouse, member, count=10):
    with warehouse.transaction() as db:
        pair, device = attach(db, warehouse.config, warehouse.keys, member)
        db.execute('INSERT INTO member_preferences(member_id,sleep_target_min,max_hr_override,age_years,'
                   'elder_mobility_enabled,hide_scores_mode,health_age_opt_in,updated_at) VALUES (?,?,?,?,?,?,?,?)',
                   (member, 450, None, 40, 1, 1, 1, DAY + 'T00:00:00Z'))
    for offset in reversed(range(count)):
        when = (TODAY - timedelta(days=offset)).isoformat()
        batch = json.loads(json.dumps(fact_batch(pair.device_id, 30)).replace(DAY, when))
        for row in batch['samples'] + batch['sleep_segments'] + batch['workouts']:
            row['external_uuid'] += '-' + when
        values = {'hrv_ms': (60 + offset if offset else 15, 'ms'),
                  'resting_heart_rate_bpm': (55 if offset else 76, 'bpm'),
                  'heart_rate_bpm': (130, 'bpm')}
        amplitudes = (18 if not offset else 14, 37.2 if not offset else 36.5, 91 if not offset else 97,
                      80, 1.8, 7, 10, 100, 500)
        values.update({metric: (value, unit) for (metric, unit), value in zip(P1_METRIC_UNITS.items(), amplitudes)})
        for metric, (value, unit) in values.items():
            batch['samples'].append(dict(
                external_uuid=f'{metric}-{when}', metric_type=metric, original_type=metric, value=value,
                operation='upsert', unit=unit, start_time=when + 'T06:01:00Z', end_time=when + 'T06:02:00Z'))
        warehouse.accept(seal_batch(batch, pair, device))


def test_insight_extensions_respect_metric_permissions(agent_family):
    warehouse, _, client, member, _, writer, reader, _, limited, _ = agent_family
    seed_observations(warehouse, member)
    brief = get(client, writer, 'brief-context', date=DAY)
    assert brief['night_hrv']['value'] == 15
    assert brief['night_hrv']['sample_count'] == 1 and brief['night_hrv']['confidence'] == 'low'
    assert brief['readiness']['hide_scores_mode'] and brief['readiness']['status'] == 'ready'
    assert brief['readiness']['readiness_score'] is None and brief['readiness']['readiness_raw'] is None
    assert brief['vitals_cluster_status']['vitals_cluster_status'] == 'notable_cluster'
    assert brief['vitals_cluster_status']['cluster_penalty'] is None
    assert brief['readiness']['action_tier']
    assert all(brief['readiness']['adjustments'][key] is None
               for key in ('debt_buffer', 'cluster_penalty', 'sleep_debt_7d_h'))
    for factor in brief['readiness']['factors']:
        assert all(factor[key] is None for key in ('z_score', 'effective_weight', 'baseline_p50', 'robust_sigma'))
    assert brief['readiness']['factors'][-1]['efficiency_baseline']['value'] is None
    assert 'physiologic_strain_cluster' in {row['insight_key'] for row in brief['derived_insights']}
    assert 'overall_velocity' in brief['longevity_teaser']
    assert brief['longevity_teaser']['elder_mobility_included'] is True
    sleep = get(client, writer, 'sleep', date=DAY)
    assert sleep['sleep_dimensions'] == brief['sleep_dimensions']
    assert sleep['sleep_dimensions']['sleep_debt_7d_h'] is None
    assert sleep['sleep_dimensions']['efficiency_pct'] is None
    assert sleep['sleep_dimensions']['efficiency_tier'] == 'high'
    assert sleep['sleep_dimensions']['sleep_debt_tier'] in ('mild', 'elevated') and sleep['segments']
    workouts = get(client, writer, 'workouts', to=DAY, limit=1)
    workout = workouts['items'][0]
    assert workout['hr_zones_minutes'] is not None and workout['training_load'] is None
    assert workout['estimated_hr_max'] and workout['workout_effort_score'] is None
    assert workout['training_load_method'] is None
    assert workout['duration_sec'] == 30 and workout['training_coverage']['sample_count'] == 2
    assert all(workouts['acwr_7d_28d'][key] is None for key in ('acwr', 'load_7d', 'load_28d'))
    assert workouts['acwr_7d_28d'] == brief['acwr_7d_28d']

    for metric, unit in P1_METRIC_UNITS.items():
        trend = get(client, writer, 'trends/' + metric, grain='week', limit=1)
        assert trend['points'][0]['sample_count'] and trend['normalized_unit'] == unit
        samples = get(client, writer, 'samples/' + metric, start=DAY + 'T06:01:00Z', end=DAY + 'T06:02:00Z')
        assert len(samples['items']) == 1 and samples['items'][0]['normalized_unit'] == unit
        if metric == 'workout_effort_score':
            assert samples['items'][0]['value'] is None and trend['points'][0]['value'] is None
        assert client.get(API + 'trends/' + metric, headers=reader).status_code == 403
        assert client.get(API + 'samples/' + metric, headers=reader, params=SAMPLE_WINDOW).status_code == 403

    longevity = get(client, writer, 'longevity', date=DAY)
    assert len(longevity['dimensions']) == 7
    assert longevity['health_age'] is None
    assert all(item['relative_change'] is None and item['level_tier'] for item in longevity['dimensions'])
    assert all(factor['scored_relative_change'] is None
               for item in longevity['dimensions'] for factor in item['factors'])
    private_brief = get(client, limited, 'brief-context', date=DAY)
    assert private_brief['night_hrv'] is None
    assert private_brief['recent_sleep'] is None and private_brief['recent_workouts'] == []
    assert {row['factor_key'] for row in private_brief['readiness']['factors']} == {'sleep'}
    assert private_brief['vitals_cluster_status']['coverage'] == {'vitals_ready': 0, 'vitals_total': 0}
    assert private_brief['acwr_7d_28d']['coverage']['observed_days'] == 0
    private_age = get(client, limited, 'longevity', date=DAY)
    assert len(private_age['dimensions']) == 6
    assert not next(row for row in private_age['dimensions']
                    if row['dimension_key'] == 'resting_cardiovascular')['factors']


def test_reference_health_age_requires_consent_and_authorized_coverage(agent_family):
    warehouse, _, client, member, _, _, reader, _, limited, _ = agent_family
    with warehouse.transaction() as db:
        pairing, _ = attach(db, warehouse.config, warehouse.keys, member)
        db.execute("INSERT INTO member_preferences(member_id,age_years,health_age_opt_in,updated_at) "
                   "VALUES (?,40,0,'2026-11-13T00:00:00Z')", (member,))
        samples = []
        for offset in range(120):
            when = (TODAY - timedelta(days=offset)).isoformat()
            time_utc = when + 'T06:00:00Z'
            for metric, value, unit in (
                ('steps', 10000 if offset < 30 else 5000, 'count'), ('exercise_minutes', 20, 'min'),
                ('resting_heart_rate_bpm', 55, 'bpm'), ('body_mass_kg', 73, 'kg'), ('body_fat_percentage', 20, '%'),
            ):
                ident = uid()
                samples.append((member, ident, ident, metric, metric, value, unit, time_utc, time_utc,
                                when, pairing.device_id, time_utc, time_utc))
        db.executemany('INSERT INTO health_samples(member_id,id,external_uuid,metric_type,original_type,value,unit,'
                       'start_time_utc,end_time_utc,local_date,device_id,created_at,updated_at) '
                       'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)', samples)
    disabled = get(client, reader, 'longevity')['health_age']
    assert disabled['status'] == 'disabled' and 'offset_years' not in disabled
    with warehouse.transaction() as db:
        db.execute('UPDATE member_preferences SET health_age_opt_in=1 WHERE member_id=?', (member,))
    ready = get(client, reader, 'longevity')['health_age']
    assert ready['status'] == 'ready' and len(ready['factors']) == 4
    assert sum(factor['offset_years'] for factor in ready['factors']) == ready['offset_years']
    hidden = get(client, limited, 'longevity')['health_age']
    assert hidden['status'] == 'locked' and 'offset_years' not in hidden


def test_experiment_gate_pairing_idempotence_and_member_isolation(agent_family):
    warehouse, _, client, member, other_member, writer, _, _, limited, other = agent_family
    seed_observations(warehouse, member)
    experiment = uid()
    with warehouse.transaction() as db:
        db.executemany("INSERT INTO member_experiments(experiment_id,member_id,tag_key,title,target_metric,status,"
                       "started_date,created_at,updated_at) VALUES (?,?,'stretch','Synthetic','night_hrv_ms',"
                       "'active','2026-11-01','2026-11-01T00:00:00Z','2026-11-01T00:00:00Z')",
                       [(experiment, member), (uid(), other_member)])
    assert get(client, limited, 'experiments')['items'] == []
    assert client.get(API + 'experiments/impacts', headers=other, params={'experiment_id': experiment}).status_code == 404
    for offset in range(1, 10):
        when = (TODAY - timedelta(days=offset)).isoformat()
        body = dict(local_date=when, tag_key='stretch', occurred=offset <= 5, value_text=LOG_TEXT, logged_time_local='23:20')
        first = write(client, writer, 'behavior-logs', body, 201)
        assert first['occurred'] is body['occurred'] and first['source'] == 'agent_chat'
        assert write(client, writer, 'behavior-logs', body, 200) == first
    write(client, writer, 'behavior-logs', body | {'local_date': DAY, 'occurred': False}, 201)
    incomplete = get(client, writer, 'experiments/impacts', experiment_id=experiment)['items'][0]
    assert (incomplete['yes_count'], incomplete['no_count']) == (5, 4)
    assert incomplete['status'] == 'insufficient_samples'
    assert incomplete['difference'] is None and incomplete['p_value'] is None
    last = body | {'local_date': (TODAY - timedelta(days=10)).isoformat(), 'occurred': False}
    write(client, writer, 'behavior-logs', last, 201)
    ready = get(client, writer, 'experiments/impacts', experiment_id=experiment, date=DAY)['items'][0]
    assert (ready['yes_count'], ready['no_count']) == (5, 5)
    assert ready['association_direction'] == 'lower'
    assert all(ready[key] is None for key in ('difference', 'median_diff', 'p_value', 'mann_whitney_u'))
    listing = get(client, writer, 'experiments', status='active')['items'][0]
    assert (listing['yes_count'], listing['no_count'], listing['min_required']) == (5, 5, 5)
    assert get(client, writer, 'experiments', status='paused') == {'items': []}
    assert write(client, limited, 'behavior-logs', body, 403) == {'error': 'forbidden'}
    for patch in ({'local_date': '2026-02-30'}, {'occurred': 1}, {'tag_key': '../stretch'},
                  {'logged_time_local': '28:00'}, {'source': 'mac_correction'}, {'member_id': member}):
        assert write(client, writer, 'behavior-logs', body | patch, 400) == {'error': 'invalid_request'}
    with warehouse.read_snapshot() as db:
        audits = list(db.execute("SELECT action,scope_json,metadata_json FROM audit_log WHERE actor='agent-token'"))
    assert any(row[0] == 'agent.behavior-logs.201' for row in audits)
    assert all(LOG_TEXT not in json.dumps(row) and 'stretch' not in json.dumps(row) and DAY not in json.dumps(row)
               for row in audits)


@contextmanager
def agent_listener(app, writer):
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        origin = f'http://127.0.0.1:{sock.getsockname()[1]}'
        server = uvicorn.Server(uvicorn.Config(app.agent, lifespan='off', log_level='critical'))
        thread = Thread(target=server.run, kwargs={'sockets': [sock]}, daemon=True)
        thread.start()
        try:
            for _ in range(100):
                if server.started:
                    break
                time.sleep(0.02)
            assert server.started
            yield dict(os.environ, OPENHEALTH_ORIGIN=origin, OPENHEALTH_AGENT_TOKEN=writer['Authorization'][7:])
        finally:
            server.should_exit = True
            thread.join(timeout=5)
            assert not thread.is_alive()


def test_cli_and_stdio_use_same_routes_tools_and_error_payloads(agent_family):
    _, app, client, _, _, writer, _, _, _, _ = agent_family
    tools = rpc(client, writer, 'tools/list').json()['result']['tools']
    names = [item['name'] for item in tools]
    assert NEW_TOOLS | {'get_member_profile', 'get_sync_freshness', 'get_daily_brief_context',
                        'get_metric_trend', 'get_sleep_details', 'list_workouts', 'get_metric_samples',
                        'write_member_record', 'list_member_records'} <= set(names)
    assert len(names) == len(set(names))
    with agent_listener(app, writer) as env:
        def cli(*args):
            result = run_cli(args, env=env, text=True, capture_output=True, timeout=10)
            assert result.returncode == 0, result.stderr
            return json.loads(result.stdout)

        def stdio(method, params=None):
            frame = dict(jsonrpc='2.0', id=1, method=method, params=params or {})
            result = run_cli(['mcp', '--stdio'], env=env, input=json.dumps(frame) + '\n',
                             text=True, capture_output=True, timeout=10)
            assert result.returncode == 0 and result.stderr == ''
            return json.loads(result.stdout)['result']

        def call(name, args=None, *, error=False):
            result = stdio('tools/call', {'name': name, 'arguments': args or {}})
            assert result['isError'] is error
            return json.loads(result['content'][0]['text'])

        stdio_tools = stdio('tools/list')['tools']
        assert json.dumps(tools, ensure_ascii=False, separators=(',', ':')).encode() == json.dumps(
            stdio_tools, ensure_ascii=False, separators=(',', ':')).encode()
        for name, command, path in (
            ('get_weekly_review_context', ('weekly-review-context',), 'weekly-review-context'),
            ('get_longevity_summary', ('longevity',), 'longevity'),
            ('get_member_memory', ('memory', 'get', '--no-include-expired'), 'memory'),
            ('list_experiments', ('experiments',), 'experiments'),
            ('get_experiment_impacts', ('experiment-impacts',), 'experiments/impacts'),
        ):
            assert cli(*command) == call(name) == tool_result(client, writer, name) == get(client, writer, path)
        assert call('get_member_memory', {'include_expired': True}) == cli('memory', 'get', '--include-expired')

        before = cli('memory', 'get')['etag']
        created = cli('memory', 'upsert', '--doc-type', 'profile', '--section', 'goals',
                      '--fact', FACT, '--expected-etag', before)
        stale = {'error': 'memory_etag_conflict', 'current_etag': created['new_etag']}
        assert call('upsert_memory_entry', entry(before), error=True) == stale
        assert tool_result(client, writer, 'upsert_memory_entry', entry(before), error=True) == stale
        updated = call('upsert_memory_entry', entry(created['new_etag'], entry_id=created['entry']['entry_id']))
        archive_args = {'entry_id': updated['entry']['entry_id'], 'expected_etag': updated['new_etag']}
        assert call('archive_memory_entry', archive_args)['archived_entry_id'] == archive_args['entry_id']

        proposal = call('upsert_memory_entry', entry(cli('memory', 'get')['etag'],
                                                   doc_type='active_context', section='proposed'))
        resolve = dict(entry_id=proposal['entry']['entry_id'], action='accept', expected_etag=proposal['new_etag'])
        assert call('resolve_memory_proposal', resolve)['action'] == 'accept'
        assert cli('memory', 'compact') == call('compact_member_memory') == tool_result(client, writer, 'compact_member_memory')
        assert cli('memory', 'archive', resolve['entry_id'], '--expected-etag', cli('memory', 'get')['etag'])

        proposal = tool_result(client, writer, 'upsert_memory_entry',
                               entry(cli('memory', 'get')['etag'], doc_type='active_context', section='proposed'))
        assert cli('memory', 'resolve-proposal', proposal['entry']['entry_id'], '--action', 'dismiss',
                   '--expected-etag', proposal['new_etag'])['action'] == 'dismiss'
        args = dict(local_date=DAY, tag_key='stretch', occurred=False, value_text=LOG_TEXT)
        logged = cli('log-behavior', '--local-date', DAY, '--tag-key', 'stretch', '--occurred', 'false',
                     '--value-text', LOG_TEXT)
        assert logged == call('log_behavior', args) == tool_result(client, writer, 'log_behavior', args)
        assert logged['occurred'] is False


def test_old_explicit_token_cannot_gain_memory_read_after_v4(agent_family, family):
    warehouse, _, client, member, _, _, reader, _, _, _ = agent_family
    _, _, _, admin, _, _ = family
    original = ['read:l1', 'read:l2', 'records:read', 'records:write']
    issued, legacy = issue(client, admin, member, scopes=original)
    with warehouse.transaction() as db:
        db.execute('UPDATE member_agent_tokens SET created_at=? WHERE token_id=?',
                   ('2020-01-01T00:00:00Z', issued['token_id']))
        assert db.execute("SELECT applied_at FROM schema_version WHERE version=?", (SCHEMA_V4,)).fetchone()[0] > '2020'
    assert get(client, legacy, 'profile')['capabilities']['scopes'] == sorted(original)
    assert client.get(API + 'memory', headers=legacy).status_code == 403
    assert get(client, reader, 'memory')['member_slug'] == 'profile-test'


def test_deleted_member_cannot_reuse_slug_or_leak_bound_markdown(agent_family, family):
    warehouse, _, client, member, _, writer, _, _, _, _ = agent_family
    _, _, _, admin, _, _ = family
    store = MarkdownMemoryStore(warehouse.config.resolve_memory_root())
    initial = get(client, writer, 'memory')
    assert initial['profile']['frontmatter']['member_id'] == member
    added = write(client, writer, 'memory/entries', entry(initial['etag']), 201)
    archive = write(client, writer, f"memory/entries/{added['entry']['entry_id']}/archive",
                    {'expected_etag': added['new_etag']}, 200)['archive_file']
    root = store.memory_root / 'profile-test'
    (root / 'notes.txt').write_text('owner note')
    (root / 'archive' / 'notes.txt').write_text('owner archive note')
    different_member = uid()
    before = get(client, writer, 'memory')
    with pytest.raises(MemoryPathError, match='different member'):
        store.get_member_memory('profile-test', member_id=different_member)
    with pytest.raises(MemoryPathError, match='different member'):
        store.upsert_memory_entry('profile-test', member_id=different_member, doc_type='profile',
                                  section='goals', fact=FACT, expected_etag=before['etag'])

    removed = client.post(f'/local/v2/members/{member}/delete', headers=admin, json={'confirm_slug': 'profile-test'})
    assert removed.status_code == 204, removed.text
    assert client.get(API + 'memory', headers=writer).status_code == 401
    duplicate = client.post('/local/v2/members', headers=admin, json={'slug': 'profile-test', 'display_name': 'New'})
    assert duplicate.status_code == 409 and duplicate.json() == {'error': 'conflict'}
    destination = store.memory_root / '.deleted' / f'profile-test-{member[:8]}'
    assert FACT in (destination / archive).read_text()
    for name in ('profile.md', 'active_context.md', 'changelog.md'):
        assert (destination / name).is_file() and not (root / name).exists()
    assert (root / 'notes.txt').read_text() == 'owner note'
    assert (root / 'archive' / 'notes.txt').read_text() == 'owner archive note'
    for candidate in (member, different_member):
        with pytest.raises(MemoryPathError, match='archived'):
            store.get_member_memory('profile-test', member_id=candidate)


@pytest.mark.parametrize('failure', [MemoryPathError, OSError])
def test_member_memory_archive_failure_retries_without_stopping_cycle(agent_family, family, monkeypatch, failure):
    warehouse, app, client, member, other, writer, _, _, _, _ = agent_family
    _, _, _, admin, _, _ = family
    get(client, writer, 'memory')
    archive = MarkdownMemoryStore.archive_deleted_member_files

    def fail_one_member(store, slug, member_id):
        if member_id == member:
            raise failure('PRIVATE_ARCHIVE_PATH_SENTINEL')
        archive(store, slug, member_id)

    with warehouse.transaction() as db:
        for member_id, slug in ((member, 'profile-test'), (other, 'other-test')):
            assert app.family_admin.stage_delete(db, member_id, slug, warehouse.clock())[0] == 202
    with monkeypatch.context() as patch:
        patch.setattr(MarkdownMemoryStore, 'archive_deleted_member_files', fail_one_member)
        assert app.family_admin.cycle() == 30
        assert client.post(f'/local/v2/members/{member}/delete', headers=admin,
                           json={'confirm_slug': 'profile-test'}).status_code == 202

    with warehouse.read_snapshot() as db:
        assert db.execute('SELECT member_id FROM member_deletions JOIN family_members USING(member_id)').fetchall() == [
            (member,)
        ]
        events = db.execute(
            "SELECT scope_json,metadata_json FROM audit_log WHERE action='family.members.memory_archive_failed'",
        ).fetchall()
        assert events and all(json.loads(scope) == {'member_id': member} and json.loads(meta) == {}
                              for scope, meta in events)
    assert client.get(API + 'memory', headers=writer).status_code == 401

    assert app.family_admin.cycle() == 30
    with warehouse.read_snapshot() as db:
        assert db.execute('SELECT member_id FROM member_deletions JOIN family_members USING(member_id)').fetchall() == []
    saved = warehouse.config.resolve_memory_root() / '.deleted' / f'profile-test-{member[:8]}' / 'profile.md'
    assert saved.is_file()


@pytest.mark.parametrize('operation', ['agent_upsert', 'agent_archive', 'desktop_compact'])
@pytest.mark.parametrize('failure', ['audit_update', 'commit', 'key_recheck'])
def test_failed_memory_sql_finalization_restores_markdown(agent_family, family, monkeypatch, operation, failure):
    from health_server import mac_store

    warehouse, _, client, member, _, writer, _, _, _, _ = agent_family
    _, _, _, admin, _, _ = family
    initial = get(client, writer, 'memory')
    if operation != 'agent_upsert':
        seeded = write(client, writer, 'memory/entries', entry(
            initial['etag'], doc_type='active_context', section='events',
            valid_from='2026-11-10', expires_at='2026-11-12',
        ), 201)
    before = get(client, writer, 'memory', include_expired='true')
    root = warehouse.config.resolve_memory_root() / 'profile-test'
    files = {path.relative_to(root): path.read_bytes() for path in root.rglob('*.md')}
    with warehouse.read_snapshot() as db:
        audits_before = db.execute('SELECT COUNT(*) FROM audit_log').fetchone()[0]
    with monkeypatch.context() as patch:
        if failure == 'key_recheck':
            load_key = warehouse._load_warehouse_key
            calls = 0

            def fail_second_key_check():
                nonlocal calls
                calls += 1
                if calls == 2:
                    raise KeyUnavailable()
                return load_key()

            patch.setattr(warehouse, '_load_warehouse_key', fail_second_key_check)
        else:
            connect = mac_store.connect_cipher

            class FaultedConnection:
                def __init__(self, db):
                    self.db = db

                def __getattr__(self, name):
                    return getattr(self.db, name)

                def execute(self, sql, *args):
                    if failure == 'audit_update' and sql.startswith('UPDATE audit_log SET action'):
                        assert {path.relative_to(root): path.read_bytes()
                                for path in root.rglob('*.md')} != files
                        raise OSError('final audit write failed')
                    return self.db.execute(sql, *args)

                def commit(self):
                    if failure == 'commit':
                        assert {path.relative_to(root): path.read_bytes()
                                for path in root.rglob('*.md')} != files
                        raise OSError('SQLCipher commit failed')
                    return self.db.commit()

            patch.setattr(mac_store, 'connect_cipher', lambda *args: FaultedConnection(connect(*args)))
        if operation == 'agent_upsert':
            result = client.post(API+'memory/entries', headers=writer, json=entry(before['etag']))
        elif operation == 'agent_archive':
            ident = seeded['entry']['entry_id']
            result = client.post(API+f'memory/entries/{ident}/archive', headers=writer,
                                 json={'expected_etag': before['etag']})
        else:
            result = client.post('/local/v2/memory/compact', headers=admin,
                                 json={'member_id': member, 'expected_etag': before['etag']})
        assert result.status_code == 503, result.text
        if failure == 'key_recheck':
            assert calls == 2
    with warehouse.read_snapshot() as db:
        assert db.execute('SELECT COUNT(*) FROM audit_log').fetchone()[0] == audits_before
    assert get(client, writer, 'memory', include_expired='true') == before
    assert {path.relative_to(root): path.read_bytes() for path in root.rglob('*.md')} == files


def test_cli_parser_omits_choices_for_boolean_optional_action_py314_compat(monkeypatch):
    import argparse
    from importlib.machinery import SourceFileLoader
    from importlib.util import module_from_spec, spec_from_loader
    from pathlib import Path

    cli_path = Path(__file__).resolve().parents[3] / 'packages' / 'openhealth-agent-skill' / 'bin' / 'openhealth-cli'
    loader = SourceFileLoader('openhealth_cli_py314_test', str(cli_path))
    spec = spec_from_loader(loader.name, loader)
    assert spec is not None
    cli_mod = module_from_spec(spec)
    loader.exec_module(cli_mod)

    original_init = argparse.BooleanOptionalAction.__init__

    def strict_py314_init(self, *args, **kwargs):
        if 'choices' in kwargs:
            raise TypeError("BooleanOptionalAction.__init__() got an unexpected keyword argument 'choices'")
        return original_init(self, *args, **kwargs)

    monkeypatch.setattr(argparse.BooleanOptionalAction, '__init__', strict_py314_init)
    parsed_mcp = cli_mod.parser().parse_args(['mcp', '--stdio'])
    assert parsed_mcp.command == 'mcp' and parsed_mcp.stdio is True
    assert cli_mod.parser().parse_args(['memory', 'get', '--include-expired']).include_expired is True
    assert cli_mod.parser().parse_args(['memory', 'get', '--no-include-expired']).include_expired is False
    assert cli_mod.parser().parse_args(['memory', 'get']).include_expired is None


def test_sunday_sleep_moves_between_weeks_on_late_monday_upload_and_delete(agent_family):
    warehouse, _, client, member, _, writer, *_ = agent_family
    with warehouse.transaction() as db:
        pair, device = attach(db, warehouse.config, warehouse.keys, member)

    def ingest(segment):
        payload = fact_batch(pair.device_id, 30) | dict(samples=[], workouts=[], sleep_segments=[segment])
        warehouse.accept(seal_batch(payload, pair, device))

    def week_hours(week):
        with warehouse.read_snapshot() as db:
            raw, = db.execute("SELECT summary_json FROM health_weekly_summary WHERE member_id=? AND week_id=?",
                              (member, week)).fetchone()
            return json.loads(raw)["averages"].get("sleep_duration_h")

    sunday, monday = '2026-11-08', '2026-11-09'
    early = dict(external_uuid=uid(), stage='core', operation='upsert',
                 start_time=sunday+'T23:00:00Z', end_time=sunday+'T23:30:00Z')
    late = dict(external_uuid=uid(), stage='deep', operation='upsert',
                start_time=monday+'T00:10:00Z', end_time=monday+'T07:00:00Z')
    ingest(early)
    assert week_hours('2026-W45') == .5
    ingest(late)
    night = get(client, writer, 'sleep', date=monday)
    assert night['summary']['asleep_total_minutes'] == 440
    assert [item['attributed_local_date'] for item in night['segments']] == [monday, monday]
    assert get(client, writer, 'sleep', date=sunday)['segments'] == []
    assert week_hours('2026-W45') is None
    assert week_hours('2026-W46') == 7.33
    ingest(late | {'operation': 'delete'})
    assert week_hours('2026-W45') == .5
    assert week_hours('2026-W46') is None
    assert get(client, writer, 'sleep', date=sunday)['summary']['asleep_total_minutes'] == 30
