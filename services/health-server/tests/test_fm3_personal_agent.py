"""Exercise FM3 using synthetic data in a real local SQLCipher warehouse."""

import asyncio
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import hmac
from ipaddress import ip_address
import json
import os
from pathlib import Path
from queue import Queue
import socket
import ssl
import subprocess
import sys
import threading
import time

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec

from test_fm1_family_warehouse import attach, config_for, fact_batch, family, uid

from health_server.database import ROOT
from health_server.mac_config import FAMILY_PERSONAL_PROFILE, MacConfig, MacConfigError
from health_server.mac_keys import KeyUnavailable
from health_server.mac_relay import MacPuller
from health_server.mac_runtime import serve
from health_server.mac_store import MacWarehouse
from health_server.mac_webhooks import WebhookDispatcher
from health_server.mcp_server import TOOLS
from health_server.relay_crypto import b64, canonical, seal_batch, unb64
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


API = '/agent/v1/'
DAY = '2026-11-13'
SAMPLE_WINDOW = {'start': DAY + 'T06:00:00Z', 'end': DAY + 'T06:00:01Z'}
RECORD = {'record_type': 'daily_brief', 'local_date': DAY,
          'title': '  Synthetic check  ', 'summary_markdown': 'synthetic record'}
CLI = ROOT / 'packages/openhealth-agent-skill/bin/openhealth-cli'


def run_cli(args, *, env, **options):
    path = os.pathsep.join((str(Path(sys.executable).parent), env.get("PATH", os.defpath)))
    return subprocess.run([sys.executable, str(CLI), *args], env=env | {"PATH": path}, **options)


def make_member(client, admin, slug='other'):
    response = client.post('/local/v2/members', headers=admin, json={'slug': slug, 'display_name': 'Second member'})
    assert response.status_code == 201
    return response.json()['member_id']


def issue(client, admin, member, **options):
    response = client.post('/local/v2/agent-tokens', headers=admin,
                           json={'member_id': member, 'label': 'Synthetic agent', **options})
    assert response.status_code == 201, response.text
    result = response.json()
    return result, {'Authorization': 'Bearer ' + result['token']}


def ingest(warehouse, member, value, *, pair=None, previous=False):
    if pair is None:
        with warehouse.transaction() as db:
            pair = attach(db, warehouse.config, warehouse.keys, member)
    pairing, device = pair
    body = fact_batch(pairing.device_id, value)
    if previous:
        # Move synthetic facts onto the previous day and keep independent keys.
        body = json.loads(json.dumps(body).replace(DAY, '2026-11-12').replace('shared-', 'previous-')
                          .replace('additional-', 'previous-additional-'))
        body['samples'][1]['value'] = 0
    body['workouts'][0].update(total_energy_kcal=100, distance_m=700, avg_heart_rate=90, max_heart_rate=110)
    result = warehouse.accept(seal_batch(body, pairing, device))
    return result, pair


def get(client, headers, path, **params):
    response = client.get(API + path, headers=headers, params=params)
    assert response.status_code == 200, response.text
    return response.json()


def rpc(client, headers, method, params=None, *, identifier=1):
    body = dict(jsonrpc='2.0', method=method)
    if params is not None:
        body['params'] = params
    if identifier is not None:
        body['id'] = identifier
    return client.post(API + 'mcp', headers=headers, json=body)


