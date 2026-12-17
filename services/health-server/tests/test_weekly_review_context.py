"""Weekly-review calendar, observation, privacy and bounded-query contracts."""

from contextlib import contextmanager
from dataclasses import replace
from datetime import date, datetime, timedelta, timezone
from io import BytesIO
import json
import runpy
from statistics import median, quantiles
from threading import Event, Thread
from types import SimpleNamespace

import pytest

from health_server.insights_engine import apply_hide_scores_projection
from health_server.mac_family_admin import uid
from health_server.summary import SummaryRepository
from health_server.weekly_review import (
    DESKTOP_METRICS, compute_slow_drift,
    compute_weekly_core, resolve_review_period,
)
from test_fm1_family_warehouse import family
from test_fm3_personal_agent import API, CLI, get, issue, make_member, rpc, run_cli
from test_p0_p1_agent_mcp_cli import agent_listener


NOW = '2026-12-07T12:00:00Z'
REPORT_START = date(2026, 11, 30)
REPORT_END = date(2026, 12, 6)
WEEK = '2026-W49'


@pytest.fixture
def review(family):
    warehouse, app, client, admin, desktop, clock = family
    config = replace(warehouse.config, timezone='UTC')
    warehouse.config = app.agent.config = config
    clock[0] = datetime.fromisoformat(NOW.replace('Z', '+00:00')).timestamp()
    member = client.get('/local/v2/members', headers=desktop).json()['items'][0]['member_id']
    other = make_member(client, admin)
    _, auth = issue(client, admin, member)
    return SimpleNamespace(warehouse=warehouse, app=app, client=client, admin=admin, desktop=desktop,
                           clock=clock, member=member, other=other, auth=auth)


def sample(db, member, stamp, value, metric='steps', *, at='06:00:00', updated=NOW, deleted=0):
    stamp = stamp.isoformat() if isinstance(stamp, date) else stamp
    identifier = uid()
    unit = {'steps': 'count', 'exercise_minutes': 'min', 'active_energy_kcal': 'kcal',
            'hrv_ms': 'ms', 'wrist_temperature_delta_c': 'degC'}.get(metric, 'bpm')
    db.execute('INSERT INTO health_samples(id,member_id,external_uuid,metric_type,original_type,value,unit,'
               'start_time_utc,end_time_utc,local_date,device_id,is_deleted,created_at,updated_at) '
               'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
               (identifier, member, identifier, metric, metric, value, unit, stamp+'T'+at+'Z', stamp+'T'+at+'Z',
                stamp, 'synthetic', deleted, updated, updated))


def sleep(db, member, stamp, *, stage='core'):
    stamp = stamp.isoformat() if isinstance(stamp, date) else stamp
    identifier = uid()
    db.execute('INSERT INTO health_sleep_segments(id,member_id,external_uuid,stage,start_time_utc,end_time_utc,'
               'local_date,device_id,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?)',
               (identifier, member, identifier, stage, stamp+'T00:00:00Z', stamp+'T08:00:00Z',
                stamp, 'synthetic', NOW, NOW))


def workout(db, member, stamp, *, duration=1800, kind='running', deleted=0):
    stamp = stamp.isoformat() if isinstance(stamp, date) else stamp
    identifier = uid()
    db.execute('INSERT INTO health_workouts(id,member_id,external_uuid,workout_type,start_time_utc,end_time_utc,'
               'local_date,duration_sec,device_id,is_deleted,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
               (identifier, member, identifier, kind, stamp+'T09:00:00Z', stamp+'T10:00:00Z',
                stamp, duration, 'synthetic', deleted, NOW, NOW))


def context(review, auth=None, **params):
    return get(review.client, auth or review.auth, 'weekly-review-context', **params)


def desktop_result(review, **params):
    response = review.client.get('/local/v2/weekly-review-trends', headers=review.desktop, params=params)
    assert response.status_code == 200, response.text
    assert response.headers['cache-control'] == 'no-store'
    return response.json()


@pytest.mark.parametrize(('today', 'selected', 'expected'), [
    (date(2027, 1, 4), None, ('2026-W53', '2026-12-28', '2027-01-03')),
    (date(2021, 1, 4), '2020-W53', ('2020-W53', '2020-12-28', '2021-01-03')),
    (date(2026, 1, 5), '2026-W01', ('2026-W01', '2025-12-29', '2026-01-04')),
])
def test_iso_calendar_across_year_and_real_w53(today, selected, expected):
    period = resolve_review_period(today, selected)
    assert (period.week_id, period.start.isoformat(), period.end.isoformat()) == expected
    core = compute_weekly_core(period, {})
    assert len(core['weekly_series']) == 12
    assert core['period']['elapsed_days'] == 7 and core['period']['is_partial'] is False


@pytest.mark.parametrize('selected', ['2025-W53', '2026-W00', '2026-W54', '2026-W1', '26-W49',
                                      '0000-W01', '0001-W01', '0001-W17', '2027-W01', '9999-W52',
                                      '2026-W49 ', '２０２６-W49'])
def test_invalid_future_and_very_early_weeks_return_400(review, selected):
    response = review.client.get(API+'weekly-review-context', headers=review.auth, params={'week_id': selected})
    assert response.status_code == 400 and response.json()['error'] == 'invalid_request'
    desktop = review.client.get('/local/v2/weekly-review-trends', headers=review.desktop, params={'week_id': selected})
    assert desktop.status_code == 400 and desktop.json()['error'] == 'invalid_request'
    if selected in ('2027-W01', '9999-W52'):
        assert response.json()['message'] == 'future week_id is not allowed'
        assert desktop.json()['message'] == 'future week_id is not allowed'
    else:
        assert response.json()['message'] == desktop.json()['message'] == 'invalid week_id'


def test_default_uses_local_today_and_partial_week_excludes_future_days(review):
    # UTC Sunday is already Monday in the repository timezone.
    review.clock[0] = datetime(2026, 12, 6, 20, tzinfo=timezone.utc).timestamp()
    config = replace(review.warehouse.config, timezone='Asia/Shanghai')
    review.warehouse.config = review.app.agent.config = config
    with review.warehouse.transaction() as db:
        sample(db, review.member, '2026-12-07', 0)
        sample(db, review.member, '2026-12-08', 10000)
    assert context(review)['review_week_id'] == WEEK
    result = context(review, week_id='2026-W50')
    assert result['as_of_date'] == '2026-12-07'
    assert result['period'] == dict(week_id='2026-W50', start_date='2026-12-07', end_date='2026-12-13',
                                   period_days=7, elapsed_days=1, is_partial=True)
    assert result['comparison']['steps']['current_week'] == dict(value=0.0, state='natural_zero', observed_days=1, elapsed_days=1)
    desktop = desktop_result(review, week_id='2026-W50')
    assert desktop['metrics'][0]['points'][-1]['elapsed_days'] == 1
    assert desktop['metrics'][0]['points'][-1]['value'] == 0.0


