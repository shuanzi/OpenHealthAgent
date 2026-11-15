#!/usr/bin/env python3
"""Native iPhone normal-path entry. Preparation is offline; no Railway management or model API."""
from __future__ import annotations

import argparse
import base64
import copy
from datetime import date
import hashlib
import hmac
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from urllib.parse import urlsplit

from rm4_iphone_lifecycle import BUNDLE, validate_products, device_json
from rm5_iphone_build import (RUNNER, build, private_write, private_read, public_manifest, require_build_id,
                             sha256, verify_build, xcode_environment)

TEST = 'HealthBridgeUITests/HealthBridgeUITests/'
PUBLIC_FIELDS = {'protocol', 'origin', 'warehouse_id', 'pairing_epoch', 'recipient_key_id',
                 'receipt_key_id', 'recipient_public', 'receipt_public'}
ONLINE = ('physical', 'physical-results')
USB_ONLINE = ('online', 'railway')
RAILWAY_HTTPS = re.compile(r'https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.up\.railway\.app')
LAN_RESULTS_PORT = 18443
OFFLINE_CREDENTIAL_SENTINEL = b"RM5-PUBLIC-USB-CREDENTIAL-TEST-1"
METHODS = {'prepare': 'testRM5NativePreparation', 'physical': 'testRM5PhysicalHTTPSCore',
           'physical-results': 'testRM5PhysicalResults'}
RESULT_COMMANDS = {'read_first': 'result_waiting', 'collect_second': 'result_first',
                   'upload_second': 'queued_observed_second', 'observe_a2_second': 'a1_retained_second',
                   'read_second': 'result_before_offline'}
LINK_FIELDS = {'commit_sha256', 'envelope_id_sha256', 'envelope_sha256', 'order'}
PROOF_FIELDS = LINK_FIELDS | {'ciphertext_sha256', 'completed_at', 'daily_metrics'}


def valid_result_proof(proof: dict, order: int, *, link_only: bool = False) -> bool:
    if not isinstance(proof, dict) or set(proof) != (LINK_FIELDS if link_only else PROOF_FIELDS):
        return False
    if type(proof['order']) is not int or proof['order'] != order:
        return False
    if any(not isinstance(proof[name], str) or re.fullmatch('[a-f0-9]{64}', proof[name]) is None
           for name in proof if name.endswith('sha256')):
        return False
    if link_only:
        return True
    rows = proof['daily_metrics']
    if (type(proof['completed_at']) is not int or not 0 < proof['completed_at'] <= 9_007_199_254_740_991
            or not isinstance(rows, list) or not 1 <= len(rows) <= 7):
        return False
    dates = []
    for row in rows:
        if not isinstance(row, dict) or set(row) != {'date', 'steps_x100', 'sleep_centi_hours'}:
            return False
        try:
            if date.fromisoformat(row['date']).isoformat() != row['date']:
                return False
        except (TypeError, ValueError):
            return False
        dates.append(row['date'])
        if any(value is not None and (type(value) is not int or not 0 <= value <= 9_007_199_254_740_991)
               for value in (row['steps_x100'], row['sleep_centi_hours'])):
            return False
    return dates == sorted(set(dates))


def result_matches_anchor(proof: dict, anchor: dict, order: int) -> bool:
    return (valid_result_proof(proof, order) and valid_result_proof(anchor, order, link_only=True)
            and all(proof[key] == anchor[key] for key in LINK_FIELDS))


def valid_result_events(events: dict, consumed: list) -> bool:
    if consumed != ['activate', 'submit', 'upload', 'observe_a2', 'read_first', 'collect_second',
                    'upload_second', 'observe_a2_second', 'read_second', 'finish']:
        return False
    for suffix in ('', '_second'):
        queued = events.get('queued_observed' + suffix, {})
        retained = events.get('a1_retained' + suffix, {})
        released = events.get('a2_released' + suffix, {})
        if (queued.get('pending') != 1 or queued.get('awaiting') != 0 or queued.get('attention') != 0
                or queued.get('title') not in ('正在同步', '待上传')
                or retained.get('pending') != 1 or retained.get('awaiting') != 1
                or retained.get('title') != '云端已收件，等待 Mac'
                or released.get('pending') != 0 or released.get('title') != 'Mac 已入库'):
            return False
    first_anchors = events['a2_released'].get('anchors')
    both = events['a2_released_second'].get('anchors')
    if (not isinstance(first_anchors, list) or len(first_anchors) != 1
            or not isinstance(both, list) or len(both) != 2 or first_anchors != both[:1]
            or not all(valid_result_proof(anchor, order, link_only=True) for order, anchor in enumerate(both, 1))
            or any(both[0][field] == both[1][field] for field in LINK_FIELDS - {'order'})):
        return False
    waiting = events.get('result_waiting', {})
    first = events.get('result_first', {})
    before = events.get('result_before_offline', {})
    second = events.get('result_second_offline', {})
    return (waiting.get('anchors') == first_anchors and 'proof' not in waiting
            and waiting.get('waiting_for_more_recent') is True
            and first.get('anchors') == first_anchors and first.get('waiting_for_more_recent') is False
            and result_matches_anchor(first.get('proof'), both[0], 1)
            and before.get('anchors') == both and before.get('waiting_for_more_recent') is True
            and before.get('proof') == first['proof']
            and second.get('anchors') == both and second.get('waiting_for_more_recent') is False
            and type(second.get('prefetch_order')) is int and second['prefetch_order'] == 1
            and result_matches_anchor(second.get('proof'), both[1], 2)
            and first['proof']['ciphertext_sha256'] != second['proof']['ciphertext_sha256'])


def validate_offline_witness(witness: dict, status: dict, context: dict) -> None:
    fields = {'protocol', 'session', 'build_id', 'owner_stopped', 'worker_stopped',
              'checked_at_unix_ms', 'first', 'second'}
    before = next((e for e in status['events'] if e['stage'] == 'result_before_offline'), {})
    anchors = before.get('anchors', [])
    if (not isinstance(witness, dict) or set(witness) != fields
            or witness['protocol'] != 'oha-mac-result-offline-evidence-v1'
            or witness['session'] != context['session'] or witness['build_id'] != context['provenance']['build_id']
            or witness['owner_stopped'] is not True or witness['worker_stopped'] is not True
            or type(witness['checked_at_unix_ms']) is not int or witness['checked_at_unix_ms'] <= 0
            or not isinstance(anchors, list) or len(anchors) != 2 or before.get('waiting_for_more_recent') is not True
            or not result_matches_anchor(witness['first'], anchors[0], 1)
            or not result_matches_anchor(witness['second'], anchors[1], 2)
            or witness['first'] != before.get('proof')
            or witness['second']['ciphertext_sha256'] == witness['first']['ciphertext_sha256']):
        raise ValueError('Mac offline evidence does not match the pending native acceptance stage')


def canonical(value: dict) -> str:
    return json.dumps(value, sort_keys=True, separators=(',', ':'))


