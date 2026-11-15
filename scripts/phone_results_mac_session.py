"""Mac side of the signed iPhone v2 normal acceptance, using an isolated HTTPS relay.

JSON commands arrive on stdin. All paths refer to private local files. Prepare the
relay separately from the generated configuration; this entry never deploys it.
"""
import argparse
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import time

from phone_results_native_check import (ROOT, check_keys, digest, private_json, require_owner_port_closed,
                                        stop, temporary_scope, uid)
from rm3_native_pipeline import wait_for
from rm4_local_pipeline import verify_native
from rm5_boundary_probe import signed_headers
from rm5_iphone_build import private_read, require_reviewed_sha
from rm5_iphone_core import load_session, validate_offer, validate_queued_proof, verify_launch
from rm5_mac_evidence import readonly, result_snapshot
from health_server.mac_config import MacConfig, RESULTS_PROFILE, relay_origin
from health_server.mac_http import exchange
from health_server.mac_keys import KeyUnavailable, NativeKeys
from health_server.mac_relay import RelayClient
from health_server.mac_store import MacWarehouse
from health_server.relay_config import RelayConfig
from health_server.relay_crypto import b64, canonical, valid_uuid

LAN_RELAY_LOOPBACK = 'http://127.0.0.1:8080'


def require(condition, message):
    if not condition:
        raise ValueError(message)


def read_json(path):
    return json.loads(private_read(Path(path)))


def session_origins(origin, allow_lan_origin, local_relay_origin):
    public = relay_origin(origin)
    require(public.startswith('https://'), 'The physical result session requires HTTPS')
    if allow_lan_origin:
        require(local_relay_origin==LAN_RELAY_LOOPBACK,
                'LAN acceptance requires the fixed relay loopback listener on 127.0.0.1:8080')
    else:
        require(local_relay_origin is None, 'The relay loopback option requires LAN acceptance')
    return public, local_relay_origin if allow_lan_origin else public


def write_offer(path, offer, origin, *, allow_lan_origin=False):
    raw = canonical(offer)
    validate_offer(raw.decode('utf-8'),'physical-results',expected_origin=origin,allow_lan_origin=allow_lan_origin)
    fd = os.open(path,os.O_WRONLY | os.O_CREAT | os.O_EXCL,0o600)
    with os.fdopen(fd,'wb') as stream:
        stream.write(raw)
        stream.flush()
        os.fsync(stream.fileno())


def setup_pairing(offer, enrollment):
    fields = {'device_id','device_signing_key_id','device_public','upload_principal_id','upload_key_id',
              'warehouse_id','pairing_epoch','protocol','result_recipient_key_id','result_recipient_public'}
    require(set(enrollment)==fields and enrollment['protocol']=='oha-relay-device-enrollment-v2',
            'Expected complete v2 public enrollment')
    require(all(enrollment[k]==offer[k] for k in ('warehouse_id','pairing_epoch')), 'Enrollment offer mismatch')
    fields = {'warehouse_id','pairing_epoch','recipient_key_id','recipient_public','receipt_key_id','receipt_public',
              'result_signing_key_id','result_signing_public'}
    return {k:offer[k] for k in fields} | {
        k:enrollment[k] for k in ('device_id','device_signing_key_id','device_public',
                                   'result_recipient_key_id','result_recipient_public')
    }


def current_stage(status, session, build_id, expected):
    require(status.get('session')==session and status.get('mode')=='physical-results'
            and status.get('build_id')==build_id, 'Phone scope or signed build mismatch')
    events = status['events']
    names = [event['stage'] for event in events]
    require(bool(names) and names[-1]==expected and len(names)==len(set(names))
            and 'build_observed' in names, 'Phone stage mismatch')
    return events[-1]


def queued_input(queued, locator, session, build_id, phase):
    validate_queued_proof(queued)
    require(set(locator)=={'session','build_id','phase','envelope_id'}
            and all(p['session']==session and p.get('build_id')==build_id
                    and type(p.get('phase')) is int and p['phase']==phase for p in (queued,locator))
            and queued['batch_count']==1, 'Queued proof/locator scope mismatch')
    envelope_id = valid_uuid(locator['envelope_id'])
    row, = queued['records']
    require(digest(envelope_id)==row['envelope_id_sha256'], 'Queued proof and locator differ')
    return envelope_id,row


