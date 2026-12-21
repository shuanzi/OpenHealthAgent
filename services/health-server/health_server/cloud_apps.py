from contextlib import closing, nullcontext
from threading import Lock

from fastapi import FastAPI
from starlette.concurrency import run_in_threadpool
from starlette.responses import JSONResponse

from .app import install_mobile_routes, install_worker_routes
from .database import SCHEMA_VERSION, connect, DATABASE_ERRORS
from .secure_auth import PersistentReplayGuard
from .delivery_queue import install_private_dispatch
from .integration_reader import install_private_reader
from .public_admission import PublicAdmission
from .security import ReplayGuard


class RailwayApps:
    def __init__(self, config, listeners_ready):
        public, private = (
            FastAPI(
                docs_url=None, redoc_url=None, openapi_url=None, redirect_slashes=False
            )
            for _ in range(2)
        )
        guard = PersistentReplayGuard(config) if config.secure_storage else ReplayGuard()
        # Plaintext Inbox publishers order their own short replacement step.
        # Holding the listener lock across staging would also delay mobile uploads.
        summary_lock = Lock() if config.secure_storage else nullcontext()
        for app in (public, private):
            app.state.config = config
            app.state.replay_guard = guard
            app.state.summary_lock = summary_lock
        install_mobile_routes(public)
        install_worker_routes(private)
        install_private_reader(private, config)
        public.state.delivery_recipient = install_private_dispatch(private, config)

        def query_ready():
            # Read-only open prevents a missing volume from creating a new database.
            with closing(
                connect(config, readonly=True, timeout=1)
            ) as db:
                return bool(
                    db.execute(
                        "SELECT 1 FROM schema_version WHERE version=?",
                        (SCHEMA_VERSION,),
                    ).fetchone()
                )

        def probe():
            busy = False

            async def readiness():
                nonlocal busy
                ok = False
                if listeners_ready() and not busy:
                    busy = True
                    try:
                        ok = await run_in_threadpool(query_ready) and listeners_ready()
                    except (OSError, *DATABASE_ERRORS):
                        pass
                    finally:
                        busy = False
                return JSONResponse(
                    {"status": "ok" if ok else "unavailable"},
                    status_code=200 if ok else 503,
                )

            return readiness

        public.add_api_route("/healthz", probe(), methods=["GET"])
        private.add_api_route("/readyz", probe(), methods=["GET"])
        self.public = PublicAdmission(public)
        self.private = private
