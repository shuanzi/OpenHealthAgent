"""Run with the requested Python from the repository root; writes no private data.

The comparison loads baseline 054e491 directly from Git, without checking out or
modifying that revision. Output is JSON for the Wave 1A report.
"""
from dataclasses import replace
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import platform
import plistlib
from statistics import median
import subprocess
import sys
from tempfile import TemporaryDirectory
from time import perf_counter
from types import ModuleType, SimpleNamespace
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT/'services'/'health-server'))

from test_fm1_family_warehouse import config_for
from wave1a_fixture import NOW, populate
from health_server.family_schema import ensure_family_schema
from health_server.mac_desktop_read import MacDesktopRead
from health_server.mac_store import MacWarehouse
from health_server.memory_store import MarkdownMemoryStore


def baseline_module(filename):
    path='services/health-server/health_server/'+filename+'.py'
    source=subprocess.check_output(['git','show','054e491:'+path],cwd=ROOT).decode()
    name='health_server._wave1a_baseline_'+filename
    module=ModuleType(name)
    module.__package__='health_server'
    sys.modules[name]=module
    exec(compile(source,path,'exec'),module.__dict__)
    return module


def stable(value):
    if isinstance(value,dict):
        return {key:bool(item) if key in ('next_cursor','prev_cursor') else stable(item) for key,item in value.items()}
    if isinstance(value,list):return [stable(item) for item in value]
    return value


def timed(call,repeats=7):
    call()
    values=[]
    for _ in range(repeats):
        start=perf_counter()
        result=call()
        values.append((perf_counter()-start)*1000)
    return result,dict(median_ms=round(median(values),3),min_ms=round(min(values),3),max_ms=round(max(values),3),runs_ms=[round(value,3) for value in values])