def key32(value: str) -> bytes:
    raw = base64.urlsafe_b64decode(value + '=')
    if len(raw) != 32 or base64.urlsafe_b64encode(raw).decode().rstrip('=') != value:
        raise ValueError('Expected canonical 32-byte base64url')
    return raw


def validate_offer(raw: str, mode: str, result_prepare: bool = False, *, expected_origin: str | None = None,
                   allow_lan_origin: bool = False) -> dict:
    if mode not in METHODS:
        raise ValueError('Unknown acceptance mode')
    value = json.loads(raw)
    result_mode = result_prepare or mode == 'physical-results'
    fields = PUBLIC_FIELDS | ({'result_signing_key_id', 'result_signing_public'} if result_mode else set())
    protocol = 'oha-relay-pairing-v2' if result_mode else 'oha-relay-pairing-v1'
    if ((result_prepare and mode != 'prepare') or not isinstance(value, dict) or set(value) != fields
            or value['protocol'] != protocol or (mode == 'physical-results' and canonical(value) != raw)):
        raise ValueError('Unexpected pairing offer schema')
    origin = urlsplit(value['origin'])
    if (origin.scheme != 'https' or origin.username is not None or origin.password is not None
            or origin.path or origin.query or origin.fragment or not origin.hostname):
        raise ValueError('Expected an HTTPS origin without credentials or path')
    if allow_lan_origin and mode != 'physical-results':
        raise ValueError('The LAN origin opt-in applies only to physical-results')
    if not allow_lan_origin and origin.port is not None:
        raise ValueError('An explicit port requires the physical-results LAN opt-in')
    if mode == 'prepare' and value['origin'] != 'https://rm5-synthetic.invalid':
        raise ValueError('Offline preparation must use the reserved .invalid origin')
    if mode == 'physical' and not origin.hostname.endswith('.up.railway.app'):
        raise ValueError('This acceptance entry is limited to a Railway-generated domain')
    if mode == 'physical-results':
        expected_host = f'https://{origin.hostname}'
        if allow_lan_origin:
            if not origin.hostname.endswith('.local') or origin.port != LAN_RESULTS_PORT:
                raise ValueError('LAN results require the confirmed .local host on port 18443')
            expected_host += f':{LAN_RESULTS_PORT}'
        elif origin.hostname.endswith('.local'):
            raise ValueError('A .local host requires the physical-results LAN opt-in')
        if (value['origin'] != expected_origin or expected_origin != expected_host
                or len(origin.hostname) > 253 or origin.hostname.endswith('.invalid')
                or re.fullmatch(r'(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+'
                                r'[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?', origin.hostname) is None):
            raise ValueError('Result HTTPS requires an explicitly confirmed exact DNS origin')
    elif expected_origin is not None:
        raise ValueError('An explicit result origin only applies to native results mode')
    for field in ('warehouse_id', 'pairing_epoch', 'recipient_key_id', 'receipt_key_id'):
        if str(uuid.UUID(value[field])) != value[field]:
            raise ValueError('Non-canonical pairing UUID')
    for field in ('recipient_public', 'receipt_public'):
        key32(value[field])
    if result_mode:
        if (str(uuid.UUID(value['result_signing_key_id'])) != value['result_signing_key_id']
                or len({value[key] for key in ('recipient_key_id', 'receipt_key_id', 'result_signing_key_id')}) != 3
                or len({value[key] for key in ('recipient_public', 'receipt_public', 'result_signing_public')}) != 3):
            raise ValueError('Invalid result signing identity')
        key32(value['result_signing_public'])
    return value


def rehearsal_offer(result_prepare: bool = False) -> str:
    # Disposable public bytes: never used to encrypt/upload. No corresponding private key is persisted.
    value = {'protocol': 'oha-relay-pairing-v1', 'origin': 'https://rm5-synthetic.invalid'}
    for field in ('warehouse_id', 'pairing_epoch', 'recipient_key_id', 'receipt_key_id'):
        value[field] = str(uuid.uuid4())
    for field in ('recipient_public', 'receipt_public'):
        value[field] = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip('=')
    if result_prepare:
        # Use the reviewed valid public signer from the shared offline vector.
        vector = Path(__file__).resolve().parents[1] / 'fixtures/relay_result_v1_vectors.json'
        value.update(protocol='oha-relay-pairing-v2', result_signing_key_id=str(uuid.uuid4()),
                     result_signing_public=json.loads(vector.read_text())['pairing']['result_signing_public'])
    return canonical(value)


def validate_usb_mode(mode: str, usb_mode: str | None, result_prepare: bool, allow_lan_origin: bool,
                      *, expected_origin: str | None = None) -> None:
    if usb_mode is None:
        return
    if usb_mode == 'online' and mode == 'physical-results' and allow_lan_origin and not result_prepare:
        return
    if usb_mode == 'offline' and mode == 'prepare' and result_prepare and not allow_lan_origin:
        return
    if (usb_mode == 'railway' and mode == 'physical-results' and not result_prepare and not allow_lan_origin
            and expected_origin is not None and RAILWAY_HTTPS.fullmatch(expected_origin)):
        return
    raise ValueError('USB admission requires exact Railway HTTPS, an explicit LAN results run or a v2 offline rehearsal')


def parse_ephemeral_recipient(awaiting: dict, enrollment: dict, offer: dict) -> str:
    value = awaiting.get('credential_recipient_public')
    if (not isinstance(value, str) or not re.fullmatch('[A-Za-z0-9_-]{43}', value)
            or value in {enrollment.get('device_public'), enrollment.get('result_recipient_public'),
                         offer.get('receipt_public'), offer.get('recipient_public'), offer.get('result_signing_public')}):
        raise ValueError('Expected a dedicated ephemeral USB credential recipient')
    key32(value)
    return value


def prepare_config(original: dict, raw: str, mode: str, session: str, build_id: str,
                   result_prepare: bool = False, *, expected_origin: str | None = None,
                   allow_lan_origin: bool = False, usb_mode: str | None = None) -> dict:
    validate_usb_mode(mode, usb_mode, result_prepare, allow_lan_origin, expected_origin=expected_origin)
    validate_offer(raw, mode, result_prepare, expected_origin=expected_origin, allow_lan_origin=allow_lan_origin)
    if str(uuid.UUID(session)) != session:
        raise ValueError('Non-canonical session UUID')
    config = copy.deepcopy(original)
    config.pop('HealthBridgeTests', None)
    target = config['HealthBridgeUITests']
    # Do not retain automatic screenshots/video of manual credential entry.
    # Explicit A1/A2 evidence attachments are captured after the secret is saved.
    target['SystemAttachmentLifetime'] = 'keepNever'
    target['UserAttachmentLifetime'] = 'keepAlways'
    target.pop('SkipTestIdentifiers', None)
    env = target.setdefault('EnvironmentVariables', {})
    for name in list(env):
        if name.startswith(('RM4_', 'RM5_')):
            del env[name]
    env.update(RM5_NATIVE_MODE=mode, RM5_NATIVE_SESSION=session, RM5_NATIVE_OFFER=raw,
               RM5_NATIVE_FINGERPRINT=hashlib.sha256(raw.encode()).hexdigest(),
               RM5_EXPECTED_BUILD_ID=require_build_id(build_id))
    if result_prepare:
        env['RM5_RESULT_PREPARE'] = '1'
    if allow_lan_origin:
        # Bind the explicit LAN choice into the verified xctestrun.
        env['RM5_ACCEPTANCE_LAN'] = '1'
    if usb_mode:
        env['RM5_USB_CREDENTIAL'] = usb_mode
    if usb_mode == 'railway':
        env['RM5_USB_EXPECTED_RAILWAY_ORIGIN'] = expected_origin
    target['CommandLineArguments'] = []
    target['OnlyTestIdentifiers'] = ['HealthBridgeUITests/' + METHODS[mode]]
    return config


