"""Disposable LAN TLS for the physical synthetic result acceptance."""
import argparse
import asyncio
from contextlib import asynccontextmanager, nullcontext
from datetime import datetime, timedelta, timezone
from hashlib import sha256
import ipaddress
import json
import os
from pathlib import Path
import plistlib
import re
import socket
import signal
import ssl
import sys
from tempfile import TemporaryDirectory

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID
import httpx
import uvicorn

from health_server.relay_api import RelayApp
from health_server.relay_config import RelayConfig, pairing_mapping
from health_server.relay_queue import RelayQueue
from health_server.relay_runtime import RelayProtocol
from phone_results_local_gate import CONTROL_NAMES, credential, gates, new_control, request, require, seed, uid
from rm5_iphone_build import private_read

HOSTNAME = re.compile(r'[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.local')
LAN_PORT = 18443
LOOPBACK = '127.0.0.1'
RELAY_PORT = 8080
VALIDITY = timedelta(hours=4)
ROOT = Path(__file__).resolve().parents[1]
PRIVATE_NETWORKS = tuple(ipaddress.ip_network(network) for network in ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16'))


def acceptance_endpoint(host, address):
    require(HOSTNAME.fullmatch(host) is not None, 'An exact lowercase .local hostname is required')
    ip = ipaddress.IPv4Address(address)
    require(any(ip in network for network in PRIVATE_NETWORKS), 'A specific RFC 1918 IPv4 address is required')
    resolved = {info[4][0] for info in socket.getaddrinfo(host, LAN_PORT, socket.AF_INET, socket.SOCK_STREAM)}
    # macOS's own .local record may also list loopback and local virtual interfaces.
    # Only the explicitly selected address is bound; the HTTPS handshake still verifies the hostname.
    require(str(ip) in resolved, 'Hostname must resolve to the selected LAN IPv4 address')
    return f'https://{host}:{LAN_PORT}'


def exclusive(path, raw):
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'wb') as f:
        f.write(raw)
        f.flush()
        os.fsync(f.fileno())


def write_json(path, value):
    exclusive(path, (json.dumps(value, indent=2, ensure_ascii=False) + '\n').encode())


def certificates(directory, host):
    identity = uid().upper()
    short_id = identity.split('-')[0]
    display = 'OpenHealthAgent LAN Test ' + short_id
    identifier = 'local.openhealthagent.synthetic-lan.' + identity.lower()
    now = datetime.now(timezone.utc).replace(microsecond=0)
    expires = now + VALIDITY
    ca_key = ec.generate_private_key(ec.SECP256R1())
    leaf_key = ec.generate_private_key(ec.SECP256R1())
    root_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, display)])
    server_name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, host)])

    def certificate(subject, issuer, key):
        return (x509.CertificateBuilder().subject_name(subject).issuer_name(issuer)
                .public_key(key.public_key()).serial_number(x509.random_serial_number())
                .not_valid_before(now - timedelta(minutes=1)).not_valid_after(expires))

    ca = (certificate(root_name, root_name, ca_key)
          .add_extension(x509.BasicConstraints(ca=True, path_length=0), critical=True)
          .add_extension(x509.KeyUsage(False, False, False, False, False, True, True, False, False), critical=True)
          .sign(ca_key, hashes.SHA256()))
    leaf = (certificate(server_name, root_name, leaf_key)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), critical=True)
            .add_extension(x509.SubjectAlternativeName([x509.DNSName(host)]), critical=False)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), critical=False)
            .add_extension(x509.KeyUsage(True, False, False, False, False, False, False, False, False), critical=True)
            .sign(ca_key, hashes.SHA256()))
    # The CA signing key never goes to disk and is no longer used after this single issuance.
    del ca_key

    public_der = ca.public_bytes(serialization.Encoding.DER)
    leaf_der = leaf.public_bytes(serialization.Encoding.DER)
    payload = {
        'PayloadType': 'com.apple.security.root', 'PayloadVersion': 1, 'PayloadUUID': uid().upper(),
        'PayloadIdentifier': identifier + '.root', 'PayloadDisplayName': display,
        'PayloadCertificateFileName': short_id + '.cer', 'PayloadContent': public_der,
    }
    profile = {
        'PayloadType': 'Configuration', 'PayloadVersion': 1, 'PayloadUUID': identity,
        'PayloadIdentifier': identifier, 'PayloadDisplayName': display,
        'PayloadDescription': 'One disposable certificate for synthetic LAN acceptance.',
        'PayloadContent': [payload],
    }
    exclusive(directory/'root.pem', ca.public_bytes(serialization.Encoding.PEM))
    exclusive(directory/'server.pem', leaf.public_bytes(serialization.Encoding.PEM))
    exclusive(directory/'server-key.pem', leaf_key.private_bytes(serialization.Encoding.PEM,
               serialization.PrivateFormat.PKCS8, serialization.NoEncryption()))
    exclusive(directory/'iphone-lan-test.mobileconfig', plistlib.dumps(profile))
    return {'name': display, 'profile_uuid': identity, 'root_sha256': sha256(public_der).hexdigest(),
            'leaf_sha256': sha256(leaf_der).hexdigest(), 'expires_at': expires.isoformat(),
            'profile': 'iphone-lan-test.mobileconfig', 'ca_key_written_to_disk': False}


