"""Explicit local operations only; never registered as public HTTP endpoints."""
import argparse
import json
import os
from pathlib import Path
import sys

from .relay_config import RelayConfig, RelayConfigError, RAILWAY_QUEUE_ROOT
from .relay_queue import RelayQueue
from .relay_runtime import runtime_lock


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    mode=parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--synthetic',action='store_true')
    mode.add_argument('--personal',action='store_true')
    parser.add_argument('--root',type=Path,default=RAILWAY_QUEUE_ROOT)
    sub=parser.add_subparsers(dest='action',required=True)
    sub.add_parser('init')
    sub.add_parser('upgrade-family')
    sub.add_parser('rollback-daily')
    token=sub.add_parser('revoke-credential');token.add_argument('principal_id');token.add_argument('key_id')
    device=sub.add_parser('revoke-device');device.add_argument('device_id');device.add_argument('pairing_epoch')
    retry=sub.add_parser('retry-quarantined');retry.add_argument('envelope_id')
    args=parser.parse_args()
    config=RelayConfig.from_mapping(json.loads(os.environ['OHA_RELAY_CONFIG']),args.root)
    if args.synthetic != config.synthetic_only:
        raise RelayConfigError('relay administration mode mismatch')
    os.umask(0o077)
    if args.action=='init':RelayQueue.initialize(config)
    elif args.action=='rollback-daily':
        from .relay_daily import rollback
        if not config.family:
            raise RelayConfigError('family relay configuration required')
        with runtime_lock(config.root):
            rollback(RelayQueue(config))
    elif args.action=='upgrade-family':
        if not config.family:
            raise RelayConfigError('family relay configuration required')
        with runtime_lock(config.root):
            RelayQueue(config)
    else:
        queue=RelayQueue(config)
        if args.action=='revoke-credential':queue.revoke_credential(args.principal_id,args.key_id)
        elif args.action=='revoke-device':queue.revoke_device(args.device_id,args.pairing_epoch)
        else:queue.retry_quarantined(args.envelope_id)
    print(json.dumps({'result':'complete','synthetic_only':config.synthetic_only}))


if __name__=='__main__':
    try:main()
    except Exception:sys.exit('Relay administration rejected')
