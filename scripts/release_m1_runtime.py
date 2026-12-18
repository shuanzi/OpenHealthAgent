#!/usr/bin/env python3
"""在 M4 从指定提交构建，向已配置的 M1 发布。只有 --deploy 会连接远端。"""
import argparse
from contextlib import ExitStack, contextmanager, closing
import ctypes
import fcntl
import hashlib
import http.client
import io
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import tempfile
import threading
import time


APP = "OpenHealthMac.app"
BUILD_TIMEOUT = 1800
MAC = "apps/macos-openhealth"
SERVER = "services/health-server"
SKILL = "packages/openhealth-agent-skill"
RELAY = "deployment/local/relay-mac"
LOCK = RELAY + "/runtime.lock"
CLI = "bin/openhealth-cli"
PYTHON = ".venv/bin/python3"
PAYLOAD = (SERVER, "contracts", RELAY, SKILL)
DEFAULTS = {
    "remote_root": "~/OpenHealthAgentPersonal",
    "app_dest": "/Applications/OpenHealthMac.app",
    "launch_agent_label": "local.openhealthagent.family.owner",
    "hermes_skill_link": "~/.hermes/skills/openhealth-personal-agent",
    "cli_wrapper": "~/.local/bin/openhealth-cli",
}
PATH_ENV = '$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin'


class ReleaseError(Exception):
    """只有这里的固定消息和非秘密路径可以回传。"""


def require(condition, message):
    if not condition:
        raise ReleaseError(message)


def run(*args, check=True, timeout=30, **kwargs):
    result = subprocess.run(args, capture_output=True, timeout=timeout, **kwargs)
    if check and result.returncode:
        raise ReleaseError(f"{Path(args[0]).name} 执行失败，退出码 {result.returncode}")
    return result


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def manifest(root):
    # 从实际目录重建精确清单，绝不把外来清单里的路径交给 open。
    require(root.is_dir() and not root.is_symlink(), "发布目录无效")
    lines = []
    for path in sorted(root.rglob("*"), key=lambda p: p.as_posix()):
        require(not path.is_symlink(), "发布包不允许符号链接")
        if path.is_dir():
            continue
        name = path.relative_to(root).as_posix()
        require(path.is_file() and "\n" not in name and "\r" not in name, "发布文件无效")
        if name != "SHA256SUMS":
            lines.append(f"{digest(path)}  {name}\n")
    return "".join(lines).encode()


def verify(root, revision, expected):
    actual = manifest(root)
    require(hashlib.sha256(actual).hexdigest() == expected and
            (root / "SHA256SUMS").read_bytes() == actual, "SHA256SUMS 校验失败")
    require((root / "REVISION").read_bytes() == (revision + "\n").encode(), "REVISION 不一致")
    require(os.access(root / SKILL / CLI, os.X_OK), "技能 CLI 不可执行")
    app = root / APP
    run("codesign", "--verify", "--deep", "--strict", app)
    validate_info(plistlib.loads((app / "Contents/Info.plist").read_bytes()))


def validate_info(value):
    if isinstance(value, dict):
        require(not {"OHADefaultPythonExecutable", "OHADefaultServerPythonPath",
                     "OHAKeychainHelperPath"}.intersection(value), "Info.plist 含构建机配置")
        for item in value.values():
            validate_info(item)
    elif isinstance(value, list):
        for item in value:
            validate_info(item)
    elif isinstance(value, str):
        require(not re.search(r"/(?:Users|home|tmp)/", value), "Info.plist 含本地路径")


class _BuildTerminated(BaseException):
    """仅在等待本地构建时中断阻塞调用。"""


def stop_build_group(proc, reason):
    # 组长可能先退出，子进程也可能重定向输出，所以按进程组判断是否退出。
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(proc.pid, sig)
        except ProcessLookupError:
            return
        deadline = time.monotonic() + 2
        while time.monotonic() < deadline:
            proc.poll()
            try:
                os.killpg(proc.pid, 0)
            except ProcessLookupError:
                return
            except PermissionError:
                # Darwin 上进程组退出途中可能短暂返回 EPERM，继续等到 ESRCH。
                pass
            time.sleep(0.02)
    raise ReleaseError(f"{reason}，未能确认构建进程组退出")


