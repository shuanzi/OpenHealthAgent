from __future__ import annotations

from contextlib import asynccontextmanager, nullcontext
import hmac
import json
import logging
import time
from typing import Optional

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse
from starlette.concurrency import run_in_threadpool

from .audit import AuditRepository
from .config import HealthServerConfig
from .database import initialize_database, DATABASE_ERRORS
from .secure_auth import credential_active
from .diagnostics import build_diagnostics
from .inbox import DeferredInbox
from .ingest import IngestConflictError, IngestRepository, IngestValidationError
from .openclaw import (
    OpenClawConflictError,
    OpenClawNotFoundError,
    OpenClawRepository,
    OpenClawValidationError,
)
from .security import AuthenticationError, HMACVerifier, ReplayGuard
from .summary import SummaryRepository


logger = logging.getLogger(__name__)


def _reject_json_constant(value: str):
    raise json.JSONDecodeError("invalid JSON constant", value, 0)


def _new_app() -> FastAPI:
    return FastAPI(title="OpenHealthAgent health-server", version="0.1.0")


def _install_local_routes(app: FastAPI) -> None:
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



def install_mobile_routes(app: FastAPI) -> None:
    deferred_inbox = DeferredInbox()

    @app.post("/api/v1/mobile/ingest-batch")
    async def ingest_batch(request: Request):
        body = await request.body()
        return await run_in_threadpool(store_ingest, request, body)

    def store_ingest(request: Request, body: bytes):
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
            result = IngestRepository(
                app.state.config,
                delivery_recipient=getattr(app.state, "delivery_recipient", None),
            ).ingest_batch(payload)
        except AuthenticationError as exc:
            raise HTTPException(status_code=401, detail="device unavailable") from exc
        except IngestValidationError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except IngestConflictError as exc:
            raise HTTPException(status_code=409, detail=str(exc)) from exc
        try:
            with getattr(app.state, "summary_lock", nullcontext()):
                SummaryRepository(
                    app.state.config,
                    app.state.config.inbox_dir,
                ).rebuild_after_ingest(result.affected_dates, defer=deferred_inbox.submit)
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
        return IngestRepository(app.state.config).sync_status(device_id)



def install_worker_routes(app: FastAPI) -> None:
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
        try:
            with getattr(app.state, "summary_lock", nullcontext()):
                context = SummaryRepository(config, config.inbox_dir).build_context(
                    days=parsed_days, scope=scope,
                )
        except Exception:
            _audit_openclaw_context_query(
                config,
                days=parsed_days,
                scope=scope,
                authorization_status="failed",
                metadata={"failure_reason": "context-build-failed"},
            )
            raise
        _audit_openclaw_context_query(
            config,
            days=parsed_days,
            scope=scope,
            authorization_status="success",
            period=context.get("period"),
        )
        return context

    @app.get("/api/v1/openclaw/events")
    def openclaw_events(request: Request, consumer: str, limit: str = "10"):
        _require_openclaw_token(request, action="events.list")
        try:
            parsed_limit = int(limit)
            events = OpenClawRepository(
                app.state.config, app.state.config.inbox_dir
            ).list_events(consumer, parsed_limit)
        except (ValueError, OpenClawValidationError) as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {"events": events}

    @app.post("/api/v1/openclaw/events/{event_id}/ack")
    async def openclaw_event_ack(event_id: str, request: Request):
        await run_in_threadpool(_require_openclaw_token, request, "event.ack")
        payload = await _read_json_object(request)
        return await run_in_threadpool(event_ack, event_id, payload)

    def event_ack(event_id, payload):
        if set(payload) != {"consumer", "request_id"}:
            raise HTTPException(status_code=400, detail="invalid ack payload")
        try:
            return OpenClawRepository(
                app.state.config, app.state.config.inbox_dir
            ).ack_event(event_id, payload["consumer"], payload["request_id"])
        except OpenClawNotFoundError as exc:
            raise HTTPException(status_code=404, detail=str(exc)) from exc
        except OpenClawValidationError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc

    @app.post("/api/v1/openclaw/audit", status_code=202)
    async def openclaw_audit(request: Request):
        await run_in_threadpool(_require_openclaw_token, request, "tool.call")
        payload = await _read_json_object(request)
        return await run_in_threadpool(tool_call, payload)

    def tool_call(payload):
        try:
            audit_id = OpenClawRepository(
                app.state.config, app.state.config.inbox_dir
            ).write_tool_audit(payload)
        except OpenClawValidationError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        return {"audit_id": audit_id, "status": "accepted"}

    @app.post("/api/v1/openclaw/reports", status_code=201)
    async def openclaw_report(request: Request):
        await run_in_threadpool(_require_openclaw_token, request, "report.write")
        payload = await _read_json_object(request)
        return await run_in_threadpool(report_write, payload)

    def report_write(payload):
        try:
            return OpenClawRepository(
                app.state.config, app.state.config.inbox_dir
            ).write_report(payload)
        except OpenClawConflictError as exc:
            raise HTTPException(status_code=409, detail=str(exc)) from exc
        except OpenClawValidationError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from exc
        except DATABASE_ERRORS as exc:
            logger.error("openclaw report persistence failed: %s", type(exc).__name__)
            raise HTTPException(
                status_code=500, detail="report persistence failed"
            ) from exc