def test_http_all_routes_isolation_and_permission(family):
    warehouse, _, client, admin, desktop, _ = family
    owner = client.get('/local/v2/members', headers=desktop).json()['items'][0]['member_id']
    other = make_member(client, admin)
    _, owner_auth = issue(client, admin, owner, allow_l3_samples=True)
    issued, other_auth = issue(client, admin, other, allowed_metrics=['steps'], allow_l3_samples=True)
    _, restricted = issue(client, admin, other, scopes=['read:l1', 'records:read'], can_write_records=False)
    _, no_metrics = issue(client, admin, other, allowed_metrics=[])
    assert get(client, other_auth, 'freshness')['state'] == 'empty'
    _, pair = ingest(warehouse, owner, 10)
    ingest(warehouse, owner, 2, pair=pair, previous=True)
    ingest(warehouse, other, 20)

    assert get(client, owner_auth, 'profile')['member_id'] == owner
    profile = get(client, other_auth, 'profile')
    assert profile['member_id'] == other and profile['allowed_metrics'] == ['steps']
    assert profile['timezone'] == warehouse.config.timezone
    assert get(client, other_auth, 'freshness')['latest_local_date'] == DAY
    assert get(client, other_auth, 'freshness')['last_ingested_at'] is not None
    assert get(client, owner_auth, 'brief-context')['date'] != DAY  # fixture clock, not latest data
    brief = get(client, owner_auth, 'brief-context', date=DAY)
    assert brief['yesterday']['metrics'][5]['state'] == 'natural_zero'
    assert brief['yesterday']['metrics'][6]['value'] is None
    assert brief['yesterday']['coverage'] == {'observed_metric_count': 2, 'allowed_metric_count': 13}
    assert brief['baselines'][0]['mean'] == 3 and brief['baselines'][0]['delta'] == 8
    assert brief['baselines'][10]['mean'] == 0
    assert brief['recent_sleep']['asleep_total_minutes'] == 60 and len(brief['recent_workouts']) == 2

    other_context = get(client, other_auth, 'brief-context', date=DAY)
    assert other_context['today']['metrics'] == [
        {'metric_type': 'steps', 'unit': 'count', 'state': 'positive', 'value': 21}]
    assert other_context['baselines'][0]['mean'] is None
    assert get(client, no_metrics, 'brief-context', date=DAY)['today']['metrics'] == []
    limited = get(client, restricted, 'brief-context', date=DAY)
    assert limited['recent_sleep'] is None and limited['recent_workouts'] == []

    assert get(client, other_auth, 'trends/steps')['points'][0]['value'] == 21
    week = get(client, owner_auth, 'trends/steps', **{'from': '2026-11-12', 'to': '2026-11-30'}, grain='week')
    assert [(p['week_id'], p['value']) for p in week['points']] == [
        ('2026-W46', 14), ('2026-W47', None), ('2026-W48', None), ('2026-W49', None)]
    hr = get(client, owner_auth, 'trends/heart_rate_bpm', grain='week')
    assert hr['points'][0]['value'] == 35 and hr['points'][0]['sample_count'] == 2
    assert client.get(API + 'trends/heart_rate_bpm', headers=other_auth).status_code == 403
    assert client.get(API + 'trends/unknown', headers=other_auth).status_code == 400

    sleep = get(client, other_auth, 'sleep')
    assert sleep['attributed_local_date'] == DAY
    assert {key for row in sleep['segments'] for key in row} == {
        'stage', 'start_time_local', 'end_time_local', 'duration_minutes', 'attributed_local_date'}
    workouts = get(client, other_auth, 'workouts')
    assert workouts['limit'] == 30 and len(workouts['items']) == 1
    item = workouts['items'][0]
    assert item['duration_sec'] == 20
    assert set(item).isdisjoint({'row_cursor_id', 'source_name', 'is_deleted'})
    assert all(item[k] is None for k in ('total_energy_kcal', 'distance_m', 'avg_heart_rate_bpm', 'max_heart_rate_bpm'))
    owner_workouts = get(client, owner_auth, 'workouts', limit=1)
    assert owner_workouts['next_cursor']
    assert owner_workouts['items'][0]['avg_heart_rate_bpm'] == 90
    _, second_owner_token = issue(client, admin, owner, allowed_metrics=['steps'])
    for auth in (other_auth, second_owner_token):
        assert client.get(API + 'workouts', headers=auth, params={'cursor': owner_workouts['next_cursor']}).status_code == 400
    assert client.get(API + 'workouts', headers=other_auth, params={'limit': 101}).status_code == 400
    for route in ('sleep', 'workouts'):
        assert client.get(API + route, headers=restricted).status_code == 403

    samples = get(client, other_auth, 'samples/steps', **SAMPLE_WINDOW, limit=1)
    assert samples['truncated'] is True and len(samples['items']) == 1
    assert sorted(row['value'] for row in get(client, other_auth, 'samples/steps', **SAMPLE_WINDOW)['items']) == [1, 20]
    assert get(client, other_auth, 'samples/steps', **(SAMPLE_WINDOW | {'start': DAY + 'T06:00:00.0000001Z'}))['items'] == []
    assert get(client, other_auth, 'samples/steps', **(SAMPLE_WINDOW | {'end': DAY + 'T06:00:00.0000001Z'}))['items']
    for params in (SAMPLE_WINDOW | {'end': '2026-11-14T06:00:00.0000001Z'}, SAMPLE_WINDOW | {'limit': 201},
                   SAMPLE_WINDOW | {'start': DAY + 'T06:00:00+01:00'}):
        assert client.get(API + 'samples/steps', headers=other_auth, params=params).status_code == 400
    assert client.get(API + 'samples/steps', headers=restricted, params=SAMPLE_WINDOW).status_code == 403
    assert client.get(API + 'samples/heart_rate_bpm', headers=other_auth, params=SAMPLE_WINDOW).status_code == 403

    for name in ('member_id', 'device_id', 'warehouse_id'):
        assert client.get(API + 'profile', headers=other_auth, params={name: owner}).status_code == 400
        assert client.post(API + 'records', headers=other_auth, json=RECORD | {name: owner}).status_code == 400
    assert client.get(API + 'sleep?date=2026-11-13&date=2026-11-13', headers=other_auth).status_code == 400
    assert client.get(API + 'profile', headers=other_auth | {'Host': 'unapproved.test'}).status_code == 403
    assert client.get(API + 'profile', headers=other_auth | {'Origin': 'null'}).status_code == 403
    assert client.get(API + 'profile', headers=desktop).status_code == 401
    assert client.get('/local/v2/records', headers=other_auth).status_code == 401
    assert client.get(API + 'profile', headers=[*other_auth.items(), ('Host', '127.0.0.1'),
                                                ('Host', 'localhost')]).status_code == 403
    assert client.post(API + 'records', headers=restricted, json=RECORD).status_code == 403
    assert client.post('/local/v2/agent-tokens/' + issued['token_id'] + '/revoke', headers=admin, json={}).status_code == 204
    assert client.get(API + 'records', headers=other_auth).status_code == 401