def test_baseline_valid_day_weighting_minimum_and_observed_zero(review):
    with review.warehouse.transaction() as db:
        for offset in range(7):
            sample(db, review.member, REPORT_START-timedelta(days=offset+1), 100)
        sample(db, review.member, REPORT_START-timedelta(days=21), 1000)
        sample(db, review.member, REPORT_START, 0)
        sample(db, review.member, REPORT_START, 0)  # daily SUM then daily mean
        for offset in range(6):
            sample(db, review.member, REPORT_START-timedelta(days=offset+1), 0, 'exercise_minutes')
    result = context(review)
    baseline = result['comparison']['steps']['baseline_4w']
    assert baseline['value'] == 212.5 and baseline['observed_days'] == 8
    assert baseline['status'] == 'ready' and baseline['includes_previous_week'] is True
    assert result['baseline_period']['weighting'] == 'valid_day_weighted'
    assert result['comparison']['steps']['current_week']['value'] == 0.0
    assert result['comparison']['steps']['current_week']['state'] == 'natural_zero'
    insufficient = result['comparison']['exercise_minutes']['baseline_4w']
    assert insufficient['observed_days'] == 6 and insufficient['value'] is None and insufficient['status'] == 'insufficient_data'
    missing = result['comparison']['resting_heart_rate_bpm']['current_week']
    assert missing == dict(value=None, state='missing', observed_days=0, elapsed_days=7)
    with review.warehouse.transaction() as db:
        sample(db, review.member, REPORT_START-timedelta(days=7), 0, 'exercise_minutes')
    ready = context(review)['comparison']['exercise_minutes']['baseline_4w']
    assert ready['status'] == 'ready' and ready['value'] == 0.0 and ready['observed_days'] == 7


def test_awake_only_is_missing_sleep_and_hrv_uses_main_window(review):
    with review.warehouse.transaction() as db:
        sleep(db, review.member, REPORT_START, stage='awake')
        sleep(db, review.member, REPORT_START+timedelta(days=1))
        # A duplicate overlapping stage must not double sleep duration.
        sleep(db, review.member, REPORT_START+timedelta(days=1), stage='deep')
        sample(db, review.member, '2026-12-01', 40, 'hrv_ms')
        sample(db, review.member, '2026-12-01', 60, 'hrv_ms', at='08:15:00')
        sample(db, review.member, '2026-12-01', 999, 'hrv_ms', at='12:00:00')
    result = context(review)
    assert result['comparison']['sleep_duration_h']['current_week']['value'] == 8.0
    assert result['comparison']['sleep_duration_h']['current_week']['observed_days'] == 1
    hrv = result['comparison']['night_hrv_ms']['current_week']
    assert hrv['value'] == 50.0 and hrv['observed_days'] == 1
    desktop = desktop_result(review)
    assert [row['metric_type'] for row in desktop['metrics']] == [*DESKTOP_METRICS, 'night_hrv_ms']
    assert desktop['metrics'][-1]['points'][-1]['value'] == 50.0


def test_steps_consistency_default_preference_and_unknown_weeks(review):
    with review.warehouse.transaction() as db:
        for offset, value in ((0, 7000), (7, 6000), (14, 0), (28, 9000)):
            sample(db, review.member, REPORT_START-timedelta(days=offset), value)
    steps = context(review)['consistency_and_persistence']['steps_consistency_12w']
    assert steps == dict(threshold=6000, criterion_source='default_reference', window_weeks=12,
                         eligible_weeks=4, unknown_weeks=8, met_weeks=3, adherence_ratio=0.75)
    response = review.client.post(f'/local/v2/members/{review.member}/preferences', headers=review.admin,
                                  json={'step_target': 8000})
    assert response.status_code == 200
    steps = context(review)['consistency_and_persistence']['steps_consistency_12w']
    assert steps['threshold'] == 8000 and steps['criterion_source'] == 'member_preference'
    assert steps['met_weeks'] == 1 and steps['adherence_ratio'] == 0.25


def test_training_aggregate_l1_l2_and_resumption_only_report_week(review):
    with review.warehouse.transaction() as db:
        workout(db, review.member, '2026-11-22')
        workout(db, review.member, '2026-11-30', kind='traditional_strength_training')
        workout(db, review.member, '2026-12-02', duration=3300)
        workout(db, review.member, '2026-12-01', deleted=1)
    _, l1 = issue(review.client, review.admin, review.member, scopes=['read:l1'])
    l1_training = context(review, l1)['consistency_and_persistence']['training_persistence']
    l2_training = context(review)['consistency_and_persistence']['training_persistence']
    assert l1_training['current_week'] == dict(workout_count=2, total_duration_min=85, by_type=None)
    assert l1_training['recent_4w']['by_type'] is None
    assert len(l2_training['current_week']['by_type']) == 2
    assert l1_training['weeks_with_workouts_12w'] == dict(active_weeks=2, window_weeks=12, total_workouts=3, total_duration_min=115)
    assert l1_training['resumption_observation'] == dict(observed=True, gap_days=8, resumed_date=None, observation_only=True)
    assert l2_training['resumption_observation']['resumed_date'] == '2026-11-30'
    review.clock[0] += 7*86400
    assert context(review)['consistency_and_persistence']['training_persistence']['resumption_observation']['observed'] is False


def test_regular_sunday_workout_is_not_a_resumption(review):
    with review.warehouse.transaction() as db:
        for stamp in ('2026-11-15', '2026-11-22', '2026-11-29', '2026-12-06'):
            workout(db, review.member, stamp)
    observation = context(review)['consistency_and_persistence']['training_persistence']['resumption_observation']
    assert observation == dict(observed=False, gap_days=None, resumed_date=None, observation_only=True)


