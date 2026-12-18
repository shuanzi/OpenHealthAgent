"""选择本机可用的 iPhone 模拟器并运行 HealthBridge 测试。"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid


ROOT = Path(__file__).resolve().parents[1]
IOS_RUNTIME = re.compile(
    r"com\.apple\.CoreSimulator\.SimRuntime\.iOS-(\d+)-(\d+)(?:-(\d+))?(-[A-Za-z].*)?"
)
UDID = re.compile(r"[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}")


def valid_udid(value: object) -> bool:
    if not isinstance(value, str) or not UDID.fullmatch(value):
        return False
    return str(uuid.UUID(value)) == value.lower()


def destination_override() -> str:
    raw = os.environ.get("IOS_SIMULATOR_DESTINATION", "")
    if not raw.isprintable():
        raise ValueError("IOS_SIMULATOR_DESTINATION 不能包含换行或控制字符")
    destination = raw.strip()
    if not destination:
        return ""

    fields = {}
    for pair in destination.split(","):
        key, sep, value = pair.partition("=")
        if (
            sep != "="
            or key not in {"platform", "id", "name", "OS", "arch"}
            or key in fields
            or not value
            or value != value.strip()
        ):
            raise ValueError("IOS_SIMULATOR_DESTINATION 含无效或重复的字段")
        fields[key] = value
    if fields.get("platform") != "iOS Simulator":
        raise ValueError("IOS_SIMULATOR_DESTINATION 必须指定 platform=iOS Simulator")
    if ("id" in fields) == ("name" in fields):
        raise ValueError("IOS_SIMULATOR_DESTINATION 必须在 id 和 name 中二选一")
    if "id" in fields:
        if not valid_udid(fields["id"]):
            raise ValueError("IOS_SIMULATOR_DESTINATION 的 id 必须是标准 UUID")
        if "OS" in fields:
            raise ValueError("IOS_SIMULATOR_DESTINATION 仅按 name 选择时可指定 OS")
    if "OS" in fields and fields["OS"] != "latest":
        if not re.fullmatch(r"\d+(?:\.\d+){1,2}", fields["OS"], re.ASCII):
            raise ValueError("IOS_SIMULATOR_DESTINATION 的 OS 必须是两段或三段版本号或 latest")
    if "arch" in fields and fields["arch"] not in {"arm64", "x86_64"}:
        raise ValueError("IOS_SIMULATOR_DESTINATION 的 arch 必须是 arm64 或 x86_64")
    return destination


def select_iphone(inventory: dict) -> str:
    if not isinstance(inventory, dict) or not isinstance(inventory.get("devices"), dict):
        raise ValueError("simctl JSON 缺少有效的 devices 对象")

    candidates = []
    for runtime, devices in inventory["devices"].items():
        match = IOS_RUNTIME.fullmatch(runtime)
        if not match or not isinstance(devices, list):
            continue
        major, minor, patch, suffix = match.groups()
        version = (-int(major), -int(minor), -int(patch or 0))
        for device in devices:
            if not isinstance(device, dict) or device.get("isAvailable") is not True:
                continue
            udid = device.get("udid")
            if not valid_udid(udid):
                continue
            name = device.get("name") or ""
            model = device.get("deviceTypeIdentifier", name)
            if not isinstance(name, str) or not isinstance(model, str):
                continue
            if not re.match(r"^(?:com\.apple\.CoreSimulator\.SimDeviceType\.)?iPhone(?:[- ]|$)", model):
                continue
            special = bool(re.search(r"\b(Duo|SE)\b", model, re.IGNORECASE))
            candidates.append((version, bool(suffix), special, name, udid))

    if not candidates:
        raise ValueError("找不到可用的 iOS iPhone 模拟器")
    return min(candidates)[-1]


def resolve_ios_destination(simctl_json: Path | None = None) -> str:
    override = destination_override()
    if override:
        return override
    if simctl_json is not None:
        data = simctl_json.read_text(encoding="utf-8")
    else:
        result = subprocess.run(
            ["xcrun", "simctl", "list", "devices", "available", "-j"],
            capture_output=True, text=True,
        )
        if result.returncode:
            raise ValueError(f"xcrun simctl 失败（退出码 {result.returncode}）{result.stderr.strip()}")
        data = result.stdout
    try:
        inventory = json.loads(data)
    except json.JSONDecodeError as exc:
        raise ValueError(f"simctl JSON 无效，{exc}") from exc
    return f"platform=iOS Simulator,id={select_iphone(inventory)}"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    resolve = commands.add_parser("resolve-ios-destination")
    resolve.add_argument("--simctl-json", type=Path)
    commands.add_parser("ios-test", add_help=False)
    args, extra = parser.parse_known_args(argv)
    try:
        if args.command == "resolve-ios-destination":
            if extra:
                parser.error(f"未知参数 {' '.join(extra)}")
            print(resolve_ios_destination(args.simctl_json))
            return 0

        if extra[:1] == ["--"]:
            extra = extra[1:]
        if any(arg.partition("=")[0] == "-destination" for arg in extra):
            raise ValueError("不能追加 -destination，请改用 IOS_SIMULATOR_DESTINATION")
        command = [
            "xcodebuild", "test", "-project", "apps/ios-healthbridge/HealthBridge.xcodeproj",
            "-scheme", "HealthBridge", "-destination", resolve_ios_destination(), *extra,
        ]
        return subprocess.run(command, cwd=ROOT).returncode
    except (OSError, ValueError) as exc:
        print(f"错误：{exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
