from __future__ import annotations

from contextlib import nullcontext
import hashlib
import json
import sqlite3
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence

from .secure_auth import is_secure
from .database import connect, utc_now_iso
from .family_schema import primary_member


SUMMARY_VERSION = "p3_summary_v1"
PERSONAL_BASELINE_METRICS = ["steps", "sleep_duration_h", "workout_count"]
SUMMARY_METRICS = [
    "steps",
    "sleep_duration_h",
    "resting_hr",
    "hrv_ms",
    "workouts",
]
TRUE_SLEEP_STAGES = {"asleep", "rem", "core", "deep"}


class SummaryRepository:
    def __init__(self, db_path: Path, inbox_dir: Path, *, member_id=None, connection=None) -> None:
        self.db_path = db_path
        self.inbox_dir = Path(inbox_dir)
        self.member_id = member_id
        self.connection = connection

    def _connect(self):
        return nullcontext(self.connection) if self.connection is not None else connect(self.db_path)

    def _member(self, db):
        return self.member_id or primary_member(db)

    def refresh_ingest_windows(self, dates, now):
        if not dates:
            return
        member=self._member(self.connection)
        computed={}
        for day in dates:
            computed[day]=self.rebuild_daily_summary(day,now=now)

        def snapshot(days):
            for day in days:
                if day not in computed:
                    computed[day]=self._daily_snapshot(self.connection,day)
            return [computed[day] for day in days]

        for week in sorted({_iso_week_id(_parse_date(d)) for d in dates}):
            self.rebuild_weekly_summary(week,now=now,daily_snapshot=snapshot)
        for metric, start, end in self.connection.execute(
            'SELECT metric_type,window_start_date,window_end_date FROM health_baseline WHERE member_id=?',
            (member,),
        ).fetchall():
            if any(start<=day<=end for day in dates):
                self.rebuild_baseline(metric,start,end,now=now,daily_snapshot=snapshot)

    def _daily_snapshot(self, connection, local_date):
        metrics=self._daily_metrics(connection,local_date)
        return {
            "summary": {"date":local_date,"metrics":metrics,"recent_workouts":self._daily_workouts(connection,local_date)},
            "data_quality":self._data_quality(metrics),
        }

    def _period_summaries(self, dates, now, snapshot):
        if snapshot is not None:
            return snapshot(dates)
        for day in dates:
            self.rebuild_daily_summary(day,now=now)
        return self._load_daily_summaries(dates)

    def rebuild_daily_summary(
        self, local_date: str, now: Optional[str] = None
    ) -> Dict[str, Any]:
        generated_at = now or utc_now_iso()
        with self._connect() as connection:
            built=self._daily_snapshot(connection,local_date)
            summary=built["summary"]
            data_quality=built["data_quality"]
            source_window = {"local_date": local_date}
            connection.execute(
                """
                INSERT INTO health_daily_summary(
                  member_id, local_date, summary_json, source_window_json,
                  data_quality_json, generated_at, version
                )
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(member_id,local_date) DO UPDATE SET
                  summary_json = excluded.summary_json,
                  source_window_json = excluded.source_window_json,
                  data_quality_json = excluded.data_quality_json,
                  generated_at = excluded.generated_at,
                  version = excluded.version
                """,
                (
                    self._member(connection), local_date,
                    _stable_json(summary),
                    _stable_json(source_window),
                    _stable_json(data_quality),
                    generated_at,
                    SUMMARY_VERSION,
                ),
            )
        return {
            "summary": summary,
            "source_window": source_window,
            "data_quality": data_quality,
            "generated_at": generated_at,
            "version": SUMMARY_VERSION,
        }

    def rebuild_weekly_summary(
        self, week_id: str, now: Optional[str] = None, *, daily_snapshot=None
    ) -> Dict[str, Any]:
        generated_at = now or utc_now_iso()
        start_date = _week_start(week_id)
        dates = [_date_to_text(start_date + timedelta(days=offset)) for offset in range(7)]
        daily_summaries = self._period_summaries(dates,generated_at,daily_snapshot)
        totals: Dict[str, float] = {}
        averages: Dict[str, float] = {}
        for metric in [
            "steps",
            "active_energy_kcal",
            "exercise_minutes",
            "walking_running_distance_km",
            "stand_hours",
            "workout_count",
            "workout_duration_min",
            "workout_energy_kcal",
            "workout_distance_km",
        ]:
            values = _metric_values(daily_summaries, metric)
            if values:
                totals[metric] = _round(sum(values))
        for metric in [
            "sleep_duration_h",
            "resting_hr",
            "hrv_ms",
            "heart_rate_avg_bpm",
            "walking_heart_rate_avg_bpm",
            "vo2_max_ml_kg_min",
            "body_mass_kg",
            "bmi",
            "body_fat_percentage",
        ]:
            values = _metric_values(daily_summaries, metric)
            if values:
                averages[metric] = _round(sum(values) / len(values))

        summary = {
            "week_id": week_id,
            "period": {
                "start_date": dates[0],
                "end_date": dates[-1],
            },
            "totals": totals,
            "averages": averages,
            "recent_workouts": _flatten_recent_workouts(daily_summaries),
        }
        active_daily_summaries = [
            item for item in daily_summaries if item["summary"]["metrics"]
        ]
        data_quality = _merge_data_quality(
            item["data_quality"] for item in active_daily_summaries
        )
        _add_period_coverage(data_quality, len(active_daily_summaries), len(dates))
        source_window = {"dates": dates}
        with self._connect() as connection:
            connection.execute(
                """
                INSERT INTO health_weekly_summary(
                  member_id, week_id, summary_json, source_window_json,
                  data_quality_json, generated_at, version
                )
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(member_id,week_id) DO UPDATE SET
                  summary_json = excluded.summary_json,
                  source_window_json = excluded.source_window_json,
                  data_quality_json = excluded.data_quality_json,
                  generated_at = excluded.generated_at,
                  version = excluded.version
                """,
                (
                    self._member(connection), week_id,
                    _stable_json(summary),
                    _stable_json(source_window),
                    _stable_json(data_quality),
                    generated_at,
                    SUMMARY_VERSION,
                ),
            )
        return {
            "summary": summary,
            "source_window": source_window,
            "data_quality": data_quality,
            "generated_at": generated_at,
            "version": SUMMARY_VERSION,
        }

    def rebuild_baseline(
        self,
        metric: str,
        start_date: str,
        end_date: str,
        now: Optional[str] = None,
        *, daily_snapshot=None,
    ) -> Dict[str, Any]:
        generated_at = now or utc_now_iso()
        dates = _date_range(start_date, end_date)
        values = _metric_values(self._period_summaries(dates,generated_at,daily_snapshot),metric)
        baseline = {
            "metric": metric,
            "window": {"start_date": start_date, "end_date": end_date},
            "count": len(values),
            "mean": _round(sum(values) / len(values)) if values else None,
            "min": _round(min(values)) if values else None,
            "max": _round(max(values)) if values else None,
        }
        data_quality = {"missing_days": len(dates) - len(values)}
        baseline_id = "%s:%s:%s" % (metric, start_date, end_date)
        with self._connect() as connection:
            connection.execute(
                """
                INSERT INTO health_baseline(
                  member_id, id, metric_type, window_start_date, window_end_date,
                  baseline_json, data_quality_json, generated_at, version
                )
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(member_id,metric_type,window_start_date,window_end_date) DO UPDATE SET
                  baseline_json = excluded.baseline_json,
                  data_quality_json = excluded.data_quality_json,
                  generated_at = excluded.generated_at,
                  version = excluded.version
                """,
                (
                    self._member(connection), baseline_id,
                    metric,
                    start_date,
                    end_date,
                    _stable_json(baseline),
                    _stable_json(data_quality),
                    generated_at,
                    SUMMARY_VERSION,
                ),
            )
        return {
            "baseline": baseline,
            "data_quality": data_quality,
            "generated_at": generated_at,
            "version": SUMMARY_VERSION,
        }

    def _context_personal_baselines(
        self, dates: Sequence[str], generated_at: str
    ) -> List[Dict[str, Any]]:
        baseline_dates = list(dates[:-1])
        if not baseline_dates:
            return [
                {
                    "metric": metric,
                    "window": {"start_date": None, "end_date": None},
                    "count": 0,
                    "mean": None,
                    "data_quality": {"missing_days": 0},
                    "version": SUMMARY_VERSION,
                }
                for metric in PERSONAL_BASELINE_METRICS
            ]

        baselines = []
        for metric in PERSONAL_BASELINE_METRICS:
            rebuilt = self.rebuild_baseline(
                metric,
                baseline_dates[0],
                baseline_dates[-1],
                now=generated_at,
            )
            baseline = rebuilt["baseline"]
            baselines.append(
                {
                    "metric": baseline["metric"],
                    "window": baseline["window"],
                    "count": baseline["count"],
                    "mean": baseline["mean"],
                    "data_quality": rebuilt["data_quality"],
                    "version": rebuilt["version"],
                }
            )
        return baselines

    def build_context(
        self,
        days: int = 7,
        scope: str = "summary",
        now: Optional[str] = None,
        write_files: bool = True,
    ) -> Dict[str, Any]:
        if scope != "summary":
            raise ValueError("scope must be summary")
        if days < 1 or days > 90:
            raise ValueError("days must be between 1 and 90")
        generated_at = now or utc_now_iso()
        end_date = self._latest_observed_date()
        if end_date is None:
            end_date = _date_to_text(datetime.now(timezone.utc).date())
        start = _parse_date(end_date) - timedelta(days=days - 1)
        dates = [_date_to_text(start + timedelta(days=offset)) for offset in range(days)]

        daily_summaries = [
            self.rebuild_daily_summary(local_date, now=generated_at) for local_date in dates
        ]
        personal_baselines = self._context_personal_baselines(dates, generated_at)
        active_daily_summaries = [
            item for item in daily_summaries if item["summary"]["metrics"]
        ]
        week_ids = sorted(
            {
                _iso_week_id(_parse_date(item["summary"]["date"]))
                for item in active_daily_summaries
            }
        )
        weekly_summaries = [
            self.rebuild_weekly_summary(week_id, now=generated_at) for week_id in week_ids
        ]
        data_quality = _merge_data_quality(
            item["data_quality"] for item in active_daily_summaries
        )
        _add_period_coverage(data_quality, len(active_daily_summaries), days)
        context = {
            "generated_at": generated_at,
            "summary_version": SUMMARY_VERSION,
            "period": {
                "days": days,
                "start_date": dates[0],
                "end_date": dates[-1],
            },
            "allowed_scope": "summary",
            "daily_metrics": [
                _context_daily_metrics(item["summary"])
                for item in active_daily_summaries
            ],
            "personal_baselines": personal_baselines,
            "recent_workouts": _flatten_recent_workouts(active_daily_summaries),
            "data_quality": data_quality,
            "insights": [],
        }
        context["context_id"] = _context_id(context)
        if write_files:
            self._write_inbox_files(context, active_daily_summaries, weekly_summaries)
        return context
    def rebuild_after_ingest(
        self,
        affected_dates: Sequence[str],
        context_days: int = 7,
        now: Optional[str] = None,
    ) -> Dict[str, Any]:
        generated_at = now or utc_now_iso()
        unique_dates = sorted({value for value in affected_dates if value})
        affected_daily_summaries = [
            self.rebuild_daily_summary(local_date, now=generated_at)
            for local_date in unique_dates
        ]
        affected_weekly_summaries = [
            self.rebuild_weekly_summary(week_id, now=generated_at)
            for week_id in sorted({_iso_week_id(_parse_date(value)) for value in unique_dates})
        ]
        context = self.build_context(
            days=context_days,
            scope="summary",
            now=generated_at,
            write_files=True,
        )
        if affected_daily_summaries or affected_weekly_summaries:
            self._write_inbox_files(
                context,
                affected_daily_summaries,
                affected_weekly_summaries,
            )
        return context

    def _daily_metrics(
        self, connection: sqlite3.Connection, local_date: str
    ) -> Dict[str, float]:
        metrics: Dict[str, float] = {}
        row = connection.execute(
            """
            SELECT SUM(value)
            FROM health_samples
            WHERE member_id = ? AND metric_type = 'steps' AND local_date = ? AND is_deleted = 0
            """,
            (self._member(connection), local_date),
        ).fetchone()
        if row and row[0] is not None:
            metrics["steps"] = _round(row[0])

        row = connection.execute(
            """
            SELECT AVG(value)
            FROM health_samples
            WHERE member_id = ? AND metric_type = 'resting_heart_rate_bpm'
              AND local_date = ? AND is_deleted = 0
            """,
            (self._member(connection), local_date),
        ).fetchone()
        if row and row[0] is not None:
            metrics["resting_hr"] = _round(row[0])

        row = connection.execute(
            """
            SELECT AVG(value)
            FROM health_samples
            WHERE member_id = ? AND metric_type = 'hrv_ms' AND local_date = ? AND is_deleted = 0
            """,
            (self._member(connection), local_date),
        ).fetchone()
        if row and row[0] is not None:
            metrics["hrv_ms"] = _round(row[0])

        for metric_type, summary_key in [
            ("active_energy_kcal", "active_energy_kcal"),
            ("exercise_minutes", "exercise_minutes"),
            ("stand_hours", "stand_hours"),
            ("walking_running_distance_m", "walking_running_distance_km"),
        ]:
            row = connection.execute(
                """
                SELECT SUM(value)
                FROM health_samples
                WHERE member_id = ? AND metric_type = ? AND local_date = ? AND is_deleted = 0
                """,
                (self._member(connection), metric_type, local_date),
            ).fetchone()
            if row and row[0] is not None:
                value = row[0] / 1000.0 if metric_type.endswith("_m") else row[0]
                metrics[summary_key] = _round(value)

        for metric_type, summary_key in [
            ("heart_rate_bpm", "heart_rate_avg_bpm"),
            ("walking_heart_rate_avg_bpm", "walking_heart_rate_avg_bpm"),
            ("vo2_max_ml_kg_min", "vo2_max_ml_kg_min"),
            ("body_mass_kg", "body_mass_kg"),
            ("bmi", "bmi"),
            ("body_fat_percentage", "body_fat_percentage"),
        ]:
            row = connection.execute(
                """
                SELECT AVG(value)
                FROM health_samples
                WHERE member_id = ? AND metric_type = ? AND local_date = ? AND is_deleted = 0
                """,
                (self._member(connection), metric_type, local_date),
            ).fetchone()
            if row and row[0] is not None:
                metrics[summary_key] = _round(row[0])

        sleep_duration_h = self._sleep_duration_hours(connection, local_date)
        if sleep_duration_h is not None:
            metrics["sleep_duration_h"] = sleep_duration_h

        row = connection.execute(
            """
            SELECT COUNT(*), SUM(duration_sec), SUM(total_energy_kcal), SUM(distance_m)
            FROM health_workouts
            WHERE member_id = ? AND local_date = ? AND is_deleted = 0
            """,
            (self._member(connection), local_date),
        ).fetchone()
        if row and row[0]:
            metrics["workout_count"] = int(row[0])
            if row[1] is not None:
                metrics["workout_duration_min"] = _round(row[1] / 60.0)
            if row[2] is not None:
                metrics["workout_energy_kcal"] = _round(row[2])
            if row[3] is not None:
                metrics["workout_distance_km"] = _round(row[3] / 1000.0)
        return metrics

    def _daily_workouts(
        self, connection: sqlite3.Connection, local_date: str
    ) -> List[Dict[str, Any]]:
        rows = connection.execute(
            """
            SELECT workout_type, duration_sec, distance_m, avg_heart_rate
            FROM health_workouts
            WHERE member_id = ? AND local_date = ? AND is_deleted = 0
            ORDER BY start_time_utc, id
            """,
            (self._member(connection), local_date),
        ).fetchall()
        workouts = []
        for row in rows:
            workout = {
                "date": local_date,
                "type": row[0],
                "duration_min": _round(row[1] / 60.0) if row[1] is not None else None,
                "distance_km": _round(row[2] / 1000.0) if row[2] is not None else None,
                "avg_heart_rate": _round(row[3]) if row[3] is not None else None,
            }
            workouts.append(
                {key: value for key, value in workout.items() if value is not None}
            )
        return workouts

    def _sleep_duration_hours(
        self, connection: sqlite3.Connection, local_date: str
    ) -> Optional[float]:
        rows = connection.execute(
            """
            SELECT start_time_utc, end_time_utc, local_date, metadata_json
            FROM health_sleep_segments
            WHERE member_id = ? AND is_deleted = 0
              AND stage IN (%s)
            """
            % ", ".join("?" for _ in TRUE_SLEEP_STAGES),
            (self._member(connection), *sorted(TRUE_SLEEP_STAGES)),
        ).fetchall()
        intervals = []
        for start_time, end_time, stored_local_date, metadata_json in rows:
            if _sleep_summary_date(stored_local_date, metadata_json) != local_date:
                continue
            start = _parse_datetime(start_time)
            end = _parse_datetime(end_time)
            if end > start:
                intervals.append((start, end))
        total_seconds = _merged_interval_seconds(intervals)
        if total_seconds == 0:
            return None
        return _round(total_seconds / 3600.0)

    def _data_quality(self, metrics: Dict[str, Any]) -> Dict[str, Any]:
        reasons = []
        for metric in SUMMARY_METRICS:
            if metric == "workouts":
                if not metrics.get("workout_count"):
                    reasons.append("missing workouts")
            elif metric not in metrics:
                reasons.append("missing %s" % metric)
        partial = any(
            reason
            in {
                "missing steps",
                "missing sleep_duration_h",
                "missing resting_hr",
                "missing hrv_ms",
                "missing workouts",
            }
            for reason in reasons
        )
        return {
            "authorization_status": "partial" if partial else "complete",
            "partial_authorization": partial,
            "low_confidence_reasons": reasons,
        }

    def _load_daily_summaries(self, dates: Sequence[str]) -> List[Dict[str, Any]]:
        if not dates:
            return []
        placeholders = ",".join("?" for _ in dates)
        with self._connect() as connection:
            rows = connection.execute(
                """
                SELECT local_date, summary_json, data_quality_json, generated_at, version
                FROM health_daily_summary
                WHERE member_id = ? AND local_date IN (%s)
                ORDER BY local_date
                """
                % placeholders,
                (self._member(connection), *dates),
            ).fetchall()
        return [
            {
                "summary": json.loads(row[1]),
                "data_quality": json.loads(row[2]),
                "generated_at": row[3],
                "version": row[4],
            }
            for row in rows
        ]

    def _latest_observed_date(self) -> Optional[str]:
        dates: List[str] = []
        with self._connect() as connection:
            for table in ["health_samples", "health_workouts"]:
                row = connection.execute(
                    "SELECT MAX(local_date) FROM %s WHERE member_id = ? AND is_deleted = 0" % table,
                    (self._member(connection),)
                ).fetchone()
                if row and row[0]:
                    dates.append(row[0])
            sleep_rows = connection.execute(
                """
                SELECT local_date, metadata_json
                FROM health_sleep_segments
                WHERE member_id = ? AND is_deleted = 0
                """,
                (self._member(connection),),
            ).fetchall()
        dates.extend(_sleep_summary_date(row[0], row[1]) for row in sleep_rows)
        return max(dates) if dates else None

    def _write_inbox_files(
        self,
        context: Dict[str, Any],
        daily_summaries: Sequence[Dict[str, Any]],
        weekly_summaries: Sequence[Dict[str, Any]],
    ) -> None:
        if is_secure(self.db_path):
            return
        self.inbox_dir.mkdir(parents=True, exist_ok=True)
        (self.inbox_dir / "latest-health-context.json").write_text(
            _stable_json(context, indent=2) + "\n",
            encoding="utf-8",
        )
        daily_dir = self.inbox_dir / "daily"
        weekly_dir = self.inbox_dir / "weekly"
        daily_dir.mkdir(parents=True, exist_ok=True)
        weekly_dir.mkdir(parents=True, exist_ok=True)
        for item in daily_summaries:
            summary = item["summary"]
            (daily_dir / ("%s.md" % summary["date"])).write_text(
                _daily_markdown(summary, item["data_quality"]),
                encoding="utf-8",
            )
        for item in weekly_summaries:
            summary = item["summary"]
            (weekly_dir / ("%s.md" % summary["week_id"])).write_text(
                _weekly_markdown(summary, item["data_quality"]),
                encoding="utf-8",
            )


