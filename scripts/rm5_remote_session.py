"""Interactive synthetic remote gate; private endpoint keys stay in native Keychain.

Commands on stdin: boundaries, queue, store, renew, run, recover, lease,
lease-recover, replay-start, replay-finish, snapshot, cleanup.
Only the relay HMAC config is exported (0600), for sealed delivery.
No Railway management API is called here. --self-test uses a loopback relay.
--core-only limits commands to normal flow and bounded security checks; recovery is deferred.
"""
import argparse
from datetime import datetime, timedelta, timezone
import hashlib
import json
import os
from pathlib import Path
import select
import shutil
import socket
import subprocess
import sys
import threading
import time
import uuid

from rm4_local_pipeline import PhoneProbe, phone_entry, verify_native, warehouse_counts
from rm5_boundary_probe import check as boundaries, request, signed_headers, origin_parts
from rm3_native_pipeline import wait_for
from rm5_mac_evidence import snapshot as commit_evidence

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'services/health-server'))
from health_server.mac_config import MacConfig
from health_server.mac_keys import NativeKeys, KeyUnavailable
from health_server.mac_store import MacWarehouse
from health_server.relay_crypto import b64, canonical, verify_receipt
from health_server.relay_config import RelayConfig, parse_pairing


def uid(): return str(uuid.uuid4())


def write_private(path, value):
    fd=os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd,'w') as f:
        json.dump(value,f);f.flush();os.fsync(f.fileno())


