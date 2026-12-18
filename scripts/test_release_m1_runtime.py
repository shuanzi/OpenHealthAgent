"""仅使用临时仓库、合成凭据与本地模拟的 launchd/SSH，不接触真实设备。"""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
import io
import itertools
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import tarfile
import time
from unittest.mock import MagicMock, Mock

import pytest

import release_m1_runtime as r


REV = "c" * 40
IDENTITY = "00000000-0000-0000-0000-000000000001"
PORT = 18789
DUMMY = "a" * 43


def write(path, data=b"", mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    path.chmod(mode)
    return path


def result(code=0, out=b""):
    return subprocess.CompletedProcess([], code, out, b"")


@pytest.mark.parametrize("args", [[], ["--dry-run", "--deploy"], ["--dep"],
                                  *[["--deploy", "--tag", t] for t in
                                    (".", "..", "a..b", "x/y", "x y", "", ".staging-live", "$x")]])
def test_reject_unsafe_args(args):
    with pytest.raises(SystemExit):
        r.parse(args)


@pytest.mark.parametrize("policy_args", [[], ["--no-taskpolicy"]])
def test_dry_run_archives_requested_commit(tmp_path, monkeypatch, policy_args):
    repo = tmp_path / "repo"
    repo.mkdir()

    def git(*args):
        return subprocess.check_output(["git", *args], cwd=repo).decode().strip()

    git("init", "-q")
    payload = (r.SERVER + "/file", "contracts/file", r.LOCK, r.SKILL + "/" + r.CLI)
    for name in payload:
        write(repo / name, b"original")
    (repo / r.SKILL / r.CLI).chmod(0o755)
    script = write(repo / r.MAC / "scripts/build_app_bundle.sh", b"""set -e
test "$PWD" = "$(cd "$(dirname "$0")/../../.." && pwd)"
test "$OHA_MAC_CONFIGURATION" = release
test -z "$OHA_PYTHON_EXECUTABLE$OHA_SERVER_PYTHONPATH$OHA_KEYCHAIN_HELPER"
test "$(cat services/health-server/file)" = original
mkdir -p "$OHA_MAC_SCRATCH_PATH" "$OHA_MAC_OUTPUT_DIR/OpenHealthMac.app/Contents"
cp contracts/info "$OHA_MAC_OUTPUT_DIR/OpenHealthMac.app/Contents/Info.plist"
echo original > "$OHA_MAC_OUTPUT_DIR/OpenHealthMac.app/Contents/build"
""")
    write(repo / "contracts/info", plistlib.dumps({"x": "ok"}))
    git("add", ".")
    git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "base")
    revision = git("rev-parse", "HEAD")
    script.write_text(script.read_text().replace("original", "latest"))
    for name in payload:
        (repo / name).write_text("latest")
    git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qam", "latest")
    assert git("rev-parse", "HEAD") != revision
    script.write_text("exit 1")
    write(repo / r.SERVER / "file", b"dirty")
    write(repo / "contracts/untracked")
    for key in ("OHA_PYTHON_EXECUTABLE", "OHA_SERVER_PYTHONPATH", "OHA_KEYCHAIN_HELPER"):
        monkeypatch.setenv(key, "dirty")
    write(repo / "scripts/m4_local_build.py",
          Path(r.__file__).with_name("m4_local_build.py").read_bytes())
    monkeypatch.setattr(r, "__file__", str(repo / "scripts/release_m1_runtime.py"))
    real = r.run
    calls = []

    def local(*args, **kwargs):
        calls.append(args)
        assert args[0] in ("git", "codesign")
        if args[0] == "codesign":
            return result()
        return real(*args, **kwargs)

    monkeypatch.setattr(r, "run", local)
    stage = tmp_path / "stage"
    args = r.parse(["--dry-run", "--rev", revision, "--stage-dir", str(stage), "--keep-stage",
                    *policy_args])
    launches = []
    popen = subprocess.Popen

    def record(command, **kwargs):
        if kwargs.get("start_new_session"):
            launches.append(command)
        return popen(command, **kwargs)

    monkeypatch.setattr(subprocess, "Popen", record)
    summary = r.main(args)
    release = stage / "release"
    assert summary["revision"] == revision
    assert re.fullmatch(r"rel-\d{8}-\d{6}-" + revision[:7], summary["tag"])
    assert summary["runtime_lock_sha256"] == hashlib.sha256(b"original").hexdigest()
    assert summary["app_verified"] and summary["file_count"] == 8 and summary["planned_steps"]
    assert (release / "REVISION").read_text() == revision + "\n"
    assert (release / r.APP / "Contents/build").read_text() == "original\n"
    for name in payload:
        assert (release / name).read_bytes() == b"original"
    assert not (release / "contracts/untracked").exists()
    assert stat.S_IMODE(release.stat().st_mode) == stat.S_IMODE(stage.stat().st_mode) == 0o700
    prefix = []
    if sys.platform == "darwin" and not policy_args:
        prefix = [shutil.which("taskpolicy") or "/usr/sbin/taskpolicy", "-b", "--"]
    assert launches == [[*prefix, "bash", str(stage / "source" / r.MAC / "scripts/build_app_bundle.sh")]]
    assert calls[-1] == ("codesign", "--verify", "--deep", "--strict", release / r.APP)
    with pytest.raises(FileExistsError):
        r.main(args)
    with r.stage_dir(r.parse(["--dry-run"])) as temporary:
        assert temporary.is_dir()
    assert not temporary.exists()


def mock_build_archive(monkeypatch, script):
    archive = io.BytesIO()
    with tarfile.open(fileobj=archive, mode="w") as tar:
        member = tarfile.TarInfo(r.MAC + "/scripts/build_app_bundle.sh")
        member.size = len(script)
        tar.addfile(member, io.BytesIO(script))
    monkeypatch.setattr(r, "run", Mock(return_value=result(out=archive.getvalue())))


