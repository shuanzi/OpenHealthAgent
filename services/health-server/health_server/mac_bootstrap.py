"""Resumable local setup. Secrets are published only to private configuration files."""
from contextlib import ExitStack, closing, contextmanager
from dataclasses import replace
import fcntl
from functools import partial
import hashlib
from http import client as http_client
import json
import os
from pathlib import Path
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import uuid
from xml.parsers.expat import ExpatError

from .family_schema import primary_member
from .mac_config import FAMILY_PERSONAL_PROFILE, MacConfig, MacConfigError
from .mac_keys import KeyUnavailable, key_provider
from .mac_runtime_binding import live_binding, publish_private
from .mac_store import MacUnauthorized, MacWarehouse
from .relay_config import (FAMILY_RELAY_PROFILE, PERSONAL_RESULTS_PROFILE, RAILWAY_QUEUE_ROOT,
                           RelayConfig, RelayConfigError, parse_pairing, sync_only_mapping)
from .relay_crypto import b64, unb64
from .relay_runtime import runtime_lock

LABEL = 'local.openhealthagent.family.owner'
LOCAL_ADMIN_PROBE_PATH = '/local/v2/pairings/mailboxes/00000000-0000-0000-0000-000000000000'
UPGRADE_PENDING = '.upgrade-pending.json'
SETUP_REDIRECT = '.setup-redirect.json'
MAX_LOCAL_STATE_BYTES = 65_536
PURPOSES = ('warehouse', 'recipient', 'receipt', 'consumer', 'admin')
DESKTOP_FILES = {'desktop_read':('desktop-read.json','read_credential_files'),
                 'desktop_admin':('desktop-admin.json','admin_credential_files')}
SETUP_OUTPUTS = {'mac-owner.json','desktop-read.json','desktop-admin.json',
                 'relay-family-config.json','relay-family-public-bindings.json','bootstrap-state.json',
                 UPGRADE_PENDING,SETUP_REDIRECT}


def _is_owner_directory(path):
    info=path.lstat()
    return stat.S_ISDIR(info.st_mode) and info.st_uid==os.geteuid() and not info.st_mode&0o022


def _owner_directory(path):
    path.mkdir(mode=0o700,parents=True,exist_ok=True)
    if not _is_owner_directory(path):
        raise MacConfigError('setup or key directory must be writable only by its owner')


def _read_owned(path,*,limit=None,private=True):
    fd=os.open(path,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
    with os.fdopen(fd,'rb') as file:
        info=os.fstat(file.fileno())
        unsafe_mode=stat.S_IMODE(info.st_mode)!=0o600 if private else bool(info.st_mode&0o022)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid!=os.geteuid() or unsafe_mode or info.st_nlink!=1):
            raise MacConfigError('invalid bootstrap file')
        if limit is None:
            return file.read()
        data=file.read(limit+1)
        if len(data)>limit:
            raise MacConfigError('bootstrap file exceeds size limit')
        return data


def _write_json(path,value):
    contents=(json.dumps(value,ensure_ascii=False,indent=2)+'\n').encode()
    try:
        if _read_owned(path)==contents:
            return
    except FileNotFoundError:
        pass
    publish_private(path,contents)


@contextmanager
def _setup_lock(path):
    _owner_directory(path)
    fd=os.open(path/'.bootstrap.lock',os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW|os.O_NONBLOCK,0o600)
    try:
        info=os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid!=os.geteuid()
                or stat.S_IMODE(info.st_mode)!=0o600 or info.st_nlink!=1):
            raise MacConfigError('invalid bootstrap lock')
        try:fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
        except BlockingIOError:raise MacConfigError('bootstrap already running') from None
        yield
    finally:
        os.close(fd)


