"""Read-only weekly review facts and shared, member-local calculations.

The desktop reads 84 days; the Agent adds 120-day observations to the same
weekly core. Nothing here rebuilds summaries or persists a derived result.
"""

from bisect import bisect_left, bisect_right
from collections import defaultdict
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
import re
from statistics import mean, median, quantiles

from .insights_engine import (
    compute_experiment_impacts, compute_longevity_summary,
    compute_night_hrv, night_sample_window,
)


DATA_NOTE = '缺测日不计为零；睡眠重叠区间按并集合并，活动与训练沿用本机入库记录口径。'
DESKTOP_METRICS = ('steps', 'exercise_minutes', 'sleep_duration_h', 'resting_heart_rate_bpm')
COMPARISON_METRICS = (*DESKTOP_METRICS, 'active_energy_kcal', 'night_hrv_ms')
METRIC_SPECS = {
    'steps': ('步数', 'count/day', 'daily_mean', 'days'),
    'exercise_minutes': ('锻炼时长', 'min/day', 'daily_mean', 'days'),
    'sleep_duration_h': ('睡眠时长', 'h/night', 'nightly_mean', 'nights'),
    'resting_heart_rate_bpm': ('静息心率', 'bpm', 'daily_mean', 'days'),
    'active_energy_kcal': ('活动能量', 'kcal/day', 'daily_mean', 'days'),
    'night_hrv_ms': ('夜间 HRV', 'ms', 'nightly_mean', 'nights'),
}
MIN_DRIFT_DELTA = {
    'resting_heart_rate_bpm': 3.0, 'sleep_duration_h': 0.5,
    'night_hrv_ms': 6.0, 'steps': 1000.0,
}


class WeeklyReviewRequestError(ValueError):
    """A calendar request that cannot be represented by the review windows."""


def iso_week(day):
    year, week, _ = day.isocalendar()
    return f'{year:04d}-W{week:02d}'


@dataclass(frozen=True)
class ReviewPeriod:
    start: date
    end: date
    anchor_end: date
    today: date

    @property
    def week_id(self):
        return iso_week(self.start)

    @property
    def is_partial(self):
        return self.anchor_end < self.end

    def wire(self):
        return dict(week_id=self.week_id, start_date=self.start.isoformat(), end_date=self.end.isoformat(),
                    period_days=7, elapsed_days=(self.anchor_end - self.start).days + 1,
                    is_partial=self.is_partial)


def resolve_review_period(today, week_id=None):
    """Anchor omitted requests to the previous complete repository-local week."""
    try:
        if week_id is None:
            start = today - timedelta(days=today.weekday() + 7)
        else:
            if not isinstance(week_id, str) or not re.fullmatch(r'\d{4}-W(0[1-9]|[1-4]\d|5[0-3])', week_id, re.ASCII):
                raise ValueError()
            start = date.fromisocalendar(int(week_id[:4]), int(week_id[6:]), 1)
        # The slowest review needs 120 representable calendar days.
        if start.toordinal() <= 119:
            raise ValueError()
    except (ValueError, OverflowError):
        raise WeeklyReviewRequestError('invalid week_id') from None
    if start > today:
        raise WeeklyReviewRequestError('future week_id is not allowed')
    try:
        end = start + timedelta(days=6)
    except OverflowError:
        raise WeeklyReviewRequestError('invalid week_id') from None
    return ReviewPeriod(start, end, min(today, end), today)


def _value(value):
    return value.get('value') if isinstance(value, dict) else value


def _state(value):
    return 'missing' if value is None else 'natural_zero' if value == 0 else 'positive'


def _mean_observations(daily, metric, start, end):
    lower, upper = start.isoformat(), end.isoformat()
    values = [_value(row.get(metric)) for stamp, row in daily.items()
              if lower <= stamp <= upper and _value(row.get(metric)) is not None]
    value = float(mean(values)) if values else None
    return dict(value=value, state=_state(value), observed_days=len(values))


