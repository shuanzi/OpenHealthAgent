"""Prepare or check the three disposable, pre-signed Railway result controls."""
import argparse
from dataclasses import dataclass
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import ssl
import sys
import time
from urllib.parse import urlsplit

from health_server.relay_config import RelayConfig, pairing_mapping
from health_server.relay_crypto import (
    b64, canonical, decode_canonical, seal_batch, seal_result, sign_receipt,
    valid_uuid, verify_envelope, verify_receipt, verify_result,
)
from rm5_boundary_probe import CONTROL_NAMES, ENVELOPES, REJECTED, ownership_inputs, signed_headers

PRIVATE_ORIGIN = 'http://relay.railway.internal:8080'
PUBLIC_ORIGIN = re.compile(r'https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.up\.railway\.app')
PLAN_LIMIT = 24 * 1024
PHASES = ('private', 'public', 'verify-private', 'verify-public', 'revoked-private', 'revoked-public')
FIRST_PUBLIC = CONTROL_NAMES[-1]


class CheckFailed(ValueError):
    pass


def require(ok, label):
    if not ok:
        raise ValueError(label)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def private_family(phase):
    return phase.endswith('private')


def validate_origin(phase, origin):
    require(phase in PHASES, 'unknown result probe phase')
    expected = origin == PRIVATE_ORIGIN if private_family(phase) else PUBLIC_ORIGIN.fullmatch(origin)
    require(expected, 'explicit phase-specific Railway origin required')


def save(directory, name, value):
    fd = os.open(directory / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, 'wb') as out:
        out.write(canonical(value))


def prepare(directory, warehouse, volume):
    # The signer and recipient identities never leave the host. The runtime
    # probe has no dependency on this local fixture generator.
    from phone_results_local_gate import DAYS, credential, new_control, uid

    now = int(time.time())
    device, epoch = uid(), uid()
    controls = {
        name: new_control(warehouse, owner, generation)
        for name, (owner, generation) in zip(CONTROL_NAMES, ((device, epoch), (uid(), epoch), (device, uid())))
    }
    consumer = credential(warehouse, 'consumer')
    config = dict(profile='relay-results-synthetic', synthetic_only=True, warehouse_id=warehouse, volume_id=volume,
                  pairings=[pairing_mapping(c.pairing) for c in controls.values()],
                  credentials=[*(c.upload for c in controls.values()), consumer])
    ownership = {}
    for name, control in controls.items():
        raw = seal_batch({'device_id': control.pairing.device_id, 'batch_id': uid()},
                         control.pairing, control.upload_signer)
        seed = json.loads(raw)
        receipt = json.loads(sign_receipt(raw, control.pairing, control.receipt_signer, uid()))
        result = json.loads(seal_result(receipt, now, DAYS, control.pairing, control.result_signer,
                                        expires_at=now + 6 * 3600))
        ownership[name] = dict(upload=control.upload, seed=seed, receipt=receipt, result=result,
                               envelope_id=seed['header']['envelope_id'], envelope_sha256=digest(raw))
    plan = dict(protocol='oha-results-remote-controls-v1', config=config, ownership=ownership)
    bound = validate(plan)
    directory = directory.resolve()
    require(not directory.is_relative_to(Path(__file__).resolve().parents[1]), 'keep control scope outside repository')
    directory.mkdir(mode=0o700, exist_ok=False)
    save(directory, 'relay-config.json', config)
    save(directory, 'probe-plan.json', plan)
    save(directory, 'control-scope.json', bound.scope())


@dataclass(frozen=True)
class Control:
    upload: dict
    envelope_id: str
    seed: bytes
    receipt: bytes
    result: bytes
    expires_at: int

    @property
    def path(self):
        return ENVELOPES + '/' + self.envelope_id

    @property
    def result_path(self):
        return self.path + '/result'

    def binding(self):
        return dict(envelope_id_sha256=digest(self.envelope_id.encode()), envelope_sha256=digest(self.seed),
                    receipt_sha256=digest(self.receipt), result_sha256=digest(self.result), expires_at=self.expires_at)


@dataclass(frozen=True)
class Controls:
    config: RelayConfig
    consumer: dict
    items: dict[str, Control]

    def scope(self):
        return dict(warehouse_id=self.config.warehouse_id, volume_id=self.config.volume_id,
                    controls={name: dict(
                        envelope_id=item.envelope_id, device_id=item.upload['device_id'],
                        pairing_epoch=item.upload['pairing_epoch'], principal_id=item.upload['principal_id'],
                        key_id=item.upload['key_id'], **item.binding(),
                    ) for name, item in self.items.items()},
                    consumer={key: self.consumer[key] for key in ('principal_id', 'key_id')})


