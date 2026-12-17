"""Synthetic Hermes webhook context → stdio MCP → existing schedule transaction."""
import base64
from concurrent.futures import ThreadPoolExecutor
from contextvars import ContextVar
import json
from pathlib import Path
import runpy
import sys
from types import ModuleType

import pytest

from test_fm1_family_warehouse import family, uid
from test_fm3_personal_agent import issue
from test_agent_daily_schedule import scheduled, at, configure, data, rows, ScheduleEngine


PACKAGE = Path(__file__).resolve().parents[3] / 'packages' / 'openhealth-agent-skill'
CLI = runpy.run_path(str(PACKAGE / 'bin/openhealth-cli'))
TOOL = 'mcp__openhealth__write_member_record'
CHAT = ContextVar('chat', default={})


def session(event, route='openhealth-daily'):
    wire = json.dumps(['default', route, event], separators=(',', ':')).encode()
    return dict(HERMES_SESSION_PLATFORM='webhook', HERMES_SESSION_CHAT_NAME='webhook/' + route,
                HERMES_SESSION_CHAT_ID='webhook:v2:' + base64.urlsafe_b64encode(wire).decode().rstrip('='))


@pytest.fixture
def hook(monkeypatch):
    context = ModuleType('gateway.session_context')
    context.bound_session_env = lambda key: CHAT.get().get(key, '')
    monkeypatch.setitem(sys.modules, 'gateway.session_context', context)
    hooks = {}

    class Registry:
        def register_hook(self, name, callback):
            hooks[name] = callback

    runpy.run_path(str(PACKAGE / 'hermes/openhealth-trigger/__init__.py'))['register'](Registry())
    token = CHAT.set({})
    try:
        yield hooks['pre_tool_call']
    finally:
        CHAT.reset(token)


def test_safe_conflict_projection():
    project = CLI['error_projection']
    assert project(409, b'{"error":"schedule_trigger_mismatch","private":"hidden"}') == {
        'error': 'schedule_trigger_mismatch'}
    assert project(409, b'{"error":"other","detail":"hidden"}') == {'error': 'conflict'}
    assert project(409, b'{"error":"schedule_trigger_mismatch","error":"other"}') == {'error': 'conflict'}


def test_context_is_local_to_each_delivery(hook):
    def request(event):
        CHAT.set(session(event))
        for args in ({}, {'payload_json': {}}, {'payload_json': {'trigger_event_id': '@webhook'}},
                     {'payload_json': {'trigger_event_id': uid()}}):
            result = hook(tool_name=TOOL, args=args, session_id='test')
            assert result['action'] == 'modify'
            assert result['args']['payload_json'] == {'trigger_event_id': event}
        assert hook(tool_name='mcp__openhealth__list_member_records', args={}) is None
        assert hook(tool_name='mcp__other__write_member_record', args={}) is None
    with ThreadPoolExecutor(max_workers=4) as pool:
        list(pool.map(request, [uid() for _ in range(16)]))


def test_no_binding_outside_route_and_no_process_fallback(hook, monkeypatch):
    original = {'payload_json': {'trigger_event_id': uid()}}
    for key, value in session(uid()).items():
        monkeypatch.setenv(key, value)
    for context in ({}, session(uid(), 'other'), session(uid()) | {'HERMES_SESSION_PLATFORM': 'weixin'}):
        CHAT.set(context)
        assert hook(tool_name=TOOL, args=original) is None
        assert hook(tool_name=TOOL, args={}) is None
    for context in (session('not-an-id'), session(uid()) | {'HERMES_SESSION_CHAT_ID': 'webhook:v2:broken'},
                    session(uid()) | {'HERMES_SESSION_CHAT_NAME': 'webhook/mismatch'}):
        CHAT.set(context)
        assert hook(tool_name=TOOL, args=original)['action'] == 'block'
    CHAT.set(session(uid()))
    assert hook(tool_name=TOOL, args={'payload_json': 'invalid'})['action'] == 'block'


def test_unbound_placeholder_never_reaches_service():
    payload = dict(record_type='daily_brief', title='test', local_date='2026-12-16',
                   summary_markdown='test', payload_json={'trigger_event_id': '@webhook'})
    res = CLI['call_tool'](None, CLI['BY_NAME']['write_member_record'], payload)
    assert res['isError'] and json.loads(res['content'][0]['text']) == {'error': 'schedule_trigger_unbound'}


def test_monday_dual_archive_and_rejection_through_mcp(scheduled, hook):
    configure(scheduled)
    at(scheduled, '2027-01-04T08:00:00')
    data(scheduled, sleep=True, recovery=True)
    data(scheduled, activity=True, day='2026-12-28')
    engine = ScheduleEngine(scheduled[0])
    engine.cycle()
    scheduled[5][0] += 120
    engine.cycle()
    before = rows(scheduled)
    event = before[0]['event_id']
    CHAT.set(session(event))
    _, headers = issue(scheduled[2], scheduled[3], scheduled[6])

    class Agent:
        def request(self, path, *, body):
            response = scheduled[2].post('/agent/v1/' + path, headers=headers, json=json.loads(body))
            return response.status_code, response.content

    def write(kind, key, **fields):
        args = dict(local_date='2027-01-04', title='Synthetic', summary_markdown='test',
                    record_type=kind, record_key=key, **fields)
        change = hook(tool_name=TOOL, args=args)
        request = dict(jsonrpc='2.0', id=1, method='tools/call',
                       params=dict(name='write_member_record', arguments=args | change['args']))
        return CLI['handle_rpc'](Agent(), request)['result']

    bad = write('monitoring_record', 'weekly_review_2027_W01')
    assert bad['isError'] and json.loads(bad['content'][0]['text']) == {'error': 'schedule_trigger_mismatch'}
    assert rows(scheduled) == before
    with scheduled[0].read_snapshot() as db:
        assert not db.execute('SELECT 1 FROM member_agent_records').fetchone()
    mixed = event[:18] + scheduled[6][18:]
    original = {'trigger_event_id': mixed, 'note': 'preserve'}
    result = write('daily_brief', 'morning_outlook', payload_json=original)
    assert result['structuredContent']['payload_json'] == {'trigger_event_id': event, 'note': 'preserve'}
    assert original['trigger_event_id'] == mixed
    assert write('daily_brief', 'morning_outlook', payload_json=original) == result
    weekly = write('monitoring_record', 'weekly_review_2026_W53')
    assert weekly['structuredContent']['payload_json']['trigger_event_id'] == event
    assert all(r['delivery_state'] == 'archived' and r['record_id'] for r in rows(scheduled))
