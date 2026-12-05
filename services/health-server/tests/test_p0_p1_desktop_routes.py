"""Exercise additive desktop contracts through the real SQLCipher Mac API."""

from dataclasses import replace
from datetime import date, datetime, timedelta, timezone
import json
from pathlib import Path

import pytest
from starlette.testclient import TestClient

from test_fm1_family_warehouse import attach, fact_batch, family, uid
from test_fm3_personal_agent import get as agent_get, issue
from health_server.relay_crypto import seal_batch

from health_server.ingest import IngestRepository
from health_server.mac_api import MacAPI
from health_server.mac_desktop_read import OPTIONAL_METRICS
from health_server.mac_keys import KeyUnavailable
from health_server.mac_relay import MacPuller
from health_server.memory_store import MarkdownMemoryStore


TODAY = date(2026, 12, 4)
NOW = '2026-12-04T12:00:00Z'
PREFIX = '/local/v2/'


def day(offset=0):
    return (TODAY + timedelta(days=offset)).isoformat()


def response(res, status=200):
    assert res.headers['cache-control'] == 'no-store'
    assert res.headers['x-content-type-options'] == 'nosniff'
    assert res.status_code == status, res.text
    return res.json()


@pytest.fixture
def desktop(family, tmp_path):
    warehouse, api, client, admin, read, times = family
    times[0] = datetime(2026, 12, 4, 12, tzinfo=timezone.utc).timestamp()
    warehouse.config = replace(warehouse.config, memory_root=str(tmp_path / 'memory'), timezone='UTC')
    owner = response(client.get(PREFIX + 'members', headers=read))['items'][0]['member_id']
    other = response(client.post(PREFIX + 'members', json={'slug': 'other', 'display_name': 'Other'}, headers=admin), 201)
    return warehouse, api, client, admin, read, owner, other['member_id']


def set_preferences(client, admin, member, **fields):
    return client.post(PREFIX + f'members/{member}/preferences', headers=admin, json=fields)


def sample(metric, unit, value, stamp, time='06:10:00'):
    return dict(external_uuid=uid(), metric_type=metric, original_type=metric, unit=unit, value=value, operation='upsert',
                start_time=stamp + 'T' + time + 'Z', end_time=stamp + 'T' + time + 'Z',
                metadata={'private': 'SAMPLE_SENTINEL'})


def ingest_insights(warehouse, member, offsets):
    with warehouse.transaction() as db:
        pairing, _ = attach(db, warehouse.config, warehouse.keys, member)
        batch = fact_batch(pairing.device_id, 10)
        batch.update(samples=[], sleep_segments=[], workouts=[])
        for offset in offsets:
            stamp = day(offset)
            batch['sleep_segments'].append(dict(external_uuid=uid(), stage='deep', operation='upsert',
                                                 start_time=day(offset - 1)+'T23:00:00Z', end_time=stamp+'T07:00:00Z'))
            batch['samples'].extend([
                sample('hrv_ms','ms',20 if offset == 0 else 50,stamp),
                sample('hrv_ms','ms',160,stamp,'12:00:00'),
                sample('resting_heart_rate_bpm','bpm',75 if offset == 0 else 60,stamp),
                sample('steps','count',4000 if offset < -29 else 8000,stamp),
                sample('stand_hours','h',8,stamp),
                sample('respiratory_rate_bpm','count/min',17 if offset == 0 else 15,stamp),
            ])
        batch['sleep_segments'].append(dict(external_uuid=uid(), stage='in_bed', operation='upsert',
                                             start_time=day(-1)+'T22:30:00Z', end_time=day()+'T07:00:00Z'))
        optional_values = {'dietary_water_ml': 0, 'wrist_temperature_delta_c': 36.5}
        batch['samples'].extend(sample(metric,unit,optional_values.get(metric,1),day())
                                for metric,_,_,unit,_,_ in OPTIONAL_METRICS if metric != 'respiratory_rate_bpm')
        repo = IngestRepository(warehouse.db_path, member_id=member, publish_outbox=False)
        repo.ingest_batch(batch, connection=db)


