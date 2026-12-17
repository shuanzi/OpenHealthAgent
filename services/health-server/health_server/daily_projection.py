"""Read-only, member-scoped mobile projections using the desktop calculations.

All SQL is batched over one input window. The caller owns the read snapshot,
key access and publication transaction. This module never persists or logs facts.
"""
from bisect import bisect_left, bisect_right
from collections import defaultdict
from datetime import date, datetime, timedelta, timezone as utc_timezone
from pathlib import Path
import json
import re
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from markdown_it import MarkdownIt

from .relay_daily_crypto import DailySizeError, validate_scope
from .insights_engine import (
    STRENGTH_TYPES, apply_hide_scores_projection, compute_acwr_7d_28d,
    compute_longevity_summary, compute_workout_hr_zones,
)
from .mac_desktop_read import LONGEVITY_METRICS, SAMPLE_METRIC_MAP, normalized_expr
from .mac_family_admin import preferences_view
from .relay_crypto import MAX_SAFE_INTEGER, ProtocolError, canonical, valid_uuid
from .summary import INSIGHTS_SUMMARY_VERSION, SummaryRepository, _sleep_summary_date


CORE_GROUPS = frozenset(('activity', 'body', 'heart', 'sleep'))
ALL_GROUPS = CORE_GROUPS | {'optionalEnhanced'}
UNIT = {
    'sleep_duration_h': 'h', 'sleep_consistency_mad_min': 'min',
    'steps': 'count/day', 'stand_hours': 'h/day', 'vo2_max_ml_kg_min': 'ml/kg/min',
    'exercise_minutes': 'min/day', 'aerobic_zone_minutes': 'min/week',
    'strength_minutes': 'min/week', 'resting_heart_rate_bpm': 'bpm', 'night_hrv_ms': 'ms',
    'lean_mass_kg': 'kg', 'body_mass_kg': 'kg',
}


def _timestamp(value):
    if value is None:
        return None
    moment = datetime.fromisoformat(str(value).replace('Z', '+00:00'))
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=utc_timezone.utc)
    return int(moment.timestamp())


def _days(start, end):
    return [(start + timedelta(days=offset)).isoformat() for offset in range((end - start).days + 1)]


def _aggregate_samples(db, member, start, end, metrics):
    """Retain the desktop's SUM/AVG and unit normalization per metric."""
    if not metrics:
        return {}
    branches, args = [], []
    for metric in metrics:
        aggregate = SAMPLE_METRIC_MAP[metric][5]
        branches.append(f'SELECT ?,local_date,{aggregate}({normalized_expr(metric)}) FROM health_samples '
                        'WHERE member_id=? AND metric_type=? AND is_deleted=0 '
                        'AND local_date BETWEEN ? AND ? GROUP BY local_date')
        args.extend((metric, member, metric, start, end))
    result = defaultdict(dict)
    for metric, stamp, value in db.execute(' UNION ALL '.join(branches), args):
        if value is not None:
            result[stamp][metric] = value
    return dict(result)


