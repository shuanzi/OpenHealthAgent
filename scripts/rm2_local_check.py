"""RM2 local-only gate: disposable internal network/volume, no Railway or models."""
import argparse
import hashlib
import gzip
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import uuid
import xml.etree.ElementTree as ET

ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'services/health-server'))
from cryptography.hazmat.primitives.asymmetric import ed25519, x25519
from health_server.relay_crypto import b64, canonical, seal_batch, sign_receipt, unb64
from health_server.relay_config import parse_pairing

RUNTIME='openhealthagent-rm2-relay:local'
VALIDATION='openhealthagent-rm2-validation:local'


def run(command, *, data=None, expected=0, timeout=180, include_stderr=False):
    result=subprocess.run(command,cwd=ROOT,input=data,capture_output=True,timeout=timeout)
    if result.returncode!=expected:
        # Commands contain no secret values. Do not echo configuration or payload.
        raise RuntimeError('RM2 command failed: '+' '.join(command[:5])+f' (exit {result.returncode})')
    return result.stdout+result.stderr if include_stderr else result.stdout


def uid():return str(uuid.uuid4())


def synthetic_inputs():
    device=ed25519.Ed25519PrivateKey.generate();receipt=ed25519.Ed25519PrivateKey.generate()
    recipient=x25519.X25519PrivateKey.generate()
    pairing=dict(warehouse_id=uid(),device_id=uid(),pairing_epoch=uid(),recipient_key_id=uid(),
        device_signing_key_id=uid(),receipt_key_id=uid(),device_public=b64(device.public_key().public_bytes_raw()),
        receipt_public=b64(receipt.public_key().public_bytes_raw()),recipient_public=b64(recipient.public_key().public_bytes_raw()))
    credentials=[dict(principal_id=uid(),key_id=uid(),role='upload',warehouse_id=pairing['warehouse_id'],
        device_id=pairing['device_id'],pairing_epoch=pairing['pairing_epoch'],secret=b64(os.urandom(32))),
        dict(principal_id=uid(),key_id=uid(),role='consumer',warehouse_id=pairing['warehouse_id'],secret=b64(os.urandom(32)))]
    config=dict(profile='relay-synthetic',synthetic_only=True,warehouse_id=pairing['warehouse_id'],volume_id=uid(),pairings=[pairing],credentials=credentials)
    p=parse_pairing(pairing)
    sentinel='RM2_SYNTHETIC_PRIVATE_'+uuid.uuid4().hex
    raw=seal_batch({'batch_id':uid(),'device_id':p.device_id,'synthetic_sentinel':sentinel},p,device)
    a2=sign_receipt(raw,p,receipt,uid())
    plan=dict(credentials=credentials,envelope=json.loads(raw),receipt=json.loads(a2),nonce=uid())
    # Private key material is never passed to the relay, files, argv or environment.
    private_patterns=[device.private_bytes_raw(),receipt.private_bytes_raw(),recipient.private_bytes_raw()]
    return config,plan,[sentinel.encode(),*private_patterns]


def image_scan(directory,patterns):
    archive=directory/'runtime.tar'
    run(['docker','image','save','-o',str(archive),RUNTIME])
    # Docker archives may carry gzip OCI layers. Inspect their uncompressed
    # contents as well as JSON/config blobs; no filesystem extraction is needed.
    def scan(file):
        tail=b''
        while block:=file.read(1024*1024):
            value=tail+block
            if any(pattern in value for pattern in patterns):raise RuntimeError('synthetic sentinel in runtime archive')
            tail=value[-256:]
    with tarfile.open(archive) as saved:
        for member in saved:
            if not member.isfile():continue
            with saved.extractfile(member) as file:
                magic=file.read(2);file.seek(0)
                if magic==b'\x1f\x8b':
                    with gzip.GzipFile(fileobj=file) as decoded:scan(decoded)
                else:scan(file)