def test_overview_sleep_longevity_catalog_and_night_trend(desktop):
    warehouse, _, client, admin, read, owner, other = desktop
    ingest_insights(warehouse, owner, [*range(-16, 1), *range(-65, -51)])
    with warehouse.transaction() as db:
        db.executemany(
            "INSERT INTO member_agent_records(record_id,member_id,record_type,local_date,record_key,title,"
            "summary_markdown,payload_json,created_at,updated_at) VALUES (?,?,'daily_brief',?,?,?,?,?,?,?)",
            [(uid(), owner, day(-1), 'morning_outlook', 'Morning', '晨间正文', '{"private":"PAYLOAD_SENTINEL"}', NOW, NOW),
             (uid(), owner, day(-1), 'evening_review', 'Evening', 'x' * 500, '{}', NOW, '2026-12-04T12:01:00Z'),
             (uid(), other, day(), 'morning_outlook', 'Other private', 'OTHER_SENTINEL', '{}', NOW, NOW)],
        )
    preference = response(set_preferences(client, admin, owner, sleep_target_min=540, elder_mobility_enabled=True,
                                          health_age_opt_in=True, age_years=50))
    assert preference == dict(sleep_target_min=540, max_hr_override=None, age_years=50, step_target=None,
                              elder_mobility_enabled=True, hide_scores_mode=False, health_age_opt_in=True)
    view = response(client.get(PREFIX+'overview', headers=read))
    assert view['local_date'] == day() and view['kpis']['steps']['value'] == 8000
    assert view['member_preferences'] == preference
    assert view['readiness']['status'] == 'ready'
    assert view['readiness']['adjustments']['vitals_cluster_status'] == 'notable_cluster'
    assert view['baseline_summary']['night_hrv']['value'] == 20
    assert len(view['baseline_summary']['vitals']) == 5
    assert any(item['insight_key']=='physiologic_strain_cluster' for item in view['baseline_summary']['derived_insights'])
    assert view['latest_agent_brief'] is None
    brief = response(client.get(PREFIX+'overview', headers=read, params={'date':day(-1)}))['latest_agent_brief']
    assert brief['latest']['record_key'] == 'evening_review'
    assert brief['morning_outlook']['summary_markdown'] == '晨间正文'
    assert len(brief['evening_review']['summary_markdown']) == 400
    serialized = json.dumps(view)
    assert all(sentinel not in serialized for sentinel in ('SAMPLE_SENTINEL','PAYLOAD_SENTINEL','OTHER_SENTINEL'))
    assert view['longevity_teaser']['elder_mobility_included'] is True
    assert view['longevity_teaser']['positive_pillars'][0]['dimension_key'] == 'daily_activity'
    assert view['acwr_7d_28d']['status'] == 'calibrating'

    sleep = response(client.get(PREFIX+'sleep/segments', headers=read, params={'date':day()}))
    dimensions = sleep['sleep_dimensions']
    assert sleep['summary']['asleep_total_minutes'] == 480
    assert dimensions['sleep_debt_7d_h'] == 7
    assert dimensions['consistency_14d_mad_min'] == 0
    assert dimensions['restorative_pct'] == 100
    assert dimensions['suggested_bedtime_window']

    longevity = response(client.get(PREFIX+'longevity', headers=read, params={'date':day()}))
    assert len(longevity['dimensions']) == 7
    assert longevity['health_age']['status'] == 'locked' and 'factors' not in longevity['health_age']
    response(set_preferences(client, admin, other, elder_mobility_enabled=True))
    other_longevity = response(client.get(PREFIX+'longevity', headers=read, params={'member_id':other}))
    assert len(other_longevity['dimensions']) == 6 and other_longevity['health_age']['status'] == 'disabled'
    assert other_longevity['status'] == 'insufficient_data'
    other_overview = response(client.get(PREFIX+'overview', headers=read, params={'member_id':other}))
    assert other_overview['readiness']['status'] == 'insufficient_data' and other_overview['kpis']['steps']['value'] is None
    assert other_overview['latest_agent_brief'] is None
    assert other_overview['longevity_teaser']['elder_mobility_included'] is False
    other_dated = response(client.get(PREFIX+'overview', headers=read, params={'member_id':other,'date':day()}))
    assert other_dated['latest_agent_brief']['morning_outlook']['title'] == 'Other private'
    assert response(client.get(PREFIX+'overview',headers=read,params={'date':day(-2)}))['latest_agent_brief'] is None

    response(set_preferences(client, admin, owner, hide_scores_mode=True))
    hidden_view = response(client.get(PREFIX+'overview', headers=read))
    hidden = hidden_view['readiness']
    assert hidden['hide_scores_mode'] and hidden['readiness_score'] is None and hidden['readiness_raw'] is None
    assert hidden['overall_baseline_tier'] and hidden['action_tier']
    assert all(hidden['adjustments'][key] is None for key in ('debt_buffer','cluster_penalty','sleep_debt_7d_h'))
    assert all(factor[field] is None for factor in hidden['factors']
               for field in ('z_score', 'effective_weight', 'baseline_p50', 'robust_sigma'))
    assert hidden_view['baseline_summary']['sleep']['efficiency_baseline']['value'] is None
    hidden_sleep = response(client.get(PREFIX+'sleep/segments', headers=read))
    assert hidden_sleep['summary'] == sleep['summary']
    assert hidden_sleep['summary']['stage_minutes']['deep'] == 480
    assert hidden_sleep['summary']['in_bed_minutes'] == 510
    hidden_dimensions = hidden_sleep['sleep_dimensions']
    assert hidden_dimensions['efficiency_pct'] is None and hidden_dimensions['efficiency_tier'] == 'high'
    assert hidden_dimensions['sleep_debt_7d_h'] is None and hidden_dimensions['sleep_debt_tier'] == 'elevated'
    hidden_longevity = response(client.get(PREFIX+'longevity', headers=read))
    assert hidden_longevity['health_age'] is None
    assert all(item['relative_change'] is None and item['level_tier'] for item in hidden_longevity['dimensions'])
    hidden_brief = response(client.get(PREFIX+'overview', headers=read, params={'date':day(-1)}))['latest_agent_brief']
    assert hidden_brief['morning_outlook']['summary_markdown'] != '晨间正文'
    assert len(response(client.get(PREFIX+'metrics/catalog', headers=read))['items']) == 13
    expanded = response(client.get(PREFIX+'metrics/catalog', headers=read, params={'include_optional':'true'}))['items']
    assert len(expanded) == 23 and expanded[-1]['metric_type'] == 'night_hrv_ms'
    assert expanded[-1]['domain'] == 'heart' and expanded[-1]['latest_value'] == 20
    for metric,_,_,unit,_,_ in OPTIONAL_METRICS:
        trend = response(client.get(PREFIX+f'metrics/{metric}/trend', headers=read, params={'limit':1}))
        samples = response(client.get(PREFIX+f'metrics/{metric}/samples', headers=read))
        assert trend['normalized_unit'] == samples['items'][0]['normalized_unit'] == unit
        assert trend['points'][0]['state'] == ('natural_zero' if metric == 'dietary_water_ml' else 'positive')

    path = PREFIX+'metrics/night_hrv_ms/trend'
    trend = response(client.get(path, headers=read, params={'from':day(), 'to':day(1), 'include_baseline':'true'}))
    assert [point['state'] for point in trend['points']] == ['positive','missing']
    assert trend['points'][0]['value'] == 20 and trend['points'][0]['sample_count'] == 1
    assert trend['baseline_band']['p50'] is None and trend['baseline_band']['observed_days'] == 17
    sparse = response(client.get(path, headers=read, params={'to':day(-17), 'limit':1}))
    assert [point['local_date'] for point in sparse['points']] == [day(-52)]
    response(client.get(PREFIX+'metrics/night_hrv_ms/samples', headers=read),400)


