from argparse import Namespace
from datetime import datetime, timedelta, timezone
import json
import plistlib

import pytest

import rm4_iphone_lifecycle as check


def identities():
    identity = "TESTTEAM01." + check.BUNDLE
    signed = {"application-identifier": identity, "com.apple.developer.team-identifier": "TESTTEAM01"}
    profile = {"ExpirationDate": datetime.now(timezone.utc) + timedelta(days=1),
               "Entitlements": {"application-identifier": identity, "keychain-access-groups": ["TESTTEAM01.*"]}}
    return identity, signed, profile


def test_isolated_default_group_is_allowed_but_shared_groups_are_rejected():
    identity, signed, profile = identities()
    check.validate_identity(check.BUNDLE, signed, profile)
    signed["keychain-access-groups"] = [identity]
    check.validate_identity(check.BUNDLE, signed, profile)
    signed["keychain-access-groups"] = ["TESTTEAM01.local.openhealthagent.HealthBridge"]
    with pytest.raises(ValueError, match="Keychain"):
        check.validate_identity(check.BUNDLE, signed, profile)


def test_wrong_identity_expired_profile_and_shared_container_are_rejected():
    _, signed, profile = identities()
    with pytest.raises(ValueError, match="isolated"):
        check.validate_identity("local.openhealthagent.HealthBridge", signed, profile)
    signed["application-identifier"] = "TESTTEAM01.local.openhealthagent.HealthBridge"
    with pytest.raises(ValueError, match="identity"):
        check.validate_identity(check.BUNDLE, signed, profile)
    _, signed, profile = identities()
    profile["ExpirationDate"] = datetime.now(timezone.utc) - timedelta(seconds=1)
    with pytest.raises(ValueError, match="expired"):
        check.validate_identity(check.BUNDLE, signed, profile)
    _, signed, profile = identities()
    signed["com.apple.security.application-groups"] = ["group.synthetic.shared"]
    with pytest.raises(ValueError, match="shared"):
        check.validate_identity(check.BUNDLE, signed, profile)


def test_ordinary_app_is_rejected_before_device_contact_or_install(tmp_path, monkeypatch):
    products = tmp_path / "build" / "Build" / "Products"
    app = products / "Debug-iphoneos" / "HealthBridge.app"
    app.mkdir(parents=True)
    (app / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "local.openhealthagent.HealthBridge"}))
    targets = {}
    for target_name, bundle in [("HealthBridgeTests", "HealthBridgeTests"), ("HealthBridgeUITests", "HealthBridgeUITests")]:
        test = app / "PlugIns" / (bundle + ".xctest")
        test.mkdir(parents=True)
        (test / "Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": "local.openhealthagent.rm4synthetic." + bundle}))
        targets[target_name] = {"TestHostPath": "__TESTROOT__/Debug-iphoneos/HealthBridge.app",
                                "TestBundlePath": "__TESTHOST__/PlugIns/" + bundle + ".xctest"}
    (products / "HealthBridge_iphoneos-test.xctestrun").write_bytes(plistlib.dumps(targets))

    def forbidden(*args, **kwargs):
        pytest.fail("Must reject ordinary app before contacting device or launching any command")

    monkeypatch.setattr(check, "device_json", forbidden)
    monkeypatch.setattr(check.subprocess, "run", forbidden)
    monkeypatch.setattr(check.subprocess, "Popen", forbidden)
    args = Namespace(output=tmp_path / "evidence", derived_data=tmp_path / "build", phase="verify",
                     device="unused", tracked_entry=None)
    with pytest.raises(ValueError, match="ordinary"):
        check.run(args)
    assert json.loads((args.output / "result.json").read_text())["status"] == "FAIL"


def test_relaunch_cannot_mask_failure_to_resume_in_foreground():
    values = {name: {"queue_mtimes": [time]} for name, time in [
        ("foreground_early", "01"), ("background_early", "02"), ("background_late", "02"),
        ("after_foreground", "02"), ("after_relaunch", "04")]}
    checks = check.observation_checks(values)
    assert checks["retry_after_relaunch_observed"]
    assert not checks["retry_resumed_after_foreground"]
    values["after_foreground"]["queue_mtimes"] = ["03"]
    assert all(check.observation_checks(values).values())
    del values["after_foreground"]
    assert check.observation_checks(values) == {}
