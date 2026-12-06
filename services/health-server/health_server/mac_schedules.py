"""Deterministic, member-local daily wakeups in the existing owner transaction.

Only metadata leaves this module. Facts are projected from the same snapshot as
the slot reservation; no historical ingestion date is used as a scheduling date.
"""
from datetime import date, datetime, timedelta, timezone
import json
import re
import uuid
from zoneinfo import ZoneInfo

from .mac_keys import KeyUnavailable
from .mac_store import MacConflict, audit, driver
from .relay_crypto import canonical, valid_uuid
from .summary import SummaryRepository


SLOTS = ('morning_outlook', 'evening_review', 'weekly_review')
SWITCHES = dict(zip(SLOTS, ('morning_enabled', 'evening_enabled', 'weekly_monday_enabled')))
DUE = {slot: slot + '_due' for slot in SLOTS}
EVENT_SLOTS = {**{event: slot for slot, event in DUE.items()},
               'morning_sync_reminder_due': 'morning_outlook', 'evening_sync_reminder_due': 'evening_review'}
DEFAULTS = dict(enabled=False, webhook_id=None,
                morning_enabled=True, morning_start_local='07:00', morning_end_local='10:30',
                morning_late_cutoff_local='11:00', evening_enabled=True, evening_start_local='21:30',
                evening_end_local='22:00', evening_late_cutoff_local='22:15', weekly_monday_enabled=True,
                quiet_start_local='22:30', quiet_end_local='07:00', missing_data_action='silent')
BOOL_FIELDS = ('enabled', *SWITCHES.values())
RUN_COLUMNS = ('schedule_slot', 'local_date', 'trigger_kind', 'delivery_state', 'event_type', 'reason',
               'http_status', 'record_id', 'eligible_at', 'valid_until', 'updated_at')
STORED_RUN_COLUMNS = (*RUN_COLUMNS, 'event_id', 'timezone', 'created_at')


class ScheduleError(ValueError):
    def __init__(self, status, code, **details):
        self.status, self.body = status, dict(error=code, **details)
        super().__init__(code)


def stamp(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).isoformat().replace('+00:00', 'Z')


def seconds(value):
    return datetime.fromisoformat(value.replace('Z', '+00:00')).timestamp()


def local_instant(day, clock, zone):
    """First fold; a gap advances to the first existing wall-clock minute."""
    wall = datetime.combine(day, datetime.strptime(clock, '%H:%M').time())
    while True:
        aware = wall.replace(tzinfo=zone, fold=0)
        instant = aware.timestamp()
        if datetime.fromtimestamp(instant, zone).replace(tzinfo=None) == wall:
            return instant
        wall += timedelta(minutes=1)


def today(warehouse, now):
    return datetime.fromtimestamp(now, ZoneInfo(warehouse.config.timezone)).date()


def window(config, slot, day, zone):
    if slot == 'weekly_review':
        if config['morning_enabled']:
            slot = 'morning_outlook'
        else:
            return tuple(local_instant(day, t, zone) for t in ('09:00', '11:00', '11:00'))
    prefix = 'morning' if slot == 'morning_outlook' else 'evening'
    return tuple(local_instant(day, config[prefix + suffix], zone)
                 for suffix in ('_start_local', '_end_local', '_late_cutoff_local'))


def quiet_window(config, day, zone):
    start, end = config['quiet_start_local'], config['quiet_end_local']
    q_start = local_instant(day, start, zone)
    q_end = local_instant(day if start < end else day + timedelta(days=1), end, zone)
    return (q_start, q_end) if q_start < q_end else None


def quiet(config, day, zone, now):
    return any(span[0] <= now < span[1] for d in (day - timedelta(days=1), day)
               if (span := quiet_window(config, d, zone)))


def crossed_quiet(config, zone, start, end):
    """Include non-empty quiet periods entered while the owner was asleep or paused."""
    end = max(start, end)
    day = datetime.fromtimestamp(start, zone).date() - timedelta(days=1)
    last = datetime.fromtimestamp(end, zone).date()
    while day <= last:
        span = quiet_window(config, day, zone)
        if span and start < span[1] and span[0] <= end:
            return True
        day += timedelta(days=1)
    return False