@pytest.mark.parametrize("no_taskpolicy", [False, True])
def test_build_timeout_stops_group_before_stage_cleanup(tmp_path, monkeypatch, no_taskpolicy):
    # 组长收到 TERM 即退出。子进程继续阻塞，若未回收，随后会重建已清理的目录。
    mock_build_archive(monkeypatch, b"""
(
    trap '' TERM
    sleep 3
    mkdir -p "$OHA_MAC_OUTPUT_DIR"
    echo late > "$OHA_MAC_OUTPUT_DIR/late"
) >/dev/null 2>&1 &
echo "$$ $!" > "$BUILD_PIDS"
wait
""")
    pids = tmp_path / "pids"
    monkeypatch.setenv("BUILD_PIDS", str(pids))
    monkeypatch.setattr(r, "BUILD_TIMEOUT", 0.5)
    args = r.parse(["--dry-run", "--stage-dir", str(tmp_path / "stage")])
    with r.stage_dir(args) as stage:
        with pytest.raises(subprocess.TimeoutExpired):
            r.build(tmp_path, stage, REV, no_taskpolicy=no_taskpolicy)
        group, child = map(int, pids.read_text().split())
        with pytest.raises(ProcessLookupError):
            os.killpg(group, 0)
        with pytest.raises(ProcessLookupError):
            os.kill(child, 0)
    assert not stage.exists()
    time.sleep(0.7)
    assert not stage.exists()


def test_build_timeout_rechecks_group_during_exit(tmp_path, monkeypatch):
    killpg = os.killpg
    probes = []

    def probe(group, sig):
        if sig == 0:
            probes.append(group)
            if len(probes) == 1:
                raise PermissionError
        killpg(group, sig)

    monkeypatch.setattr(os, "killpg", probe)
    with pytest.raises(subprocess.TimeoutExpired):
        r.run_process_group(["bash", "-c", "sleep 3 & wait"], cwd=tmp_path,
                            env=os.environ.copy(), timeout=0.3)
    assert len(probes) >= 2
    with pytest.raises(ProcessLookupError):
        killpg(probes[0], 0)


