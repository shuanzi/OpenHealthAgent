"""Operator-streamed synthetic fixture; excluded from both deployment images.

Requires the normal relay to be stopped. Reads a public allowlist from stdin,
owns the runtime lock, and modifies only one identified synthetic envelope.
No listener, schema change, payload output, or global clock/TTL modification.
"""
import json
import os
from pathlib import Path
import re
import sys
import time
import uuid

from health_server.relay_config import RelayConfig
from health_server.relay_queue import RelayQueue, RETENTION
from health_server.relay_runtime import runtime_lock


def require(value):
    if not value: raise ValueError('offline fixture refused')


def run(plan):
    require(os.geteuid()==10001)
    require(set(plan)=={'action','platform','warehouse_id','volume_id','envelope'})
    require(plan['action'] in ('inspect','expire','age-receipt'))
    require(set(plan['platform'])=={'PROJECT_ID','ENVIRONMENT_ID','SERVICE_ID','VOLUME_ID'})
    for field,expected in plan['platform'].items():
        require(str(uuid.UUID(expected))==expected and os.environ.get('RAILWAY_'+field)==expected)
    for field,expected in {'PROJECT_NAME':'openhealthagent-rm5-synthetic',
                           'ENVIRONMENT_NAME':'synthetic','SERVICE_NAME':'relay',
                           'VOLUME_MOUNT_PATH':'/data'}.items():
        require(os.environ.get('RAILWAY_'+field)==expected)
    mounts=[line.split()[4] for line in Path('/proc/self/mountinfo').read_text().splitlines()]
    require(mounts.count('/data')==1 and not any(p.startswith('/data/') for p in mounts))
    config=RelayConfig.from_env()
    require(config.warehouse_id==plan['warehouse_id'] and config.volume_id==plan['volume_id'])
    with runtime_lock(config.root):
        queue=RelayQueue(config)
        with queue.transaction() as db:
            if plan['action']=='inspect':
                require(plan['envelope'] is None)
                return {'status':'PASS','action':'inspect','uid':os.geteuid(),
                        'integrity_ok':db.execute('PRAGMA quick_check').fetchone()[0]=='ok',
                        'wal':db.execute('PRAGMA journal_mode').fetchone()[0]=='wal',
                        'full_sync':db.execute('PRAGMA synchronous').fetchone()[0]>=2,
                        'envelopes':db.execute('SELECT count(*) FROM envelopes').fetchone()[0],
                        'revoked_credentials':db.execute('SELECT count(*) FROM credentials WHERE revoked=1').fetchone()[0],
                        'revocation_audits':db.execute("SELECT count(*) FROM audit WHERE action='credential_revoked'").fetchone()[0],
                        'rootfs_read_only':bool(os.statvfs('/').f_flag & os.ST_RDONLY)}
            item=plan['envelope']
            require(isinstance(item,dict) and set(item)=={'envelope_id','hash','device_id','pairing_epoch'})
            for field in ('envelope_id','device_id','pairing_epoch'):require(str(uuid.UUID(item[field]))==item[field])
            require(re.fullmatch('[0-9a-f]{64}',item['hash']))
            row=db.execute('SELECT hash,device_id,epoch,state FROM envelopes WHERE id=?',(item['envelope_id'],)).fetchone()
            require(row is not None and tuple(row)[:3]==(item['hash'],item['device_id'],item['pairing_epoch']))
            now=int(time.time())
            if plan['action']=='expire':
                require(row['state']=='queued')
                db.execute('UPDATE envelopes SET expires_at=? WHERE id=?',(now-1,item['envelope_id']))
            else:
                require(row['state']=='committed')
                db.execute('UPDATE envelopes SET terminal_at=? WHERE id=?',(now-RETENTION-1,item['envelope_id']))
        return {'status':'PASS','action':plan['action'],'records_changed':1,
                'injected_time_fixture':True,'natural_retention_elapsed':False}


if __name__=='__main__':
    try:
        print(json.dumps(run(json.load(sys.stdin))))
    except Exception:
        sys.exit('RM5 offline fixture refused')
