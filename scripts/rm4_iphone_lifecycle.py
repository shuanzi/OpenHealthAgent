#!/usr/bin/env python3
"""Run isolated, synthetic physical-iPhone lifecycle checks. No Railway or model access."""
from __future__ import annotations

import argparse
import copy
import json
from pathlib import Path
import plistlib
import subprocess
import time
import uuid

BUNDLE = "local.openhealthagent.rm4synthetic.HealthBridge"
UNIT = "HealthBridgeTests/RelayDeviceLifecycleTests/testProductionQueueLifecycle"
UI = "HealthBridgeUITests/HealthBridgeUITests/testPhysicalProductionQueueForegroundBackgroundAndRelaunch"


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
        details = device_json(args.device, args.output / "device.json", "info", "details")
        hardware = details["hardwareProperties"]
        if hardware.get("reality") != "physical" or hardware.get("deviceType") != "iPhone":
            raise RuntimeError("Physical iPhone required")
        destination = "platform=iOS,id=" + hardware["udid"]
        products = args.derived_data / "Build" / "Products"
        candidates = list(products.glob("HealthBridge_iphoneos*.xctestrun"))
        if len(candidates) != 1:
            raise RuntimeError("Exactly one fresh HealthBridge device test product is required")
        config = copy.deepcopy(plistlib.loads(candidates[0].read_bytes()))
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
                time.sleep(0.2)
        report["exit_code"] = process.returncode
        text = log_path.read_text()
        if observe:
            if "RM4_LIFECYCLE_RELAUNCH_DONE" in text:
                values["after_relaunch"] = capture("after_relaunch")
            checks = {}
            if len(values) == 4:
                checks = {
                    "foreground_retry_observed": max(values["background_early"]["queue_mtimes"]) > max(values["foreground_early"]["queue_mtimes"]),
                    "no_retry_during_background": values["background_early"]["queue_mtimes"] == values["background_late"]["queue_mtimes"],
                    "retry_resumed_after_foreground": max(values["after_relaunch"]["queue_mtimes"]) > max(values["background_late"]["queue_mtimes"]),
                }
            report.update(observations=values, checks=checks)
            passed = process.returncode == 0 and len(checks) == 3 and all(checks.values())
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