def test_records_idempotent_projection_and_audit(family):
    warehouse, _, client, admin, desktop, times = family
    owner = client.get('/local/v2/members', headers=desktop).json()['items'][0]['member_id']
    member = make_member(client, admin)
    issued, token = issue(client, admin, member)
    _, other_token = issue(client, admin, owner)
    _, same_member_token = issue(client, admin, member)
    ingest(warehouse, member, 15)

    def write(body, expected):
        result = client.post(API + 'records', headers=token, json=body)
        assert result.status_code == expected, result.text
        return result.json()

    first = write(RECORD | {'payload_json': {'z': 1.0, 'a': 0}}, 201)
    times[0] += 12
    replay = write(RECORD | {'title': 'Synthetic check', 'payload_json': {'a': -0.0, 'z': 1}}, 200)
    assert first == replay and first['record_key'] == 'default'
    second = write(RECORD | {'summary_markdown': 'updated', 'payload_json': {'z': 1, 'a': 0}}, 200)
    assert second['record_id'] == first['record_id'] and second['created_at'] == first['created_at']
    assert second['updated_at'] > first['updated_at']
    watch = write(RECORD | {'record_type': 'monitoring_record', 'record_key': 'routine.W46'}, 201)
    assert watch['record_id'] != second['record_id']
    assert watch == write(RECORD | {'record_type': 'monitoring_record', 'record_key': 'routine.W46'}, 200)
    for invalid in ({'payload_json': []}, {'payload_json': {'key': 'x' * 32768}},
                    {'summary_markdown': '测' * 5462}, {'record_key': 'bad key'}, {'created_by_token_id': uid()},
                    {'payload_json': {'nested': [{'member_id': member}]}}):
        write(RECORD | invalid, 400)
    duplicate = client.post(API + 'records', headers=token | {'Content-Type': 'application/json'},
                            content='{"title":"a","title":"b"}')
    assert duplicate.status_code == 400
    page = get(client, token, 'records', limit=1)
    assert page['next_cursor'] and page['limit'] == 1
    for invalid in (other_token, same_member_token):
        assert client.get(API + 'records', params={'cursor': page['next_cursor']}, headers=invalid).status_code == 400
    assert get(client, token, 'records', cursor=page['next_cursor'])['prev_cursor']
    assert get(client, other_token, 'records')['items'] == []
    rows = get(client, token, 'records')['items']
    assert rows == client.get('/local/v2/records', params={'member_id': member}, headers=desktop).json()['items']
    assert {x['record_type'] for x in rows} == {'daily_brief', 'monitoring_record'}
    assert {key for row in rows for key in row}.isdisjoint({'member_id', 'created_by_token_id'})

    detail = client.get(f'/local/v2/members/{member}', headers=desktop).json()
    assert detail['member_id'] == member and len(detail['devices']) == 1 and len(detail['agent_tokens']) == 2
    assert set(detail['devices'][0]) == {
        'device_id', 'display_name', 'pairing_epoch', 'status', 'pending_action', 'created_at', 'revoked_at',
    }
    assert detail['devices'][0]['pending_action'] is None
    assert next(t for t in detail['agent_tokens'] if t['token_id'] == issued['token_id'])['last_used_at'] is not None
    assert issued['token'] not in json.dumps(detail) and 'token_sha256' not in json.dumps(detail)
    assert client.get('/local/v2/members/bad', headers=desktop).status_code == 400
    assert client.get('/local/v2/members/' + uid(), headers=desktop).status_code == 404
    assert client.get(f'/local/v2/members/{member}?member_id={owner}', headers=desktop).status_code == 400

    audit = '/local/v2/audit/events'
    events = client.get(audit, params={'member_id': member}, headers=desktop).json()['items']
    assert {'family.members.write', 'family.agent-tokens.write', 'agent.records.400', 'agent.records.201',
            'agent.records.200', 'relay.batch.commit'} <= {row['action'] for row in events}
    assert any(row['actor'] == 'agent-token' for row in events)
    page = client.get(audit, params={'member_id': member, 'limit': 1}, headers=desktop).json()
    assert client.get(audit, params={'member_id': owner, 'cursor': page['next_cursor']}, headers=desktop).status_code == 400
    with warehouse.read_snapshot() as db:
        rows = db.execute("SELECT scope_json,metadata_json FROM audit_log WHERE actor='agent-token'").fetchall()
        assert rows and {row[1] for row in rows} == {'{}'}
        for scope, metadata in rows:
            assert set(json.loads(scope)) <= {'token_id', 'member_id'}
            assert all(value not in scope + metadata for value in (issued['token'], DAY, 'synthetic record'))
        assert db.execute('SELECT count(*) FROM member_webhook_outbox').fetchone()[0] == 0


def test_mcp_tools_same_business_and_single_audit(family):
    warehouse, _, client, admin, desktop, _ = family
    member = make_member(client, admin)
    _, token = issue(client, admin, member, allow_l3_samples=True, allowed_metrics=['steps'])
    ingest(warehouse, member, 25)
    assert client.get(API + 'mcp', headers=token).status_code == 405
    assert rpc(client, {}, 'ping').status_code == 401
    for version in ('2025-11-25', '2025-03-26', '2024-11-05', 'future'):
        initialized = rpc(client, token, 'initialize', {'protocolVersion': version, 'capabilities': {},
                                                         'clientInfo': {'name': 'test', 'version': '1'}})
        expected = '2025-11-25' if version == 'future' else version
        assert initialized.json()['result']['protocolVersion'] == expected
        assert initialized.json()['result']['capabilities'] == {'tools': {}}
    token |= {'MCP-Protocol-Version': '2025-11-25'}
    initialized = rpc(client, token, 'notifications/initialized', identifier=None)
    assert initialized.status_code == 202 and not initialized.content
    assert rpc(client, token, 'ping').json()['result'] == {}
    assert rpc(client, token | {'MCP-Protocol-Version': 'unsupported'}, 'ping').status_code == 400
    tools = rpc(client, token, 'tools/list').json()['result']['tools']
    calls = {
        'get_member_profile': ({}, 'profile'),
        'get_sync_freshness': ({}, 'freshness'),
        'get_daily_brief_context': ({'date': DAY}, 'brief-context'),
        'get_metric_trend': ({'metric_type': 'steps', 'grain': 'week'}, 'trends/steps'),
        'get_sleep_details': ({'date': DAY}, 'sleep'),
        'list_workouts': ({'limit': 3}, 'workouts'),
        'get_metric_samples': (SAMPLE_WINDOW | {'metric_type': 'steps', 'limit': 10}, 'samples/steps'),
        'write_member_record': (RECORD, 'records'),
        'list_member_records': ({'limit': 1}, 'records'),
    }
    assert calls.keys() <= {tool['name'] for tool in tools}
    assert all(tool['inputSchema']['additionalProperties'] is False and '医疗' in tool['description'] for tool in tools)
    for name, (args, path) in calls.items():
        response = rpc(client, token, 'tools/call', {'name': name, 'arguments': args}).json()['result']
        assert response['isError'] is False
        structured = response['structuredContent']
        assert json.loads(response['content'][0]['text']) == structured
        if name == 'write_member_record':
            assert structured == get(client, token, 'records')['items'][0]
        else:
            assert structured == get(client, token, path, **{k: v for k, v in args.items() if k != 'metric_type'})
    forbidden = rpc(client, token, 'tools/call', {'name': 'get_metric_samples',
                    'arguments': SAMPLE_WINDOW | {'metric_type': 'heart_rate_bpm'}}).json()['result']
    assert forbidden == {'isError': True, 'content': [{'type': 'text', 'text': '{"error":"forbidden"}'}]}
    selection = rpc(client, token, 'tools/call', {'name': 'get_member_profile', 'arguments': {'member_id': member}})
    assert selection.status_code == 400 and selection.json()['id'] == 1
    assert rpc(client, token, 'tools/call', {'name': 'list_workouts', 'arguments': {'limit': '3'}}).json()['result']['isError']
    with warehouse.read_snapshot() as db:
        actions = [r[0] for r in db.execute("SELECT action FROM audit_log WHERE actor='agent-token'")]
        assert actions.count('agent.get_member_profile.200') == 1
        assert actions.count('agent.get_member_profile.400') == 1
        assert actions.count('agent.profile.200') == 1  # direct HTTP comparison only
        assert actions.count('agent.write_member_record.201') == 1 and 'agent.records.201' not in actions