def expect_phone_result(event, anchors, proof, *, waiting):
    require(canonical(event.get('anchors'))==canonical(anchors)
            and canonical(event.get('proof'))==canonical(proof)
            and event.get('waiting_for_more_recent') is waiting, 'Phone result does not match the durable Mac result')


def host_commands(stream, timeout=6*3600):
    deadline = time.monotonic() + timeout
    pending = b''
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([stream],[],[],remaining)[0]:
            raise TimeoutError('Synthetic session expired')
        data = os.read(stream.fileno(),4096)
        if not data:
            return
        pending += data
        while b'\n' in pending:
            line,pending = pending.split(b'\n',1)
            require(0 < len(line) <= 8192, 'Host command exceeds its bound')
            yield json.loads(line)
        require(len(pending)<=8192, 'Host command exceeds its bound')


class MacSession:
    def __init__(self, args, scope, report):
        self.args,self.scope,self.report = args,scope,report
        self.phone_origin,self.mac_origin = session_origins(args.origin,args.allow_lan_origin,args.local_relay_origin)
        self.native = verify_native(args.native_build,include_boundary=True)
        self.warehouse_id,self.epoch = args.warehouse_id or uid(),uid()
        self.ids = {p:uid() for p in ('warehouse','recipient','receipt','consumer','worker','result_signing')}
        self.keys = NativeKeys(Path(self.native['products']['MacKeychainBridge']),self.warehouse_id)
        self.owner = None
        self.phase = 'register'
        self.batches = []
        self.report.update(native_executable_sha256=self.native['executable_sha256'],
                           phone_transport='LAN HTTPS' if args.allow_lan_origin else 'HTTPS',
                           mac_transport='relay loopback HTTP' if args.allow_lan_origin else 'HTTPS')

    def prepare(self):
        journal = self.args.output/'local-cleanup.json'
        private_json(journal,dict(warehouse_id=self.warehouse_id,helper=str(self.keys.helper),
                                  items=[dict(purpose=p,key_id=k) for p,k in self.ids.items()]))
        self.scope.callback(check_keys,self.keys,self.ids,journal,self.report)
        self.root = self.scope.enter_context(temporary_scope(self.args.output,self.report))
        self.scope.callback(self.stop_owner)
        self.offer = dict(protocol='oha-relay-pairing-v2',origin=self.phone_origin,warehouse_id=self.warehouse_id,
                          pairing_epoch=self.epoch)
        for purpose in self.ids:
            key_id = self.ids[purpose]
            self.keys.create(purpose,key_id)
            if purpose in ('recipient','receipt','result_signing'):
                self.offer[purpose+'_key_id'] = key_id
                self.offer[purpose+'_public'] = b64(self.keys.public(purpose,key_id))
        write_offer(self.args.output/'offer.json',self.offer,self.phone_origin,allow_lan_origin=self.args.allow_lan_origin)

    def event(self, path, expected):
        return current_stage(read_json(path),self.session,self.build,expected)

    def register(self, command):
        phone_dir = Path(command['iphone_session'])
        phone = load_session(phone_dir)
        verify_launch(phone_dir,phone)
        require(phone['physical_device'] is True and phone['mode']=='physical-results'
                and phone['reviewed_sha']==self.args.reviewed_sha, 'Expected the reviewed signed v2 iPhone session')
        require(phone.get('expected_origin')==self.phone_origin
                and phone.get('allow_lan_origin',False) is self.args.allow_lan_origin,
                'The iPhone session origin or LAN opt-in differs from the Mac offer')
        require(json.loads(phone['offer'])==self.offer, 'Registration was prepared from another offer')
        self.session,self.build = valid_uuid(phone['session']),valid_uuid(phone['provenance']['build_id'])
        event = self.event(command['phone_status'],'prepared')
        require(event['fingerprint']==digest(phone['offer']), 'Offer fingerprint was not observed on the phone')
        enrollment = event['enrollment']
        pairing = setup_pairing(self.offer,enrollment)
        with socket.create_server(('127.0.0.1',0)) as listener:
            self.port = listener.getsockname()[1]
        config = dict(profile=RESULTS_PROFILE,synthetic_only=True,root=str(self.root/'warehouse'),
                      warehouse_id=self.warehouse_id,key_ids=self.ids,consumer_principal_id=uid(),
                      relay_origin=self.mac_origin,helper=str(self.keys.helper),port=self.port,pairings=[pairing])
        self.config = MacConfig.from_mapping(config)
        MacWarehouse.initialize(self.config,self.keys)
        boundary_config = dict(warehouse_id=self.warehouse_id,db_key_id=self.ids['warehouse'],
            worker_key_id=self.ids['worker'],owner_group=self.native['owner_group'],
            db_path=str(self.config.root/'warehouse.db'),owner_helper=str(self.keys.helper),
            recipient_key_id=self.ids['recipient'],result_signing_key_id=self.ids['result_signing'])
        boundary = subprocess.run([self.native['products']['MacWorkerBoundaryProbe']],
            input=canonical(boundary_config),capture_output=True,timeout=25,env={})
        require(boundary.returncode==0 and not boundary.stderr, 'Signed worker isolation check failed')
        checks = json.loads(boundary.stdout)
        require(set(checks)=={'own_worker_key_available','owner_key_denied','database_read_denied',
                              'owner_helper_denied','launch_services_channel_denied','result_signing_key_denied'}
                and all(value is True for value in checks.values()), 'Signed worker boundary evidence incomplete')
        self.owner_file = self.root/'owner.json'
        private_json(self.owner_file,config)
        upload = os.urandom(32)
        principal = valid_uuid(enrollment['upload_principal_id'])
        upload_id = valid_uuid(enrollment['upload_key_id'])
        self.upload = dict(role='upload',warehouse_id=self.warehouse_id,device_id=pairing['device_id'],
                           pairing_epoch=self.epoch,principal_id=principal,key_id=upload_id,secret=b64(upload))
        relay = dict(profile='relay-results-synthetic',synthetic_only=True,warehouse_id=self.warehouse_id,
                     volume_id=self.args.volume_id or uid(),pairings=[pairing],credentials=[self.upload,
                         dict(role='consumer',warehouse_id=self.warehouse_id,principal_id=config['consumer_principal_id'],
                              key_id=self.ids['consumer'],secret=b64(self.keys.load('consumer',self.ids['consumer'])))])
        RelayConfig.from_mapping(relay,self.root/'queue-config-check')
        private_json(self.args.output/'relay-config.json',relay)
        with (self.args.output/'phone-upload-key.txt').open('x') as file:
            file.write(b64(upload)+'\n')
        self.relay = RelayClient(self.mac_origin,principal,upload_id,lambda:upload)
        self.phase = 'start_first'
        self.report.update(session=self.session,build_id=self.build,v2_registration_verified=True,
                           signed_worker_isolation=checks)

    def stop_owner(self):
        if self.owner is not None:
            owner,self.owner = self.owner,None
            stop(owner)
            require(owner.returncode in (0,-15), 'Mac owner stop not confirmed')
        if hasattr(self,'port'):
            require_owner_port_closed(self.port)

    def start(self, command, order):
        suffix = '_second' if order==2 else ''
        a1 = self.event(command['phone_status'],'a1_retained'+suffix)
        require(type(a1.get('pending')) is int and type(a1.get('awaiting')) is int
                and a1['pending']==a1['awaiting']==1 and a1.get('title')=='云端已收件，等待 Mac',
                'Phone A1 retained state not confirmed')
        eid,queued = queued_input(read_json(command['queued']),read_json(command['locator']),self.session,self.build,order)
        require(all(old['eid']!=eid for old in self.batches), 'Duplicate result envelope')
        self.stop_owner()
        status = self.relay.request('GET','/relay/v1/envelopes/'+eid)
        require(status.get('status')=='queued' and status.get('envelope_id')==eid
                and status.get('envelope_sha256')==queued['envelope_sha256'] and 'receipt' not in status,
                'Relay A1 does not match the phone before starting owner')
        with readonly(self.config,self.keys) as db:
            counts = tuple(db.execute('SELECT count(*) FROM '+name).fetchone()[0] for name in
                           ('rm3_batches','rm3_receipts','rm3_result_completions'))
            require(counts==(order-1,)*3, 'New batch entered Mac before A1 evidence or prior phase incomplete')
        env = {'PATH':'/usr/bin:/bin','PYTHONPATH':str(ROOT/'services/health-server')}
        self.owner = subprocess.Popen([sys.executable,'-m','health_server.mac_runtime','--config',str(self.owner_file)],
                                      cwd=self.root,env=env,stdout=subprocess.PIPE,stderr=subprocess.PIPE)

        def committed():
            value = self.relay.request('GET','/relay/v1/envelopes/'+eid)
            return value if value['status']=='committed' else None
        receipt = wait_for(committed,90)['receipt']
        evidence = wait_for(lambda:result_snapshot(self.config,self.keys,order,eid,queued,receipt),15)
        self.batches.append(dict(eid=eid,queued=queued,receipt=receipt,pre_worker=evidence))
        self.report['mac_stage_checks'][str(order)] = dict(a1_matched=True,a2=evidence)
        self.phase = 'publish_first' if order==1 else 'publish_second_stop'

    def publish(self, command, order):
        data = self.batches[-1]
        anchors = [b['pre_worker']['anchor'] for b in self.batches]
        expected = 'result_waiting' if order==1 else 'result_before_offline'
        status = read_json(command['phone_status'])
        event = current_stage(status,self.session,self.build,expected)
        a2_stage = 'a2_released' if order==1 else 'a2_released_second'
        a2 = next((e for e in status['events'] if e['stage']==a2_stage),{})
        require(type(a2.get('pending')) is int and a2['pending']==0 and a2.get('title')=='Mac 已入库'
                and canonical(a2.get('anchors'))==canonical(anchors), 'Current A2 release on the phone not confirmed')
        earlier = self.batches[0].get('proof')
        expect_phone_result(event,anchors,earlier,waiting=True)
        with readonly(self.config,self.keys) as db:
            require(db.execute('SELECT count(*) FROM rm3_result_completions').fetchone()==(order-1,),
                    'Unexpected completed jobs before worker start')
        config = dict(synthetic=True,warehouse_id=self.warehouse_id,key_id=self.ids['worker'],
                      origin='http://127.0.0.1:'+str(self.port),once=True)
        worker = subprocess.run([self.native['products']['MacSyntheticWorker'],'--synthetic-worker',json.dumps(config)],
                                cwd=self.root,env={},capture_output=True,timeout=80)
        require(worker.returncode==0 and not worker.stdout and not worker.stderr, 'Signed worker did not complete quietly')
        evidence = wait_for(lambda:result_snapshot(self.config,self.keys,order,data['eid'],data['queued'],
                                                   data['receipt'],published=True),30)
        with readonly(self.config,self.keys) as db:
            for action in ('worker.task.claim','worker.task.complete'):
                require(db.execute('SELECT count(*) FROM audit_log WHERE action=?',(action,)).fetchone()==(order,),
                        'Worker audit count does not match this phase')
        # Relay readback by the host confirms publication; only the iPhone stage proves a fresh phone read.
        path = '/relay/v1/envelopes/'+data['eid']+'/result'
        http,raw,_ = exchange(self.mac_origin+path,'GET',signed_headers('GET',path,b'',self.upload),b'')
        require(http==200 and hashlib.sha256(raw).hexdigest()==evidence['proof']['ciphertext_sha256'],
                'Relay result differs from the durable Mac publication')
        data['proof'] = evidence['proof']
        self.report['mac_stage_checks'][str(order)].update(result=evidence,worker_exit=worker.returncode,
                                                           worker_stopped=True,relay_ciphertext_matched=True)
        self.phase = 'hold_second' if order==1 else 'match_second'
        if order==2:
            self.stop_owner()
            proof = dict(protocol='oha-mac-result-offline-evidence-v1',session=self.session,build_id=self.build,
                         owner_stopped=True,worker_stopped=True,checked_at_unix_ms=time.time_ns()//1_000_000,
                         first=earlier,second=data['proof'])
            private_json(self.args.output/'offline-result.json',proof)
            self.report['offline_stop_readback'] = proof

    def match(self, command, order):
        stage = 'result_first' if order==1 else 'result_second_offline'
        event = self.event(command['phone_status'],stage)
        if order==2:
            require(type(event.get('prefetch_order')) is int and event['prefetch_order']==1,
                    'The second result was already cached before its offline refresh')
        expect_phone_result(event,
                            [b['pre_worker']['anchor'] for b in self.batches],
                            self.batches[-1]['proof'],waiting=False)
        self.report['mac_stage_checks'][str(order)]['phone_evidence_matched'] = True
        self.stop_owner()
        self.phase = 'start_second' if order==1 else 'cleanup'

    def command(self, command):
        require(command['action']==self.phase, 'Unexpected host phase')
        if self.phase=='register':
            self.register(command)
        elif self.phase in ('start_first','start_second'):
            self.start(command,1 if self.phase=='start_first' else 2)
        elif self.phase in ('publish_first','publish_second_stop'):
            self.publish(command,1 if self.phase=='publish_first' else 2)
        elif self.phase in ('hold_second','match_second'):
            self.match(command,1 if self.phase=='hold_second' else 2)


