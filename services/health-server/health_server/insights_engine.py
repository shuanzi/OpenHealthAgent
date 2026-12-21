"""Member-local wellness calculations over normalized facts, with no storage or I/O.

Date-indexed inputs use ISO local dates. Interval/sample rows use RFC 3339
timestamps with offsets (or aware datetimes); callers scope rows to one member.
Numeric observations may be scalars or {value, state} mappings.
"""

from __future__ import annotations

from collections.abc import Iterable, Mapping
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from itertools import groupby
from math import erfc, floor, isfinite, log1p, sqrt
from statistics import mean, median, quantiles
from typing import Any

Row = Mapping[str, Any]
DailyMetrics = Mapping[str, Row]
TRUE_SLEEP_STAGES = frozenset({"asleep", "core", "deep", "rem"})
SLEEP_WINDOW_MARGIN = timedelta(minutes=15)
VITAL_METRICS = (
    "night_hrv_ms", "resting_heart_rate_bpm", "respiratory_rate_bpm",
    "wrist_temperature_delta_c", "oxygen_saturation_pct",
)
# Each direction describes how an observation moves the relative baseline tier.
BASELINE_RULES = {
    "night_hrv_ms": (4.0, "higher"),
    "resting_heart_rate_bpm": (1.5, "lower"),
    "sleep_duration_h": (0.4, "higher"),
    "sleep_efficiency_pct": (3.0, "higher"),
    "respiratory_rate_bpm": (0.6, "lower"),
    "wrist_temperature_delta_c": (0.15, "center"),
    "oxygen_saturation_pct": (0.6, "higher"),
}
NON_CAUSAL = "基于个人历史观测的相关性对比，不代表严格因果关系。"
SLEEP_DEBT_DAILY_CREDIT_CAP_H = 1.5


def _date(value: date | str) -> date:
    return date.fromisoformat(value) if isinstance(value, str) else value


def shift_day(day: date, offset: int) -> date:
    """Clip a window endpoint to the representable calendar."""
    return date.fromordinal(max(1, min(date.max.toordinal(), day.toordinal() + offset)))


def prior_days(day: date, count: int) -> list[str]:
    """Return up to count days, excluding day even at the calendar boundary."""
    end = day.toordinal()
    return [date.fromordinal(i).isoformat() for i in range(max(1, end - count), end)]


def _time(value: datetime | str) -> datetime:
    stamp = datetime.fromisoformat(value) if isinstance(value, str) else value
    return stamp.astimezone(timezone.utc) if stamp.tzinfo is not None else stamp.replace(tzinfo=timezone.utc)


def _clamp(value: float, lower: float, upper: float) -> float:
    return max(lower, min(value, upper))


def _value(observation: Any) -> float | None:
    if isinstance(observation, Mapping):
        observation = None if observation.get("state") == "missing" else observation.get("value")
    if isinstance(observation, (int, float)) and not isinstance(observation, bool) and isfinite(observation):
        return float(observation)
    return None


def _days(start: date, end: date) -> list[str]:
    return [(start + timedelta(days=offset)).isoformat()
            for offset in range((end - start).days + 1)]


def _merge_intervals(intervals):
    merged = []
    for start, end in sorted(intervals):
        if start >= end:
            continue
        if merged and start <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], end))
        else:
            merged.append((start, end))
    return merged


def sleep_clusters(asleep):
    """Group sorted, disjoint actual sleep intervals without counting gaps."""
    clusters = []
    for start, end in asleep:
        if not clusters or start - clusters[-1][-1][1] > timedelta(minutes=90):
            clusters.append([])
        clusters[-1].append((start, end))
    return clusters


def _minutes(intervals) -> float:
    return sum((end - start).total_seconds() for start, end in intervals) / 60.0


def _clock_minute(stamp, offset):
    local = stamp.astimezone(offset)
    return (local.hour * 60 + local.minute + local.second / 60 - 720) % 1440


@dataclass(frozen=True)
class SleepNight:
    duration_h: float | None = None
    main_window: tuple[datetime, datetime] | None = None
    latest_end: datetime | None = None
    onset_clock_min: float | None = None
    wake_clock_min: float | None = None
    efficiency_pct: float | None = None
    efficiency_basis: str | None = None
    awake_count: int | None = None
    awake_min: float | None = None
    restorative_pct: float | None = None


def summarize_sleep_night(sleep_segments: Iterable[Row]) -> SleepNight:
    """Summarize one attributed date, retaining each endpoint's local offset."""
    by_stage = {}
    onset_offsets, wake_offsets = {}, {}
    for row in sleep_segments:
        if row.get("is_deleted") or row.get("stage") == "unknown":
            continue
        start = _time(row["start_time_utc"])
        end = _time(row["end_time_utc"])
        if end <= start:
            continue
        stage = row["stage"]
        by_stage.setdefault(stage, []).append((start, end))
        if stage in TRUE_SLEEP_STAGES:
            offset = row.get("timezone_offset") or "+00:00"
            onset_offsets.setdefault(start, set()).add(offset)
            wake_offsets.setdefault(end, set()).add(row.get("end_timezone_offset") or offset)

    asleep = _merge_intervals(span for stage in TRUE_SLEEP_STAGES for span in by_stage.get(stage, ()))
    latest_end = max((end for spans in by_stage.values() for _, end in spans), default=None)
    if not asleep:
        return SleepNight(latest_end=latest_end)

    clusters = sleep_clusters(asleep)
    main = max(clusters, key=_minutes)
    start, end = main[0][0], main[-1][1]
    asleep_minutes = _minutes(asleep)
    in_bed = _merge_intervals(by_stage.get("in_bed", ()))
    in_bed_minutes = _minutes(in_bed)
    efficiency_basis = "in_bed"
    if in_bed_minutes < asleep_minutes:
        in_bed_minutes = _minutes([(asleep[0][0], asleep[-1][1])])
        efficiency_basis = "main_sleep_span" if len(clusters) == 1 else "all_sleep_span"
    awake = _merge_intervals((max(a, start), min(b, end)) for a, b in by_stage.get("awake", ())
                             if a < end and b > start)
    restorative = _merge_intervals(span for stage in ("deep", "rem") for span in by_stage.get(stage, ()))

    def clock(stamp, offsets):
        try:
            offset = datetime.fromisoformat("2000-01-01T00:00:00" + min(offsets[stamp])).tzinfo
        except ValueError:
            offset = timezone.utc
        return _clock_minute(stamp, offset)

    return SleepNight(
        duration_h=asleep_minutes / 60,
        main_window=(start, end),
        latest_end=latest_end,
        onset_clock_min=clock(start, onset_offsets),
        wake_clock_min=clock(end, wake_offsets),
        efficiency_pct=100 * asleep_minutes / in_bed_minutes,
        efficiency_basis=efficiency_basis,
        awake_count=len(awake),
        awake_min=_minutes(awake),
        restorative_pct=100 * _minutes(restorative) / asleep_minutes
        if any(by_stage.get(stage) for stage in ("core", "deep", "rem")) else None,
    )