def test_agent_fails_closed_when_key_or_audit_is_unavailable(family, monkeypatch):
    warehouse, app, client, admin, desktop, _ = family
    member = make_member(client, admin)
    issued, token = issue(client, admin, member)

    def reject_audit(*args, **kwargs):
        raise OSError()

    with monkeypatch.context() as patch:
        patch.setattr('health_server.mac_agent_api.audit', reject_audit)
        assert client.post(API + 'records', headers=token, json=RECORD).status_code == 503
    assert app.agent.storage_failures == 1
    with warehouse.read_snapshot() as db:
        assert db.execute('SELECT count(*) FROM member_agent_records').fetchone() == (0,)
        assert db.execute('SELECT last_used_at FROM member_agent_tokens WHERE token_id=?',
                          (issued['token_id'],)).fetchone() == (None,)

    with monkeypatch.context() as patch:
        original = warehouse.keys.load

        def locked(purpose, identifier):
            if purpose == 'warehouse':
                raise KeyUnavailable()
            return original(purpose, identifier)

        patch.setattr(warehouse.keys, 'load', locked)
        paused = client.get(API + 'profile', headers=token)
        assert paused.status_code == 503 and paused.json() == {'error': 'local_storage_unavailable'}
    assert app.agent.storage_failures == 2
    assert get(client, token, 'profile')['member_id'] == member


def free_port():
    with socket.create_server(('127.0.0.1', 0)) as listener:
        return listener.getsockname()[1]


def network_get(url, headers=None, *, context=None):
    try:
        with urlopen(Request(url, headers=headers or {}), timeout=2, context=context) as response:
            return response.status, json.loads(response.read())
    except HTTPError as error:
        return error.code, json.loads(error.read())


def tls_chain(tmp_path):
    key = ec.generate_private_key(ec.SECP256R1())
    name = x509.Name([x509.NameAttribute(x509.NameOID.COMMON_NAME, 'Synthetic Agent')])
    now = datetime.now(timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(x509.random_serial_number()).not_valid_before(now - timedelta(minutes=1))
            .not_valid_after(now + timedelta(days=1))
            .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ip_address('127.0.0.1'))]), critical=False)
            .sign(key, hashes.SHA256()))
    certfile, keyfile = tmp_path/'agent.pem', tmp_path/'agent-key.pem'
    certfile.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    keyfile.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                         serialization.NoEncryption()))
    return str(certfile), str(keyfile)