def test_resumption_after_break_beyond_bulk_window_and_first_ever_training(review):
    with review.warehouse.transaction() as db:
        workout(db, review.member, '2026-11-30')
    first = context(review)['consistency_and_persistence']['training_persistence']['resumption_observation']
    assert first['observed'] is False  # no prior training to compare
    with review.warehouse.transaction() as db:
        workout(db, review.member, '2026-01-01')
    resumed = context(review)['consistency_and_persistence']['training_persistence']['resumption_observation']
    assert resumed['observed'] is True and resumed['gap_days'] == 333


@pytest.mark.parametrize('values', [[60]*8+[64]*4, [60,60,60,120]+[63]*8,
                                    [60]*12, [60,None,None,None]+[None]*8])
def test_slow_drift_single_minimum_and_iqr_threshold(values):
    period = resolve_review_period(date(2026,12,7))
    daily = {(period.start-timedelta(days=77-i*7)).isoformat(): {'resting_heart_rate_bpm': value}
             for i, value in enumerate(values)}
    core = compute_weekly_core(period, daily)
    drift = compute_slow_drift(core['weekly_series'], DESKTOP_METRICS)
    assert 'floor' not in json.dumps(drift['method'])
    item = drift['metrics']['resting_heart_rate_bpm']
    if None in values:
        assert item['status'] == 'insufficient_data' and item['delta'] is None
    else:
        p25, _, p75 = quantiles(values, n=4, method='inclusive')
        delta = median(values[-4:])-median(values[:4])
        changed = abs(delta) >= max(2.0*((p75-p25)/1.349), 3.0)
        expected = ('elevated' if delta > 0 else 'lowered') if changed else 'stable'
        assert item['status'] == expected and item['scale'] == pytest.approx((p75-p25)/1.349)
        assert item['delta'] == delta
    assert not any(character.isdigit() and character != '4' for character in item['summary_note'])


def test_historical_experiments_anchor_and_permissions(review):
    with review.warehouse.transaction() as db:
        for identifier, started, status, target in (
            ('included', '2026-11-01', 'active', 'steps'), ('future', '2026-12-07', 'active', 'steps'),
            ('paused', '2026-11-01', 'paused', 'steps'), ('hidden', '2026-11-01', 'active', 'hrv_ms')):
            db.execute('INSERT INTO member_experiments(experiment_id,member_id,tag_key,title,target_metric,status,'
                       'started_date,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?)',
                       (identifier, review.member, identifier, 'Synthetic', target, status, started, NOW, NOW))
        for offset in range(10):
            stamp = REPORT_END-timedelta(days=offset+1)
            db.execute('INSERT INTO member_behavior_logs(log_id,member_id,local_date,tag_key,occurred,source,created_at,updated_at) '
                       "VALUES (?,?,?,?,?,'agent_chat',?,?)", (uid(), review.member, stamp.isoformat(), 'included', offset%2, NOW, NOW))
            sample(db, review.member, stamp+timedelta(days=1), 8000 if offset%2 else 4000)
        # A later observation/log must not enter the historical week.
        sample(db, review.member, '2026-12-07', 99999)
    _, steps = issue(review.client, review.admin, review.member, allowed_metrics=['steps'])
    result = context(review, steps)['active_experiments']
    assert result['experiment_status_as_of'] == '2026-12-07' and result['impact_end_date'] == '2026-12-06'
    assert result['window_days'] == 90 and len(result['items']) == 1
    impact = result['items'][0]
    assert impact['experiment_id'] == 'included' and impact['yes_count'] == impact['no_count'] == 5
    assert impact['difference'] == impact['median_diff'] == 4000
    assert impact['window'] == dict(start_date='2026-09-07', end_date='2026-12-05')
    assert {'p_value', 'mann_whitney_u'} <= impact.keys()


@pytest.mark.parametrize('allowed,expected', [([], {'sleep_duration_h'}), (['steps'], {'steps','sleep_duration_h'}),
                                            (['hrv_ms'], {'night_hrv_ms','sleep_duration_h'})])
def test_allowed_metrics_empty_subset_and_derived_hrv(review, allowed, expected):
    with review.warehouse.transaction() as db:
        sample(db, review.member, REPORT_START, 7000)
        sleep(db, review.member, REPORT_START)
        sample(db, review.member, REPORT_START, 50, 'hrv_ms')
    _, auth = issue(review.client, review.admin, review.member, allowed_metrics=allowed)
    result = context(review, auth)
    assert set(result['comparison']) == expected
    assert all(set(week['metrics']) == expected for week in result['weekly_series'])
    if 'steps' not in allowed:
        assert result['consistency_and_persistence']['steps_consistency_12w'] is None
    factors = [factor['metric'] for dimension in result['longevity_summary']['dimensions'] for factor in dimension['factors']]
    assert ('night_hrv_ms' in factors) == ('hrv_ms' in allowed)


def test_scoped_freshness_member_isolation_and_one_redacted_audit(review):
    with review.warehouse.transaction() as db:
        sample(db, review.member, REPORT_START, 150, 'heart_rate_bpm')
        sample(db, review.other, REPORT_START, 99999)
        sleep(db, review.other, REPORT_START)
        workout(db, review.other, REPORT_START)
    _, auth = issue(review.client, review.admin, review.member, allowed_metrics=['steps'], scopes=['read:l1'])
    with review.warehouse.read_snapshot() as db:
        before = db.execute("SELECT COUNT(*) FROM audit_log WHERE actor='agent-token'").fetchone()[0]
    result = context(review, auth)
    assert result['freshness'] == dict(last_ingested_at=None, report_week_has_any_data=False, missing_all_report_week=True)
    assert result['comparison']['steps']['current_week']['value'] is None
    assert result['consistency_and_persistence']['training_persistence']['current_week']['workout_count'] == 0
    with review.warehouse.read_snapshot() as db:
        rows = db.execute("SELECT action,metadata_json FROM audit_log WHERE actor='agent-token'").fetchall()
    assert len(rows) == before+1 and rows[-1] == ('agent.weekly-review-context.200', '{}')
    for selection in ('member_id', 'device_id', 'warehouse_id'):
        assert review.client.get(API+'weekly-review-context', headers=auth, params={selection: review.other}).status_code == 400
        response = rpc(review.client, auth, 'tools/call', {'name':'get_weekly_review_context', 'arguments':{'nested':{selection:review.other}}})
        assert response.json()['error']['code'] == -32602
    _, denied = issue(review.client, review.admin, review.member, scopes=['read:l2'])
    assert review.client.get(API+'weekly-review-context', headers=denied).status_code == 403
    # A visible timestamp cannot be advanced by the unauthorized HR sample.
    with review.warehouse.transaction() as db:
        sample(db, review.member, REPORT_START, 0, updated='2026-12-06T00:00:00Z')
    visible = context(review, auth)['freshness']
    assert visible['report_week_has_any_data'] is True and visible['last_ingested_at'] == '2026-12-06T00:00:00Z'


