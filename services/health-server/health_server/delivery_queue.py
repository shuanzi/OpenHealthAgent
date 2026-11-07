"""Private RW3 dispatch queue. The server owns the only health database connection."""

import hashlib
import hmac
import json
import os
import re
import time
import uuid
from contextlib import closing

from fastapi import HTTPException, Request, Response

from .config import ConfigError
from .secure_auth import credential_active
from .database import ROOT, connect

RECIPIENT = "rw3-private-receiver"
ROUTE = "/api/v1/integrations/deliveries"
LEASE_SECONDS = 10
MAX_ATTEMPTS = 3


def claim(db_path):
    with closing(connect(db_path)) as db, db:
        db.execute("BEGIN IMMEDIATE")
        now = time.time()
        db.execute(
            """UPDATE webhook_delivery SET state='failed', lease_id=NULL, last_result='lease_expired'
               WHERE recipient=? AND state='leased' AND due_at<=? AND attempts=?""",
            (RECIPIENT, now, MAX_ATTEMPTS),
        )
        row = db.execute(
            """SELECT d.event_id, json_extract(e.payload_json,'$.affected_dates')
               FROM webhook_delivery d JOIN event_outbox e ON e.id=d.event_id
               WHERE d.recipient=? AND d.state IN ('pending','leased') AND d.due_at<=?
               ORDER BY d.due_at, d.event_id LIMIT 1""", (RECIPIENT, now),
        ).fetchone()
        if row is None:
            return None
        event_id, dates = row
        affected_dates = json.loads(dates)
        # An ingest can cover more days than the light-event wire contract allows.
        if not isinstance(affected_dates, list) or len(affected_dates) > 90:
            db.execute(
                """UPDATE webhook_delivery SET state='failed', lease_id=NULL, last_result='invalid_event'
                   WHERE recipient=? AND event_id=?""", (RECIPIENT, event_id),
            )
            return None
        lease = str(uuid.uuid4())
        db.execute(
            """UPDATE webhook_delivery SET state='leased', attempts=attempts+1, lease_id=?,
                      due_at=?, last_result=CASE WHEN state='leased' THEN 'lease_expired' ELSE last_result END
               WHERE recipient=? AND event_id=?""", (lease, now + LEASE_SECONDS, RECIPIENT, event_id),
        )
        return {"lease": lease, "event": {"event_id": event_id, "type": "health.daily.updated",
                "affected_dates": affected_dates, "context_ref": "summary/7d"}}


def finish(db_path, event_id, lease, result):
    with closing(connect(db_path)) as db, db:
        db.execute("BEGIN IMMEDIATE")
        now = time.time()
        row = db.execute(
            """SELECT attempts FROM webhook_delivery WHERE recipient=? AND event_id=?
               AND state='leased' AND lease_id=? AND due_at>?""", (RECIPIENT, event_id, lease, now),
        ).fetchone()
        if row is None:
            return False
        attempts, = row
        due = now
        if result.startswith("2"):
            state = "delivered"
        elif (result in {"transport", "408", "429"} or result.startswith("5")) and attempts < MAX_ATTEMPTS:
            state = "pending"
            due += 5 * attempts
        else:
            state = "failed"
        db.execute(
            """UPDATE webhook_delivery SET state=?, due_at=?, lease_id=NULL, last_result=?
               WHERE recipient=? AND event_id=?""", (state, due, result, RECIPIENT, event_id),
        )
        return True


def install_private_dispatch(private, config):
    digest = os.getenv("RW3_DISPATCH_SHA256", "")
    if not digest:
        return None
    reader = os.getenv("RW3_READER_SHA256", "")
    if (config.environment != "test" or not reader or not re.fullmatch(r"[0-9a-f]{64}", digest)
            or hmac.compare_digest(digest, reader)):
        raise ConfigError("invalid synthetic dispatch configuration")
    for existing in [config.openclaw_context_token, config.db_key, *config.allowed_devices.values()]:
        if existing and hmac.compare_digest(hashlib.sha256(existing.encode()).hexdigest(), digest):
            raise ConfigError("dispatch requires a separate credential")
    with closing(connect(config)) as db:
        db.executescript((ROOT / "contracts/schema_rw3_private_delivery.sql").read_text())

    def authorize(request):
        auth = request.headers.getlist("authorization")
        credential = re.fullmatch(r"Bearer ([!-~]{32,256})", auth[0]) if len(auth) == 1 else None
        if (not credential or not hmac.compare_digest(hashlib.sha256(credential[1].encode()).hexdigest(), digest)
                or not credential_active(config, credential[1])):
            raise HTTPException(401, "invalid dispatch credential")

    @private.post(ROUTE + "/claim", response_model=None)
    def claim_route(request: Request):
        authorize(request)
        job = claim(config)
        return job if job is not None else Response(status_code=204)

    @private.post(ROUTE + "/{event_id}/result")
    def result_route(event_id: str, request: Request):
        authorize(request)
        leases = request.headers.getlist("x-delivery-lease")
        results = request.headers.getlist("x-delivery-result")
        if (len(leases) != 1 or len(results) != 1
                or not re.fullmatch(r"[2-5][0-9]{2}|transport|invalid_event", results[0])):
            raise HTTPException(400, "invalid delivery result")
        if not finish(config, event_id, leases[0], results[0]):
            raise HTTPException(409, "inactive delivery lease")
        return Response(status_code=204)

    return RECIPIENT
