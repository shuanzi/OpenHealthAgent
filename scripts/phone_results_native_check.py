"""Normal synthetic result loop with a signed Mac owner, worker and Swift phone."""
import argparse
from contextlib import ExitStack, closing, contextmanager
import hashlib
import json
import os
from pathlib import Path
import plistlib
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import uuid

import uvicorn

from rm3_native_pipeline import wait_for
from rm4_local_pipeline import PhoneProbe, phone_entry, verify_native
from rm5_mac_evidence import readonly
from health_server.mac_config import MacConfig, RESULTS_PROFILE
from health_server.mac_jobs import deterministic_result
from health_server.mac_keys import KeyUnavailable, NativeKeys
from health_server.mac_relay import RelayClient
from health_server.mac_store import MacWarehouse
from health_server.relay_api import RelayApp
from health_server.relay_config import RelayConfig, parse_pairing
from health_server.relay_crypto import b64, canonical, verify_receipt, verify_result
from health_server.relay_queue import RelayQueue
from health_server.relay_runtime import RelayProtocol

ROOT = Path(__file__).resolve().parents[1]


def uid():
    return str(uuid.uuid4())


def digest(value):
    return hashlib.sha256(value if isinstance(value, bytes) else value.encode()).hexdigest()


def private_json(path, value):
    with path.open('x') as output:
        json.dump(value, output)
        output.flush()
        os.fsync(output.fileno())


def check_keys(keys, ids, journal, evidence):
    errors = []
    for purpose, key_id in ids.items():
        try:
            keys.delete(purpose, key_id)
            try:
                if purpose == 'result_signing':
                    keys.public(purpose, key_id)
                else:
                    keys.load(purpose, key_id)
            except KeyUnavailable as error:
                if error.status == -25300:
                    continue
                raise
            raise RuntimeError('synthetic key remains')
        except Exception:
            errors.append(purpose)
    evidence['native_keys_deleted'] = not errors
    if errors:
        evidence['key_cleanup_pending_purposes'] = errors
        print('Synthetic key cleanup journal: ' + str(journal), file=sys.stderr)
    else:
        journal.unlink()


@contextmanager
def temporary_scope(parent, evidence):
    root = None
    try:
        with tempfile.TemporaryDirectory(prefix='oha-phone-results-', dir=parent) as temporary:
            root = Path(temporary)
            yield root
    finally:
        evidence['temporary_files_deleted'] = root is not None and not root.exists()


def stop(process):
    if process.poll() is None:
        process.terminate()
    try:
        out, err = process.communicate(timeout=48)
    except subprocess.TimeoutExpired:
        process.kill()
        process.communicate()
        raise RuntimeError('owner shutdown deadline exceeded') from None
    if out or err or process.returncode not in (0, -15):
        raise RuntimeError('synthetic owner did not exit quietly')


def require_owner_port_closed(port):
    with socket.socket() as client:
        client.settimeout(1)
        if client.connect_ex(('127.0.0.1',port)) == 0:
            raise RuntimeError('synthetic owner loopback still listening')


def stop_relay(server, thread):
    server.should_exit = True
    thread.join(10)
    if thread.is_alive():
        raise RuntimeError('relay shutdown deadline exceeded')


def check_result_storage(root, phone_root, receipt, ciphertext, markers):
    owner = '.'.join(receipt[name] for name in ('warehouse_id','device_id','pairing_epoch'))
    result_file = phone_root.with_suffix('.results')/(owner + '.plist')
    with result_file.open('rb') as stream:
        state = plistlib.load(stream)
    cache = state['cache']
    anchor = cache['anchor']
    binding = anchor['binding']
    if (cache['bytes'] != ciphertext or anchor not in state['anchors']
            or binding['commitID'] != receipt['commit_id']
            or binding['envelopeID'] != receipt['envelope_id']
            or binding['envelopeSHA256'] != receipt['envelope_sha256']):
        raise RuntimeError('phone result cache and A2 anchor do not match')
    for file in root.rglob('*'):
        if file.is_file():
            data = file.read_bytes()
            if any(marker in data for marker in markers):
                raise RuntimeError('synthetic plaintext or credential sentinel detected')