def night_sample_window(sleep: SleepNight) -> tuple[datetime, datetime] | None:
    if sleep.main_window is None:
        return None
    start, end = sleep.main_window
    lower = datetime.min.replace(tzinfo=start.tzinfo)
    upper = datetime.max.replace(tzinfo=end.tzinfo)
    return start - min(start - lower, SLEEP_WINDOW_MARGIN), end + min(upper - end, SLEEP_WINDOW_MARGIN)


def _window_values(samples: Iterable[Row], window, metric_type: str) -> list[float]:
    if window is None:
        return []
    start, end = window
    return sorted(
        value for row in samples
        if not row.get("is_deleted") and row.get("metric_type", metric_type) == metric_type
        if (value := _value(row.get("value"))) is not None
        if start <= _time(row["start_time_utc"]) <= end
    )


def compute_night_hrv(sleep: SleepNight | Iterable[Row], hrv_samples: Iterable[Row]) -> dict:
    """Use one attributed night's main-sleep window and that member's HRV samples."""
    if not isinstance(sleep, SleepNight):
        sleep = summarize_sleep_night(sleep)
    values = _window_values(hrv_samples, night_sample_window(sleep), "hrv_ms")
    count = len(values)
    value = median(values) if count else None
    confidence = "high" if count >= 4 else "normal" if count >= 2 else "low" if count else "none"
    return {
        "status": "ready" if count else "insufficient_data",
        "state": "missing" if value is None else "natural_zero" if value == 0 else "positive",
        "value": value,
        "unit": "ms",
        "sample_count": count,
        "confidence": confidence,
        "coverage": {"sample_count": count},
    }


def compute_robust_baseline(metric: str, local_date: date | str, observations: Mapping[str, Any]) -> dict:
    """Use inclusive linear quartiles and the 28 days before local_date."""
    day = _date(local_date)
    history = prior_days(day, 28)
    values = [value for key in history if (value := _value(observations.get(key))) is not None]
    sigma_floor, direction = BASELINE_RULES[metric]
    result = {
        "metric": metric, "status": "calibrating", "observed_days": len(values),
        "coverage": {"observed_days": len(values), "window_days": 28, "minimum_days": 7},
        "window": {"start_date": history[0] if history else None, "end_date": history[-1] if history else None},
        "p50": None, "p25": None, "p75": None, "iqr": None, "robust_sigma": None,
        "sigma_floor": sigma_floor, "direction": direction,
    }
    if len(values) >= 7:
        p25, p50, p75 = quantiles(values, n=4, method="inclusive")
        iqr = p75 - p25
        result.update(status="ready", p25=p25, p50=p50, p75=p75, iqr=iqr,
                      robust_sigma=max(iqr / 1.349, sigma_floor))
    return result


def classify_baseline_tier(z_score: float | None) -> str | None:
    if z_score is None:
        return None
    if z_score > 0.75:
        return "favorable"
    if z_score >= -1.0:
        return "typical"
    if z_score >= -1.75:
        return "slightly_off"
    return "notably_off"


def evaluate_baseline_observation(observation: Any, baseline: Row) -> dict:
    value = _value(observation)
    z_score = None
    if value is not None and baseline.get("status") == "ready":
        z_score = (value - baseline["p50"]) / baseline["robust_sigma"]
        if baseline["direction"] == "lower":
            z_score = -z_score
        elif baseline["direction"] == "center":
            z_score = -abs(z_score)
        z_score = _clamp(z_score, -2.5, 2.0)
    return {
        "value": value, "z_score": z_score, "baseline_tier": classify_baseline_tier(z_score),
        "baseline_status": baseline["status"], "baseline_observed_days": baseline["observed_days"],
        "baseline_p25": baseline["p25"], "baseline_p50": baseline["p50"],
        "baseline_p75": baseline["p75"], "robust_sigma": baseline["robust_sigma"],
        "baseline_delta": value - baseline["p50"] if z_score is not None else None,
    }


def evaluate_vitals_cluster(tiers: Mapping[str, str | None],
                            previous_tiers: Mapping[str, str | None] | None = None) -> dict:
    """previous_tiers refers to the immediately preceding local date."""
    previous_tiers = previous_tiers or {}
    off = [metric for metric in VITAL_METRICS if tiers.get(metric) in ("slightly_off", "notably_off")]
    persistent = [metric for metric in VITAL_METRICS[:2]
                  if tiers.get(metric) == previous_tiers.get(metric) == "notably_off"]
    two_with_notable = len(off) >= 2 and any(tiers[metric] == "notably_off" for metric in off)
    status = "normal"
    penalty = 0.0
    if two_with_notable or persistent:
        status, penalty = "notable_cluster", 2.5
    elif len(off) >= 2:
        status, penalty = "moderate_cluster", 1.5
    observed = sum(tiers.get(metric) is not None for metric in VITAL_METRICS)
    return {
        "status": "ready" if observed >= 2 or persistent else "insufficient_data",
        "coverage": {"vitals_ready": observed, "vitals_total": len(VITAL_METRICS)},
        "vitals_cluster_status": status, "cluster_penalty": penalty,
        "off_metrics": off, "persistent_metrics": persistent,
        "message": (
            "夜间体征较个人基线出现协同或持续偏离。今天可以放缓节奏，留意体感。如持续不适，可咨询线下专业人员。"
            if penalty else None
        ),
    }


