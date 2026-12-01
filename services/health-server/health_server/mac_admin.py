"""Explicit local administration, while the owner runtime is stopped."""
import argparse
import json
from pathlib import Path
import sys

from .mac_config import MacConfig
from .mac_keys import NativeKeys,KeyUnavailable,key_provider
from .mac_store import MacWarehouse,DesktopTokenPublicationError
from .relay_runtime import runtime_lock


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--config',type=Path,required=True)
    actions=parser.add_subparsers(dest='action',required=True);actions.add_parser('init')
    device=actions.add_parser('revoke-device');device.add_argument('device_id');device.add_argument('pairing_epoch')
    credential=actions.add_parser('revoke-credential');credential.add_argument('purpose',choices=['consumer','worker']);credential.add_argument('key_id')
    for name in ('desktop-token','desktop-admin-token'):
        desktop=actions.add_parser(name).add_subparsers(dest='desktop_action',required=True)
        for action in ('issue','rotate'):
            command=desktop.add_parser(action)
            command.add_argument('--output',type=Path,required=True)
            command.add_argument('--origin')
        desktop.add_parser('revoke')
    args=parser.parse_args();config=MacConfig.read(args.config)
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