def run_process_group(command, *, cwd, env, timeout):
    interrupted = None
    raising = False

    def terminate(signum, frame):
        nonlocal interrupted
        if interrupted is None:
            interrupted = signum
            if raising:
                raise _BuildTerminated(signum)

    main_thread = threading.current_thread() is threading.main_thread()
    if main_thread:
        previous = signal.signal(signal.SIGTERM, terminate)
    try:
        with subprocess.Popen(command, cwd=cwd, env=env, start_new_session=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
            try:
                # 创建进程时只记录信号，切换到可中断等待前后都要检查。
                if interrupted:
                    raise _BuildTerminated(interrupted)
                raising = True
                if interrupted:
                    raise _BuildTerminated(interrupted)
                proc.communicate(timeout=timeout)
                raising = False
            except (subprocess.TimeoutExpired, KeyboardInterrupt, _BuildTerminated) as exc:
                raising = False
                reason = "构建超时" if isinstance(exc, subprocess.TimeoutExpired) else "构建被中断"
                stop_build_group(proc, reason)
                proc.wait()
                if isinstance(exc, _BuildTerminated):
                    raise SystemExit(128 + exc.args[0]) from None
                raise
    finally:
        if main_thread:
            signal.signal(signal.SIGTERM, previous)
    if interrupted:
        raise SystemExit(128 + interrupted)
    require(proc.returncode == 0, f"{Path(command[0]).name} 执行失败，退出码 {proc.returncode}")


def build(repo, stage, revision, *, no_taskpolicy=False):
    # 远端通过 python3 -I - 运行单文件，仅在本机构建时加载同目录的调度工具。
    import importlib.util

    helper = Path(__file__).resolve().with_name("m4_local_build.py")
    spec = importlib.util.spec_from_file_location("m4_local_build", helper)
    require(spec and spec.loader, "无法加载本地构建工具")
    local = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(local)

    source = stage / "source"
    source.mkdir(mode=0o700)
    archive = run("git", "archive", revision, MAC, *PAYLOAD, cwd=repo).stdout
    with tarfile.open(fileobj=io.BytesIO(archive)) as tar:
        for member in tar:
            path = source / member.name
            require(not Path(member.name).is_absolute() and ".." not in path.parts and
                    (member.isdir() or member.isfile()), "归档含不安全路径或链接")
            if member.isfile():
                path.parent.mkdir(parents=True, exist_ok=True)
                with tar.extractfile(member) as src, path.open("xb") as dest:
                    shutil.copyfileobj(src, dest)
                path.chmod(member.mode & 0o755)
    env = os.environ.copy()
    for key in ("OHA_PYTHON_EXECUTABLE", "OHA_SERVER_PYTHONPATH", "OHA_KEYCHAIN_HELPER"):
        env.pop(key, None)
    release = stage / "release"
    release.mkdir(mode=0o700)
    env.update(OHA_MAC_SCRATCH_PATH=str(stage / "scratch"), OHA_MAC_OUTPUT_DIR=str(release),
               OHA_MAC_CONFIGURATION="release")
    command = local.wrap_background_command(
        ["bash", str(source / MAC / "scripts/build_app_bundle.sh")], no_taskpolicy=no_taskpolicy)
    run_process_group(command, cwd=source, env=env, timeout=BUILD_TIMEOUT)
    for name in PAYLOAD:
        (release / name).parent.mkdir(parents=True, exist_ok=True)
        (source / name).rename(release / name)
    (release / "REVISION").write_text(revision + "\n")
    sums = release / "SHA256SUMS"
    sums.write_bytes(manifest(release))
    expected = digest(sums)
    verify(release, revision, expected)
    return release, expected


@contextmanager
def stage_dir(args):
    if args.stage_dir:
        stage = Path(args.stage_dir).expanduser().absolute()
        # 不接管或清理调用者的已有目录。
        stage.mkdir(mode=0o700)
    else:
        stage = Path(tempfile.mkdtemp(prefix="oha-release-"))
    try:
        yield stage
    finally:
        if not args.keep_stage:
            shutil.rmtree(stage)


def deploy(args, release, revision, expected):
    target = args.ssh_target
    require(re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.@-]*", target), "SSH 目标无效")
    root = args.remote_root
    require(re.fullmatch(r"~?/[A-Za-z0-9_./-]+", root) and ".." not in Path(root).parts,
            "rsync 远端目录必须是安全的绝对路径或 ~/ 路径")
    script = Path(__file__).read_bytes()

    def remote(mode):
        options = [mode, "--tag=" + args.tag, "--rev=" + revision, "--manifest=" + expected]
        options.extend("--" + k.replace("_", "-") + "=" + getattr(args, k) for k in DEFAULTS)
        cmd = f'export PATH="{PATH_ENV}" && exec python3 -I - ' + shlex.join(options)
        activating = mode == "--remote-activate"
        try:
            result = run("ssh", "-o", "BatchMode=yes", target, cmd, input=script,
                         timeout=1800, check=False)
            receipt = json.loads(result.stdout)
            if result.returncode == 1 and isinstance(receipt.get("release_error"), str):
                # 仅转发远端脚本明确返回的脱敏错误。
                raise ReleaseError(receipt["release_error"])
            if result.returncode or receipt.get("ready" if activating else "prepared") is not True:
                raise ValueError
            if activating and not (isinstance(receipt.get("backup"), str) and receipt["backup"]):
                raise ValueError
            return receipt
        except ReleaseError:
            raise
        except (Exception, KeyboardInterrupt) as exc:
            if activating:
                raise ReleaseError(
                    "激活回执不明，远端可能已启动新版并提交迁移或写入。严禁盲目用旧 warehouse/ 备份覆盖现库！"
                    f"先核对 launchctl、current/REVISION、数据库迁移与新写入及 {root}/backups/pre-{args.tag}-*，"
                    "确认状态前不要重试或回滚。"
                ) from exc
            raise ReleaseError("远端暂存准备回执无效，未执行激活") from exc

    remote("--remote-prepare")
    dest = root.removeprefix("~/").rstrip("/") + "/releases/.staging-" + args.tag
    run("rsync", "-az", "-e", "ssh -o BatchMode=yes", str(release) + "/",
        f"{target}:{dest}/", timeout=1800)
    return remote("--remote-activate")


def exchange_dirs(left, right):
    # 非空 App 目录不能用 os.replace 覆盖。Darwin 的 RENAME_SWAP 可原子互换。
    libc = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin" and hasattr(libc, "renamex_np"):
        rc = libc.renamex_np(os.fsencode(left), os.fsencode(right), 2)
    elif sys.platform.startswith("linux") and hasattr(libc, "renameat2"):
        # Linux 上的等价测试路径，AT_FDCWD / RENAME_EXCHANGE
        rc = libc.renameat2(-100, os.fsencode(left), -100, os.fsencode(right), 2)
    else:
        raise ReleaseError("平台不支持原子目录交换，拒绝非原子替换")
    if rc:
        raise ReleaseError(f"文件系统原子交换失败，errno={ctypes.get_errno()}")


def install_env(root, release):
    lock = release / LOCK
    cache = root / "venvs"
    cache.mkdir(mode=0o700, exist_ok=True)
    dest = cache / ("py312-" + digest(lock)[:12])
    require(not cache.is_symlink() and not dest.is_symlink(), "环境路径异常")

    def healthy(path):
        python = path / "bin/python3"
        probe = ("import sys; assert sys.version_info[:2] == (3, 12); "
                 "import sqlcipher3, cryptography, pyhpke, starlette, uvicorn, markdown_it")
        return (python.is_file() and os.access(python, os.X_OK)
                and not run(python, "-I", "-B", "-c", probe, check=False).returncode)

    if not healthy(dest):
        require(not dest.exists() or (root / "current/.venv").resolve() != dest.resolve(),
                "当前服务正在使用异常环境，拒绝在线替换")
        with tempfile.TemporaryDirectory(dir=cache) as temp:
            new = Path(temp) / "venv"
            run("uv", "venv", "--python", "3.12", new, timeout=300)
            run("uv", "pip", "install", "--python", new / "bin/python3", "--only-binary",
                ":all:", "--require-hashes", "-r", lock, timeout=900)
            require(healthy(new), "新 Python 环境导入失败")
            if dest.exists():
                exchange_dirs(new, dest)
            else:
                new.rename(dest)
    (release / ".venv").symlink_to(dest)
    run(release / PYTHON, "-B", "-s", "-P", "-c", "import health_server.mac_runtime",
        env=dict(os.environ, PYTHONPATH=str(release / SERVER)), cwd=release)


def private_file(path):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == os.geteuid()
            and info.st_mode & 0o077 == 0, "配置必须是当前用户的私有普通文件")
    return path.read_bytes()


