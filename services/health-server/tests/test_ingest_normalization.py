from __future__ import annotations

import traceback

import pytest

from health_server.ingest import (
    IngestValidationError,
    _stored_affected_local_dates,
    affected_local_dates,
    normalize_sample_quantity,
    normalize_time_range,
    normalize_unit,
)


def test_normalize_unit_maps_healthkit_heart_rate_unit_to_bpm():
    assert normalize_unit("count/min", "resting_heart_rate_bpm") == "bpm"
    assert normalize_unit("count", "steps") == "count"
    assert normalize_unit(None, "steps") is None


def test_normalize_sample_quantity_converts_distance_to_canonical_meters():
    normalized = normalize_sample_quantity(5.0, "km", "walking_running_distance_m")

    assert normalized.value == 5000.0
    assert normalized.unit == "m"


def test_normalize_sample_quantity_converts_trimmed_casefolded_units():
    distance = normalize_sample_quantity(0.5, " KM ", "walking_running_distance_m")
    body_mass = normalize_sample_quantity(2.0, "LBS", "body_mass_kg")

    assert distance.value == 500.0
    assert distance.unit == "m"
    assert body_mass.value == pytest.approx(0.90718474)
    assert body_mass.unit == "kg"


def test_normalize_time_range_preserves_local_date_and_stores_utc():
    normalized = normalize_time_range(
        "2026-06-22T06:00:00+08:00",
        "2026-06-22T06:05:00+08:00",
    )

    assert normalized.start_time_utc == "2026-06-21T22:00:00+00:00"
    assert normalized.end_time_utc == "2026-06-21T22:05:00+00:00"
    assert normalized.local_date == "2026-06-22"
    assert normalized.timezone == "+08:00"


def test_normalize_time_range_rejects_offsetless_datetime():
    with pytest.raises(
        IngestValidationError,
        match="datetime fields must include an explicit offset",
    ):
        normalize_time_range(
            "2026-06-22T06:00:00",
            "2026-06-22T06:05:00+08:00",
        )


def test_invalid_datetime_exception_omits_raw_input():
    sentinel = "RM2_SYNTHETIC_INVALID_DATETIME"
    with pytest.raises(IngestValidationError, match="^invalid datetime$") as error:
        normalize_time_range(sentinel, "2026-06-22T06:05:00+08:00")
    assert sentinel not in "".join(traceback.format_exception(error.value))


def test_invalid_stored_timezone_exception_omits_raw_input():
    sentinel = "QZ"
    with pytest.raises(IngestValidationError, match="^stored timezone label is invalid$") as error:
        _stored_affected_local_dates("2026-06-21T22:00:00Z", "2026-06-21T22:05:00Z", f"+{sentinel}:00")
    assert sentinel not in "".join(traceback.format_exception(error.value))


def test_affected_local_dates_includes_cross_midnight_range():
    assert affected_local_dates(
        "2026-06-21T23:40:00+08:00",
        "2026-06-22T06:50:00+08:00",
    ) == ["2026-06-21", "2026-06-22"]
