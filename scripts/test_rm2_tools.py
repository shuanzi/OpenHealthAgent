"""Regression tests for RM2 validation entry points, with no Docker or network."""
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile

import pytest

import rm2_local_check
import relay_runtime_probe


@pytest.mark.parametrize('entry', ['rm2_local_check.py', 'relay_runtime_probe.py'])
@pytest.mark.parametrize('optimize_flag', [True, False])
def test_optimized_entry_fails_before_validation(tmp_path, entry, optimize_flag):
    root = Path(__file__).resolve().parents[1]
    env = os.environ | {'PATH': str(tmp_path), 'PYTHONPATH': str(root / 'services/health-server')}
    env.pop('PYTHONOPTIMIZE', None)
    cmd = [sys.executable]
    if optimize_flag:
        cmd.append('-O')
    else:
        env['PYTHONOPTIMIZE'] = '1'
    cmd.append(str(root / 'scripts' / entry))
    report = tmp_path / 'report.json'
    if entry == 'rm2_local_check.py':
        cmd.extend(['--report', str(report)])
    result = subprocess.run(cmd, input=b'', capture_output=True, env=env, timeout=10)
    assert result.returncode != 0
    assert b'requires non-optimized Python' in result.stderr
    assert b'PASS' not in result.stdout
    assert not report.exists()


def test_unknown_phase_cannot_start_probe(monkeypatch, capsys):
    monkeypatch.setattr(sys, 'stdin', io.StringIO('{"phase":"unexpected"}'))
    monkeypatch.setattr(relay_runtime_probe.urllib.request, 'urlopen',
                        lambda *args, **kwargs: pytest.fail('unexpected network request'))
    with pytest.raises(SystemExit, match='unknown relay probe phase'):
        relay_runtime_probe.main()
    assert 'PASS' not in capsys.readouterr().out


REPORT = b"""<testsuites><testsuite tests="4" failures="0" errors="0" skipped="0">
<testcase classname="test_api" name="test_api_case"/>
<testcase classname="test_budget" name="test_budget_case"/>
<testcase classname="test_failures" name="test_failure_case"/>
<testcase classname="test_queue" name="test_queue_case"/>
</testsuite></testsuites>"""


def stub_validation(monkeypatch, report, exit_code=0):
    def invoke(command, **kwargs):
        assert command[:3] == ['docker', 'run', '--rm']
        return subprocess.CompletedProcess(command, exit_code, report, b'')

    monkeypatch.setattr(rm2_local_check.subprocess, 'run', invoke)


def test_validation_counts_executed_testcases(monkeypatch):
    stub_validation(monkeypatch, REPORT)
    assert rm2_local_check.run_unit_tests() == 4


@pytest.mark.parametrize('report,exit_code', [
    (REPORT, 1),
    (b'', 0),
    (b'44 passed', 0),
    (b'<testsuites/>', 0),
    (REPORT.replace(b'classname="test_queue"', b'classname="test_api"'), 0),
    (REPORT.replace(b'tests="4"', b'tests="44"'), 0),
    (REPORT.replace(b'name="test_api_case"/>', b'name="test_api_case"><skipped/></testcase>'), 0),
    (REPORT.replace(b'name="test_api_case"/>', b'name="test_api_case"><failure/></testcase>'), 0),
    (REPORT.replace(b'name="test_api_case"/>', b'name="test_api_case"><error/></testcase>'), 0),
])
def test_validation_rejects_incomplete_execution(monkeypatch, report, exit_code):
    stub_validation(monkeypatch, report, exit_code)
    with pytest.raises(RuntimeError, match='RM2'):
        rm2_local_check.run_unit_tests()


@pytest.mark.parametrize('missing_marker', [
    b'dual_stack_and_egress_pass', b'queue_integrity_pass', b'clean_runtime',
])
def test_missing_runtime_evidence_prevents_pass(monkeypatch, tmp_path, capsys, missing_marker):
    report = tmp_path / 'report.json'
    monkeypatch.setattr(sys, 'argv', ['rm2_local_check.py', '--report', str(report)])
    network = None
    initialized = False
    failed_check = False

    def fake_docker(command, **kwargs):
        nonlocal network, initialized, failed_check
        output, exit_code = b'', 0
        if command[1:3] == ['network', 'create']:
            network = command[-1]
        elif command[1:3] == ['network', 'inspect']:
            output = b'[{"Internal":true}]'
        elif command[1] == 'inspect':
            output = json.dumps([{'NetworkSettings': {'Networks': {network: {}}}}]).encode()
        elif command[1:3] == ['image', 'inspect']:
            output = b'[{"Id":"synthetic","Config":{"Cmd":["python","-m","health_server.relay_runtime"],"User":"10001:10001"}}]'
        elif command[1:3] == ['image', 'save']:
            with tarfile.open(command[4], 'w'):
                pass
        elif command[1] in ('exec', 'run') and 'python' in command and '-c' in command:
            code = command[-1].encode()
            marker = next(marker for marker in
                          (b'dual_stack_and_egress_pass', b'queue_integrity_pass', b'clean_runtime')
                          if marker in code)
            failed_check = marker == missing_marker
            output = b'' if failed_check else marker + b'\n'
        elif command[1] == 'run':
            if 'sh' in command:
                output = REPORT
            elif '/validation/runtime_probe.py' in command:
                output = b'{}'
            elif '--network' in command and command[command.index('--network')+1] == 'none' and command[-1] == rm2_local_check.RUNTIME:
                exit_code = 1
            elif command[-1] == 'init':
                exit_code = int(initialized)
                initialized = True
        return subprocess.CompletedProcess(command, exit_code, output, b'')

    monkeypatch.setattr(rm2_local_check.subprocess, 'run', fake_docker)
    with pytest.raises(RuntimeError, match='RM2 .*did not complete'):
        rm2_local_check.main()
    assert failed_check
    assert not report.exists()
    assert '"status": "PASS"' not in capsys.readouterr().out