def result(status: dict, session: str, raw: str, exit_code: int, build_id: str,
           result_prepare: bool = False, *, expected_origin: str | None = None,
           allow_lan_origin: bool = False, usb_mode: str | None = None) -> dict:
    """Cleanup, a zero exit code or a skipped test alone never proves a normal business loop."""
    if status.get('session') != session:
        raise ValueError('Status belongs to another acceptance session')
    mode = status.get('mode')
    validate_usb_mode(mode, usb_mode, result_prepare, allow_lan_origin, expected_origin=expected_origin)
    offer = validate_offer(raw, mode, result_prepare, expected_origin=expected_origin, allow_lan_origin=allow_lan_origin)
    online_results = mode == 'physical-results'
    result_mode = result_prepare or online_results
    events = status.get('events', [])
    stages = [item['stage'] for item in events]
    expected = ['started', 'build_observed', 'prepared']
    if mode in ONLINE or usb_mode:
        expected += ['awaiting_credential']
    if usb_mode in USB_ONLINE:
        expected += ['https_started', 'credential_input']
    else:
        expected += ['credential_input']
        if mode in ONLINE:
            expected += ['https_started']
    if mode in ONLINE:
        expected += ['queued_observed', 'a1_retained', 'a2_released']
        if online_results:
            expected += ['result_waiting', 'result_first', 'queued_observed_second', 'a1_retained_second',
                         'a2_released_second', 'result_before_offline', 'result_second_offline']
        expected += ['phone_complete']
    else:
        expected += ['preparation_complete']
    expected += ['cleanup']
    valid = stages == expected and exit_code == 0
    enrollment_valid = status.get('build_id') == require_build_id(build_id)
    by_stage = {item['stage']: item for item in events}
    prepared = by_stage.get('prepared', {})
    enrollment = prepared.get('enrollment', {})
    enrollment_valid &= prepared.get('fingerprint') == hashlib.sha256(raw.encode()).hexdigest()
    protocol = 'oha-relay-device-enrollment-v2' if result_mode else 'oha-relay-device-enrollment-v1'
    enrollment_valid &= enrollment.get('protocol') == protocol
    enrollment_valid &= all(enrollment.get(k) == offer[k] for k in ('warehouse_id', 'pairing_epoch'))
    try:
        fields = {'protocol', 'warehouse_id', 'pairing_epoch', 'device_id',
                  'device_signing_key_id', 'device_public', 'upload_principal_id', 'upload_key_id'}
        uuid_fields = ['device_id', 'device_signing_key_id', 'upload_principal_id', 'upload_key_id']
        if result_mode:
            fields |= {'result_recipient_key_id', 'result_recipient_public'}
            uuid_fields.append('result_recipient_key_id')
        if set(enrollment) != fields:
            raise ValueError('Unexpected public enrollment')
        key32(enrollment['device_public'])
        if result_mode:
            public_keys = (enrollment['device_public'], enrollment['result_recipient_public'],
                           offer['recipient_public'], offer['receipt_public'], offer['result_signing_public'])
            key32(enrollment['result_recipient_public'])
            ids = (enrollment['device_signing_key_id'], enrollment['result_recipient_key_id'], enrollment['upload_key_id'],
                   offer['recipient_key_id'], offer['receipt_key_id'], offer['result_signing_key_id'])
            if len(set(public_keys)) != len(public_keys) or len(set(ids)) != len(ids):
                raise ValueError('Result keys must be distinct from earlier identities')
        for name in uuid_fields:
            if str(uuid.UUID(enrollment[name])) != enrollment[name]:
                raise ValueError('Invalid enrollment UUID')
    except (ValueError, KeyError, TypeError):
        enrollment_valid = False
    valid &= enrollment_valid
    if mode in ONLINE:
        queued = by_stage.get('queued_observed', {})
        valid &= (type(queued.get('pending')) is int and queued['pending'] > 0
                  and queued.get('awaiting') == 0 and queued.get('attention') == 0
                  and queued.get('title') in ('正在同步', '待上传'))
        a1, a2 = by_stage.get('a1_retained', {}), by_stage.get('a2_released', {})
        valid &= (type(a1.get('pending')) is int and a1['pending'] > 0
                  and a1['pending'] == queued.get('pending')
                  and a1.get('title') == '云端已收件，等待 Mac'
                  and a2.get('pending') == 0 and a2.get('title') == 'Mac 已入库')
    if online_results:
        valid &= valid_result_events(by_stage, status.get('consumed_commands', []))
    cleanup = by_stage.get('cleanup', {}).get('status', 'NOT_RUN')
    credential_input = by_stage.get('credential_input', {})
    valid &= cleanup == 'PASS' and credential_input.get('status') == 'PASS'
    if usb_mode:
        through_import = expected[:expected.index('credential_input') + 1]
        usb_valid = (enrollment_valid and stages[:len(through_import)] == through_import
                     and stages.count('credential_input') == 1 and stages.count('awaiting_credential') == 1
                     and credential_input.get('status') == 'PASS' and credential_input.get('method') == 'usb')
        commands = status.get('consumed_commands', [])
        command_prefix = ['activate', 'submit'] if usb_mode in USB_ONLINE else ['submit']
        usb_valid &= commands[:len(command_prefix)] == command_prefix and commands.count('submit') == 1
        try:
            parse_ephemeral_recipient(by_stage.get('awaiting_credential', {}), enrollment, offer)
        except ValueError:
            usb_valid = False
        valid &= usb_valid
    if mode == 'prepare':
        valid &= by_stage.get('preparation_complete', {}).get('network_activation') is False
    names = ('prepared', 'https_started', 'queued_observed', 'a1_retained', 'a2_released', 'phone_complete')
    if online_results:
        names += ('result_waiting', 'result_first', 'queued_observed_second', 'a1_retained_second',
                  'a2_released_second', 'result_before_offline', 'result_second_offline')
    phone_steps = {name: ('OBSERVED' if name in by_stage else 'NOT_RUN') for name in names}
    report = {'mode': mode, 'phone_steps': phone_steps, 'entry_status': 'PASS' if valid else 'FAIL',
            'phone_https': ('PASS' if valid else ('PARTIAL' if 'https_started' in stages else 'NOT_RUN')) if mode in ONLINE else 'NOT_RUN',
            'mac_sqlcipher_and_worker': 'NOT_RUN', 'core_business': 'PARTIAL', 'rm5': 'PARTIAL',
            'cleanup': cleanup, 'model_calls': 0, 'data_class': 'synthetic',
            'deferred': '用户要求后置：业务异常与恢复、睡眠、首次解锁前',
            'scope': 'Native UI evidence only; backend records and safety gates must be checked separately'}
    if usb_mode:
        report['synthetic_usb_credential'] = 'PASS' if usb_valid else 'FAIL'
    if online_results:
        report['phone_result_evidence'] = 'PASS' if valid else ('PARTIAL' if 'https_started' in stages else 'NOT_RUN')
        report['pairing_version'] = 'v2'
        report['endpoint_scope'] = 'local-lan-https' if allow_lan_origin else (
            'railway-https' if usb_mode == 'railway' else 'confirmed-https-origin')
    return report


