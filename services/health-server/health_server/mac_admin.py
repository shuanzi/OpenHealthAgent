"""Explicit local administration, while the owner runtime is stopped."""
import argparse
import json
from pathlib import Path
import sys

from .mac_config import MacConfig
from .mac_keys import NativeKeys
from .mac_store import MacWarehouse
from .relay_runtime import runtime_lock


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--config',type=Path,required=True)
    actions=parser.add_subparsers(dest='action',required=True);actions.add_parser('init')
    device=actions.add_parser('revoke-device');device.add_argument('device_id');device.add_argument('pairing_epoch')
    credential=actions.add_parser('revoke-credential');credential.add_argument('purpose',choices=['consumer','worker']);credential.add_argument('key_id')
    args=parser.parse_args();config=MacConfig.read(args.config)
    keys=NativeKeys(config.helper,config.warehouse_id,scope='rm3synthetic' if config.synthetic_only else 'personal')
    if args.action=='init':MacWarehouse.initialize(config,keys)
    else:
        with runtime_lock(config.root):
            warehouse=MacWarehouse(config,keys)
            if args.action=='revoke-device':warehouse.revoke_device(args.device_id,args.pairing_epoch)
            else:warehouse.revoke_credential(args.purpose,args.key_id)
    print(json.dumps({'status':'complete','synthetic_only':config.synthetic_only}))


if __name__=='__main__':
    try:main()
    except Exception:sys.exit('Mac administration rejected')
