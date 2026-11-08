from dataclasses import replace
import json
from pathlib import Path
import plistlib
import subprocess
import sys

import pytest

from health_server.mac_config import relay_origin,MacConfigError
from health_server.mac_store import MacWarehouse,MacConflict
from test_store import store,uid


@pytest.mark.parametrize('origin',['http://example.com','https://example.com?','https://example.com#','https://user@example.com',
    'https://example.com/path','https://example.com\n','https://example.com:0','http://127.0.0.2:80'])
def test_unsafe_relay_origin_rejected(origin):
    with pytest.raises(MacConfigError):relay_origin(origin)


def test_existing_root_never_reinitialized_and_wrong_binding_rejected(store):
    cfg,w,keys,_,_,_,_=store
    with pytest.raises(MacConfigError):MacWarehouse.initialize(cfg,keys)
    with pytest.raises(MacConflict):MacWarehouse(replace(cfg,warehouse_id=uid()),keys)
    with w.transaction() as db:assert db.execute('SELECT warehouse_id FROM rm3_identity').fetchone()[0]==cfg.warehouse_id


def test_permission_or_incomplete_initialization_fail_closed(store):
    cfg,w,keys,_,_,_,_=store
    cfg.root.chmod(0o755)
    with pytest.raises(MacConfigError):MacWarehouse(cfg,keys)
    cfg.root.chmod(0o700);marker=cfg.root/'.initializing';marker.touch()
    with pytest.raises(MacConfigError):MacWarehouse(cfg,keys)
    marker.unlink();assert MacWarehouse(cfg,keys).open_connections==0


def test_launch_manifests_use_login_owner_and_native_sandbox_worker(tmp_path):
    root=Path(__file__).resolve().parents[2]
    worker='/synthetic/MacSyntheticWorker.app/Contents/MacOS/MacSyntheticWorker'
    subprocess.run([sys.executable,str(root/'scripts/rm3_launch_agents.py'),'--python',sys.executable,
        '--source',str(root/'services/health-server'),'--owner-config','/synthetic/owner.json',
        '--worker-executable',worker,'--warehouse-id',uid(),'--worker-key-id',uid(),'--port','18787',
        '--output',str(tmp_path/'agents')],check=True)
    for name in ('owner','worker'):
        path=tmp_path/'agents'/f'{name}.plist'
        subprocess.run(['plutil','-lint',str(path)],check=True,capture_output=True)
        value=plistlib.loads(path.read_bytes())
        assert value['LimitLoadToSessionType']=='Aqua' and value['Umask']==0o077
        assert not path.stat().st_mode&0o077
        if name=='worker':
            assert value['ProgramArguments'][:2]==[worker,'--synthetic-worker']
            scope=json.loads(value['ProgramArguments'][2])
            assert set(scope)=={'synthetic','warehouse_id','key_id','origin','once'}
            assert 'EnvironmentVariables' not in value and scope['once'] is False


def test_worker_signing_drops_extra_entitlements_and_implicit_owner_group():
    sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
    from rm3_build_native import native_entitlements
    values={'com.apple.developer.team-identifier':'SYNTHETIC1','com.apple.application-identifier':'SYNTHETIC1.local.synthetic',
        'com.apple.security.application-groups':['SYNTHETIC1.shared'],
        'com.apple.security.temporary-exception.files.absolute-path.read-write':['/']}
    restricted,groups=native_entitlements(values,'worker')
    assert 'com.apple.security.application-groups' not in restricted
    assert 'com.apple.security.temporary-exception.files.absolute-path.read-write' not in restricted
    assert restricted['keychain-access-groups']==[groups['worker']]
    values['com.apple.application-identifier']=groups['owner']
    with pytest.raises(ValueError):native_entitlements(values,'worker')


@pytest.mark.parametrize('location',['/synthetic/Library/Containers/worker/Data/warehouse',
    '/synthetic/Library/Group Containers/shared/warehouse','/synthetic/Worker.app/Contents/warehouse',
    '/synthetic/Library/containers/worker/Data/warehouse','/synthetic/Library/Group containers/shared/warehouse',
    '/synthetic/Worker.APP/Contents/warehouse'])
def test_warehouse_cannot_live_in_worker_accessible_container_or_app(store,location):
    from health_server.mac_config import MacConfig
    from health_server.relay_config import pairing_mapping
    cfg,_,_,_,_,_,_=store
    value=vars(cfg)|{'profile':'relay-mac-synthetic','synthetic_only':True,
        'root':location,'pairings':[pairing_mapping(p) for p in cfg.pairings]}
    with pytest.raises(MacConfigError):MacConfig.from_mapping(value)