def test_cli_stdio_and_runtime_listener(family, tmp_path, monkeypatch):
    warehouse, _, client, admin, desktop, _ = family
    member = make_member(client, admin)
    token_data, token = issue(client, admin, member, allow_l3_samples=True, allowed_metrics=['steps'])
    ingest(warehouse, member, 14)
    desktop_port, agent_port = free_port(), free_port()
    while agent_port == desktop_port:
        agent_port = free_port()
    cert, key = tls_chain(tmp_path)
    tls = ssl.create_default_context(cafile=cert)
    config = replace(warehouse.config, port=desktop_port, agent_port=agent_port, agent_listen_host='0.0.0.0',
                     agent_allowed_hosts=('127.0.0.1', 'host.docker.internal'),
                     agent_tls_certfile=cert, agent_tls_keyfile=key,
                     agent_allowed_origin='https://agent-browser.test')
    monkeypatch.setattr(MacPuller, 'cycle', lambda _: 30)
    started = Queue()

    def start():
        async def run():
            task = asyncio.create_task(serve(config))
            started.put((asyncio.get_running_loop(), task))
            try:
                await task
            except asyncio.CancelledError:
                pass
            except Exception as error:
                started.put(error)

        asyncio.run(run())

    thread = threading.Thread(target=start)
    thread.start()
    loop, task = started.get(timeout=5)
    base = f'https://127.0.0.1:{agent_port}'
    main = f'http://127.0.0.1:{desktop_port}'
    env = dict(os.environ, OPENHEALTH_ORIGIN=base, OPENHEALTH_AGENT_TOKEN=token['Authorization'][7:], SSL_CERT_FILE=cert)
    try:
        for _ in range(100):
            try:
                if network_get(base + '/healthz', context=tls)[0] == 200:
                    break
            except (URLError, OSError):
                time.sleep(0.04)
        else:
            pytest.fail('native Agent listener did not start')
        assert network_get(base + '/local/v2/members', desktop, context=tls)[0] == 404
        assert network_get(main + API + 'profile', token)[0] == 404
        assert network_get(main + '/local/v2/members', desktop)[0] == 200
        assert network_get(base + API + 'profile', token | {'Host': f'host.docker.internal:{agent_port}',
                                                             'Origin': config.agent_allowed_origin}, context=tls)[0] == 200
        assert network_get(base + API + 'profile', token | {'Origin': 'https://other.test'}, context=tls)[0] == 403
        request = Request(main + '/local/v2/agent-tokens', headers=admin | {'Content-Type': 'application/json'},
                          data=json.dumps({'member_id': member, 'label': 'listener'}).encode())
        with urlopen(request, timeout=2) as response:
            issued = json.loads(response.read())
        assert issued['cli_config']['origin'] == f'https://host.docker.internal:{agent_port}'
        assert issued['mcp_config']['http']['url'] == issued['cli_config']['origin'] + API + 'mcp'
        assert issued['mcp_config']['stdio']['env']['OPENHEALTH_ORIGIN'] == issued['cli_config']['origin']

        commands = [['profile'], ['freshness'], ['brief-context', '--date', DAY], ['trends', 'steps', '--grain', 'week'],
                    ['sleep', '--date', DAY], ['workouts', '--from', DAY, '--to', DAY],
                    ['samples', 'steps', '--start', SAMPLE_WINDOW['start'], '--end', SAMPLE_WINDOW['end']],
                    ['write-record'], ['list-records', '--limit', '1']]
        for args in commands:
            result = run_cli(args, env=env, text=True, capture_output=True, timeout=10,
                                    input=json.dumps(RECORD) if args == ['write-record'] else None)
            assert result.returncode == 0, result.stderr
            assert isinstance(json.loads(result.stdout), dict)
        secret = tmp_path / 'agent.token'
        secret.write_text(env['OPENHEALTH_AGENT_TOKEN'] + '\n')
        secret.chmod(0o600)
        no_env = {k: v for k, v in env.items() if k != 'OPENHEALTH_AGENT_TOKEN'}
        result = run_cli(['--token-file', str(secret), 'profile'], env=no_env,
                                text=True, capture_output=True, timeout=10)
        assert result.returncode == 0 and json.loads(result.stdout)['member_id'] == member
        secret.chmod(0o644)
        result = run_cli(['profile', '--token-file', str(secret)], env=no_env,
                                text=True, capture_output=True, timeout=10)
        assert result.returncode == 2 and not result.stdout
        result = run_cli(['profile', '--token', 'plaintext-marker'], env=env,
                                text=True, capture_output=True, timeout=10)
        assert result.returncode == 2 and 'plaintext-marker' not in result.stderr

        def stdio(frames, **environment):
            result = run_cli(['mcp', '--stdio'], env=env | environment,
                                    input=''.join(json.dumps(r) + '\n' for r in frames), text=True,
                                    capture_output=True, timeout=10)
            assert result.returncode == 0
            return [json.loads(line)['result'] for line in result.stdout.splitlines()], result.stderr

        def frame(identifier, method, **params):
            return dict(jsonrpc='2.0', id=identifier, method=method, params=params)

        control = [frame(1, 'initialize', protocolVersion='2025-11-25'),
                   dict(jsonrpc='2.0', method='notifications/initialized'),
                   frame(2, 'ping'), frame(3, 'tools/list')]
        profile = frame(4, 'tools/call', name='get_member_profile')
        args = ({}, {}, {'date': DAY}, {'metric_type':'steps', 'grain':'week'},
                {'date':DAY}, {'limit':2}, SAMPLE_WINDOW | {'metric_type':'steps'}, RECORD, {'limit':1})
        calls = [frame(i + 4, 'tools/call', name=tool.name, arguments=parameters)
                 for i, (tool, parameters) in enumerate(zip(TOOLS, args))]
        calls.extend([frame(13, 'tools/call', name='get_metric_trend', arguments={'metric_type':'heart_rate_bpm'}),
                      frame(14, 'tools/call', name='get_sleep_details', arguments={'date':'bad'}),
                      frame(15, 'tools/call', name='list_workouts', arguments={'limit':'2'})])

        def actions():
            with warehouse.read_snapshot() as db:
                return [row[0] for row in db.execute("SELECT action FROM audit_log WHERE actor='agent-token' ORDER BY rowid")]

        offset = len(actions())
        responses, stderr = stdio(control + calls)
        assert not stderr
        assert responses[0]['protocolVersion'] == '2025-11-25' and responses[1] == {}
        assert responses[2]['tools'] == [tool.definition() for tool in TOOLS]
        assert responses[3]['structuredContent']['member_id'] == member
        assert all(not result['isError'] for result in responses[3:12])
        for result, error in zip(responses[12:], ('forbidden', 'invalid_request', 'invalid_request')):
            assert result == {'isError':True,'content':[{'type':'text','text':json.dumps({'error':error},separators=(',',':'))}]}
        assert actions()[offset:] == [
            'agent.profile.200','agent.freshness.200','agent.brief-context.200','agent.trends.200',
            'agent.sleep.200','agent.workouts.200','agent.samples.200','agent.records.200','agent.records.200',
            'agent.trends.403','agent.sleep.400',
        ]
        assert client.post(f"/local/v2/agent-tokens/{token_data['token_id']}/revoke", headers=admin, json={}).status_code == 204
        responses, _ = stdio([profile])
        assert responses[0]['isError'] and json.loads(responses[0]['content'][0]['text']) == {'error':'unauthorized'}

        disconnected, stderr = stdio([frame(1, 'initialize', protocolVersion='2024-11-05'), *control[1:], profile],
                                     OPENHEALTH_ORIGIN=f'http://127.0.0.1:{free_port()}')
        assert disconnected[0]['protocolVersion'] == '2024-11-05'
        assert disconnected[1] == {} and len(disconnected[2]['tools']) >= 9
        assert disconnected[3]['isError'] and 'unavailable' in stderr
    finally:
        loop.call_soon_threadsafe(task.cancel)
        thread.join(timeout=15)
        assert not thread.is_alive()
        assert started.empty(), started.get_nowait() if not started.empty() else None


@pytest.mark.parametrize('origin', ['http://host.docker.internal:18789', 'http://192.0.2.1', 'http://127.0.0.2'])
def test_cli_rejects_plaintext_non_loopback_origin(origin):
    env = dict(os.environ, OPENHEALTH_ORIGIN=origin, OPENHEALTH_AGENT_TOKEN=b64(bytes(32)))
    for command in (['profile'], ['mcp', '--stdio']):
        result = run_cli(command, env=env, input='', capture_output=True, text=True, timeout=2)
        assert result.returncode == 2 and not result.stdout and 'invalid origin' in result.stderr


@pytest.mark.parametrize('status,error', [(404,'not_found'), (409,'conflict'), (429,'rate_limited'),
                                          (503,'local_storage_unavailable')])
