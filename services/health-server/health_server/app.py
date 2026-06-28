from __future__ import annotations

from contextlib import asynccontextmanager
from typing import Optional

from fastapi import FastAPI

from .config import HealthServerConfig
from .database import initialize_database
from .diagnostics import build_diagnostics


def _new_app() -> FastAPI:
    return FastAPI(title="OpenHealthAgent health-server", version="0.1.0")


def _install_routes(app: FastAPI) -> None:
    @app.get("/healthz")
    def healthz():
        config = app.state.config
        return {
            "status": "ok",
            "service": "health-server",
            "environment": config.environment,
        }

    @app.get("/api/v1/admin/diagnostics")
    def diagnostics():
        return build_diagnostics(app.state.config)


def create_app(config: Optional[HealthServerConfig] = None) -> FastAPI:
    resolved_config = config or HealthServerConfig.from_env()
    initialize_database(resolved_config)

    app = _new_app()
    app.state.config = resolved_config
    _install_routes(app)
    return app


def create_asgi_app() -> FastAPI:
    @asynccontextmanager
    async def lifespan(app: FastAPI):
        resolved_config = HealthServerConfig.from_env()
        initialize_database(resolved_config)
        app.state.config = resolved_config
        yield

    app = FastAPI(
        title="OpenHealthAgent health-server",
        version="0.1.0",
        lifespan=lifespan,
    )
    _install_routes(app)
    return app


app = create_asgi_app()
