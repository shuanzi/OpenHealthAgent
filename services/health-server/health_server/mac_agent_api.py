"""Member-scoped HTTP and MCP operations over the owner's encrypted store."""

import asyncio
from datetime import date, datetime, time as local_time, timedelta, timezone
import hashlib
import json
import re
from threading import Lock
import time
from urllib.parse import parse_qsl

from starlette.concurrency import run_in_threadpool
from starlette.responses import JSONResponse, Response

from .family_schema import ALLOWED_SAMPLE_METRIC_TYPES
from .insights_engine import (
    VITAL_METRICS, apply_hide_scores_projection, compute_experiment_impacts,
    compute_longevity_summary, compute_sleep_dimensions,
)
from .mac_config import host_authority
from .mac_desktop_read import (
    SAMPLE_METRIC_MAP, DesktopRequestError, DesktopTooLarge, MacDesktopRead, day, iso,
    limit_value, normalized_expr, number, register_sleep_dates, state, valid_record_key,
)
from .mac_family_admin import EXPERIMENT_COLUMNS, member_memory_slug, member_today, stamp, uid
from .mac_store import audit
from .mac_schedules import ScheduleError, business_reason, match_trigger
from .mcp_server import (
    BY_NAME, BY_ROUTE, CORE_METRICS, ENTRY_ID, EXPERIMENT_STATUS, ROUTES, TAG_KEY,
    handle_mcp, rpc_error, rpc_result, tool_result,
)
from .memory_store import (
    MarkdownMemoryStore, MemoryBudgetExceededError, MemoryConflictError, MemoryFormatError,
    MemoryNotFoundError, MemoryValidationError, MemoryWriteTransaction,
)
from .relay_crypto import ProtocolError, canonical, decode_object, unb64
from .summary import BEHAVIOR_LOG_COLUMNS
from .weekly_review import (
    COMPARISON_METRICS, WeeklyReviewRequestError, compute_agent_weekly_context,
    read_weekly_observations, resolve_review_period,
)


PREFIX = b'/agent/v1/'
MAX_BODY = 512 * 1024
SELECTION_KEYS = {'member_id', 'device_id', 'warehouse_id'}
RECORD_COLUMNS = ('record_id', 'record_type', 'local_date', 'record_key', 'title', 'summary_markdown',
                  'payload_json', 'model_label', 'created_at', 'updated_at')
ERRORS = {400: 'invalid_request', 401: 'unauthorized', 403: 'forbidden', 404: 'not_found',
          405: 'method_not_allowed', 503: 'local_storage_unavailable'}
MEMORY_COLUMNS = ('member_slug', 'etag', 'profile', 'active_context', 'expired_pending_count',
                  'freeform_notes_present', 'byte_sizes', 'parse_warnings')
PARAMETERIZED_PATHS = {
    'trends': re.compile(r'trends(?:/([^/]*))?'),
    'samples': re.compile(r'samples(?:/([^/]*))?'),
    'memory/entries/{entry_id}/archive': re.compile(r'memory/entries/([^/]+)/archive'),
    'memory/proposals/{entry_id}/resolve': re.compile(r'memory/proposals/([^/]+)/resolve'),
}
# Value/coverage for a derived metric inherits every listed input metric.
DERIVED_INPUTS = {
    'night_hrv_ms': {'hrv_ms'}, 'lean_mass_kg': {'body_mass_kg', 'body_fat_percentage'},
    'aerobic_zone_minutes': {'heart_rate_bpm'},
    'sleep_duration_h': set(), 'sleep_efficiency_pct': set(), 'sleep_consistency_mad_min': set(),
    'strength_minutes': set(),
}
LONGEVITY_METRICS = {
    'steps', 'stand_hours', 'vo2_max_ml_kg_min', 'exercise_minutes', 'body_mass_kg', 'body_fat_percentage',
    'walking_steadiness_pct', 'walking_speed_mps',
}


def resolve_route(tail):
    for route, pattern in PARAMETERIZED_PATHS.items():
        match = pattern.fullmatch(tail)
        if match:
            return route, match.group(1) or ''
    return (tail, None) if tail in ROUTES and tail not in PARAMETERIZED_PATHS else ('unknown', None)


def is_permitted(metric, metrics):
    return DERIVED_INPUTS.get(metric, {metric}) <= metrics


def header(scope, name):
    return [value for key, value in scope['headers'] if key.lower() == name]


def query_params(raw):
    if len(raw) > 4096 or re.search(rb'%(?![0-9A-Fa-f]{2})', raw):
        raise ProtocolError()
    pairs = parse_qsl(raw.decode('ascii'), keep_blank_values=True, strict_parsing=True,
                      encoding='utf-8', errors='strict', max_num_fields=12)
    params = dict(pairs)
    if len(params) != len(pairs):
        raise ProtocolError()
    return params


def rejects_selection(value):
    stack = [value]
    while stack:
        current = stack.pop()
        if isinstance(current, dict):
            if SELECTION_KEYS & current.keys():
                return True
            stack.extend(current.values())
        elif isinstance(current, list):
            stack.extend(current)
    return False


def parse_utc(value):
    match = re.fullmatch(
        r'([0-9]{4}-[0-9]{2}-[0-9]{2}[Tt][0-9]{2}:[0-9]{2}:[0-9]{2})(?:\.([0-9]+))?(?:[Zz]|\+00:00)', value)
    if not match:
        raise DesktopRequestError()
    second = datetime.fromisoformat(match[1].upper())
    fraction = (match[2] or '').rstrip('0')
    return second, fraction


def sql_utc(value):
    # Fixed calendar prefix and a trimmed fractional suffix let arbitrary
    # RFC 3339 precision compare correctly with stored microsecond samples.
    try:
        parsed = datetime.fromisoformat(value.replace('Z', '+00:00'))
        utc = parsed.astimezone(timezone.utc) if parsed.tzinfo is not None else parsed
        return utc.isoformat(timespec='microseconds')[:26].rstrip('0')
    except (AttributeError, ValueError, OverflowError):
        return None


def week_start(value):
    local = date.fromisoformat(value)
    return (local - timedelta(days=local.weekday())).isoformat()