def _context_id(context: Dict[str, Any]) -> str:
    stable_context = dict(context)
    stable_context.pop("generated_at", None)
    stable_context.pop("context_id", None)
    digest = hashlib.sha256(
        json.dumps(
            stable_context,
            sort_keys=True,
            separators=(",", ":"),
            ensure_ascii=False,
        ).encode("utf-8")
    ).hexdigest()
    return "sha256:%s" % digest


def _stable_json(value: Any, indent: Optional[int] = None) -> str:
    return json.dumps(value, ensure_ascii=False, indent=indent, sort_keys=True)


def _round(value: float) -> float:
    return round(float(value), 2)


def _parse_date(value: str) -> date:
    return date.fromisoformat(value)


def _date_to_text(value: date) -> str:
    return value.isoformat()


def _date_range(start_date: str, end_date: str) -> List[str]:
    start = _parse_date(start_date)
    end = _parse_date(end_date)
    if end < start:
        return []
    days = (end - start).days + 1
    return [_date_to_text(start + timedelta(days=offset)) for offset in range(days)]


def _week_start(week_id: str) -> date:
    year_text, week_text = week_id.split("-W", 1)
    return date.fromisocalendar(int(year_text), int(week_text), 1)


def _iso_week_id(value: date) -> str:
    year, week, _ = value.isocalendar()
    return "%04d-W%02d" % (year, week)


