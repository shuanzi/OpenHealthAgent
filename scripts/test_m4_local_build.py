import json
import os
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import Mock, patch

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
def clear_override(monkeypatch, tmp_path):
    monkeypatch.delenv("IOS_SIMULATOR_DESTINATION", raising=False)
    monkeypatch.setenv("OHA_IOS_SIM_LOCK_FILE", str(tmp_path / "ios.lock"))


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
    with patch.object(subprocess, "run") as run, patch.object(build, "acquire_slot_lock") as lock:
        for command in ("resolve-ios-destination", "ios-test"):
            assert build.main([command]) != 0
            output = capsys.readouterr()
            assert not output.out
            assert "IOS_SIMULATOR_DESTINATION" in output.err
        run.assert_not_called()
        lock.assert_not_called()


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
    with patch.object(subprocess, "run") as run, patch.object(build, "acquire_slot_lock") as lock:
        assert build.main(["ios-test", *separator, "-quiet", *extra]) != 0
        run.assert_not_called()
        lock.assert_not_called()
    assert "IOS_SIMULATOR_DESTINATION" in capsys.readouterr().err


@pytest.mark.parametrize("separator", [[], ["--"]])
def test_ios_test_forwards_args_and_exit_code(separator, monkeypatch):
    monkeypatch.setenv("IOS_SIMULATOR_DESTINATION", DEST)
    extra = ["-derivedDataPath", "/tmp/with spaces", "-destination-timeout", "30", "-quiet"]
    with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 65)) as run:
        assert build.main(["ios-test", "--no-taskpolicy", *separator, *extra]) == 65
    run.assert_called_once_with(
        ["xcodebuild", "test", "-project", "apps/ios-healthbridge/HealthBridge.xcodeproj",
         "-scheme", "HealthBridge", "-destination", DEST, *extra],
        cwd=Path(__file__).resolve().parents[1],
    )


def test_background_policy_lookup_and_opt_out(monkeypatch):
    command = ["swift", "test", "--filter", "Core"]
    with patch.object(build.shutil, "which", return_value="/bin/taskpolicy") as which:
        assert build.wrap_background_command(command, platform="linux") == command
        assert build.wrap_background_command(command, platform="darwin", no_taskpolicy=True) == command
        which.assert_not_called()
        assert build.wrap_background_command(command, platform="darwin") == [
            "/bin/taskpolicy", "-b", "--", *command,
        ]
        which.assert_called_once_with("taskpolicy")

    monkeypatch.setattr(build.shutil, "which", lambda name: None)
    monkeypatch.setattr(os.path, "isfile", lambda path: path == "/usr/sbin/taskpolicy")
    monkeypatch.setattr(os, "access", lambda path, mode: mode == os.X_OK)
    assert build.wrap_background_command(command, platform="darwin") == [
        "/usr/sbin/taskpolicy", "-b", "--", *command,
    ]
    monkeypatch.setattr(os, "access", lambda path, mode: False)
    with pytest.raises(ValueError, match="--no-taskpolicy"):
        build.wrap_background_command(command, platform="darwin")


@pytest.mark.parametrize("separator", [[], ["--"]])
def test_run_bg_preserves_child_options_and_status(monkeypatch, separator):
    monkeypatch.setattr(sys, "platform", "darwin")
    monkeypatch.setattr(build.shutil, "which", lambda name: "/test/taskpolicy")
    child = ["swift", "test", "--filter", "two words", "--help", "--no-taskpolicy", "--"]
    with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 23)) as run:
        assert build.main(["run-bg", *separator, *child]) == 23
        run.assert_called_once_with(["/test/taskpolicy", "-b", "--", *child])
        run.reset_mock()
        assert build.main(["run-bg", "--no-taskpolicy", *separator, *child]) == 23
        run.assert_called_once_with(child)


@pytest.mark.parametrize("options", [[], ["--"], ["--no-taskpolicy", "--"]])
def test_empty_run_bg_fails(options, capsys):
    with patch.object(subprocess, "run") as run:
        assert build.main(["run-bg", *options]) != 0
        run.assert_not_called()
    assert capsys.readouterr().err


@pytest.mark.parametrize("separator", [[], ["--"]])
def test_ios_test_policy_and_leading_options(tmp_path, monkeypatch, separator):
    monkeypatch.setattr(sys, "platform", "darwin")
    monkeypatch.setattr(build.shutil, "which", lambda name: "/test/taskpolicy")
    monkeypatch.setenv("IOS_SIMULATOR_DESTINATION", DEST)
    path = tmp_path / "nested" / "custom.lock"
    extra = ["-only-testing:HealthBridgeTests/AppShellTests", "--lock-timeout", "4",
             "--no-taskpolicy", "--lock-file=child"]
    options = ["--lock-file=" + str(path), "--lock-timeout", "0"]
    with patch.object(subprocess, "run", return_value=subprocess.CompletedProcess([], 7)) as run:
        assert build.main(["ios-test", *options, *separator, *extra]) == 7
        run.assert_called_once_with(
            ["/test/taskpolicy", "-b", "--", "xcodebuild", "test", "-project",
             "apps/ios-healthbridge/HealthBridge.xcodeproj", "-scheme", "HealthBridge",
             "-destination", DEST, *extra],
            cwd=build.ROOT,
        )
    assert path.is_file() and not (tmp_path / "ios.lock").exists()


