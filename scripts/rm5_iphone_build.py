"""Build and identify the isolated RM5 XCTest products on the local host."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
import sys
import uuid

from rm4_iphone_lifecycle import BUNDLE

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / 'apps/ios-healthbridge'
BUILD_KEY = 'RM5AcceptanceBuildID'
UI_BUNDLE = 'local.openhealthagent.rm4synthetic.HealthBridgeUITests'
RUNNER = UI_BUNDLE + '.xctrunner'
IDENTIFIER_SETTING = 'PRODUCT_BUNDLE_IDENTIFIER=local.openhealthagent.rm4synthetic.$(PRODUCT_NAME:rfc1034identifier)'
SIGNING_SETTINGS = {'DEVELOPMENT_TEAM', 'CODE_SIGN_IDENTITY', 'CODE_SIGN_STYLE',
                    'PROVISIONING_PROFILE', 'PROVISIONING_PROFILE_SPECIFIER'}


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def file_hash(path: Path) -> str:
    with path.open('rb') as stream:
        digest = hashlib.sha256()
        while block := stream.read(1 << 20):
            digest.update(block)
    return digest.hexdigest()


def private_write(path: Path, data: bytes) -> None:
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'wb') as stream:
        stream.write(data)


def private_read(path: Path) -> bytes:
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), 'rb') as stream:
        info = os.fstat(stream.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
            raise ValueError('Expected a private local acceptance file')
        return stream.read()


def json_bytes(value: dict) -> bytes:
    return (json.dumps(value, sort_keys=True, separators=(',', ':')) + '\n').encode()


def require_build_id(value: str) -> str:
    if not isinstance(value, str) or str(uuid.UUID(value)) != value:
        raise ValueError('Expected a canonical build UUID in the signed App')
    return value


def require_reviewed_sha(value: str) -> str:
    if not isinstance(value, str) or not re.fullmatch(r'[0-9a-f]{40}', value):
        raise ValueError('Expected the full reviewed source SHA')
    return value


def xcode_environment() -> dict[str, str]:
    return {key: value for key, value in os.environ.items()
            if key != 'XCODE_XCCONFIG_FILE' and not key.startswith(('RM4_', 'RM5_', 'TEST_RUNNER_'))}


def source_inputs() -> dict:
    def git(*args):
        return subprocess.check_output(['git', *args], cwd=ROOT)

    if git('status', '--porcelain=v1', '--untracked-files=all'):
        raise ValueError('RM5 acceptance requires a clean reviewed source worktree')
    names = git('ls-files', '-z', '--', 'apps/ios-healthbridge', 'packages/relay-security',
                'scripts/rm5_iphone_build.py', 'scripts/rm5_iphone_core.py',
                'scripts/rm4_iphone_lifecycle.py', 'scripts/rm5_iphone_credential_seal.py',
                'fixtures/rm5_usb_credential_v1.json').decode().split('\0')
    return {'sha': git('rev-parse', 'HEAD').decode().strip(),
            'files': {name: file_hash(ROOT / name) for name in names if name}}


def signing_config(path: Path) -> bytes:
    raw = private_read(path)
    settings = set()
    for line in raw.decode().splitlines():
        line = line.strip()
        if not line or line.startswith('//'):
            continue
        name, sep, value = line.partition('=')
        name, value = name.strip(), value.strip()
        if name == 'PRODUCT_BUNDLE_IDENTIFIER' and line == IDENTIFIER_SETTING:
            continue
        if (not sep or name not in SIGNING_SETTINGS or name in settings
                or not re.fullmatch(r'[\w .()+,/-]+', value) or '$(' in value or '//' in value):
            raise ValueError('Private xcconfig must contain only literal signing settings')
        settings.add(name)
    if 'DEVELOPMENT_TEAM' not in settings:
        raise ValueError('Private xcconfig must select the development team')
    return raw


def bundle_digest(root: Path) -> str:
    if not root.is_dir() or root.is_symlink():
        raise ValueError('Expected an ordinary Xcode product bundle')
    files = {}
    for path in sorted(root.rglob('*')):
        info = path.lstat()
        if stat.S_ISREG(info.st_mode):
            files[path.relative_to(root).as_posix()] = [stat.S_IMODE(info.st_mode), file_hash(path)]
        elif not stat.S_ISDIR(info.st_mode):
            raise ValueError('Unexpected non-regular file in the signed test products')
    if not files:
        raise ValueError('Empty signed test product')
    return sha256(json_bytes(files))


def product_paths(root: Path, config: dict) -> dict[str, Path]:
    root = root.resolve()
    target = config['HealthBridgeUITests']
    host = target['TestHostPath'].replace('__TESTROOT__', str(root))

    def resolve(raw):
        path = Path(raw.replace('__TESTROOT__', str(root)).replace('__TESTHOST__', host))
        if (not path.is_absolute() or not path.is_relative_to(root) or not path.resolve().is_relative_to(root)
                or path != path.resolve() or not path.is_dir()):
            raise ValueError('Test product must be inside the selected build')
        return path

    products = {field: resolve(target[field]) for field in ('UITargetAppPath', 'TestHostPath', 'TestBundlePath')}
    if not products['TestBundlePath'].is_relative_to(products['TestHostPath']):
        raise ValueError('UI test bundle is not inside the selected runner')
    for field, identifier in zip(products, (BUNDLE, RUNNER, UI_BUNDLE)):
        if plistlib.loads((products[field] / 'Info.plist').read_bytes()).get('CFBundleIdentifier') != identifier:
            raise ValueError('Refusing a test product outside the isolated acceptance identities')
    if any(not any(resolve(raw).is_relative_to(products[field]) for field in ('UITargetAppPath', 'TestHostPath'))
           for raw in target.get('DependentProductPaths', [])):
        raise ValueError('Unexpected dependent test product')
    return products


def product_records(root: Path, config: dict, build_id: str) -> dict:
    products = product_paths(root, config)
    app = plistlib.loads((products['UITargetAppPath'] / 'Info.plist').read_bytes())
    if require_build_id(app.get(BUILD_KEY)) != build_id:
        raise ValueError('App build ID does not match the build manifest')
    return {name: {'path': path.relative_to(root.resolve()).as_posix(), 'sha256': bundle_digest(path)}
            for name, path in products.items()}


def verify_product_signatures(root: Path, config: dict) -> None:
    products = product_paths(root, config)
    for field in ('UITargetAppPath', 'TestHostPath'):
        if subprocess.run(['codesign', '--verify', '--deep', '--strict', str(products[field])],
                          capture_output=True).returncode:
            raise ValueError('Invalid signature on an isolated acceptance product')


def build(args) -> None:
    reviewed_sha = require_reviewed_sha(args.reviewed_sha)
    simulator = args.simulator
    if simulator:
        uuid.UUID(simulator)
    config = signing_config(args.signing_xcconfig) if args.signing_xcconfig else None
    inputs = source_inputs()
    if inputs['sha'] != reviewed_sha:
        raise ValueError('Clean source HEAD does not match the reviewed SHA')
    directory = args.output.resolve()
    if directory.is_relative_to(ROOT):
        raise ValueError('Keep acceptance build files outside the repository')
    directory.mkdir(mode=0o700, parents=True, exist_ok=False)
    build_id = str(uuid.uuid4())
    plist = plistlib.loads((APP / 'HealthBridge/Info.plist').read_bytes())
    plist[BUILD_KEY] = build_id
    plist_raw = plistlib.dumps(plist)
    plist_path = directory / 'HealthBridge-Info.plist'
    private_write(plist_path, plist_raw)
    destination = f'platform=iOS Simulator,id={simulator}' if simulator else 'generic/platform=iOS'
    derived = directory / 'DerivedData'
    command = ['xcodebuild', 'build-for-testing', '-project', str(APP / 'HealthBridge.xcodeproj'),
               '-scheme', 'HealthBridge', '-configuration', 'Debug', '-destination', destination,
               '-derivedDataPath', str(derived), IDENTIFIER_SETTING, f'RM5_APP_INFO_PLIST={plist_path}']
    if config is not None:
        cfg = directory / 'signing.xcconfig'
        private_write(cfg, config)
        command += ['-xcconfig', str(cfg)]
    else:
        command += ['CODE_SIGN_IDENTITY=-', 'CODE_SIGNING_ALLOWED=YES']
    env = xcode_environment()
    toolchain = {'xcode': subprocess.check_output(['xcodebuild', '-version'], env=env).decode().strip(),
                 'python': sys.version.split()[0]}
    with os.fdopen(os.open(directory / 'build.log', os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'wb') as log:
        result = subprocess.run(command, cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT)
    if result.returncode:
        raise ValueError('Isolated XCTest build failed; see private build.log')
    if source_inputs() != inputs or file_hash(plist_path) != sha256(plist_raw) or (
            config is not None and file_hash(cfg) != sha256(config)):
        raise ValueError('Build inputs changed during Xcode execution')
    products = derived / 'Build/Products'
    runs = list(products.glob('*.xctestrun'))
    if len(runs) != 1:
        raise ValueError('Expected exactly one xctestrun from the new build')
    raw = runs[0].read_bytes()
    run = plistlib.loads(raw)
    verify_product_signatures(products, run)
    app = product_paths(products, run)['UITargetAppPath']
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    for key in ('DTSDKName', 'DTSDKBuild'):
        if not isinstance(info.get(key), str) or not info[key]:
            raise ValueError('Built App does not identify its SDK')
    toolchain.update(sdk=info['DTSDKName'], sdk_build=info['DTSDKBuild'])
    manifest = {'format': 1, 'build_id': build_id, 'platform': 'simulator' if simulator else 'iphoneos',
                'configuration': 'Debug', 'source': inputs, 'tools': toolchain,
                'generated_plist_sha256': sha256(plist_raw),
                'signing_config_sha256': sha256(config) if config is not None else None,
                'xctestrun': runs[0].relative_to(directory).as_posix(), 'xctestrun_sha256': sha256(raw),
                'products': product_records(products, run, build_id)}
    private_write(directory / 'build-manifest.json', json_bytes(manifest))
    print('Isolated build manifest written')


def verify_build(directory: Path, reviewed_sha: str) -> tuple[dict, str, Path, dict]:
    directory = directory.resolve()
    raw = private_read(directory / 'build-manifest.json')
    manifest = json.loads(raw)
    if manifest.get('format') != 1 or manifest.get('configuration') != 'Debug':
        raise ValueError('Current isolated Debug build manifest required')
    if manifest['source']['sha'] != require_reviewed_sha(reviewed_sha):
        raise ValueError('Build source does not match the reviewed SHA')
    path = directory / manifest['xctestrun']
    if path != path.resolve() or path.parent != directory / 'DerivedData/Build/Products' or path.suffix != '.xctestrun':
        raise ValueError('Manifest xctestrun is outside the isolated build')
    run_raw = path.read_bytes()
    if sha256(run_raw) != manifest['xctestrun_sha256']:
        raise ValueError('Original xctestrun changed after building')
    run = plistlib.loads(run_raw)
    if product_records(path.parent, run, require_build_id(manifest['build_id'])) != manifest['products']:
        raise ValueError('Signed test product changed after building')
    verify_product_signatures(path.parent, run)
    return manifest, sha256(raw), path, run


def public_manifest(manifest: dict, digest: str, configured_hash: str) -> dict:
    return {'build_id': manifest['build_id'], 'source_sha': manifest['source']['sha'],
            'source_inputs_sha256': sha256(json_bytes(manifest['source']['files'])), 'tools': manifest['tools'],
            'manifest_sha256': digest, 'xctestrun_sha256': manifest['xctestrun_sha256'],
            'configured_xctestrun_sha256': configured_hash,
            'product_sha256': {key: value['sha256'] for key, value in manifest['products'].items()}}
