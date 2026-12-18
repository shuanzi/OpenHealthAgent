"""仅使用临时仓库、合成凭据与本地模拟的 launchd/SSH，不接触真实设备。"""
import fcntl
import hashlib
import itertools
import json
import os
from pathlib import Path
import plistlib
import re
import stat
import subprocess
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


def test_dry_run_archives_requested_commit(tmp_path, monkeypatch):
    repo = tmp_path / "repo"
    repo.mkdir()

    def git(*args):
        return subprocess.check_output(["git", *args], cwd=repo).decode().strip()

    git("init", "-q")
    for name in (r.SERVER + "/file", "contracts/file", r.LOCK):
        write(repo / name, b"original")
    write(repo / r.SKILL / r.CLI, mode=0o755)
    script = write(repo / r.MAC / "scripts/build_app_bundle.sh", b"""set -e
test "$PWD" = "$(cd "$(dirname "$0")/../../.." && pwd)"
test "$OHA_MAC_CONFIGURATION" = release
test -z "$OHA_PYTHON_EXECUTABLE$OHA_SERVER_PYTHONPATH$OHA_KEYCHAIN_HELPER"
test "$(cat services/health-server/file)" = original
mkdir -p "$OHA_MAC_SCRATCH_PATH" "$OHA_MAC_OUTPUT_DIR/OpenHealthMac.app/Contents"
cp contracts/info "$OHA_MAC_OUTPUT_DIR/OpenHealthMac.app/Contents/Info.plist"
""")
    write(repo / "contracts/info", plistlib.dumps({"x": "ok"}))
    git("add", ".")
    git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "base")
    revision = git("rev-parse", "HEAD")
    script.write_text("exit 1")
    write(repo / r.SERVER / "file", b"dirty")
    write(repo / "contracts/untracked")
    for key in ("OHA_PYTHON_EXECUTABLE", "OHA_SERVER_PYTHONPATH", "OHA_KEYCHAIN_HELPER"):
        monkeypatch.setenv(key, "dirty")
    monkeypatch.setattr(r, "__file__", str(repo / "scripts/release_m1_runtime.py"))
    real = r.run
    calls = []

    def local(*args, **kwargs):
        calls.append(args)
        assert args[0] in ("git", "bash", "codesign")
        if args[0] == "codesign":
            return result()
        return real(*args, **kwargs)

    monkeypatch.setattr(r, "run", local)
    stage = tmp_path / "stage"
    args = r.parse(["--dry-run", "--stage-dir", str(stage), "--keep-stage"])
    summary = r.main(args)
    release = stage / "release"
    assert summary["revision"] == revision
    assert re.fullmatch(r"rel-\d{8}-\d{6}-" + revision[:7], summary["tag"])
    assert summary["runtime_lock_sha256"] == hashlib.sha256(b"original").hexdigest()
    assert summary["app_verified"] and summary["file_count"] == 7 and summary["planned_steps"]
    assert (release / "REVISION").read_text() == revision + "\n"
    assert (release / r.SERVER / "file").read_bytes() == b"original"
    assert not (release / "contracts/untracked").exists()
    assert stat.S_IMODE(release.stat().st_mode) == stat.S_IMODE(stage.stat().st_mode) == 0o700
    assert calls[-1] == ("codesign", "--verify", "--deep", "--strict", release / r.APP)
    with pytest.raises(FileExistsError):
        r.main(args)
    with r.stage_dir(r.parse(["--dry-run"])) as temporary:
        assert temporary.is_dir()
    assert not temporary.exists()


@pytest.mark.parametrize("value", [{"OHADefaultPythonExecutable": ""}, {"OHADefaultServerPythonPath": ""},
                                   {"OHAKeychainHelperPath": ""}, {"x": ["prefix/Users/"]},
                                   {"x": {"y": "/home/"}}, "/private/tmp/build"])
def test_plist_rejects_local_settings(value):
    with pytest.raises(r.ReleaseError):
        r.validate_info(value)


def test_transport_sends_script_and_uses_openrsync(tmp_path, monkeypatch):
    args = r.parse(["--deploy", "--tag", "v1", "--ssh-target", "test.invalid"])
    run = Mock(side_effect=[result(out=b'{"prepared":true}'), result(), result(out=b'{"ready":true}')])
    monkeypatch.setattr(r, "run", run)
    assert r.deploy(args, tmp_path, REV, "d" * 64)["ready"]
    prepare, upload, activate = run.call_args_list
    for call, mode in ((prepare, "--remote-prepare"), (activate, "--remote-activate")):
        assert call.args[:4] == ("ssh", "-o", "BatchMode=yes", "test.invalid")
        assert mode in call.args[4] and r.PATH_ENV in call.args[4] and REV in call.args[4]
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
    write(remote.plist, plistlib.dumps(dict(Label=remote.label, KeepAlive=True,
          ProgramArguments=["old", "-m", "health_server.mac_runtime", "--config", str(remote.owner)],
          EnvironmentVariables={"PYTHONPATH": "old", "OTHER": "same"})))
    remote.calls = []
    remote.fail = None
    remote.loaded = True
    remote.app_open = True

    def fake_run(*args, **kw):
        remote.calls.append(args)
        if args[0] == "/bin/launchctl":
            if args[1] == "print":
                if not remote.loaded:
                    return result(113)
                program = plistlib.loads(remote.plist.read_bytes())["ProgramArguments"][0]
                return result(out=f" state = running\n pid = 999999\n program = {program}\n".encode())
            if args[1] == "bootout":
                remote.loaded = False
            if args[1] == "bootstrap":
                if remote.fail == "bootstrap" and remote.current.resolve() == remote.release.resolve():
                    return result(5)
                remote.loaded = True
        elif args[0] == "pgrep":
            return result(int(not remote.app_open))
        elif args[0] == "osascript":
            remote.app_open = False
        elif args[0] == "open":
            remote.app_open = True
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
    assert plist["EnvironmentVariables"] == {"PYTHONPATH": str(host.current / r.SERVER), "OTHER": "same"}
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
    host.skill.rename(host.root / "unused")
    host.cli.unlink()
    assert host.execute()["ready"]
    assert not host.app_open and not any(a[0] in ("osascript", "open") for a in host.calls)
    assert host.current.is_symlink() and host.skill.is_symlink() and host.cli.is_file()
