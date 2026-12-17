"""Contract tests with synthetic SQLCipher facts and an injected clock."""
from dataclasses import replace
from datetime import date, datetime, timedelta, timezone
import asyncio
import base64
from contextlib import contextmanager
from concurrent.futures import ThreadPoolExecutor
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import socket
import threading
from zoneinfo import ZoneInfo

import pytest

from test_fm1_family_warehouse import family, uid
from test_fm3_personal_agent import free_port, issue, make_member
from health_server.ingest import IngestResult
from health_server.mac_schedules import DEFAULTS, ScheduleEngine, local_instant, required_events
from health_server.mac_store import MacWarehouse
from health_server.mac_webhooks import WebhookDispatcher, signing_headers
from health_server.mac_keys import KeyUnavailable
from health_server.relay_crypto import b64, canonical, unb64


@pytest.fixture
def scheduled(family):
    warehouse, api, client, admin, read, times = family
    warehouse.config = replace(warehouse.config, timezone='UTC')
    times[0] = datetime(2026, 12, 8, 8, tzinfo=timezone.utc).timestamp()
    member = client.get('/local/v2/members', headers=read).json()['items'][0]['member_id']
    return warehouse, api, client, admin, read, times, member


def test_default_projection_is_read_only(scheduled):
    warehouse, _, client, _, read, _, member = scheduled
    response = client.get('/local/v2/agent-schedules', headers=read)
    assert response.status_code == 200, response.text
    assert response.headers['cache-control'] == 'no-store'
    body = response.json()
    assert set(body) == {'member_id', 'timezone', 'schedule', 'available_webhooks', 'recent_runs'}
    assert body['member_id'] == member and body['schedule']['enabled'] is False
    assert body['schedule'] == dict(enabled=False,webhook_id=None,morning_enabled=True,morning_start_local='07:00',
        morning_end_local='10:30',morning_late_cutoff_local='11:00',evening_enabled=True,evening_start_local='21:30',
        evening_end_local='22:00',evening_late_cutoff_local='22:15',weekly_monday_enabled=True,
        quiet_start_local='22:30',quiet_end_local='07:00',missing_data_action='silent',updated_at=None)
    preview = client.get('/local/v2/agent-schedules/preview?slot=morning_outlook', headers=read)
    assert preview.status_code == 200, preview.text
    assert preview.json()['reason'] == 'schedule_disabled'
    with warehouse.read_snapshot() as db:
        assert db.execute('SELECT COUNT(*) FROM member_agent_schedules').fetchone()[0] == 0
        assert db.execute('SELECT COUNT(*) FROM member_agent_schedule_runs').fetchone()[0] == 0


def at(env, wall, zone='UTC'):
    warehouse, _, _, _, _, times, _ = env
    warehouse.config = replace(warehouse.config, timezone=zone)
    times[0] = datetime.fromisoformat(wall).replace(tzinfo=ZoneInfo(zone)).timestamp()


def configure(env, **changes):
    warehouse, _, client, admin, _, _, member = env
    hook_body = dict(member_id=member, label='Synthetic schedule', target_url='https://receiver.example.test/hook',
                     sign=True, event_types=required_events(dict(DEFAULTS, missing_data_action='remind_once')))
    response = client.post('/local/v2/webhooks', headers=admin, json=hook_body)
    assert response.status_code == 201, response.text
    hook = response.json()
    config = dict(DEFAULTS, enabled=True, webhook_id=hook['webhook_id'], **changes)
    res = client.post(f'/local/v2/members/{member}/agent-schedule', headers=admin, json=config)
    assert res.status_code == 200, res.text
    return config, hook, hook_body


def data(env, *, sleep=False, recovery=False, activity=False, day=None, updated=None, deleted=False, member=None, hrv=False):
    warehouse, _, _, _, _, times, owner = env
    member = member or owner
    day = day or datetime.fromtimestamp(times[0], ZoneInfo(warehouse.config.timezone)).date().isoformat()
    updated = updated or datetime.fromtimestamp(times[0], timezone.utc).isoformat()
    start = day + 'T06:00:00Z'
    end = day + 'T07:00:00Z'
    with warehouse.transaction() as db:
        if sleep:
            db.execute('INSERT INTO health_sleep_segments(id,member_id,external_uuid,stage,start_time_utc,end_time_utc,'
                       'local_date,device_id,is_deleted,metadata_json,created_at,updated_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
                       (uid(),member,uid(),'core',start,end,day,'synthetic',deleted,'{"_mvp_timezone":"Z"}',updated,updated))
        for active, metric, unit in ((recovery,'resting_heart_rate_bpm','bpm'),(activity,'steps','count'),(hrv,'hrv_ms','ms')):
            if active:
                db.execute('INSERT INTO health_samples(id,member_id,external_uuid,metric_type,original_type,value,unit,'
                           'start_time_utc,end_time_utc,local_date,timezone,device_id,is_deleted,created_at,updated_at) '
                           'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
                           (uid(),member,uid(),metric,metric,0,unit,start,end,day,'Z','synthetic',deleted,updated,updated))


def rows(env):
    warehouse = env[0]
    with warehouse.read_snapshot() as db:
        names = [r[1] for r in db.execute('PRAGMA table_info(member_agent_schedule_runs)')]
        return [dict(zip(names,r)) for r in db.execute('SELECT * FROM member_agent_schedule_runs ORDER BY schedule_slot')]


def deliveries(env):
    with env[0].read_snapshot() as db:
        return [(r[0],json.loads(r[1])) for r in db.execute('SELECT event_id,body FROM member_webhook_deliveries')]


def preview(env, slot='morning_outlook'):
    response = env[2].get('/local/v2/agent-schedules/preview', params={'slot':slot}, headers=env[4])
    assert response.status_code == 200, response.text
    return response.json()


def manual(env, slot='morning_outlook'):
    return env[2].post(f'/local/v2/members/{env[6]}/agent-schedule/run', headers=env[3], json={'slot':slot})


def test_schedule_audit_projection_is_fixed_and_member_isolated(scheduled):
    _, _, client, admin, read, _, member = scheduled
    other = make_member(client, admin)
    _, _, hook_body = configure(scheduled)
    run = manual(scheduled)
    assert run.status_code == 202, run.text
    _, token = issue(client, admin, member)
    body = dict(record_type='daily_brief', record_key='morning_outlook', local_date='2026-12-08',
                title='Private schedule title', summary_markdown='Private schedule body',
                payload_json={'trigger_event_id': run.json()['event_id']})
    archived = client.post('/agent/v1/records', headers=token, json=body)
    assert archived.status_code == 201, archived.text
    expected = {
        'family.agent_schedule.write': ('家庭管理', 'Agent 定时协作配置已保存'),
        'agent.schedule.queued': ('Agent 通知', 'Agent 定时协作唤醒已入队'),
        'agent.schedule.archived': ('Agent 通知', 'Agent 定时协作归档已关联'),
    }
    response = client.get('/local/v2/audit/events', params={'member_id': member}, headers=read)
    assert response.status_code == 200, response.text
    events = [item for item in response.json()['items'] if item['action'] in expected]
    assert len(events) == 3 and {item['action'] for item in events} == set(expected)
    for item in events:
        assert set(item) == {'event_ref', 'created_at', 'actor', 'action', 'resource_type', 'summary'}
        assert item['actor'] == 'mac-owner'
        assert (item['resource_type'], item['summary']) == expected[item['action']]
        summary = item['resource_type'] + item['summary']
        assert all(value not in summary for value in (
            body['title'], body['summary_markdown'], body['local_date'], hook_body['target_url'],
            run.json()['event_id'], archived.json()['record_id'],
        ))
    isolated = client.get('/local/v2/audit/events', params={'member_id': other}, headers=read)
    assert isolated.status_code == 200, isolated.text
    assert not any(item['action'] in expected for item in isolated.json()['items'])


@pytest.mark.parametrize('change,code,field', [
    ({'morning_end_local':'07:00'},'schedule_invalid_time_window','morning_end_local'),
    ({'evening_late_cutoff_local':'22:00'},'schedule_invalid_time_window','evening_late_cutoff_local'),
    ({'morning_start_local':'7:00'},'schedule_invalid_time_window','morning_start_local'),
    ({'evening_start_local':'24:00'},'schedule_invalid_time_window','evening_start_local'),
    ({'quiet_end_local':'22:30'},'schedule_invalid_time_window','quiet_end_local'),
    ({'enabled':1},'invalid_request',None), ({'morning_end_local':1},'invalid_request',None),
    ({'webhook_id':'bad'},'invalid_request',None), ({'extra':True},'invalid_request',None),
    ({'missing_data_action':'unknown'},'invalid_request',None),
    ({'morning_enabled':False,'evening_enabled':False,'weekly_monday_enabled':False},'schedule_no_slots_enabled',None),
    ({'webhook_id':None},'schedule_webhook_required',None),
])
def test_save_validation_is_atomic(scheduled, change, code, field):
    config, _, _ = configure(scheduled)
    res = scheduled[2].post(f'/local/v2/members/{scheduled[6]}/agent-schedule', headers=scheduled[3], json=config|change)
    assert res.status_code == 400, res.text
    assert res.json() == dict(error=code, **({'field':field} if field else {}))
    saved = scheduled[2].get('/local/v2/agent-schedules', headers=scheduled[4]).json()['schedule']
    assert {k:saved[k] for k in DEFAULTS} == config
    assert rows(scheduled) == [] and deliveries(scheduled) == []


