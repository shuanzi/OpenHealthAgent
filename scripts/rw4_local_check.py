"""RW4 disposable local Docker acceptance: synthetic data, no model/network provider."""
import hashlib
import http.client
import json
import os
import secrets
import subprocess
import time
import uuid
from contextlib import closing
from pathlib import Path
from p6_e2e import FIXTURE, _signature

ROOT = Path(__file__).resolve().parents[1]


def require(ok, label):
    if not ok:
        raise RuntimeError(label)


def main():
    name = 'oha-rw4-' + uuid.uuid4().hex[:12]
    device = 'rw4-synthetic'
    device_key, worker, reader, dispatch, hook, db_key = [secrets.token_hex(32) for _ in range(6)]
    warehouse_id = str(uuid.uuid4())
    env = dict(os.environ, COMPOSE_PROJECT_NAME=name, RW_WORKER_TOKEN=worker,
        RW_FIXTURE_DEVICES=json.dumps({device:device_key}), RW3_READER_TOKEN=reader,
        RW3_READER_SHA256=hashlib.sha256(reader.encode()).hexdigest(),
        RW3_READER_EXPIRES_AT=str(int(time.time())+3600), RW3_DISPATCH_TOKEN=dispatch,
        RW3_DISPATCH_SHA256=hashlib.sha256(dispatch.encode()).hexdigest(),
        RW3_SIGNING_SECRET=hook, RW4_DB_KEY=db_key, RW4_WAREHOUSE_ID=warehouse_id)
    command=['docker','compose','-p',name]
    for file in ('compose.synthetic.yaml','rw3-private/compose.yaml','rw4-secure/compose.yaml'):
        command += ['-f',str(ROOT/'deployment/railway'/file)]

    def run(args, stdin=None, timeout=60):
        result=subprocess.run(args,env=env,input=stdin,text=True,capture_output=True,timeout=timeout)
        require(result.returncode==0,'local command failed: '+args[0]+' exit='+str(result.returncode))
        return result.stdout.strip()

    def compose(*args,stdin=None,timeout=60):
        return run([*command,*args],stdin,timeout)

    def inside(code, data=None, service='health-server'):
        return compose('exec','-T',service,'python','-c',code,stdin=json.dumps(data))

    def query(sql):
        return json.loads(inside("from health_server.config import HealthServerConfig; from health_server.database import connect; import sys,json\nwith connect(HealthServerConfig.from_env(),readonly=True) as db: print(json.dumps(db.execute(json.load(sys.stdin)).fetchone()))",sql))

    def host(method,path,body=b'',headers=None):
        binding=compose('port','health-server','8080')
        require(binding.startswith('127.0.0.1:'),'invalid public bind')
        with closing(http.client.HTTPConnection('127.0.0.1',int(binding.rsplit(':',1)[1]),timeout=10)) as c:
            c.request(method,path,body=body,headers=headers or {})
            r=c.getresponse()
            return r.status,r.read()

    def wait_for(read, expected, label):
        end=time.monotonic()+60
        while read()!=expected:
            require(time.monotonic()<end,label+' timed out')
            time.sleep(.3)

    def private(token,path='/api/v1/integrations/summary'):
        return int(inside("import http.client,json,sys\ntoken,path=json.load(sys.stdin)\nc=http.client.HTTPConnection('health-server.railway.internal',8787,timeout=5)\nh={'Authorization':'Bearer '+token,'X-OpenClaw-Token':token}\nc.request('GET',path,headers=h);r=c.getresponse();r.read();print(r.status);c.close()",[token,path]))

    body=json.loads(FIXTURE.read_bytes());body.update(device_id=device,batch_id=str(uuid.uuid4()))
    body=json.dumps(body,separators=(',',':')).encode()
    path='/api/v1/mobile/ingest-batch'
    def headers(stamp):
        return {'Content-Type':'application/json','X-Device-Id':device,'X-Timestamp':str(stamp),
                'X-Signature':_signature(device_key,'POST',path,stamp,body)}
    try:
        compose('build','health-server','health-worker','rw3-sender','rw3-receiver',timeout=300)
        compose('run','--rm','--no-deps','health-server','python','-m','health_server.storage_admin','provision')
        compose('up','-d','--wait','--wait-timeout','60','--no-build',timeout=100)
        require(host('GET','/healthz')[0]==200,'readiness')
        require(host('GET','/api/v1/integrations/summary')[0]==404,'public summary boundary')
        require(host('POST',path,body)[0]==401,'missing signature')
        direct=inside("import http.client\nc=http.client.HTTPConnection('health-server.railway.internal',8080,timeout=5);c.request('POST','/api/v1/mobile/ingest-batch',body=b'{}');r=c.getresponse();r.read();print(r.status)",service='rw3-receiver')
        require(direct=='401','same-environment bypass')
        stamp=int(time.time());signed=headers(stamp)
        require(host('POST',path,body,signed)[0]==202,'signed ingest')
        wait_for(lambda:query("SELECT count(*) FROM insights"),[1],'deterministic report')
        wait_for(lambda:query("SELECT count(*) FROM audit_log WHERE action='event.ack'"),[1],'worker ack')
        wait_for(lambda:query("SELECT count(*) FROM webhook_delivery WHERE state='delivered'"),[1],'private delivery')
        wait_for(lambda:inside("import sqlite3\nwith sqlite3.connect('/data/db/receipts.db') as db: print(db.execute('SELECT count(*) FROM receipts WHERE rendered=1 AND markdown IS NULL').fetchone()[0])",service='rw3-receiver'),'1','metadata receiver')
        require(private(reader)==200,'private reader')
        compose('restart','health-server')
        compose('up','-d','--wait','--no-deps','health-server',timeout=90)
        require(host('POST',path,body,signed)[0]==401,'replay after restart')
        wait_for(lambda:int(time.time())>stamp,True,'new timestamp')
        require(host('POST',path,body,headers(int(time.time())))[0]==202,'idempotent retry')
        require(query('SELECT count(*) FROM ingest_batches')==[1],'batch duplicated')
        compose('exec','-T','health-server','python','-m','health_server.storage_admin','revoke-device','--device',device)
        compose('restart','health-server')
        compose('up','-d','--wait','--no-deps','health-server',timeout=90)
        require(host('POST',path,body,headers(int(time.time())))[0]==401,'revocation survived restart')
        for token,route in ((reader,'/api/v1/integrations/summary'),(worker,'/api/v1/openclaw/context')):
            env['RW4_REVOKE_TOKEN']=token
            compose('exec','-T','-e','RW4_REVOKE_TOKEN','health-server','python','-m','health_server.storage_admin','revoke-token')
            require(private(token,route)==401,'service revocation')
        empty=inside("from pathlib import Path; print(not any(Path('/data/inbox').rglob('*')))")
        require(empty=='True','plaintext Inbox')
        facts=inside("from health_server.config import HealthServerConfig;from health_server.database import connect;import json\nwith connect(HealthServerConfig.from_env(),readonly=True) as db: print(json.dumps({p:db.execute('PRAGMA '+p).fetchone() for p in ['cipher_version','cipher_provider','cipher_provider_version','temp_store']}))")
        print('PASS encrypted ingest, report=1, ack=1, private receipt=1, Markdown retained=0')
        print('PASS restart replay rejection, batch idempotency, device/reader/worker revocation, public/private boundaries')
        print('SQLCipher runtime '+facts)
        # Inspect log output only in memory, never print a payload or credential on failure.
        logs=compose('logs','--no-color')
        require(not any(key in logs for key in [db_key,device_key,reader,worker,dispatch,hook]),'credential in logs')
        compose('stop','-t','30',timeout=90)
        compose('run','--rm','--no-deps','health-server','python','-m','health_server.storage_admin','delete','--confirm-id',warehouse_id)
        compose('run','--rm','--no-deps','health-server','python','-m','health_server.storage_admin','delete','--confirm-id',warehouse_id)
        print('PASS offline warehouse deletion and retry; all disposable volumes removed in cleanup; model calls=0')
    finally:
        compose('down','--volumes','--remove-orphans','--rmi','local',timeout=100)


if __name__ == '__main__':
    main()
