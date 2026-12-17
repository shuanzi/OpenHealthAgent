"""Synthetic daily projection checks over the real member-local schema."""
from datetime import date, datetime, timedelta, timezone
import json
import uuid

import pytest

from health_server.config import HealthServerConfig
from health_server.database import connect, initialize_database
from health_server.family_schema import primary_member
from health_server.summary import SummaryRepository


ANCHOR = date(2026, 12, 15)
NOW = int(datetime(2026, 12, 15, 22, tzinfo=timezone.utc).timestamp())
SCOPE = dict(groups=['activity', 'body', 'heart', 'optionalEnhanced', 'sleep'],
             days=60, briefs=False, hide_scores=False)


def uid():
    return str(uuid.uuid4())


@pytest.fixture
def data(tmp_path):
    config = HealthServerConfig(tmp_path / 'synthetic.sqlite', environment='test', allow_plaintext_storage=True)
    initialize_database(config)
    db = connect(config)
    member, device = primary_member(db), uid()
    db.execute('INSERT INTO member_devices VALUES (?,?,?,?,?,?,?)',
               (device, member, 'Synthetic phone', uid(), 'active', '2026-01-01T00:00:00Z', None))
    db.execute('INSERT INTO member_preferences(member_id,sleep_target_min,step_target,age_years,updated_at) '
               'VALUES (?,?,?,?,?)', (member, 480, 8000, 40, '2026-01-01T00:00:00Z'))
    try:
        yield db, member, device
    finally:
        db.close()


def sample(db, member, device, stamp, metric, value, unit='count', *, clock='10:00:00', deleted=False):
    when = f'{stamp}T{clock}+00:00'
    db.execute('INSERT INTO health_samples '
               '(member_id,id,external_uuid,metric_type,original_type,value,unit,start_time_utc,end_time_utc,'
               'local_date,timezone,device_id,is_deleted,created_at,updated_at) '
               'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
               (member, uid(), uid(), metric, 'synthetic', value, unit, when, when, stamp,
                '+00:00', device, int(deleted), when, when))


def populate(data, count=179):
    db, member, device = data
    for offset in range(count):
        day = ANCHOR - timedelta(days=offset)
        stamp = day.isoformat()
        sample(db, member, device, stamp, 'steps', 10000 if offset < 30 else 8000)
        sample(db, member, device, stamp, 'resting_heart_rate_bpm', 60, 'bpm')
        sample(db, member, device, stamp, 'hrv_ms', 50, 'ms', clock='03:00:00')
        sample(db, member, device, stamp, 'body_mass_kg', 70, 'kg')
        sample(db, member, device, stamp, 'body_fat_percentage', 20, '%')
        sample(db, member, device, stamp, 'vo2_max_ml_kg_min', 42, 'ml/kg/min')
        begin = f'{day - timedelta(days=1)}T23:00:00+00:00'
        end = f'{stamp}T07:00:00+00:00'
        metadata = json.dumps({'_mvp_timezone': '+00:00', '_mvp_end_timezone': '+00:00',
                               'affected_dates': [str(day - timedelta(days=1)), stamp]})
        db.execute('INSERT INTO health_sleep_segments '
                   '(member_id,id,external_uuid,stage,start_time_utc,end_time_utc,local_date,'
                   'device_id,metadata_json,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)',
                   (member, uid(), uid(), 'asleep', begin, end, str(day - timedelta(days=1)),
                    device, metadata, end, end))


def project(data, **scope):
    from health_server.daily_projection import build_projections
    db, member, device = data
    return build_projections(db, member, device, ANCHOR.isoformat(), 'UTC', SCOPE | scope, NOW)


def test_sixty_days_reuse_readiness_and_keep_date_details_inside_grant(data):
    populate(data)
    current, history = project(data)
    assert [row['local_date'] for row in current['days']] == [ANCHOR.isoformat()]
    assert len(history['days']) == 59
    first = (ANCHOR - timedelta(days=59)).isoformat()
    assert history['days'][0]['local_date'] == first
    for package in (current, history):
        assert package['algorithm_version']
        for row in package['days']:
            assert row['generated_at'] == NOW
            assert all(first <= point['date'] <= row['local_date'] for point in row['readiness']['series'])
        assert all(first <= row['local_date'] <= ANCHOR.isoformat() for row in package['week_rows'])
    assert len(history['days'][0]['readiness']['series']) == 1
    db, member, _ = data
    expected = SummaryRepository('.', '.', member_id=member, connection=db).daily_insights(ANCHOR.isoformat())
    actual = current['days'][0]['readiness']
    assert actual['score'] == expected['readiness']['readiness_score']
    assert actual['factors'][0]['baseline'] == expected['readiness']['factors'][0]['baseline_p50']
    assert actual['factors'][0]['days'] == 28
    assert current['days'][0]['trends'][1]['direction'] == 'accelerating'


