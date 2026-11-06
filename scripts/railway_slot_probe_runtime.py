"""Temporary RW2 synthetic start command. The server image does not include this file."""

import asyncio
import http.client
import json
import os
import sqlite3
import sys
import threading
import time
import uuid
from contextlib import closing


def warehouse(batch_ids):
    from health_server.openclaw import _today_brief_report_id

    with closing(sqlite3.connect("file:/data/db/health.db?mode=ro", uri=True)) as db:
        batches = db.execute(
            "SELECT count(*) FROM ingest_batches WHERE status='accepted' AND id IN (?,?,?,?)",
            batch_ids,
        ).fetchone()[0]
        events = db.execute(
            "SELECT id, event_type, status FROM event_outbox "
            "WHERE json_extract(payload_json, '$.batch_id') IN (?,?,?,?)", batch_ids,
        ).fetchall()
        reports = acks = 0
        for event_id, kind, _ in events:
            if kind == "health.daily.updated":
                report_id = _today_brief_report_id("event:" + event_id)
                reports += db.execute(
                    "SELECT count(*) FROM insights WHERE id=? AND status='active'", (report_id,),
                ).fetchone()[0]
                acks += db.execute(
                    "SELECT EXISTS(SELECT 1 FROM audit_log WHERE action='event.ack' AND resource_id=?)",
                    (event_id,),
                ).fetchone()[0]
        return batches, sum(row[2] == "consumed" for row in events), len(events), reports, acks


def private_ready():
    with closing(http.client.HTTPConnection("health-server.railway.internal", 8787, timeout=4)) as conn:
        conn.request("GET", "/readyz")
        response = conn.getresponse()
        return response.status if json.loads(response.read(256)) == {"status": "ok"} else 0


def main(run):
    from health_server import railway_runtime as runtime
    from health_server.ingest import IngestRepository
    from health_server.public_admission import RESPONSE_SECONDS

    if (os.getenv("RAILWAY_PROJECT_NAME"), os.getenv("RAILWAY_ENVIRONMENT_NAME"),
        os.getenv("RAILWAY_SERVICE_NAME"), os.geteuid(), RESPONSE_SECONDS) != (
        "openhealthagent", "synthetic", "health-server", 10001, 30
    ):
        raise RuntimeError("synthetic scope required")
    runtime.load_config()
    batch_ids = tuple(str(uuid.uuid5(run, str(i))) for i in range(4))
    original_ingest = IngestRepository.ingest_batch
    original_apps = runtime.RailwayApps
    lock = threading.Lock()
    entered = {}
    returned = set()

    def slow_ingest(repo, payload):
        result = original_ingest(repo, payload)
        batch_id = payload["batch_id"]
        with lock:
            if batch_id not in batch_ids or batch_id in entered:
                return result
            entered[batch_id] = time.monotonic()
        time.sleep(48)
        with lock:
            returned.add(batch_id)
        return result

    async def observe(gate):
        full = retained = released = False
        while True:
            await asyncio.sleep(0.25)
            with lock:
                if len(entered) != 4:
                    continue
                age = time.monotonic() - max(entered.values())
                completed = len(returned)
            metrics = (f"age={age:.2f} entered=4 returned={completed} "
                       f"slots={gate.in_flight} pending={len(gate.pending)}")
            if not full:
                print("T25 full " + metrics, flush=True)
                full = True
            if not retained and age >= 34:
                print("T25 retained " + metrics, flush=True)
                print(f"T25 private_ready={await asyncio.to_thread(private_ready)}", flush=True)
                retained = True
            if completed == 4 and not gate.pending and not gate.in_flight:
                if not released:
                    print("T25 released " + metrics, flush=True)
                    released = True
                state = await asyncio.to_thread(warehouse, batch_ids)
                if state == (4, 8, 8, 4, 4) or age > 210:
                    print("T25 warehouse batches=%d consumed=%d events=%d reports=%d acked=%d" % state, flush=True)
                    return
                await asyncio.sleep(2)

    def instrument(config, ready):
        apps = original_apps(config, ready)
        apps.rw2_observer = asyncio.create_task(observe(apps.public))
        return apps

    IngestRepository.ingest_batch = slow_ingest
    runtime.RailwayApps = instrument
    print("T25 armed hold=48 response_budget=30", flush=True)
    asyncio.run(runtime.serve())


if __name__ == "__main__":
    main(uuid.UUID(sys.argv[1]))
