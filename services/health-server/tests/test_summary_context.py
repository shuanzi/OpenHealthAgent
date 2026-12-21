from __future__ import annotations

import json
import multiprocessing
import os
import sqlite3
from concurrent.futures import ProcessPoolExecutor, ThreadPoolExecutor
from contextlib import closing
from pathlib import Path
from threading import Event

import pytest
from fastapi.testclient import TestClient

from health_server.app import create_app
from health_server.cloud_apps import RailwayApps
from health_server.config import HealthServerConfig
from health_server.database import connect, initialize_database
from health_server.inbox import DeferredInbox
from health_server.ingest import IngestRepository
from health_server.security import sign_request
from health_server.summary import SummaryRepository


DEVICE_ID = "iphone-15-pro-main"
DEVICE_SECRET = "device-secret"
INGEST_TARGET = "/api/v1/mobile/ingest-batch"
NOW = 1_700_000_000
ROOT = Path(__file__).resolve().parents[3]


def make_config(tmp_path):
    return HealthServerConfig(
        db_path=tmp_path / "health.db",
        environment="test",
        encryption_mode="plaintext",
        allow_plaintext_storage=True,
        allowed_devices={DEVICE_ID: DEVICE_SECRET},
        inbox_dir=tmp_path / "inbox",
        hmac_window_seconds=999_999_999,
        openclaw_context_token="openclaw-token",
    )


def load_fixture():
    return json.loads((ROOT / "fixtures" / "ingest_batch_sample.json").read_text())


def fetch_all(db_path, query, params=()):
    with sqlite3.connect(db_path) as connection:
        return connection.execute(query, params).fetchall()


def encode_payload(payload):
    return json.dumps(payload, separators=(",", ":"), sort_keys=True).encode()


def signed_headers(method, target, body, timestamp=NOW):
    return {
        "Content-Type": "application/json",
        "X-Device-Id": DEVICE_ID,
        "X-Timestamp": str(timestamp),
        "X-Signature": sign_request(DEVICE_SECRET, method, target, timestamp, body),
    }


def post_ingest(client, payload, timestamp=NOW):
    body = encode_payload(payload)
    return client.post(
        INGEST_TARGET,
        content=body,
        headers=signed_headers("POST", INGEST_TARGET, body, timestamp),
    )


def openclaw_headers(token="openclaw-token"):
    return {"X-OpenClaw-Token": token}


def get_context(client, query="days=7", token="openclaw-token"):
    return client.get(
        "/api/v1/openclaw/context?%s" % query,
        headers=openclaw_headers(token),
    )


def ingest_fixture(config, **overrides):
    payload = load_fixture()
    payload.update(overrides)
    IngestRepository(config.db_path).ingest_batch(payload)
    return payload


