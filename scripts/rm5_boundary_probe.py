"""Bounded synthetic HTTP checks. Read stdin and emit only redacted results."""
import hashlib
import hmac
import http.client
import json
import re
import ssl
import sys
import time
import uuid
from urllib.parse import urlsplit

from health_server.relay_crypto import b64, canonical, unb64, valid_uuid

REJECTED = {'error': 'relay_request_rejected'}
ENVELOPES = '/relay/v1/envelopes'
CONTROL_NAMES = ('owner', 'other_device', 'other_epoch')


def origin_parts(origin, private=False, local=False):
    p = urlsplit(origin)
    if (not p.hostname or p.username or p.password or p.path or p.query or p.fragment
            or any(c in origin for c in '?\r\n\t#')):
        raise ValueError('invalid origin')
    if private:
        if p.scheme != 'http' or not p.hostname.endswith('.railway.internal') or p.port != 8080:
            raise ValueError('invalid private origin')
    elif not (p.scheme == 'https' or local and p.scheme == 'http' and p.hostname in ('127.0.0.1', '::1')):
        raise ValueError('HTTPS required')
    return p


def signed_headers(method, path, body, credential, *, nonce=None, stamp=None):
    stamp = str(int(time.time())) if stamp is None else str(stamp)
    nonce = nonce or str(uuid.uuid4())
    message = '\n'.join(['OHA-RELAY-HTTP-v1', method, path, credential['principal_id'],
                         credential['key_id'], stamp, nonce, hashlib.sha256(body).hexdigest()])
    return {'X-Relay-Principal-Id': credential['principal_id'], 'X-Relay-Key-Id': credential['key_id'],
            'X-Relay-Timestamp': stamp, 'X-Relay-Nonce': nonce,
            'X-Relay-Signature': b64(hmac.digest(unb64(credential['secret'], 32), message.encode(), 'sha256'))}


def request(origin, method, path, body=b'', credential=None, *, headers=None, private=False, local=False):
    p = origin_parts(origin, private, local)
    if method not in ('GET', 'POST') or not path.startswith('/') or any(c in path for c in '\r\n'):
        raise ValueError('invalid request')
    if len(body) > 1024 * 1024 + 1:
        raise ValueError('probe input budget exceeded')
    conn = (http.client.HTTPSConnection(p.hostname, p.port, timeout=35, context=ssl.create_default_context())
            if p.scheme == 'https' else http.client.HTTPConnection(p.hostname, p.port, timeout=35))
    fields = headers if headers is not None else signed_headers(method, path, body, credential) if credential else {}
    try:
        conn.request(method, path, body=body, headers=fields | {'Connection': 'close', 'Content-Type': 'application/json'})
        reply = conn.getresponse()
        raw = reply.read(16 * 1024 + 1)
        if len(raw) > 16 * 1024:
            raise ValueError('response budget exceeded')
        # No redirect or proxy support; no URL changes on an HTTP response.
        try:
            value = json.loads(raw) if raw else None
        except ValueError:
            value = None
        return reply.status, value
    finally:
        conn.close()


def ownership_inputs(ownership, origin):
    if not isinstance(ownership, dict) or set(ownership) != set(CONTROL_NAMES):
        raise ValueError('expected exactly three ownership controls')
    owner, other_device, other_epoch = credentials = tuple(ownership[name]['upload'] for name in CONTROL_NAMES)
    for credential in credentials:
        if credential['role'] != 'upload' or credential['warehouse_id'] != owner['warehouse_id']:
            raise ValueError('ownership probe requires one warehouse and upload credentials')
        for name in ('warehouse_id', 'device_id', 'pairing_epoch', 'principal_id', 'key_id'):
            valid_uuid(credential[name])
    if (len({(c['principal_id'], c['key_id']) for c in credentials}) != 3
            or len({unb64(c['secret'], 32) for c in credentials}) != 3
            or other_device['device_id'] == owner['device_id']
            or other_device['pairing_epoch'] != owner['pairing_epoch']
            or other_epoch['device_id'] != owner['device_id']
            or other_epoch['pairing_epoch'] == owner['pairing_epoch']):
        raise ValueError('expected distinct device and epoch ownership controls')

    seed_count = sum('seed' in control for control in ownership.values())
    if seed_count not in (0, 3):
        raise ValueError('seed all three controls together')
    if seed_count and origin.scheme != 'http':
        raise ValueError('seed requires the private or explicit loopback HTTP origin')

    seeds = {}
    for name in CONTROL_NAMES:
        control = ownership[name]
        if set(control) - {'upload', 'envelope_id', 'envelope_sha256', 'seed'}:
            raise ValueError('unexpected ownership control fields')
        envelope_id = valid_uuid(control['envelope_id'])
        digest = control['envelope_sha256']
        if not isinstance(digest, str) or not re.fullmatch('[0-9a-f]{64}', digest):
            raise ValueError('invalid envelope digest')
        if seed_count:
            obj = control['seed']
            raw = canonical(obj)
            header = obj['header']
            if (len(raw) > 1024 * 1024 or hashlib.sha256(raw).hexdigest() != digest
                    or header['envelope_id'] != envelope_id
                    or any(header[k] != control['upload'][k] for k in ('warehouse_id', 'device_id', 'pairing_epoch'))):
                raise ValueError('seed does not match the expected envelope and owner')
            seeds[name] = raw
    if len({control['envelope_id'] for control in ownership.values()}) != 3:
        raise ValueError('control envelope IDs must be distinct')
    return seeds


