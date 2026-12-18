import json
import subprocess
from pathlib import Path
from unittest.mock import patch

import pytest

import m4_local_build as build


IOS = "com.apple.CoreSimulator.SimRuntime.iOS-"


def phone(udid, name="iPhone 17", **fields):
    return {"name": name, "udid": udid, "isAvailable": True, **fields}


@pytest.fixture(autouse=True)
def clear_override(monkeypatch):
    monkeypatch.delenv("IOS_SIMULATOR_DESTINATION", raising=False)


def test_destination_override_skips_discovery(monkeypatch, tmp_path, capsys):
    monkeypatch.setenv("IOS_SIMULATOR_DESTINATION", "  platform=iOS Simulator,id=X  ")
    args = ["resolve-ios-destination", "--simctl-json", str(tmp_path / "missing")]
    assert build.main(args) == 0
    assert capsys.readouterr().out == "platform=iOS Simulator,id=X\n"


@pytest.mark.parametrize("override", ["", "   "])
def test_latest_available_iphone(override, monkeypatch, tmp_path, capsys):
    monkeypatch.setenv("IOS_SIMULATOR_DESTINATION", override)
    devices = {
        IOS + "17-5": [phone("old")],
        IOS + "26-4": [phone("older")],
        IOS + "27-2": [
            phone("winner", "Custom", deviceTypeIdentifier="com.apple.CoreSimulator.SimDeviceType.iPhone-18")
        ],
        IOS + "27-3": [
            phone("tablet", "iPad Pro"),
            phone("off", isAvailable=False),
            phone("string", isAvailable="false"),
            phone("number", isAvailable=1),
            {"name": "iPhone 18", "isAvailable": True},
            phone("   "),
        ],
        "com.apple.CoreSimulator.SimRuntime.watchOS-30-1": [phone("watch")],
    }
    path = tmp_path / "devices.json"
    path.write_text(json.dumps({"devices": devices}))
    assert build.main(["resolve-ios-destination", "--simctl-json", str(path)]) == 0
    assert capsys.readouterr().out == "platform=iOS Simulator,id=winner\n"


def test_numeric_versions_and_base_runtime_priority():
    devices = {
        IOS + "27-2-iPhone19-4": [phone("suffix")],
        IOS + "27-2": [phone("base", "iPhone SE")],
    }
    assert build.select_iphone({"devices": devices}) == "base"
    devices[IOS + "27-10-1-iPhone19-4"] = [phone("new")]
    devices[IOS + "27-10"] = [phone("older")]
    assert build.select_iphone({"devices": devices}) == "new"


def test_stable_model_name_and_udid_order():
    phones = [
        phone("duo", "iPhone Duo"),
        phone("se", "iPhone SE (3rd generation)"),
        phone("A", "iPhone Ultra Max"),
        phone("C", "iPhone Ultra"),
        phone("B", "iPhone Ultra"),
    ]
    for order in (phones, phones[::-1]):
        assert build.select_iphone({"devices": {IOS + "27-2": order}}) == "B"


@pytest.mark.parametrize(
    "data, error", [('{"devices": {}}', "iPhone"), ("{", "JSON"), ("[]", "JSON")]
)
def test_invalid_or_empty_inventory(data, error, tmp_path, capsys):
    path = tmp_path / "devices.json"
    path.write_text(data)
    assert build.main(["resolve-ios-destination", "--simctl-json", str(path)]) != 0
    output = capsys.readouterr()
    assert not output.out
    assert error in output.err


def test_simctl_failure_stops_before_build(capsys):
    failure = subprocess.CompletedProcess([], 9, "", "unavailable")
    with patch.object(subprocess, "run", return_value=failure) as run:
        assert build.main(["ios-test"]) != 0
    run.assert_called_once_with(
        ["xcrun", "simctl", "list", "devices", "available", "-j"], capture_output=True, text=True
    )
    output = capsys.readouterr()
    assert not output.out
    assert "simctl" in output.err and "unavailable" in output.err


@pytest.mark.parametrize("separator", [[], ["--"]])
def test_ios_test_forwards_args_and_exit_code(separator, monkeypatch):
    dest = "platform=iOS Simulator,id=test"
    monkeypatch.setenv("IOS_SIMULATOR_DESTINATION", dest)
    extra = ["-derivedDataPath", "/tmp/with spaces", "-quiet"]
    with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 65)) as run:
        assert build.main(["ios-test", *separator, *extra]) == 65
    run.assert_called_once_with(
        ["xcodebuild", "test", "-project", "apps/ios-healthbridge/HealthBridge.xcodeproj",
         "-scheme", "HealthBridge", "-destination", dest, *extra],
        cwd=Path(__file__).resolve().parents[1],
    )
