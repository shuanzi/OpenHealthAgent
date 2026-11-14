"""Reproduce result routing on local 8080 and client-trusted loopback HTTPS."""
import asyncio
from contextlib import asynccontextmanager
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
import hashlib
import ipaddress
import json
import secrets
import socket
import ssl
import tempfile
import time
from pathlib import Path
import uuid

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, ed25519, x25519
from cryptography.x509.oid import NameOID
import httpx
import uvicorn

from health_server.relay_api import RelayApp
from health_server.relay_config import RelayConfig, pairing_mapping
from health_server.relay_crypto import Pairing, b64, canonical, open_result, seal_batch, seal_result, sign_receipt
from health_server.relay_queue import RelayQueue
from health_server.relay_runtime import RelayProtocol
from rm5_boundary_probe import CONTROL_NAMES, ENVELOPES, REJECTED, signed_headers

HOST = '127.0.0.1'
DAYS = [{'date': '2027-01-12', 'steps_x100': 123400, 'sleep_centi_hours': 100}]


def uid():
    return str(uuid.uuid4())


def require(condition, name):
    if not condition:
        raise RuntimeError(name)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def public(key):
    return key.public_key().public_bytes_raw()


def credential(warehouse, role, **scope):
    return dict(principal_id=uid(), key_id=uid(), role=role, warehouse_id=warehouse, secret=b64(secrets.token_bytes(32)),
                **scope)


@dataclass
class Control:
    pairing: Pairing
    upload: dict
    upload_signer: ed25519.Ed25519PrivateKey
    receipt_signer: ed25519.Ed25519PrivateKey
    result_signer: ed25519.Ed25519PrivateKey
    result_recipient: x25519.X25519PrivateKey


def new_control(warehouse, device, epoch):
    upload_signer, receipt_signer, result_signer = (ed25519.Ed25519PrivateKey.generate() for _ in range(3))
    result_recipient = x25519.X25519PrivateKey.generate()
    upload_recipient = x25519.X25519PrivateKey.generate()
    pairing = Pairing(warehouse, device, epoch, uid(), uid(), uid(), public(upload_recipient),
                      public(upload_signer), public(receipt_signer), result_recipient_key_id=uid(),
                      result_signing_key_id=uid(), result_recipient_public=public(result_recipient),
                      result_signing_public=public(result_signer))
    return Control(pairing, credential(warehouse, 'upload', device_id=device, pairing_epoch=epoch),
                   upload_signer, receipt_signer, result_signer, result_recipient)


def local_tls(directory):
    key = ec.generate_private_key(ec.SECP256R1())
    ca_key = ec.generate_private_key(ec.SECP256R1())
    ca_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, 'OpenHealthAgent disposable test CA')])
    server_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, HOST)])
    now = datetime.now(timezone.utc)

    def certificate(subject, issuer, subject_key, is_ca):
        return (x509.CertificateBuilder().subject_name(subject).issuer_name(issuer)
                .public_key(subject_key.public_key()).serial_number(x509.random_serial_number())
                .not_valid_before(now - timedelta(minutes=1)).not_valid_after(now + timedelta(hours=1))
                .add_extension(x509.BasicConstraints(ca=is_ca, path_length=None), critical=True))

    ca = certificate(ca_name, ca_name, ca_key, True).sign(ca_key, hashes.SHA256())
    leaf = (certificate(server_name, ca_name, key, False)
            .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ipaddress.ip_address(HOST))]), critical=False)
            .sign(ca_key, hashes.SHA256()))
    cert_path, key_path = directory/'local-cert.pem', directory/'local-key.pem'
    cert_path.write_bytes(leaf.public_bytes(serialization.Encoding.PEM))
    key_path.touch(mode=0o600, exist_ok=False)
    key_path.write_bytes(key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                          serialization.NoEncryption()))
    trust = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    trust.load_verify_locations(cadata=ca.public_bytes(serialization.Encoding.PEM).decode('ascii'))
    return trust, {'ssl_certfile': str(cert_path), 'ssl_keyfile': str(key_path)}


@asynccontextmanager
async def listener(app, port, **tls):
    with socket.create_server((HOST, port)) as sock:
        config = uvicorn.Config(app, http=RelayProtocol, lifespan='off', ws='none', log_level='critical',
                                proxy_headers=False, access_log=False, server_header=False,
                                timeout_graceful_shutdown=3, **tls)
        server = uvicorn.Server(config)
        task = asyncio.create_task(server.serve(sockets=[sock]))
        try:
            async with asyncio.timeout(5):
                while not server.started:
                    if task.done():
                        await task
                        raise RuntimeError('local relay did not start')
                    await asyncio.sleep(.01)
            yield f"{'https' if tls else 'http'}://{HOST}:{sock.getsockname()[1]}"
        finally:
            server.should_exit = True
            await task


