import asyncio
import time

import pytest
from fastapi.testclient import TestClient
from health_server.cloud_apps import RailwayApps
from health_server.config import HealthServerConfig
from health_server.database import initialize_database
from health_server.security import sign_request


@pytest.fixture
def apps(tmp_path):
    config = HealthServerConfig(
        tmp_path / "warehouse.db",
        "test",
        "plaintext",
        True,
        {"fixture": "a" * 64},
        openclaw_context_token="b" * 64,
    )
    initialize_database(config)
    return RailwayApps(config, lambda: True)


def test_listeners_do_not_share_routes(apps):
    def routes(app):
        return {
            (method, route.path) for route in app.routes for method in route.methods
        }

    assert routes(apps.public.app) == {
        ("GET", "/healthz"),
        ("POST", "/api/v1/mobile/ingest-batch"),
        ("GET", "/api/v1/mobile/sync-status"),
    }
    assert routes(apps.private) == {
        ("GET", "/readyz"),
        ("GET", "/api/v1/openclaw/context"),
        ("GET", "/api/v1/openclaw/events"),
        ("POST", "/api/v1/openclaw/events/{event_id}/ack"),
        ("POST", "/api/v1/openclaw/reports"),
        ("POST", "/api/v1/openclaw/audit"),
    }
    public, private = TestClient(apps.public), TestClient(apps.private)
    assert public.get("/healthz").json() == {"status": "ok"}
    assert private.get("/readyz").json() == {"status": "ok"}
    headers = {
        "X-OpenClaw-Token": "b" * 64,
        "X-Forwarded-Host": "health-server.railway.internal",
    }
    for path in [
        "/docs",
        "/api/v1/admin/diagnostics",
        "/readyz",
        "/api/v1/openclaw/events",
    ]:
        assert public.get(path, headers=headers).status_code == 404
    assert private.get("/api/v1/mobile/sync-status").status_code == 404
    assert (
        private.get("/api/v1/openclaw/events?consumer=health-assistant").status_code
        == 401
    )
    assert public.post("/healthz").status_code == 405
    assert public.get("/healthz/").status_code == 404


def test_exact_target_and_replay(apps):
    client = TestClient(apps.public)
    target = "/api/v1/mobile/sync-status?device_id=%66ixture"
    now = int(time.time())
    headers = {
        "X-Device-Id": "fixture",
        "X-Timestamp": str(now),
        "X-Signature": sign_request("a" * 64, "GET", target, now, b""),
    }
    assert client.get(target.replace("%66", "f"), headers=headers).status_code == 401
    assert client.get(target, headers=headers).status_code == 200
    assert client.get(target, headers=headers).status_code == 401
    assert (
        client.get(
            target.replace("/mobile/", "/%6dobile/"), headers=headers
        ).status_code
        == 404
    )


def test_oversize_body_fails_before_ingest(apps):
    client = TestClient(apps.public)
    headers = {
        "X-Device-Id": "fixture",
        "X-Timestamp": str(int(time.time())),
        "X-Signature": "f" * 64,
    }
    assert (
        client.post(
            "/api/v1/mobile/ingest-batch", content=b"x" * (1024**2 + 1), headers=headers
        ).status_code
        == 413
    )


def test_volume_schema_failure_is_visible_on_both_probes(apps):
    db = apps.private.state.config.db_path
    db.rename(db.with_suffix(".gone"))
    for app, url in [(apps.public, "/healthz"), (apps.private, "/readyz")]:
        assert TestClient(app).get(url).status_code == 503
    assert not db.exists()


def test_timeout_retains_slot_until_business_finishes(monkeypatch):
    from health_server import public_admission as policy

    async def scenario():
        started = asyncio.Event()
        finish = asyncio.Event()

        async def busy(scope, receive, send):
            started.set()
            await finish.wait()

        gate = policy.PublicAdmission(busy)
        monkeypatch.setattr(policy, "RESPONSE_SECONDS", 0.02)
        scope = {
            "type": "http",
            "method": "POST",
            "raw_path": b"/api/v1/mobile/ingest-batch",
            "headers": [
                (b"x-device-id", b"test"),
                (b"x-signature", b"f" * 64),
                (b"x-timestamp", b"123"),
            ],
        }

        async def receive():
            return {"type": "http.request", "body": b"x"}

        codes = []

        async def send(msg):
            if "status" in msg:
                codes.append(msg["status"])

        tasks = [asyncio.create_task(gate(scope, receive, send)) for _ in range(4)]
        await asyncio.wait_for(started.wait(), 1)
        await asyncio.gather(*tasks)
        assert codes == [503] * 4
        assert gate.in_flight == 4
        await gate(scope, receive, send)
        assert codes[-1] == 429
        finish.set()
        await asyncio.gather(*gate.pending)
        assert gate.in_flight == 0

    asyncio.run(scenario())


