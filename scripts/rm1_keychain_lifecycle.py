"""Run the freshly built, signed synthetic probe across a manual Mac lock/unlock.

No UI automation, existing key identifiers, private key export or Keychain unlock.
The native probe owns its random item and deletes it before returning.
"""
import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from rm1_local_check import ROOT, run, signed_keychain_probe


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--signing-identity', required=True)
    parser.add_argument('--entitlements', type=Path, required=True)
    parser.add_argument('--provisioning-profile', type=Path, required=True)
    parser.add_argument('--report', type=Path, required=True)
    args = parser.parse_args()
    if sys.platform != 'darwin':
        raise RuntimeError('Native Darwin required')
    if args.report.exists():
        raise RuntimeError('Use a new report path; historical evidence must not be overwritten')
    with tempfile.TemporaryDirectory(prefix='oha-rm1-lifecycle-') as build:
        package = str(ROOT / 'packages/relay-security')
        run(['swift', 'build', '--package-path', package, '--scratch-path', build])
        binary = Path(subprocess.check_output(['swift', 'build', '--package-path', package,
            '--scratch-path', build, '--show-bin-path'], cwd=ROOT, text=True).strip()) / 'RelayCryptoProbe'
        probe = signed_keychain_probe(binary, build, args.signing_identity,
                                      args.entitlements, args.provisioning_profile)
        events = []
        report = {'scope': 'RM1 native signed Keychain lifecycle', 'synthetic_only': True,
                  'model_calls': 0, 'railway_actions': 0, 'probe_exit_code': None, 'events': events}
        with args.report.open('x') as file:
            json.dump(report, file, indent=2)
        # JSONL is flushed by the native probe. Wait for ready_for_manual_lock
        # before asking the operator to lock; never infer success from a reply.
        with subprocess.Popen([str(probe), '--synthetic-keychain-lifecycle'],
                              stdout=subprocess.PIPE, text=True) as process:
            for line in process.stdout:
                event = json.loads(line)
                events.append(event)
                # Preserve the random cleanup scope even if the operator aborts.
                args.report.write_text(json.dumps(report, indent=2) + '\n')
                print(json.dumps(event), flush=True)
            code = process.wait()
        report['probe_exit_code'] = code
        args.report.write_text(json.dumps(report, indent=2) + '\n')
        return code if code else (0 if events and events[-1].get('screen_lock_experiment') == 'PASS' else 1)


if __name__ == '__main__':
    sys.exit(main())
