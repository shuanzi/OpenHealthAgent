"""个人与合成 profile 的严格分流，不依赖原生 Keychain 或 SQLCipher。"""
from copy import deepcopy
import json
from pathlib import Path
from types import SimpleNamespace

import pytest

from health_server.mac_config import MacConfig, MacConfigError
from health_server.mac_jobs import deterministic_result
from health_server.mac_keys import NativeKeys, KeyUnavailable
from health_server.relay_config import RelayConfig, RelayConfigError
from health_server.relay_crypto import b64, canonical
from test_personal_relay_setup import prepared, uid
import personal_relay_setup as setup


@pytest.fixture
def mappings(prepared):
    keys, _, _, _, _, final, _, _ = prepared
    setup.finalize_pairing(final, keys_factory=keys.factory)
    return json.loads((final.output_dir/'owner.json').read_bytes()), json.loads((final.output_dir/'relay-config.json').read_bytes())


@pytest.mark.parametrize('mode', ['synthetic', 'results-synthetic', 'results-personal'])
def test_profiles_preserve_defaults_and_explicit_modes(mappings, mode):
    mac, relay = deepcopy(mappings)
    personal = mode == 'results-personal'
    mac.update(profile='relay-mac-'+mode, synthetic_only=not personal)
    relay.update(profile='relay-'+mode, synthetic_only=not personal)
    if mode == 'synthetic':
        mac['key_ids'].pop('result_signing')
        for value in (mac, relay):
            for name in list(value['pairings'][0]):
                if name.startswith('result_'):
                    del value['pairings'][0][name]
    m = MacConfig.from_mapping(mac); r = RelayConfig.from_mapping(relay, Path('/data/queue'))
    assert m.synthetic_only is r.synthetic_only is (not personal)
    assert m.results_enabled is r.results_enabled is (mode != 'synthetic')
    assert MacConfig.__dataclass_fields__['synthetic_only'].default is True
    assert RelayConfig.__dataclass_fields__['synthetic_only'].default is True


@pytest.mark.parametrize('mode', ['synthetic', 'results-synthetic', 'results-personal'])
@pytest.mark.parametrize('flag', [None, 0, 1, 'false', 'true', 'inverted'])
def test_profile_mode_mismatch_always_rejected(mappings, mode, flag):
    mac, relay = deepcopy(mappings)
    if flag == 'inverted':
        flag = mode == 'results-personal'
    mac.update(profile='relay-mac-'+mode, synthetic_only=flag)
    relay.update(profile='relay-'+mode, synthetic_only=flag)
    with pytest.raises(MacConfigError):
        MacConfig.from_mapping(mac)
    with pytest.raises(RelayConfigError):
        RelayConfig.from_mapping(relay, '/data/queue')


@pytest.mark.parametrize('issue', ['key_collision', 'missing_signing', 'v1_pairing', 'multiple_devices',
                                   'container', 'app', 'relative', 'http', 'bad_port', 'wrong_warehouse'])
def test_personal_mac_retains_safety_gates(mappings, issue):
    mac, _ = deepcopy(mappings)
    if issue == 'key_collision':
        mac['key_ids']['worker'] = mac['key_ids']['consumer']
    elif issue == 'missing_signing':
        mac['key_ids'].pop('result_signing')
    elif issue == 'v1_pairing':
        for name in list(mac['pairings'][0]):
            if name.startswith('result_'):
                del mac['pairings'][0][name]
    elif issue == 'multiple_devices':
        mac['pairings'].append(mac['pairings'][0] | {'device_id': uid()})
    elif issue == 'container':
        mac['root'] = '/untrusted/Containers/data'
    elif issue == 'app':
        mac['root'] = '/untrusted/Owner.app/data'
    elif issue == 'relative':
        mac['helper'] = 'helper'
    elif issue == 'http':
        mac['relay_origin'] = 'http://example.com'
    elif issue == 'bad_port':
        mac['port'] = True
    else:
        mac['warehouse_id'] = uid()
    with pytest.raises(MacConfigError):
        MacConfig.from_mapping(mac)


@pytest.mark.parametrize('issue', ['same_hmac', 'missing_consumer', 'bad_role', 'bad_uuid', 'wrong_warehouse', 'duplicate_credential'])
def test_personal_relay_retains_credential_gates(mappings, issue):
    _, relay = deepcopy(mappings)
    if issue == 'same_hmac':
        relay['credentials'][0]['secret'] = relay['credentials'][1]['secret']
    elif issue == 'missing_consumer':
        relay['credentials'].pop()
    elif issue == 'bad_role':
        relay['credentials'][0]['role'] = 'owner'
    elif issue == 'bad_uuid':
        relay['volume_id'] = 'bad'
    elif issue == 'wrong_warehouse':
        relay['credentials'][0]['warehouse_id'] = uid()
    else:
        relay['credentials'].append(relay['credentials'][0])
    with pytest.raises(RelayConfigError):
        RelayConfig.from_mapping(relay, '/data/queue')


