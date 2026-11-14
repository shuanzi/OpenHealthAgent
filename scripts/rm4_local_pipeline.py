"""Validation-only Swift phone -> local relay -> signed Mac owner/worker pipeline."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import select
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import uuid

from rm3_build_native import native_source_hashes, native_entitlements

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'services/health-server'))
import uvicorn
from health_server.mac_config import MacConfig
from health_server.mac_keys import NativeKeys, KeyUnavailable
from health_server.mac_relay import MacPuller, RelayClient
from health_server.mac_store import MacWarehouse
from health_server.relay_config import RelayConfig
from health_server.relay_crypto import b64
from health_server.relay_queue import RelayQueue
from health_server.relay_api import RelayApp
from health_server.relay_runtime import RelayProtocol


def uid():
    return str(uuid.uuid4())


def eventually(fn, *, timeout=45):
    start = time.monotonic()
    while time.monotonic() - start < timeout:
        value = fn()
        if value:
            return value
        time.sleep(.2)
    raise RuntimeError('synthetic local pipeline timed out')


class PhoneProbe:
    def __init__(self, binary):
        self.process = subprocess.Popen([str(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                        stderr=subprocess.PIPE, text=True, bufsize=1, env={})

    def command(self, action, **kwargs):
        process = self.process
        if process.poll() is not None:
            raise RuntimeError('phone probe stopped')
        process.stdin.write(json.dumps(dict(action=action, **kwargs), separators=(',', ':')) + '\n')
        process.stdin.flush()
        ready, _, _ = select.select([process.stdout], [], [], 40)
        if not ready:
            raise RuntimeError('phone probe command deadline exceeded')
        line = process.stdout.readline()
        try:
            reply = json.loads(line)
        except (ValueError, TypeError):
            raise RuntimeError('phone probe emitted invalid response') from None
        if not isinstance(reply, dict) or reply.get('ok') is not True:
            raise RuntimeError('phone probe rejected synthetic command: ' + str(reply.get('category', 'invalid')))
        return reply

    def stop(self):
        p = self.process
        if p.poll() is None:
            try:
                self.command('quit')
                output, errors = p.communicate(timeout=5)
            except Exception:
                p.terminate()
                try: output, errors = p.communicate(timeout=5)
                except subprocess.TimeoutExpired:
                    p.kill(); output, errors = p.communicate()
        else:
            output, errors = p.communicate(timeout=5)
        if output:
            raise RuntimeError('phone probe emitted unexpected output')
        if errors:
            raise RuntimeError('phone probe emitted diagnostics')
        if p.returncode != 0:
            raise RuntimeError('phone probe failed')


def phone_entry(directory, batch_id):
    path = directory / (batch_id + '.plist')
    with path.open('rb') as stream:
        value = plistlib.load(stream)
    assert value['id'] == batch_id
    return value


def warehouse_counts(warehouse):
    with warehouse.transaction() as db:
        return {
            'facts': db.execute('SELECT count(*) FROM health_samples').fetchone()[0],
            'batches': db.execute('SELECT count(*) FROM rm3_batches').fetchone()[0],
            'jobs_done': db.execute("SELECT count(*) FROM rm3_jobs WHERE state='done'").fetchone()[0],
            'receipts_posted': db.execute('SELECT count(*) FROM rm3_receipts WHERE posted=1').fetchone()[0],
            'worker_audit': db.execute("SELECT count(*) FROM audit_log WHERE action='worker.task.complete'").fetchone()[0],
            'full_sync': db.execute('PRAGMA synchronous').fetchone()[0] >= 2,
        }


def verify_native(build, *, include_boundary=False):
    native = json.loads((build / 'build.json').read_text())
    if native.get('source_sha256') != native_source_hashes():
        raise RuntimeError('native build source hash differs from current checkout')
    products = ['MacKeychainBridge', 'MacSyntheticWorker']
    if include_boundary:
        products.append('MacWorkerBoundaryProbe')
    for name in products:
        executable = Path(native['products'][name])
        if hashlib.sha256(executable.read_bytes()).hexdigest() != native['executable_sha256'][name]:
            raise RuntimeError('native executable hash differs from build manifest')
        subprocess.run(['codesign', '--verify', '--strict', str(executable.parent.parent.parent)],
                       check=True, capture_output=True, timeout=20)
        displayed = subprocess.run(['codesign', '--display', '--entitlements', ':-', str(executable)],
                                   check=True, capture_output=True, timeout=20)
        role = 'owner' if name == 'MacKeychainBridge' else 'worker'
        expected, groups = native_entitlements(plistlib.loads(displayed.stdout), role)
        if (plistlib.loads(displayed.stdout) != expected or groups['owner'] != native['owner_group']
                or groups['worker'] != native['worker_group']):
            raise RuntimeError('native entitlement mismatch')
    return native


def run(native_build, phone_binary, report):
    report.write_text(json.dumps({'status': 'STARTING', 'scope': 'local-synthetic',
                                  'model_calls': 0}, indent=2) + '\n')
    if not __debug__:
        raise RuntimeError('optimized Python disables validation assertions')
    if not phone_binary.is_file():
        raise RuntimeError('phone probe is not built')
    phone_sources = [ROOT / 'packages/relay-security/Package.swift'] + list(
        (ROOT / 'packages/relay-security/Sources/RelayPhone').glob('*.swift')) + list(
        (ROOT / 'packages/relay-security/Sources/RelaySecurity').glob('*.swift')) + [
        ROOT / 'packages/relay-security/Sources/PhoneSyntheticProbe/main.swift']
    if phone_binary.stat().st_mtime_ns < max(path.stat().st_mtime_ns for path in phone_sources):
        raise RuntimeError('phone probe predates its current sources; rebuild before acceptance')
    native = verify_native(native_build)
    result = {'status': 'RUNNING', 'scope': 'local-synthetic', 'model_calls': 0,
              'phone_keychain_protection_proven': False, 'machine_sleep_proven': False,
              'railway_deployed': False, 'native_build_source_sha256': native['source_sha256'],
              'phone_probe_executable_sha256': hashlib.sha256(phone_binary.read_bytes()).hexdigest()}
    report.write_text(json.dumps(result, indent=2) + '\n')
    warehouse_id = uid()
    ids = {purpose: uid() for purpose in ('warehouse', 'recipient', 'receipt', 'consumer', 'worker')}
    helper = Path(native['products']['MacKeychainBridge'])
    keys = NativeKeys(helper, warehouse_id)
    recovery_fd, recovery_name = tempfile.mkstemp(prefix='oha-rm4-keychain-cleanup-', suffix='.json')
    recovery = Path(recovery_name)
    with os.fdopen(recovery_fd, 'w') as recovery_file:
        json.dump({'warehouse_id': warehouse_id, 'helper': str(helper),
                   'items': [{'purpose': p, 'key_id': k} for p,k in ids.items()]}, recovery_file)
        recovery_file.flush(); os.fsync(recovery_file.fileno())
    phone = None; owner = None; relay = None; relay_thread = None; relay_socket = None
    try:
        for purpose, key_id in ids.items():
            keys.create(purpose, key_id)
        with tempfile.TemporaryDirectory(prefix='oha-rm4-local-') as temporary:
            root = Path(temporary)
            phone_root = root / 'phone'
            relay_socket = socket.create_server(('127.0.0.1', 0))
            relay_origin = 'http://127.0.0.1:' + str(relay_socket.getsockname()[1])
            owner_socket = socket.create_server(('127.0.0.1', 0))
            owner_port = owner_socket.getsockname()[1]
            owner_socket.close()
            now = int(time.time())
            clock = [now]
            phone = PhoneProbe(phone_binary)
            upload = os.urandom(32)
            upload_principal, upload_key_id = uid(), uid()
            epoch = uid()
            public = phone.command('setup', root=str(phone_root), origin=relay_origin,
                warehouse_id=warehouse_id, pairing_epoch=epoch,
                recipient_key_id=ids['recipient'], receipt_key_id=ids['receipt'],
                recipient_public=b64(keys.public('recipient', ids['recipient'])),
                receipt_public=b64(keys.public('receipt', ids['receipt'])),
                upload_principal_id=upload_principal, upload_key_id=upload_key_id)
            pairing = dict(warehouse_id=warehouse_id, device_id=public['device_id'], pairing_epoch=epoch,
                           recipient_key_id=ids['recipient'], receipt_key_id=ids['receipt'],
                           device_signing_key_id=public['device_signing_key_id'],
                           recipient_public=b64(keys.public('recipient', ids['recipient'])),
                           receipt_public=b64(keys.public('receipt', ids['receipt'])),
                           device_public=public['device_public'])
            owner_config_data = dict(profile='relay-mac-synthetic', synthetic_only=True,
                root=str(root / 'warehouse'), warehouse_id=warehouse_id, key_ids=ids,
                consumer_principal_id=uid(), relay_origin=relay_origin,
                helper=str(helper), port=owner_port, pairings=[pairing])
            owner_config = MacConfig.from_mapping(owner_config_data)
            MacWarehouse.initialize(owner_config, keys)
            warehouse = MacWarehouse(owner_config, keys)
            relay_data = dict(profile='relay-synthetic', synthetic_only=True,
                warehouse_id=warehouse_id, volume_id=uid(), pairings=[pairing], credentials=[
                    dict(principal_id=upload_principal, key_id=upload_key_id, role='upload',
                         warehouse_id=warehouse_id, device_id=pairing['device_id'],
                         pairing_epoch=epoch, secret=b64(upload)),
                    dict(principal_id=owner_config.consumer_principal_id, key_id=ids['consumer'], role='consumer',
                         warehouse_id=warehouse_id, secret=b64(keys.load('consumer', ids['consumer']))),
                ])
            relay_config = RelayConfig.from_mapping(relay_data, root / 'relay')
            RelayQueue.initialize(relay_config)
            queue = RelayQueue(relay_config, clock=lambda: clock[0])
            relay = uvicorn.Server(uvicorn.Config(RelayApp(queue), http=RelayProtocol, lifespan='off',
                access_log=False, log_level='critical', headers=[('connection', 'close')]))
            relay_thread = threading.Thread(target=lambda: relay.run(sockets=[relay_socket]), daemon=True)
            relay_thread.start()
            eventually(lambda: relay.started, timeout=10)
            phone.command('activate', upload_key=b64(upload))
            sentinel = 'RM4_PRIVATE_' + uuid.uuid4().hex
            batch_id = uid()
            batch = {'batch_id': batch_id, 'device_id': pairing['device_id'], 'source': 'healthkit',
                     'sent_at': '2026-11-09T08:00:00Z', 'samples': [
                         {'external_uuid': uid(), 'metric_type': 'steps',
                          'original_type': 'HKQuantityTypeIdentifierStepCount', 'operation': 'upsert',
                          'value': 1234, 'unit': 'count', 'start_time': '2026-11-09T06:00:00Z',
                          'end_time': '2026-11-09T07:00:00Z', 'metadata': {'synthetic_sentinel': sentinel}}
                     ]}
            queued = phone.command('enqueue', batch=json.dumps(batch, separators=(',', ':')), checkpoint='synthetic-checkpoint')
            assert queued['batch_id'] == batch_id and queued['state']['unconfirmed'] == 1
            before = phone.command('sync')['state']
            assert before['pending'] == 1 and before['awaiting_mac'] == 0
            with queue.transaction() as db:
                assert db.execute('SELECT count(*) FROM envelopes').fetchone()[0] == 0
            assert warehouse_counts(warehouse)['facts'] == 0
            phone.command('commit_checkpoint', batch_id=batch_id)
            first = phone.command('sync')['state']
            assert first['pending'] == 0 and first['awaiting_mac'] == 1 and first['unconfirmed'] == 1
            entry = phone_entry(phone_root, batch_id)
            first_envelope = entry['envelopeID']
            with queue.transaction() as db:
                assert db.execute("SELECT state FROM envelopes WHERE id=?", (first_envelope,)).fetchone()[0] == 'queued'
                db.execute('UPDATE envelopes SET expires_at=? WHERE id=?', (now - 1, first_envelope))
            assert warehouse_counts(warehouse)['facts'] == 0
            result['a1_retains_phone_and_mac_empty'] = True
            phone.command('reopen')
            # A synthetic shortened TTL makes the status request return 410 without waiting 72 hours.
            renewed = phone.command('sync', now=now + 65)['state']
            entry = phone_entry(phone_root, batch_id)
            assert renewed['unconfirmed'] == 1 and entry['envelopeID'] != first_envelope
            new_envelope = entry['envelopeID']
            uploaded = phone.command('sync', now=now + 66)['state']
            assert uploaded['awaiting_mac'] == 1 and uploaded['unconfirmed'] == 1
            result['expired_envelope_renewed_same_batch'] = True
            owner_config_file = root / 'owner.json'
            owner_config_file.write_text(json.dumps(owner_config_data))
            owner_config_file.chmod(0o600)
            owner = subprocess.Popen([sys.executable, '-m', 'health_server.mac_runtime', '--config', str(owner_config_file)],
                cwd=root, env={'PATH':'/usr/bin:/bin', 'PYTHONPATH':str(ROOT/'services/health-server')},
                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            def committed():
                with queue.transaction() as db:
                    row = db.execute('SELECT state FROM envelopes WHERE id=?',(new_envelope,)).fetchone()
                    return row is not None and row[0]=='committed'
            eventually(committed, timeout=120)
            assert warehouse_counts(warehouse)['facts'] == 1
            worker_config = dict(synthetic=True, warehouse_id=warehouse_id, key_id=ids['worker'],
                                 origin='http://127.0.0.1:' + str(owner_port), once=True)
            worker = subprocess.run([native['products']['MacSyntheticWorker'], '--synthetic-worker',
                json.dumps(worker_config)], cwd=root, env={}, capture_output=True, timeout=80)
            assert worker.returncode == 0 and not worker.stdout and not worker.stderr
            owner.terminate(); output, errors = owner.communicate(timeout=90)
            assert owner.returncode in (0, -signal.SIGTERM) and not output and not errors
            owner = None
            counts = warehouse_counts(warehouse)
            assert counts['facts'] == counts['batches'] == counts['jobs_done'] == counts['worker_audit'] == 1
            assert counts['receipts_posted'] == 1 and counts['full_sync']
            result['mac_native_commit_and_worker'] = counts
            # Simulate completed receipt marker retention ending before this phone fetched A2.
            # A 404 is not success: the same protected batch must remain until a new A2.
            with queue.transaction() as db:
                db.execute('DELETE FROM envelopes WHERE id=?', (new_envelope,))
            clock[0] = now + 127
            first_missing = phone.command('sync', now=now + 127)['state']
            assert first_missing['unconfirmed'] == 1
            clock[0] = now + 1028
            second_missing = phone.command('sync', now=now + 1028)['state']
            entry = phone_entry(phone_root, batch_id)
            assert second_missing['unconfirmed'] == 1 and entry['envelopeID'] not in (first_envelope, new_envelope)
            final_envelope = entry['envelopeID']
            clock[0] = now + 1029
            uploaded = phone.command('sync', now=now + 1029)['state']
            assert uploaded['awaiting_mac'] == 1 and uploaded['unconfirmed'] == 1
            # One direct Mac cycle exercises long-lived SQLCipher idempotency after the owner exits.
            consumer = RelayClient(relay_origin, owner_config.consumer_principal_id, ids['consumer'],
                                   lambda: keys.load('consumer', ids['consumer']), clock=lambda: clock[0])
            puller = MacPuller(warehouse, client=consumer)
            eventually(lambda: puller.cycle() == 0 and puller.state == 'stored', timeout=20)
            with queue.transaction() as db:
                assert db.execute('SELECT state FROM envelopes WHERE id=?',(final_envelope,)).fetchone()[0] == 'committed'
            assert warehouse_counts(warehouse)['facts'] == 1
            before_a2 = phone.command('reopen')['state']
            assert before_a2['unconfirmed'] == 1
            clock[0] = now + 1090
            complete = phone.command('sync', now=now + 1090)['state']
            assert complete['unconfirmed'] == 0 and complete['has_a2']
            assert not (phone_root / (batch_id + '.plist')).exists()
            result['retained_until_new_valid_a2'] = True
            result['mac_idempotent_across_envelopes'] = True
            result['phone_store_reopen_recovered'] = True
            assert not any(sentinel.encode() in p.read_bytes() for p in relay_config.root.iterdir() if p.is_file())
            for path in owner_config.root.iterdir():
                if path.is_file(): assert sentinel.encode() not in path.read_bytes()
            result['relay_and_cipher_files_exclude_private_sentinel'] = True
            phone.stop(); phone = None
    finally:
        original = sys.exception()
        cleanup_failure = None
        if phone is not None:
            try: phone.stop()
            except Exception as error:
                cleanup_failure = error
        if owner is not None:
            if owner.poll() is None: owner.terminate()
            try: owner.communicate(timeout=90)
            except subprocess.TimeoutExpired: owner.kill(); owner.communicate()
        if relay is not None: relay.should_exit = True
        if relay_thread is not None:
            relay_thread.join(10)
            if relay_thread.is_alive():
                cleanup_failure = RuntimeError('local relay did not stop')
        if relay_socket is not None: relay_socket.close()
        cleanup = []
        for purpose, key_id in reversed(list(ids.items())):
            try:
                keys.delete(purpose, key_id)
                try: keys.load(purpose, key_id)
                except KeyUnavailable as error: assert error.status == -25300
                else: raise RuntimeError('synthetic key survived cleanup')
            except Exception:
                cleanup.append({'purpose': purpose, 'key_id': key_id})
        if cleanup:
            result['cleanup_pending'] = True
            report.write_text(json.dumps(result, indent=2) + '\n')
            raise RuntimeError('synthetic Keychain cleanup incomplete; recovery journal retained at ' + str(recovery))
        result['cleanup_pending'] = False
        result['synthetic_keys_deleted'] = True
        recovery.unlink()
        if cleanup_failure is not None and original is None:
            raise RuntimeError('phone probe cleanup failed') from cleanup_failure
    result['status'] = 'PASS'
    report.write_text(json.dumps(result, indent=2) + '\n')
    return result


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--native-build', type=Path, required=True)
    parser.add_argument('--phone-binary', type=Path, required=True)
    parser.add_argument('--report', type=Path, required=True)
    args = parser.parse_args()
    result = run(args.native_build, args.phone_binary, args.report)
    print('RM4 local synthetic pipeline: ' + result['status'])


if __name__ == '__main__':
    main()
