"""Behavioral equivalence for the Wave 1A read optimizations."""
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path
import json
import os
import plistlib
from time import perf_counter
from types import SimpleNamespace

import pytest

from test_fm1_family_warehouse import family, uid
from health_server.family_schema import ensure_family_schema
from health_server.mac_desktop_read import DesktopRequestError, MacDesktopRead, iso, number, sleep_date
from health_server.insights_engine import compute_workout_hr_zones
from health_server.memory_store import MarkdownMemoryStore
from wave1a_fixture import NOW, populate


@pytest.fixture
def facts(family):
    warehouse, api, client, admin, read, times = family
    times[0] = datetime.fromisoformat(NOW.replace('Z','+00:00')).timestamp()
    with warehouse.transaction() as db:
        member = db.execute('SELECT member_id FROM family_members WHERE is_primary=1').fetchone()[0]
        populate(db, member)
    return warehouse, api, client, read, member


def test_days_values_and_bidirectional_pagination(facts):
    warehouse, api, _, _, member = facts
    reader = api.desktop
    route = '/local/v2/days'
    for filters in ({}, {'from':'2026-08-01','to':'2026-12-06'}, {'from':'2026-11-01'}, {'to':'2026-09-01'}):
        with warehouse.read_snapshot() as db:
            reader.query(db, route, filters | {'limit':'7'})
            clause, args = reader.date_filter(filters, 'd')
            if 'from' in filters and 'to' in filters:
                sql = ("WITH RECURSIVE dates(d) AS (SELECT ? UNION ALL SELECT date(d,'+1 day') FROM dates WHERE d<?) "
                       'SELECT d _sort_time,d _sort_id FROM dates')
                args = [filters['from'], filters['to']]
            else:
                sql = 'SELECT d _sort_time,d _sort_id FROM ('+reader.observed_dates_sql()+') WHERE 1=1'+clause
            params = filters | {'limit':'7'}
            seen = []
            while True:
                actual = reader.query(db, route, params)
                expected, paging = reader.page(db, sql, args, route, params, 30, 90)
                assert [item['local_date'] for item in actual['items']] == [r['_sort_time'] for r in expected]
                for key in ('has_more','limit'):
                    assert actual[key] == paging[key]
                for key in ('next_cursor','prev_cursor'):
                    assert bool(actual[key]) == bool(paging[key])
                for item in actual['items']:
                    stamp = item['local_date']
                    metrics, sleep, workouts = reader.daily(db, stamp)
                    for metric in ('steps','resting_heart_rate_bpm','sleep_hours','workout_count'):
                        assert item[metric] == metrics[metric]
                    for metric in ('active_energy_kcal','exercise_minutes'):
                        assert item[metric] == reader._aggregates(db, metric, stamp, stamp).get(stamp,{}).get('value')
                    offsets = [r[0] for r in db.execute('SELECT timezone FROM health_samples WHERE member_id=? AND is_deleted=0 AND local_date=? GROUP BY timezone', (member,stamp))]
                    assert item['timezone'] == (offsets[0] if len(offsets)==1 else None)
                seen.extend(item['local_date'] for item in actual['items'])
                if not actual['next_cursor']:
                    break
                following = params | {'cursor':actual['next_cursor']}
                next_page = reader.query(db, route, following)
                back = reader.query(db, route, filters | {'limit':'7','cursor':next_page['prev_cursor']})
                assert back['items'] == actual['items']
                params = following
            assert len(seen) == len(set(seen))
            if not filters:
                assert seen[0] == '2026-12-04'
                assert reader.query(db,route,{'limit':'1'})['items'][0]['steps'] == 0
    with warehouse.read_snapshot() as db:
        page = reader.query(db,route,{'limit':'1'})
        with pytest.raises(DesktopRequestError):
            reader.query(db,route,{'limit':'1','to':'2026-12-04','cursor':page['next_cursor']})


