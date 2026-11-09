#!/usr/bin/env python3
"""Run isolated, synthetic physical-iPhone lifecycle checks. No Railway or model access."""
from __future__ import annotations

import argparse
import copy
from datetime import datetime, timezone
import fnmatch
import json
from pathlib import Path
import plistlib
import subprocess
import time
import uuid

BUNDLE = "local.openhealthagent.rm4synthetic.HealthBridge"
UNIT = "HealthBridgeTests/RelayDeviceLifecycleTests/testProductionQueueLifecycle"
UI = "HealthBridgeUITests/HealthBridgeUITests/testPhysicalProductionQueueForegroundBackgroundAndRelaunch"
APP_IDS = {BUNDLE, "local.openhealthagent.rm4synthetic.HealthBridgeUITests.xctrunner"}
TEST_IDS = {"local.openhealthagent.rm4synthetic.HealthBridgeTests",
            "local.openhealthagent.rm4synthetic.HealthBridgeUITests"}


def validate_identity(bundle: str, signed: dict, profile: dict) -> None:
    if bundle not in APP_IDS:
        raise ValueError("Refusing to install an app outside the isolated synthetic bundle IDs")
    team = signed.get("com.apple.developer.team-identifier")
    identity = signed.get("application-identifier")
    if not team or identity != team + "." + bundle:
        raise ValueError("Signed application identity does not match the isolated bundle")
    if signed.get("com.apple.security.application-groups"):
        raise ValueError("Synthetic host must not use shared app containers")
    groups = signed.get("keychain-access-groups", [identity])
    if not groups or any(group != identity for group in groups):
        raise ValueError("Synthetic host must only access its own default Keychain group")
    entitlements = profile.get("Entitlements", {})
    if not fnmatch.fnmatchcase(identity, entitlements.get("application-identifier", "")):
        raise ValueError("Provisioning profile does not authorize the signed application")
    if any(not any(fnmatch.fnmatchcase(group, allowed) for allowed in entitlements.get("keychain-access-groups", []))
           for group in groups):
        raise ValueError("Provisioning profile does not authorize the default Keychain group")
    expiration = profile.get("ExpirationDate")
    if not isinstance(expiration, datetime) or expiration.replace(tzinfo=timezone.utc) <= datetime.now(timezone.utc):
        raise ValueError("Development provisioning profile is expired or missing")


def validate_products(products: Path, config: dict) -> list[dict]:
    """Gate installation before any device runner is launched, including all dependent apps."""
    products = products.resolve()
    apps: set[Path] = set()
    for target_name in ("HealthBridgeTests", "HealthBridgeUITests"):
        target = config[target_name]
        host = target["TestHostPath"].replace("__TESTROOT__", str(products))
        paths = [target["TestHostPath"], target["TestBundlePath"], *target.get("DependentProductPaths", [])]
        if target.get("UITargetAppPath"):
            paths.append(target["UITargetAppPath"])
        for raw in paths:
            raw = raw.replace("__TESTROOT__", str(products)).replace("__TESTHOST__", host)
            path = Path(raw).resolve()
            if "__" in raw or not path.is_relative_to(products) or not path.exists():
                raise ValueError("Test product path is unresolved or outside the selected products")
            if path.suffix == ".xctest":
                if plistlib.loads((path / "Info.plist").read_bytes()).get("CFBundleIdentifier") not in TEST_IDS:
                    raise ValueError("Unexpected test bundle identity")
            app = next((parent for parent in (path, *path.parents) if parent.suffix == ".app"), None)
            if app is None:
                raise ValueError("Test product is not hosted in an isolated app")
            apps.add(app)
    profiles = []
    observed = set()
    for app in sorted(apps):
        bundle = plistlib.loads((app / "Info.plist").read_bytes()).get("CFBundleIdentifier")
        if bundle not in APP_IDS:
            raise ValueError("Refusing ordinary HealthBridge or another app before device installation")
        subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], capture_output=True, check=True)
        signed = plistlib.loads(subprocess.run(["codesign", "-d", "--entitlements", ":-", str(app)],
                                               capture_output=True, check=True).stdout)
        profile = plistlib.loads(subprocess.run(["security", "cms", "-D", "-i", str(app / "embedded.mobileprovision")],
                                                capture_output=True, check=True).stdout)
        validate_identity(bundle, signed, profile)
        observed.add(bundle)
        profiles.append(profile)
    if observed != APP_IDS:
        raise ValueError("Both isolated app and UI runner must be present")
    return profiles