def compute_daily_readiness(
    local_date: date | str, observations: Row, baselines: Mapping[str, Row], *,
    sleep_debt_7d_h: float | None = None, vitals_cluster: Row | None = None,
    hide_scores_mode: bool = False,
) -> dict:
    """Combine one day's observations and baselines. HRV accepts its full result mapping."""
    evaluations = {
        metric: evaluate_baseline_observation(
            observations.get(metric), baseline,
        )
        for metric, baseline in baselines.items() if metric in BASELINE_RULES
    }

    def factor(metric, key, label, unit, weight):
        evaluation = evaluations.get(metric)
        if evaluation is None:
            empty_baseline = compute_robust_baseline(metric, local_date, {})
            evaluation = evaluate_baseline_observation(observations.get(metric), empty_baseline)
        return dict(evaluation, factor_key=key, display_name=label, unit=unit,
                    base_weight=weight, effective_weight=0.0)

    hrv = observations.get("night_hrv_ms")
    confidence = hrv.get("confidence") if isinstance(hrv, Mapping) else None
    hrv_factor = factor("night_hrv_ms", "night_hrv", "夜间 HRV", "ms", 0.2 if confidence == "low" else 0.4)
    hrv_factor.update(confidence=confidence, sample_count=hrv.get("sample_count") if isinstance(hrv, Mapping) else None)
    resting = factor("resting_heart_rate_bpm", "resting_hr", "静息心率", "bpm", 0.3)
    sleep = factor("sleep_duration_h", "sleep", "睡眠表现", "h", 0.3)
    efficiency = factor("sleep_efficiency_pct", "sleep_efficiency", "睡眠效率", "%", 0.3)
    duration_z, efficiency_z = sleep["z_score"], efficiency["z_score"]
    if duration_z is not None and efficiency_z is not None:
        sleep["z_score"] = 0.7 * duration_z + 0.3 * efficiency_z
        sleep["baseline_tier"] = classify_baseline_tier(sleep["z_score"])
    sleep.update(efficiency_pct=efficiency["value"], duration_z_score=duration_z,
                 efficiency_z_score=efficiency_z, efficiency_baseline=efficiency)
    factors = [hrv_factor, resting, sleep]
    available = [item for item in factors if item["z_score"] is not None]
    total_weight = sum(item["base_weight"] for item in available)
    for item in available:
        item["effective_weight"] = item["base_weight"] / total_weight

    cluster = vitals_cluster or {}
    debt_buffer = _clamp(((sleep_debt_7d_h or 0.0) - 3.0) * 0.25, 0.0, 1.0)
    cluster_penalty = _clamp(cluster.get("cluster_penalty", 0.0), 0.0, 3.0)
    derived = [
        {"insight_key": "baseline_deviation", "factor_key": item["factor_key"],
         "tier": item["baseline_tier"], "message": item["display_name"] + "较个人基线偏离。"}
        for item in available if item["baseline_tier"] in ("slightly_off", "notably_off")
    ]
    if debt_buffer:
        derived.append({"insight_key": "sleep_debt", "value": sleep_debt_7d_h,
                        "message": "近期有累计睡眠债，今晚可以优先安排充足睡眠。"})
    if cluster_penalty:
        derived.append({"insight_key": "physiologic_strain_cluster",
                        "tier": cluster.get("vitals_cluster_status"),
                        "metric_types": cluster.get("off_metrics", []),
                        "message": cluster.get("message")})

    score = raw = overall = tier = None
    observed = [item for item in factors if item["value"] is not None]
    if len(available) >= 2:
        status = "ready"
        z_score = sum(item["z_score"] * item["effective_weight"] for item in available)
        overall = classify_baseline_tier(z_score)
        raw = _clamp(6.5 + 1.8 * z_score - debt_buffer - cluster_penalty, 0.0, 10.0)
        score = floor(raw + 0.5)
        if score >= 8:
            tier, label = "primed", "状态充沛"
        elif score >= 5:
            tier, label = "steady", "状态平稳"
        elif score >= 3:
            tier, label = "pace_down", "放缓节奏"
        else:
            tier, label = "prioritize_rest", "优先休整"
    elif len(observed) >= 2:
        status = "calibrating"
        second_most_days = sorted((item["baseline_observed_days"] for item in observed), reverse=True)[1]
        label = f"基线校准中（夜间指标已收集 {second_most_days}/7 天）"
    else:
        status = "insufficient_data"
        label = "昨夜数据不足，暂不生成参考值"
    return {
        "local_date": _date(local_date).isoformat(), "status": status,
        "hide_scores_mode": bool(hide_scores_mode), "readiness_score": score, "readiness_raw": raw,
        "action_tier": tier, "action_label": label, "overall_baseline_tier": overall,
        "baseline_window_days": 28,
        "coverage": {"core_factors_ready": len(available), "core_factors_observed": len(observed),
                     "core_factors_total": 3, "min_required_factors": 2},
        "adjustments": {"debt_buffer": debt_buffer, "sleep_debt_7d_h": sleep_debt_7d_h,
                        "cluster_penalty": cluster_penalty,
                        "vitals_cluster_status": cluster.get("vitals_cluster_status", "normal")},
        "factors": factors, "derived_insights": derived,
    }