async def request(client, method, path, who=None, body=b'', *, headers=None):
    if headers is None:
        headers = signed_headers(method, path, body, who) if who else {}
    return await client.request(method, path, content=body, headers=headers)


async def seed(client, control, consumer):
    pairing = control.pairing
    upload = seal_batch({'device_id': pairing.device_id, 'batch_id': uid()}, pairing, control.upload_signer)
    eid = json.loads(upload)['header']['envelope_id']
    parent = ENVELOPES + '/' + eid
    path = parent + '/result'
    receipt = sign_receipt(upload, pairing, control.receipt_signer, uid())
    now = int(time.time())
    raw = seal_result(json.loads(receipt), now, DAYS, pairing, control.result_signer, expires_at=now + 3600)
    a1 = await request(client, 'POST', ENVELOPES, control.upload, upload)
    require(a1.status_code == 202 and a1.json()['envelope_sha256'] == digest(upload)
            and a1.json()['status'] == 'queued' and 'receipt_expires_at' not in a1.json(), 'A1')
    pre_a2 = await request(client, 'POST', path, consumer, raw)
    require((pre_a2.status_code, pre_a2.json()) == (404, REJECTED), 'reject publication before A2')
    claim = await request(client, 'POST', '/relay/v1/claims', consumer, b'{"limit":1}')
    require(claim.status_code == 200 and claim.json()['envelope_id'] == eid
            and canonical(claim.json()['envelope']) == upload, 'claim exact envelope')
    a2 = await request(client, 'POST', parent+'/receipt', consumer,
                       canonical({'lease_id': claim.json()['lease_id'], 'receipt': json.loads(receipt)}))
    require(a2.status_code == 200 and a2.json()['status'] == 'committed'
            and canonical(a2.json()['receipt']) == receipt and a2.json()['receipt_expires_at'] > now + 3600, 'A2')
    saved = await request(client, 'POST', path, consumer, raw)
    require(saved.status_code == 200 and not saved.content
            and saved.headers.get('cache-control') == 'no-store', 'publish durable result')
    return path, eid, receipt, raw


async def gates(client, controls, objects, consumer):
    owner_path, _, _, owner_raw = objects['owner']
    owner = controls['owner']
    good = await request(client, 'GET', '/healthz')
    require(good.status_code == 200 and good.json() == {'status': 'ok'}, 'healthz')
    require((await request(client, 'GET', owner_path)).status_code == 401, 'missing HMAC')
    bad_hmac = signed_headers('GET', owner_path, b'', owner.upload)
    bad_hmac['X-Relay-Signature'] = b64(bytes(32))
    require((await request(client, 'GET', owner_path, headers=bad_hmac)).status_code == 401, 'bad HMAC')
    stale = signed_headers('GET', owner_path, b'', owner.upload, stamp=int(time.time()) - 301)
    require((await request(client, 'GET', owner_path, headers=stale)).status_code == 401, 'stale timestamp')
    require((await request(client, 'GET', owner_path, consumer)).status_code == 401, 'consumer cannot read')
    require((await request(client, 'POST', owner_path, owner.upload, owner_raw)).status_code == 401,
            'upload cannot publish')
    bad_signature = json.loads(owner_raw)
    bad_signature['signature'] = b64(bytes(64))
    require((await request(client, 'POST', owner_path, consumer, canonical(bad_signature))).status_code == 401,
            'wrong Mac result signature')
    require((await request(client, 'PUT', owner_path)).status_code == 405, 'result wrong method')
    require((await request(client, 'POST', owner_path.removesuffix('/result'))).status_code == 405,
            'old status wrong method')
    for path in (owner_path+'?extra=1', '/relay/v1/results', '/local/v1/tasks/claim', '/openapi.json'):
        require((await request(client, 'GET', path)).status_code == 404, 'result route allowlist')

    bindings = {}
    for name, (path, eid, receipt, raw) in objects.items():
        control = controls[name]
        published = await request(client, 'POST', path, consumer, raw)
        require(published.status_code == 200 and not published.content
                and published.headers.get('cache-control') == 'no-store', 'identical result publication')
        fields = signed_headers('GET', path, b'', control.upload)
        first = await request(client, 'GET', path, headers=fields)
        require(first.status_code == 200 and first.content == raw and first.headers.get('cache-control') == 'no-store',
                'own persisted result')
        require((await request(client, 'GET', path, headers=fields)).status_code == 409, 'same nonce rejected')
        opened = open_result(first.content, control.pairing, control.result_recipient,
                             json.loads(receipt), now=int(time.time()))
        require(opened['daily_metrics'] == DAYS, 'client result')
        bindings[name] = {'envelope_id_sha256': digest(eid.encode()), 'result_sha256': digest(first.content)}
    for name in ('other_device', 'other_epoch'):
        denied = await request(client, 'GET', owner_path, controls[name].upload)
        require((denied.status_code, denied.json(), denied.headers.get('cache-control')) ==
                (404, REJECTED, 'no-store'), 'existing cross-owner result hidden')
    last = await request(client, 'GET', owner_path, owner.upload)
    require(last.status_code == 200 and last.content == owner_raw, 'original owner still reads')
    return bindings