def test_stdio_http_error_mapping(status,error):
    requests = Queue()

    class AgentStub(BaseHTTPRequestHandler):
        def do_GET(self):
            requests.put(self.path)
            self.send_response(status)
            self.end_headers()
            self.wfile.write(b'{"error":"sensitive upstream detail"}')

        def log_message(self, *_):
            pass

    with ThreadingHTTPServer(('127.0.0.1', 0), AgentStub) as server:
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            env = dict(os.environ, OPENHEALTH_ORIGIN=f'http://127.0.0.1:{server.server_port}',
                       OPENHEALTH_AGENT_TOKEN=b64(bytes(32)))
            frame = dict(jsonrpc='2.0', id=1, method='tools/call', params={'name':'get_member_profile'})
            result = run_cli(['mcp', '--stdio'], env=env, input=json.dumps(frame)+'\n',
                                    capture_output=True, text=True, timeout=5)
            assert result.returncode == 0 and not result.stderr
            reply = json.loads(result.stdout)['result']
            assert reply['isError'] and json.loads(reply['content'][0]['text']) == {'error':error}
            assert requests.get_nowait() == API+'profile' and requests.empty()
        finally:
            server.shutdown()
            worker.join(timeout=5)


def test_stdio_rejects_duplicate_keys_and_non_utf8_before_business():
    requests = Queue()

    class AgentStub(BaseHTTPRequestHandler):
        def do_POST(self):
            requests.put((self.path, json.loads(self.rfile.read(int(self.headers['Content-Length'])))))
            self.send_response(201)
            self.end_headers()
            self.wfile.write(b'{"stored":true}')

        def log_message(self, *_):
            pass

    args = RECORD | {'payload_json': {'nested': [{'value': 0}]}}
    frame = json.dumps(dict(jsonrpc='2.0', id=1, method='tools/call',
                           params=dict(name='write_member_record', arguments=args))).encode()
    rejected = [
        frame.replace(b'"id": 1', b'"id": 0, "id": 1'),
        frame.replace(b'"name":', b'"name": "get_member_profile", "name":'),
        frame.replace(b'"title":', b'"title": "first", "title":'),
        frame.replace(b'"value": 0', b'"value": 1, "value": 0'),
        frame.replace(b'  Synthetic check  ', b'\xff'),
        frame.decode().encode('utf-16le'),
    ]
    with ThreadingHTTPServer(('127.0.0.1', 0), AgentStub) as server:
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            env = dict(os.environ, OPENHEALTH_ORIGIN=f'http://127.0.0.1:{server.server_port}',
                       OPENHEALTH_AGENT_TOKEN=b64(bytes(32)))
            result = run_cli(['mcp', '--stdio'], env=env, input=b'\n'.join([*rejected, frame])+b'\n',
                                    capture_output=True, timeout=5)
            assert result.returncode == 0 and not result.stderr
            replies = [json.loads(line) for line in result.stdout.splitlines()]
            assert replies[:-1] == [
                dict(jsonrpc='2.0',id=None,error={'code':-32700,'message':'Parse error'})
            ] * len(rejected)
            assert replies[-1]['result']['structuredContent'] == {'stored': True}
            assert requests.get_nowait() == (API+'records', args)
            assert requests.empty()
        finally:
            server.shutdown()
            worker.join(timeout=5)


@pytest.mark.parametrize('changes,expected,legacy', [
    ({'target_url':'https://new.example.test/hook'}, None, False),
    ({'sign':True}, None, False),
    ({'enabled':False}, None, False),
    ({'event_types':['sleep_ingested']}, ('sleep_ingested', '2026-11-13'), False),
    ({'event_types':['workout_ingested']}, ('workout_ingested', '2026-11-14'), False),
    ({'event_types':['workout_ingested']}, None, True),
])
def test_webhook_edits_apply_to_pending_and_frozen_retry(family,changes,expected,legacy):
    warehouse, _, client, admin, _, times = family
    member = make_member(client, admin)
    path = '/local/v2/webhooks'
    body = dict(member_id=member, label='hook', target_url='https://old.example.test/hook',
                event_types=['daily_sync_updated','sleep_ingested','workout_ingested'], debounce_sec=2)
    created = client.post(path, headers=admin, json=body)
    assert created.status_code == 201
    hook = created.json()['webhook_id']

    def ingest_mixed_dates():
        with warehouse.transaction() as db:
            pairing, device = attach(db, warehouse.config, warehouse.keys, member)
        batch = fact_batch(pairing.device_id, 10)
        batch['samples'] = []
        batch['sent_at'] = '2026-11-15T08:00:00Z'
        batch['workouts'][0].update(start_time='2026-11-14T06:00:00Z',end_time='2026-11-14T07:00:00Z')
        warehouse.accept(seal_batch(batch,pairing,device))

    ingest_mixed_dates()
    times[0] += 2
    dispatcher = WebhookDispatcher(warehouse)
    snapshot, _ = dispatcher.next_delivery()
    dispatcher.finish(*snapshot[:3], snapshot[4], 500, False)
    assert json.loads(snapshot[3])['affected_dates'] == ['2026-11-13', '2026-11-14']
    ingest_mixed_dates()
    if legacy:
        with warehouse.transaction() as db:
            for table in ('member_webhook_outbox', 'member_webhook_deliveries'):
                db.execute(f'ALTER TABLE {table} DROP COLUMN event_dates_json')
        MacWarehouse(warehouse.config, warehouse.keys)
    assert client.post(path, headers=admin, json=body | {'webhook_id':hook} | changes).status_code == 200
    with warehouse.read_snapshot() as db:
        queued = db.execute('SELECT event_types_json,dates_json,event_dates_json FROM member_webhook_outbox').fetchall()
        frozen = db.execute('SELECT body,attempts,event_dates_json FROM member_webhook_deliveries').fetchall()
        if not expected:
            assert not queued and not frozen
        else:
            event, day = expected
            assert [tuple(map(json.loads, row)) for row in queued] == [([event], [day], {event: [day]})]
            [(raw, attempts, mapping)] = frozen
            frozen_body = json.loads(raw)
            assert frozen_body['event_types'] == [event] and frozen_body['event_type'] == event
            assert frozen_body['affected_dates'] == [day] and json.loads(mapping) == {event: [day]} and attempts == 1