@pytest.mark.parametrize("policy_args", [[], ["--no-taskpolicy"]])
def test_release_sigterm_stops_build_before_cleanup(tmp_path, policy_args):
    repo = tmp_path / "repo"
    for name in r.PAYLOAD:
        write(repo / name / "placeholder")
    write(repo / r.MAC / "scripts/build_app_bundle.sh", b"""
trap 'touch "$PROBE/stopping"; exit 0' TERM
(
    trap '' TERM
    touch "$PROBE/ready"
    sleep 2.5
    mkdir -p "$OHA_MAC_OUTPUT_DIR"
    touch "$PROBE/late-child"
) >/dev/null 2>&1 &
echo "$$ $!" > "$PROBE/pids.tmp"
mv "$PROBE/pids.tmp" "$PROBE/pids"
wait
touch "$PROBE/late-parent"
""")
    for name in ("release_m1_runtime.py", "m4_local_build.py"):
        write(repo / "scripts" / name, Path(r.__file__).with_name(name).read_bytes())
    subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
    subprocess.run(["git", "add", "."], cwd=repo, check=True)
    subprocess.run(["git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                    "commit", "-qm", "build"], cwd=repo, check=True)

    stage = tmp_path / "stage"
    cmd = [sys.executable, "scripts/release_m1_runtime.py", "--dry-run",
           "--stage-dir", str(stage), *policy_args]
    with subprocess.Popen(cmd, cwd=repo, env=dict(os.environ, PROBE=str(tmp_path)),
                          start_new_session=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as release:
        def wait_for(name):
            deadline = time.monotonic() + 10
            while not (tmp_path / name).exists() and release.poll() is None:
                assert time.monotonic() < deadline, name
                time.sleep(0.01)

        group = None
        try:
            wait_for("ready")
            wait_for("pids")
            group, child = map(int, (tmp_path / "pids").read_text().split())
            assert os.getpgid(child) == group != release.pid
            os.killpg(release.pid, signal.SIGTERM)
            wait_for("stopping")
            # 构建组长已收到 TERM，子进程仍忽略 TERM，此时再次中断发布命令。
            assert release.poll() is None
            assert stage.is_dir()
            os.killpg(release.pid, signal.SIGTERM)
            stdout, stderr = release.communicate(timeout=8)
            assert release.returncode == 143, (stdout, stderr)
            assert b"release_error" not in stdout + stderr
            assert (tmp_path / "stopping").exists()
            with pytest.raises(ProcessLookupError):
                os.killpg(group, 0)
            with pytest.raises(ProcessLookupError):
                os.kill(child, 0)
            assert not stage.exists()
            time.sleep(0.7)
            assert not stage.exists()
            assert not list(tmp_path.glob("late-*"))
        finally:
            if group is not None:
                try:
                    os.killpg(group, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            if release.poll() is None:
                release.kill()


@pytest.mark.parametrize("during_spawn", [False, True])
def test_build_restores_sigterm_handler(tmp_path, monkeypatch, during_spawn):
    previous = Mock()
    original = signal.signal(signal.SIGTERM, previous)
    popen = subprocess.Popen

    def launch(*args, **kwargs):
        if during_spawn:
            signal.raise_signal(signal.SIGTERM)
        return popen(*args, **kwargs)

    monkeypatch.setattr(subprocess, "Popen", launch)
    try:
        if during_spawn:
            with pytest.raises(SystemExit) as interrupted:
                r.run_process_group(["sleep", "3"], cwd=tmp_path, env=os.environ, timeout=1)
            assert interrupted.value.code == 143
        else:
            r.run_process_group(["true"], cwd=tmp_path, env=os.environ, timeout=1)
        assert signal.getsignal(signal.SIGTERM) is previous
        previous.assert_not_called()
    finally:
        signal.signal(signal.SIGTERM, original)


def test_build_off_main_thread_does_not_install_signal_handler(tmp_path):
    with ThreadPoolExecutor(max_workers=1) as pool:
        pool.submit(r.run_process_group, ["true"], cwd=tmp_path, env=os.environ, timeout=1).result()


def test_build_keyboard_interrupt_reaps_group_and_propagates(tmp_path, monkeypatch):
    groups = []

    def interrupt(proc, *, timeout):
        groups.append(proc.pid)
        raise KeyboardInterrupt

    previous = signal.getsignal(signal.SIGTERM)
    monkeypatch.setattr(subprocess.Popen, "communicate", interrupt)
    with pytest.raises(KeyboardInterrupt):
        r.run_process_group(["sleep", "3"], cwd=tmp_path, env=os.environ, timeout=1)
    assert signal.getsignal(signal.SIGTERM) is previous
    with pytest.raises(ProcessLookupError):
        os.killpg(groups[0], 0)


def test_build_failure_reports_exit_code_without_output(tmp_path, monkeypatch):
    mock_build_archive(monkeypatch, b"echo sensitive >&2\nexit 42\n")
    with pytest.raises(r.ReleaseError, match="退出码 42") as failure:
        r.build(tmp_path, tmp_path, REV)
    assert "sensitive" not in str(failure.value)


@pytest.mark.parametrize("value", [{"OHADefaultPythonExecutable": ""}, {"OHADefaultServerPythonPath": ""},
                                   {"OHAKeychainHelperPath": ""}, {"x": ["prefix/Users/"]},
                                   {"x": {"y": "/home/"}}, "/private/tmp/build"])
def test_plist_rejects_local_settings(value):
    with pytest.raises(r.ReleaseError):
        r.validate_info(value)


def test_remote_prepare_runs_from_isolated_stdin(tmp_path):
    prepared = subprocess.run(
        [sys.executable, "-I", "-", "--remote-prepare", "--remote-root", str(tmp_path),
         "--tag", "v1", "--rev", REV, "--manifest", "d" * 64],
        cwd=tmp_path, input=Path(r.__file__).read_bytes(), capture_output=True, timeout=10,
    )
    assert prepared.returncode == 0, prepared.stderr
    assert json.loads(prepared.stdout) == {"prepared": True}
    assert (tmp_path / "releases/.staging-v1").is_dir()


def test_transport_sends_script_and_uses_openrsync(tmp_path, monkeypatch):
    args = r.parse(["--deploy", "--tag", "v1", "--ssh-target", "test.invalid", "--no-taskpolicy"])
    run = Mock(side_effect=[result(out=b'{"prepared":true}'), result(),
                            result(out=b'{"ready":true,"backup":"private"}')])
    monkeypatch.setattr(r, "run", run)
    assert r.deploy(args, tmp_path, REV, "d" * 64)["ready"]
    prepare, upload, activate = run.call_args_list
    for call, mode in ((prepare, "--remote-prepare"), (activate, "--remote-activate")):
        assert call.args[:4] == ("ssh", "-o", "BatchMode=yes", "test.invalid")
        assert mode in call.args[4] and r.PATH_ENV in call.args[4] and REV in call.args[4]
        assert "--no-taskpolicy" not in call.args[4]
        assert call.kwargs["input"] == Path(r.__file__).read_bytes()
    assert upload.args == ("rsync", "-az", "-e", "ssh -o BatchMode=yes", str(tmp_path) + "/",
                           "test.invalid:OpenHealthAgentPersonal/releases/.staging-v1/")
    args.remote_root = "~/x;exit"
    with pytest.raises(r.ReleaseError):
        r.deploy(args, tmp_path, REV, "d" * 64)


def test_wrapper_respects_token_sources(tmp_path):
    cli = write(tmp_path / "wrapper", r.wrapper(tmp_path), 0o700)
    write(tmp_path / r.CLI, b'#!/bin/sh\nprintf "%s\\n" "$@"\n', 0o700)

    def invoke(*args, **env):
        return subprocess.check_output([cli, *args], env=dict(HOME=str(tmp_path), **env)).decode().splitlines()

    assert invoke("profile") == ["--token-file", str(tmp_path / ".config/openhealth/agent.token"), "profile"]
    assert invoke("profile", "--token-file=elsewhere") == ["profile", "--token-file=elsewhere"]
    assert invoke("--token-file", "other", "profile") == ["--token-file", "other", "profile"]
    assert invoke("profile", OPENHEALTH_AGENT_TOKEN="synthetic") == ["profile"]


@pytest.fixture
def host(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))
    args = r.parse(["--remote-prepare", "--rev", REV, "--tag", "v1",
                    "--app-dest", str(tmp_path / "apps" / r.APP)])
    remote = r.Remote(args)
    remote.root.mkdir()
    remote.execute()
    args.remote_prepare = False
    stage = remote.stage
    write(stage / "REVISION", (REV + "\n").encode())
    write(stage / r.APP / "Contents/Info.plist", plistlib.dumps({"name": "new"}))
    write(stage / r.SKILL / r.CLI, b"#!/bin/sh\nexit 0\n", 0o755)
    write(stage / r.SERVER / "file")
    write(stage / r.LOCK, b"lock")
    args.manifest = r.digest(write(stage / "SHA256SUMS", r.manifest(stage)))
    remote.current.symlink_to("old")
    old = remote.root / "old"
    write(old / r.PYTHON, mode=0o700)
    write(old / r.SERVER / "health_server/mac_runtime.py", b"legacy")
    write(remote.skill / "legacy")
    write(remote.cli, b"legacy", 0o755)
    write(remote.app / "legacy")
    warehouse = remote.root / "warehouse"
    warehouse.mkdir(mode=0o700)
    for name in ("warehouse.db", "warehouse.db-wal", "warehouse.db-shm", ".runtime.lock"):
        write(warehouse / name, name.encode())
    write(remote.owner, json.dumps(dict(root=str(warehouse), port=PORT, warehouse_id=IDENTITY)).encode())
    write(remote.desktop, json.dumps(dict(protocol="oha-desktop-read-v2", token=DUMMY,
                                         origin=f"http://127.0.0.1:{PORT}")).encode())
    write(remote.plist, plistlib.dumps(dict(Label=remote.label, KeepAlive=True, RunAtLoad=True,
          WorkingDirectory=str(old / r.SERVER),
          ProgramArguments=[str(remote.current / r.PYTHON), "-m", "health_server.mac_runtime",
                            "--config", str(remote.owner)],
          EnvironmentVariables={"PYTHONPATH": str(remote.current / r.SERVER), "OTHER": "same"})))
    remote.calls = []
    remote.fail = None
    remote.loaded = True
    remote.app_open = True
    remote.pids = {111}

    def fake_run(*args, **kw):
        remote.calls.append(args)
        if args[0] == "/bin/launchctl":
            if args[1] == "print":
                if not remote.loaded:
                    return result(113)
                value = plistlib.loads(remote.plist.read_bytes())
                program = value["ProgramArguments"][0]
                env = "".join(f"\t\t{k} => {v}\n" for k, v in value["EnvironmentVariables"].items())
                return result(out=(f" state = running\n pid = 999999\n program = {program}\n"
                                   f"\tenvironment = {{\n{env}\t}}\n").encode())
            if args[1] == "bootout":
                remote.loaded = False
            if args[1] == "bootstrap":
                if remote.fail == "bootstrap" and remote.current.resolve() == remote.release.resolve():
                    return result(6)
                remote.loaded = True
        elif args[0] == "pgrep":
            if not remote.app_open:
                return result(1)
            return result(out="\n".join(map(str, remote.pids)).encode())
        elif args[0] == "osascript":
            remote.app_open = False
        elif args[0] == "open":
            remote.app_open = True
            remote.pids = {222}
        elif args[0] == "uv" and args[1] == "venv":
            write(args[-1] / "bin/python3", mode=0o700)
        elif args[0] == "codesign" and args[-1] == remote.app and remote.fail == "app":
            raise r.ReleaseError("signature")
        elif args[0] == remote.cli:
            assert args[1] == "--help"
        elif remote.fail and remote.fail in args:
            raise r.ReleaseError("preflight")
        return result()

    monkeypatch.setattr(r, "run", fake_run)
    monkeypatch.setattr(r, "binding", lambda *a: (1, 2))
    monkeypatch.setattr(r, "probe", lambda *a: True)
    monkeypatch.setattr(r.os, "kill", Mock(side_effect=ProcessLookupError))
    return remote


def actions(host):
    return [args[1] for args in host.calls if args[0] == "/bin/launchctl"]


def test_activate_and_reuse(host):
    outcome = host.execute()
    assert outcome["ready"]
    assert "cleanup_warning" not in outcome
    assert actions(host) == ["print", "bootout", "print", "bootstrap", "kickstart", "print"]
    assert host.current.resolve() == host.release.resolve()
    assert os.readlink(host.skill) == str(host.current / r.SKILL)
    assert host.cli.read_bytes() == r.wrapper(host.skill)
    assert host.app_open and not (host.app / "legacy").exists()
    assert host.backup.stat().st_mode & 0o777 == 0o700
    for name in ("warehouse.db", "warehouse.db-wal", "warehouse.db-shm", ".runtime.lock"):
        assert (host.backup / "warehouse" / name).read_text() == name
    for name in ("setup/mac-owner.json", host.plist.name, "rollback_meta.json"):
        assert (host.backup / name).stat().st_mode & 0o777 == 0o600
    assert (host.backup / "skill/legacy").exists() and (host.backup / r.APP / "legacy").exists()
    assert (host.backup / "openhealth-cli").read_bytes() == b"legacy"
    meta = json.loads((host.backup / "rollback_meta.json").read_text())
    assert meta["current"] == "old" and meta["warehouse_id"] == IDENTITY and DUMMY not in str(meta)
    plist = plistlib.loads(host.plist.read_bytes())
    assert plist["ProgramArguments"] == [str(host.current / r.PYTHON), "-m", "health_server.mac_runtime",
                                         "--config", str(host.owner)]
    assert plist["WorkingDirectory"] == str(host.current)
    assert plist["EnvironmentVariables"] == {"PYTHONPATH": str(host.current / r.SERVER),
                                              "PYTHONSAFEPATH": "1", "OTHER": "same"}
    assert plist["KeepAlive"] and host.plist.stat().st_mode & 0o777 == 0o600
    venv = host.root / "venvs" / ("py312-" + r.digest(host.release / r.LOCK)[:12])
    assert (host.release / ".venv").resolve() == venv.resolve()
    create, install = [a for a in host.calls if a[0] == "uv"]
    assert create[1:4] == ("venv", "--python", "3.12")
    assert install[1:] == ("pip", "install", "--python", create[-1] / "bin/python3",
                           "--only-binary", ":all:", "--require-hashes", "-r", host.release / r.LOCK)
    assert any("import sqlcipher3, cryptography, pyhpke, starlette, uvicorn, markdown_it" in a[-1]
               for a in host.calls if "-c" in a)
    (host.release / ".venv").unlink()
    host.calls.clear()
    r.install_env(host.root, host.release)
    assert not any(a[0] == "uv" for a in host.calls)


@pytest.mark.parametrize("failure", ["exists", "current", "tamper", "missing", "traversal", "symlink",
                                     "codesign", "uv", "import health_server.mac_runtime", "desktop", "plist"])
def test_preflight_never_stops(host, failure):
    if failure == "exists":
        host.release.mkdir()
    elif failure == "current":
        r.link(host.current, "releases/v1")
    elif failure == "tamper":
        write(host.stage / r.LOCK, b"bad")
    elif failure == "missing":
        (host.stage / r.LOCK).unlink()
    elif failure == "traversal":
        write(host.stage / "SHA256SUMS", b"d" * 64 + b"  ../outside\n")
    elif failure == "symlink":
        (host.stage / "escape").symlink_to(host.root)
    elif failure == "desktop":
        host.desktop.chmod(0o644)
    elif failure == "plist":
        value = plistlib.loads(host.plist.read_bytes())
        value["ProgramArguments"][-1] = "/other"
        write(host.plist, plistlib.dumps(value))
    else:
        host.fail = failure
    with pytest.raises(r.ReleaseError):
        host.execute()
    assert "bootout" not in actions(host) and not (host.root / "backups").exists()


def fast_timeout(monkeypatch):
    monkeypatch.setattr(r, "time", Mock(wraps=r.time, monotonic=Mock(side_effect=itertools.count(0, 50))))


@pytest.mark.parametrize("busy", ["pid", "lock"])
def test_no_writes_after_stop_timeout(host, busy, monkeypatch):
    fast_timeout(monkeypatch)
    with (host.root / "warehouse/.runtime.lock").open("rb+") as lock:
        if busy == "lock":
            fcntl.flock(lock, fcntl.LOCK_EX)
        else:
            monkeypatch.setattr(r.os, "kill", lambda *a: None)
        with pytest.raises(r.ReleaseError, match="未释放"):
            host.execute()
    assert actions(host) == ["print", "bootout", "print"]
    assert not host.backup.exists() and os.readlink(host.current) == "old"


@pytest.mark.parametrize("failure", ["snapshot", "app", "bootstrap"])
@pytest.mark.parametrize("links", [True, False])
def test_pre_start_failure_restores_everything(host, failure, links, monkeypatch):
    if links:
        host.skill.rename(host.root / "other")
        host.skill.symlink_to(host.root / "other")
        host.cli.unlink()
        host.cli.symlink_to("prior")
    original = host.plist.read_bytes()
    if failure == "snapshot":
        monkeypatch.setattr(host, "snapshot", Mock(side_effect=OSError))
    else:
        host.fail = failure
    with pytest.raises(r.ReleaseError, match="启动前失败"):
        host.execute()
    assert host.loaded and host.app_open and actions(host)[-2:] == ["bootstrap", "kickstart"]
    assert host.plist.read_bytes() == original and (host.app / "legacy").exists()
    assert os.readlink(host.current) == "old" and (host.skill / "legacy").exists()
    assert host.skill.is_symlink() == links
    if links:
        assert os.readlink(host.cli) == "prior"
    else:
        assert host.cli.read_bytes() == b"legacy" and host.cli.stat().st_mode & 0o777 == 0o755


def test_post_start_failure_preserves_live_db_and_shows_backup(host, monkeypatch):
    def fail(*args):
        (host.warehouse / "warehouse.db").write_bytes(b"new writes")
        return False

    monkeypatch.setattr(r, "probe", fail)
    fast_timeout(monkeypatch)
    with pytest.raises(r.ReleaseError, match="严禁盲目") as exc:
        host.execute()
    assert str(host.backup) in str(exc.value) and DUMMY not in str(exc.value)
    assert (host.warehouse / "warehouse.db").read_bytes() == b"new writes"
    assert actions(host).count("bootstrap") == 1 and host.current.resolve() == host.release.resolve()


def test_binding_requires_both_live_locks_and_matching_pid(tmp_path):
    lock = write(tmp_path / ".runtime.lock")
    proof = write(tmp_path / ".runtime-binding.json",
                  json.dumps(dict(warehouse_id=IDENTITY, port=PORT, pid=42)).encode())
    with lock.open("rb+") as owner, proof.open("rb+") as live:
        fcntl.flock(owner, fcntl.LOCK_EX)
        assert r.binding(tmp_path, IDENTITY, PORT, 42) is None
        fcntl.flock(live, fcntl.LOCK_EX)
        assert r.binding(tmp_path, IDENTITY, PORT, 42) == (proof.stat().st_dev, proof.stat().st_ino)
        assert r.binding(tmp_path, IDENTITY, PORT, 43) is None
        assert r.binding(tmp_path, IDENTITY, PORT + 1, 42) is None
        fcntl.flock(owner, fcntl.LOCK_UN)
        assert r.binding(tmp_path, IDENTITY, PORT, 42) is None


@pytest.mark.parametrize("failure", [None, "changed", "unreachable", "paused", "wrong", "health", "auth"])
def test_probe_uses_only_bound_loopback_and_checks_status(tmp_path, monkeypatch, failure):
    desktop = write(tmp_path / "desktop-read.json", json.dumps(dict(
        protocol="oha-desktop-read-v2", origin=f"http://127.0.0.1:{PORT}", token=DUMMY)).encode())
    health, status = MagicMock(), MagicMock()
    response = health.getresponse.return_value.__enter__.return_value
    response.status = 503 if failure == "health" else 200
    response.read.return_value = b'{"status":"ok"}'
    response = status.getresponse.return_value.__enter__.return_value
    response.status = 401 if failure == "auth" else 200
    response.read.return_value = json.dumps(dict(runtime_reachable=failure != "unreachable",
        database_ready=failure != "paused", warehouse_id="other" if failure == "wrong" else IDENTITY)).encode()
    clients = Mock(side_effect=[health, status])
    monkeypatch.setattr(r.http.client, "HTTPConnection", clients)
    monkeypatch.setattr(r, "binding", Mock(side_effect=[1, 2 if failure == "changed" else 1]))
    assert r.probe(tmp_path, IDENTITY, PORT, 42, desktop) is (failure is None)
    for call in clients.call_args_list:
        assert call.args == ("127.0.0.1", PORT)
    health.request.assert_called_once_with("GET", "/healthz")
    if failure in ("health", "changed"):
        status.request.assert_not_called()
    else:
        assert status.auto_open is False
        status.request.assert_called_once_with("GET", "/local/v2/status",
                                               headers={"Authorization": "Bearer " + DUMMY})


def test_preflight_mismatch_stops_before_bootout(host, monkeypatch):
    monkeypatch.setattr(r, "binding", lambda *a: None)
    with pytest.raises(r.ReleaseError, match="原进程"):
        host.execute()
    assert actions(host) == ["print"]


def test_uncertain_bootstrap_does_not_relaunch_previous_owner(host, monkeypatch):
    original = r.launch

    def timeout(*args, **kw):
        if args[0] == "bootstrap":
            raise subprocess.TimeoutExpired("bootstrap", 8)
        return original(*args, **kw)

    monkeypatch.setattr(r, "launch", timeout)
    with pytest.raises(r.ReleaseError, match="新服务可能已启动"):
        host.execute()
    assert host.current.resolve() == host.release.resolve()
    assert (host.backup / "warehouse/warehouse.db").exists()


def test_no_previous_apps_or_links(host):
    host.app_open = False
    host.app.rename(host.root / "unrelated")
    host.current.unlink()
    plist = plistlib.loads(host.plist.read_bytes())
    plist["ProgramArguments"][0] = str(host.root / "old" / r.PYTHON)
    plist["EnvironmentVariables"]["PYTHONPATH"] = str(host.root / "old" / r.SERVER)
    write(host.plist, plistlib.dumps(plist))
    host.skill.rename(host.root / "unused")
    host.cli.unlink()
    assert host.execute()["ready"]
    assert not host.app_open and not any(a[0] in ("osascript", "open") for a in host.calls)
    assert host.current.is_symlink() and host.skill.is_symlink() and host.cli.is_file()


@pytest.mark.parametrize("fault", ["current", "no-op", "plist", "old-target", "skill"])
def test_unproven_rollback_never_restarts(host, fault, monkeypatch):
    link, publish, exchange = r.link, r.publish, r.exchange_dirs
    old_plist = host.plist.read_bytes()

    def restore_link(path, target):
        if path == host.current and target == "old":
            if fault == "current":
                raise OSError(28, "disk full")
            if fault == "no-op":
                return
            if fault == "old-target":
                (host.root / "old").rename(host.root / "moved")
                (host.root / "old").symlink_to(host.release)
        link(path, target)

    def publish_full(path, data, mode=0o600):
        if path == host.plist:
            # 故障注入在实际替换之后，旧 plist 同样经 current 启动。
            if fault == "plist":
                publish(path, data, mode)
            raise OSError(28, "disk full")
        publish(path, data, mode)

    def swap(left, right):
        if fault == "skill" and right == host.skill and right.is_symlink():
            raise OSError(28, "disk full")
        exchange(left, right)

    monkeypatch.setattr(r, "publish", publish_full)
    monkeypatch.setattr(r, "link", restore_link)
    monkeypatch.setattr(r, "exchange_dirs", swap)
    with pytest.raises(r.ReleaseError, match="人工介入.*严禁盲目") as exc:
        host.execute()
    assert str(host.backup) in str(exc.value)
    assert "bootstrap" not in actions(host) and "kickstart" not in actions(host)
    assert not host.loaded and not host.app_open
    if fault == "current":
        assert host.current.resolve() == host.release.resolve() and host.plist.read_bytes() == old_plist


@pytest.mark.parametrize("wrong", ["program", "pythonpath", "missing", "unsafe", "inherited", "duplicate"])
def test_launchd_runtime_paths_required_even_if_database_healthy(host, wrong, monkeypatch):
    host.execute()
    state = r.launch("print", host.target).stdout
    entry = b"PYTHONPATH => " + os.fsencode(host.current / r.SERVER)
    if wrong == "program":
        state = state.replace(os.fsencode(host.current / r.PYTHON), b"/old/python")
    elif wrong == "pythonpath":
        state = state.replace(entry, b"PYTHONPATH => /old")
    elif wrong == "missing":
        state = state.replace(entry, b"")
    elif wrong == "unsafe":
        state = state.replace(b"PYTHONSAFEPATH => 1", b"")
    elif wrong == "inherited":
        state = state.replace(b"environment =", b"inherited environment =")
    else:
        state = state.replace(entry, entry + b"\n\t\tPYTHONPATH => /old")
    monkeypatch.setattr(r, "launch", Mock(return_value=result(out=state)))
    probe = Mock(return_value=True)
    monkeypatch.setattr(r, "probe", probe)
    assert not host.ready()
    probe.assert_not_called()


def test_launched_python_ignores_shadow_module_in_working_directory(host):
    host.execute()
    value = plistlib.loads(host.plist.read_bytes())
    for base, marker in ((host.current, "shadow"), (host.current / r.SERVER, "selected")):
        write(base / "health_server/__init__.py")
        write(base / "health_server/mac_runtime.py", f"print('{marker}')".encode())
    # 使用当前测试解释器真正执行 -m，确保工作目录内同名包无法截获入口。
    command = value["ProgramArguments"]
    assert subprocess.check_output([os.sys.executable, "-B", *command[1:]],
                                   cwd=value["WorkingDirectory"],
                                   env=value["EnvironmentVariables"]).strip() == b"selected"


@pytest.mark.parametrize("rollback", [False, True])
def test_eio_retry_and_non_killing_kickstart(host, rollback, monkeypatch):
    original = r.run
    attempts = []
    kicks = []

    def transient(*args, **kwargs):
        if args[:2] == ("/bin/launchctl", "bootstrap"):
            attempts.append(kwargs["timeout"])
            if len(attempts) < 3:
                return result(5)
        if args[:2] == ("/bin/launchctl", "kickstart"):
            kicks.append((args[2:], kwargs["timeout"]))
        return original(*args, **kwargs)

    clock = Mock(wraps=r.time, sleep=Mock())
    monkeypatch.setattr(r, "time", clock)
    monkeypatch.setattr(r, "run", transient)
    if rollback:
        monkeypatch.setattr(host, "snapshot", Mock(side_effect=OSError))
        with pytest.raises(r.ReleaseError, match="启动前失败"):
            host.execute()
        assert os.readlink(host.current) == "old"
    else:
        assert host.execute()["ready"]
    assert len(attempts) == 3 and all(0 < limit <= 3 for limit in attempts)
    assert [c.args[0] for c in clock.sleep.call_args_list] == [0.1, 0.2]
    assert len(kicks) == 1 and kicks[0][0] == ("-p", host.target) and kicks[0][1] > 10


@pytest.mark.parametrize("code", [5, 6])
def test_bootstrap_retry_limit_and_non_eio(host, code, monkeypatch):
    clock = Mock(wraps=r.time, monotonic=Mock(side_effect=itertools.count(0, 0.25)), sleep=Mock())
    monkeypatch.setattr(r, "time", clock)
    launch = Mock(return_value=result(code))
    monkeypatch.setattr(r, "launch", launch)
    assert not r.bootstrap(host.domain, host.plist)
    if code == 5:
        assert 1 < launch.call_count < 10
        assert max(c.args[0] for c in clock.sleep.call_args_list) <= 0.5
    else:
        assert launch.call_count == 1 and not clock.sleep.called


def test_readiness_survives_ten_second_throttle(host, monkeypatch):
    now = [0]
    clock = Mock(wraps=r.time, monotonic=lambda: now[0], sleep=lambda t: now.__setitem__(0, now[0] + t))
    monkeypatch.setattr(r, "time", clock)
    monkeypatch.setattr(r, "probe", lambda *a: now[0] >= 11)
    assert host.execute()["ready"] and now[0] >= 11


@pytest.mark.parametrize("lost", [subprocess.TimeoutExpired("ssh", 10), OSError("disconnected"),
                                  result(255), result(1, b"invalid"), result(out=b"not json"),
                                  result(out=b"null"), result(out=b'{"ready":false}'),
                                  result(out=b'{"ready":true}'), result(out=b'{"prepared":true}')])
def test_uncertain_activation_always_warns(tmp_path, monkeypatch, lost):
    args = r.parse(["--deploy", "--tag", "v1", "--ssh-target", "test.invalid"])
    send = Mock(side_effect=[result(out=b'{"prepared":true}'), result(), lost])
    monkeypatch.setattr(r, "run", send)
    with pytest.raises(r.ReleaseError, match="激活回执不明.*迁移.*严禁盲目.*warehouse/.*现库") as exc:
        r.deploy(args, tmp_path, REV, "d" * 64)
    assert "backups/pre-v1-" in str(exc.value) and send.call_count == 3


@pytest.mark.parametrize("failure", [None, "before", "after"])
def test_directory_skill_exchange_has_no_gap(host, failure, monkeypatch):
    exchange = r.exchange_dirs
    before = host.skill.stat().st_ino
    seen = []

    def observe(left, right):
        if right == host.skill:
            assert (host.backup / "skill/legacy").exists()
            assert right.is_dir() and left.is_dir()
            if failure == "before":
                raise r.ReleaseError("不支持交换")
            seen.append(right.is_symlink())
        exchange(left, right)
        if right == host.skill:
            assert right.is_dir() and left.is_dir()
            assert right.is_symlink() != seen[-1]
            assert (right / (r.CLI if right.is_symlink() else "legacy")).exists()

    monkeypatch.setattr(r, "exchange_dirs", observe)
    if failure:
        if failure == "after":
            host.fail = "app"
        with pytest.raises(r.ReleaseError, match="启动前失败"):
            host.execute()
        assert seen == ([] if failure == "before" else [False, True])
        assert host.skill.stat().st_ino == before and (host.skill / "legacy").exists()
        assert host.loaded
    else:
        assert host.execute()["ready"] and seen == [False]


def test_app_launched_during_backup_quits_all_and_reopens(host, monkeypatch):
    host.app_open = False
    original = host.snapshot

    def snapshot():
        original()
        host.app_open = True
        host.pids = {111, 112}

    monkeypatch.setattr(host, "snapshot", snapshot)
    assert host.execute()["ready"]
    quit_calls = [a for a in host.calls if a[0] == "osascript"]
    assert len(quit_calls) == 1 and quit_calls[0][-2:] == ("111", "112")
    assert host.pids == {222} and host.app_open
    assert [a[0] for a in host.calls if a[0] in ("osascript", "open")] == ["osascript", "open"]


def test_old_app_reappearing_cannot_pass_acceptance(host, monkeypatch):
    reopen = host.reopen

    def stale():
        reopen()
        host.pids.add(111)

    monkeypatch.setattr(host, "reopen", stale)
    with pytest.raises(r.ReleaseError, match="严禁盲目"):
        host.execute()
    assert host.current.resolve() == host.release.resolve()


@pytest.mark.parametrize("failure, expected", [
    ("accept", "严禁盲目用旧库覆盖现库"),
    ("rollback", "人工介入"),
    ("restart", "旧服务重启失败"),
    ("switch", "已恢复原文件"),
    (None, None),
])
def test_cleanup_failure_preserves_activation_receipt(host, monkeypatch, failure, expected):
    switch = host.switch
    cleanup = Mock(side_effect=PermissionError("private detail"))

    def switch_with_cleanup_error(undo, temp):
        temp.callback(cleanup)
        if failure == "rollback":
            undo.callback(Mock(side_effect=OSError("undo failed")))
        switch(undo, temp)

    monkeypatch.setattr(host, "switch", switch_with_cleanup_error)
    if failure == "accept":
        monkeypatch.setattr(host, "accept", Mock(side_effect=r.ReleaseError("not ready")))
    elif failure:
        host.fail = "app"
        if failure == "restart":
            monkeypatch.setattr(r, "bootstrap", Mock(return_value=False))

    host.args.remote_activate = True
    monkeypatch.setattr(r, "Remote", lambda args: host)
    if failure:
        with pytest.raises(r.ReleaseError, match=expected) as error:
            r.main(host.args)
        message = str(error.value)
        assert str(host.backup) in message and "private detail" not in message
        receipt = result(1, json.dumps({"release_error": message}).encode())
    else:
        outcome = r.main(host.args)
        assert outcome["ready"] and outcome["cleanup_warning"]
        assert "private detail" not in outcome["cleanup_warning"]
        receipt = result(out=json.dumps(outcome).encode())
    cleanup.assert_called_once_with()
    if failure in ("accept", None):
        assert host.loaded and host.current.resolve() == host.release.resolve()
        assert actions(host).count("bootstrap") == 1
    else:
        assert (host.app / "legacy").exists() and (host.skill / "legacy").exists()
        assert host.loaded == (failure == "switch")

    # 通过 M4 的回执解析路径再核对一次，不发起真实 SSH。
    send = Mock(side_effect=[result(out=b'{"prepared":true}'), result(), receipt])
    monkeypatch.setattr(r, "run", send)
    args = r.parse(["--deploy", "--tag", "v1", "--ssh-target", "test.invalid"])
    if failure:
        with pytest.raises(r.ReleaseError) as remote_error:
            r.deploy(args, host.release, REV, host.args.manifest)
        assert str(remote_error.value) == message
    else:
        assert r.deploy(args, host.release, REV, host.args.manifest) == outcome


def test_old_app_refusing_exit_is_not_terminated_again_on_rollback(host, monkeypatch):
    terminate = Mock(side_effect=r.ReleaseError("旧 App 未退出"))
    monkeypatch.setattr(r, "terminate_apps", terminate)
    with pytest.raises(r.ReleaseError, match="旧 App 未退出.*已恢复原文件"):
        host.execute()
    terminate.assert_called_once_with({111})
    assert host.app_swapped is False and host.app_open and host.pids == {111}
    assert (host.app / "legacy").exists() and os.readlink(host.current) == "old"
    assert host.loaded and actions(host)[-2:] == ["bootstrap", "kickstart"]


def test_failed_app_exchange_does_not_mark_app_swapped(host, monkeypatch):
    exchange = r.exchange_dirs
    assert host.app_swapped is False
    host.app_swapped = True  # 即使复用对象，新一轮激活也必须重置标记。

    def fail_app_swap(left, right):
        if right == host.app:
            assert host.app_swapped is False
            raise r.ReleaseError("App 交换失败")
        exchange(left, right)

    monkeypatch.setattr(r, "exchange_dirs", fail_app_swap)
    with pytest.raises(r.ReleaseError, match="App 交换失败.*已恢复原文件"):
        host.execute()
    assert host.app_swapped is False and (host.app / "legacy").exists()
    assert host.loaded and host.app_open and actions(host)[-2:] == ["bootstrap", "kickstart"]


@pytest.mark.parametrize("refuses_exit", [False, True])
def test_rollback_stops_app_started_during_exchange_before_restart(host, monkeypatch, refuses_exit):
    exchange, terminate, run = r.exchange_dirs, r.terminate_apps, r.run
    events = []

    def swap(left, right):
        exchange(left, right)
        if right == host.app and not (host.app / "legacy").exists():
            host.app_open = True
            host.pids = {333}

    def quit_apps(pids):
        if pids == {333}:
            assert host.app_swapped is True
            assert (host.app / "legacy").exists() and os.readlink(host.current) == "old"
            events.append("quit stray")
            if refuses_exit:
                return  # 即使退出请求返回成功，也必须再检查 PID。
        terminate(pids)

    def observe(*args, **kwargs):
        if args[:2] == ("/bin/launchctl", "bootstrap") or args[0] == "open":
            assert not host.app_open and (host.app / "legacy").exists()
            events.append("bootstrap" if args[0] != "open" else "open")
        return run(*args, **kwargs)

    monkeypatch.setattr(r, "exchange_dirs", swap)
    monkeypatch.setattr(r, "terminate_apps", quit_apps)
    monkeypatch.setattr(r, "run", observe)
    if refuses_exit:
        with pytest.raises(r.ReleaseError, match="人工介入.*严禁盲目"):
            host.execute()
        assert events == ["quit stray"] and not host.loaded
        assert "bootstrap" not in actions(host) and "kickstart" not in actions(host)
    else:
        with pytest.raises(r.ReleaseError, match="替换期间.*已恢复原文件"):
            host.execute()
        assert events == ["quit stray", "bootstrap", "open"]
        assert host.loaded and host.app_open and host.pids == {222}