def test_targets_required_events_and_protocol(scheduled):
    config, hook, body = configure(scheduled)
    client, admin, read, member = scheduled[2], scheduled[3], scheduled[4], scheduled[6]
    other = make_member(client, admin)
    for options in ({'member_id':other}, {'sign':False}, {'enabled':False}, {'event_types':['morning_outlook_due']}):
        target = client.post('/local/v2/webhooks',headers=admin,json=body|options).json()['webhook_id']
        response = client.post(f'/local/v2/members/{member}/agent-schedule',headers=admin,json=config|{'webhook_id':target})
        assert response.status_code == 400
        if 'event_types' in options:
            assert response.json() == dict(error='schedule_webhook_events_missing',missing_event_types=['evening_review_due','weekly_review_due'])
        else:
            assert response.json() == {'error':'schedule_webhook_unavailable'}
    assert client.post('/local/v2/webhooks',headers=admin,json=body|{'event_types':['batch']}).status_code == 400
    for route in ('/local/v2/agent-schedules?member_id=bad','/local/v2/agent-schedules?member_id='+member+'&member_id='+member,
                  '/local/v2/agent-schedules/preview','/local/v2/agent-schedules/preview?slot=bad'):
        assert client.get(route,headers=read).status_code == 400
    path=f'/local/v2/members/{member}/agent-schedule'
    assert client.post(path,headers=read,json=config).status_code == 401
    _, token = issue(client,admin,member)
    assert client.get('/local/v2/agent-schedules',headers=token).status_code == 401
    assert client.post(path+'?x=1',headers=admin,json=config).status_code == 400
    assert client.post(path,headers=admin,content='{"enabled":true,"enabled":false}').status_code == 400
    assert client.get(path,headers=read).status_code == 405
    view=client.get('/local/v2/agent-schedules',headers=read).json()
    assert view['available_webhooks'][0].keys() == {'webhook_id','label','target_url','enabled','signed','event_types',
                                                  'required_event_types','missing_event_types','compatible'}
    assert set(hook) == {'webhook_id','enabled','secret_hmac_b64','signing_secret','standard_webhook_secret'}
    assert hook['signing_secret'] == hook['secret_hmac_b64']
    assert base64.b64decode(hook['standard_webhook_secret'][6:]) == unb64(hook['secret_hmac_b64'],32)


@pytest.mark.parametrize('first', ['sleep','recovery','hrv'])
def test_fixed_settle_restart_order_and_read_only_preview(scheduled, first):
    configure(scheduled)
    if first=='hrv':
        data(scheduled,hrv=True)
    else:
        data(scheduled,**{first:True})
    engine=ScheduleEngine(scheduled[0])
    engine.cycle()
    if first!='hrv':
        assert rows(scheduled)==[]
        data(scheduled,**({'recovery':True} if first=='sleep' else {'sleep':True}))
    else:
        assert rows(scheduled)==[]
        data(scheduled,sleep=True)
    snap=preview(scheduled)
    assert snap['reason']=='settling' and snap['would_trigger'] is False
    assert rows(scheduled)==[]
    engine.cycle()
    row=rows(scheduled)[0]
    assert row['delivery_state']=='queued' and deliveries(scheduled)==[]
    assert datetime.fromisoformat(row['eligible_at'].replace('Z','+00:00')).timestamp()==scheduled[5][0]+120
    scheduled[5][0]+=60
    data(scheduled,recovery=True)
    engine.cycle()
    assert rows(scheduled)[0]['eligible_at']==row['eligible_at']
    reopened=MacWarehouse(scheduled[0].config,scheduled[0].keys,clock=lambda:scheduled[5][0])
    scheduled[5][0]+=60
    assert preview(scheduled)['would_trigger'] is True
    ScheduleEngine(reopened).cycle()
    engine.cycle()
    assert len(deliveries(scheduled))==1 and rows(scheduled)[0]['event_id']==row['event_id']
    event=deliveries(scheduled)[0][1]
    assert set(event)=={'protocol','event_id','member_id','event_type','event_types','affected_dates','created_at'}
    assert preview(scheduled)['reason']=='already_ran_today'


@pytest.mark.parametrize('missing,observed,event,reason', [
    ('silent','sleep','morning_outlook_due','morning_partial'),
    ('silent','recovery','morning_outlook_due','morning_partial'),
    ('silent',None,None,'waiting_for_data'),
    ('remind_once',None,'morning_sync_reminder_due','morning_missing_data'),
])
def test_late_window_partial_missing_and_cutoff(scheduled,missing,observed,event,reason):
    configure(scheduled,missing_data_action=missing)
    if observed:data(scheduled,**{observed:True})
    at(scheduled,'2026-12-08T10:30:40')
    snap=preview(scheduled)
    assert snap['reason']==reason
    ScheduleEngine(scheduled[0]).cycle()
    if event:
        assert deliveries(scheduled)[0][1]['event_type']==event
    else:
        assert rows(scheduled)==[]
        data(scheduled,recovery=True)
        ScheduleEngine(scheduled[0]).cycle()
        assert deliveries(scheduled)[0][1]['event_type']=='morning_outlook_due'
    at(scheduled,'2026-12-08T11:00:00')
    assert asyncio.run(WebhookDispatcher(scheduled[0]).cycle())==5
    assert rows(scheduled)[0]['delivery_state']=='expired'


def test_silent_missed_and_candidate_loss(scheduled):
    configure(scheduled)
    data(scheduled,sleep=True,recovery=True)
    engine=ScheduleEngine(scheduled[0]);engine.cycle()
    original=rows(scheduled)[0]
    with scheduled[0].transaction() as db:
        db.execute('UPDATE health_samples SET is_deleted=1')
    scheduled[5][0]+=120;engine.cycle()
    assert deliveries(scheduled)==[] and rows(scheduled)[0]['eligible_at']==original['eligible_at']
    with scheduled[0].transaction() as db:db.execute('UPDATE health_sleep_segments SET is_deleted=1')
    at(scheduled,'2026-12-08T10:30:00');engine.cycle()
    assert deliveries(scheduled)==[]
    at(scheduled,'2026-12-08T11:00:00');engine.cycle()
    row=rows(scheduled)[0]
    assert row['delivery_state']=='missed_window' and row['reason']=='missed_window'
    assert row['eligible_at']==row['valid_until']=='2026-12-08T11:00:00Z'
    assert manual(scheduled).json()=={'error':'schedule_window_expired'}


@pytest.mark.parametrize('scenario',['before','history','tombstone','future','fresh','natural_zero'])
def test_evening_live_facts_only(scheduled,scenario):
    configure(scheduled)
    at(scheduled,'2026-12-08T21:31:00')
    options=dict(activity=True)
    if scenario=='before':options['updated']='2026-12-08T21:29:59Z'
    if scenario=='history':options['day']='2026-12-07'
    if scenario=='tombstone':options['deleted']=True
    if scenario=='future':options['updated']='2026-12-08T21:35:00Z'
    data(scheduled,**options)
    engine=ScheduleEngine(scheduled[0]);engine.cycle()
    evening=[r for r in rows(scheduled) if r['schedule_slot']=='evening_review']
    assert bool(evening)==(scenario in ('fresh','natural_zero'))
    if evening:
        scheduled[5][0]+=120;engine.cycle()
        assert deliveries(scheduled)[0][1]['event_type']=='evening_review_due'
    else:
        at(scheduled,'2026-12-08T22:00:00');engine.cycle()
        assert bool(deliveries(scheduled))==(scenario in ('before','future'))


def test_monday_batch_and_cross_year_dual_archive(scheduled):
    configure(scheduled)
    at(scheduled,'2027-01-04T08:00:00')
    data(scheduled,sleep=True,recovery=True)
    data(scheduled,activity=True,day='2026-12-28')
    engine=ScheduleEngine(scheduled[0]);engine.cycle()
    assert len(rows(scheduled))==1
    scheduled[5][0]+=120;engine.cycle()
    rr=rows(scheduled)
    assert len(rr)==2 and rr[0]['event_id']==rr[1]['event_id']
    assert rr[1]['reason']=='weekly_merged'
    event=deliveries(scheduled)[0][1]
    assert event['event_types']==['morning_outlook_due','weekly_review_due'] and event['affected_dates']==['2027-01-04']
    assert event['event_type']=='batch'
    _,token=issue(scheduled[2],scheduled[3],scheduled[6])
    base=dict(local_date='2027-01-04',title='Synthetic archive',summary_markdown='Synthetic',
              payload_json={'trigger_event_id':event['event_id']})
    morning=base|dict(record_type='daily_brief',record_key='morning_outlook')
    result=scheduled[2].post('/agent/v1/records',headers=token,json=morning)
    assert result.status_code==201,result.text
    assert [r['delivery_state'] for r in rows(scheduled)]==['archived','queued']
    duplicate=scheduled[2].post('/agent/v1/records',headers=token,json=morning)
    assert duplicate.json()==result.json()
    bad=base|dict(record_type='monitoring_record',record_key='weekly_review_2027_W01')
    assert scheduled[2].post('/agent/v1/records',headers=token,json=bad).json()=={'error':'schedule_trigger_mismatch'}
    good=bad|dict(record_key='weekly_review_2026_W53')
    assert scheduled[2].post('/agent/v1/records',headers=token,json=good).status_code==201
    dispatcher=WebhookDispatcher(scheduled[0])
    hook=scheduled[2].get('/local/v2/agent-schedules',headers=scheduled[4]).json()['schedule']['webhook_id']
    dispatcher.finish(event['event_id'],hook,scheduled[6],0,200,False,True)
    assert all(r['delivery_state']=='archived' for r in rows(scheduled))


