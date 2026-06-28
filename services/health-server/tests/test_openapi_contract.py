from __future__ import annotations

from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[3]
MOBILE_ENDPOINTS = [
    ("/api/v1/mobile/ingest-batch", "post"),
    ("/api/v1/mobile/sync-status", "get"),
]
REQUIRED_HMAC_SCHEMES = {
    "DeviceIdHeader": "X-Device-Id",
    "DeviceTimestampHeader": "X-Timestamp",
    "DeviceHmac": "X-Signature",
}


def load_openapi_contract(relative_path: str):
    return yaml.safe_load((ROOT / relative_path).read_text(encoding="utf-8"))


def assert_mobile_hmac_headers(contract):
    schemes = contract["components"]["securitySchemes"]
    for scheme_name, header_name in REQUIRED_HMAC_SCHEMES.items():
        scheme = schemes[scheme_name]
        assert scheme["type"] == "apiKey"
        assert scheme["in"] == "header"
        assert scheme["name"] == header_name

    for path, method in MOBILE_ENDPOINTS:
        security = contract["paths"][path][method]["security"]
        assert any(
            all(scheme_name in requirement for scheme_name in REQUIRED_HMAC_SCHEMES)
            for requirement in security
        )


def test_root_openapi_declares_full_mobile_hmac_header_set():
    assert_mobile_hmac_headers(load_openapi_contract("contracts/openapi_mvp.yaml"))


def test_packaged_openapi_declares_full_mobile_hmac_header_set():
    assert_mobile_hmac_headers(
        load_openapi_contract("mvp_task_package/contracts/openapi_mvp.yaml")
    )
