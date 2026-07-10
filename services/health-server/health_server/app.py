from __future__ import annotations

from contextlib import asynccontextmanager
import hmac
import json
import logging
import time
from typing import Optional

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse

from .audit import AuditRepository
from .config import HealthServerConfig
from .database import initialize_database
from .diagnostics import build_diagnostics
from .ingest import IngestConflictError, IngestRepository, IngestValidationError
from .security import AuthenticationError, HMACVerifier, ReplayGuard
from .summary import SummaryRepository


logger = logging.getLogger(__name__)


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
        try:
            SummaryRepository(
                app.state.config.db_path,
                app.state.config.inbox_dir,
            ).rebuild_after_ingest(result.affected_dates)
        except Exception as exc:
            # Summaries and Inbox files are rebuildable after the ingest commit.
            logger.warning(
                "post-ingest summary rebuild failed: %s",
                type(exc).__name__,
            )
        return JSONResponse(status_code=202, content=result.as_response())

    @app.get("/api/v1/mobile/sync-status")
    def sync_status(request: Request, device_id: str):
        authenticated_device = _authenticate_request(request, b"")
        if authenticated_device.device_id != device_id:
            raise HTTPException(status_code=401, detail="device mismatch")
        return IngestRepository(app.state.config.db_path).sync_status(device_id)

    @app.get("/api/v1/openclaw/context")
    def openclaw_context(request: Request, days: str = "7", scope: str = "summary"):
        config = app.state.config
        authorization_error = _openclaw_context_authorization_error(request)
        if authorization_error:
            _audit_openclaw_context_query(
                config,
                days=days,
                scope=scope,
                authorization_status="denied",
                metadata={"denial_reason": authorization_error},
            )
            raise HTTPException(status_code=401, detail="invalid openclaw token")
        try:
            parsed_days = int(days)
        except ValueError:
            _audit_openclaw_context_query(
                config,
                days=days,
                scope=scope,
                authorization_status="rejected",
                metadata={"rejection_reason": "invalid-days"},
            )
            raise HTTPException(status_code=400, detail="days must be an integer")
        if parsed_days < 1 or parsed_days > 90:
            _audit_openclaw_context_query(
                config,
                days=parsed_days,
                scope=scope,
                authorization_status="rejected",
                metadata={"rejection_reason": "invalid-days"},
            )
            raise HTTPException(status_code=400, detail="days must be between 1 and 90")
        if scope != "summary":
            _audit_openclaw_context_query(
                config,
                days=days,
                scope=scope,
                authorization_status="rejected",
                metadata={"rejection_reason": "invalid-scope"},
            )
            raise HTTPException(status_code=400, detail="scope must be summary")
        _audit_openclaw_context_query(
            config,
            days=parsed_days,
            scope=scope,
            authorization_status="success",
        )
        context = SummaryRepository(config.db_path, config.inbox_dir).build_context(
            days=parsed_days,
            scope=scope,
        )
        return context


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


def _openclaw_context_authorization_error(request: Request) -> Optional[str]:
    token = request.app.state.config.openclaw_context_token
    if not token:
        return "token-not-configured"
    supplied = request.headers.get("X-OpenClaw-Token")
    if not supplied or not hmac.compare_digest(supplied, token):
        return "invalid-token"
    return None


def _audit_openclaw_context_query(
    config: HealthServerConfig,
    days,
    scope: str,
    authorization_status: str,
    metadata: Optional[dict] = None,
) -> None:
    audit_metadata = dict(metadata or {})
    audit_metadata["authorization_status"] = authorization_status
    AuditRepository(config.db_path).write(
        actor="openclaw",
        action="context.query",
        resource_type="openclaw_context",
        scope={"days": days, "scope": scope},
        metadata=audit_metadata,
    )
