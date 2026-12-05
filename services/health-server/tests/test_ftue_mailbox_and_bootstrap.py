import hashlib
import json
import os
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import plistlib
import subprocess
import sys
from threading import Thread
from contextlib import closing
from dataclasses import replace
from types import SimpleNamespace
from urllib.parse import urlsplit

import pytest

pytest.importorskip('rfc8785')
pytest.importorskip('pyhpke')
pytest.importorskip('sqlcipher3')

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from starlette.testclient import TestClient

from health_server import mac_admin, mac_bootstrap
from health_server.mac_bootstrap import LOCAL_ADMIN_PROBE_PATH, SETUP_REDIRECT, UPGRADE_PENDING
from health_server.family_schema import primary_member
from health_server.mac_api import MacAPI
from health_server.mac_config import MacConfig, MacConfigError
from health_server.mac_http import HTTPUnavailable
from health_server.mac_family_admin import (MAILBOX_PROTOCOL, activation_message, mailbox_aad,
                                            mailbox_keys, open_response)
from health_server.mac_keys import KeyUnavailable
from health_server.mac_store import DesktopTokenPublicationError, MacWarehouse
from health_server.mac_runtime_binding import BINDING_FILE, live_binding, publish_binding, publish_private
from health_server.relay_api import RelayApp
from health_server.relay_config import RelayConfig, pairing_mapping, sync_only_mapping
from health_server.relay_crypto import RELAY_ADMIN_DOMAIN, b64, canonical, unb64
from health_server.relay_queue import RelayQueue
from health_server.relay_runtime import runtime_lock

from test_fm1_family_warehouse import family, uid
from test_fm2_relay_admin import RelayEnvironment, device_response, old_results_owner
from test_fm3_personal_agent import free_port

INVITE = '/local/v2/pairings/invitations'
ENROLL = '/local/v2/pairings/enroll'
VERIFY = '/local/v2/relay/verify'
MAC_BOX = '/local/v2/pairings/mailboxes/'
RELAY_BOX = '/relay/v1/pairing-mailboxes/'
ADMIN_BOX = '/relay/v1/admin/pairing-mailboxes'


def test_swift_python_fixed_vector():
    vector=json.loads((Path(__file__).parent/'fixtures/ftue_mailbox_v1.json').read_text())
    mailbox=vector['mailbox']
    invite=vector['invite']
    secret=unb64(mailbox['mailbox_secret'],32)
    token,key=mailbox_keys(secret,mailbox['mailbox_id'])
    assert b64(token)==vector['submit_token']
    assert b64(key)==vector['aead_key']
    aad=mailbox_aad(invite,mailbox['mailbox_id'])
    assert aad.decode()==vector['aad']
    raw=canonical(vector['device_response'])
    digest=hashlib.sha256(raw).hexdigest()
    assert digest==vector['response_sha256']
    nonce=unb64(vector['nonce'],12)
    sealed=b64(nonce+ChaCha20Poly1305(key).encrypt(nonce,raw,aad))
    assert sealed==vector['sealed_response']
    assert open_response(sealed,key,aad,digest)==raw
    with pytest.raises(InvalidTag):
        open_response(sealed,key,aad+b' ',digest)
    assert vector['device_response']['invite_sha256']==hashlib.sha256(canonical(invite)).hexdigest()
    message=activation_message(invite,mailbox['mailbox_id'],digest)
    assert message.decode()==vector['activation_message']
    admin=Ed25519PrivateKey.from_private_bytes(unb64(vector['admin_seed'],32))
    assert b64(admin.public_key().public_bytes_raw())==mailbox['admin_public_key']
    assert b64(admin.sign(message))==vector['activation_signature']
    admin.public_key().verify(unb64(vector['activation_signature'],64),message)
    admin.public_key().verify(unb64(vector['cryptokit_activation_signature'],64),message)


def signed(relay,path,action,*,signer=None,request_id=None,**fields):
    obj=dict(protocol='oha-relay-admin-v1',action=action,request_id=request_id or uid(),
             warehouse_id=relay.cfg.warehouse_id,nonce=uid(),issued_at=relay.times[0],**fields)
    signer=signer or relay.secret
    proof=signer.sign(RELAY_ADMIN_DOMAIN+canonical(obj))
    return relay.relay.post(path,headers={'Content-Type':'application/json','X-OHA-Admin-Key-Id':relay.key,
                                         'X-OHA-Admin-Signature':b64(proof)},content=canonical(obj))


def phone_reply(value):
    envelope=json.loads(value['qr_payload'])
    assert set(envelope)=={'invite','mailbox','protocol'}
    assert envelope['protocol']==MAILBOX_PROTOCOL
    invite=envelope['invite']
    meta=envelope['mailbox']
    mailbox=meta['mailbox_id']
    assert value['mailbox_id']==mailbox and value['invite']==invite
    token,key=mailbox_keys(unb64(meta['mailbox_secret']),mailbox)
    response,code=device_response(invite,Ed25519PrivateKey.generate())
    raw=canonical(response)
    nonce=os.urandom(12)
    data=dict(mailbox_id=mailbox,response_sha256=hashlib.sha256(raw).hexdigest(),
              sealed_response=b64(nonce+ChaCha20Poly1305(key).encrypt(nonce,raw,mailbox_aad(invite,mailbox))))
    return envelope,dict(member_id=invite['member_id'],device_response=response,confirmation_code=code),data,{'X-OHA-Mailbox-Token':b64(token)}


@pytest.mark.parametrize('settle_by',('immediate','retry','cycle'))
def test_mac_local_api_mailbox_and_activation(family,tmp_path,monkeypatch,settle_by):
    warehouse,app,local,admin,read,times=family
    relay=RelayEnvironment(warehouse,tmp_path/'relay',times,monkeypatch)
    flags=dict(drop_enroll=False,drop_complete=False)
    def exchange(url,method,headers,body,**options):
        path=urlsplit(url).path
        if path==ADMIN_BOX+'/complete' and flags['drop_complete']:
            raise HTTPUnavailable()
        if path=='/relay/v1/admin/pairings' and flags['drop_enroll']:
            raise HTTPUnavailable()
        return relay.exchange(url,method,headers,body)
    monkeypatch.setattr('health_server.mac_relay.exchange',exchange)
    with warehouse.read_snapshot() as db:
        owner=primary_member(db)
    assert local.post(VERIFY,headers=read,json={}).status_code==401
    assert local.post(VERIFY,headers=admin,json={}).json()|{'detail':None}==dict(
        reachable=True,authenticated=True,mailbox_supported=True,warehouse_id=warehouse.config.warehouse_id,detail=None)
    created=local.post(INVITE,headers=admin,json=dict(member_id=owner,device_display_name='Phone'))
    assert created.status_code==201
    envelope,enroll,data,token=phone_reply(created.json())
    mailbox=data['mailbox_id']
    assert local.get(MAC_BOX+mailbox,headers=read).status_code==401
    assert local.get(MAC_BOX+mailbox+'?token=invalid',headers=admin).status_code==400
    assert local.get(MAC_BOX+mailbox,headers=admin).json()['status']=='waiting_device'
    before=relay.relay.post(RELAY_BOX+'poll',headers=token,json=dict(mailbox_id=mailbox))
    assert before.json()['activation'] is None
    assert relay.relay.post(RELAY_BOX+'respond',json=data).status_code==401
    for _ in range(2):
        assert relay.relay.post(RELAY_BOX+'respond',headers=token,json=data).json()=={'status':'responded'}
    differing=data|dict(sealed_response=b64(bytes(29)))
    assert relay.relay.post(RELAY_BOX+'respond',headers=token,json=differing).status_code==409
    result=local.get(MAC_BOX+mailbox,headers=admin)
    assert result.status_code==200 and result.json()['status']=='responded'
    assert result.json()['device_response']==enroll['device_response']
    assert result.json()['confirmation_code']==enroll['confirmation_code']
    with relay.queue.transaction() as db:
        assert db.execute('SELECT COUNT(*) FROM admin_requests').fetchone()[0]==1

    flags.update(drop_complete=True,drop_enroll=settle_by!='immediate')
    result=local.post(ENROLL,headers=admin,json=enroll|dict(mailbox_id=mailbox))
    if settle_by!='immediate':
        assert result.status_code==202 and result.json()['status']=='pending'
        flags['drop_enroll']=False
        if settle_by=='retry':
            device=enroll['device_response']['device_id']
            epoch=enroll['device_response']['pairing_epoch']
            result=local.post('/local/v2/pairings/'+device+'/retry',headers=admin,json=dict(pairing_epoch=epoch))
            assert result.status_code==200 and result.json()['status']=='active'
        else:
            app.family_admin.cycle()
    else:
        assert result.status_code==200 and result.json()['status']=='active'
    assert relay.relay.post(RELAY_BOX+'poll',headers=token,json=dict(mailbox_id=mailbox)).json()['activation'] is None
    flags['drop_complete']=False
    assert local.get(MAC_BOX+mailbox,headers=admin).json()['status']=='completed'
    proof=relay.relay.post(RELAY_BOX+'poll',headers=token,json=dict(mailbox_id=mailbox)).json()['activation']
    assert proof['response_sha256']==data['response_sha256']
    assert proof['admin_key_id']==envelope['mailbox']['admin_key_id']
    relay.secret.public_key().verify(unb64(proof['activation_signature'],64),
                                    activation_message(envelope['invite'],mailbox,data['response_sha256']))
    remote=signed(relay,ADMIN_BOX+'/read','read_mailbox',mailbox_id=mailbox)
    assert remote.json()['sealed_response'] is None
    assert relay.relay.post(RELAY_BOX+'respond',headers=token,json=differing).status_code==200
    assert signed(relay,ADMIN_BOX+'/complete','complete_mailbox',mailbox_id=mailbox,**proof).status_code==200
    assert signed(relay,ADMIN_BOX+'/complete','complete_mailbox',mailbox_id=mailbox,
                  **(proof|dict(device_id=uid()))).status_code==409
    times[0]+=600
    assert local.get(MAC_BOX+mailbox,headers=admin).status_code==404
    assert relay.relay.post(RELAY_BOX+'poll',headers=token,json=dict(mailbox_id=mailbox)).status_code==404
    relay.queue.sweep()
    with relay.queue.transaction() as db:
        assert db.execute('SELECT COUNT(*) FROM pairing_mailboxes').fetchone()[0]==0