def run_unit_tests():
    # Keep pytest diagnostics off stdout so only the XML is parsed. The shell
    # returns failure before reading the report if pytest exits nonzero.
    report = run([
        'docker', 'run', '--rm', '--platform', 'linux/amd64', '--network', 'none', '--read-only',
        '--cap-drop', 'ALL', '--security-opt', 'no-new-privileges', '--tmpfs', '/tmp:rw,mode=1777',
        VALIDATION, 'sh', '-c',
        'env -i PATH=/usr/local/bin:/usr/bin:/bin PYTHONPATH=/app PYTEST_DISABLE_PLUGIN_AUTOLOAD=1 '
        'python -B -m pytest -q -c /dev/null --noconftest -p no:cacheprovider '
        '--junitxml=/tmp/rm2-pytest.xml /validation/tests >&2 '
        '&& test -s /tmp/rm2-pytest.xml && cat /tmp/rm2-pytest.xml',
    ], timeout=120)
    try:
        root = ET.fromstring(report)
    except ET.ParseError:
        raise RuntimeError('RM2 pytest report is missing or invalid') from None
    suites = root.findall('testsuite')
    if root.tag != 'testsuites' or len(suites) != 1:
        raise RuntimeError('RM2 pytest report must contain one test suite')
    suite = suites[0]
    cases = suite.findall('testcase')
    required = {'test_api', 'test_budget', 'test_failures', 'test_queue'}
    executed = {case.get('classname', '').split('.')[-1] for case in cases}
    if (
        suite.get('tests') != str(len(cases))
        or any(suite.get(key) != '0' for key in ('failures', 'errors', 'skipped'))
        or not required.issubset(executed)
        or any(case.find(tag) is not None for case in cases for tag in ('failure', 'error', 'skipped'))
    ):
        raise RuntimeError('RM2 required tests did not all execute successfully')
    return len(cases)