def publish(path, data, mode=0o600):
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        staged = Path(tmp) / "file"
        staged.write_bytes(data)
        staged.chmod(mode)
        os.replace(staged, path)


def link(path, target):
    if target is None:
        path.unlink(missing_ok=True)
        return
    with tempfile.TemporaryDirectory(dir=path.parent) as tmp:
        staged = Path(tmp) / "link"
        staged.symlink_to(target)
        os.replace(staged, path)


def wrapper(skill):
    return ("""#!/bin/sh
cli=""" + shlex.quote(str(skill / CLI)) + """
for arg do
    case "$arg" in --token-file|--token-file=*) exec "$cli" "$@" ;; esac
done
if [ -n "$OPENHEALTH_AGENT_TOKEN" ]; then exec "$cli" "$@"; fi
exec "$cli" --token-file "$HOME/.config/openhealth/agent.token" "$@"
""").encode()


def launch(*args, check=True, timeout=8):
    return run("/bin/launchctl", *args, check=check, timeout=timeout)


def bootstrap(domain, plist):
    # bootout 后即使 print 已返回 113，launchd 仍可能短暂返回 EIO。
    deadline = time.monotonic() + 3
    delay = 0.1
    remaining = 3
    while remaining > 0:
        result = launch("bootstrap", domain, plist, timeout=remaining, check=False)
        if result.returncode != 5:
            return result.returncode == 0
        remaining = deadline - time.monotonic()
        if remaining > 0:
            time.sleep(min(delay, remaining))
            delay = min(0.5, 2 * delay)
            remaining = deadline - time.monotonic()
    return False