def test_daily_and_weekly_summary_builders_are_deterministic_for_fixture(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    ingest_fixture(config)
    repository = SummaryRepository(config.db_path, config.inbox_dir)

    daily = repository.rebuild_daily_summary("2026-06-22", now="2026-06-23T00:00:00+00:00")
    weekly = repository.rebuild_weekly_summary("2026-W26", now="2026-06-23T00:00:00+00:00")

    assert daily["summary"] == {
        "date": "2026-06-22",
        "metrics": {
            "resting_hr": 58.0,
            "sleep_duration_h": 7.17,
            "steps": 1234.0,
            "workout_count": 1,
            "workout_distance_km": 6.2,
            "workout_duration_min": 42.0,
            "workout_energy_kcal": 420.0,
        },
        "recent_workouts": [
            {
                "date": "2026-06-22",
                "type": "running",
                "duration_min": 42.0,
                "distance_km": 6.2,
                "avg_heart_rate": 148.0,
            }
        ],
    }
    assert daily["data_quality"]["authorization_status"] == "partial"
    assert daily["data_quality"]["partial_authorization"] is True
    assert daily["data_quality"]["low_confidence_reasons"] == ["missing hrv_ms"]
    assert weekly["summary"]["week_id"] == "2026-W26"
    assert weekly["summary"]["period"] == {
        "start_date": "2026-06-22",
        "end_date": "2026-06-28",
    }
    assert weekly["summary"]["totals"]["steps"] == 1234.0
    assert weekly["summary"]["averages"]["sleep_duration_h"] == 7.17


@pytest.fixture
def step_history(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    steps_sample = load_fixture()["samples"][0]
    for day, steps in [("2026-06-19", 6000), ("2026-06-20", 8000), ("2026-06-21", 10000)]:
        ingest_fixture(
            config,
            batch_id=f"steps-{day}",
            sent_at=f"{day}T08:10:00+08:00",
            samples=[dict(steps_sample, external_uuid=f"steps-{day}", value=steps,
                          start_time=f"{day}T07:00:00+08:00", end_time=f"{day}T08:00:00+08:00")],
            workouts=[],
            sleep_segments=[],
        )
    return config


def test_baseline_builder_uses_requested_window(step_history):
    repository = SummaryRepository(step_history.db_path, step_history.inbox_dir)
    for day in ("2026-06-19", "2026-06-20", "2026-06-21"):
        repository.rebuild_daily_summary(day, now="2026-06-23T00:00:00+00:00")

    baseline = repository.rebuild_baseline(
        "steps",
        "2026-06-20",
        "2026-06-21",
        now="2026-06-23T00:00:00+00:00",
    )

    assert baseline["baseline"] == {
        "metric": "steps",
        "window": {"start_date": "2026-06-20", "end_date": "2026-06-21"},
        "count": 2,
        "mean": 9000.0,
        "min": 8000.0,
        "max": 10000.0,
    }
    assert baseline["data_quality"]["missing_days"] == 0


def test_openclaw_context_includes_personal_baselines_excluding_latest_day(step_history):
    repository = SummaryRepository(step_history.db_path, step_history.inbox_dir)
    context = repository.build_context(
        days=3,
        now="2026-06-22T00:00:00+00:00",
        write_files=False,
    )

    assert context["personal_baselines"] == [
        {
            "metric": "steps",
            "window": {"start_date": "2026-06-19", "end_date": "2026-06-20"},
            "count": 2,
            "mean": 7000.0,
            "data_quality": {"missing_days": 0},
            "version": "p3_summary_v1",
        },
        {
            "metric": "sleep_duration_h",
            "window": {"start_date": "2026-06-19", "end_date": "2026-06-20"},
            "count": 0,
            "mean": None,
            "data_quality": {"missing_days": 2},
            "version": "p3_summary_v1",
        },
        {
            "metric": "workout_count",
            "window": {"start_date": "2026-06-19", "end_date": "2026-06-20"},
            "count": 0,
            "mean": None,
            "data_quality": {"missing_days": 2},
            "version": "p3_summary_v1",
        },
    ]
    assert context["daily_metrics"][-1]["date"] == "2026-06-21"
    assert context["personal_baselines"][0]["mean"] != 10000


def test_context_reuses_daily_summaries_for_baselines_and_full_weeks(step_history):
    # Both windows end on Sunday. The same active week needs no extra boundary dates.
    reads = []
    with connect(step_history.db_path) as db:
        repo = SummaryRepository(step_history.db_path, step_history.inbox_dir, connection=db)
        for days in (7, 84):
            statements = []
            db.set_trace_callback(statements.append)
            context = repo.build_context(days=days, write_files=False)
            db.set_trace_callback(None)
            assert context["personal_baselines"][0]["mean"] == 7000
            assert context["data_quality"]["observed_days"] == 3
            reads.append(sum("HEALTH_SAMPLES" in sql.upper() for sql in statements))
            writes = sum("INSERT INTO HEALTH_DAILY_SUMMARY" in sql.upper() for sql in statements)
            assert writes == days
    assert reads[1] <= reads[0]


def test_ingest_rebuild_keeps_full_week_outside_context_and_refreshes_corrections(step_history):
    # Saturday is outside a one-day context, but still contributes to the same ISO week.
    with connect(step_history.db_path) as db:
        repo = SummaryRepository(step_history.db_path, step_history.inbox_dir, connection=db)
        for value in (10000, 0):
            db.execute("UPDATE health_samples SET value=? WHERE local_date='2026-06-21'", (value,))
            before = db.total_changes
            context = repo.rebuild_after_ingest(["2026-06-21"], context_days=1)
            assert context["daily_metrics"] == [{"date": "2026-06-21", "steps": value}]
            assert db.total_changes - before == 8  # Seven stored dates, one weekly summary.
            raw, = db.execute("SELECT summary_json FROM health_weekly_summary WHERE week_id='2026-W25'").fetchone()
            assert json.loads(raw)["totals"] == {"steps": 14000 + value}


def step_batches(operation, *, historical=False):
    payload = load_fixture()
    first = dict(payload["samples"][0], value=100)
    day = "2026-07-09" if historical else "2026-06-23"
    last = dict(first, external_uuid="last", value=20,
                start_time=f"{day}T07:00:00+08:00", end_time=f"{day}T08:00:00+08:00")
    payload.update(samples=[first, last], workouts=[], sleep_segments=[], sent_at=f"{day}T09:00:00+08:00")
    change = dict(payload, batch_id="change", sent_at=f"{day}T10:00:00+08:00",
                  samples=[dict(first, operation=operation, value=900)])
    return payload, change


def stored_step_summaries(config):
    with connect(config) as db:
        daily, = db.execute(
            "SELECT summary_json FROM health_daily_summary WHERE local_date='2026-06-22'"
        ).fetchone()
        weekly, = db.execute(
            "SELECT summary_json FROM health_weekly_summary WHERE week_id='2026-W26'"
        ).fetchone()
    return json.loads(daily)["metrics"].get("steps"), json.loads(weekly)["totals"].get("steps")


def assert_published_steps(config, monday, total):
    assert stored_step_summaries(config) == (monday, total)
    for path, steps in (("daily/2026-06-22.md", monday), ("weekly/2026-W26.md", total)):
        lines = (config.inbox_dir / path).read_text().splitlines()
        expected = [] if steps is None else [f"- steps: {steps:.1f}"]
        assert [line for line in lines if line.startswith("- steps:")] == expected


@pytest.mark.parametrize("pause_at, journal, dual", [
    ("_context_personal_baselines", "DELETE", False),
    ("_write_inbox_files", "DELETE", False),
    ("_write_inbox_files", "WAL", False),
    ("_write_inbox_files", "DELETE", True),
])
@pytest.mark.parametrize("operation, mean, total", [("upsert", 900, 920), ("delete", None, 20)])
def test_context_overlapping_ingest_keeps_new_summaries(
    tmp_path, monkeypatch, operation, mean, total, pause_at, journal, dual,
):
    config = make_config(tmp_path)
    if dual:
        initialize_database(config)
        apps = RailwayApps(config, lambda: True)
        client, reader = TestClient(apps.public), TestClient(apps.private)
    else:
        client = reader = TestClient(create_app(config))
    with connect(config) as db:
        assert db.execute(f"PRAGMA journal_mode={journal}").fetchone()[0] == journal.lower()
    monkeypatch.setattr("health_server.ingest.connect", lambda path: connect(path, timeout=0.25))
    payload, change = step_batches(operation)
    assert post_ingest(client, payload).status_code == 202

    paused, resume = Event(), Event()
    original = getattr(SummaryRepository, pause_at)

    def pause_first_reader(self, *args, **kwargs):
        if not paused.is_set():
            paused.set()
            assert resume.wait(timeout=10)
        return original(self, *args, **kwargs)

    def check_published():
        with connect(config.db_path) as db:
            baseline, = db.execute(
                "SELECT baseline_json FROM health_baseline WHERE metric_type='steps' "
                "AND window_start_date='2026-06-17' AND window_end_date='2026-06-22'"
            ).fetchone()
        assert json.loads(baseline)["mean"] == mean
        assert_published_steps(config, mean, total)
        latest = json.loads((config.inbox_dir / "latest-health-context.json").read_text())
        assert latest["personal_baselines"][0]["mean"] == mean
        assert [day["steps"] for day in latest["daily_metrics"]] == ([20] if mean is None else [mean, 20])
        return latest

    monkeypatch.setattr(SummaryRepository, pause_at, pause_first_reader)
    with ThreadPoolExecutor(max_workers=2) as pool:
        pending = pool.submit(get_context, reader)
        try:
            assert paused.wait(timeout=10)
            upload = pool.submit(post_ingest, client, change, NOW + 1)
            assert upload.result(timeout=3).status_code == 202
            after_upload = check_published()
        finally:
            resume.set()
        response = pending.result(timeout=10)
    assert response.status_code == 200
    published = check_published()
    if pause_at == "_context_personal_baselines":
        assert response.json() == published
    else:
        # A superseded writer must leave the newer publication in place.
        assert published == after_upload
        assert response.json()["context_id"] == published["context_id"]
    assert not list(config.inbox_dir.glob(".summary-*"))


@pytest.mark.parametrize("historical", [False, True], ids=["current-correction", "delete-last-day-of-old-week"])
def test_failed_summary_commit_keeps_inbox_and_recovers_after_restart(tmp_path, monkeypatch, historical):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch, change = step_batches("delete" if historical else "upsert", historical=historical)
    assert post_ingest(client, batch).status_code == 202
    old_files = {p: p.read_bytes() for p in config.inbox_dir.rglob("*") if p.is_file()}
    rebuild = SummaryRepository.rebuild_after_ingest
    failures = []

    def hold_reader_after_ingest(self, *args, **kwargs):
        # A real DELETE-journal reader permits BEGIN IMMEDIATE but prevents COMMIT.
        with connect(config) as reader:
            reader.execute("BEGIN")
            assert reader.execute("SELECT status FROM ingest_batches WHERE id='change'").fetchone() == ("accepted",)
            try:
                return rebuild(self, *args, **kwargs)
            except sqlite3.OperationalError as error:
                failures.append(error.sqlite_errorcode)
                raise

    with monkeypatch.context() as patch:
        patch.setattr("health_server.summary.connect", lambda path: connect(path, timeout=0.05))
        patch.setattr(SummaryRepository, "rebuild_after_ingest", hold_reader_after_ingest)
        response = post_ingest(client, change, NOW + 1)
    assert response.status_code == 202
    assert failures == [sqlite3.SQLITE_BUSY]
    deleted, value = fetch_all(config.db_path, "SELECT is_deleted, value FROM health_samples WHERE external_uuid=?",
                               (change["samples"][0]["external_uuid"],))[0]
    assert deleted == int(historical)
    if not historical:
        assert value == 900
    assert {p: p.read_bytes() for p in config.inbox_dir.rglob("*") if p.is_file()} == old_files

    assert stored_step_summaries(config) == (100, 100 if historical else 120)
    recovered = get_context(TestClient(create_app(config)))
    assert recovered.status_code == 200
    assert_published_steps(config, None if historical else 900, None if historical else 920)
    assert recovered.json()["personal_baselines"][0]["mean"] == (None if historical else 900)
    assert json.loads((config.inbox_dir / "latest-health-context.json").read_text()) == recovered.json()


def test_older_publication_cannot_clear_a_newer_historical_change(tmp_path, monkeypatch):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch, change = step_batches("delete", historical=True)
    publish = SummaryRepository._publish_inbox

    def ingest_before_ack(self, *args):
        result = publish(self, *args)
        # Simulate a second upload committing its facts, then exiting before rebuild.
        IngestRepository(config).ingest_batch(change)
        return result

    with monkeypatch.context() as patch:
        patch.setattr(SummaryRepository, "_publish_inbox", ingest_before_ack)
        assert post_ingest(client, batch).status_code == 202
    assert_published_steps(config, 100, 100)
    assert get_context(client).status_code == 200
    assert_published_steps(config, None, None)
    pending, = fetch_all(config.db_path, "SELECT pending_dates_json FROM summary_refresh")[0]
    assert json.loads(pending) == []


def _post_in_another_process(config, batch):
    return post_ingest(TestClient(create_app(config)), batch, NOW + 1).status_code


def _hold_staged_context(config, staged):
    repo = SummaryRepository(config, config.inbox_dir)
    write = repo._write_inbox_files

    def hold(*args):
        write(*args)
        staged.set()
        Event().wait(timeout=20)
        raise AssertionError("expected the publisher to be terminated")

    repo._write_inbox_files = hold
    repo.build_context(days=90)


def test_restart_removes_only_abandoned_inbox_staging(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch, deletion = step_batches("delete", historical=True)
    assert post_ingest(client, batch).status_code == 202
    unrelated = config.inbox_dir / ".summary-unrelated"
    unrelated.mkdir()
    (unrelated / "notes").touch()
    spawn = multiprocessing.get_context("spawn")
    staged = spawn.Event()
    publisher = spawn.Process(target=_hold_staged_context, args=(config, staged))
    publisher.start()
    try:
        assert staged.wait(timeout=10)
        old, = config.inbox_dir.glob(".summary-*/2026-06-22.md")
        assert post_ingest(client, deletion, NOW + 1).status_code == 202
        assert_published_steps(config, None, None)
        assert "- steps: 100.0" in old.read_text()
    finally:
        publisher.kill()
        publisher.join(timeout=5)
    assert not publisher.is_alive()
    assert get_context(TestClient(create_app(config))).status_code == 200
    assert not old.parent.exists()
    assert (unrelated / "notes").is_file()
    assert_published_steps(config, None, None)


@pytest.mark.parametrize("marked", [False, True], ids=["inaccessible-unrelated", "read-only-staging"])
def test_cleanup_permission_error_does_not_block_historical_deletion(tmp_path, monkeypatch, caplog, marked):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch, deletion = step_batches("delete", historical=True)
    assert post_ingest(client, batch).status_code == 202
    candidate = config.inbox_dir / ".summary-private-name"
    candidate.mkdir()
    marker = candidate / ".openhealth-summary"
    output = candidate / "2026-06-22.md"
    if marked:
        marker.touch()
        output.write_text("unavailable")
    if os.geteuid() == 0:
        # Root bypasses permission bits in some test containers.
        method = "unlink" if marked else "stat"
        original = getattr(Path, method)

        def denied(path, *args, **kwargs):
            if path == (output if marked else marker):
                raise PermissionError(str(path))
            return original(path, *args, **kwargs)

        monkeypatch.setattr(Path, method, denied)
    candidate.chmod(0o500 if marked else 0o000)
    try:
        assert post_ingest(client, deletion, NOW + 1).status_code == 202
        assert_published_steps(config, None, None)
        for _ in range(2):
            assert get_context(TestClient(create_app(config))).status_code == 200
        assert fetch_all(config.db_path, "SELECT pending_dates_json FROM summary_refresh") == [("[]",)]
        assert any(r.name == "health_server.inbox" and "PermissionError" in r.message for r in caplog.records)
        assert candidate.name not in caplog.text
    finally:
        candidate.chmod(0o700)
    assert candidate.is_dir()
    if marked:
        assert output.read_text() == "unavailable"


def test_current_publication_permission_error_keeps_pending_dates(tmp_path, monkeypatch):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch, deletion = step_batches("delete", historical=True)
    assert post_ingest(client, batch).status_code == 202
    IngestRepository(config).ingest_batch(deletion)

    def denied(*args):
        raise PermissionError("current publication")

    with monkeypatch.context() as patch:
        patch.setattr(Path, "replace", denied)
        with pytest.raises(PermissionError, match="current publication"):
            SummaryRepository(config, config.inbox_dir).build_context()
    pending, = fetch_all(config.db_path, "SELECT pending_dates_json FROM summary_refresh")[0]
    assert "2026-06-22" in json.loads(pending)
    assert get_context(client).status_code == 200
    assert_published_steps(config, None, None)


@pytest.mark.parametrize("dual, journal", [(False, "DELETE"), (True, "WAL")])
def test_ingest_does_not_wait_for_another_publishers_replace(tmp_path, monkeypatch, dual, journal):
    config = make_config(tmp_path)
    if dual:
        initialize_database(config)
        apps = RailwayApps(config, lambda: True)
        client, reader = TestClient(apps.public), TestClient(apps.private)
    else:
        client = reader = TestClient(create_app(config))
    with connect(config) as db:
        assert db.execute(f"PRAGMA journal_mode={journal}").fetchone()[0] == journal.lower()
    batch, correction = step_batches("upsert")
    assert post_ingest(client, batch).status_code == 202
    paused, resume, drained = Event(), Event(), Event()
    replace = Path.replace
    drain = DeferredInbox._drain

    def hold_first_replace(path, target):
        if not paused.is_set():
            paused.set()
            assert resume.wait(timeout=10)
        return replace(path, target)

    def notify_finished(self):
        drain(self)
        drained.set()

    monkeypatch.setattr(Path, "replace", hold_first_replace)
    monkeypatch.setattr(DeferredInbox, "_drain", notify_finished)
    with ThreadPoolExecutor(max_workers=2) as pool:
        pending = pool.submit(get_context, reader, "days=90")
        try:
            assert paused.wait(timeout=5)
            response = pool.submit(post_ingest, client, correction, NOW + 1).result(timeout=3)
            assert response.status_code == 202
            assert stored_step_summaries(config) == (900, 920)
            deletion = dict(correction, batch_id="delete", sent_at="2026-06-23T11:00:00+08:00",
                            samples=[dict(correction["samples"][0], operation="delete")])
            assert pool.submit(post_ingest, client, deletion, NOW + 2).result(timeout=3).status_code == 202
            assert stored_step_summaries(config) == (None, 20)
        finally:
            resume.set()
        assert pending.result(timeout=5).json()["personal_baselines"][0]["mean"] is None
        assert drained.wait(timeout=5)
    assert_published_steps(config, None, 20)
    latest = json.loads((config.inbox_dir / "latest-health-context.json").read_text())
    assert latest["period"]["days"] == 7
    assert latest["daily_metrics"] == [{"date": "2026-06-23", "steps": 20}]
    assert fetch_all(config.db_path, "SELECT pending_dates_json FROM summary_refresh") == [("[]",)]
    assert not list(config.inbox_dir.glob(".summary-*"))


@pytest.mark.parametrize("options", [{}, {"write_files": False}], ids=["default", "no-files"])
def test_unrecognized_borrowed_connection_preserves_file_work(tmp_path, options):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch, deletion = step_batches("delete", historical=True)
    assert post_ingest(client, batch).status_code == 202
    IngestRepository(config).ingest_batch(deletion)
    query = "SELECT generation, pending_dates_json FROM summary_refresh"
    before = fetch_all(config.db_path, query)
    assert "2026-06-22" in json.loads(before[0][1])
    files = {p: p.read_bytes() for p in config.inbox_dir.rglob("*") if p.is_file()}

    class ForwardingConnection:
        def __getattr__(self, name):
            return getattr(db, name)

    with connect(config) as db:
        repo = SummaryRepository(config, config.inbox_dir, connection=ForwardingConnection())
        assert repo.build_context(**options)["daily_metrics"] == [{"date": "2026-07-09", "steps": 20}]
        assert not db.in_transaction
    assert fetch_all(config.db_path, query) == before
    assert {p: p.read_bytes() for p in config.inbox_dir.rglob("*") if p.is_file()} == files
    assert get_context(client).status_code == 200
    assert_published_steps(config, None, None)
    assert fetch_all(config.db_path, "SELECT pending_dates_json FROM summary_refresh") == [("[]",)]


@pytest.mark.parametrize("options", [{"isolation_level": None}, {"autocommit": True}])
def test_unfinished_wal_cursor_cannot_republish_deleted_history(tmp_path, monkeypatch, options):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch, deletion = step_batches("delete", historical=True)
    assert post_ingest(client, batch).status_code == 202
    latest = config.inbox_dir / "latest-health-context.json"
    stage = SummaryRepository._write_inbox_files

    def delete_after_staging(self, *args):
        files = stage(self, *args)
        with ProcessPoolExecutor(1, mp_context=multiprocessing.get_context("spawn")) as pool:
            assert pool.submit(_post_in_another_process, config, deletion).result(timeout=15) == 202
        assert_published_steps(config, None, None)
        return files

    monkeypatch.setattr(SummaryRepository, "_write_inbox_files", delete_after_staging)
    with closing(sqlite3.connect(config.db_path, **options)) as db:
        assert db.execute("PRAGMA journal_mode=WAL").fetchone() == ("wal",)
        cursor = db.execute("SELECT value FROM health_samples ORDER BY local_date")
        assert cursor.fetchone() == (100,) and not db.in_transaction
        context = SummaryRepository(config.db_path, config.inbox_dir, connection=db).build_context(days=90)
        assert cursor.fetchone() == (20,) and not db.in_transaction
    assert_published_steps(config, None, None)
    assert context["period"]["days"] == 90
    assert context["personal_baselines"][0]["mean"] is None
    assert context["daily_metrics"] == [{"date": "2026-07-09", "steps": 20}]
    published = json.loads(latest.read_text())
    assert published["period"]["days"] == 7
    assert published["daily_metrics"] == context["daily_metrics"]


def test_early_pending_date_does_not_block_correction_or_deletion_after_restart(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch, change = step_batches("upsert")
    assert post_ingest(client, batch).status_code == 202
    sample = dict(batch["samples"][0], external_uuid="early",
                  start_time="0001-01-15T09:00:00+08:00", end_time="0001-01-15T10:00:00+08:00")
    early = dict(batch, batch_id="early", samples=[sample])
    # Leave the accepted date in the persistent queue, as on an interrupted rebuild.
    IngestRepository(config).ingest_batch(early)
    assert post_ingest(client, change, NOW + 1).status_code == 202
    assert_published_steps(config, 900, 920)
    old_day = config.inbox_dir / "daily/0001-01-15.md"
    assert "- steps: 100.0" in old_day.read_text()
    deletion = dict(change, batch_id="remove-early", samples=[dict(sample, operation="delete")])
    assert post_ingest(client, deletion, NOW + 2).status_code == 202
    assert get_context(TestClient(create_app(config))).status_code == 200
    assert "- steps:" not in old_day.read_text()
    assert_published_steps(config, 900, 920)
    assert fetch_all(config.db_path, "SELECT pending_dates_json FROM summary_refresh") == [("[]",)]


@pytest.mark.parametrize("day", ["0001-01-01", "9999-12-31"])
def test_context_clips_calendar_windows_without_repeating_boundary_days(tmp_path, day):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch, _ = step_batches("upsert")
    sample = dict(batch["samples"][0], start_time=f"{day}T09:00:00Z", end_time=f"{day}T10:00:00Z")
    assert post_ingest(client, dict(batch, samples=[sample])).status_code == 202
    context = get_context(client, "days=90").json()
    assert context["daily_metrics"] == [{"date": day, "steps": 100}]
    assert context["personal_baselines"][0]["count"] == 0
    weekly, = fetch_all(config.db_path, "SELECT summary_json FROM health_weekly_summary")[0]
    assert json.loads(weekly)["totals"]["steps"] == 100


def test_unrepresentable_utc_time_is_rejected_before_ingest(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    batch, _ = step_batches("upsert")
    sample = dict(batch["samples"][0], start_time="0001-01-01T00:00:00+08:00",
                  end_time="0001-01-01T09:00:00+08:00")
    assert post_ingest(client, dict(batch, samples=[sample])).status_code == 400
    assert fetch_all(config.db_path, "SELECT * FROM summary_refresh") == []


@pytest.mark.parametrize("options", [{"isolation_level": None}, {"autocommit": True}])
def test_borrowed_autocommit_connection_releases_writer_on_success_and_error(step_history, options):
    config = step_history
    with closing(sqlite3.connect(config.db_path, **options)) as db, connect(config, timeout=0) as contender:
        repo = SummaryRepository(config.db_path, config.inbox_dir, connection=db)
        original = repo.build_context()
        latest = config.inbox_dir / "latest-health-context.json"
        assert json.loads(latest.read_text()) == original
        assert not db.in_transaction
        contender.execute("BEGIN IMMEDIATE")
        contender.execute("UPDATE health_samples SET value=1")
        contender.commit()
        db.execute("CREATE TEMP TRIGGER fail_week BEFORE UPDATE ON health_weekly_summary "
                   "BEGIN SELECT RAISE(ABORT, 'week failed'); END")
        with pytest.raises(sqlite3.IntegrityError, match="week failed"):
            repo.build_context()
        assert not db.in_transaction
        contender.execute("BEGIN IMMEDIATE")
        daily, = contender.execute(
            "SELECT summary_json FROM health_daily_summary WHERE local_date='2026-06-21'"
        ).fetchone()
        assert json.loads(daily)["metrics"]["steps"] == 10000
        assert json.loads(latest.read_text()) == original


def test_borrowed_transaction_never_publishes_uncommitted_summaries(step_history):
    config = step_history
    with connect(config) as db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("UPDATE health_samples SET value=1")
        repo = SummaryRepository(config.db_path, config.inbox_dir, connection=db)
        assert repo.build_context()["daily_metrics"][-1]["steps"] == 1
        assert db.in_transaction
        db.rollback()
    assert not config.inbox_dir.exists()
    assert fetch_all(config.db_path, "SELECT count(*) FROM health_daily_summary") == [(0,)]


def test_openclaw_context_is_aggregated_redacted_and_audited(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    ingest_fixture(config)

    response = get_context(client)

    assert response.status_code == 200
    payload = response.json()
    assert payload["summary_version"] == "p3_summary_v1"
    assert payload["context_id"].startswith("sha256:")
    assert payload["allowed_scope"] == "summary"
    assert payload["period"]["days"] == 7
    assert payload["period"]["start_date"] == "2026-06-16"
    assert payload["period"]["end_date"] == "2026-06-22"
    assert payload["daily_metrics"] == [
        {
            "date": "2026-06-22",
            "steps": 1234.0,
            "sleep_duration_h": 7.17,
            "resting_hr": 58.0,
            "workout_count": 1,
            "workout_duration_min": 42.0,
            "workout_energy_kcal": 420.0,
            "workout_distance_km": 6.2,
        }
    ]
    assert payload["data_quality"]["authorization_status"] == "partial"
    assert payload["data_quality"]["partial_authorization"] is True
    assert payload["data_quality"]["observed_days"] == 1
    assert payload["data_quality"]["missing_days"] == 6
    assert payload["data_quality"]["low_confidence_reasons"] == [
        "missing hrv_ms",
        "missing days in period",
    ]
    assert payload["insights"] == []
    assert payload["recent_workouts"][0]["type"] == "running"
    serialized = json.dumps(payload, sort_keys=True).lower()
    for forbidden in ["external_uuid", "sample_steps_001", "sleep_001", "raw_sample_dump"]:
        assert forbidden not in serialized

    audit_rows = fetch_all(
        config.db_path,
        """
        SELECT actor, action, resource_type, scope_json, metadata_json
        FROM audit_log
        """,
    )
    assert len(audit_rows) == 1
    assert audit_rows[0][:3] == ("openclaw", "context.query", "openclaw_context")
    assert json.loads(audit_rows[0][3]) == {
        "query_scope": {
            "scope": "summary",
            "purpose": "interactive_context",
            "metric": "core_metrics",
            "granularity": "daily",
            "days": 7,
        },
        "date_range": {"start_date": "2026-06-16", "end_date": "2026-06-22"},
    }
    assert "sample_steps_001" not in audit_rows[0][4]


def quantity_sample(metric, identifier, value, unit, start="07:00", end="08:00"):
    return {
        "external_uuid": f"sample-{metric}-{start}",
        "metric_type": metric,
        "original_type": f"HKQuantityTypeIdentifier{identifier}",
        "operation": "upsert",
        "value": value,
        "unit": unit,
        "start_time": f"2026-06-22T{start}:00+08:00",
        "end_time": f"2026-06-22T{end}:00+08:00",
    }


def hrv_sample():
    return quantity_sample("hrv_ms", "HeartRateVariabilitySDNN", 42, "ms", "06:10", "06:15")


def test_complete_day_in_sparse_context_and_week(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    ingest_fixture(config, samples=[*load_fixture()["samples"], hrv_sample()])

    response = get_context(client, query="days=1")
    assert response.status_code == 200
    body = response.json()
    assert body["daily_metrics"][0]["hrv_ms"] == 42.0
    assert "missing hrv_ms" not in body["data_quality"]["low_confidence_reasons"]

    response = get_context(client, query="days=2")
    assert response.status_code == 200
    quality = response.json()["data_quality"]
    assert quality == {
        "authorization_status": "complete",
        "partial_authorization": False,
        "observed_days": 1,
        "missing_days": 1,
        "low_confidence_reasons": ["missing days in period"],
    }
    weekly = SummaryRepository(config.db_path, config.inbox_dir).rebuild_weekly_summary("2026-W26")
    assert weekly["data_quality"] == dict(quality, missing_days=6)
    weekly_file = config.inbox_dir / "weekly" / "2026-W26.md"
    assert weekly_file.read_text().count("missing days in period") == 1


@pytest.mark.parametrize("samples, totals, averages", [
    pytest.param(
        [
            quantity_sample("active_energy_kcal", "ActiveEnergyBurned", 90, "kcal", end="07:30"),
            quantity_sample("active_energy_kcal", "ActiveEnergyBurned", 120, "kcal", start="07:30"),
            quantity_sample("exercise_minutes", "AppleExerciseTime", 30, "min"),
            quantity_sample("walking_running_distance_m", "DistanceWalkingRunning", 2500, "m"),
        ],
        {"active_energy_kcal": 210.0, "exercise_minutes": 30.0, "walking_running_distance_km": 2.5},
        {},
        id="activity-without-steps",
    ),
    pytest.param(
        [
            quantity_sample("stand_hours", "AppleStandTime", 2, "h", end="09:00"),
            quantity_sample("heart_rate_bpm", "HeartRate", 70, "bpm", end="07:01"),
            quantity_sample("heart_rate_bpm", "HeartRate", 90, "bpm", "07:01", "07:02"),
            quantity_sample("walking_heart_rate_avg_bpm", "WalkingHeartRateAverage", 92, "bpm"),
            quantity_sample("vo2_max_ml_kg_min", "VO2Max", 38, "ml/kg/min", end="07:10"),
            quantity_sample("body_mass_kg", "BodyMass", 72, "kg", end="07:01"),
            quantity_sample("bmi", "BodyMassIndex", 22.5, "count", end="07:01"),
            quantity_sample("body_fat_percentage", "BodyFatPercentage", 18, "%", end="07:01"),
        ],
        {"stand_hours": 2.0},
        {"heart_rate_avg_bpm": 80.0, "walking_heart_rate_avg_bpm": 92.0, "vo2_max_ml_kg_min": 38.0,
         "body_mass_kg": 72.0, "bmi": 22.5, "body_fat_percentage": 18.0},
        id="heart-and-body",
    ),
])
def test_daily_and_weekly_sample_metrics_without_steps(tmp_path, samples, totals, averages):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    ingest_fixture(config, samples=samples, workouts=[], sleep_segments=[])
    response = get_context(client, query="days=1")
    assert response.status_code == 200
    body = response.json()
    assert body["data_quality"]["observed_days"] == 1
    assert body["daily_metrics"] == [{"date": "2026-06-22", **totals, **averages}]
    assert "no health data in period" not in body["data_quality"]["low_confidence_reasons"]
    weekly = SummaryRepository(config.db_path, config.inbox_dir).rebuild_weekly_summary("2026-W26")
    assert weekly["summary"]["totals"] == totals
    assert weekly["summary"]["averages"] == averages


def test_file_inbox_outputs_are_rebuilt_without_sensitive_fields(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    ingest_fixture(config)

    response = get_context(client)

    assert response.status_code == 200
    latest = config.inbox_dir / "latest-health-context.json"
    daily = config.inbox_dir / "daily" / "2026-06-22.md"
    weekly = config.inbox_dir / "weekly" / "2026-W26.md"
    assert latest.is_file()
    assert daily.is_file()
    assert weekly.is_file()
    latest_payload = json.loads(latest.read_text())
    assert latest_payload["daily_metrics"][0]["date"] == "2026-06-22"
    for text in [latest.read_text(), daily.read_text(), weekly.read_text()]:
        assert "sample_steps_001" not in text
        assert "external_uuid" not in text
        assert "raw_sample_dump" not in text
    assert "# Daily Health Summary - 2026-06-22" in daily.read_text()
    assert "# Weekly Health Summary - 2026-W26" in weekly.read_text()


@pytest.mark.parametrize("include_steps, reasons", [
    pytest.param(True, ["missing sleep_duration_h", "missing resting_hr", "missing hrv_ms", "missing workouts"],
                 id="steps-only"),
    pytest.param(False, ["missing steps"], id="all-but-steps"),
])
def test_partial_authorization_reports_low_confidence_reasons(tmp_path, include_steps, reasons):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    samples = load_fixture()["samples"]
    if include_steps:
        ingest_fixture(config, samples=[samples[0]], workouts=[], sleep_segments=[])
    else:
        ingest_fixture(config, samples=[sample for sample in samples if sample["metric_type"] != "steps"] + [hrv_sample()])

    response = get_context(client, query="days=1")
    assert response.status_code == 200
    data_quality = response.json()["data_quality"]
    assert data_quality["authorization_status"] == "partial"
    assert data_quality["partial_authorization"] is True
    assert data_quality["low_confidence_reasons"] == reasons


def test_context_rebuilds_after_delayed_sleep_correction(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    segment = load_fixture()["sleep_segments"][0]
    for end, expected_hours in [("05:40", 6.0), ("07:40", 8.0)]:
        ingest_fixture(
            config, batch_id=f"sleep-{expected_hours:g}", samples=[], workouts=[],
            sleep_segments=[dict(segment, end_time=f"2026-06-22T{end}:00+08:00")],
        )
        response = get_context(client, query="days=1")
        assert response.status_code == 200
        assert response.json()["daily_metrics"][0]["sleep_duration_h"] == expected_hours


def test_sleep_duration_excludes_in_bed_and_merges_true_sleep_stages(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    stages = [
        ("in_bed", "21T23:00", "22T07:00"),
        ("core", "21T23:30", "22T02:30"),
        ("deep", "22T02:00", "22T04:00"),
        ("awake", "22T04:00", "22T04:30"),
        ("rem", "22T04:30", "22T06:00"),
    ]
    template = load_fixture()["sleep_segments"][0]
    ingest_fixture(config, samples=[], workouts=[], sleep_segments=[
        dict(template, external_uuid=f"sleep-{stage}", stage=stage,
             start_time=f"2026-06-{start}:00+08:00", end_time=f"2026-06-{end}:00+08:00")
        for stage, start, end in stages
    ])
    daily = SummaryRepository(config.db_path, config.inbox_dir).rebuild_daily_summary("2026-06-22")
    assert daily["summary"]["metrics"]["sleep_duration_h"] == 6.0


def test_night_observations_preserve_utc_boundaries_and_exclude_daytime(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    # Two separate nights, one with no samples. Historical rows use both UTC suffixes.
    with connect(config.db_path) as db:
        db.executemany(
            "INSERT INTO health_sleep_segments(id,external_uuid,stage,start_time_utc,end_time_utc,"
            "local_date,device_id,created_at,updated_at) VALUES (?,?,'deep',?,?,?,'test','now','now')",
            [(day, day, day + "T00:15:00.500Z", day + "T06:45:00Z", day)
             for day in ("2026-06-01", "2026-06-22")],
        )
        samples = [
            ("00:00:00.499999Z", 10),
            ("00:00:00.500+00:00", 40),
            ("07:00:00Z", 60),
            ("07:00:00.000001+00:00", 90),
            ("12:00:00Z", 100),
        ]
        db.executemany(
            "INSERT INTO health_samples(id,external_uuid,metric_type,original_type,value,unit,"
            "start_time_utc,end_time_utc,local_date,device_id,created_at,updated_at) "
            "VALUES (?,?,?,?,?,?,?,?,'2026-06-01','test','now','now')",
            [(metric + time, time, metric, metric, value, unit, "2026-06-01T" + time, "2026-06-01T" + time)
             for metric, unit in (("hrv_ms", "ms"), ("oxygen_saturation_pct", "%"))
             for time, value in samples],
        )
    repo = SummaryRepository(config.db_path, config.inbox_dir)
    _, observed = repo.get_insight_observations("2026-06-01", "2026-06-22")
    first = observed["2026-06-01"]
    assert first["night_hrv_ms"]["sample_count"] == 2
    assert first["night_hrv_ms"]["value"] == first["oxygen_saturation_pct"] == 50
    assert observed["2026-06-22"]["night_hrv_ms"]["state"] == "missing"
    assert repo.rebuild_daily_summary("2026-06-01")["summary"]["metrics"]["hrv_ms"] == 60


@pytest.fixture
def workout_correction():
    payload = load_fixture()
    workout = payload["workouts"][0]
    return [
        dict(payload, batch_id=f"workout-{seconds}", samples=[], sleep_segments=[],
             workouts=[dict(workout, duration_sec=seconds)])
        for seconds in (2520, 3600)
    ]


def test_ingest_scheduled_rebuild_refreshes_inbox_after_workout_correction(tmp_path, workout_correction):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    first, second = workout_correction
    assert post_ingest(client, first, timestamp=NOW).status_code == 202
    latest = config.inbox_dir / "latest-health-context.json"
    assert latest.is_file()
    assert json.loads(latest.read_text())["daily_metrics"][0]["workout_duration_min"] == 42.0

    assert post_ingest(client, second, timestamp=NOW + 1).status_code == 202

    refreshed = json.loads(latest.read_text())
    assert refreshed["daily_metrics"][0]["workout_duration_min"] == 60.0


def test_ingest_rebuild_refreshes_affected_files_outside_latest_context_window(tmp_path, workout_correction):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    old, corrected = workout_correction
    newer = load_fixture()
    newer["batch_id"] = "batch-newer-observed-date"
    newer["sent_at"] = "2026-07-09T08:10:00+08:00"
    newer["samples"] = [
        dict(
            newer["samples"][0],
            external_uuid="sample-steps-2026-07-09",
            start_time="2026-07-09T07:00:00+08:00",
            end_time="2026-07-09T08:00:00+08:00",
        )
    ]
    newer["workouts"] = []
    newer["sleep_segments"] = []

    assert post_ingest(client, old, timestamp=NOW).status_code == 202
    assert post_ingest(client, newer, timestamp=NOW + 1).status_code == 202
    daily = config.inbox_dir / "daily" / "2026-06-22.md"
    weekly = config.inbox_dir / "weekly" / "2026-W26.md"
    assert "workout_duration_min: 42.0" in daily.read_text()

    assert post_ingest(client, corrected, timestamp=NOW + 2).status_code == 202

    assert "workout_duration_min: 60.0" in daily.read_text()
    assert "workout_duration_min: 60.0" in weekly.read_text()
    latest = json.loads((config.inbox_dir / "latest-health-context.json").read_text())
    assert latest["period"]["end_date"] == "2026-07-09"
    assert latest["recent_workouts"] == []


def test_ingest_stays_accepted_when_summary_rebuild_fails(tmp_path):
    config = make_config(tmp_path)
    config.inbox_dir.write_text("not a directory", encoding="utf-8")
    client = TestClient(create_app(config), raise_server_exceptions=False)
    payload = load_fixture()

    first = post_ingest(client, payload, timestamp=NOW)
    # A broken Inbox must not roll back successfully rebuilt database rows.
    assert fetch_all(config.db_path, "SELECT 1 FROM health_weekly_summary WHERE week_id='2026-W26'")
    retry = post_ingest(client, payload, timestamp=NOW + 1)
    config.inbox_dir.unlink()
    recovered = post_ingest(client, payload, timestamp=NOW + 2)

    assert first.status_code == 202
    assert retry.status_code == 202
    assert recovered.status_code == 202
    assert first.json()["status"] == "accepted"
    assert retry.json()["status"] == "accepted"
    assert (config.inbox_dir / "latest-health-context.json").is_file()
    assert (config.inbox_dir / "daily" / "2026-06-22.md").is_file()
    assert fetch_all(
        config.db_path,
        "SELECT status FROM ingest_batches WHERE id = ?",
        (payload["batch_id"],),
    ) == [("accepted",)]


def test_openclaw_context_audits_failed_result_after_inbox_failure(tmp_path):
    config = make_config(tmp_path)
    app = create_app(config)
    ingest_fixture(config)
    config.inbox_dir.write_text("not a directory", encoding="utf-8")
    client = TestClient(app, raise_server_exceptions=False)

    response = get_context(client)

    assert response.status_code == 500
    audit_rows = fetch_all(
        config.db_path,
        """
        SELECT metadata_json FROM audit_log
        WHERE actor = 'openclaw' AND action = 'context.query'
        """,
    )
    assert len(audit_rows) == 1
    metadata = json.loads(audit_rows[0][0])
    assert metadata["authorization_status"] == "failed"
    assert metadata["failure_reason"] == "context-build-failed"
    assert "not a directory" not in json.dumps(metadata)


def test_openclaw_context_requires_read_only_token(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    ingest_fixture(config)

    missing = client.get("/api/v1/openclaw/context?days=7")
    invalid = get_context(client, token="wrong-token")
    malformed = get_context(client, query="days=abc")
    valid = get_context(client)

    assert missing.status_code == 401
    assert invalid.status_code == 401
    assert malformed.status_code == 400
    assert valid.status_code == 200
    audit_rows = fetch_all(
        config.db_path,
        """
        SELECT metadata_json FROM audit_log
        WHERE actor = 'openclaw' AND action = 'context.query'
        ORDER BY created_at
        """,
    )
    assert [
        json.loads(row[0])["authorization_status"]
        for row in audit_rows
    ] == ["denied", "denied", "rejected", "success"]


def test_recent_workout_omits_unknown_optional_values(tmp_path):
    config = make_config(tmp_path)
    client = TestClient(create_app(config))
    payload = load_fixture()
    payload["batch_id"] = "batch-workout-unknown-optionals"
    payload["samples"] = []
    payload["sleep_segments"] = []
    payload["workouts"] = [
        {
            "external_uuid": "workout-unknown-optionals",
            "workout_type": "running",
            "operation": "upsert",
            "start_time": "2026-06-22T18:00:00+08:00",
            "end_time": "2026-06-22T18:42:00+08:00",
        }
    ]
    assert post_ingest(client, payload, timestamp=NOW).status_code == 202

    workout = get_context(client, query="days=1").json()["recent_workouts"][0]

    assert workout == {"date": "2026-06-22", "type": "running"}


def test_context_id_is_stable_across_generation_timestamps(tmp_path):
    config = make_config(tmp_path)
    create_app(config)
    ingest_fixture(config)
    repository = SummaryRepository(config.db_path, config.inbox_dir)

    first = repository.build_context(
        days=7, now="2026-06-22T01:00:00+00:00", write_files=False
    )
    second = repository.build_context(
        days=7, now="2026-06-22T02:00:00+00:00", write_files=False
    )

    assert first["generated_at"] != second["generated_at"]
    assert first["context_id"] == second["context_id"]