def main():
    if not __debug__:
        raise SystemExit('RM2 local check requires non-optimized Python')
    parser=argparse.ArgumentParser();parser.add_argument('--report',type=Path)
    args=parser.parse_args()
    for image,target in [(RUNTIME,'runtime'),(VALIDATION,'validation')]:
        # Build default output as well as the explicitly selected validation stage.
        command=['docker','build','--platform','linux/amd64','-f','deployment/railway/relay/Dockerfile','-t',image]
        if target=='validation':command+=['--target',target]
        run(command+['.'],timeout=300)
        print(f'{target} image built',flush=True)
    unit_tests=run_unit_tests()
    print(f'{unit_tests} RM2 tests passed',flush=True)
    prefix='oha-rm2-'+uuid.uuid4().hex[:12]
    network=prefix+'-net';volume=prefix+'-data';container=prefix+'-relay'
    created=[];config,plan,private_patterns=synthetic_inputs()
    result=dict(synthetic_only=True,model_calls=0,railway_actions=0,unit_tests=unit_tests)
    with tempfile.TemporaryDirectory(prefix='oha-rm2-') as temp:
        directory=Path(temp);envfile=directory/'relay.env'
        envfile.write_text('OHA_RELAY_CONFIG='+json.dumps(config,separators=(',',':'))+'\n');envfile.chmod(0o600)
        common=['--platform','linux/amd64','--read-only','--cap-drop','ALL','--security-opt','no-new-privileges',
                '--tmpfs','/tmp:rw,mode=1777','--env-file',str(envfile),'--mount','type=volume,src='+volume+',dst=/data']
        try:
            run(['docker','network','create','--internal',network]);created.append(('network',network))
            run(['docker','volume','create',volume]);created.append(('volume',volume))
            # Empty/new volume must not silently initialize on runtime start.
            run(['docker','run','--rm','--network','none',*common,RUNTIME],expected=1)
            admin=['python','-m','health_server.relay_admin','--synthetic','init']
            run(['docker','run','--rm','--network','none',*common,RUNTIME,*admin])
            run(['docker','run','--rm','--network','none',*common,RUNTIME,*admin],expected=1)
            run(['docker','run','-d','--name',container,'--network',network,'--network-alias','relay',*common,RUNTIME])
            created.append(('container',container))
            network_state=json.loads(run(['docker','network','inspect',network]))[0]
            container_state=json.loads(run(['docker','inspect',container]))[0]
            if network_state['Internal'] is not True or set(container_state['NetworkSettings']['Networks'])!={network}:
                raise RuntimeError('RM2 runtime must use only the internal network')
            def client(phase):
                return json.loads(run(['docker','run','--rm','-i','--platform','linux/amd64','--network',network,
                    '--read-only','--cap-drop','ALL','--security-opt','no-new-privileges',VALIDATION,
                    'python','/validation/runtime_probe.py'],data=canonical(plan|{'phase':phase}),timeout=70))
            result['before_restart']=client('before_restart')
            run(['docker','restart',container])
            result['after_restart']=client('after_restart')
            # A second process sharing the same data volume refuses to start.
            run(['docker','run','--rm','--network','none',*common,RUNTIME],expected=1)
            code="""import errno,socket,urllib.request
with urllib.request.urlopen('http://127.0.0.1:8080/healthz',timeout=3) as response:
    if response.status!=200: raise RuntimeError('IPv4 health check failed')
with socket.socket(socket.AF_INET6) as sock:
    sock.settimeout(3)
    sock.connect(('::1',8080))
    sock.sendall(b'GET /healthz HTTP/1.1\\r\\nHost: relay\\r\\n\\r\\n')
    if b' 200 ' not in sock.recv(4096): raise RuntimeError('IPv6 health check failed')
try:
    with socket.create_connection(('198.51.100.1',443),timeout=1):
        raise RuntimeError('unexpected egress')
except OSError as error:
    if error.errno!=errno.ENETUNREACH: raise RuntimeError('unknown egress was not rejected') from None
print('dual_stack_and_egress_pass')
"""
            if run(['docker','exec',container,'python','-c',code]).strip()!=b'dual_stack_and_egress_pass':
                raise RuntimeError('RM2 runtime network checks did not complete')
            db_code="""import sqlite3
with sqlite3.connect('/data/queue/queue.db') as db:
    if db.execute('PRAGMA integrity_check').fetchone()!=('ok',): raise RuntimeError('queue integrity check failed')
    if db.execute('SELECT state,envelope FROM envelopes').fetchone()!=('committed',None): raise RuntimeError('expected a committed queue entry')
    if db.execute('PRAGMA journal_mode').fetchone()!=('wal',): raise RuntimeError('WAL is required')
print('queue_integrity_pass')
"""
            if run(['docker','exec',container,'python','-c',db_code]).strip()!=b'queue_integrity_pass':
                raise RuntimeError('RM2 queue integrity check did not complete')
            logs=run(['docker','logs',container],include_stderr=True)
            if logs.strip():raise RuntimeError('runtime unexpectedly emitted logs')
            # Inspection uses a stopped runtime and read-only local volume mount.
            run(['docker','stop',container])
            archive=run(['docker','run','--rm','--network','none','--mount','type=volume,src='+volume+',dst=/data,readonly',RUNTIME,
                         'tar','-cf','-','-C','/data','.'])
            all_patterns=private_patterns+[pattern for c in config['credentials'] for pattern in (c['secret'].encode(),unb64(c['secret'],32))]
            if any(p in archive for p in all_patterns):raise RuntimeError('private sentinel in relay data files')
            image=json.loads(run(['docker','image','inspect',RUNTIME]))[0]
            if image['Config']['Cmd']!=['python','-m','health_server.relay_runtime'] or image['Config']['User']!='10001:10001':
                raise RuntimeError('RM2 default image is not the non-root runtime')
            image_scan(directory,all_patterns)
            code="""from pathlib import Path
import importlib.util
if Path('/validation').exists() or Path('/fixtures').exists() or importlib.util.find_spec('pytest') is not None:
    raise RuntimeError('validation files or fixtures in runtime image')
print('clean_runtime')
"""
            if run(['docker','run','--rm','--network','none',RUNTIME,'python','-c',code]).strip()!=b'clean_runtime':
                raise RuntimeError('RM2 runtime image inspection did not complete')
            result.update(runtime_image_id=image['Id'],runtime_default=True,volume_initialization=True,single_runtime=True,
                dual_stack=True,internal_network_only=True,egress_errno='ENETUNREACH',unknown_egress_blocked=True,queue_integrity=True,private_sentinel_absent=True,
                runtime_logs_empty=True,build_isolation_proven=False)
        finally:
            cleanup=[]
            for kind,name in reversed(created):
                command=['docker',kind,'rm']+(['-f'] if kind=='container' else [])+[name]
                try:run(command);cleanup.append(kind)
                except Exception:cleanup.append(kind+':FAILED')
            result['cleanup']=cleanup
            if any('FAILED' in value for value in cleanup):raise RuntimeError('local synthetic cleanup incomplete')
    paths=list((ROOT/'services/health-server/health_server').glob('relay_*.py'))+[ROOT/'services/health-server/health_server/http_protocol.py']
    paths+=list((ROOT/'deployment/railway/relay').glob('*'))+list((ROOT/'scripts/relay_queue_tests').glob('*.py'))
    paths+=[ROOT/'scripts/rm2_local_check.py',ROOT/'scripts/relay_runtime_probe.py',ROOT/'fixtures/relay_result_v1_vectors.json']
    result['source_sha256']={str(p.relative_to(ROOT)):hashlib.sha256(p.read_bytes()).hexdigest() for p in sorted(paths) if p.is_file()}
    result['status']='PASS'
    if args.report:args.report.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps({k:v for k,v in result.items() if k!='source_sha256'},ensure_ascii=False,indent=2))


if __name__=='__main__':main()
