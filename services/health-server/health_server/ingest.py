from __future__ import annotations

from contextlib import nullcontext
import hashlib
import json
import math
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from functools import partial
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence, Set

from .secure_auth import is_secure, require_device
from .database import INTEGRITY_ERRORS
from .database import connect, utc_now_iso


from .family_schema import (
    ALLOWED_SAMPLE_METRIC_TYPES, P0_CORE_METRIC_TYPES, P1_METRIC_UNITS, WRIST_TEMPERATURE_RANGE_C, primary_member,
)


class IngestError(ValueError):
    """Base class for ingest failures that can be mapped to HTTP errors."""


class IngestValidationError(IngestError):
    """Raised when an ingest payload does not match the MVP contract."""


class IngestConflictError(IngestError):
    """Raised when a batch id is reused for a different device/source."""


@dataclass(frozen=True)
class UnitConversion:
    unit: str
    multiplier: float


@dataclass(frozen=True)
class NormalizedSampleQuantity:
    value: Optional[float]
    unit: Optional[str]


SAMPLE_UNIT_CONVERSIONS: Dict[str, Dict[str, UnitConversion]] = {
    "steps": {
        "count": UnitConversion("count", 1.0),
    },
    "walking_running_distance_m": {
        "m": UnitConversion("m", 1.0),
        "meter": UnitConversion("m", 1.0),
        "meters": UnitConversion("m", 1.0),
        "km": UnitConversion("m", 1000.0),
        "kilometer": UnitConversion("m", 1000.0),
        "kilometers": UnitConversion("m", 1000.0),
        "cm": UnitConversion("m", 0.01),
        "centimeter": UnitConversion("m", 0.01),
        "centimeters": UnitConversion("m", 0.01),
        "mi": UnitConversion("m", 1609.344),
        "mile": UnitConversion("m", 1609.344),
        "miles": UnitConversion("m", 1609.344),
    },
    "active_energy_kcal": {
        "kcal": UnitConversion("kcal", 1.0),
        "kilocalorie": UnitConversion("kcal", 1.0),
        "kilocalories": UnitConversion("kcal", 1.0),
    },
    "exercise_minutes": {
        "min": UnitConversion("min", 1.0),
        "minute": UnitConversion("min", 1.0),
        "minutes": UnitConversion("min", 1.0),
        "s": UnitConversion("min", 1.0 / 60.0),
        "sec": UnitConversion("min", 1.0 / 60.0),
        "second": UnitConversion("min", 1.0 / 60.0),
        "seconds": UnitConversion("min", 1.0 / 60.0),
    },
    "stand_hours": {
        "h": UnitConversion("h", 1.0),
        "hr": UnitConversion("h", 1.0),
        "hour": UnitConversion("h", 1.0),
        "hours": UnitConversion("h", 1.0),
        "min": UnitConversion("h", 1.0 / 60.0),
        "minute": UnitConversion("h", 1.0 / 60.0),
        "minutes": UnitConversion("h", 1.0 / 60.0),
    },
    "heart_rate_bpm": {
        "bpm": UnitConversion("bpm", 1.0),
        "count/min": UnitConversion("bpm", 1.0),
        "counts/min": UnitConversion("bpm", 1.0),
    },
    "resting_heart_rate_bpm": {
        "bpm": UnitConversion("bpm", 1.0),
        "count/min": UnitConversion("bpm", 1.0),
        "counts/min": UnitConversion("bpm", 1.0),
    },
    "walking_heart_rate_avg_bpm": {
        "bpm": UnitConversion("bpm", 1.0),
        "count/min": UnitConversion("bpm", 1.0),
        "counts/min": UnitConversion("bpm", 1.0),
    },
    "hrv_ms": {
        "ms": UnitConversion("ms", 1.0),
        "millisecond": UnitConversion("ms", 1.0),
        "milliseconds": UnitConversion("ms", 1.0),
        "s": UnitConversion("ms", 1000.0),
        "sec": UnitConversion("ms", 1000.0),
        "second": UnitConversion("ms", 1000.0),
        "seconds": UnitConversion("ms", 1000.0),
    },
    "vo2_max_ml_kg_min": {
        "ml/kg/min": UnitConversion("ml/kg/min", 1.0),
        "ml/(kg*min)": UnitConversion("ml/kg/min", 1.0),
    },
    "body_mass_kg": {
        "kg": UnitConversion("kg", 1.0),
        "kilogram": UnitConversion("kg", 1.0),
        "kilograms": UnitConversion("kg", 1.0),
        "g": UnitConversion("kg", 0.001),
        "gram": UnitConversion("kg", 0.001),
        "grams": UnitConversion("kg", 0.001),
        "lb": UnitConversion("kg", 0.45359237),
        "lbs": UnitConversion("kg", 0.45359237),
        "pound": UnitConversion("kg", 0.45359237),
        "pounds": UnitConversion("kg", 0.45359237),
    },
    "bmi": {
        "count": UnitConversion("count", 1.0),
    },
    "body_fat_percentage": {
        "%": UnitConversion("%", 1.0),
        "percent": UnitConversion("%", 1.0),
    },
    **{metric: {unit.casefold(): UnitConversion(unit, 1.0)}
       for metric, unit in P1_METRIC_UNITS.items()},
}
# An explicit percent is already in percentage points, including values below 1.
# Fraction-valued producers must name their input as a ratio.
for _metric in ("oxygen_saturation_pct", "walking_steadiness_pct"):
    SAMPLE_UNIT_CONVERSIONS[_metric].update({
        "percent": UnitConversion("%", 1.0),
        "ratio": UnitConversion("%", 100.0),
    })

ALLOWED_SLEEP_STAGES = frozenset(
    {
        "asleep",
        "awake",
        "in_bed",
        "rem",
        "core",
        "deep",
        "unknown",
    }
)