class MacAgentAPI:
    def __init__(self, warehouse, puller):
        self.warehouse = warehouse
        self.config = warehouse.config
        self.desktop = MacDesktopRead(warehouse, puller)
        self.pending = set()
        self._failure_lock = Lock()
        self.storage_failures = 0

    def allowed_boundary(self, scope):
        hosts = header(scope, b'host')
        origins = header(scope, b'origin')
        try:
            if len(hosts) != 1 or host_authority(hosts[0].decode('ascii'))[0] not in self.config.agent_allowed_hosts:
                return False
        except (ValueError, UnicodeError):
            return False
        return not origins or (self.config.agent_allowed_origin is not None and
                               origins == [self.config.agent_allowed_origin.encode('ascii')])

    @staticmethod
    def authenticate(db, scope):
        values = header(scope, b'authorization')
        if len(values) != 1 or not values[0].startswith(b'Bearer '):
            return None
        try:
            token = unb64(values[0][7:].decode('ascii'), 32)
        except (ValueError, UnicodeError):
            return None
        return db.execute(
            'SELECT t.token_id,t.member_id,t.scopes_json,t.allowed_metrics_json,t.allow_l3_samples,t.can_write_records,'
            'm.slug,m.display_name,t.label '
            'FROM member_agent_tokens t JOIN family_members m USING(member_id) '
            'WHERE t.token_sha256=? AND t.revoked_at IS NULL AND NOT EXISTS '
            '(SELECT 1 FROM member_deletions d WHERE d.member_id=t.member_id)',
            (hashlib.sha256(token).hexdigest(),),
        ).fetchone()

    async def __call__(self, scope, receive, send):
        if scope['type'] != 'http':
            return
        path = scope.get('raw_path', b'')
        if path == b'/healthz':
            if not self.allowed_boundary(scope):
                response = JSONResponse({'error': ERRORS[403]}, 403)
            elif scope['method'] != 'GET':
                response = JSONResponse({'error': ERRORS[405]}, 405)
            elif scope.get('query_string'):
                response = JSONResponse({'error': ERRORS[400]}, 400)
            else:
                response = JSONResponse({'status': 'ok'})
            await self.secure_response(response, scope, receive, send)
            return
        if not path.startswith(PREFIX):
            await self.secure_response(JSONResponse({'error': ERRORS[404]}, 404), scope, receive, send)
            return
        tail = path.removeprefix(PREFIX).decode('ascii', errors='replace')
        action, path_arg = resolve_route(tail)
        tool = BY_ROUTE.get((scope['method'], action))
        failure = None
        raw = b''
        if not self.allowed_boundary(scope):
            failure = 403
        elif action == 'unknown':
            failure = 404
        elif (action == 'mcp' and scope['method'] != 'POST') or (action != 'mcp' and tool is None):
            failure = 405
        else:
            try:
                raw = await self.read_body(scope, receive)
            except (ProtocolError, TimeoutError):
                failure = 400
        request = asyncio.create_task(run_in_threadpool(self.dispatch, scope, action, path_arg, tool, raw, failure))
        self.pending.add(request)
        request.add_done_callback(self.pending.discard)
        response = await asyncio.shield(request)
        if response.status_code == 405 and action == 'mcp':
            response.headers['Allow'] = 'POST'
        await self.secure_response(response, scope, receive, send)

    @staticmethod
    async def secure_response(response, scope, receive, send):
        response.headers['Cache-Control'] = 'no-store'
        response.headers['X-Content-Type-Options'] = 'nosniff'
        await response(scope, receive, send)

    @staticmethod
    async def read_body(scope, receive):
        posting = scope['method'] == 'POST'
        if posting:
            content = header(scope, b'content-type')
            encoding = header(scope, b'content-encoding')
            if (len(content) != 1 or content[0].split(b';', 1)[0].strip().lower() != b'application/json'
                    or encoding not in ([], [b'identity'])):
                raise ProtocolError()
        body = bytearray()
        async with asyncio.timeout(15):
            while True:
                incoming = await receive()
                if incoming['type'] == 'http.disconnect':
                    raise ProtocolError()
                body.extend(incoming.get('body', b''))
                if len(body) > (MAX_BODY if posting else 0):
                    raise ProtocolError()
                if not incoming.get('more_body'):
                    return bytes(body)

    def dispatch(self, scope, action, path_arg, tool, raw, failure):
        if failure is None and self.is_weekly_read(action, raw):
            return self.dispatch_weekly_read(scope, action, path_arg, tool, raw)
        member = token_id = None
        try:
            with MemoryWriteTransaction() as memory_transaction, self.warehouse.transaction() as db:
                credential = self.authenticate(db, scope) if failure != 403 else None
                if credential is not None:
                    token_id, member = credential[:2]
                if failure is None and credential is None:
                    failure = 401
                now = self.warehouse.clock()
                # Reserve the audit row before executing a command. In particular,
                # an unavailable audit table must stop a Markdown write before publication.
                audit(db, f'agent.{action}.pending', now, member=member, token_id=token_id,
                      actor='agent-token', resource='personal-agent')
                audit_row = db.execute('SELECT last_insert_rowid()').fetchone()[0]
                if failure is not None:
                    outcome = failure
                    response = JSONResponse({'error': ERRORS[failure]}, failure)
                else:
                    outcome, action, response = self.process(db, scope, action, path_arg, tool, raw, credential, memory_transaction)
                db.execute('UPDATE audit_log SET action=? WHERE rowid=?', (f'agent.{action}.{outcome}', audit_row))
                if outcome < 400:
                    db.execute('UPDATE member_agent_tokens SET last_used_at=? WHERE token_id=? AND member_id=?',
                               (stamp(now), token_id, member))
            return response
        except Exception:
            # Audit/key/storage failure must never let a data response escape.
            with self._failure_lock:
                self.storage_failures += 1
            return JSONResponse({'error': ERRORS[503]}, 503)

    @staticmethod
    def is_weekly_read(action, raw):
        if action == 'weekly-review-context':
            return True
        if action == 'mcp':
            try:
                body = decode_object(raw, MAX_BODY)
            except (ValueError, RecursionError):
                return False
            params = body.get('params')
            return (body.get('method') == 'tools/call' and isinstance(params, dict)
                    and params.get('name') == 'get_weekly_review_context')
        return False

    def dispatch_weekly_read(self, scope, action, path_arg, tool, raw):
        """Keep the 120-day read and pure calculations outside the owner lock.

        Recheck the credential when committing the single audit row. A revoke
        or permission change during the read discards the prepared response.
        No response escapes if the final authentication/audit transaction fails.
        """
        try:
            identifier = decode_object(raw, MAX_BODY).get('id') if action == 'mcp' else None
            if type(identifier) not in (str, int):
                identifier = None
            with self.warehouse.read_snapshot() as db:
                credential = self.authenticate(db, scope)
                if credential is None:
                    outcome, label, response = 401, action, JSONResponse({'error': ERRORS[401]}, 401)
                else:
                    outcome, label, response = self.process(db, scope, action, path_arg, tool, raw, credential, None,
                                                            defer_weekly_projection=True)
            with self.warehouse.transaction() as db:
                current = self.authenticate(db, scope)
                if credential is not None and current != credential:
                    outcome = 401 if current is None else 403
                    error = {'error': ERRORS[outcome]}
                    response = (JSONResponse(rpc_result(identifier, tool_result(error, is_error=True)))
                                if action == 'mcp' and current is not None else JSONResponse(error, outcome))
                token_id, member = credential[:2] if credential is not None else (None, None)
                if outcome < 400:
                    # Resolve the preference under the same owner transaction
                    # as the final authorization and audit. The snapshot payload
                    # is unprojected so both toggle directions remain lossless.
                    preference = db.execute('SELECT hide_scores_mode FROM member_preferences WHERE member_id=?',
                                            (member,)).fetchone()
                    hidden = bool(preference and preference[0])
                    payload = response['result']['structuredContent'] if action == 'mcp' else response
                    payload['hide_scores_mode'] = hidden
                    payload = apply_hide_scores_projection(payload, hidden)
                    response = JSONResponse(rpc_result(identifier, tool_result(payload)) if action == 'mcp' else payload)
                now = self.warehouse.clock()
                audit(db, f'agent.{label}.{outcome}', now, member=member, token_id=token_id,
                      actor='agent-token', resource='personal-agent')
                if outcome < 400:
                    db.execute('UPDATE member_agent_tokens SET last_used_at=? WHERE token_id=? AND member_id=?',
                               (stamp(now), token_id, member))
            return response
        except Exception:
            with self._failure_lock:
                self.storage_failures += 1
            return JSONResponse({'error': ERRORS[503]}, 503)

    def process(self, db, scope, action, path_arg, tool, raw, credential, memory_transaction, *, defer_weekly_projection=False):
        try:
            params = query_params(scope.get('query_string', b''))
            if scope['method'] == 'POST':
                if params:
                    raise ProtocolError()
                params = decode_object(raw, MAX_BODY)
        except (ValueError, RecursionError):
            if action == 'mcp':
                try:
                    json.loads(raw.decode('utf-8'))
                except (ValueError, RecursionError):
                    return 400, action, JSONResponse(rpc_error(None, -32700, 'Parse error'), 400)
                return 400, action, JSONResponse(rpc_error(None, -32600, 'Invalid Request'), 400)
            return 400, action, JSONResponse({'error': ERRORS[400]}, 400)
        if rejects_selection(params):
            if action == 'mcp':
                rpc_params = params.get('params')
                name = rpc_params.get('name') if isinstance(rpc_params, dict) and params.get('method') == 'tools/call' else None
                label = name if isinstance(name, str) and name in BY_NAME else action
                identifier = params.get('id')
                if type(identifier) not in (str, int):
                    identifier = None
                return 400, label, JSONResponse(rpc_error(identifier, -32602, ERRORS[400]), 400)
            return 400, action, JSONResponse({'error': ERRORS[400]}, 400)

        db.create_function('desktop_member', 0, lambda: credential[1], deterministic=True)
        register_sleep_dates(db, credential[1])
        db.create_function('agent_utc', 1, sql_utc, deterministic=True)
        db.create_function('agent_week_start', 1, week_start, deterministic=True)
        deadline = time.monotonic() + 5
        db.set_progress_handler(lambda: int(time.monotonic() > deadline), 1000)
        try:
            if action == 'mcp':
                outcome, label, body = handle_mcp(
                    params, header(scope, b'mcp-protocol-version'),
                    lambda called, args: self.business(db, called, args, credential, memory_transaction,
                                                       rpc=True, project=not defer_weekly_projection),
                )
                if body is None:
                    return outcome, label, Response(status_code=202)
                if defer_weekly_projection and outcome < 400:
                    return outcome, label, body
                # Version and invalid envelopes are transport failures. RPC
                # responses for recognized IDs stay on JSON-RPC's error channel.
                transport = 400 if outcome == 400 and body.get('error', {}).get('code') == -32600 else 200
                return outcome, label, JSONResponse(body, transport)

            if action in PARAMETERIZED_PATHS:
                key = 'metric_type' if action in ('trends', 'samples') else 'entry_id'
                params = {**params, key: path_arg} if key not in params else None
            outcome, body = self.business(db, tool, params, credential, memory_transaction,
                                          project=not defer_weekly_projection)
            if defer_weekly_projection and outcome < 400:
                return outcome, action, body
            return outcome, action, JSONResponse(body, outcome)
        finally:
            db.set_progress_handler(None, 0)

    def business(self, db, tool, args, credential, memory_transaction, *, rpc=False, project=True):
        status, result = self._business(db, tool, args, credential, memory_transaction, rpc=rpc)
        if project and status < 400 and tool.path in ('brief-context', 'trends', 'sleep', 'workouts', 'samples',
                                         'records', 'longevity', 'experiments', 'experiments/impacts', 'weekly-review-context'):
            result = self.desktop.project_insights(db, result)
        return status, result

    def _business(self, db, tool, args, credential, memory_transaction, *, rpc=False):
        token_id, member, scopes_json, metrics_json, allow_l3, can_write, slug, display, label = credential
        scopes = json.loads(scopes_json)
        allowed_metrics = list(CORE_METRICS) if metrics_json is None else json.loads(metrics_json)
        metrics = set(allowed_metrics)
        try:
            if (not isinstance(args, dict) or not set(tool.required) <= args.keys() <= tool.properties.keys()
                    or rejects_selection(args)):
                raise DesktopRequestError()
            if tool.method == 'GET':
                params = {}
                for name, value in args.items():
                    kind = tool.properties[name]['type']
                    if kind == 'boolean':
                        if rpc and type(value) is bool:
                            params[name] = value
                        elif not rpc and value in ('true', 'false'):
                            params[name] = value == 'true'
                        else:
                            raise DesktopRequestError()
                    elif rpc and kind == 'integer' and type(value) is int:
                        params[name] = str(value)
                    elif isinstance(value, str) and (not rpc or kind == 'string'):
                        params[name] = value
                    else:
                        raise DesktopRequestError()
            else:
                params = args
            metric = params.get('metric_type')
            if metric is not None and metric not in ALLOWED_SAMPLE_METRIC_TYPES:
                raise DesktopRequestError()
            if (tool.scope not in scopes or (tool.scope == 'read:l3' and not allow_l3)
                    or (tool.scope == 'records:write' and not can_write)
                    or (metric is not None and metric not in metrics)):
                return 403, {'error': ERRORS[403]}

            match tool.path:
                case 'profile':
                    preferences = self.desktop.summary_repository(db).get_member_preferences()
                    return 200, dict(member_id=member, slug=slug, display_name=display, timezone=self.config.timezone,
                                     hide_scores_mode=bool(preferences.get('hide_scores_mode')), allowed_metrics=allowed_metrics, capabilities=dict(
                                         scopes=scopes, allow_l3_samples=bool(allow_l3), can_write_records=bool(can_write),
                                         memory_read='memory:read' in scopes, memory_write='memory:write' in scopes))
                case 'freshness':
                    return 200, self.freshness(db, member)
                case 'brief-context':
                    return 200, self.brief_context(db, params, metrics, token_id, 'read:l2' in scopes)
                case 'weekly-review-context':
                    return 200, self.weekly_review_context(db, params, metrics, scopes)
                case 'trends':
                    return 200, self.trend(db, params)
                case 'sleep':
                    selected = day(params['date']) if 'date' in params else None
                    return 200, self.sleep(db, selected)
                case 'workouts':
                    return 200, self.workouts(db, params, metrics, token_id)
                case 'samples':
                    return 200, self.samples(db, member, params)
                case 'records' if tool.method == 'POST':
                    return self.write_record(db, member, token_id, params)
                case 'records':
                    return 200, self.desktop.records(db, params, '/agent/v1/records', token_id=token_id)
                case 'longevity':
                    current = self.request_date(params)
                    return 200, self.longevity(db, current, metrics, self.desktop.summary_repository(db))
                case 'memory' | 'memory/entries' | 'memory/entries/{entry_id}/archive' | 'memory/compact' | 'memory/proposals/{entry_id}/resolve':
                    return self.memory_operation(tool, params, member_memory_slug(db, member), member, label,
                                                 memory_transaction)
                case 'experiments' | 'experiments/impacts':
                    return self.experiments(db, member, metrics, params, impacts=tool.path.endswith('/impacts'))
                case 'behavior-logs':
                    return self.log_behavior(db, member, params)
        except ScheduleError as error:
            return error.status, error.body
        except WeeklyReviewRequestError as error:
            return 400, {'error': ERRORS[400], 'message': str(error)}
        except (ValueError, OverflowError):
            return 400, {'error': ERRORS[400]}
        except DesktopTooLarge:
            return 503, {'error': 'response_too_large'}

    def freshness(self, db, member):
        latest = self.desktop.latest(db)
        committed = db.execute('SELECT MAX(committed_at) FROM rm3_batches WHERE member_id=?', (member,)).fetchone()[0]
        return dict(state='empty' if latest is None else 'has_data', latest_local_date=latest,
                    last_ingested_at=iso(committed), as_of=self.desktop.now)

    def weekly_review_context(self, db, params, metrics, scopes):
        period = resolve_review_period(member_today(self.warehouse), params.get('week_id'))
        start, end = (period.anchor_end - timedelta(days=119)).isoformat(), period.anchor_end.isoformat()
        summaries = self.desktop.summary_repository(db)
        preferences = summaries.get_member_preferences()
        rows = db.execute('SELECT experiment_id,tag_key,target_metric FROM member_experiments '
                          "WHERE member_id=desktop_member() AND status='active' AND started_date<=? "
                          'ORDER BY started_date DESC,experiment_id', (end,))
        experiments = [dict(experiment_id=identifier, tag_key=tag, target_metric=target)
                       for identifier, tag, target in rows if is_permitted(target, metrics)]
        night_metrics = {'hrv_ms'} if is_permitted('night_hrv_ms', metrics) else set()
        permitted = [metric for metric in SAMPLE_METRIC_MAP if metric in metrics]
        nights, daily = read_weekly_observations(db, self.desktop, start, end, permitted, night_metrics)
        training_rows = self.desktop._training_rows(db, start, end)
        workouts = {}
        for stamp, kind, duration, _, _ in training_rows:
            workouts.setdefault(stamp, []).append(dict(workout_type=kind, duration_sec=duration))
        previous_workout_date = None
        if (any(stamp >= period.start.isoformat() for stamp in workouts)
                and not any(stamp < period.start.isoformat() for stamp in workouts)):
            # A return after a break longer than the bulk window still needs
            # its predecessor. Read one indexed scalar, not another history.
            previous_workout_date = db.execute('SELECT MAX(local_date) FROM health_workouts '
                'WHERE member_id=desktop_member() AND is_deleted=0 AND local_date<?', (start,)).fetchone()[0]
        recent_start = (period.anchor_end - timedelta(days=29)).isoformat()
        can_use_zones = ('heart_rate_bpm' in metrics
                        and (preferences.get('max_hr_override') is not None or preferences.get('age_years') is not None)
                        and any(stamp < recent_start for stamp in workouts)
                        and any(stamp >= recent_start for stamp in workouts))
        aerobic = {}
        if can_use_zones:
            samples = self.desktop.workout_samples(db, [(row[3], row[4]) for row in training_rows], preferences)
            _, _, aerobic = self.desktop.training_history(db, start, end, preferences,
                                                          rows=training_rows, window_samples=samples)
        logs = summaries.get_behavior_logs((period.anchor_end - timedelta(days=90)).isoformat(), end) if experiments else []
        register_sleep_dates(db, summaries.member_id, start, end)
        # Freshness is scoped to visible facts as well as the response values;
        # a later batch containing only unauthorized samples cannot move it.
        queries, args = [], []
        for metric in permitted:
            queries.append('SELECT MAX(updated_at) updated_at FROM health_samples WHERE member_id=desktop_member() '
                           'AND metric_type=? AND is_deleted=0 AND local_date BETWEEN ? AND ?')
            args.extend((metric, start, end))
        queries.extend(('SELECT MAX(updated_at) updated_at FROM health_sleep_segments WHERE member_id=desktop_member() '
                        'AND is_deleted=0 AND end_time_utc>=? AND end_time_utc<? AND local_date<=? '
                        'AND desktop_sleep_date(id,local_date,metadata_json) BETWEEN ? AND ?',
                        'SELECT MAX(updated_at) FROM health_workouts WHERE member_id=desktop_member() '
                        'AND is_deleted=0 AND local_date BETWEEN ? AND ?'))
        sleep_lower = (date.fromisoformat(max(start, '0001-01-03')) - timedelta(days=2)).isoformat()
        sleep_upper = date.fromordinal(min(date.max.toordinal(), period.anchor_end.toordinal() + 2)).isoformat() + '~'
        args.extend((sleep_lower, sleep_upper, end, start, end, start, end))
        latest = db.execute('SELECT MAX(updated_at) FROM (' + ' UNION ALL '.join(queries) + ')', args).fetchone()[0]
        result = compute_agent_weekly_context(period, daily, metrics=metrics, scopes=scopes, timezone=self.config.timezone,
            preferences=preferences, nights=nights, workouts=workouts, experiments=experiments, behavior_logs=logs,
            permitted_metrics=[metric for metric in COMPARISON_METRICS if is_permitted(metric, metrics)],
            aerobic=aerobic, last_ingested_at=iso(latest), previous_workout_date=previous_workout_date)
        for dimension in result['longevity_summary']['dimensions']:
            dimension['factors'] = [factor for factor in dimension['factors'] if is_permitted(factor['metric'], metrics)]
            dimension['coverage']['partial'] = any(not (factor['slow_observed_days'] and factor['recent_observed_days'])
                                                   for factor in dimension['factors'])
            if dimension.get('aerobic_minutes_basis') == 'exercise_minutes_estimate' and 'exercise_minutes' not in metrics:
                dimension['aerobic_minutes_basis'] = None
        return result

    def request_date(self, params, key='date'):
        if key in params:
            return date.fromisoformat(day(params[key]))
        return member_today(self.warehouse)

    def longevity(self, db, current, metrics, summaries, *, context=None):
        today = current.isoformat()
        start = (current - timedelta(days=119)).isoformat()
        if context is None:
            nights, observations = summaries.get_insight_observations(max(start, '0001-01-02'), today)
            preferences = summaries.get_member_preferences()
            training = self.training_history(db, start, today, metrics, preferences)
        else:
            nights, observations, preferences, training = context
        workouts, _, aerobic = training
        _, daily = self.desktop.insight_metrics(db, start, today, LONGEVITY_METRICS & metrics)
        for when, row in observations.items():
            daily.setdefault(when, {}).update({key: value for key, value in row.items() if is_permitted(key, metrics)})
        for when, minutes in aerobic.items():
            daily.setdefault(when, {})['aerobic_zone_minutes'] = minutes
        result = compute_longevity_summary(
            today, daily, sleep_by_date=nights, workouts_by_date=workouts,
            elder_mobility_enabled=bool(preferences.get('elder_mobility_enabled')),
            health_age_opt_in=bool(preferences.get('health_age_opt_in')), age_years=preferences.get('age_years'),
            sleep_target_min=preferences.get('sleep_target_min'), step_target=preferences.get('step_target'),
        )
        for dimension in result['dimensions']:
            factors = [factor for factor in dimension['factors'] if is_permitted(factor['metric'], metrics)]
            dimension['factors'] = factors
            dimension['coverage']['partial'] = any(
                not (factor['slow_observed_days'] and factor['recent_observed_days']) for factor in factors
            )
            if dimension.get('aerobic_minutes_basis') == 'exercise_minutes_estimate' and 'exercise_minutes' not in metrics:
                dimension['aerobic_minutes_basis'] = None
        return result

    def brief_context(self, db, params, metrics, token_id, read_l2):
        current = self.request_date(params)
        previous = current - timedelta(days=1)
        today, yesterday = current.isoformat(), previous.isoformat()
        permitted = [metric for metric in SAMPLE_METRIC_MAP if metric in metrics]
        projections = [[], []]
        baselines = []
        for metric in permitted:
            earliest = date.fromordinal(max(1, current.toordinal() - 28)).isoformat()
            points = self.desktop._aggregates(db, metric, earliest, today)
            value = points.get(today, {}).get('value')
            for projection, when in zip(projections, (today, yesterday)):
                observed = points.get(when, {}).get('value')
                projection.append(dict(metric_type=metric, unit=SAMPLE_METRIC_MAP[metric][3],
                                       value=observed, state=state(observed)))
            for window in (7, 28):
                start = date.fromordinal(max(1, current.toordinal() - window)).isoformat()
                values = [point['value'] for when, point in points.items()
                          if start <= when <= yesterday and point['value'] is not None]
                mean = sum(values) / len(values) if values else None
                baselines.append({'metric_type': metric, 'window_days': window, 'from': start, 'to': yesterday,
                                  'observed_days': len(values), 'mean': mean,
                                  'delta': value - mean if value is not None and mean is not None else None})

        def summary(when, rows):
            coverage = dict(observed_metric_count=sum(row['value'] is not None for row in rows),
                            allowed_metric_count=len(permitted))
            return dict(local_date=when, coverage=coverage, metrics=rows)

        sleep, workouts = None, []
        if read_l2:
            latest = self.sleep_date(db, before=today)
            if latest is not None:
                rows = self.desktop._sleep_rows(db, latest, latest, valid_only=True)
                sleep = {'attributed_local_date': latest, **self.desktop._sleep_summary(rows)}
            workouts = self.workouts(db, {'to': today, 'limit': '3'}, metrics, token_id, include_acwr=False)['items']
        result = dict(date=today, timezone=self.config.timezone, today=summary(today, projections[0]),
                      yesterday=summary(yesterday, projections[1]), baselines=baselines,
                      recent_sleep=sleep, recent_workouts=workouts)
        if current.toordinal() <= 119:
            # A 120-day window cannot be represented before this calendar date.
            # Preserve the original projections for historical queries.
            return result | dict(night_hrv=None, readiness=None, sleep_dimensions=None, derived_insights=[],
                                 vitals_cluster_status=None, acwr_7d_28d=None, longevity_teaser=None)
        summaries = self.desktop.summary_repository(db)
        preferences = summaries.get_member_preferences()
        start = (current - timedelta(days=119)).isoformat()
        nights, observations = summaries.get_insight_observations(max(start, '0001-01-02'), today)
        observations = {when: {key: value for key, value in row.items() if is_permitted(key, metrics)}
                        for when, row in observations.items()}
        insights = summaries._daily_insights(today, nights, observations, preferences)
        readiness = insights['readiness']
        excluded_factors = {factor for factor, metric in (('night_hrv', 'hrv_ms'), ('resting_hr', 'resting_heart_rate_bpm'))
                            if metric not in metrics}
        readiness['factors'] = [factor for factor in readiness['factors'] if factor['factor_key'] not in excluded_factors]
        readiness['coverage']['core_factors_total'] = len(readiness['factors'])
        cluster = insights['vitals_cluster']
        cluster['coverage']['vitals_total'] = sum(is_permitted(metric, metrics) for metric in VITAL_METRICS)
        training = self.training_history(db, start, today, metrics, preferences)
        longevity = self.longevity(db, current, metrics, summaries, context=(nights, observations, preferences, training))
        return result | dict(night_hrv=insights['night_hrv'] if 'hrv_ms' in metrics else None,
                             readiness=readiness, sleep_dimensions=insights['sleep_dimensions'],
                             derived_insights=insights['derived_insights'], vitals_cluster_status=cluster,
                             acwr_7d_28d=self.desktop.acwr(today, training[1]),
                             longevity_teaser=self.desktop.longevity_teaser(longevity))

    def trend(self, db, args):
        params = dict(args)
        metric = params.pop('metric_type')
        grain = params.pop('grain', 'day')
        if grain == 'day':
            return self.desktop.trend(db, metric, params)
        if grain != 'week':
            raise DesktopRequestError()
        clause, values = self.desktop.date_filter(params, 'local_date')
        limit = limit_value(params, 30, 365)
        start, end = params.get('from'), params.get('to')
        if start and end:
            oldest, newest = map(date.fromisoformat, (week_start(start), week_start(end)))
            count = min(limit, (newest - oldest).days // 7 + 1)
            weeks = [(newest - timedelta(weeks=offset)).isoformat() for offset in reversed(range(count))]
        else:
            weeks = [row[0] for row in db.execute(
                'SELECT DISTINCT agent_week_start(local_date) AS bucket FROM health_samples '
                'WHERE member_id=desktop_member() AND metric_type=? AND is_deleted=0' + clause +
                ' ORDER BY bucket DESC LIMIT ?', [metric, *values, limit],
            )][::-1]
        result = self.desktop.trend_metadata(metric)
        result.update(grain='week', aggregation_label='每周累计' if SAMPLE_METRIC_MAP[metric][5] == 'SUM' else '每日值周平均',
                      points=[])
        if not weeks:
            return result
        last_week = date.fromisoformat(weeks[-1])
        last_day = date.fromordinal(min(date.max.toordinal(), last_week.toordinal() + 6)).isoformat()
        rows = self.desktop._aggregates(db, metric, max(start or weeks[0], weeks[0]), min(end or last_day, last_day))
        buckets = {week: [] for week in weeks}
        for when, point in rows.items():
            if point['value'] is not None:
                buckets[week_start(when)].append(point)
        for week, points in buckets.items():
            observed = [point['value'] for point in points]
            value = sum(observed) if observed else None
            if value is not None and SAMPLE_METRIC_MAP[metric][5] != 'SUM':
                value /= len(observed)
            year, week_number, _ = date.fromisoformat(week).isocalendar()
            result['points'].append(dict(
                week_id=f'{year:04d}-W{week_number:02d}', local_date=week, state=state(value), value=value,
                min_value=min((p['min_value'] for p in points), default=None),
                max_value=max((p['max_value'] for p in points), default=None),
                sample_count=sum(p['sample_count'] for p in points),
            ))
        return result

    @staticmethod
    def sleep_date(db, *, before=None):
        clause = ' AND desktop_sleep_date(id,local_date,metadata_json)<=?' if before else ''
        return db.execute(
            'SELECT MAX(desktop_sleep_date(id,local_date,metadata_json)) FROM health_sleep_segments '
            'WHERE member_id=desktop_member() AND is_deleted=0 AND agent_utc(end_time_utc)>agent_utc(start_time_utc)' + clause,
            (before,) if before else (),
        ).fetchone()[0]

    def sleep(self, db, selected):
        selected = selected or self.sleep_date(db)
        rows = self.desktop._sleep_rows(db, selected, selected, valid_only=True) if selected is not None else []
        keys = ('stage', 'start_time_local', 'end_time_local', 'duration_minutes', 'attributed_local_date')
        segments = [{key: row[key] for key in keys} for row in self.desktop.sleep_segments(rows)]
        summaries = self.desktop.summary_repository(db)
        current = date.fromisoformat(selected) if selected is not None else self.request_date({})
        dimensions = None
        if current.toordinal() > 28:
            target = summaries.get_member_preferences().get('sleep_target_min')
            start = (current - timedelta(days=28)).isoformat()
            nights = summaries._sleep_nights(db, max(start, '0001-01-02'), current.isoformat())
            dimensions = compute_sleep_dimensions(current, nights, sleep_target_min=target)
        return dict(attributed_local_date=selected, summary=self.desktop._sleep_summary(rows), segments=segments,
                    sleep_dimensions=dimensions)

    def workouts(self, db, params, metrics, token_id, *, include_acwr=True):
        response = self.desktop.workouts(db, params, '/agent/v1/workouts', token_id=token_id)
        preferences = self.desktop.summary_repository(db).get_member_preferences()
        optional_metrics = {'total_energy_kcal': 'active_energy_kcal', 'distance_m': 'walking_running_distance_m',
                            'avg_heart_rate_bpm': 'heart_rate_bpm', 'max_heart_rate_bpm': 'heart_rate_bpm'}
        read_hr = 'heart_rate_bpm' in metrics
        read_effort = 'workout_effort_score' in metrics
        for item in response['items']:
            for key in ('row_cursor_id', 'source_name', 'is_deleted'):
                del item[key]
            for field, metric in optional_metrics.items():
                if metric not in metrics:
                    item[field] = None
            zones = self.desktop.workout_insights(
                db, item['start_time_local'], item['end_time_local'], preferences if read_hr else {},
                include_effort=read_effort,
            )
            item.update(hr_zones_minutes=zones['hr_zones_minutes'], training_load=zones['training_load'],
                        estimated_hr_max=zones['estimated_hr_max'] if read_hr else None,
                        workout_effort_score=zones['workout_effort_score'],
                        training_status=zones['status'], training_coverage=zones['coverage'] if read_hr else None,
                        training_load_method=zones.get('load_method'))
        if include_acwr:
            current = self.request_date(params, 'to')
            start = date.fromordinal(max(1, current.toordinal() - 27)).isoformat()
            today = current.isoformat()
            loads = self.training_history(db, start, today, metrics, preferences)[1] if read_hr else {}
            response['acwr_7d_28d'] = self.desktop.acwr(today, loads)
        return response

    def training_history(self, db, start, end, metrics, preferences):
        return self.desktop.training_history(db, start, end, preferences if 'heart_rate_bpm' in metrics else {})

    def memory_operation(self, tool, params, slug, member, label, transaction):
        if any(type(value) is not (bool if key == 'include_expired' else str) for key, value in params.items()):
            raise DesktopRequestError()
        if '{entry_id}' in tool.path and not re.fullmatch(ENTRY_ID['pattern'], params['entry_id']):
            raise DesktopRequestError()
        today = self.request_date({})
        store = MarkdownMemoryStore(self.config.resolve_memory_root())
        # Token labels may contain spaces and Unicode. The Markdown protocol
        # stores a source identifier with ASCII letters, numbers, '-' and '_'.
        source_label = re.sub(r'[^A-Za-z0-9_-]+', '_', label).strip('_') or 'personal'
        try:
            if tool.method == 'GET':
                memory = store.get_member_memory(slug, today=today, member_id=member,
                                                 fail_closed_on_corrupt=True, **params)
                return 200, {key: memory[key] for key in MEMORY_COLUMNS}
            operation = getattr(store, tool.name)
            result = operation(slug, today=today, source=f'agent:{source_label}', member_id=member,
                               transaction=transaction, **params)
            if tool.name == 'archive_memory_entry':
                return 200, dict(archived_entry_id=params['entry_id'], archive_file=f"archive/{result['archive_month']}.md",
                                 new_etag=result['new_etag'], revision=result['revision'])
            status = 201 if tool.name == 'upsert_memory_entry' and 'entry_id' not in params else 200
            return status, {key: value for key, value in result.items() if key not in ('disk_path', 'changelog_preview')}
        except MemoryConflictError as error:
            return 409, {'error': 'memory_etag_conflict', 'current_etag': error.current_etag}
        except MemoryBudgetExceededError:
            return 400, {'error': 'memory_budget_exceeded'}
        except MemoryValidationError as error:
            return 400, {'error': error.code}
        except MemoryFormatError:
            return 422, {'error': 'memory_format_corrupted'}
        except MemoryNotFoundError:
            return 404, {'error': 'not_found'}

    def experiments(self, db, member, metrics, params, *, impacts):
        current = self.request_date(params)
        status, selected = params.get('status'), params.get('experiment_id')
        if status is not None and status not in EXPERIMENT_STATUS['enum']:
            raise DesktopRequestError()
        conditions, values = ['member_id=?'], [member]
        if status is not None:
            conditions.append('status=?')
            values.append(status)
        if selected is not None:
            conditions.append('experiment_id=?')
            values.append(selected)
        rows = db.execute(
            'SELECT ' + ','.join(EXPERIMENT_COLUMNS) + ' FROM member_experiments WHERE '
            + ' AND '.join(conditions) + ' ORDER BY started_date DESC,experiment_id', values,
        )
        experiments = [dict(zip(EXPERIMENT_COLUMNS, row)) for row in rows if is_permitted(row[3], metrics)]
        if not experiments:
            return (404, {'error': 'not_found'}) if selected is not None else (200, {'items': []})

        start = (current - timedelta(days=90)).isoformat()
        today = current.isoformat()
        targets = {experiment['target_metric'] for experiment in experiments}
        _, daily = self.desktop.insight_metrics(db, start, today, targets)
        items = []
        statistics = {}
        logs = self.desktop.summary_repository(db).get_behavior_logs(start, today)
        for experiment in experiments:
            tag, target = experiment['tag_key'], experiment['target_metric']
            key = (tag, target)
            if key not in statistics:
                statistics[key] = compute_experiment_impacts(current, logs, daily, target_metric=target, tag_key=tag)
            impact = statistics[key]
            if impacts:
                items.append(dict(experiment_id=experiment['experiment_id'], **impact))
            else:
                items.append(dict(**experiment, yes_count=impact['yes_count'], no_count=impact['no_count'],
                                  min_required=impact['coverage']['minimum_per_group']))
        return 200, {'items': items}

    def log_behavior(self, db, member, body):
        when, tag, occurred = day(body['local_date']), body['tag_key'], body['occurred']
        value, logged_time = body.get('value_text'), body.get('logged_time_local')
        if (not isinstance(tag, str) or not re.fullmatch(TAG_KEY['pattern'], tag)
                or type(occurred) is not bool or ('value_text' in body and not isinstance(value, str))
                or body.get('source', 'agent_chat') != 'agent_chat'):
            raise DesktopRequestError()
        if 'logged_time_local' in body:
            if not isinstance(logged_time, str) or not re.fullmatch(r'[0-9]{2}:[0-9]{2}(?::[0-9]{2}(?:\.[0-9]{1,6})?)?', logged_time):
                raise DesktopRequestError()
            local_time.fromisoformat(logged_time)
        log_id, now = uid(), stamp(self.warehouse.clock())
        columns = ','.join(BEHAVIOR_LOG_COLUMNS)
        db.execute(
            f"INSERT INTO member_behavior_logs(member_id,{columns}) VALUES (?,?,?,?,?,?,?,'agent_chat',?,?) "
            'ON CONFLICT(member_id,local_date,tag_key) DO UPDATE SET occurred=excluded.occurred,'
            'value_text=excluded.value_text,logged_time_local=excluded.logged_time_local,source=excluded.source,'
            'updated_at=excluded.updated_at WHERE member_behavior_logs.occurred IS NOT excluded.occurred '
            'OR member_behavior_logs.value_text IS NOT excluded.value_text '
            'OR member_behavior_logs.logged_time_local IS NOT excluded.logged_time_local '
            'OR member_behavior_logs.source IS NOT excluded.source',
            (member, log_id, when, tag, int(occurred), value, logged_time, now, now),
        )
        row = db.execute(f'SELECT {columns} FROM member_behavior_logs WHERE member_id=? AND local_date=? AND tag_key=?',
                         (member, when, tag)).fetchone()
        projection = dict(zip(BEHAVIOR_LOG_COLUMNS, row))
        projection['occurred'] = bool(projection['occurred'])
        return (201 if row[0] == log_id else 200), projection

    @staticmethod
    def samples(db, member, params):
        (start, start_fraction), (end, end_fraction) = (parse_utc(params[name]) for name in ('start', 'end'))
        duration = end - start
        if ((end, end_fraction) <= (start, start_fraction) or duration > timedelta(hours=24)
                or (duration == timedelta(hours=24) and end_fraction > start_fraction)):
            raise DesktopRequestError()
        limit = limit_value(params, 50, 200)
        metric = params['metric_type']
        lower = start.isoformat() + '.' + start_fraction
        upper = end.isoformat() + '.' + end_fraction
        rows = db.execute(
            f'SELECT start_time_utc,end_time_utc,local_date,{normalized_expr(metric)} FROM health_samples '
            'WHERE member_id=? AND metric_type=? AND is_deleted=0 AND start_time_utc>=? AND start_time_utc<? '
            'AND agent_utc(start_time_utc)>=? AND agent_utc(start_time_utc)<? '
            'ORDER BY agent_utc(start_time_utc) DESC,id DESC LIMIT ?',
            (member, metric, lower[:19], upper[:19] + '~', lower, upper, limit + 1),
        ).fetchall()
        items = [dict(start_time_utc=iso(begin), end_time_utc=iso(finish), local_date=when, value=number(value),
                      normalized_unit=SAMPLE_METRIC_MAP[metric][3]) for begin, finish, when, value in rows[:limit]]
        return dict(metric_type=metric, items=items, truncated=len(rows) > limit)

    def write_record(self, db, member, token_id, body):
        kind, when = body['record_type'], day(body['local_date'])
        key = body.get('record_key', 'default')
        title, summary = body['title'], body['summary_markdown']
        payload, model = body.get('payload_json', {}), body.get('model_label')
        if (kind not in ('daily_brief', 'monitoring_record')
                or not valid_record_key(key)
                or not isinstance(title, str) or not 1 <= len(title.strip()) <= 160
                or not isinstance(summary, str) or len(summary.encode('utf-8')) > 16384
                or not isinstance(payload, dict)
                or (model is not None and (not isinstance(model, str) or len(model) > 120))):
            raise DesktopRequestError()
        encoded = canonical(payload)
        if len(encoded) > 32768:
            raise DesktopRequestError()
        trigger = None
        if 'trigger_event_id' in payload:
            trigger = match_trigger(db, member, payload['trigger_event_id'], kind, key, when)
        values = (title.strip(), summary, encoded.decode('utf-8'), model)
        lookup = (member, kind, when, key)
        columns = ','.join(RECORD_COLUMNS)
        row = db.execute(f'SELECT {columns} FROM member_agent_records '
                         'WHERE member_id=? AND record_type=? AND local_date=? AND record_key=?', lookup).fetchone()
        now = stamp(self.warehouse.clock())
        record_changed = row is None
        if row is None:
            row = (uid(), kind, when, key, *values, now, now)
            db.execute(f'INSERT INTO member_agent_records({columns},member_id,created_by_token_id) '
                       'VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', (*row, member, token_id))
            outcome = 201
        else:
            outcome = 200
            previous = (*row[4:6], canonical(json.loads(row[6])).decode('utf-8'), row[7])
            if previous != values:
                record_changed = True
                old = datetime.fromisoformat(iso(row[9]).replace('Z', '+00:00'))
                current = datetime.fromisoformat(now.replace('Z', '+00:00'))
                if current <= old:
                    now = (old + timedelta(microseconds=1)).isoformat().replace('+00:00', 'Z')
                db.execute('UPDATE member_agent_records SET title=?,summary_markdown=?,payload_json=?,model_label=?,'
                           'updated_at=? WHERE member_id=? AND record_id=?', (*values, now, member, row[0]))
                row = (*row[:4], *values, row[8], now)
        response = dict(zip(RECORD_COLUMNS, row))
        response['payload_json'] = json.loads(response['payload_json'])
        if trigger is not None and (trigger['delivery_state'] != 'archived' or trigger['record_id'] != row[0]):
            db.execute("UPDATE member_agent_schedule_runs SET delivery_state='archived',record_id=?,updated_at=?,reason=? "
                       'WHERE member_id=? AND schedule_slot=? AND local_date=? AND event_id=?',
                       (row[0], now, business_reason(trigger), member, trigger['schedule_slot'], when, payload['trigger_event_id']))
            audit(db, 'agent.schedule.archived', self.warehouse.clock(), personal=True, member=member,
                  resource='agent-schedule')
        if record_changed:
            from .mac_daily import mark_dirty
            mark_dirty(db, member, int(self.warehouse.clock()))
        return outcome, response