def discard_local_inputs(output):
    for name in ('offer.json','relay-config.json','phone-upload-key.txt'):
        (output/name).unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--origin',required=True)
    parser.add_argument('--allow-lan-origin',action='store_true')
    parser.add_argument('--local-relay-origin',help='LAN acceptance relay listener, http://127.0.0.1:8080')
    parser.add_argument('--native-build',type=Path,required=True)
    parser.add_argument('--output',type=Path,required=True)
    parser.add_argument('--reviewed-sha',required=True)
    parser.add_argument('--warehouse-id',type=valid_uuid,help='Warehouse UUID already assigned to the isolated relay')
    parser.add_argument('--volume-id',type=valid_uuid,help='Logical queue volume UUID, not Railway resource ID')
    args = parser.parse_args()
    if args.warehouse_id and not args.volume_id:
        parser.error('--warehouse-id requires the corresponding --volume-id')
    require_reviewed_sha(args.reviewed_sha)
    require(subprocess.check_output(['git','rev-parse','HEAD'],cwd=ROOT,text=True).strip()==args.reviewed_sha
            and not subprocess.check_output(['git','status','--porcelain'],cwd=ROOT), 'Use the clean reviewed candidate')
    args.output = args.output.resolve()
    require(not args.output.is_relative_to(ROOT), 'Keep acceptance material outside the repository')
    os.umask(0o077)
    args.output.mkdir(mode=0o700,parents=True,exist_ok=False)
    report = dict(status='INCOMPLETE', reviewed_sha=args.reviewed_sha, data_class='synthetic',
                  model_calls=0,mac_stage_checks={},physical_iphone_https='SEPARATE_PHONE_REPORT')
    try:
        with ExitStack() as scope:
            scope.callback(discard_local_inputs,args.output)
            session = MacSession(args,scope,report)
            session.prepare()
            print(json.dumps({'next':session.phase}),flush=True)
            for command in host_commands(sys.stdin):
                if command['action']=='cleanup':
                    break
                session.command(command)
                print(json.dumps({'next':session.phase}),flush=True)
            report['mac_phases_complete'] = session.phase=='cleanup'
        if report['mac_phases_complete'] and report['native_keys_deleted'] and report['temporary_files_deleted']:
            report['status'] = 'MAC_STAGES_MATCHED'
    except Exception as error:
        report.update(status='FAIL',failure=type(error).__name__)
        if isinstance(error,KeyUnavailable):
            report['keychain_osstatus'] = error.status
    finally:
        private_json(args.output/'mac-stages.json',report)
    print(json.dumps({'status':report['status']}),flush=True)
    return 0 if report['status']=='MAC_STAGES_MATCHED' else 1


if __name__=='__main__':
    raise SystemExit(main())