@pytest.mark.parametrize('missing',['silent','remind_once'])
def test_monday_missing_and_weekly_independent(scheduled,missing):
    configure(scheduled,missing_data_action=missing)
    at(scheduled,'2026-12-07T10:30:00')
    data(scheduled,activity=True,day='2026-12-06')
    engine=ScheduleEngine(scheduled[0]);engine.cycle()
    if missing=='silent':
        assert deliveries(scheduled)==[]
    else:
        assert deliveries(scheduled)[0][1]['event_types']==['morning_sync_reminder_due','weekly_review_due']
    at(scheduled,'2026-12-07T11:00:00');engine.cycle()
    assert len(rows(scheduled))==2


def test_independent_weekly_window_and_no_weekend_runs(scheduled):
    configure(scheduled,morning_enabled=False)
    at(scheduled,'2026-12-07T08:59:59')
    data(scheduled,activity=True,day='2026-12-06')
    engine=ScheduleEngine(scheduled[0]);engine.cycle()
    assert rows(scheduled)==[] and preview(scheduled,'weekly_review')['reason']=='outside_window'
    at(scheduled,'2026-12-07T09:00:00');engine.cycle()
    assert rows(scheduled)[0]['eligible_at']=='2026-12-07T09:02:00Z'
    at(scheduled,'2026-12-07T09:02:00');engine.cycle()
    assert deliveries(scheduled)[0][1]['event_type']=='weekly_review_due'
    at(scheduled,'2026-12-08T09:00:00');engine.cycle()
    assert preview(scheduled,'weekly_review')['reason']=='not_monday'
    assert all(r['local_date']=='2026-12-07' for r in rows(scheduled))


def test_manual_combined_contention_and_reopen_old_id(scheduled):
    configure(scheduled)
    at(scheduled,'2026-12-07T07:00:00')
    with ThreadPoolExecutor(max_workers=2) as pool:
        responses=list(pool.map(lambda slot:manual(scheduled,slot),('morning_outlook','weekly_review')))
    assert sorted(r.status_code for r in responses)==[202,409]
    rr=rows(scheduled);event=rr[0]['event_id']
    assert len(rr)==2 and all(r['reason']=='manual_test' for r in rr)
    assert len(deliveries(scheduled))==1
    assert responses[[r.status_code for r in responses].index(409)].json()==dict(error='schedule_slot_already_used',
        schedule_slot='morning_outlook',local_date='2026-12-07',record_id=None,delivery_state='queued')
    with scheduled[0].transaction() as db:
        db.execute("UPDATE member_agent_schedule_runs SET delivery_state='failed' WHERE event_id=?",(event,))
        db.execute('DELETE FROM member_webhook_deliveries')
    new=manual(scheduled,'weekly_review')
    assert new.status_code==202 and new.json()['event_id']!=event
    _,token=issue(scheduled[2],scheduled[3],scheduled[6])
    write=dict(record_type='daily_brief',record_key='morning_outlook',local_date='2026-12-07',title='x',summary_markdown='x',payload_json={'trigger_event_id':event})
    assert scheduled[2].post('/agent/v1/records',headers=token,json=write).status_code==409
    with scheduled[0].read_snapshot() as db:assert db.execute('SELECT COUNT(*) FROM member_agent_records').fetchone()[0]==0


@pytest.mark.parametrize('zone,wall,reason',[('UTC','2026-12-08T06:59:59','quiet_hours'),
    ('UTC','2026-12-08T07:00:00','waiting_for_data'),('UTC','2026-12-08T11:00:00','missed_window')])
def test_boundary_preview(scheduled,zone,wall,reason):
    configure(scheduled);at(scheduled,wall,zone)
    view=preview(scheduled)
    assert view['reason']==reason
    assert len(view['data_readiness'])==7 and all(type(v) is bool for v in view['data_readiness'].values())


def test_dst_gap_collapses_late_window(scheduled):
    configure(scheduled,morning_start_local='01:00',morning_end_local='02:10',morning_late_cutoff_local='02:50',
              quiet_start_local='22:30',quiet_end_local='00:30')
    at(scheduled,'2027-03-14T03:00:00','America/New_York')
    zone=ZoneInfo('America/New_York');day=date(2027,3,14)
    assert local_instant(day,'02:10',zone)==local_instant(day,'02:50',zone)==local_instant(day,'03:00',zone)
    assert preview(scheduled)['reason']=='missed_window'
    ScheduleEngine(scheduled[0]).cycle()
    assert rows(scheduled)[0]['delivery_state']=='missed_window' and deliveries(scheduled)==[]
    fall=date(2027,11,7)
    assert local_instant(fall,'01:30',zone)==datetime(2027,11,7,1,30,tzinfo=zone,fold=0).timestamp()


def test_paused_key_busy_rate_limit_and_storage(scheduled,monkeypatch):
    config,_,_=configure(scheduled)
    warehouse,api,client,admin,read,_,member=scheduled
    with monkeypatch.context() as patch:
        patch.setattr(warehouse.keys,'load',lambda *args: (_ for _ in ()).throw(KeyUnavailable()))
        for method,path,body in [('GET','/local/v2/agent-schedules',None),('GET','/local/v2/agent-schedules/preview?slot=morning_outlook',None),
            ('POST',f'/local/v2/members/{member}/agent-schedule',config),('POST',f'/local/v2/members/{member}/agent-schedule/run',{'slot':'morning_outlook'})]:
            result=client.request(method,path,headers=read if method=='GET' else admin,**({'json':body} if body else {}))
            assert result.status_code==503 and result.json()=={'error':'paused_key'},result.text
        assert ScheduleEngine(warehouse).cycle()==60
        assert client.post(f'/local/v2/members/{member}/agent-schedule',headers=read,json=config).status_code==401
    api.desktop_active=4
    assert client.get('/local/v2/agent-schedules',headers=read).json()=={'error':'busy'}
    api.desktop_active=0
    import time
    api.desktop_requests.extend([time.monotonic()]*240)
    assert client.get('/local/v2/agent-schedules',headers=read).json()=={'error':'rate_limited'}
    api.desktop_requests.clear()
    with monkeypatch.context() as patch:
        patch.setattr(api.desktop,'query',lambda *args: (_ for _ in ()).throw(OSError()))
        result=client.get('/local/v2/agent-schedules',headers=read)
        assert result.status_code==503 and result.json()=={'error':'local_storage_unavailable'}


def test_signature_vector_and_secret_rotation_cancels(scheduled):
    config,hook,body=configure(scheduled)
    assert manual(scheduled).status_code==202
    event,metadata=deliveries(scheduled)[0]
    raw=canonical(metadata);key=unb64(hook['secret_hmac_b64'],32)
    hdr=dict(signing_headers(raw,hook['secret_hmac_b64'],1234567890))
    expected=hmac.digest(key,event.encode()+b'.1234567890.'+raw,'sha256')
    assert hdr[b'webhook-signature']==b'v1,'+base64.b64encode(expected)
    assert hdr[b'X-OHA-Webhook-Signature']==('v1='+b64(hmac.digest(key,raw,'sha256'))).encode()
    assert base64.b64decode(hdr[b'webhook-signature'][3:],validate=True)==expected
    updated=scheduled[2].post('/local/v2/webhooks',headers=scheduled[3],json=body|dict(webhook_id=hook['webhook_id']))
    assert updated.json()==dict(webhook_id=hook['webhook_id'],enabled=True)
    rotated=scheduled[2].post('/local/v2/webhooks',headers=scheduled[3],json=body|dict(webhook_id=hook['webhook_id'],rotate_secret=True))
    assert rotated.status_code==200 and rotated.json()['secret_hmac_b64']!=hook['secret_hmac_b64']
    assert deliveries(scheduled)==[] and rows(scheduled)[0]['delivery_state']=='cancelled'
    assert manual(scheduled).status_code==202
    assert scheduled[2].post('/local/v2/webhooks',headers=scheduled[3],json=body|dict(sign=False,rotate_secret=True)).status_code==400


@pytest.mark.parametrize('edit', ['disable','delete','events','target','schedule','member'])
def test_edits_and_deletion_cancel_pending(scheduled,edit,tmp_path):
    config,hook,body=configure(scheduled)
    if edit=='member':
        other=make_member(scheduled[2],scheduled[3])
        env=(*scheduled[:6],other)
        env[0].config=replace(env[0].config,memory_root=str(tmp_path/'memory'))
        configure(env);manual(env)
        result=env[2].post(f'/local/v2/members/{other}/delete',headers=env[3],json={'confirm_slug':'other'})
        assert result.status_code==204,result.text
        with env[0].read_snapshot() as db:
            for table in ('member_agent_schedules','member_agent_schedule_runs'):
                assert not db.execute('SELECT 1 FROM '+table+' WHERE member_id=?',(other,)).fetchone()
        return
    manual(scheduled)
    if edit=='delete':
        result=scheduled[2].post(f"/local/v2/webhooks/{hook['webhook_id']}/delete",headers=scheduled[3],json={})
        assert result.status_code==204,result.text
        saved=scheduled[2].get('/local/v2/agent-schedules',headers=scheduled[4]).json()['schedule']
        assert saved['enabled'] is False and saved['webhook_id'] is None
    elif edit=='schedule':
        result=scheduled[2].post(f'/local/v2/members/{scheduled[6]}/agent-schedule',headers=scheduled[3],json=config|{'morning_end_local':'10:00'})
        assert result.status_code==200,result.text
    else:
        change={'disable':{'enabled':False},'events':{'event_types':['morning_outlook_due']},'target':{'target_url':'https://other.example.test/hook'}}[edit]
        assert scheduled[2].post('/local/v2/webhooks',headers=scheduled[3],json=body|dict(webhook_id=hook['webhook_id'])|change).status_code==200
    assert rows(scheduled)[0]['delivery_state']=='cancelled' and deliveries(scheduled)==[]