def _parse_datetime(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def _sleep_summary_date(local_date: str, metadata_json: str) -> str:
    try:
        metadata = json.loads(metadata_json or "{}")
    except json.JSONDecodeError:
        metadata = {}
    affected_dates = metadata.get("_mvp_affected_dates") or metadata.get("affected_dates")
    if isinstance(affected_dates, list) and affected_dates:
        dates = [item for item in affected_dates if isinstance(item, str)]
        if dates:
            return max(dates)
    return local_date


def _merged_interval_seconds(intervals: Sequence[tuple[datetime, datetime]]) -> float:
    if not intervals:
        return 0.0
    sorted_intervals = sorted(intervals, key=lambda item: item[0])
    merged = [sorted_intervals[0]]
    for start, end in sorted_intervals[1:]:
        current_start, current_end = merged[-1]
        if start <= current_end:
            merged[-1] = (current_start, max(current_end, end))
        else:
            merged.append((start, end))
    return sum((end - start).total_seconds() for start, end in merged)


def _metric_values(summaries: Sequence[Dict[str, Any]], metric: str) -> List[float]:
    values = []
    for item in summaries:
        value = item["summary"]["metrics"].get(metric)
        if value is not None:
            values.append(float(value))
    return values


def _flatten_recent_workouts(summaries: Sequence[Dict[str, Any]]) -> List[Dict[str, Any]]:
    workouts: List[Dict[str, Any]] = []
    for item in summaries:
        workouts.extend(item["summary"].get("recent_workouts", []))
    return workouts


def _append_low_confidence_reason(data_quality: Dict[str, Any], reason: str) -> None:
    reasons = data_quality.setdefault("low_confidence_reasons", [])
    if reason not in reasons:
        reasons.append(reason)


def _add_period_coverage(
    data_quality: Dict[str, Any], observed_days: int, period_days: int
) -> None:
    data_quality["observed_days"] = observed_days
    data_quality["missing_days"] = period_days - observed_days
    if data_quality["missing_days"] > 0:
        _append_low_confidence_reason(data_quality, "missing days in period")


def _merge_data_quality(items: Iterable[Dict[str, Any]]) -> Dict[str, Any]:
    reasons: List[str] = []
    partial = False
    saw_item = False
    for item in items:
        saw_item = True
        partial = partial or bool(item.get("partial_authorization"))
        for reason in item.get("low_confidence_reasons", []):
            if reason not in reasons:
                reasons.append(reason)
    if not saw_item:
        partial = True
        reasons = ["no health data in period"]
    return {
        "authorization_status": "partial" if partial else "complete",
        "partial_authorization": partial,
        "low_confidence_reasons": reasons,
    }


def _context_daily_metrics(summary: Dict[str, Any]) -> Dict[str, Any]:
    metrics = summary["metrics"]
    allowed = [
        "steps",
        "sleep_duration_h",
        "resting_hr",
        "hrv_ms",
        "active_energy_kcal",
        "exercise_minutes",
        "walking_running_distance_km",
        "stand_hours",
        "heart_rate_avg_bpm",
        "walking_heart_rate_avg_bpm",
        "vo2_max_ml_kg_min",
        "body_mass_kg",
        "bmi",
        "body_fat_percentage",
        "workout_count",
        "workout_duration_min",
        "workout_energy_kcal",
        "workout_distance_km",
    ]
    result = {"date": summary["date"]}
    for key in allowed:
        if key in metrics:
            result[key] = metrics[key]
    return result


def _daily_markdown(summary: Dict[str, Any], data_quality: Dict[str, Any]) -> str:
    lines = [
        "# Daily Health Summary - %s" % summary["date"],
        "",
        "## Metrics",
    ]
    for key, value in sorted(summary["metrics"].items()):
        lines.append("- %s: %s" % (key, value))
    lines.extend(["", "## Recent Workouts"])
    if summary["recent_workouts"]:
        for workout in summary["recent_workouts"]:
            lines.append(
                "- {date} {type}: {duration_min} min".format(
                    date=workout["date"],
                    type=workout["type"],
                    duration_min=workout.get("duration_min", 0),
                )
            )
    else:
        lines.append("- none")
    lines.extend(["", "## Data Quality"])
    for reason in data_quality.get("low_confidence_reasons", []):
        lines.append("- %s" % reason)
    return "\n".join(lines) + "\n"


def _weekly_markdown(summary: Dict[str, Any], data_quality: Dict[str, Any]) -> str:
    lines = [
        "# Weekly Health Summary - %s" % summary["week_id"],
        "",
        "Period: {start_date} to {end_date}".format(**summary["period"]),
        "",
        "## Totals",
    ]
    for key, value in sorted(summary["totals"].items()):
        lines.append("- %s: %s" % (key, value))
    lines.extend(["", "## Averages"])
    for key, value in sorted(summary["averages"].items()):
        lines.append("- %s: %s" % (key, value))
    lines.extend(["", "## Data Quality"])
    for reason in data_quality.get("low_confidence_reasons", []):
        lines.append("- %s" % reason)
    return "\n".join(lines) + "\n"
