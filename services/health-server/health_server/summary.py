from __future__ import annotations

from bisect import bisect_left, bisect_right
from collections import defaultdict
from contextlib import contextmanager, nullcontext
from dataclasses import dataclass
from functools import partial
import hashlib
import json
import re
import sqlite3
from datetime import date, datetime, timedelta, timezone
from pathlib import Path
from statistics import median
from typing import Any, Dict, List, Optional, Sequence
from uuid import NAMESPACE_URL, uuid5

from .secure_auth import is_secure
from .secure_storage import EncryptedWarehouseConnection
from .database import connect, utc_now_iso
from .family_schema import P1_METRIC_UNITS, WRIST_TEMPERATURE_RANGE_C, primary_member
from .inbox import directory_lock, inbox_staging
from .insights_engine import (
    BASELINE_RULES,
    TRUE_SLEEP_STAGES,
    VITAL_METRICS,
    SleepNight,
    compute_daily_readiness,
    compute_night_hrv,
    compute_robust_baseline,
    compute_sleep_dimensions,
    evaluate_baseline_observation,
    evaluate_vitals_cluster,
    night_sample_window,
    prior_days,
    shift_day,
    sleep_clusters,
    summarize_sleep_night,
    _merge_intervals,
)


SUMMARY_VERSION = "p3_summary_v1"
INSIGHTS_SUMMARY_VERSION = "p4_insights_v1"
PERSONAL_BASELINE_METRICS = ["steps", "sleep_duration_h", "workout_count"]
SUMMARY_METRICS = [
    "steps",
    "sleep_duration_h",
    "resting_hr",
    "hrv_ms",
    "workouts",
]


# Stored metric -> daily summary key. Weekly aggregation uses the same rule.
_SAMPLE_TOTALS = {
    "steps": "steps",
    "active_energy_kcal": "active_energy_kcal",
    "exercise_minutes": "exercise_minutes",
    "walking_running_distance_m": "walking_running_distance_km",
    "stand_hours": "stand_hours",
}
_SAMPLE_AVERAGES = {
    "resting_heart_rate_bpm": "resting_hr",
    "hrv_ms": "hrv_ms",
    "heart_rate_bpm": "heart_rate_avg_bpm",
    "walking_heart_rate_avg_bpm": "walking_heart_rate_avg_bpm",
    "vo2_max_ml_kg_min": "vo2_max_ml_kg_min",
    "body_mass_kg": "body_mass_kg",
    "bmi": "bmi",
    "body_fat_percentage": "body_fat_percentage",
}

HEALTHKIT_BEHAVIOR_METRICS = {
    "mindful_minutes": "mindful_minutes", "mindful_session": "mindful_minutes",
    "caffeine": "dietary_caffeine_mg", "dietary_caffeine_mg": "dietary_caffeine_mg",
    "water": "dietary_water_ml", "dietary_water_ml": "dietary_water_ml",
}
BEHAVIOR_LOG_COLUMNS = ("log_id", "local_date", "tag_key", "occurred", "value_text",
                        "logged_time_local", "source", "created_at", "updated_at")


@dataclass
class _PreparedContext:
    context: dict
    daily: dict[str, dict]
    weekly: list[dict]
    baselines: list[dict]


def _pending_dates(db, member):
    row = db.execute("SELECT pending_dates_json FROM summary_refresh WHERE member_id=?", (member,)).fetchone()
    return set(json.loads(row[0])) if row else set()


def _reserve_publication(db, member, dates):
    return db.execute(
        """INSERT INTO summary_refresh(member_id, generation, pending_dates_json) VALUES (?, 1, ?)
           ON CONFLICT(member_id) DO UPDATE SET generation=generation+1,
               pending_dates_json=excluded.pending_dates_json
           RETURNING generation""",
        (member, json.dumps(dates)),
    ).fetchone()[0]


def mark_summary_dirty(db, member, dates):
    """Invalidate in-flight exports in the same transaction as the new facts."""
    _reserve_publication(db, member, sorted(_pending_dates(db, member).union(dates)))


def _is_current(db, member, generation):
    return db.execute(
        "SELECT 1 FROM summary_refresh WHERE member_id=? AND generation=?", (member, generation)
    ).fetchone() is not None


def _acknowledge_publication(db, member, generation):
    with _transaction(db):
        db.execute(
            "UPDATE summary_refresh SET pending_dates_json='[]' WHERE member_id=? AND generation=?",
            (member, generation),
        )


@contextmanager
def _transaction(db, *, read_only=False):
    # Explicit SQL also closes transactions on Python's autocommit=True connections,
    # where Connection.commit() and rollback() are no-ops.
    db.execute("BEGIN" if read_only else "BEGIN IMMEDIATE")
    try:
        yield
        db.execute("COMMIT")
    except BaseException:
        if db.in_transaction:
            db.execute("ROLLBACK")
        raise