def private_json(path: Path, value: dict) -> None:
    private_write(path, (json.dumps(value, ensure_ascii=False, indent=2) + '\n').encode())


def clean_device_scope(listing: dict) -> bool:
    entries = listing.get('files')
    if not isinstance(entries, list):
        return False
    allowed = {'outbox', 'relay-outbox', 'relay-checkpoints', 'relay-outbox.results'}
    return all(isinstance(item, dict) and item.get('relativePath') in allowed
               and item.get('resources', {}).get('isDirectory') is True
               and item.get('resources', {}).get('isSymbolicLink') is False for item in entries)


def empty_scope(device: str, mode: str) -> None:
    if not device:
        raise ValueError('Select a device or simulator explicitly')
    if mode == 'prepare':
        apps = subprocess.check_output(['xcrun', 'simctl', 'listapps', device])
        listing = json.loads(subprocess.run(['plutil', '-convert', 'json', '-o', '-', '-'],
                                            input=apps, check=True, capture_output=True).stdout)
        if not isinstance(listing, dict):
            raise ValueError('Cannot establish isolated simulator installation state')
        if BUNDLE not in listing:
            return  # The validated test run will install the isolated product.
        container = Path(subprocess.check_output(['xcrun', 'simctl', 'get_app_container', device, BUNDLE, 'data'], text=True).strip())
        if any(p.is_file() for p in (container / 'Library/Application Support/HealthBridge').rglob('*')):
            raise ValueError('Isolated app contains existing scope; do not overwrite or automatically delete it')
    else:
        with tempfile.TemporaryDirectory(prefix='oha-rm5-preflight-') as folder:
            root = Path(folder)
            details = device_json(device, root / 'details.json', 'info', 'details')
            hardware = details.get('hardwareProperties', {})
            if hardware.get('reality') != 'physical' or hardware.get('deviceType') != 'iPhone':
                raise ValueError('Requires a physical iPhone')
            apps = device_json(device, root / 'apps.json', 'info', 'apps', '--filter',
                               f"bundleIdentifier == '{BUNDLE}'")
            if apps.get('apps') == []:
                return  # The validated XCTest products will install a new isolated container.
            if not isinstance(apps.get('apps'), list) or len(apps['apps']) != 1:
                raise ValueError('Cannot establish isolated app installation state')
            listing = device_json(device, root / 'files.json', 'info', 'files', '--domain-type',
                                  'appDataContainer', '--domain-identifier', BUNDLE, '--subdirectory',
                                  'Library/Application Support/HealthBridge', '--recurse')
            # Normal deletion retains known empty directories. Recursive files/unknown paths still fail closed.
            if not clean_device_scope(listing):
                raise ValueError('Isolated device scope is not confirmed empty')


def validate_observation_product(products: Path, config: dict, *, results: bool = False,
                                 usb_mode: str | None = None) -> None:
    """Called after codesign/profile checks; Release or an old App cannot enter physical mode."""
    products = products.resolve()
    app = Path(config['HealthBridgeUITests']['UITargetAppPath'].replace('__TESTROOT__', str(products))).resolve()
    if not app.is_relative_to(products):
        raise ValueError('Observation app is outside the validated build')
    info = plistlib.loads((app/'Info.plist').read_bytes())
    executable = info['CFBundleExecutable']
    if info['CFBundleIdentifier'] != BUNDLE or Path(executable).name != executable:
        raise ValueError('Unexpected observation app')
    # Xcode can place Debug Swift code in a signed debug dylib beside the launch stub.
    paths = [app/executable, app/(executable+'.debug.dylib')]
    binaries = [p.read_bytes() for p in paths if p.is_file() and not p.is_symlink()]
    if not any(b'RM5_QUEUE_OBSERVATION' in raw for raw in binaries):
        raise ValueError('Physical mode requires the current Debug upload observation point')
    if results and not any(b'RM5_RESULT_OBSERVATION' in raw for raw in binaries):
        raise ValueError('Physical results require the isolated Debug result observation point')
    if usb_mode and not any(b'RM5_USB_CREDENTIAL' in raw for raw in binaries):
        raise ValueError('USB credential acceptance requires the isolated Debug import point')
    if usb_mode == 'railway' and not any(b'RM5_USB_EXPECTED_OFFER_SHA256' in raw for raw in binaries):
        raise ValueError('Railway USB requires the current Debug offer binding')


def configured_run(original: dict, products: Path, raw: str, mode: str, session: str, build_id: str,
                   result_prepare: bool = False, *, expected_origin: str | None = None,
                   allow_lan_origin: bool = False, usb_mode: str | None = None) -> bytes:
    # __TESTROOT__ must point at the original products, not the session directory.
    def resolve(value):
        if isinstance(value, str):
            return value.replace('__TESTROOT__', str(products))
        if isinstance(value, list):
            return [resolve(item) for item in value]
        if isinstance(value, dict):
            return {key: resolve(item) for key, item in value.items()}
        return value

    return plistlib.dumps(resolve(prepare_config(original, raw, mode, session, build_id, result_prepare,
                                                 expected_origin=expected_origin, allow_lan_origin=allow_lan_origin,
                                                 usb_mode=usb_mode)))