def test_hide_scores_nested_agent_and_desktop_keep_objective_values(review):
    with review.warehouse.transaction() as db:
        for offset in range(84):
            stamp = REPORT_END-timedelta(days=offset)
            sample(db, review.member, stamp, 7000)
            sample(db, review.member, stamp, 60, 'resting_heart_rate_bpm')
        db.execute('INSERT INTO member_preferences(member_id,hide_scores_mode,updated_at) VALUES (?,1,?)', (review.member,NOW))
    result = context(review)
    assert result['hide_scores_mode'] is True
    for metric in result['comparison'].values():
        assert metric['baseline_4w']['status'] == 'hidden' and metric['baseline_4w']['value'] is None
    assert result['comparison']['steps']['current_week']['value'] == 7000.0
    assert result['consistency_and_persistence']['steps_consistency_12w']['adherence_ratio'] is None
    assert result['slow_drift']['method'] is None
    for metric in result['slow_drift']['metrics'].values():
        assert all(metric[field] is None for field in ('early_median','late_median','delta','scale'))
        assert metric['valid_weeks'] in (0,12) and metric['summary_note']
    for dimension in result['longevity_summary']['dimensions']:
        for factor in dimension['factors']:
            assert factor['slow'] is factor['recent'] is factor['delta'] is None
    desktop = desktop_result(review)
    assert desktop['hide_scores_mode'] is True
    for row in desktop['metrics']:
        assert row['baseline_4w']['status'] == 'hidden' and row['baseline_4w']['value'] is None
    assert desktop['metrics'][0]['points'][-1]['value'] == 7000
    # Statistics are removed at any nesting depth, while other `value` keys survive.
    projected = apply_hide_scores_projection({'nested': [{'baseline_4w': {'status':'ready','value':99,'observed_days':7},
        'active_experiments': {'items':[{'difference':9,'median_diff':9,'p_value':0.01,'mann_whitney_u':1}]},
        'value':123}]}, True)
    assert projected['nested'][0]['value'] == 123
    assert all(value is None for value in projected['nested'][0]['active_experiments']['items'][0].values())


def test_desktop_84_days_query_only_no_training_or_rebuild_and_elapsed_days(review, monkeypatch):
    reader = review.app.desktop
    calls = []
    aggregate = reader._aggregate_metrics
    def traced(db, metrics, start, end):
        assert db.execute('PRAGMA query_only').fetchone()[0] == 1
        calls.append((tuple(metrics), start, end))
        return aggregate(db, metrics, start, end)
    monkeypatch.setattr(reader, '_aggregate_metrics', traced)
    def forbidden(*args, **kwargs):
        pytest.fail('desktop weekly trends performed a training, experiment or rebuild operation')
    for method in ('_training_rows','training_history','workout_samples','longevity','experiments'):
        monkeypatch.setattr(reader, method, forbidden)
    for method in ('rebuild_daily_summary','rebuild_weekly_summary','rebuild_baseline'):
        monkeypatch.setattr(SummaryRepository, method, forbidden)
    # A concurrent writer's owner lock must not be acquired by desktop reads.
    with review.warehouse.lock:
        result = desktop_result(review)
    assert calls == [(('steps','exercise_minutes','resting_heart_rate_bpm'), '2026-09-14','2026-12-06')]
    assert [row['metric_type'] for row in result['metrics']] == list(DESKTOP_METRICS)
    assert len(result['weeks']) == 12 and result['weeks'][0]['week_id'] == '2026-W38'
    for metric in result['metrics']:
        assert len(metric['points']) == 12
        assert all(type(point['elapsed_days']) is int and point['elapsed_days'] == 7
                   and type(point['observed_days']) is int and point['state'] == 'missing'
                   for point in metric['points'])
    with review.warehouse.transaction() as db:
        sleep(db, review.member, REPORT_START)
        sample(db, review.member, REPORT_START, 45, 'hrv_ms')
        sleep(db, review.other, REPORT_START)
        sample(db, review.other, REPORT_START, 88, 'hrv_ms')
    hrv = desktop_result(review)['metrics'][-1]
    assert hrv['metric_type'] == 'night_hrv_ms' and hrv['denominator_unit'] == 'nights'
    assert hrv['points'][-1]['value'] == 45.0


def test_agent_batches_120_days_queries_do_not_scale_with_week_count(review, monkeypatch):
    reader = review.app.agent.desktop
    aggregates = []
    original = reader._aggregate_metrics
    def bulk(db, metrics, start, end):
        aggregates.append((tuple(metrics),start,end))
        return original(db, metrics, start, end)
    monkeypatch.setattr(reader, '_aggregate_metrics', bulk)
    queries = []
    transaction = review.warehouse.transaction
    snapshot = review.warehouse.read_snapshot
    @contextmanager
    def traced_transaction(*args, **kwargs):
        with transaction(*args, **kwargs) as db:
            db.set_trace_callback(queries.append)
            try:
                yield db
            finally:
                db.set_trace_callback(None)
    monkeypatch.setattr(review.warehouse, 'transaction', traced_transaction)
    @contextmanager
    def traced_snapshot():
        with snapshot() as db:
            db.set_trace_callback(queries.append)
            try:
                yield db
            finally:
                db.set_trace_callback(None)
    monkeypatch.setattr(review.warehouse, 'read_snapshot', traced_snapshot)
    context(review)
    empty_count = len(queries)
    with transaction() as db:
        for offset in range(120):
            sample(db, review.member, REPORT_END-timedelta(days=offset), 7000)
    queries.clear()
    context(review)
    assert len(queries) == empty_count
    assert len(aggregates) == 2 and all(start == '2026-08-09' and end == '2026-12-06' for _,start,end in aggregates)
    metric_queries = [query for query in queries if 'GROUP BY local_date' in query and 'health_samples' in query]
    assert len(metric_queries) == 1 and 'UNION ALL' in metric_queries[0]
    assert not any('rebuild' in query or 'health_weekly_summary' in query for query in queries)