def get_certificates(directory, host):
    ca = x509.load_pem_x509_certificate(private_read(directory/'root.pem'))
    leaf = x509.load_pem_x509_certificate(private_read(directory/'server.pem'))
    root = leaf.issuer
    now = datetime.now(timezone.utc)
    require(root == ca.subject and leaf.not_valid_before_utc <= now < leaf.not_valid_after_utc
            and leaf.not_valid_after_utc <= ca.not_valid_after_utc, 'Certificates are not valid for this window')
    leaf.verify_directly_issued_by(ca)
    require(leaf.extensions.get_extension_for_class(x509.SubjectAlternativeName).value.get_values_for_type(x509.DNSName)
            == [host], 'Expected exact LAN certificate hostname')
    profile = plistlib.loads(private_read(directory/'iphone-lan-test.mobileconfig'))
    payloads = profile.get('PayloadContent')
    require(isinstance(payloads, list) and len(payloads) == 1
            and payloads[0].get('PayloadType') == 'com.apple.security.root'
            and payloads[0].get('PayloadContent') == ca.public_bytes(serialization.Encoding.DER),
            'Profile must contain exactly the public root')
    require((directory/'server-key.pem').stat().st_mode & 0o777 == 0o600, 'Server key permissions')
    trust = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    trust.minimum_version = ssl.TLSVersion.TLSv1_2
    trust.load_verify_locations(cadata=ca.public_bytes(serialization.Encoding.PEM).decode('ascii'))
    tls = {'ssl_keyfile': str(directory/'server-key.pem'), 'ssl_certfile': str(directory/'server.pem'),
           'ssl_version': ssl.PROTOCOL_TLS_SERVER}
    return trust, tls, leaf.not_valid_after_utc


@asynccontextmanager
async def local_server(app, address, port, **tls):
    with socket.create_server((address, port)) as sock:
        config = uvicorn.Config(app, http=RelayProtocol, lifespan='off', ws='none', log_level='critical',
                                proxy_headers=False, access_log=False, server_header=False,
                                timeout_graceful_shutdown=3, **tls)
        if tls:
            config.load()
            config.ssl.minimum_version = ssl.TLSVersion.TLSv1_2
        server = uvicorn.Server(config)
        server.capture_signals = nullcontext
        task = asyncio.create_task(server.serve(sockets=[sock]))
        try:
            async with asyncio.timeout(5):
                while not server.started:
                    require(not task.done(), 'Temporary listener failed to start')
                    await asyncio.sleep(.01)
            yield task
        finally:
            server.should_exit = True
            await task


@asynccontextmanager
async def dual_listener(queue, address, tls):
    app = RelayApp(queue)
    async with local_server(app, LOOPBACK, RELAY_PORT) as direct:
        async with local_server(app, address, LAN_PORT, **tls) as secure:
            yield direct, secure


