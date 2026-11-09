"""Build/sign separate owner and sandboxed worker products using existing approval."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import subprocess

from rm1_local_check import ROOT,signed_keychain_probe


def native_source_hashes():
    paths=[ROOT/'packages/relay-security/Package.swift',ROOT/'scripts/rm1_local_check.py',ROOT/'scripts/rm3_build_native.py']
    paths+=sorted((ROOT/'packages/relay-security/Sources').rglob('*.swift'))
    return {str(path.relative_to(ROOT)):hashlib.sha256(path.read_bytes()).hexdigest() for path in paths}


def native_entitlements(original,role):
    team=original['com.apple.developer.team-identifier']
    app_id=original['com.apple.application-identifier']
    groups={name:team+'.openhealthagent.rm3synthetic.'+name for name in ('owner','worker')}
    if role not in groups or app_id in groups.values():raise ValueError('application identity overlaps a private access group')
    values={'com.apple.developer.team-identifier':team,'com.apple.application-identifier':app_id,
        'keychain-access-groups':[groups['owner'],groups['worker']] if role=='owner' else [groups['worker']],
        'com.apple.security.get-task-allow':False}
    if role=='worker':values.update({'com.apple.security.app-sandbox':True,'com.apple.security.network.client':True})
    return values,groups


def build_native(identity,entitlements,profile,output,scratch):
    output=output.resolve();scratch=scratch.resolve()
    output.mkdir(mode=0o700,parents=True,exist_ok=True)
    if any(output.iterdir()):raise RuntimeError('native build output must be empty')
    subprocess.run(['swift','build','--package-path',str(ROOT/'packages/relay-security'),'--scratch-path',str(scratch)],check=True)
    binary_dir=Path(subprocess.check_output(['swift','build','--package-path',str(ROOT/'packages/relay-security'),
        '--scratch-path',str(scratch),'--show-bin-path'],text=True).strip())
    original=plistlib.loads(entitlements.read_bytes())
    paths={}
    for name,role in [('MacKeychainBridge','owner'),('MacSyntheticWorker','worker'),('MacWorkerBoundaryProbe','worker')]:
        values,groups=native_entitlements(original,role)
        ent=output/(name+'.entitlements');ent.write_bytes(plistlib.dumps(values));ent.chmod(0o600)
        path=signed_keychain_probe(binary_dir/name,output,identity,ent,profile,name=name,
            info_extra={'NSAppTransportSecurity':{'NSAllowsLocalNetworking':True}} if role=='worker' else None)
        paths[name]=str(path)
    # Local metadata contains public identifiers/paths, never key values/profile contents.
    metadata={'products':paths,'owner_group':groups['owner'],'worker_group':groups['worker'],'source_sha256':native_source_hashes(),
        'executable_sha256':{name:hashlib.sha256(Path(path).read_bytes()).hexdigest() for name,path in paths.items()}}
    manifest=output/'build.json';manifest.write_text(json.dumps(metadata,indent=2)+'\n');manifest.chmod(0o600)
    return metadata


def main():
    parser=argparse.ArgumentParser();parser.add_argument('--signing-identity',required=True)
    parser.add_argument('--entitlements',type=Path,required=True);parser.add_argument('--profile',type=Path,required=True)
    parser.add_argument('--output',type=Path,required=True);parser.add_argument('--scratch',type=Path,required=True)
    args=parser.parse_args();build_native(args.signing_identity,args.entitlements,args.profile,args.output,args.scratch)
    print('owner / sandboxed worker / isolation probe signed and verified')


if __name__=='__main__':main()