def test_workout_zones_effort_and_acwr_independent_of_page_filters(desktop):
    warehouse, _, client, admin, read, owner, _ = desktop
    response(set_preferences(client, admin, owner, max_hr_override=200))
    with warehouse.transaction() as db:
        pairing, _ = attach(db, warehouse.config, warehouse.keys, owner)
        batch = fact_batch(pairing.device_id, 10)
        batch.update(samples=[], sleep_segments=[], workouts=[])
        for offset in (-23,-16,-9,0):
            stamp = day(offset)
            batch['workouts'].append(dict(external_uuid=uid(), workout_type='walking' if offset else 'running',
                                          operation='upsert', duration_sec=600, avg_heart_rate=141.5, max_heart_rate=142,
                                          start_time=stamp+'T06:00:00Z',
                                          end_time=stamp+'T06:10:00Z'))
            batch['samples'] += [sample('heart_rate_bpm','bpm',141,stamp,'06:00:00'),
                                 sample('heart_rate_bpm','bpm',142,stamp,'06:01:00'),
                                 sample('workout_effort_score','score',8,stamp,'06:00:00')]
        IngestRepository(warehouse.db_path, member_id=owner, publish_outbox=False).ingest_batch(batch, connection=db)
    url = PREFIX+'workouts'
    view = response(client.get(url, headers=read, params={'limit':1,'workout_type':'running'}))
    assert len(view['items']) == 1
    workout = view['items'][0]
    assert workout['hr_zones_minutes']['zone_3'] == 1
    assert workout['workout_effort_score'] == 8 and workout['training_load'] > 0
    assert workout['estimated_hr_max'] is False
    assert workout['training_load_method']['zone_weights'] == [1, 2, 3, 4, 5]
    assert view['acwr_7d_28d']['acwr'] == 1
    assert response(client.get(url, headers=read, params={'limit':1}))['acwr_7d_28d'] == view['acwr_7d_28d']
    response(set_preferences(client, admin, owner, max_hr_override=None, age_years=40))
    assert response(client.get(url, headers=read))['items'][0]['estimated_hr_max'] is True
    response(set_preferences(client, admin, owner, hide_scores_mode=True))
    hidden = response(client.get(url, headers=read))
    assert hidden['items'][0]['training_load'] is None and hidden['items'][0]['workout_effort_score'] is None
    assert hidden['items'][0]['training_load_method'] is None
    assert hidden['items'][0]['duration_sec'] == 600 and hidden['items'][0]['hr_zones_minutes']
    assert hidden['items'][0]['avg_heart_rate_bpm'] == 141.5 and hidden['items'][0]['max_heart_rate_bpm'] == 142
    assert hidden['items'][0]['training_coverage'] == workout['training_coverage']
    assert hidden['acwr_7d_28d']['band'] == 'in_range'
    assert all(hidden['acwr_7d_28d'][key] is None for key in ('acwr','load_7d','load_28d'))