@pytest.mark.parametrize('group', ['sleep', 'heart', 'activity'])
def test_group_restriction_removes_composites_and_dependent_rows(data, group):
    populate(data, 8)
    current, history = project(data, groups=[x for x in SCOPE['groups'] if x != group], briefs=True)
    for package in (current, history):
        for row in package['days']:
            if group in ('sleep', 'heart'):
                assert row['readiness'] is None
            else:
                assert row['readiness'] is not None
                assert {factor['key'] for factor in row['readiness']['factors']} == {'night_hrv', 'resting_hr', 'sleep'}
            assert row['trends'] == []
            assert row['briefs'] == []
            if group in ('heart', 'activity'):
                assert row['workouts'] == []
                assert row['week']['current']['zone_minutes'] is None
            if group == 'sleep':
                assert row['sleep'] is None
                assert row['week']['sleep_target_minutes'] is None
                assert row['week']['current']['sleep_nights'] is None
            if group == 'activity':
                assert row['week']['steps_target'] is None
                assert row['week']['current']['step_days'] is None


def test_hide_scores_uses_member_preference_and_no_text_or_factors(data):
    populate(data, 29)
    db, member, _ = data
    db.execute('UPDATE member_preferences SET hide_scores_mode=1 WHERE member_id=?', (member,))
    current, _ = project(data, briefs=True)
    row = current['days'][0]
    assert current['hide_scores_mode'] is True
    assert current['scope']['hide_scores'] is False
    assert row['readiness']['score'] is None
    assert row['readiness']['series'] == row['readiness']['factors'] == row['briefs'] == []
    assert row['sleep']['efficiency'] is row['sleep']['debt_hours'] is None
    assert all(x['recent'] is None and x['previous'] is None for x in row['trends'])
    db.execute('UPDATE member_preferences SET hide_scores_mode=0 WHERE member_id=?', (member,))
    shown, _ = project(data, briefs=True)
    assert shown['scope'] == current['scope']
    assert shown['hide_scores_mode'] is False
    assert shown['days'][0]['readiness']['score'] is not None


def test_one_day_grant_preserves_week_aggregate_and_hides_older_detail(data):
    populate(data, 20)
    current, history = project(data, days=1)
    assert history is None
    assert current['history_status'] == 'disabled'
    assert [row['local_date'] for row in current['week_rows']] == [str(ANCHOR)]
    assert len(current['days'][0]['readiness']['series']) == 1
    assert current['days'][0]['week']['current']['step_days'] == 2
    assert current['days'][0]['week']['previous']['step_days'] == 7


def test_missing_zero_and_old_measurements_are_distinct(data):
    empty, _ = project(data, days=1)
    row = empty['days'][0]
    assert row['input_as_of'] is None
    assert row['readiness']['status'] == 'insufficient_data'
    assert row['week']['current']['step_days'] is None
    db, member, device = data
    sample(db, member, device, str(ANCHOR), 'steps', 0)
    current, _ = project(data, days=1)
    assert current['days'][0]['week']['current']['step_days'] == 0
    assert current['days'][0]['input_as_of'] < NOW


def test_other_member_and_revoked_device_never_cross_projection(data):
    from health_server.daily_projection import build_projections
    from health_server.relay_crypto import ProtocolError
    db, member, device = data
    other = uid()
    db.execute('INSERT INTO family_members VALUES (?,?,?,?,?,?,?)',
               (other, 'other', 'Private other', 'member', 0, '2026-01-01', '2026-01-01'))
    sample(db, other, uid(), str(ANCHOR), 'steps', 999999)
    current, _ = project(data, days=1)
    assert current['days'][0]['week']['current']['step_days'] is None
    with pytest.raises(ProtocolError):
        build_projections(db, other, device, str(ANCHOR), 'UTC', SCOPE, NOW)
    db.execute("UPDATE member_devices SET status='revoked' WHERE device_id=?", (device,))
    with pytest.raises(ProtocolError):
        project(data)