def configure(args: argparse.Namespace) -> None:
    physical_prepare = getattr(args, 'physical_prepare', False)
    result_prepare = getattr(args, 'result_prepare', False)
    expected_origin = getattr(args, 'expected_origin', None)
    allow_lan_origin = getattr(args, 'allow_lan_origin', False)
    usb_mode = getattr(args, 'usb_credential', None)
    validate_usb_mode(args.mode, usb_mode, result_prepare, allow_lan_origin, expected_origin=expected_origin)
    if physical_prepare and args.mode != 'prepare':
        raise ValueError('Physical preparation requires offline prepare mode')
    raw = args.offer.read_text().strip() if args.offer else (rehearsal_offer(True) if result_prepare else rehearsal_offer())
    validate_offer(raw, args.mode, result_prepare, expected_origin=expected_origin, allow_lan_origin=allow_lan_origin)
    session = str(uuid.uuid4())
    build_directory = args.build.resolve()
    manifest, manifest_hash, xctestrun, original = verify_build(build_directory, args.reviewed_sha)
    physical = args.mode in ONLINE or physical_prepare
    if manifest['platform'] != ('iphoneos' if physical else 'simulator'):
        raise ValueError('Build platform does not match acceptance mode')
    if physical:
        # Gate before any device contact. These checks include both host and runner profiles/entitlements.
        profiles = validate_products(xctestrun.parent, original)
        if not args.device or any(args.device not in p.get('ProvisionedDevices', []) for p in profiles):
            raise ValueError('Selected physical device is not covered by both profiles')
    validate_observation_product(xctestrun.parent, original, results=args.mode == 'physical-results', usb_mode=usb_mode)
    configured_bytes = configured_run(original, xctestrun.parent, raw, args.mode, session, manifest['build_id'],
                                      result_prepare, expected_origin=expected_origin, allow_lan_origin=allow_lan_origin,
                                      usb_mode=usb_mode)
    output = args.output.resolve()
    if output.is_relative_to(Path(__file__).resolve().parents[1]):
        raise ValueError('Keep acceptance session files outside the repository')
    empty_scope(args.device, 'physical' if physical else 'prepare')
    output.mkdir(mode=0o700, parents=True, exist_ok=False)
    configured = output / 'native.xctestrun'
    private_write(configured, configured_bytes)
    private_json(output / 'session.json', {'session': session, 'mode': args.mode, 'offer': raw,
                 'result_prepare': result_prepare,
                 'expected_origin': expected_origin,
                 'allow_lan_origin': allow_lan_origin,
                 **({'usb_credential': usb_mode} if usb_mode else {}),
                 'physical_device': physical, 'build': str(build_directory), 'reviewed_sha': args.reviewed_sha,
                 'test': TEST + METHODS[args.mode],
                 'device': args.device, 'provenance': public_manifest(manifest, manifest_hash, sha256(configured_bytes))})
    print(configured)


def load_session(directory: Path) -> dict:
    return json.loads(private_read(directory / 'session.json'))


def verify_session_products(directory: Path, context: dict, *, check_device=False) -> None:
    manifest, manifest_hash, xctestrun, original = verify_build(Path(context['build']), context['reviewed_sha'])
    configured = private_read(directory / 'native.xctestrun')
    configured_hash = sha256(configured)
    if public_manifest(manifest, manifest_hash, configured_hash) != context['provenance']:
        raise ValueError('Configured run or signed products no longer match the session')
    method = METHODS[context['mode']]
    physical = context['physical_device']
    if (manifest['platform'] != ('iphoneos' if physical else 'simulator')
            or (context['mode'] in ONLINE and not physical) or context['test'] != TEST + method
            or configured != configured_run(original, xctestrun.parent, context['offer'], context['mode'],
                                            context['session'], manifest['build_id'], context.get('result_prepare', False),
                                            expected_origin=context.get('expected_origin'),
                                            allow_lan_origin=context.get('allow_lan_origin', False),
                                            usb_mode=context.get('usb_credential'))):
        raise ValueError('Configured XCTest identity does not match the session')
    if check_device and physical:
        profiles = validate_products(xctestrun.parent, original)
        if not context['device'] or any(context['device'] not in p.get('ProvisionedDevices', []) for p in profiles):
            raise ValueError('Selected physical device is not covered by both profiles')


def verify_launch(directory: Path, context: dict) -> None:
    launched = json.loads(private_read(directory / 'launch.json'))
    if launched != {'session_sha256': sha256(private_read(directory / 'session.json'))}:
        raise ValueError('The verified Xcode launch does not match this session')
    verify_session_products(directory, context)