class Session:
    def __init__(self, args):
        if not __debug__: raise RuntimeError('optimized Python is not accepted')
        self.args=args
        self.core_only=getattr(args, 'core_only', False)
        args.output=args.output.expanduser().resolve()
        args.output.mkdir(mode=0o700,parents=True,exist_ok=False)
        self.result={'status':'RUNNING','model_calls':0,'scope':'local-self-test' if args.self_test else 'remote-synthetic',
                     'phone_keychain_proven':False,'machine_sleep_proven':False,'checks':{}}
        self.phone=None;self.owner=None;self.local_relay=None;self.keys=None;self.created=[];self.data=None
        self.replay=None;self.batches=[];self.lease=None
        self.deadline=time.monotonic()+6*3600

    def save(self):
        (self.args.output/'result.json').write_text(json.dumps(self.result,indent=2)+'\n')

    def setup(self):
        args=self.args
        phone_sources = [ROOT/'packages/relay-security/Package.swift'] + list(
            (ROOT/'packages/relay-security/Sources/RelayPhone').glob('*.swift')) + list(
            (ROOT/'packages/relay-security/Sources/RelaySecurity').glob('*.swift')) + [
            ROOT/'packages/relay-security/Sources/PhoneSyntheticProbe/main.swift']
        if args.phone_binary.stat().st_mtime_ns < max(p.stat().st_mtime_ns for p in phone_sources):
            raise RuntimeError('phone probe predates current source')
        self.result['phone_probe_sha256']=hashlib.sha256(args.phone_binary.read_bytes()).hexdigest()
        native=verify_native(args.native_build)
        self.native=native
        origin_parts(args.origin,local=args.self_test)
        self.warehouse_id=uid();self.ids={p:uid() for p in ('warehouse','recipient','receipt','consumer','worker')}
        self.keys=NativeKeys(Path(native['products']['MacKeychainBridge']),self.warehouse_id)
        write_private(args.output/'cleanup.json',dict(warehouse_id=self.warehouse_id,helper=str(self.keys.helper),
            items=[dict(purpose=p,key_id=k) for p,k in self.ids.items()]))
        for p,k in self.ids.items():self.keys.create(p,k);self.created.append((p,k))
        parent=args.data_parent.expanduser().resolve();parent.mkdir(mode=0o700,parents=True,exist_ok=True)
        self.data=parent/self.warehouse_id;self.data.mkdir(mode=0o700)
        self.phone_root=self.data/'phone'
        self.phone=PhoneProbe(args.phone_binary.resolve())
        upload=os.urandom(32);principal=uid();key_id=uid();epoch=uid()
        public=self.phone.command('setup',root=str(self.phone_root),origin=args.origin,warehouse_id=self.warehouse_id,
            pairing_epoch=epoch,recipient_key_id=self.ids['recipient'],receipt_key_id=self.ids['receipt'],
            recipient_public=b64(self.keys.public('recipient',self.ids['recipient'])),
            receipt_public=b64(self.keys.public('receipt',self.ids['receipt'])),upload_principal_id=principal,upload_key_id=key_id)
        self.pairing=dict(warehouse_id=self.warehouse_id,device_id=public['device_id'],pairing_epoch=epoch,
            recipient_key_id=self.ids['recipient'],receipt_key_id=self.ids['receipt'],
            device_signing_key_id=public['device_signing_key_id'],device_public=public['device_public'],
            recipient_public=b64(self.keys.public('recipient',self.ids['recipient'])),
            receipt_public=b64(self.keys.public('receipt',self.ids['receipt'])))
        self.upload=dict(principal_id=principal,key_id=key_id,role='upload',warehouse_id=self.warehouse_id,
                         device_id=public['device_id'],pairing_epoch=epoch,secret=b64(upload))
        # The private-network probe cannot reuse the phone's credential identity.
        self.probe_upload=self.upload|dict(principal_id=uid(),key_id=uid(),secret=b64(os.urandom(32)))
        with socket.create_server(('127.0.0.1',0)) as s:self.port=s.getsockname()[1]
        self.owner_data=dict(profile='relay-mac-synthetic',synthetic_only=True,root=str(self.data/'warehouse'),
            warehouse_id=self.warehouse_id,key_ids=self.ids,consumer_principal_id=uid(),relay_origin=args.origin,
            helper=str(self.keys.helper),port=self.port,pairings=[self.pairing])
        self.config=MacConfig.from_mapping(self.owner_data)
        MacWarehouse.initialize(self.config,self.keys);self.warehouse=MacWarehouse(self.config,self.keys)
        self.relay_data=dict(profile='relay-synthetic',synthetic_only=True,warehouse_id=self.warehouse_id,
            volume_id=uid(),pairings=[self.pairing],credentials=[self.upload,self.probe_upload,
            dict(principal_id=self.config.consumer_principal_id,key_id=self.ids['consumer'],role='consumer',
                 warehouse_id=self.warehouse_id,secret=b64(self.keys.load('consumer',self.ids['consumer'])))])
        write_private(args.output/'relay-config.json',self.relay_data)
        write_private(args.output/'probe-config.json',dict(origin='http://relay.railway.internal:8080',
                                                          private=True,upload=self.probe_upload))
        write_private(args.output/'owner.json',self.owner_data)
        self.sentinel='RM5_SYNTHETIC_PRIVATE_'+uuid.uuid4().hex
        self.public_state()
        self.result['native_signed_products_verified']=True
        if args.self_test:
            import uvicorn
            from health_server.relay_api import RelayApp
            from health_server.relay_queue import RelayQueue
            from health_server.relay_runtime import RelayProtocol
            cfg=RelayConfig.from_mapping(self.relay_data,self.data/'relay');RelayQueue.initialize(cfg)
            self.local_relay=uvicorn.Server(uvicorn.Config(RelayApp(RelayQueue(cfg)),host='127.0.0.1',
                port=int(args.origin.rsplit(':',1)[1]),http=RelayProtocol,lifespan='off',access_log=False,log_level='critical',
                headers=[('connection','close')]))
            self.thread=threading.Thread(target=self.local_relay.run,daemon=True);self.thread.start()
            wait_for(lambda:self.local_relay.started,10)
        self.save()

    def public_state(self):
        value=dict(warehouse_id=self.warehouse_id,volume_id=self.relay_data['volume_id'],pairing=self.pairing,batches=self.batches)
        (self.args.output/'public.json').write_text(json.dumps(value,indent=2)+'\n')

    def stop_owner(self):
        if self.owner is not None:
            if self.owner.poll() is None:self.owner.terminate()
            try:out,err=self.owner.communicate(timeout=90)
            except subprocess.TimeoutExpired:
                self.owner.kill();self.owner.communicate();raise RuntimeError('owner shutdown failed')
            self.owner=None
            if out or err:raise RuntimeError('owner emitted unexpected diagnostics')

    def start_owner(self):
        if self.owner is not None:raise RuntimeError('owner already running')
        self.owner=subprocess.Popen([sys.executable,'-m','health_server.mac_runtime','--config',str(self.args.output/'owner.json')],
            cwd=self.data,env={'PATH':'/usr/bin:/bin','PYTHONPATH':str(ROOT/'services/health-server')},
            stdout=subprocess.PIPE,stderr=subprocess.PIPE)

    def queue(self):
        self.stop_owner()
        self.phone.command('activate',upload_key=self.upload['secret'])
        batch_id=uid()
        # The facts layer also deduplicates by source/metric/time range. Distinct
        # acceptance batches need distinct windows, not just new external UUIDs.
        start=datetime(2026,11,10,tzinfo=timezone.utc)+timedelta(minutes=len(self.batches))
        end=start+timedelta(minutes=1)
        raw=dict(batch_id=batch_id,device_id=self.pairing['device_id'],source='healthkit',sent_at='2026-11-10T02:00:00Z',
            samples=[dict(external_uuid=uid(),metric_type='steps',original_type='HKQuantityTypeIdentifierStepCount',operation='upsert',
                          value=1234,unit='count',start_time=start.isoformat(),end_time=end.isoformat(),
                          metadata={'synthetic_sentinel':self.sentinel})])
        initial=warehouse_counts(self.warehouse)['facts']
        self.phone.command('enqueue',batch=json.dumps(raw,separators=(',',':')),checkpoint='rm5-synthetic')
        self.phone.command('sync')
        entry=phone_entry(self.phone_root,batch_id)
        code,_=request(self.args.origin,'GET','/relay/v1/envelopes/'+json.loads(entry['envelope'])['header']['envelope_id'],
                       credential=self.upload,local=self.args.self_test)
        assert code==404
        self.phone.command('commit_checkpoint',batch_id=batch_id)
        state=self.phone.command('sync')['state']
        assert state['awaiting_mac']>=1 and state['unconfirmed']>=1
        entry=phone_entry(self.phone_root,batch_id);envelope=entry['envelope'];eid=json.loads(envelope)['header']['envelope_id']
        assert warehouse_counts(self.warehouse)['facts']==initial
        self.batches.append(dict(batch_id=batch_id,envelope_id=eid,hash=hashlib.sha256(envelope).hexdigest()))
        self.public_state()
        self.result['checks']['checkpoint_before_upload']=True
        self.result['checks']['a1_keeps_outbox_without_mac_fact']=True
        if self.core_only:
            self.result.setdefault('core_stages', {})['after_a1'] = {
                'phone': state, 'mac': warehouse_counts(self.warehouse)}
        return {'queued':True,'unconfirmed':state['unconfirmed']}

    def lease_once(self):
        self.stop_owner()
        consumer=next(c for c in self.relay_data['credentials'] if c['role']=='consumer')
        code,claim=request(self.args.origin,'POST','/relay/v1/claims',b'{"limit":1}',
                           credential=consumer,local=self.args.self_test)
        assert code==200
        assert request(self.args.origin,'POST','/relay/v1/claims',b'{"limit":1}',
                       credential=consumer,local=self.args.self_test)[0]==204
        self.lease={'id':claim['envelope']['header']['envelope_id'],
                    'until':claim['lease_until'],'start':time.monotonic()}
        return {'single_lease':True,'wait_seconds':max(0,claim['lease_until']-int(time.time()))}

    def renew(self):
        self.stop_owner()
        pending=[b for b in self.batches if (self.phone_root/(b['batch_id']+'.plist')).exists()]
        if len(pending)!=1:raise RuntimeError('renew requires one retained batch')
        batch=pending[0];old=batch['envelope_id']
        code,_=request(self.args.origin,'GET','/relay/v1/envelopes/'+old,
                       credential=self.upload,local=self.args.self_test)
        assert code in (404,410)
        def renewed(state):
            assert state['unconfirmed']==1
            return json.loads(phone_entry(self.phone_root,batch['batch_id'])['envelope'])['header']['envelope_id']!=old
        # The Swift clock controls both scheduling AND HMAC timestamps. Use real
        # time throughout; a missing receipt must actually remain missing 15min.
        self.poll_phone(renewed,1080 if code==404 else 90)
        entry=phone_entry(self.phone_root,batch['batch_id'])
        envelope=entry['envelope'];new=json.loads(envelope)['header']['envelope_id']
        assert new!=old
        self.poll_phone(lambda state:state['awaiting_mac']==1 and state['unconfirmed']==1,90)
        batch.update(envelope_id=new,hash=hashlib.sha256(envelope).hexdigest())
        self.public_state()
        self.result['checks']['same_batch_renewed_after_'+str(code)]=True
        return {'renewed':True,'trigger_status':code,'unconfirmed':1,'injected_poll_clock':False}

    def poll_phone(self, predicate, timeout):
        remaining=self.deadline-time.monotonic()
        if remaining<timeout:raise TimeoutError('insufficient session window for real polling')
        print(json.dumps({'phase':'waiting_for_real_phone_poll','max_seconds':timeout}),flush=True)
        return wait_for(lambda:predicate(self.phone.command('sync')['state']),timeout)

    def pipeline(self,release_phone=True):
        if not self.batches:raise RuntimeError('queue a batch first')
        pending=[b for b in self.batches if (self.phone_root/(b['batch_id']+'.plist')).exists()]
        if not pending:raise RuntimeError('no pending batch')
        originals={b['batch_id']:phone_entry(self.phone_root,b['batch_id'])['envelope'] for b in pending}
        start=time.monotonic();self.start_owner()
        def complete():
            for b in pending:
                code,status=request(self.args.origin,'GET','/relay/v1/envelopes/'+b['envelope_id'],
                                    credential=self.upload,local=self.args.self_test)
                if code!=200 or status['status']!='committed':return False
                verify_receipt(canonical(status['receipt']),originals[b['batch_id']],parse_pairing(self.pairing))
            return True
        wait_for(complete,300)
        self.result['online_commit_seconds']=round(time.monotonic()-start,3)
        assert self.result['online_commit_seconds']<300
        if self.core_only:
            wait_for(lambda:warehouse_counts(self.warehouse)['receipts_posted']==len(self.batches),10)
        before=warehouse_counts(self.warehouse)
        self.result['before_worker_counts']=before
        assert before['facts']==len(self.batches)
        if self.core_only:
            assert release_phone
            assert before['facts']==before['batches']==before['receipts_posted']==len(self.batches)
            assert before['jobs_done']==before['worker_audit']==len(self.batches)-len(pending)
            assert before['full_sync']
            with self.warehouse.transaction() as db:
                assert db.execute("SELECT count(*) FROM rm3_jobs WHERE state='queued'").fetchone()[0]==len(pending)
            evidence = commit_evidence(self.config, self.keys)
            self.result['core_stages']['commit_evidence'] = evidence
            assert evidence['status'] == 'PASS' and evidence['batch_count'] == len(self.batches)
            self.result['checks']['per_commit_audit_matched'] = True
            self.result['core_stages']['after_a2_before_worker'] = before
            self.release_phone(pending)
            self.result['core_stages']['phone_released_before_worker'] = self.phone.command('snapshot')['state']
            self.result['checks']['a2_release_precedes_analysis'] = True
        # The core path releases the phone before analysis; legacy recovery runs keep their original order.
        self.drain_worker()
        counts=warehouse_counts(self.warehouse)
        self.result['after_worker_counts']=counts
        assert counts['jobs_done']==len(self.batches) and counts['worker_audit']==len(self.batches)
        if self.core_only:
            from health_server.mac_jobs import deterministic_result
            with self.warehouse.transaction() as db:
                rows=db.execute("SELECT context,result FROM rm3_jobs WHERE state='done'").fetchall()
                assert len(rows)==len(self.batches)
                assert all(canonical(json.loads(row[1]))==canonical(deterministic_result(json.loads(row[0]))) for row in rows)
            self.result['checks']['deterministic_results_verified']=True
            self.result['core_stages']['after_worker'] = counts
        elif release_phone:
            self.release_phone(pending)
        else:
            assert self.phone.command('snapshot')['state']['unconfirmed']==len(pending)
        for file in self.config.root.iterdir():
            if file.is_file():assert self.sentinel.encode() not in file.read_bytes()
        self.stop_owner()
        self.result['checks'].update(native_sqlcipher_sentinel_absent=True,
                                     independent_worker_completed=True,exactly_one_fact_per_batch=True)
        return dict(completed=True,counts=counts)

    def release_phone(self, pending):
        self.poll_phone(lambda state:state['unconfirmed']==0 and state['has_a2'],90)
        assert all(not (self.phone_root/(b['batch_id']+'.plist')).exists() for b in pending)
        self.result['checks']['a2_verified_by_swift_before_release']=True

    def drain_worker(self):
        remaining=len(self.batches)-warehouse_counts(self.warehouse)['jobs_done']
        assert remaining>=0
        config=dict(synthetic=True,warehouse_id=self.warehouse_id,key_id=self.ids['worker'],
                    origin='http://127.0.0.1:'+str(self.port),once=True)
        for _ in range(remaining):
            before=warehouse_counts(self.warehouse)['jobs_done']
            worker=subprocess.run([self.native['products']['MacSyntheticWorker'],'--synthetic-worker',json.dumps(config)],
                cwd=self.data,env={},capture_output=True,timeout=80)
            self.result['worker_execution']={'exit_code':worker.returncode,'stdout_empty':not worker.stdout,'stderr_empty':not worker.stderr}
            assert worker.returncode==0 and not worker.stdout and not worker.stderr
            assert warehouse_counts(self.warehouse)['jobs_done']==before+1

    def command(self, action):
        if self.core_only and action not in ('boundaries', 'queue', 'run', 'snapshot'):
            raise ValueError('business exception and recovery checks deferred by user')
        if action=='boundaries':value=boundaries(dict(origin=self.args.origin,upload=self.upload,local=self.args.self_test));self.result['boundaries']=value
        elif action=='queue':value=self.queue()
        elif action=='run':value=self.pipeline()
        elif action=='store':value=self.pipeline(release_phone=False)
        elif action=='renew':value=self.renew()
        elif action=='lease':value=self.lease_once()
        elif action=='lease-recover':
            if self.lease is None:raise RuntimeError('claim a lease first')
            value=self.pipeline()
            assert time.time()>=self.lease['until']
            self.result['checks']['real_lease_expiry_recovered']=True
            self.result['lease_recovery_seconds']=round(time.monotonic()-self.lease['start'],3)
        elif action=='recover':
            self.phone.command('reopen');value=self.pipeline();self.result['checks']['reopened_queue_and_restarted_owner']=True
        elif action=='replay-start':
            path='/relay/v1/envelopes/'+uid();headers=signed_headers('GET',path,b'',self.upload)
            assert request(self.args.origin,'GET',path,headers=headers,local=self.args.self_test)[0]==404
            self.replay=(path,headers,time.monotonic());value={'nonce_recorded':True}
        elif action=='replay-finish':
            if self.replay is None or time.monotonic()-self.replay[2]>280:raise RuntimeError('replay window missed')
            assert request(self.args.origin,'GET',self.replay[0],headers=self.replay[1],local=self.args.self_test)[0]==409
            self.result['checks']['same_nonce_rejected_on_recheck']=True;value={'replay_rejected':True}
        elif action=='snapshot':value={'counts':warehouse_counts(self.warehouse),'phone':self.phone.command('snapshot')['state']}
        else:raise ValueError('unknown action')
        self.save();return value

    def cleanup(self):
        errors=[]
        try:self.stop_owner()
        except Exception:errors.append('owner')
        if self.local_relay:
            self.local_relay.should_exit=True;self.thread.join(10)
            if self.thread.is_alive():errors.append('local_relay')
        if self.phone:
            try:self.phone.stop()
            except Exception:errors.append('phone')
        if self.keys:
            for p,k in self.ids.items():
                try:
                    self.keys.delete(p,k)
                    try:self.keys.load(p,k)
                    except KeyUnavailable as e:
                        if e.status!=-25300:raise
                    else:raise RuntimeError('key retained')
                except Exception:errors.append('key:'+p)
        if not errors:
            try:
                if self.data:shutil.rmtree(self.data)
                for name in ('relay-config.json','probe-config.json','owner.json','cleanup.json'):
                    (self.args.output/name).unlink(missing_ok=True)
            except Exception:errors.append('local_files')
        self.result['cleanup']='PASS' if not errors else 'PENDING'
        self.result['cleanup_errors']=errors
        required=('checkpoint_before_upload','a1_keeps_outbox_without_mac_fact',
                  'a2_verified_by_swift_before_release','native_sqlcipher_sentinel_absent',
                  'independent_worker_completed','exactly_one_fact_per_batch')
        if self.core_only:
            core_required=required+('a2_release_precedes_analysis','deterministic_results_verified','per_commit_audit_matched')
            core_complete=all(self.result['checks'].get(k) is True for k in core_required)
            security_complete=(self.result.get('boundaries',{}).get('status')=='PASS'
                               and self.result.get('native_signed_products_verified') is True
                               and self.result['checks'].get('native_sqlcipher_sentinel_absent') is True)
            self.result['tracks']={
                'core_business': {'status':'PASS' if core_complete else 'INCOMPLETE',
                    'scope':'Swift protocol client / native Mac normal flow; physical iPhone UI and HTTPS are not covered'},
                'security_gate': {'status':'PASS' if security_complete else 'INCOMPLETE',
                    'scope':'session HMAC, replay, role/routes, signed native artifacts and SQLCipher sentinel; not all remote gates'},
                'deferred_exceptions_recovery': {'status':'NOT_RUN','reason':'用户要求后置'},
                'operations_cleanup': {'status':self.result['cleanup']}}
            self.result['physical_iphone_https']='NOT_RUN'
            complete=core_complete and security_complete
        else:
            required+=('reopened_queue_and_restarted_owner',)
            complete=all(self.result['checks'].get(k) is True for k in required)
            complete=complete and self.result.get('boundaries',{}).get('status')=='PASS'
        self.result['status']='FAIL' if errors or self.result.get('failure') else 'PASS' if complete else 'INCOMPLETE'
        self.result['acceptance_scope']='session checks only; not the full RM5 matrix'
        self.save()
        if errors:raise RuntimeError('synthetic cleanup incomplete; preserve recovery journal')