def observation_checks(values: dict) -> dict:
    expected = {"foreground_early", "background_early", "background_late", "after_foreground", "after_relaunch"}
    if values.keys() != expected:
        return {}
    newest = lambda tag: max(values[tag]["queue_mtimes"])
    return {
        "foreground_retry_observed": newest("background_early") > newest("foreground_early"),
        "no_retry_during_background": values["background_early"]["queue_mtimes"] == values["background_late"]["queue_mtimes"],
        "retry_resumed_after_foreground": newest("after_foreground") > newest("background_late"),
        "retry_after_relaunch_observed": newest("after_relaunch") > newest("after_foreground"),
    }


def device_json(device: str, output: Path, *command: str) -> dict:
    with output.with_suffix(".log").open("w") as log:
        subprocess.run(["xcrun", "devicectl", "device", *command, "--device", device,
                        "--json-output", str(output), "--timeout", "15"],
                       stdout=log, stderr=subprocess.STDOUT, check=True)
    value = json.loads(output.read_text())
    if value.get("error"):
        raise RuntimeError("Device operation failed; inspect local log")
    return value["result"]


def queue_metadata(device: str, output: Path) -> list[dict]:
    return device_json(device, output, "info", "files", "--domain-type", "appDataContainer",
                       "--domain-identifier", BUNDLE, "--subdirectory",
                       "Library/Application Support/HealthBridge/relay-outbox")["files"]