def _training(db, member, device, start, end, preferences, include_effort, read_heart):
    rows = db.execute('SELECT local_date,workout_type,duration_sec,start_time_utc,end_time_utc,'
                      'external_uuid,device_id FROM health_workouts '
                      'WHERE member_id=? AND is_deleted=0 AND local_date BETWEEN ? AND ? '
                      'ORDER BY local_date,start_time_utc,external_uuid,device_id',
                      (member, start, end)).fetchall()
    if not rows:
        return {}, {}, {}, {}, {}
    # Query each merged time range once. Sparse workouts do not read the
    # intervening high-frequency heart-rate history.
    ranges = []
    for begin, finish in sorted(set((r[3], r[4]) for r in rows)):
        lower = datetime.fromisoformat(begin).replace(tzinfo=None, microsecond=0).isoformat()
        upper = datetime.fromisoformat(finish).replace(tzinfo=None, microsecond=0).isoformat() + '~'
        if ranges and lower <= ranges[-1][1]:
            ranges[-1] = (ranges[-1][0], max(ranges[-1][1], upper))
        else:
            ranges.append((lower, upper))
    metrics = ['heart_rate_bpm'] + (['workout_effort_score'] if include_effort else [])
    samples = []
    for offset in range(0, len(ranges) if read_heart else 0, 200):
        bounds = ranges[offset:offset + 200]
        points = db.execute('WITH windows(lower,upper) AS (VALUES ' + ','.join('(?,?)' for _ in bounds) + ') '
                            'SELECT start_time_utc,metric_type,value FROM windows CROSS JOIN health_samples '
                            'WHERE member_id=? AND is_deleted=0 AND value IS NOT NULL '
                            'AND metric_type IN (' + ','.join('?' for _ in metrics) + ') '
                            'AND start_time_utc>=windows.lower AND start_time_utc<=windows.upper',
                            (*[x for pair in bounds for x in pair], member, *metrics))
        samples.extend((datetime.fromisoformat(stamp.replace('Z', '+00:00')), metric, value)
                       for stamp, metric, value in points)
    samples.sort(key=lambda item: item[0])
    times = [item[0] for item in samples]
    workouts, loads, aerobic, details, cutoffs = (defaultdict(list), {}, {}, defaultdict(list), {})
    for stamp, kind, duration, begin, finish, external, origin in rows:
        workouts[stamp].append(dict(workout_type=kind, duration_sec=duration))
        lower = datetime.fromisoformat(begin.replace('Z', '+00:00'))
        upper = datetime.fromisoformat(finish.replace('Z', '+00:00'))
        window = samples[bisect_left(times, lower):bisect_right(times, upper)]
        effort = next((v for _, m, v in reversed(window) if m == 'workout_effort_score'), None)
        insight = compute_workout_hr_zones(begin, finish,
            [dict(start_time_utc=t, value=v) for t, m, v in window if m == 'heart_rate_bpm'],
            max_hr_override=preferences['max_hr_override'], age_years=preferences['age_years'],
            workout_effort_score=effort)
        if insight['training_load'] is not None:
            loads[stamp] = loads.get(stamp, 0) + insight['training_load']
            aerobic[stamp] = aerobic.get(stamp, 0) + sum(insight['hr_zones_minutes'][f'zone_{i}'] for i in range(2, 6))
        cutoffs[stamp] = max(cutoffs.get(stamp, 0), _timestamp(finish))
        # Stable UUID alone cannot disambiguate the same sample from a second
        # phone. Only send detail that this phone can match to its own record.
        if origin == device and read_heart:
            try:
                # HealthKit maps UUID.uuidString using uppercase hexadecimal.
                external = valid_uuid(external.lower() if isinstance(external, str) else external)
            except ProtocolError:
                continue
            zones = insight['hr_zones_minutes']
            details[stamp].append(dict(external_uuid=external,
                zones=[zones[f'zone_{i}'] for i in range(1, 6)] if zones else None,
                load=insight['training_load'], acwr=None))
    for stamp, items in details.items():
        ratio = compute_acwr_7d_28d(stamp, loads)['acwr']
        for item in items:
            item['acwr'] = ratio
    return dict(workouts), loads, aerobic, dict(details), cutoffs


def _plain(tokens):
    parts = []
    for token in tokens:
        if token.type in ('text', 'code_inline'):
            parts.append(token.content)
        elif token.type in ('softbreak', 'hardbreak'):
            parts.append(' ')
        elif token.children:
            parts.append(_plain(token.children))
    return ''.join(parts)