@pytest.mark.parametrize("options", [
    ["--lock-timeout", "-1"], ["--lock-timeout=nan"], ["--lock-timeout", "inf"],
    ["--lock-timeout"], ["--lock-file"], ["--lock-file="], ["--lock-file", "a\nb"],
])
def test_bad_lock_options_fail_before_discovery(options, capsys):
    with patch.object(subprocess, "run") as run, patch.object(build, "acquire_slot_lock") as lock:
        assert build.main(["ios-test", *options]) != 0
        run.assert_not_called()
        lock.assert_not_called()
    assert capsys.readouterr().err


def test_lock_path_environment_and_default(monkeypatch, capsys):
    monkeypatch.setenv("OHA_IOS_SIM_LOCK_FILE", "  ")
    assert build.slot_lock_path(None) == (
        Path(tempfile.gettempdir()) / f"openhealth-ios-simulator-{os.getuid()}.lock"
    )
    monkeypatch.setenv("OHA_IOS_SIM_LOCK_FILE", "bad\n")
    with patch.object(subprocess, "run") as run:
        assert build.main(["ios-test"]) != 0
        run.assert_not_called()
    assert capsys.readouterr().err


def test_slot_rejects_symlink_and_foreign_owner(tmp_path):
    path = tmp_path / "real"
    path.touch()
    link = tmp_path / "link"
    link.symlink_to(path)
    with pytest.raises(OSError):
        with build.acquire_slot_lock(link):
            pytest.fail("不应锁定符号链接")
    foreign = Mock(st_mode=path.stat().st_mode, st_uid=os.getuid() + 1)
    with patch.object(os, "fstat", return_value=foreign), pytest.raises(ValueError):
        with build.acquire_slot_lock(path):
            pytest.fail("不应锁定其他用户的文件")


def test_slot_released_on_exception_without_replacing_inode(tmp_path):
    path = tmp_path / "slot"
    with pytest.raises(RuntimeError):
        with build.acquire_slot_lock(path, 0):
            inode = path.stat().st_ino
            raise RuntimeError
    with build.acquire_slot_lock(path, 0):
        assert path.stat().st_ino == inode


def read_line(stream):
    assert select.select([stream], [], [], 10)[0], "子进程未按时发出信号"
    line = stream.readline()
    assert line
    return line


@pytest.mark.parametrize("wait_options", [[], ["--lock-timeout=10"]])
def test_ios_test_serializes_processes_and_retains_inode(tmp_path, monkeypatch, wait_options):
    fake = tmp_path / "xcodebuild"
    fake.write_text(
        f"#!{sys.executable}\n"
        "import sys, time\n"
        "print(time.monotonic_ns(), flush=True)\n"
        "sys.stdin.readline()\n"
        "print(time.monotonic_ns(), flush=True)\n"
    )
    fake.chmod(0o700)
    monkeypatch.setenv("PATH", str(tmp_path))
    monkeypatch.setenv("IOS_SIMULATOR_DESTINATION", DEST)
    path = tmp_path / "ios.lock"
    cmd = [sys.executable, build.__file__, "ios-test", "--no-taskpolicy"]
    pipes = dict(stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    with subprocess.Popen(cmd, **pipes) as first:
        start = int(read_line(first.stdout))
        inode = path.stat().st_ino
        for timeout in ("0", "0.15"):
            before = time.monotonic()
            result = subprocess.run(
                [*cmd, "--lock-file", str(path), "--lock-timeout", timeout],
                input="", capture_output=True, text=True, timeout=5,
            )
            assert time.monotonic() - before >= float(timeout)
            assert result.returncode != 0 and not result.stdout
            assert "占用" in result.stderr
            assert ("等待" in result.stderr) == (timeout != "0")
            assert path.stat().st_ino == inode

        with subprocess.Popen([*cmd, *wait_options], **pipes) as third:
            assert "等待" in read_line(third.stderr)
            assert not select.select([third.stdout], [], [], 0)[0]
            end, err = first.communicate("\n", timeout=5)
            assert first.returncode == 0, err
            times, err = third.communicate("\n", timeout=5)
            assert third.returncode == 0, err
            next_start, next_end = map(int, times.splitlines())
            assert start < int(end) < next_start < next_end
    assert path.stat().st_ino == inode