def _clock_consistency(nights):
    pairs = [(night.onset_clock_min, night.wake_clock_min) for night in nights
             if night.onset_clock_min is not None and night.wake_clock_min is not None]
    if len(pairs) < 5:
        return None, None, None
    onset, wake = zip(*pairs)

    def mad(values, center):
        return mean(abs(value - center) for value in values)

    onset_median, wake_median = median(onset), median(wake)
    return mad(onset, onset_median), mad(wake, wake_median), wake_median


def _hhmm(clock):
    minutes = round(clock + 720) % 1440
    return f"{minutes // 60:02d}:{minutes % 60:02d}"


def compute_sleep_dimensions(
    local_date: date | str, sleep_by_date: Mapping[str, SleepNight], *,
    sleep_target_min: float | None = None,
) -> dict:
    """Apply local-date windows to precomputed nights from summarize_sleep_night."""
    day = _date(local_date)
    today = sleep_by_date.get(day.isoformat(), SleepNight())
    previous = [sleep_by_date[key] for key in prior_days(day, 28)
                if key in sleep_by_date and sleep_by_date[key].duration_h is not None]
    if sleep_target_min is not None and sleep_target_min > 0:
        target_h, target_basis = sleep_target_min / 60, "member_preference"
    elif previous:
        target_h, target_basis = _clamp(median(night.duration_h for night in previous), 6.5, 9.0), "personal_median"
    else:
        target_h, target_basis = 7.5, "default"

    week = [sleep_by_date[key].duration_h for key in _days(shift_day(day, -6), day)
            if key in sleep_by_date and sleep_by_date[key].duration_h is not None]
    debt = 0.0 if week else None
    for duration in week:
        debt = max(0.0, debt + max(-SLEEP_DEBT_DAILY_CREDIT_CAP_H, target_h - duration))
    recent = [sleep_by_date[key] for key in _days(shift_day(day, -13), day)
              if key in sleep_by_date and sleep_by_date[key].main_window is not None]
    onset_mad, wake_mad, wake_center = _clock_consistency(recent)
    consistency_mad = (onset_mad + wake_mad) / 2 if wake_center is not None else None
    tier = None
    bedtime = None
    if consistency_mad is not None:
        tier = "regular" if consistency_mad <= 30 else "mild_drift" if consistency_mad <= 60 else "variable"
        advance_min = min((debt or 0) * 0.25, 0.75) * 60
        center = wake_center - target_h * 60 - advance_min
        bedtime = {"start_local": _hhmm(center - 15), "end_local": _hhmm(center + 15),
                   "advance_min": advance_min}
    restorative_history = [night.restorative_pct for night in previous if night.restorative_pct is not None]
    restorative_baseline = median(restorative_history) if len(restorative_history) >= 7 else None
    duration = today.duration_h
    return {
        "status": "ready" if duration is not None else "insufficient_data",
        "coverage": {"observed_nights_7d": len(week), "observed_nights_14d": len(recent),
                     "restorative_observed_nights_28d": len(restorative_history)},
        "duration_adequacy": {"sleep_duration_h": duration, "target_h": target_h, "target_basis": target_basis,
                             "fraction_of_target": duration / target_h if duration is not None else None},
        "sleep_debt_7d_h": debt, "missing_sleep_nights_7d": 7 - len(week),
        "sleep_debt_tier": (None if debt is None else "none" if debt == 0 else "mild" if debt <= 3 else "elevated"),
        "sleep_debt_daily_credit_cap_h": SLEEP_DEBT_DAILY_CREDIT_CAP_H,
        "consistency_status": "ready" if tier is not None else "calibrating",
        "consistency_14d_mad_min": consistency_mad, "consistency_tier": tier,
        "onset_mad_min": onset_mad, "wake_mad_min": wake_mad,
        "efficiency_pct": today.efficiency_pct, "efficiency_basis": today.efficiency_basis,
        "efficiency_tier": (None if today.efficiency_pct is None else "high" if today.efficiency_pct >= 90
                            else "typical" if today.efficiency_pct >= 85 else "low"),
        "fragmentation_awake_count": today.awake_count, "fragmentation_awake_min": today.awake_min,
        "restorative_pct": today.restorative_pct, "restorative_baseline_pct": restorative_baseline,
        "restorative_delta_pct": (today.restorative_pct - restorative_baseline
                                  if today.restorative_pct is not None and restorative_baseline is not None else None),
        "suggested_bedtime_window": bedtime,
    }


# A 90-180 day baseline ends before the recent velocity window.
# The floors constrain relative changes when a metric has a small historical mean.
LONGEVITY_DIMENSIONS = (
    ("sleep_rhythm", "睡眠节律", (("sleep_duration_h", 7.5, 1), ("sleep_consistency_mad_min", 30.0, -1)), 0.20),
    ("daily_activity", "日常活动", (("steps", 1000.0, 1), ("stand_hours", 1.0, 1)), 0.15),
    ("aerobic_fitness", "有氧心肺", (("vo2_max_ml_kg_min", 20.0, 1), ("exercise_minutes", 10.0, 1)), 0.20),
    ("strength_maintenance", "力量维持", (("strength_minutes", 10.0, 1),), 0.15),
    ("resting_cardiovascular", "静息心血管",
     (("resting_heart_rate_bpm", 40.0, -1), ("night_hrv_ms", 20.0, 1)), 0.20),
    ("body_composition", "身体成分", (("lean_mass_kg", 35.0, 1),), 0.10),
)
MOBILITY_DIMENSION = (
    "mobility", "行动机能", (("walking_steadiness_pct", 50.0, 1), ("walking_speed_mps", 0.5, 1)), 0.0,
)
STRENGTH_TYPES = frozenset({
    "traditional_strength_training", "functional_strength_training", "core_training",
    "strength_training", "resistance_training",
})
VELOCITY_LABELS = {
    "accelerating": "加速改善", "improving": "稳步向好", "steady": "保持平稳",
    "softening": "轻度回落", "declining": "明显滑坡",
}
VELOCITY_THRESHOLDS = {"accelerating": 0.20, "improving": 0.05, "steady": -0.05, "softening": -0.20}