def check(plan):
    origin = plan['origin']
    private = plan.get('private', False)
    local = plan.get('local', False)
    parsed = origin_parts(origin, private, local)
    mode = plan.get('mode', 'smoke')
    if mode not in ('smoke', 'g03') or ('ownership' in plan) != (mode == 'g03'):
        raise ValueError('select the complete ownership check explicitly')
    ownership = plan['ownership'] if mode == 'g03' else None
    if mode == 'g03':
        seeds = ownership_inputs(ownership, parsed)
        credential = ownership['owner']['upload']
    else:
        credential = plan['upload']
    call = lambda method, path, body=b'', cred=None, headers=None: request(
        origin, method, path, body, cred, headers=headers, private=private, local=local)
    result = {}
    def expect(name, value):
        if not value:
            raise RuntimeError(name)
        result[name] = True
    expect('anonymous_healthz', call('GET', '/healthz') == (200, {'status': 'ok'}))
    path = ENVELOPES + '/' + str(uuid.uuid4())
    expect('missing_hmac_rejected', call('GET', path)[0] == 401)
    fields = signed_headers('GET', path, b'', credential)
    expect('first_nonce_accepted', call('GET', path, headers=fields) == (404, REJECTED))
    expect('replay_rejected', call('GET', path, headers=fields) == (409, REJECTED))
    bad = signed_headers('GET', path, b'', credential)
    bad['X-Relay-Signature'] = b64(bytes(32))
    expect('bad_hmac_rejected', call('GET', path, headers=bad)[0] == 401)
    stale = signed_headers('GET', path, b'', credential, stamp=int(time.time()) - 601)
    expect('stale_timestamp_rejected', call('GET', path, headers=stale)[0] == 401)
    expect('upload_cannot_claim', call('POST', '/relay/v1/claims', b'{"limit":1}', credential)[0] == 401)
    for candidate in ('/docs', '/openapi.json', '/api/v1/mobile/ingest-batch', '/internal/worker/jobs', '/healthz?x=1'):
        expect('route_denied_' + candidate, call('GET', candidate)[0] == 404)
    control_envelopes = {}
    if ownership is not None:
        def matches_envelope(reply, code, control):
            status, value = reply
            return (status == code and isinstance(value, dict) and value.get('protocol') == 'oha-relay-status-v1'
                    and value.get('status') == 'queued' and value.get('envelope_id') == control['envelope_id']
                    and value.get('envelope_sha256') == control['envelope_sha256'])

        def read_control(control):
            return call('GET', ENVELOPES + '/' + control['envelope_id'], cred=control['upload'])

        # A successful upload binds each server credential to the signed header,
        # and the public check reuses the resulting durable control envelopes.
        for name in CONTROL_NAMES:
            control = ownership[name]
            if seeds:
                expect(name + '_seed_accepted', matches_envelope(
                    call('POST', ENVELOPES, seeds[name], control['upload']), 202, control))
            control_envelopes[name] = {key: control[key] for key in ('envelope_id', 'envelope_sha256')}
        for name in CONTROL_NAMES:
            control = ownership[name]
            expect(name + '_control_readable', matches_envelope(read_control(control), 200, control))

        owner = ownership['owner']
        existing = ENVELOPES + '/' + owner['envelope_id']
        for name in ('other_device', 'other_epoch'):
            expect(name + '_cannot_read', call('GET', existing, cred=ownership[name]['upload']) == (404, REJECTED))
        expect('owner_still_readable', matches_envelope(read_control(owner), 200, owner))
    expect('probe_after_failures', call('GET', '/healthz')[0] == 200)
    transport = 'private_http' if private else 'loopback_http' if parsed.scheme == 'http' else 'public_https'
    report = {'status': 'PASS', 'scope': mode, 'transport': transport, 'private': private,
              'checks': result, 'model_calls': 0}
    if control_envelopes:
        report['control_envelopes'] = control_envelopes
    return report


if __name__ == '__main__':
    try:
        print(json.dumps(check(json.load(sys.stdin))))
    except Exception:
        print('{"status":"FAIL","error":"synthetic_boundary_check_failed"}')
        sys.exit(1)