@pytest.mark.parametrize('issue', ['v1', 'multiple_devices'])
def test_personal_relay_requires_single_v2_device(mappings, issue):
    _, relay = deepcopy(mappings)
    if issue == 'v1':
        for name in list(relay['pairings'][0]):
            if name.startswith('result_'):
                del relay['pairings'][0][name]
    else:
        relay['pairings'].append(relay['pairings'][0] | {'device_id':uid()})
    with pytest.raises(RelayConfigError):
        RelayConfig.from_mapping(relay, '/data/queue')


def test_deterministic_result_only_changes_message():
    context = {'protocol':'oha-local-context-v1', 'allowed_scope':'summary', 'daily_metrics':[]}
    synthetic = deterministic_result(context); personal = deterministic_result(context, personal=True)
    assert synthetic['message'] == '合成聚合数据处理完成；不提供诊断或治疗建议。'
    assert personal['message'] == '个人聚合数据处理完成；不提供诊断或治疗建议。'
    assert synthetic | {'message':personal['message']} == personal


@pytest.mark.parametrize('scope,mode', [('rm3synthetic', 'synthetic'), ('personal', 'personal')])
def test_native_bridge_scope_uses_pipe_and_never_secret_arguments(scope, mode, monkeypatch):
    keys = NativeKeys.__new__(NativeKeys)
    keys.scope = scope; keys.helper = Path('/test/bridge'); keys.warehouse_id = uid()
    calls = []
    def run(args, **kwargs):
        calls.append((args, kwargs))
        return SimpleNamespace(returncode=0, stdout=canonical({'key':b64(bytes(range(32)))}), stderr=b'')
    monkeypatch.setattr('health_server.mac_keys.subprocess.run', run)
    assert keys.load('consumer', uid()) == bytes(range(32))
    args, kwargs = calls[0]
    assert args == ['/test/bridge', '--'+mode+'-keychain-bridge'] and kwargs['env'] == {}
    request = json.loads(kwargs['input'])
    assert request[mode] is True and ('synthetic' if mode == 'personal' else 'personal') not in request
    assert b64(bytes(range(32))) not in ' '.join(args)


def test_invalid_native_scope_rejected():
    with pytest.raises(KeyUnavailable):
        NativeKeys('/test/bridge', uid(), scope='*')


@pytest.mark.parametrize('reply,stderr', [
    (b'{"created":1}', b''), (b'{"created":true,"extra":false}', b''), (b'{"created":true}', b'diagnostic'),
    (b'{"created":false,"created":true}', b''), (b'{"created":true}\n{"created":true}', b''),
    (b'[]', b''), (b' '*4097, b''), (b'invalid JSON', b''),
])
def test_personal_native_bridge_rejects_invalid_stdout(reply, stderr, monkeypatch):
    keys = NativeKeys.__new__(NativeKeys)
    keys.scope='personal'; keys.helper=Path('/test/bridge'); keys.warehouse_id=uid()
    monkeypatch.setattr('health_server.mac_keys.subprocess.run', lambda *a, **k:SimpleNamespace(returncode=0,stdout=reply,stderr=stderr))
    with pytest.raises(KeyUnavailable):
        keys.create('consumer',uid())


@pytest.mark.parametrize('action', ['load','public','sign_result','delete'])
def test_personal_native_bridge_rejects_extra_stdout_fields(action, monkeypatch):
    keys = NativeKeys.__new__(NativeKeys)
    keys.scope='personal'; keys.helper=Path('/test/bridge'); keys.warehouse_id=uid()
    field={'load':'key','public':'public','sign_result':'signature','delete':'deleted'}[action]
    value=True if action=='delete' else b64(bytes(64 if action=='sign_result' else 32))
    raw=canonical({field:value,'unexpected':True})
    monkeypatch.setattr('health_server.mac_keys.subprocess.run', lambda *a, **k:SimpleNamespace(returncode=0,stdout=raw,stderr=b''))
    with pytest.raises(KeyUnavailable):
        if action=='sign_result':keys.sign_result(uid(),b'payload')
        elif action=='public':keys.public('recipient',uid())
        elif action=='load':keys.load('consumer',uid())
        else:keys.delete('consumer',uid())


@pytest.mark.parametrize('personal', [False, True])
def test_mac_admin_reports_config_mode_and_uses_corresponding_key_scope(mappings, personal, monkeypatch, capsys):
    import health_server.mac_admin as admin
    mac, _ = deepcopy(mappings)
    mac.update(profile='relay-mac-results-personal' if personal else 'relay-mac-results-synthetic', synthetic_only=not personal)
    config = MacConfig.from_mapping(mac)
    monkeypatch.setattr(admin.MacConfig, 'read', lambda _:config)
    calls = []
    def native(helper, warehouse, *, scope):
        calls.append(scope)
        return object()
    monkeypatch.setattr(admin, 'NativeKeys', native)
    monkeypatch.setattr(admin.MacWarehouse, 'initialize', lambda cfg, keys:None)
    monkeypatch.setattr('sys.argv', ['mac_admin', '--config', '/nonsecret/owner.json', 'init'])
    admin.main()
    assert json.loads(capsys.readouterr().out) == {'status':'complete', 'synthetic_only':not personal}
    assert calls == ['personal' if personal else 'rm3synthetic']