def test_memory_updates_read_disk_preserve_frontmatter_and_audit(desktop):
    warehouse, _, client, admin, read, _, other = desktop
    store = MarkdownMemoryStore(warehouse.config.resolve_memory_root())
    path = PREFIX+'memory'
    initial = response(client.get(path, headers=read, params={'member_id':other}))
    root = Path(initial['disk_path'])
    assert root.name == 'other' and initial['member_slug'] == 'other'
    profile = root/'profile.md'
    manually_edited = profile.read_text().replace('schema_version: "oha-memory-md-v1"', "schema_version: 'oha-memory-md-v1'")
    manually_edited = manually_edited.replace('revision: 0', 'revision: 0 # preserve this')
    extra = 'extra: "contains \\x23 and spaces" # keep quoted scalar\n'
    profile.write_text(manually_edited.replace('updated_by:', extra+'updated_by:',1)+'\nPRIVATE_MEMORY_SENTINEL\n')
    latest = response(client.get(path, headers=read, params={'member_id':other}))
    assert latest['etag'] != initial['etag'] and latest['freeform_notes_present'] and not latest['parse_warnings']
    assert 'PRIVATE_MEMORY_SENTINEL' not in client.get(path, headers=read).text
    proposed = store.upsert_memory_entry(
        'other', doc_type='active_context', section='proposed', fact='PRIVATE_PROPOSAL_SENTINEL',
        status='proposed', expected_etag=latest['etag'], today=TODAY,
    )
    entry_id = proposed['entry']['entry_id']
    resolve = path+f'/proposals/{entry_id}/resolve'
    req = dict(member_id=other,action='accept',target_section='preferences',expected_etag=latest['etag'])
    assert response(client.post(resolve, headers=admin, json=req),409) == {
        'error':'memory_etag_conflict','current_etag':proposed['new_etag'],
    }
    req['expected_etag'] = proposed['new_etag']
    accepted = response(client.post(resolve, headers=admin, json=req))
    assert accepted['entry']['source'] == 'mac-ui' and accepted['entry']['section'] == 'preferences'
    assert 'revision: 1 # preserve this' in profile.read_text() and extra in profile.read_text()
    expired = store.upsert_memory_entry(
        'other',doc_type='active_context',section='events',fact='PRIVATE_EXPIRED_SENTINEL',
        valid_from=day(-2),expires_at=day(-1),today=TODAY,expected_etag=accepted['new_etag'],
    )
    now = response(client.get(path, headers=read, params={'member_id':other}))
    assert now['expired_pending_count'] == 1
    assert 'PRIVATE_EXPIRED_SENTINEL' not in json.dumps(now)
    expanded = response(client.get(path, headers=read, params={'member_id':other,'include_expired':'true'}))
    assert 'PRIVATE_EXPIRED_SENTINEL' in json.dumps(expanded)
    compact = response(client.post(path+'/compact', headers=admin, json={'member_id':other,'expected_etag':expired['new_etag']}))
    assert compact['archived_count'] == 1 and compact['new_etag'] != expired['new_etag']
    audit = response(client.get(PREFIX+'audit/events', headers=read, params={'member_id':other}))
    actions = {item['action'] for item in audit['items']}
    assert {'family.memory.proposals.resolve','family.memory.compact'} <= actions
    assert 'PRIVATE_' not in json.dumps(audit)
    with warehouse.read_snapshot() as db:
        assert not db.execute("SELECT 1 FROM audit_log WHERE metadata_json LIKE '%PRIVATE_%'").fetchone()