def main():
    old_module=baseline_module('mac_desktop_read')
    old_memory=baseline_module('memory_store')
    output={'python':sys.version,'platform':platform.platform(),'baseline':'054e491',
            'facts':{'samples':100000,'workouts':43,'sleep_segments':2092,'audit_events':2032},'routes':{}}
    with TemporaryDirectory(prefix='wave1a-benchmark-') as temporary:
        root=Path(temporary)
        config,keys=config_for(root)
        MacWarehouse.initialize(config,keys)
        warehouse=MacWarehouse(config,keys,clock=lambda:datetime.fromisoformat(NOW.replace('Z','+00:00')).timestamp())
        old=old_module.MacDesktopRead(warehouse,None)
        new=MacDesktopRead(warehouse,None)
        new._cursor_key=old._cursor_key
        new._cursor_cipher=old._cursor_cipher
        with warehouse.transaction() as db:
            member=db.execute('SELECT member_id FROM family_members WHERE is_primary=1').fetchone()[0]
            populate(db,member,sample_count=100000,sleep_count=2092,workout_count=43,audit_count=2032)
            db.execute('DROP INDEX health_samples_member_live_local_date')
            db.execute('DROP INDEX audit_log_created_id_idx')
            output['sqlite_version']=db.execute('SELECT sqlite_version()').fetchone()[0]
            output['sqlcipher_version']=db.execute('PRAGMA cipher_version').fetchone()[0]
        cases=[('days',{'limit':'50'}),('overview',{}),('workouts',{'limit':'50'}),
               ('audit/events',{'limit':'50'}),('longevity',{}),('metrics/catalog',{'include_optional':'true'})]
        expected={}
        def run(reader,route,params):
            with warehouse.read_snapshot() as db:
                return reader.query(db,'/local/v2/'+route,params)
        for route,params in cases:
            expected[route],stats=timed(lambda:run(old,route,params))
            output['routes'][route]={'before':stats}
        assert len(expected['audit/events']['items'])==50
        assert len(expected['workouts']['items'])==43
        assert len(expected['days']['items'])==50
        plans={
            'latest_date':'SELECT MAX(local_date) FROM health_samples WHERE member_id=desktop_member() AND is_deleted=0',
            'day_offsets':"SELECT local_date,timezone FROM health_samples WHERE member_id=desktop_member() AND is_deleted=0 AND local_date BETWEEN '2026-10-01' AND '2026-12-04' GROUP BY local_date,timezone",
            'audit_order':'SELECT id FROM audit_log ORDER BY created_at DESC,id DESC LIMIT 50',
            'candidate_dates':new.observed_dates_sql(),
            'days_batch':"SELECT local_date,SUM(CASE WHEN metric_type='steps' THEN value END),AVG(CASE WHEN metric_type='resting_heart_rate_bpm' THEN value END),CASE WHEN MIN(timezone)=MAX(timezone) AND COUNT(timezone)=COUNT(*) THEN MIN(timezone) END FROM health_samples WHERE member_id=desktop_member() AND is_deleted=0 AND local_date BETWEEN '2026-10-16' AND '2026-12-04' GROUP BY local_date",
        }
        with warehouse.read_snapshot() as db:
            old.query(db,'/local/v2/status',{})
            output['explain_before']={key:db.execute('EXPLAIN QUERY PLAN '+sql).fetchall() for key,sql in plans.items()}
        with warehouse.transaction() as db:
            start=perf_counter()
            ensure_family_schema(db,mac=True)
            output['index_build_ms']=round((perf_counter()-start)*1000,3)
        for route,params in cases:
            actual,stats=timed(lambda:run(new,route,params))
            assert stable(actual)==stable(expected[route]),route
            output['routes'][route].update(after=stats,numerical_equivalence=True)
        output['sql_statements']={}
        for label,reader in (('before',old),('after',new)):
            counts={}
            for route,params in cases:
                with warehouse.read_snapshot() as db:
                    queries=[]
                    db.set_trace_callback(queries.append)
                    reader.query(db,'/local/v2/'+route,params)
                    db.set_trace_callback(None)
                    counts[route]=len(queries)
            output['sql_statements'][label]=counts
        with warehouse.read_snapshot() as db:
            new.query(db,'/local/v2/status',{})
            output['explain_after']={key:db.execute('EXPLAIN QUERY PLAN '+sql).fetchall() for key,sql in plans.items()}
        # Compare every date page and the reverse path, sharing cursor encryption
        # keys so both implementations receive exactly the same authenticated key.
        pages=0
        params={'limit':'17'}
        while True:
            before=run(old,'days',params)
            after=run(new,'days',params)
            assert stable(before)==stable(after)
            pages+=1
            if not before['next_cursor']:break
            following=params|{'cursor':before['next_cursor']}
            previous=run(new,'days',following)
            reverse=run(new,'days',{'limit':'17','cursor':previous['prev_cursor']})
            assert reverse['items']==after['items']
            params=following
        output['days_equivalent_pages']=pages
        cms_path=root/'profile.mobileprovision'
        cms_path.write_bytes(b'synthetic CMS')
        warehouse.config=replace(config,signing_profile_paths={'mac':str(cms_path),'ios':str(cms_path)})
        # Build a real synthetic CMS envelope so timing includes the actual macOS
        # security process, not a simulated sleep or a mocked process duration.
        plist=plistlib.dumps({'ExpirationDate':datetime(2026,12,10)})
        certificate=root/'synthetic.crt'
        private_key=root/'synthetic.key'
        subprocess.run(['/usr/bin/openssl','req','-x509','-newkey','rsa:2048','-nodes',
                        '-subj','/CN=Wave1A-Synthetic','-keyout',str(private_key),'-out',str(certificate),'-days','1'],
                       capture_output=True,check=True)
        encoded=subprocess.run(['/usr/bin/openssl','cms','-sign','-binary','-nodetach',
            '-signer',str(certificate),'-inkey',str(private_key),'-outform','DER'],input=plist,capture_output=True,check=False)
        if encoded.returncode==0 and encoded.stdout:
            cms_path.write_bytes(encoded.stdout)
            before,before_time=timed(old.signing_profiles)
            after,after_time=timed(new.signing_profiles)
            assert before==after and after[0]['severity']=='healthy'
            output['signing_profiles']={'before':before_time,'after':after_time,'numerical_equivalence':True,'real_cms':True}
        else:
            # Some hosts lack a CMS encryption identity. A deterministic decoder
            # verifies cache call counts; real CMS timing remains explicitly open.
            calls=[]
            def decode(*args,**kwargs):
                calls.append(args)
                return SimpleNamespace(returncode=0,stdout=plist)
            with patch('subprocess.run',decode):
                before,before_time=timed(old.signing_profiles)
                before_calls=len(calls)
                calls.clear()
                after,after_time=timed(new.signing_profiles)
                after_calls=len(calls)
            assert before==after
            output['signing_profiles']={'before':before_time,'after':after_time,'numerical_equivalence':True,
                'real_cms':False,'before_decode_calls':before_calls,'after_decode_calls':after_calls,
                'cms_encode_error':encoded.stderr.decode(errors='replace')[:200]}
        memory_root=root/'memory'
        store=MarkdownMemoryStore(memory_root)
        view=store.get_member_memory('owner',today='2026-12-04')
        changelog=Path(view['disk_path'])/'changelog.md'
        changelog.write_bytes(b'- synthetic historical entry\n'*400000 + '\n'.join(f'- 最新条目 {i}' for i in range(10)).encode())
        previous=old_memory.MarkdownMemoryStore(memory_root)
        before,before_time=timed(lambda:previous.get_member_memory('owner',today='2026-12-04'))
        after,after_time=timed(lambda:store.get_member_memory('owner',today='2026-12-04'))
        assert before==after
        output['changelog_preview']={'bytes':changelog.stat().st_size,'before':before_time,'after':after_time,'numerical_equivalence':True}
        output['data_digest']=hashlib.sha256(json.dumps(stable(expected),sort_keys=True,ensure_ascii=False).encode()).hexdigest()
    print(json.dumps(output,indent=2,ensure_ascii=False))


if __name__=='__main__':main()
