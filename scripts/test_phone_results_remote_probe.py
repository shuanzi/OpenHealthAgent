import json
from pathlib import Path
import subprocess
import sys
import uuid

import pytest

from phone_results_remote_probe import check, prepare


PRIVATE = 'http://relay.railway.internal:8080'
PUBLIC = 'https://rm5-isolated.up.railway.app'


@pytest.fixture
def control(tmp_path):
    warehouse, volume = (str(uuid.uuid4()) for _ in range(2))
    directory = tmp_path / 'scope'
    prepare(directory, warehouse, volume)
    return json.loads((directory / 'probe-plan.json').read_bytes())


@pytest.mark.parametrize(('phase', 'origin'), [
    ('private', PUBLIC),
    ('public', PRIVATE),
    ('public', 'https://rm5-isolated.up.railway.app:443'),
    ('public', 'https://rm5-isolated.up.railway.app.evil.test'),
    ('public', PUBLIC + '/'),
    ('private', 'http://other.railway.internal:8080'),
])
def test_probe_refuses_phase_or_endpoint_mismatch_before_a_request(control, phase, origin):
    def unexpected(*args):
        pytest.fail('invalid control input sent a request')
    with pytest.raises(ValueError):
        check(control, phase, origin, exchange=unexpected)


def test_probe_refuses_a_control_result_bound_to_another_envelope(control):
    control['ownership']['other_epoch']['result'] = control['ownership']['owner']['result']
    def unexpected(*args):
        pytest.fail('invalid control input sent a request')
    with pytest.raises(ValueError):
        check(control, 'private', PRIVATE, exchange=unexpected)


def test_mac_cli_accepts_a_canonical_preallocated_warehouse_and_rejects_uppercase():
    script = Path(__file__).with_name('phone_results_mac_session.py')
    help_text = subprocess.check_output([sys.executable, str(script), '--help'], text=True)
    assert '--warehouse-id' in help_text
    proc = subprocess.run([sys.executable, str(script), '--origin', PUBLIC,
                           '--native-build', '/nonexistent', '--output', '/nonexistent',
                           '--reviewed-sha', 'bad', '--warehouse-id', '94D6626E-3E0F-4CF4-BB48-5649C346BF7E'],
                          capture_output=True, text=True)
    assert proc.returncode == 2 and 'invalid valid_uuid value' in proc.stderr


def test_public_cannot_publish_before_private_has_prepared_the_controls(control):
    calls = []
    def empty_queue(origin, method, path, body, fields):
        calls.append((method, path))
        if path == '/healthz':
            return 200, b'{"status":"ok"}', None
        if method == 'GET':
            return 404, b'{"error":"relay_request_rejected"}', 'no-store'
        pytest.fail('public wrote before private evidence existed')
    with pytest.raises(ValueError):
        check(control, 'public', PUBLIC, exchange=empty_queue)
    assert len(calls) > 1


def test_private_cannot_reseed_the_same_committed_control_plan(control):
    def existing_queue(origin, method, path, body, fields):
        assert method == 'GET'
        if path == '/healthz':
            return 200, b'{"status":"ok"}', None
        return 200, b'{"status":"committed"}', None
    with pytest.raises(ValueError):
        check(control, 'private', PRIVATE, exchange=existing_queue)