def run(args: argparse.Namespace) -> None:
    directory = args.session.resolve()
    context = load_session(directory)
    verify_session_products(directory, context, check_device=True)
    physical = context['physical_device']
    device = context['device']
    empty_scope(device, 'physical' if physical else 'prepare')
    platform = 'iOS' if physical else 'iOS Simulator'
    command = ['xcodebuild', 'test-without-building', '-xctestrun', str(directory / 'native.xctestrun'),
               '-destination', f'platform={platform},id={device}', '-parallel-testing-enabled', 'NO',
               '-only-testing:' + context['test'], '-resultBundlePath', str(directory / 'tests.xcresult')]
    with os.fdopen(os.open(directory / 'xcode.log', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'wb') as log:
        private_json(directory / 'launch.json', {'session_sha256': sha256(private_read(directory / 'session.json'))})
        completed = subprocess.run(command, env=xcode_environment(), stdout=log, stderr=subprocess.STDOUT)
    private_json(directory / 'xcode-exit.json', {'exit_code': completed.returncode})
    raise SystemExit(completed.returncode)


def read_status(context: dict, output: Path) -> dict:
    filename = f"rm5-{context['session']}-status.json"
    if context['mode'] == 'prepare' and not context.get('physical_device', False):
        container = Path(subprocess.check_output(['xcrun', 'simctl', 'get_app_container', context['device'], RUNNER, 'data'], text=True).strip())
        value = json.loads((container / 'Documents' / filename).read_text())
    else:
        with tempfile.TemporaryDirectory(prefix='oha-rm5-status-') as folder:
            destination = Path(folder) / 'status.json'
            device_json(context['device'], Path(folder) / 'copy.json', 'copy', 'from', '--source',
                        'Documents/' + filename, '--destination', str(destination),
                        '--domain-type', 'appDataContainer', '--domain-identifier', RUNNER)
            value = json.loads(destination.read_text())
    if value.get('session') != context['session'] or value.get('mode') != context['mode']:
        raise ValueError('Wrong device status scope')
    if value.get('build_id') is not None and value['build_id'] != context['provenance']['build_id']:
        raise ValueError('Running App build does not match this session')
    if output.exists():
        raise ValueError('Choose a new status output; previous evidence is immutable')
    private_json(output, value)
    return value


def credential_device_path(context: dict) -> str:
    return f"Documents/rm5-{context['session']}-credential.json"


def copy_to_container(context: dict, source: Path, destination: str, bundle: str) -> None:
    if context['physical_device']:
        device_json(context['device'], source.parent / 'copy.json', 'copy', 'to', '--source', str(source),
                    '--destination', destination, '--domain-type', 'appDataContainer', '--domain-identifier', bundle)
    else:
        container = Path(subprocess.check_output(
            ['xcrun', 'simctl', 'get_app_container', context['device'], bundle, 'data'], text=True).strip())
        private_write(container / destination, private_read(source))


def verify_credential_file_removed(context: dict) -> None:
    relative = credential_device_path(context)
    if context['physical_device']:
        with tempfile.TemporaryDirectory(prefix='oha-rm5-credential-cleanup-') as directory:
            listing = device_json(context['device'], Path(directory) / 'files.json', 'info', 'files',
                                  '--domain-type', 'appDataContainer', '--domain-identifier', BUNDLE,
                                  '--subdirectory', 'Documents')
        files = listing.get('files')
        if not isinstance(files, list) or any(item.get('relativePath') == Path(relative).name for item in files):
            raise ValueError('The App USB credential file was not confirmed removed')
    else:
        container = Path(subprocess.check_output(
            ['xcrun', 'simctl', 'get_app_container', context['device'], BUNDLE, 'data'], text=True).strip())
        if os.path.lexists(container / relative):
            raise ValueError('The App USB credential file remains')


def scoped_usb_key(source: Path, enrollment: dict, offer: dict, *, railway: bool = False) -> bytes:
    from health_server.relay_config import RelayConfig, pairing_mapping
    from phone_results_mac_session import setup_pairing

    parent = source.parent
    info = parent.lstat()
    if (source.name != 'phone-upload-key.txt' or parent.absolute() != parent.resolve()
            or not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid()
            or stat.S_IMODE(info.st_mode) != 0o700 or stat.S_IMODE(source.lstat().st_mode) != 0o600):
        raise ValueError('Expected the private one-time Mac coordinator credential path')
    if railway:
        # The registration schema is origin-free. Match the exact offer from the same Mac scope.
        mac_offer = parent / 'offer.json'
        if (stat.S_IMODE(mac_offer.lstat().st_mode) != 0o600
                or private_read(mac_offer) != canonical(offer).encode()):
            raise ValueError('USB Railway offer does not match the Mac registration scope')
    config_file = parent / 'relay-config.json'
    if stat.S_IMODE(config_file.lstat().st_mode) != 0o600:
        raise ValueError('Expected the private Mac relay registration file')
    registration = RelayConfig.from_mapping(json.loads(private_read(config_file)), parent)
    upload = [credential for credential in registration.credentials if credential.role == 'upload']
    if (not registration.results_enabled or len(registration.pairings) != 1 or len(upload) != 1
            or pairing_mapping(registration.pairings[0]) != setup_pairing(offer, enrollment)
            or (upload[0].principal_id, upload[0].key_id, upload[0].device_id, upload[0].pairing_epoch) !=
               (enrollment['upload_principal_id'], enrollment['upload_key_id'],
                enrollment['device_id'], enrollment['pairing_epoch'])):
        raise ValueError('USB credential is outside the matching synthetic registration')
    secret = private_read(source)
    if re.fullmatch(b'[A-Za-z0-9_-]{43}\n?', secret) is None:
        raise ValueError('Expected a canonical restricted one-use credential file')
    key = key32(secret.rstrip(b'\n').decode('ascii'))
    if not hmac.compare_digest(key, upload[0].secret):
        raise ValueError('USB credential does not match the registered upload key')
    return key


def deliver_usb_credential(context: dict, status: dict, source: Path | None) -> None:
    usb_mode = context['usb_credential']
    expected_origin = context.get('expected_origin')
    allow_lan = context.get('allow_lan_origin', False)
    result_prepare = context.get('result_prepare', False)
    validate_usb_mode(context['mode'], usb_mode, result_prepare, allow_lan, expected_origin=expected_origin)
    online = usb_mode in USB_ONLINE
    if online and context['physical_device'] is not True:
        raise ValueError('Online USB handoff requires a physical iPhone')
    if status.get('consumed_commands') != (['activate'] if online else []):
        raise ValueError('USB handoff requires the first pending submit')
    if [event['stage'] for event in status['events']] != ['started', 'build_observed', 'prepared', 'awaiting_credential']:
        raise ValueError('USB handoff is not at the verified enrollment stage')
    offer = validate_offer(context['offer'], context['mode'], result_prepare,
                           expected_origin=expected_origin, allow_lan_origin=allow_lan)
    prepared = status['events'][-2]
    enrollment = prepared['enrollment']
    if (status.get('session') != context['session'] or status.get('build_id') != context['provenance']['build_id']
            or prepared['fingerprint'] != sha256(context['offer'].encode())
            or enrollment.get('protocol') != 'oha-relay-device-enrollment-v2'
            or any(enrollment.get(field) != offer[field] for field in ('warehouse_id', 'pairing_epoch'))):
        raise ValueError('USB handoff does not match the verified phone enrollment')
    public = parse_ephemeral_recipient(status['events'][-1], enrollment, offer)
    if online != (source is not None):
        raise ValueError('Online mode needs a private synthetic credential file; offline only uses the public sentinel')
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'services/health-server'))
    from health_server.relay_crypto import canonical as wire
    from rm5_iphone_credential_seal import PROTOCOL, seal_credential
    key = (OFFLINE_CREDENTIAL_SENTINEL if source is None
           else scoped_usb_key(source, enrollment, offer, railway=usb_mode == 'railway'))
    verify_credential_file_removed(context)
    with tempfile.TemporaryDirectory(prefix='oha-rm5-usb-credential-') as directory:
        folder = Path(directory)
        if context['physical_device']:
            observed = device_json(context['device'], folder / 'transport.json', 'info', 'details')
            if observed.get('connectionProperties', {}).get('transportType') != 'wired':
                raise ValueError('The credential handoff requires the verified wired iPhone connection')
        header = {'protocol': PROTOCOL, 'session': context['session'], 'build_id': status['build_id'],
                  'enrollment_sha256': sha256(wire(enrollment)), 'expires_at': int(time.time()) + 60}
        delivery = folder / 'credential.json'
        private_write(delivery, seal_credential(header, public, key))
        copy_to_container(context, delivery, credential_device_path(context), BUNDLE)


