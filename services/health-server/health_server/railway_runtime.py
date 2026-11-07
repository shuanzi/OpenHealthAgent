"""Start the synthetic-only dual listener. Local deployments still use app:app."""

import asyncio
import os
import signal
import socket
import sys
from contextlib import ExitStack, nullcontext
from pathlib import Path

import uvicorn
from uvicorn.protocols.http.h11_impl import H11Protocol

from .cloud_apps import RailwayApps
from .config import ConfigError, HealthServerConfig
from .database import initialize_database
from .secure_storage import runtime_lock


class PublicProtocol(H11Protocol):
    """Bound the first header before h11 sees it. Public responses close the connection."""

    max_header = 16 * 1024
    header_seconds = 15

    def connection_made(self, transport):
        super().connection_made(transport)
        self.header = bytearray()
        self.deadline = self.loop.call_later(self.header_seconds, transport.abort)

    def connection_lost(self, exc):
        self.deadline.cancel()
        super().connection_lost(exc)

    def data_received(self, data):
        if self.header is None:
            return super().data_received(data)
        # Inspect only the remaining header budget. The rest can already be body.
        count = min(len(data), self.max_header - len(self.header))
        self.header.extend(data[:count])
        if b"\r\n\r\n" not in self.header:
            if len(self.header) == self.max_header:
                self.transport.abort()
            return
        self.deadline.cancel()
        header_chunk = bytes(self.header)
        self.header = None
        super().data_received(header_chunk)
        if count < len(data) and not self.transport.is_closing():
            super().data_received(data[count:])


class CoordinatedServer(uvicorn.Server):
    async def on_tick(self, counter):
        if not self.should_exit and any(not s.is_serving() for s in self.servers):
            raise RuntimeError("listener closed")
        return await super().on_tick(counter)

    def capture_signals(self):
        return nullcontext()


def load_config():
    config = HealthServerConfig.from_env().validate()
    plain = (config.deployment_profile == "railway-synthetic"
             and os.getenv("HEALTH_SERVER_ENCRYPTION_MODE") == "plaintext"
             and config.allow_plaintext_storage)
    secure = config.deployment_profile == "railway-secure-synthetic" and config.secure_storage
    if (
        not (plain or secure) or config.environment != "test"
        or config.openclaw_webhook_url
        or config.hmac_window_seconds != 300
    ):
        raise ConfigError("invalid synthetic profile")
    secrets = [*config.allowed_devices.values(), config.openclaw_context_token]
    if (
        not config.allowed_devices
        or any(not s or len(s.encode()) < 32 for s in secrets)
        or len(set(secrets)) != len(secrets)
    ):
        raise ConfigError("invalid synthetic credentials")
    if os.geteuid() == 0:
        raise ConfigError("non-root server required")
    root = Path("/data")
    # Same-device Linux bind mounts are invisible to os.path.ismount().
    mounts = Path("/proc/self/mountinfo")
    mounted = mounts.is_file() and any(
        line.split()[4] == "/data" for line in mounts.read_text().splitlines()
    )
    if (
        not mounted
        or root.is_symlink()
        or config.db_path != root / "db/health.db"
        or config.inbox_dir != root / "inbox"
    ):
        raise ConfigError("invalid volume layout")
    for folder in (config.db_path.parent, config.inbox_dir):
        if folder.is_symlink():
            raise ConfigError("invalid volume path")
        if not config.secure_storage:
            folder.mkdir(exist_ok=True)
        if not os.access(folder, os.W_OK) or any(
            p.is_symlink() for p in folder.rglob("*")
        ):
            raise ConfigError("invalid volume permissions or symlink")
    return config


def listener(port):
    # Linux dual stack accepts Railway private IPv6 and local/container IPv4.
    return socket.create_server(
        ("::", port), family=socket.AF_INET6, dualstack_ipv6=True
    )


async def serve():
    os.umask(0o077)
    config = load_config()
    ports = int(os.environ["PORT"]), int(os.environ["HEALTH_SERVER_INTERNAL_PORT"])
    if ports[0] == ports[1] or not all(0 < port <= 65535 for port in ports):
        raise ConfigError("invalid listener ports")
    stop = asyncio.Event()
    servers = []

    def ready():
        return (
            not stop.is_set()
            and len(servers) == 2
            and all(
                server.started
                and not server.should_exit
                and all(s.is_serving() for s in server.servers)
                for server in servers
            )
        )

    loop = asyncio.get_running_loop()
    with ExitStack() as stack:
        sockets = [stack.enter_context(listener(port)) for port in ports]
        if config.secure_storage:
            stack.enter_context(runtime_lock(config))
        initialize_database(config)
        apps = RailwayApps(config, ready)
        for sig in (signal.SIGTERM, signal.SIGINT):
            loop.add_signal_handler(sig, stop.set)
            stack.callback(loop.remove_signal_handler, sig)
        for app, protocol, headers in (
            (apps.public, PublicProtocol, [("connection", "close")]),
            (apps.private, H11Protocol, []),
        ):
            settings = uvicorn.Config(
                app,
                http=protocol,
                ws="none",
                lifespan="off",
                proxy_headers=False,
                headers=[*headers, ("cache-control", "no-store")],
                access_log=False,
                server_header=False,
                log_level="critical",
                timeout_graceful_shutdown=25,
            )
            servers.append(CoordinatedServer(settings))
        tasks = [
            asyncio.create_task(s.serve(sockets=[sock]))
            for s, sock in zip(servers, sockets)
        ]
        stopping = asyncio.create_task(stop.wait())
        try:
            await asyncio.wait([*tasks, stopping], return_when=asyncio.FIRST_COMPLETED)
            unexpected = not stop.is_set()
        finally:
            stop.set()
            for s in servers:
                s.should_exit = True
            stopping.cancel()
            results = await asyncio.gather(*tasks, return_exceptions=True)
            if apps.public.pending:
                await asyncio.wait(list(apps.public.pending), timeout=3)
        if unexpected or any(isinstance(result, BaseException) for result in results):
            raise RuntimeError("listener stopped")


if __name__ == "__main__":
    try:
        asyncio.run(serve())
    except Exception:  # noqa: BLE001 - startup errors must not expose settings or credentials
        sys.exit("Railway health-server startup or listener failed")