async def probe(directory, address):
    """Initially verify phone reachability without any app routes or trust changes."""
    from starlette.responses import Response

    marker = 'OHA-LAN-' + uid().replace('-', '')
    path = '/' + marker
    readback = directory/'probe-public.json'
    directory.mkdir(mode=0o700, parents=False, exist_ok=False)

    async def app(scope, receive, send):
        matches = scope.get('raw_path') == path.encode() and not scope.get('query_string') and scope['method'] == 'GET'
        response = Response(marker.encode() if matches else b'', status_code=200 if matches else 404,
                            media_type='text/plain', headers={'Cache-Control': 'no-store', 'Connection': 'close'})
        await response(scope, receive, send)

    async with local_server(app, address, LAN_PORT):
        metadata = {'path':path, 'marker':marker, 'port':LAN_PORT,
                    'expires_at':(datetime.now(timezone.utc) + timedelta(minutes=5)).isoformat()}
        write_json(readback, metadata)
        print(json.dumps(metadata), flush=True)
        await asyncio.sleep(300)


async def gate(directory, address, origin, trust, tls):
    warehouse, device, epoch = uid(), uid(), uid()
    controls = dict(zip(CONTROL_NAMES, (new_control(warehouse, owner, generation)
                                        for owner, generation in ((device, epoch), (uid(), epoch), (device, uid())))))
    consumer = credential(warehouse, 'consumer')
    with TemporaryDirectory(prefix='controls-', dir=directory) as tmp:
        config = RelayConfig.from_mapping({
            'profile': 'relay-results-synthetic', 'synthetic_only': True, 'warehouse_id': warehouse, 'volume_id': uid(),
            'pairings': [pairing_mapping(c.pairing) for c in controls.values()],
            'credentials': [*(c.upload for c in controls.values()), consumer],
        }, Path(tmp)/'queue')
        RelayQueue.initialize(config)
        queue = RelayQueue(config)
        async with dual_listener(queue, address, tls):
            async with httpx.AsyncClient(base_url=f'http://{LOOPBACK}:{RELAY_PORT}', follow_redirects=False,
                                         trust_env=False, timeout=5) as direct:
                objects = {name: await seed(direct, control, consumer) for name, control in controls.items()}
                plain = await gates(direct, controls, objects, consumer)
                with queue.transaction() as db:
                    before = db.execute('SELECT envelope_id,expires_at,body_sha256,body FROM results ORDER BY envelope_id').fetchall()
                async with httpx.AsyncClient(base_url=origin, verify=trust, follow_redirects=False,
                                             trust_env=False, timeout=5) as secure:
                    https = await gates(secure, controls, objects, consumer)
                    require(plain == https, 'Expected identical authenticated result digests')
                    with queue.transaction() as db:
                        unchanged = db.execute('SELECT envelope_id,expires_at,body_sha256,body '
                                               'FROM results ORDER BY envelope_id').fetchall()
                        require(unchanged == before, 'TLS result publication changed an immutable object')
                    for name, control in controls.items():
                        queue.revoke_credential(control.upload['principal_id'], control.upload['key_id'])
                        queue.revoke_device(control.pairing.device_id, control.pairing.pairing_epoch)
                        for client in (direct, secure):
                            require((await request(client, 'GET', objects[name][0], control.upload)).status_code == 401,
                                    'Retired control read rejected on both listeners')
                with queue.transaction() as db:
                    after = db.execute('SELECT envelope_id,expires_at,body_sha256,body FROM results ORDER BY envelope_id').fetchall()
                    require(len(before) == 3 and [tuple(row) for row in after] ==
                            [(*tuple(row)[:3], None) for row in before], 'Result slots preserved and ciphertext removed')
                    require(db.execute("SELECT count(*) FROM envelopes WHERE state='committed'").fetchone()[0] == 3,
                            'Preserve A2 until the control scope is removed')
    require(not Path(tmp).exists(), 'Temporary controls cleaned')
    return {'status':'PASS','synthetic':True,'model_calls':0,'http_8080':'PASS','lan_tls':'PASS',
            'control_results':plain,'controls_revoked':3,'temporary_controls_removed':True,'railway':'NOT_RUN'}