@pytest.mark.parametrize('revoked',(False,True))
@pytest.mark.parametrize('failure',('network','snapshot','signing'))
def test_daemon_retries_mailbox_completion_after_active_enroll(family,tmp_path,monkeypatch,revoked,failure):
    warehouse,app,local,admin,_,times=family
    relay=RelayEnvironment(warehouse,tmp_path/'relay',times,monkeypatch)
    attempts=[]
    reads_until_failure=0
    signing_failed=False
    snapshot=warehouse.read_snapshot
    sign_admin=warehouse.keys.sign_admin
    def read_snapshot():
        nonlocal reads_until_failure
        if reads_until_failure:
            reads_until_failure-=1
            if reads_until_failure==0:
                raise KeyUnavailable()
        return snapshot()
    def sign_activation(key,message):
        nonlocal signing_failed
        if failure=='signing' and not signing_failed and message.startswith(b'OHA-FAMILY-ACTIVATE-v1\n'):
            signing_failed=True
            raise KeyUnavailable()
        return sign_admin(key,message)
    def exchange(url,method,headers,body,**options):
        nonlocal reads_until_failure
        path=urlsplit(url).path
        if path==ADMIN_BOX+'/complete':
            attempts.append(json.loads(body))
            if failure=='network' and len(attempts)==1:
                raise HTTPUnavailable()
        result=relay.exchange(url,method,headers,body)
        if failure=='snapshot' and path=='/relay/v1/admin/pairings' and result[0] in (200,201):
            # Let operation_result read the active enrollment before the activation snapshot fails.
            reads_until_failure=2
        return result
    monkeypatch.setattr(warehouse,'read_snapshot',read_snapshot)
    monkeypatch.setattr(warehouse.keys,'sign_admin',sign_activation)
    monkeypatch.setattr('health_server.mac_relay.exchange',exchange)
    with warehouse.read_snapshot() as db:
        owner=primary_member(db)
    created=local.post(INVITE,headers=admin,json=dict(member_id=owner,device_display_name='Phone'))
    assert created.status_code==201
    envelope,enroll,data,token=phone_reply(created.json())
    mailbox=data['mailbox_id']
    assert relay.relay.post(RELAY_BOX+'respond',headers=token,json=data).status_code==200
    result=local.post(ENROLL,headers=admin,json=enroll|dict(mailbox_id=mailbox))
    assert result.status_code==200 and result.json()['status']=='active'
    first_attempts=int(failure=='network')
    assert len(attempts)==first_attempts
    assert signing_failed==(failure=='signing')
    if failure=='snapshot':
        assert reads_until_failure==0 and app.family_admin.mailboxes[mailbox].completion is None
    with warehouse.read_snapshot() as db:
        assert db.execute("SELECT state FROM rm3_admin_ops WHERE action='enroll'").fetchone()==('done',)
    if revoked:
        response=local.post('/local/v2/pairings/'+result.json()['device_id']+'/revoke',headers=admin,
                            json=dict(pairing_epoch=result.json()['pairing_epoch']))
        assert response.status_code==200 and response.json()['status']=='revoked'

    app.family_admin.cycle()
    poll=relay.relay.post(RELAY_BOX+'poll',headers=token,json=dict(mailbox_id=mailbox))
    assert poll.status_code==200
    if revoked:
        assert len(attempts)==first_attempts
        assert poll.json()['status']=='responded' and poll.json()['activation'] is None
        return
    assert poll.json()['status']=='completed'
    proof=poll.json()['activation']
    assert proof['response_sha256']==data['response_sha256']
    assert proof['admin_key_id']==envelope['mailbox']['admin_key_id']
    relay.secret.public_key().verify(unb64(proof['activation_signature'],64),
                                    activation_message(envelope['invite'],mailbox,data['response_sha256']))
    app.family_admin.cycle()
    assert len(attempts)==first_attempts+1
    if failure=='network':
        assert attempts[0]['request_id']==attempts[1]['request_id']


def test_offline_fallback_and_invalid_cipher(family,tmp_path,monkeypatch):
    warehouse,_,local,admin,_,times=family
    relay=RelayEnvironment(warehouse,tmp_path/'relay',times,monkeypatch)
    monkeypatch.setattr('health_server.mac_relay.exchange',lambda url,method,headers,body,**kw:
                        relay.exchange(url,method,headers,body))
    with warehouse.read_snapshot() as db:
        payload=dict(member_id=primary_member(db),device_display_name='Phone')
    old=local.post(ENROLL,headers=admin,json=payload)
    assert old.status_code==201 and set(old.json())=={'invite'}
    relay.reject_admin=404
    result=local.post(INVITE,headers=admin,json=payload).json()
    assert result['mailbox_id'] is None
    assert result['qr_payload']==canonical(result['invite']).decode()
    verify=local.post(VERIFY,headers=admin,json={}).json()
    assert verify['reachable'] and not verify['authenticated'] and not verify['mailbox_supported']
    relay.reject_admin=401
    verify=local.post(VERIFY,headers=admin,json={}).json()
    assert verify['reachable'] and not verify['authenticated']
    relay.offline=True
    assert not local.post(VERIFY,headers=admin,json={}).json()['reachable']
    assert local.post(INVITE,headers=admin,json=payload).json()['mailbox_id'] is None
    relay.offline=False
    relay.reject_admin=None
    _,_,data,token=phone_reply(local.post(INVITE,headers=admin,json=payload).json())
    data['sealed_response']=b64(bytes(29))
    assert relay.relay.post(RELAY_BOX+'respond',headers=token,json=data).status_code==200
    for _ in range(2):
        assert local.get(MAC_BOX+data['mailbox_id'],headers=admin).status_code==409

    envelope,enroll,data,token=phone_reply(local.post(INVITE,headers=admin,json=payload).json())
    corrupted=canonical(enroll['device_response']|dict(proof=b64(bytes(64))))
    mailbox=data['mailbox_id']
    _,key=mailbox_keys(unb64(envelope['mailbox']['mailbox_secret'],32),mailbox)
    nonce=os.urandom(12)
    data.update(response_sha256=hashlib.sha256(corrupted).hexdigest(),
                sealed_response=b64(nonce+ChaCha20Poly1305(key).encrypt(nonce,corrupted,mailbox_aad(envelope['invite'],mailbox))))
    assert relay.relay.post(RELAY_BOX+'respond',headers=token,json=data).status_code==200
    assert local.get(MAC_BOX+mailbox,headers=admin).status_code==409