def compute_weekly_core(period, daily_metrics, *, metric_types=DESKTOP_METRICS):
    """Compute W / W-1 / valid-day-weighted W-4..W-1 and 12 weekly means."""
    weeks = []
    for offset in range(-11, 1):
        start = period.start + timedelta(days=offset * 7)
        end = start + timedelta(days=6)
        elapsed = (period.anchor_end - start).days + 1 if offset == 0 else 7
        weeks.append(dict(week_id=iso_week(start), start_date=start.isoformat(), end_date=end.isoformat(),
                          period_days=7, elapsed_days=elapsed, is_report_week=offset == 0,
                          is_partial=offset == 0 and period.is_partial,
                          metrics={metric: _mean_observations(daily_metrics, metric, start, min(end, period.anchor_end))
                                   for metric in metric_types}))
    baseline_start = period.start - timedelta(days=28)
    baseline_end = period.start - timedelta(days=1)
    comparison = {}
    for metric in metric_types:
        label, unit, aggregation, denominator = METRIC_SPECS[metric]
        observed = _mean_observations(daily_metrics, metric, baseline_start, baseline_end)
        baseline = dict(status='ready' if observed['observed_days'] >= 7 else 'insufficient_data',
                        value=observed['value'] if observed['observed_days'] >= 7 else None,
                        observed_days=observed['observed_days'], window_start=baseline_start.isoformat(),
                        window_end=baseline_end.isoformat(), includes_previous_week=True, min_observed_days=7)
        comparison[metric] = dict(label=label, unit=unit, aggregation=aggregation, denominator_unit=denominator,
                                  current_week={**weeks[-1]['metrics'][metric], 'elapsed_days': weeks[-1]['elapsed_days']},
                                  previous_week={**weeks[-2]['metrics'][metric], 'elapsed_days': 7}, baseline_4w=baseline)
    previous_start = period.start - timedelta(days=7)
    return dict(review_week_id=period.week_id, as_of_date=period.anchor_end.isoformat(), period=period.wire(),
                previous_period=dict(week_id=iso_week(previous_start), start_date=previous_start.isoformat(),
                                     end_date=baseline_end.isoformat(), period_days=7, elapsed_days=7),
                baseline_period=dict(start_date=baseline_start.isoformat(), end_date=baseline_end.isoformat(),
                                     window_days=28, includes_previous_week=True,
                                     weighting='valid_day_weighted', min_observed_days=7),
                comparison=comparison, weekly_series=weeks)


def desktop_weekly_trends(period, daily_metrics, *, member_id, timezone, hide_scores_mode=False):
    metrics = DESKTOP_METRICS
    start = (period.end - timedelta(days=83)).isoformat()
    if any(start <= stamp <= period.anchor_end.isoformat() and _value(row.get('night_hrv_ms')) is not None
           for stamp, row in daily_metrics.items()):
        metrics += ('night_hrv_ms',)
    core = compute_weekly_core(period, daily_metrics, metric_types=metrics)
    weeks = [{key: value for key, value in week.items() if key != 'metrics'} for week in core['weekly_series']]
    rows = []
    for metric, comparison in core['comparison'].items():
        rows.append(dict(metric_type=metric,
                         **{key: value for key, value in comparison.items() if key not in ('current_week', 'previous_week')},
                         points=[dict(week_id=week['week_id'], start_date=week['start_date'], end_date=week['end_date'],
                                      **week['metrics'][metric], elapsed_days=week['elapsed_days'],
                                      is_report_week=week['is_report_week'], is_partial=week['is_partial'])
                                 for week in core['weekly_series']]))
    return dict(member_id=member_id, review_week_id=period.week_id, timezone=timezone,
                as_of_date=core['as_of_date'], hide_scores_mode=hide_scores_mode,
                period=core['period'], weeks=weeks, metrics=rows, data_note=DATA_NOTE)


