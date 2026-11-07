import hashlib
import json
import secrets
import sqlite3
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace

import pytest
from fastapi.testclient import TestClient

from health_server import delivery_queue as queue
from health_server.cloud_apps import RailwayApps
from health_server.config import ConfigError, HealthServerConfig
from health_server.database import ROOT, initialize_database
from health_server.ingest import IngestRepository


@pytest.fixture
def pilot(tmp_path, monkeypatch):
    reader, dispatch, worker = (secrets.token_hex(32) for _ in range(3))
    cfg = HealthServerConfig(tmp_path / "warehouse.db", "test", "plaintext", True,
                             {"fixture": secrets.token_hex(32)}, openclaw_context_token=worker)
    initialize_database(cfg)
    batch = json.loads((ROOT / "fixtures/ingest_batch_sample.json").read_bytes())
    batch["device_id"] = "fixture"
    # Historically accepted batches predate enrollment.
    IngestRepository(cfg.db_path).ingest_batch(batch)
    monkeypatch.setenv("RW3_READER_SHA256", hashlib.sha256(reader.encode()).hexdigest())
    monkeypatch.setenv("RW3_READER_EXPIRES_AT", str(int(time.time()) + 300))
    monkeypatch.setenv("RW3_DISPATCH_SHA256", hashlib.sha256(dispatch.encode()).hexdigest())
    apps = RailwayApps(cfg, lambda: True)
    return SimpleNamespace(config=cfg, db=cfg.db_path, batch=batch, private=TestClient(apps.private),
                           public=TestClient(apps.public), reader=reader, token=dispatch)


def ingest(pilot):
    batch = {**pilot.batch, "batch_id": str(uuid.uuid4())}
    repo = IngestRepository(pilot.db, delivery_recipient=queue.RECIPIENT)
    repo.ingest_batch(batch)
    repo.ingest_batch(batch)
    return batch


def row(db):
    with sqlite3.connect(db) as conn:
        return conn.execute("SELECT state,attempts,last_result FROM webhook_delivery").fetchone()


def test_activation_atomic_enqueue_and_auth(pilot, monkeypatch):
    auth = {"Authorization": "Bearer " + pilot.token}
    assert pilot.private.post(queue.ROUTE + "/claim", headers=auth).status_code == 204
    assert pilot.public.post(queue.ROUTE + "/claim", headers=auth).status_code == 404
    for secret in (pilot.reader, pilot.config.openclaw_context_token):
        headers = {"Authorization": "Bearer " + secret}
        assert pilot.private.post(queue.ROUTE + "/claim", headers=headers).status_code == 401
        assert pilot.private.post(queue.ROUTE + "/x/result", headers=headers).status_code == 401
    assert pilot.private.get("/api/v1/integrations/summary", headers=auth).status_code == 401
    assert pilot.private.get("/api/v1/openclaw/events?consumer=health-assistant", headers={"X-OpenClaw-Token": pilot.token}).status_code == 401
    batch = ingest(pilot)
    with sqlite3.connect(pilot.db) as db:
        assert db.execute("SELECT count(*) FROM webhook_delivery").fetchone() == (1,)
        assert db.execute("SELECT count(*) FROM event_outbox").fetchone() == (4,)
        # Force an enqueue failure and prove the entire new batch rolls back.
        db.execute("CREATE TRIGGER fail_queue BEFORE INSERT ON webhook_delivery "
                   "BEGIN SELECT RAISE(ABORT, 'injected failure'); END")
    with pytest.raises(sqlite3.IntegrityError):
        IngestRepository(pilot.db, delivery_recipient=queue.RECIPIENT).ingest_batch(
            {**batch, "batch_id": str(uuid.uuid4())})
    with sqlite3.connect(pilot.db) as db:
        assert db.execute("SELECT count(*) FROM event_outbox").fetchone() == (4,)
        assert db.execute("SELECT count(*) FROM ingest_batches").fetchone() == (2,)
    monkeypatch.delenv("RW3_DISPATCH_SHA256")
    disabled = TestClient(RailwayApps(pilot.config, lambda: True).private)
    assert disabled.post(queue.ROUTE + "/claim", headers=auth).status_code == 404
    monkeypatch.setenv("RW3_DISPATCH_SHA256", hashlib.sha256(pilot.reader.encode()).hexdigest())
    with pytest.raises(ConfigError):
        RailwayApps(pilot.config, lambda: True)


def test_lease_recovery_concurrent_claims_and_stale_results(pilot, monkeypatch):
    ingest(pilot)
    start = time.time() + 1
    monkeypatch.setattr(queue, "time", SimpleNamespace(time=lambda: start))
    with ThreadPoolExecutor(4) as pool:
        claims = list(pool.map(lambda _: queue.claim(pilot.db), range(4)))
    assert claims.count(None) == 3
    first, = (item for item in claims if item)
    assert set(first["event"]) == {"event_id", "type", "affected_dates", "context_ref"}
    event_id = first["event"]["event_id"]
    start += queue.LEASE_SECONDS
    second = queue.claim(pilot.db)
    assert second["event"] == first["event"] and second["lease"] != first["lease"]
    assert not queue.finish(pilot.db, event_id, first["lease"], "200")
    assert queue.finish(pilot.db, event_id, second["lease"], "503")
    assert row(pilot.db) == ("pending", 2, "503")
    assert queue.claim(pilot.db) is None
    start += 10
    third = queue.claim(pilot.db)
    start += queue.LEASE_SECONDS
    assert not queue.finish(pilot.db, event_id, third["lease"], "200")
    assert queue.claim(pilot.db) is None
    assert row(pilot.db) == ("failed", 3, "lease_expired")


@pytest.mark.parametrize("result,state", [("202", "delivered"), ("302", "failed"), ("401", "failed"),
                                         ("429", "pending"), ("invalid_event", "failed")])
def test_private_result_receipts_and_retry_policy(pilot, result, state):
    ingest(pilot)
    headers = {"Authorization": "Bearer " + pilot.token}
    job = pilot.private.post(queue.ROUTE + "/claim", headers=headers).json()
    path = queue.ROUTE + "/" + job["event"]["event_id"] + "/result"
    metadata = {**headers, "X-Delivery-Lease": job["lease"], "X-Delivery-Result": result}
    assert pilot.private.post(path, headers={**metadata, "X-Delivery-Result": "secret-text"}).status_code == 400
    assert pilot.public.post(path, headers=metadata).status_code == 404
    assert pilot.private.post(path, headers=metadata).status_code == 204
    assert pilot.private.post(path, headers=metadata).status_code == 409
    assert row(pilot.db) == (state, 1, result)


def test_out_of_contract_event_does_not_block_queue(pilot):
    from datetime import date, timedelta

    batch = {**pilot.batch, "batch_id": str(uuid.uuid4())}
    # OpenClaw and ingest allow batches spanning more than 90 days.
    sample = batch["samples"][0]
    first = date.fromisoformat(sample["start_time"][:10])
    batch["samples"] = []
    for i in range(91):
        day = (first + timedelta(days=i)).isoformat()
        batch["samples"].append({**sample, "external_uuid": str(uuid.uuid4()),
                                 "start_time": day + sample["start_time"][10:],
                                 "end_time": day + sample["end_time"][10:]})
    IngestRepository(pilot.db, delivery_recipient=queue.RECIPIENT).ingest_batch(batch)
    assert queue.claim(pilot.db) is None
    assert row(pilot.db) == ("failed", 0, "invalid_event")
    ingest(pilot)
    assert queue.claim(pilot.db) is not None
