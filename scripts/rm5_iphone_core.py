#!/usr/bin/env python3
"""Native iPhone normal-path entry. Preparation is offline; no Railway management or model API."""
from __future__ import annotations

import argparse
import base64
import copy
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import uuid
from urllib.parse import urlsplit

from rm4_iphone_lifecycle import BUNDLE, APP_IDS, validate_products, device_json

RUNNER = 'local.openhealthagent.rm4synthetic.HealthBridgeUITests.xctrunner'
TEST = 'HealthBridgeUITests/HealthBridgeUITests/'
PUBLIC_FIELDS = {'protocol', 'origin', 'warehouse_id', 'pairing_epoch', 'recipient_key_id',
                 'receipt_key_id', 'recipient_public', 'receipt_public'}


def canonical(value: dict) -> str:
    return json.dumps(value, sort_keys=True, separators=(',', ':'))


def key32(value: str) -> bytes:
    raw = base64.urlsafe_b64decode(value + '=')
    if len(raw) != 32 or base64.urlsafe_b64encode(raw).decode().rstrip('=') != value:
        raise ValueError('Expected canonical 32-byte base64url')
    return raw


def validate_offer(raw: str, mode: str) -> dict:
    if mode not in ('prepare', 'physical'):
        raise ValueError('Unknown acceptance mode')
    value = json.loads(raw)
    if set(value) != PUBLIC_FIELDS or value['protocol'] != 'oha-relay-pairing-v1':
        raise ValueError('Unexpected pairing offer schema')
    origin = urlsplit(value['origin'])
    if (origin.scheme != 'https' or origin.username or origin.password or origin.port
            or origin.path or origin.query or origin.fragment or not origin.hostname):
        raise ValueError('Expected an HTTPS origin without credentials, port or path')
    if mode == 'prepare' and value['origin'] != 'https://rm5-synthetic.invalid':
        raise ValueError('Offline preparation must use the reserved .invalid origin')
    if mode == 'physical' and not origin.hostname.endswith('.up.railway.app'):
        raise ValueError('This acceptance entry is limited to a Railway-generated domain')
    for field in ('warehouse_id', 'pairing_epoch', 'recipient_key_id', 'receipt_key_id'):
        if str(uuid.UUID(value[field])) != value[field]:
            raise ValueError('Non-canonical pairing UUID')
    for field in ('recipient_public', 'receipt_public'):
        key32(value[field])
    return value


def rehearsal_offer() -> str:
    # Disposable public bytes: never used to encrypt/upload. No corresponding private key is persisted.
    value = {'protocol': 'oha-relay-pairing-v1', 'origin': 'https://rm5-synthetic.invalid'}
    for field in ('warehouse_id', 'pairing_epoch', 'recipient_key_id', 'receipt_key_id'):
        value[field] = str(uuid.uuid4())
    for field in ('recipient_public', 'receipt_public'):
        value[field] = base64.urlsafe_b64encode(os.urandom(32)).decode().rstrip('=')
    return canonical(value)


def prepare_config(original: dict, raw: str, mode: str, session: str) -> dict:
    validate_offer(raw, mode)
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
               RM5_NATIVE_FINGERPRINT=hashlib.sha256(raw.encode()).hexdigest())
    target['CommandLineArguments'] = []
    method = 'testRM5NativePreparation' if mode == 'prepare' else 'testRM5PhysicalHTTPSCore'
    target['OnlyTestIdentifiers'] = ['HealthBridgeUITests/' + method]
    return config