def _arguments(warehouse_dir,relay_origin,port,helper,key_provider_name,key_directory):
    if key_provider_name=='file':
        if helper is not None or key_directory is None:
            raise MacConfigError('file provider requires only a key directory')
        provider=dict(key_provider='file',key_directory=str(key_directory.absolute()))
    elif key_provider_name=='native' and key_directory is None:
        if helper is None:
            helper=Path(shutil.which('MacKeychainBridge') or
                        '/Applications/OpenHealthOwner.app/Contents/MacOS/MacKeychainBridge')
        provider=dict(helper=str(helper.absolute()))
    else:
        raise MacConfigError('invalid key provider arguments')
    return dict(profile=FAMILY_PERSONAL_PROFILE,synthetic_only=False,root=str(warehouse_dir.absolute()),
                relay_origin=relay_origin,port=port,pairings=[],**provider)


def _fresh_state(setup,arguments,recovery):
    state_path=setup/'bootstrap-state.json'
    try:
        state=json.loads(_read_owned(state_path))
    except FileNotFoundError:
        root=Path(arguments['root'])
        if root.is_symlink() or (root.exists() and (not root.is_dir() or any(root.iterdir()))):
            raise MacConfigError('new warehouse directory must be empty')
        for name in SETUP_OUTPUTS:
            if (setup/name).exists() or (setup/name).is_symlink():
                raise MacConfigError('setup output already exists')
        uid=lambda:str(uuid.uuid4())
        owner=arguments|dict(port=18789 if arguments['port'] is None else arguments['port'],
                             warehouse_id=uid(),consumer_principal_id=uid(),
                             key_ids={purpose:uid() for purpose in PURPOSES})
        MacConfig.from_mapping(owner)
        state=dict(owner=owner,volume_id=uid())
    owner=state['owner']
    if any(owner.get(key)!=value for key,value in arguments.items() if key!='port'):
        raise MacConfigError('bootstrap parameters changed')
    port=owner['port'] if arguments['port'] is None else arguments['port']
    config=MacConfig.from_mapping(owner|dict(port=port))
    if owner['port']!=config.port:
        if state.get('launch_confirmed') is True:
            raise MacConfigError('cannot change the port of a completed bootstrap')
        if (config.root/'warehouse.db').exists():
            recovery.enter_context(runtime_lock(config.root))
        owner['port']=config.port
    return config,state


def _initialize(config,keys):
    """Publish the encrypted warehouse after initialization completes in a sibling directory."""
    root=config.root
    if root.is_symlink():
        raise MacConfigError('invalid warehouse directory')
    if (root/'warehouse.db').exists():
        return
    if root.exists() and (not root.is_dir() or any(root.iterdir())):
        raise MacConfigError('new warehouse directory must be empty')
    root.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='.oha-warehouse-',dir=root.parent) as name:
        stage=Path(name)
        MacWarehouse.initialize(replace(config,root=stage),keys)
        os.rename(stage,root)
        directory=os.open(root.parent,os.O_RDONLY)
        try:os.fsync(directory)
        finally:os.close(directory)


def _desktop_files(warehouse,setup,*,allow_port_change=False,before_rotate=None):
    origin=f'http://127.0.0.1:{warehouse.config.port}'
    rotate_desktop=partial(warehouse.issue_desktop_token,rotate=True,before_rotate=before_rotate)
    for name,purpose,authorize in (
        ('desktop-read.json','desktop_read',warehouse.authorize_desktop),
        ('desktop-admin.json','desktop_admin',warehouse.authorize_desktop_admin),
    ):
        path=setup/name
        try:
            value=json.loads(_read_owned(path))
        except FileNotFoundError:
            rotate_desktop(path,purpose=purpose)
            continue
        if value['protocol']!=warehouse._desktop_protocol(purpose):
            raise MacConfigError('desktop credentials belong to a different setup')
        if value['origin']!=origin:
            prefix,separator,port=value['origin'].rpartition(':')
            if (not allow_port_change or prefix!='http://127.0.0.1' or not separator
                    or not port.isascii() or not port.isdecimal() or not 1024<=int(port)<=65535):
                raise MacConfigError('desktop credentials belong to a different setup')
            rotate_desktop(path,purpose=purpose)
            continue
        token=unb64(value['token'],32)
        try:
            with warehouse.read_snapshot() as db:
                authorize(db,token)
        except MacUnauthorized:
            rotate_desktop(path,purpose=purpose)