def test_family_schema_capacity_replay_and_http_boundaries(family,tmp_path,monkeypatch):
    warehouse,_,_,_,_,times=family
    relay=RelayEnvironment(warehouse,tmp_path/'relay',times,monkeypatch)
    with relay.queue.transaction() as db:
        db.execute('DROP TABLE pairing_mailboxes')
        db.execute('DROP TABLE admin_revoked_epochs')
    relay.restart()
    relay.restart()
    path='/relay/v1/admin/status'
    assert signed(relay,path,'status').json()['mailbox_supported'] is True
    assert signed(relay,path,'status',signer=Ed25519PrivateKey.generate()).status_code==401
    with relay.queue.transaction() as db:
        assert db.execute('SELECT COUNT(*) FROM admin_requests').fetchone()[0]==0
        assert db.execute('SELECT COUNT(*) FROM nonces').fetchone()[0]==0
    token=b64(bytes(range(32)))
    digest=hashlib.sha256(unb64(token)).hexdigest()
    args=dict(mailbox_id=uid(),expires_at=times[0]+660,submit_token_sha256=digest)
    rid=uid()
    assert signed(relay,ADMIN_BOX,'create_mailbox',request_id=rid,**args).status_code==200
    assert signed(relay,ADMIN_BOX,'create_mailbox',request_id=rid,**args).status_code==200
    assert signed(relay,ADMIN_BOX,'create_mailbox',request_id=rid,**(args|dict(mailbox_id=uid()))).status_code==409
    assert signed(relay,ADMIN_BOX,'create_mailbox',**(args|dict(expires_at=times[0]+661))).status_code==400
    for _ in range(15):
        assert signed(relay,ADMIN_BOX,'create_mailbox',**(args|dict(mailbox_id=uid()))).status_code==200
    assert signed(relay,ADMIN_BOX,'create_mailbox',**(args|dict(mailbox_id=uid()))).status_code==429

    poll=RELAY_BOX+'poll'
    huge=relay.relay.post(poll,headers={'Content-Type':'application/json'},content=b'x'*4097)
    assert huge.status_code==413 and huge.headers['Cache-Control']=='no-store'
    assert relay.relay.get(poll).status_code==405
    assert relay.relay.post(poll+'?x=1',json={}).status_code==404
    for _ in range(30):
        assert relay.relay.post(RELAY_BOX+'respond',json={}).status_code==400
    assert relay.relay.post(RELAY_BOX+'respond',json={}).status_code==429
    for _ in range(60):
        response=relay.relay.post(poll,headers={'X-OHA-Mailbox-Token':token},json=dict(mailbox_id=args['mailbox_id']))
        assert response.status_code==200 and response.headers['Cache-Control']=='no-store'
    assert relay.relay.post(poll,json={}).status_code==429
    with closing(TestClient(RelayApp(SimpleNamespace(config=replace(relay.cfg,synthetic_only=True))))) as nonfamily:
        for route in (path,ADMIN_BOX,ADMIN_BOX+'/read',ADMIN_BOX+'/complete',poll,RELAY_BOX+'respond'):
            assert nonfamily.post(route,json={}).status_code==404
    times[0]+=660
    assert signed(relay,ADMIN_BOX,'create_mailbox',**(args|dict(mailbox_id=uid(),expires_at=times[0]+600))).status_code==200
    with relay.queue.transaction() as db:
        assert db.execute('SELECT COUNT(*) FROM pairing_mailboxes').fetchone()[0]==1


class LoopbackHandler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.requests.append((self.path, 'Authorization' in self.headers))
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'ok')

    def log_message(self, *_):
        pass


def test_bootstrap_recovery_cli_and_launchd(tmp_path,monkeypatch):
    setup=tmp_path/'setup'
    setup.mkdir(mode=0o755)
    root=tmp_path/'warehouse'
    root.mkdir(mode=0o700)
    key_dir=tmp_path/'keys'
    args=(setup,root,'https://relay.example.test')
    options=dict(owner_name='机主',key_provider_name='file',key_directory=key_dir)
    initialize=MacWarehouse.initialize
    def interrupt(config,keys):
        (config.root/'.initializing').touch()
        raise OSError('controlled setup interruption')
    monkeypatch.setattr(MacWarehouse,'initialize',interrupt)
    with pytest.raises(OSError):
        mac_bootstrap.bootstrap(*args,**options)
    assert not list(root.iterdir())
    assert len(list(key_dir.glob('*.key')))==5
    monkeypatch.setattr(MacWarehouse,'initialize',initialize)
    commands=[]
    def runner(command,**kwargs):
        commands.append(command)
        return SimpleNamespace(returncode={'bootout':3,'print':113}.get(command[1],0))
    agents=tmp_path/'agents'
    probes=[]
    def status(config,binding,path,token,timeout):
        origin='http://127.0.0.1:18789'
        owner=MacConfig.read(setup/'mac-owner.json')
        assert (config.root,config.port,config.warehouse_id)==(owner.root,owner.port,owner.warehouse_id)
        probes.append(path)
        credential={'/local/v2/status':'desktop-read.json', LOCAL_ADMIN_PROBE_PATH:'desktop-admin.json'}[path]
        assert token==json.loads((setup/credential).read_bytes())['token']
        keys=mac_bootstrap.key_provider(owner)
        with closing(keys), closing(TestClient(MacAPI(MacWarehouse(owner,keys),None),
                                               base_url=origin,client=('127.0.0.1',12345))) as client:
            response=client.get(path,headers={'Authorization':'Bearer '+token})
        return response.status_code,response.content
    monkeypatch.setattr(mac_bootstrap,'_bound_status',status)
    monkeypatch.setattr(mac_bootstrap,'live_binding',lambda _: (1,2))
    result=mac_bootstrap.bootstrap(*args,**options,install_launchd=True,launch_agents_dir=agents,
        runner=runner)
    assert result['service_started'] is True
    assert probes==['/local/v2/status',LOCAL_ADMIN_PROBE_PATH]
    plist=agents/(mac_bootstrap.LABEL+'.plist')
    service=plistlib.loads(plist.read_bytes())
    assert service['ProgramArguments']==[sys.executable,'-m','health_server.mac_runtime','--config',str(setup/'mac-owner.json')]
    assert service['EnvironmentVariables']=={'PYTHONPATH':str(Path(__file__).resolve().parents[1])}
    assert service['KeepAlive'] is service['RunAtLoad'] is True
    assert [command[1] for command in commands]==['print','bootout','print','bootstrap','kickstart']
    assert commands[-1]==['/bin/launchctl','kickstart','-p',f'gui/{os.getuid()}/{mac_bootstrap.LABEL}']
    assert plist.stat().st_mode&0o777==0o600
    paths=[setup/name for name in ('mac-owner.json','desktop-read.json','desktop-admin.json',
                                   'relay-family-config.json','bootstrap-state.json')]
    original={path:path.read_bytes() for path in paths}
    env=os.environ|dict(PYTHONPATH=str(Path(__file__).resolve().parents[1]))
    cli=subprocess.check_output([sys.executable,'-m','health_server.mac_admin','bootstrap',
        '--setup-dir',str(setup),'--warehouse-dir',str(root),'--relay-origin',args[2],
        '--key-provider','file','--key-directory',str(key_dir),'--owner-name','机主'],env=env)
    assert json.loads(cli)==result|dict(service_started=False)
    for path in paths:
        assert path.stat().st_mode&0o777==0o600 and path.read_bytes()==original[path]
    config=MacConfig.read(result['config_path'])
    assert len(set(config.key_ids.values()))==5
    keys=mac_bootstrap.key_provider(config)
    warehouse=MacWarehouse(config,keys)
    with warehouse.read_snapshot() as db:
        assert db.execute('SELECT display_name FROM family_members WHERE member_id=?',(primary_member(db),)).fetchone()==('机主',)
    relay=RelayConfig.from_mapping(json.loads(Path(result['relay_config_path']).read_bytes()),tmp_path/'relay')
    RelayQueue.initialize(relay)
    assert relay.family and RelayQueue(relay).config.warehouse_id==config.warehouse_id
    assert b64(relay.credentials[0].secret).encode() not in cli
    with pytest.raises(ValueError):
        mac_bootstrap.bootstrap(setup,root,'https://other.example.test',**options)


@pytest.mark.parametrize('bootout_code',(0,3))
@pytest.mark.parametrize('loaded_checks',(0,2))
def test_launchd_unload_waits_until_target_disappears(monkeypatch,bootout_code,loaded_checks):
    commands=[]
    sleeps=[]
    checks=iter([0]*loaded_checks+[113])
    def runner(command,**kwargs):
        commands.append(command[1:])
        return SimpleNamespace(returncode=bootout_code if command[1]=='bootout' else next(checks))
    monkeypatch.setattr(mac_bootstrap.time,'sleep',sleeps.append)
    mac_bootstrap._unload(runner,'gui/501/owner')
    assert commands==[['bootout','gui/501/owner']]+[['print','gui/501/owner']]*(loaded_checks+1)
    assert sleeps==[0.05]*loaded_checks


def test_launchd_unload_rejects_target_that_stays_loaded(monkeypatch):
    now=[0]
    def sleep(seconds):
        now[0]+=seconds
    monkeypatch.setattr(mac_bootstrap,'time',SimpleNamespace(monotonic=lambda:now[0],sleep=sleep))
    commands=[]
    def runner(command,**kwargs):
        commands.append(command[1])
        return SimpleNamespace(returncode=0)
    with pytest.raises(MacConfigError,match='could not unload'):
        mac_bootstrap._unload(runner,'gui/501/owner')
    assert 8<=now[0]<8.1
    assert commands[0]=='bootout' and set(commands[1:])=={'print'}