def test_sleep_webhook_tracks_shifted_wake_days_without_changing_receipt_dates(family):
    warehouse, _, client, admin, _, times = family
    member = make_member(client, admin)
    with warehouse.transaction() as db:
        pairing, device = attach(db, warehouse.config, warehouse.keys, member)

    def send(key, start, end, operation='upsert', workout=False):
        batch = fact_batch(pairing.device_id, 10)
        batch.update(samples=[], sent_at='2026-11-14T08:00:00Z', sleep_segments=[
            dict(external_uuid=key, stage='core', start_time=start, end_time=end, operation=operation)])
        if not workout:
            batch['workouts'] = []
        return warehouse.accept(seal_batch(batch, pairing, device))

    sunday, monday = '2026-11-08', '2026-11-09'
    send('morning', monday+'T00:10:00Z', monday+'T07:00:00Z')
    response = client.post('/local/v2/webhooks', headers=admin, json=dict(
        member_id=member, label='hook', target_url='https://example.test/hook', debounce_sec=1,
        event_types=['daily_sync_updated', 'sleep_ingested', 'workout_ingested']))
    assert response.status_code == 201
    dispatcher = WebhookDispatcher(warehouse)

    def verify(commit, raw, affected, workout=False):
        with warehouse.read_snapshot() as db:
            assert json.loads(db.execute('SELECT dates FROM rm3_jobs WHERE commit_id=?', (commit,)).fetchone()[0]) == raw
            event_dates = json.loads(db.execute('SELECT event_dates_json FROM member_webhook_outbox').fetchone()[0])
            assert event_dates['sleep_ingested'] == affected
            assert event_dates['daily_sync_updated'] == sorted(set(affected + raw))
            assert event_dates.get('workout_ingested') == ([DAY] if workout else None)
        times[0] += 2
        snapshot, _ = dispatcher.next_delivery()
        assert json.loads(snapshot[3])['affected_dates'] == sorted(set(affected + raw))
        dispatcher.finish(*snapshot[:3], snapshot[4], 200, False)

    evening = ('evening', sunday+'T23:00:00Z', sunday+'T23:30:00Z')
    verify(send(*evening, workout=True), [sunday, DAY], [sunday, monday], workout=True)
    # A separate nap on Sunday does not change the session that ends on Monday.
    verify(send('nap', sunday+'T13:00:00Z', sunday+'T13:30:00Z'), [sunday], [sunday])
    verify(send(*evening, operation='delete'), [sunday], [sunday, monday])
    # Adding the morning last also moves an existing evening off its original day.
    verify(send('prefix', '2026-11-10T23:00:00Z', '2026-11-10T23:30:00Z'),
           ['2026-11-10'], ['2026-11-10'])
    verify(send('suffix', '2026-11-11T00:10:00Z', '2026-11-11T07:00:00Z'),
           ['2026-11-11'], ['2026-11-10', '2026-11-11'])


def test_webhook_debounce_signature_retry_and_restart(family):
    warehouse, _, _, admin, desktop, times = family
    received = []
    statuses = iter((500, 429, 503, 204, 302))

    class Receiver(BaseHTTPRequestHandler):
        def do_POST(self):
            raw = self.rfile.read(int(self.headers['Content-Length']))
            received.append((raw, self.headers['X-OHA-Webhook-Signature']))
            status = next(statuses)
            self.send_response(status)
            if status == 302:
                self.send_header('Location', f'http://127.0.0.1:{self.server.server_port}/redirected')
            self.end_headers()

        def log_message(self, *args):
            pass

    with ThreadingHTTPServer(('127.0.0.1', 0), Receiver) as server:
        worker = threading.Thread(target=server.serve_forever)
        worker.start()
        try:
            from starlette.testclient import TestClient
            from health_server.mac_api import MacAPI

            origin = f'http://127.0.0.1:{server.server_port}'
            config = replace(warehouse.config, webhook_allowed_origins=(origin,))
            warehouse = MacWarehouse(config, warehouse.keys, clock=lambda: times[0])
            client = TestClient(MacAPI(warehouse, MacPuller(warehouse)), base_url='http://127.0.0.1:18887',
                                client=('127.0.0.1', 12345))
            try:
                member = make_member(client, admin)
                body = dict(member_id=member, label='Synthetic listener', target_url=origin + '/hook', sign=True,
                            debounce_sec=2, event_types=['sleep_ingested', 'daily_sync_updated', 'workout_ingested'])
                hook = client.post('/local/v2/webhooks', headers=admin, json=body)
                assert hook.status_code == 201, hook.text
                hook = hook.json()
                _, pair = ingest(warehouse, member, 10)
                times[0] += 1
                ingest(warehouse, member, 20, previous=True, pair=pair)
                assert asyncio.run(WebhookDispatcher(warehouse).cycle()) == 1
                assert received == []
                times[0] += 1
                first_attempt = times[0]
                assert asyncio.run(WebhookDispatcher(warehouse).cycle()) == 0
                with warehouse.read_snapshot() as db:
                    assert db.execute('SELECT count(*) FROM member_webhook_outbox').fetchone()[0] == 0
                    assert db.execute('SELECT due_at,attempts FROM member_webhook_deliveries').fetchone() == (first_attempt + 60, 1)
                # Reopen both the warehouse and dispatcher to simulate process restart.
                reopened = MacWarehouse(config, warehouse.keys, clock=lambda: times[0])
                dispatcher = WebhookDispatcher(reopened)
                for retry, delay in enumerate((60, 300, 900), start=2):
                    times[0] += delay - 1
                    assert asyncio.run(dispatcher.cycle()) == 1 and len(received) == retry - 1
                    times[0] += 1
                    assert asyncio.run(dispatcher.cycle()) == 0 and len(received) == retry

                raw, signature = received[0]
                assert all(receipt == (raw, signature) for receipt in received)
                event = json.loads(raw)
                assert set(event) == {'protocol', 'event_id', 'member_id', 'event_type', 'event_types',
                                      'affected_dates', 'created_at'}
                assert raw == canonical(event)
                assert event['member_id'] == member and event['event_type'] == 'batch'
                assert event['affected_dates'] == ['2026-11-12', DAY]
                assert event['event_types'] == ['daily_sync_updated', 'sleep_ingested', 'workout_ingested']
                assert signature == 'v1=' + b64(hmac.digest(unb64(hook['secret_hmac_b64'], 32), raw, 'sha256'))
                assert b'Second member' not in raw
                with reopened.read_snapshot() as db:
                    assert db.execute('SELECT count(*) FROM member_webhook_deliveries').fetchone()[0] == 0
                detail = client.get(f'/local/v2/members/{member}', headers=desktop).json()['webhooks'][0]
                assert detail['last_status_code'] == 204 and detail['signed'] is True and detail['enabled'] is True
                assert detail['last_triggered_at'] is not None and 'secret_hmac_b64' not in detail
                assert detail['target_url'] == body['target_url']
                logs = client.get('/local/v2/audit/events', params={'member_id': member}, headers=desktop).json()['items']
                assert [row['action'] for row in logs].count('agent.webhook.retry') == 3
                assert [row['action'] for row in logs].count('agent.webhook.delivered') == 1

                ingest(warehouse, member, 30, pair=pair)
                times[0] += 2
                ingest(warehouse, member, 40, pair=pair)  # next window opens even if sender is delayed
                with reopened.read_snapshot() as db:
                    frozen = json.loads(db.execute('SELECT body FROM member_webhook_deliveries').fetchone()[0])
                    pending = db.execute('SELECT event_id FROM member_webhook_outbox').fetchone()[0]
                    assert frozen['event_id'] != pending
                for flag in (False, True):
                    assert client.post('/local/v2/webhooks', headers=admin,
                                       json=body | {'webhook_id': hook['webhook_id'], 'enabled': flag}).status_code == 200
                with reopened.read_snapshot() as db:
                    assert db.execute('SELECT count(*) FROM member_webhook_outbox').fetchone()[0] == 0
                    assert db.execute('SELECT count(*) FROM member_webhook_deliveries').fetchone()[0] == 0
                assert asyncio.run(dispatcher.cycle()) == 5
                assert len(received) == 4
                ingest(warehouse, member, 50, pair=pair)
                times[0] += 2
                assert asyncio.run(dispatcher.cycle()) == 0
                assert len(received) == 5 and asyncio.run(dispatcher.cycle()) == 5
                detail = client.get(f'/local/v2/members/{member}', headers=desktop).json()['webhooks'][0]
                assert detail['last_status_code'] == 302
                ingest(warehouse, member, 60, pair=pair)
                assert client.post(f"/local/v2/webhooks/{hook['webhook_id']}/delete", headers=admin, json={}).status_code == 204
                assert asyncio.run(dispatcher.cycle()) == 5
            finally:
                client.close()
        finally:
            server.shutdown()
            worker.join(timeout=5)