def kickstart(target):
    # RunAtLoad 已可能启动进程，禁止 -k 触发节流或打断迁移。
    launch("kickstart", "-p", target, timeout=20)


def field(state, name):
    match = re.search(rb"(?m)^\s*" + name.encode() + rb" = (.+)$", state)
    return match[1].decode() if match else ""


def runtime_environment(state, server):
    # 仅接受作业自己的 environment，不能把 inherited/default environment 当作证据。
    blocks = re.findall(rb"(?ms)^[ \t]*environment = \{\n(.*?)^[ \t]*\}$", state)
    if len(blocks) != 1:
        return False
    for key, expected in ((b"PYTHONPATH", os.fsencode(server)), (b"PYTHONSAFEPATH", b"1")):
        if re.findall(rb"(?m)^[ \t]*" + key + rb" => (.*)$", blocks[0]) != [expected]:
            return False
    return True


def app_pids():
    result = run("pgrep", "-xu", str(os.getuid()), "OpenHealthMac", check=False)
    require(result.returncode in (0, 1), "无法确认 App 状态")
    pids = {int(pid) for pid in result.stdout.split()}
    require(bool(pids) == (result.returncode == 0), "App 进程列表无效")
    return pids


def terminate_apps(pids):
    # 逐个向已确认的 App 实例发送正常退出请求，不按名称启动或强杀其他进程。
    run("osascript", "-l", "JavaScript", "-e", """
        ObjC.import("AppKit")
        function run(argv) {
            for (const pid of argv) {
                const app = $.NSRunningApplication.runningApplicationWithProcessIdentifier(Number(pid))
                if (ObjC.unwrap(app.bundleIdentifier) === "local.openhealth.mac") app.terminate
            }
        }
    """, *map(str, sorted(pids)))
    wait_for(lambda: not app_pids(), "旧 App 未退出")


def wait_for(test, reason, seconds=15):
    deadline = time.monotonic() + seconds
    while True:
        if test():
            return
        require(time.monotonic() < deadline, reason)
        time.sleep(0.25)


def stopped(target, pid, lock):
    if launch("print", target, check=False).returncode != 113:
        return False
    try:
        os.kill(pid, 0)
        return False
    except ProcessLookupError:
        pass
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True  # 持锁直至完成备份和文件切换。
    except BlockingIOError:
        return False


def binding(warehouse, warehouse_id, port, pid):
    # 与 mac_runtime_binding.live_binding 一致，另外要求证明属于 launchd 当前 PID。
    for name in (".runtime.lock", ".runtime-binding.json"):
        fd = os.open(warehouse / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(fd, "rb") as f:
            info = os.fstat(fd)
            if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid()
                    or stat.S_IMODE(info.st_mode) != 0o600 or info.st_nlink != 1):
                return None
            try:
                fcntl.flock(fd, fcntl.LOCK_SH | fcntl.LOCK_NB)
                return None
            except BlockingIOError:
                pass
            if name == ".runtime-binding.json":
                value = json.loads(f.read(1025))
                if value == dict(warehouse_id=warehouse_id, port=port, pid=pid):
                    return info.st_dev, info.st_ino
    return None


