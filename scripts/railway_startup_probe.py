"""Run inside a disposable server image with no network and optional scratch /data."""

import asyncio
import os
import socket
import sys
from pathlib import Path
from unittest.mock import patch

from health_server.config import ConfigError
from health_server.railway_runtime import load_config, serve


def rejects(call, error, label):
    try:
        call()
    except error:
        return
    sys.exit("probe: " + label)


if sys.argv[1] == "unmounted":
    rejects(load_config, ConfigError, "accepted missing volume")
else:
    config = load_config()
    for key, value in [
        ("HEALTH_SERVER_ALLOWED_DEVICES", "{}"),
        ("HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN", ""),
        ("HEALTH_SERVER_DEPLOYMENT_PROFILE", ""),
        ("HEALTH_SERVER_ENV", "production"),
    ]:
        with patch.dict(os.environ, {key: value}):
            rejects(load_config, ConfigError, "accepted unsafe config")
    config.inbox_dir.chmod(0o500)
    rejects(load_config, ConfigError, "accepted unwritable inbox")
    config.inbox_dir.chmod(0o700)
    link = config.inbox_dir / "escape"
    link.symlink_to("/tmp")
    rejects(load_config, ConfigError, "accepted volume escape")
    link.unlink()
    public = int(os.environ["PORT"])
    private = int(os.environ["HEALTH_SERVER_INTERNAL_PORT"])
    with patch.dict(os.environ, {"HEALTH_SERVER_INTERNAL_PORT": str(public)}):
        rejects(lambda: asyncio.run(serve()), ConfigError, "accepted identical ports")
    for occupied, other in [(private, public), (public, private)]:
        with socket.create_server(("127.0.0.1", occupied)):
            rejects(lambda: asyncio.run(serve()), OSError, "accepted occupied port")
            # No half-running listener after the other bind failed.
            with socket.create_server(
                ("::", other), family=socket.AF_INET6, dualstack_ipv6=True
            ):
                pass

if Path("/data/db/health.db").exists():
    sys.exit("probe: startup rejection created a database")