def _install_routes(app: FastAPI) -> None:
    _install_local_routes(app)
    install_mobile_routes(app)
    install_worker_routes(app)


def create_app(config: Optional[HealthServerConfig] = None) -> FastAPI:
    resolved_config = config or HealthServerConfig.from_env()
    if resolved_config.secure_storage:
        raise ValueError("encrypted profile requires dual-entry runtime")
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
        if resolved_config.secure_storage:
            raise ValueError("encrypted profile requires dual-entry runtime")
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
    raw_path = request.scope.get("raw_path")
    try:
        target = raw_path.decode("ascii") if raw_path is not None else request.url.path
        if query := request.scope.get("query_string"):
            target += "?" + query.decode("ascii")
    except UnicodeDecodeError as exc:
        raise HTTPException(status_code=401, detail="invalid device signature") from exc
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
    if not supplied or not hmac.compare_digest(supplied.encode(), token.encode()):
        return "invalid-token"
    if not credential_active(request.app.state.config, supplied):
        return "revoked-token"
    return None


def _require_openclaw_token(request: Request, action: str) -> None:
    authorization_error = _openclaw_context_authorization_error(request)
    if not authorization_error:
        return
    AuditRepository(request.app.state.config).write(
        actor="openclaw",
        action=action,
        resource_type="openclaw_api",
        metadata={
            "authorization_status": "denied",
            "denial_reason": authorization_error,
        },
    )
    raise HTTPException(status_code=401, detail="invalid openclaw token")


async def _read_json_object(request: Request):
    body = await request.body()
    try:
        payload = json.loads(body.decode("utf-8"), parse_constant=_reject_json_constant)
    except (UnicodeDecodeError, json.JSONDecodeError, ValueError) as exc:
        raise HTTPException(status_code=400, detail="invalid-payload") from exc
    if not isinstance(payload, dict):
        raise HTTPException(status_code=400, detail="json body must be an object")
    return payload


def _audit_openclaw_context_query(
    config: HealthServerConfig,
    days,
    scope: str,
    authorization_status: str,
    metadata: Optional[dict] = None,
    period: Optional[dict] = None,
) -> None:
    audit_metadata = dict(metadata or {})
    audit_metadata["authorization_status"] = authorization_status
    AuditRepository(config).write(
        actor="openclaw",
        action="context.query",
        resource_type="openclaw_context",
        scope={
            "query_scope": {
                "scope": scope,
                "purpose": "interactive_context",
                "metric": "core_metrics",
                "granularity": "daily",
                "days": days,
            },
            "date_range": {
                "start_date": (period or {}).get("start_date"),
                "end_date": (period or {}).get("end_date"),
            },
        },
        metadata=audit_metadata,
    )