@pytest.mark.parametrize('transport', ['http','mcp'])
def test_agent_computes_without_owner_lock_and_audits_before_response(review, monkeypatch, transport):
    agent = review.app.agent
    original = agent.weekly_review_context
    computed = []
    def outside_lock(db, *args, **kwargs):
        assert not review.warehouse.lock._is_owned()
        assert db.execute('PRAGMA query_only').fetchone()[0] == 1
        computed.append(True)
        return original(db, *args, **kwargs)
    monkeypatch.setattr(agent, 'weekly_review_context', outside_lock)
    if transport == 'http':
        assert context(review)['review_week_id'] == WEEK
    else:
        result = rpc(review.client, review.auth, 'tools/call', {'name':'get_weekly_review_context'})
        assert result.json()['result']['structuredContent']['review_week_id'] == WEEK
    assert computed == [True]
    # Audit failure must still prevent any prepared health response escaping.
    def failed_audit(*args, **kwargs):
        raise OSError('synthetic audit failure')
    monkeypatch.setattr('health_server.mac_agent_api.audit', failed_audit)
    response = review.client.get(API+'weekly-review-context', headers=review.auth)
    assert response.status_code == 503 and response.json() == {'error':'local_storage_unavailable'}


@pytest.mark.parametrize(('change','expected'), [('revoke',401),('scope',403)])
def test_permission_change_during_snapshot_discards_prepared_response(review, monkeypatch, change, expected):
    agent = review.app.agent
    original = agent.weekly_review_context
    def changed_during_read(db, *args, **kwargs):
        result = original(db, *args, **kwargs)
        with review.warehouse.transaction() as owner:
            if change == 'revoke':
                owner.execute('UPDATE member_agent_tokens SET revoked_at=? WHERE member_id=?', (NOW,review.member))
            else:
                owner.execute('UPDATE member_agent_tokens SET scopes_json=? WHERE member_id=?', ('["read:l2"]',review.member))
        return result
    monkeypatch.setattr(agent,'weekly_review_context',changed_during_read)
    response = review.client.get(API+'weekly-review-context',headers=review.auth)
    assert response.status_code == expected and 'comparison' not in response.json()
    with review.warehouse.read_snapshot() as db:
        rows = db.execute("SELECT action,metadata_json FROM audit_log WHERE actor='agent-token'").fetchall()
    assert rows == [(f'agent.weekly-review-context.{expected}','{}')]


def test_night_and_workout_sample_reads_are_conditional(review, monkeypatch):
    reader = review.app.agent.desktop
    calls = []
    original = reader.workout_samples
    def traced(*args, **kwargs):
        calls.append(True)
        return original(*args, **kwargs)
    monkeypatch.setattr(reader,'workout_samples',traced)
    with review.warehouse.transaction() as db:
        workout(db,review.member,'2026-12-01')
        db.execute('INSERT INTO member_preferences(member_id,age_years,updated_at) VALUES (?,40,?)',(review.member,NOW))
    context(review)
    assert not calls  # no slow-window workout
    with review.warehouse.transaction() as db:
        workout(db,review.member,'2026-10-01')
    _, no_hr = issue(review.client,review.admin,review.member,allowed_metrics=['steps'])
    context(review,no_hr)
    assert not calls
    with review.warehouse.transaction() as db:
        db.execute('UPDATE member_preferences SET age_years=NULL WHERE member_id=?',(review.member,))
    context(review)
    assert not calls
    with review.warehouse.transaction() as db:
        db.execute('UPDATE member_preferences SET age_years=40 WHERE member_id=?',(review.member,))
    context(review)
    assert len(calls) == 1


def test_night_queries_only_authorized_hrv_keep_other_targets_daily(review, monkeypatch):
    from health_server.mac_agent_api import read_weekly_observations
    night_queries = []
    def traced(db, reader, start, end, metrics, night_metrics):
        night_queries.append(set(night_metrics))
        return read_weekly_observations(db, reader, start, end, metrics, night_metrics)
    monkeypatch.setattr('health_server.mac_agent_api.read_weekly_observations', traced)
    _, authorized = issue(review.client, review.admin, review.member,
                           allowed_metrics=['hrv_ms','respiratory_rate_bpm'])
    _, empty = issue(review.client, review.admin, review.member, allowed_metrics=[])
    context(review,authorized)
    context(review,empty)
    with review.warehouse.transaction() as db:
        for target in ('respiratory_rate_bpm','wrist_temperature_delta_c'):
            db.execute('INSERT INTO member_experiments(experiment_id,member_id,tag_key,title,target_metric,status,'
                       "started_date,created_at,updated_at) VALUES (?,?,?,?,?,'active','2026-11-01',?,?)",
                       (uid(),review.member,target,'Synthetic',target,NOW,NOW))
    context(review,authorized)
    assert night_queries == [{'hrv_ms'}, set(), {'hrv_ms'}]