def desktop_token(path, port):
    value = json.loads(private_file(path))
    require(value.get("protocol") == "oha-desktop-read-v2"
            and value.get("origin") == f"http://127.0.0.1:{port}"
            and re.fullmatch(r"[A-Za-z0-9_-]{43}", value["token"]), "桌面只读凭据无效")
    return value["token"]


def probe(warehouse, warehouse_id, port, pid, desktop):
    with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=2)) as conn:
        conn.request("GET", "/healthz")
        with conn.getresponse() as response:
            if response.status != 200 or json.loads(response.read(8193)).get("status") != "ok":
                return False
    proof = binding(warehouse, warehouse_id, port, pid)
    if proof is None:
        return False
    with closing(http.client.HTTPConnection("127.0.0.1", port, timeout=2)) as conn:
        conn.connect()
        if proof != binding(warehouse, warehouse_id, port, pid):
            return False
        conn.auto_open = False
        token = desktop_token(desktop, port)
        conn.request("GET", "/local/v2/status", headers={"Authorization": "Bearer " + token})
        with conn.getresponse() as response:
            if response.status != 200:
                return False
            value = json.loads(response.read(8193))
            return (value.get("runtime_reachable") is True and value.get("database_ready") is True
                    and value.get("warehouse_id") == warehouse_id)