def test_no_per_day_queries_or_writes_in_full_history(data):
    populate(data)
    queries = []
    db, _, _ = data
    db.set_trace_callback(queries.append)
    project(data)
    db.set_trace_callback(None)
    assert not any(x.lstrip().upper().startswith(('INSERT', 'UPDATE', 'DELETE')) for x in queries)
    assert len(queries) <= 12


def workout(data, stamp=None, device=None, *, external=None):
    db, member, origin = data
    stamp = stamp or str(ANCHOR)
    device = device or origin
    external = external or uid()
    begin, end = f'{stamp}T12:00:00+00:00', f'{stamp}T12:30:00+00:00'
    db.execute('INSERT INTO health_workouts '
               '(member_id,id,external_uuid,workout_type,start_time_utc,end_time_utc,local_date,'
               'duration_sec,device_id,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)',
               (member, uid(), external, 'traditional_strength_training', begin, end, stamp,
                1800, device, begin, begin))
    return external


def test_training_matches_local_uuid_and_missing_parameters_remain_null(data):
    populate(data, 29)
    db, member, device = data
    external = "eefbc924-dc82-47c4-aaf3-ffa85781321e"
    workout(data, external=external.upper())
    workout(data, device=uid())
    for minute in range(0, 31, 2):
        sample(db, member, device, str(ANCHOR), 'heart_rate_bpm', 145, 'bpm', clock=f'12:{minute:02}:00')
    current, _ = project(data, days=1)
    row = current['days'][0]
    assert [item['external_uuid'] for item in row['workouts']] == [external]
    assert len(row['workouts'][0]['zones']) == 5
    assert sum(row['workouts'][0]['zones']) == 30
    assert row['workouts'][0]['load'] > 0
    assert row['workouts'][0]['acwr'] is None
    assert row['week']['current']['strength_count'] == 2
    hidden, _ = project(data, days=1, hide_scores=True)
    assert hidden['days'][0]['workouts'][0]['load'] is None
    assert hidden['days'][0]['workouts'][0]['acwr'] is None
    restricted, _ = project(data, days=1, groups=['activity'])
    assert restricted['days'][0]['workouts'] == []
    assert restricted['days'][0]['week']['current']['strength_count'] == 2
    assert restricted['days'][0]['week']['current']['zone_minutes'] is None
    db.execute('UPDATE member_preferences SET age_years=NULL WHERE member_id=?', (member,))
    missing, _ = project(data, days=1)
    assert missing['days'][0]['workouts'][0]['zones'] is None
    assert missing['days'][0]['workouts'][0]['load'] is None


def brief(data, slot='morning_outlook', *, text='今天按体感安排活动。保持规律作息。', title='今日展望'):
    db, member, _ = data
    when = f'{ANCHOR}T20:00:00Z'
    db.execute('INSERT INTO member_agent_records '
               '(record_id,member_id,record_type,local_date,record_key,title,summary_markdown,payload_json,created_at,updated_at) '
               'VALUES (?,?,?,?,?,?,?,?,?,?)',
               (uid(), member, 'daily_brief', str(ANCHOR), slot, title, text,
                '{"private":"PRIVATE_AGENT_PAYLOAD"}', when, when))


def test_brief_opt_in_bounded_plain_text_and_no_unapproved_scope(data):
    brief(data, text='## 晨间\n\n今天可以散步。**保持**规律。\n\n```json\nPRIVATE_RAW_SAMPLE\n```')
    current, _ = project(data, days=1)
    assert current['days'][0]['briefs'] == []
    visible, _ = project(data, days=1, briefs=True)
    item = visible['days'][0]['briefs'][0]
    assert item['summary'].startswith('摘要 ')
    assert '保持规律' in item['summary']
    assert not any(x in json.dumps(visible) for x in ('PRIVATE_AGENT_PAYLOAD', 'PRIVATE_RAW_SAMPLE', '**', '```'))
    assert len(item['title'].encode()) <= 96 and len(item['summary'].encode()) <= 512
    restricted, _ = project(data, days=1, briefs=True, groups=['activity', 'body', 'heart', 'sleep'])
    assert restricted['days'][0]['briefs'] == []


def test_long_brief_never_splits_characters_or_sentences(data):
    brief(data, text='短句。' * 200)
    current, _ = project(data, days=1, briefs=True)
    summary = current['days'][0]['briefs'][0]['summary']
    assert len(summary.encode()) <= 512
    assert summary.endswith('。')


