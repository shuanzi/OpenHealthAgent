"""Offline lifecycle / private operator commands. Secrets only enter via environment."""
import argparse
import os
import sys
from .config import HealthServerConfig
from .secure_storage import provision, delete_warehouse
from .secure_auth import revoke_device, enroll_device, revoke_credential


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=['provision','revoke-device','enroll-device','revoke-token','delete'])
    parser.add_argument('--device')
    parser.add_argument('--confirm-id')
    args = parser.parse_args()
    config = HealthServerConfig.from_env()
    if args.action == 'provision':
        provision(config)
    elif args.action == 'delete':
        delete_warehouse(config,args.confirm_id)
    elif args.action == 'revoke-token':
        revoke_credential(config,os.environ.get('RW4_REVOKE_TOKEN',''))
    elif args.action == 'revoke-device':
        revoke_device(config,args.device)
    elif args.action == 'enroll-device':
        enroll_device(config,args.device)
    print('warehouse operation completed')


if __name__ == '__main__':
    try:
        main()
    except Exception:
        sys.exit('warehouse operation refused or incomplete')
