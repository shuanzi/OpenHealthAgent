"""Generate reviewable user LaunchAgents; never install or bootstrap them."""
import argparse
import json
from pathlib import Path
import plistlib
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]/'services/health-server'))
from health_server.relay_crypto import valid_uuid


def base(name,arguments):
    return {'Label':'local.openhealthagent.synthetic.'+name,'ProgramArguments':arguments,
        'RunAtLoad':True,'KeepAlive':{'SuccessfulExit':False},'ThrottleInterval':60,
        'LimitLoadToSessionType':'Aqua','Umask':63,
        'StandardOutPath':'/dev/null','StandardErrorPath':'/dev/null'}


def owner_manifest(python,source,config):
    if not all(path.is_absolute() for path in (python,source,config)):raise ValueError('absolute paths required')
    value=base('owner',[str(python),'-m','health_server.mac_runtime','--config',str(config)])
    value['EnvironmentVariables']={'PYTHONPATH':str(source)}
    return value


def worker_manifest(executable,warehouse,key_id,port):
    if not executable.is_absolute() or type(port) is not int or not 1024<=port<=65535:raise ValueError('invalid worker destination')
    scope=dict(synthetic=True,warehouse_id=valid_uuid(warehouse),key_id=valid_uuid(key_id),origin=f'http://127.0.0.1:{port}',once=False)
    return base('worker',[str(executable),'--synthetic-worker',json.dumps(scope)])


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--python',type=Path,required=True)
    parser.add_argument('--source',type=Path,required=True);parser.add_argument('--owner-config',type=Path,required=True)
    parser.add_argument('--worker-executable',type=Path,required=True);parser.add_argument('--warehouse-id',required=True)
    parser.add_argument('--worker-key-id',required=True);parser.add_argument('--port',type=int,required=True)
    parser.add_argument('--output',type=Path,required=True)
    args=parser.parse_args();args.output.mkdir(mode=0o700,parents=True,exist_ok=True)
    values={'owner':owner_manifest(args.python,args.source,args.owner_config),
        'worker':worker_manifest(args.worker_executable,args.warehouse_id,args.worker_key_id,args.port)}
    for name,value in values.items():
        path=args.output/(name+'.plist')
        with path.open('xb') as file:plistlib.dump(value,file)
        path.chmod(0o600)


if __name__=='__main__':main()