@pytest.mark.parametrize('exit_delay',(3,7.5))
def test_launchd_unload_allows_slow_owner_exit(monkeypatch,exit_delay):
    now=[0]
    def sleep(seconds):
        now[0]+=seconds
    monkeypatch.setattr(mac_bootstrap,'time',SimpleNamespace(monotonic=lambda:now[0],sleep=sleep))
    def runner(command,**kwargs):
        return SimpleNamespace(returncode=113 if command[1]=='print' and now[0]>=exit_delay else 0)
    mac_bootstrap._unload(runner,'gui/501/owner')
    assert exit_delay<=now[0]<exit_delay+0.1


@pytest.mark.parametrize('command_cost,error',((7.98,MacConfigError),(7.9,subprocess.TimeoutExpired)))
def test_launchd_unload_bounds_slow_print_commands(monkeypatch,command_cost,error):
    now=[0]
    timeouts=[]
    sleeps=[]
    def sleep(seconds):
        assert 0<seconds<=8-now[0]
        sleeps.append(seconds)
        now[0]+=seconds
    monkeypatch.setattr(mac_bootstrap,'time',SimpleNamespace(monotonic=lambda:now[0],sleep=sleep))
    def runner(command,**kwargs):
        if command[1]=='bootout':
            assert kwargs['timeout']==8
            return SimpleNamespace(returncode=0)
        assert now[0]<8
        timeout=kwargs['timeout']
        assert timeout==pytest.approx(8-now[0])
        timeouts.append(timeout)
        now[0]+=min(command_cost,timeout)
        if command_cost>timeout:
            raise subprocess.TimeoutExpired(command,timeout)
        return SimpleNamespace(returncode=0)
    with pytest.raises(error):
        mac_bootstrap._unload(runner,'gui/501/owner')
    assert now[0]==pytest.approx(8)
    assert sleeps==pytest.approx([min(0.05,8-command_cost)])
    assert len(timeouts)==(1 if error is MacConfigError else 2)


@pytest.mark.parametrize('bootout_code',(0,3,77))
@pytest.mark.parametrize('print_code',(1,5,77))
def test_launchd_unload_rejects_query_errors(monkeypatch,bootout_code,print_code):
    def runner(command,**kwargs):
        return SimpleNamespace(returncode=bootout_code if command[1]=='bootout' else print_code)
    monkeypatch.setattr(mac_bootstrap.time,'sleep',lambda _:pytest.fail('query failure must not be retried'))
    with pytest.raises(MacConfigError,match='could not unload'):
        mac_bootstrap._unload(runner,'gui/501/owner')


@pytest.mark.parametrize('reusable_after,terminal_code',((0,0),(0.7,0),(1.5,0),(None,5),(0,77),(1.5,77)))
def test_launchd_install_retries_only_transient_bootstrap_failure(tmp_path,monkeypatch,reusable_after,terminal_code):
    setup=tmp_path/'setup'
    agents=tmp_path/'agents'
    setup.mkdir()
    agents.mkdir()
    plist=agents/(mac_bootstrap.LABEL+'.plist')
    plist.write_bytes(plistlib.dumps(dict(Label=mac_bootstrap.LABEL,
        ProgramArguments=[sys.executable,'-m','health_server.mac_runtime','--config',str(setup/'mac-owner.json')])))
    commands=[]
    sleeps=[]
    checks=iter((0,0,113))
    now=[0]
    attempts=[]
    def sleep(seconds):
        sleeps.append(seconds)
        now[0]+=seconds
    monkeypatch.setattr(mac_bootstrap,'time',SimpleNamespace(monotonic=lambda:now[0],sleep=sleep))
    def runner(command,**kwargs):
        commands.append(command[1:])
        action=command[1]
        code=0
        if action=='print':
            code=next(checks)
        elif action=='bootstrap':
            attempts.append(now[0])
            code=5 if reusable_after is None or now[0]-attempts[0]<reusable_after else terminal_code
        return SimpleNamespace(returncode=code)
    probes=[]
    monkeypatch.setattr(mac_bootstrap,'_wait_for_status',lambda *args:probes.append(args) or True)
    arguments=(setup,SimpleNamespace(),None,None,agents,runner,None)
    if terminal_code:
        with pytest.raises(MacConfigError,match='could not register'):
            mac_bootstrap._install(*arguments)
        assert not probes and all(command[0]!='kickstart' for command in commands)
    else:
        assert mac_bootstrap._install(*arguments)
        assert len(probes)==1
        assert commands[-1]==['kickstart','-p',f'gui/{os.getuid()}/{mac_bootstrap.LABEL}']
    assert [command[0] for command in commands[:4]]==['bootout','print','print','print']
    assert sleeps[:2]==[0.05,0.05]
    assert all(0<delay<=0.5 for delay in sleeps[2:])
    assert sum(sleeps[2:])<=3.01
    if reusable_after is None:
        assert sum(sleeps[2:])==pytest.approx(3)
        assert attempts[-1]-attempts[0]<3
    elif reusable_after==0:
        assert len(attempts)==1 and sleeps==[0.05,0.05]
    else:
        assert reusable_after<=attempts[-1]-attempts[0]<=reusable_after+0.5


@pytest.mark.parametrize('command_cost,error',((1,subprocess.TimeoutExpired),(2.98,MacConfigError),
                                            (4,subprocess.TimeoutExpired)))
def test_launchd_install_bounds_slow_bootstrap_commands(tmp_path,monkeypatch,command_cost,error):
    now=[0]
    timeouts=[]
    def sleep(seconds):
        assert 0<seconds<=3-now[0]
        now[0]+=seconds
    monkeypatch.setattr(mac_bootstrap,'time',SimpleNamespace(monotonic=lambda:now[0],sleep=sleep))
    def runner(command,**kwargs):
        action=command[1]
        if action!='bootstrap':
            return SimpleNamespace(returncode=113 if action=='print' else 3)
        assert now[0]<3
        timeout=kwargs['timeout']
        assert timeout==pytest.approx(3-now[0])
        timeouts.append(timeout)
        now[0]+=min(command_cost,timeout)
        if command_cost>timeout:
            raise subprocess.TimeoutExpired(command,timeout)
        return SimpleNamespace(returncode=5)
    monkeypatch.setattr(mac_bootstrap,'_wait_for_status',lambda *args:pytest.fail('must not confirm readiness'))
    with pytest.raises(error):
        mac_bootstrap._install(tmp_path/'setup',SimpleNamespace(),None,None,tmp_path/'agents',runner,None)
    assert now[0]==pytest.approx(3)
    assert timeouts[0]==3
    if command_cost==1:
        assert 0<timeouts[-1]<1
    else:
        assert len(timeouts)==1


def test_launchd_rollback_keeps_plist_when_unload_cannot_be_confirmed(tmp_path,monkeypatch):
    setup=tmp_path/'setup'
    agents=tmp_path/'agents'
    loaded=False
    def runner(command,**kwargs):
        nonlocal loaded
        action=command[1]
        if action=='print':
            return SimpleNamespace(returncode=77 if loaded else 113)
        if action=='bootout':
            return SimpleNamespace(returncode=77 if loaded else 3)
        if action=='bootstrap':
            loaded=True
        return SimpleNamespace(returncode=0)
    monkeypatch.setattr(mac_bootstrap,'_wait_for_status',lambda *args:False)
    with pytest.raises(MacConfigError,match='could not unload'):
        mac_bootstrap._install(setup,SimpleNamespace(),None,None,agents,runner,None,allow_retry=True)
    assert loaded and (agents/(mac_bootstrap.LABEL+'.plist')).exists()


@pytest.mark.parametrize('action',('bootout','print','bootstrap','kickstart'))
def test_launchd_install_does_not_hide_command_timeouts(tmp_path,monkeypatch,action):
    setup=tmp_path/'setup'
    agents=tmp_path/'agents'
    agents.mkdir()
    (agents/(mac_bootstrap.LABEL+'.plist')).write_bytes(plistlib.dumps(dict(Label=mac_bootstrap.LABEL,
        ProgramArguments=[sys.executable,'-m','health_server.mac_runtime','--config',str(setup/'mac-owner.json')])))
    def runner(command,**kwargs):
        assert 0<kwargs['timeout']<=(3 if command[1]=='bootstrap' else 8)
        if command[1] in ('bootout','kickstart'):
            assert kwargs['timeout']==8
        if command[1]==action:
            raise subprocess.TimeoutExpired(command,kwargs['timeout'])
        return SimpleNamespace(returncode=113 if command[1]=='print' else 0)
    monkeypatch.setattr(mac_bootstrap,'_wait_for_status',lambda *args:pytest.fail('must not confirm readiness'))
    with pytest.raises(subprocess.TimeoutExpired):
        mac_bootstrap._install(setup,SimpleNamespace(),None,None,agents,runner,None)