def legacy_zones(db, start, end, preferences, include_effort):
    metrics = ['heart_rate_bpm'] if preferences.get('max_hr_override') is not None or preferences.get('age_years') is not None else []
    if include_effort:
        metrics.append('workout_effort_score')
    samples, effort = [], None
    if metrics:
        start, end = (datetime.fromisoformat(iso(stamp)) for stamp in (start,end))
        rows = db.execute('SELECT metric_type,start_time_utc,value FROM health_samples WHERE member_id=desktop_member() '
            'AND is_deleted=0 AND value IS NOT NULL AND metric_type IN ('+','.join('?' for _ in metrics)+') '
            'AND start_time_utc>=? AND start_time_utc<=? ORDER BY start_time_utc DESC,id DESC',
            (*metrics,start.replace(microsecond=0,tzinfo=None).isoformat(),end.replace(microsecond=0,tzinfo=None).isoformat()+'~'))
        for metric, stamp, value in rows:
            observed = datetime.fromisoformat(iso(stamp))
            if start <= observed <= end:
                if metric == 'heart_rate_bpm':samples.append(dict(start_time_utc=observed,value=value))
                elif effort is None:effort=number(value)
    return compute_workout_hr_zones(start,end,samples,max_hr_override=preferences.get('max_hr_override'),
                                   age_years=preferences.get('age_years'),workout_effort_score=effort)


def test_clustered_workouts_keep_utc_median_gap_effort_and_sparse_windows(facts):
    warehouse, api, _, _, member = facts
    timestamps = ['2026-12-04T08:00:00Z','2026-12-04T08:00:00+00:00',
                  '2026-12-04T08:00:00.250Z','2026-12-04T08:02:00Z',
                  '2026-12-04T08:10:00Z','2026-12-04T08:10:00.001Z']
    with warehouse.transaction() as db:
        for i, stamp in enumerate(timestamps):
            for metric, value in [('heart_rate_bpm',120+i*10),('workout_effort_score',i+1)]:
                identifier = uid()
                db.execute('INSERT INTO health_samples(id,external_uuid,metric_type,original_type,value,unit,'
                    'start_time_utc,end_time_utc,local_date,device_id,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
                    (identifier,identifier,metric,metric,value,'bpm',stamp,stamp,'2026-12-04','synthetic',NOW,NOW))
    windows = [('2026-12-04T08:00:00.250Z','2026-12-04T08:10:00Z'),
               ('2026-12-04T08:00:00Z','2026-12-04T08:02:00Z'),
               ('2020-01-01T00:00:00Z','2020-01-01T01:00:00Z')]
    with warehouse.read_snapshot() as db:
        api.desktop.query(db,'/local/v2/status',{})
        for preferences in ({},{'age_years':50},{'max_hr_override':185}):
            statements = []
            db.set_trace_callback(statements.append)
            samples = api.desktop.workout_samples(db,windows,preferences,include_effort=True)
            db.set_trace_callback(None)
            queries = [sql for sql in statements if 'JOIN health_samples' in sql]
            assert len(queries)==1
            assert 'CROSS JOIN health_samples' in queries[0]
            plan=db.execute('EXPLAIN QUERY PLAN '+queries[0]).fetchall()
            assert any('start_time_utc>?' in row[-1] and 'start_time_utc<?' in row[-1] for row in plan)
            for start,end in windows:
                assert api.desktop.workout_insights(db,start,end,preferences,include_effort=True,window_samples=samples) == legacy_zones(db,start,end,preferences,True)
                assert api.desktop.workout_insights(db,start,end,preferences,window_samples=samples) == legacy_zones(db,start,end,preferences,False)
        disjoint=[('2026-12-04T08:00:00.100Z','2026-12-04T08:00:00.200Z'),
                  ('2026-12-04T08:00:00.250Z','2026-12-04T08:00:00.300Z')]
        samples=api.desktop.workout_samples(db,disjoint,{'age_years':50},include_effort=True)
        for start,end in disjoint:
            assert api.desktop.workout_insights(db,start,end,{'age_years':50},include_effort=True,window_samples=samples)==legacy_zones(db,start,end,{'age_years':50},True)


def test_records_exact_literal_prefix_member_and_cursor(facts):
    warehouse, _, client, read, member = facts
    keys = ['morning_outlook','evening_review','weekly_review_1','weekly_review_2','weeklyXreview_1','new.valid-key']
    with warehouse.transaction() as db:
        for key in keys:
            db.execute("INSERT INTO member_agent_records(record_id,member_id,record_type,local_date,record_key,title,"
                       "summary_markdown,payload_json,model_label,created_at,updated_at) "
                       "VALUES (?,?,'daily_brief','2026-12-04',?,'title','body','{}',NULL,?,?)",(uid(),member,key,NOW,NOW))
    route = '/local/v2/records'
    def get(**params):
        res=client.get(route,params=params,headers=read)
        assert res.headers['cache-control']=='no-store'
        return res
    assert len(get().json()['items'])==len(keys)
    assert [r['record_key'] for r in get(record_key='morning_outlook').json()['items']]==['morning_outlook']
    first=get(record_key_prefix='weekly_review_',limit=1).json()
    second=get(record_key_prefix='weekly_review_',limit=1,cursor=first['next_cursor']).json()
    assert {r['record_key'] for page in (first,second) for r in page['items']}=={'weekly_review_1','weekly_review_2'}
    assert get(record_key_prefix='weeklyXreview_',cursor=first['next_cursor']).status_code==400
    assert get(record_key='weekly_review_1',cursor=first['next_cursor']).status_code==400
    assert get(record_key='morning_outlook',record_key_prefix='weekly_').json()['items']==[]
    for invalid in ('','a'*65,'a%','a b','中文'):
        assert get(record_key=invalid).status_code==400
        assert get(record_key_prefix=invalid).status_code==400