def read_weekly_observations(db, reader, start, end, sample_metrics, night_metrics):
    """Bulk read once per domain; never issue per-week or per-night queries.

    The caller supplies sample and night permissions before SQL is constructed.
    The shared summary reader supplies attributed sleep and merged intervals.
    """
    aggregates = reader._aggregate_metrics(db, sample_metrics, start, end)
    daily = defaultdict(dict)
    for metric, points in aggregates.items():
        for stamp, point in points.items():
            daily[stamp][metric] = point['value']
    nights = reader.summary_repository(db)._sleep_nights(db, max(start, '0001-01-02'), end)
    windows = {}
    for stamp, night in nights.items():
        daily[stamp]['sleep_duration_h'] = night.duration_h
        daily[stamp]['sleep_efficiency_pct'] = night.efficiency_pct
        if (window := night_sample_window(night)) is not None:
            windows[stamp] = window
    # Match insight_metrics: only night_hrv_ms is derived from a sleep window;
    # other experiment sample targets retain their shared daily aggregates.
    if windows and 'hrv_ms' in night_metrics:
        lower = min(window[0] for window in windows.values()).astimezone(timezone.utc)
        upper = max(window[1] for window in windows.values()).astimezone(timezone.utc)
        rows = db.execute(
            'SELECT start_time_utc,value FROM health_samples '
            'WHERE member_id=desktop_member() AND is_deleted=0 AND value IS NOT NULL '
            "AND metric_type='hrv_ms' "
            'AND start_time_utc>=? AND start_time_utc<?',
            (lower.replace(microsecond=0, tzinfo=None).isoformat(),
             (upper + timedelta(seconds=1)).replace(microsecond=0, tzinfo=None).isoformat()),
        )
        samples = []
        for stamp, value in rows:
            samples.append((datetime.fromisoformat(stamp.replace('Z', '+00:00')), value))
        samples.sort(key=lambda item: item[0])
        times = [item[0] for item in samples]
        for stamp, (begin, finish) in windows.items():
            window_samples = [dict(start_time_utc=when, value=value)
                              for when, value in samples[bisect_left(times, begin):bisect_right(times, finish)]]
            daily[stamp]['night_hrv_ms'] = compute_night_hrv(nights[stamp], window_samples)['value']
    return nights, dict(daily)


def _training_summary(rows, read_l2):
    by_type = defaultdict(lambda: [0, 0.0])
    for row in rows:
        by_type[row['workout_type']][0] += 1
        by_type[row['workout_type']][1] += (row.get('duration_sec') or 0) / 60
    return dict(workout_count=len(rows), total_duration_min=sum(value[1] for value in by_type.values()),
                by_type=[dict(workout_type=kind, count=count, duration_min=minutes)
                         for kind, (count, minutes) in sorted(by_type.items())] if read_l2 else None)


def _training_persistence(period, weekly_series, workouts, read_l2, previous_workout_date=None):
    current_start, end = period.start.isoformat(), period.anchor_end.isoformat()
    current = [row for stamp, rows in workouts.items() if current_start <= stamp <= end for row in rows]
    recent_start = (period.start - timedelta(days=21)).isoformat()
    recent = [row for stamp, rows in workouts.items() if recent_start <= stamp <= end for row in rows]
    first, last = weekly_series[0]['start_date'], end
    window = [row for stamp, rows in workouts.items() if first <= stamp <= last for row in rows]
    active_weeks = sum(any(week['start_date'] <= stamp <= min(week['end_date'], end) and rows
                           for stamp, rows in workouts.items()) for week in weekly_series)
    resumed = min((stamp for stamp, rows in workouts.items() if current_start <= stamp <= end and rows), default=None)
    previous = max((stamp for stamp, rows in workouts.items() if stamp < current_start and rows), default=previous_workout_date)
    gap = (date.fromisoformat(resumed) - date.fromisoformat(previous)).days if resumed and previous else None
    observed = gap is not None and gap >= 8
    return dict(definition='non_deleted_health_workouts', current_week=_training_summary(current, read_l2),
                recent_4w=dict(start_date=recent_start, end_date=end, **_training_summary(recent, read_l2)),
                weeks_with_workouts_12w=dict(active_weeks=active_weeks, window_weeks=12, total_workouts=len(window),
                                            total_duration_min=sum((row.get('duration_sec') or 0) / 60 for row in window)),
                resumption_observation=dict(observed=observed, gap_days=gap if observed else None,
                                            resumed_date=resumed if observed and read_l2 else None, observation_only=True))


