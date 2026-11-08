"""RW3 reference wire protocol. Both destinations are fixed private services."""

import datetime
import hashlib
import hmac
import http.client
import json
import re
import time
import uuid
from contextlib import closing

HOOK = "/hooks/health"
SUMMARY = "/api/v1/integrations/summary"
REF = "summary/7d"
MAX_BODY = 8192


def wire_signature(secret, epoch, nonce, body):
    prefix = f"v1\nPOST\n{HOOK}\n{epoch}\n{nonce}\n".encode()
    return hmac.new(secret.encode(), prefix + body, hashlib.sha256).hexdigest()


def headers_for(body, secret, epoch=None):
    stamp = str(int(time.time()) if epoch is None else epoch)
    nonce = str(uuid.uuid4())
    return {"Content-Type": "application/json", "X-RW3-Timestamp": stamp,
            "X-RW3-Nonce": nonce, "X-RW3-Signature": wire_signature(secret, stamp, nonce, body)}


def authenticated(headers, body, secret):
    keys = ("X-RW3-Timestamp", "X-RW3-Nonce", "X-RW3-Signature")
    if any(len(headers.get_all(key, [])) != 1 for key in keys):
        return False
    stamp, nonce, signature = (headers[key] for key in keys)
    return bool(re.fullmatch(r"[0-9]{1,12}", stamp)
                and abs(int(time.time()) - int(stamp)) <= 300
                and re.fullmatch(r"[a-f0-9-]{36}", nonce)
                and re.fullmatch(r"[a-f0-9]{64}", signature)
                and hmac.compare_digest(wire_signature(secret, stamp, nonce, body), signature))


def validate(event):
    if not isinstance(event, dict) or set(event) != {"event_id", "type", "affected_dates", "context_ref"}:
        raise ValueError("invalid event fields")
    if (event["type"] != "health.daily.updated" or event["context_ref"] != REF
            or str(uuid.UUID(event["event_id"])) != event["event_id"]):
        raise ValueError("unsupported event")
    dates = event["affected_dates"]
    if not isinstance(dates, list) or len(dates) > 90:
        raise ValueError("invalid date list")
    for date in dates:
        if not isinstance(date, str) or datetime.date.fromisoformat(date).isoformat() != date:
            raise ValueError("invalid date")


def post(body, headers):
    with closing(http.client.HTTPConnection("rw3-receiver.railway.internal", 8081, timeout=3)) as conn:
        conn.request("POST", HOOK, body, headers)
        response = conn.getresponse()
        response.read(128)
        return response.status


def deliver_once(event, secret):
    try:
        validate(event)
        body = json.dumps(event, separators=(",", ":"), sort_keys=True).encode()
    except (ValueError, TypeError, AttributeError):
        return "invalid_event"
    try:
        return str(post(body, headers_for(body, secret)))
    except (OSError, http.client.HTTPException):
        return "transport"
