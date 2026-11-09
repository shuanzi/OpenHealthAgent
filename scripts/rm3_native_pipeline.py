"""Native signed-Keychain/SQLCipher/HTTP/process acceptance with synthetic data only."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import uuid
from rm3_build_native import native_source_hashes,native_entitlements
from rm3_power_check import observed_sleep

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'services/health-server'))
import uvicorn
from cryptography.hazmat.primitives.asymmetric import ed25519
from health_server.mac_config import MacConfig
from health_server.mac_keys import NativeKeys,KeyUnavailable
from health_server.mac_relay import MacPuller,RelayClient,RelayUnavailable
from health_server.mac_store import MacWarehouse
from health_server.relay_config import RelayConfig,parse_pairing
from health_server.relay_crypto import b64,canonical,seal_batch,verify_receipt
from health_server.relay_queue import RelayQueue
from health_server.relay_api import RelayApp
from health_server.relay_runtime import RelayProtocol


def uid():return str(uuid.uuid4())


def wait_for(callback,timeout=300):
    start=time.monotonic()
    while time.monotonic()-start<timeout:
        try:
            result=callback()
            if result:return result
        except (OSError,ValueError):pass
        except RelayUnavailable as error:
            if error.status not in (None,408,429,500,502,503,504,507):raise
        time.sleep(1.25)
    raise RuntimeError('native synthetic acceptance deadline exceeded')


def run(args,result):
    if not __debug__:raise RuntimeError('optimized Python disables acceptance checks')
    native=json.loads((args.native_build/'build.json').read_text())
    if native.get('source_sha256')!=native_source_hashes():raise RuntimeError('native source snapshot does not match this checkout')
    actual={}
    for name in ('MacKeychainBridge','MacSyntheticWorker','MacWorkerBoundaryProbe'):
        path=Path(native['products'][name])
        if hashlib.sha256(path.read_bytes()).hexdigest()!=native['executable_sha256'][name]:raise RuntimeError('native binary snapshot mismatch')
        checked=subprocess.run(['codesign','--verify','--strict',str(path.parent.parent.parent)],capture_output=True,timeout=15)
        if checked.returncode:raise RuntimeError('native signature verification failed')
        displayed=subprocess.run(['codesign','--display','--entitlements',':-',str(path)],capture_output=True,timeout=15,check=True)
        actual[name]=plistlib.loads(displayed.stdout)
    for name,role in [('MacKeychainBridge','owner'),('MacSyntheticWorker','worker'),('MacWorkerBoundaryProbe','worker')]:
        expected,groups=native_entitlements(actual[name],role)
        if actual[name]!=expected or native['owner_group']!=groups['owner'] or native['worker_group']!=groups['worker']:
            raise RuntimeError('native signed entitlements do not match the required boundary')
    if actual['MacSyntheticWorker']!=actual['MacWorkerBoundaryProbe']:raise RuntimeError('worker and probe entitlements differ')
    result['native_signed_entitlements_checked']=True
    result['native_executable_sha256']=native['executable_sha256']
    result['native_source_sha256']=native['source_sha256']
    helper=Path(native['products']['MacKeychainBridge'])
    warehouse_id=uid();ids={purpose:uid() for purpose in ('warehouse','recipient','receipt','consumer','worker')}
    keys=NativeKeys(helper,warehouse_id);processes=[];logs=[]
    fd,recovery_name=tempfile.mkstemp(prefix='oha-rm3-keychain-cleanup-',suffix='.json')
    recovery=Path(recovery_name)
    with os.fdopen(fd,'w') as file:
        json.dump(dict(warehouse_id=warehouse_id,helper=str(helper),items=[dict(purpose=p,key_id=k) for p,k in ids.items()]),file)
        file.flush();os.fsync(file.fileno())
    parent=getattr(args,'data_parent',None)
    if parent is not None:
        parent=parent.expanduser().resolve();parent.mkdir(mode=0o700,parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='oha-rm3-native-',dir=parent) as temporary:
        root=Path(temporary)
        relay_socket=socket.create_server(('127.0.0.1',0));owner_socket=socket.create_server(('127.0.0.1',0))
        relay_port=relay_socket.getsockname()[1];owner_port=owner_socket.getsockname()[1];owner_socket.close()
        server=None;thread=None;power_log=None;observer=None
        try:
            for purpose,key_id in ids.items():keys.create(purpose,key_id)
            device=ed25519.Ed25519PrivateKey.generate();upload=os.urandom(32)
            pairing=dict(warehouse_id=warehouse_id,device_id=uid(),pairing_epoch=uid(),recipient_key_id=ids['recipient'],receipt_key_id=ids['receipt'],
                device_signing_key_id=uid(),recipient_public=b64(keys.public('recipient',ids['recipient'])),receipt_public=b64(keys.public('receipt',ids['receipt'])),device_public=b64(device.public_key().public_bytes_raw()))
            origin=f'http://127.0.0.1:{relay_port}';owner_origin=f'http://127.0.0.1:{owner_port}'
            config_data=dict(profile='relay-mac-synthetic',synthetic_only=True,root=str(root/'warehouse'),warehouse_id=warehouse_id,key_ids=ids,
                consumer_principal_id=uid(),relay_origin=origin,helper=str(helper),port=owner_port,pairings=[pairing])
            config=MacConfig.from_mapping(config_data)
            MacWarehouse.initialize(config,keys);warehouse=MacWarehouse(config,keys)
            consumer=keys.load('consumer',ids['consumer'])
            relay_data=dict(profile='relay-synthetic',synthetic_only=True,warehouse_id=warehouse_id,volume_id=uid(),pairings=[pairing],credentials=[
                dict(principal_id=uid(),key_id=uid(),role='upload',warehouse_id=warehouse_id,device_id=pairing['device_id'],pairing_epoch=pairing['pairing_epoch'],secret=b64(upload)),
                dict(principal_id=config.consumer_principal_id,key_id=ids['consumer'],role='consumer',warehouse_id=warehouse_id,secret=b64(consumer))])
            relay_config=RelayConfig.from_mapping(relay_data,root/'relay');RelayQueue.initialize(relay_config)
            queue=RelayQueue(relay_config)
            server=uvicorn.Server(uvicorn.Config(RelayApp(queue),http=RelayProtocol,lifespan='off',access_log=False,log_level='critical',headers=[('connection','close')]))
            thread=threading.Thread(target=lambda:server.run(sockets=[relay_socket]),daemon=True);thread.start()
            wait_for(lambda:server.started,10)
            phone=RelayClient(origin,relay_data['credentials'][0]['principal_id'],relay_data['credentials'][0]['key_id'],lambda:upload)
            p=parse_pairing(pairing)
            sentinel='RM3_NATIVE_PRIVATE_'+uuid.uuid4().hex
            batch_number=0
            def batch():
                nonlocal batch_number
                batch_number+=1
                start_hour=5+batch_number
                return dict(batch_id=uid(),device_id=p.device_id,source='healthkit',sent_at='2026-11-08T08:00:00Z',samples=[dict(external_uuid=uid(),
                    metric_type='steps',original_type='HKQuantityTypeIdentifierStepCount',operation='upsert',value=1234,unit='count',
                    start_time=f'2026-11-08T{start_hour:02d}:00:00Z',end_time=f'2026-11-08T{start_hour+1:02d}:00:00Z',metadata={'synthetic_sentinel':sentinel})])
            raw=seal_batch(batch(),p,device);a1=phone.request('POST','/relay/v1/envelopes',raw)
            assert a1['status']=='queued'
            with warehouse.transaction() as db:
                for table in ('health_samples','rm3_batches','rm3_jobs','rm3_receipts'):
                    assert db.execute('SELECT count(*) FROM '+table).fetchone()[0]==0
            result['a1_does_not_commit_mac']=True
            scope=dict(warehouse_id=warehouse_id,db_key_id=ids['warehouse'],worker_key_id=ids['worker'],
                owner_group=native['owner_group'],db_path=str(warehouse.db_path),owner_helper=str(helper),recipient_key_id=ids['recipient'])
            assert warehouse.db_path.is_file() and len(keys.load('warehouse',ids['warehouse']))==32
            # Positive control for Launch Services argument/redirect support.
            # This transfers a public key only; no secret is ever redirected.
            public_input=root/'public-request.json';public_out=root/'public-output.json';public_err=root/'public-error.txt'
            public_input.write_text(json.dumps(dict(synthetic=True,action='public',warehouse_id=warehouse_id,key_id=ids['recipient'],purpose='recipient')))
            subprocess.run(['open','-n','-W','-a',str(helper.parent.parent.parent),'--stdin',str(public_input),
                '--stdout',str(public_out),'--stderr',str(public_err),'--args','--synthetic-keychain-bridge'],capture_output=True,check=True,timeout=15)
            assert json.loads(public_out.read_bytes())=={'public':pairing['recipient_public']} and public_err.read_bytes()==b''
            result['launch_services_public_control']=True
            boundary=subprocess.run([native['products']['MacWorkerBoundaryProbe']],input=json.dumps(scope).encode(),
                capture_output=True,timeout=20,env={})
            assert boundary.returncode==0 and not boundary.stderr,'worker boundary probe failed (diagnostics withheld)'
            checks=json.loads(boundary.stdout)
            assert set(checks)=={'own_worker_key_available','owner_key_denied','database_read_denied','owner_helper_denied','launch_services_channel_denied'}
            assert all(value is True for value in checks.values())
            result['sandbox_boundary']=checks
            # Real SecItem missing-ID denial, exercised through the running puller's
            # normal path. This does not simulate graphical screen locking.
            class MissingConsumer:
                def load(self,purpose,key_id):return keys.load(purpose,uid() if purpose=='consumer' else key_id)
            warehouse.keys=MissingConsumer();puller=MacPuller(warehouse)
            assert puller.cycle()>0 and puller.state=='paused_key' and warehouse.open_connections==0
            assert phone.request('GET','/relay/v1/envelopes/'+a1['envelope_id'])['status']=='queued'
            warehouse.keys=keys
            result['native_missing_key_pauses_before_claim']=True
            # Ordinary launch uses only non-secret config, no test controls.
            config_file=root/'owner.json';config_file.write_text(json.dumps(config_data));config_file.chmod(0o600)
            env={'PATH':'/usr/bin:/bin','PYTHONPATH':str(ROOT/'services/health-server')}
            process=subprocess.Popen([sys.executable,'-m','health_server.mac_runtime','--config',str(config_file)],cwd=root,env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
            processes.append(process)
            def status_of(a1):
                value=phone.request('GET','/relay/v1/envelopes/'+a1['envelope_id'])
                return value if value['status']=='committed' else None
            start=time.monotonic();status=wait_for(lambda:status_of(a1))
            result['online_commit_seconds']=round(time.monotonic()-start,3)
            assert result['online_commit_seconds']<300
            verify_receipt(canonical(status['receipt']),raw,p)
            # Suspend/resume the actual owner process; no machine sleep/lock claim.
            process.send_signal(signal.SIGSTOP)
            raw2=seal_batch(batch(),p,device);a12=phone.request('POST','/relay/v1/envelopes',raw2)
            time.sleep(.5)
            assert phone.request('GET','/relay/v1/envelopes/'+a12['envelope_id'])['status']=='queued'
            if getattr(args,'manual_sleep',False):
                source=ROOT/'scripts/rm3_power_observer.swift';binary=root/'PowerObserver'
                subprocess.run(['xcrun','swiftc',str(source),'-o',str(binary)],check=True,capture_output=True,timeout=60)
                events=root/'power-events.jsonl';power_log=events.open('wb')
                observer=subprocess.Popen([str(binary)],stdout=power_log,stderr=subprocess.PIPE,env={})
                processes.append(observer)
                wait_for(lambda:events.exists() and '"ready"' in events.read_text(),10)
                print('MANUAL_SLEEP_READY: synthetic A1 queued; use Apple menu Sleep, wait 15 seconds, then wake and unlock this Mac.',flush=True)
                result['system_sleep']=wait_for(lambda:observed_sleep(events),900)
                result['power_observer_source_sha256']=hashlib.sha256(source.read_bytes()).hexdigest()
                assert process.poll() is None
                def available():
                    try:
                        for purpose in ('warehouse','recipient','receipt','consumer'):keys.load(purpose,ids[purpose])
                        with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(origin+'/healthz',timeout=5) as response:
                            return response.status==200
                    except KeyUnavailable:return False
                wait_for(available,300)
                result['system_sleep']['ready_unix']=time.time()
            process.send_signal(signal.SIGCONT)
            start=time.monotonic();status2=wait_for(lambda:status_of(a12))
            result['process_resume_commit_seconds']=round(time.monotonic()-start,3)
            assert result['process_resume_commit_seconds']<300
            verify_receipt(canonical(status2['receipt']),raw2,p)
            result['native_http_a2_verified']=True
            # Independent process gets only its own key ID and loopback endpoint.
            worker_config=dict(synthetic=True,warehouse_id=warehouse_id,key_id=ids['worker'],origin=owner_origin,once=True)
            for _ in range(2):
                worker=subprocess.run([native['products']['MacSyntheticWorker'],'--synthetic-worker',json.dumps(worker_config)],
                    cwd=root,env={},capture_output=True,timeout=80)
                assert worker.returncode==0,'independent worker failed (diagnostics withheld)'
                logs.extend([worker.stdout,worker.stderr])
            result['independent_worker_processed']=True
            process.terminate();out,err=process.communicate(timeout=90);logs.extend([out,err]);processes.remove(process)
            assert process.returncode in (0,-signal.SIGTERM)
            # Owner has stopped: inspect encrypted storage without a second writer.
            warehouse=MacWarehouse(config,keys)
            with warehouse.transaction() as db:
                sample_count=db.execute('SELECT count(*) FROM health_samples').fetchone()[0]
                assert sample_count==2,f'expected two synthetic facts, got {sample_count}'
                assert db.execute("SELECT count(*) FROM rm3_jobs WHERE state='done'").fetchone()[0]==2
                assert db.execute('SELECT count(*) FROM rm3_receipts WHERE posted=1').fetchone()[0]==2
                assert db.execute("SELECT count(*) FROM audit_log WHERE action='worker.task.complete'").fetchone()[0]==2
                assert db.execute('PRAGMA synchronous').fetchone()[0]>=2
            patterns=[sentinel.encode(),consumer,upload]
            for purpose,key_id in ids.items():
                secret=keys.load(purpose,key_id);patterns.extend([secret,b64(secret).encode()])
            for directory in (config.root,relay_config.root):
                for path in directory.iterdir():
                    if path.is_file():assert not any(value in path.read_bytes() for value in patterns)
            assert not any(logs),'runtime or worker emitted unexpected output'
            assert not (config.root/'unused-inbox').exists()
            result.update(sqlcipher_private_sentinel_absent=True,no_plaintext_inbox=True,runtime_logs_empty=True)
        finally:
            original_error=sys.exception()
            for process in processes:
                if process.poll() is None:
                    process.send_signal(signal.SIGCONT);process.terminate()
                    try:process.communicate(timeout=90)
                    except subprocess.TimeoutExpired:process.kill();process.communicate()
            if server:server.should_exit=True
            if thread:thread.join(10)
            if power_log:power_log.close()
            relay_socket.close()
            cleanup=[]
            for purpose,key_id in reversed(list(ids.items())):
                try:
                    keys.delete(purpose,key_id)
                    try:keys.load(purpose,key_id)
                    except KeyUnavailable as error:assert error.status==-25300
                    else:raise RuntimeError('synthetic key still present')
                except Exception:cleanup.append({'purpose':purpose,'key_id':key_id})
            if cleanup:
                result['cleanup_pending']=True
                print('Synthetic cleanup requires local recovery scope: '+str(recovery),file=sys.stderr)
                if original_error is None:raise RuntimeError('synthetic Keychain cleanup incomplete')
            else:
                result['cleanup_pending']=False;result['synthetic_keys_deleted']=True
                recovery.unlink()
    result['synthetic_keys_deleted']=True;result['status']='PASS'
    return result


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--native-build',type=Path,required=True)
    parser.add_argument('--data-parent',type=Path,help='create an isolated temporary warehouse under this actual deployment parent')
    parser.add_argument('--manual-sleep',action='store_true',help='wait for one operator-controlled real system sleep/wake cycle')
    parser.add_argument('--report',type=Path,required=True)
    args=parser.parse_args()
    base=dict(synthetic_only=True,model_calls=0,railway_actions=0)
    args.report.write_text(json.dumps(base|{'status':'RUNNING'},indent=2)+'\n')
    result=dict(base)
    try:result=run(args,result)
    except BaseException as error:
        result.update(status='FAIL',error_type=type(error).__name__)
        if isinstance(error,KeyUnavailable):result['keychain_osstatus']=error.status
        args.report.write_text(json.dumps(result,indent=2)+'\n')
        raise
    args.report.write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result,indent=2),flush=True)


if __name__=='__main__':main()