def load_schedule(db, member):
    row = db.execute('SELECT ' + ','.join((*DEFAULTS, 'updated_at')) +
                     ' FROM member_agent_schedules WHERE member_id=?', (member,)).fetchone()
    result = dict(zip((*DEFAULTS, 'updated_at'), row)) if row else dict(DEFAULTS, updated_at=None)
    for key in BOOL_FIELDS:
        result[key] = bool(result[key])
    return result


def required_events(config):
    result = {DUE[slot] for slot in SLOTS if config[SWITCHES[slot]]}
    if config['missing_data_action'] == 'remind_once':
        for slot, prefix in (('morning_outlook', 'morning'), ('evening_review', 'evening')):
            if config[SWITCHES[slot]]:
                result.add(prefix + '_sync_reminder_due')
    return sorted(result)


def webhook_status(db, member, config):
    row = db.execute('SELECT enabled,secret_hmac_b64,event_types_json FROM member_webhooks '
                     'WHERE member_id=? AND webhook_id=?', (member, config['webhook_id'])).fetchone()
    if row is None or not row[0] or not row[1]:
        return 'webhook_unavailable', []
    missing = sorted(set(required_events(config)) - set(json.loads(row[2])))
    return ('webhook_events_missing' if missing else None), missing


def run_rows(db, member, day=None, *, event=None):
    query = 'SELECT ' + ','.join(STORED_RUN_COLUMNS) + ' FROM member_agent_schedule_runs WHERE member_id=?'
    args = (member,)
    if day is not None:
        query += ' AND local_date=?'
        args += (day.isoformat(),)
    if event is not None:
        query += ' AND event_id=?'
        args += (event,)
    return [dict(zip(STORED_RUN_COLUMNS, row)) for row in db.execute(query, args)]


def run_view(row):
    return {key: row[key] for key in RUN_COLUMNS}


def settings_view(db, warehouse, member):
    config = load_schedule(db, member)
    required = required_events(config)
    hooks = []
    for hook, label, url, events in db.execute(
        'SELECT webhook_id,label,target_url,event_types_json FROM member_webhooks '
        'WHERE member_id=? AND enabled=1 AND secret_hmac_b64 IS NOT NULL ORDER BY label,webhook_id', (member,),
    ):
        events = sorted(set(json.loads(events)))
        missing = sorted(set(required) - set(events))
        hooks.append(dict(webhook_id=hook, label=label, target_url=url, enabled=True, signed=True,
                          event_types=events, required_event_types=required, missing_event_types=missing,
                          compatible=not missing))
    rows = db.execute('SELECT ' + ','.join(RUN_COLUMNS) + ' FROM member_agent_schedule_runs WHERE member_id=? '
                      'ORDER BY updated_at DESC,local_date DESC,schedule_slot ASC LIMIT 14', (member,))
    return dict(member_id=member, timezone=warehouse.config.timezone, schedule=config,
                available_webhooks=hooks, recent_runs=[dict(zip(RUN_COLUMNS, r)) for r in rows])


def cancel_pending(db, member, now, reason, *, hook=None):
    query = "SELECT DISTINCT event_id FROM member_agent_schedule_runs WHERE member_id=? AND delivery_state='queued'"
    args = (member,)
    if hook is not None:
        # Candidates have no delivery yet; their current schedule owns the hook.
        query += (' AND (EXISTS(SELECT 1 FROM member_agent_schedules s WHERE s.member_id=? AND s.webhook_id=?) '
                  'OR event_id IN (SELECT event_id FROM member_webhook_deliveries WHERE member_id=? AND webhook_id=?))')
        args += (member, hook, member, hook)
    for (event,) in db.execute(query, args).fetchall():
        db.execute("UPDATE member_agent_schedule_runs SET delivery_state='cancelled',reason=?,updated_at=? "
                   "WHERE member_id=? AND event_id=? AND delivery_state='queued'", (reason, stamp(now), member, event))
        db.execute('DELETE FROM member_webhook_deliveries WHERE member_id=? AND event_id=?', (member, event))


