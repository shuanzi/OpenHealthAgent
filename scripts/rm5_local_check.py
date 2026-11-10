"""No-cloud gate for the RM5 volume bootstrap and isolated client image."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import uuid

import rm2_local_check as rm2

ROOT = Path(__file__).resolve().parents[1]
IMAGE = 'openhealthagent-rm5-relay:local'
PROBE = 'openhealthagent-rm5-probe:local'


def run(args, report):
    config, fixture, patterns = rm2.synthetic_inputs()
    base = {'RAILWAY_PROJECT_NAME':'openhealthagent-rm5-synthetic', 'RAILWAY_ENVIRONMENT_NAME':'synthetic',
            'RAILWAY_SERVICE_NAME':'relay', 'RAILWAY_VOLUME_MOUNT_PATH':'/data',
            'RM5_INIT_EXPECTED_WAREHOUSE_ID':config['warehouse_id'],
            'RM5_INIT_EXPECTED_QUEUE_VOLUME_ID':config['volume_id'],
            'OHA_RELAY_CONFIG':json.dumps(config, separators=(',', ':'))}
    for name in ('PROJECT_ID', 'ENVIRONMENT_ID', 'SERVICE_ID', 'VOLUME_ID'):
        base['RAILWAY_' + name] = base['RM5_INIT_EXPECTED_' + name] = str(uuid.uuid4())
    canary = ROOT / ('.rm5-build-canary-' + uuid.uuid4().hex)
    canary.write_text('RM5_SYNTHETIC_CONTEXT_SECRET_' + uuid.uuid4().hex)
    patterns.append(canary.read_bytes())
    for c in config['credentials']: patterns.append(c['secret'].encode())
    report.update(status='RUNNING', model_calls=0, railway_operations=0)
    try:
        for image, path in [(IMAGE,'relay'), (PROBE,'rm5-probe')]:
            logs = rm2.run(['docker','build','--platform','linux/amd64','-f',
                f'deployment/railway/{path}/Dockerfile','-t',image,'.'], timeout=300, include_stderr=True)
            if any(p in logs for p in patterns): raise RuntimeError('build log sentinel')
        with tempfile.TemporaryDirectory(prefix='oha-rm5-local-') as d:
            d = Path(d)
            checks = {}
            cases = ['success','wrong_project','wrong_resource_id','wrong_warehouse','wrong_volume_identity',
                     'unknown_file','symlink','half_initialized','missing_mount','read_only','non_root']
            for case in cases:
                volume = 'oha-rm5-init-' + uuid.uuid4().hex
                rm2.run(['docker','volume','create',volume])
                try:
                    mount = ['--mount',f'type=volume,src={volume},dst=/data,volume-nocopy']
                    env = dict(base)
                    if case == 'wrong_project': env['RAILWAY_PROJECT_NAME'] = 'openhealthagent'
                    if case == 'wrong_resource_id': env['RM5_INIT_EXPECTED_PROJECT_ID'] = str(uuid.uuid4())
                    if case == 'wrong_warehouse': env['RM5_INIT_EXPECTED_WAREHOUSE_ID'] = str(uuid.uuid4())
                    if case == 'wrong_volume_identity': env['RM5_INIT_EXPECTED_QUEUE_VOLUME_ID'] = str(uuid.uuid4())
                    code = "import os;os.chown('/data',0,0);os.chmod('/data',0o700)"
                    if case == 'unknown_file': code += ";open('/data/unknown','w').write('synthetic')"
                    if case == 'half_initialized': code += ";open('/data/.initializing','w').write('synthetic')"
                    if case == 'symlink': code += ";os.symlink('/tmp','/data/unknown')"
                    rm2.run(['docker','run','--rm','--network','none','--user','0',*mount,IMAGE,'python','-c',code])
                    envfile = d / 'bootstrap.env'
                    envfile.write_text(''.join(k+'='+v+'\n' for k,v in env.items())); envfile.chmod(0o600)
                    if case == 'missing_mount': mount = []
                    if case == 'read_only': mount[-1] += ',readonly'
                    command = ['docker','run','--rm','--network','none','--read-only','--env-file',str(envfile),
                               '--user','10001' if case=='non_root' else '0',*mount,IMAGE,'python','/opt/rm5/init_volume.py']
                    output = rm2.run(command, expected=0 if case=='success' else 1, include_stderr=True)
                    if case == 'success':
                        if b'RM5_VOLUME_INITIALIZED uid=10001 gid=10001' not in output: raise RuntimeError('bootstrap marker missing')
                        rm2.run(command, expected=1)
                        rm2.run(['docker','run','--rm','--network','none','--env-file',str(envfile),*mount,IMAGE,'python','-c',
                            "import os;from health_server.relay_config import RelayConfig;from health_server.relay_queue import RelayQueue;assert os.geteuid()==10001;RelayQueue(RelayConfig.from_env())"])
                        checks['repeat_rejected'] = True
                        checks['non_root_queue_reopened'] = True
                        fixture_file=d/'ciphertext.json'
                        fixture_file.write_bytes(rm2.canonical(fixture['envelope']));fixture_file.chmod(0o644)
                        offline=['docker','run','--rm','-i','--network','none','--read-only','--env-file',str(envfile),
                            *mount,'--mount',f'type=bind,src={ROOT}/scripts/rm5_offline_fixture.py,dst=/fixture.py,readonly']
                        plan=dict(action='inspect',platform={k:base['RAILWAY_'+k] for k in ('PROJECT_ID','ENVIRONMENT_ID','SERVICE_ID','VOLUME_ID')},
                                  warehouse_id=config['warehouse_id'],volume_id=config['volume_id'],envelope=None)
                        inspected=json.loads(rm2.run([*offline,IMAGE,'python','/fixture.py'],data=rm2.canonical(plan)))
                        if not inspected['integrity_ok'] or not inspected['rootfs_read_only']:raise RuntimeError('offline inspection')
                        rm2.run([*offline,IMAGE,'python','-c',
                            "import runpy,json,sys;from pathlib import Path;from health_server.relay_runtime import runtime_lock;f=runpy.run_path('/fixture.py');p=json.load(sys.stdin)\nwith runtime_lock(Path('/data')):f['run'](p)"],
                            data=rm2.canonical(plan),expected=1)
                        prepare="from pathlib import Path;from health_server.relay_queue import RelayQueue;from health_server.relay_config import RelayConfig;q=RelayQueue(RelayConfig.from_env());q.enqueue(q.config.credentials[0],Path('/ciphertext.json').read_bytes())"
                        rm2.run([*offline,'--mount',f'type=bind,src={fixture_file},dst=/ciphertext.json,readonly',IMAGE,'python','-c',prepare])
                        item=dict(envelope_id=fixture['envelope']['header']['envelope_id'],hash=hashlib.sha256(fixture_file.read_bytes()).hexdigest(),
                                  device_id=config['pairings'][0]['device_id'],pairing_epoch=config['pairings'][0]['pairing_epoch'])
                        plan.update(action='expire',envelope=item)
                        wrong=plan|{'envelope':item|{'hash':'0'*64}}
                        rm2.run([*offline,IMAGE,'python','/fixture.py'],data=rm2.canonical(wrong),expected=1)
                        rm2.run([*offline,IMAGE,'python','/fixture.py'],data=rm2.canonical(plan))
                        plan['action']='age-receipt'
                        rm2.run([*offline,IMAGE,'python','/fixture.py'],data=rm2.canonical(plan),expected=1)
                        # Local fixture only: a committed metadata row tests receipt aging.
                        prepare="from health_server.relay_queue import RelayQueue;from health_server.relay_config import RelayConfig;q=RelayQueue(RelayConfig.from_env())\nwith q.transaction() as db:db.execute(\"UPDATE envelopes SET state='committed'\")"
                        rm2.run([*offline,IMAGE,'python','-c',prepare])
                        rm2.run([*offline,IMAGE,'python','/fixture.py'],data=rm2.canonical(plan))
                        verify="from health_server.relay_queue import RelayQueue;from health_server.relay_config import RelayConfig;q=RelayQueue(RelayConfig.from_env());q.sweep()\nwith q.transaction() as db:assert db.execute('SELECT count(*) FROM envelopes').fetchone()[0]==0"
                        rm2.run([*offline,IMAGE,'python','-c',verify])
                        checks['offline_fixture_lock_hash_state_and_retention'] = True
                    elif b'RM5 volume initialization refused' not in output: raise RuntimeError('bootstrap denial missing')
                    checks[case] = True
                finally:
                    rm2.run(['docker','volume','rm',volume])
            for built in (IMAGE,PROBE):
                rm2.RUNTIME = built
                rm2.image_scan(d, patterns)
            slots=json.loads(rm2.run(['docker','run','--rm','--network','none','--read-only',
                '--cap-drop','ALL','--security-opt','no-new-privileges',PROBE,
                'python','/app/rm5_execution_slots.py'],timeout=60))
            if slots.get('status')!='PASS':raise RuntimeError('execution slot gate failed')
            state=json.loads(rm2.run(['docker','image','inspect',IMAGE]))[0]
            if state['Config']['User'] != '10001:10001' or state['Config']['Cmd'] != ['python','-m','health_server.relay_runtime']:
                raise RuntimeError('wrong runtime output')
            rm2.run(['docker','run','--rm','--network','none',IMAGE,'python','-c',
                     "import importlib.util;from pathlib import Path;assert importlib.util.find_spec('pytest') is None;assert not Path('/validation').exists()"])
            report.update(status='PASS', init_checks=checks, execution_slots=slots, runtime_default=True, local_layers_sentinel_absent=True,
                          build_isolation_proven=False, runtime_image_id=state['Id'], cleanup='PASS')
    finally:
        canary.unlink(missing_ok=True)


if __name__ == '__main__':
    p=argparse.ArgumentParser();p.add_argument('--report',type=Path,required=True);args=p.parse_args()
    result={'status':'RUNNING'}
    args.report.write_text(json.dumps(result)+'\n')
    try:
        run(args,result)
    except Exception as e:
        result.update(status='FAIL',error_type=type(e).__name__)
        raise
    finally:
        args.report.write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result,indent=2))