def test_additive_indexes_reopen_v4_without_schema_or_version_changes(facts):
    warehouse, _, _, _, _ = facts
    with warehouse.transaction() as db:
        versions=db.execute('SELECT * FROM schema_version ORDER BY version').fetchall()
        tables=db.execute("SELECT name,sql FROM sqlite_master WHERE type='table' ORDER BY name").fetchall()
        db.execute('DROP INDEX health_samples_member_live_local_date')
        db.execute('DROP INDEX audit_log_created_id_idx')
        ensure_family_schema(db,mac=True)
        indexes=db.execute("SELECT name,sql FROM sqlite_master WHERE type='index' ORDER BY name").fetchall()
        ensure_family_schema(db,mac=True)
        assert indexes==db.execute("SELECT name,sql FROM sqlite_master WHERE type='index' ORDER BY name").fetchall()
        assert versions==db.execute('SELECT * FROM schema_version ORDER BY version').fetchall()
        assert tables==db.execute("SELECT name,sql FROM sqlite_master WHERE type='table' ORDER BY name").fetchall()


def test_cms_content_reuse_replacement_failure_permissions_and_clock(tmp_path,monkeypatch):
    from health_server import mac_desktop_read as module
    profile=tmp_path/'mac.mobileprovision'
    profile.write_bytes(b'cms-A')
    clock=[datetime(2026,12,4,tzinfo=timezone.utc).timestamp()]
    config=SimpleNamespace(root=tmp_path/'root',signing_profile_paths={'mac':str(profile),'ios':str(tmp_path/'missing')})
    reader=MacDesktopRead(SimpleNamespace(config=config,clock=lambda:clock[0]),None)
    calls=[]
    def decode(args,**kwargs):
        calls.append(kwargs['input'])
        return SimpleNamespace(returncode=int(kwargs['input']==b'bad'),stdout=plistlib.dumps({'ExpirationDate':datetime(2026,12,8)}))
    monkeypatch.setattr(module.subprocess,'run',decode)
    assert reader.signing_profiles()[0]['severity']=='healthy'
    clock[0]+=86400
    assert reader.signing_profiles()[0]['severity']=='warning'
    assert len(calls)==1
    old_time=profile.stat().st_mtime_ns
    profile.write_bytes(b'cms-B')
    os.utime(profile,ns=(old_time,old_time))
    assert reader.signing_profiles()[0]['days_remaining']==3 and len(calls)==2
    profile.write_bytes(b'bad')
    assert reader.signing_profiles()[0]['severity']=='unknown'
    assert reader.signing_profiles()[0]['severity']=='unknown' and len(calls)==4
    profile.write_bytes(b'cms-B')
    assert reader.signing_profiles()[0]['severity']=='warning' and len(calls)==5
    real_read=Path.read_bytes
    def denied(path):
        if path==profile:raise PermissionError()
        return real_read(path)
    with monkeypatch.context() as patch:
        patch.setattr(Path,'read_bytes',denied)
        assert reader.signing_profiles()[0]['severity']=='unknown'
    clock[0]+=4*86400
    assert reader.signing_profiles()[0]['severity']=='expired' and len(calls)==6
    profile.unlink()
    assert reader.signing_profiles()[0]['severity']=='unknown'


@pytest.mark.parametrize('separator',['\n','\r\n','\r','\v','\f','\x1c','\x1d','\x1e','\x85','\u2028','\u2029'])
def test_changelog_tail_matches_splitlines_with_unicode_and_invalid_utf8(tmp_path,separator):
    store=MarkdownMemoryStore(tmp_path/'memory')
    original=store.get_member_memory('owner')
    path=Path(original['disk_path'])/'changelog.md'
    data=(separator.join(['header']+[f'- {i} 中文记录🙂' for i in range(80)]+['','footer'+'x'*8000])).encode()+b'\xff'
    # Position a multi-byte character at every possible block boundary.
    for padding in range(4):
        payload=b'x'*(8190+padding)+data
        path.write_bytes(payload)
        actual=store.get_member_memory('owner')
        expected=[line for line in payload.decode('utf-8',errors='replace').splitlines() if line.startswith('- ')][-10:]
        assert actual['changelog_preview']==expected
        assert actual['etag']==original['etag']