@pytest.mark.parametrize('bad_yaml', ['revision: 2', 'extra: {item: yes}', 'extra: [one, two]',
                                     'extra:\n  child: value', 'extra:\n- value', 'illegal line',
                                     'extra: "bad\\q"', 'extra: &alias test'])
def test_strict_frontmatter_refuses_structural_mutation(desktop, bad_yaml):
    _, _, client, admin, read, _, _ = desktop
    path = PREFIX+'memory'
    view = response(client.get(path, headers=read))
    profile = Path(view['disk_path'])/'profile.md'
    damaged = profile.read_text().replace('\nupdated_by:', '\n'+bad_yaml+'\nupdated_by:', 1)
    profile.write_text(damaged)
    view = response(client.get(path, headers=read))
    assert view['profile']['read_only'] and view['parse_warnings']
    error = response(client.post(path+'/compact', headers=admin, json={}),422)
    assert error == {'error':'memory_format_corrupted'} and profile.read_text() == damaged


def test_experiment_sample_gate_existing_log_correction_and_isolation(desktop):
    warehouse, _, client, admin, read, owner, other = desktop
    path = PREFIX+'experiments'
    body = dict(tag_key='late_caffeine', title='Synthetic experiment', target_metric='night_hrv_ms', started_date=day(-14))
    experiment = response(client.post(path,headers=admin,json=body),201)
    edit = path + '/' + experiment['experiment_id']
    response(client.post(path,headers=admin,json=body),409)
    response(client.post(edit,headers=admin,json={'member_id':other,'status':'paused'}),404)
    response(client.post(edit,headers=admin,json={'status':'paused','log_correction':{'local_date':day(-1),'occurred':True}}),404)
    assert response(client.get(path,headers=read))['items'][0]['status'] == 'active'
    ingest_insights(warehouse, owner, range(-9,1))
    with warehouse.transaction() as db:
        db.executemany(
            "INSERT INTO member_behavior_logs(log_id,member_id,local_date,tag_key,occurred,value_text,"
            "logged_time_local,source,created_at,updated_at) VALUES (?,?,?,?,?,'PRIVATE_LOG_SENTINEL',"
            "'06:00','agent_chat',?,?)",
            [(uid(),owner,day(offset),body['tag_key'],offset < -5,NOW,NOW) for offset in range(-10,-1)],
        )
    listing = response(client.get(path,headers=read))
    item = listing['items'][0]
    assert item['sample_progress']['yes_count'] == 5 and item['sample_progress']['no_count'] == 4
    assert item['impact']['status'] == 'insufficient_samples' and item['impact']['p_value'] is None
    with warehouse.transaction() as db:
        db.execute("INSERT INTO member_behavior_logs(log_id,member_id,local_date,tag_key,occurred,source,created_at,updated_at)"
                   " VALUES (?,?,?,?,0,'agent_chat',?,?)",(uid(),owner,day(-1),body['tag_key'],NOW,NOW))
    result = response(client.post(edit,headers=admin,json={
        'status':'paused','log_correction':{'local_date':day(-1),'occurred':False,'value_text':'Corrected wording'},
    }))
    assert result['status'] == 'paused'
    listing = response(client.get(path,headers=read,params={'status':'paused'}))
    assert listing['items'][0]['impact']['p_value'] is not None
    response(set_preferences(client, admin, owner, hide_scores_mode=True))
    hidden = response(client.get(path,headers=read,params={'status':'paused'}))['items'][0]['impact']
    assert hidden['association_direction'] in ('higher','lower','neutral')
    assert (hidden['yes_count'], hidden['no_count']) == (5, 5)
    assert all(hidden[key] is None for key in ('difference','median_diff','p_value','mann_whitney_u'))
    assert listing['recent_logs'][0]['source'] == 'mac_correction'
    assert listing['recent_logs'][0]['value_text'] == 'Corrected wording'
    assert response(client.get(path,headers=read,params={'status':'active'}))['items'] == []
    other_view = response(client.get(path,headers=read,params={'member_id':other}))
    assert other_view['items'] == other_view['recent_logs'] == []
    assert 'PRIVATE_LOG_SENTINEL' not in client.get(PREFIX+'audit/events',headers=read).text


