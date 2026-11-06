import http.client
import secrets
import socket
import sqlite3
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from functools import partial
from pathlib import Path

import pytest
import railway_synthetic_check as check
import uvicorn

sys.path.insert(
    0, str(Path(__file__).resolve().parents[1] / "services" / "health-server")
)
from health_server.cloud_apps import RailwayApps
from health_server.config import HealthServerConfig
from health_server.database import initialize_database


@pytest.mark.parametrize(
    "host",
    [
        "localhost",
        "127.0.0.1",
        "test.up.railway.app:80",
        "test.up.railway.app.evil.invalid",
        "user@test.up.railway.app",
        "https://test.up.railway.app",
        "test.up.railway.app/path",
    ],
)
def test_rejects_unapproved_public_targets(host):
    with pytest.raises(check.CheckFailed):
        check.connection_factory({"RW2_PATH": "public-https", "RW2_PUBLIC_HOST": host})


def test_network_path_selection():
    public = check.connection_factory(
        {"RW2_PATH": "public-https", "RW2_PUBLIC_HOST": "test.up.railway.app"}
    )
    assert public.func is http.client.HTTPSConnection and public.args == (
        "test.up.railway.app",
        443,
    )
    private = check.connection_factory(
        {"RW2_PATH": "private-8080", "RAILWAY_ENVIRONMENT_NAME": "synthetic"}
    )
    assert private.args == ("health-server.railway.internal", 8080)
    with pytest.raises(check.CheckFailed):
        check.connection_factory(
            {"RW2_PATH": "private-8080", "RAILWAY_ENVIRONMENT_NAME": "production"}
        )
    with pytest.raises(check.CheckFailed):
        check.connection_factory({})


def test_stops_on_redirect_without_disclosing_response_or_credentials(
    monkeypatch, capsys
):
    def redirect(connect, method, target, body, headers):
        assert method == "GET" and target == "/healthz" and not headers
        return 302, b"sensitive-fixture"

    monkeypatch.setenv("RW2_PATH", "public-https")
    monkeypatch.setenv("RW2_PUBLIC_HOST", "test.up.railway.app")
    monkeypatch.setenv("RW2_DEVICE_ID", "rw2-test")
    key = secrets.token_hex(32)
    monkeypatch.setenv("RW2_DEVICE_SECRET", key)
    monkeypatch.setattr(check, "exchange", redirect)
    assert check.main() == 1
    err = capsys.readouterr().err
    assert (
        "302" in err
        and "sensitive-fixture" not in err
        and "rw2-test" not in err
        and key not in err
    )


def test_signed_cases_against_public_listener(tmp_path):
    device, secret = "rw2-test", secrets.token_hex(32)
    config = HealthServerConfig(
        tmp_path / "warehouse.db",
        "test",
        "plaintext",
        True,
        {device: secret},
        inbox_dir=tmp_path / "inbox",
    )
    initialize_database(config)
    app = RailwayApps(config, lambda: True).public
    server = uvicorn.Server(
        uvicorn.Config(app, log_level="critical", access_log=False, lifespan="off")
    )
    with (
        socket.create_server(("127.0.0.1", 0)) as listener,
        ThreadPoolExecutor(1) as pool,
    ):
        running = pool.submit(server.run, sockets=[listener])
        try:
            deadline = time.monotonic() + 5
            while not server.started:
                if running.done() or time.monotonic() > deadline:
                    pytest.fail("本地服务启动失败")
                time.sleep(0.01)
            connect = partial(
                http.client.HTTPConnection, *listener.getsockname(), timeout=3
            )
            check.run_checks(partial(check.exchange, connect), device, secret)
        finally:
            server.should_exit = True
            running.result(timeout=5)
    with sqlite3.connect(config.db_path) as db:
        assert db.execute("SELECT count(*) FROM ingest_batches").fetchone() == (1,)
