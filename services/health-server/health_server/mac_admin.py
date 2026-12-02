"""Explicit local administration, while the owner runtime is stopped."""
import argparse
import json
import os
from pathlib import Path
import sys
import tempfile
import uuid

from .mac_config import MacConfig, MacConfigError
from .mac_keys import NativeKeys,KeyUnavailable,key_provider
from .mac_store import MacWarehouse,DesktopTokenPublicationError
from .relay_crypto import b64
from .relay_runtime import runtime_lock


def upgrade_family(source,output):
    value=json.loads(source.read_text())
    config=MacConfig.for_family_upgrade(value)
    if not config.family and output is None:
        raise MacConfigError('family upgrade requires --output')
    with runtime_lock(config.root):
        if json.loads(source.read_text())!=value:
            raise MacConfigError('owner configuration changed')
        keys=key_provider(config,NativeKeys)
        try:
            bound,recipient,receipt=MacWarehouse.verify_family_upgrade_source(config,keys)
            admin=value['key_ids'].get('admin',bound)
            if bound is not None and admin!=bound:
                raise MacConfigError('admin key binding changed')
            if admin is None:
                # A retry after key creation or interrupted config publication
                # derives the same ID from the existing warehouse identity.
                name='openhealthagent:family-admin'
                admin=str(uuid.uuid5(uuid.UUID(config.warehouse_id),name))
                while admin in config.key_ids.values():
                    name+=':next'
                    admin=str(uuid.uuid5(uuid.UUID(config.warehouse_id),name))
            mapping=config.family_upgrade_mapping(value,admin)
            if output is not None and source.resolve().parent!=output.resolve().parent:
                defaults={name:str(source.resolve().parent/'signing-profiles'/(name+'.mobileprovision'))
                          for name in ('mac','ios')}
                mapping=mapping|{'signing_profile_paths':defaults|config.signing_profile_paths}
            family=MacConfig.from_mapping(mapping)
            replace_source=output is not None and output.resolve()==source.resolve()
            publish=output is not None
            if output is not None:
                if output.is_symlink():
                    raise MacConfigError('invalid family output')
                if output.exists() and (not replace_source or config.family):
                    info=output.stat()
                    if (not output.is_file() or info.st_uid!=os.getuid() or info.st_mode&0o777!=0o600
                            or json.loads(output.read_text())!=mapping):
                        raise MacConfigError('family output already exists')
                    publish=False
            staged=None
            try:
                if publish:
                    fd,staged=tempfile.mkstemp(prefix='.family-owner-',dir=output.parent)
                    with os.fdopen(fd,'w') as file:
                        os.fchmod(file.fileno(),0o600)
                        json.dump(mapping,file,indent=2);file.write('\n');file.flush();os.fsync(file.fileno())
                try:
                    public=keys.public('admin',admin)
                except KeyUnavailable as error:
                    if not error.missing or bound is not None:
                        raise
                    keys.create('admin',admin)
                    public=keys.public('admin',admin)
                MacWarehouse(family,keys)
                if staged is not None:
                    if replace_source:
                        os.replace(staged,output)
                    else:
                        os.link(staged,output)
                        os.unlink(staged)
                    staged=None
                if output is not None:
                    directory=os.open(output.parent,os.O_RDONLY)
                    try:os.fsync(directory)
                    finally:os.close(directory)
            finally:
                if staged is not None:
                    Path(staged).unlink(missing_ok=True)
            return dict(status='complete',warehouse_id=family.warehouse_id,admin_key_id=admin,
                        admin_public_key=b64(public),recipient_key_id=family.key_ids['recipient'],
                        recipient_public=b64(recipient),receipt_key_id=family.key_ids['receipt'],receipt_public=b64(receipt))
        finally:
            keys.close()


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--config',type=Path)
    actions=parser.add_subparsers(dest='action',required=True);actions.add_parser('init')
    upgrade=actions.add_parser('upgrade-family');upgrade.add_argument('--output',type=Path)
    device=actions.add_parser('revoke-device');device.add_argument('device_id');device.add_argument('pairing_epoch')
    credential=actions.add_parser('revoke-credential');credential.add_argument('purpose',choices=['consumer','worker']);credential.add_argument('key_id')
    for name in ('desktop-token','desktop-admin-token'):
        desktop=actions.add_parser(name).add_subparsers(dest='desktop_action',required=True)
        for action in ('issue','rotate'):
            command=desktop.add_parser(action)
            command.add_argument('--output',type=Path,required=True)
            command.add_argument('--origin')
        desktop.add_parser('revoke')
    bootstrap=actions.add_parser('bootstrap')
    bootstrap.add_argument('--warehouse-dir',type=Path,required=True)
    bootstrap.add_argument('--relay-origin',required=True)
    bootstrap.add_argument('--owner-name')
    bootstrap.add_argument('--port',type=int)
    bootstrap.add_argument('--helper',type=Path)
    bootstrap.add_argument('--key-provider',choices=['native','file'],default='native',dest='key_provider_name')
    bootstrap.add_argument('--key-directory',type=Path)
    bootstrap_upgrade=actions.add_parser('bootstrap-upgrade')
    bootstrap_upgrade.add_argument('--source-config',type=Path,required=True)
    bootstrap_upgrade.add_argument('--relay-source-config',type=Path)
    bootstrap_upgrade.add_argument('--previous-setup-dir',type=Path)
    for command in (bootstrap,bootstrap_upgrade):
        command.add_argument('--setup-dir',type=Path,required=True)
        command.add_argument('--install-launchd',action='store_true')
        command.add_argument('--python-executable',type=Path)
        command.add_argument('--server-pythonpath',type=Path)
        command.add_argument('--launch-agents-dir',type=Path)
    args=parser.parse_args()
    if args.action in ('bootstrap','bootstrap-upgrade'):
        if args.config is not None:
            parser.error('bootstrap does not use --config')
        from . import mac_bootstrap
        options={k:v for k,v in vars(args).items() if k not in ('config','action')}
        operation=mac_bootstrap.bootstrap if args.action=='bootstrap' else mac_bootstrap.bootstrap_upgrade
        print(json.dumps(operation(**options),ensure_ascii=False))
        return
    if args.config is None:
        parser.error('--config is required')
    if args.action=='upgrade-family':
        print(json.dumps(upgrade_family(args.config,args.output)))
        return
    config=MacConfig.read(args.config)
    keys=key_provider(config,NativeKeys)
    status='complete'
    try:
        if args.action=='init':
            if config.family:
                key_id=config.key_ids['admin']
                try:keys.public('admin',key_id)
                except KeyUnavailable:keys.create('admin',key_id)
            MacWarehouse.initialize(config,keys)
        else:
            with runtime_lock(config.root):
                warehouse=MacWarehouse(config,keys)
                if args.action=='revoke-device':
                    if config.family:
                        from .mac_family_admin import MacFamilyAdmin
                        code,result=MacFamilyAdmin(warehouse).revoke_device(args.device_id,args.pairing_epoch)
                        if code==202:
                            status=result['status']
                    else:
                        warehouse.revoke_device(args.device_id,args.pairing_epoch)
                elif args.action in ('desktop-token','desktop-admin-token'):
                    options={'purpose':'desktop_admin'} if args.action=='desktop-admin-token' else {}
                    if args.desktop_action=='revoke':warehouse.revoke_desktop_tokens(**options)
                    else:warehouse.issue_desktop_token(args.output,rotate=args.desktop_action=='rotate',origin=args.origin,**options)
                else:warehouse.revoke_credential(args.purpose,args.key_id)
    finally:
        close=getattr(keys,'close',None)
        if close is not None:
            close()
    print(json.dumps({'status':status,'synthetic_only':config.synthetic_only}))


if __name__=='__main__':
    try:main()
    except DesktopTokenPublicationError as error:sys.exit(str(error))
    except Exception:sys.exit('Mac administration rejected')