@pytest.mark.parametrize('fields', [
    {'sleep_target_min':239},{'sleep_target_min':721},{'max_hr_override':True},{'age_years':10.0},
    {'age_years':121},{'health_age_opt_in':1},{'unknown':True},{'member_id':None},
])
def test_preference_validation_is_atomic(desktop, fields):
    _, _, client, admin, read, owner, _ = desktop
    response(set_preferences(client,admin,owner,sleep_target_min=480))
    response(set_preferences(client,admin,owner,**fields),400)
    view = response(client.get(PREFIX+'overview',headers=read))
    assert view['member_preferences']['sleep_target_min'] == 480


def test_admin_token_memory_scopes_and_desktop_route_boundaries(desktop, monkeypatch):
    warehouse, api, client, admin, read, owner, _ = desktop
    token_path = PREFIX+'agent-tokens'
    def issue(**options):
        return client.post(token_path,headers=admin,json={'member_id':owner,'label':'Synthetic agent',**options})
    default = response(issue(),201)['token_id']
    writer = response(issue(can_write_memory=True, scopes=['memory:write'], allowed_metrics=['dietary_water_ml']),201)['token_id']
    response(issue(scopes=['memory:write']),400)
    response(issue(allowed_metrics=['night_hrv_ms']),400)
    tokens = {item['token_id']:item for item in response(client.get(PREFIX+'members/'+owner,headers=read))['agent_tokens']}
    assert 'memory:read' in tokens[default]['scopes'] and 'memory:write' not in tokens[default]['scopes']
    assert tokens[writer]['scopes'] == ['memory:write'] and tokens[writer]['allowed_metrics'] == ['dietary_water_ml']
    path = PREFIX+'memory/compact'
    response(client.get(path,headers=read),405)
    response(client.get(PREFIX+'memory',headers=admin),401)
    response(client.post(path,headers=read,json={}),401)
    response(client.post(path,headers={**admin,'Host':'other.test'},json={}),403)
    response(client.post(path,headers={**admin,'Origin':'null'},json={}),403)
    response(client.post(path+'?member_id='+owner,headers=admin,json={}),400)
    response(client.post(path,headers={**admin,'Content-Type':'application/json'},
                         content='{"expected_etag":"a","expected_etag":"b"}'),400)
    response(client.get(PREFIX+'memory',headers=read,params={'include_expired':'1'}),400)
    response(client.get(PREFIX+'memory',headers=read,params={'member_id':uid()}),404)
    nonlocal_client = TestClient(api, base_url=str(client.base_url),client=('192.0.2.5',12345))
    try:
        response(nonlocal_client.post(path,headers=admin,json={}),403)
    finally:
        nonlocal_client.close()
    assert not warehouse.config.resolve_memory_root().exists()

    with monkeypatch.context() as patch:
        def missing_key(*args):
            raise KeyUnavailable()
        patch.setattr(warehouse,'_load_warehouse_key',missing_key)
        response(client.get(PREFIX+'memory',headers=read),503)
        response(client.post(path,headers=admin,json={}),503)
    warehouse.config = replace(warehouse.config, key_ids={k:v for k,v in warehouse.config.key_ids.items() if k != 'admin'})
    standalone = TestClient(MacAPI(warehouse,MacPuller(warehouse)),base_url=str(client.base_url))
    try:
        response(standalone.get(PREFIX+'memory',headers=read),404)
    finally:
        standalone.close()