@contextmanager
def receiver(env, responses):
    received=[]
    replies=iter(responses)

    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            raw=self.rfile.read(int(self.headers['Content-Length']))
            received.append((raw,dict(self.headers)))
            status,body=next(replies)
            self.send_response(status)
            self.send_header('Content-Length',str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self,*args):
            pass

    with ThreadingHTTPServer(('127.0.0.1',0),Handler) as server:
        thread=threading.Thread(target=server.serve_forever);thread.start()
        try:
            origin=f'http://127.0.0.1:{server.server_port}'
            env[0].config=replace(env[0].config,webhook_allowed_origins=(origin,))
            yield origin+'/hook',received
        finally:
            server.shutdown();thread.join()


def point_receiver(env,hook,body,url):
    response=env[2].post('/local/v2/webhooks',headers=env[3],json=body|dict(webhook_id=hook['webhook_id'],target_url=url))
    assert response.status_code==200,response.text


@pytest.mark.parametrize('body,state,reason',[
    (b'{"status":"ignored"}','failed','receiver_ignored'),(b'{"status":"accepted"}','delivered','manual_test'),
    (b'{"status":"duplicate"}','delivered','manual_test'),(b'','delivered','manual_test'),
    (b'no json','delivered','manual_test'),(b'["ignored"]','delivered','manual_test'),
    (b'['*1500+b']'*1500,'delivered','manual_test'),
    (b'{"status":"ignored","pad":"'+b'x'*4096+b'"}','delivered','manual_test'),
    (b'{"status":"ignored"}'+b' '*4076,'failed','receiver_ignored'),
])
def test_http_acceptance_bounded_body_and_reopen(scheduled,body,state,reason):
    _,hook,hook_body=configure(scheduled)
    with receiver(scheduled,[(200,body)]) as (url,received):
        point_receiver(scheduled,hook,hook_body,url)
        event=manual(scheduled).json()['event_id']
        dispatcher=WebhookDispatcher(scheduled[0])
        assert asyncio.run(dispatcher.cycle())==0
        assert len(received)==1
        rr=rows(scheduled)[0]
        assert rr['delivery_state']==state and rr['reason']==reason and rr['http_status']==200
        assert deliveries(scheduled)==[]
        assert asyncio.run(dispatcher.cycle())==5
        if state=='failed':
            reopened=manual(scheduled)
            assert reopened.status_code==202 and reopened.json()['event_id']!=event
        else:
            assert manual(scheduled).status_code==409


def test_http_retry_dual_signatures_refresh_and_expiration(scheduled):
    _,hook,hook_body=configure(scheduled)
    with receiver(scheduled,[(429,b''),(503,b''),(202,b'{"status":"accepted"}')]) as (url,received):
        point_receiver(scheduled,hook,hook_body,url)
        manual(scheduled)
        dispatcher=WebhookDispatcher(scheduled[0])
        for advance in (0,60,300):
            scheduled[5][0]+=advance
            assert asyncio.run(dispatcher.cycle())==0
        assert len(received)==3 and rows(scheduled)[0]['delivery_state']=='delivered'
        first=received[0][0]
        for raw,headers in received:
            assert raw==first
            assert dict(signing_headers(raw,hook['secret_hmac_b64'],int(headers['webhook-timestamp'])))[b'webhook-signature'].decode()==headers['webhook-signature']
        assert len({headers['webhook-timestamp'] for _,headers in received})==3
        assert len({headers['webhook-signature'] for _,headers in received})==3
        assert len({headers['X-OHA-Webhook-Signature'] for _,headers in received})==1


@pytest.mark.parametrize('action',['cutoff','quiet','disabled','slot','binding','unsigned','member'])
def test_dispatcher_scheduled_guard(scheduled,action):
    config,hook,body=configure(scheduled)
    with receiver(scheduled,[]) as (url,received):
        point_receiver(scheduled,hook,body,url)
        assert manual(scheduled).status_code==202
        with scheduled[0].transaction() as db:
            if action=='disabled':db.execute('UPDATE member_agent_schedules SET enabled=0')
            if action=='slot':db.execute('UPDATE member_agent_schedules SET morning_enabled=0')
            if action=='binding':db.execute('UPDATE member_agent_schedules SET webhook_id=NULL')
            if action=='unsigned':db.execute('UPDATE member_webhooks SET secret_hmac_b64=NULL')
            if action=='member':db.execute("INSERT INTO member_deletions VALUES (?,'owner')",(scheduled[6],))
            if action=='quiet':db.execute("UPDATE member_agent_schedules SET quiet_start_local='08:00',quiet_end_local='09:00'")
        if action=='cutoff':at(scheduled,'2026-12-08T11:00:00')
        assert asyncio.run(WebhookDispatcher(scheduled[0]).cycle())==5
        assert received==[] and deliveries(scheduled)==[]
        rr=rows(scheduled)[0]
        assert rr['delivery_state']==('expired' if action=='cutoff' else 'cancelled')
        assert rr['reason']==dict(cutoff='window_expired',quiet='quiet_hours',disabled='schedule_disabled',slot='slot_disabled',
                                 binding='webhook_changed',unsigned='webhook_unavailable',member='member_unavailable')[action]


@pytest.mark.parametrize('status',[400,404,429,500])
def test_failure_exhaustion_and_retry_cannot_cross_cutoff(scheduled,status):
    _,hook,body=configure(scheduled)
    with receiver(scheduled,[(status,b'')]*4) as (url,received):
        point_receiver(scheduled,hook,body,url)
        manual(scheduled)
        dispatcher=WebhookDispatcher(scheduled[0])
        if status in (400,404):
            asyncio.run(dispatcher.cycle())
            assert rows(scheduled)[0]['delivery_state']=='failed'
        else:
            for advance in (0,60,300,900):
                scheduled[5][0]+=advance;asyncio.run(dispatcher.cycle())
            assert len(received)==4 and rows(scheduled)[0]['reason']=='delivery_failed'
    # Fresh local day: a retry scheduled after cutoff must never make HTTP.
    at(scheduled,'2026-12-09T10:59:30')
    with receiver(scheduled,[(500,b'')]) as (url,received):
        point_receiver(scheduled,hook,body,url);manual(scheduled)
        dispatcher=WebhookDispatcher(scheduled[0]);asyncio.run(dispatcher.cycle())
        at(scheduled,'2026-12-09T11:00:30');asyncio.run(dispatcher.cycle())
        assert len(received)==1 and rows(scheduled)[1]['delivery_state']=='expired'


def test_schema_incremental_idempotence_and_constraints(scheduled):
    from health_server.family_schema import migrate_v3
    warehouse=scheduled[0]
    with warehouse.transaction() as db:
        versions=db.execute('SELECT version FROM schema_version ORDER BY version').fetchall()
        for _ in range(3):migrate_v3(db,mac=True)
        assert db.execute('SELECT version FROM schema_version ORDER BY version').fetchall()==versions
        assert len(db.execute('PRAGMA table_info(member_agent_schedules)').fetchall())==16
        assert len(db.execute('PRAGMA table_info(member_agent_schedule_runs)').fetchall())==15
        assert db.execute('PRAGMA foreign_key_check').fetchall()==[]
        fk=db.execute('PRAGMA foreign_key_list(member_agent_schedules)').fetchall()
        assert {(r[3],r[4]) for r in fk if r[2]=='member_webhooks'}=={('member_id','member_id'),('webhook_id','webhook_id')}
    reopened=MacWarehouse(warehouse.config,warehouse.keys,clock=warehouse.clock)
    with reopened.read_snapshot() as db:assert db.execute('SELECT COUNT(*) FROM member_agent_schedules').fetchone()[0]==0


def test_settling_crosses_end_without_waiting_or_reset(scheduled):
    configure(scheduled)
    at(scheduled,'2026-12-08T10:29:30');data(scheduled,sleep=True,recovery=True)
    engine=ScheduleEngine(scheduled[0]);engine.cycle()
    original=rows(scheduled)[0]
    assert original['eligible_at']=='2026-12-08T10:31:30Z'
    at(scheduled,'2026-12-08T10:30:15');engine.cycle()
    assert len(deliveries(scheduled))==1
    assert rows(scheduled)[0]['eligible_at']==original['eligible_at']


def test_hrv_after_sleep_and_night_attribution_is_member_scoped(scheduled):
    configure(scheduled)
    data(scheduled,sleep=True)
    assert preview(scheduled)['data_readiness']['has_recovery_today'] is False
    other=make_member(scheduled[2],scheduled[3]);data(scheduled,recovery=True,member=other)
    assert preview(scheduled)['data_readiness']['has_recovery_today'] is False
    data(scheduled,hrv=True)
    assert preview(scheduled)['data_readiness']['has_recovery_today'] is True
    ScheduleEngine(scheduled[0]).cycle()
    assert len(rows(scheduled))==1


def test_weekly_facts_join_at_freeze_and_never_follow_up(scheduled):
    configure(scheduled)
    at(scheduled,'2026-12-07T08:00:00');data(scheduled,sleep=True,recovery=True)
    engine=ScheduleEngine(scheduled[0]);engine.cycle()
    data(scheduled,activity=True,day='2026-12-06')
    scheduled[5][0]+=120;engine.cycle()
    assert len(rows(scheduled))==2 and len(deliveries(scheduled))==1
    # A new day with no previous-week facts freezes morning alone.
    at(scheduled,'2026-12-21T08:00:00');data(scheduled,sleep=True,recovery=True);engine.cycle()
    scheduled[5][0]+=120;engine.cycle()
    today_rows=[r for r in rows(scheduled) if r['local_date']=='2026-12-21']
    assert len(today_rows)==1
    data(scheduled,activity=True,day='2026-12-20');engine.cycle()
    assert len([r for r in rows(scheduled) if r['local_date']=='2026-12-21'])==1
    at(scheduled,'2026-12-21T11:00:00');engine.cycle()
    assert any(r['schedule_slot']=='weekly_review' and r['delivery_state']=='missed_window' for r in rows(scheduled))