def save_schedule(db, warehouse, member, body, now):
    # Protocol validation is low-frequency and atomic; failures leave the form
    # and previous schedule intact, never affecting health ingestion.
    if set(body) != set(DEFAULTS):
        raise ScheduleError(400, 'invalid_request')
    for key in BOOL_FIELDS:
        if type(body[key]) is not bool:
            raise ScheduleError(400, 'invalid_request')
    for key in DEFAULTS.keys() - set(BOOL_FIELDS) - {'webhook_id'}:
        if not isinstance(body[key], str):
            raise ScheduleError(400, 'invalid_request')
    if body['webhook_id'] is not None:
        valid_uuid(body['webhook_id'])
    if body['missing_data_action'] not in ('silent', 'remind_once'):
        raise ScheduleError(400, 'invalid_request')
    for key in DEFAULTS:
        if key.endswith('_local') and not re.fullmatch(r'(?:[01][0-9]|2[0-3]):[0-5][0-9]', body[key]):
            raise ScheduleError(400, 'schedule_invalid_time_window', field=key)
    for prefix in ('morning', 'evening'):
        for before, after in (('start', 'end'), ('end', 'late_cutoff')):
            field = prefix + '_' + after + '_local'
            if body[prefix + '_' + before + '_local'] >= body[field]:
                raise ScheduleError(400, 'schedule_invalid_time_window', field=field)
    if body['quiet_start_local'] == body['quiet_end_local']:
        raise ScheduleError(400, 'schedule_invalid_time_window', field='quiet_end_local')
    if body['webhook_id'] is not None and not db.execute(
        'SELECT 1 FROM member_webhooks WHERE member_id=? AND webhook_id=?', (member, body['webhook_id']),
    ).fetchone():
        raise ScheduleError(400, 'schedule_webhook_unavailable')
    if body['enabled']:
        if not any(body[key] for key in SWITCHES.values()):
            raise ScheduleError(400, 'schedule_no_slots_enabled')
        if body['webhook_id'] is None:
            raise ScheduleError(400, 'schedule_webhook_required')
        error, missing = webhook_status(db, member, body)
        if error:
            raise ScheduleError(400, 'schedule_' + error, **({'missing_event_types': missing} if missing else {}))
    previous = load_schedule(db, member)
    if any(body[key] != previous[key] for key in DEFAULTS):
        reason = 'schedule_disabled' if not body['enabled'] else (
            'webhook_changed' if body['webhook_id'] != previous['webhook_id'] else 'configuration_changed')
        cancel_pending(db, member, now, reason)
    columns = ('member_id', *DEFAULTS, 'updated_at')
    db.execute('INSERT INTO member_agent_schedules(' + ','.join(columns) + ') VALUES (' +
               ','.join('?' for _ in columns) + ') ON CONFLICT(member_id) DO UPDATE SET ' +
               ','.join(key + '=excluded.' + key for key in columns[1:]),
               (member, *(body[key] for key in DEFAULTS), stamp(now)))
    audit(db, 'family.agent_schedule.write', now, personal=True, member=member, resource='agent-schedule')
    return dict(member_id=member, timezone=warehouse.config.timezone, schedule=load_schedule(db, member))