def command(args: argparse.Namespace) -> None:
    context = load_session(args.session)
    mode = context['mode']
    usb_mode = context.get('usb_credential')
    offline = usb_mode == 'offline'
    credential = getattr(args, 'credential_file', None)
    if not context.get('device') or (mode not in ONLINE and not (offline and args.action in ('submit', 'abort'))):
        raise ValueError('Device commands require a validated physical session or USB rehearsal')
    if credential is not None and not (usb_mode in USB_ONLINE and args.action == 'submit'):
        raise ValueError('A private credential file is only allowed for an online USB submit')
    online_results = mode == 'physical-results'
    if usb_mode or online_results or args.action in ('activate', 'submit', 'upload'):
        verify_launch(args.session, context)
    with tempfile.TemporaryDirectory(prefix='oha-rm5-stage-') as folder:
        status = read_status(context, Path(folder) / 'status.json')
    stages = [event['stage'] for event in status.get('events', [])]
    if args.action != 'abort' and (status.get('build_id') != context['provenance']['build_id']
                                  or 'build_observed' not in stages):
        raise ValueError('A matching running App build must be observed before advancing')
    if args.action in status.get('consumed_commands', []):
        raise ValueError('Command already consumed; do not resend')
    expected = {'activate': 'prepared', 'submit': 'awaiting_credential',
                'upload': 'queued_observed', 'observe_a2': 'a1_retained', 'finish': 'a2_released'}
    if online_results:
        expected.update(RESULT_COMMANDS, finish='result_second_offline')
    if args.action != 'abort' and args.action not in expected:
        raise ValueError('Command not allowed for this acceptance mode')
    if args.action != 'abort' and (not stages or stages[-1] != expected[args.action]):
        raise ValueError('Command does not match the observed native stage')
    value = {'session': context['session'], 'command': args.action}
    if usb_mode and args.action == 'submit':
        deliver_usb_credential(context, status, credential)
    if args.action in ('upload', 'upload_second'):
        proof = json.loads(args.queued_evidence.read_text()) if args.queued_evidence else {}
        validate_queued_proof(proof)
        queued = status['events'][-1]
        if (proof.get('session') != context['session'] or proof.get('status') != 'PASS'
                or proof.get('batch_count') != queued.get('pending')):
            raise ValueError('A matching read-only queued snapshot is required before upload')
        phase = 2 if args.action == 'upload_second' else 1
        if online_results and (proof.get('build_id') != context['provenance']['build_id']
                               or proof.get('phase') != phase or proof['batch_count'] != 1):
            raise ValueError('Queued proof does not belong to this result session phase')
    if args.action == 'read_second':
        witness = getattr(args, 'result_evidence', None)
        if witness is None:
            raise ValueError('Mac stopped/publication proof is required before reading result 2')
        raw_witness = private_read(witness)
        validate_offline_witness(json.loads(raw_witness), status, context)
        expected_release = {'evidence_sha256': sha256(raw_witness)}
        release = args.session / 'offline-release.json'
        if release.exists():
            if json.loads(private_read(release)) != expected_release:
                raise ValueError('Release attempt must use exactly the previously verified Mac evidence')
        else:
            private_json(release, expected_release)

    def signal_app(action):
        with tempfile.TemporaryDirectory(prefix='oha-rm5-app-signal-') as folder:
            source = Path(folder) / 'signal.json'
            private_json(source, {'session': context['session'], 'command': action})
            device_json(context['device'], Path(folder) / 'copy.json', 'copy', 'to', '--source', str(source),
                        '--destination', f"Documents/rm5-{context['session']}-{action}.json",
                        '--domain-type', 'appDataContainer', '--domain-identifier', BUNDLE)
    # The runner only receives public control; USB mode copies sealed data to the signed App container separately.
    with tempfile.TemporaryDirectory(prefix='oha-rm5-command-') as folder:
        source = Path(folder) / 'command.json'
        private_json(source, value)
        try:
            destination = f"Documents/rm5-{context['session']}-{args.action}.json"
            if offline:
                copy_to_container(context, source, destination, RUNNER)
            else:
                device_json(context['device'], Path(folder) / 'copy.json', 'copy', 'to', '--source', str(source),
                            '--destination', destination, '--domain-type', 'appDataContainer', '--domain-identifier', RUNNER)
        except subprocess.CalledProcessError:
            # The runner promptly removes consumed commands. A transfer can
            # report failure after that unlink; only its scoped ack resolves it.
            acknowledged = read_status(context, Path(folder) / 'ack.json')
            if args.action not in acknowledged.get('consumed_commands', []):
                raise
    if args.action in ('upload', 'upload_second'):
        # The runner must enter its A1 wait before the App can begin uploading.
        signal_app(args.action)
    if args.action == 'abort' and stages[-1:] in (['queued_observed'], ['queued_observed_second']):
        # The App treats an abort value as cancellation, not upload permission.
        gate = 'upload_second' if stages[-1].endswith('_second') else 'upload'
        with tempfile.TemporaryDirectory(prefix='oha-rm5-app-abort-') as folder:
            source = Path(folder) / 'signal.json'
            private_json(source, value)
            device_json(context['device'], Path(folder) / 'copy.json', 'copy', 'to', '--source', str(source),
                        '--destination', f"Documents/rm5-{context['session']}-{gate}.json",
                        '--domain-type', 'appDataContainer', '--domain-identifier', BUNDLE)
    print('Command delivered; this does not establish business success')


def validate_queued_proof(proof: dict) -> None:
    records = proof.get('records')
    count = proof.get('batch_count')
    session = proof.get('session', '')
    if (str(uuid.UUID(session)) != session or proof.get('status') != 'PASS'
            or proof.get('data_class') != 'synthetic' or type(proof.get('model_calls')) is not int
            or proof['model_calls'] != 0 or type(count) is not int or count <= 0
            or not isinstance(records, list) or len(records) != count):
        raise ValueError('Expected complete synthetic queued evidence')
    hashes = ('device_sha256', 'batch_sha256', 'body_sha256', 'envelope_id_sha256', 'envelope_sha256')
    for row in records:
        if (not isinstance(row, dict) or row.get('accepted') is not False
                or row.get('checkpoint_committed') is not True
                or any(not isinstance(row.get(k), str) or len(row[k]) != 64
                       or any(c not in '0123456789abcdef' for c in row[k]) for k in hashes)):
            raise ValueError('Expected durable queued records with canonical SHA-256 digests')
    for key in ('batch_sha256', 'envelope_id_sha256'):
        if len({r[key] for r in records}) != count:
            raise ValueError('Duplicate queued identity')


def queued_record(entry: dict, pairing) -> dict:
    from health_server.relay_crypto import canonical as wire, verify_envelope
    verify_envelope(entry['envelope'], pairing)
    header = json.loads(entry['envelope'])['header']
    batch = json.loads(entry['batch'])
    if (header['batch_id'] != entry['id'] or batch['batch_id'] != entry['id']
            or header['envelope_id'] != entry['envelopeID'] or batch['device_id'] != pairing.device_id
            or entry.get('accepted') is not False or entry.get('checkpoint') is not None
            or entry.get('verifiedReceipt') is not None or entry.get('attention') is not None):
        raise ValueError('Expected durable, checkpointed, not-yet-accepted batch')
    return dict(batch_sha256=hashlib.sha256(entry['id'].encode()).hexdigest(),
                device_sha256=hashlib.sha256(pairing.device_id.encode()).hexdigest(),
                envelope_id_sha256=hashlib.sha256(entry['envelopeID'].encode()).hexdigest(),
                envelope_sha256=hashlib.sha256(entry['envelope']).hexdigest(),
                body_sha256=hashlib.sha256(wire(batch)).hexdigest(), accepted=False, checkpoint_committed=True)


