"""Native RM1 gate. Missing signing remains BLOCKED, never a silent skip/PASS."""
import argparse
from importlib.metadata import version
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
REQUIRED_SWIFT_TESTS = {
    ('RelayKeychainTests', 'testFailClosedUnavailableLockedMissingAndDuplicate'),
    ('RelayKeychainTests', 'testNonMigratingNonSynchronizingPurposeAndWarehouseScope'),
    ('RelayKeychainTests', 'testUnavailableDoesNotReturnCachedKeyAndRecoveryReadsAgain'),
    ('RelaySecurityTests', 'testCanonicalNumbersAndUnicode'),
    ('RelaySecurityTests', 'testNativeLargeIntegersAreRejectedWithoutChangingFacts'),
    ('RelaySecurityTests', 'testRoundTripReceiptAndWrongIdentity'),
    ('RelaySecurityTests', 'testSigningKeyPolicy'),
    ('RelaySecurityTests', 'testStrictWireRejectsDuplicatesAndBadUnicode'),
}


def run(command, **kwargs):
    result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=240, **kwargs)
    if result.returncode:
        # Inputs to these tests are synthetic, never a real warehouse.
        sys.stderr.write(result.stdout + result.stderr)
        raise RuntimeError('RM1 synthetic validation failed')
    print(result.stdout.strip())
    return result.stdout


def pytest_environment(binary):
    env = {key: value for key, value in os.environ.items() if not key.startswith('PYTEST_')}
    env.update(PYTHONPATH=str(ROOT / 'services/health-server'), RM1_SWIFT_PROBE=str(binary),
               PYTEST_DISABLE_PLUGIN_AUTOLOAD='1')
    return env


def verify_pytest_execution(report):
    cases = ET.parse(report).getroot().findall('.//testcase')
    required = {'test_rm1_crypto', 'test_rm1_interop', 'test_rm1_sqlcipher', 'test_rm1_runner'}
    counts = {name: 0 for name in required}
    for case in cases:
        if any(case.find(tag) is not None for tag in ('skipped', 'failure', 'error')):
            raise RuntimeError('RM1 required tests did not all execute successfully')
        module = case.get('classname', '').split('.')[-1]
        if module in counts:
            counts[module] += 1
    if not counts or any(count == 0 for count in counts.values()):
        raise RuntimeError('RM1 required test module was not executed')
    return counts


def verify_swift_execution(output):
    passed = set(re.findall(r"Test Case '-\[(?:\w+\.)?(\w+) (\w+)\]' passed", output))
    if not REQUIRED_SWIFT_TESTS.issubset(passed):
        raise RuntimeError('RM1 required Swift test was not executed successfully')
    return ['.'.join(test) for test in sorted(REQUIRED_SWIFT_TESTS)]


def native_cleanup_required(result):
    try:
        value = json.loads(result.stdout)
        if value.get('synthetic_cleanup_required') is not True:
            return None
        names = ('cleanup_warehouse_id', 'cleanup_key_id')
        if all(isinstance(value.get(name), str) and re.fullmatch(
                r'[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}', value[name]) for name in names):
            return {name: value[name] for name in names}
    except (ValueError, AttributeError):
        pass
    return None


def signed_keychain_probe(binary, build, identity, entitlements, profile, *, name="RelayCryptoProbe", info_extra=None):
    """Sign the exact just-built probe, in an ephemeral app with its authorized profile.

    The operator supplies an existing identity/profile; no enrollment or ad hoc
    entitlement creation occurs. OS authorization is still tested by SecItemAdd.
    """
    if not any((identity, entitlements, profile)):
        return binary
    if not all((identity, entitlements, profile)):
        raise RuntimeError('signing identity, entitlements and provisioning profile are all required')
    if not re.fullmatch(r'[0-9A-Fa-f]{40}', identity):
        raise RuntimeError('use the SHA-1 fingerprint of an existing signing identity')
    values = plistlib.loads(entitlements.read_bytes())
    team = values.get('com.apple.developer.team-identifier', '')
    app_id = values.get('com.apple.application-identifier', '')
    groups = values.get('keychain-access-groups', [])
    if (not team or not app_id.startswith(team + '.') or '*' in app_id or not groups
            or any(not isinstance(group, str) or '*' in group for group in groups)):
        raise RuntimeError('concrete application/team and Keychain access group entitlements required')
    app = Path(build) / (name + '.app')
    contents = app / 'Contents'
    (contents / 'MacOS').mkdir(parents=True)
    executable = contents / 'MacOS' / name
    shutil.copy2(binary, executable)
    shutil.copy2(profile, contents / 'embedded.provisionprofile')
    with (contents / 'Info.plist').open('wb') as file:
        plistlib.dump({'CFBundleExecutable': name, 'CFBundleIdentifier': app_id[len(team) + 1:],
                      'CFBundlePackageType': 'APPL', 'CFBundleVersion': '1', 'CFBundleShortVersionString': '1.0'} | (info_extra or {}), file)
    # Do not print local identity details, profile contents or signing diagnostics.
    commands = [
        ['codesign', '--force', '--sign', identity, '--entitlements', str(entitlements),
         '--options', 'runtime', '--timestamp=none', str(app)],
        ['codesign', '--verify', '--strict', str(app)],
    ]
    for command in commands:
        try:
            # A local signing-key authorization prompt may need operator input.
            result = subprocess.run(command, capture_output=True, timeout=180)
        except subprocess.TimeoutExpired:
            raise RuntimeError('local signing timed out; check the system Keychain prompt') from None
        if result.returncode:
            raise RuntimeError('authorized probe signing/verification failed (details withheld)')
    return executable