@pytest.mark.parametrize('transport', ['http', 'mcp'])
@pytest.mark.parametrize('initial_hidden', [False, True])
def test_latest_hide_preference_is_atomic_with_final_audit(review, monkeypatch, transport, initial_hidden):
    with review.warehouse.transaction() as db:
        db.execute('INSERT INTO member_preferences(member_id,hide_scores_mode,updated_at) VALUES (?,?,?)',
                   (review.member, initial_hidden, NOW))
        for offset in range(84):
            stamp = REPORT_END-timedelta(days=offset)
            sample(db, review.member, stamp, 7000+offset)
        db.execute('INSERT INTO member_experiments(experiment_id,member_id,tag_key,title,target_metric,status,'
                   "started_date,created_at,updated_at) VALUES ('toggle',?,'toggle','Synthetic','steps','active','2026-09-01',?,?)",
                   (review.member,NOW,NOW))
        for offset in range(10):
            stamp = (REPORT_END-timedelta(days=offset+1)).isoformat()
            db.execute('INSERT INTO member_behavior_logs(log_id,member_id,local_date,tag_key,occurred,source,created_at,updated_at) '
                       "VALUES (?,?,?,'toggle',?,'agent_chat',?,?)", (uid(),review.member,stamp,offset%2,NOW,NOW))
    snapshot = review.warehouse.read_snapshot
    snapshot_closed, preference_changed = Event(), Event()
    snapshots = []
    failures = []
    def owner_toggle():
        try:
            if not snapshot_closed.wait(5):
                raise TimeoutError('snapshot did not close')
            with review.warehouse.transaction() as db:
                db.execute('UPDATE member_preferences SET hide_scores_mode=? WHERE member_id=?',
                           (not initial_hidden, review.member))
        except Exception as error:
            failures.append(error)
        finally:
            preference_changed.set()
    @contextmanager
    def interleaved_snapshot():
        snapshots.append(True)
        with snapshot() as db:
            yield db
        snapshot_closed.set()
        assert preference_changed.wait(5)
    monkeypatch.setattr(review.warehouse, 'read_snapshot', interleaved_snapshot)
    owner = Thread(target=owner_toggle)
    owner.start()
    try:
        if transport == 'http':
            payload = context(review)
        else:
            response = rpc(review.client, review.auth, 'tools/call', {'name':'get_weekly_review_context'})
            assert response.status_code == 200
            result = response.json()['result']
            payload = result['structuredContent']
            assert json.loads(result['content'][0]['text']) == payload
    finally:
        owner.join(5)
    assert not owner.is_alive() and not failures and snapshots == [True]
    assert payload['hide_scores_mode'] is (not initial_hidden)
    baseline = payload['comparison']['steps']['baseline_4w']
    consistency = payload['consistency_and_persistence']['steps_consistency_12w']
    drift = payload['slow_drift']['metrics']['steps']
    effect = payload['active_experiments']['items'][0]
    if initial_hidden:
        assert baseline['status'] == 'ready' and baseline['value'] is not None
        assert consistency['adherence_ratio'] is not None
        assert payload['slow_drift']['method'] is not None
        assert all(drift[field] is not None for field in ('early_median','late_median','delta','scale'))
        assert all(effect[field] is not None for field in ('difference','median_diff','p_value','mann_whitney_u'))
    else:
        assert baseline['status'] == 'hidden' and baseline['value'] is None
        assert consistency['adherence_ratio'] is None and payload['slow_drift']['method'] is None
        assert all(drift[field] is None for field in ('early_median','late_median','delta','scale'))
        assert all(effect[field] is None for field in ('difference','median_diff','p_value','mann_whitney_u'))
    assert baseline['observed_days'] == 28
    assert payload['comparison']['steps']['current_week']['value'] is not None
    with snapshot() as db:
        audit = db.execute("SELECT action,metadata_json FROM audit_log WHERE actor='agent-token'").fetchall()
    label = 'get_weekly_review_context' if transport == 'mcp' else 'weekly-review-context'
    assert audit == [(f'agent.{label}.200','{}')]


@pytest.mark.parametrize('stage', ['awake','in_bed','core'])
@pytest.mark.parametrize('allowed_metrics', [[], ['heart_rate_bpm']])
def test_l1_coverage_requires_visible_effective_aggregate(review, stage, allowed_metrics):
    with review.warehouse.transaction() as db:
        sleep(db, review.member, REPORT_START, stage=stage)
        # Even an authorized raw metric outside comparison cannot invent weekly coverage.
        sample(db, review.member, REPORT_START, 70, 'heart_rate_bpm')
    _, auth = issue(review.client, review.admin, review.member, allowed_metrics=allowed_metrics, scopes=['read:l1'])
    result = context(review,auth)
    current = result['comparison']['sleep_duration_h']['current_week']
    valid = stage == 'core'
    assert current['observed_days'] == int(valid)
    assert current['state'] == ('positive' if valid else 'missing')
    assert result['freshness']['report_week_has_any_data'] is valid
    assert result['freshness']['missing_all_report_week'] is not valid


def test_historical_sleep_queries_have_both_index_bounds_and_constant_vm_work(review, monkeypatch):
    with review.warehouse.transaction() as db:
        for offset in range(300):
            sleep(db, review.member, date(2010,1,1)+timedelta(days=offset))
        identifier = uid()
        db.execute('INSERT INTO health_sleep_segments(id,member_id,external_uuid,stage,start_time_utc,end_time_utc,'
                   'local_date,device_id,metadata_json,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)',
                   (identifier,review.member,identifier,'core','2026-12-07T03:00:00+00:00',
                    '2026-12-07T11:30:00+00:00','2026-12-06','synthetic',
                    '{"_mvp_affected_dates":["2026-12-06"],"_mvp_timezone":"-12:00","_mvp_end_timezone":"-12:00"}',NOW,NOW))
    from health_server.mac_desktop_read import register_sleep_dates
    queries = []
    snapshot = review.warehouse.read_snapshot
    @contextmanager
    def traced():
        with snapshot() as db:
            db.set_trace_callback(queries.append)
            yield db
            db.set_trace_callback(None)
    monkeypatch.setattr(review.warehouse,'read_snapshot',traced)
    initial = context(review)
    assert initial['freshness']['report_week_has_any_data'] is True
    current = initial['comparison']['sleep_duration_h']['current_week']
    assert current['observed_days'] == 1 and current['value'] == 8.5
    sql_by_domain = {
        'sleep_nights': next(query for query in queries if 'SELECT stage, start_time_utc, end_time_utc, local_date, metadata_json' in query),
        'freshness': next(query for query in queries if query.startswith('SELECT MAX(updated_at) FROM (')),
    }
    def vm_steps():
        measured = {}
        with snapshot() as db:
            db.create_function('desktop_member',0,lambda:review.member,deterministic=True)
            register_sleep_dates(db, review.member, (REPORT_END - timedelta(days=119)).isoformat(),
                                 REPORT_END.isoformat())
            for domain, sql in sql_by_domain.items():
                plan = [row[3] for row in db.execute('EXPLAIN QUERY PLAN '+sql)]
                assert any('health_sleep_segments_member_end' in detail
                           and 'end_time_utc>? AND end_time_utc<?' in detail for detail in plan), plan
                steps = 0
                def step():
                    nonlocal steps
                    steps += 1
                    return 0
                db.set_progress_handler(step,1)
                try:
                    rows = db.execute(sql).fetchall()
                finally:
                    db.set_progress_handler(None,0)
                measured[domain] = (steps,rows)
        return measured
    before = vm_steps()
    with review.warehouse.transaction() as db:
        sleep(db,review.member,date(2027,1,1))
    first = vm_steps()
    # The first out-of-range key can add one terminal index-bound probe.
    # More future rows must add no work after that same boundary is present.
    first_delta = {domain:first[domain][0]-before[domain][0] for domain in before}
    assert all(0 <= delta <= 2 for delta in first_delta.values()), first_delta
    with review.warehouse.transaction() as db:
        for offset in range(1,5200):
            sleep(db,review.member,date(2027,1,1)+timedelta(days=offset%365))
    after = vm_steps()
    assert {domain:after[domain][0]-first[domain][0] for domain in first} == {'sleep_nights':0,'freshness':0}, {
        'before':{domain:before[domain][0] for domain in before},
        'first':{domain:first[domain][0] for domain in first},
        'after':{domain:after[domain][0] for domain in after},
    }
    assert after == first
    assert {domain:after[domain][1] for domain in after} == {domain:before[domain][1] for domain in before}
    final = context(review)
    assert final['comparison']['sleep_duration_h']['current_week'] == current