def test_overview_ignores_default_and_other_dates_and_step_target_is_optional(desktop):
    warehouse, _, client, admin, read, owner, _ = desktop
    ingest_insights(warehouse, owner, range(-8, 1))
    _, token = issue(client, admin, owner)
    for offset, kind, key in ((-1,'daily_brief','morning_outlook'), (0,'daily_brief','default'),
                              (0,'monitoring_record','evening_review'), (1,'daily_brief','evening_review')):
        saved = client.post('/agent/v1/records', headers=token, json={
            'record_type':kind, 'local_date':day(offset), 'record_key':key, 'title':'Synthetic',
            'summary_markdown':'Synthetic body'})
        assert saved.status_code == 201
    view = response(client.get(PREFIX+'overview', headers=read))
    assert view['local_date'] == day() and view['latest_agent_brief'] is None
    assert response(client.get(PREFIX+'overview',headers=read,params={'date':day(-1)}))[
        'latest_agent_brief']['latest']['record_key'] == 'morning_outlook'
    assert response(client.get(PREFIX+'overview',headers=read,params={'date':day(2)}))['latest_agent_brief'] is None

    def steps(result):
        dimension = next(item for item in result['dimensions'] if item['dimension_key'] == 'daily_activity')
        return next(factor for factor in dimension['factors'] if factor['metric'] == 'steps')

    desktop_view = response(client.get(PREFIX+'longevity', headers=read))
    assert steps(desktop_view)['recent_target_days'] is None
    assert steps(agent_get(client, token, 'longevity'))['recent_target_days'] is None
    response(set_preferences(client, admin, owner, step_target=8000))
    assert steps(response(client.get(PREFIX+'longevity', headers=read)))['recent_target_days'] == 9
    assert steps(agent_get(client, token, 'longevity'))['recent_target_days'] == 9


def test_family_healthkit_ingest_synchronizes_only_observed_behaviors(desktop):
    warehouse, _, client, admin, read, owner, _ = desktop
    _, token = issue(client, admin, owner)
    specs = [('mindful_session','mindful_minutes','min',10), ('caffeine','dietary_caffeine_mg','mg',60),
             ('dietary_water_ml','dietary_water_ml','mL',250)]
    experiments = [response(client.post(PREFIX+'experiments', headers=admin, json={
        'tag_key': tag, 'title':'Synthetic experiment', 'target_metric':'steps',
    }), 201) for tag, _, _, _ in specs]
    with warehouse.transaction() as db:
        pairing, private = attach(db, warehouse.config, warehouse.keys, owner)
    manual = client.post('/agent/v1/behavior-logs', headers=token, json={
        'local_date':day(-4), 'tag_key':'caffeine', 'occurred':False, 'value_text':'manual',
    })
    assert manual.status_code == 201

    def ingest(rows):
        batch = fact_batch(pairing.device_id, 10)
        batch.update(batch_id=uid(), samples=rows, sleep_segments=[], workouts=[])
        warehouse.accept(seal_batch(batch, pairing, private))

    positives = [sample(metric, unit, value, day(-4)) for _, metric, unit, value in specs]
    ingest([*positives, sample('mindful_minutes','min',0,day(-3)),
            *(sample('steps','count',8000,day(offset)) for offset in (-3,-2,-1,0))])
    corrected = response(client.post(PREFIX+'experiments/'+experiments[0]['experiment_id'], headers=admin, json={
        'log_correction':{'local_date':day(-4),'occurred':True,'value_text':'corrected'},
    }))
    assert corrected['status'] == 'active'
    extra_water = sample('dietary_water_ml','mL',100,day(-4))
    ingest([sample('mindful_minutes','min',12,day(-4)), extra_water])
    with warehouse.read_snapshot() as db:
        logs = db.execute('SELECT local_date,tag_key,occurred,value_text,source FROM member_behavior_logs '
                          'WHERE member_id=? ORDER BY local_date,tag_key',(owner,)).fetchall()
    assert logs == [
        (day(-4),'caffeine',0,'manual','agent_chat'),
        (day(-4),'dietary_water_ml',1,'350.0','healthkit_auto'),
        (day(-4),'mindful_session',1,'corrected','mac_correction'),
        (day(-3),'mindful_session',0,'0.0','healthkit_auto'),
    ]
    desk_items = response(client.get(PREFIX+'experiments',headers=read))['items']
    agent_items = agent_get(client, token, 'experiments/impacts')['items']
    for impacts in (agent_items, [item['impact'] for item in desk_items]):
        counts = {row['tag_key']:(row['yes_count'],row['no_count']) for row in impacts}
        assert counts == {'mindful_session':(1,1),'caffeine':(0,1),'dietary_water_ml':(1,0)}