def batches(device, sentinel):
    def item(start, end):
        return dict(external_uuid=uid(), operation='upsert', start_time=start+'Z',
                    end_time=end+'Z', metadata={'synthetic_sentinel': sentinel})

    def sample(start, end, value):
        return item(start, end) | dict(metric_type='steps', unit='count', value=value,
                                       original_type='HKQuantityTypeIdentifierStepCount')

    def sleep(start, end):
        return item(start, end) | {'stage':'rem'}

    def batch(steps, segments):
        return dict(batch_id=uid(), device_id=device, source='healthkit', sent_at='2026-11-13T00:00:00Z',
                    samples=[steps], sleep_segments=[segments])

    return [
        (batch(sample('2026-11-08T09:00:00', '2026-11-08T09:01:00', 1234),
               sleep('2026-11-08T01:00:00', '2026-11-08T02:00:00')),
         [{'date':'2026-11-08','steps_x100':123400,'sleep_centi_hours':100}]),
        (batch(sample('2026-11-10T09:00:00', '2026-11-10T09:01:00', 0),
               sleep('2026-11-12T01:00:00', '2026-11-12T01:00:01')),
         [{'date':'2026-11-10','steps_x100':0,'sleep_centi_hours':None},
          {'date':'2026-11-12','steps_x100':None,'sleep_centi_hours':0}]),
    ]