def _public_bindings(config,keys):
    return {purpose+suffix:value for purpose in ('admin','recipient','receipt')
            for suffix,value in (('_key_id',config.key_ids[purpose]),
                                 ('_public_key' if purpose=='admin' else '_public',
                                  b64(keys.public(purpose,config.key_ids[purpose]))))}


def _relay_export(config,warehouse,public,*,volume_id=None,legacy=None):
    consumer=dict(principal_id=config.consumer_principal_id,key_id=config.key_ids['consumer'],role='consumer',
                  warehouse_id=config.warehouse_id,secret=b64(warehouse.credential('consumer')))
    if legacy is None:
        mapping=dict(volume_id=volume_id,warehouse_id=config.warehouse_id,pairings=[],credentials=[consumer])
    else:
        if (legacy['profile']!=PERSONAL_RESULTS_PROFILE or legacy['warehouse_id']!=config.warehouse_id
                or consumer not in legacy['credentials']):
            raise MacConfigError('legacy Relay does not belong to this warehouse')
        pairings=[sync_only_mapping(parse_pairing(p)) for p in legacy['pairings']]
        if pairings!=[sync_only_mapping(p) for p in config.pairings]:
            raise MacConfigError('legacy Relay pairing does not match this warehouse')
        mapping=legacy|dict(pairings=pairings)
    mapping=mapping|public|dict(profile=FAMILY_RELAY_PROFILE,synthetic_only=False)
    RelayConfig.from_mapping(mapping,RAILWAY_QUEUE_ROOT)
    return mapping


def _result(setup,config,*,relay_config=None,public_path=None,started=False):
    return dict(config_path=str(setup/'mac-owner.json'),desktop_read_path=str(setup/'desktop-read.json'),
                desktop_admin_path=str(setup/'desktop-admin.json'),warehouse_id=config.warehouse_id,
                origin=f'http://127.0.0.1:{config.port}',relay_config_path=str(relay_config) if relay_config else None,
                relay_public_bindings_path=str(public_path) if public_path else None,service_started=started)


def bootstrap(setup_dir,warehouse_dir,relay_origin,*,owner_name=None,port=None,helper=None,
              key_provider_name='native',key_directory=None,install_launchd=False,python_executable=None,
              server_pythonpath=None,launch_agents_dir=None,runner=subprocess.run,health_probe=None):
    setup=setup_dir.absolute()
    arguments=_arguments(warehouse_dir,relay_origin,port,helper,key_provider_name,key_directory)
    if setup.resolve().is_relative_to(warehouse_dir.resolve()):
        raise MacConfigError('setup directory must be outside the warehouse directory')
    owner_name=owner_name.strip() if owner_name else None
    if owner_name and len(owner_name)>80:
        raise MacConfigError('invalid owner display name')
    with _setup_lock(setup):
        with ExitStack() as recovery:
            config,state=_fresh_state(setup,arguments,recovery)
            if install_launchd:
                state.setdefault('launch_confirmed',False)
            state_path=setup/'bootstrap-state.json'
            _write_json(state_path,state)
            if config.key_provider=='file':
                _owner_directory(config.key_directory)
            keys=key_provider(config)
            try:
                root=config.root
                if (config.key_provider=='file' and not root.is_symlink()
                        and (not root.exists() or (root.is_dir() and not any(root.iterdir())))):
                    keys.recover_uninitialized(config.key_ids)
                for purpose in PURPOSES:
                    key_id=config.key_ids[purpose]
                    try:keys.load(purpose,key_id)
                    except KeyUnavailable as error:
                        if not error.missing:
                            raise
                        if (config.root/'warehouse.db').exists():
                            raise
                        keys.create(purpose,key_id)
                _initialize(config,keys)
                _write_json(setup/'mac-owner.json',state['owner'])
                warehouse=MacWarehouse(config,keys)
                if owner_name:
                    with warehouse.transaction() as db:
                        db.execute('UPDATE family_members SET display_name=? WHERE member_id=? AND display_name<>?',
                                   (owner_name,primary_member(db),owner_name))
                _desktop_files(warehouse,setup,allow_port_change=state.get('launch_confirmed') is not True)
                relay_config=setup/'relay-family-config.json'
                _write_json(relay_config,_relay_export(config,warehouse,_public_bindings(config,keys),
                                                      volume_id=state['volume_id']))
            finally:
                keys.close()
        started=install_launchd and _install(setup,config,python_executable,server_pythonpath,
                                             launch_agents_dir,runner,health_probe,
                                             allow_retry=state['launch_confirmed'] is False)
        if started:
            state['launch_confirmed']=True
            _write_json(state_path,state)
        return _result(setup,config,relay_config=relay_config,started=started)


