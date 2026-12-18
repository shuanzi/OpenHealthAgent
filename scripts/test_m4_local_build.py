import json
import subprocess
from pathlib import Path
from unittest.mock import patch

import pytest

import m4_local_build as build


IOS = "com.apple.CoreSimulator.SimRuntime.iOS-"
MODEL = "com.apple.CoreSimulator.SimDeviceType."
A = "A0000000-0000-4000-8000-00000000000a"
B = "B0000000-0000-4000-8000-000000000002"
C = "C0000000-0000-4000-8000-000000000003"
DEST = f"platform=iOS Simulator,id={B}"


def phone(udid, name="iPhone 17", **fields):
    return {"name": name, "udid": udid, "isAvailable": True, **fields}


@pytest.fixture(autouse=True)
def clear_override(monkeypatch):
    monkeypatch.delenv("IOS_SIMULATOR_DESTINATION", raising=False)


@pytest.mark.parametrize("destination", [
    DEST,
    DEST + ",arch=arm64",
    "platform=iOS Simulator,name=iPhone 17",
    "platform=iOS Simulator,name=iPhone 17,OS=27.2",
    "platform=iOS Simulator,name=iPhone 17,OS=27.2,arch=arm64",
    "platform=iOS Simulator,name=iPhone 17,OS=26.4.1,arch=x86_64",
    "platform=iOS Simulator,name=iPhone 17,OS=latest",
])
def test_destination_override_skips_discovery(destination, monkeypatch, tmp_path, capsys):
    monkeypatch.setenv("IOS_SIMULATOR_DESTINATION", f"  {destination}  ")
    args = ["resolve-ios-destination", "--simctl-json", str(tmp_path / "missing")]
    assert build.main(args) == 0
    assert capsys.readouterr().out == destination + "\n"


@pytest.mark.parametrize("override", [
    "garbage", f"platform=iOS,id={B}", f"generic/platform=iOS,id={B}",
    "platform=iOS Simulator", "platform=iOS Simulator,name=  ",
    "platform=iOS Simulator,id=bogus,name=iPhone 17",
    "platform=iOS Simulator,id=bogus",
    DEST + ",name=iPhone 17", DEST + ",OS=27.2", DEST + ",OS=latest",
    DEST + ",arch=armv7",
    "platform=iOS Simulator,name=iPhone 17,arch=amd64",
    "platform=iOS Simulator,name=iPhone 17,OS=garbage",
    "platform=iOS Simulator,name=iPhone 17,OS=27",
    "platform=iOS Simulator,name=iPhone 17,OS=27.2.0.1",
    "platform=iOS Simulator,name= iPhone 17",
    "platform=iOS Simulator,name=iPhone 17 ,OS=latest",
    f"platform=iOS Simulator,id= {B}", f"platform=iOS Simulator,id={B.replace('-', '')}",
    DEST + "\n", "\r" + DEST, DEST + ",name=iPhone\t17", DEST + "\x1b",
    DEST + ",name=iPhone\n17", DEST + ",platform=iOS Simulator",
    DEST + ",OS=", DEST + ",=value", DEST + ",broken", DEST + ",",
])
def test_invalid_override_fails_before_discovery_or_build(override, monkeypatch, capsys):
    monkeypatch.setenv("IOS_SIMULATOR_DESTINATION", override)
    with patch.object(subprocess, "run") as run:
        for command in ("resolve-ios-destination", "ios-test"):
            assert build.main([command]) != 0
            output = capsys.readouterr()
            assert not output.out
            assert "IOS_SIMULATOR_DESTINATION" in output.err
        run.assert_not_called()


