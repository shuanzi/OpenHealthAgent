from __future__ import annotations

import pytest

from health_server.config import ConfigError, HealthServerConfig, _parse_allowed_devices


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
