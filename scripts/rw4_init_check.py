"""Exercise RW4 bootstrap against disposable root-owned Linux mounts, offline."""
from pathlib import Path
import subprocess
import uuid

ROOT = Path(__file__).resolve().parents[1]


def main():
    for role, image, mount in [('server', 'server', '/data'), ('receiver', 'integration', '/data/db')]:
        volume = 'oha-rw4-init-' + uuid.uuid4().hex[:12]
        subprocess.run(['docker', 'volume', 'create', volume], check=True, capture_output=True)
        try:
            base = ['docker', 'run', '--rm', '--platform', 'linux/amd64',
                '--network', 'none', '--read-only', '--user', '0:0', '--cap-drop', 'ALL',
                '--cap-add', 'CHOWN', '--cap-add', 'FOWNER', '--cap-add', 'DAC_OVERRIDE',
                '--cap-add', 'SETUID', '--cap-add', 'SETGID', '--security-opt', 'no-new-privileges',
                '--tmpfs', '/tmp:rw,mode=1777',
                '--mount', f'type=bind,src={ROOT}/deployment/railway/test-only/rw4_init_cases.py,dst=/checks.py,readonly',
                '-e', 'RW4_INIT_TEST_ONLY=1']
            for mode in ('full', 'reset-only', 'probe-readonly', 'probe-no-mount'):
                mounts = [] if mode == 'probe-no-mount' else ['--mount',
                    f'type=volume,src={volume},dst={mount},volume-nocopy' + (',readonly' if mode == 'probe-readonly' else '')]
                subprocess.run([*base, *mounts, f'openhealthagent-rw4-{image}:local',
                    'python', '/checks.py', role, mode], check=True, timeout=180)
        finally:
            subprocess.run(['docker', 'volume', 'rm', volume], check=True, capture_output=True)
    print('PASS bootstrap volumes removed; no Railway actions')


if __name__ == '__main__':
    main()