@pytest.mark.parametrize("override", ["", "   "])
def test_latest_available_iphone(override, monkeypatch, tmp_path, capsys):
    monkeypatch.setenv("IOS_SIMULATOR_DESTINATION", override)
    devices = {
        IOS + "17-5": [phone(A)],
        IOS + "26-4": [phone(C)],
        IOS + "27-2": [phone(B, "Custom", deviceTypeIdentifier=MODEL + "iPhone-18")],
        IOS + "27-3": [
            phone(A, "iPad Pro"),
            phone(A, isAvailable=False),
            phone(A, isAvailable="false"),
            phone(A, isAvailable=1),
            {"name": "iPhone 18", "isAvailable": True},
            phone("   "),
            phone("not a UDID"),
        ],
        "com.apple.CoreSimulator.SimRuntime.watchOS-30-1": [phone(A)],
    }
    path = tmp_path / "devices.json"
    path.write_text(json.dumps({"devices": devices}))
    assert build.main(["resolve-ios-destination", "--simctl-json", str(path)]) == 0
    assert capsys.readouterr().out == DEST + "\n"


@pytest.mark.parametrize("model", [
    MODEL + "iPad-mini-A20-Pro", MODEL + "Apple-Watch-iPhone-17", "", None,
])
def test_device_type_takes_priority_over_renamed_device(model):
    devices = [
        phone(A, "iPhone 01", deviceTypeIdentifier=model),
        phone(B, "iPhone 17", deviceTypeIdentifier=MODEL + "iPhone-17"),
    ]
    assert build.select_iphone({"devices": {IOS + "27-2": devices}}) == B


@pytest.mark.parametrize("udid", ["not a UDID", A + "\n", A + "\r", " " + A, A.replace("-", "")])
def test_no_valid_udid_fails_closed(udid, tmp_path, capsys):
    path = tmp_path / "devices.json"
    path.write_text(json.dumps({"devices": {IOS + "27-2": [phone(udid)]}}))
    assert build.main(["resolve-ios-destination", "--simctl-json", str(path)]) != 0
    output = capsys.readouterr()
    assert not output.out
    assert "iPhone" in output.err


def test_numeric_versions_and_base_runtime_priority():
    devices = {
        IOS + "27-2-iPhone19-4": [phone(A)],
        IOS + "27-2": [phone(B, "iPhone SE")],
    }
    assert build.select_iphone({"devices": devices}) == B
    devices[IOS + "27-10-1-iPhone19-4"] = [phone(C)]
    devices[IOS + "27-10"] = [phone(A)]
    assert build.select_iphone({"devices": devices}) == C


def test_stable_model_name_and_udid_order():
    phones = [
        phone(A, "iPhone Duo"),
        phone(A, "iPhone SE (3rd generation)"),
        phone(A, "iPhone Ultra Max"),
        phone(C, "iPhone Ultra"),
        phone(B, "iPhone Ultra"),
    ]
    for order in (phones, phones[::-1]):
        assert build.select_iphone({"devices": {IOS + "27-2": order}}) == B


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
@pytest.mark.parametrize("extra", [
    ["-destination", f"platform=iOS,id={A}"], [f"-destination=platform=iOS,id={A}"],
])
def test_ios_test_rejects_extra_destination(separator, extra, monkeypatch, capsys):
    monkeypatch.setenv("IOS_SIMULATOR_DESTINATION", DEST)
    with patch.object(subprocess, "run") as run:
        assert build.main(["ios-test", *separator, "-quiet", *extra]) != 0
        run.assert_not_called()
    assert "IOS_SIMULATOR_DESTINATION" in capsys.readouterr().err


@pytest.mark.parametrize("separator", [[], ["--"]])
def test_ios_test_forwards_args_and_exit_code(separator, monkeypatch):
    monkeypatch.setenv("IOS_SIMULATOR_DESTINATION", DEST)
    extra = ["-derivedDataPath", "/tmp/with spaces", "-destination-timeout", "30", "-quiet"]
    with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 65)) as run:
        assert build.main(["ios-test", *separator, *extra]) == 65
    run.assert_called_once_with(
        ["xcodebuild", "test", "-project", "apps/ios-healthbridge/HealthBridge.xcodeproj",
         "-scheme", "HealthBridge", "-destination", DEST, *extra],
        cwd=Path(__file__).resolve().parents[1],
    )