@pytest.mark.parametrize('field,value,expected',[
    ('enabled',False,'schedule_disabled'),('morning_enabled',False,'schedule_slot_disabled'),
    ('quiet_start_local','08:00','schedule_quiet_hours')])
def test_manual_enabled_quiet_and_no_qualification_bypass(scheduled,field,value,expected):
    # Saving disabled is valid; explicit run still observes it.
    if field=='enabled':
        config,_,_=configure(scheduled)
        scheduled[2].post(f'/local/v2/members/{scheduled[6]}/agent-schedule',headers=scheduled[3],json=config|{field:value})
    else:
        configure(scheduled,**{field:value})
    response=manual(scheduled)
    assert response.status_code==409 and response.json()=={'error':expected}
    assert deliveries(scheduled)==[]


def test_manual_before_start_uses_due_and_immutable_slots(scheduled):
    configure(scheduled,morning_start_local='09:00')
    response=manual(scheduled)
    assert response.status_code==202 and response.json()['event_types']==['morning_outlook_due']
    assert response.json()['runs'][0]['trigger_kind']=='manual_test'
    with scheduled[0].transaction() as db:
        db.execute("UPDATE member_agent_schedule_runs SET delivery_state='expired'")
    response=manual(scheduled)
    assert response.status_code==409 and response.json()['error']=='schedule_slot_already_used'


def test_cycle_and_manual_compete_for_same_slot(scheduled):
    configure(scheduled);data(scheduled,sleep=True,recovery=True)
    with ThreadPoolExecutor(max_workers=2) as pool:
        a=pool.submit(ScheduleEngine(scheduled[0]).cycle)
        b=pool.submit(manual,scheduled)
        a.result();response=b.result()
    assert response.status_code in (202,409)
    assert len(rows(scheduled))==1 and len(deliveries(scheduled))<=1


@pytest.mark.parametrize('mismatch',['uuid','date','key','member','missed'])
def test_archive_trigger_mismatch_does_not_change_existing_record(scheduled,mismatch):
    _,hook,_=configure(scheduled)
    event=manual(scheduled).json()['event_id']
    _,token=issue(scheduled[2],scheduled[3],scheduled[6])
    base=dict(record_type='daily_brief',record_key='morning_outlook',local_date='2026-12-08',title='original',summary_markdown='original')
    original=scheduled[2].post('/agent/v1/records',headers=token,json=base)
    assert original.status_code==201
    request=base|dict(title='changed',payload_json={'trigger_event_id':event})
    if mismatch=='uuid':request['payload_json']['trigger_event_id']='BAD'
    if mismatch=='date':request['local_date']='2026-12-09'
    if mismatch=='key':request['record_key']='evening_review'
    if mismatch=='member':
        other=make_member(scheduled[2],scheduled[3]);_,token=issue(scheduled[2],scheduled[3],other)
    if mismatch=='missed':
        with scheduled[0].transaction() as db:db.execute("UPDATE member_agent_schedule_runs SET delivery_state='missed_window'")
    response=scheduled[2].post('/agent/v1/records',headers=token,json=request)
    assert response.status_code==(400 if mismatch=='uuid' else 409),response.text
    with scheduled[0].read_snapshot() as db:
        assert db.execute('SELECT title FROM member_agent_records').fetchall()==[('original',)]


def test_batch_ignored_and_inflight_cancellation(scheduled):
    _,hook,body=configure(scheduled)
    at(scheduled,'2026-12-07T08:00:00')
    with receiver(scheduled,[(200,b'{"status":"ignored"}')]) as (url,received):
        point_receiver(scheduled,hook,body,url);manual(scheduled)
        asyncio.run(WebhookDispatcher(scheduled[0]).cycle())
        assert len(received)==1 and all(r['delivery_state']=='failed' and r['reason']=='receiver_ignored' for r in rows(scheduled))
    event=manual(scheduled).json()['event_id']
    # A selected request can finish after cancellation. Preserve its true HTTP
    # result and original business reason, without touching an archived peer.
    with scheduled[0].transaction() as db:
        from health_server.mac_schedules import cancel_pending
        cancel_pending(db,scheduled[6],scheduled[5][0],'configuration_changed')
    WebhookDispatcher(scheduled[0]).finish(event,hook['webhook_id'],scheduled[6],0,202,False)
    assert all(r['delivery_state']=='delivered' and r['reason']=='manual_test' for r in rows(scheduled))


def test_retry_does_not_wait_across_short_quiet_period(scheduled):
    _,hook,body=configure(scheduled,quiet_start_local='08:00',quiet_end_local='08:01')
    at(scheduled,'2026-12-08T07:59:40')
    with receiver(scheduled,[(500,b'')]) as (url,received):
        point_receiver(scheduled,hook,body,url);manual(scheduled)
        dispatcher=WebhookDispatcher(scheduled[0]);asyncio.run(dispatcher.cycle())
        assert rows(scheduled)[0]['delivery_state']=='cancelled' and rows(scheduled)[0]['reason']=='quiet_hours'
        at(scheduled,'2026-12-08T08:02:00');asyncio.run(dispatcher.cycle())
        assert len(received)==1


def test_unfrozen_candidate_is_cancelled_on_entering_quiet(scheduled):
    configure(scheduled,quiet_start_local='08:01',quiet_end_local='08:05')
    data(scheduled,sleep=True,recovery=True)
    engine=ScheduleEngine(scheduled[0]);engine.cycle()
    assert rows(scheduled)[0]['delivery_state']=='queued' and deliveries(scheduled)==[]
    at(scheduled,'2026-12-08T08:01:00');engine.cycle()
    assert rows(scheduled)[0]['delivery_state']=='cancelled' and rows(scheduled)[0]['reason']=='quiet_hours'
    at(scheduled,'2026-12-08T08:05:00');engine.cycle()
    assert deliveries(scheduled)==[]


def test_dns_completion_after_cutoff_never_writes_request(scheduled,monkeypatch):
    _,hook,body=configure(scheduled)
    at(scheduled,'2026-12-08T10:59:59')
    with receiver(scheduled,[]) as (url,received):
        point_receiver(scheduled,hook,body,url);manual(scheduled)

        async def run():
            loop=asyncio.get_running_loop()
            original=loop.getaddrinfo
            async def delayed(*args,**kwargs):
                result=await original(*args,**kwargs)
                at(scheduled,'2026-12-08T11:00:00')
                return result
            monkeypatch.setattr(loop,'getaddrinfo',delayed)
            return await WebhookDispatcher(scheduled[0]).cycle()

        assert asyncio.run(run())==0
        assert received==[] and deliveries(scheduled)==[]
        assert rows(scheduled)[0]['delivery_state']=='expired'


@pytest.mark.parametrize('checkpoint', ['dns', 'tls'])
@pytest.mark.parametrize('change', ['rotate_reopen', 'member_delete', 'orphan_run',
                                  'ingest_target', 'ingest_sign', 'ingest_rotate',
                                  'ingest_delete', 'ingest_disable', 'ingest_events'])
def test_selected_delivery_rechecks_live_authorization(scheduled, monkeypatch, tmp_path, change, checkpoint):
    from health_server import mac_webhooks

    env = scheduled
    if change == 'member_delete':
        member = make_member(env[2], env[3])
        env = (*env[:6], member)
        env[0].config = replace(env[0].config, memory_root=str(tmp_path / 'memory'))
    if change.startswith('ingest_'):
        body = dict(member_id=env[6], label='Synthetic ingestion', target_url='https://receiver.example.test/hook',
                    sign=True, event_types=['daily_sync_updated', 'sleep_ingested'], debounce_sec=1)
        response = env[2].post('/local/v2/webhooks', headers=env[3], json=body)
        assert response.status_code == 201
        hook = response.json()
        with env[0].transaction() as db:
            mac_webhooks.accumulate_webhooks(db, env[6], IngestResult(
                batch_id=uid(), server_time='2026-12-08T08:00:00Z', affected_dates=['2026-12-08'],
                dates_by_metric={'sleep:core': ('2026-12-08',)}), env[5][0])
        env[5][0] += 1
    else:
        _, hook, body = configure(env)
        assert manual(env).status_code == 202
    env[0].config = replace(env[0].config, webhook_allowed_origins=('https://receiver.example.test',))
    dispatcher = WebhookDispatcher(env[0])
    selected, _ = dispatcher.next_delivery()
    assert selected is not None and dispatcher.authorize_send(selected) is True

    def revoke():
        if change == 'member_delete':
            result = env[2].post(f'/local/v2/members/{env[6]}/delete', headers=env[3], json={'confirm_slug': 'other'})
            assert result.status_code == 204, result.text
        elif change == 'orphan_run':
            with env[0].transaction() as db:
                db.execute('DELETE FROM member_agent_schedule_runs WHERE event_id=?', (selected[0],))
        elif change == 'ingest_delete':
            result = env[2].post(f"/local/v2/webhooks/{hook['webhook_id']}/delete", headers=env[3], json={})
            assert result.status_code == 204
        else:
            edit = {'rotate_reopen': {'rotate_secret': True}, 'ingest_rotate': {'rotate_secret': True},
                    'ingest_target': {'target_url': 'https://new.example.test/hook'}, 'ingest_sign': {'sign': False},
                    'ingest_disable': {'enabled': False}, 'ingest_events': {'event_types': ['sleep_ingested']}}[change]
            result = env[2].post('/local/v2/webhooks', headers=env[3], json=body | {'webhook_id': hook['webhook_id']} | edit)
            assert result.status_code == 200, result.text
            if change == 'rotate_reopen':
                reopened = manual(env)
                assert reopened.status_code == 202 and reopened.json()['event_id'] != selected[0]
    written, authorized = [], []
    authorize = dispatcher.authorize_send

    def check(snapshot, commit=None):
        result = authorize(snapshot, commit)
        authorized.append(result)
        return result

    class Writer:
        def write(self, raw):
            written.append(raw)

        def close(self):
            pass

    async def run():
        async def resolve(*args, **kwargs):
            if checkpoint == 'dns':
                revoke()
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', 443))]

        async def connect(*args, **kwargs):
            if checkpoint == 'tls':
                revoke()
            return asyncio.StreamReader(), Writer()

        monkeypatch.setattr(asyncio.get_running_loop(), 'getaddrinfo', resolve)
        monkeypatch.setattr(mac_webhooks.asyncio, 'open_connection', connect)
        return await dispatcher.cycle()

    # Pin the already selected snapshot, then mutate during DNS or TLS awaits.
    monkeypatch.setattr(dispatcher, 'next_delivery', lambda: (selected, 0))
    monkeypatch.setattr(dispatcher, 'authorize_send', check)
    assert asyncio.run(run()) == 0
    assert authorized == ([False] if checkpoint == 'dns' else [True, False])
    assert written == []
    assert authorize(selected) is False and authorize(selected) is False
    if change == 'ingest_events':
        # Filtering retains a different, currently allowed body under the same ID.
        replacement, _ = WebhookDispatcher(env[0]).next_delivery()
        assert replacement[0] == selected[0] and replacement[3] != selected[3]
        assert authorize(replacement) is True