@pytest.mark.parametrize('status', ['archived', 'paused', 'completed'])
def test_inactive_experiment_drops_auto_log_when_sole_zero_sample_is_deleted(desktop, status):
    warehouse, _, client, admin, read, owner, _ = desktop
    _, token = issue(client, admin, owner)
    path = PREFIX+'experiments'
    experiment = response(client.post(path, headers=admin, json={
        'tag_key': 'water', 'title': 'Synthetic hydration experiment', 'target_metric': 'steps',
    }), 201)
    with warehouse.transaction() as db:
        pairing, private = attach(db, warehouse.config, warehouse.keys, owner)

    def ingest(rows):
        batch = fact_batch(pairing.device_id, 10)
        batch.update(samples=rows, sleep_segments=[], workouts=[])
        warehouse.accept(seal_batch(batch, pairing, private))

    water = sample('dietary_water_ml', 'mL', 0, day(-2))
    ingest([water, sample('steps', 'count', 8000, day(-1))])
    response(client.post(path+'/'+experiment['experiment_id'], headers=admin, json={'status': status}))

    def no_counts():
        desktop_items = response(client.get(path, headers=read, params={'status': status}))['items']
        agent_items = agent_get(client, token, 'experiments/impacts', experiment_id=experiment['experiment_id'])['items']
        return desktop_items[0]['impact']['no_count'], agent_items[0]['no_count']

    assert no_counts() == (1, 1)
    deleted = {key: value for key, value in water.items() if key not in ('unit', 'value', 'metadata')}
    ingest([dict(deleted, operation='delete')])
    assert no_counts() == (0, 0)
    with warehouse.read_snapshot() as db:
        assert not db.execute("SELECT 1 FROM member_behavior_logs WHERE member_id=? AND tag_key='water' "
                              "AND source='healthkit_auto'", (owner,)).fetchone()


def test_wrist_temperature_trend_and_night_baseline_exclude_legacy_deltas(desktop):
    warehouse, _, client, _, read, owner, _ = desktop
    ingest_insights(warehouse, owner, range(-8, 1))
    with warehouse.transaction() as db:
        row = db.execute("SELECT local_date,device_id,unit FROM health_samples WHERE member_id=? "
                         "AND metric_type='wrist_temperature_delta_c'", (owner,)).fetchone()
        bad = uid()
        time = day() + 'T06:12:00Z'
        db.execute("INSERT INTO health_samples(member_id,id,external_uuid,metric_type,original_type,value,unit,"
                   "start_time_utc,end_time_utc,local_date,device_id,created_at,updated_at) "
                   "VALUES (?,?,?,'wrist_temperature_delta_c','wrist_temperature_delta_c',0.2,?,?,?,?,?,?,?)",
                   (owner,bad,bad,row[2],time,time,row[0],row[1],time,time))
    view = response(client.get(PREFIX+'overview', headers=read))
    trend = response(client.get(PREFIX+'metrics/wrist_temperature_delta_c/trend', headers=read))
    assert trend['points'][0]['value'] == 36.5 and trend['points'][0]['sample_count'] == 1
    assert view['baseline_summary']['vitals']['wrist_temperature_delta_c']['value'] == 36.5