class SummaryRepository:
    """A supplied connection stays open. An active transaction belongs to its caller.

    Context rebuilds in a caller's transaction update its rows only. To publish
    Inbox files, refresh after commit outside that transaction.
    """

    def __init__(self, db_path: Path, inbox_dir: Path, *, member_id=None, connection=None) -> None:
        self.db_path = db_path
        self.inbox_dir = Path(inbox_dir)
        self.member_id = member_id
        self.connection = connection

    def _connect(self):
        return nullcontext(self.connection) if self.connection is not None else connect(self.db_path)

    def _member(self, db):
        return self.member_id or primary_member(db)

    @staticmethod
    def _healthkit_behavior_tags(db, member):
        tags = db.execute(
            "SELECT tag_key, MAX(status='active') FROM member_experiments WHERE member_id=? GROUP BY tag_key",
            (member,),
        )
        return {tag: bool(active) for tag, active in tags if tag in HEALTHKIT_BEHAVIOR_METRICS}

    @staticmethod
    def _healthkit_behavior_logs(db, member, start, end, tags, now):
        logs = {}
        totals = {}
        for tag in tags:
            metric = HEALTHKIT_BEHAVIOR_METRICS[tag]
            if metric not in totals:
                totals[metric] = db.execute(
                    "SELECT local_date,SUM(value),MAX(updated_at) FROM health_samples "
                    "WHERE member_id=? AND metric_type=? AND is_deleted=0 AND value>=0 AND unit=? "
                    "AND local_date BETWEEN ? AND ? GROUP BY local_date",
                    (member, metric, P1_METRIC_UNITS[metric], start, end),
                ).fetchall()
            for day, value, updated in totals[metric]:
                log_id = str(uuid5(NAMESPACE_URL, f"openhealthagent:behavior:{member}:{day}:{tag}"))
                logs[(day, tag)] = dict(log_id=log_id, local_date=day, tag_key=tag, occurred=value > 0,
                                        value_text=str(value), logged_time_local=None, source="healthkit_auto",
                                        created_at=now or updated, updated_at=now or updated)
        return logs

    def sync_healthkit_behavior_logs(self, start, end, now, *, changed_dates=None):
        with self._connect() as db:
            member = self._member(db)
            tags = self._healthkit_behavior_tags(db, member)
            if not tags:
                return
            logs = self._healthkit_behavior_logs(db, member, start, end, tags, now)

            def affected(day, tag):
                return changed_dates is None or day in changed_dates.get(HEALTHKIT_BEHAVIOR_METRICS[tag], ())

            existing = set(db.execute(
                "SELECT local_date,tag_key FROM member_behavior_logs WHERE member_id=? "
                "AND source='healthkit_auto' AND local_date BETWEEN ? AND ?", (member, start, end),
            ))
            db.executemany(
                "DELETE FROM member_behavior_logs WHERE member_id=? AND local_date=? AND tag_key=? AND source='healthkit_auto'",
                ((member, day, tag) for day, tag in existing
                 if tag in tags and affected(day, tag) and (day, tag) not in logs),
            )
            # Inactive tags still reconcile existing logs but only active tags start logging new dates.
            db.executemany(
                f"INSERT INTO member_behavior_logs(member_id,{','.join(BEHAVIOR_LOG_COLUMNS)}) VALUES (?,?,?,?,?,?,?,?,?,?) "
                "ON CONFLICT(member_id,local_date,tag_key) DO UPDATE SET occurred=excluded.occurred,"
                "value_text=excluded.value_text,updated_at=excluded.updated_at "
                "WHERE member_behavior_logs.source='healthkit_auto' "
                "AND (member_behavior_logs.occurred IS NOT excluded.occurred "
                "OR member_behavior_logs.value_text IS NOT excluded.value_text)",
                ((member, *(log[key] for key in BEHAVIOR_LOG_COLUMNS)) for (day, tag), log in logs.items()
                 if affected(day, tag) and (tags[tag] or (day, tag) in existing)),
            )

    def get_behavior_logs(self, start, end):
        with self._connect() as db:
            member = self._member(db)
            tags = [tag for tag, active in self._healthkit_behavior_tags(db, member).items() if active]
            logs = self._healthkit_behavior_logs(db, member, start, end, tags, None)
            for row in db.execute(
                f"SELECT {','.join(BEHAVIOR_LOG_COLUMNS)} FROM member_behavior_logs "
                "WHERE member_id=? AND local_date BETWEEN ? AND ?", (member, start, end),
            ):
                log = dict(zip(BEHAVIOR_LOG_COLUMNS, row))
                log["occurred"] = bool(log["occurred"])
                logs[(log["local_date"], log["tag_key"])] = log
            return sorted(logs.values(), key=lambda log: (-_parse_date(log["local_date"]).toordinal(), log["tag_key"]))

    def refresh_ingest_windows(self, dates, now):
        if not dates:
            return
        member = self._member(self.connection)
        changed = [_parse_date(day) for day in dates]
        computed = self._rebuild_daily_summaries(dates, now, refresh_dependencies=True)
        # The Mac transaction only persists affected days. Other days in a
        # week or baseline are read as facts, without creating new summaries.
        snapshot = _daily_reader(computed, lambda days: self._daily_snapshots(self.connection, days))
        for week in _affected_weeks(dates, computed):
            self.rebuild_weekly_summary(week, now=now, daily_snapshot=snapshot)
        for metric, start, end in self.connection.execute(
            'SELECT metric_type,window_start_date,window_end_date FROM health_baseline WHERE member_id=?',
            (member,),
        ).fetchall():
            if metric in BASELINE_RULES:
                left = shift_day(_parse_date(start), -1)
                right = shift_day(_parse_date(end), 1)
                if any(left <= affected <= right for affected in changed):
                    self.rebuild_baseline(metric, start, end, now=now, daily_snapshot=snapshot)
                continue
            if any(start <= day <= end for day in dates):
                self.rebuild_baseline(metric, start, end, now=now, daily_snapshot=snapshot)

    def _daily_snapshots(self, connection, dates, *, nights=None):
        member = self._member(connection)
        if nights is None:
            nights = self._sleep_nights(connection, min(dates), max(dates))
        snapshots = {}
        for batch in _date_batches(dates):
            metrics = _daily_metrics(connection, member, batch)
            workouts = _daily_workouts(connection, member, batch)
            for day in batch:
                values = metrics[day]
                night = nights.get(day)
                if night and night.duration_h is not None:
                    values["sleep_duration_h"] = _round(night.duration_h)
                snapshots[day] = {
                    "summary": {"date": day, "metrics": values, "recent_workouts": workouts.get(day, [])},
                    "data_quality": self._data_quality(values),
                }
        return snapshots

    def get_member_preferences(self):
        """Read one member's optional insight preferences. An absent row uses defaults."""
        with self._connect() as connection:
            return self._member_preferences(connection)

    def _member_preferences(self, connection):
        fields = ("sleep_target_min", "max_hr_override", "age_years", "step_target", "elder_mobility_enabled",
                  "hide_scores_mode", "health_age_opt_in")
        row = connection.execute(
            "SELECT " + ", ".join(fields) + " FROM member_preferences WHERE member_id=?",
            (self._member(connection),),
        ).fetchone()
        return dict(zip(fields, row)) if row else {}

    def _sleep_nights(self, connection, start_date, end_date):
        groups = defaultdict(list)
        for day, row in attributed_sleep_rows(connection, self._member(connection), start_date, end_date):
            if start_date <= day <= end_date:
                groups[day].append(row)
        return {day: summarize_sleep_night(segments) for day, segments in groups.items()}

    def get_insight_observations(self, start_date: str, end_date: str):
        """Read (sleep_by_date, daily_metrics) for inclusive, member-local dates."""
        with self._connect() as connection:
            return self._insight_observations(connection, start_date, end_date)

    def _insight_observations(self, connection, start_date, end_date):
        member = self._member(connection)
        nights = self._sleep_nights(connection, start_date, end_date)
        observations = defaultdict(dict)
        for day, resting_hr in connection.execute(
            """
            SELECT local_date, AVG(value) FROM health_samples
            WHERE member_id=? AND is_deleted=0 AND metric_type='resting_heart_rate_bpm'
              AND local_date BETWEEN ? AND ?
            GROUP BY local_date
            """,
            (member, start_date, end_date),
        ):
            observations[day]["resting_heart_rate_bpm"] = resting_hr
        windows = {day: window for day, night in nights.items()
                   if (window := night_sample_window(night)) is not None}
        hrv = defaultdict(list)
        vitals = defaultdict(list)
        for day, stamp, metric, value in _night_samples(connection, member, windows):
            if metric == "hrv_ms":
                hrv[day].append({"start_time_utc": stamp, "value": value})
            else:
                vitals[day, metric].append(value)

        for day in windows:
            night = nights[day]
            observations[day].update(
                sleep_duration_h=night.duration_h,
                sleep_efficiency_pct=night.efficiency_pct,
                night_hrv_ms=compute_night_hrv(night, hrv[day]),
            )
            for metric in VITAL_METRICS[2:]:
                if values := vitals.get((day, metric)):
                    observations[day][metric] = median(values)
        return nights, dict(observations)

    def daily_insights(self, local_date: str) -> Dict[str, Any]:
        """Compute a member's current insights directly from facts in the read snapshot."""
        with self._connect() as connection:
            preferences = self._member_preferences(connection)
            start_date = shift_day(_parse_date(local_date), -29).isoformat()
            nights, observations = self._insight_observations(connection, start_date, local_date)
            return self._daily_insights(local_date, nights, observations, preferences)

    def _daily_insights(self, local_date, nights, observations, preferences):
        today = observations.get(local_date, {})
        day = _parse_date(local_date)
        historical_dates = prior_days(day, 29)
        prior_date = historical_dates[-1] if historical_dates else None
        history = {metric: {key: observations[key].get(metric) for key in historical_dates if key in observations}
                   for metric in BASELINE_RULES}
        prior = observations.get(prior_date, {})
        baselines = {metric: compute_robust_baseline(metric, local_date, history[metric])
                     for metric in BASELINE_RULES}
        current = {metric: baseline | evaluate_baseline_observation(today.get(metric), baseline)
                   for metric, baseline in baselines.items()}
        prior_tiers = {
            metric: evaluate_baseline_observation(
                prior.get(metric), compute_robust_baseline(metric, prior_date, history[metric]),
            )["baseline_tier"]
            for metric in VITAL_METRICS[:2] if prior.get(metric) is not None
        }
        cluster = evaluate_vitals_cluster(
            {metric: current[metric]["baseline_tier"] for metric in VITAL_METRICS}, prior_tiers,
        )
        sleep = compute_sleep_dimensions(local_date, nights, sleep_target_min=preferences.get("sleep_target_min"))
        readiness = compute_daily_readiness(
            local_date, today, baselines, sleep_debt_7d_h=sleep["sleep_debt_7d_h"],
            vitals_cluster=cluster, hide_scores_mode=bool(preferences.get("hide_scores_mode")),
        )
        hrv = today.get("night_hrv_ms") or compute_night_hrv(SleepNight(), ())
        return {
            "night_hrv": hrv, "night_hrv_ms": hrv["value"], "night_hrv_state": hrv["state"],
            "night_hrv_sample_count": hrv["sample_count"], "night_hrv_confidence": hrv["confidence"],
            "sleep_dimensions": sleep, "readiness": readiness, "baseline_summary": current,
            "vitals_cluster": cluster, "derived_insights": readiness["derived_insights"],
        }

    def _period_summaries(self, dates, now, snapshot):
        if snapshot is not None:
            return snapshot(dates)
        return list(self._rebuild_daily_summaries(dates, now).values())

    def rebuild_daily_summary(
        self, local_date: str, now: Optional[str] = None, *, include_insights: bool = False,
    ) -> Dict[str, Any]:
        """Rebuild storage while preserving the legacy return projection by default."""
        built = self._rebuild_daily_summaries([local_date], now or utc_now_iso())[local_date]
        if include_insights:
            return built
        summary = built["summary"]
        return dict(built, version=SUMMARY_VERSION, summary={
            key: summary[key] for key in ("date", "metrics", "recent_workouts")
        })

    def _rebuild_daily_summaries(self, dates, generated_at, *, refresh_dependencies=False):
        with self._connect() as connection:
            built = self._compute_daily_summaries(
                connection, dates, generated_at, refresh_dependencies=refresh_dependencies
            )
            self._save_daily_summaries(connection, built)
            return built

    def _compute_daily_summaries(self, connection, dates, generated_at, *, refresh_dependencies=False):
        if not dates:
            return {}
        member = self._member(connection)
        if refresh_dependencies:
            dates = self._dates_with_dependent_summaries(connection, member, dates)
        preferences = self._member_preferences(connection)
        start_date = shift_day(_parse_date(min(dates)), -29).isoformat()
        nights, observations = self._insight_observations(connection, start_date, max(dates))
        built_by_day = self._daily_snapshots(connection, dates, nights=nights)
        for local_date, built in built_by_day.items():
            built["summary"].update(self._daily_insights(local_date, nights, observations, preferences))
            built.update(source_window={"local_date": local_date},
                         generated_at=generated_at, version=INSIGHTS_SUMMARY_VERSION)
        return built_by_day

    def _save_daily_summaries(self, connection, built_by_day):
        member = self._member(connection)
        connection.executemany(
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
            ((member, local_date, _stable_json(built["summary"]),
              _stable_json(built["source_window"]), _stable_json(built["data_quality"]),
              built["generated_at"], built["version"])
             for local_date, built in built_by_day.items()),
        )

    def _dates_with_dependent_summaries(self, connection, member, dates):
        # Ingest tracks days in the start offset. A clock change at midnight
        # can produce a new wake day with no summary row to invalidate yet.
        original_dates = set(dates)
        refresh_dates = original_dates.copy()
        for stamp, row in attributed_sleep_rows(connection, member, min(dates), max(dates)):
            if row["original_date"] in original_dates:
                refresh_dates.add(stamp)
        changed = sorted(_parse_date(day) for day in refresh_dates)
        # Samples around midnight can belong to the preceding or following
        # night. Its tier can also affect the next day after the rolling baseline.
        # An evening stage can also move into the next morning before that 30-day dependency.
        first, last = shift_day(changed[0], -1), shift_day(changed[-1], 31)
        existing = connection.execute(
            'SELECT local_date FROM health_daily_summary WHERE member_id=? AND local_date BETWEEN ? AND ?',
            (member, first.isoformat(), last.isoformat()),
        )
        for (key,) in existing:
            day = _parse_date(key)
            if bisect_left(changed, shift_day(day, -31)) < bisect_right(changed, shift_day(day, 1)):
                refresh_dates.add(key)
        return sorted(refresh_dates)

    def rebuild_weekly_summary(
        self, week_id: str, now: Optional[str] = None, *, daily_snapshot=None
    ) -> Dict[str, Any]:
        built = self._compute_weekly_summary(week_id, now or utc_now_iso(), daily_snapshot)
        with self._connect() as connection:
            self._save_weekly_summary(connection, built)
        return built

    def _compute_weekly_summary(self, week_id, generated_at, daily_snapshot):
        start_date = _week_start(week_id)
        dates = _date_range(start_date.isoformat(), shift_day(start_date, 6).isoformat())
        daily_summaries = self._period_summaries(dates, generated_at, daily_snapshot)
        totals: Dict[str, float] = {}
        averages: Dict[str, float] = {}
        for metric in [
            *_SAMPLE_TOTALS.values(),
            "workout_count",
            "workout_duration_min",
            "workout_energy_kcal",
            "workout_distance_km",
        ]:
            values = _metric_values(daily_summaries, metric)
            if values:
                totals[metric] = _round(sum(values))
        for metric in ("sleep_duration_h", *_SAMPLE_AVERAGES.values()):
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
        _, data_quality = _observed_days_and_quality(daily_summaries, len(dates))
        source_window = {"dates": dates}
        return {
            "summary": summary,
            "source_window": source_window,
            "data_quality": data_quality,
            "generated_at": generated_at,
            "version": SUMMARY_VERSION,
        }

    def _save_weekly_summary(self, connection, built):
        summary = built["summary"]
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
                self._member(connection), summary["week_id"],
                _stable_json(summary),
                _stable_json(built["source_window"]),
                _stable_json(built["data_quality"]),
                built["generated_at"],
                built["version"],
            ),
        )

    def rebuild_baseline(
        self,
        metric: str,
        start_date: str,
        end_date: str,
        now: Optional[str] = None,
        *, daily_snapshot=None,
    ) -> Dict[str, Any]:
        built = self._compute_baseline(metric, start_date, end_date, now or utc_now_iso(), daily_snapshot)
        with self._connect() as connection:
            self._save_baseline(connection, built)
        return built

    def _compute_baseline(self, metric, start_date, end_date, generated_at, daily_snapshot):
        dates = _date_range(start_date, end_date)
        robust = None
        if metric in BASELINE_RULES and (metric != "sleep_duration_h" or len(dates) == 28):
            _, observations = self.get_insight_observations(start_date, end_date)
            series = {key: metrics.get(metric) for key, metrics in observations.items()}
            if metric == "night_hrv_ms":
                series = {key: item["value"] for key, item in series.items() if item is not None}
            values = [value for value in series.values() if value is not None]
            if metric == "sleep_duration_h":
                values = [_round(value) for value in values]
            if len(dates) == 28:
                robust = compute_robust_baseline(metric, _parse_date(end_date) + timedelta(days=1), series)
        else:
            values = _metric_values(self._period_summaries(dates, generated_at, daily_snapshot), metric)
        baseline = {
            "metric": metric,
            "window": {"start_date": start_date, "end_date": end_date},
            "count": len(values),
            "mean": _round(sum(values) / len(values)) if values else None,
            "min": _round(min(values)) if values else None,
            "max": _round(max(values)) if values else None,
        }
        version = SUMMARY_VERSION
        if robust is not None:
            baseline.update({key: robust[key] for key in
                             ("status", "p50", "p25", "p75", "iqr", "robust_sigma", "sigma_floor", "observed_days")})
            version = INSIGHTS_SUMMARY_VERSION
        data_quality = {"missing_days": len(dates) - len(values)}
        return {
            "baseline": baseline,
            "data_quality": data_quality,
            "generated_at": generated_at,
            "version": version,
        }

    def _save_baseline(self, connection, built):
        baseline = built["baseline"]
        metric = baseline["metric"]
        start_date = baseline["window"]["start_date"]
        end_date = baseline["window"]["end_date"]
        baseline_id = "%s:%s:%s" % (metric, start_date, end_date)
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
                _stable_json(built["data_quality"]),
                built["generated_at"],
                built["version"],
            ),
        )

    def _context_personal_baselines(
        self, dates: Sequence[str], generated_at: str, daily_snapshot
    ) -> List[Dict[str, Any]]:
        if len(dates) < 2:
            return []
        return [
            self._compute_baseline(metric, dates[0], dates[-2], generated_at, daily_snapshot)
            for metric in PERSONAL_BASELINE_METRICS
        ]

    @staticmethod
    def _project_personal_baselines(rebuilt_baselines):
        if not rebuilt_baselines:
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
        for rebuilt in rebuilt_baselines:
            baseline = rebuilt["baseline"]
            baselines.append(
                {
                    "metric": baseline["metric"],
                    "window": baseline["window"],
                    "count": baseline["count"],
                    "mean": baseline["mean"],
                    "data_quality": rebuilt["data_quality"],
                    "version": SUMMARY_VERSION,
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
        return self._build_context(days, now, write_files, affected_dates=[])

    def rebuild_after_ingest(
        self,
        affected_dates: Sequence[str],
        context_days: int = 7,
        now: Optional[str] = None,
        *,
        defer=None,
    ) -> Dict[str, Any]:
        dates = sorted({day for day in affected_dates if day})
        return self._build_context(context_days, now, True, affected_dates=dates, defer=defer)

    def _build_context(self, days, now, write_files, *, affected_dates, defer=None):
        if days < 1 or days > 90:
            raise ValueError("days must be between 1 and 90")
        with self._connect() as db:
            source = SummaryRepository(self.db_path, self.inbox_dir, member_id=self.member_id, connection=db)
            if db.in_transaction:
                # The caller may still roll back. Only a post-commit refresh may export.
                prepared = source._prepare_context(days, now or utc_now_iso(), affected_dates)
                self._save_context(db, prepared)
                return prepared.context

            member = self._member(db)
            # Only a managed encrypted warehouse finishes a refresh at COMMIT.
            # An unknown wrapper can build a context but must leave file work pending.
            database_only = isinstance(db, EncryptedWarehouseConnection)
            publish = (write_files and not database_only and not is_secure(self.db_path)
                       and isinstance(db, sqlite3.Connection))

            def prepare():
                pending = _pending_dates(db, member) if publish or database_only else set()
                dates = sorted(pending.union(affected_dates))
                return dates, source._prepare_context(days, now or utc_now_iso(), dates)

            # Let ingest proceed while computing. If another connection committed,
            # recompute once under the writer lock, including its pending dates.
            version = db.execute("PRAGMA data_version").fetchone()
            dates, prepared = prepare()
            with _transaction(db):
                if db.execute("PRAGMA data_version").fetchone() != version:
                    dates, prepared = prepare()
                self._save_context(db, prepared)
                if publish:
                    generation = _reserve_publication(db, member, dates)
                elif database_only and dates:
                    db.execute("UPDATE summary_refresh SET pending_dates_json='[]' WHERE member_id=?", (member,))

            if not publish:
                return prepared.context
            with self._publication_reader(db) as reader:
                if not self._publish_inbox(reader, member, generation, prepared, dates, defer):
                    # Preserve the winner's window on disk and answer this request
                    # from a single fresh snapshot, including historical deletions.
                    current = SummaryRepository(self.db_path, self.inbox_dir, member_id=member, connection=reader)
                    with _transaction(reader, read_only=True):
                        return current._prepare_context(days, now or utc_now_iso(), []).context
            if dates:
                _acknowledge_publication(db, member, generation)
            return prepared.context

    def _publication_reader(self, db):
        if self.connection is None:
            return nullcontext(db)
        # Even after COMMIT an unfinished SELECT on a borrowed connection can
        # pin its old WAL snapshot. Reopen the actual main database for reads.
        path, = db.execute("SELECT file FROM pragma_database_list WHERE name='main'").fetchone()
        if not path:
            raise ValueError("Inbox publication requires a file-backed database")
        return connect(Path(path), readonly=True)

    def _save_context(self, db, prepared):
        self._save_daily_summaries(db, prepared.daily)
        for baseline in prepared.baselines:
            self._save_baseline(db, baseline)
        for week in prepared.weekly:
            self._save_weekly_summary(db, week)

    def _prepare_context(self, days, generated_at, affected_dates):
        end_date = self._latest_observed_date()
        if end_date is None:
            end_date = _date_to_text(datetime.now(timezone.utc).date())
        start = shift_day(_parse_date(end_date), 1 - days)
        dates = _date_range(start.isoformat(), end_date)

        # Determine affected weeks before extending the snapshot to the requested
        # period. A correction may be outside it, or may remove the last fact.
        rebuilt = self._compute_daily_summaries(
            self.connection, affected_dates, generated_at, refresh_dependencies=True
        )
        week_ids = set(_affected_weeks(affected_dates, rebuilt))
        snapshot = _daily_reader(
            rebuilt, lambda missing: self._compute_daily_summaries(self.connection, missing, generated_at)
        )
        active_daily_summaries, data_quality = _observed_days_and_quality(snapshot(dates), days)
        personal_baselines = self._context_personal_baselines(dates, generated_at, snapshot)
        week_ids.update(_iso_week_id(_parse_date(item["summary"]["date"])) for item in active_daily_summaries)
        weekly_summaries = [
            self._compute_weekly_summary(week_id, generated_at, snapshot)
            for week_id in sorted(week_ids)
        ]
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
            "personal_baselines": self._project_personal_baselines(personal_baselines),
            "recent_workouts": _flatten_recent_workouts(active_daily_summaries),
            "data_quality": data_quality,
            "insights": [],
        }
        context["context_id"] = _context_id(context)
        return _PreparedContext(context, rebuilt, weekly_summaries, personal_baselines)

    def _data_quality(self, metrics: Dict[str, Any]) -> Dict[str, Any]:
        reasons = []
        for metric in SUMMARY_METRICS:
            if metric == "workouts":
                if not metrics.get("workout_count"):
                    reasons.append("missing workouts")
            elif metric not in metrics:
                reasons.append("missing %s" % metric)
        partial = bool(reasons)
        return {
            "authorization_status": "partial" if partial else "complete",
            "partial_authorization": partial,
            "low_confidence_reasons": reasons,
        }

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
            dates.extend(day for day, _ in attributed_sleep_rows(connection, self._member(connection)))
        return max(dates) if dates else None

    def _retry_inbox(self, member, generation, prepared, dates):
        # The upload thread has returned and closed its own connection.
        with connect(self.db_path) as db:
            if _is_current(db, member, generation) and self._publish_inbox(db, member, generation, prepared, dates):
                if dates:
                    _acknowledge_publication(db, member, generation)

    def _publish_inbox(self, db, member, generation, prepared, dates, defer=None):
        with inbox_staging(self.inbox_dir) as staging:
            files = self._write_inbox_files(staging, prepared, dates)
            # Only mobile uploads can defer. No SQLite transaction spans I/O.
            with directory_lock(self.inbox_dir, wait=defer is None) as locked:
                if not locked:
                    defer(generation, partial(self._retry_inbox, member, generation, prepared, dates))
                    return False
                if not _is_current(db, member, generation):
                    return False
                for staged, destination in files:
                    staged.replace(destination)
        # An upload can commit while a filesystem replacement is stalled.
        return _is_current(db, member, generation)

    def _write_inbox_files(self, staging, prepared, dates):
        files = []

        def stage(relative, content):
            destination = self.inbox_dir / relative
            staged = staging / destination.name
            staged.write_text(content, encoding="utf-8")
            staged.chmod(0o600)
            files.append((staged, destination))

        for folder in ("daily", "weekly"):
            (self.inbox_dir / folder).mkdir(mode=0o700, exist_ok=True)
        export_dates = {item["date"] for item in prepared.context["daily_metrics"]}
        for day in sorted(export_dates.union(dates)):
            item = prepared.daily[day]
            stage(f"daily/{day}.md", _daily_markdown(item["summary"], item["data_quality"]))
        for item in prepared.weekly:
            summary = item["summary"]
            stage(f"weekly/{summary['week_id']}.md", _weekly_markdown(summary, item["data_quality"]))
        # Readers see the new context only after its Markdown files are in place.
        stage("latest-health-context.json", _stable_json(prepared.context, indent=2) + "\n")
        return files


def _date_batches(dates):
    # At most three bindings per date, including for historical repairs on SQLite.
    size = 200
    for offset in range(0, len(dates), size):
        yield dates[offset:offset + size]


def _night_samples(connection, member, windows):
    """Seek each sleep window by member, metric and UTC time, skipping gaps between nights."""
    for batch in _date_batches(list(windows)):
        bounds = []
        for day in batch:
            start, end = windows[day]
            # Include both Z and +00:00 suffixes. Check fractional seconds exactly below.
            bounds.extend((day, start.replace(microsecond=0, tzinfo=None).isoformat(),
                           end.replace(microsecond=0, tzinfo=None).isoformat() + "~"))
        placeholders = ",".join("(?,?,?)" for _ in batch)
        rows = connection.execute(
            f"""
            WITH nights(day, lower_utc, upper_utc) AS (VALUES {placeholders})
            SELECT day, start_time_utc, metric_type, value
            FROM nights CROSS JOIN health_samples
            WHERE member_id=? AND is_deleted=0 AND value IS NOT NULL
              AND metric_type IN ('hrv_ms','respiratory_rate_bpm','wrist_temperature_delta_c','oxygen_saturation_pct')
              AND (metric_type<>'wrist_temperature_delta_c' OR (unit='degC' AND value BETWEEN ? AND ?))
              AND start_time_utc>=lower_utc AND start_time_utc<=upper_utc
            """,
            (*bounds, member, *WRIST_TEMPERATURE_RANGE_C),
        )
        for day, raw, metric, value in rows:
            stamp = _parse_datetime(raw).astimezone(timezone.utc)
            start, end = windows[day]
            if start <= stamp <= end:
                yield day, stamp, metric, value


def _daily_reader(computed, load):
    """Reuse only this rebuild's results, preserving the order of each requested window."""
    def read(dates):
        missing = [day for day in dates if day not in computed]
        if missing:
            computed.update(load(missing))
        return [computed[day] for day in dates]

    return read


def _daily_metrics(connection, member, dates):
    metrics = {day: {} for day in dates}
    days = ",".join("?" for _ in dates)
    for aggregate, keys in (("SUM", _SAMPLE_TOTALS), ("AVG", _SAMPLE_AVERAGES)):
        types = ",".join("?" for _ in keys)
        rows = connection.execute(
            f"""
            SELECT metric_type, local_date, {aggregate}(value)
            FROM health_samples
            WHERE member_id=? AND is_deleted=0 AND metric_type IN ({types}) AND local_date IN ({days})
            GROUP BY metric_type, local_date
            """,
            (member, *keys, *dates),
        )
        for metric, day, value in rows:
            if value is not None:
                if metric == "walking_running_distance_m":
                    value /= 1000.0
                metrics[day][keys[metric]] = _round(value)

    rows = connection.execute(
        f"""
        SELECT local_date, COUNT(*), SUM(duration_sec), SUM(total_energy_kcal), SUM(distance_m)
        FROM health_workouts
        WHERE member_id=? AND is_deleted=0 AND local_date IN ({days})
        GROUP BY local_date
        """,
        (member, *dates),
    )
    for day, count, duration, energy, distance in rows:
        values = metrics[day]
        values["workout_count"] = count
        if duration is not None:
            values["workout_duration_min"] = _round(duration / 60.0)
        if energy is not None:
            values["workout_energy_kcal"] = _round(energy)
        if distance is not None:
            values["workout_distance_km"] = _round(distance / 1000.0)
    return metrics


def _daily_workouts(connection, member, dates):
    days = ",".join("?" for _ in dates)
    rows = connection.execute(
        f"""
        SELECT local_date, workout_type, duration_sec, distance_m, avg_heart_rate
        FROM health_workouts
        WHERE member_id=? AND is_deleted=0 AND local_date IN ({days})
        ORDER BY local_date, start_time_utc, id
        """,
        (member, *dates),
    )
    workouts = defaultdict(list)
    for day, kind, duration, distance, heart_rate in rows:
        workout = {"date": day, "type": kind}
        if duration is not None:
            workout["duration_min"] = _round(duration / 60.0)
        if distance is not None:
            workout["distance_km"] = _round(distance / 1000.0)
        if heart_rate is not None:
            workout["avg_heart_rate"] = _round(heart_rate)
        workouts[day].append(workout)
    return workouts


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


def _affected_weeks(dates, rebuilt):
    # A late segment or deletion can transfer sleep across Sunday/Monday.
    # Only refresh adjacent weeks when their dependent day was materialized.
    days = {_parse_date(stamp) for stamp in dates}
    neighbors = {shift_day(d, delta) for d in days for delta in (-1, 1)}
    days.update(d for d in neighbors if d.isoformat() in rebuilt)
    return sorted({_iso_week_id(d) for d in days})


def _week_start(week_id: str) -> date:
    year_text, week_text = week_id.split("-W", 1)
    return date.fromisocalendar(int(year_text), int(week_text), 1)


def _iso_week_id(value: date) -> str:
    year, week, _ = value.isocalendar()
    return "%04d-W%02d" % (year, week)


def _parse_datetime(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def optional_offset(value):
    if isinstance(value, str) and re.fullmatch(r'Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9]', value):
        return value
    return None


def _sleep_metadata(metadata_json):
    try:
        metadata = json.loads(metadata_json or "{}")
    except json.JSONDecodeError:
        return {}
    return metadata if isinstance(metadata, dict) else {}


def _sleep_summary_date(local_date: str, metadata_json: str | dict) -> str:
    metadata = metadata_json if isinstance(metadata_json, dict) else _sleep_metadata(metadata_json)
    affected_dates = metadata.get("_mvp_affected_dates") or metadata.get("affected_dates")
    if isinstance(affected_dates, list) and affected_dates:
        dates = [item for item in affected_dates if isinstance(item, str)]
        if dates:
            return max(dates)
    return local_date


def _sleep_rows(db, member, start_date=None, end_date=None):
    """Fetch a member's sleep context before callers apply local date filters.

    A day on either side plus UTC offset slack keeps both adjacent nights in
    view. Use the live member/end index, including for sparse historical weeks.
    """
    bounds, args = [], [member]
    if start_date:
        bounds.append("end_time_utc>=?")
        args.append(shift_day(_parse_date(start_date), -2).isoformat())
    if end_date:
        bounds.append("end_time_utc<?")
        args.append(shift_day(_parse_date(end_date), 3).isoformat() + "~")
    return db.execute(
        "SELECT stage, start_time_utc, end_time_utc, local_date, metadata_json, id "
        "FROM health_sleep_segments WHERE member_id=? AND is_deleted=0" +
        "".join(" AND " + clause for clause in bounds), args,
    )


def attributed_sleep_rows(db, member, start_date=None, end_date=None):
    """Assign each segment to its session's wake day, including adjacent context."""
    return _attribute_sleep(_sleep_rows(db, member, start_date, end_date))


def changed_sleep_dates(db, member, dates, previous):
    """Compare the same window before and after the batch, including moved neighbors."""
    current = {row[-1]: row for row in _sleep_rows(db, member, min(dates), max(dates))}
    original = current.copy()
    for key, old in previous.items():
        if old is None:
            original.pop(key, None)
        else:
            original[key] = old
    before = {row["id"]: day for day, row in _attribute_sleep(original.values())}
    after = {row["id"]: day for day, row in _attribute_sleep(current.values())}
    return {day for key in before.keys() | after.keys()
            if key in previous or before.get(key) != after.get(key)
            for day in (before.get(key), after.get(key)) if day}


def _attribute_sleep(rows):
    segments = []
    wake_dates = {}
    for stage, start, end, stored, raw, identifier in rows:
        metadata = _sleep_metadata(raw)
        begin, finish = _parse_datetime(start), _parse_datetime(end)
        original = _sleep_summary_date(stored, metadata)
        offset = optional_offset(metadata.get("_mvp_end_timezone"))
        stamp = original
        if offset:
            zone = datetime.fromisoformat("2000-01-01T00:00:00" + offset).tzinfo
            stamp = finish.astimezone(zone).date().isoformat()
        if stage in TRUE_SLEEP_STAGES and begin < finish:
            wake_dates[finish] = max(stamp, wake_dates.get(finish, stamp))
        segments.append(dict(id=identifier, stage=stage, start_time_utc=begin, end_time_utc=finish,
                             timezone_offset=optional_offset(metadata.get("_mvp_timezone")), end_timezone_offset=offset,
                             original_date=original, end_date=stamp))

    spans = _merge_intervals((s["start_time_utc"], s["end_time_utc"]) for s in segments
                             if s["stage"] in TRUE_SLEEP_STAGES)
    sessions = [(group[0][0], group[-1][1]) for group in sleep_clusters(spans)]
    starts = [start for start, _ in sessions]
    for row in segments:
        begin, finish = row["start_time_utc"], row["end_time_utc"]
        # Awake/in-bed observations follow an overlapping session but never join two.
        index = bisect_left(starts, finish) - 1
        stamp = row["end_date"]
        if index >= 0 and begin < finish and begin < sessions[index][1] and row["stage"] != "unknown":
            stamp = wake_dates[sessions[index][1]]
        yield stamp, row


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


def _observed_days_and_quality(summaries, period_days):
    """Only observed days determine authorization. Gaps reduce coverage separately."""
    observed = [item for item in summaries if item["summary"]["metrics"]]
    missing = period_days - len(observed)
    partial = not observed
    reasons = [] if observed else ["no health data in period"]
    for item in observed:
        quality = item["data_quality"]
        partial = partial or bool(quality.get("partial_authorization"))
        for reason in quality.get("low_confidence_reasons", []):
            if reason not in reasons:
                reasons.append(reason)
    if missing > 0 and "missing days in period" not in reasons:
        reasons.append("missing days in period")
    return observed, {
        "authorization_status": "partial" if partial else "complete",
        "partial_authorization": partial,
        "low_confidence_reasons": reasons,
        "observed_days": len(observed),
        "missing_days": missing,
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