def facts(db, warehouse, member, day, now, config):
    week_end = day - timedelta(days=day.weekday() + 1)
    week_start = week_end - timedelta(days=6)
    repo = SummaryRepository(warehouse.db_path, warehouse.config.root, member_id=member, connection=db)
    nights, observations = repo.get_insight_observations(week_start.isoformat(), day.isoformat())

    def sleep(d):
        night = nights.get(d)
        return night is not None and night.duration_h is not None

    def recovery(d):
        row = observations.get(d, {})
        hrv = row.get('night_hrv_ms', {})
        return row.get('resting_heart_rate_bpm') is not None or (
            isinstance(hrv, dict) and hrv.get('value') is not None)

    active_days = {row[0] for row in db.execute(
        "SELECT local_date FROM health_samples WHERE member_id=? AND is_deleted=0 AND value IS NOT NULL "
        "AND metric_type IN ('steps','active_energy_kcal','exercise_minutes') AND local_date BETWEEN ? AND ? "
        "UNION SELECT local_date FROM health_workouts WHERE member_id=? AND is_deleted=0 "
        'AND duration_sec IS NOT NULL AND local_date BETWEEN ? AND ?',
        (member, week_start.isoformat(), day.isoformat(), member, week_start.isoformat(), day.isoformat()),
    )}
    end = week_end.isoformat()
    weekly = any(sleep(d) or recovery(d) for d in set(nights) | set(observations) if week_start.isoformat() <= d <= end)
    weekly = weekly or any(d <= end for d in active_days)
    evening_start = window(config, 'evening_review', day, ZoneInfo(warehouse.config.timezone))[0]
    # Compare actual UTC instants, including historical +00:00 timestamps.
    updated = db.execute(
        "SELECT 1 FROM health_samples WHERE member_id=? AND local_date=? AND is_deleted=0 AND value IS NOT NULL "
        "AND metric_type IN ('steps','active_energy_kcal','exercise_minutes') "
        'AND julianday(updated_at)>=julianday(?) AND julianday(updated_at)<=julianday(?) '
        "UNION ALL SELECT 1 FROM health_workouts WHERE member_id=? AND local_date=? AND is_deleted=0 "
        'AND duration_sec IS NOT NULL AND julianday(updated_at)>=julianday(?) AND julianday(updated_at)<=julianday(?) LIMIT 1',
        (member, day.isoformat(), stamp(evening_start), stamp(now), member, day.isoformat(), stamp(evening_start), stamp(now)),
    ).fetchone() is not None
    return dict(has_sleep_today=sleep(day.isoformat()), has_recovery_today=recovery(day.isoformat()),
                has_activity_today=day.isoformat() in active_days, has_weekly_data=bool(weekly)), updated


def candidate(db, member, row):
    return row is not None and row['delivery_state'] == 'queued' and row['record_id'] is None and not db.execute(
        'SELECT 1 FROM member_webhook_deliveries WHERE member_id=? AND event_id=?', (member, row['event_id']),
    ).fetchone()


def assess(db, warehouse, member, slot, now, *, config=None, readiness=None, updated=None):
    if slot not in SLOTS:
        raise ScheduleError(400, 'invalid_request')
    config = config or load_schedule(db, member)
    day = today(warehouse, now)
    zone = ZoneInfo(warehouse.config.timezone)
    if readiness is None:
        readiness, updated = facts(db, warehouse, member, day, now, config)
    rows = {r['schedule_slot']: r for r in run_rows(db, member, day)}
    merged = day.weekday() == 0 and config['morning_enabled'] and config['weekly_monday_enabled']
    effective = 'morning_outlook' if merged and slot == 'weekly_review' else slot
    row = rows.get(slot) or rows.get(effective)
    pending = candidate(db, member, row)
    used = row is not None and not pending
    start, end, cutoff = window(config, slot, day, zone)
    if pending:
        start, end, _ = window(config, slot, day, ZoneInfo(row['timezone']))
        cutoff = seconds(row['valid_until'])
    silent = quiet(config, day, zone, now)
    info = dict(readiness, in_window=start <= now < cutoff, in_quiet_hours=bool(silent),
                already_ran_today=bool(used and (row['record_id'] is not None or row['delivery_state'] not in ('failed', 'cancelled'))))
    result = dict(local_date=day.isoformat(), timezone=warehouse.config.timezone, slot=slot,
                  would_trigger=False, planned_event_types=[], reason='', data_readiness=info)
    error, _ = webhook_status(db, member, config)
    if not config['enabled']:
        reason = 'schedule_disabled'
    elif not config[SWITCHES[slot]]:
        reason = 'slot_disabled'
    elif slot == 'weekly_review' and day.weekday() != 0:
        reason = 'not_monday'
    elif error:
        reason = error
    elif silent or (pending and crossed_quiet(config, zone, seconds(row['created_at']), now)):
        reason = 'quiet_hours'
    elif used:
        reason = 'already_ran_today'
    elif now >= cutoff:
        reason = 'missed_window'
    elif now < start:
        reason = 'outside_window'
    else:
        kind, event, business = qualification(config, effective, readiness, updated, now >= end)
        if kind is None:
            reason = 'waiting_for_data'
        else:
            events = [event]
            if effective == 'morning_outlook' and merged and readiness['has_weekly_data'] and 'weekly_review' not in rows:
                events.append(DUE['weekly_review'])
            result['planned_event_types'] = sorted(events)
            due = now >= end or (pending and now >= seconds(row['eligible_at']))
            result['would_trigger'] = bool(due)
            reason = business if due else 'settling'
    result['reason'] = reason
    return result