def validate(plan):
    require(isinstance(plan, dict) and set(plan) == {'protocol', 'config', 'ownership'}
            and plan['protocol'] == 'oha-results-remote-controls-v1'
            and len(canonical(plan)) <= PLAN_LIMIT, 'invalid bounded synthetic controls plan')
    config = RelayConfig.from_mapping(plan['config'], Path('/data/queue'))
    require(config.results_enabled and len(config.pairings) == 3 and len(config.credentials) == 4,
            'only isolated result-control credentials are allowed')
    ownership = plan['ownership']
    require(isinstance(ownership, dict) and set(ownership) == set(CONTROL_NAMES)
            and all(isinstance(control, dict) and set(control) ==
                    {'upload', 'seed', 'envelope_id', 'envelope_sha256', 'receipt', 'result'}
                    for control in ownership.values()), 'three exact controls required')
    registered = plan['config']['credentials']
    uploads = [item['upload'] for item in ownership.values()]
    require(all(c in registered for c in uploads) and all(c['role'] == 'upload' for c in uploads),
            'control credential not registered')
    consumer, = (c for c in registered if c['role'] == 'consumer')
    basic = {name: {k: v for k, v in item.items() if k not in ('receipt', 'result')}
             for name, item in ownership.items()}
    seeds = ownership_inputs(basic, urlsplit(PRIVATE_ORIGIN))
    pairings = {(p.device_id, p.pairing_epoch): p for p in config.pairings}
    controls = {}
    for name, item in ownership.items():
        upload = item['upload']
        pairing = pairings[upload['device_id'], upload['pairing_epoch']]
        seed = seeds[name]
        receipt, result = canonical(item['receipt']), canonical(item['result'])
        verify_envelope(seed, pairing)
        verify_receipt(receipt, seed, pairing)
        result_header = verify_result(result, pairing)['header']
        require(result_header['envelope_id'] == item['envelope_id'], 'result envelope binding differs')
        controls[name] = Control(upload, item['envelope_id'], seed, receipt, result, result_header['expires_at'])
    return Controls(config, consumer, controls)


def exchange_http(origin, method, path, body, fields):
    p = urlsplit(origin)
    conn = (http.client.HTTPSConnection(p.hostname, timeout=8, context=ssl.create_default_context())
            if p.scheme == 'https' else http.client.HTTPConnection(p.hostname, p.port, timeout=8))
    try:
        conn.request(method, path, body=body, headers=fields | {'Connection': 'close', 'Content-Type': 'application/json'})
        reply = conn.getresponse()
        raw = reply.read(16 * 1024 + 1)
        require(len(raw) <= 16 * 1024, 'oversized probe response')
        cache = reply.getheader('Cache-Control', '')
        # Both the app response and the runtime's default headers may add
        # no-store. HTTP combines duplicate fields as a comma-separated list.
        directives = {item.strip().lower() for item in cache.split(',')}
        return reply.status, raw, 'no-store' if directives == {'no-store'} else cache
    finally:
        conn.close()