def compute_slow_drift(weekly_series, metrics):
    result = {}
    for metric, min_delta in MIN_DRIFT_DELTA.items():
        if metric not in metrics:
            continue
        values = [week['metrics'][metric]['value'] for week in weekly_series]
        valid = [value for value in values if value is not None]
        early = [value for value in values[:4] if value is not None]
        late = [value for value in values[-4:] if value is not None]
        item = dict(status='insufficient_data', valid_weeks=len(valid),
                    early_window=weekly_series[0]['week_id'] + '..' + weekly_series[3]['week_id'],
                    late_window=weekly_series[-4]['week_id'] + '..' + weekly_series[-1]['week_id'],
                    early_median=None, late_median=None, delta=None, scale=None,
                    summary_note='有效周数不足，暂不判断阶段性变化。')
        if len(valid) >= 8 and len(early) >= 3 and len(late) >= 3:
            p25, _, p75 = quantiles(valid, n=4, method='inclusive')
            scale = (p75 - p25) / 1.349
            delta = median(late) - median(early)
            changed = abs(delta) >= max(2.0 * scale, min_delta)
            status = ('elevated' if delta > 0 else 'lowered') if changed else 'stable'
            note = {'elevated': '后4周水平较前4周阶段性抬升，属个人观察趋势，不代表医学诊断。',
                    'lowered': '后4周水平较前4周阶段性下降，属个人观察趋势，不代表医学诊断。',
                    'stable': '前后阶段未见明确水平变化，属个人观察趋势，不代表医学诊断。'}[status]
            item.update(status=status, early_median=median(early), late_median=median(late),
                        delta=delta, scale=scale, summary_note=note)
        result[metric] = item
    return dict(method=dict(name='split_window_median_12w', min_valid_weeks=8, min_block_valid_weeks=3,
                            iqr_multiplier=2.0, min_delta_by_metric=dict(MIN_DRIFT_DELTA)), metrics=result)


def compute_agent_weekly_context(period, daily_metrics, *, metrics, scopes, timezone, preferences,
                                 nights, workouts, permitted_metrics, experiments=(), behavior_logs=(), aerobic=None,
                                 last_ingested_at=None, previous_workout_date=None):
    """Extend the shared 84-day core using the already-read 120-day facts."""
    permitted = [metric for metric in COMPARISON_METRICS if metric in permitted_metrics]
    core = compute_weekly_core(period, daily_metrics, metric_types=permitted)
    steps = None
    if 'steps' in metrics:
        values = [week['metrics']['steps']['value'] for week in core['weekly_series']]
        eligible = [value for value in values if value is not None]
        threshold = preferences.get('step_target') or 6000
        met = sum(value >= threshold for value in eligible)
        steps = dict(threshold=threshold, criterion_source='member_preference' if preferences.get('step_target') else 'default_reference',
                     window_weeks=12, eligible_weeks=len(eligible), unknown_weeks=12-len(eligible), met_weeks=met,
                     adherence_ratio=met / len(eligible) if eligible else None)
    longevity_daily = {stamp: dict(row) for stamp, row in daily_metrics.items()}
    for stamp, minutes in (aerobic or {}).items():
        longevity_daily.setdefault(stamp, {})['aerobic_zone_minutes'] = minutes
    longevity = compute_longevity_summary(
        period.anchor_end, longevity_daily, sleep_by_date=nights, workouts_by_date=workouts,
        elder_mobility_enabled=bool(preferences.get('elder_mobility_enabled')),
        health_age_opt_in=bool(preferences.get('health_age_opt_in')), age_years=preferences.get('age_years'),
        sleep_target_min=preferences.get('sleep_target_min'), step_target=preferences.get('step_target'))
    items = [dict(experiment_id=experiment['experiment_id'],
                  **compute_experiment_impacts(period.anchor_end, behavior_logs, daily_metrics,
                                               target_metric=experiment['target_metric'], tag_key=experiment['tag_key']))
             for experiment in experiments]
    end = period.anchor_end.isoformat()
    training = _training_persistence(period, core['weekly_series'], workouts, 'read:l2' in scopes, previous_workout_date)
    has_data = (any(item['current_week']['observed_days'] > 0 for item in core['comparison'].values())
                or training['current_week']['workout_count'] > 0)
    return dict(**core, timezone=timezone, hide_scores_mode=bool(preferences.get('hide_scores_mode')),
                consistency_and_persistence=dict(steps_consistency_12w=steps,
                    training_persistence=training),
                slow_drift=compute_slow_drift(core['weekly_series'], permitted), longevity_summary=longevity,
                active_experiments=dict(experiment_status_as_of=period.today.isoformat(), impact_end_date=end,
                                        window_days=90, items=items),
                freshness=dict(last_ingested_at=last_ingested_at, report_week_has_any_data=bool(has_data),
                               missing_all_report_week=not has_data),
                data_limitations=[DATA_NOTE,
                    '前 4 周个人基线（W-4 至 W-1）包含上周，按有效观测日/夜加权平均。',
                    '当前报告反映可穿戴设备记录的生活方式趋势，不构成医疗诊断或完整医学评估。'])