async def check():
    with tempfile.TemporaryDirectory(prefix='oha-phone-result-gates-') as tmp:
        root = Path(tmp)
        warehouse, device, epoch = uid(), uid(), uid()
        controls = dict(zip(CONTROL_NAMES, (new_control(warehouse, owner, generation)
                                           for owner, generation in ((device, epoch), (uid(), epoch), (device, uid())))))
        consumer = credential(warehouse, 'consumer')
        config = RelayConfig.from_mapping({
            'profile': 'relay-results-synthetic', 'synthetic_only': True, 'warehouse_id': warehouse, 'volume_id': uid(),
            'pairings': [pairing_mapping(c.pairing) for c in controls.values()],
            'credentials': [*(c.upload for c in controls.values()), consumer],
        }, root/'queue')
        RelayQueue.initialize(config)
        queue = RelayQueue(config)
        app = RelayApp(queue)
        async with listener(app, 8080) as direct:
            async with httpx.AsyncClient(base_url=direct, follow_redirects=False, trust_env=False, timeout=5) as client:
                objects = {name: await seed(client, control, consumer) for name, control in controls.items()}
                private_readback = await gates(client, controls, objects, consumer)
                with queue.transaction() as db:
                    before_https = db.execute('SELECT envelope_id, expires_at, body_sha256, body '
                                              'FROM results ORDER BY envelope_id').fetchall()
                trust, tls = local_tls(root)
                async with listener(app, 0, **tls) as secure:
                    async with httpx.AsyncClient(base_url=secure, verify=trust, follow_redirects=False,
                                                 trust_env=False, timeout=5) as tls_client:
                        https_readback = await gates(tls_client, controls, objects, consumer)
                        require(private_readback == https_readback, 'same committed result digests')
                with queue.transaction() as db:
                    after_https = db.execute('SELECT envelope_id, expires_at, body_sha256, body '
                                             'FROM results ORDER BY envelope_id').fetchall()
                    require(len(before_https) == 3 and before_https == after_https,
                            'HTTPS publication did not replace or extend results')
                for name, control in controls.items():
                    queue.revoke_credential(control.upload['principal_id'], control.upload['key_id'])
                    queue.revoke_device(control.pairing.device_id, control.pairing.pairing_epoch)
                    revoked = await request(client, 'GET', objects[name][0], control.upload)
                    require(revoked.status_code == 401, 'revoked control denied')
                with queue.transaction() as db:
                    require(tuple(db.execute('SELECT count(*), count(body) FROM results').fetchone()) == (3, 0),
                            'result ciphertexts removed after revocation')
                    require(db.execute("SELECT count(*) FROM envelopes WHERE state='committed'").fetchone()[0] == 3,
                            'original durable A2 records preserved')
    require(not root.exists(), 'temporary test scope cleaned')
    return {'status': 'PASS', 'data_class': 'synthetic', 'model_calls': 0,
            'direct_8080': 'PASS', 'local_https': 'PASS', 'same_app_queue_and_results': True,
            'https_same_bytes_post': 'PASS', 'https_post_preserved_expiry_and_identity': True,
            'https_trust': 'disposable CA, test client only', 'controls_revoked': 3,
            'ciphertext_rows_remaining': 0, 'temporary_scope_removed': True,
            'controls': private_readback, 'railway': 'NOT_RUN'}


if __name__ == '__main__':
    print(json.dumps(asyncio.run(check()), ensure_ascii=False))