class Remote:
    def __init__(self, args):
        self.args = args
        self.root = Path(args.remote_root).expanduser()
        self.current = self.root / "current"
        self.release = self.root / "releases" / args.tag
        self.stage = self.release.with_name(".staging-" + args.tag)
        self.app = Path(args.app_dest).expanduser()
        self.app_swapped = False
        self.skill = Path(args.hermes_skill_link).expanduser()
        self.cli = Path(args.cli_wrapper).expanduser()
        self.label = args.launch_agent_label
        self.domain = f"gui/{os.getuid()}"
        self.target = f"{self.domain}/{self.label}"
        self.plist = Path.home() / "Library/LaunchAgents" / (self.label + ".plist")
        self.owner = self.root / "setup/mac-owner.json"
        self.desktop = self.owner.with_name("desktop-read.json")
        for path in (self.root, self.app, self.skill, self.cli):
            require(path.is_absolute() and ".." not in path.parts and path.name, "远端路径无效")

    def check_target(self):
        require(not self.release.parent.is_symlink() and not os.path.lexists(self.release),
                "目标 release 已存在或目录异常")
        require(not os.path.lexists(self.current) or self.current.is_symlink(), "current 必须是软链")
        require(self.current.resolve() not in (self.release.resolve(), self.stage.resolve()),
                "current 已指向待发布目标")

    def execute(self):
        fd = os.open(self.root, os.O_DIRECTORY | os.O_RDONLY | os.O_NOFOLLOW)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.check_target()
            if self.args.remote_prepare:
                self.stage.parent.mkdir(mode=0o700, exist_ok=True)
                self.stage.mkdir(mode=0o700)
                return {"prepared": True}
            verify(self.stage, self.args.rev, self.args.manifest)
            self.stage.rename(self.release)
            install_env(self.root, self.release)
            self.inspect()
            return self.activate()
        finally:
            os.close(fd)

    def inspect(self):
        owner = json.loads(private_file(self.owner))
        self.warehouse = Path(owner["root"])
        self.port = owner["port"]
        self.identity = owner["warehouse_id"]
        info = self.warehouse.lstat()
        require(self.warehouse.is_absolute() and stat.S_ISDIR(info.st_mode)
                and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o700
                and not self.root.resolve().is_relative_to(self.warehouse.resolve())
                and type(self.port) is int and 1024 <= self.port <= 65535
                and re.fullmatch(r"[0-9a-f-]{36}", self.identity), "owner 配置或仓库无效")
        desktop_token(self.desktop, self.port)
        self.old_plist = private_file(self.plist)
        value = plistlib.loads(self.old_plist)
        argv = value["ProgramArguments"]
        require(value["Label"] == self.label and len(argv) == 5
                and argv[1:4] == ["-m", "health_server.mac_runtime", "--config"]
                and Path(argv[4]).resolve() == self.owner.resolve()
                and "Program" not in value, "LaunchAgent 与 owner 不匹配")
        env = value.setdefault("EnvironmentVariables", {})
        self.old_paths = [Path(argv[0]), Path(value.get("WorkingDirectory", "/"))]
        self.old_paths.extend(Path(p) for p in env.get("PYTHONPATH", "").split(os.pathsep) if p)
        self.original = self.rollback_state()
        argv[0] = str(self.current / PYTHON)
        value["WorkingDirectory"] = str(self.current)
        # Python 3.12 的 PYTHONSAFEPATH=1 等效于 -P，保留 mac_bootstrap._plist_owner
        # 识别的五项 ProgramArguments，避免日后升级无法识别受管服务。
        env.update(PYTHONPATH=str(self.current / SERVER), PYTHONSAFEPATH="1")
        self.new_plist = plistlib.dumps(value)
        state = launch("print", self.target).stdout
        self.pid = int(field(state, "pid"))
        require(self.pid > 1 and field(state, "state") == "running", "原服务未运行")
        require(binding(self.warehouse, self.identity, self.port, self.pid) is not None,
                "原进程与配置中的仓库、端口或锁不匹配")
        self.old_pids = app_pids()
        self.was_running = bool(self.old_pids)
        require(not self.app.is_symlink() and (not self.app.exists() or self.app.is_dir())
                and (not self.was_running or self.app.is_dir()), "旧 App 路径异常")
        require(self.skill.is_symlink() or not self.skill.exists() or self.skill.is_dir(),
                "技能路径异常")
        require(self.cli.is_symlink() or not self.cli.exists() or self.cli.is_file(), "CLI 路径异常")
        self.links = {name: os.readlink(path) if path.is_symlink() else None for name, path in
                      (("current", self.current), ("skill", self.skill), ("cli", self.cli))}
        self.backup = self.root / "backups" / f"pre-{self.args.tag}-{time.strftime('%Y%m%d-%H%M%S')}"
        require(not self.backup.parent.is_symlink() and not os.path.lexists(self.backup),
                "备份目录冲突")

    def rollback_state(self):
        # 同名软链不证明目标未变。记录原解释器、工作目录、代码目录及各入口的实际身份。
        def identity(path):
            require(path.is_absolute(), "旧运行路径必须为绝对路径")
            info = path.stat()
            return path.resolve(strict=True), info.st_dev, info.st_ino

        paths = [identity(p) for p in self.old_paths]
        for path in (self.current, self.skill, self.app, self.cli):
            if path.is_symlink():
                paths.append((os.readlink(path), identity(path) if path == self.current else None))
            elif not path.exists():
                paths.append(None)
            elif path == self.cli and path.is_file():
                paths.append((digest(path), stat.S_IMODE(path.stat().st_mode)))
            else:
                paths.append(identity(path))
        return paths

    def snapshot(self):
        backup = self.backup
        backup.mkdir(mode=0o700, parents=True)
        shutil.copytree(self.warehouse, backup / "warehouse", symlinks=True)
        (backup / "setup").mkdir(mode=0o700)
        publish(backup / "setup/mac-owner.json", private_file(self.owner))
        publish(backup / self.plist.name, self.old_plist)
        if self.app.exists():
            shutil.copytree(self.app, backup / APP, symlinks=True)
        if self.cli.is_file() and not self.cli.is_symlink():
            shutil.copy2(self.cli, backup / "openhealth-cli")
        if self.skill.is_dir() and not self.skill.is_symlink():
            shutil.copytree(self.skill, backup / "skill", symlinks=True)
        meta = dict(self.links, warehouse_id=self.identity, app_running=self.was_running,
                    skill_directory=self.skill.is_dir() and not self.skill.is_symlink())
        publish(backup / "rollback_meta.json", json.dumps(meta).encode())

    def switch(self, undo, temp):
        link(self.current, self.release)
        undo.callback(link, self.current, self.links["current"])
        self.skill.parent.mkdir(parents=True, exist_ok=True)
        self.cli.parent.mkdir(parents=True, exist_ok=True)
        if self.skill.is_dir() and not self.skill.is_symlink():
            saved = Path(temp.enter_context(tempfile.TemporaryDirectory(dir=self.skill.parent))) / "skill"
            saved.symlink_to(self.current / SKILL)
            exchange_dirs(saved, self.skill)
            undo.callback(exchange_dirs, saved, self.skill)
        else:
            link(self.skill, self.current / SKILL)
            undo.callback(link, self.skill, self.links["skill"])
        old_cli = self.backup / "openhealth-cli"
        if old_cli.exists():
            undo.callback(publish, self.cli, old_cli.read_bytes(), stat.S_IMODE(old_cli.stat().st_mode))
        else:
            undo.callback(link, self.cli, self.links["cli"])
        publish(self.cli, wrapper(self.skill), 0o700)
        staged = Path(temp.enter_context(tempfile.TemporaryDirectory(dir=self.app.parent))) / APP
        shutil.copytree(self.release / APP, staged)
        running = app_pids()
        if running:
            self.old_pids.update(running)
            self.was_running = True
            terminate_apps(running)
        if self.app.exists():
            exchange_dirs(staged, self.app)
            self.app_swapped = True
            undo.callback(exchange_dirs, staged, self.app)
        else:
            staged.rename(self.app)
            self.app_swapped = True
            undo.callback(self.app.rename, staged)
        require(not app_pids(), "替换期间出现未确认版本的 App 进程")
        run("codesign", "--verify", "--deep", "--strict", self.app)
        publish(self.plist, self.new_plist)
        undo.callback(publish, self.plist, self.old_plist)

    def reopen(self):
        if self.was_running and not app_pids():
            run("open", "-ga", self.app)

    def ready(self):
        try:
            state = launch("print", self.target, check=False)
            return (not state.returncode and field(state.stdout, "state") == "running"
                    and field(state.stdout, "program") == str(self.current / PYTHON)
                    and runtime_environment(state.stdout, self.current / SERVER)
                    and self.current.resolve(strict=True) == self.release.resolve(strict=True)
                    and (self.current / "REVISION").read_text() == self.args.rev + "\n"
                    and probe(self.warehouse, self.identity, self.port,
                              int(field(state.stdout, "pid")), self.desktop))
        except (OSError, ValueError, AttributeError, http.client.HTTPException, subprocess.TimeoutExpired):
            return False

    def accept(self):
        wait_for(self.ready, "服务或数据库未就绪", seconds=30)
        if self.was_running:
            wait_for(lambda: bool(app_pids()), "新版 App 未启动")
        require(not self.old_pids.intersection(app_pids()), "仍有旧 App 进程")
        run("codesign", "--verify", "--deep", "--strict", self.app)
        require((self.skill / CLI).resolve(strict=True) == (self.release / SKILL / CLI).resolve(strict=True)
                and not self.cli.is_symlink() and self.cli.read_bytes() == wrapper(self.skill)
                and stat.S_IMODE(self.cli.stat().st_mode) == 0o700, "CLI 指向不一致")
        run(self.cli, "--help")

    def activate(self):
        temp = ExitStack()
        warnings = {}
        try:
            self._activate(temp)
        finally:
            # 回滚依赖交换出的 App 和技能目录。等撤销结束再清理，保留原始发布结果。
            try:
                temp.close()
            except OSError:
                warnings["cleanup_warning"] = "临时目录清理失败，请检查 App 与技能目录旁的暂存文件。"
        return {"ready": True, "backup": str(self.backup), **warnings}

    def _activate(self, temp):
        self.app_swapped = False
        fd = os.open(self.warehouse / ".runtime.lock", os.O_RDWR | os.O_NOFOLLOW)
        with os.fdopen(fd, "rb+") as lock:
            launch("bootout", self.target)
            wait_for(lambda: stopped(self.target, self.pid, lock),
                     "旧服务、PID 或仓库锁未释放，未执行切换，请核对旧服务", seconds=40)
            started = False
            phase = "备份"
            undo = ExitStack()
            try:
                self.snapshot()
                phase = "切换文件"
                self.switch(undo, temp)
                lock.close()
                # RunAtLoad 可能在 bootstrap 返回前写库。超时或结果不明也按已启动处理。
                phase = "bootstrap"
                started = True
                try:
                    registered = bootstrap(self.domain, self.plist)
                except OSError:
                    started = False
                    raise
                if not registered:
                    started = launch("print", self.target, check=False).returncode != 113
                    raise ReleaseError("bootstrap 失败")
                phase = "kickstart"
                kickstart(self.target)
                phase = "恢复 App"
                self.reopen()
                phase = "就绪验收"
                self.accept()
            except BaseException as exc:
                if started:
                    raise ReleaseError(
                        f"新服务可能已启动，{phase}失败。备份 {self.backup}。严禁盲目用旧库覆盖现库。"
                        "先停服并核对迁移与新写入，确认兼容后仅回滚代码、plist、软链、wrapper 和 App。"
                    ) from exc
                try:
                    undo.close()
                    require(private_file(self.plist) == self.old_plist
                            and self.rollback_state() == self.original, "旧版本路径或配置不一致")
                    # 磁盘已恢复，交换期间启动的进程仍可能运行新版。
                    if self.app_swapped:
                        stray = app_pids()
                        if stray:
                            terminate_apps(stray)
                        require(not app_pids(), "回滚后仍有未确认版本的 App 进程")
                except BaseException as rollback:
                    raise ReleaseError(
                        f"回滚失败，无法确认旧版本，禁止启动服务。请人工介入核对原路径、plist 和备份 {self.backup}。"
                        "严禁盲目用旧 warehouse/ 备份覆盖现库！"
                    ) from rollback
                lock.close()
                try:
                    require(bootstrap(self.domain, self.plist), "旧服务注册失败")
                    kickstart(self.target)
                    self.reopen()
                except Exception as restart:
                    raise ReleaseError(f"切换失败，旧服务重启失败，请核对文件和备份 {self.backup}") from restart
                detail = f"，{exc}" if isinstance(exc, ReleaseError) else ""
                raise ReleaseError(f"启动前失败（{phase}{detail}），已恢复原文件并请求重启旧服务，请检查 {self.backup}") from exc


