from __future__ import annotations

from health_server.ingest import affected_local_dates, normalize_time_range, normalize_unit


def test_normalize_unit_maps_healthkit_heart_rate_unit_to_bpm():
    assert normalize_unit("count/min", "resting_heart_rate_bpm") == "bpm"
    assert normalize_unit("count", "steps") == "count"
    assert normalize_unit(None, "steps") is None


def test_normalize_time_range_preserves_local_date_and_stores_utc():
    normalized = normalize_time_range(
        "2026-06-22T06:00:00+08:00",
        "2026-06-22T06:05:00+08:00",
    )

    assert normalized.start_time_utc == "2026-06-21T22:00:00+00:00"
    assert normalized.end_time_utc == "2026-06-21T22:05:00+00:00"
    assert normalized.local_date == "2026-06-22"
    assert normalized.timezone == "+08:00"


def test_affected_local_dates_includes_cross_midnight_range():
    assert affected_local_dates(
        "2026-06-21T23:40:00+08:00",
        "2026-06-22T06:50:00+08:00",
    ) == ["2026-06-21", "2026-06-22"]