def result(status: dict, session: str, raw: str, exit_code: int) -> dict:
    """Cleanup, a zero exit code or a skipped test alone never proves a normal business loop."""
    if status.get('session') != session:
        raise ValueError('Status belongs to another acceptance session')
    mode = status.get('mode')
    offer = validate_offer(raw, mode)
    events = status.get('events', [])
    stages = [item['stage'] for item in events]
    expected = ['started', 'prepared']
    if mode == 'physical':
        expected += ['awaiting_credential']
    expected += ['credential_input']
    expected += (['preparation_complete'] if mode == 'prepare' else
                 ['https_started', 'a1_retained', 'a2_released', 'phone_complete'])
    expected += ['cleanup']
    valid = stages == expected and exit_code == 0
    by_stage = {item['stage']: item for item in events}
    prepared = by_stage.get('prepared', {})
    enrollment = prepared.get('enrollment', {})
    valid &= prepared.get('fingerprint') == hashlib.sha256(raw.encode()).hexdigest()
    valid &= enrollment.get('protocol') == 'oha-relay-device-enrollment-v1'
    valid &= all(enrollment.get(k) == offer[k] for k in ('warehouse_id', 'pairing_epoch'))
    try:
        if set(enrollment) != {'protocol', 'warehouse_id', 'pairing_epoch', 'device_id',
                               'device_signing_key_id', 'device_public', 'upload_principal_id', 'upload_key_id'}:
            raise ValueError('Unexpected public enrollment')
        key32(enrollment['device_public'])
        for name in ('device_id', 'device_signing_key_id', 'upload_principal_id', 'upload_key_id'):
            if str(uuid.UUID(enrollment[name])) != enrollment[name]:
                raise ValueError('Invalid enrollment UUID')
    except (ValueError, KeyError, TypeError):
        valid = False
    if mode == 'physical':
        a1, a2 = by_stage.get('a1_retained', {}), by_stage.get('a2_released', {})
        valid &= (type(a1.get('pending')) is int and a1['pending'] > 0
                  and a1.get('title') == '云端已收件，等待 Mac'
                  and a2.get('pending') == 0 and a2.get('title') == 'Mac 已入库')
    cleanup = by_stage.get('cleanup', {}).get('status', 'NOT_RUN')
    valid &= cleanup == 'PASS' and by_stage.get('credential_input', {}).get('status') == 'PASS'
    if mode == 'prepare':
        valid &= by_stage.get('preparation_complete', {}).get('network_activation') is False
    phone_steps = {name: ('OBSERVED' if name in by_stage else 'NOT_RUN')
                   for name in ('prepared', 'https_started', 'a1_retained', 'a2_released', 'phone_complete')}
    return {'mode': mode, 'phone_steps': phone_steps, 'entry_status': 'PASS' if valid else 'FAIL',
            'phone_https': ('PASS' if valid else ('PARTIAL' if 'https_started' in stages else 'NOT_RUN')) if mode == 'physical' else 'NOT_RUN',
            'mac_sqlcipher_and_worker': 'NOT_RUN', 'core_business': 'PARTIAL', 'rm5': 'PARTIAL',
            'cleanup': cleanup, 'model_calls': 0, 'data_class': 'synthetic',
            'deferred': '用户要求后置：业务异常与恢复、睡眠、首次解锁前',
            'scope': 'Native UI evidence only; backend records and safety gates must be checked separately'}


def private_json(path: Path, value: dict) -> None:
    with path.open('x') as stream:
        os.chmod(path, 0o600)
        json.dump(value, stream, ensure_ascii=False, indent=2)
        stream.write('\n')


def validate_sim_products(products: Path, config: dict) -> None:
    products = products.resolve()
    target = config['HealthBridgeUITests']
    observed = set()
    for name in ('TestHostPath', 'UITargetAppPath'):
        path = Path(target[name].replace('__TESTROOT__', str(products))).resolve()
        if not path.is_relative_to(products):
            raise ValueError('Product outside selected build')
        bundle = plistlib.loads((path / 'Info.plist').read_bytes())['CFBundleIdentifier']
        observed.add(bundle)
        subprocess.run(['codesign', '--verify', '--deep', '--strict', str(path)], capture_output=True, check=True)
    if observed != APP_IDS:
        raise ValueError('Refusing a non-isolated simulator product')


def clean_device_scope(listing: dict) -> bool:
    entries = listing.get('files')
    if not isinstance(entries, list):
        return False
    allowed = {'outbox', 'relay-outbox', 'relay-checkpoints'}
    return all(isinstance(item, dict) and item.get('relativePath') in allowed
               and item.get('resources', {}).get('isDirectory') is True
               and item.get('resources', {}).get('isSymbolicLink') is False for item in entries)


def empty_scope(device: str, mode: str) -> None:
    if not device:
        raise ValueError('Select a device or simulator explicitly')
    if mode == 'prepare':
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