def keychain_result(result):
    if result.returncode == 0:
        try:
            value = json.loads(result.stdout)
            required = {'roundtrip', 'duplicate_did_not_replace', 'wrong_key_id_rejected',
                        'wrong_purpose_rejected', 'new_warehouse_isolated',
                        'non_sync_this_device_only_attributes', 'delete_then_missing'}
            checks = value.get('native_checks', {})
            if (value.get('keychain_roundtrip') is True and isinstance(checks, dict)
                    and all(checks.get(name) is True for name in required)):
                return 'PASS', 'PASS'
        except (ValueError, AttributeError):
            pass
    # Never store arbitrary probe stderr or confuse locked/missing keys with signing.
    match = re.fullmatch(r'keychain unavailable status=(-?\d+)\n?', result.stderr)
    if result.returncode == 2 and match:
        status = int(match[1])
        return ('BLOCKED_SIGNING' if status == -34018 else 'FAIL'), f'OSStatus {status}'
    return 'FAIL', 'unexpected probe failure'


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--report', type=Path)
    parser.add_argument('--signing-identity')
    parser.add_argument('--entitlements', type=Path)
    parser.add_argument('--provisioning-profile', type=Path)
    args = parser.parse_args()
    if sys.platform != 'darwin':
        raise RuntimeError('RM1 requires native Darwin; no platform skip or plaintext fallback')
    package = str(ROOT / 'packages/relay-security')
    with tempfile.TemporaryDirectory(prefix='oha-rm1-build-') as build:
        swift_output = run(['swift', 'test', '--package-path', package, '--scratch-path', build])
        swift_tests = verify_swift_execution(swift_output)
        binary = Path(subprocess.check_output(['swift', 'build', '--package-path', package,
            '--scratch-path', build, '--show-bin-path'], cwd=ROOT, text=True).strip()) / 'RelayCryptoProbe'
        junit = Path(build) / 'pytest.xml'
        run([sys.executable, '-m', 'pytest', '-q', '-c', '/dev/null', '--noconftest', '-o', 'addopts=',
             '-p', 'no:cacheprovider', '--junitxml', str(junit), 'scripts/relay_tests'],
            env=pytest_environment(binary))
        test_counts = verify_pytest_execution(junit)
        sdk = subprocess.check_output(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path'], text=True).strip()
        run(['xcrun', 'swiftc', '-typecheck', '-parse-as-library', '-target', 'arm64-apple-ios17.0-simulator',
             '-sdk', sdk, '-module-name', 'RelaySecurity',
             *map(str, sorted((ROOT / 'packages/relay-security/Sources/RelaySecurity').glob('*.swift')))])
        keychain_binary = signed_keychain_probe(binary, build, args.signing_identity,
                                                args.entitlements, args.provisioning_profile)
        gate = subprocess.run([str(keychain_binary), '--synthetic-probe'],
                              input='{"synthetic":true,"action":"keychain"}',
                              capture_output=True, text=True, timeout=30)
        native_keychain, status = keychain_result(gate)
        cleanup = native_cleanup_required(gate)
        if cleanup:
            native_keychain, status = 'FAIL', 'synthetic item cleanup required'
        r03 = native_keychain
        from sqlcipher3 import dbapi2 as cipher
        connection = cipher.connect(':memory:')
        try:
            cipher_version = connection.execute('PRAGMA cipher_version').fetchone()[0]
        finally:
            connection.close()
        report = {
            'scope': 'RM1 native synthetic only', 'model_calls': 0, 'railway_actions': 0,
            'platform': {'os': platform.mac_ver()[0], 'arch': platform.machine(),
                         'python': platform.python_version(), 'sqlcipher': cipher_version},
            'dependencies': {name: version(name) for name in ['pyhpke', 'cryptography', 'rfc8785', 'sqlcipher3']},
            'python_tests_executed': test_counts,
            'swift_tests_executed': swift_tests,
            'R01': 'PASS', 'R02': 'PASS', 'R04': 'PASS', 'R03': r03, 'keychain_status': status,
            'signed_probe_requested': bool(args.signing_identity),
            'keychain_native_roundtrip': native_keychain,
            'result': 'PASS' if r03 == 'PASS' else ('FAIL' if r03 == 'FAIL' else 'PARTIAL'),
            'limits': ['iOS 17 target typecheck is not signed device execution',
                       'Keychain lock/access-denial paths use OSStatus injection; no physical keybag lock claimed',
                       'Graphical screen lock does not establish protected-data unavailability on macOS',
                       'DB/WAL scan covers synthetic sentinel bytes, not all metadata',
                       'No real HealthKit, model calls, or Railway deployment'],
        }
        if cleanup:
            report['synthetic_cleanup_required'] = cleanup
        if args.report:
            args.report.write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
        print(json.dumps(report, ensure_ascii=False))
        # R03 is the foundation adapter gate: actual signed access/isolation/delete
        # plus exercised fail-closed OSStatus paths. Runtime pause/retry belongs to RM3.
        # A graphical screen-lock experiment is not a Keychain availability oracle.
        return 0 if r03 == 'PASS' else (1 if r03 == 'FAIL' else 2)


if __name__ == '__main__':
    sys.exit(main())
