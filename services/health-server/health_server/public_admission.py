"""Admission on the public Railway listener. State is owned by one event loop."""

import asyncio
import re
import time

from starlette.responses import JSONResponse

MOBILE = {
    b"/api/v1/mobile/ingest-batch": "POST",
    b"/api/v1/mobile/sync-status": "GET",
}
BODY_LIMIT = 1024 * 1024
BODY_SECONDS = 15
RESPONSE_SECONDS = 30


async def reject(scope, receive, send, code):
    await JSONResponse({"detail": "request rejected"}, status_code=code)(
        scope, receive, send
    )


class PublicAdmission:
    def __init__(self, app):
        self.app = app
        self.tokens = 10.0
        self.updated = time.monotonic()
        self.in_flight = 0
        self.pending = set()

    def admit(self):
        now = time.monotonic()
        self.tokens = min(10.0, self.tokens + (now - self.updated) * 5)
        self.updated = now
        if self.tokens < 1 or self.in_flight >= 4:
            return False
        self.tokens -= 1
        self.in_flight += 1
        return True

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)
        path = scope["raw_path"]
        method = scope["method"]
        if path == b"/healthz" and method == "GET":
            return await self.app(scope, receive, send)
        if path not in MOBILE and path != b"/healthz":
            return await reject(scope, receive, send, 404)
        if method != MOBILE.get(path):
            return await reject(scope, receive, send, 405)
        if not self.admit():
            return await reject(scope, receive, send, 429)

        job = None
        try:
            headers = dict(scope["headers"])
            required = (b"x-device-id", b"x-timestamp", b"x-signature")
            if (
                any(
                    sum(k == name for k, _ in scope["headers"]) != 1
                    for name in required
                )
                or not headers.get(b"x-device-id")
                or not re.fullmatch(rb"[0-9]{1,12}", headers.get(b"x-timestamp", b""))
                or not re.fullmatch(rb"[a-f0-9]{64}", headers.get(b"x-signature", b""))
            ):
                return await reject(scope, receive, send, 401)
            length = headers.get(b"content-length", b"0")
            if not length.isdigit() or len(length) > 20 or int(length) > BODY_LIMIT:
                return await reject(scope, receive, send, 413)
            body = bytearray()
            async with asyncio.timeout(BODY_SECONDS):
                while True:
                    event = await receive()
                    if event["type"] == "http.disconnect":
                        return
                    chunk = event.get("body", b"")
                    if len(body) + len(chunk) > BODY_LIMIT:
                        return await reject(scope, receive, send, 413)
                    body.extend(chunk)
                    if not event.get("more_body"):
                        break
            if method == "GET" and body:
                return await reject(scope, receive, send, 400)

            async def replay():
                return {"type": "http.request", "body": bytes(body), "more_body": False}

            messages = []

            async def collect(message):
                messages.append(message)

            job = asyncio.create_task(self.app(scope, replay, collect))
            self.pending.add(job)
            job.add_done_callback(self.finished)
            await asyncio.wait_for(asyncio.shield(job), timeout=RESPONSE_SECONDS)
            for message in messages:
                await send(message)
        except TimeoutError:
            return await reject(scope, receive, send, 503 if job else 408)
        finally:
            if job is None:
                self.in_flight -= 1

    def finished(self, job):
        self.pending.discard(job)
        self.in_flight -= 1
        if not job.cancelled():
            job.exception()
