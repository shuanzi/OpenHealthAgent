from __future__ import annotations

import json
import os
import re
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Dict, Mapping, Optional


class ConfigError(ValueError):
    """Raised when health-server configuration violates guardrails."""


def _parse_bool(value: str) -> bool:
    return value.strip().lower() in {"1", "true", "yes", "on"}


def _parse_allowed_devices(raw: str) -> Dict[str, str]:
    if raw is None:
        raise ConfigError("allowed devices must be JSON or device_id:secret pairs")
    if raw == "":
        return {}
    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError:
        devices: Dict[str, str] = {}
        for item in raw.split(","):
            if not item.strip():
                continue
            device_id, separator, secret = item.partition(":")
            if not separator:
                raise ConfigError("allowed devices must be JSON or device_id:secret pairs")
            device_id = device_id.strip()
            secret = secret.strip()
            if not device_id or not secret:
                raise ConfigError("allowed device ids and secrets must be non-empty strings")
            devices[device_id] = secret
        return devices
    if not isinstance(parsed, dict):
        raise ConfigError("allowed devices JSON must be an object")
    devices: Dict[str, str] = {}
    for device_id, secret in parsed.items():
        if (
            not isinstance(device_id, str)
            or not isinstance(secret, str)
            or not device_id.strip()
            or not secret.strip()
        ):
            raise ConfigError("allowed device ids and secrets must be non-empty strings")
        devices[device_id] = secret
    return devices


@dataclass
class HealthServerConfig:
    db_path: Path
    environment: str = "dev"
    encryption_mode: str = "plaintext"
    allow_plaintext_storage: bool = False
    allowed_devices: Mapping[str, str] = field(default_factory=dict, repr=False)
    openclaw_webhook_url: Optional[str] = None
    openclaw_context_token: Optional[str] = field(default=None, repr=False)
    inbox_dir: Path = Path("inbox")
    log_level: str = "INFO"
    hmac_window_seconds: int = 300
    deployment_profile: str = "local"
    db_key: str = field(default="", repr=False)
    warehouse_id: str = ""

    @property
    def secure_storage(self) -> bool:
        return self.encryption_mode == "sqlcipher"

    def __post_init__(self) -> None:
        self.db_path = Path(self.db_path)
        if self.openclaw_context_token is not None:
            self.openclaw_context_token = self.openclaw_context_token.strip()
        self.inbox_dir = Path(self.inbox_dir)
        if not self.inbox_dir.is_absolute():
            self.inbox_dir = self.db_path.parent / self.inbox_dir
        self.environment = self.environment.lower()
        self.encryption_mode = self.encryption_mode.lower()
        self.log_level = self.log_level.upper()

    @classmethod
    def from_env(cls) -> "HealthServerConfig":
        return cls(
            deployment_profile=os.getenv("HEALTH_SERVER_DEPLOYMENT_PROFILE", "local"),
            db_key=os.getenv("HEALTH_SERVER_DB_KEY", ""),
            warehouse_id=os.getenv("HEALTH_SERVER_WAREHOUSE_ID", ""),
            db_path=Path(os.getenv("HEALTH_SERVER_DB_PATH", "var/health-server/health.db")),
            environment=os.getenv("HEALTH_SERVER_ENV", "dev"),
            encryption_mode=os.getenv("HEALTH_SERVER_ENCRYPTION_MODE", "plaintext"),
            allow_plaintext_storage=_parse_bool(
                os.getenv("HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE", "false")
            ),
            allowed_devices=_parse_allowed_devices(os.getenv("HEALTH_SERVER_ALLOWED_DEVICES", "")),
            openclaw_webhook_url=os.getenv("HEALTH_SERVER_OPENCLAW_WEBHOOK_URL") or None,
            openclaw_context_token=os.getenv("HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN") or None,
            inbox_dir=Path(os.getenv("HEALTH_SERVER_INBOX_DIR", "inbox")),
            log_level=os.getenv("HEALTH_SERVER_LOG_LEVEL", "INFO"),
            hmac_window_seconds=int(os.getenv("HEALTH_SERVER_HMAC_WINDOW_SECONDS", "300")),
        )

    def validate(self) -> "HealthServerConfig":
        if self.environment not in {"dev", "test", "prod", "production"}:
            raise ConfigError("environment must be dev, test, prod, or production")
        if self.encryption_mode not in {"plaintext", "sqlcipher"}:
            raise ConfigError("encryption_mode must be plaintext or sqlcipher")
        if self.encryption_mode == "plaintext":
            if self.environment in {"prod", "production"}:
                raise ConfigError("plaintext storage is forbidden in production")
            if not self.allow_plaintext_storage:
                raise ConfigError(
                    "plaintext storage in dev/test requires allow_plaintext_storage=true"
                )
        if self.secure_storage:
            if (self.deployment_profile != "railway-secure-synthetic" or self.environment != "test"
                    or self.allow_plaintext_storage or not re.fullmatch(r"[0-9a-f]{64}", self.db_key)):
                raise ConfigError("invalid encrypted storage configuration")
            if self.db_key in [*self.allowed_devices.values(), self.openclaw_context_token]:
                raise ConfigError("database key must be a separate credential")
            try:
                if str(uuid.UUID(self.warehouse_id)) != self.warehouse_id:
                    raise ValueError()
            except (ValueError, AttributeError):
                raise ConfigError("invalid warehouse identity") from None
        elif self.db_key or self.warehouse_id or self.deployment_profile == "railway-secure-synthetic":
            raise ConfigError("encrypted settings require encrypted storage")
        if self.openclaw_context_token is not None and not self.openclaw_context_token:
            raise ConfigError("openclaw_context_token must be a non-empty string")
        for device_id, secret in self.allowed_devices.items():
            if (
                not isinstance(device_id, str)
                or not isinstance(secret, str)
                or not device_id.strip()
                or not secret.strip()
            ):
                raise ConfigError("allowed device ids and secrets must be non-empty strings")
        if self.hmac_window_seconds <= 0:
            raise ConfigError("hmac_window_seconds must be positive")
        return self