def test_launchd_install_preserves_another_setups_agent(tmp_path):
    agents=tmp_path/'agents'
    agents.mkdir()
    plist=agents/(mac_bootstrap.LABEL+'.plist')
    original=plistlib.dumps(dict(Label=mac_bootstrap.LABEL,
        ProgramArguments=[sys.executable,'-m','health_server.mac_runtime','--config',str(tmp_path/'other-owner.json')]))
    plist.write_bytes(original)
    def runner(*args,**kwargs):
        pytest.fail('must not change another setup\'s service')
    with pytest.raises(MacConfigError,match='belongs to another setup'):
        mac_bootstrap._install(tmp_path/'setup',SimpleNamespace(),None,None,agents,runner,None)
    assert plist.read_bytes()==original


def test_runtime_binding_requires_active_private_proof(tmp_path):
    root=tmp_path/'warehouse'
    root.mkdir(mode=0o700)
    (root/'.runtime.lock').touch(mode=0o600)
    config=SimpleNamespace(root=root,warehouse_id=uid(),port=18889)
    proof=root/BINDING_FILE
    publish_private(proof,canonical(dict(warehouse_id=config.warehouse_id,port=config.port,pid=os.getpid())))
    assert live_binding(config) is None
    with runtime_lock(root):
        assert live_binding(config) is None
        with publish_binding(config):
            assert live_binding(config)
            assert live_binding(SimpleNamespace(**(vars(config)|dict(port=18890)))) is None
            assert live_binding(SimpleNamespace(**(vars(config)|dict(warehouse_id=uid())))) is None
            proof.chmod(0o644)
            assert live_binding(config) is None
            proof.chmod(0o600)
            renamed=proof.with_suffix('.old')
            proof.rename(renamed)
            proof.symlink_to(renamed)
            assert live_binding(config) is None
    assert not proof.exists() and not proof.is_symlink()


