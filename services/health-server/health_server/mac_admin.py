"""Explicit local administration, while the owner runtime is stopped."""
import argparse
import json
from pathlib import Path
import sys

from .mac_config import MacConfig
from .mac_keys import NativeKeys
from .mac_store import MacWarehouse,DesktopTokenPublicationError
from .relay_runtime import runtime_lock


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--config',type=Path,required=True)
    actions=parser.add_subparsers(dest='action',required=True);actions.add_parser('init')
    device=actions.add_parser('revoke-device');device.add_argument('device_id');device.add_argument('pairing_epoch')
    credential=actions.add_parser('revoke-credential');credential.add_argument('purpose',choices=['consumer','worker']);credential.add_argument('key_id')
    desktop=actions.add_parser('desktop-token').add_subparsers(dest='desktop_action',required=True)
    for action in ('issue','rotate'):
        command=desktop.add_parser(action);command.add_argument('--output',type=Path,required=True);command.add_argument('--origin')
    desktop.add_parser('revoke')
    args=parser.parse_args();config=MacConfig.read(args.config)
    keys=NativeKeys(config.helper,config.warehouse_id,scope='rm3synthetic' if config.synthetic_only else 'personal')
    if args.action=='init':MacWarehouse.initialize(config,keys)
    else:
        with runtime_lock(config.root):
            warehouse=MacWarehouse(config,keys)
            if args.action=='revoke-device':warehouse.revoke_device(args.device_id,args.pairing_epoch)
            elif args.action=='desktop-token':
                if args.desktop_action=='revoke':warehouse.revoke_desktop_tokens()
                else:warehouse.issue_desktop_token(args.output,rotate=args.desktop_action=='rotate',origin=args.origin)
            else:warehouse.revoke_credential(args.purpose,args.key_id)
    print(json.dumps({'status':'complete','synthetic_only':config.synthetic_only}))


if __name__=='__main__':
    try:main()
    except DesktopTokenPublicationError as error:sys.exit(str(error))
    except Exception:sys.exit('Mac administration rejected')