def qualification(config, slot, ready, updated, late):
    if slot == 'weekly_review':
        return ('data_ready', DUE[slot], 'weekly_ready') if ready['has_weekly_data'] else (None, None, None)
    if slot == 'morning_outlook':
        if ready['has_sleep_today'] and ready['has_recovery_today']:
            return 'data_ready', DUE[slot], 'morning_ready'
        if late and (ready['has_sleep_today'] or ready['has_recovery_today']):
            return 'window_cutoff_partial', DUE[slot], 'morning_partial'
        prefix = 'morning'
    else:
        if not late and updated:
            return 'data_ready', DUE[slot], 'evening_updated'
        if late and ready['has_activity_today']:
            return 'window_cutoff_partial', DUE[slot], 'evening_snapshot'
        prefix = 'evening'
    if late and config['missing_data_action'] == 'remind_once':
        return 'missing_data_reminder', prefix + '_sync_reminder_due', prefix + '_missing_data'
    return None, None, None


def put_run(db, warehouse, member, slot, day, now, eligible, cutoff, event, event_type, kind, reason, *, state='queued'):
    db.execute('INSERT INTO member_agent_schedule_runs(member_id,schedule_slot,local_date,timezone,trigger_kind,'
               'eligible_at,valid_until,event_id,event_type,reason,delivery_state,http_status,record_id,created_at,updated_at) '
               'VALUES (?,?,?,?,?,?,?,?,?,?,?,NULL,NULL,?,?) ON CONFLICT(member_id,schedule_slot,local_date) DO UPDATE SET '
               'timezone=CASE WHEN member_agent_schedule_runs.event_id=excluded.event_id '
               'THEN member_agent_schedule_runs.timezone ELSE excluded.timezone END,'
               'trigger_kind=excluded.trigger_kind,eligible_at=excluded.eligible_at,'
               'valid_until=excluded.valid_until,event_id=excluded.event_id,event_type=excluded.event_type,reason=excluded.reason,'
               'delivery_state=excluded.delivery_state,http_status=NULL,record_id=NULL,'
               'created_at=CASE WHEN member_agent_schedule_runs.event_id=excluded.event_id '
               'THEN member_agent_schedule_runs.created_at ELSE excluded.created_at END,updated_at=excluded.updated_at',
               (member, slot, day.isoformat(), warehouse.config.timezone, kind, stamp(eligible), stamp(cutoff),
                event, event_type, reason, state, stamp(now), stamp(now)))


def freeze(db, member, hook, day, now, event, events):
    events = sorted(set(events))
    body = canonical(dict(protocol='oha-agent-webhook-v1', event_id=event, member_id=member,
                          event_type=events[0] if len(events) == 1 else 'batch', event_types=events,
                          affected_dates=[day.isoformat()], created_at=stamp(now)))
    db.execute('INSERT OR IGNORE INTO member_webhook_deliveries(event_id,webhook_id,member_id,body,due_at,event_dates_json) '
               'VALUES (?,?,?,?,?,?)', (event, hook, member, body, now, json.dumps({e: [day.isoformat()] for e in events})))
    audit(db, 'agent.schedule.queued', now, personal=True, member=member, resource='agent-schedule')


