"""Deterministic, synthetic facts shared by performance checks (no personal data)."""
from datetime import date, datetime, timedelta, timezone
import json

from health_server.mac_desktop_read import METRICS, OPTIONAL_METRICS

NOW = '2026-12-04T12:00:00Z'
TODAY = date(2026, 12, 4)


def populate(db, member, sample_count=3000, sleep_count=180, workout_count=12, audit_count=80):
    specs = METRICS + OPTIONAL_METRICS
    samples = []
    for i in range(sample_count):
        offset = i % 122
        metric, _, _, unit, _, _ = specs[(i // 122) % len(specs)]
        stamp = TODAY - timedelta(days=121-offset)
        begin = datetime.combine(stamp, datetime.min.time(), tzinfo=timezone.utc) + timedelta(hours=6 if metric == 'hrv_ms' else 8, seconds=(i // (122*len(specs))) % 3600)
        value = {'steps': 0 if offset == 121 else 20, 'heart_rate_bpm': 140 + i % 30,
                 'resting_heart_rate_bpm': 60, 'hrv_ms': 45 + i % 3, 'wrist_temperature_delta_c': 36.5,
                 'body_mass_kg': 70, 'stand_hours': 2}.get(metric, 1)
        begin = begin.isoformat().replace('+00:00', 'Z')
        samples.append((f's{i}', member, f's{i}', metric, metric, value, unit, begin, begin,
                        stamp.isoformat(), '+08:00' if i % 3 else 'Z', 'synthetic', int(i % 97 == 0), NOW, NOW))
    db.executemany('INSERT INTO health_samples(id,member_id,external_uuid,metric_type,original_type,value,unit,'
                   'start_time_utc,end_time_utc,local_date,timezone,device_id,is_deleted,created_at,updated_at) '
                   'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)', samples)
    nights = []
    for i in range(sleep_count):
        stamp = TODAY - timedelta(days=121-(i//17)%122)
        start = datetime.combine(stamp, datetime.min.time(), tzinfo=timezone.utc) - timedelta(hours=1) + timedelta(minutes=(i % 17)*30)
        end = start + timedelta(minutes=30)
        nights.append((f'n{i}', member, f'n{i}', ('core','deep','rem','awake','unknown')[i % 5],
                       start.isoformat(), end.isoformat(), start.date().isoformat(), 'synthetic', int(i % 101 == 0),
                       json.dumps({'affected_dates':[start.date().isoformat(), stamp.isoformat()], '_mvp_timezone':'+08:00'}), NOW, NOW))
    db.executemany('INSERT INTO health_sleep_segments(id,member_id,external_uuid,stage,start_time_utc,end_time_utc,'
                   'local_date,device_id,is_deleted,metadata_json,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', nights)
    workouts = []
    for i in range(workout_count):
        stamp = (TODAY - timedelta(days=i*3)).isoformat()
        workouts.append((f'w{i}', member, f'w{i}', 'running' if i % 2 else 'walking', stamp+'T08:00:00Z',
                         stamp+'T09:00:00Z', stamp, 3600, 'synthetic', NOW, NOW))
    db.executemany('INSERT INTO health_workouts(id,member_id,external_uuid,workout_type,start_time_utc,end_time_utc,'
                   'local_date,duration_sec,device_id,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?)', workouts)
    db.executemany("INSERT INTO audit_log(id,actor,action,resource_type,created_at) VALUES (?,'mac-owner','relay.batch.commit','batch',?)",
                   [(f'a{i:05}', NOW) for i in range(audit_count)])
    db.execute('INSERT INTO member_preferences(member_id,age_years,updated_at) VALUES (?,50,?)', (member, NOW))
