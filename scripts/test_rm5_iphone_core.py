"""Report and input gates for the native normal-path driver; no device/network access."""
import copy
import hashlib
import json
import plistlib
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch
import argparse
import subprocess

import rm5_iphone_core as native


class NativeEntryTests(unittest.TestCase):
    def setUp(self):
        self.raw = native.rehearsal_offer()
        self.offer = json.loads(self.raw)
        self.session = str(uuid.uuid4())
        self.build_id = str(uuid.uuid4())
        enrollment = {'protocol': 'oha-relay-device-enrollment-v1',
                      'warehouse_id': self.offer['warehouse_id'], 'pairing_epoch': self.offer['pairing_epoch'],
                      'device_public': self.offer['recipient_public']}
        for name in ('device_id', 'device_signing_key_id', 'upload_principal_id', 'upload_key_id'):
            enrollment[name] = str(uuid.uuid4())
        self.status = {'session': self.session, 'build_id': self.build_id, 'mode': 'prepare', 'events': [
            {'stage': 'started'}, {'stage': 'build_observed'}, {'stage': 'prepared', 'enrollment': enrollment,
                                   'fingerprint': hashlib.sha256(self.raw.encode()).hexdigest()},
            {'stage': 'credential_input', 'status': 'PASS'},
            {'stage': 'preparation_complete', 'network_activation': False},
            {'stage': 'cleanup', 'status': 'PASS'}]}

    def physical(self):
        self.offer['origin'] = 'https://synthetic-test.up.railway.app'
        self.raw = native.canonical(self.offer)
        self.status['mode'] = 'physical'
        self.status['events'][2]['fingerprint'] = hashlib.sha256(self.raw.encode()).hexdigest()
        self.status['events'][4:5] = [
            {'stage': 'https_started'},
            {'stage': 'queued_observed', 'pending': 2, 'awaiting': 0, 'attention': 0, 'title': '正在同步'},
            {'stage': 'a1_retained', 'pending': 2, 'title': '云端已收件，等待 Mac'},
            {'stage': 'a2_released', 'pending': 0, 'title': 'Mac 已入库'}, {'stage': 'phone_complete'}]
        self.status['events'].insert(3, {'stage': 'awaiting_credential'})

    def report(self, code=0):
        return native.result(self.status, self.session, self.raw, code, self.build_id)

    def command_session(self, root):
        native.private_json(root / 'session.json', {'mode': 'physical', 'device': 'test', 'session': self.session,
                                                  'provenance': {'build_id': self.build_id}})

    def stage(self, name, **fields):
        return {'build_id': self.build_id, 'events': [{'stage': 'build_observed'}, {'stage': name, **fields}]}

    def test_mismatched_or_absent_runtime_build_never_passes(self):
        self.physical()
        for value in (str(uuid.uuid4()), None):
            with self.subTest(value=value):
                self.status['build_id'] = value
                self.assertEqual(self.report()['entry_status'], 'FAIL')

    def test_offline_preparation_never_passes_https_or_backend(self):
        report = self.report()
        self.assertEqual(report['entry_status'], 'PASS')
        for name in ('phone_https', 'mac_sqlcipher_and_worker'):
            self.assertEqual(report[name], 'NOT_RUN')
        self.assertEqual(report['rm5'], 'PARTIAL')

    def test_result_preparation_validates_v2_and_cannot_enter_physical_business_mode(self):
        raw = native.rehearsal_offer(True)
        offer = native.validate_offer(raw, 'prepare', True)
        with self.assertRaises(ValueError):
            native.validate_offer(raw, 'prepare')
        with self.assertRaises(ValueError):
            native.validate_offer(raw, 'physical', True)
        with self.assertRaises(ValueError):
            native.validate_offer(self.raw, 'prepare', True)
        status = copy.deepcopy(self.status)
        prepared = status['events'][2]
        prepared['fingerprint'] = hashlib.sha256(raw.encode()).hexdigest()
        enrollment = prepared['enrollment']
        fixture = Path(native.__file__).resolve().parents[1] / 'fixtures/relay_result_v1_vectors.json'
        signing_example = json.loads(fixture.read_text())['pairing']
        enrollment.update(protocol='oha-relay-device-enrollment-v2', warehouse_id=offer['warehouse_id'],
                          pairing_epoch=offer['pairing_epoch'], device_public=signing_example['device_public'],
                          result_recipient_key_id=str(uuid.uuid4()),
                          result_recipient_public=signing_example['result_recipient_public'])
        self.assertEqual(native.result(status, self.session, raw, 0, self.build_id, True)['entry_status'], 'PASS')
        for name in ('result_signing_public', 'receipt_public', 'recipient_public'):
            enrollment['result_recipient_public'] = offer[name]
            self.assertEqual(native.result(status, self.session, raw, 0, self.build_id, True)['entry_status'], 'FAIL')
        config = native.prepare_config({'HealthBridgeUITests': {}}, raw, 'prepare', self.session, self.build_id, True)
        self.assertEqual(config['HealthBridgeUITests']['EnvironmentVariables']['RM5_RESULT_PREPARE'], '1')

    def online_result_fixture(self):
        origin = 'https://synthetic.test.ts.net'
        offer = json.loads(native.rehearsal_offer(True))
        raw = native.canonical(offer | {'origin': origin})
        fixture = Path(native.__file__).resolve().parents[1] / 'fixtures/relay_result_v1_vectors.json'
        pairing = json.loads(fixture.read_text())['pairing']
        self.physical()
        status = copy.deepcopy(self.status)
        status['mode'] = 'physical-results'
        events = status['events']
        prepared = events[2]
        prepared['fingerprint'] = hashlib.sha256(raw.encode()).hexdigest()
        prepared['enrollment'].update(protocol='oha-relay-device-enrollment-v2', warehouse_id=offer['warehouse_id'],
            pairing_epoch=offer['pairing_epoch'], device_public=pairing['device_public'],
            result_recipient_key_id=str(uuid.uuid4()), result_recipient_public=pairing['result_recipient_public'])
        links = [dict(commit_sha256=hexchar * 64, envelope_sha256=hexchar * 64,
                      envelope_id_sha256=hexchar * 64, order=order) for order, hexchar in [(1, 'a'), (2, 'b')]]
        proofs = [links[index] | dict(ciphertext_sha256=hexchar * 64, completed_at=1_900_000_000 + index,
            daily_metrics=[dict(date='2030-03-17', steps_x100=123_400, sleep_centi_hours=None)])
                  for index, hexchar in enumerate(('c', 'd'))]
        events[6]['pending'] = 1
        events[7].update(pending=1, awaiting=1)
        events[8]['anchors'] = links[:1]
        second_sync = [copy.deepcopy(events[i]) for i in (6, 7, 8)]
        for event in second_sync:
            event['stage'] += '_second'
        second_sync[-1]['anchors'] = links
        events[9:9] = [
            dict(stage='result_waiting', anchors=links[:1], waiting_for_more_recent=True),
            dict(stage='result_first', anchors=links[:1], proof=proofs[0], waiting_for_more_recent=False),
            *second_sync,
            dict(stage='result_before_offline', anchors=links, proof=proofs[0], waiting_for_more_recent=True),
            dict(stage='result_second_offline', anchors=links, proof=proofs[1], waiting_for_more_recent=False, prefetch_order=1),
        ]
        status['consumed_commands'] = ['activate', 'submit', 'upload', 'observe_a2', 'read_first', 'collect_second',
                                       'upload_second', 'observe_a2_second', 'read_second', 'finish']
        witness = dict(protocol='oha-mac-result-offline-evidence-v1', session=self.session, build_id=self.build_id,
                       owner_stopped=True, worker_stopped=True, checked_at_unix_ms=1_900_000_000_000,
                       first=proofs[0], second=proofs[1])
        return origin, raw, status, witness

    def test_online_result_mode_needs_exact_https_origin_v2_and_isolated_method(self):
        origin, raw, _, _ = self.online_result_fixture()
        target = native.prepare_config({'HealthBridgeUITests': {}}, raw, 'physical-results', self.session,
                                       self.build_id, expected_origin=origin)['HealthBridgeUITests']
        self.assertEqual(target['OnlyTestIdentifiers'], ['HealthBridgeUITests/testRM5PhysicalResults'])
        self.assertEqual(target['EnvironmentVariables']['RM5_NATIVE_MODE'], 'physical-results')
        for text in (None, 'https://elsewhere.ts.net', 'https://synthetic.test.ts.net:443'):
            with self.subTest(text=text), self.assertRaises(ValueError):
                native.validate_offer(raw, 'physical-results', expected_origin=text)
        with self.assertRaises(ValueError):
            native.validate_offer(raw, 'physical')

    def test_lan_origin_requires_opt_in_and_exact_hostname_and_port(self):
        _, public_raw, _, _ = self.online_result_fixture()
        offer = json.loads(public_raw)
        approved = 'https://oha-acceptance.local:18443'
        raw = native.canonical(offer | {'origin': approved})
        value = native.validate_offer(raw, 'physical-results', expected_origin=approved, allow_lan_origin=True)
        self.assertEqual(value['origin'], approved)
        target = native.prepare_config({'HealthBridgeUITests': {}}, raw, 'physical-results', self.session,
                                       self.build_id, expected_origin=approved,
                                       allow_lan_origin=True)['HealthBridgeUITests']
        self.assertEqual(target['EnvironmentVariables']['RM5_ACCEPTANCE_LAN'], '1')
        self.assertEqual(target['EnvironmentVariables']['RM5_NATIVE_OFFER'], raw)
        for mode in ('prepare', 'physical'):
            with self.subTest(mode=mode), self.assertRaises(ValueError):
                native.validate_offer(raw, mode, expected_origin=approved, allow_lan_origin=True)
        offline = native.rehearsal_offer(True)
        with self.assertRaises(ValueError):
            native.validate_offer(offline, 'prepare', True, allow_lan_origin=True)
        with self.assertRaises(ValueError):
            native.validate_offer(self.raw, 'prepare', allow_lan_origin=True)
        with self.assertRaises(ValueError):
            native.validate_offer(raw, 'physical-results', expected_origin=approved)
        with self.assertRaises(ValueError):
            native.validate_offer(raw, 'physical-results', expected_origin=None, allow_lan_origin=True)
        with self.assertRaises(ValueError):
            native.validate_offer(raw, 'physical-results', expected_origin='https://other.local:18443',
                                  allow_lan_origin=True)
        for rejected in (
            'https://oha-acceptance.local', 'https://oha-acceptance.local:443', 'https://oha-acceptance.local:18444',
            'http://oha-acceptance.local:18443', 'https://oha-acceptance.local.example:18443',
            'https://127.0.0.1:18443', 'https://[::1]:18443', 'https://OHA-ACCEPTANCE.local:18443',
            'https://@oha-acceptance.local:18443', 'https://oha-acceptance.local:18443/',
            'https://oha-acceptance.local:18443?unexpected=1', 'https://oha-acceptance.local:18443#fragment',
        ):
            new_raw = native.canonical(offer | {'origin': rejected})
            with self.subTest(rejected=rejected), self.assertRaises(ValueError):
                native.validate_offer(new_raw, 'physical-results', expected_origin=rejected, allow_lan_origin=True)
        unapproved_lan = 'https://oha-acceptance.local'
        with self.assertRaises(ValueError):
            native.validate_offer(native.canonical(offer | {'origin': unapproved_lan}), 'physical-results',
                                  expected_origin=unapproved_lan)

    def test_online_result_report_requires_every_stage_and_rejects_old_cache_as_result_two(self):
        origin, raw, status, _ = self.online_result_fixture()
        def report(value, exit_code=0):
            return native.result(value, self.session, raw, exit_code, self.build_id, expected_origin=origin)
        self.assertEqual(report(status)['phone_result_evidence'], 'PASS')
        self.assertEqual(report(status)['mac_sqlcipher_and_worker'], 'NOT_RUN')
        self.assertEqual(report(status, 65)['phone_result_evidence'], 'PARTIAL')
        for index, event in enumerate(status['events']):
            with self.subTest(event=event['stage']):
                changed = copy.deepcopy(status)
                del changed['events'][index]
                self.assertNotEqual(report(changed)['phone_result_evidence'], 'PASS')
        for field, value in (('proof', status['events'][10]['proof']), ('waiting_for_more_recent', True), ('prefetch_order', 2)):
            changed = copy.deepcopy(status)
            next(e for e in changed['events'] if e['stage'] == 'result_second_offline')[field] = value
            self.assertEqual(report(changed)['phone_result_evidence'], 'PARTIAL')

    def test_read_second_requires_scoped_relay_publication_and_both_mac_roles_stopped(self):
        _, _, status, witness = self.online_result_fixture()
        status['events'] = status['events'][:-3]
        status['consumed_commands'] = status['consumed_commands'][:-2]
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            context = dict(mode='physical-results', device='test', session=self.session,
                           provenance={'build_id':self.build_id})
            native.private_json(root / 'session.json', context)
            source = root / 'offline.json'
            call = argparse.Namespace(session=root, action='read_second', result_evidence=source)
            for invalid in (dict(session=str(uuid.uuid4())), dict(owner_stopped=False), dict(worker_stopped=False),
                            dict(second=witness['first'])):
                source.unlink(missing_ok=True)
                native.private_json(source, witness | invalid)
                with patch.object(native, 'verify_launch'), patch.object(native, 'read_status', return_value=status), \
                     patch.object(native, 'device_json') as contact, self.assertRaises(ValueError):
                    native.command(call)
                contact.assert_not_called()
            source.unlink()
            native.private_json(source, witness)
            def inspect(*values):
                payload = json.loads(Path(values[values.index('--source') + 1]).read_text())
                self.assertEqual(payload, {'session': self.session, 'command': 'read_second'})
            with patch.object(native, 'verify_launch'), patch.object(native, 'read_status', return_value=status), \
                 patch.object(native, 'device_json', side_effect=inspect) as contact:
                native.command(call)
            contact.assert_called_once()
            self.assertEqual(json.loads((root / 'offline-release.json').read_text())['evidence_sha256'],
                             native.sha256(source.read_bytes()))

    def test_phone_success_does_not_imply_worker_or_whole_core(self):
        self.physical()
        report = self.report()
        self.assertEqual(report['phone_https'], 'PASS')
        self.assertEqual(report['mac_sqlcipher_and_worker'], 'NOT_RUN')
        self.assertEqual(report['core_business'], 'PARTIAL')

    def test_abort_cleanup_and_exit_zero_cannot_be_business_pass(self):
        self.physical()
        self.status['events'][3:-1] = [{'stage': 'aborted', 'waiting_for': 'activate'}]
        report = self.report()
        self.assertEqual(report['phone_https'], 'NOT_RUN')
        self.assertEqual(report['cleanup'], 'PASS')

    def test_each_required_stage_is_mandatory_and_ordered(self):
        self.physical()
        original = copy.deepcopy(self.status)
        for index in range(len(original['events'])):
            with self.subTest(index=index):
                self.status = copy.deepcopy(original)
                del self.status['events'][index]
                self.assertNotEqual(self.report()['phone_https'], 'PASS')
        self.status = original
        self.status['events'][3], self.status['events'][4] = self.status['events'][4], self.status['events'][3]
        self.assertNotEqual(self.report()['phone_https'], 'PASS')

    def test_started_https_without_a1_is_partial_not_not_run(self):
        self.physical()
        self.status['events'][6:-1] = []
        self.assertEqual(self.report(65)['phone_https'], 'PARTIAL')

    def test_changed_registration_blocks_before_https_even_with_cleanup(self):
        self.physical()
        self.status['events'][4:-1] = [{'stage': 'submission_blocked',
            'registration_unchanged': False, 'registration_acknowledged': False}]
        report = self.report(65)
        self.assertEqual(report['entry_status'], 'FAIL')
        self.assertEqual(report['phone_https'], 'NOT_RUN')
        self.assertEqual(report['cleanup'], 'PASS')

    def test_nonzero_exit_overrides_apparently_good_status(self):
        self.physical()
        self.assertEqual(self.report(65)['phone_https'], 'PARTIAL')

    def test_wrong_scope_fingerprint_or_public_identity_cannot_pass(self):
        original = copy.deepcopy(self.status)
        for field, value in [('warehouse_id', str(uuid.uuid4())), ('device_public', 'not-a-key')]:
            self.status = copy.deepcopy(original)
            self.status['events'][2]['enrollment'][field] = value
            self.assertEqual(self.report()['entry_status'], 'FAIL')
        self.status = copy.deepcopy(original)
        self.status['events'][2]['fingerprint'] = '0' * 64
        self.assertEqual(self.report()['entry_status'], 'FAIL')
        self.status['session'] = str(uuid.uuid4())
        with self.assertRaises(ValueError):
            self.report()

    def test_a1_release_and_a2_pending_are_not_success(self):
        self.physical()
        self.status['events'][7]['pending'] = 0
        self.assertNotEqual(self.report()['phone_https'], 'PASS')
        self.status['events'][7]['pending'] = 2
        self.status['events'][8]['pending'] = 1
        self.assertNotEqual(self.report()['phone_https'], 'PASS')

    def test_preparation_cannot_use_live_domain(self):
        self.offer['origin'] = 'https://synthetic-test.up.railway.app'
        with self.assertRaises(ValueError):
            native.validate_offer(native.canonical(self.offer), 'prepare')
        for origin in ('http://synthetic-test.up.railway.app', 'https://user@x.up.railway.app',
                       'https://x.up.railway.app/path', 'https://x.up.railway.app.evil.example'):
            self.offer['origin'] = origin
            with self.subTest(origin=origin), self.assertRaises(ValueError):
                native.validate_offer(native.canonical(self.offer), 'physical')

    def test_runner_contains_no_credentials_or_old_fixture_flags(self):
        original = {'HealthBridgeUITests': {'EnvironmentVariables': {'RM4_DEVICE_LIFECYCLE_UI': '1',
                    'RM5_UPLOAD_KEY': 'must-not-survive'}, 'CommandLineArguments': ['--ui-test-state', 'relay-committed']}}
        config = native.prepare_config(original, self.raw, 'prepare', self.session, self.build_id)
        target = config['HealthBridgeUITests']
        self.assertEqual(target['CommandLineArguments'], [])
        self.assertEqual(target['OnlyTestIdentifiers'], ['HealthBridgeUITests/testRM5NativePreparation'])
        self.assertNotIn('must-not-survive', repr(config))
        self.assertNotIn('RM4_DEVICE_LIFECYCLE_UI', repr(config))
        self.assertEqual(target['SystemAttachmentLifetime'], 'keepNever')
        self.assertEqual(target['UserAttachmentLifetime'], 'keepAlways')

    def test_device_scope_allows_only_known_empty_real_directories(self):
        entries = [{'relativePath': name, 'resources': {'isDirectory': True, 'isSymbolicLink': False}}
                   for name in ('outbox', 'relay-outbox', 'relay-checkpoints', 'relay-outbox.results')]
        self.assertTrue(native.clean_device_scope({'files': entries}))
        self.assertTrue(native.clean_device_scope({'files': []}))
        for extra in ({'relativePath': 'relay-outbox/batch.json', 'resources': {'isDirectory': False, 'isSymbolicLink': False}},
                      {'relativePath': 'relay-outbox.results/protected.plist', 'resources': {'isDirectory': False, 'isSymbolicLink': False}},
                      {'relativePath': 'unknown', 'resources': {'isDirectory': True, 'isSymbolicLink': False}},
                      {'relativePath': 'outbox', 'resources': {'isDirectory': True, 'isSymbolicLink': True}},
                      {'relativePath': 'outbox', 'resources': {'isDirectory': True}}):
            with self.subTest(extra=extra):
                self.assertFalse(native.clean_device_scope({'files': entries + [extra]}))
        self.assertFalse(native.clean_device_scope({}))

    def test_occupied_scope_is_refused_without_deleting_files(self):
        with tempfile.TemporaryDirectory() as folder:
            container = Path(folder)
            occupied = container / 'Library/Application Support/HealthBridge/relay-setup.json'
            occupied.parent.mkdir(parents=True)
            occupied.write_text('existing scope')
            with patch.object(native.subprocess, 'check_output', side_effect=[b'apps', str(container)]), \
                 patch.object(native.subprocess, 'run', return_value=subprocess.CompletedProcess([], 0,
                     stdout=json.dumps({native.BUNDLE: {}}).encode())), self.assertRaises(ValueError):
                native.empty_scope('simulator', 'prepare')
            self.assertEqual(occupied.read_text(), 'existing scope')

    def test_preparation_requires_no_network_activation_and_input_success(self):
        self.status['events'][4]['network_activation'] = True
        self.assertEqual(self.report()['entry_status'], 'FAIL')
        self.status['events'][4]['network_activation'] = False
        self.status['events'][3]['status'] = 'FAIL'
        self.assertEqual(self.report()['entry_status'], 'FAIL')

    def test_command_must_follow_observed_native_stage(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            self.command_session(root)
            args = argparse.Namespace(session=root, action='finish', key_file=None)
            with patch.object(native, 'read_status', return_value=self.stage('prepared')), \
                 patch.object(native, 'device_json') as contact, self.assertRaises(ValueError):
                native.command(args)
            contact.assert_not_called()

    def test_upload_requires_same_session_snapshot_and_sends_only_public_controls(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            self.command_session(root)
            proof = root / 'queued.json'
            args = argparse.Namespace(session=root, action='upload', queued_evidence=proof)
            state = self.stage('queued_observed', pending=2)
            records = [{k: hashlib.sha256((k+str(i)).encode()).hexdigest() for k in
                        ('batch_sha256', 'device_sha256', 'body_sha256', 'envelope_id_sha256', 'envelope_sha256')}
                       | dict(accepted=False, checkpoint_committed=True) for i in range(2)]
            valid = {'session': self.session, 'status': 'PASS', 'batch_count': 2, 'records': records,
                     'data_class': 'synthetic', 'model_calls': 0}
            for change in ({'session': str(uuid.uuid4())}, {'status': 'PARTIAL'}, {'batch_count': 1},
                           {'records': []}, {'records': [records[0],records[0]]}, {'model_calls': 1},
                           {'records': [records[0] | {'accepted': True}, records[1]]}):
                proof.write_text(json.dumps(valid | change))
                with patch.object(native, 'verify_launch'), patch.object(native, 'read_status', return_value=state), \
                     patch.object(native, 'device_json') as contact, self.assertRaises(ValueError):
                    native.command(args)
                contact.assert_not_called()
            proof.write_text(json.dumps(valid))
            targets = []
            def inspect_copy(*values):
                payload = json.loads(Path(values[values.index('--source') + 1]).read_text())
                self.assertEqual(payload, {'session': self.session, 'command': 'upload'})
                targets.append(values[values.index('--domain-identifier') + 1])
            with patch.object(native, 'verify_launch'), patch.object(native, 'read_status', return_value=state), \
                 patch.object(native, 'device_json', side_effect=inspect_copy):
                native.command(args)
            self.assertEqual(targets, [native.RUNNER, native.BUNDLE])

    def test_wrong_signature_fails_before_any_device_contact(self):
        import plistlib
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            run = root / 'input.xctestrun'
            run.write_bytes(plistlib.dumps({'HealthBridgeUITests': {}}))
            offer = root / 'offer.json'
            self.offer['origin'] = 'https://synthetic-test.up.railway.app'
            offer.write_text(native.canonical(self.offer))
            args = argparse.Namespace(offer=offer, build=root, reviewed_sha='a' * 40,
                                      mode='physical', device='test', output=root / 'output')
            with patch.object(native, 'verify_build', side_effect=ValueError('bad signature')), \
                 patch.object(native, 'device_json') as contact, self.assertRaises(ValueError):
                native.configure(args)
            contact.assert_not_called()
            self.assertFalse(args.output.exists())

    def test_physical_mode_refuses_release_or_old_app_before_device_contact(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            app = root/'HealthBridge.app'; app.mkdir()
            (app/'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier=native.BUNDLE, CFBundleExecutable='HealthBridge')))
            (app/'HealthBridge').write_bytes(b'compiled app without observation')
            config = {'HealthBridgeUITests': {'UITargetAppPath': '__TESTROOT__/HealthBridge.app'}}
            run = root/'input.xctestrun'; run.write_bytes(plistlib.dumps(config))
            args = argparse.Namespace(offer=None, build=root, reviewed_sha='a' * 40,
                                      mode='physical', device='test', output=root/'output')
            with patch.object(native, 'rehearsal_offer', return_value=native.canonical(self.offer | {
                     'origin': 'https://synthetic-test.up.railway.app'})), \
                 patch.object(native, 'verify_build', return_value=({'platform': 'iphoneos'}, 'hash', run, config)), \
                 patch.object(native, 'validate_products', return_value=[{'ProvisionedDevices':['test']}]), \
                 patch.object(native, 'empty_scope') as contact, self.assertRaisesRegex(ValueError, 'Debug'):
                native.configure(args)
            contact.assert_not_called()
            self.assertFalse(args.output.exists())
            (app/'HealthBridge.debug.dylib').write_bytes(b'signed debug code RM5_QUEUE_OBSERVATION')
            native.validate_observation_product(root, config)

    def test_railway_usb_requires_current_debug_app_before_device_contact(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            app = root / 'HealthBridge.app'
            app.mkdir()
            (app / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier=native.BUNDLE,
                                                                CFBundleExecutable='HealthBridge')))
            old_markers = b'RM5_QUEUE_OBSERVATION RM5_RESULT_OBSERVATION RM5_USB_CREDENTIAL'
            (app / 'HealthBridge.debug.dylib').write_bytes(old_markers)
            config = {'HealthBridgeUITests': {'UITargetAppPath': '__TESTROOT__/HealthBridge.app'}}
            run = root / 'input.xctestrun'
            approved = 'https://oha-acceptance.up.railway.app'
            offer = root / 'offer.json'
            offer.write_text(native.canonical(json.loads(native.rehearsal_offer(True)) | {'origin': approved}))
            args = argparse.Namespace(offer=offer, build=root, reviewed_sha='a' * 40, mode='physical-results',
                                      device='test', output=root / 'output', expected_origin=approved,
                                      usb_credential='railway')
            manifest = {'platform': 'iphoneos', 'build_id': self.build_id}
            with patch.object(native, 'verify_build', return_value=(manifest, 'hash', run, config)), \
                 patch.object(native, 'validate_products', return_value=[{'ProvisionedDevices': ['test']}]), \
                 patch.object(native, 'empty_scope') as contact, self.assertRaisesRegex(ValueError, 'Railway'):
                native.configure(args)
            contact.assert_not_called()
            self.assertFalse(args.output.exists())

    def test_transfer_error_requires_scoped_consumption_ack(self):
        for acknowledged in ([], ['finish'], ['activate']):
            with self.subTest(acknowledged=acknowledged), tempfile.TemporaryDirectory() as folder:
                root = Path(folder)
                self.command_session(root)
                args = argparse.Namespace(session=root, action='finish', key_file=None)
                states = [self.stage('a2_released'), {'consumed_commands': acknowledged}]
                with patch.object(native, 'read_status', side_effect=states), \
                     patch.object(native, 'device_json', side_effect=subprocess.CalledProcessError(1, ['devicectl'])):
                    if acknowledged == ['finish']:
                        native.command(args)
                    else:
                        with self.assertRaises(subprocess.CalledProcessError):
                            native.command(args)

    def test_consumed_command_is_not_sent_again(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            self.command_session(root)
            args = argparse.Namespace(session=root, action='activate', key_file=None)
            with patch.object(native, 'verify_launch'), patch.object(native, 'read_status',
                    return_value=self.stage('prepared') | {'consumed_commands': ['activate']}), \
                 patch.object(native, 'device_json') as contact, self.assertRaises(ValueError):
                native.command(args)
            contact.assert_not_called()

    def test_submit_requires_manual_entry_stage_and_contains_no_secret(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            self.command_session(root)
            args = argparse.Namespace(session=root, action='submit')
            def inspect_copy(*values):
                payload = json.loads(Path(values[values.index('--source') + 1]).read_text())
                self.assertEqual(payload, {'session': self.session, 'command': 'submit'})
            with patch.object(native, 'verify_launch'), patch.object(native, 'read_status',
                    return_value=self.stage('awaiting_credential')), \
                 patch.object(native, 'device_json', side_effect=inspect_copy) as contact:
                native.command(args)
                contact.assert_called_once()
            with patch.object(native, 'verify_launch'), patch.object(native, 'read_status',
                    return_value=self.stage('prepared')), \
                 patch.object(native, 'device_json') as contact, self.assertRaises(ValueError):
                native.command(args)
            contact.assert_not_called()

    def test_usb_config_explicit_and_reserved_to_lan_or_offline_v2(self):
        raw = native.rehearsal_offer(True)
        config = native.prepare_config({'HealthBridgeUITests': {}}, raw, 'prepare', self.session, self.build_id,
                                       True, usb_mode='offline')
        self.assertEqual(config['HealthBridgeUITests']['EnvironmentVariables']['RM5_USB_CREDENTIAL'], 'offline')
        for mode, usb, result, lan in [
            ('prepare', 'offline', False, False),
            ('physical', 'online', False, False),
            ('physical-results', 'online', False, False),
            ('prepare', 'online', True, False),
        ]:
            with self.subTest(mode=mode, usb=usb, result=result, lan=lan), self.assertRaises(ValueError):
                native.validate_usb_mode(mode, usb, result, lan)

    def test_railway_usb_requires_an_exact_generated_https_origin(self):
        original = native.rehearsal_offer(True)
        offer = json.loads(original)
        approved = 'https://oha-result-acceptance.up.railway.app'
        raw = native.canonical(offer | {'origin': approved})
        original_config = {'HealthBridgeUITests': {'EnvironmentVariables': {
            'RM5_ACCEPTANCE_LAN': '1', 'RM5_USB_EXPECTED_RAILWAY_ORIGIN': 'old',
        }}}

        def configure(text=raw, origin=approved, **kwargs):
            return native.prepare_config(original_config, text, 'physical-results', self.session, self.build_id,
                                         expected_origin=origin, usb_mode='railway', **kwargs)

        env = configure()['HealthBridgeUITests']['EnvironmentVariables']
        self.assertEqual(env['RM5_USB_CREDENTIAL'], 'railway')
        self.assertEqual(env['RM5_USB_EXPECTED_RAILWAY_ORIGIN'], approved)
        self.assertNotIn('RM5_ACCEPTANCE_LAN', env)
        for origin in (None, 'https://other.up.railway.app'):
            with self.subTest(origin=origin), self.assertRaises(ValueError):
                configure(origin=origin)
        for origin in (
            'http://oha-result-acceptance.up.railway.app', 'https://up.railway.app',
            'https://oha-result-acceptance.up.railway.app.evil.example',
            'https://fake.oha-result-acceptance.up.railway.app',
            'https://OHA-result-acceptance.up.railway.app', 'https://oha-result-acceptance.up.railway.app:443',
            'https://oha-result-acceptance.up.railway.app/', 'https://@oha-result-acceptance.up.railway.app',
            'https://oha-result-acceptance.up.railway.app?param=value',
            'https://oha-result-acceptance.up.railway.app#fragment',
            'https://oha-result-acceptance.local:18443',
        ):
            with self.subTest(origin=origin), self.assertRaises(ValueError):
                configure(native.canonical(offer | {'origin': origin}), origin)
        with self.assertRaises(ValueError):
            configure(allow_lan_origin=True)
        with self.assertRaises(ValueError):
            native.prepare_config(original_config, original, 'prepare', self.session, self.build_id,
                                  True, usb_mode='railway')
        with self.assertRaises(ValueError):
            native.prepare_config(original_config, raw, 'physical-results', self.session, self.build_id,
                                  expected_origin=approved, usb_mode='online')

    def test_railway_usb_report_keeps_credential_import_and_https_evidence_distinct(self):
        _, original, status, _ = self.online_result_fixture()
        origin = 'https://oha-report.up.railway.app'
        raw = native.canonical(json.loads(original) | {'origin': origin})
        build = status['build_id']
        vector = json.loads((Path(native.__file__).resolve().parents[1] / 'fixtures/rm5_usb_credential_v1.json').read_text())
        events = status['events']
        events[2]['fingerprint'] = native.sha256(raw.encode())
        events[3]['credential_recipient_public'] = vector['recipient_public']
        events[4], events[5] = events[5], events[4]
        events[5]['method'] = 'usb'
        report = native.result(status, self.session, raw, 0, build, expected_origin=origin, usb_mode='railway')
        self.assertEqual(report['synthetic_usb_credential'], 'PASS')
        self.assertEqual(report['phone_result_evidence'], 'PASS')
        self.assertEqual(report['endpoint_scope'], 'railway-https')
        report = native.result(status, self.session, raw, 65, build, expected_origin=origin, usb_mode='railway')
        self.assertEqual(report['synthetic_usb_credential'], 'PASS')
        self.assertEqual(report['phone_result_evidence'], 'PARTIAL')

    def test_usb_report_drills_down_after_a_later_result_assertion_failure(self):
        _, original, status, _ = self.online_result_fixture()
        offer = json.loads(original) | {'origin': 'https://oha-test.local:18443'}
        raw = native.canonical(offer)
        vector = json.loads((Path(native.__file__).resolve().parents[1] / 'fixtures/rm5_usb_credential_v1.json').read_text())
        events = status['events']
        events[2]['fingerprint'] = hashlib.sha256(raw.encode()).hexdigest()
        events[3]['credential_recipient_public'] = vector['recipient_public']
        events[4], events[5] = events[5], events[4]
        events[5]['method'] = 'usb'
        self.assertEqual(events[5]['stage'], 'credential_input')
        status['events'] = events[:10] + [events[-1]]
        status['consumed_commands'] = ['activate', 'submit', 'upload', 'observe_a2', 'read_first']
        def report(value):
            return native.result(value, self.session, raw, 65, self.build_id,
                                 expected_origin=offer['origin'], allow_lan_origin=True, usb_mode='online')
        result = report(status)
        self.assertEqual(
            [result['synthetic_usb_credential'], result['entry_status'], result['phone_https'], result['phone_result_evidence']],
            ['PASS', 'FAIL', 'PARTIAL', 'PARTIAL'],
        )
        for update in (
            {'consumed_commands': ['activate']},
            {'build_id': str(uuid.uuid4())},
            {'events': status['events'][:5] + [{'stage': 'credential_input', 'status': 'PASS'}] + status['events'][6:]},
        ):
            self.assertEqual(report(status | update)['synthetic_usb_credential'], 'FAIL')

    def test_usb_lan_and_railway_submit_deliver_only_ciphertext_and_public_control(self):
        for mode, origin in (('online', 'https://oha-test.local:18443'),
                             ('railway', 'https://oha-test.up.railway.app')):
            with self.subTest(mode=mode):
                self.check_usb_submit(mode, origin)

    def check_usb_submit(self, mode, origin):
        import base64
        from phone_results_mac_session import setup_pairing

        _, raw, status, _ = self.online_result_fixture()
        offer = json.loads(raw) | {'origin': origin}
        raw = native.canonical(offer)
        enrollment = status['events'][2]['enrollment']
        status['events'] = status['events'][:4]
        status['events'][2]['fingerprint'] = hashlib.sha256(raw.encode()).hexdigest()
        status['consumed_commands'] = ['activate']
        vector = json.loads((Path(native.__file__).resolve().parents[1] / 'fixtures/rm5_usb_credential_v1.json').read_text())
        status['events'][3]['credential_recipient_public'] = vector['recipient_public']
        context = dict(mode='physical-results', usb_credential=mode, physical_device=True,
                       allow_lan_origin=mode == 'online', expected_origin=offer['origin'], device='device',
                       session=self.session, provenance={'build_id': self.build_id}, offer=raw)
        registered = dict(role='upload', secret=vector['credential'],
                          warehouse_id=enrollment['warehouse_id'], device_id=enrollment['device_id'],
                          pairing_epoch=enrollment['pairing_epoch'], principal_id=enrollment['upload_principal_id'],
                          key_id=enrollment['upload_key_id'])
        consumer_secret = base64.urlsafe_b64encode(b'c' * 32).decode().rstrip('=')
        relay = dict(profile='relay-results-synthetic', synthetic_only=True, warehouse_id=enrollment['warehouse_id'],
                     volume_id=str(uuid.uuid4()), pairings=[setup_pairing(offer, enrollment)],
                     credentials=[registered, dict(role='consumer', secret=consumer_secret,
                         warehouse_id=enrollment['warehouse_id'], principal_id=str(uuid.uuid4()), key_id=str(uuid.uuid4()))])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            session = root / 'session'; session.mkdir(mode=0o700)
            mac = root / 'mac'; mac.mkdir(mode=0o700)
            native.private_json(session / 'session.json', context)
            key_file = mac / 'phone-upload-key.txt'
            native.private_write(key_file, vector['credential'].encode() + b'\n')
            native.private_json(mac / 'relay-config.json', relay)
            if mode == 'railway':
                native.private_write(mac / 'offer.json', raw.encode())
            args = argparse.Namespace(session=session, action='submit', credential_file=key_file)
            app_delivery = []
            def inspect_device(*values):
                if values[2:] == ('info', 'details'):
                    return {'connectionProperties': {'transportType': 'wired'}}
                source = Path(values[values.index('--source') + 1])
                self.assertNotEqual(source, key_file)
                self.assertEqual(json.loads(source.read_bytes()), {'session': self.session, 'command': 'submit'})
                self.assertEqual(values[-1], native.RUNNER)
            def inspect_attachment(checked_context, path, destination, bundle):
                self.assertEqual(checked_context, context)
                self.assertEqual(destination, f'Documents/rm5-{self.session}-credential.json')
                self.assertEqual(bundle, native.BUNDLE)
                raw_cipher = path.read_bytes()
                self.assertNotIn(vector['credential'].encode(), raw_cipher)
                self.assertNotIn(native.key32(vector['credential']), raw_cipher)
                packet = json.loads(raw_cipher)
                self.assertEqual(set(packet), {'header', 'enc', 'ciphertext'})
                self.assertEqual(packet['header']['enrollment_sha256'],
                                 hashlib.sha256(native.canonical(enrollment).encode()).hexdigest())
                app_delivery.append(packet)
            with patch.object(native, 'verify_launch') as verify, patch.object(native, 'read_status', return_value=status), \
                 patch.object(native, 'verify_credential_file_removed'), \
                 patch.object(native, 'copy_to_container', side_effect=inspect_attachment), \
                 patch.object(native, 'device_json', side_effect=inspect_device) as send:
                native.command(args)
                verify.assert_called_once()
                self.assertEqual(send.call_count, 2)
            self.assertEqual(len(app_delivery), 1)
            with patch.object(native, 'verify_launch'), patch.object(native, 'read_status', return_value=status), \
                 patch.object(native, 'verify_credential_file_removed'), \
                 patch.object(native, 'copy_to_container') as app_write, \
                 patch.object(native, 'device_json', return_value={'connectionProperties': {'transportType': 'wireless'}}) as probe, \
                 self.assertRaises(ValueError):
                native.command(args)
            probe.assert_called_once()
            app_write.assert_not_called()
            if mode == 'railway':
                mac_offer = mac / 'offer.json'
                mac_offer.write_text(native.canonical(offer | {'origin': 'https://other.up.railway.app'}))
                with patch.object(native, 'verify_launch'), patch.object(native, 'read_status', return_value=status), \
                     patch.object(native, 'verify_credential_file_removed') as device_read, \
                     patch.object(native, 'copy_to_container') as app_write, patch.object(native, 'device_json') as runner_write, \
                     self.assertRaises(ValueError):
                    native.command(args)
                device_read.assert_not_called()
                app_write.assert_not_called()
                runner_write.assert_not_called()
                mac_offer.write_text(raw)
            for altered_status, file_mode, token in (
                (status, 0o644, vector['credential']),
                (status, 0o600, consumer_secret),
                (copy.deepcopy(status), 0o600, vector['credential']),
            ):
                key_file.write_text(token + '\n')
                key_file.chmod(file_mode)
                if altered_status is not status:
                    altered_status['events'][3]['credential_recipient_public'] = enrollment['result_recipient_public']
                with patch.object(native, 'verify_launch'), patch.object(native, 'read_status', return_value=altered_status), \
                     patch.object(native, 'verify_credential_file_removed') as device_read, \
                     patch.object(native, 'copy_to_container') as app_write, patch.object(native, 'device_json') as runner_write, \
                     self.assertRaises(ValueError):
                    native.command(args)
                device_read.assert_not_called()
                app_write.assert_not_called()
                runner_write.assert_not_called()

    def test_physical_preparation_requires_device_profile_gate(self):
        import plistlib
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            run = root / 'input.xctestrun'
            run.write_bytes(plistlib.dumps({'HealthBridgeUITests': {}}))
            args = argparse.Namespace(offer=None, build=root, reviewed_sha='a' * 40, mode='prepare', physical_prepare=True,
                                      device='test', output=root / 'output')
            with patch.object(native, 'verify_build', return_value=({'platform': 'iphoneos'}, 'hash', run, {})), \
                 patch.object(native, 'validate_products', side_effect=ValueError('bad signature')), \
                 patch.object(native, 'empty_scope') as contact, self.assertRaises(ValueError):
                native.configure(args)
            contact.assert_not_called()


if __name__ == '__main__':
    unittest.main()