@pytest.mark.parametrize('column', ['target_url', 'secret_hmac_b64', 'body', 'attempts'])
def test_selected_snapshot_must_match_live_delivery(scheduled, column):
    configure(scheduled)
    manual(scheduled)
    dispatcher = WebhookDispatcher(scheduled[0])
    selected, _ = dispatcher.next_delivery()
    with scheduled[0].transaction() as db:
        if column in ('target_url', 'secret_hmac_b64'):
            value = 'https://new.example.test/hook' if column == 'target_url' else b64(b'x' * 32)
            db.execute(f'UPDATE member_webhooks SET {column}=? WHERE webhook_id=?', (value, selected[1]))
        elif column == 'body':
            body = json.loads(selected[3]) | {'created_at': '2026-12-08T08:00:01Z'}
            db.execute('UPDATE member_webhook_deliveries SET body=? WHERE event_id=?', (canonical(body), selected[0]))
        else:
            db.execute('UPDATE member_webhook_deliveries SET attempts=1 WHERE event_id=?', (selected[0],))
    assert dispatcher.authorize_send(selected) is False


def test_final_send_holds_owner_lock_until_write_before_concurrent_rotation(scheduled, monkeypatch):
    from health_server import mac_webhooks

    warehouse, _, client, admin, _, times, _ = scheduled
    _, hook, body = configure(scheduled)
    assert manual(scheduled).status_code == 202
    warehouse.config = replace(warehouse.config, webhook_allowed_origins=('https://receiver.example.test',))
    dispatcher = WebhookDispatcher(warehouse)
    selected, _ = dispatcher.next_delivery()
    events, written, rotations = [], [], []
    revoking, attempted = threading.Event(), threading.Event()
    transaction = warehouse.transaction

    @contextmanager
    def observed_transaction(*args, **kwargs):
        if revoking.is_set():
            attempted.set()
        with transaction(*args, **kwargs) as db:
            yield db

    monkeypatch.setattr(warehouse, 'transaction', observed_transaction)

    def rotate():
        revoking.set()
        response = client.post('/local/v2/webhooks', headers=admin,
                               json=body | {'webhook_id': hook['webhook_id'], 'rotate_secret': True})
        assert response.status_code == 200, response.text
        rotations.append(response.json())
        events.append('revoked')

    with ThreadPoolExecutor(max_workers=1) as pool:
        class Writer:
            def write(self, raw):
                acquired = warehouse.lock.acquire(blocking=False)
                if acquired:
                    warehouse.lock.release()
                assert acquired is False  # Authorization thread still owns the RLock.
                assert warehouse.open_connections == 0  # SQLCipher transaction has closed.
                written.append(raw)
                future = pool.submit(rotate)
                assert attempted.wait(5)  # Real management transaction is competing for the lock.
                assert not future.done() and events == []
                events.append('write')

            async def drain(self):
                pass

            def close(self):
                pass

        async def run():
            async def resolve(*args, **kwargs):
                return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', 443))]

            async def connect(*args, **kwargs):
                times[0] += 7  # Signing must use final authorization time, after connection setup.
                reader = asyncio.StreamReader()
                reader.feed_data(b'HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n')
                reader.feed_eof()
                return reader, Writer()

            monkeypatch.setattr(asyncio.get_running_loop(), 'getaddrinfo', resolve)
            monkeypatch.setattr(mac_webhooks.asyncio, 'open_connection', connect)
            return await dispatcher.cycle()

        monkeypatch.setattr(dispatcher, 'next_delivery', lambda: (selected, 0))
        assert asyncio.run(run()) == 0
    assert events == ['write', 'revoked'] and len(written) == 1
    headers, sent_body = written[0].split(b'\r\n\r\n', 1)
    actual = dict(line.split(b': ', 1) for line in headers.split(b'\r\n')[1:])
    actual = {name.lower(): value for name, value in actual.items()}
    assert sent_body == selected[3]
    for name, value in signing_headers(sent_body, selected[6], times[0]):
        assert actual[name.lower()] == value
    assert rotations[0]['secret_hmac_b64'] != selected[6]
    new_signature = dict(signing_headers(sent_body, rotations[0]['secret_hmac_b64'], times[0]))[b'webhook-signature']
    assert actual[b'webhook-signature'] != new_signature


@pytest.mark.parametrize('change', ['rotate_reopen', 'member_delete'])
def test_management_before_final_send_lock_prevents_bytes_and_preserves_reopen(scheduled, monkeypatch, tmp_path, change):
    from health_server import mac_webhooks

    env = scheduled
    if change == 'member_delete':
        env = (*env[:6], make_member(env[2], env[3]))
        env[0].config = replace(env[0].config, memory_root=str(tmp_path / 'memory'))
    _, hook, body = configure(env)
    assert manual(env).status_code == 202
    env[0].config = replace(env[0].config, webhook_allowed_origins=('https://receiver.example.test',))
    dispatcher = WebhookDispatcher(env[0])
    selected, _ = dispatcher.next_delivery()
    authorize = dispatcher.authorize_send
    connected, written, replacement, checks = [], [], [], []

    def check(snapshot, commit=None):
        if commit is not None:
            assert connected == [True]  # open_connection has returned; final lock is not acquired yet.
            if change == 'rotate_reopen':
                response = env[2].post('/local/v2/webhooks', headers=env[3],
                                      json=body | {'webhook_id': hook['webhook_id'], 'rotate_secret': True})
                assert response.status_code == 200, response.text
                reopened = manual(env)
                assert reopened.status_code == 202 and reopened.json()['event_id'] != selected[0]
                replacement.append((rows(env), deliveries(env)))
            else:
                response = env[2].post(f'/local/v2/members/{env[6]}/delete', headers=env[3], json={'confirm_slug': 'other'})
                assert response.status_code == 204, response.text
        result = authorize(snapshot, commit)
        checks.append(result)
        return result

    class Writer:
        def write(self, raw):
            written.append(raw)

        def close(self):
            pass

    async def run():
        async def resolve(*args, **kwargs):
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', 443))]

        async def connect(*args, **kwargs):
            connected.append(True)
            return asyncio.StreamReader(), Writer()

        monkeypatch.setattr(asyncio.get_running_loop(), 'getaddrinfo', resolve)
        monkeypatch.setattr(mac_webhooks.asyncio, 'open_connection', connect)
        return await dispatcher.cycle()

    monkeypatch.setattr(dispatcher, 'next_delivery', lambda: (selected, 0))
    monkeypatch.setattr(dispatcher, 'authorize_send', check)
    assert asyncio.run(run()) == 0
    assert checks == [True, False] and written == []
    assert authorize(selected) is False
    if change == 'rotate_reopen':
        assert (rows(env), deliveries(env)) == replacement[0]
        current, _ = WebhookDispatcher(env[0]).next_delivery()
        assert current[0] != selected[0] and authorize(current) is True
    else:
        assert rows(env) == [] and deliveries(env) == []


@pytest.mark.parametrize('abort', ['cancel', 'write_error'])
def test_final_send_cancellation_or_write_error_releases_waiting_thread(scheduled, monkeypatch, abort):
    from health_server import mac_webhooks

    configure(scheduled)
    assert manual(scheduled).status_code == 202
    scheduled[0].config = replace(scheduled[0].config, webhook_allowed_origins=('https://receiver.example.test',))
    dispatcher = WebhookDispatcher(scheduled[0])
    building, release = threading.Event(), threading.Event()
    build = mac_webhooks.build_request
    written = []

    def blocked_build(*args):
        building.set()
        assert release.wait(5)
        return build(*args)

    if abort == 'cancel':
        monkeypatch.setattr(mac_webhooks, 'build_request', blocked_build)

    async def run():
        closed = asyncio.Event()

        class Writer:
            def write(self, raw):
                written.append(raw)
                raise OSError('synthetic transport failure')

            def close(self):
                closed.set()

        async def resolve(*args, **kwargs):
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', 443))]

        async def connect(*args, **kwargs):
            return asyncio.StreamReader(), Writer()

        monkeypatch.setattr(asyncio.get_running_loop(), 'getaddrinfo', resolve)
        monkeypatch.setattr(mac_webhooks.asyncio, 'open_connection', connect)
        task = asyncio.create_task(dispatcher.cycle())
        if abort == 'cancel':
            try:
                assert await asyncio.to_thread(building.wait, 5)
                task.cancel()
                await asyncio.wait_for(closed.wait(), 5)
            finally:
                release.set()
            with pytest.raises(asyncio.CancelledError):
                await asyncio.wait_for(task, 5)
        else:
            assert await asyncio.wait_for(task, 5) == 0
        assert closed.is_set()

    asyncio.run(run())
    assert len(written) == (0 if abort == 'cancel' else 1)
    assert scheduled[0].open_connections == 0
    with scheduled[0].transaction() as db:
        assert db.execute('SELECT attempts FROM member_webhook_deliveries').fetchone()[0] == (0 if abort == 'cancel' else 1)