def test_changelog_large_file_reads_only_tail(tmp_path,monkeypatch):
    from health_server import memory_store
    store=MarkdownMemoryStore(tmp_path/'memory')
    view=store.get_member_memory('owner')
    path=Path(view['disk_path'])/'changelog.md'
    path.write_bytes(b'- old entry\n'*200000 + '\n'.join(f'- 新记录 {i}' for i in range(10)).encode())
    real=memory_store.os.fdopen
    bytes_read=[]
    class Tracked:
        def __init__(self,file):self.file=file
        def __getattr__(self,name):return getattr(self.file,name)
        def __enter__(self):return self
        def __exit__(self,*args):return self.file.__exit__(*args)
        def read(self,size=-1):
            data=self.file.read(size)
            bytes_read.append(len(data))
            return data
    monkeypatch.setattr(memory_store.os,'fdopen',lambda *args,**kwargs:Tracked(real(*args,**kwargs)))
    assert store.get_member_memory('owner')['changelog_preview']==[f'- 新记录 {i}' for i in range(10)]
    assert sum(bytes_read)<20000


def test_overview_earliest_shared_observation_window_returns_200(facts):
    _, _, client, read, _ = facts
    result=client.get('/local/v2/overview',params={'date':'0001-04-30'},headers=read)
    assert result.status_code==200, result.text
    assert result.headers['cache-control']=='no-store'
    view=result.json()
    assert view['local_date']=='0001-04-30'
    assert view['kpis']['steps']==dict(state='missing',value=None,unit='count',seven_day_avg=None)
    assert view['readiness']['status']=='insufficient_data'


def test_changelog_long_nonmatching_tail_scans_linear_bytes(tmp_path,monkeypatch):
    from health_server import memory_store
    store=MarkdownMemoryStore(tmp_path/'memory')
    view=store.get_member_memory('owner')
    path=Path(view['disk_path'])/'changelog.md'
    scanned=[0]
    # Count bytes presented to separator scans as a deterministic complexity
    # check, alongside real time; host scheduling cannot hide quadratic work.
    for name in ('search','finditer'):
        original=getattr(memory_store.re,name)
        def tracked(pattern,string,*args,_original=original,**kwargs):
            if isinstance(string,bytes):scanned[0]+=len(string)
            return _original(pattern,string,*args,**kwargs)
        monkeypatch.setattr(memory_store.re,name,tracked)
    timings=[]
    for size in (1024*1024,4*1024*1024,8*1024*1024):
        payload='- 保留旧条目🙂\r\n'.encode()+b'x'*size
        path.write_bytes(payload)
        scanned[0]=0
        start=perf_counter()
        actual=store.get_member_memory('owner')['changelog_preview']
        elapsed=perf_counter()-start
        expected=[line for line in payload.decode('utf-8',errors='replace').splitlines() if line.startswith('- ')][-10:]
        assert [line.encode() for line in actual]==[line.encode() for line in expected]
        assert scanned[0]<=len(payload)*3+32768
        assert elapsed<1.0
        timings.append((size,round(elapsed*1000,3),scanned[0]))
    print('long changelog tail (bytes, ms, scanned bytes):',timings)


def test_invalid_days_limit_and_cursor_do_not_scan_candidates(facts,monkeypatch):
    warehouse, _, client, read, _ = facts
    valid=client.get('/local/v2/days',params={'limit':'1'},headers=read).json()['next_cursor']
    original=warehouse.read_snapshot
    statements=[]
    @contextmanager
    def traced_snapshot():
        with original() as db:
            db.set_trace_callback(statements.append)
            yield db
    monkeypatch.setattr(warehouse,'read_snapshot',traced_snapshot)
    for params in ({'limit':'0'},{'cursor':'invalid'},{'cursor':valid,'to':'2026-12-04'}):
        statements.clear()
        result=client.get('/local/v2/days',params=params,headers=read)
        assert result.status_code==400, result.text
        assert not any(table in sql for sql in statements
                       for table in ('health_samples','health_sleep_segments','health_workouts'))