def manual_run(db, warehouse, member, body, now):
    if set(body) != {'slot'} or not isinstance(body['slot'], str) or body['slot'] not in SLOTS:
        raise ScheduleError(400, 'invalid_request')
    config, slot = load_schedule(db, member), body['slot']
    day, zone = today(warehouse, now), ZoneInfo(warehouse.config.timezone)
    if not config['enabled']:
        raise ScheduleError(409, 'schedule_disabled')
    if not config[SWITCHES[slot]]:
        raise ScheduleError(409, 'schedule_slot_disabled')
    if slot == 'weekly_review' and day.weekday() != 0:
        raise ScheduleError(409, 'schedule_not_monday')
    error, missing = webhook_status(db, member, config)
    if error:
        raise ScheduleError(400, 'schedule_' + error, **({'missing_event_types': missing} if missing else {}))
    if quiet(config, day, zone, now):
        raise ScheduleError(409, 'schedule_quiet_hours')
    cutoff = window(config, slot, day, zone)[2]
    if now >= cutoff:
        raise ScheduleError(409, 'schedule_window_expired')
    merged = day.weekday() == 0 and config['morning_enabled'] and config['weekly_monday_enabled'] and slot != 'evening_review'
    slots = ('morning_outlook', 'weekly_review') if merged else (slot,)
    existing = {r['schedule_slot']: r for r in run_rows(db, member, day)}
    for selected in slots:
        row = existing.get(selected)
        if row and (row['delivery_state'] not in ('failed', 'cancelled') or row['record_id'] is not None):
            raise ScheduleError(409, 'schedule_slot_already_used', schedule_slot=selected, local_date=day.isoformat(),
                                record_id=row['record_id'], delivery_state=row['delivery_state'])
    event = str(uuid.uuid4())
    events = sorted(DUE[s] for s in slots)
    event_type = 'batch' if merged else events[0]
    for selected in slots:
        if selected in existing:
            db.execute('DELETE FROM member_webhook_deliveries WHERE member_id=? AND event_id=?',
                       (member, existing[selected]['event_id']))
        put_run(db, warehouse, member, selected, day, now, now, cutoff, event, event_type, 'manual_test', 'manual_test')
    freeze(db, member, config['webhook_id'], day, now, event, events)
    rows = {r['schedule_slot']: r for r in run_rows(db, member, day)}
    return dict(member_id=member, local_date=day.isoformat(), timezone=warehouse.config.timezone,
                event_id=event, event_type=event_type, event_types=events, runs=[run_view(rows[s]) for s in slots])


def guard_delivery(db, warehouse, event, member, hook, now, *, snapshot=None):
    """Authorize the live delivery and, for scheduled events, its reserved runs.

    Presence in deliveries is the pending state; this schema has no separate
    sending state. A selected snapshot must still match before any HTTP bytes.
    """
    current = db.execute(
        'SELECT d.event_id,d.webhook_id,d.member_id,d.body,d.attempts,h.target_url,h.secret_hmac_b64,'
        'h.enabled,h.event_types_json FROM member_webhook_deliveries d '
        'JOIN member_webhooks h USING(webhook_id,member_id) '
        'WHERE d.event_id=? AND d.member_id=? AND d.webhook_id=?',
        (event, member, hook),
    ).fetchone()
    if current is None or (snapshot is not None and tuple(current[:7]) != tuple(snapshot)):
        return False
    body = json.loads(current[3])
    events = set(body['event_types'])
    if body['event_id'] != event or body['member_id'] != member:
        return False
    active = db.execute('SELECT 1 FROM family_members WHERE member_id=? AND NOT EXISTS '
                        '(SELECT 1 FROM member_deletions WHERE member_id=?)', (member, member)).fetchone()
    hook_allowed = current[7] and events <= set(json.loads(current[8]))
    if not events & EVENT_SLOTS.keys():
        # Ordinary ingestion notifications do not reserve schedule runs.
        if not active or not hook_allowed:
            db.execute('DELETE FROM member_webhook_deliveries WHERE event_id=?', (event,))
            return False
        return True
    rows = run_rows(db, member, event=event)
    expected_slots = {EVENT_SLOTS[e] for e in events if e in EVENT_SLOTS}
    if ({r['schedule_slot'] for r in rows} != expected_slots or
            any(r['event_type'] != body['event_type'] or [r['local_date']] != body['affected_dates'] for r in rows)):
        db.execute('DELETE FROM member_webhook_deliveries WHERE event_id=?', (event,))
        return False
    pending = [r for r in rows if r['delivery_state'] == 'queued']
    if not pending:
        db.execute('DELETE FROM member_webhook_deliveries WHERE event_id=?', (event,))
        return False
    config = load_schedule(db, member)
    reason = None
    if any(r['local_date'] != today(warehouse, now).isoformat() or now >= seconds(r['valid_until']) for r in rows):
        reason = 'window_expired'
    elif not active:
        reason = 'member_unavailable'
    elif not config['enabled']:
        reason = 'schedule_disabled'
    elif any(not config[SWITCHES[r['schedule_slot']]] for r in rows):
        reason = 'slot_disabled'
    elif config['webhook_id'] != hook:
        reason = 'webhook_changed'
    elif not hook_allowed or webhook_status(db, member, config)[0]:
        reason = 'webhook_unavailable'
    elif quiet(config, today(warehouse, now), ZoneInfo(warehouse.config.timezone), now) or any(
            crossed_quiet(config, ZoneInfo(warehouse.config.timezone), seconds(r['created_at']), now) for r in rows):
        reason = 'quiet_hours'
    if reason is None:
        return True
    state = 'expired' if reason == 'window_expired' else 'cancelled'
    db.execute('UPDATE member_agent_schedule_runs SET delivery_state=?,reason=?,updated_at=? '
               "WHERE member_id=? AND event_id=? AND delivery_state='queued'", (state, reason, stamp(now), member, event))
    db.execute('DELETE FROM member_webhook_deliveries WHERE member_id=? AND event_id=?', (member, event))
    return False


