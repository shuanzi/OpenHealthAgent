"""Fault-injected evidence checks; no native Keychain success is claimed here."""
import hashlib
import json
from pathlib import Path
import plistlib
from types import SimpleNamespace
import sys

import pytest

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
import rm3_native_pipeline as gate
from rm3_build_native import native_entitlements,native_source_hashes
from health_server.mac_keys import KeyUnavailable


@pytest.fixture
def native(tmp_path,monkeypatch):
    original={'com.apple.developer.team-identifier':'SYNTHETIC1','com.apple.application-identifier':'SYNTHETIC1.local.synthetic'}
    products={};digests={};entitlements={}
    for name,role in [('MacKeychainBridge','owner'),('MacSyntheticWorker','worker'),('MacWorkerBoundaryProbe','worker')]:
        path=tmp_path/(name+'.app')/'Contents'/'MacOS'/name
        path.parent.mkdir(parents=True);path.write_bytes(b'synthetic-test-only')
        products[name]=str(path);digests[name]=hashlib.sha256(path.read_bytes()).hexdigest()
        entitlements[name],groups=native_entitlements(original,role)
    manifest=dict(products=products,executable_sha256=digests,source_sha256=native_source_hashes(),
        owner_group=groups['owner'],worker_group=groups['worker'])
    def command(args,**kwargs):
        if '--display' in args:return SimpleNamespace(returncode=0,stdout=plistlib.dumps(entitlements[Path(args[-1]).name]))
        return SimpleNamespace(returncode=0,stdout=b'')
    monkeypatch.setattr(gate.subprocess,'run',command)
    path=tmp_path/'build.json'
    path.write_text(json.dumps(manifest))
    return SimpleNamespace(native_build=tmp_path),manifest,path


@pytest.mark.parametrize('tamper',['source','binary','owner_group'])
def test_gate_rejects_stale_build_or_wrong_group_before_key_access(native,monkeypatch,tamper):
    args,manifest,path=native
    if tamper=='source':manifest['source_sha256']={}
    elif tamper=='binary':manifest['executable_sha256']['MacSyntheticWorker']='0'*64
    else:manifest['owner_group']='SYNTHETIC1.nonexistent'
    path.write_text(json.dumps(manifest))
    def forbidden(*args):pytest.fail('must reject before native key access')
    monkeypatch.setattr(gate,'NativeKeys',forbidden)
    with pytest.raises(RuntimeError):gate.run(args,{})


def test_cleanup_failure_preserves_initial_status_and_recovery_scope(native,tmp_path,monkeypatch):
    args,_,_=native
    class Refused:
        def __init__(self,*args):pass
        def create(self,*args):raise KeyUnavailable(-25308)
        def delete(self,*args):raise KeyUnavailable(-25308)
    monkeypatch.setattr(gate,'NativeKeys',Refused)
    original=gate.tempfile.mkstemp
    monkeypatch.setattr(gate.tempfile,'mkstemp',lambda **kwargs:original(dir=tmp_path,**kwargs))
    result={}
    with pytest.raises(KeyUnavailable) as error:gate.run(args,result)
    assert error.value.status==-25308 and result['cleanup_pending'] is True
    records=list(tmp_path.glob('oha-rm3-keychain-cleanup-*.json'))
    assert len(records)==1 and not records[0].stat().st_mode&0o077
    data=json.loads(records[0].read_text())
    assert len(data['items'])==5 and set(data)=={'warehouse_id','helper','items'}


def test_failed_gate_overwrites_old_pass_report(tmp_path,monkeypatch):
    report=tmp_path/'report.json';report.write_text('{"status":"PASS"}')
    def fail(args,result):raise KeyUnavailable(-25308)
    monkeypatch.setattr(gate,'run',fail)
    monkeypatch.setattr(sys,'argv',['gate','--native-build',str(tmp_path),'--report',str(report)])
    with pytest.raises(KeyUnavailable):gate.main()
    value=json.loads(report.read_text())
    assert value['status']=='FAIL' and value['keychain_osstatus']==-25308


def test_optimized_python_cannot_issue_native_pass(tmp_path):
    import subprocess
    report=tmp_path/'report.json'
    result=subprocess.run([sys.executable,'-O',str(Path(gate.__file__)),'--native-build',str(tmp_path),'--report',str(report)],capture_output=True)
    assert result.returncode!=0
    assert b'optimized Python disables acceptance checks' in result.stderr
    assert json.loads(report.read_text())['status']=='FAIL'


def test_poll_keeps_full_five_minute_budget_through_transient_errors(monkeypatch):
    from health_server.mac_relay import RelayUnavailable
    clock=[0.0];calls=[0]
    monkeypatch.setattr(gate.time,'monotonic',lambda:clock[0])
    monkeypatch.setattr(gate.time,'sleep',lambda seconds:clock.__setitem__(0,clock[0]+seconds))
    def eventually():
        calls[0]+=1
        if calls[0]==1:raise RelayUnavailable(503)
        return clock[0]>=95
    assert gate.wait_for(eventually) is True
    assert 95<=clock[0]<300


def test_poll_does_not_hide_permanent_authentication_error():
    from health_server.mac_relay import RelayUnavailable
    def rejected():raise RelayUnavailable(401)
    with pytest.raises(RelayUnavailable):gate.wait_for(rejected)