def _briefs(db, member, start, end):
    result = defaultdict(list)
    parser = MarkdownIt()
    rows = db.execute("SELECT local_date,record_key,title,summary_markdown,updated_at FROM member_agent_records "
                      "WHERE member_id=? AND record_type='daily_brief' AND local_date BETWEEN ? AND ? "
                      "AND record_key IN ('morning_outlook','evening_review') ORDER BY local_date,record_key",
                      (member, start, end))
    for stamp, slot, title, markdown, archived in rows:
        text = ' '.join(_plain([token]).strip() for token in parser.parse(markdown)
                        if token.type == 'inline').strip()
        # Keep whole sentences and characters. A long unbroken sentence has no
        # compliant short excerpt and is omitted, not silently truncated.
        summary = '摘要 '
        for sentence in re.findall(r'.+?(?:[。！？]|[.!?](?:\s|$)|$)', text):
            if len((summary + sentence).encode('utf-8')) > 512:
                break
            summary += sentence
        title = ' '.join(title.split())
        if not title or len(title.encode('utf-8')) > 96 or summary == '摘要 ':
            continue
        result[stamp].append(dict(slot=slot, title=title, summary=summary, archived_at=_timestamp(archived)))
    return dict(result)


def _readiness(insights, series, hidden):
    item = insights['readiness']
    return dict(status=item['status'], action_label=item['action_label'], action_tier=item['action_tier'],
                overall_baseline_tier=item['overall_baseline_tier'], score=item['readiness_score'],
                factors=[] if hidden else [dict(key=x['factor_key'], label=x['display_name'], value=x['value'],
                    unit=x['unit'], days=x['baseline_observed_days'], baseline=x['baseline_p50'],
                    band=x['baseline_tier']) for x in item['factors']], series=[] if hidden else series)


def _sleep(insights):
    item = insights['sleep_dimensions']
    window = item['suggested_bedtime_window']
    return dict(efficiency=item['efficiency_pct'], debt_hours=item['sleep_debt_7d_h'],
                regularity=item['consistency_tier'], interruptions=item['fragmentation_awake_count'],
                bedtime=f"{window['start_local']}–{window['end_local']}" if window else None)


def _trends(item):
    result = []
    for dimension in item['dimensions']:
        if dimension['dimension_key'] == 'mobility':
            continue  # The mobile contract currently exposes the six core dimensions.
        factors = dimension['factors']
        factor = next((x for x in factors if x['slow'] is not None and x['recent'] is not None), factors[0])
        weekly = factor['metric'] in ('aerobic_zone_minutes', 'strength_minutes')
        result.append(dict(key=dimension['dimension_key'], label=dimension['display_name'],
            level=dimension['level_label'], direction=dimension['velocity'],
            recent=factor.get('recent_weekly_minutes') if weekly else factor['recent'],
            previous=factor.get('slow_weekly_minutes') if weekly else factor['slow'],
            unit=UNIT.get(factor['metric']), recent_days=dimension['coverage']['recent_observed_days'],
            previous_days=dimension['coverage']['slow_observed_days']))
    return result


def _week_total(dates, daily):
    return {key: sum(values) if (values := [daily[stamp][key] for stamp in dates
            if stamp in daily and daily[stamp][key] is not None]) else None
            for key in ('sleep_nights', 'step_days', 'zone_minutes', 'strength_count')}


