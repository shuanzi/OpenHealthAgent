"""Local synthetic sentinel scan. This is NOT an attestation about Railway's builder."""
import argparse
import base64
import gzip
import io
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import tarfile
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[1]
NAMES = ('HEALTH_SERVER_DB_KEY', 'HEALTH_SERVER_ALLOWED_DEVICES',
         'HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN', 'RW3_READER_TOKEN',
         'RW3_DISPATCH_TOKEN', 'RW3_SIGNING_SECRET')
DOCKERFILES = {'server': 'deployment/railway/rw4-secure/Dockerfile',
              'worker': 'deployment/railway/health-worker/Dockerfile',
              'integration': 'deployment/railway/rw3-private/Dockerfile'}


def assert_absent(stream, needles):
    overlap = max(map(len, needles)) - 1
    previous = b''
    while chunk := stream.read(1024 * 1024):
        data = previous + chunk
        if any(needle in data for needle in needles):
            raise RuntimeError('synthetic sentinel detected; content withheld')
        previous = data[-overlap:]


def run(args, **kwargs):
    result = subprocess.run(args, capture_output=True, timeout=300, **kwargs)
    if result.returncode:
        raise RuntimeError('local build/inspection failed; output withheld')
    return result.stdout + result.stderr


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--report', type=Path)
    args = parser.parse_args()
    sentinel = secrets.token_hex(32).encode()
    needles = (sentinel, base64.b64encode(sentinel), sentinel.hex().encode())
    # Positive control: catch the sentinel even across the scanner's chunk boundary.
    for needle in needles:
        try:
            assert_absent(io.BytesIO(b'x' * (1024 * 1024 - 5) + needle), needles)
        except RuntimeError:
            continue
        raise AssertionError('sentinel scanner positive control failed')
    env = dict(os.environ, **{name: sentinel.decode() for name in NAMES})
    images = []
    with tempfile.TemporaryDirectory(prefix='oha-rw4-build-') as directory:
        root = Path(directory)
        context = root/'context'
        paths = set(subprocess.check_output(['git', 'ls-files', '-co', '--exclude-standard', '-z'], cwd=ROOT).decode().split('\0')) - {''}
        for path in paths:
            source = ROOT/path
            if source.is_file() and not source.is_symlink():
                destination = context/path
                destination.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(source, destination)
        # Credential-shaped files must be excluded by each Dockerfile-specific allowlist.
        for path in ('.env.rw4-canary', 'credentials.json',
                     'services/health-server/health_server/credentials.json',
                     'packages/openclaw-health/lib/credentials.json',
                     'deployment/railway/rw3-private/credentials.json'):
            (context/path).write_bytes(sentinel)
        for role, dockerfile in DOCKERFILES.items():
            instructions = (context/dockerfile).read_text()
            assert not any(line.strip().upper().startswith('ARG ') for line in instructions.splitlines())
            assert not any(name in instructions for name in NAMES)
            tag = 'oha-rw4-scan-' + role + ':' + uuid.uuid4().hex[:12]
            try:
                command = ['docker', 'build', '--platform', 'linux/amd64', '--no-cache', '--progress', 'plain', '-f', dockerfile, '-t', tag]
                for name in NAMES:
                    command += ['--build-arg', name]  # Values supplied from env, never argv.
                # No --target: verifies the default Railway-style build selects runtime.
                logs = run([*command, '.'], cwd=context, env=env)
                assert_absent(io.BytesIO(logs), needles)
                config = run(['docker', 'image', 'inspect', tag])
                assert_absent(io.BytesIO(config), needles)
                assert_absent(io.BytesIO(run(['docker', 'history', '--no-trunc', tag])), needles)
                details = json.loads(config)[0]
                assert details['Config']['User'] == '10001:10001'
                if role == 'server':
                    run(['docker', 'run', '--rm', '--network', 'none', '--read-only', '--platform', 'linux/amd64', tag,
                         'python', '-c', "import importlib.util; from sqlcipher3 import dbapi2; assert importlib.util.find_spec('pytest') is None; assert dbapi2.connect(':memory:').execute('PRAGMA cipher_version').fetchone()[0]"])
                archive = root/(role + '.tar')
                run(['docker', 'image', 'save', '-o', str(archive), tag])
                scanned = 0
                with tarfile.open(archive) as saved:
                    for member in saved:
                        if member.isfile():
                            with saved.extractfile(member) as stream:
                                prefix = stream.read(2)
                                stream.seek(0)
                                if prefix == b'\x1f\x8b':
                                    with gzip.GzipFile(fileobj=stream) as decompressed:
                                        assert_absent(decompressed, needles)
                                else:
                                    assert_absent(stream, needles)
                            scanned += 1
                images.append({'role': role, 'local_image_id': details['Id'], 'archive_files_scanned': scanned,
                               'logs_config_history_all_exported_layers': 'PASS', 'default_runtime': True})
                archive.unlink()
                print(f'PASS {role}: default runtime, synthetic sentinel absent from logs/config/history/exported layers')
            finally:
                subprocess.run(['docker', 'image', 'rm', tag], capture_output=True)
    report = {'scope': 'local synthetic only', 'images': images, 'sentinel_controls': 3,
              'railway_builder_key_isolation': 'NOT_PROVEN', 'remote_artifacts_checked': False,
              'published': False}
    if args.report:
        args.report.write_text(json.dumps(report, indent=2) + '\n')
    print('PASS local observable artifacts only; Railway builder isolation NOT_PROVEN')


if __name__ == '__main__':
    main()