def test_chunked_limit_and_slow_body(monkeypatch):
    from health_server import public_admission as policy

    async def scenario():
        async def forbidden(*args):
            pytest.fail("request reached business code")

        gate = policy.PublicAdmission(forbidden)
        monkeypatch.setattr(policy, "BODY_LIMIT", 8)
        monkeypatch.setattr(policy, "BODY_SECONDS", 0.04)
        scope = {
            "type": "http",
            "method": "POST",
            "raw_path": b"/api/v1/mobile/ingest-batch",
            "headers": [
                (b"x-device-id", b"test"),
                (b"x-signature", b"f" * 64),
                (b"x-timestamp", b"123"),
            ],
        }
        codes = []

        async def send(msg):
            if "status" in msg:
                codes.append(msg["status"])

        async def chunk():
            return {"type": "http.request", "body": b"123", "more_body": True}

        async def slow():
            await asyncio.sleep(0.015)
            return {"type": "http.request", "body": b"x", "more_body": True}

        await gate(scope, chunk, send)
        await gate(scope, slow, send)
        assert codes == [413, 408]
        assert gate.in_flight == 0

    asyncio.run(scenario())


def test_listener_failure_stops_both_without_reinitializing(tmp_path, monkeypatch):
    import socket

    from health_server import railway_runtime as runtime

    config = HealthServerConfig(tmp_path / "test.db", "test", "plaintext", True)
    ports = []
    for _ in range(2):
        with socket.create_server(("127.0.0.1", 0)) as sock:
            ports.append(sock.getsockname()[1])
    assert ports[0] != ports[1]
    monkeypatch.setenv("PORT", str(ports[0]))
    monkeypatch.setenv("HEALTH_SERVER_INTERNAL_PORT", str(ports[1]))
    monkeypatch.setattr(runtime, "load_config", lambda: config)
    monkeypatch.setattr(
        runtime, "listener", lambda p: socket.create_server(("127.0.0.1", p))
    )
    monkeypatch.setattr(runtime.os, "umask", lambda mode: 0)
    calls, servers = [], []
    original = runtime.CoordinatedServer

    class TestServer(original):
        def __init__(self, *args):
            super().__init__(*args)
            servers.append(self)

    def init(cfg):
        calls.append(cfg)
        initialize_database(cfg)

    monkeypatch.setattr(runtime, "CoordinatedServer", TestServer)
    monkeypatch.setattr(runtime, "initialize_database", init)

    async def fail_one_listener():
        task = asyncio.create_task(runtime.serve())
        async with asyncio.timeout(3):
            while len(servers) != 2 or not all(s.started for s in servers):
                await asyncio.sleep(0.005)
            servers[1].servers[0].close()
            with pytest.raises(RuntimeError, match="listener"):
                await task
        assert len(calls) == 1
        assert not any(sock.is_serving() for s in servers for sock in s.servers)

    asyncio.run(fail_one_listener())


def test_cloud_credentials_and_volume_fail_closed(monkeypatch):
    from health_server.config import ConfigError
    from health_server.railway_runtime import load_config

    monkeypatch.setenv("HEALTH_SERVER_DEPLOYMENT_PROFILE", "railway-synthetic")
    monkeypatch.setenv("HEALTH_SERVER_ENV", "production")
    monkeypatch.setenv("HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE", "true")
    monkeypatch.setenv("HEALTH_SERVER_ENCRYPTION_MODE", "plaintext")
    with pytest.raises(ConfigError):
        load_config()
    monkeypatch.setenv("HEALTH_SERVER_ENV", "test")
    monkeypatch.setenv("HEALTH_SERVER_ALLOWED_DEVICES", '{"test":"1234"}')
    with pytest.raises(ConfigError, match="credentials"):
        load_config()
    monkeypatch.setenv("HEALTH_SERVER_ALLOWED_DEVICES", '{"test":"' + "a" * 64 + '"}')
    monkeypatch.setenv("HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN", "b" * 64)
    monkeypatch.setattr("os.geteuid", lambda: 10001)
    monkeypatch.setenv("HEALTH_SERVER_DB_PATH", "/tmp/not-mounted.db")
    with pytest.raises(ConfigError, match="volume"):
        load_config()
