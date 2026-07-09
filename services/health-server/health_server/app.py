from __future__ import annotations

from contextlib import asynccontextmanager
import json
import time
from typing import Optional

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse

from .config import HealthServerConfig
from .database import initialize_database
from .diagnostics import build_diagnostics
from .ingest import IngestConflictError, IngestRepository, IngestValidationError
from .security import AuthenticationError, HMACVerifier, ReplayGuard


def _reject_json_constant(value: str):
    raise json.JSONDecodeError("invalid JSON constant", value, 0)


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

    @app.post("/api/v1/mobile/ingest-batch")
    async def ingest_batch(request: Request):
        body = await request.body()
        authenticated_device = _authenticate_request(request, body)
        try:
            payload = json.loads(
                body.decode("utf-8"), parse_constant=_reject_json_constant
            )
        except (UnicodeDecodeError, json.JSONDecodeError, ValueError) as exc:
            raise HTTPException(status_code=400, detail="invalid-payload") from exc
        if not isinstance(payload, dict):
            raise HTTPException(status_code=400, detail="json body must be an object")
        if payload.get("device_id") != authenticated_device.device_id:
            raise HTTPException(status_code=401, detail="device mismatch")
        try:
            result = IngestRepository(app.state.config.db_path).ingest_batch(payload)
        except IngestValidationError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except IngestConflictError as exc:
            raise HTTPException(status_code=409, detail=str(exc)) from exc
        return JSONResponse(status_code=202, content=result.as_response())

    @app.get("/api/v1/mobile/sync-status")
    def sync_status(request: Request, device_id: str):
        authenticated_device = _authenticate_request(request, b"")
        if authenticated_device.device_id != device_id:
            raise HTTPException(status_code=401, detail="device mismatch")
        return IngestRepository(app.state.config.db_path).sync_status(device_id)


def create_app(config: Optional[HealthServerConfig] = None) -> FastAPI:
    resolved_config = config or HealthServerConfig.from_env()
    initialize_database(resolved_config)

    app = _new_app()
    app.state.config = resolved_config
    app.state.replay_guard = ReplayGuard()
    _install_routes(app)
    return app


def create_asgi_app() -> FastAPI:
    @asynccontextmanager
    async def lifespan(app: FastAPI):
        resolved_config = HealthServerConfig.from_env()
        initialize_database(resolved_config)
        app.state.config = resolved_config
        app.state.replay_guard = ReplayGuard()
        yield

    app = FastAPI(
        title="OpenHealthAgent health-server",
        version="0.1.0",
        lifespan=lifespan,
    )
    _install_routes(app)
    return app


app = create_asgi_app()


def _authenticate_request(request: Request, body: bytes):
    config = request.app.state.config
    target = request.url.path
    if request.url.query:
        target = "%s?%s" % (target, request.url.query)
    verifier = HMACVerifier(
        allowed_devices=config.allowed_devices,
        replay_guard=request.app.state.replay_guard,
        timestamp_window_seconds=config.hmac_window_seconds,
    )
    try:
        return verifier.verify(
            method=request.method,
            path=target,
            body=body,
            headers=request.headers,
            now=int(time.time()),
        )
    except AuthenticationError as exc:
        raise HTTPException(status_code=401, detail="invalid device signature") from exc