def test_payload_size_and_oversized_workout_list_are_explicit(data):
    from health_server.relay_crypto import canonical
    from health_server.relay_daily_crypto import DailySizeError
    populate(data)
    current, history = project(data)
    assert len(canonical(current)) <= 32 * 1024
    assert len(canonical(history)) <= 512 * 1024
    for _ in range(400):
        workout(data)
    with pytest.raises(DailySizeError):
        project(data)


def test_calibration_and_historical_result_do_not_use_future_days(data):
    populate(data, 5)
    current, _ = project(data, days=1)
    row = current['days'][0]
    assert row['readiness']['status'] == 'calibrating'
    assert row['readiness']['score'] is None
    assert all(x['baseline'] is None and x['band'] is None for x in row['readiness']['factors'])
    assert all(x['days'] <= 4 for x in row['readiness']['factors'])
    _, history = project(data, days=3)
    before = history['days'][0]
    db, member, device = data
    sample(db, member, device, str(ANCHOR), 'resting_heart_rate_bpm', 200, 'bpm')
    _, changed = project(data, days=3)
    assert changed['days'][0] == before


def test_deletion_removes_old_measurement_and_latest_nap_sets_input_cutoff(data):
    populate(data, 2)
    db, member, device = data
    db.execute("UPDATE health_samples SET is_deleted=1 WHERE metric_type='steps'")
    begin, finish = f'{ANCHOR}T15:00:00+00:00', f'{ANCHOR}T16:00:00+00:00'
    db.execute('INSERT INTO health_sleep_segments '
               '(member_id,id,external_uuid,stage,start_time_utc,end_time_utc,local_date,'
               'device_id,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?)',
               (member, uid(), uid(), 'asleep', begin, finish, str(ANCHOR), device, finish, finish))
    current, _ = project(data, days=1)
    assert current['days'][0]['week']['current']['step_days'] is None
    assert current['days'][0]['input_as_of'] == int(datetime.fromisoformat(finish).timestamp())


def test_optional_vitals_are_removed_before_readiness_is_recomputed(data):
    populate(data, 29)
    db, member, device = data
    for offset in range(29):
        stamp = str(ANCHOR - timedelta(days=offset))
        sample(db, member, device, stamp, 'respiratory_rate_bpm', 30 if offset == 0 else 18,
               'bpm', clock='03:00:00')
        sample(db, member, device, stamp, 'oxygen_saturation_pct', 90 if offset == 0 else 98,
               '%', clock='03:00:00')
    full, _ = project(data, days=1)
    restricted, _ = project(data, days=1, groups=['activity', 'body', 'heart', 'sleep'])
    assert full['days'][0]['readiness']['score'] < restricted['days'][0]['readiness']['score']
    # A newly computed core-only result retains its allowed preparation factors.
    assert len(restricted['days'][0]['readiness']['factors']) == 3


@pytest.mark.parametrize('split', [-30, 0, 15])
def test_complete_night_preserves_projection_and_adjacent_day(data, split):
    populate(data, 35)
    db, member, device = data
    before, history = project(data)
    yesterday = (ANCHOR - timedelta(days=1)).isoformat()
    db.execute('DELETE FROM health_sleep_segments WHERE local_date=?', (yesterday,))
    midnight = datetime.combine(ANCHOR, datetime.min.time(), tzinfo=timezone.utc)
    for stage, left, right in [('core', -60, split), ('deep', split, 420)]:
        begin, finish = [(midnight + timedelta(minutes=m)).isoformat() for m in (left, right)]
        metadata = json.dumps({'_mvp_timezone': '+00:00', '_mvp_end_timezone': '+00:00',
                               '_mvp_affected_dates': [begin[:10], finish[:10]]})
        db.execute('INSERT INTO health_sleep_segments '
                   '(member_id,id,external_uuid,stage,start_time_utc,end_time_utc,local_date,'
                   'device_id,metadata_json,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)',
                   (member, uid(), uid(), stage, begin, finish, begin[:10], device, metadata, finish, finish))
    repo = SummaryRepository('.', '.', member_id=member, connection=db)
    for day in [str(ANCHOR), yesterday]:
        assert repo._sleep_nights(db, day, day)[day].duration_h == 8
    current, updated = project(data)
    assert current['days'][0]['readiness'] == before['days'][0]['readiness']
    assert current['days'][0]['sleep'] == before['days'][0]['sleep']
    assert updated['days'][-1] == history['days'][-1]