def retry_boundary(db, warehouse, event, member, now, retry_at):
    """A retry may not wait across either the cutoff or a quiet interval."""
    rows = run_rows(db, member, event=event)
    if not rows:
        return True
    config = load_schedule(db, member)
    zone = ZoneInfo(warehouse.config.timezone)
    reason = None
    if any(retry_at >= seconds(row['valid_until']) for row in rows):
        reason = 'window_expired'
    elif crossed_quiet(config, zone, now, retry_at):
        reason = 'quiet_hours'
    if reason is None:
        return True
    db.execute('UPDATE member_agent_schedule_runs SET delivery_state=?,reason=?,updated_at=? '
               "WHERE member_id=? AND event_id=? AND delivery_state='queued'",
               ('expired' if reason == 'window_expired' else 'cancelled', reason, stamp(now), member, event))
    db.execute('DELETE FROM member_webhook_deliveries WHERE member_id=? AND event_id=?', (member, event))
    return False


def business_reason(row):
    kind, slot = row['trigger_kind'], row['schedule_slot']
    if kind == 'manual_test':
        return 'manual_test'
    if slot == 'weekly_review':
        return 'weekly_merged' if row['event_type'] == 'batch' else 'weekly_ready'
    prefix = 'morning' if slot == 'morning_outlook' else 'evening'
    suffix = ('missing_data' if kind == 'missing_data_reminder' else
              ('partial' if prefix == 'morning' else 'snapshot') if kind == 'window_cutoff_partial' else
              'ready' if prefix == 'morning' else 'updated')
    return prefix + '_' + suffix