def _timed_observations(daily_metrics, dates, metric):
    return [(day, value) for day in dates if (value := _value(daily_metrics.get(day, {}).get(metric))) is not None]


def _slope_per_30d(series):
    if len(series) < 2:
        return None
    start = _date(series[0][0])
    offsets = [(_date(day) - start).days for day, _ in series]
    values = [value for _, value in series]
    average_x, average_y = mean(offsets), mean(values)
    denominator = sum((x - average_x) ** 2 for x in offsets)
    return 30 * sum((x - average_x) * (y - average_y) for x, y in zip(offsets, values)) / denominator


def _period_clock_mad(nights):
    onset_mad, wake_mad, _ = _clock_consistency(nights)
    return (onset_mad + wake_mad) / 2 if onset_mad is not None else None


def compute_longevity_summary(
    local_date: date | str, daily_metrics: DailyMetrics, *,
    sleep_by_date: Mapping[str, SleepNight] | None = None,
    workouts_by_date: Mapping[str, Iterable[Row]] | None = None,
    slow_window_days: int = 90, elder_mobility_enabled: bool = False,
    health_age_opt_in: bool = False, age_years: float | None = None,
    sleep_target_min: float | None = None, step_target: float | None = None,
) -> dict:
    """Compare a 30-day window with the preceding 90–180 days.

    Optional sleep nights supply clock timing. Workout rows use workout_type and
    duration_sec, and an explicit empty workout list represents a known rest day.
    Daily aerobic_zone_minutes means covered Zone 2–5 minutes. For steps, a
    caller-supplied step_target enables target-day counts.
    """
    day = _date(local_date)
    if not 90 <= slow_window_days <= 180:
        raise ValueError("slow_window_days must be between 90 and 180")
    recent_start = day - timedelta(days=29)
    slow_start = recent_start - timedelta(days=slow_window_days)
    slow_dates = _days(slow_start, recent_start - timedelta(days=1))
    recent_dates = _days(recent_start, day)
    sleep_by_date = sleep_by_date or {}
    workouts_by_date = workouts_by_date or {}
    normalized = {}
    for key in slow_dates + recent_dates:
        metrics = dict(daily_metrics.get(key, {}))
        night = sleep_by_date.get(key)
        if night is not None and night.duration_h is not None:
            metrics["sleep_duration_h"] = night.duration_h
        mass, fat = _value(metrics.get("body_mass_kg")), _value(metrics.get("body_fat_percentage"))
        if mass is not None and fat is not None and 0 <= fat <= 100:
            metrics["lean_mass_kg"] = mass * (1 - fat / 100)
        if key in workouts_by_date:
            minutes = 0.0
            unknown = False
            for row in workouts_by_date[key]:
                if row.get("is_deleted") or row.get("workout_type") not in STRENGTH_TYPES:
                    continue
                seconds = _value(row.get("duration_sec"))
                if seconds is not None and seconds >= 0:
                    minutes += seconds / 60
                else:
                    unknown = True
            if not unknown:
                metrics["strength_minutes"] = minutes
        normalized[key] = metrics

    # Compare one measurement method across both windows.
    use_zones = all(_timed_observations(normalized, dates, "aerobic_zone_minutes")
                    for dates in (slow_dates, recent_dates))
    aerobic_metric = "aerobic_zone_minutes" if use_zones else "exercise_minutes"
    slow_mad = _period_clock_mad([sleep_by_date[key] for key in slow_dates if key in sleep_by_date])
    recent_mad = _period_clock_mad([sleep_by_date[key] for key in recent_dates if key in sleep_by_date])
    comparable_slow_days = set()
    dimensions = []
    age_dimensions = []
    specs = LONGEVITY_DIMENSIONS + ((MOBILITY_DIMENSION,) if elder_mobility_enabled else ())
    for dimension_key, label, factors, age_weight in specs:
        if dimension_key == "aerobic_fitness":
            factors = (factors[0], (aerobic_metric, 10.0, 1))
        if dimension_key == "body_composition":
            lean_available = all(_timed_observations(normalized, dates, "lean_mass_kg")
                                 for dates in (slow_dates, recent_dates))
            mass_available = any(_timed_observations(normalized, dates, "body_mass_kg")
                                 for dates in (slow_dates, recent_dates))
            if not lean_available and mass_available:
                factors = (("body_mass_kg", 35.0, 0),)

        details = []
        scores = []
        slow_observed, recent_observed = set(), set()
        contributing_slow_days = set()
        dimension_slow_dates = slow_dates[-90:] if dimension_key == "mobility" else slow_dates
        for metric, change_floor, direction in factors:
            if metric == "sleep_consistency_mad_min":
                slow_series = [(key, slow_mad) for key in slow_dates
                               if slow_mad is not None and key in sleep_by_date
                               and sleep_by_date[key].main_window is not None]
                recent_series = [(key, recent_mad) for key in recent_dates
                                 if recent_mad is not None and key in sleep_by_date
                                 and sleep_by_date[key].main_window is not None]
            else:
                slow_series = _timed_observations(normalized, dimension_slow_dates, metric)
                recent_series = _timed_observations(normalized, recent_dates, metric)
            slow_observed.update(key for key, _ in slow_series)
            recent_observed.update(key for key, _ in recent_series)
            aggregate = median if dimension_key == "resting_cardiovascular" else mean
            slow = aggregate(value for _, value in slow_series) if slow_series else None
            recent = aggregate(value for _, value in recent_series) if recent_series else None
            minimum = 14 if dimension_key == "sleep_rhythm" else 1
            comparable = min(len(slow_series), len(recent_series)) >= minimum
            if comparable and direction:
                slow_reference, recent_reference = slow, recent
                if metric == "sleep_duration_h":
                    target_h = sleep_target_min / 60 if sleep_target_min and sleep_target_min > 0 else 7.5
                    slow_reference, recent_reference = min(slow, target_h), min(recent, target_h)
                score = direction * (recent_reference - slow_reference) / max(abs(slow_reference), change_floor)
                scores.append(_clamp(score, -1.0, 1.0))
                contributing_slow_days.update(key for key, _ in slow_series)

            detail = {"metric": metric, "slow": slow, "recent": recent,
                      "delta": recent - slow if slow is not None and recent is not None else None,
                      "relative_change_floor": change_floor, "direction": direction,
                      "slow_observed_days": len(slow_series), "recent_observed_days": len(recent_series)}
            if metric in ("strength_minutes", aerobic_metric):
                detail["slow_weekly_minutes"] = sum(value for _, value in slow_series) * 7 / slow_window_days if slow_series else None
                detail["recent_weekly_minutes"] = sum(value for _, value in recent_series) * 7 / 30 if recent_series else None
                if comparable:
                    # Minutes per calendar week reflect training frequency as well as session length.
                    slow_week, recent_week = detail["slow_weekly_minutes"], detail["recent_weekly_minutes"]
                    scores[-1] = _clamp((recent_week - slow_week) / max(slow_week, change_floor * 7), -1.0, 1.0)
            if metric == "vo2_max_ml_kg_min":
                detail["recent_slope_per_30d"] = _slope_per_30d(recent_series)
                detail["slow_slope_per_30d"] = _slope_per_30d(slow_series)
                if comparable and detail["recent_slope_per_30d"] is not None and detail["slow_slope_per_30d"] is not None:
                    slope_change = (detail["recent_slope_per_30d"] - detail["slow_slope_per_30d"]) / max(abs(slow), change_floor)
                    scores[-1] = _clamp((scores[-1] + slope_change) / 2, -1, 1)
            if metric == "steps":
                detail.update(step_target=step_target, slow_target_days=None, recent_target_days=None)
                if step_target is not None:
                    detail.update(slow_target_days=sum(value >= step_target for _, value in slow_series),
                                  recent_target_days=sum(value >= step_target for _, value in recent_series))
            detail["scored_relative_change"] = scores[-1] if comparable and direction else None
            details.append(detail)

        if dimension_key == "mobility" and not (slow_observed or recent_observed):
            continue
        trend = mean(scores) if scores else None
        mode = "weight_only" if dimension_key == "body_composition" and factors[0][0] == "body_mass_kg" else None
        if trend is None:
            has_observations = bool(slow_observed or recent_observed)
            status = "ready" if mode and slow_observed and recent_observed else "calibrating" if has_observations else "missing"
            velocity = None
            level = "仅观察体重变化" if status == "ready" else "数据积累中"
        else:
            status = "ready"
            velocity = next((tier for tier, lower in VELOCITY_THRESHOLDS.items() if trend >= lower), "declining")
            if velocity in ("accelerating", "improving"):
                level = "稳步提升"
            elif velocity == "steady":
                level = "保持良好"
            else:
                level = "有提升空间"
            if age_weight:
                comparable_slow_days.update(contributing_slow_days)
                age_dimensions.append((dimension_key, age_weight, trend))

        item = {"dimension_key": dimension_key, "display_name": label, "status": status,
                "level_label": level, "level_tier": {"稳步提升": "improving", "保持良好": "maintaining",
                "有提升空间": "needs_attention", "仅观察体重变化": "weight_only", "数据积累中": "calibrating"}[level],
                "velocity": velocity,
                "velocity_label": VELOCITY_LABELS.get(velocity), "relative_change": trend,
                "coverage": {"slow_observed_days": len(slow_observed),
                             "slow_window_days": len(dimension_slow_dates),
                             "recent_observed_days": len(recent_observed),
                             "partial": any(not factor["slow_observed_days"] or not factor["recent_observed_days"]
                                            for factor in details)},
                "factors": details}
        if dimension_key == "strength_maintenance":
            item.update(note="基于时长汇总，不含负重强度。", reference_weekly_minutes=[60, 90])
        if dimension_key == "aerobic_fitness":
            item["aerobic_minutes_basis"] = "zones_2_to_5" if use_zones else "exercise_minutes_estimate"
        if mode:
            item["composition_basis"] = mode
        dimensions.append(item)

    scored = [item for item in dimensions if item["relative_change"] is not None]
    ranked = sorted(scored, key=lambda item: item["relative_change"], reverse=True)
    pillars = [item["dimension_key"] for item in ranked if item["relative_change"] > 0][:2]
    levers = [item["dimension_key"] for item in reversed(ranked) if item["relative_change"] < 0][:2]
    health_age = {"enabled": bool(health_age_opt_in), "status": "locked"}
    if not health_age_opt_in:
        health_age.update(status="disabled", locked_reason="opt_in_required")
    elif _value(age_years) is None or age_years <= 0:
        health_age["locked_reason"] = "age_required"
    elif len(comparable_slow_days) < 60:
        health_age["locked_reason"] = "insufficient_slow_baseline"
    elif len(age_dimensions) < 4:
        health_age["locked_reason"] = "insufficient_dimensions"
    else:
        total_weight = sum(weight for _, weight, _ in age_dimensions)
        # This is a bounded heuristic referenced to the member's own trajectory.
        # One factor at +/-100% relative change contributes up to five years before weighting.
        age_factors = [
            {"dimension_key": key, "base_weight": weight, "effective_weight": weight / total_weight,
             "relative_change": trend, "offset_years": -5 * trend * weight / total_weight}
            for key, weight, trend in age_dimensions
        ]
        offset = sum(factor["offset_years"] for factor in age_factors)
        health_age.update(status="ready", locked_reason=None, offset_years=offset, age_years=age_years,
                          factors=age_factors, disclaimer="白盒生活方式参考偏移，非医学或生物年龄临床检测。")
    return {
        "status": "ready" if scored else "calibrating" if any(
            item["status"] == "calibrating" for item in dimensions
        ) else "insufficient_data",
        "local_date": day.isoformat(), "dimensions": dimensions,
        "slow_window": {"start_date": slow_dates[0], "end_date": slow_dates[-1], "days": slow_window_days},
        "recent_window": {"start_date": recent_dates[0], "end_date": recent_dates[-1], "days": 30},
        "coverage": {"slow_observed_days": len(comparable_slow_days), "dimensions_ready": len(scored)},
        "velocity_thresholds": dict(VELOCITY_THRESHOLDS),
        "positive_pillars": pillars, "improvement_levers": levers, "health_age": health_age,
    }