def _launchctl(runner,*arguments,timeout=8):
    return runner(['/bin/launchctl',*arguments],capture_output=True,timeout=timeout,check=False)


def _plist_owner(plist):
    try:
        fd=os.open(plist,os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK)
        with os.fdopen(fd,'rb') as file:
            info=os.fstat(file.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid!=os.geteuid() or info.st_mode&0o022:
                return None
            value=plistlib.load(file)
        arguments=value.get('ProgramArguments',[])
        if (value.get('Label')==plist.stem and len(arguments)==5
                and arguments[1:4]==['-m','health_server.mac_runtime','--config']
                and Path(arguments[4]).is_absolute()):
            return Path(arguments[4]).resolve()
    except (OSError,ValueError,TypeError,AttributeError,plistlib.InvalidFileException):
        pass
    return None


def _unload(runner,target):
    _launchctl(runner,'bootout',target)
    # bootout can return before launchd removes the old service definition.
    deadline=time.monotonic()+8
    while True:
        remaining=deadline-time.monotonic()
        if remaining<=0:
            raise MacConfigError('could not unload the owner LaunchAgent')
        state=_launchctl(runner,'print',target,timeout=remaining)
        if state.returncode==113:  # Could not find service.
            return
        remaining=deadline-time.monotonic()
        if state.returncode or remaining<=0:
            raise MacConfigError('could not unload the owner LaunchAgent')
        time.sleep(min(0.05,remaining))


def _stop_known_services(config_paths,agents,runner):
    domain=f'gui/{os.getuid()}'
    known=[]
    for plist in agents.glob('*.plist'):
        if _plist_owner(plist) in config_paths:
            target=f'{domain}/{plist.stem}'
            if not _launchctl(runner,'print',target).returncode:
                _unload(runner,target)
            known.append(plist.stem)
    return known


def _bound_status(config,binding,path,token,timeout):
    with closing(http_client.HTTPConnection('127.0.0.1',config.port,timeout=timeout)) as connection:
        if live_binding(config)!=binding:
            return None,b''
        connection.connect()
        # Check the same proof after connecting. A replacement listener cannot
        # inherit this connected socket, and HTTPConnection may not reconnect.
        if live_binding(config)!=binding:
            return None,b''
        connection.auto_open=False
        connection.request('GET',path,headers={'Authorization':'Bearer '+token})
        with connection.getresponse() as response:
            raw=response.read(8193)
            return response.status,raw if len(raw)<=8192 else b''


def _health_ok(config,timeout,*,token,admin_token):
    deadline=time.monotonic()+timeout
    binding=live_binding(config)
    if binding is None:
        return False
    try:
        status,raw=_bound_status(config,binding,'/local/v2/status',token,timeout)
        if status!=200:
            return False
        value=json.loads(raw)
        if (not isinstance(value,dict) or value.get('runtime_reachable') is not True
                or value.get('database_ready') is not True or value.get('warehouse_id')!=config.warehouse_id):
            return False
        remaining=deadline-time.monotonic()
        if remaining<=0:
            return False
        # The nil UUID lookup authenticates locally and cannot create a pairing.
        status,raw=_bound_status(config,binding,LOCAL_ADMIN_PROBE_PATH,admin_token,remaining)
        return status==404 and json.loads(raw)=={'error':'not_found'}
    except (OSError,http_client.HTTPException,ValueError,RecursionError):
        return False


def _runtime_command(setup,python_executable,server_pythonpath):
    owner=setup/'mac-owner.json'
    exe=Path(python_executable or sys.executable).absolute()
    pythonpath=Path(server_pythonpath or Path(__file__).resolve().parents[1]).absolute()
    if not exe.is_file() or not os.access(exe,os.X_OK) or not pythonpath.is_dir():
        raise MacConfigError('invalid owner runtime Python paths')
    return [str(exe),'-m','health_server.mac_runtime','--config',str(owner)],str(pythonpath)


def _wait_for_status(setup,config,health_probe):
    token=json.loads(_read_owned(setup/'desktop-read.json'))['token']
    admin_token=json.loads(_read_owned(setup/'desktop-admin.json'))['token']
    unb64(token,32)
    unb64(admin_token,32)
    probe=health_probe or partial(_health_ok,token=token,admin_token=admin_token)
    deadline=time.monotonic()+8
    while (remaining:=deadline-time.monotonic())>0:
        if probe(config,min(remaining,0.5)):
            return True
        time.sleep(min(0.15,max(0,deadline-time.monotonic())))
    return False


def _install(setup,config,python_executable,server_pythonpath,launch_agents_dir,runner,health_probe,
             *,previous_owner=None,allow_retry=False):
    command,pythonpath=_runtime_command(setup,python_executable,server_pythonpath)
    agents=launch_agents_dir or Path.home()/'Library'/'LaunchAgents'
    agents.mkdir(mode=0o700,parents=True,exist_ok=True)
    owner=setup/'mac-owner.json'
    domain=f'gui/{os.getuid()}'
    target=f'{domain}/{LABEL}'
    plist=agents/(LABEL+'.plist')
    if (plist.exists() or plist.is_symlink() or not _launchctl(runner,'print',target).returncode):
        if _plist_owner(plist) not in ({owner.resolve(),previous_owner}-{None}):
            raise MacConfigError('owner LaunchAgent belongs to another setup')
    value=dict(Label=LABEL,ProgramArguments=command,
               EnvironmentVariables={'PYTHONPATH':pythonpath},RunAtLoad=True,KeepAlive=True)
    # An unloaded target is the expected first-run case.
    _unload(runner,target)
    publish_private(plist,plistlib.dumps(value))
    deadline=time.monotonic()+3
    delay=0.1
    while True:
        remaining=deadline-time.monotonic()
        if remaining<=0:
            raise MacConfigError('could not register the owner LaunchAgent')
        registered=_launchctl(runner,'bootstrap',domain,str(plist),timeout=remaining)
        if not registered.returncode:
            break
        # launchd may still be finishing bootout even after print reports absence.
        remaining=deadline-time.monotonic()
        if registered.returncode!=5 or remaining<=0:
            raise MacConfigError('could not register the owner LaunchAgent')
        time.sleep(min(delay,remaining))
        delay=min(delay*2,0.5)
    # RunAtLoad already started the service; -k would kill it and trigger throttling.
    kicked=not _launchctl(runner,'kickstart','-p',target).returncode
    if kicked and _wait_for_status(setup,config,health_probe):
        return True
    if not allow_retry:
        if not kicked:
            raise MacConfigError('could not start the owner LaunchAgent')
        raise MacConfigError('owner status did not confirm desktop authentication, database readiness and warehouse identity')
    _unload(runner,target)
    plist.unlink()
    return False


def _wait_for_owner_lock(root):
    deadline=time.monotonic()+8
    while True:
        try:
            with runtime_lock(root):
                return
        except RelayConfigError:
            if time.monotonic()>=deadline:
                raise MacConfigError('stop the unmanaged owner runtime before upgrading') from None
            time.sleep(0.15)


def _optional_mapping(path,parse,*,private=True):
    try:
        value=parse(_read_owned(path,limit=MAX_LOCAL_STATE_BYTES,private=private))
        if isinstance(value,dict):
            return value
    except (OSError,ValueError,OverflowError,RecursionError,plistlib.InvalidFileException,ExpatError):
        pass
    return {}


def _upgrade_marker(directory,identity):
    marker=_optional_mapping(directory/UPGRADE_PENDING,json.loads)
    return marker if all(marker.get(key)==value for key,value in identity.items()) else {}


def _desktop_file_digests(path,*,origin=None):
    try:
        contents=_read_owned(path,limit=MAX_LOCAL_STATE_BYTES)
        value=json.loads(contents)
        if (isinstance(value,dict) and isinstance(value.get('protocol'),str)
                and (origin is None or value.get('origin')==origin)):
            # rm3_credentials stores SHA-256 of the decoded 32-byte token.
            digest=hashlib.sha256(unb64(value.get('token'),32)).hexdigest()
            return value['protocol'],digest,hashlib.sha256(contents).hexdigest()
    except (OSError,ValueError,RecursionError):
        pass
    return None


def _desktop_file_proof(path,protocol,digests):
    identity=_desktop_file_digests(path)
    if identity is not None and identity[0]==protocol and identity[1] in digests:
        return identity[2]
    return None


def _legacy_desktop_proofs(home,source_config,setup,previous_setup_dir,digests):
    directories={home/'OpenHealthAgentPersonal'/'setup'}
    for path in (source_config.absolute(),source_config.resolve()):
        directories.update((path.parent,path.parent/'setup',path.parent.parent/'setup'))
    if previous_setup_dir is not None:
        directories.add(previous_setup_dir.absolute())
    prefs=_optional_mapping(home/'Library'/'Preferences'/'local.openhealth.mac.plist',plistlib.loads,private=False)
    if isinstance(saved:=prefs.get('oha.mac.customSetupDirectory'),str) and saved.startswith('/'):
        directories.add(Path(saved))
    read_files={directory/'desktop-read.json' for directory in directories}
    if override:=os.environ.get('OHA_DESKTOP_CONFIG'):
        path=Path(os.path.expanduser(override)).absolute()
        read_files.update((path,path.parent/'desktop-read.json'))
    admin_override=None
    if override:=os.environ.get('OHA_DESKTOP_ADMIN_CONFIG'):
        path=Path(os.path.expanduser(override)).absolute()
        try:
            admin_override=path.parent.resolve()/path.name
        except (OSError,RuntimeError,ValueError):
            pass
    matches={}
    for path in sorted(read_files):
        try:
            directory=path.parent
            if not _is_owner_directory(directory):
                continue
            directory=directory.resolve()
            if directory==setup:
                continue
        except (OSError,RuntimeError,ValueError):
            continue
        proof=_desktop_file_proof(directory/path.name,'oha-desktop-read-v2',digests['desktop_read'])
        if proof is None:
            continue
        if str(directory) in matches:
            matches[str(directory)]['read_credential_files'][path.name]=proof
            continue
        admin_names={'desktop-admin.json'}
        if admin_override is not None and admin_override.parent==directory:
            admin_names.add(admin_override.name)
        admin_files={name:digest for name in sorted(admin_names)
                     if (digest:=_desktop_file_proof(directory/name,'oha-desktop-admin-v1',
                                                     digests['desktop_admin'])) is not None}
        matches[str(directory)]=dict(read_credential_files={path.name:proof},admin_credential_files=admin_files)
    return matches


def _unchanged_desktop_proofs(directory,proofs):
    for name,digest in proofs.items():
        if name in ('.','..') or Path(name).name!=name:
            continue
        identity=_desktop_file_digests(directory/name)
        if identity is not None and identity[2]==digest:
            yield name,digest,identity[1]


def _authorized_desktop_proofs(setup,proofs,rotations,active):
    allowed={}
    for purpose,(filename,kind) in DESKTOP_FILES.items():
        digests=active[purpose]
        record=rotations.get(purpose)
        if record and record['target_digest'] in digests:
            target=_desktop_file_digests(setup/filename)
            if target is not None and target[1]==record['target_digest']:
                digests=digests|set(record['replaced_digests'])
        allowed[kind]=digests
    return {path:{kind:{name:digest for name,digest,token in _unchanged_desktop_proofs(Path(path),files[kind])
                        if token in allowed[kind]} for kind in allowed}
            for path,files in proofs.items()}


def _record_desktop_rotation(pending,state,purpose,target_digest,active,staged):
    _,kind=DESKTOP_FILES[purpose]
    replaced={token for path,files in state['desktop_credential_proofs'].items()
              for _,_,token in _unchanged_desktop_proofs(Path(path),files[kind]) if token in active}
    identity=_desktop_file_digests(staged)
    if identity is None or identity[1]!=target_digest:
        raise MacConfigError('invalid staged desktop credential')
    # Persist the exact stage before committing the rotation in SQLCipher.
    state['desktop_token_rotations'][purpose]=dict(
        target_digest=target_digest,replaced_digests=sorted(replaced),
        staged_file=staged.name,staged_sha256=identity[2])
    _write_json(pending,state)


def _recover_desktop_publications(setup,warehouse,rotations,active):
    origin=f'http://127.0.0.1:{warehouse.config.port}'
    for purpose,record in rotations.items():
        filename,_=DESKTOP_FILES[purpose]
        prefix='.'+filename.removesuffix('.json')+'-'
        expected_sha=None
        if 'staged_file' in record:
            name=record['staged_file']
            expected_sha=record.get('staged_sha256')
            if (not isinstance(name,str) or Path(name).name!=name or not name.startswith(prefix)
                    or not isinstance(expected_sha,str)):
                continue
            candidates=(setup/name,)
        else:
            # Earlier pending records only retained the exact target token digest.
            candidates=setup.glob(prefix+'*')
        protocol=warehouse._desktop_protocol(purpose)
        for staged in candidates:
            identity=_desktop_file_digests(staged,origin=origin)
            if (identity is None or identity[:2]!=(protocol,record['target_digest'])
                    or (expected_sha is not None and identity[2]!=expected_sha)):
                continue
            if identity[1] not in active[purpose]:
                staged.unlink()
                continue
            target=setup/filename
            try:
                target.lstat()
            except FileNotFoundError:
                pass
            else:
                current=_desktop_file_digests(target,origin=origin)
                if current is None or current[0]!=protocol:
                    raise MacConfigError('invalid desktop credential destination')
                if current[1] in active[purpose]:
                    # Preserve an active credential already published at the destination.
                    if current[1]==identity[1]:
                        staged.unlink()
                    break
            os.replace(staged,target)
            directory=os.open(setup,os.O_RDONLY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
            break


def bootstrap_upgrade(source_config,setup_dir,*,relay_source_config=None,previous_setup_dir=None,install_launchd=False,
                      python_executable=None,server_pythonpath=None,launch_agents_dir=None,
                      runner=subprocess.run,health_probe=None,home=None):
    from .mac_admin import upgrade_family

    setup=setup_dir.absolute()
    source=source_config.resolve()
    output=setup/'mac-owner.json'
    home=Path.home() if home is None else home
    agents=launch_agents_dir or home/'Library'/'LaunchAgents'
    source_value=json.loads(source.read_text())
    previous=MacConfig.for_family_upgrade(source_value)
    if setup.resolve().is_relative_to(previous.root.resolve()):
        raise MacConfigError('setup directory must be outside the warehouse directory')
    legacy=None
    if relay_source_config is not None:
        if relay_source_config.resolve() in {setup.resolve()/name for name in SETUP_OUTPUTS}:
            raise MacConfigError('legacy Relay config must be a separate file')
        legacy=json.loads(relay_source_config.read_text())
        RelayConfig.from_mapping(legacy,RAILWAY_QUEUE_ROOT)
        keys=key_provider(previous)
        try:
            # Check input bindings before stopping the old service or migrating the database.
            consumer=dict(role='consumer',warehouse_id=previous.warehouse_id,
                          principal_id=previous.consumer_principal_id,key_id=previous.key_ids['consumer'],
                          secret=b64(keys.load('consumer',previous.key_ids['consumer'])))
            if (legacy['profile']!=PERSONAL_RESULTS_PROFILE or legacy['warehouse_id']!=previous.warehouse_id
                    or [sync_only_mapping(parse_pairing(p)) for p in legacy['pairings']]
                       !=[sync_only_mapping(p) for p in previous.pairings]
                    or consumer not in legacy['credentials']):
                raise MacConfigError('legacy Relay does not match this warehouse')
        finally:
            keys.close()
    with _setup_lock(setup), ExitStack() as locks:
        if (setup/'bootstrap-state.json').exists():
            raise MacConfigError('setup directory already belongs to a new warehouse')
        pending=setup/UPGRADE_PENDING
        legacy_desktops={}
        state=None
        if install_launchd:
            target=str(setup.resolve())
            identity=dict(target_setup_dir=target,source_config=str(source),warehouse_id=previous.warehouse_id)
            resume=_upgrade_marker(setup,identity)
            proofs=resume.get('desktop_credential_proofs')
            if proofs is None:
                keys=key_provider(previous)
                try:
                    digests=MacWarehouse.upgrade_desktop_digests(previous,keys)
                finally:
                    keys.close()
                proofs=_legacy_desktop_proofs(home,source_config,Path(target),previous_setup_dir,digests)
            for path,files in proofs.items():
                directory=Path(path)
                if not directory.is_absolute() or directory==Path(target):
                    raise MacConfigError('invalid previous setup directory in upgrade state')
                try:
                    if not _is_owner_directory(directory):
                        continue
                except FileNotFoundError:
                    continue
                locks.enter_context(_setup_lock(directory))
                legacy_desktops[path]=files
            upgrade=dict(identity,
                         relay_source_config=str(relay_source_config.resolve()) if relay_source_config is not None else None)
            # Commit the original file proofs before any desktop token rotates.
            state=dict(upgrade,desktop_credential_proofs=legacy_desktops,
                       desktop_token_rotations=resume.get('desktop_token_rotations',{}))
            _write_json(pending,state)
            for directory in legacy_desktops:
                _write_json(Path(directory)/UPGRADE_PENDING,upgrade)
        old_labels=_stop_known_services({source,output.resolve()},agents,runner) if sys.platform=='darwin' else []
        _wait_for_owner_lock(previous.root)
        bindings=upgrade_family(source,output)
        public={key:bindings[key] for key in ('warehouse_id','admin_key_id','admin_public_key',
                                            'recipient_key_id','recipient_public','receipt_key_id','receipt_public')}
        config=MacConfig.read(output)
        keys=key_provider(config)
        relay_config=public_path=None
        try:
            with runtime_lock(config.root):
                warehouse=MacWarehouse(config,keys)
                recorder=None
                if state is not None:
                    digests=MacWarehouse.upgrade_desktop_digests(config,keys)
                    _recover_desktop_publications(setup,warehouse,state['desktop_token_rotations'],digests)
                    # Drop lost authority before any retry can issue replacement credentials.
                    state['desktop_credential_proofs']=_authorized_desktop_proofs(
                        setup,state['desktop_credential_proofs'],state['desktop_token_rotations'],digests)
                    _write_json(pending,state)
                    recorder=partial(_record_desktop_rotation,pending,state)
                _desktop_files(warehouse,setup,before_rotate=recorder)
                if legacy is not None:
                    relay_config=setup/'relay-family-config.json'
                    _write_json(relay_config,_relay_export(config,warehouse,public,legacy=legacy))
                else:
                    public_path=setup/'relay-family-public-bindings.json'
                    _write_json(public_path,public)
        finally:
            keys.close()
        if install_launchd:
            for label in old_labels:
                if label!=LABEL and _launchctl(runner,'disable',f'gui/{os.getuid()}/{label}').returncode:
                    raise MacConfigError('could not disable the superseded owner LaunchAgent')
        started=install_launchd and _install(setup,config,python_executable,server_pythonpath,
                                             launch_agents_dir,runner,health_probe,previous_owner=source)
        if started:
            keys=key_provider(config)
            try:
                digests=MacWarehouse.upgrade_desktop_digests(config,keys)
            finally:
                keys.close()
            proofs=_authorized_desktop_proofs(setup,state['desktop_credential_proofs'],
                                              state['desktop_token_rotations'],digests)
            # Keep the destination gated until every old setup has its redirect.
            for directory,files in proofs.items():
                _write_json(Path(directory)/SETUP_REDIRECT,dict(target_setup_dir=target,**files))
            (setup/SETUP_REDIRECT).unlink(missing_ok=True)
            for directory in legacy_desktops:
                (Path(directory)/UPGRADE_PENDING).unlink()
            pending.unlink()
        return _result(setup,config,relay_config=relay_config,public_path=public_path,started=started)