def test_configuration_and_webhook_target_policy(tmp_path):
    from health_server.mac_family_admin import AdminError, webhook_target
    from health_server.mac_webhooks import RejectedTarget, parse_target

    base, _ = config_for(tmp_path)
    mapping = dict(profile=FAMILY_PERSONAL_PROFILE, synthetic_only=False, root=str(base.root),
                   warehouse_id=base.warehouse_id, key_ids=base.key_ids, consumer_principal_id=base.consumer_principal_id,
                   relay_origin=base.relay_origin, key_provider='file', key_directory=str(base.key_directory),
                   port=base.port, pairings=[])
    assert not MacConfig.from_mapping(mapping).agent_separate
    cert, key = tls_chain(tmp_path)
    cfg = MacConfig.from_mapping(mapping | {
        'timezone': 'America/Los_Angeles', 'agent_port': 19999, 'agent_listen_host': '0.0.0.0',
        'agent_tls_certfile': cert, 'agent_tls_keyfile': key,
        'agent_allowed_hosts': ['127.0.0.1', 'host.docker.internal'],
        'agent_allowed_origin': 'https://agent.test',
        'webhook_allowed_origins': ['http://host.docker.internal:19000', 'http://127.0.0.1:19000',
                                    'http://169.254.169.254', 'http://[fe80::1]',
                                    f'http://localhost:{base.port}', 'http://127.0.0.1:19999'],
    })
    assert cfg.agent_separate and cfg.agent_origin == 'https://host.docker.internal:19999'
    proxy = MacConfig.from_mapping(mapping | {'agent_public_origin': 'https://agent.example.test'})
    assert not proxy.agent_separate and proxy.agent_origin == 'https://agent.example.test'
    for invalid in ({'timezone': 'unknown/Zone'}, {'agent_allowed_hosts': ['*']},
                    {'agent_allowed_origin': 'null'}, {'webhook_allowed_origins': ['http://user@host']},
                    {'agent_port': base.port}, {'agent_port': True},
                    {'agent_listen_host': '0.0.0.0', 'agent_port': 19999},
                    {'agent_listen_host': 'localhost', 'agent_port': 19999},
                    {'agent_tls_certfile': cert, 'agent_port': 19999},
                    {'agent_tls_certfile': 'agent.pem', 'agent_tls_keyfile': key, 'agent_port': 19999},
                    {'agent_tls_certfile': cert, 'agent_tls_keyfile': cert, 'agent_port': 19999},
                    {'agent_public_origin': 'http://agent.example.test'}):
        with pytest.raises(MacConfigError):
            MacConfig.from_mapping(mapping | invalid)
    assert webhook_target('http://127.0.0.1:19000/hook', cfg)
    assert webhook_target('http://host.docker.internal:19000/hook', cfg)
    assert webhook_target('https://example.test/hook', cfg)
    for url in ('http://127.0.0.1:19001/hook', 'http://169.254.169.254', 'http://[fe80::1]',
                f'http://localhost:{base.port}', 'http://127.0.0.1:19999', 'https://user:secret@example.test',
                'https://127.0.0.1.evil.test/@local#foo', 'https://[::ffff:169.254.169.254]'):
        with pytest.raises(AdminError):
            webhook_target(url, cfg)
    with pytest.raises(RejectedTarget):
        parse_target(cfg, 'https://example.test/hook').validate_address(cfg, '192.168.1.2')