def configure(args: argparse.Namespace) -> None:
    physical_prepare = getattr(args, 'physical_prepare', False)
    if physical_prepare and args.mode != 'prepare':
        raise ValueError('Physical preparation requires offline prepare mode')
    raw = args.offer.read_text().strip() if args.offer else rehearsal_offer()
    session = str(uuid.uuid4())
    original = plistlib.loads(args.xctestrun.read_bytes())
    if args.mode == 'physical' or physical_prepare:
        # Gate before any device contact. These checks include both host and runner profiles/entitlements.
        profiles = validate_products(args.xctestrun.parent, original)
        if not args.device or any(args.device not in p.get('ProvisionedDevices', []) for p in profiles):
            raise ValueError('Selected physical device is not covered by both profiles')
    else:
        validate_sim_products(args.xctestrun.parent, original)
    config = prepare_config(original, raw, args.mode, session)
    empty_scope(args.device, 'physical' if physical_prepare else args.mode)
    args.output.mkdir(mode=0o700, parents=True, exist_ok=False)
    # __TESTROOT__ must still point at the original products, not the report directory.
    def resolve(value):
        if isinstance(value, str):
            return value.replace('__TESTROOT__', str(args.xctestrun.parent.resolve()))
        if isinstance(value, list):
            return [resolve(v) for v in value]
        if isinstance(value, dict):
            return {k: resolve(v) for k, v in value.items()}
        return value
    configured = args.output / 'native.xctestrun'
    configured.write_bytes(plistlib.dumps(resolve(config)))
    os.chmod(configured, 0o600)
    private_json(args.output / 'session.json', {'session': session, 'mode': args.mode, 'offer': raw,
                 'physical_device': args.mode == 'physical' or physical_prepare,
                 'test': TEST + ('testRM5NativePreparation' if args.mode == 'prepare' else 'testRM5PhysicalHTTPSCore'),
                 'device': args.device, 'source_xctestrun_sha256': hashlib.sha256(args.xctestrun.read_bytes()).hexdigest()})
    print(configured)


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
    if output.exists():
        raise ValueError('Choose a new status output; previous evidence is immutable')
    private_json(output, value)
    return value


def command(args: argparse.Namespace) -> None:
    context = json.loads((args.session / 'session.json').read_text())
    if context['mode'] != 'physical' or not context.get('device'):
        raise ValueError('Device commands require a validated physical session')
    with tempfile.TemporaryDirectory(prefix='oha-rm5-stage-') as folder:
        status = read_status(context, Path(folder) / 'status.json')
    stages = [event['stage'] for event in status.get('events', [])]
    if args.action in status.get('consumed_commands', []):
        raise ValueError('Command already consumed; do not resend')
    expected = {'activate': 'prepared', 'submit': 'awaiting_credential',
                'observe_a2': 'a1_retained', 'finish': 'a2_released'}
    if args.action != 'abort' and (not stages or stages[-1] != expected[args.action]):
        raise ValueError('Command does not match the observed native stage')
    value = {'session': context['session'], 'command': args.action}
    # Public control only; credentials are entered directly in the app by the user.
    with tempfile.TemporaryDirectory(prefix='oha-rm5-command-') as folder:
        source = Path(folder) / 'command.json'
        private_json(source, value)
        try:
            device_json(context['device'], Path(folder) / 'copy.json', 'copy', 'to', '--source', str(source),
                        '--destination', f"Documents/rm5-{context['session']}-{args.action}.json",
                        '--domain-type', 'appDataContainer', '--domain-identifier', RUNNER)
        except subprocess.CalledProcessError:
            # The runner promptly removes consumed commands. A transfer can
            # report failure after that unlink; only its scoped ack resolves it.
            acknowledged = read_status(context, Path(folder) / 'ack.json')
            if args.action not in acknowledged.get('consumed_commands', []):
                raise
    print('Command delivered; this does not establish business success')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    prepare = sub.add_parser('configure')
    prepare.add_argument('--xctestrun', type=Path, required=True)
    prepare.add_argument('--output', type=Path, required=True)
    prepare.add_argument('--mode', choices=['prepare', 'physical'], required=True)
    prepare.add_argument('--physical-prepare', action='store_true',
                         help='Run the offline public-sentinel preparation on a signed physical device')
    prepare.add_argument('--offer', type=Path)
    prepare.add_argument('--device', required=True)
    prepare.set_defaults(func=configure)
    send = sub.add_parser('command')
    send.add_argument('--session', type=Path, required=True)
    send.add_argument('--action', choices=['activate', 'submit', 'observe_a2', 'finish', 'abort'], required=True)
    send.set_defaults(func=command)
    fetch = sub.add_parser('fetch')
    fetch.add_argument('--session', type=Path, required=True)
    fetch.add_argument('--output', type=Path, required=True)
    fetch.set_defaults(func=lambda args: read_status(json.loads((args.session / 'session.json').read_text()), args.output))
    collect = sub.add_parser('report')
    collect.add_argument('--session', type=Path, required=True)
    collect.add_argument('--status', type=Path, required=True)
    collect.add_argument('--exit-code', type=int, required=True)
    def report(args):
        context = json.loads((args.session / 'session.json').read_text())
        value = result(json.loads(args.status.read_text()), context['session'], context['offer'], args.exit_code)
        private_json(args.session / 'result.json', value)
        print(canonical(value))
        if value['entry_status'] != 'PASS':
            raise SystemExit(1)
    collect.set_defaults(func=report)
    args = parser.parse_args()
    args.func(args)


if __name__ == '__main__':
    main()