def test_respiratory_experiment_matches_standalone_daily_observations(review):
    with review.warehouse.transaction() as db:
        db.execute('INSERT INTO member_experiments(experiment_id,member_id,tag_key,title,target_metric,status,'
                   "started_date,created_at,updated_at) VALUES ('resp',?,'resp','Synthetic','respiratory_rate_bpm','active','2026-09-01',?,?)",
                   (review.member,NOW,NOW))
        for offset in range(10):
            log_day = REPORT_END-timedelta(days=offset+1)
            stamp = log_day+timedelta(days=1)
            yes = offset%2
            db.execute('INSERT INTO member_behavior_logs(log_id,member_id,local_date,tag_key,occurred,source,created_at,updated_at) '
                       "VALUES (?,?,?,'resp',?,'agent_chat',?,?)", (uid(),review.member,log_day.isoformat(),yes,NOW,NOW))
            sleep(db,review.member,stamp)
            sample(db,review.member,stamp,10 if yes else 20,'respiratory_rate_bpm')
            sample(db,review.member,stamp,30 if yes else 0,'respiratory_rate_bpm',at='12:00:00')
    _, auth = issue(review.client,review.admin,review.member,allowed_metrics=['respiratory_rate_bpm'])
    weekly = context(review,auth)['active_experiments']['items'][0]
    standalone = get(review.client,auth,'experiments/impacts',date=REPORT_END.isoformat(),experiment_id='resp')['items'][0]
    assert weekly == standalone
    assert weekly['yes_count'] == weekly['no_count'] == 5
    assert weekly['status'] == 'notable_association' and weekly['difference'] == weekly['median_diff'] == 10.0
    assert weekly['association_direction'] == 'higher'


@pytest.mark.parametrize('selection', ['member_id','device_id','warehouse_id'])
def test_http_and_stdio_reject_selection_inside_rpc_meta(review, selection):
    params = {'name':'get_weekly_review_context','arguments':{},'_meta':{'nested':[{selection:'private-selector'}]}}
    http = rpc(review.client,review.auth,'tools/call',params,identifier=77)
    assert http.status_code == 400
    assert http.json()['error'] == {'code':-32602,'message':'invalid_request'}
    frame = dict(jsonrpc='2.0',id=77,method='tools/call',params=params)
    with agent_listener(review.app,review.auth) as env:
        stdio = run_cli(['mcp','--stdio'],env=env,input=json.dumps(frame)+'\n',text=True,capture_output=True,timeout=10)
    assert stdio.returncode == 0 and json.loads(stdio.stdout) == http.json()


def nested_json(inner, depth):
    for level in range(depth):
        inner = '['+inner+']' if level%2 == 0 else '{"nested":'+inner+'}'
    return inner


@pytest.mark.parametrize('selection', ['member_id','device_id','warehouse_id'])
def test_http_stdio_selection_priority_matches_for_all_envelopes(review, selection):
    base = {'jsonrpc':'2.0','id':77,'method':'tools/list',selection:'x'}
    notification = dict(base)
    del notification['id']
    frames = [json.dumps(frame) for frame in (
        base, base | {'id':True}, notification,
        {'jsonrpc':'2.0','id':77,'method':'tools/list','params':[{selection:'x'}]},
    )]
    deep = nested_json(json.dumps({selection:'x'}),600)
    frames.append('{"jsonrpc":"2.0","id":77,"method":"tools/list","params":{"_meta":'+deep+'}}')
    expected = []
    for frame in frames:
        response = review.client.post(API+'mcp',headers=review.auth | {'Content-Type':'application/json'},content=frame)
        assert response.status_code == 400
        body = response.json()
        assert body['error'] == {'code':-32602,'message':'invalid_request'}
        expected.append(body)
    assert [body['id'] for body in expected] == [77,None,None,77,77]
    with agent_listener(review.app,review.auth) as env:
        stdio = run_cli(['mcp','--stdio'],env=env,input='\n'.join(frames)+'\n',
                        text=True,capture_output=True,timeout=10)
    assert stdio.returncode == 0 and stdio.stderr == ''
    assert [json.loads(line) for line in stdio.stdout.splitlines()] == expected


def test_stdio_survives_600_and_1200_level_requests_then_answers_ping(review):
    frames = []
    for depth in (600,1200):
        deep = nested_json('{"member_id":"x"}',depth)
        frames.append('{"jsonrpc":"2.0","id":77,"method":"tools/list","params":{"_meta":'+deep+'}}')
    frames.append('{"jsonrpc":"2.0","id":99,"method":"ping"}')
    with agent_listener(review.app,review.auth) as env:
        stdio = run_cli(['mcp','--stdio'],env=env,input='\n'.join(frames)+'\n',
                        text=True,capture_output=True,timeout=10)
    assert stdio.returncode == 0 and stdio.stderr == ''
    responses = [json.loads(line) for line in stdio.stdout.splitlines()]
    assert len(responses) == 3
    assert responses[0] == {'jsonrpc':'2.0','id':77,'error':{'code':-32602,'message':'invalid_request'}}
    assert responses[1]['error']['code'] in (-32602,-32700,-32600)
    assert responses[-1] == {'jsonrpc':'2.0','id':99,'result':{}}


def test_cli_post_serialization_recursion_becomes_invalid_request_without_forwarding(monkeypatch):
    namespace = runpy.run_path(str(CLI))
    value = {}
    for _ in range(1200):
        value = {'nested':value}
    tool = namespace['BY_NAME']['write_member_record']
    args = {'record_type':'daily_brief','local_date':'2026-12-06','title':'Synthetic',
            'summary_markdown':'Synthetic','payload_json':value}
    original = namespace['json'].dumps
    def overflow(value,*args,**kwargs):
        if isinstance(value,dict) and 'payload_json' in value:
            raise RecursionError('private-serialization-detail')
        return original(value,*args,**kwargs)
    monkeypatch.setattr(namespace['json'],'dumps',overflow)
    with pytest.raises(namespace['InputError']):
        namespace['request_parts'](tool,args)
    def forbidden_request(*args,**kwargs):
        pytest.fail('deep unserializable request was forwarded')
    result = namespace['call_tool'](SimpleNamespace(request=forbidden_request),tool,args)
    assert result['isError'] is True
    assert json.loads(result['content'][0]['text']) == {'error':'invalid_request'}


