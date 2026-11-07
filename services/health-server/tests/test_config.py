from __future__ import annotations

import pytest

from health_server.config import ConfigError, HealthServerConfig, _parse_allowed_devices
from health_server.database import initialize_database


def test_plaintext_storage_is_rejected_in_production(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="prod",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
    )

    with pytest.raises(ConfigError, match="plaintext"):
        config.validate()


def test_plaintext_storage_requires_explicit_dev_test_allow_flag(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=False,
    )

    with pytest.raises(ConfigError, match="allow_plaintext_storage"):
        config.validate()


def test_plaintext_storage_is_allowed_only_when_test_mode_explicitly_allows_it(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
    )

    assert config.validate() is config


def test_relative_inbox_dir_is_resolved_under_database_directory(tmp_path):
    config = HealthServerConfig(
        db_path=tmp_path / "state" / "health.db",
        inbox_dir="inbox",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
    )

    assert config.inbox_dir == tmp_path / "state" / "inbox"


@pytest.mark.parametrize("token", ["", "   "])
def test_openclaw_context_token_rejects_blank_values(tmp_path, token):
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        openclaw_context_token=token,
    )

    with pytest.raises(ConfigError, match="openclaw_context_token"):
        config.validate()


@pytest.mark.parametrize(
    "allowed_devices",
    [{"iphone-1": ""}, {"": "device-secret"}, {"iphone-1": None}, {None: "device-secret"}],
)
def test_allowed_devices_require_non_empty_ids_and_secrets(tmp_path, allowed_devices):
    config = HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices=allowed_devices,
    )

    with pytest.raises(ConfigError, match="allowed device"):
        config.validate()


@pytest.mark.parametrize(
    "raw_allowed_devices",
    [
        '{"iphone-1": null}',
        '{"": "device-secret"}',
        '{"iphone-1": ""}',
        ":device-secret",
        "iphone-1:",
        None,
    ],
)
def test_allowed_devices_parser_rejects_empty_or_null_values(raw_allowed_devices):
    with pytest.raises(ConfigError, match="allowed device"):
        _parse_allowed_devices(raw_allowed_devices)


@pytest.mark.parametrize("env", ["prod", "production"])
@pytest.mark.parametrize("allow", [True, False])
def test_production_plaintext_forbidden(tmp_path, env, allow):
    with pytest.raises(ConfigError):
        initialize_database(HealthServerConfig(
            tmp_path / "bad.db", environment=env, allow_plaintext_storage=allow
        ))
    assert not (tmp_path / "bad.db").exists()


def test_plain_cloud_profile_still_requires_explicit_encryption_mode(monkeypatch):
    from health_server.railway_runtime import load_config
    monkeypatch.setenv("HEALTH_SERVER_ENV", "test")
    monkeypatch.setenv("HEALTH_SERVER_DEPLOYMENT_PROFILE", "railway-synthetic")
    monkeypatch.setenv("HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE", "true")
    monkeypatch.delenv("HEALTH_SERVER_ENCRYPTION_MODE", raising=False)
    with pytest.raises(ConfigError, match="invalid synthetic profile"):
        load_config()