def snapshot_queued(args: argparse.Namespace) -> None:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'services/health-server'))
    from health_server.relay_config import parse_pairing
    context = load_session(args.session)
    if context['mode'] not in ONLINE:
        raise ValueError('Requires a physical session')
    online_results = context['mode'] == 'physical-results'
    locator = getattr(args, 'local_locator', None)
    if locator is not None and (not online_results or locator.resolve() == args.output.resolve()):
        raise ValueError('A distinct restricted locator applies only to v2 results')
    outputs = [args.output] + ([locator] if locator else [])
    if any(path.exists() for path in outputs):
        raise ValueError('Choose fresh evidence paths')
    root = 'Library/Application Support/HealthBridge/relay-outbox'
    with tempfile.TemporaryDirectory(prefix='oha-rm5-queued-read-') as folder:
        temp = Path(folder)
        status = read_status(context, temp / 'status.json')
        queued = status['events'][-1]
        stages = ('queued_observed', 'queued_observed_second') if online_results else ('queued_observed',)
        if status.get('build_id') != context['provenance']['build_id'] or queued['stage'] not in stages:
            raise ValueError('Native queued observation not ready')
        enrollment = next(e['enrollment'] for e in status['events'] if e['stage'] == 'prepared')
        offer = validate_offer(context['offer'], context['mode'], expected_origin=context.get('expected_origin'),
                               allow_lan_origin=context.get('allow_lan_origin', False))
        pairing = parse_pairing({k:(enrollment if k in enrollment else offer)[k] for k in (
            'warehouse_id','device_id','pairing_epoch','recipient_key_id','recipient_public',
            'device_signing_key_id','device_public','receipt_key_id','receipt_public')})
        listing = device_json(context['device'], temp/'list.json', 'info', 'files', '--domain-type',
            'appDataContainer', '--domain-identifier', BUNDLE, '--subdirectory', root, '--recurse')
        records = []
        envelopes = []
        for item in listing['files']:
            name = item['relativePath']
            if name == 'owner.plist':
                continue
            if (Path(name).name != name or not name.endswith('.plist')
                    or str(uuid.UUID(Path(name).stem)) != Path(name).stem):
                raise ValueError('Unexpected Outbox file')
            device_json(context['device'], temp/'copy.json', 'copy', 'from', '--source', root+'/'+name,
                '--destination', str(temp/name), '--domain-type', 'appDataContainer', '--domain-identifier', BUNDLE)
            entry = plistlib.loads((temp/name).read_bytes())
            if entry['id'] != Path(name).stem:
                raise ValueError('Outbox filename and batch identity differ')
            records.append(queued_record(entry, pairing))
            envelopes.append(entry['envelopeID'])
        if not records or len(records) != queued['pending'] or (online_results and len(records) != 1):
            raise ValueError('Native UI and actual Outbox count differ')
        if len({r['batch_sha256'] for r in records}) != len(records):
            raise ValueError('Duplicate Outbox identity')
        proof = dict(session=context['session'], status='PASS', batch_count=len(records),
                     records=records, data_class='synthetic', model_calls=0)
        if online_results:
            proof.update(phase=2 if queued['stage'].endswith('_second') else 1, build_id=status['build_id'])
        private_json(args.output, proof)
        if locator:
            private_json(locator, dict(session=context['session'], build_id=proof['build_id'],
                                      phase=proof['phase'], envelope_id=envelopes[0]))
        print(f'Queued readback verified: {len(records)} batches; upload remains held')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    builder = sub.add_parser('build')
    builder.add_argument('--output', type=Path, required=True)
    builder.add_argument('--reviewed-sha', required=True)
    platform = builder.add_mutually_exclusive_group(required=True)
    platform.add_argument('--simulator')
    platform.add_argument('--signing-xcconfig', type=Path)
    builder.set_defaults(func=build)
    prepare = sub.add_parser('configure')
    prepare.add_argument('--build', type=Path, required=True)
    prepare.add_argument('--reviewed-sha', required=True)
    prepare.add_argument('--output', type=Path, required=True)
    prepare.add_argument('--mode', choices=list(METHODS), required=True)
    prepare.add_argument('--expected-origin', help='Exact approved DNS HTTPS origin for physical-results')
    prepare.add_argument('--allow-lan-origin', action='store_true',
                         help='Allow only the confirmed .local HTTPS host on port 18443 in physical-results')
    prepare.add_argument('--usb-credential', choices=['offline', 'online', 'railway'],
                         help='Opt into a v2 rehearsal, a LAN USB handoff or a pinned Railway HTTPS USB handoff')
    prepare.add_argument('--physical-prepare', action='store_true',
                         help='Run the offline public-sentinel preparation on a signed physical device')
    prepare.add_argument('--result-prepare', action='store_true',
                         help='Use the v2 result-enabled pairing only in offline prepare mode')
    prepare.add_argument('--offer', type=Path)
    prepare.add_argument('--device', required=True)
    prepare.set_defaults(func=configure)
    runner = sub.add_parser('run')
    runner.add_argument('--session', type=Path, required=True)
    runner.set_defaults(func=run)
    send = sub.add_parser('command')
    send.add_argument('--session', type=Path, required=True)
    send.add_argument('--action', choices=['activate', 'submit', 'upload', 'observe_a2', 'finish', 'abort',
                                           *RESULT_COMMANDS], required=True)
    send.add_argument('--queued-evidence', type=Path)
    send.add_argument('--result-evidence', type=Path)
    send.add_argument('--credential-file', type=Path, help='Restricted one-use synthetic credential file; USB online submit only')
    send.set_defaults(func=command)
    queued = sub.add_parser('snapshot-queued')
    queued.add_argument('--session', type=Path, required=True)
    queued.add_argument('--output', type=Path, required=True)
    queued.add_argument('--local-locator', type=Path)
    queued.set_defaults(func=snapshot_queued)
    fetch = sub.add_parser('fetch')
    fetch.add_argument('--session', type=Path, required=True)
    fetch.add_argument('--output', type=Path, required=True)
    fetch.set_defaults(func=lambda args: read_status(load_session(args.session), args.output))
    collect = sub.add_parser('report')
    collect.add_argument('--session', type=Path, required=True)
    collect.add_argument('--status', type=Path, required=True)
    collect.add_argument('--result-evidence', type=Path)
    def report(args):
        context = load_session(args.session)
        verify_launch(args.session, context)
        exit_code = json.loads(private_read(args.session / 'xcode-exit.json'))['exit_code']
        if type(exit_code) is not int:
            raise ValueError('Missing Xcode exit status from the verified run')
        value = result(json.loads(private_read(args.status)), context['session'], context['offer'], exit_code,
                       context['provenance']['build_id'], context.get('result_prepare', False),
                       expected_origin=context.get('expected_origin'),
                       allow_lan_origin=context.get('allow_lan_origin', False),
                       usb_mode=context.get('usb_credential'))
        if context.get('usb_credential'):
            verify_credential_file_removed(context)
        if context.get('result_prepare') or context['mode'] == 'physical-results':
            empty_scope(context['device'], 'physical' if context['physical_device'] else 'prepare')
            value['pairing_version'] = 'v2'
        if context['mode'] == 'physical-results' and value['phone_result_evidence'] == 'PASS':
            witness = getattr(args, 'result_evidence', None)
            if witness is None:
                raise ValueError('Final result comparison requires the same Mac offline evidence')
            status = json.loads(private_read(args.status))
            saved = json.loads(private_read(args.session / 'offline-release.json'))
            if saved != {'evidence_sha256': sha256(private_read(witness))}:
                raise ValueError('Final Mac evidence differs from the proof used to release the phone')
            offline = json.loads(private_read(witness))
            validate_offline_witness(offline, status, context)
            observed = next(e for e in status['events'] if e['stage'] == 'result_second_offline')
            if observed['proof'] != offline['second']:
                raise ValueError('Phone result 2 differs from the published Mac evidence')
            value['offline_mac_publication_matched'] = True
        value['build_provenance'] = context['provenance']
        private_json(args.session / 'result.json', value)
        print(canonical(value))
        if value['entry_status'] != 'PASS':
            raise SystemExit(1)
    collect.set_defaults(func=report)
    args = parser.parse_args()
    args.func(args)


if __name__ == '__main__':
    main()