def validate_business(config_path, queue_path):
    config = RelayConfig.from_mapping(json.loads(private_read(config_path)), queue_path)
    require(config.results_enabled and len(config.pairings) == 1 and config.pairings[0].supports_results
            and len(config.credentials) == 2, 'Require an independent single-phone result scope')
    return config


async def serve(directory, address, origin, trust, tls, expires, config_file):
    with TemporaryDirectory(prefix='business-', dir=directory) as tmp:
        config = validate_business(config_file, Path(tmp)/'queue')
        RelayQueue.initialize(config)
        queue = RelayQueue(config)
        async with dual_listener(queue, address, tls) as tasks:
            loop = asyncio.get_running_loop()
            stopped = asyncio.Event()
            for signum in (signal.SIGINT, signal.SIGTERM):
                loop.add_signal_handler(signum, stopped.set)
            signal_task = asyncio.create_task(stopped.wait())
            try:
                async with httpx.AsyncClient(base_url=origin, verify=trust, follow_redirects=False,
                                             trust_env=False, timeout=5) as client:
                    response = await client.get('/healthz')
                    require(response.status_code == 200 and response.json() == {'status': 'ok'}, 'TLS health check')
                write_json(directory/'business-runtime.json', {
                    'pid':os.getpid(),'queue_path':str(queue.db_path),'expires_at':expires.isoformat(),
                    'same_app_queue':True,'loopback_port':RELAY_PORT,'lan_tls_port':LAN_PORT,
                })
                print('LAN synthetic relay ready', flush=True)
                done,_ = await asyncio.wait((*tasks, signal_task),
                    timeout=max(0, (expires - datetime.now(timezone.utc)).total_seconds()),
                    return_when=asyncio.FIRST_COMPLETED)
                require(not done.intersection(tasks), 'Unexpected interruption of a relay listener')
            finally:
                signal_task.cancel()
                await asyncio.gather(signal_task, return_exceptions=True)
                for signum in (signal.SIGINT, signal.SIGTERM):
                    loop.remove_signal_handler(signum)
                for item in config.credentials:
                    queue.revoke_credential(item.principal_id, item.key_id)
                pairing = config.pairings[0]
                queue.revoke_device(pairing.device_id, pairing.pairing_epoch)
                with queue.transaction() as db:
                    require(db.execute('SELECT count(body) FROM results').fetchone()[0] == 0,
                            'Business ciphertext remained after revocation')
                (directory/'business-runtime.json').unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=('prepare','probe','gate','serve'))
    parser.add_argument('--directory', type=Path, required=True)
    parser.add_argument('--host', required=True)
    parser.add_argument('--address', required=True)
    parser.add_argument('--relay-config', type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    directory = args.directory.resolve()
    require(not directory.is_relative_to(ROOT), 'Keep synthetic TLS outside the repository')
    origin = acceptance_endpoint(args.host,args.address)
    if args.mode == 'prepare':
        require(args.relay_config is None, 'Certificate preparation requires no business inputs')
        directory.mkdir(mode=0o700, parents=False, exist_ok=False)
        metadata = certificates(directory,args.host)
        get_certificates(directory,args.host)
        write_json(directory/'tls-public.json', metadata)
        print(json.dumps(metadata))
        return
    if args.mode == 'probe':
        require(args.relay_config is None, 'Network probe requires no business inputs')
        asyncio.run(probe(directory,args.address))
        return
    require(directory.is_dir() and directory.stat().st_mode & 0o077 == 0, 'Use a private test directory')
    trust,tls,expires=get_certificates(directory,args.host)
    if args.mode == 'gate':
        require(args.relay_config is None, 'Control gate requires no business inputs')
        result = asyncio.run(gate(directory,args.address,origin,trust,tls))
        print(json.dumps(result))
    else:
        require(args.relay_config is not None, 'Require an explicit synthetic phone config')
        asyncio.run(serve(directory,args.address,origin,trust,tls,expires,args.relay_config))


if __name__ == '__main__':
    try:
        main()
    except Exception as error:
        print(f'Local synthetic LAN operation failed: {type(error).__name__}', file=sys.stderr)
        raise SystemExit(1)