def _mann_whitney(yes, no):
    ranked = sorted([(value, True) for value in yes] + [(value, False) for value in no])
    n_yes, n_no = len(yes), len(no)
    total = n_yes + n_no
    rank_sum = tie_adjustment = 0.0
    rank = 1
    for _, group in groupby(ranked, key=lambda row: row[0]):
        tied = list(group)
        count = len(tied)
        rank_sum += sum(is_yes for _, is_yes in tied) * (rank + (count - 1) / 2)
        tie_adjustment += count**3 - count
        rank += count
    u_yes = rank_sum - n_yes * (n_yes + 1) / 2
    variance = n_yes * n_no / 12 * (total + 1 - tie_adjustment / (total * (total - 1)))
    deviation = u_yes - n_yes * n_no / 2
    z_score = max(0.0, abs(deviation) - 0.5) / sqrt(variance) if variance > 0 else 0.0
    return u_yes, erfc(z_score / sqrt(2)), deviation


def compute_experiment_impacts(
    local_date: date | str, behavior_logs: Iterable[Row], daily_metrics: DailyMetrics, *,
    target_metric: str, tag_key: str | None = None,
) -> dict:
    """Compare yes/no logs from D-90 through D-1 to their D+1 observations."""
    day = _date(local_date)
    start, end = day - timedelta(days=90), day - timedelta(days=1)
    groups = {True: [], False: []}
    logged = {}
    # The warehouse enforces unique member/date/tag keys. Ignore ambiguous days
    # when the caller supplies logs for several tags without selecting one.
    for row in behavior_logs:
        if tag_key is not None and row.get("tag_key") != tag_key:
            continue
        logged_day = _date(row["local_date"])
        if start <= logged_day <= end and row.get("occurred") in (0, 1):
            logged.setdefault(logged_day, set()).add((row.get("tag_key"), bool(row["occurred"])))
    for logged_day, entries in logged.items():
        if len(entries) != 1:
            continue
        _, occurred = next(iter(entries))
        next_day = (logged_day + timedelta(days=1)).isoformat()
        value = _value(daily_metrics.get(next_day, {}).get(target_metric))
        if value is not None:
            groups[occurred].append(value)

    yes, no = groups[True], groups[False]
    result = {
        "status": "insufficient_samples", "target_metric": target_metric, "tag_key": tag_key,
        "window": {"start_date": start.isoformat(), "end_date": end.isoformat()},
        "yes_count": len(yes), "no_count": len(no),
        "coverage": {"paired_days": len(yes) + len(no), "minimum_per_group": 5},
        "difference": None, "median_diff": None, "p_value": None, "mann_whitney_u": None,
        "association_direction": None,
        "disclaimer": NON_CAUSAL,
    }
    if min(len(yes), len(no)) < 5:
        return result
    u_yes, p_value, direction = _mann_whitney(yes, no)
    difference = median(y - n for y in yes for n in no)
    notable = p_value < 0.05 and difference * direction > 0
    result.update(status="notable_association" if notable else "no_clear_pattern",
                  difference=difference, median_diff=difference, p_value=p_value, mann_whitney_u=u_yes,
                  association_direction="higher" if difference > 0 else "lower" if difference < 0 else "neutral",
                  method={"test": "mann_whitney_u_two_sided", "effect": "hodges_lehmann",
                          "continuity_correction": 0.5, "tie_correction": True})
    return result