@pytest.mark.parametrize('stage', ['candidate', 'frozen', 'retry'])
@pytest.mark.parametrize('quiet_end', ['02:20', '03:30'])
def test_dst_gap_empty_quiet_window_and_nonempty_control(scheduled, stage, quiet_end):
    at(scheduled, '2027-03-14T01:59:00', 'America/New_York')
    _, hook, _ = configure(scheduled, morning_start_local='01:00', morning_end_local='04:00',
                           morning_late_cutoff_local='04:15', quiet_start_local='02:10', quiet_end_local=quiet_end)
    data(scheduled, sleep=True, recovery=True)
    engine, dispatcher = ScheduleEngine(scheduled[0]), WebhookDispatcher(scheduled[0])
    if stage == 'candidate':
        engine.cycle()
        assert rows(scheduled)[0]['delivery_state'] == 'queued' and deliveries(scheduled) == []
    else:
        if stage == 'retry':
            # Two real retry attempts: 01:58 -> 01:59, then 01:59 -> 03:04 across the gap.
            at(scheduled, '2027-03-14T01:58:00', 'America/New_York')
        response = manual(scheduled)
        assert response.status_code == 202
        event = response.json()['event_id']
        if stage == 'retry':
            dispatcher.finish(event, hook['webhook_id'], scheduled[6], 0, 503, False)
            at(scheduled, '2027-03-14T01:59:00', 'America/New_York')
            selected, _ = dispatcher.next_delivery()
            assert selected[0] == event and selected[4] == 1
            dispatcher.finish(event, hook['webhook_id'], scheduled[6], 1, 503, False)
            if quiet_end == '02:20':
                with scheduled[0].read_snapshot() as db:
                    attempts, due = db.execute('SELECT attempts,due_at FROM member_webhook_deliveries').fetchone()
                assert attempts == 2
                assert datetime.fromtimestamp(due, ZoneInfo('America/New_York')).isoformat() == '2027-03-14T03:04:00-04:00'
    empty = quiet_end == '02:20'
    at(scheduled, '2027-03-14T03:02:00' if empty else '2027-03-14T03:35:00', 'America/New_York')
    assert preview(scheduled)['data_readiness']['in_quiet_hours'] is False
    if stage == 'candidate':
        engine.cycle()
    elif stage == 'frozen':
        selected, _ = dispatcher.next_delivery()
        assert (selected is not None) is empty
        if empty:
            assert dispatcher.authorize_send(selected) is True
    else:
        engine.cycle()
        if empty:
            at(scheduled, '2027-03-14T03:04:00', 'America/New_York')
    if empty:
        selected, _ = dispatcher.next_delivery()
        assert selected is not None and dispatcher.authorize_send(selected) is True
        assert rows(scheduled)[0]['delivery_state'] == 'queued'
        assert rows(scheduled)[0]['reason'] != 'quiet_hours' and deliveries(scheduled)
    else:
        assert rows(scheduled)[0]['delivery_state'] == 'cancelled'
        assert rows(scheduled)[0]['reason'] == 'quiet_hours' and deliveries(scheduled) == []


def test_preview_crossed_quiet_matches_cycle_for_morning_and_merged_weekly(scheduled):
    at(scheduled, '2026-12-07T08:00:00')
    configure(scheduled, quiet_start_local='08:01', quiet_end_local='08:02')
    data(scheduled, sleep=True, recovery=True)
    data(scheduled, activity=True, day='2026-12-06')
    engine = ScheduleEngine(scheduled[0])
    engine.cycle()
    before = rows(scheduled)
    assert before[0]['delivery_state'] == 'queued' and deliveries(scheduled) == []
    at(scheduled, '2026-12-07T08:03:00')
    for slot in ('morning_outlook', 'weekly_review'):
        result = preview(scheduled, slot)
        assert result['would_trigger'] is False and result['reason'] == 'quiet_hours'
        assert result['planned_event_types'] == []
        assert result['data_readiness']['in_quiet_hours'] is False
    assert rows(scheduled) == before  # Both preview paths remain read-only.
    engine.cycle()
    assert all(r['delivery_state'] == 'cancelled' and r['reason'] == 'quiet_hours' for r in rows(scheduled))
    assert deliveries(scheduled) == []


@pytest.mark.parametrize('segmented', [True, False], ids=['headers_then_body', 'combined_buffer'])
def test_oversized_content_length_stops_before_reading_body_limit(scheduled, monkeypatch, segmented):
    from health_server import mac_webhooks

    config = replace(scheduled[0].config, webhook_allowed_origins=('http://127.0.0.1:19876',))
    target = mac_webhooks.parse_target(config, 'http://127.0.0.1:19876/hook')
    header = b'HTTP/1.1 200 OK\r\nContent-Length: 4097\r\n\r\n'
    body = b'{"status":"ignored"}'
    body += b' ' * (4097 - len(body))
    chunks = [header, body] if segmented else [header + body]
    counts = {'body': 0, 'wire': 0, 'reads': 0}

    class Reader:
        async def read(self, size):
            counts['reads'] += 1
            if not chunks:
                return b''
            chunk = chunks[0][:size]
            chunks[0] = chunks[0][size:]
            if not chunks[0]:
                chunks.pop(0)
            counts['wire'] += len(chunk)
            counts['body'] = max(0, counts['wire'] - len(header))
            return chunk

    class Writer:
        def write(self, raw):
            pass

        async def drain(self):
            pass

        def close(self):
            pass

    async def run():
        async def resolve(*args, **kwargs):
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', 19876))]

        async def connect(*args, **kwargs):
            return Reader(), Writer()

        monkeypatch.setattr(asyncio.get_running_loop(), 'getaddrinfo', resolve)
        monkeypatch.setattr(mac_webhooks.asyncio, 'open_connection', connect)
        return await mac_webhooks.post(config, target, b'{}', None)

    assert asyncio.run(run()) == (200, False)
    assert counts['reads'] == 1
    assert counts['body'] == 0 if segmented else 0 < counts['body'] < 4096


def test_monday_evening_after_missed_morning_never_merges_weekly(scheduled):
    configure(scheduled)
    at(scheduled, '2026-12-07T22:05:00')
    data(scheduled, activity=True)
    data(scheduled, activity=True, day='2026-12-06')
    result = preview(scheduled, 'evening_review')
    assert result['would_trigger'] is True
    assert result['planned_event_types'] == ['evening_review_due']
    ScheduleEngine(scheduled[0]).cycle()
    assert deliveries(scheduled)[0][1]['event_types'] == ['evening_review_due']
    by_slot = {r['schedule_slot']: r for r in rows(scheduled)}
    assert by_slot['weekly_review']['delivery_state'] == 'missed_window'
    assert by_slot['weekly_review']['event_id'] != by_slot['evening_review']['event_id']


@pytest.mark.parametrize('stage', ['candidate', 'frozen_guard', 'frozen_evaluate'])
@pytest.mark.parametrize('direction', ['forward', 'backward'])
def test_timezone_change_expires_other_local_day_without_rewriting_snapshot(scheduled, stage, direction):
    configure(scheduled, quiet_start_local='01:00', quiet_end_local='01:05')
    if direction == 'forward':
        at(scheduled, '2026-12-07T21:35:00')
        data(scheduled, activity=True)
        slot, zone = 'evening_review', 'Asia/Shanghai'
    else:
        at(scheduled, '2026-12-08T08:00:00')
        data(scheduled, sleep=True, recovery=True)
        slot, zone = 'morning_outlook', 'Pacific/Honolulu'
    engine = ScheduleEngine(scheduled[0])
    engine.cycle()
    if stage != 'candidate':
        scheduled[5][0] += 120
        engine.cycle()
        assert deliveries(scheduled)
    before = next(r for r in rows(scheduled) if r['schedule_slot'] == slot)
    config = replace(scheduled[0].config, timezone=zone)
    restarted = MacWarehouse(config, scheduled[0].keys, clock=scheduled[0].clock)
    if stage == 'frozen_guard':
        assert WebhookDispatcher(restarted).next_delivery()[0] is None
    else:
        ScheduleEngine(restarted).cycle()
    after = next(r for r in rows(scheduled) if r['event_id'] == before['event_id'])
    assert after['delivery_state'] == 'expired' and after['reason'] == 'window_expired'
    assert (after['local_date'], after['timezone'], after['created_at']) == (
        before['local_date'], 'UTC', before['created_at'])
    assert all(event != before['event_id'] for event, _ in deliveries(scheduled))


