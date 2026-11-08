"""Prevent acceptance false positives; no native signing simulated as success."""
import importlib.util
from pathlib import Path
from subprocess import CompletedProcess

import pytest

spec = importlib.util.spec_from_file_location('rm1_runner', Path(__file__).resolve().parents[1] / 'rm1_local_check.py')
runner = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runner)


def test_inherited_pytest_selection_is_removed(monkeypatch):
    monkeypatch.setenv('PYTEST_ADDOPTS', '--collect-only -k missing')
    monkeypatch.setenv('PYTEST_PLUGINS', 'untrusted')
    env = runner.pytest_environment('/synthetic-probe')
    assert 'PYTEST_ADDOPTS' not in env and 'PYTEST_PLUGINS' not in env
    assert env['PYTEST_DISABLE_PLUGIN_AUTOLOAD'] == '1'


def test_empty_skipped_or_missing_module_reports_fail(tmp_path):
    report = tmp_path / 'results.xml'
    for contents in ['<testsuites/>', '<testsuites><testcase classname="test_rm1_crypto"/></testsuites>',
                     '<testsuites><testcase classname="test_rm1_crypto"><skipped/></testcase></testsuites>']:
        report.write_text(contents)
        with pytest.raises(RuntimeError): runner.verify_pytest_execution(report)


@pytest.mark.parametrize('status,expected', [(-34018, 'BLOCKED_SIGNING'), (-25308, 'FAIL'), (-25300, 'FAIL')])
def test_keychain_failure_classification(status, expected):
    result = CompletedProcess([], 2, '', f'keychain unavailable status={status}\n')
    assert runner.keychain_result(result)[0] == expected


def test_partial_signing_input_rejected(tmp_path):
    with pytest.raises(RuntimeError):
        runner.signed_keychain_probe(tmp_path / 'probe', tmp_path, 'a' * 40, None, None)


def test_signing_packages_the_just_built_probe(tmp_path, monkeypatch):
    import plistlib
    binary=tmp_path/'just-built';binary.write_bytes(b'SYNTHETIC_BUILD')
    profile=tmp_path/'test.provisionprofile';profile.write_bytes(b'SYNTHETIC_PROFILE')
    entitlements=tmp_path/'test.plist'
    entitlements.write_bytes(plistlib.dumps({
        'com.apple.application-identifier':'SYNTHETIC.local.probe',
        'com.apple.developer.team-identifier':'SYNTHETIC',
        'keychain-access-groups':['SYNTHETIC.local.probe'],
    }))
    calls=[]
    def fake_run(command, **kwargs):
        calls.append(command)
        return CompletedProcess(command,0,b'',b'')
    monkeypatch.setattr(runner.subprocess,'run',fake_run)
    probe=runner.signed_keychain_probe(binary,tmp_path,'a'*40,entitlements,profile)
    assert probe.read_bytes()==b'SYNTHETIC_BUILD'
    contents=probe.parent.parent
    assert (contents/'embedded.provisionprofile').read_bytes()==b'SYNTHETIC_PROFILE'
    assert plistlib.loads((contents/'Info.plist').read_bytes())['CFBundleIdentifier']=='local.probe'
    assert calls[0][:3]==['codesign','--force','--sign']
    assert calls[1][:3]==['codesign','--verify','--strict']
    # Only validates packaging/control flow; does not count as a native signing pass.