SQLITE_INTEGER_MIN = -(2**63)
SQLITE_INTEGER_MAX = 2**63 - 1


@dataclass(frozen=True)
class NormalizedTimeRange:
    start_time_utc: str
    end_time_utc: str
    local_date: str
    timezone: str


@dataclass(frozen=True)
class IngestResult:
    batch_id: str
    affected_dates: List[str]
    server_time: str
    changed_metrics: tuple = ()
    dates_by_metric: dict[str, tuple[str, ...]] = field(default_factory=dict)
    sleep_wake_dates: tuple[str, ...] = ()

    def as_response(self) -> Dict[str, Any]:
        return {
            "status": "accepted",
            "batch_id": self.batch_id,
            "affected_dates": self.affected_dates,
            "server_time": self.server_time,
        }


def normalize_unit(unit: Optional[str], metric_type: str) -> Optional[str]:
    if unit is None:
        return None
    normalized = unit.strip()
    conversion = _sample_unit_conversion(metric_type, normalized)
    if conversion:
        return conversion.unit
    return normalized


def normalize_sample_quantity(
    value: Optional[float], unit: Optional[str], metric_type: str
) -> NormalizedSampleQuantity:
    if unit is None:
        return NormalizedSampleQuantity(value=value, unit=None)
    normalized_unit = unit.strip()
    conversion = _sample_unit_conversion(metric_type, normalized_unit)
    if conversion:
        normalized_value = None if value is None else value * conversion.multiplier
        if normalized_value is not None and not math.isfinite(normalized_value):
            raise IngestValidationError(
                "value must remain finite after unit conversion"
            )
        return NormalizedSampleQuantity(value=normalized_value, unit=conversion.unit)
    if metric_type in SAMPLE_UNIT_CONVERSIONS:
        raise IngestValidationError("unit is unsupported for metric_type")
    return NormalizedSampleQuantity(value=value, unit=normalized_unit)


def _sample_unit_conversion(metric_type: str, unit: str) -> Optional[UnitConversion]:
    conversions = SAMPLE_UNIT_CONVERSIONS.get(metric_type)
    if not conversions:
        return None
    return conversions.get(unit.casefold())


def normalize_time_range(start_time: str, end_time: str) -> NormalizedTimeRange:
    start = _parse_datetime(start_time)
    end = _parse_datetime(end_time)
    if end < start:
        raise IngestValidationError("end_time must be greater than or equal to start_time")
    return NormalizedTimeRange(
        start_time_utc=_to_utc_iso(start),
        end_time_utc=_to_utc_iso(end),
        local_date=start.date().isoformat(),
        timezone=_timezone_label(start),
    )


def affected_local_dates(start_time: str, end_time: str) -> List[str]:
    start = _parse_datetime(start_time)
    end = _parse_datetime(end_time)
    if end < start:
        raise IngestValidationError("end_time must be greater than or equal to start_time")
    return _local_dates(start, end, start.tzinfo)


def _local_dates(start, end, zone):
    try:
        first = start.astimezone(zone).date()
        last = end.astimezone(zone).date()
    except OverflowError:
        raise IngestValidationError("local date out of range") from None
    return [(first + timedelta(days=i)).isoformat() for i in range((last - first).days + 1)]


def _stored_affected_local_dates(
    start_time_utc: str, end_time_utc: str, timezone_label: Optional[str]
) -> List[str]:
    tzinfo = _parse_timezone_label(timezone_label)
    return _local_dates(_parse_datetime(start_time_utc), _parse_datetime(end_time_utc), tzinfo)