@pytest.mark.parametrize('stage', ['candidate', 'frozen_guard', 'frozen_evaluate'])
def test_pause_across_entire_quiet_period_cancels_old_work_but_allows_new_qualification(scheduled, stage):
    configure(scheduled, quiet_start_local='08:01', quiet_end_local='08:02')
    data(scheduled, sleep=True, recovery=True)
    engine = ScheduleEngine(scheduled[0])
    if stage == 'candidate':
        engine.cycle()
    else:
        assert manual(scheduled).status_code == 202
        assert deliveries(scheduled)
    at(scheduled, '2026-12-08T08:03:00')
    if stage == 'frozen_guard':
        assert WebhookDispatcher(scheduled[0]).next_delivery()[0] is None
    else:
        engine.cycle()
    assert rows(scheduled)[0]['delivery_state'] == 'cancelled'
    assert rows(scheduled)[0]['reason'] == 'quiet_hours' and deliveries(scheduled) == []
    member = make_member(scheduled[2], scheduled[3])
    fresh = (*scheduled[:6], member)
    configure(fresh, quiet_start_local='08:01', quiet_end_local='08:02')
    data(fresh, sleep=True, recovery=True)
    engine.cycle()
    with fresh[0].read_snapshot() as db:
        assert db.execute('SELECT eligible_at FROM member_agent_schedule_runs WHERE member_id=?', (member,)).fetchone()[0] == '2026-12-08T08:05:00Z'
    at(scheduled, '2026-12-08T08:05:00')
    engine.cycle()
    delivery, _ = WebhookDispatcher(scheduled[0]).next_delivery()
    assert delivery[2] == member
    assert WebhookDispatcher(scheduled[0]).authorize_send(delivery) is True


def test_manual_reopen_after_quiet_uses_new_creation_anchor(scheduled):
    configure(scheduled, quiet_start_local='08:01', quiet_end_local='08:02')
    old = manual(scheduled).json()['event_id']
    at(scheduled, '2026-12-08T08:03:00')
    ScheduleEngine(scheduled[0]).cycle()
    response = manual(scheduled)
    assert response.status_code == 202 and response.json()['event_id'] != old
    assert rows(scheduled)[0]['created_at'] == '2026-12-08T08:03:00Z'
    dispatcher = WebhookDispatcher(scheduled[0])
    selected, _ = dispatcher.next_delivery()
    assert selected is not None and dispatcher.authorize_send(selected) is True


def test_weekly_preview_honors_previously_delivered_independent_slot(scheduled):
    config, hook, _ = configure(scheduled, morning_enabled=False)
    at(scheduled, '2026-12-07T09:00:00')
    response = manual(scheduled, 'weekly_review')
    assert response.status_code == 202
    WebhookDispatcher(scheduled[0]).finish(response.json()['event_id'], hook['webhook_id'], scheduled[6], 0, 202, False)
    saved = scheduled[2].post(f'/local/v2/members/{scheduled[6]}/agent-schedule', headers=scheduled[3], json=config | {'morning_enabled': True})
    assert saved.status_code == 200
    data(scheduled, sleep=True, recovery=True)
    data(scheduled, activity=True, day='2026-12-06')
    result = preview(scheduled, 'weekly_review')
    assert result['data_readiness']['already_ran_today'] is True
    assert result['would_trigger'] is False and result['reason'] == 'already_ran_today'
    assert result['planned_event_types'] == []
    assert preview(scheduled)['planned_event_types'] == ['morning_outlook_due']


@pytest.mark.parametrize('framing', ['length', 'chunked', 'eof'])
@pytest.mark.parametrize('length', [4096, 4097])
def test_ignored_body_exact_limit_all_http_framings(scheduled, monkeypatch, framing, length):
    body = b'{"status":"ignored"}'
    body += b' ' * (length - len(body))
    assert in_memory_post(scheduled, monkeypatch, framing, body) == (200, length == 4096)


@pytest.mark.parametrize('constant', [b'NaN', b'Infinity', b'-Infinity'])
def test_nonstandard_json_constant_is_not_receiver_ignored(scheduled, monkeypatch, constant):
    body = b'{"status":"ignored","x":' + constant + b'}'
    assert in_memory_post(scheduled, monkeypatch, 'length', body) == (200, False)


def in_memory_post(env, monkeypatch, framing, body):
    from health_server import mac_webhooks
    config = replace(env[0].config, webhook_allowed_origins=('http://127.0.0.1:19876',))
    target = mac_webhooks.parse_target(config, 'http://127.0.0.1:19876/hook')
    wire = b'HTTP/1.1 200 OK\r\nConnection: close\r\n'
    if framing == 'length':
        wire += f'Content-Length: {len(body)}\r\n\r\n'.encode() + body
    elif framing == 'chunked':
        wire += b'Transfer-Encoding: chunked\r\n\r\n' + f'{len(body):x}\r\n'.encode() + body + b'\r\n0\r\n\r\n'
    else:
        wire += b'\r\n' + body

    class Writer:
        def write(self, raw):
            pass

        async def drain(self):
            pass

        def close(self):
            pass

    async def run():
        async def resolve(*args, **kwargs):
            return [(socket.AF_INET, socket.SOCK_STREAM, 6, '', ('127.0.0.1', 19876))]

        async def connect(*args, **kwargs):
            reader = asyncio.StreamReader()
            reader.feed_data(wire)
            reader.feed_eof()
            return reader, Writer()

        monkeypatch.setattr(asyncio.get_running_loop(), 'getaddrinfo', resolve)
        monkeypatch.setattr(mac_webhooks.asyncio, 'open_connection', connect)
        return await mac_webhooks.post(config, target, b'{}', None)

    return asyncio.run(run())


@pytest.mark.parametrize('state', ['failed', 'expired', 'cancelled'])
def test_late_archive_restores_original_business_reason(scheduled, state):
    _, hook, _ = configure(scheduled)
    response = manual(scheduled)
    assert response.status_code == 202
    event = response.json()['event_id']
    if state == 'failed':
        WebhookDispatcher(scheduled[0]).finish(event, hook['webhook_id'], scheduled[6], 0, 400, False)
    elif state == 'expired':
        at(scheduled, '2026-12-08T11:00:00')
        WebhookDispatcher(scheduled[0]).next_delivery()
    else:
        from health_server.mac_schedules import cancel_pending
        with scheduled[0].transaction() as db:
            cancel_pending(db, scheduled[6], scheduled[5][0], 'configuration_changed')
    assert rows(scheduled)[0]['delivery_state'] == state
    _, token = issue(scheduled[2], scheduled[3], scheduled[6])
    body = dict(record_type='daily_brief', record_key='morning_outlook', local_date='2026-12-08',
                title='Synthetic archive', summary_markdown='Synthetic', payload_json={'trigger_event_id': event})
    archived = scheduled[2].post('/agent/v1/records', headers=token, json=body)
    assert archived.status_code == 201, archived.text
    row = rows(scheduled)[0]
    assert row['delivery_state'] == 'archived' and row['reason'] == 'manual_test'
    assert row['record_id'] == archived.json()['record_id']


def test_schedule_value_error_does_not_stop_owner_listener_or_ingestion(scheduled, monkeypatch, caplog):
    from health_server import mac_runtime
    from health_server.mac_family_admin import MacFamilyAdmin
    import logging

    configure(scheduled)
    counts = {'ingest': 0, 'schedule': 0}
    delays = []
    config = replace(scheduled[0].config, port=free_port())
    original_evaluate = ScheduleEngine.evaluate

    def ingest(_self):
        counts['ingest'] += 1
        return 0.01

    def evaluate(self, *args):
        counts['schedule'] += 1
        if counts['schedule'] == 1:
            raise ValueError('synthetic private exception text must not be logged')
        return original_evaluate(self, *args)

    class FastClock:
        def __getattr__(self, name):
            return getattr(asyncio, name)

        async def sleep(self, delay):
            delays.append(delay)
            await asyncio.sleep(min(delay, 0.01))

    monkeypatch.setattr(mac_runtime, 'asyncio', FastClock())
    monkeypatch.setattr(mac_runtime.MacPuller, 'cycle', ingest)
    monkeypatch.setattr(MacFamilyAdmin, 'cycle', lambda self: 0.01)
    monkeypatch.setattr(ScheduleEngine, 'evaluate', evaluate)
    # Retain the fixture's injected clock while opening the real owner database.
    constructor = mac_runtime.MacWarehouse
    monkeypatch.setattr(mac_runtime, 'MacWarehouse', lambda cfg, keys, **kw: constructor(cfg, keys, clock=scheduled[0].clock, **kw))

    async def run():
        owner = asyncio.create_task(mac_runtime.serve(config))
        try:
            async with asyncio.timeout(5):
                while counts['schedule'] < 2 or counts['ingest'] < 2:
                    if owner.done():
                        owner.result()
                    await asyncio.sleep(0.01)
                reader, writer = await asyncio.open_connection('127.0.0.1', config.port)
                writer.write(f'GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{config.port}\r\nConnection: close\r\n\r\n'.encode())
                await writer.drain()
                response = await reader.read()
                writer.close()
                await writer.wait_closed()
                assert response.startswith(b'HTTP/1.1 200')
                assert not owner.done()
        finally:
            owner.cancel()
            with pytest.raises(asyncio.CancelledError):
                await owner

    with caplog.at_level(logging.INFO, logger='health_server.mac_runtime'):
        asyncio.run(run())
    faults = [r for r in caplog.records if r.message == 'mac.background_cycle_failed']
    assert len(faults) == 1 and faults[0].error_type == 'ValueError'
    assert faults[0].component == 'agent_schedule' and faults[0].retry_seconds == 60
    assert 60 in delays and counts['ingest'] >= 2 and counts['schedule'] >= 2
    assert any(r.message == 'mac.background_cycle_recovered' for r in caplog.records)
    assert 'synthetic private exception text' not in caplog.text
