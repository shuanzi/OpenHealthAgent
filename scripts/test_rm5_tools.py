"""Safety properties of the isolated RM5 HTTP tools."""
from pathlib import Path
import sys

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'services/health-server'))
from rm5_boundary_probe import origin_parts, check, request
from rm5_remote_session import Session


@pytest.mark.parametrize('url,private', [
    ('http://example.com', False), ('https://a.test/path', False),
    ('https://user:secret@a.test', False), ('https://a.test?', False),
    ('http://relay.railway.internal:443', True), ('http://example.com:8080', True),
    ('http://evilrailway.internal:8080', True), ('http://127.0.0.1:8080', True),
])
def test_origin_does_not_expand_network_scope(url, private):
    with pytest.raises(ValueError): origin_parts(url, private)


def test_loopback_requires_explicit_local_gate():
    assert origin_parts('http://127.0.0.1:8080', local=True).hostname == '127.0.0.1'
    with pytest.raises(ValueError): origin_parts('http://127.0.0.1:8080')
    assert origin_parts('http://relay.railway.internal:8080', private=True).port == 8080


def test_boundary_never_marks_bad_health_as_pass(monkeypatch):
    monkeypatch.setattr('rm5_boundary_probe.request', lambda *args, **kwargs: (200, {'other': 'ok'}))
    with pytest.raises(RuntimeError, match='anonymous_healthz'):
        check({'origin':'https://synthetic.invalid', 'upload':{}})


def test_redirect_is_not_followed(monkeypatch):
    calls = []
    class Response:
        status = 302
        def read(self, n): return b''
    class Connection:
        def __init__(self, *a, **k): calls.append(a)
        def request(self, *a, **k): pass
        def getresponse(self): return Response()
        def close(self): pass
    monkeypatch.setattr('rm5_boundary_probe.http.client.HTTPSConnection', Connection)
    assert request('https://synthetic.invalid', 'GET', '/healthz') == (302, None)
    assert len(calls) == 1


def test_empty_session_cleanup_is_not_acceptance(tmp_path):
    from argparse import Namespace
    session=Session(Namespace(output=tmp_path/'session',self_test=True))
    session.cleanup()
    assert session.result['cleanup']=='PASS'
    assert session.result['status']=='INCOMPLETE'


def test_relative_output_still_loads_owner_config_from_warehouse_cwd(tmp_path,monkeypatch):
    from argparse import Namespace
    monkeypatch.chdir(tmp_path)
    session=Session(Namespace(output=Path('session'),self_test=True))
    config=session.args.output/'owner.json';config.write_text('{}')
    session.data=tmp_path/'warehouse';session.data.mkdir()
    calls=[]
    def popen(command,**kwargs):
        filename=Path(command[command.index('--config')+1])
        assert filename.is_absolute() and filename==config
        assert filename.read_text()=='{}'
        assert kwargs['cwd']==session.data
        calls.append(command)
        return object()
    monkeypatch.setattr('rm5_remote_session.subprocess.Popen',popen)
    session.start_owner()
    assert len(calls)==1


def test_cleanup_failure_preserves_recovery_journal(tmp_path, monkeypatch):
    from argparse import Namespace
    args=Namespace(output=tmp_path/'session',self_test=True)
    session=Session(args)
    session.data=tmp_path/'data'
    journal=args.output/'cleanup.json'
    journal.write_text('{}')
    def fail(*args):raise OSError('synthetic refusal')
    monkeypatch.setattr('rm5_remote_session.shutil.rmtree',fail)
    with pytest.raises(RuntimeError,match='cleanup incomplete'):session.cleanup()
    assert journal.exists()
    assert session.result['status']=='FAIL'
    assert session.result['cleanup']=='PENDING'


def test_phone_poll_uses_real_signing_clock(tmp_path):
    from argparse import Namespace
    session=Session(Namespace(output=tmp_path/'session',self_test=True))
    calls=[]
    class Phone:
        def command(self,action,**kwargs):
            calls.append((action,kwargs))
            assert 'now' not in kwargs
            return {'state':{'unconfirmed':0,'has_a2':True}}
    session.phone=Phone()
    assert session.poll_phone(lambda state:state['unconfirmed']==0 and state['has_a2'],90)
    assert calls==[('sync',{})]


def test_real_poll_respects_remaining_session_window(tmp_path):
    from argparse import Namespace
    import time
    session=Session(Namespace(output=tmp_path/'session',self_test=True))
    session.deadline=time.monotonic()+10
    with pytest.raises(TimeoutError,match='insufficient session window'):
        session.poll_phone(lambda state:True,1080)


@pytest.mark.parametrize('already_done,expected_cycles',[(0,2),(1,1),(2,0)])
def test_worker_drains_each_unfinished_batch(tmp_path,monkeypatch,already_done,expected_cycles):
    from argparse import Namespace
    session=Session(Namespace(output=tmp_path/'session',self_test=True))
    session.batches=[{},{}];session.warehouse=object();session.warehouse_id='synthetic'
    session.ids={'worker':'test'};session.port=1;session.data=tmp_path
    session.native={'products':{'MacSyntheticWorker':'synthetic-worker'}}
    state={'jobs_done':already_done};calls=[]
    monkeypatch.setattr('rm5_remote_session.warehouse_counts',lambda _:dict(state))
    def run(*args,**kwargs):
        calls.append(args);state['jobs_done']+=1
        return Namespace(returncode=0,stdout=b'',stderr=b'')
    monkeypatch.setattr('rm5_remote_session.subprocess.run',run)
    session.drain_worker()
    assert state['jobs_done']==2
    assert len(calls)==expected_cycles


def test_worker_stops_if_cycle_makes_no_progress(tmp_path,monkeypatch):
    from argparse import Namespace
    session=Session(Namespace(output=tmp_path/'session',self_test=True))
    session.batches=[{}];session.warehouse=object();session.warehouse_id='synthetic'
    session.ids={'worker':'test'};session.port=1;session.data=tmp_path
    session.native={'products':{'MacSyntheticWorker':'synthetic-worker'}}
    monkeypatch.setattr('rm5_remote_session.warehouse_counts',lambda _:{'jobs_done':0})
    monkeypatch.setattr('rm5_remote_session.subprocess.run',lambda *a,**k:Namespace(returncode=0,stdout=b'',stderr=b''))
    with pytest.raises(AssertionError):session.drain_worker()