def check(plan, phase, origin, *, exchange=exchange_http):
    validate_origin(phase, origin)
    controls = validate(plan)
    items = controls.items
    owner = items['owner']
    checks = {}

    def call(method, path, who=None, body=b'', *, fields=None):
        if fields is None:
            fields = signed_headers(method, path, body, who) if who else {}
        return exchange(origin, method, path, body, fields)

    def expect(label, ok):
        if not ok:
            raise CheckFailed(label)
        checks[label] = True

    def code(reply, status, *, cache=False):
        return reply[0] == status and (not cache or reply[2] == 'no-store')

    def missing(reply):
        return code(reply, 404, cache=True) and json.loads(reply[1]) == REJECTED

    def absent(item):
        return missing(call('GET', item.result_path, item.upload))

    def publish(item, name):
        expect(name + '_first_result_post',
               call('POST', item.result_path, controls.consumer, item.result) == (200, b'', 'no-store'))

    def commit(item, name):
        a1 = call('POST', ENVELOPES, item.upload, item.seed)
        status = json.loads(a1[1])
        expect(name + '_a1', code(a1, 202) and status['status'] == 'queued'
               and status['envelope_id'] == item.envelope_id and status['envelope_sha256'] == digest(item.seed))
        early = call('POST', item.result_path, controls.consumer, item.result)
        expect(name + '_before_a2_rejected', missing(early))
        claimed = call('POST', '/relay/v1/claims', controls.consumer, b'{"limit":1}')
        value = json.loads(claimed[1])
        expect(name + '_claim', code(claimed, 200) and value['envelope_id'] == item.envelope_id
               and canonical(value['envelope']) == item.seed)
        payload = canonical(dict(lease_id=value['lease_id'], receipt=json.loads(item.receipt)))
        a2 = call('POST', item.path + '/receipt', controls.consumer, payload)
        status = json.loads(a2[1])
        expect(name + '_a2', code(a2, 200) and status['status'] == 'committed'
               and canonical(status['receipt']) == item.receipt and status['receipt_expires_at'] >= item.expires_at)
        expect(name + '_a2_waiting_result', absent(item))

    def boundary():
        path = owner.result_path
        expect('missing_hmac', code(call('GET', path), 401))
        bad = signed_headers('GET', path, b'', owner.upload)
        bad['X-Relay-Signature'] = b64(bytes(32))
        expect('bad_hmac', code(call('GET', path, fields=bad), 401))
        stale = signed_headers('GET', path, b'', owner.upload, stamp=int(time.time()) - 601)
        expect('stale_timestamp', code(call('GET', path, fields=stale), 401))
        expect('upload_cannot_claim', code(call('POST', '/relay/v1/claims', owner.upload, b'{"limit":1}'), 401))
        expect('upload_cannot_publish', code(call('POST', path, owner.upload, owner.result), 401))
        expect('consumer_cannot_read', code(call('GET', path, controls.consumer), 401))
        bad_result = json.loads(owner.result) | {'signature': b64(bytes(64))}
        expect('bad_result_signature', code(call('POST', path, controls.consumer, canonical(bad_result)), 401))
        expect('method_denied', code(call('PUT', path), 405))
        for suffix in (path+'?x=1', '/relay/v1/results', '/openapi.json', '/docs',
                       '/local/v1/tasks/claim', '/api/v1/mobile/ingest-batch'):
            expect('route_denied_' + str(len(checks)), code(call('GET', suffix), 404))
        for name in ('other_device', 'other_epoch'):
            expect(name + '_cannot_read_owner', missing(call('GET', path, items[name].upload)))

    health = call('GET', '/healthz')
    expect('anonymous_healthz', code(health, 200) and json.loads(health[1]) == {'status': 'ok'})
    report = dict(status='PASS', data_class='synthetic', model_calls=0, phase=phase,
                  checks=checks, controls={}, warehouse_id_sha256=digest(controls.config.warehouse_id.encode()),
                  volume_id_sha256=digest(controls.config.volume_id.encode()))
    if phase.startswith('revoked-'):
        for name, item in items.items():
            expect(name + '_revoked_upload', code(call('GET', item.result_path, item.upload), 401))
        expect('revoked_consumer', code(call('POST', '/relay/v1/claims', controls.consumer, b'{"limit":1}'), 401))
        return report
    if phase == 'private':
        for name, item in items.items():
            reply = call('GET', item.path, item.upload)
            expect(name + '_new_control', code(reply, 404) and json.loads(reply[1]) == REJECTED)
        for name, item in items.items():
            commit(item, name)
            if name != FIRST_PUBLIC:
                publish(item, name)
    elif phase == 'public':
        for name, item in items.items():
            if name != FIRST_PUBLIC:
                expect(name + '_private_publication_readable',
                       call('GET', item.result_path, item.upload) == (200, item.result, 'no-store'))
        item = items[FIRST_PUBLIC]
        a2 = call('GET', item.path, item.upload)
        expect('public_slot_has_private_a2', code(a2, 200) and json.loads(a2[1])['status'] == 'committed'
               and canonical(json.loads(a2[1])['receipt']) == item.receipt)
        expect('public_slot_is_unpublished', absent(item))
        publish(item, FIRST_PUBLIC)
    if phase in ('private', 'public'):
        boundary()
    for name, item in items.items():
        if phase == 'private' and name == FIRST_PUBLIC:
            expect('public_slot_remains_unpublished', absent(item))
            continue
        fields = signed_headers('GET', item.result_path, b'', item.upload)
        first = call('GET', item.result_path, fields=fields)
        expect(name + '_result', first == (200, item.result, 'no-store'))
        if phase in ('private', 'public'):
            expect(name + '_replay', code(call('GET', item.result_path, fields=fields), 409))
        report['controls'][name] = item.binding()
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest='command', required=True)
    setup = commands.add_parser('prepare')
    setup.add_argument('--directory', type=Path, required=True)
    setup.add_argument('--warehouse-id', type=valid_uuid, required=True)
    setup.add_argument('--volume-id', type=valid_uuid, required=True)
    run = commands.add_parser('run')
    run.add_argument('--phase', choices=PHASES, required=True)
    run.add_argument('--origin', required=True)
    run.add_argument('--sealed-plan', action='store_true')
    args = parser.parse_args()
    try:
        if args.command == 'prepare':
            prepare(args.directory, args.warehouse_id, args.volume_id)
            report = {'status': 'PREPARED', 'data_class': 'synthetic', 'model_calls': 0}
        else:
            require(not args.sealed_plan or private_family(args.phase), 'sealed plan only for private probe')
            raw = os.environ['RM5_PROBE_CONFIG'].encode() if args.sealed_plan else sys.stdin.buffer.read(PLAN_LIMIT + 1)
            report = check(decode_canonical(raw, PLAN_LIMIT), args.phase, args.origin)
        print(json.dumps(report))
        return 0
    except Exception as error:
        # Preserve fixed failure type without dumping request input, credentials,
        # tracebacks or remote exception text.
        message = {'status': 'FAIL', 'error': type(error).__name__}
        if isinstance(error, CheckFailed):
            message['check'] = str(error)
        print(json.dumps(message))
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