class IngestRepository:
    def __init__(self, db_path: Path, *, delivery_recipient: Optional[str] = None, member_id=None, publish_outbox=True) -> None:
        self.delivery_recipient = delivery_recipient
        self.db_path = db_path
        self.member_id = member_id
        self.publish_outbox = publish_outbox

    def _member(self, db):
        return self.member_id or primary_member(db)

    def ingest_batch(
        self, payload: Dict[str, Any], *, connection=None,
        allow_cross_uuid_time_dedup: bool = True, member_id=None,
    ) -> IngestResult:
        if member_id is not None:
            repo=IngestRepository(self.db_path, delivery_recipient=self.delivery_recipient,
                                  member_id=member_id, publish_outbox=self.publish_outbox)
            return repo.ingest_batch(payload, connection=connection,
                                     allow_cross_uuid_time_dedup=allow_cross_uuid_time_dedup)
        # The Mac owner supplies its existing SQLCipher transaction so facts,
        # idempotency, jobs and receipt material commit atomically.
        if connection is not None and not connection.in_transaction:
            raise ValueError("external ingest requires an active transaction")
        external_transaction = connection is not None
        payload_hash = _payload_hash(payload)
        batch_id = _required_text(payload, "batch_id")
        device_id = _required_text(payload, "device_id")
        source = _required_text(payload, "source")
        sent_at = _required_text(payload, "sent_at")
        if source != "healthkit":
            raise IngestValidationError("source must be healthkit")

        samples = _optional_list(payload, "samples")
        workouts = _optional_list(payload, "workouts")
        sleep_segments = _optional_list(payload, "sleep_segments")
        server_time = utc_now_iso()
        incoming_sent_at = _parse_datetime(sent_at)
        sent_at_utc = _to_utc_iso(incoming_sent_at)

        with (nullcontext(connection) if external_transaction else connect(self.db_path)) as connection:
            if is_secure(self.db_path):
                if not external_transaction:
                    connection.execute("BEGIN IMMEDIATE")
                require_device(connection, self.db_path, device_id)
            existing = connection.execute(
                """
                SELECT device_id, source, status, affected_dates_json, received_at
                     , payload_hash
                FROM ingest_batches
                WHERE member_id = ? AND device_id = ? AND id = ?
                """,
                (self._member(connection), device_id, batch_id),
            ).fetchone()
            if existing:
                if existing[0] != device_id or existing[1] != source:
                    raise IngestConflictError("batch_id already belongs to another source")
                if existing[5] is None:
                    raise IngestConflictError("batch payload hash is unavailable")
                if existing[5] != payload_hash:
                    raise IngestConflictError("batch_id already belongs to another payload")
                if existing[2] != "accepted":
                    raise IngestConflictError("batch_id is already being processed")
                return IngestResult(
                    batch_id=batch_id,
                    affected_dates=json.loads(existing[3]),
                    server_time=existing[4],
                )

            claimed_result = self._claim_batch(
                connection,
                batch_id=batch_id,
                device_id=device_id,
                source=source,
                server_time=server_time,
                sent_at_utc=sent_at_utc,
                payload_hash=payload_hash,
            )
            if claimed_result is not None:
                return claimed_result

            affected_dates_set: Set[str] = set()
            dates_by_metric: dict[str, set[str]] = {}
            previous_sleep = {}
            for items, upsert in ((samples,self._upsert_sample),(workouts,self._upsert_workout),
                                  (sleep_segments,partial(self._upsert_sleep_segment, previous_sleep=previous_sleep))):
                for item in items:
                    dates = set()
                    metric = upsert(
                        connection,
                        item,
                        batch_id=batch_id,
                        device_id=device_id,
                        incoming_sent_at=incoming_sent_at,
                        allow_cross_uuid_time_dedup=allow_cross_uuid_time_dedup,
                        now=server_time,
                        affected_dates=dates,
                    )
                    if metric is not None:
                        affected_dates_set.update(dates)
                        dates_by_metric.setdefault(metric, set()).update(dates)

            if self.member_id is not None:
                from .summary import HEALTHKIT_BEHAVIOR_METRICS, SummaryRepository

                observed = dates_by_metric.keys() & HEALTHKIT_BEHAVIOR_METRICS.values()
                days = {day for metric in observed for day in dates_by_metric[metric]}
                if days:
                    SummaryRepository(self.db_path, self.db_path.parent, member_id=self.member_id,
                                      connection=connection).sync_healthkit_behavior_logs(
                        min(days), max(days), server_time, changed_dates=dates_by_metric,
                    )

            sleep_wake_dates = ()
            if previous_sleep and not self.publish_outbox:
                from .summary import changed_sleep_dates
                sleep_dates = {d for k, days in dates_by_metric.items() if k.startswith("sleep:") for d in days}
                sleep_wake_dates = tuple(sorted(changed_sleep_dates(
                    connection, self._member(connection), sleep_dates, previous_sleep)))
            affected_dates = sorted(affected_dates_set)
            connection.execute(
                """
                UPDATE ingest_batches
                SET sample_count = ?, workout_count = ?, sleep_segment_count = ?,
                    status = 'accepted', affected_dates_json = ?
                WHERE member_id = ? AND device_id = ? AND id = ?
                """,
                (
                    len(samples),
                    len(workouts),
                    len(sleep_segments),
                    json.dumps(affected_dates),
                    self._member(connection), device_id, batch_id,
                ),
            )
            if affected_dates and not external_transaction:
                # The Mac owner already schedules rebuilds in its own transaction.
                from .summary import mark_summary_dirty

                mark_summary_dirty(connection, self._member(connection), affected_dates)
            if self.publish_outbox:
                self._write_outbox_events(
                    connection,
                    batch_id=batch_id,
                    device_id=device_id,
                    source=source,
                    counts={
                        "samples": len(samples),
                        "workouts": len(workouts),
                        "sleep_segments": len(sleep_segments),
                    },
                    affected_dates=affected_dates,
                    changed_metrics=sorted(dates_by_metric),
                    now=server_time,
                )

        return IngestResult(
            batch_id=batch_id,
            affected_dates=affected_dates,
            server_time=server_time,
            changed_metrics=tuple(sorted(dates_by_metric)),
            dates_by_metric={metric: tuple(sorted(dates)) for metric, dates in dates_by_metric.items()},
            sleep_wake_dates=sleep_wake_dates,
        )

    def sync_status(self, device_id: str) -> Dict[str, Any]:
        with connect(self.db_path) as connection:
            batch_row = connection.execute(
                """
                SELECT sent_at, received_at
                FROM ingest_batches
                WHERE member_id = ? AND device_id = ? AND status = 'accepted'
                ORDER BY received_at DESC
                LIMIT 1
                """,
                (self._member(connection), device_id),
            ).fetchone()
            pending_rows = connection.execute(
                "SELECT payload_json FROM event_outbox WHERE status = 'pending'"
            ).fetchall()
        return {
            "device_id": device_id,
            "last_batch_at": batch_row[0] if batch_row else None,
            "last_success_at": batch_row[1] if batch_row else None,
            "pending_outbox_count": _count_device_outbox(pending_rows, device_id),
            "server_status": "ok",
        }


    def _claim_batch(
        self,
        connection,
        batch_id: str,
        device_id: str,
        source: str,
        server_time: str,
        sent_at_utc: str,
        payload_hash: str,
    ) -> Optional[IngestResult]:
        try:
            connection.execute(
                """
                INSERT INTO ingest_batches(
                  member_id, id, device_id, source, received_at, sent_at,
                  sample_count, workout_count, sleep_segment_count,
                  status, affected_dates_json, payload_hash
                )
                VALUES (?, ?, ?, ?, ?, ?, 0, 0, 0, 'processing', '[]', ?)
                """,
                (self._member(connection), batch_id, device_id, source, server_time, sent_at_utc, payload_hash),
            )
        except INTEGRITY_ERRORS as exc:
            existing = connection.execute(
                """
                SELECT device_id, source, status, affected_dates_json, received_at
                     , payload_hash
                FROM ingest_batches
                WHERE member_id = ? AND device_id = ? AND id = ?
                """,
                (self._member(connection), device_id, batch_id),
            ).fetchone()
            if existing is None:
                raise
            if existing[0] != device_id or existing[1] != source:
                raise IngestConflictError("batch_id already belongs to another source") from exc
            if existing[5] is None:
                raise IngestConflictError("batch payload hash is unavailable") from exc
            if existing[5] != payload_hash:
                raise IngestConflictError("batch_id already belongs to another payload") from exc
            if existing[2] == "accepted":
                return IngestResult(
                    batch_id=batch_id,
                    affected_dates=json.loads(existing[3]),
                    server_time=existing[4],
                )
            raise IngestConflictError("batch_id is already being processed") from exc
        return None

    def _is_older_batch(
        self,
        connection,
        *,
        existing_batch_id: Optional[str],
        existing_device_id: str,
        incoming_sent_at: datetime,
    ) -> bool:
        if not existing_batch_id:
            return False
        row = connection.execute(
            "SELECT sent_at FROM ingest_batches WHERE member_id = ? AND device_id = ? AND id = ?",
            (self._member(connection), existing_device_id, existing_batch_id),
        ).fetchone()
        if not row or not row[0]:
            return False
        try:
            existing_sent_at = _parse_datetime(row[0])
        except IngestValidationError:
            return False
        return incoming_sent_at < existing_sent_at

    def _upsert_sample(
        self,
        connection,
        item: Dict[str, Any],
        batch_id: str,
        device_id: str,
        incoming_sent_at: datetime,
        allow_cross_uuid_time_dedup: bool,
        now: str,
        affected_dates: Set[str],
    ) -> Optional[str]:
        external_uuid = _required_text(item, "external_uuid")
        metric_type = _required_text(item, "metric_type")
        allowed = ALLOWED_SAMPLE_METRIC_TYPES if self.member_id is not None else P0_CORE_METRIC_TYPES
        if metric_type not in allowed:
            raise IngestValidationError("metric_type is outside MVP wellness scope")
        original_type = _required_text(item, "original_type")
        operation = _operation(item)
        time_range = normalize_time_range(
            _required_text(item, "start_time"), _required_text(item, "end_time")
        )
        affected_dates.update(affected_local_dates(item["start_time"], item["end_time"]))
        metric=metric_type
        source_id = self._source_id(
            connection,
            _optional_text(item, "source_name"),
            _optional_text(item, "source_device"),
            _optional_text(item, "source_bundle_id"),
            now,
        )
        row_id = self._find_existing_sample(
            connection,
            external_uuid=external_uuid,
            metric_type=metric_type,
            device_id=device_id,
            source_id=source_id,
            time_range=time_range,
            allow_time_fallback=(operation != "delete"),
            allow_cross_uuid_time_dedup=allow_cross_uuid_time_dedup,
        )
        quantity = normalize_sample_quantity(
            _optional_number(item, "value"),
            _optional_text(item, "unit"),
            metric_type,
        )
        if metric_type == "wrist_temperature_delta_c" and quantity.value is not None:
            minimum, maximum = WRIST_TEMPERATURE_RANGE_C
            if quantity.unit != "degC" or not minimum <= quantity.value <= maximum:
                raise IngestValidationError("wrist temperature must be absolute and between 25 and 45 degC")
        values = (
            external_uuid,
            metric_type,
            original_type,
            quantity.value,
            quantity.unit,
            time_range.start_time_utc,
            time_range.end_time_utc,
            time_range.local_date,
            time_range.timezone,
            source_id,
            device_id,
            operation,
            1 if operation == "delete" else 0,
            json.dumps(_optional_metadata(item), sort_keys=True),
            batch_id,
            now,
        )
        if row_id:
            self._add_existing_affected_dates(
                connection,
                table="health_samples",
                row_id=row_id,
                affected_dates=affected_dates,
            )
            previous = connection.execute(
                "SELECT is_deleted,last_seen_batch_id,device_id,external_uuid,metric_type,original_type,value,unit,start_time_utc,end_time_utc,local_date,timezone,source_id,device_id,operation,is_deleted,metadata_json FROM health_samples WHERE member_id = ? AND id = ?",
                (self._member(connection), row_id),
            ).fetchone()
            existing_is_deleted, existing_batch_id, existing_device_id = previous[:3]
            if operation == "upsert" and (
                existing_is_deleted == 1 or self._is_older_batch(
                    connection,
                    existing_batch_id=existing_batch_id,
                    existing_device_id=existing_device_id,
                    incoming_sent_at=incoming_sent_at,
                )
            ):
                return metric if self.publish_outbox else None  # Preserve newer facts.
            connection.execute(
                """
                UPDATE health_samples
                SET external_uuid = ?, metric_type = ?, original_type = ?, value = ?,
                    unit = ?, start_time_utc = ?, end_time_utc = ?, local_date = ?,
                    timezone = ?, source_id = ?, device_id = ?, operation = ?,
                    is_deleted = ?, metadata_json = ?, last_seen_batch_id = ?,
                    updated_at = ?
                WHERE member_id = ? AND id = ?
                """,
                values + (self._member(connection), row_id,),
            )
            return metric if self.publish_outbox or previous[3:] != values[:-2] else None
        connection.execute(
            """
            INSERT INTO health_samples(
              member_id, id, external_uuid, metric_type, original_type, value, unit,
              start_time_utc, end_time_utc, local_date, timezone, source_id,
              device_id, operation, is_deleted, metadata_json,
              first_seen_batch_id, last_seen_batch_id, created_at, updated_at
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (self._member(connection), str(uuid.uuid4())) + values[:14] + (batch_id, batch_id, now, now),
        )
        return metric

    def _upsert_workout(
        self,
        connection,
        item: Dict[str, Any],
        batch_id: str,
        device_id: str,
        incoming_sent_at: datetime,
        allow_cross_uuid_time_dedup: bool,
        now: str,
        affected_dates: Set[str],
    ) -> Optional[str]:
        external_uuid = _required_text(item, "external_uuid")
        workout_type = _required_text(item, "workout_type")
        operation = _operation(item)
        time_range = normalize_time_range(
            _required_text(item, "start_time"), _required_text(item, "end_time")
        )
        item_affected_dates = affected_local_dates(item["start_time"], item["end_time"])
        affected_dates.update(item_affected_dates)
        metric="workout:%s" % workout_type
        source_id = self._source_id(
            connection,
            _optional_text(item, "source_name"),
            _optional_text(item, "source_device"),
            _optional_text(item, "source_bundle_id"),
            now,
        )
        row_id = self._find_existing_by_external_or_time(
            connection,
            table="health_workouts",
            external_uuid=external_uuid,
            device_id=device_id,
            source_id=source_id,
            start_time_utc=time_range.start_time_utc,
            end_time_utc=time_range.end_time_utc,
            discriminator_column="workout_type",
            discriminator_value=workout_type,
            allow_time_fallback=(operation != "delete" and allow_cross_uuid_time_dedup),
        )
        values = (
            external_uuid,
            workout_type,
            time_range.start_time_utc,
            time_range.end_time_utc,
            time_range.local_date,
            _optional_integer(item, "duration_sec"),
            _optional_number(item, "total_energy_kcal"),
            _optional_number(item, "distance_m"),
            _optional_number(item, "avg_heart_rate"),
            _optional_number(item, "max_heart_rate"),
            source_id,
            device_id,
            operation,
            1 if operation == "delete" else 0,
            _metadata_json(item, item_affected_dates),
            batch_id,
            now,
        )
        if row_id:
            self._add_existing_affected_dates(
                connection,
                table="health_workouts",
                row_id=row_id,
                affected_dates=affected_dates,
            )
            previous = connection.execute(
                "SELECT is_deleted,last_seen_batch_id,device_id,external_uuid,workout_type,start_time_utc,end_time_utc,local_date,duration_sec,total_energy_kcal,distance_m,avg_heart_rate,max_heart_rate,source_id,device_id,operation,is_deleted,metadata_json FROM health_workouts WHERE member_id = ? AND id = ?",
                (self._member(connection), row_id),
            ).fetchone()
            existing_is_deleted, existing_batch_id, existing_device_id = previous[:3]
            if operation == "upsert" and (
                existing_is_deleted == 1 or self._is_older_batch(
                    connection,
                    existing_batch_id=existing_batch_id,
                    existing_device_id=existing_device_id,
                    incoming_sent_at=incoming_sent_at,
                )
            ):
                return metric if self.publish_outbox else None
            connection.execute(
                """
                UPDATE health_workouts
                SET external_uuid = ?, workout_type = ?, start_time_utc = ?,
                    end_time_utc = ?, local_date = ?, duration_sec = ?,
                    total_energy_kcal = ?, distance_m = ?, avg_heart_rate = ?,
                    max_heart_rate = ?, source_id = ?, device_id = ?,
                    operation = ?, is_deleted = ?, metadata_json = ?,
                    last_seen_batch_id = ?, updated_at = ?
                WHERE member_id = ? AND id = ?
                """,
                values + (self._member(connection), row_id,),
            )
            return metric if self.publish_outbox or previous[3:] != values[:-2] else None
        connection.execute(
            """
            INSERT INTO health_workouts(
              member_id, id, external_uuid, workout_type, start_time_utc, end_time_utc,
              local_date, duration_sec, total_energy_kcal, distance_m,
              avg_heart_rate, max_heart_rate, source_id, device_id,
              operation, is_deleted, metadata_json, first_seen_batch_id,
              last_seen_batch_id, created_at, updated_at
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (self._member(connection), str(uuid.uuid4())) + values[:15] + (batch_id, batch_id, now, now),
        )
        return metric

    def _upsert_sleep_segment(
        self,
        connection,
        item: Dict[str, Any],
        previous_sleep: dict,
        batch_id: str,
        device_id: str,
        incoming_sent_at: datetime,
        allow_cross_uuid_time_dedup: bool,
        now: str,
        affected_dates: Set[str],
    ) -> Optional[str]:
        external_uuid = _required_text(item, "external_uuid")
        stage = _required_text(item, "stage")
        if stage not in ALLOWED_SLEEP_STAGES:
            raise IngestValidationError("stage is outside MVP sleep stage mapping")
        operation = _operation(item)
        time_range = normalize_time_range(
            _required_text(item, "start_time"), _required_text(item, "end_time")
        )
        item_affected_dates = affected_local_dates(item["start_time"], item["end_time"])
        affected_dates.update(item_affected_dates)
        metric="sleep:%s" % stage
        source_id = self._source_id(
            connection,
            _optional_text(item, "source_name"),
            _optional_text(item, "source_device"),
            _optional_text(item, "source_bundle_id"),
            now,
        )
        row_id = self._find_existing_by_external_or_time(
            connection,
            table="health_sleep_segments",
            external_uuid=external_uuid,
            device_id=device_id,
            source_id=source_id,
            start_time_utc=time_range.start_time_utc,
            end_time_utc=time_range.end_time_utc,
            discriminator_column="stage",
            discriminator_value=stage,
            allow_time_fallback=(operation != "delete" and allow_cross_uuid_time_dedup),
        )
        values = (
            external_uuid,
            stage,
            time_range.start_time_utc,
            time_range.end_time_utc,
            time_range.local_date,
            source_id,
            device_id,
            operation,
            1 if operation == "delete" else 0,
            _metadata_json(item, item_affected_dates, preserve_end_offset=True),
            batch_id,
            now,
        )
        if row_id:
            self._add_existing_affected_dates(
                connection,
                table="health_sleep_segments",
                row_id=row_id,
                affected_dates=affected_dates,
            )
            previous = connection.execute(
                "SELECT is_deleted,last_seen_batch_id,device_id,external_uuid,stage,start_time_utc,end_time_utc,local_date,source_id,device_id,operation,is_deleted,metadata_json FROM health_sleep_segments WHERE member_id = ? AND id = ?",
                (self._member(connection), row_id),
            ).fetchone()
            existing_is_deleted, existing_batch_id, existing_device_id = previous[:3]
            if operation == "upsert" and (
                existing_is_deleted == 1 or self._is_older_batch(
                    connection,
                    existing_batch_id=existing_batch_id,
                    existing_device_id=existing_device_id,
                    incoming_sent_at=incoming_sent_at,
                )
            ):
                return metric if self.publish_outbox else None
            connection.execute(
                """
                UPDATE health_sleep_segments
                SET external_uuid = ?, stage = ?, start_time_utc = ?,
                    end_time_utc = ?, local_date = ?, source_id = ?,
                    device_id = ?, operation = ?, is_deleted = ?,
                    metadata_json = ?, last_seen_batch_id = ?, updated_at = ?
                WHERE member_id = ? AND id = ?
                """,
                values + (self._member(connection), row_id,),
            )
            changed = previous[3:] != values[:-2]
            if changed:
                # Preserve only the first pre-batch image for webhook attribution.
                prior = None if existing_is_deleted else (*previous[4:8], previous[-1], row_id)
                previous_sleep.setdefault(row_id, prior)
            return metric if self.publish_outbox or changed else None
        row_id = str(uuid.uuid4())
        previous_sleep[row_id] = None
        connection.execute(
            """
            INSERT INTO health_sleep_segments(
              member_id, id, external_uuid, stage, start_time_utc, end_time_utc,
              local_date, source_id, device_id, operation, is_deleted,
              metadata_json, first_seen_batch_id, last_seen_batch_id,
              created_at, updated_at
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (self._member(connection), row_id) + values[:10] + (batch_id, batch_id, now, now),
        )
        return metric

    def _source_id(
        self,
        connection,
        source_name: Optional[str],
        source_device: Optional[str],
        source_bundle_id: Optional[str],
        now: str,
    ) -> Optional[str]:
        member=self._member(connection)
        if not source_name and not source_device and not source_bundle_id:
            return None
        source_id = str(
            uuid.uuid5(
                uuid.NAMESPACE_URL,
                "|".join(
                    [
                        str(source_name or ""),
                        str(source_device or ""),
                        str(source_bundle_id or ""),
                    ]
                ),
            )
        )
        connection.execute(
            """
            INSERT INTO health_sources(member_id,id, source_name, source_device, source_bundle_id, created_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(member_id,id) DO NOTHING
            """,
            (member, source_id, source_name, source_device, source_bundle_id, now),
        )
        return source_id

    def _find_existing_sample(
        self,
        connection,
        external_uuid: str,
        metric_type: str,
        device_id: str,
        source_id: Optional[str],
        time_range: NormalizedTimeRange,
        allow_time_fallback: bool = True,
        allow_cross_uuid_time_dedup: bool = True,
    ) -> Optional[str]:
        row = connection.execute(
            """
            SELECT id FROM health_samples
            WHERE member_id = ? AND external_uuid = ? AND metric_type = ? AND device_id = ?
            """,
            (self._member(connection), external_uuid, metric_type, device_id),
        ).fetchone()
        if row:
            return row[0]
        if not allow_time_fallback:
            return None
        return self._find_existing_by_external_or_time(
            connection,
            table="health_samples",
            external_uuid=external_uuid,
            device_id=device_id,
            source_id=source_id,
            start_time_utc=time_range.start_time_utc,
            end_time_utc=time_range.end_time_utc,
            discriminator_column="metric_type",
            discriminator_value=metric_type,
            allow_time_fallback=allow_cross_uuid_time_dedup,
        )

    def _find_existing_by_external_or_time(
        self,
        connection,
        table: str,
        external_uuid: str,
        device_id: str,
        source_id: Optional[str],
        start_time_utc: str,
        end_time_utc: str,
        discriminator_column: str,
        discriminator_value: str,
        allow_time_fallback: bool = True,
    ) -> Optional[str]:
        row = connection.execute(
            """
            SELECT id FROM %s
            WHERE member_id = ? AND external_uuid = ? AND device_id = ?
            """
            % table,
            (self._member(connection), external_uuid, device_id),
        ).fetchone()
        if row:
            return row[0]
        if not allow_time_fallback:
            return None
        row = connection.execute(
            """
            SELECT id FROM %s
            WHERE member_id = ? AND device_id = ? AND %s = ? AND source_id IS ?
              AND start_time_utc = ? AND end_time_utc = ? AND is_deleted = 0
            """
            % (table, discriminator_column),
            (self._member(connection), device_id, discriminator_value, source_id, start_time_utc, end_time_utc),
        ).fetchone()
        return row[0] if row else None

    def _add_existing_affected_dates(
        self,
        connection,
        table: str,
        row_id: str,
        affected_dates: Set[str],
    ) -> None:
        if table == "health_samples":
            row = connection.execute(
                """
                SELECT start_time_utc, end_time_utc, timezone
                FROM health_samples
                WHERE member_id = ? AND id = ?
                """,
                (self._member(connection), row_id),
            ).fetchone()
            if row:
                affected_dates.update(_stored_affected_local_dates(row[0], row[1], row[2]))
            return

        row = connection.execute(
            """
            SELECT local_date, metadata_json
            FROM %s
            WHERE member_id = ? AND id = ?
            """
            % table,
            (self._member(connection), row_id),
        ).fetchone()
        if not row:
            return
        stored_dates = _metadata_affected_dates(row[1])
        if stored_dates:
            affected_dates.update(stored_dates)
        else:
            affected_dates.add(row[0])

    def _write_outbox_events(
        self,
        connection,
        batch_id: str,
        device_id: str,
        source: str,
        counts: Dict[str, int],
        affected_dates: Sequence[str],
        changed_metrics: Sequence[str],
        now: str,
    ) -> None:
        base_payload = {
            "batch_id": batch_id,
            "device_id": device_id,
            "source": source,
            "affected_dates": list(affected_dates),
            "counts": counts,
            "changed_metrics": list(changed_metrics),
        }
        for event_type in ["health.raw.ingested", "health.daily.updated"]:
            event_id = str(uuid.uuid4())
            connection.execute(
                """
                INSERT INTO event_outbox(
                  id, event_type, payload_json, status, attempts,
                  next_retry_at, created_at
                )
                VALUES (?, ?, ?, 'pending', 0, ?, ?)
                """,
                (
                    event_id,
                    event_type,
                    json.dumps(base_payload, sort_keys=True),
                    now,
                    now,
                ),
            )
            if self.delivery_recipient and event_type == "health.daily.updated":
                connection.execute(
                    "INSERT INTO webhook_delivery(recipient,event_id) VALUES (?,?)",
                    (self.delivery_recipient, event_id),
                )


def _count_device_outbox(rows, device_id: str) -> int:
    count = 0
    for row in rows:
        try:
            payload = json.loads(row[0])
        except (TypeError, json.JSONDecodeError):
            continue
        if payload.get("device_id") == device_id:
            count += 1
    return count


def _parse_datetime(value: str) -> datetime:
    if not isinstance(value, str) or not value.strip():
        raise IngestValidationError("datetime fields must be non-empty strings")
    normalized = value.replace("Z", "+00:00")
    try:
        parsed = datetime.fromisoformat(normalized)
    except ValueError:
        raise IngestValidationError("invalid datetime") from None
    if parsed.tzinfo is None or parsed.utcoffset() is None:
        raise IngestValidationError("datetime fields must include an explicit offset")
    return parsed


def _payload_hash(payload: Dict[str, Any]) -> str:
    serialized = json.dumps(
        _canonical_batch_payload(payload),
        ensure_ascii=False,
        separators=(",", ":"),
        sort_keys=True,
    )
    return hashlib.sha256(serialized.encode("utf-8")).hexdigest()


def _canonical_batch_payload(payload: Dict[str, Any]) -> Dict[str, Any]:
    canonical = dict(payload)
    if "sent_at" in canonical:
        canonical["sent_at"] = _to_utc_iso(
            _parse_datetime(_required_text(canonical, "sent_at"))
        )
    _canonicalize_collection(canonical, "samples", _canonicalize_sample_item)
    _canonicalize_collection(canonical, "workouts", _canonicalize_workout_item)
    _canonicalize_collection(canonical, "sleep_segments", _canonicalize_sleep_item)
    return canonical


_SAMPLE_OPTIONAL_DEFAULTS: Dict[str, Any] = {
    "value": None,
    "unit": None,
    "metadata": {},
    "source_name": None,
    "source_device": None,
    "source_bundle_id": None,
}
_WORKOUT_OPTIONAL_DEFAULTS: Dict[str, Any] = {
    "duration_sec": None,
    "total_energy_kcal": None,
    "distance_m": None,
    "avg_heart_rate": None,
    "max_heart_rate": None,
    "metadata": {},
    "source_name": None,
    "source_device": None,
    "source_bundle_id": None,
}
_SLEEP_OPTIONAL_DEFAULTS: Dict[str, Any] = {
    "metadata": {},
    "source_name": None,
    "source_device": None,
    "source_bundle_id": None,
}


def _canonicalize_collection(
    canonical: Dict[str, Any],
    key: str,
    item_canonicalizer: Callable[[Dict[str, Any]], Dict[str, Any]],
) -> None:
    items = canonical.get(key)
    if items is None:
        canonical[key] = []
        return
    if not isinstance(items, list):
        return
    canonical[key] = [
        item_canonicalizer(item) if isinstance(item, dict) else item
        for item in items
    ]


def _canonicalize_sample_item(item: Dict[str, Any]) -> Dict[str, Any]:
    canonical = _canonicalize_item(item, _SAMPLE_OPTIONAL_DEFAULTS)
    metric_type = _required_text(canonical, "metric_type")
    quantity = normalize_sample_quantity(
        _optional_number(canonical, "value"),
        _optional_text(canonical, "unit"),
        metric_type,
    )
    canonical["value"] = quantity.value
    canonical["unit"] = quantity.unit
    canonical["metadata"] = _optional_metadata(canonical)
    _canonicalize_optional_source_fields(canonical)
    _canonicalize_time_fields(canonical)
    return canonical


def _canonicalize_workout_item(item: Dict[str, Any]) -> Dict[str, Any]:
    canonical = _canonicalize_item(item, _WORKOUT_OPTIONAL_DEFAULTS)
    canonical["duration_sec"] = _optional_integer(canonical, "duration_sec")
    for key in (
        "total_energy_kcal",
        "distance_m",
        "avg_heart_rate",
        "max_heart_rate",
    ):
        canonical[key] = _optional_number(canonical, key)
    canonical["metadata"] = _optional_metadata(canonical)
    _canonicalize_optional_source_fields(canonical)
    _canonicalize_time_fields(canonical)
    return canonical


def _canonicalize_sleep_item(item: Dict[str, Any]) -> Dict[str, Any]:
    canonical = _canonicalize_item(item, _SLEEP_OPTIONAL_DEFAULTS)
    canonical["metadata"] = _optional_metadata(canonical)
    _canonicalize_optional_source_fields(canonical)
    _canonicalize_time_fields(canonical)
    return canonical


def _canonicalize_item(item: Dict[str, Any], optional_defaults: Dict[str, Any]) -> Dict[str, Any]:
    canonical = dict(item)
    for key, default in optional_defaults.items():
        if key not in canonical:
            canonical[key] = default
        elif canonical[key] is None and isinstance(default, dict):
            canonical[key] = dict(default)
    return canonical


def _canonicalize_optional_source_fields(canonical: Dict[str, Any]) -> None:
    for key in ("source_name", "source_device", "source_bundle_id"):
        canonical[key] = _optional_text(canonical, key)


def _canonicalize_time_fields(canonical: Dict[str, Any]) -> None:
    time_range = normalize_time_range(
        _required_text(canonical, "start_time"),
        _required_text(canonical, "end_time"),
    )
    canonical["start_time"] = time_range.start_time_utc
    canonical["end_time"] = time_range.end_time_utc
    canonical["_local_date"] = time_range.local_date
    canonical["_timezone"] = time_range.timezone


def _to_utc_iso(value: datetime) -> str:
    try:
        return value.astimezone(timezone.utc).isoformat()
    except OverflowError:
        raise IngestValidationError("UTC date out of range") from None


def _timezone_label(value: datetime) -> str:
    offset = value.utcoffset()
    if offset is None:
        return "+00:00"
    total_minutes = int(offset.total_seconds() // 60)
    sign = "+" if total_minutes >= 0 else "-"
    total_minutes = abs(total_minutes)
    hours, minutes = divmod(total_minutes, 60)
    return "%s%02d:%02d" % (sign, hours, minutes)


def _parse_timezone_label(value: Optional[str]) -> timezone:
    if not value:
        return timezone.utc
    if value == "Z":
        return timezone.utc
    if len(value) != 6 or value[0] not in {"+", "-"} or value[3] != ":":
        raise IngestValidationError("stored timezone label is invalid")
    try:
        hours = int(value[1:3])
        minutes = int(value[4:6])
    except ValueError:
        raise IngestValidationError("stored timezone label is invalid") from None
    if hours > 23 or minutes > 59:
        raise IngestValidationError("stored timezone label is invalid")
    delta = timedelta(hours=hours, minutes=minutes)
    if value[0] == "-":
        delta = -delta
    return timezone(delta)


def _metadata_json(item: Dict[str, Any], affected_dates: Sequence[str], *, preserve_end_offset=False) -> str:
    metadata = _optional_metadata(item)
    metadata["_mvp_affected_dates"] = list(affected_dates)
    # Sleep/workout tables have no timezone column. Preserve the observed
    # local offset for desktop projection without changing payload hashing.
    metadata["_mvp_timezone"] = _timezone_label(_parse_datetime(item["start_time"]))
    if preserve_end_offset:
        metadata["_mvp_end_timezone"] = _timezone_label(_parse_datetime(item["end_time"]))
    return json.dumps(metadata, sort_keys=True)


def _metadata_affected_dates(metadata_json: str) -> List[str]:
    try:
        metadata = json.loads(metadata_json or "{}")
    except json.JSONDecodeError:
        return []
    dates = metadata.get("_mvp_affected_dates")
    if not isinstance(dates, list):
        return []
    return [value for value in dates if isinstance(value, str)]


def _required_text(payload: Dict[str, Any], key: str) -> str:
    value = payload.get(key)
    if not isinstance(value, str) or not value.strip():
        raise IngestValidationError("%s must be a non-empty string" % key)
    return value


def _optional_text(payload: Dict[str, Any], key: str) -> Optional[str]:
    value = payload.get(key)
    if value is None:
        return None
    if not isinstance(value, str):
        raise IngestValidationError("%s must be a string or null" % key)
    return value


def _optional_number(payload: Dict[str, Any], key: str) -> Optional[float]:
    value = payload.get(key)
    if value is None:
        return None
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        raise IngestValidationError("%s must be a JSON number or null" % key)
    try:
        normalized = float(value)
    except OverflowError as exc:
        raise IngestValidationError(
            "%s must be a finite JSON number or null" % key
        ) from exc
    if not math.isfinite(normalized):
        raise IngestValidationError("%s must be a finite JSON number or null" % key)
    return normalized


def _optional_integer(payload: Dict[str, Any], key: str) -> Optional[int]:
    value = payload.get(key)
    if value is None:
        return None
    if isinstance(value, bool) or not isinstance(value, int):
        raise IngestValidationError("%s must be a JSON integer or null" % key)
    if value < SQLITE_INTEGER_MIN or value > SQLITE_INTEGER_MAX:
        raise IngestValidationError("%s must fit in SQLite INTEGER range" % key)
    return value


def _optional_list(payload: Dict[str, Any], key: str) -> List[Dict[str, Any]]:
    value = payload.get(key, [])
    if value is None:
        return []
    if not isinstance(value, list) or not all(isinstance(item, dict) for item in value):
        raise IngestValidationError("%s must be an array of objects" % key)
    return value


def _optional_metadata(item: Dict[str, Any]) -> Dict[str, Any]:
    metadata = item.get("metadata")
    if metadata is None:
        return {}
    if not isinstance(metadata, dict):
        raise IngestValidationError("metadata must be an object or null")
    _validate_metadata_numbers(metadata)
    return dict(metadata)


def _validate_metadata_numbers(value: Any) -> None:
    if isinstance(value, float) and not math.isfinite(value):
        raise IngestValidationError("metadata must contain only finite JSON numbers")
    if isinstance(value, dict):
        for nested in value.values():
            _validate_metadata_numbers(nested)
    if isinstance(value, list):
        for nested in value:
            _validate_metadata_numbers(nested)


def _operation(item: Dict[str, Any]) -> str:
    if "operation" not in item:
        raise IngestValidationError("operation is required")
    operation = item["operation"]
    if not isinstance(operation, str):
        raise IngestValidationError("operation must be upsert or delete")
    if operation not in {"upsert", "delete"}:
        raise IngestValidationError("operation must be upsert or delete")
    return operation
