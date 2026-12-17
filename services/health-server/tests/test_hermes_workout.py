"""Synthetic inputs to the personal Hermes workout route. No live subscriptions."""
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import runpy
import uuid

import pytest


SCRIPT = Path(__file__).parents[3] / 'packages/openhealth-agent-skill/hermes/openhealth_workout.py'
ROUTE = runpy.run_path(str(SCRIPT))
NOW = datetime(2026, 12, 16, 0, 40, tzinfo=timezone(timedelta(hours=8)))
MEMBER = str(uuid.uuid4())
EVENT = dict(protocol='oha-agent-webhook-v1', member_id=MEMBER, event_id=str(uuid.uuid4()),
             created_at=(NOW - timedelta(minutes=1)).isoformat(), event_type='workout_ingested',
             event_types=['workout_ingested'], affected_dates=['2026-12-15','2026-12-16'])


def exercise(age=90, duration=30):
    end = NOW - timedelta(minutes=age)
    start = end - timedelta(minutes=duration)
    return dict(local_date=start.date().isoformat(), start_time_local=start.isoformat(),
                end_time_local=end.isoformat(), avg_heart_rate_bpm=100, workout_type='walk')


@pytest.fixture
def state(tmp_path):
    db = tmp_path / 'workout.db'
    ROUTE['initialize'](db, NOW - timedelta(hours=36))
    return db


def process(state, rows, event=EVENT, profile=MEMBER):
    def cli(command, *params):
        if command == 'profile':
            return {'member_id': profile, 'timezone': 'Asia/Shanghai'}
        assert command == 'workouts'
        return {'items': rows, 'next_cursor': None}
    return ROUTE['prepare'](event, state, cli, NOW)


def test_new_cross_midnight_and_debounced_events(state):
    first, second = exercise(), exercise(5, 45)
    out = process(state, [first, first, second, exercise(1500)])
    assert len(out['workouts']) == 2
    assert {x['start_time_local'] for x in out['workouts']} == {first['start_time_local'], second['start_time_local']}
    assert 'avg_heart_rate' not in json.dumps(out)
    assert all(x['record_key'].startswith('workout_') for x in out['workouts'])
    assert not process(state, [first], event=EVENT | {'event_id': str(uuid.uuid4())})
    assert not process(state, [first | {'end_time_local': NOW.isoformat()}])


def test_enable_boundary_and_deletion(tmp_path):
    db = tmp_path / 'recent.db'
    ROUTE['initialize'](db, NOW - timedelta(minutes=10))
    assert not process(db, [exercise()])
    assert not process(db, [])
    assert process(db, [exercise(4)])


def test_only_current_member_and_affected_days(state):
    assert not process(state, [exercise()], profile=str(uuid.uuid4()))
    assert not process(state, [exercise()], event=EVENT | {'affected_dates':['2026-12-16']})
    assert not process(state, [exercise()], event=EVENT | {'event_type':'batch'})
    assert not process(state, [exercise(-60), exercise(1450)])
    assert process(state, [exercise()])


def test_parallel_retries_admit_once(state):
    with ThreadPoolExecutor(max_workers=4) as pool:
        outputs = list(pool.map(lambda _: process(state,[exercise()]),range(6)))
    assert sum(bool(v) for v in outputs) == 1
