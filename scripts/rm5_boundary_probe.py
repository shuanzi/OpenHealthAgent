"""Bounded synthetic HTTP checks. Input is stdin; output contains booleans only."""
import hashlib
import hmac
import http.client
import json
import ssl
import sys
import time
import uuid
from urllib.parse import urlsplit

from health_server.relay_crypto import b64, unb64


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


def check(plan):
    origin = plan['origin']
    private = plan.get('private', False)
    local = plan.get('local', False)
    origin_parts(origin, private, local)
    credential = plan['upload']
    call = lambda method, path, body=b'', cred=None, headers=None: request(
        origin, method, path, body, cred, headers=headers, private=private, local=local)
    result = {}
    def expect(name, value):
        if not value:
            raise RuntimeError(name)
        result[name] = True
    expect('anonymous_healthz', call('GET', '/healthz') == (200, {'status': 'ok'}))
    path = '/relay/v1/envelopes/' + str(uuid.uuid4())
    expect('missing_hmac_rejected', call('GET', path)[0] == 401)
    expect('valid_hmac_unknown_id', call('GET', path, cred=credential)[0] == 404)
    fields = signed_headers('GET', path, b'', credential)
    expect('first_nonce_accepted', call('GET', path, headers=fields)[0] == 404)
    expect('replay_rejected', call('GET', path, headers=fields)[0] == 409)
    bad = signed_headers('GET', path, b'', credential)
    bad['X-Relay-Signature'] = b64(bytes(32))
    expect('bad_hmac_rejected', call('GET', path, headers=bad)[0] == 401)
    stale = signed_headers('GET', path, b'', credential, stamp=int(time.time()) - 601)
    expect('stale_timestamp_rejected', call('GET', path, headers=stale)[0] == 401)
    expect('upload_cannot_claim', call('POST', '/relay/v1/claims', b'{"limit":1}', credential)[0] == 401)
    for candidate in ('/docs', '/openapi.json', '/api/v1/mobile/ingest-batch', '/internal/worker/jobs', '/healthz?x=1'):
        expect('route_denied_' + candidate, call('GET', candidate)[0] == 404)
    expect('probe_after_failures', call('GET', '/healthz')[0] == 200)
    return {'status': 'PASS', 'private': private, 'checks': result, 'model_calls': 0}


if __name__ == '__main__':
    try:
        print(json.dumps(check(json.load(sys.stdin))))
    except Exception:
        print('{"status":"FAIL","error":"synthetic_boundary_check_failed"}')
        sys.exit(1)
