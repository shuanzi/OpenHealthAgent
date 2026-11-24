"""持久队列模式与显式管理标志隔离；不访问云端。"""
from dataclasses import replace
import json
import os

import pytest

from health_server.relay_config import RelayConfig, RelayConfigError, pairing_mapping
from health_server.relay_queue import RelayQueue
from health_server.relay_crypto import b64, canonical, seal_batch
from test_results import new_pairing
from test_queue import uid


def config_mapping(profile):
    warehouse = uid()
    pairing, *_ = new_pairing(warehouse, results=profile != 'relay-synthetic')
    return dict(profile=profile, synthetic_only=profile != 'relay-results-personal', warehouse_id=warehouse,
                volume_id=uid(), pairings=[pairing], credentials=[
                    dict(principal_id=uid(), key_id=uid(), role='upload', warehouse_id=warehouse,
                         device_id=pairing['device_id'], pairing_epoch=pairing['pairing_epoch'],
                         secret=b64(os.urandom(32))),
                    dict(principal_id=uid(), key_id=uid(), role='consumer', warehouse_id=warehouse,
                         secret=b64(os.urandom(32)))])


@pytest.mark.parametrize('profile,version', [('relay-synthetic',1), ('relay-results-synthetic',2), ('relay-results-personal',3)])
def test_queue_identity_persists_exact_mode(tmp_path, profile, version):
    cfg = RelayConfig.from_mapping(config_mapping(profile), tmp_path/'queue')
    RelayQueue.initialize(cfg)
    queue = RelayQueue(cfg)
    with queue.transaction() as db:
        assert db.execute('SELECT version FROM identity').fetchone()[0] == version
    if cfg.results_enabled:
        other = replace(cfg, synthetic_only=not cfg.synthetic_only)
        with pytest.raises(RelayConfigError, match='identity mismatch'):
            RelayQueue(other)
        with queue.transaction() as db:
            assert db.execute('SELECT version FROM identity').fetchone()[0] == version


@pytest.mark.parametrize('profile', ['relay-synthetic', 'relay-results-synthetic', 'relay-results-personal'])
@pytest.mark.parametrize('flag', ['--synthetic', '--personal'])
def test_admin_flag_must_match_configuration_before_mutation(tmp_path, monkeypatch, capsys, profile, flag):
    from health_server import relay_admin
    value = config_mapping(profile)
    root = tmp_path/'queue'
    monkeypatch.setenv('OHA_RELAY_CONFIG', json.dumps(value))
    monkeypatch.setattr('sys.argv', ['relay_admin', flag, '--root', str(root), 'init'])
    if (flag == '--synthetic') != value['synthetic_only']:
        with pytest.raises(RelayConfigError, match='mode mismatch'):
            relay_admin.main()
        assert not root.exists() and not capsys.readouterr().out
    else:
        old = os.umask(0o077)
        try:
            relay_admin.main()
        finally:
            os.umask(old)
        assert json.loads(capsys.readouterr().out) == {'result':'complete', 'synthetic_only':value['synthetic_only']}
        RelayQueue(RelayConfig.from_mapping(value, root))


@pytest.mark.parametrize('flags', [[], ['--synthetic', '--personal']])
def test_admin_requires_exactly_one_mode(flags, monkeypatch):
    from health_server import relay_admin
    monkeypatch.setattr('sys.argv', ['relay_admin', *flags, 'init'])
    with pytest.raises(SystemExit) as error:
        relay_admin.main()
    assert error.value.code == 2


def paired_queue(profile, root):
    value=config_mapping(profile)
    pairing,device,*_=new_pairing(value['warehouse_id'])
    value['pairings']=[pairing]
    value['credentials'][0].update(device_id=pairing['device_id'],pairing_epoch=pairing['pairing_epoch'])
    cfg=RelayConfig.from_mapping(value,root)
    RelayQueue.initialize(cfg)
    return value,cfg,RelayQueue(cfg,clock=lambda:1800000000),device


