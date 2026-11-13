"""Acceptance-scope guards; no failure/recovery business scenarios are executed."""
from argparse import Namespace
from pathlib import Path
import sys

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'services/health-server'))
from rm5_remote_session import Session


def finished_session(tmp_path, core_only=True):
    session=Session(Namespace(output=tmp_path/'session',self_test=True,core_only=core_only))
    session.result['checks']={key:True for key in (
        'checkpoint_before_upload','a1_keeps_outbox_without_mac_fact',
        'a2_verified_by_swift_before_release','native_sqlcipher_sentinel_absent',
        'independent_worker_completed','exactly_one_fact_per_batch',
        'a2_release_precedes_analysis','deterministic_results_verified','per_commit_audit_matched')}
    session.result['boundaries']={'status':'PASS'}
    session.result['native_signed_products_verified']=True
    return session


def test_core_can_pass_without_claiming_recovery_or_iphone(tmp_path):
    session=finished_session(tmp_path)
    session.cleanup()
    assert session.result['status']=='PASS'
    assert session.result['tracks']['core_business']['status']=='PASS'
    assert session.result['tracks']['deferred_exceptions_recovery']=={'status':'NOT_RUN','reason':'用户要求后置'}
    assert session.result['physical_iphone_https']=='NOT_RUN'
    assert 'reopened_queue_and_restarted_owner' not in session.result['checks']


def test_legacy_mode_does_not_lose_its_original_recovery_requirement(tmp_path):
    session=finished_session(tmp_path,False)
    session.cleanup()
    assert session.result['status']=='INCOMPLETE'


@pytest.mark.parametrize('missing', ['a2_verified_by_swift_before_release',
                                   'a2_release_precedes_analysis','deterministic_results_verified',
                                   'per_commit_audit_matched'])
def test_missing_core_step_cannot_pass(tmp_path,missing):
    session=finished_session(tmp_path)
    del session.result['checks'][missing]
    session.cleanup()
    assert session.result['status']=='INCOMPLETE'
    assert session.result['tracks']['core_business']['status']=='INCOMPLETE'


def test_core_result_does_not_hide_security_gap(tmp_path):
    session=finished_session(tmp_path)
    session.result['boundaries']={'status':'FAIL'}
    session.cleanup()
    assert session.result['tracks']['core_business']['status']=='PASS'
    assert session.result['tracks']['security_gate']['status']=='INCOMPLETE'
    assert session.result['status']=='INCOMPLETE'


@pytest.mark.parametrize('action',['recover','lease','lease-recover','renew','store','replay-start','replay-finish'])
def test_core_mode_cannot_accidentally_run_deferred_commands(tmp_path,action):
    session=finished_session(tmp_path)
    with pytest.raises(ValueError,match='deferred by user'):
        session.command(action)


def test_cleanup_failure_is_reported_without_erasing_core_evidence(tmp_path,monkeypatch):
    session=finished_session(tmp_path)
    def refused(): raise RuntimeError('synthetic cleanup fixture')
    monkeypatch.setattr(session,'stop_owner',refused)
    with pytest.raises(RuntimeError,match='cleanup incomplete'):
        session.cleanup()
    assert session.result['tracks']['core_business']['status']=='PASS'
    assert session.result['tracks']['operations_cleanup']['status']=='PENDING'
    assert session.result['status']=='FAIL'


@pytest.mark.parametrize('bad_result',[False,True])
def test_normal_pipeline_checks_a2_release_before_analysis_and_persisted_result(tmp_path,monkeypatch,bad_result):
    """A harness wiring test, not native Keychain or real phone acceptance."""
    from contextlib import contextmanager
    import json
    from health_server.mac_jobs import deterministic_result
    session=Session(Namespace(output=tmp_path/'session',self_test=True,core_only=True,origin='http://127.0.0.1:1'))
    session.batches=[{'batch_id':'batch','envelope_id':'envelope'}]
    session.phone_root=tmp_path/'phone';session.phone_root.mkdir()
    entry=session.phone_root/'batch.plist';entry.write_bytes(b'synthetic')
    session.config=Namespace(root=tmp_path/'warehouse');session.config.root.mkdir()
    session.pairing={};session.upload={};session.sentinel='synthetic'
    session.result['core_stages']={}
    state={'facts':1,'batches':1,'receipts_posted':1,'jobs_done':0,'worker_audit':0,'full_sync':True}
    events=[]
    context={'protocol':'oha-local-context-v1','allowed_scope':'summary','daily_metrics':[]}
    result=deterministic_result(context)
    if bad_result:result['processed_days']=99
    class DB:
        def execute(self,sql):return self
        def fetchone(self):return (1,)
        def fetchall(self):return [(json.dumps(context),json.dumps(result))]
    class Warehouse:
        @contextmanager
        def transaction(self):yield DB()
    class Phone:
        def command(self,action):
            if action=='sync':
                assert state['jobs_done']==0
                events.append('phone_release');entry.unlink()
            return {'state':{'unconfirmed':0,'has_a2':True}}
    session.warehouse=Warehouse();session.phone=Phone()
    monkeypatch.setattr('rm5_remote_session.phone_entry',lambda *a:{'envelope':b'{}'})
    monkeypatch.setattr('rm5_remote_session.request',lambda *a,**k:(200,{'status':'committed','receipt':{}}))
    monkeypatch.setattr('rm5_remote_session.parse_pairing',lambda _:None)
    monkeypatch.setattr('rm5_remote_session.verify_receipt',lambda *a:events.append('a2_verified'))
    monkeypatch.setattr('rm5_remote_session.warehouse_counts',lambda _:dict(state))
    monkeypatch.setattr('rm5_remote_session.commit_evidence',lambda *a:{'status':'PASS','batch_count':1})
    monkeypatch.setattr(session,'start_owner',lambda:None)
    monkeypatch.setattr(session,'stop_owner',lambda:None)
    def work():
        assert not entry.exists()
        events.append('worker')
        state.update(jobs_done=1,worker_audit=1)
    monkeypatch.setattr(session,'drain_worker',work)
    if bad_result:
        with pytest.raises(AssertionError):session.pipeline()
        assert not session.result['checks'].get('deterministic_results_verified')
    else:
        assert session.pipeline()['completed']
        assert session.result['checks']['a2_release_precedes_analysis']
        assert session.result['checks']['deterministic_results_verified']
        assert session.result['core_stages']['after_a2_before_worker']['jobs_done']==0
        assert session.result['core_stages']['after_worker']['jobs_done']==1
    assert events==['a2_verified','phone_release','worker']