def parse(argv):
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    modes = parser.add_mutually_exclusive_group(required=True)
    modes.add_argument("--dry-run", action="store_true", help="仅在本机构建并校验")
    modes.add_argument("--deploy", action="store_true", help="构建并发布至 M1")
    for option in ("--remote-prepare", "--remote-activate"):
        modes.add_argument(option, action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--manifest", help=argparse.SUPPRESS)
    parser.add_argument("--rev", default="HEAD")
    parser.add_argument("--tag")
    parser.add_argument("--ssh-target", default="macmini-m1")
    parser.add_argument("--stage-dir", help="指定尚不存在的本地临时目录")
    parser.add_argument("--keep-stage", action="store_true")
    parser.add_argument("--no-taskpolicy", action="store_true", help="本机构建时不使用 taskpolicy 后台调度")
    for key, default in DEFAULTS.items():
        parser.add_argument("--" + key.replace("_", "-"), default=default)
    args = parser.parse_args(argv)
    for part in (args.tag, args.launch_agent_label):
        if part is not None and (not re.fullmatch(r"[A-Za-z0-9._-]+", part) or ".." in part
                                 or part == "." or part.startswith(".staging-")):
            parser.error("标签或 launchd 名称无效")
    return args


def main(args):
    if args.remote_prepare or args.remote_activate:
        require(args.tag and re.fullmatch("[0-9a-f]{40}", args.rev)
                and re.fullmatch("[0-9a-f]{64}", args.manifest or ""), "远端参数不完整")
        return Remote(args).execute()
    repo = Path(__file__).resolve().parents[1]
    revision = run("git", "rev-parse", "--verify", "--end-of-options", args.rev + "^{commit}",
                   cwd=repo).stdout.decode().strip()
    require(re.fullmatch("[0-9a-f]{40}", revision), "提交哈希无效")
    args.tag = args.tag or time.strftime("rel-%Y%m%d-%H%M%S-") + revision[:7]
    with stage_dir(args) as stage:
        release, expected = build(repo, stage, revision, no_taskpolicy=args.no_taskpolicy)
        summary = dict(revision=revision, tag=args.tag, app_verified=True,
                       file_count=len((release / "SHA256SUMS").read_bytes().splitlines()),
                       runtime_lock_sha256=digest(release / LOCK),
                       planned_steps=["rsync 暂存", "校验发布包和 Python 环境", "停服并持锁备份",
                                      "切换服务、技能、CLI 和 App", "启动并核验仓库与数据库"])
        if args.keep_stage:
            summary["stage"] = str(stage)
        if args.deploy:
            summary.update(deploy(args, release, revision, expected))
        return summary


if __name__ == "__main__":
    os.umask(0o077)
    args = parse(sys.argv[1:])
    try:
        print(json.dumps(main(args), ensure_ascii=False))
    except Exception as error:
        message = str(error) if isinstance(error, ReleaseError) else type(error).__name__
        print(json.dumps({"release_error": message}, ensure_ascii=False),
              file=sys.stdout if args.remote_prepare or args.remote_activate else sys.stderr)
        sys.exit(1)