def run(args: argparse.Namespace) -> dict:
    args.output.mkdir(parents=True, exist_ok=False)
    report = {"status": "RUNNING", "phase": args.phase, "data_class": "synthetic",
              "model_calls": 0, "railway_operations": 0}
    report_path = args.output / "result.json"
    report_path.write_text(json.dumps(report, indent=2) + "\n")
    runner: Path | None = None
    process: subprocess.Popen | None = None
    try:
        products = args.derived_data / "Build" / "Products"
        candidates = list(products.glob("HealthBridge_iphoneos*.xctestrun"))
        if len(candidates) != 1:
            raise RuntimeError("Exactly one fresh HealthBridge device test product is required")
        config = copy.deepcopy(plistlib.loads(candidates[0].read_bytes()))
        profiles = validate_products(products, config)
        details = device_json(args.device, args.output / "device.json", "info", "details")
        hardware = details["hardwareProperties"]
        if hardware.get("reality") != "physical" or hardware.get("deviceType") != "iPhone":
            raise RuntimeError("Physical iPhone required")
        if any(hardware["udid"] not in profile.get("ProvisionedDevices", []) for profile in profiles):
            raise ValueError("Current physical device is not authorized by every app profile")
        report["isolated_signed_products_verified"] = True
        destination = "platform=iOS,id=" + hardware["udid"]
        observe = args.phase == "observe"
        if observe:
            config["HealthBridgeUITests"].setdefault("EnvironmentVariables", {})["RM4_DEVICE_LIFECYCLE_UI"] = "1"
        else:
            host = config["HealthBridgeTests"]
            host.setdefault("EnvironmentVariables", {})["RM4_DEVICE_LIFECYCLE_PHASE"] = args.phase
            host["CommandLineArguments"] = ["--ui-test-state", "onboarding"]
        # Keep __TESTROOT__ resolution next to the original products.
        runner = products / ("RM4Lifecycle-" + str(uuid.uuid4()) + ".xctestrun")
        runner.write_bytes(plistlib.dumps(config))
        command = ["xcodebuild", "test-without-building", "-xctestrun", str(runner),
                   "-destination", destination, "-parallel-testing-enabled", "NO",
                   "-only-testing:" + (UI if observe else UNIT),
                   "-resultBundlePath", str(args.output / "tests.xcresult")]
        log_path = args.output / "tests.log"
        values: dict[str, dict] = {}
        name = args.tracked_entry
        if observe:
            initial = queue_metadata(args.device, args.output / "before.json")
            if not name:
                entries = [f["name"] for f in initial if f["name"] != "owner.plist"]
                if len(entries) != 1:
                    raise RuntimeError("Expected one prepared batch; use --tracked-entry for an explicit rerun")
                name = entries[0]

        def capture(tag: str) -> dict:
            files = queue_metadata(args.device, args.output / (tag + ".json"))
            file = next(f for f in files if f["name"] == name)
            # Scheduling chooses the next due item, not necessarily the original seeded batch.
            # Observe every batch so a retry of another item cannot be missed in either phase.
            value = {"mtime": file["metadata"]["lastModDate"], "present": True, "entry_count": len(files),
                     "queue_mtimes": sorted(f["metadata"]["lastModDate"] for f in files if f["name"] != "owner.plist")}
            print(tag, json.dumps(value), flush=True)
            return value

        foreground = background = None
        started = time.monotonic()
        with log_path.open("w") as log:
            process = subprocess.Popen(command, stdout=log, stderr=subprocess.STDOUT)
            while process.poll() is None:
                text = log_path.read_text()
                now = time.monotonic()
                if now - started > 600:
                    raise TimeoutError("Device test exceeded ten minutes; synthetic cleanup journal retained")
                if observe:
                    if foreground is None and "RM4_LIFECYCLE_FOREGROUND_READY" in text:
                        foreground = now
                    if background is None and "RM4_LIFECYCLE_BACKGROUND_READY" in text:
                        background = now
                    if foreground is not None and now - foreground >= 5 and "foreground_early" not in values:
                        values["foreground_early"] = capture("foreground_early")
                    if background is not None and now - background >= 5 and "background_early" not in values:
                        values["background_early"] = capture("background_early")
                    if background is not None and now - background >= 63 and "background_late" not in values:
                        values["background_late"] = capture("background_late")
                        if "RM4_LIFECYCLE_BACKGROUND_END" in log_path.read_text():
                            raise RuntimeError("Background metadata capture missed its observation window")
                    if "RM4_LIFECYCLE_FOREGROUND_RESUMED_READY" in text and "after_foreground" not in values:
                        values["after_foreground"] = capture("after_foreground")
                        if "RM4_LIFECYCLE_TERMINATING" in log_path.read_text():
                            raise RuntimeError("Foreground capture occurred after process termination began")
                time.sleep(0.2)
        report["exit_code"] = process.returncode
        text = log_path.read_text()
        if observe:
            if "RM4_LIFECYCLE_RELAUNCH_DONE" in text:
                values["after_relaunch"] = capture("after_relaunch")
            checks = observation_checks(values)
            report.update(observations=values, checks=checks)
            passed = process.returncode == 0 and len(checks) == 4 and all(checks.values())
        else:
            marker = {"prepare": "RM4_DEVICE_LIFECYCLE_PREPARED", "verify": "RM4_DEVICE_LIFECYCLE_QUEUE_AND_IDENTITY_RETAINED",
                      "cleanup": "RM4_DEVICE_LIFECYCLE_CLEANED"}[args.phase]
            passed = process.returncode == 0 and marker in text
        report["status"] = "PASS" if passed else "FAIL"
    except Exception as error:
        report.update(status="FAIL", error_type=type(error).__name__)
        raise
    finally:
        if process is not None and process.poll() is None:
            process.terminate()
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
        if runner:
            runner.unlink(missing_ok=True)
        report_path.write_text(json.dumps(report, indent=2) + "\n")
    return report


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--derived-data", type=Path, required=True)
    parser.add_argument("--phase", choices=["prepare", "observe", "verify", "cleanup"], required=True)
    parser.add_argument("--output", type=Path, required=True, help="New local evidence directory")
    parser.add_argument("--tracked-entry", help="Public synthetic batch filename for rerunning observation")
    result = run(parser.parse_args())
    print(json.dumps(result), flush=True)
    raise SystemExit(0 if result["status"] == "PASS" else 1)