def test_stdio_handler_recursion_error_is_redacted_and_loop_continues(monkeypatch):
    namespace = runpy.run_path(str(CLI))
    runtime = namespace['bridge'].__globals__
    original = runtime['handle_rpc']
    def overflowing(client,request):
        if request['id'] == 1:
            raise RecursionError('private-recursion-detail')
        return original(client,request)
    sent = []
    monkeypatch.setitem(runtime,'handle_rpc',overflowing)
    monkeypatch.setitem(runtime,'emit',sent.append)
    frames = b'{"jsonrpc":"2.0","id":1,"method":"ping"}\n{"jsonrpc":"2.0","id":99,"method":"ping"}\n'
    monkeypatch.setattr(runtime['sys'],'stdin',SimpleNamespace(buffer=BytesIO(frames)))
    assert namespace['bridge'](None) == 0
    assert sent == [
        {'jsonrpc':'2.0','id':None,'error':{'code':-32600,'message':'Invalid Request'}},
        {'jsonrpc':'2.0','id':99,'result':{}},
    ]


def test_mcp_scope_narrowing_at_final_auth_uses_business_error_envelope(review, monkeypatch):
    original = review.app.agent.weekly_review_context
    def narrowed(db,*args,**kwargs):
        payload = original(db,*args,**kwargs)
        with review.warehouse.transaction() as owner:
            owner.execute('UPDATE member_agent_tokens SET scopes_json=? WHERE member_id=?', ('["read:l2"]',review.member))
        return payload
    monkeypatch.setattr(review.app.agent,'weekly_review_context',narrowed)
    response = rpc(review.client,review.auth,'tools/call',{'name':'get_weekly_review_context'},identifier=123)
    assert response.status_code == 200 and response.json()['id'] == 123
    result = response.json()['result']
    assert result['isError'] is True and 'structuredContent' not in result
    assert json.loads(result['content'][0]['text']) == {'error':'forbidden'}
    with review.warehouse.read_snapshot() as db:
        assert db.execute("SELECT action,metadata_json FROM audit_log WHERE actor='agent-token'").fetchall() == [
            ('agent.get_weekly_review_context.403','{}')]


@pytest.mark.parametrize('week_id', ['2027-W01','2026-W54'])
def test_stdio_keeps_only_fixed_calendar_error_messages(review, week_id):
    params = {'name':'get_weekly_review_context','arguments':{'week_id':week_id}}
    http = rpc(review.client,review.auth,'tools/call',params)
    frame = dict(jsonrpc='2.0',id=1,method='tools/call',params=params)
    with agent_listener(review.app,review.auth) as env:
        stdio = run_cli(['mcp','--stdio'],env=env,input=json.dumps(frame)+'\n',text=True,capture_output=True,timeout=10)
    assert stdio.returncode == 0 and json.loads(stdio.stdout) == http.json()
    assert http.json()['result']['isError'] is True


@pytest.mark.parametrize('detail', ['private-server-sentinel','invalid week_id private-server-sentinel',
                                   {'private':'server-sentinel'}, ['server-sentinel'], None, 42])
def test_cli_error_projection_never_reflects_unapproved_detail(detail):
    bridge = runpy.run_path(str(CLI))
    payload = json.dumps({'error':'invalid_request','message':detail})
    assert bridge['error_projection'](400,payload) == {'error':'invalid_request'}


def test_http_mcp_cli_and_stdio_week_id_schema_are_identical(review):
    expected = context(review, week_id=WEEK)
    called = rpc(review.client, review.auth, 'tools/call', {'name':'get_weekly_review_context','arguments':{'week_id':WEEK}})
    assert called.json()['result']['structuredContent'] == expected
    tools = rpc(review.client, review.auth, 'tools/list').json()['result']['tools']
    tool = next(item for item in tools if item['name'] == 'get_weekly_review_context')
    assert tool['inputSchema'] == {'type':'object','properties':{'week_id':{'type':'string',
        'description':'可选 ISO 周（YYYY-Www），默认仓库时区今日之前的上个完整 ISO 周'}},'additionalProperties':False}
    with agent_listener(review.app, review.auth) as env:
        cli = run_cli(['weekly-review-context','--week-id',WEEK],env=env,text=True,capture_output=True,timeout=10)
        assert cli.returncode == 0 and json.loads(cli.stdout) == expected
        frame = dict(jsonrpc='2.0',id=1,method='tools/call',params={'name':'get_weekly_review_context','arguments':{'week_id':WEEK}})
        stdio = run_cli(['mcp','--stdio'],env=env,input=json.dumps(frame)+'\n',text=True,capture_output=True,timeout=10)
        assert stdio.returncode == 0 and json.loads(stdio.stdout)['result']['structuredContent'] == expected


def test_late_monday_segment_moves_sunday_freshness_with_sleep(review):
    with review.warehouse.transaction() as db:
        # Both segments are UTC Sunday. The first one was recorded in UTC+8,
        # already Monday there. The later wake was recorded in UTC+7 on Sunday.
        for start, end, stamp, offset, updated in [
            ('16:00', '16:15', '2026-11-09', '+08:00', '2026-11-10T01:00:00Z'),
            ('16:15', '16:45', '2026-11-08', '+07:00', '2026-11-09T01:00:00Z'),
        ]:
            key = uid()
            db.execute('INSERT INTO health_sleep_segments(id,member_id,external_uuid,stage,start_time_utc,end_time_utc,'
                       'local_date,device_id,metadata_json,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)',
                       (key, review.member, key, 'core', f'2026-11-08T{start}:00Z', f'2026-11-08T{end}:00Z',
                        stamp, 'synthetic', json.dumps({'_mvp_timezone':offset, '_mvp_end_timezone':offset}),
                        updated, updated))
    result = context(review, week_id='2026-W45')
    assert result['comparison']['sleep_duration_h']['current_week']['value'] == .75
    assert result['freshness']['last_ingested_at'] == '2026-11-10T01:00:00Z'