@pytest.mark.parametrize('profile', ['relay-results-personal','relay-results-synthetic'])
def test_personal_pairing_is_pinned_and_same_pairing_upload_rotation_still_works(tmp_path,profile):
    value,cfg,queue,device=paired_queue(profile,tmp_path/'queue')
    raw=seal_batch({'batch_id':uid(),'device_id':cfg.pairings[0].device_id},cfg.pairings[0],device)
    _,a1=queue.enqueue(cfg.credentials[0],raw)
    other,*_=new_pairing(cfg.warehouse_id)
    other_upload=value['credentials'][0] | {'device_id':other['device_id'],'pairing_epoch':other['pairing_epoch'],
                                         'principal_id':uid(),'key_id':uid(),'secret':b64(os.urandom(32))}
    other_cfg=RelayConfig.from_mapping(value | {'pairings':[other],'credentials':[other_upload,value['credentials'][1]]},cfg.root)
    if profile=='relay-results-personal':
        with pytest.raises(RelayConfigError,match='personal relay volume pairing binding mismatch'):
            RelayQueue(other_cfg)
        with queue.transaction() as db:
            assert db.execute('SELECT count(*) FROM pairings').fetchone()[0]==1
            assert db.execute('SELECT 1 FROM credentials WHERE key_id=?',(other_upload['key_id'],)).fetchone() is None
    else:
        reopened=RelayQueue(other_cfg,clock=lambda:1800000000)
        with reopened.transaction() as db:assert db.execute('SELECT count(*) FROM pairings').fetchone()[0]==2
    renewed=value['credentials'][0] | {'principal_id':uid(),'key_id':uid(),'secret':b64(os.urandom(32))}
    rotated_cfg=RelayConfig.from_mapping(value | {'credentials':[renewed,value['credentials'][1]]},cfg.root)
    rotated=RelayQueue(rotated_cfg,clock=lambda:1800000000)
    assert rotated.claim(rotated_cfg.credentials[1])['envelope_id']==a1['envelope_id']


@pytest.mark.parametrize('change', ['device','epoch','body'])
def test_personal_reopen_rejects_any_pairing_binding_change(tmp_path,change):
    value,cfg,queue,_=paired_queue('relay-results-personal',tmp_path/'queue')
    old=value['pairings'][0]
    changed=dict(old)
    if change=='device':changed['device_id']=uid()
    elif change=='epoch':changed['pairing_epoch']=uid()
    else:
        different,*_=new_pairing(cfg.warehouse_id)
        changed['result_recipient_public']=different['result_recipient_public']
    upload=value['credentials'][0] | {'device_id':changed['device_id'],'pairing_epoch':changed['pairing_epoch']}
    updated=RelayConfig.from_mapping(value | {'pairings':[changed],'credentials':[upload,value['credentials'][1]]},cfg.root)
    with pytest.raises(RelayConfigError,match='personal relay volume pairing binding mismatch'):RelayQueue(updated)
    with queue.transaction() as db:
        assert db.execute('SELECT body FROM pairings').fetchone()[0]==canonical(old)


def test_personal_claim_cannot_take_foreign_envelope_even_if_old_rows_exist(tmp_path):
    value,cfg,queue,device=paired_queue('relay-results-personal',tmp_path/'queue')
    foreign,foreign_device,*_=new_pairing(cfg.warehouse_id)
    foreign_upload=value['credentials'][0] | {'device_id':foreign['device_id'],'pairing_epoch':foreign['pairing_epoch'],
                                             'principal_id':uid(),'key_id':uid(),'secret':b64(os.urandom(32))}
    foreign_cfg=RelayConfig.from_mapping(value | {'pairings':[foreign],'credentials':[foreign_upload,value['credentials'][1]]},cfg.root)
    foreign_credential=foreign_cfg.credentials[0]
    # Simulate rows left by an older process after this queue was already opened.
    with queue.transaction() as db:
        db.execute('INSERT INTO pairings(device_id,epoch,body) VALUES (?,?,?)',
                   (foreign['device_id'],foreign['pairing_epoch'],canonical(pairing_mapping(foreign_cfg.pairings[0]))))
        db.execute('INSERT INTO credentials(principal_id,key_id,binding) VALUES (?,?,?)',
                   (foreign_credential.principal_id,foreign_credential.key_id,canonical(foreign_credential.binding)))
    raw=seal_batch({'batch_id':uid(),'device_id':foreign['device_id']},foreign_cfg.pairings[0],foreign_device)
    queue.enqueue(foreign_credential,raw)
    assert queue.claim(cfg.credentials[1]) is None
    own=seal_batch({'batch_id':uid(),'device_id':cfg.pairings[0].device_id},cfg.pairings[0],device)
    _,a1=queue.enqueue(cfg.credentials[0],own)
    assert queue.claim(cfg.credentials[1])['envelope_id']==a1['envelope_id']
    with pytest.raises(RelayConfigError,match='personal relay volume pairing binding mismatch'):RelayQueue(cfg)