def compute_workout_hr_zones(
    start_time_utc: datetime | str, end_time_utc: datetime | str, heart_rate_samples: Iterable[Row], *,
    max_hr_override: float | None = None, age_years: float | None = None,
    workout_effort_score: float | None = None,
) -> dict:
    """Weight each measured interval by its starting sample, up to 120 seconds."""
    max_hr = _value(max_hr_override)
    age = _value(age_years)
    estimated = False
    if max_hr is None or max_hr <= 0:
        max_hr = 208 - 0.7 * age if age is not None and age > 0 else None
        estimated = max_hr is not None and max_hr > 0
    result = {
        "status": "insufficient_data", "hr_max": max_hr if max_hr and max_hr > 0 else None,
        "estimated_hr_max": estimated, "hr_zones_minutes": None, "training_load": None,
        "trimp": None, "workout_effort_score": _value(workout_effort_score),
        "coverage": {"sample_count": 0, "covered_minutes": 0.0},
    }
    if result["hr_max"] is None:
        result["reason"] = "hr_max_or_age_required"
        return result

    start, end = _time(start_time_utc), _time(end_time_utc)
    samples = {}
    for row in heart_rate_samples:
        value = _value(row.get("value"))
        if row.get("is_deleted") or row.get("metric_type", "heart_rate_bpm") != "heart_rate_bpm" or value is None or value <= 0:
            continue
        stamp = _time(row["start_time_utc"])
        if start <= stamp <= end:
            samples.setdefault(stamp, []).append(value)
    points = sorted((stamp, median(values)) for stamp, values in samples.items())
    result["coverage"]["sample_count"] = len(points)
    if len(points) < 2:
        result["reason"] = "insufficient_heart_rate_intervals"
        return result

    zones = [0.0] * 5
    covered = 0.0
    for (stamp, value), (next_stamp, _) in zip(points, points[1:]):
        minutes = min((next_stamp - stamp).total_seconds(), 120) / 60
        covered += minutes
        percent = 100 * value / max_hr
        if percent >= 50:
            # A measured value can exceed the estimated maximum. Keep it in zone 5.
            zones[min(int((percent - 50) // 10), 4)] += minutes
    trimp = sum(zone * minutes for zone, minutes in enumerate(zones, start=1))
    # Logarithmic compression that increases smoothly from 0 towards 21.
    scaled = log1p(trimp / 20)
    load = 21.0 * scaled / (1 + scaled)
    result.update(status="ready", reason=None, trimp=trimp, training_load=load,
                  hr_zones_minutes={f"zone_{zone}": minutes for zone, minutes in enumerate(zones, start=1)},
                  load_method={"zone_weights": [1, 2, 3, 4, 5], "max_gap_seconds": 120,
                               "trimp_log_scale": 20, "training_load_ceiling": 21})
    result["coverage"]["covered_minutes"] = covered
    return result


def compute_acwr_7d_28d(local_date: date | str, daily_loads: Mapping[str, Any]) -> dict:
    """Sum session loads per local day before calling. Prior three weeks need activity."""
    day = _date(local_date)
    dates = _days(day - timedelta(days=27), day)
    loads = [_value(daily_loads.get(key)) for key in dates]
    valid = [load if load is not None and load >= 0 else None for load in loads]
    active = [sum(load is not None and load > 0 for load in valid[i:i + 7]) for i in range(0, 28, 7)]
    coverage = {"observed_days": sum(load is not None for load in valid),
                "active_days": sum(active), "active_weeks": sum(count > 0 for count in active),
                "prior_active_weeks": sum(count > 0 for count in active[:3]),
                "minimum_prior_active_weeks": 3}
    recent = sum(load or 0.0 for load in valid[-7:])
    long = sum(load or 0.0 for load in valid)
    result = {"status": "calibrating", "coverage": coverage, "acwr": None, "band": None,
              "load_7d": recent if any(load is not None for load in valid[-7:]) else None,
              "load_28d": long if coverage["observed_days"] else None}
    # Allow a measured zero-load week to show reduced load. Leave a wholly
    # unobserved recent week in calibration to avoid labeling missing wear as rest.
    if all(active[:3]) and result["load_7d"] is not None:
        ratio = recent / (long / 4)
        band = "reduced" if ratio < 0.8 else "in_range" if ratio <= 1.3 else "elevated"
        result.update(status="ready", acwr=ratio, band=band)
    return result


_HIDDEN_INSIGHT_FIELDS = frozenset({
    "readiness_score", "readiness_raw", "debt_buffer", "cluster_penalty",
    "z_score", "effective_weight", "base_weight", "duration_z_score", "efficiency_z_score",
    "baseline_p25", "baseline_p50", "baseline_p75", "baseline_delta", "robust_sigma",
    "p25", "p50", "p75", "iqr", "sigma_floor",
    "efficiency_pct", "sleep_debt_7d_h", "restorative_pct", "restorative_baseline_pct", "restorative_delta_pct",
    "fraction_of_target", "advance_min", "consistency_14d_mad_min", "onset_mad_min", "wake_mad_min",
    "relative_change", "scored_relative_change", "relative_change_floor", "health_age",
    "recent_slope_per_30d", "slow_slope_per_30d",
    "acwr", "load_7d", "load_28d", "training_load", "training_load_method", "workout_effort_score",
    "difference", "median_diff", "p_value", "mann_whitney_u",
    "adherence_ratio",
})
_EFFORT_VALUE_FIELDS = frozenset({
    "value", "raw_value", "normalized_value", "min_value", "max_value", "latest_value", "mean", "delta",
})
_LONGEVITY_COMPARISON_FIELDS = frozenset({"delta", "slow", "recent", "slow_weekly_minutes", "recent_weekly_minutes"})


def apply_hide_scores_projection(response: dict, hide_scores_mode: bool) -> dict:
    """Project the assembled wire response without changing any calculation or stored record."""
    if not hide_scores_mode:
        return response

    def project(value, inherited=frozenset()):
        if isinstance(value, list):
            return [project(item, inherited) for item in value]
        if not isinstance(value, dict):
            return value
        if "record_key" in value and "summary_markdown" in value:
            # Unstructured historical prose and payloads can contain any of
            # the hidden scores. Use a placeholder while the preference is on.
            result = dict(value, title="归档记录", summary_markdown="隐藏分数模式下暂不展示归档正文。")
            if "payload_json" in value:
                result["payload_json"] = {}
            return result
        if value.get("metric_type") == "workout_effort_score":
            inherited = inherited | _EFFORT_VALUE_FIELDS
        hidden = _HIDDEN_INSIGHT_FIELDS | inherited
        if value.get("factor_key") == "sleep_efficiency" or value.get("insight_key") == "sleep_debt":
            hidden = hidden | {"value"}
        result = {}
        for key, child in value.items():
            if key in hidden:
                result[key] = None
            elif key == "baseline_4w" and isinstance(child, dict):
                result[key] = {**project(child, inherited), "status": "hidden", "value": None}
            elif key == "slow_drift" and isinstance(child, dict):
                drift = project(child, inherited)
                drift["method"] = None
                for item in drift.get("metrics", {}).values():
                    for field in ("early_median", "late_median", "delta", "scale"):
                        item[field] = None
                result[key] = drift
            elif key == "factors" and "dimension_key" in value:
                # Retaining both comparison values would expose the change.
                result[key] = project(child, _LONGEVITY_COMPARISON_FIELDS)
            else:
                result[key] = project(child, inherited)
        return result

    return project(response)