def main():
    p=argparse.ArgumentParser();p.add_argument('--origin',required=True);p.add_argument('--output',type=Path,required=True)
    p.add_argument('--native-build',type=Path,required=True);p.add_argument('--phone-binary',type=Path,required=True)
    p.add_argument('--data-parent',type=Path,default=Path.home()/'Library/Application Support/OpenHealthAgent/synthetic-warehouses')
    p.add_argument('--self-test',action='store_true')
    p.add_argument('--core-only',action='store_true',help='Normal flow and bounded security gate; no recovery scenarios')
    args=p.parse_args()
    session=Session(args)
    try:
        session.setup();print('RM5_SESSION_READY',flush=True)
        if args.self_test:
            actions=('boundaries','queue','run') if args.core_only else ('boundaries','queue','queue','run','queue','recover')
            for action in actions:
                print(json.dumps({'action':action,'result':session.command(action)}),flush=True)
        else:
            deadline=session.deadline
            while time.monotonic()<deadline:
                ready,_,_=select.select([sys.stdin],[],[],max(0,deadline-time.monotonic()))
                if not ready:raise TimeoutError('synthetic session window expired')
                line=sys.stdin.readline()
                if not line:raise RuntimeError('operator channel closed')
                action=json.loads(line)['action']
                if action=='cleanup':break
                print(json.dumps({'action':action,'result':session.command(action)}),flush=True)
    except Exception as e:
        session.result['failure']=type(e).__name__
        if isinstance(e,KeyUnavailable):session.result['keychain_status']=e.status
        print('RM5_SESSION_FAILED '+type(e).__name__,flush=True)
    finally:session.cleanup()
    print('RM5_SESSION_CLEANED',flush=True)
    if session.result['status']!='PASS':sys.exit(1)


if __name__=='__main__':main()
