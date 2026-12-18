"""后台运行本机构建命令，并串行执行 HealthBridge 模拟器测试。"""

from __future__ import annotations

import argparse
from contextlib import contextmanager
import fcntl
import json
import math
import os
from pathlib import Path
import pwd
import re
import shutil
import signal
import stat
import subprocess
import sys
import time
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


def wrap_background_command(
    command: list[str], *, no_taskpolicy: bool = False, platform: str | None = None
) -> list[str]:
    if platform is None:
        platform = sys.platform
    if no_taskpolicy or platform != "darwin":
        return list(command)
    policy = shutil.which("taskpolicy")
    if not policy:
        policy = "/usr/sbin/taskpolicy"
        if not os.path.isfile(policy) or not os.access(policy, os.X_OK):
            raise ValueError("找不到 taskpolicy；如需绕过请显式传 --no-taskpolicy")
    return [policy, "-b", "--", *command]


def resolve_lock_path(override: str | None = None) -> Path:
    raw = override if override is not None else os.environ.get("OHA_IOS_SIM_LOCK_FILE", "")
    if not raw.isprintable():
        raise ValueError("--lock-file 或 OHA_IOS_SIM_LOCK_FILE 不能包含控制字符")
    if raw.strip():
        return Path(raw)
    if override is not None:
        raise ValueError("--lock-file 不能为空")
    home = Path(pwd.getpwuid(os.getuid()).pw_dir)
    if sys.platform == "darwin":
        return home / "Library/Caches/OpenHealthAgent/ios-simulator.lock"
    return home / ".cache/openhealthagent/ios-simulator.lock"


def validate_timeout(seconds: float | None) -> None:
    if seconds is not None and (not math.isfinite(seconds) or seconds < 0):
        raise ValueError("--lock-timeout 必须是有限非负秒数")


def lock_slot(fd: int, timeout_seconds: float | None) -> None:
    flags = fcntl.LOCK_EX | fcntl.LOCK_NB
    try:
        fcntl.flock(fd, flags)
        return
    except BlockingIOError:
        if timeout_seconds == 0:
            raise TimeoutError("iOS 模拟器锁已被占用") from None

    print("iOS 模拟器锁已被占用，等待释放…", file=sys.stderr, flush=True)
    if timeout_seconds is None:
        fcntl.flock(fd, fcntl.LOCK_EX)
        return

    deadline = time.monotonic() + timeout_seconds
    # 即使超时小于 50 ms，也要在截止前有机会重试。
    interval = min(0.05, timeout_seconds / 4)
    while (remaining := deadline - time.monotonic()) > 0:
        time.sleep(min(interval, remaining))
        if time.monotonic() >= deadline:
            break
        try:
            fcntl.flock(fd, flags)
            return
        except BlockingIOError:
            continue
    raise TimeoutError("iOS 模拟器锁超时，仍被占用")


@contextmanager
def acquire_slot_lock(lock_path: Path, timeout_seconds: float | None = None):
    validate_timeout(timeout_seconds)
    lock_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd = os.open(lock_path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        info = os.fstat(fd)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_uid != os.getuid()
            or stat.S_IMODE(info.st_mode) != 0o600
        ):
            raise ValueError("iOS 模拟器锁必须是当前用户拥有、权限为 0600 的普通文件")
        lock_slot(fd, timeout_seconds)
        yield fd
    finally:
        # 子进程继承同一打开文件描述，最后一个持有者关闭时才释放锁。
        os.close(fd)


def stop_process_group(proc: subprocess.Popen) -> None:
    try:
        os.killpg(proc.pid, signal.SIGTERM)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            # 组长可能先于其余成员退出。回收组长后仍需检查整个进程组。
            proc.poll()
            os.killpg(proc.pid, 0)
            time.sleep(0.05)
        os.killpg(proc.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    proc.wait()


def run_ios_test(command: list[str], lock_fd: int) -> int:
    interrupted = None

    def request_stop(signum, frame):
        nonlocal interrupted
        interrupted = interrupted or signum

    previous = {}
    try:
        for sig in (signal.SIGTERM, signal.SIGINT):
            previous[sig] = signal.signal(sig, request_stop)
        proc = subprocess.Popen(command, cwd=ROOT, pass_fds=(lock_fd,), start_new_session=True)
        while interrupted is None:
            try:
                status = proc.wait(timeout=0.2)
            except subprocess.TimeoutExpired:
                continue
            if interrupted is None:
                return status
        stop_process_group(proc)
        return 128 + interrupted
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)


def run_local(command: str, extra: list[str]) -> int:
    no_taskpolicy = False
    lock_file = None
    timeout = None
    # 只解析前置选项，子命令及其参数（包括同名标志）原样保留。
    while extra:
        option, sep, value = extra[0].partition("=")
        if extra[0] == "--":
            extra = extra[1:]
            break
        if extra[0] == "--no-taskpolicy":
            no_taskpolicy = True
            extra = extra[1:]
            continue
        if command != "ios-test" or option not in {"--lock-file", "--lock-timeout"}:
            break
        extra = extra[1:]
        if not sep:
            if not extra or (option == "--lock-file" and extra[0].startswith("-")):
                raise ValueError(f"{option} 缺少参数")
            value, extra = extra[0], extra[1:]
        if option == "--lock-file":
            lock_file = value
        else:
            try:
                timeout = float(value)
            except ValueError:
                raise ValueError("--lock-timeout 必须是有限非负秒数") from None
            validate_timeout(timeout)

    if command == "run-bg":
        if not extra or not extra[0].strip():
            raise ValueError("run-bg 需要指定目标命令")
        return subprocess.run(wrap_background_command(extra, no_taskpolicy=no_taskpolicy)).returncode

    if any(arg.partition("=")[0] == "-destination" for arg in extra):
        raise ValueError("不能追加 -destination，请改用 IOS_SIMULATOR_DESTINATION")
    path = resolve_lock_path(lock_file)
    xcodebuild = [
        "xcodebuild", "test", "-project", "apps/ios-healthbridge/HealthBridge.xcodeproj",
        "-scheme", "HealthBridge", "-destination", resolve_ios_destination(), *extra,
    ]
    with acquire_slot_lock(path, timeout) as lock_fd:
        wrapped = wrap_background_command(xcodebuild, no_taskpolicy=no_taskpolicy)
        return run_ios_test(wrapped, lock_fd)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    resolve = commands.add_parser("resolve-ios-destination")
    resolve.add_argument("--simctl-json", type=Path)
    commands.add_parser("run-bg", add_help=False)
    commands.add_parser("ios-test", add_help=False)
    args, extra = parser.parse_known_args(argv)
    try:
        if args.command == "resolve-ios-destination":
            if extra:
                parser.error(f"未知参数 {' '.join(extra)}")
            print(resolve_ios_destination(args.simctl_json))
            return 0

        return run_local(args.command, extra)
    except (OSError, ValueError) as exc:
        print(f"错误：{exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