def build_projections(db, member_id, device_id, as_of_date, timezone, scope, now):
    """Return current and optional history projections for an active own device.

    No raw samples, source identifiers, tokens or unrestricted archive payloads
    are included. Earlier observations may influence aggregates but never appear
    as individual graph points or week rows outside the grant's date window.
    """
    valid_uuid(member_id)
    valid_uuid(device_id)
    scope = dict(validate_scope(scope))
    try:
        anchor = date.fromisoformat(as_of_date)
        if anchor.isoformat() != as_of_date or anchor.toordinal() <= 179:
            raise ValueError()
        zone = ZoneInfo(timezone)
        if type(now) is not int or not 0 < now <= MAX_SAFE_INTEGER:
            raise ValueError()
        if anchor > datetime.fromtimestamp(now, zone).date():
            raise ValueError()
    except (ValueError, TypeError, OverflowError, ZoneInfoNotFoundError):
        raise ProtocolError('invalid daily projection request') from None
    if not db.execute("SELECT 1 FROM member_devices d JOIN family_members m USING(member_id) "
                      "WHERE d.device_id=? AND d.member_id=? AND d.status='active'",
                      (device_id, member_id)).fetchone():
        raise ProtocolError('daily projection device unavailable')

    first = anchor - timedelta(days=scope['days'] - 1)
    start = first - timedelta(days=119)
    # SummaryRepository uses only its supplied connection. These placeholders
    # cannot open another DB or export an Inbox.
    repository = SummaryRepository(Path('.'), Path('.'), member_id=member_id, connection=db)
    preferences = preferences_view(repository.get_member_preferences())
    hidden = scope['hide_scores'] or preferences['hide_scores_mode']
    groups = set(scope['groups'])
    complete = CORE_GROUPS <= groups
    readiness_allowed = {'heart', 'sleep'} <= groups
    if 'sleep' in groups:
        nights, observed = repository.get_insight_observations(start.isoformat(), as_of_date)
    else:
        nights, observed = {}, {}
    allowed = {'sleep_duration_h', 'sleep_efficiency_pct'}
    if 'heart' in groups:
        allowed.update(('night_hrv_ms', 'resting_heart_rate_bpm'))
    if 'optionalEnhanced' in groups and 'heart' in groups:
        allowed.update(('respiratory_rate_bpm', 'oxygen_saturation_pct'))
    if 'optionalEnhanced' in groups and 'body' in groups:
        allowed.add('wrist_temperature_delta_c')
    observed = {stamp: {metric: value for metric, value in row.items() if metric in allowed}
                for stamp, row in observed.items()}
    metrics = [metric for metric in LONGEVITY_METRICS if SAMPLE_METRIC_MAP[metric][1] in groups]
    samples = _aggregate_samples(db, member_id, start.isoformat(), as_of_date, metrics)
    for stamp, row in samples.items():
        observed.setdefault(stamp, {}).update(row)
    if 'activity' in groups:
        workouts, loads, aerobic, training, cutoffs = _training(db, member_id, device_id,
            start.isoformat(), as_of_date, preferences, 'optionalEnhanced' in groups, 'heart' in groups)
    else:
        workouts, loads, aerobic, training, cutoffs = {}, {}, {}, {}, {}
    for stamp, minutes in aerobic.items():
        observed.setdefault(stamp, {})['aerobic_zone_minutes'] = minutes
    if 'sleep' in groups:
        # The last nap can end after the main sleep window. Reuse the summary
        # attribution and include every visible sleep segment in input cutoff.
        for stored, metadata, end in db.execute(
                'SELECT local_date,metadata_json,MAX(end_time_utc) FROM health_sleep_segments '
                'WHERE member_id=? AND is_deleted=0 AND local_date<=? '
                'AND end_time_utc>=? AND end_time_utc<? GROUP BY local_date,metadata_json',
                (member_id, as_of_date, (start - timedelta(days=1)).isoformat(),
                 (anchor + timedelta(days=2)).isoformat() + '~')):
            stamp = _sleep_summary_date(stored, json.loads(metadata))
            if start.isoformat() <= stamp <= as_of_date:
                cutoffs[stamp] = max(cutoffs.get(stamp, 0), _timestamp(end))
    allowed_metrics = metrics + (['hrv_ms', 'resting_heart_rate_bpm', 'heart_rate_bpm'] if 'heart' in groups else [])
    if allowed_metrics:
        for stamp, end in db.execute('SELECT local_date,MAX(end_time_utc) FROM health_samples '
                                    'WHERE member_id=? AND is_deleted=0 AND local_date BETWEEN ? AND ? '
                                    'AND metric_type IN (' + ','.join('?' for _ in allowed_metrics) + ') GROUP BY local_date',
                                    (member_id, start.isoformat(), as_of_date, *allowed_metrics)):
            cutoffs[stamp] = max(cutoffs.get(stamp, 0), _timestamp(end))
    brief_rows = (_briefs(db, member_id, first.isoformat(), as_of_date)
                  if scope['briefs'] and not hidden and ALL_GROUPS <= groups else {})

    insights = {}
    if 'sleep' in groups:
        for stamp in _days(first, anchor):
            insights[stamp] = apply_hide_scores_projection(
                repository._daily_insights(stamp, nights, observed, preferences), hidden)
    daily = {}
    for stamp in _days(start, anchor):
        observations = observed.get(stamp, {})
        night = nights.get(stamp)
        types = workouts.get(stamp)
        daily[stamp] = dict(
            sleep_nights=(int(night.duration_h * 60 >= preferences['sleep_target_min'])
                          if night and night.duration_h is not None and preferences['sleep_target_min'] else None),
            step_days=(int(observations['steps'] >= preferences['step_target'])
                       if observations.get('steps') is not None and preferences['step_target'] else None),
            zone_minutes=aerobic.get(stamp),
            strength_count=(sum(row['workout_type'] in STRENGTH_TYPES for row in types) if types else None))

    rows = []
    cutoff = None
    for stamp in _days(start, anchor):
        if stamp in cutoffs:
            cutoff = max(cutoff or 0, cutoffs[stamp])
        if stamp < first.isoformat():
            continue
        day = date.fromisoformat(stamp)
        monday = day - timedelta(days=day.weekday())
        series = [dict(date=point, score=insights[point]['readiness']['readiness_score'])
                  for point in _days(max(first, day - timedelta(days=6)), day) if point in insights]
        trend = None
        if complete:
            trend = compute_longevity_summary(stamp, observed, sleep_by_date=nights, workouts_by_date=workouts,
                **{k: preferences[k] for k in ('elder_mobility_enabled', 'health_age_opt_in', 'age_years',
                                              'sleep_target_min', 'step_target')})
            trend = apply_hide_scores_projection(trend, hidden)
        visible_training = [dict(x, load=None, acwr=None) for x in training.get(stamp, [])] if hidden else training.get(stamp, [])
        rows.append(dict(local_date=stamp, generated_at=now, input_as_of=cutoff,
            readiness=_readiness(insights[stamp], series, hidden) if readiness_allowed else None,
            sleep=_sleep(insights[stamp]) if 'sleep' in groups else None,
            trends=_trends(trend) if trend else [], workouts=visible_training,
            week=dict(current=_week_total(_days(monday, day), daily),
                      previous=_week_total(_days(monday - timedelta(days=7), monday - timedelta(days=1)), daily),
                      sleep_target_minutes=preferences['sleep_target_min'] if 'sleep' in groups else None,
                      steps_target=preferences['step_target'] if 'activity' in groups else None),
            briefs=brief_rows.get(stamp, [])))
    week_rows = [dict(local_date=stamp, **daily[stamp]) for stamp in _days(first, anchor)]
    base = dict(schema='daily_projection_v1', member_id=member_id, as_of_date=as_of_date, timezone=timezone,
                algorithm_version=INSIGHTS_SUMMARY_VERSION, hide_scores_mode=hidden, scope=scope)
    available = any(observed.get(row['local_date']) or nights.get(row['local_date']) or row['workouts'] or row['briefs']
                    for row in rows[:-1])
    status = 'disabled' if scope['days'] == 1 else 'available' if available else 'empty'
    week_start = max(first, anchor - timedelta(days=anchor.weekday() + 7)).isoformat()
    current = dict(base, days=rows[-1:], week_rows=[row for row in week_rows if row['local_date'] >= week_start],
                   history_status=status)
    history = dict(base, days=rows[:-1], week_rows=[row for row in week_rows if row['local_date'] < week_start],
                   history_status=status) if scope['days'] > 1 else None
    # Fail explicitly so the publisher can apply the documented current-only
    # fallback. Never silently discard dates or individual training records.
    if len(canonical(current)) > 32 * 1024:
        raise DailySizeError('daily current projection too large')
    return current, history
