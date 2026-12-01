"""Member-scoped HTTP and MCP operations over the owner's encrypted store."""

import asyncio
from datetime import date, datetime, timedelta, timezone
import hashlib
import json
import re
from threading import Lock
import time
from urllib.parse import parse_qsl
from zoneinfo import ZoneInfo

from starlette.concurrency import run_in_threadpool
from starlette.responses import JSONResponse, Response

from .mac_config import host_authority
from .mac_desktop_read import (
    METRIC_MAP, DesktopRequestError, DesktopTooLarge, MacDesktopRead, day, iso,
    limit_value, normalized_expr, number, sleep_date, state,
)
from .mac_family_admin import stamp, uid
from .mac_store import audit
from .mcp_server import BY_NAME, BY_ROUTE, ROUTES, handle_mcp, rpc_error
from .relay_crypto import ProtocolError, canonical, decode_object, unb64


PREFIX = b'/agent/v1/'
MAX_BODY = 512 * 1024
SELECTION_KEYS = {'member_id', 'device_id', 'warehouse_id'}
RECORD_COLUMNS = ('record_id', 'record_type', 'local_date', 'record_key', 'title', 'summary_markdown',
                  'payload_json', 'model_label', 'created_at', 'updated_at')
ERRORS = {400: 'invalid_request', 401: 'unauthorized', 403: 'forbidden', 404: 'not_found',
          405: 'method_not_allowed', 503: 'local_storage_unavailable'}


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
    if isinstance(value, dict):
        return bool(SELECTION_KEYS & value.keys()) or any(rejects_selection(item) for item in value.values())
    if isinstance(value, list):
        return any(rejects_selection(item) for item in value)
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
        self.timezone = ZoneInfo(self.config.timezone)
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
            'm.slug,m.display_name FROM member_agent_tokens t JOIN family_members m USING(member_id) '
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
        route, _, metric = tail.partition('/')
        tool = BY_ROUTE.get((scope['method'], route))
        single = '/' not in tail
        action = route if route in ROUTES else 'unknown'
        failure = None
        raw = b''
        if not self.allowed_boundary(scope):
            failure = 403
        elif route not in ROUTES or (route not in ('trends', 'samples') and not single):
            failure = 404
        elif (route == 'mcp' and scope['method'] != 'POST') or (route != 'mcp' and tool is None):
            failure = 405
        else:
            try:
                raw = await self.read_body(scope, receive)
            except (ProtocolError, TimeoutError):
                failure = 400
        request = asyncio.create_task(run_in_threadpool(self.dispatch, scope, action, metric, tool, raw, failure))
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

    def dispatch(self, scope, action, metric, tool, raw, failure):
        member = token_id = None
        try:
            with self.warehouse.transaction() as db:
                credential = self.authenticate(db, scope) if failure != 403 else None
                if credential is not None:
                    token_id, member = credential[:2]
                if failure is None and credential is None:
                    failure = 401
                if failure is not None:
                    outcome = failure
                    response = JSONResponse({'error': ERRORS[failure]}, failure)
                else:
                    outcome, action, response = self.process(db, scope, action, metric, tool, raw, credential)
                now = self.warehouse.clock()
                audit(db, f'agent.{action}.{outcome}', now, member=member, token_id=token_id,
                      actor='agent-token', resource='personal-agent')
                if outcome < 400:
                    db.execute('UPDATE member_agent_tokens SET last_used_at=? WHERE token_id=? AND member_id=?',
                               (stamp(now), token_id, member))
            return response
        except Exception:
            # Audit/key/storage failure must never let a data response escape.
            with self._failure_lock:
                self.storage_failures += 1
            return JSONResponse({'error': ERRORS[503]}, 503)

    def process(self, db, scope, action, metric, tool, raw, credential):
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
        db.create_function('desktop_sleep_date', 2, sleep_date, deterministic=True)
        db.create_function('agent_utc', 1, sql_utc, deterministic=True)
        db.create_function('agent_week_start', 1, week_start, deterministic=True)
        deadline = time.monotonic() + 5
        db.set_progress_handler(lambda: int(time.monotonic() > deadline), 1000)
        try:
            if action == 'mcp':
                outcome, label, body = handle_mcp(
                    params, header(scope, b'mcp-protocol-version'),
                    lambda called, args: self.business(db, called, args, credential, rpc=True),
                )
                if body is None:
                    return outcome, label, Response(status_code=202)
                # Version and invalid envelopes are transport failures. RPC
                # responses for recognized IDs stay on JSON-RPC's error channel.
                transport = 400 if outcome == 400 and body.get('error', {}).get('code') == -32600 else 200
                return outcome, label, JSONResponse(body, transport)

            if action in ('trends', 'samples'):
                params = {**params, 'metric_type': metric} if 'metric_type' not in params else None
            outcome, body = self.business(db, tool, params, credential)
            return outcome, action, JSONResponse(body, outcome)
        finally:
            db.set_progress_handler(None, 0)

    def business(self, db, tool, args, credential, *, rpc=False):
        token_id, member, scopes_json, metrics_json, allow_l3, can_write, slug, display = credential
        scopes = json.loads(scopes_json)
        metrics = list(METRIC_MAP) if metrics_json is None else json.loads(metrics_json)
        try:
            if (not isinstance(args, dict) or not set(tool.required) <= args.keys() <= tool.properties.keys()
                    or rejects_selection(args)):
                raise DesktopRequestError()
            if tool.method == 'GET':
                params = {}
                for name, value in args.items():
                    if rpc and tool.properties[name]['type'] == 'integer' and type(value) is int:
                        params[name] = str(value)
                    elif isinstance(value, str) and (not rpc or tool.properties[name]['type'] == 'string'):
                        params[name] = value
                    else:
                        raise DesktopRequestError()
            else:
                params = args
            metric = params.get('metric_type')
            if metric is not None and metric not in METRIC_MAP:
                raise DesktopRequestError()
            if (tool.scope not in scopes or (tool.scope == 'read:l3' and not allow_l3)
                    or (tool.scope == 'records:write' and not can_write)
                    or (metric is not None and metric not in metrics)):
                return 403, {'error': ERRORS[403]}

            match tool.path:
                case 'profile':
                    return 200, dict(member_id=member, slug=slug, display_name=display, timezone=self.config.timezone,
                                     allowed_metrics=metrics, capabilities=dict(scopes=scopes, allow_l3_samples=bool(allow_l3),
                                                                                can_write_records=bool(can_write)))
                case 'freshness':
                    return 200, self.freshness(db, member)
                case 'brief-context':
                    return 200, self.brief_context(db, params, metrics, token_id, 'read:l2' in scopes)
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
        except (ValueError, OverflowError):
            return 400, {'error': ERRORS[400]}
        except DesktopTooLarge:
            return 503, {'error': 'response_too_large'}

    def freshness(self, db, member):
        latest = self.desktop.latest(db)
        committed = db.execute('SELECT MAX(committed_at) FROM rm3_batches WHERE member_id=?', (member,)).fetchone()[0]
        return dict(state='empty' if latest is None else 'has_data', latest_local_date=latest,
                    last_ingested_at=iso(committed), as_of=self.desktop.now)

    def brief_context(self, db, params, metrics, token_id, read_l2):
        current = (date.fromisoformat(day(params['date'])) if 'date' in params
                   else datetime.fromtimestamp(self.warehouse.clock(), self.timezone).date())
        previous = current - timedelta(days=1)
        today, yesterday = current.isoformat(), previous.isoformat()
        permitted = [metric for metric in METRIC_MAP if metric in metrics]
        projections = [[], []]
        baselines = []
        for metric in permitted:
            earliest = date.fromordinal(max(1, current.toordinal() - 28)).isoformat()
            points = self.desktop._aggregates(db, metric, earliest, today)
            value = points.get(today, {}).get('value')
            for projection, when in zip(projections, (today, yesterday)):
                observed = points.get(when, {}).get('value')
                projection.append(dict(metric_type=metric, unit=METRIC_MAP[metric][3],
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
            workouts = self.workouts(db, {'to': today, 'limit': '3'}, metrics, token_id)['items']
        return dict(date=today, timezone=self.config.timezone, today=summary(today, projections[0]),
                    yesterday=summary(yesterday, projections[1]), baselines=baselines,
                    recent_sleep=sleep, recent_workouts=workouts)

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
        result.update(grain='week', aggregation_label='每周累计' if METRIC_MAP[metric][5] == 'SUM' else '每日值周平均',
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
            if value is not None and METRIC_MAP[metric][5] != 'SUM':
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
        clause = ' AND desktop_sleep_date(local_date,metadata_json)<=?' if before else ''
        return db.execute(
            'SELECT MAX(desktop_sleep_date(local_date,metadata_json)) FROM health_sleep_segments '
            'WHERE member_id=desktop_member() AND is_deleted=0 AND agent_utc(end_time_utc)>agent_utc(start_time_utc)' + clause,
            (before,) if before else (),
        ).fetchone()[0]

    def sleep(self, db, selected):
        selected = selected or self.sleep_date(db)
        rows = self.desktop._sleep_rows(db, selected, selected, valid_only=True) if selected is not None else []
        keys = ('stage', 'start_time_local', 'end_time_local', 'duration_minutes', 'attributed_local_date')
        segments = [{key: row[key] for key in keys} for row in self.desktop.sleep_segments(rows)]
        return dict(attributed_local_date=selected, summary=self.desktop._sleep_summary(rows), segments=segments)

    def workouts(self, db, params, metrics, token_id):
        response = self.desktop.workouts(db, params, '/agent/v1/workouts', token_id=token_id)
        optional_metrics = {'total_energy_kcal': 'active_energy_kcal', 'distance_m': 'walking_running_distance_m',
                            'avg_heart_rate_bpm': 'heart_rate_bpm', 'max_heart_rate_bpm': 'heart_rate_bpm'}
        for item in response['items']:
            for key in ('row_cursor_id', 'source_name', 'is_deleted'):
                del item[key]
            for field, metric in optional_metrics.items():
                if metric not in metrics:
                    item[field] = None
        return response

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
                      normalized_unit=METRIC_MAP[metric][3]) for begin, finish, when, value in rows[:limit]]
        return dict(metric_type=metric, items=items, truncated=len(rows) > limit)

    def write_record(self, db, member, token_id, body):
        kind, when = body['record_type'], day(body['local_date'])
        key = body.get('record_key', 'default')
        title, summary = body['title'], body['summary_markdown']
        payload, model = body.get('payload_json', {}), body.get('model_label')
        if (kind not in ('daily_brief', 'monitoring_record')
                or not isinstance(key, str) or not re.fullmatch(r'[A-Za-z0-9_.-]{1,64}', key)
                or not isinstance(title, str) or not 1 <= len(title.strip()) <= 160
                or not isinstance(summary, str) or len(summary.encode('utf-8')) > 16384
                or not isinstance(payload, dict)
                or (model is not None and (not isinstance(model, str) or len(model) > 120))):
            raise DesktopRequestError()
        encoded = canonical(payload)
        if len(encoded) > 32768:
            raise DesktopRequestError()
        values = (title.strip(), summary, encoded.decode('utf-8'), model)
        lookup = (member, kind, when, key)
        columns = ','.join(RECORD_COLUMNS)
        row = db.execute(f'SELECT {columns} FROM member_agent_records '
                         'WHERE member_id=? AND record_type=? AND local_date=? AND record_key=?', lookup).fetchone()
        now = stamp(self.warehouse.clock())
        if row is None:
            row = (uid(), kind, when, key, *values, now, now)
            db.execute(f'INSERT INTO member_agent_records({columns},member_id,created_by_token_id) '
                       'VALUES (?,?,?,?,?,?,?,?,?,?,?,?)', (*row, member, token_id))
            outcome = 201
        else:
            outcome = 200
            previous = (*row[4:6], canonical(json.loads(row[6])).decode('utf-8'), row[7])
            if previous != values:
                old = datetime.fromisoformat(iso(row[9]).replace('Z', '+00:00'))
                current = datetime.fromisoformat(now.replace('Z', '+00:00'))
                if current <= old:
                    now = (old + timedelta(microseconds=1)).isoformat().replace('+00:00', 'Z')
                db.execute('UPDATE member_agent_records SET title=?,summary_markdown=?,payload_json=?,model_label=?,'
                           'updated_at=? WHERE member_id=? AND record_id=?', (*values, now, member, row[0]))
                row = (*row[:4], *values, row[8], now)
        response = dict(zip(RECORD_COLUMNS, row))
        response['payload_json'] = json.loads(response['payload_json'])
        return outcome, response
