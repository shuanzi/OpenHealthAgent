"""无 root 的卷身份门禁测试；不挂载卷、不创建 Railway 资源。"""
import importlib.util
from pathlib import Path
from types import SimpleNamespace
import uuid

import pytest

spec = importlib.util.spec_from_file_location('personal_volume_init', Path(__file__).resolve().parents[1] / 'deployment/railway/relay/init_volume.py')
volume = importlib.util.module_from_spec(spec)
spec.loader.exec_module(volume)


def uid():
    return str(uuid.uuid4())


def valid_environment(synthetic):
    config = SimpleNamespace(synthetic_only=synthetic, warehouse_id=uid(), volume_id=uid())
    prefix = 'RM5_INIT_EXPECTED_' if synthetic else 'OHA_PERSONAL_INIT_EXPECTED_'
    names = dict(PROJECT_NAME='openhealthagent-rm5-synthetic' if synthetic else 'personal-health-relay',
                 ENVIRONMENT_NAME='synthetic' if synthetic else 'personal', SERVICE_NAME='relay', VOLUME_MOUNT_PATH='/data')
    env = {'RAILWAY_'+name:value for name, value in names.items()}
    if not synthetic:
        env.update({prefix+name:value for name, value in names.items() if name != 'VOLUME_MOUNT_PATH'})
    for name in ('PROJECT_ID', 'ENVIRONMENT_ID', 'SERVICE_ID', 'VOLUME_ID'):
        env[prefix+name] = env['RAILWAY_'+name] = uid()
    env[prefix+'WAREHOUSE_ID'] = config.warehouse_id
    env[prefix+'QUEUE_VOLUME_ID'] = config.volume_id
    return config, env, prefix


@pytest.fixture(params=[True, False])
def environment(request):
    return valid_environment(request.param)


def test_explicit_environment_identity_accepted(environment):
    config, env, _ = environment
    volume.validate_environment(config, env)


@pytest.mark.parametrize('name', ['PROJECT_NAME', 'ENVIRONMENT_NAME', 'SERVICE_NAME', 'VOLUME_MOUNT_PATH',
                                  'PROJECT_ID', 'ENVIRONMENT_ID', 'SERVICE_ID', 'VOLUME_ID'])
@pytest.mark.parametrize('bad', ['', 'mismatch'])
def test_missing_or_mismatching_platform_identity_rejected(environment, name, bad):
    config, env, _ = environment
    env['RAILWAY_'+name] = bad
    with pytest.raises(ValueError):
        volume.validate_environment(config, env)


@pytest.mark.parametrize('name', ['PROJECT_ID', 'ENVIRONMENT_ID', 'SERVICE_ID', 'VOLUME_ID', 'WAREHOUSE_ID', 'QUEUE_VOLUME_ID'])
@pytest.mark.parametrize('bad', ['', 'not-a-uuid', 'AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA'])
def test_expected_ids_are_mandatory_canonical_and_bound(environment, name, bad):
    config, env, prefix = environment
    env[prefix+name] = bad
    if name.endswith('_ID') and name not in ('WAREHOUSE_ID', 'QUEUE_VOLUME_ID'):
        env['RAILWAY_'+name] = bad
    with pytest.raises(ValueError):
        volume.validate_environment(config, env)


@pytest.mark.parametrize('name,bad', [('PROJECT_NAME','openhealthagent-rm5-synthetic'), ('PROJECT_NAME','openhealthagent'),
    ('ENVIRONMENT_NAME','synthetic'), ('PROJECT_NAME',''), ('ENVIRONMENT_NAME',''), ('SERVICE_NAME',''), ('SERVICE_NAME','   ')])
def test_personal_forbidden_or_empty_names_rejected(name, bad):
    config, env, prefix = valid_environment(False)
    env.update({prefix+name:bad, 'RAILWAY_'+name:bad})
    with pytest.raises(ValueError):
        volume.validate_environment(config, env)


@pytest.mark.parametrize('name', ['PROJECT_NAME', 'ENVIRONMENT_NAME', 'SERVICE_NAME'])
def test_personal_expected_names_cannot_be_inferred_from_platform(name):
    config, env, prefix = valid_environment(False)
    del env[prefix+name]
    with pytest.raises(ValueError):
        volume.validate_environment(config, env)


def test_identity_guard_runs_before_any_filesystem_mutation(environment, monkeypatch):
    config, env, _ = environment
    monkeypatch.setattr(volume.os, 'geteuid', lambda: 0)
    monkeypatch.setattr(volume.RelayConfig, 'from_env', lambda: config)
    monkeypatch.setattr(volume.os, 'environ', env | {'RAILWAY_VOLUME_MOUNT_PATH':'/other'})
    monkeypatch.setattr(volume.os, 'open', lambda *a, **k: pytest.fail('identity must reject before filesystem'))
    with pytest.raises(ValueError):
        volume.initialize()