@pytest.mark.skipif(os.geteuid()==0,reason='owner runtime requires a non-root user')
def test_launchd_port_conflict_withholds_credentials_and_allows_retry(tmp_path):
    setup,root,key_dir,agents=(tmp_path/name for name in ('setup','warehouse','keys','agents'))
    plist=agents/(mac_bootstrap.LABEL+'.plist')
    paths=[setup/'desktop-read.json',setup/'desktop-admin.json']
    job=None
    registration=None
    started=[]
    kicked=[]

    def stop():
        nonlocal job,registration
        registration=None
        if job is not None:
            if job.poll() is None:
                job.terminate()
            job.wait(timeout=10)
            job=None

    def runner(command,**kwargs):
        nonlocal job,registration
        action=command[1]
        if action=='print':
            return SimpleNamespace(returncode=113 if registration is None else 0)
        if action=='bootout':
            stop()
        elif action=='bootstrap':
            registration=plistlib.loads(plist.read_bytes())
            assert registration['RunAtLoad'] is True
            job=subprocess.Popen(registration['ProgramArguments'],env=registration['EnvironmentVariables'],
                                 stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            started.append(job)
        elif action=='kickstart':
            assert command[2]=='-p' and job is started[-1]
            kicked.append(job)
        else:
            pytest.fail(f'unexpected launchctl command {action}')
        return SimpleNamespace(returncode=0)

    args=(setup,root,'https://relay.example.test')
    options=dict(key_provider_name='file',key_directory=key_dir,install_launchd=True,launch_agents_dir=agents,runner=runner)
    with ThreadingHTTPServer(('127.0.0.1',0),LoopbackHandler) as unrelated:
        unrelated.requests=[]
        thread=Thread(target=unrelated.serve_forever)
        thread.start()
        try:
            first=mac_bootstrap.bootstrap(*args,port=unrelated.server_port,**options)
            assert not first['service_started']
            assert unrelated.requests==[]
            assert not plist.exists() and job is None and not (root/BINDING_FILE).exists()
            initial=[json.loads(path.read_bytes()) for path in paths]
            keys={file.name:file.read_bytes() for file in key_dir.glob('*.key')}
            state_path=setup/'bootstrap-state.json'
            state=json.loads(state_path.read_bytes())
            assert state['launch_confirmed'] is False

            new_port=free_port()
            second=mac_bootstrap.bootstrap(*args,port=new_port,**options)
            assert second['service_started'] and second['origin']==f'http://127.0.0.1:{new_port}'
            assert started==kicked and len(started)==2 and job.poll() is None
            config=MacConfig.read(second['config_path'])
            assert first['warehouse_id']==second['warehouse_id']==config.warehouse_id
            assert len(keys)==5 and {file.name:file.read_bytes() for file in key_dir.glob('*.key')}==keys
            assert config.port==new_port and config.key_ids==state['owner']['key_ids']
            assert json.loads(state_path.read_bytes())==state|dict(owner=state['owner']|dict(port=new_port),launch_confirmed=True)
            assert live_binding(config)
            for path,old in zip(paths,initial):
                current=json.loads(path.read_bytes())
                assert current['origin']==second['origin']
                assert current['token']!=old['token']
                assert path.stat().st_mode&0o7777==0o600
            with pytest.raises(MacConfigError,match='completed bootstrap'):
                mac_bootstrap.bootstrap(*args,port=unrelated.server_port,**options)
            assert unrelated.requests==[]
        finally:
            stop()
            unrelated.shutdown()
            thread.join(timeout=5)
    assert not (root/BINDING_FILE).exists()
    assert mac_bootstrap.bootstrap(*args,key_provider_name='file',key_directory=key_dir)['origin']==second['origin']


@pytest.mark.parametrize('published',(False,True))
def test_bootstrap_recovers_from_interrupted_file_key_publication(tmp_path,published):
    setup,root,key_dir=(tmp_path/name for name in ('setup','warehouse','keys'))
    args=(setup,root,'https://relay.example.test')
    options=dict(key_provider_name='file',key_directory=key_dir)
    # Exit without running finally, either before publication or with two links to the key.
    interrupt="""
import os
from pathlib import Path
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import sys
from threading import Thread
from health_server import mac_bootstrap, mac_keys

link = os.link
def interrupted_link(*args, **kwargs):
    if sys.argv[4] == 'True':
        link(*args, **kwargs)
    os._exit(73)
mac_keys.os.link = interrupted_link
setup, root, keys = map(Path, sys.argv[1:4])
mac_bootstrap.bootstrap(setup, root, 'https://relay.example.test',
                        key_provider_name='file', key_directory=keys)
"""
    env=os.environ|dict(PYTHONPATH=str(Path(__file__).resolve().parents[1]))
    child=subprocess.run([sys.executable,'-c',interrupt,str(setup),str(root),str(key_dir),str(published)],env=env)
    assert child.returncode==73 and not root.exists()
    state=json.loads((setup/'bootstrap-state.json').read_bytes())
    key_ids=state['owner']['key_ids']
    key_path=key_dir/f"warehouse-{key_ids['warehouse']}.key"
    assert key_path.exists() is published
    (staged,)=key_dir.glob('.stage-warehouse-*')
    assert staged.stat().st_mode&0o777==0o600 and staged.stat().st_size==32
    if published:
        assert key_path.stat().st_nlink==2
    original=staged.read_bytes()
    partial_stage=key_dir/f'.stage-recipient-{uid()}'
    partial_stage.touch(mode=0o600)
    legacy_partial=key_dir/f"recipient-{key_ids['recipient']}.key"
    legacy_partial.touch(mode=0o600)
    result=mac_bootstrap.bootstrap(*args,**options)
    config=MacConfig.read(result['config_path'])
    assert config.key_ids==key_ids
    assert (root/'warehouse.db').is_file()
    assert not list(key_dir.glob('.stage-*'))
    assert len(legacy_partial.read_bytes())==32
    assert key_path.stat().st_nlink==1
    if published:
        assert key_path.read_bytes()==original

    # A published inode can safely lose its leftover staging link even after initialization.
    original=key_path.read_bytes()
    os.link(key_path,staged)
    assert mac_bootstrap.bootstrap(*args,**options)==result
    assert not staged.exists() and key_path.read_bytes()==original

    key_path.write_bytes(b'')
    with pytest.raises(KeyUnavailable):
        mac_bootstrap.bootstrap(*args,**options)
    assert key_path.stat().st_size==0


@pytest.mark.parametrize('failure',('read_token','database','missing_warehouse','wrong_warehouse',
                                    'admin_token','unexpected_admin_response'))
def test_bootstrap_rejects_unready_owner_after_binding(tmp_path,monkeypatch,failure):
    setup,root,key_dir=(tmp_path/name for name in ('setup','warehouse','keys'))
    origin='http://127.0.0.1:18887'
    now=[0]
    def sleep(seconds):
        now[0]+=seconds
    monkeypatch.setattr(mac_bootstrap,'time',SimpleNamespace(monotonic=lambda:now[0],sleep=sleep))
    probes=[]
    def status(config,binding,path,token,timeout):
        probes.append(origin+path)
        if path==LOCAL_ADMIN_PROBE_PATH:
            assert token==json.loads((setup/'desktop-admin.json').read_bytes())['token']
            if failure=='admin_token':
                return 401,b'{"error":"unauthorized"}'
            assert failure=='unexpected_admin_response'
            return 404,b'{"error":"route_missing"}'
        assert path=='/local/v2/status'
        assert token==json.loads((setup/'desktop-read.json').read_bytes())['token']
        if failure=='read_token':
            return 401,b'{"error":"unauthorized"}'
        body=dict(runtime_reachable=True,database_ready=failure!='database')
        if failure!='missing_warehouse':
            body['warehouse_id']=uid() if failure=='wrong_warehouse' else config.warehouse_id
        return 200,canonical(body)
    monkeypatch.setattr(mac_bootstrap,'_bound_status',status)
    monkeypatch.setattr(mac_bootstrap,'live_binding',lambda _: (1,2))
    def runner(command,**kwargs):
        return SimpleNamespace(returncode={'bootout':3,'print':113}.get(command[1],0))
    result=mac_bootstrap.bootstrap(setup,root,'https://relay.example.test',port=18887,key_provider_name='file',
                                   key_directory=key_dir,install_launchd=True,launch_agents_dir=tmp_path/'agents',
                                   runner=runner)
    assert not result['service_started']
    expected={origin+'/local/v2/status'}
    if failure in ('admin_token','unexpected_admin_response'):
        expected.add(origin+LOCAL_ADMIN_PROBE_PATH)
    assert set(probes)==expected


def test_bootstrap_upgrade_preserves_relay_and_legacy_data(old_results_owner,tmp_path,monkeypatch):
    source,value,pairing,_,keys=old_results_owner
    monkeypatch.setattr(mac_bootstrap,'key_provider',lambda *args:keys)
    legacy=dict(profile='relay-results-personal',synthetic_only=False,warehouse_id=value['warehouse_id'],
        volume_id=uid(),pairings=[pairing_mapping(pairing)],credentials=[
            dict(role='consumer',warehouse_id=value['warehouse_id'],principal_id=value['consumer_principal_id'],
                 key_id=value['key_ids']['consumer'],secret=b64(keys.load('consumer',value['key_ids']['consumer']))),
            dict(role='upload',warehouse_id=value['warehouse_id'],principal_id=uid(),key_id=uid(),
                 secret=b64(bytes(range(32))),device_id=pairing.device_id,pairing_epoch=pairing.pairing_epoch)])
    legacy_path=tmp_path/'legacy-relay.json'
    legacy_path.write_text(json.dumps(legacy))
    queue_dir=tmp_path/'legacy-queue'
    old=RelayConfig.from_mapping(legacy,queue_dir)
    RelayQueue.initialize(old)
    RelayQueue(old)
    source_before=source.read_bytes()
    setup=tmp_path/'upgrade'
    agents=tmp_path/'launch-agents'
    agents.mkdir()
    label='old.example.owner'
    for old_label in (label,mac_bootstrap.LABEL):
        old_plist=agents/(old_label+'.plist')
        old_plist.write_bytes(plistlib.dumps(dict(Label=old_label,
            ProgramArguments=[sys.executable,'-m','health_server.mac_runtime','--config',str(source)])))
    loaded={f'gui/{os.getuid()}/{name}' for name in (label,mac_bootstrap.LABEL)}
    commands=[]
    def runner(command,**kwargs):
        commands.append(command)
        if command[1] in ('print','bootout'):
            result=(113 if command[1]=='print' else 3) if command[2] not in loaded else 0
            if command[1]=='bootout':
                loaded.discard(command[2])
            return SimpleNamespace(returncode=result)
        assert command[1] in ('disable','bootstrap','kickstart')
        return SimpleNamespace(returncode=0)
    result=mac_bootstrap.bootstrap_upgrade(source,setup,launch_agents_dir=agents,runner=runner,home=tmp_path)
    assert result['relay_config_path'] is None
    assert not (setup/UPGRADE_PENDING).exists()
    assert Path(result['relay_public_bindings_path']).stat().st_mode&0o777==0o600
    if sys.platform=='darwin':
        assert not loaded
    result=mac_bootstrap.bootstrap_upgrade(source,setup,relay_source_config=legacy_path,install_launchd=True,
                                           launch_agents_dir=agents,runner=runner,health_probe=lambda *_:True,home=tmp_path)
    assert result['service_started'] is True
    assert not (setup/UPGRADE_PENDING).exists()
    if sys.platform=='darwin':
        assert ['/bin/launchctl','disable',f'gui/{os.getuid()}/{label}'] in commands
    plist=plistlib.loads((agents/(mac_bootstrap.LABEL+'.plist')).read_bytes())
    assert plist['ProgramArguments'][-1]==result['config_path']
    migrated=json.loads(Path(result['relay_config_path']).read_text())
    assert migrated['volume_id']==legacy['volume_id'] and migrated['credentials']==legacy['credentials']
    assert migrated['pairings']==[sync_only_mapping(pairing)]
    assert source.read_bytes()==source_before and json.loads(legacy_path.read_text())==legacy
    family_cfg=RelayConfig.from_mapping(migrated,queue_dir)
    upgraded=RelayQueue(family_cfg)
    with upgraded.transaction() as db:
        assert db.execute("SELECT name FROM sqlite_master WHERE name='pairing_mailboxes'").fetchone()
    owner=MacWarehouse(MacConfig.read(result['config_path']),keys)
    with owner.read_snapshot() as db:
        assert db.execute("SELECT value FROM health_samples WHERE id='historic'").fetchone()==(7.0,)


@pytest.mark.skipif(os.geteuid()==0,reason='owner runtime requires a non-root user')
@pytest.mark.parametrize('cross_directory',(False,True),ids=('in_place','cross_directory_cli'))
def test_upgrade_keeps_credentials_pending_until_launchd_ready(old_results_owner,tmp_path,monkeypatch,cross_directory):
    _,value,_,_,keys=old_results_owner
    home=tmp_path/'home'
    personal=home/'OpenHealthAgentPersonal'
    default_setup=personal/'setup'
    setup=tmp_path/'new setup' if cross_directory else default_setup
    source=(personal/'config' if cross_directory else setup)/'mac-owner.json'
    desktop_setups=[default_setup,source.parent,source.parent/'setup'] if cross_directory else [setup]
    for directory in [setup,*desktop_setups]:
        directory.mkdir(mode=0o700,parents=True,exist_ok=True)
    markers={directory/UPGRADE_PENDING for directory in [setup,*desktop_setups]}
    bridged=desktop_setups if cross_directory else []
    expected=dict(target_setup_dir=str(setup.resolve()),source_config=str(source.resolve()),relay_source_config=None,
                  warehouse_id=value['warehouse_id'])
    agents=tmp_path/'agents'
    agents.mkdir()
    plist=agents/(mac_bootstrap.LABEL+'.plist')
    monkeypatch.setattr(mac_bootstrap,'key_provider',lambda *args:keys)
    command = """
from dataclasses import replace
from pathlib import Path
import sys
from health_server import mac_runtime
directory = Path(sys.argv.pop(1))
read = mac_runtime.MacConfig.read
mac_runtime.MacConfig.read = lambda path: replace(read(path), key_provider='file', key_directory=directory)
mac_runtime.main()
"""
    job=None
    loaded=True
    started=[]
    kicked=[]

    def stop():
        nonlocal job
        if job is not None:
            if job.poll() is None:
                job.terminate()
            job.wait(timeout=10)
            job=None

    def runner(args,**kwargs):
        nonlocal job,loaded
        for marker in markers:
            assert marker.stat().st_mode&0o7777==0o600
            record=json.loads(marker.read_bytes())
            if marker.parent==setup:
                assert set(record.pop('desktop_credential_proofs'))=={str(path.resolve()) for path in bridged}
                assert set(record.pop('desktop_token_rotations'))<={'desktop_read','desktop_admin'}
            assert record==expected
        assert all(not (directory/SETUP_REDIRECT).exists() for directory in bridged)
        action=args[1]
        if action=='print':
            return SimpleNamespace(returncode=113 if not loaded else 0)
        if action=='bootout':
            stop()
            loaded=False
        elif action=='bootstrap':
            loaded=True
            service=plistlib.loads(plist.read_bytes())
            assert service['RunAtLoad'] is True
            job=subprocess.Popen([sys.executable,'-c',command,str(tmp_path/'keychain'),
                                  '--config',service['ProgramArguments'][-1]],
                                 env=service['EnvironmentVariables'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
            started.append(job)
        elif action=='kickstart':
            assert args[2]=='-p' and job is started[-1]
            kicked.append(job)
        else:
            pytest.fail(f'unexpected launchctl command {action}')
        return SimpleNamespace(returncode=0)

    plist.write_bytes(plistlib.dumps(dict(Label=mac_bootstrap.LABEL,
        ProgramArguments=[sys.executable,'-m','health_server.mac_runtime','--config',str(source)])))
    probe=mac_bootstrap._health_ok
    def check_pending(config,timeout,**credentials):
        assert all(marker.exists() for marker in markers)
        return probe(config,timeout,**credentials)
    monkeypatch.setattr(mac_bootstrap,'_health_ok',check_pending)
    options=dict(install_launchd=True,launch_agents_dir=agents,runner=runner,home=home)
    try:
        with ThreadingHTTPServer(('127.0.0.1',0),LoopbackHandler) as unrelated:
            unrelated.requests=[]
            value['port']=unrelated.server_port
            publish_private(source,canonical(value))
            desktop=default_setup/'desktop-read.json'
            MacWarehouse(MacConfig.read(source),keys).issue_desktop_token(desktop)
            original_read=desktop.read_bytes()
            for directory in bridged:
                publish_private(directory/'desktop-read.json',original_read)
            thread=Thread(target=unrelated.serve_forever)
            thread.start()
            try:
                with pytest.raises(MacConfigError,match='owner status did not confirm'):
                    mac_bootstrap.bootstrap_upgrade(source,setup,**options)
                assert all(marker.exists() for marker in markers) and unrelated.requests==[]
                assert not (setup/'bootstrap-state.json').exists()
                assert desktop.read_bytes()==original_read
                new_read=(setup/'desktop-read.json').read_bytes()
                assert (new_read!=original_read) is cross_directory
                admin=setup/'desktop-admin.json'
                assert admin.stat().st_mode&0o7777==0o600
                original_admin=admin.read_bytes()
            finally:
                unrelated.shutdown()
                thread.join(timeout=5)

        result=mac_bootstrap.bootstrap_upgrade(source,setup,**options)
        assert result['service_started'] and result['warehouse_id']==value['warehouse_id']
        assert started==kicked and len(started)==2 and job.poll() is None
        assert not any(marker.exists() for marker in markers)
        assert live_binding(MacConfig.read(result['config_path']))
        assert desktop.read_bytes()==original_read and admin.read_bytes()==original_admin
        assert (setup/'desktop-read.json').read_bytes()==new_read
        assert not (setup/SETUP_REDIRECT).exists()
        for directory in bridged:
            redirect=directory/SETUP_REDIRECT
            assert redirect.stat().st_mode&0o7777==0o600
            assert json.loads(redirect.read_bytes())=={
                'target_setup_dir':str(setup.resolve()),'admin_credential_files':{},
                'read_credential_files':{'desktop-read.json':hashlib.sha256(original_read).hexdigest()}}
    finally:
        stop()


def test_cli_upgrade_bridges_only_source_credentials_from_custom_locations(old_results_owner,tmp_path,monkeypatch,capsys):
    original,value,_,_,keys=old_results_owner
    home=tmp_path/'home'
    default_setup=home/'OpenHealthAgentPersonal'/'setup'
    # This independently initialized warehouse once used exactly the same port.
    mac_bootstrap.bootstrap(default_setup,tmp_path/'other warehouse','https://relay.example.test',
                            port=value['port'],key_provider_name='file',key_directory=tmp_path/'other keys')
    untouched={path.name:(path.stat().st_ino,path.stat().st_mode,path.read_bytes()) for path in default_setup.iterdir()}

    source=tmp_path/'source'/'mac-owner.json'
    source.parent.mkdir()
    mac_admin.upgrade_family(original,source)
    owner=MacWarehouse(MacConfig.read(source),keys)
    preference,explicit,environment=(tmp_path/'outside source'/name for name in ('saved','explicit','environment'))
    for directory in (preference,explicit,environment):
        directory.mkdir(mode=0o700,parents=True)
    owner.issue_desktop_token(preference/'desktop-read.json')
    owner.issue_desktop_token(explicit/'desktop-read.json')
    env_read=environment/'read-override.json'
    owner.issue_desktop_token(env_read)
    env_admin=environment/'admin-override.json'
    owner.issue_desktop_token(env_admin,purpose='desktop_admin')
    prefs=home/'Library'/'Preferences'/'local.openhealth.mac.plist'
    prefs.parent.mkdir(parents=True)
    prefs.write_bytes(plistlib.dumps({'oha.mac.customSetupDirectory':str(preference)},fmt=plistlib.FMT_BINARY))
    prefs.chmod(0o644)
    monkeypatch.setenv('OHA_DESKTOP_CONFIG',str(env_read))
    monkeypatch.setenv('OHA_DESKTOP_ADMIN_CONFIG',str(env_admin))
    monkeypatch.setattr(mac_bootstrap,'key_provider',lambda *args:keys)
    monkeypatch.setattr(Path,'home',lambda:home)
    setup=tmp_path/'destination'
    cli=['mac_admin','bootstrap-upgrade','--source-config',str(source),'--setup-dir',str(setup),'--install-launchd']
    expected_bridges={preference,explicit,environment}
    checks=[]

    def install(*args,**kwargs):
        for directory in expected_bridges:
            marker=directory/UPGRADE_PENDING
            assert marker.stat().st_mode&0o7777==0o600
            assert json.loads(marker.read_bytes())['target_setup_dir']==str(setup)
        assert {path.name:(path.stat().st_ino,path.stat().st_mode,path.read_bytes())
                for path in default_setup.iterdir()}==untouched
        checks.append(True)
        if len(checks)==1:
            raise MacConfigError('simulated startup interruption')
        return True

    monkeypatch.setattr(mac_bootstrap,'_install',install)
    monkeypatch.setattr(sys,'argv',[*cli,'--previous-setup-dir',str(explicit)])
    with pytest.raises(MacConfigError,match='simulated startup interruption'):
        mac_admin.main()

    # Reopening the recovery flow need not reconstruct the original shell options.
    (explicit/'desktop-read.json').unlink()
    prefs.unlink()
    monkeypatch.delenv('OHA_DESKTOP_CONFIG')
    monkeypatch.delenv('OHA_DESKTOP_ADMIN_CONFIG')
    monkeypatch.setattr(sys,'argv',cli)
    mac_admin.main()
    assert json.loads(capsys.readouterr().out)['service_started']
    assert len(checks)==2 and not (setup/UPGRADE_PENDING).exists()
    for directory in expected_bridges:
        redirect=directory/SETUP_REDIRECT
        assert redirect.stat().st_mode&0o7777==0o600 and not (directory/UPGRADE_PENDING).exists()
        value=json.loads(redirect.read_bytes())
        assert value['target_setup_dir']==str(setup)
        if directory==explicit:
            assert value['read_credential_files']=={}
        if directory==environment:
            assert value['admin_credential_files']=={env_admin.name:hashlib.sha256(env_admin.read_bytes()).hexdigest()}
    assert {path.name:(path.stat().st_ino,path.stat().st_mode,path.read_bytes())
            for path in default_setup.iterdir()}==untouched


def test_upgrade_reuses_only_unchanged_proofs_from_initial_active_tokens(old_results_owner,tmp_path,monkeypatch):
    original,_,_,_,keys=old_results_owner
    home=tmp_path/'home'
    old=home/'OpenHealthAgentPersonal'/'setup'
    old.mkdir(mode=0o700,parents=True)
    source=old/'mac-owner.json'
    mac_admin.upgrade_family(original,source)
    config=MacConfig.read(source)
    owner=MacWarehouse(config,keys)

    revoked_admin=old/'explicit-admin.json'
    revoked_setup=old.parent/'setup backup'
    revoked_setup.mkdir(mode=0o700)
    owner.issue_desktop_token(revoked_admin,purpose='desktop_admin')
    owner.issue_desktop_token(revoked_setup/'desktop-read.json')
    owner.revoke_desktop_tokens(purpose='desktop_admin')
    owner.revoke_desktop_tokens()
    live_admin=old/'desktop-admin.json'
    live_read=old/'desktop-read.json'
    changed_read=old/'read-copy.json'
    owner.issue_desktop_token(live_admin,purpose='desktop_admin')
    owner.issue_desktop_token(live_read)
    owner.issue_desktop_token(changed_read)
    monkeypatch.setenv('OHA_DESKTOP_ADMIN_CONFIG',str(revoked_admin))
    monkeypatch.setenv('OHA_DESKTOP_CONFIG',str(changed_read))
    monkeypatch.setattr(mac_bootstrap,'key_provider',lambda *args:keys)

    setup=tmp_path/'destination'
    marker=setup/UPGRADE_PENDING
    expected_admin={live_admin.name:hashlib.sha256(live_admin.read_bytes()).hexdigest()}
    expected_read={path.name:hashlib.sha256(path.read_bytes()).hexdigest() for path in (live_read,changed_read)}
    installs=[]

    def install(*args,**kwargs):
        proofs=json.loads(marker.read_bytes())['desktop_credential_proofs']
        read_proofs=expected_read if not installs else {live_read.name:expected_read[live_read.name]}
        assert proofs=={str(old.resolve()):dict(read_credential_files=read_proofs,admin_credential_files=expected_admin)}
        with owner.read_snapshot() as db:
            for credential in (live_admin,live_read,changed_read):
                row=db.execute('SELECT revoked FROM rm3_credentials WHERE key_id=?',
                               (json.loads(credential.read_bytes())['token_id'],)).fetchone()
                assert row==(1,)
        installs.append(True)
        if len(installs)==1:
            raise MacConfigError('interrupted after token rotation')
        return True

    monkeypatch.setattr(mac_bootstrap,'_install',install)
    options=dict(install_launchd=True,home=home,previous_setup_dir=revoked_setup)
    with pytest.raises(MacConfigError,match='interrupted after token rotation'):
        mac_bootstrap.bootstrap_upgrade(source,setup,**options)
    assert marker.stat().st_mode&0o7777==0o600 and (old/UPGRADE_PENDING).exists()
    assert not (revoked_setup/UPGRADE_PENDING).exists()

    publish_private(changed_read,changed_read.read_bytes()+b'\n')
    result=mac_bootstrap.bootstrap_upgrade(source,setup,**options)
    assert result['service_started'] and len(installs)==2
    assert not marker.exists() and not (old/UPGRADE_PENDING).exists()
    assert not (revoked_setup/SETUP_REDIRECT).exists()
    assert json.loads((old/SETUP_REDIRECT).read_bytes())==dict(
        target_setup_dir=str(setup.resolve()),admin_credential_files=expected_admin,
        read_credential_files={live_read.name:expected_read[live_read.name]})


@pytest.mark.parametrize('stage,owner_action',[
    ('before','keep'),('before','revoke'),('after','keep'),('after','revoke'),('after','replace'),
])
@pytest.mark.parametrize('purpose',('desktop_admin','desktop_read'))
def test_upgrade_retry_requires_current_authority_for_old_desktop_proofs(
        old_results_owner,tmp_path,monkeypatch,stage,owner_action,purpose):
    original,_,_,_,keys=old_results_owner
    home=tmp_path/'home'
    old=home/'OpenHealthAgentPersonal'/'setup'
    old.mkdir(mode=0o700,parents=True)
    source=old/'mac-owner.json'
    mac_admin.upgrade_family(original,source)
    owner=MacWarehouse(MacConfig.read(source),keys)
    credentials={'desktop_admin':old/'explicit-admin.json','desktop_read':old/'desktop-read.json'}
    for role,path in credentials.items():
        owner.issue_desktop_token(path,purpose=role)
    monkeypatch.setenv('OHA_DESKTOP_ADMIN_CONFIG',str(credentials['desktop_admin']))
    monkeypatch.setattr(mac_bootstrap,'key_provider',lambda *args:keys)

    setup=tmp_path/'destination'
    target=setup/('desktop-admin.json' if purpose=='desktop_admin' else 'desktop-read.json')
    pending=setup/UPGRADE_PENDING
    interrupted=True
    wait_for_owner=mac_bootstrap._wait_for_owner_lock

    def before_rotation(root):
        if interrupted and stage=='before':
            raise MacConfigError('simulated interruption')
        wait_for_owner(root)

    def after_rotation(*args,**kwargs):
        if interrupted and stage=='after':
            raise MacConfigError('simulated interruption')
        return True

    monkeypatch.setattr(mac_bootstrap,'_wait_for_owner_lock',before_rotation)
    monkeypatch.setattr(mac_bootstrap,'_install',after_rotation)
    options=dict(home=home,install_launchd=True)
    with pytest.raises(MacConfigError,match='simulated interruption'):
        mac_bootstrap.bootstrap_upgrade(source,setup,**options)
    rotations=json.loads(pending.read_bytes())['desktop_token_rotations']
    if stage=='before':
        assert rotations=={} and not target.exists()
    else:
        target_hash=hashlib.sha256(unb64(json.loads(target.read_bytes())['token'],32)).hexdigest()
        old_hash=hashlib.sha256(unb64(json.loads(credentials[purpose].read_bytes())['token'],32)).hexdigest()
        record=rotations[purpose]
        assert record['target_digest']==target_hash and record['replaced_digests']==[old_hash]
        assert record['staged_sha256']==hashlib.sha256(target.read_bytes()).hexdigest()
        assert not (setup/record['staged_file']).exists()

    if owner_action!='keep':
        owner.revoke_desktop_tokens(purpose=purpose)
    if owner_action=='replace':
        owner.issue_desktop_token(target,purpose=purpose,rotate=True)
    target_before=target.read_bytes() if target.exists() else None

    interrupted=False
    assert mac_bootstrap.bootstrap_upgrade(source,setup,**options)['service_started']
    assert not pending.exists()
    redirect=json.loads((old/SETUP_REDIRECT).read_bytes())
    for role,path in credentials.items():
        field='admin_credential_files' if role=='desktop_admin' else 'read_credential_files'
        keep=role!=purpose or owner_action=='keep'
        assert redirect[field]==({path.name:hashlib.sha256(path.read_bytes()).hexdigest()} if keep else {})
    if stage=='after':
        assert (target.read_bytes()!=target_before) is (owner_action=='revoke')
    token=unb64(json.loads(target.read_bytes())['token'],32)
    with owner.read_snapshot() as db:
        authorize=owner.authorize_desktop_admin if purpose=='desktop_admin' else owner.authorize_desktop
        authorize(db,token)


@pytest.mark.parametrize('purpose,filename,field',[
    ('desktop_read','desktop-read.json','read_credential_files'),
    ('desktop_admin','desktop-admin.json','admin_credential_files'),
])
@pytest.mark.parametrize('revoked',(False,True),ids=('recover_active','discard_revoked'))
def test_upgrade_recovers_interrupted_desktop_publication(old_results_owner,tmp_path,monkeypatch,
                                                          purpose,filename,field,revoked):
    original,_,_,_,keys=old_results_owner
    home=tmp_path/'home'
    old=home/'OpenHealthAgentPersonal'/'setup'
    old.mkdir(mode=0o700,parents=True)
    source=old/'mac-owner.json'
    mac_admin.upgrade_family(original,source)
    config=MacConfig.read(source)
    owner=MacWarehouse(config,keys)
    read=old/'desktop-read.json'
    admin=old/'explicit-admin.json'
    owner.issue_desktop_token(read)
    owner.issue_desktop_token(admin,purpose='desktop_admin')
    monkeypatch.setenv('OHA_DESKTOP_ADMIN_CONFIG',str(admin))
    monkeypatch.setattr(mac_bootstrap,'key_provider',lambda *args:keys)
    monkeypatch.setattr(mac_bootstrap,'_install',lambda *args,**kwargs:True)

    setup=tmp_path/'destination'
    target=setup/filename
    pending=setup/UPGRADE_PENDING
    replace_file=os.replace
    failed=[]

    def fail_publication(src,dst):
        if Path(dst)==target:
            failed.append(Path(src))
            raise OSError('simulated desktop publication I/O failure')
        return replace_file(src,dst)

    options=dict(install_launchd=True,home=home)
    with monkeypatch.context() as patch:
        patch.setattr(os,'replace',fail_publication)
        with pytest.raises(DesktopTokenPublicationError) as error:
            mac_bootstrap.bootstrap_upgrade(source,setup,**options)
    assert error.value.commit_state=='committed' and '私有临时配置已保留' in str(error.value)
    assert pending.exists() and not target.exists()
    (staged,)=failed
    assert staged.stat().st_mode&0o7777==0o600 and staged.stat().st_nlink==1
    staged_bytes=staged.read_bytes()
    staged_digest=hashlib.sha256(unb64(json.loads(staged_bytes)['token'],32)).hexdigest()
    record=json.loads(pending.read_bytes())['desktop_token_rotations'][purpose]
    assert record['staged_file']==staged.name and record['staged_sha256']==hashlib.sha256(staged_bytes).hexdigest()
    assert record['target_digest']==staged_digest
    assert MacWarehouse.upgrade_desktop_digests(config,keys)[purpose]=={staged_digest}
    if revoked:
        owner.revoke_desktop_tokens(purpose=purpose)

    assert mac_bootstrap.bootstrap_upgrade(source,setup,**options)['service_started']
    assert not staged.exists() and not pending.exists()
    assert target.stat().st_mode&0o7777==0o600
    target_digest=hashlib.sha256(unb64(json.loads(target.read_bytes())['token'],32)).hexdigest()
    assert MacWarehouse.upgrade_desktop_digests(config,keys)[purpose]=={target_digest}
    assert (target.read_bytes()==staged_bytes) is not revoked
    redirect=json.loads((old/SETUP_REDIRECT).read_bytes())
    old_credential=read if purpose=='desktop_read' else admin
    assert redirect[field]==({} if revoked else {
        old_credential.name:hashlib.sha256(old_credential.read_bytes()).hexdigest()})