class ScheduleEngine:
    def __init__(self, warehouse):
        self.warehouse = warehouse

    def cycle(self):
        try:
            now = self.warehouse.clock()
            with self.warehouse.read_snapshot() as db:
                members = [r[0] for r in db.execute('SELECT member_id FROM member_agent_schedules WHERE enabled=1')]
            if not members:
                return 60
            with self.warehouse.transaction() as db:
                for member in members:
                    self.evaluate(db, member, now)
            return 60
        except (KeyUnavailable, MacConflict, OSError, driver().Error):
            return 60

    def evaluate(self, db, member, now):
        warehouse = self.warehouse
        config = load_schedule(db, member)
        day, zone = today(warehouse, now), ZoneInfo(warehouse.config.timezone)
        if not config['enabled']:
            return
        if db.execute('SELECT 1 FROM member_deletions WHERE member_id=?', (member,)).fetchone():
            cancel_pending(db, member, now, 'member_unavailable')
            return
        # Include yesterday's pending delivery only to cancel it, never to
        # reserve a historical slot or create a historical wakeup.
        for event, hook in db.execute('SELECT event_id,webhook_id FROM member_webhook_deliveries WHERE member_id=?',
                                      (member,)).fetchall():
            guard_delivery(db, warehouse, event, member, hook, now)
        # Candidates have no delivery, but still retain their old local date
        # and timezone snapshot when the warehouse date changes.
        db.execute("UPDATE member_agent_schedule_runs SET delivery_state='expired',reason='window_expired',updated_at=? "
                   "WHERE member_id=? AND delivery_state='queued' AND local_date<>?",
                   (stamp(now), member, day.isoformat()))
        ready, updated = facts(db, warehouse, member, day, now, config)
        for slot in SLOTS:
            if not config[SWITCHES[slot]] or (slot == 'weekly_review' and day.weekday() != 0):
                continue
            rows = {r['schedule_slot']: r for r in run_rows(db, member, day)}
            row = rows.get(slot)
            pending = candidate(db, member, row)
            if row and not pending:
                continue
            start, end, cutoff = window(config, slot, day, zone)
            if pending:
                start, end, _ = window(config, slot, day, ZoneInfo(row['timezone']))
                cutoff = seconds(row['valid_until'])
            if now >= cutoff:
                event = row['event_id'] if row else str(uuid.uuid4())
                put_run(db, warehouse, member, slot, day, now, cutoff, cutoff, event, DUE[slot],
                        'window_cutoff_partial', 'missed_window', state='missed_window')
                continue
            if pending and (quiet(config, day, zone, now) or
                            crossed_quiet(config, zone, seconds(row['created_at']), now)):
                db.execute("UPDATE member_agent_schedule_runs SET delivery_state='cancelled',reason='quiet_hours',updated_at=? "
                           "WHERE member_id=? AND event_id=? AND delivery_state='queued'", (stamp(now),member,row['event_id']))
                continue
            if slot == 'weekly_review' and config['morning_enabled']:
                continue  # Reserved only in the morning freeze transaction.
            result = assess(db, warehouse, member, slot, now, config=config, readiness=ready, updated=updated)
            if result['reason'] not in ('settling', 'morning_ready', 'morning_partial', 'morning_missing_data',
                                         'evening_updated', 'evening_snapshot', 'evening_missing_data', 'weekly_ready'):
                continue
            kind, event_type, reason = qualification(config, slot, ready, updated, now >= end)
            event = row['event_id'] if row else str(uuid.uuid4())
            eligible = seconds(row['eligible_at']) if row else now + 120
            if not result['would_trigger']:
                if row is None:
                    put_run(db, warehouse, member, slot, day, now, eligible, cutoff, event, event_type, kind, reason)
                continue
            if now >= end and row is None:
                eligible = now
            events = result['planned_event_types']
            outer = 'batch' if len(events) > 1 else event_type
            put_run(db, warehouse, member, slot, day, now, eligible, cutoff, event, outer, kind, reason)
            if DUE['weekly_review'] in events and slot == 'morning_outlook':
                put_run(db, warehouse, member, 'weekly_review', day, now, eligible, cutoff, event, outer, kind, 'weekly_merged')
            freeze(db, member, config['webhook_id'], day, now, event, events)


def match_trigger(db, member, event, kind, key, when):
    valid_uuid(event)
    for row in run_rows(db, member, event=event):
        if row['local_date'] != when or row['delivery_state'] == 'missed_window':
            continue
        slot = row['schedule_slot']
        expected_kind = 'monitoring_record' if slot == 'weekly_review' else 'daily_brief'
        expected_key = slot
        if slot == 'weekly_review':
            year, week, _ = (date.fromisoformat(when) - timedelta(days=1)).isocalendar()
            expected_key = f'weekly_review_{year:04d}_W{week:02d}'
        if kind == expected_kind and key == expected_key:
            return row
    raise ScheduleError(409, 'schedule_trigger_mismatch')