def run(args, evidence):
    if not __debug__:
        raise RuntimeError('optimized Python bypasses required checks')
    native = verify_native(args.native_build, include_boundary=True)
    source = ROOT/'packages/relay-security'
    phone_sources = [source/'Package.swift', *source.glob('Sources/**/*.swift')]
    if args.phone_binary.stat().st_mtime_ns < max(p.stat().st_mtime_ns for p in phone_sources):
        raise RuntimeError('phone binary predates current sources')
    evidence.update(native_executable_sha256=native['executable_sha256'],
                    phone_binary_sha256=digest(args.phone_binary.read_bytes()))

    helper = Path(native['products']['MacKeychainBridge'])
    warehouse_id = uid()
    ids = {purpose:uid() for purpose in ('warehouse','recipient','receipt','consumer','worker','result_signing')}
    keys = NativeKeys(helper, warehouse_id)
    journal = args.report.with_name(args.report.name + '.local-cleanup.json')
    private_json(journal, dict(helper=str(helper), warehouse_id=warehouse_id,
                              items=[dict(purpose=p, key_id=k) for p,k in ids.items()]))
    with ExitStack() as scope:
        scope.callback(check_keys, keys, ids, journal, evidence)
        root = scope.enter_context(temporary_scope(args.data_parent, evidence))
        evidence['checks'] = checks = {}
        evidence['batches'] = verified = []
        for purpose, key_id in ids.items():
            keys.create(purpose, key_id)
        result_public = keys.public('result_signing', ids['result_signing'])
        try:
            keys.load('result_signing', ids['result_signing'])
        except KeyUnavailable as error:
            assert error.status is None
        else:
            raise RuntimeError('result private key export accepted')
        checks['native_result_private_export_denied'] = True

        relay_socket = scope.enter_context(socket.create_server(('127.0.0.1', 0)))
        origin = 'http://127.0.0.1:' + str(relay_socket.getsockname()[1])
        with socket.create_server(('127.0.0.1', 0)) as owner_socket:
            port = owner_socket.getsockname()[1]
        epoch, principal, upload_id = uid(), uid(), uid()
        upload = os.urandom(32)
        phone_root = root/'phone'
        phone = PhoneProbe(args.phone_binary.resolve())
        scope.callback(phone.stop)
        public = phone.command(
            'setup', root=str(phone_root), origin=origin, warehouse_id=warehouse_id,
            pairing_epoch=epoch, recipient_key_id=ids['recipient'], receipt_key_id=ids['receipt'],
            recipient_public=b64(keys.public('recipient', ids['recipient'])),
            receipt_public=b64(keys.public('receipt', ids['receipt'])),
            result_signing_key_id=ids['result_signing'], result_signing_public=b64(result_public),
            upload_principal_id=principal, upload_key_id=upload_id,
        )
        pairing = {name:public[name] for name in ('device_id','device_signing_key_id','device_public',
                                                   'result_recipient_key_id','result_recipient_public')}
        pairing.update(warehouse_id=warehouse_id, pairing_epoch=epoch, recipient_key_id=ids['recipient'],
                       receipt_key_id=ids['receipt'], recipient_public=b64(keys.public('recipient',ids['recipient'])),
                       receipt_public=b64(keys.public('receipt',ids['receipt'])), result_signing_key_id=ids['result_signing'],
                       result_signing_public=b64(result_public))
        config_map = dict(profile=RESULTS_PROFILE, synthetic_only=True, root=str(root/'warehouse'),
                          warehouse_id=warehouse_id, key_ids=ids, consumer_principal_id=uid(),
                          relay_origin=origin, helper=str(helper), port=port, pairings=[pairing])
        config = MacConfig.from_mapping(config_map)
        MacWarehouse.initialize(config, keys)
        config_file = root/'owner.json'
        private_json(config_file, config_map)
        consumer = keys.load('consumer',ids['consumer'])
        relay_config = RelayConfig.from_mapping(dict(profile='relay-results-synthetic',synthetic_only=True,
            warehouse_id=warehouse_id,volume_id=uid(),pairings=[pairing], credentials=[
                dict(principal_id=principal,key_id=upload_id,role='upload',warehouse_id=warehouse_id,
                     device_id=pairing['device_id'],pairing_epoch=epoch,secret=b64(upload)),
                dict(principal_id=config.consumer_principal_id,key_id=ids['consumer'],role='consumer',
                     warehouse_id=warehouse_id,secret=b64(consumer)),
            ]),root/'relay')
        RelayQueue.initialize(relay_config)
        server = uvicorn.Server(uvicorn.Config(RelayApp(RelayQueue(relay_config)), http=RelayProtocol,
            ws='none', lifespan='off', access_log=False, log_level='critical', headers=[('connection','close')]))
        thread = threading.Thread(target=lambda:server.run(sockets=[relay_socket]), daemon=True)
        thread.start()
        scope.callback(stop_relay, server, thread)
        wait_for(lambda:server.started,10)

        boundary_config = dict(warehouse_id=warehouse_id,db_key_id=ids['warehouse'],worker_key_id=ids['worker'],
            owner_group=native['owner_group'],db_path=str(config.root/'warehouse.db'),owner_helper=str(helper),
            recipient_key_id=ids['recipient'],result_signing_key_id=ids['result_signing'])
        boundary = subprocess.run([native['products']['MacWorkerBoundaryProbe']],
            input=canonical(boundary_config), capture_output=True, timeout=25, env={})
        assert boundary.returncode == 0 and not boundary.stderr
        isolation = json.loads(boundary.stdout)
        assert set(isolation) == {'own_worker_key_available','owner_key_denied','database_read_denied',
                                  'owner_helper_denied','launch_services_channel_denied','result_signing_key_denied'}
        assert all(value is True for value in isolation.values())
        checks['signed_worker_isolation'] = isolation

        phone.command('activate',upload_key=b64(upload))
        assert phone.command('results')['availability'] == 'noResult'
        read = RelayClient(origin,principal,upload_id,lambda:upload)
        pairing = parse_pairing(pairing)
        sentinel = 'OHA_RESULT_SYNTHETIC_PLAINTEXT_' + uuid.uuid4().hex
        previous = None
        for index,(batch,expected) in enumerate(batches(pairing.device_id,sentinel),start=1):
            phone.command('enqueue',batch=canonical(batch).decode(),checkpoint='result-synthetic')
            phone.command('commit_checkpoint',batch_id=batch['batch_id'])
            a1 = phone.command('sync')['state']
            assert a1['awaiting_mac'] == 1 and a1['unconfirmed'] == 1
            upload_wire = phone_entry(phone_root,batch['batch_id'])['envelope']
            eid = json.loads(upload_wire)['header']['envelope_id']
            env = {'PATH':'/usr/bin:/bin','PYTHONPATH':str(ROOT/'services/health-server')}
            owner = subprocess.Popen([sys.executable,'-m','health_server.mac_runtime','--config',str(config_file)],
                cwd=root,env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
            scope.callback(stop,owner)
            def a2():
                status = read.request('GET','/relay/v1/envelopes/'+eid)
                return status if status['status']=='committed' else None
            receipt_status = wait_for(a2,90)
            receipt = receipt_status['receipt']
            verify_receipt(canonical(receipt),upload_wire,pairing)
            def released():
                state = phone.command('sync')['state']
                return state if state['unconfirmed']==0 and state['has_a2'] else None
            wait_for(released,90)
            assert not (phone_root/(batch['batch_id']+'.plist')).exists()
            waiting = phone.command('results',refresh=True)
            if previous is None:
                assert waiting['availability']=='waiting' and 'result' not in waiting
            else:
                assert waiting['waiting_for_more_recent'] and waiting['result']==previous

            commit = receipt['commit_id']
            with readonly(config,keys) as db:
                assert db.execute('SELECT state FROM rm3_jobs WHERE commit_id=?',(commit,)).fetchone()==('queued',)
                assert db.execute('SELECT count(*) FROM rm3_result_completions').fetchone()==(index-1,)
            worker_config = dict(synthetic=True,warehouse_id=warehouse_id,key_id=ids['worker'],
                                 origin='http://127.0.0.1:'+str(port),once=True)
            worker = subprocess.run([native['products']['MacSyntheticWorker'],'--synthetic-worker',json.dumps(worker_config)],
                                    cwd=root,env={},capture_output=True,timeout=80)
            assert worker.returncode==0 and not worker.stdout and not worker.stderr

            def published():
                with readonly(config,keys) as db:
                    return db.execute('SELECT ciphertext,expires_at FROM rm3_result_deliveries '
                                      'WHERE commit_id=? AND published=1',(commit,)).fetchone()
            ciphertext,deadline = wait_for(published,30)
            relay_result = read.request('GET','/relay/v1/envelopes/'+eid+'/result')
            assert canonical(relay_result)==ciphertext
            assert verify_result(ciphertext,pairing)['header']['expires_at']==deadline
            assert int(time.time())<deadline<=receipt_status['receipt_expires_at']
            if index==2:
                # Keep the relay running while the Mac owner and the once
                # worker are gone. The second result is still fresh to Swift.
                assert phone.command('results')['result']==previous
                stop(owner)
                require_owner_port_closed(port)
            ready = phone.command('results',refresh=True)
            assert ready['availability']=='ready' and not ready['waiting_for_more_recent']
            result = ready['result']
            assert result['commit_id']==commit and result['envelope_id']==eid and result['daily_metrics']==expected
            with readonly(config,keys) as db:
                completed_at,ctx,worker_result = db.execute(
                    'SELECT c.completed_at,j.context,j.result FROM rm3_jobs j '
                    'JOIN rm3_result_completions c ON c.job_id=j.id WHERE j.commit_id=? AND j.state=\'done\'',
                    (commit,)).fetchone()
                assert result['completed_at']==completed_at
                assert worker_result==canonical(deterministic_result(json.loads(ctx)))
                assert db.execute("SELECT count(*) FROM audit_log WHERE action='relay.batch.commit' AND resource_id=?",
                                  (commit,)).fetchone()==(1,)
                assert db.execute("SELECT count(*) FROM audit_log WHERE action='relay.result.publish' AND resource_id=?",
                                  (commit,)).fetchone()==(1,)
                cipher = db.execute('PRAGMA cipher_version').fetchone()[0]
            verified.append(dict(batch_number=index,commit_sha256=digest(commit),envelope_id_sha256=digest(eid),
                result_sha256=digest(ciphertext),received_metrics=expected,completion_and_audits_matched=True))
            previous = result
            if index==1:
                stop(owner)
                require_owner_port_closed(port)
        checks.update(a1_retained=True,a2_released_before_worker=True,old_result_while_waiting=True,
                      native_worker_completed=True,result_ciphertext_matches_relay=True,
                      completed_at_matches_mac=True,latest_result_verified_by_swift=True,sqlcipher=cipher,
                      second_first_successful_swift_read_after_owner_worker_stop=True)
        assert not (config.root/'warehouse.db').read_bytes().startswith(b'SQLite format 3')
        with closing(sqlite3.connect((config.root/'warehouse.db').as_uri()+'?mode=ro',uri=True)) as db:
            try:
                db.execute('SELECT name FROM sqlite_master').fetchall()
            except sqlite3.DatabaseError:
                checks['unkeyed_sqlite_rejected'] = True
            else:
                raise RuntimeError('unkeyed SQLCipher readable')
        check_result_storage(root,phone_root,receipt,ciphertext,
            (sentinel.encode(),consumer,upload,b64(consumer).encode(),b64(upload).encode(),
             b'steps_x100',b'sleep_centi_hours'))
        checks['phone_ciphertext_cache_and_a2_anchor_matched'] = True
        checks['local_scope_files_sentinel_scan_passed'] = True

    if not evidence['temporary_files_deleted'] or not evidence['native_keys_deleted']:
        raise RuntimeError('synthetic cleanup incomplete')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--native-build',type=Path,required=True)
    parser.add_argument('--phone-binary',type=Path,required=True)
    parser.add_argument('--report',type=Path,required=True)
    parser.add_argument('--data-parent',type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    args.report = args.report.resolve()
    evidence = dict(status='RUNNING', data_class='synthetic', model_calls=0,
                    transport='loopback HTTP / Swift protocol client', physical_iphone_https='NOT_RUN',
                    phone_client_key_storage='Swift CLI MemoryKeys', physical_iphone_keychain='NOT_RUN',
                    exceptions_recovery='NOT_RUN')
    private_json(args.report,evidence)
    try:
        run(args,evidence)
        evidence['status'] = 'PASS'
    except Exception as error:
        evidence.update(status='FAIL',error=type(error).__name__)
        if isinstance(error,KeyUnavailable):
            evidence['keychain_osstatus'] = error.status
        raise
    finally:
        args.report.write_text(json.dumps(evidence,indent=2)+'\n')
    print(json.dumps({'status':evidence['status'],'batches':len(evidence['batches'])}))


if __name__ == '__main__':
    main()
