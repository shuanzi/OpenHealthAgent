"""Trusted local desktop projections over a short, query-only SQLCipher snapshot.

No model, summary rebuild, file export, or write transaction belongs here.
"""
from collections import defaultdict
from bisect import bisect_left, bisect_right
from datetime import date, datetime, timedelta, timezone
import hmac
import hashlib
import json
import math
import os
from pathlib import Path
import plistlib
import re
import subprocess

from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from .family_schema import P1_METRIC_UNITS, WRIST_TEMPERATURE_RANGE_C
from .ingest import _parse_timezone_label
from .insights_engine import (
    BASELINE_RULES, VELOCITY_LABELS, VELOCITY_THRESHOLDS, VITAL_METRICS,
    apply_hide_scores_projection, compute_acwr_7d_28d, compute_experiment_impacts, compute_longevity_summary,
    compute_night_hrv, compute_robust_baseline, compute_sleep_dimensions, compute_workout_hr_zones,
    night_sample_window, summarize_sleep_night,
)
from .mac_family_admin import (
    EXPERIMENT_COLUMNS, EXPERIMENT_STATUSES, member_details,
    member_memory_slug, member_today, members, preferences_view, resolve_member,
)
from .memory_store import MarkdownMemoryStore
from .relay_crypto import b64, unb64
from .summary import (
    SummaryRepository, TRUE_SLEEP_STAGES, _merged_interval_seconds, _sleep_summary_date,
    attributed_sleep_rows, optional_offset,
)
from .weekly_review import (
    desktop_weekly_trends, read_weekly_observations, resolve_review_period,
)


VERSION = 'desktop_read_v2'
STAGES = ('awake', 'rem', 'core', 'deep', 'asleep', 'in_bed', 'unknown')
STAND_NOTE = '原始 min 行除以 60.0 为 h；ingest 已归一化为 h 的行保持原值，绝不二次除以 60。'
ATTRIBUTION_NOTE = '按每次睡眠最终醒来的日期归属。相隔不超过 90 分钟的睡眠合为一次，间隔不计时，重叠时段只计一次。'
DISCLAIMER = '仅供个人健康记录与自我管理，不构成医疗诊断、用药建议或紧急判断。'
# metric, domain, display name, normalized unit, input unit, aggregation
METRICS = (
    ('steps', 'activity', '步数', 'count', 'count', 'SUM'),
    ('walking_running_distance_m', 'activity', '步行与跑步距离', 'm', 'm', 'SUM'),
    ('active_energy_kcal', 'activity', '活动能量', 'kcal', 'kcal', 'SUM'),
    ('exercise_minutes', 'activity', '锻炼时长', 'min', 'min', 'SUM'),
    ('stand_hours', 'activity', '站立时长', 'h', 'min', 'SUM'),
    ('heart_rate_bpm', 'heart', '心率', 'bpm', 'bpm', 'AVG'),
    ('resting_heart_rate_bpm', 'heart', '静息心率', 'bpm', 'bpm', 'AVG'),
    ('hrv_ms', 'heart', '心率变异性', 'ms', 'ms', 'AVG'),
    ('vo2_max_ml_kg_min', 'heart', '最大摄氧量', 'ml/kg/min', 'ml/kg/min', 'AVG'),
    ('walking_heart_rate_avg_bpm', 'heart', '步行平均心率', 'bpm', 'bpm', 'AVG'),
    ('body_mass_kg', 'body', '体重', 'kg', 'kg', 'AVG'),
    ('bmi', 'body', '身体质量指数', 'count', 'count', 'AVG'),
    ('body_fat_percentage', 'body', '体脂率', '%', '%', 'AVG'),
)
METRIC_MAP = {item[0]: item for item in METRICS}
OPTIONAL_METRICS = tuple(
    (metric, domain, label, P1_METRIC_UNITS[metric], P1_METRIC_UNITS[metric], aggregation)
    for metric, domain, label, aggregation in (
        ('respiratory_rate_bpm', 'heart', '呼吸频率', 'AVG'),
        ('wrist_temperature_delta_c', 'body', '腕温偏差', 'AVG'),
        ('oxygen_saturation_pct', 'heart', '血氧饱和度', 'AVG'),
        ('walking_steadiness_pct', 'activity', '步行稳定性', 'AVG'),
        ('walking_speed_mps', 'activity', '步行速度', 'AVG'),
        ('workout_effort_score', 'activity', '训练主观强度', 'AVG'),
        ('mindful_minutes', 'activity', '正念时长', 'SUM'),
        ('dietary_caffeine_mg', 'body', '咖啡因摄入', 'SUM'),
        ('dietary_water_ml', 'body', '饮水量', 'SUM'),
    )
)
SAMPLE_METRIC_MAP = METRIC_MAP | {item[0]: item for item in OPTIONAL_METRICS}
NIGHT_HRV = ('night_hrv_ms', 'heart', '夜间心率变异性', 'ms', 'ms', 'MEDIAN')
LONGEVITY_METRICS = (
    'steps', 'stand_hours', 'vo2_max_ml_kg_min', 'exercise_minutes', 'body_mass_kg', 'body_fat_percentage',
)
AUDIT_ACTIONS = {
    'relay.batch.commit': ('本机入库', '健康批次已可靠入库'),
    'relay.device.revoke': ('本机凭据', '设备配对已撤销'),
    'relay.credential.revoke': ('本机凭据', '访问凭据已撤销'),
    'worker.task.claim': ('本机任务', '本地处理任务已领取'),
    'worker.task.complete': ('本机任务', '本地处理任务已完成'),
    'worker.task.release': ('本机任务', '本地处理任务已释放'),
    'relay.result.prepare': ('本机结果', '加密结果已准备'),
    'relay.result.publish': ('本机结果', '加密结果已发布'),
    'desktop.token.issue': ('本机凭据', '桌面只读凭据已签发'),
    'desktop.token.rotate': ('本机凭据', '桌面只读凭据已轮换'),
    'desktop.token.revoke': ('本机凭据', '桌面只读凭据已撤销'),
    'family.members.write': ('家庭管理', '家庭成员资料已保存'),
    'family.members.delete': ('家庭管理', '家庭成员删除已受理'),
    'family.members.delete_complete': ('家庭管理', '家庭成员删除已完成'),
    'family.members.preferences': ('家庭管理', '成员偏好已保存'),
    'family.memory.proposals.resolve': ('本机记忆', '记忆提议已处理'),
    'family.memory.compact': ('本机记忆', '记忆整理已完成'),
    'family.experiments.create': ('家庭管理', '实验已创建'),
    'family.experiments.update': ('家庭管理', '实验状态已更新'),
    'family.experiments.correct_log': ('家庭管理', '已有行为日志已修正'),
    'family.pairings.write': ('家庭管理', '设备配对资料已提交'),
    'family.pairings.revoke': ('家庭管理', '设备撤销已受理'),
    'family.pairings.retry': ('家庭管理', '设备对账重试已受理'),
    'family.pairings.enroll.active': ('家庭管理', '设备配对已生效'),
    'family.pairings.enroll.revoked': ('家庭管理', '设备配对处于撤销状态'),
    'family.pairings.enroll.failed': ('家庭管理', '设备配对未能生效'),
    'family.pairings.revoke.revoked': ('家庭管理', '设备撤销已完成'),
    'family.pairings.revoke.failed': ('家庭管理', '设备撤销未能完成'),
    'family.agent-tokens.write': ('家庭管理', 'Agent 凭据已签发或撤销'),
    'family.agent-tokens.revoke': ('家庭管理', 'Agent 凭据已撤销'),
    'family.agent_schedule.write': ('家庭管理', 'Agent 定时协作配置已保存'),
    'family.webhooks.write': ('家庭管理', 'Webhook 配置已保存'),
    'family.webhooks.delete': ('家庭管理', 'Webhook 已删除'),
    'agent.webhook.delivered': ('Agent 通知', 'Webhook 已投递'),
    'agent.webhook.retry': ('Agent 通知', 'Webhook 投递失败，等待重试'),
    'agent.webhook.failed': ('Agent 通知', 'Webhook 投递失败'),
    'agent.webhook.rejected': ('Agent 通知', 'Webhook 目标校验未通过'),
    'agent.schedule.queued': ('Agent 通知', 'Agent 定时协作唤醒已入队'),
    'agent.schedule.archived': ('Agent 通知', 'Agent 定时协作归档已关联'),
}


class DesktopRequestError(ValueError):
    pass


class DesktopTooLarge(Exception):
    pass


def iso(value):
    if value is None:
        return None
    if isinstance(value, (int, float)) or (isinstance(value, str) and value.isdigit()):
        parsed = datetime.fromtimestamp(float(value), timezone.utc)
    else:
        parsed = datetime.fromisoformat(str(value).replace('Z', '+00:00'))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed.astimezone(timezone.utc).isoformat().replace('+00:00', 'Z')


def number(value):
    return float(value) if value is not None and math.isfinite(float(value)) else None


def state(value):
    return 'missing' if value is None else ('natural_zero' if value == 0 else 'positive')


def day(value):
    try:
        if not isinstance(value, str) or len(value) != 10 or date.fromisoformat(value).isoformat() != value:
            raise ValueError()
        return value
    except (TypeError, ValueError):
        raise DesktopRequestError() from None


def limit_value(params, default, maximum):
    text = params.get('limit', str(default))
    if not text.isascii() or not text.isdecimal() or not 1 <= int(text) <= maximum:
        raise DesktopRequestError()
    return int(text)


def query_flag(params, name):
    value = params.get(name, 'false')
    if value not in ('true', 'false'):
        raise DesktopRequestError()
    return value == 'true'


def include_deleted(params):
    return query_flag(params, 'include_deleted')


def days_before(stamp, days):
    return date.fromordinal(max(1, date.fromisoformat(stamp).toordinal() - days)).isoformat()


def metadata(value):
    try:
        item = json.loads(value or '{}')
        return item if isinstance(item, dict) else {}
    except (ValueError, TypeError):
        return {}


def sleep_date(stored, raw):
    try:
        return day(_sleep_summary_date(stored, metadata(raw)))
    except (ValueError, TypeError):
        return stored


def register_sleep_dates(db, member, start=None, end=None):
    # Build only if the request actually touches sleep (after route/cursor
    # validation), once per member and read snapshot. Deleted rows cannot join.
    dates = None

    def attributed_date(identifier, stored, raw):
        nonlocal dates
        if dates is None:
            dates = {row["id"]: day for day, row in attributed_sleep_rows(db, member, start, end)}
        if identifier in dates:
            return dates[identifier]
        return sleep_date(stored, raw)

    db.create_function('desktop_sleep_date', 3, attributed_date, deterministic=True)


def local_time(stamp, offset):
    return datetime.fromisoformat(stamp.replace('Z', '+00:00')).astimezone(_parse_timezone_label(optional_offset(offset))).isoformat()


def normalized_expr(metric):
    if metric == 'stand_hours':
        return "CASE unit WHEN 'min' THEN value / 60.0 WHEN 'h' THEN value ELSE NULL END"
    if metric == 'wrist_temperature_delta_c':
        minimum, maximum = WRIST_TEMPERATURE_RANGE_C
        return f"CASE WHEN unit='degC' AND value BETWEEN {minimum} AND {maximum} THEN value END"
    return 'value'


def valid_record_key(value):
    return isinstance(value, str) and re.fullmatch(r'[A-Za-z0-9_.-]{1,64}', value) is not None


class MacDesktopRead:
    def __init__(self, warehouse, puller):
        self.warehouse = warehouse
        self.puller = puller
        self._cursor_key = os.urandom(32)
        self._cursor_cipher = AESGCM(self._cursor_key)
        self._profile_expirations = {}

    @property
    def now(self):
        return iso(self.warehouse.clock())

    def summary_repository(self, db, member=None):
        if member is None:
            member = db.execute('SELECT desktop_member()').fetchone()[0]
        return SummaryRepository(self.warehouse.db_path, self.warehouse.config.root,
                                 member_id=member, connection=db)

    def reference(self, kind, value):
        return b64(hmac.digest(self._cursor_key, (kind + ':' + str(value)).encode(), 'sha256')[:18])

    def _cursor(self, context, direction, key):
        nonce = os.urandom(12)
        body = json.dumps([direction, key], separators=(',', ':')).encode()
        return b64(nonce + self._cursor_cipher.encrypt(nonce, body, context))

    def _decode_cursor(self, value, context):
        try:
            if not value or len(value) > 2048:
                raise ValueError()
            raw = unb64(value)
            result = json.loads(self._cursor_cipher.decrypt(raw[:12], raw[12:], context))
            if (not isinstance(result, list) or len(result) != 2 or result[0] not in ('next', 'prev')
                    or not isinstance(result[1], list) or len(result[1]) != 2
                    or not isinstance(result[1][0], (str, int)) or not isinstance(result[1][1], str)):
                raise ValueError()
            return result
        except Exception:
            raise DesktopRequestError() from None

    def cursor_context(self, db, route, params, token_id=None):
        context = json.dumps([route, db.execute('SELECT desktop_member()').fetchone()[0], {k: v for k, v in params.items() if k not in ('cursor', 'limit')}],
                             sort_keys=True, separators=(',', ':')).encode()
        if token_id is not None:
            context += b'\x00' + token_id.encode('ascii')
        return context

    def page(self, db, sql, args, route, params, default, maximum, *, token_id=None):
        limit = limit_value(params, default, maximum)
        context = self.cursor_context(db, route, params, token_id)
        direction, key = self._decode_cursor(params['cursor'], context) if 'cursor' in params else ('next', None)
        where = ''
        values = list(args)
        if key is not None:
            where = ' WHERE (_sort_time,_sort_id) ' + ('<' if direction == 'next' else '>') + ' (?,?)'
            values.extend(key)
        order = 'DESC' if direction == 'next' else 'ASC'
        cursor = db.execute('SELECT * FROM (' + sql + ') AS page' + where +
                            f' ORDER BY _sort_time {order},_sort_id {order} LIMIT ?', values + [limit])
        names = [col[0] for col in cursor.description]
        rows = [dict(zip(names, row)) for row in cursor.fetchall()]
        if direction == 'prev':
            rows.reverse()
        next_cursor = prev_cursor = None
        if rows:
            first = [rows[0]['_sort_time'], rows[0]['_sort_id']]
            last = [rows[-1]['_sort_time'], rows[-1]['_sort_id']]
            for op, anchor, name in (('<', last, 'next'), ('>', first, 'prev')):
                exists = db.execute('SELECT 1 FROM (' + sql + ') AS page WHERE (_sort_time,_sort_id) ' +
                                    op + ' (?,?) LIMIT 1', list(args) + anchor).fetchone()
                if exists:
                    if name == 'next':next_cursor = self._cursor(context, name, anchor)
                    else:prev_cursor = self._cursor(context, name, anchor)
        return rows, dict(next_cursor=next_cursor, prev_cursor=prev_cursor, limit=limit, has_more=next_cursor is not None)

    def latest(self, db, deleted=False):
        where = ' WHERE member_id=desktop_member()' + ('' if deleted else ' AND is_deleted=0')
        return db.execute('SELECT MAX(d) FROM (' +
                          'SELECT MAX(local_date) d FROM health_samples' + where +
                          ' UNION ALL SELECT MAX(local_date) FROM health_workouts' + where +
                          ' UNION ALL SELECT MAX(desktop_sleep_date(id,local_date,metadata_json)) FROM health_sleep_segments' + where + ')').fetchone()[0]

    def date_filter(self, params, column):
        """Omitted bounds stay unbounded; only an explicit closed range is capped."""
        start = day(params['from']) if 'from' in params else None
        end = day(params['to']) if 'to' in params else None
        if start is not None and end is not None:
            if not 0 <= (date.fromisoformat(end) - date.fromisoformat(start)).days <= 365:
                raise DesktopRequestError()
        clauses, values = [], []
        if start is not None:clauses.append(column + '>=?');values.append(start)
        if end is not None:clauses.append(column + '<=?');values.append(end)
        return (' AND ' + ' AND '.join(clauses) if clauses else ''), values

    def observed_dates_sql(self):
        return ('SELECT local_date d FROM health_samples WHERE member_id=desktop_member() AND is_deleted=0 '
                'UNION SELECT local_date FROM health_workouts WHERE member_id=desktop_member() AND is_deleted=0 '
                'UNION SELECT desktop_sleep_date(id,local_date,metadata_json) FROM health_sleep_segments WHERE member_id=desktop_member() AND is_deleted=0')

    def _aggregates(self, db, metric, start, end):
        spec = SAMPLE_METRIC_MAP[metric]
        value = normalized_expr(metric)
        rows = db.execute(f'SELECT local_date,{spec[5]}({value}),MIN({value}),MAX({value}),COUNT({value}) '
                          'FROM health_samples WHERE member_id=desktop_member() AND metric_type=? AND is_deleted=0 AND local_date BETWEEN ? AND ? '
                          'GROUP BY local_date ORDER BY local_date', (metric, start, end)).fetchall()
        return {row[0]: dict(local_date=row[0], state=state(number(row[1])), value=number(row[1]),
                            min_value=number(row[2]), max_value=number(row[3]), sample_count=row[4]) for row in rows}

    def _aggregate_metrics(self, db, metrics, start, end, *, last_day_only=()):
        # Each group keeps SQLite's original per-metric SUM/AVG semantics.
        metrics = tuple(metrics)
        if not metrics:
            return {}
        queries, args = [], []
        for metric in metrics:
            value = normalized_expr(metric)
            queries.append(f'SELECT ? metric_type,local_date,{SAMPLE_METRIC_MAP[metric][5]}({value}),'
                f'MIN({value}),MAX({value}),COUNT({value}) FROM health_samples '
                'WHERE member_id=desktop_member() AND metric_type=? AND is_deleted=0 '
                'AND local_date BETWEEN ? AND ? GROUP BY local_date')
            args.extend((metric, metric, end if metric in last_day_only else start, end))
        # Equality per branch retains the existing metric/date index seeks,
        # instead of scanning every metric in a broad date window.
        rows = db.execute(' UNION ALL '.join(queries) + ' ORDER BY metric_type,local_date', args)
        result = {metric: {} for metric in metrics}
        for metric, stamp, aggregate, minimum, maximum, count in rows:
            value = number(aggregate)
            result[metric][stamp] = dict(local_date=stamp, state=state(value), value=value,
                                        min_value=number(minimum), max_value=number(maximum), sample_count=count)
        return result

    def _sleep_rows(self, db, start, end, deleted=False, *, valid_only=False):
        # The caller validated explicit client ranges. Internal whole-history
        # pages may span years and remain bounded by the segment row ceiling.
        clauses, values = [], []
        if start:clauses.append('desktop_sleep_date(s.id,s.local_date,s.metadata_json)>=?');values.append(start)
        if end:clauses.append('desktop_sleep_date(s.id,s.local_date,s.metadata_json)<=?');values.append(end)
        if valid_only:
            clauses.append('agent_utc(s.end_time_utc)>agent_utc(s.start_time_utc)')
        rows = db.execute('SELECT s.id,s.stage,s.start_time_utc,s.end_time_utc,s.local_date,s.metadata_json,'
                          "COALESCE(NULLIF(h.source_name,''),'未标注来源'),s.is_deleted,"
                          'desktop_sleep_date(s.id,s.local_date,s.metadata_json) '
                          'FROM health_sleep_segments s LEFT JOIN health_sources h ON h.id=s.source_id AND h.member_id=s.member_id '
                          'WHERE s.member_id=desktop_member() ' + ('AND ' + ' AND '.join(clauses) + ' ' if clauses else '') +
                          ('' if deleted else 'AND s.is_deleted=0 ') +
                          'ORDER BY s.start_time_utc DESC,s.id DESC LIMIT 20001', values).fetchall()
        if len(rows) > 20000:
            raise DesktopTooLarge()
        return rows

    def _sleep_summary(self, rows):
        active = [r for r in rows if not r[7]]
        intervals = {stage: [] for stage in STAGES}
        for row in active:
            if row[1] in intervals:
                begin = datetime.fromisoformat(row[2].replace('Z', '+00:00'))
                end = datetime.fromisoformat(row[3].replace('Z', '+00:00'))
                if end > begin:
                    intervals[row[1]].append((begin, end))
        observed_stages = {row[1] for row in active}
        minutes = {stage: _merged_interval_seconds(values) / 60 if stage in observed_stages else None
                   for stage, values in intervals.items()}
        asleep = _merged_interval_seconds([item for stage in TRUE_SLEEP_STAGES for item in intervals[stage]]) / 60 if active else None
        return dict(state=state(asleep), asleep_total_minutes=asleep, in_bed_minutes=minutes['in_bed'],
                    awake_minutes=minutes['awake'], stage_minutes=minutes)

    def counts(self, db):
        batches = db.execute('SELECT COUNT(*),MAX(committed_at) FROM rm3_batches WHERE member_id=desktop_member()').fetchone()
        receipts = db.execute('SELECT COALESCE(SUM(posted),0),COUNT(*)-COALESCE(SUM(posted),0) FROM rm3_receipts r JOIN rm3_batches b ON r.commit_id=b.commit_id WHERE b.member_id=desktop_member()').fetchone()
        jobs = db.execute("SELECT COALESCE(SUM(state='done'),0),COALESCE(SUM(state IN ('queued','leased')),0) FROM rm3_jobs j JOIN rm3_batches b ON b.commit_id=j.commit_id WHERE b.member_id=desktop_member()").fetchone()
        published = db.execute('SELECT COUNT(*) FROM rm3_result_deliveries d JOIN rm3_batches b ON b.commit_id=d.commit_id WHERE d.published=1 AND b.member_id=desktop_member()').fetchone()[0] if self.warehouse.has_historical_results else 0
        return dict(committed_batches=batches[0], a2_receipts_posted=receipts[0], a2_receipts_pending=receipts[1],
                    jobs_done=jobs[0], jobs_queued_or_leased=jobs[1], encrypted_results_published=published), iso(batches[1])

    def signing_profiles(self):
        cfg = self.warehouse.config
        base = cfg.root.parent
        profiles = []
        for name, label in (('mac', 'Mac 签名'), ('ios', 'iOS 签名')):
            result = dict(id=name, display_name=label, expires_at=None, days_remaining=None, severity='unknown', observed_at=None)
            path = Path(cfg.signing_profile_paths.get(name, base / 'signing-profiles' / (name + '.mobileprovision')))
            try:
                if path.stat().st_size > 2 * 1024 * 1024:
                    raise ValueError()
                raw = path.read_bytes()
                digest = hashlib.sha256(raw).digest()
                cached = self._profile_expirations.get(str(path))
                if cached is not None and cached[0] == digest:
                    expiry = cached[1]
                else:
                    self._profile_expirations.pop(str(path), None)
                    try:profile = plistlib.loads(raw)
                    except Exception:
                        # Decode exactly the bytes that were checked/hashed,
                        # even if another process replaces the path meanwhile.
                        process = subprocess.run(['/usr/bin/security', 'cms', '-D'], input=raw, capture_output=True, timeout=2)
                        if process.returncode or len(process.stdout) > 2 * 1024 * 1024:raise ValueError()
                        profile = plistlib.loads(process.stdout)
                    expiry = profile['ExpirationDate']
                    if not isinstance(expiry, datetime):raise ValueError()
                    if expiry.tzinfo is None:expiry = expiry.replace(tzinfo=timezone.utc)
                    self._profile_expirations[str(path)] = (digest, expiry)
                remaining = (expiry - datetime.fromisoformat(self.now.replace('Z', '+00:00'))).days
                result.update(expires_at=iso(expiry), days_remaining=remaining,
                              severity='expired' if remaining < 0 else ('warning' if remaining <= 3 else 'healthy'), observed_at=self.now)
            except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError):
                self._profile_expirations.pop(str(path), None)
            profiles.append(result)
        return profiles

    def status(self, db=None):
        ready = db is not None
        processor = getattr(self.puller, 'state', 'unknown')
        if not ready:processor = 'paused_key'
        elif processor == 'stored':processor = 'ready'
        elif processor not in ('idle', 'ready', 'busy', 'paused_key', 'stopped'):processor = 'unknown'
        count, stamp = db.execute('SELECT COUNT(*),MAX(committed_at) FROM rm3_batches WHERE member_id=desktop_member()').fetchone() if ready else (0, None)
        return dict(warehouse_id=self.warehouse.config.warehouse_id,
                    runtime_reachable=True, processor_status=processor, database_ready=ready,
                    has_ingested_data=count > 0, last_ingested_at=iso(stamp), signing_profiles=[],
                    cloud_model_enabled=False, checked_at=self.now)

    def catalog(self, db, params, repo):
        items = []
        optional = query_flag(params, 'include_optional')
        specs = METRICS + (OPTIONAL_METRICS if optional else ())
        latest_dates = {metric: stamp for metric, stamp in db.execute(' UNION ALL '.join(
            'SELECT ?,(SELECT MAX(local_date) FROM health_samples WHERE member_id=desktop_member() '
            'AND metric_type=? AND is_deleted=0 AND value IS NOT NULL)' for _ in specs),
            [metric for spec in specs for metric in (spec[0], spec[0])]) if stamp is not None}
        # Only aggregate the latest date for each metric; avoid reading its history again.
        aggregates = {}
        for stamp in set(latest_dates.values()):
            metrics = [metric for metric, latest in latest_dates.items()
                       if latest == stamp and metric in SAMPLE_METRIC_MAP]
            aggregates.update(self._aggregate_metrics(db, metrics, stamp, stamp))
        for metric, domain, name, unit, raw, aggregation in METRICS + (OPTIONAL_METRICS if optional else ()):
            latest = latest_dates.get(metric)
            aggregate = aggregates.get(metric, {}).get(latest)
            value = aggregate['value'] if aggregate else None
            items.append(dict(metric_type=metric, domain=domain, display_name=name, normalized_unit=unit, raw_unit=raw,
                              raw_unit_note=STAND_NOTE if metric == 'stand_hours' else '明细与趋势均使用 ' + unit + '。',
                              aggregation_label='每日累计' if aggregation == 'SUM' else '每日平均', latest_state=state(value),
                              latest_value=value, latest_local_date=latest, has_any_samples=latest is not None))
        if optional:
            metric, domain, name, unit, raw, _ = NIGHT_HRV
            point = None
            if 'hrv_ms' in latest_dates:
                points, _ = self.night_hrv_points(db, {}, 1, repo=repo, has_hrv=True)
                point = next(iter(points.values()), None)
            items.append(dict(metric_type=metric, domain=domain, display_name=name, normalized_unit=unit,
                              raw_unit=raw, raw_unit_note='主睡眠窗口内有效 HRV 样本的中位数。',
                              aggregation_label='夜间中位数', latest_state=point['state'] if point else 'missing',
                              latest_value=point['value'] if point else None,
                              latest_local_date=point['local_date'] if point else None, has_any_samples=point is not None))
        return dict(items=items)

    def _night_hrv_values(self, db, nights):
        windows = {d: window for d, night in nights.items()
                   if (window := night_sample_window(night)) is not None}
        # Only HRV is needed here. Use the same bounded UTC seeks as workouts
        # without reading respiratory rate, wrist temperature or oxygen.
        samples = self._window_samples(db, windows.values(), ('hrv_ms',))
        return {
            d: compute_night_hrv(nights[d], (
                dict(start_time_utc=stamp, value=value) for stamp, _, _, _, value in samples[window]
            ))
            for d, window in windows.items() if samples[window]
        }

    def night_hrv_points(self, db, params, limit, dates=None, *, repo, include_baseline=False, has_hrv=False):
        def collect(nights):
            return {
                stamp: dict(local_date=stamp, value=hrv['value'], state=hrv['state'],
                            sample_count=hrv['sample_count'], min_value=None, max_value=None,
                            confidence=hrv['confidence'])
                for stamp, hrv in self._night_hrv_values(db, nights).items()
                if hrv['value'] is not None
            }

        # Day one can set a batch boundary and contribute to the baseline.
        # Clamp only the point query, after choosing the full batch.
        first_point_day = '0001-01-02'

        def collect_point_window(days):
            if days[-1] < first_point_day:
                return {}
            return collect(repo._sleep_nights(db, max(days[0], first_point_day), days[-1]))

        if dates is not None:
            return collect_point_window(dates), None

        if not has_hrv and not db.execute(
            "SELECT 1 FROM health_samples WHERE member_id=desktop_member() "
            "AND metric_type='hrv_ms' AND is_deleted=0 AND value IS NOT NULL LIMIT 1"
        ).fetchone():
            return {}, None

        # Open ranges need wake days across the whole history. Group once,
        # retaining only stages that determine the main sleep window.
        groups = defaultdict(list)
        needs_window = False
        for stamp, row in attributed_sleep_rows(db, repo.member_id):
            if row['stage'] in TRUE_SLEEP_STAGES:
                groups[stamp].append(row)
                # A local end day can differ from UTC by one day. Beyond
                # that, the repository's adjacent-day SQL bounds can clip
                # a cluster and change its wake day or its HRV window.
                utc_day = row['end_time_utc'].date().toordinal()
                try:
                    wake_day = date.fromisoformat(stamp).toordinal()
                    end_day = date.fromisoformat(row.get('end_date')).toordinal()
                except (TypeError, ValueError):
                    needs_window = True
                    continue
                if abs(wake_day - utc_day) > 1 or abs(end_day - utc_day) > 1:
                    needs_window = True

        def collect_days(days, *, for_points):
            return collect({d: summarize_sleep_night(groups[d]) for d in days
                            if not for_points or d >= first_point_day})

        all_days = sorted(groups)
        lower = bisect_left(all_days, params['from']) if 'from' in params else 0
        right = bisect_right(all_days, params.get('to', date.max.isoformat()))
        points = {}
        # Keep the original 90-day batches when bounds affect attribution.
        size = 7 if limit == 1 and not include_baseline and not needs_window else 90
        while len(points) < limit and right > lower:
            left = max(lower, right - size)
            batch = all_days[left:right]
            values = collect_point_window(batch) if needs_window else collect_days(batch, for_points=True)
            right = left
            size = min(90, size * 4)
            for stamp in reversed(batch):
                if stamp in values:
                    points[stamp] = values[stamp]
                    if len(points) == limit:
                        break
        if not include_baseline or not points or needs_window:
            return points, None

        # Earlier batches contributed every observed point. Keep the tail
        # of the last batch too, then read only still-unvisited history.
        anchor = next(iter(points))
        start = days_before(anchor, 28)
        # The last batch may have consumed day one without collecting it.
        if right == 0 and all_days[0] < first_point_day:
            right = 1
        first = bisect_left(all_days, start, hi=right)
        history = points | values
        if first < right:
            history.update(collect_days(all_days[first:right], for_points=False))
        return points, {d: p['value'] for d, p in history.items() if start <= d < anchor}

    def trend(self, db, metric, params, *, repo=None):
        clause, args = self.date_filter(params, 'd')
        baseline_requested = query_flag(params, 'include_baseline')
        limit = limit_value(params, 30, 365)
        is_derived = metric == NIGHT_HRV[0]
        if repo is None and (is_derived or baseline_requested):
            repo = self.summary_repository(db)
        values = history = None
        if 'from' in params and 'to' in params:
            end = params['to']
            start = max(params['from'], date.fromordinal(max(1, date.fromisoformat(end).toordinal() - limit + 1)).isoformat())
            dates = [(date.fromisoformat(start) + timedelta(days=offset)).isoformat()
                     for offset in range((date.fromisoformat(end) - date.fromisoformat(start)).days + 1)]
        elif is_derived:
            values, history = self.night_hrv_points(db, params, limit, repo=repo,
                                                    include_baseline=baseline_requested)
            dates = sorted(values)
        else:
            # An infrequently measured metric must remain visible even if other
            # metrics have hundreds of newer dates in the warehouse.
            dates = [row[0] for row in db.execute('SELECT d FROM (SELECT DISTINCT local_date d FROM health_samples '
                     'WHERE member_id=desktop_member() AND metric_type=? AND is_deleted=0) WHERE 1=1' + clause +
                     ' ORDER BY d DESC LIMIT ?', [metric] + args + [limit])][::-1]
        if dates and values is None:
            if is_derived:
                values, history = self.night_hrv_points(db, params, limit, dates, repo=repo,
                                                        include_baseline=baseline_requested)
            else:
                values = self._aggregates(db, metric, dates[0], dates[-1])
        missing = dict(state='missing', value=None, min_value=None, max_value=None, sample_count=0)
        if is_derived:
            missing['confidence'] = 'none'
        points = [(values or {}).get(stamp, dict(missing, local_date=stamp)) for stamp in dates]
        result = {**self.trend_metadata(metric), 'points': points}
        if baseline_requested:
            anchor = dates[-1] if dates else params.get('to') or member_today(self.warehouse).isoformat()
            band = None
            if metric in BASELINE_RULES and date.fromisoformat(anchor).toordinal() > 28:
                if history is None and is_derived:
                    nights = repo._sleep_nights(db, days_before(anchor, 28), days_before(anchor, 1))
                    history = self._night_hrv_values(db, nights)
                elif history is None:
                    _, observations = repo.get_insight_observations(days_before(anchor, 28), days_before(anchor, 1))
                    history = {stamp: entry.get(metric) for stamp, entry in observations.items()}
                band = compute_robust_baseline(metric, anchor, history)
            result['baseline_band'] = band
        return result

    @staticmethod
    def trend_metadata(metric):
        if metric == NIGHT_HRV[0]:
            return dict(metric_type=metric, display_name=NIGHT_HRV[2], normalized_unit='ms',
                        raw_unit_note='主睡眠窗口内有效 HRV 样本的中位数。', aggregation_label='夜间中位数', chart_kind='line')
        spec = SAMPLE_METRIC_MAP[metric]
        return dict(metric_type=metric, display_name=spec[2], normalized_unit=spec[3],
                    raw_unit_note=STAND_NOTE if metric == 'stand_hours' else '明细与趋势均使用 ' + spec[3] + '。',
                    aggregation_label='每日累计' if spec[5] == 'SUM' else '每日平均',
                    chart_kind='range' if metric == 'heart_rate_bpm' else ('bar' if spec[1] == 'activity' else 'line'))

    def samples(self, db, metric, params, route):
        clause, values = self.date_filter(params, 's.local_date')
        deleted = include_deleted(params)
        sql = ('SELECT s.start_time_utc _sort_time,s.id _sort_id,s.local_date,s.timezone,' +
               normalized_expr(metric) + " normalized_value,COALESCE(NULLIF(h.source_name,''),'未标注来源') source_name,s.is_deleted "
               'FROM health_samples s LEFT JOIN health_sources h ON h.id=s.source_id AND h.member_id=s.member_id '
               'WHERE s.member_id=desktop_member() AND s.metric_type=?' + clause + ('' if deleted else ' AND s.is_deleted=0'))
        args = [metric] + values
        rows, paging = self.page(db, sql, args, route, params, 50, 200)
        items = [dict(row_cursor_id=self.reference('sample', row['_sort_id']), local_start_time=local_time(row['_sort_time'], row['timezone']),
                      local_date=row['local_date'], timezone_offset=optional_offset(row['timezone']), value=number(row['normalized_value']), normalized_unit=SAMPLE_METRIC_MAP[metric][3],
                      source_name=row['source_name'], is_deleted=bool(row['is_deleted'])) for row in rows]
        return dict(metric_type=metric, raw_unit_note=STAND_NOTE if metric == 'stand_hours' else '明细与趋势均使用 ' + SAMPLE_METRIC_MAP[metric][3] + '。',
                    total_visible_hint=db.execute('SELECT COUNT(*) FROM (' + sql + ')', args).fetchone()[0], items=items, **paging)

    def sleep(self, db, params):
        self.date_filter(params, 'local_date')
        start, end = params.get('from'), params.get('to')
        deleted = include_deleted(params)
        dates = [row[0] for row in db.execute('SELECT DISTINCT desktop_sleep_date(id,local_date,metadata_json) d FROM health_sleep_segments '
                  + 'WHERE member_id=desktop_member() ' + ('' if deleted else 'AND is_deleted=0 ') + 'ORDER BY d DESC LIMIT 366')]
        truncated = len(dates) > 365
        dates = dates[:365]
        attributed = None
        if 'date' in params:
            attributed = day(params['date']);start = end = attributed
        elif 'from' not in params and 'to' not in params:
            attributed = dates[0] if dates else None
            if attributed:start = end = attributed
        rows = self._sleep_rows(db, start, end, deleted)
        items = self.sleep_segments(rows)
        note = ATTRIBUTION_NOTE + (' 可选日期仅列最近 365 个；更早日期可用 date 显式查询。' if truncated else '')
        anchor = attributed or max((item['attributed_local_date'] for item in items), default=end) or member_today(self.warehouse).isoformat()
        repo = self.summary_repository(db)
        nights = repo._sleep_nights(db, days_before(anchor, 28), anchor) if date.fromisoformat(anchor).toordinal() > 28 else {}
        dimensions = (compute_sleep_dimensions(anchor, nights, sleep_target_min=repo.get_member_preferences().get('sleep_target_min'))
                      if date.fromisoformat(anchor).toordinal() > 28 else None)
        return dict(attributed_local_date=attributed, available_dates=dates, attribution_rule_note=note,
                    summary=self._sleep_summary(rows), segments=items, sleep_dimensions=dimensions)

    def sleep_segments(self, rows):
        items = []
        for row in rows:
            times = metadata(row[5])
            offset = optional_offset(times.get('_mvp_timezone')) or optional_offset(times.get('_timezone'))
            end_offset = optional_offset(times.get('_mvp_end_timezone')) or offset
            begin = datetime.fromisoformat(row[2].replace('Z', '+00:00'))
            finish = datetime.fromisoformat(row[3].replace('Z', '+00:00'))
            items.append(dict(row_cursor_id=self.reference('sleep', row[0]), stage=row[1], start_time_local=local_time(row[2], offset),
                              end_time_local=local_time(row[3], end_offset), start_time_utc=iso(row[2]), end_time_utc=iso(row[3]),
                              duration_minutes=max(0, (finish - begin).total_seconds() / 60), attributed_local_date=row[8],
                              source_name=row[6], is_deleted=bool(row[7])))
        return items

    def workouts(self, db, params, route, *, token_id=None):
        clause, args = self.date_filter(params, 'w.local_date')
        deleted = include_deleted(params)
        kind = params.get('workout_type')
        if kind is not None and (not kind or len(kind) > 80 or any(ord(c) < 32 for c in kind)):
            raise DesktopRequestError()
        where = ' WHERE w.member_id=desktop_member()' + clause + ('' if deleted else ' AND w.is_deleted=0') + ' '
        types = [row[0] for row in db.execute('SELECT DISTINCT w.workout_type FROM health_workouts w' + where + 'ORDER BY w.workout_type LIMIT 100', args)]
        if kind is not None:where += 'AND w.workout_type=?';args.append(kind)
        sql = ('SELECT w.start_time_utc _sort_time,w.id _sort_id,w.workout_type,w.end_time_utc,w.local_date,w.duration_sec,'
               'w.total_energy_kcal,w.distance_m,w.avg_heart_rate,w.max_heart_rate,w.metadata_json,'
               "COALESCE(NULLIF(h.source_name,''),'未标注来源') source_name,w.is_deleted "
               'FROM health_workouts w LEFT JOIN health_sources h ON h.id=w.source_id AND h.member_id=w.member_id' + where)
        default, maximum = (30, 100) if token_id is not None else (50, 200)
        rows, paging = self.page(db, sql, args, route, params, default, maximum, token_id=token_id)
        labels = {'running': '跑步', 'walking': '步行', 'cycling': '骑行', 'swimming': '游泳'}
        items = []
        preferences = self.summary_repository(db).get_member_preferences() if token_id is None else {}
        anchor = params.get('to') or member_today(self.warehouse).isoformat()
        history = self._training_rows(db, days_before(anchor, 27), anchor) if token_id is None else []
        windows = [(row['_sort_time'], row['end_time_utc']) for row in rows if not row['is_deleted']]
        windows.extend((row[3], row[4]) for row in history)
        samples = self.workout_samples(db, windows, preferences, include_effort=True) if token_id is None else {}
        for row in rows:
            offset = optional_offset(metadata(row['metadata_json']).get('_mvp_timezone')) or optional_offset(metadata(row['metadata_json']).get('_timezone'))
            items.append(dict(row_cursor_id=self.reference('workout', row['_sort_id']), workout_type=row['workout_type'],
                              display_name=labels.get(row['workout_type'], row['workout_type']), local_date=row['local_date'],
                              start_time_local=local_time(row['_sort_time'], offset), end_time_local=local_time(row['end_time_utc'], offset),
                              timezone_offset=offset, duration_sec=number(row['duration_sec']), total_energy_kcal=number(row['total_energy_kcal']),
                              distance_m=number(row['distance_m']), avg_heart_rate_bpm=number(row['avg_heart_rate']),
                              max_heart_rate_bpm=number(row['max_heart_rate']), source_name=row['source_name'], is_deleted=bool(row['is_deleted'])))
            if token_id is None:
                zones = self.workout_insights(db, row['_sort_time'], row['end_time_utc'], preferences,
                                              include_effort=True, window_samples=samples) if not row['is_deleted'] else {}
                items[-1].update(hr_zones_minutes=zones.get('hr_zones_minutes'),
                                 training_load=zones.get('training_load'),
                                 estimated_hr_max=zones.get('estimated_hr_max', False),
                                 workout_effort_score=zones.get('workout_effort_score'),
                                 training_coverage=zones.get('coverage'),
                                 training_status=zones.get('status', 'insufficient_data'),
                                 training_load_method=zones.get('load_method'))
        result = dict(available_types=types, items=items, **paging)
        if token_id is None:
            _, loads, _ = self.training_history(db, days_before(anchor, 27), anchor, preferences,
                                               rows=history, window_samples=samples)
            result['acwr_7d_28d'] = self.acwr(anchor, loads)
        return result

    def workout_samples(self, db, windows, preferences, *, include_effort=False):
        metrics = ['heart_rate_bpm'] if preferences.get('max_hr_override') is not None or preferences.get('age_years') is not None else []
        if include_effort:
            metrics.append('workout_effort_score')
        return self._window_samples(db, windows, metrics)

    @staticmethod
    def _window_samples(db, windows, metrics):
        if not metrics or not windows:
            return {}
        bounds = {window: tuple(datetime.fromisoformat(iso(stamp)) for stamp in window) for window in windows}
        clusters = []
        for begin, finish in sorted(set(bounds.values())):
            if finish < begin:
                continue
            if clusters and begin <= clusters[-1][1]:
                clusters[-1] = (clusters[-1][0], max(clusters[-1][1], finish))
            else:
                clusters.append((begin, finish))
        # Merge the SQL prefix bounds too, so disjoint subsecond sessions do
        # not fetch the same row twice. Exact UTC inclusion is applied below.
        ranges = []
        for begin, finish in clusters:
            lower = begin.replace(microsecond=0, tzinfo=None).isoformat()
            upper = finish.replace(microsecond=0, tzinfo=None).isoformat() + '~'
            if ranges and lower <= ranges[-1][1]:
                ranges[-1] = (ranges[-1][0], max(ranges[-1][1], upper))
            else:
                ranges.append((lower, upper))
        samples = []
        # A bounded VALUES batch avoids both one query per session and the
        # unbounded HR scan between sparse sessions separated by years.
        for offset in range(0, len(ranges), 200):
            batch = ranges[offset:offset+200]
            rows = db.execute(
                'WITH windows(lower,upper) AS (VALUES ' + ','.join('(?,?)' for _ in batch) + ') '
                'SELECT metric_type,start_time_utc,value,id FROM windows CROSS JOIN health_samples '
                'WHERE member_id=desktop_member() AND is_deleted=0 AND value IS NOT NULL '
                'AND metric_type IN (' + ','.join('?' for _ in metrics) + ') '
                'AND start_time_utc>=windows.lower AND start_time_utc<=windows.upper',
                (*[bound for window in batch for bound in window], *metrics),
            )
            samples.extend((datetime.fromisoformat(iso(stamp)), stamp, identifier, metric, value)
                           for metric, stamp, value, identifier in rows)
        samples.sort(key=lambda item: item[0])
        times = [item[0] for item in samples]
        return {window: sorted(samples[bisect_left(times, begin):bisect_right(times, finish)],
                               key=lambda item: (item[1], item[2]), reverse=True)
                for window, (begin, finish) in bounds.items()}

    def workout_insights(self, db, start, end, preferences, *, include_effort=False, window_samples=None):
        max_hr, age = preferences.get('max_hr_override'), preferences.get('age_years')
        samples, effort = [], None
        if window_samples is None:
            window_samples = self.workout_samples(db, [(start, end)], preferences, include_effort=include_effort)
        for observed, _, _, metric, value in window_samples.get((start, end), ()):
            if metric == 'heart_rate_bpm':
                samples.append(dict(start_time_utc=observed, value=value))
            elif include_effort and effort is None:
                effort = number(value)
        return compute_workout_hr_zones(start, end, samples, max_hr_override=max_hr, age_years=age,
                                        workout_effort_score=effort)

    @staticmethod
    def _training_rows(db, start, end):
        return db.execute('SELECT local_date,workout_type,duration_sec,start_time_utc,end_time_utc FROM health_workouts '
                          'WHERE member_id=desktop_member() AND is_deleted=0 AND local_date BETWEEN ? AND ?',
                          (start, end)).fetchall()

    def training_history(self, db, start, end, preferences, *, rows=None, window_samples=None):
        workouts, loads, aerobic = defaultdict(list), defaultdict(float), defaultdict(float)
        if rows is None:
            rows = self._training_rows(db, start, end)
        if window_samples is None:
            window_samples = self.workout_samples(db, [(row[3], row[4]) for row in rows], preferences)
        for stamp, kind, duration, begin, finish in rows:
            workouts[stamp].append(dict(workout_type=kind, duration_sec=duration))
            zones = self.workout_insights(db, begin, finish, preferences, window_samples=window_samples)
            if zones['training_load'] is not None:
                loads[stamp] += zones['training_load']
                aerobic[stamp] += sum(zones['hr_zones_minutes'][f'zone_{i}'] for i in range(2, 6))
        return workouts, loads, aerobic

    @staticmethod
    def acwr(stamp, loads):
        anchor = max(stamp, '0001-01-28')
        return dict(compute_acwr_7d_28d(anchor, loads), local_date=stamp)

    @staticmethod
    def _add_daily_values(observations, aggregates):
        for metric, values in aggregates.items():
            for stamp, record in values.items():
                observations.setdefault(stamp, {})[metric] = record['value']

    def insight_metrics(self, db, start, end, metric_types):
        derived = {'night_hrv_ms', 'sleep_duration_h', 'sleep_efficiency_pct'}
        if derived.intersection(metric_types):
            nights, observations = self.summary_repository(db).get_insight_observations(max(start, '0001-01-02'), end)
        else:
            nights, observations = {}, {}
        aggregates = self._aggregate_metrics(db, [metric for metric in metric_types if metric in SAMPLE_METRIC_MAP], start, end)
        self._add_daily_values(observations, aggregates)
        return nights, observations

    @staticmethod
    def _longevity_metrics(preferences):
        if preferences['elder_mobility_enabled']:
            return LONGEVITY_METRICS + ('walking_steadiness_pct', 'walking_speed_mps')
        return LONGEVITY_METRICS

    def longevity_at(self, stamp, preferences, workouts, aerobic, observation_window, aggregates):
        nights, observations = observation_window
        self._add_daily_values(observations, aggregates)
        for stamp_key, minutes in aerobic.items():
            observations.setdefault(stamp_key, {})['aerobic_zone_minutes'] = minutes
        args = {key: preferences[key] for key in ('elder_mobility_enabled','health_age_opt_in','age_years','sleep_target_min','step_target')}
        return compute_longevity_summary(stamp, observations, sleep_by_date=nights, workouts_by_date=workouts, **args)

    def longevity(self, db, params, repo, preferences):
        stamp = day(params['date']) if 'date' in params else member_today(self.warehouse).isoformat()
        if date.fromisoformat(stamp).toordinal() <= 119:
            raise DesktopRequestError()
        start = days_before(stamp, 119)
        workouts, _, aerobic = self.training_history(db, start, stamp, preferences)
        nights = repo._sleep_nights(db, max('0001-01-02', start), stamp)
        observations = {d: {'night_hrv_ms': hrv} for d, hrv in self._night_hrv_values(db, nights).items()}
        metrics = self._longevity_metrics(preferences) + ('resting_heart_rate_bpm',)
        aggregates = self._aggregate_metrics(db, metrics, start, stamp)
        # Resting HR previously shared the insight window's lower bound.
        aggregates['resting_heart_rate_bpm'].pop('0001-01-01', None)
        return self.longevity_at(stamp, preferences, workouts, aerobic, (nights, observations), aggregates)

    def memory_selection(self, db, params):
        if not self.warehouse.config.family:
            return None
        if set(params) - {'member_id', 'include_expired'}:
            raise DesktopRequestError()
        member = resolve_member(db, params.get('member_id'))
        return member_memory_slug(db, member), query_flag(params, 'include_expired'), member

    def memory(self, slug, expired, member):
        store = MarkdownMemoryStore(self.warehouse.config.resolve_memory_root())
        return store.get_member_memory(slug, include_expired=expired, today=member_today(self.warehouse), member_id=member)

    def experiments(self, db, params):
        status = params.get('status')
        if status is not None and status not in EXPERIMENT_STATUSES:
            raise DesktopRequestError()
        predicate = ' AND status=?' if status is not None else ''
        items = [dict(zip(EXPERIMENT_COLUMNS, row)) for row in db.execute(
            'SELECT '+','.join(EXPERIMENT_COLUMNS)+' FROM member_experiments '
            'WHERE member_id=desktop_member()'+predicate+' ORDER BY started_date DESC,experiment_id DESC',
            (status,) if status is not None else (),
        )]
        today = member_today(self.warehouse).isoformat()
        start = days_before(today, 90)
        recent_logs = self.summary_repository(db).get_behavior_logs(start, today)
        logs_by_tag = defaultdict(list)
        for log in recent_logs:
            logs_by_tag[log['tag_key']].append(log)
        _, observations = self.insight_metrics(
            db, days_before(today, 89), today, {item['target_metric'] for item in items},
        )
        for item in items:
            impact = compute_experiment_impacts(today, logs_by_tag[item['tag_key']], observations,
                                                target_metric=item['target_metric'], tag_key=item['tag_key'])
            item['sample_progress'] = dict(yes_count=impact['yes_count'], no_count=impact['no_count'],
                                           minimum_per_group=5, window=impact['window'])
            item['impact'] = impact
        active = db.execute("SELECT COUNT(*) FROM member_experiments WHERE member_id=desktop_member() AND status='active'").fetchone()[0]
        return dict(items=items, recent_logs=recent_logs, active_experiment_count=active)

    def daily(self, db, stamp, *, metrics=None):
        if metrics is None:
            metrics = {metric: self._aggregates(db, metric, stamp, stamp).get(stamp, {}).get('value')
                       for metric in ('steps', 'resting_heart_rate_bpm')}
        sleep = self._sleep_summary(self._sleep_rows(db, stamp, stamp))
        workouts = db.execute('SELECT COUNT(*),SUM(duration_sec) FROM health_workouts WHERE member_id=desktop_member() AND local_date=? AND is_deleted=0', (stamp,)).fetchone()
        metrics['sleep_hours'] = sleep['asleep_total_minutes'] / 60 if sleep['asleep_total_minutes'] is not None else None
        metrics['workout_count'] = workouts[0] if workouts[0] else None
        return metrics, sleep, workouts

    def days(self, db, params, route):
        clause, args = self.date_filter(params, 'd')
        limit = limit_value(params, 30, 90)
        context = self.cursor_context(db, route, params)
        direction, key = self._decode_cursor(params['cursor'], context) if 'cursor' in params else ('next', None)
        if 'from' in params and 'to' in params:
            sql = ("WITH RECURSIVE dates(d) AS (SELECT ? UNION ALL SELECT date(d,'+1 day') FROM dates WHERE d<?) "
                   'SELECT d _sort_time,d _sort_id FROM dates')
            args = [params['from'], params['to']]
        else:
            sql = 'SELECT d _sort_time,d _sort_id FROM (' + self.observed_dates_sql() + ') WHERE 1=1' + clause
        # Materialize only distinct dates once. The former page + two EXISTS
        # repeated the full UNION and sleep attribution three times.
        dates = [row[0] for row in db.execute('SELECT _sort_time FROM (' + sql + ') ORDER BY _sort_time', args)]
        # Compare both tuple fields, just as page() does for an authenticated cursor.
        keys = [(stamp, stamp) for stamp in dates]
        if key is None:
            selected = keys[-limit:]
        elif direction == 'next':
            boundary = bisect_left(keys, tuple(key))
            selected = keys[max(0, boundary-limit):boundary]
        else:
            boundary = bisect_right(keys, tuple(key))
            selected = keys[boundary:boundary+limit]
        rows = [dict(_sort_time=stamp, _sort_id=identifier) for stamp, identifier in reversed(selected)]
        next_cursor = prev_cursor = None
        if selected:
            if bisect_left(keys, selected[0]):next_cursor = self._cursor(context, 'next', list(selected[0]))
            if bisect_right(keys, selected[-1]) < len(keys):prev_cursor = self._cursor(context, 'prev', list(selected[-1]))
        paging = dict(next_cursor=next_cursor, prev_cursor=prev_cursor, limit=limit, has_more=next_cursor is not None)
        items = []
        fields = ('steps', 'sleep_hours', 'resting_heart_rate_bpm', 'active_energy_kcal', 'exercise_minutes', 'workout_count')
        if not rows:return dict(items=items, **paging)
        page_start, page_end = rows[-1]['_sort_time'], rows[0]['_sort_time']
        metrics = ('steps', 'resting_heart_rate_bpm', 'active_energy_kcal', 'exercise_minutes')
        expressions = ','.join(f"{SAMPLE_METRIC_MAP[metric][5]}(CASE WHEN metric_type='{metric}' THEN value END)"
                               for metric in metrics)
        samples_by_date, offsets_by_date = {}, {}
        for stamp, *values in db.execute(
            'SELECT local_date,' + expressions + ',CASE WHEN MIN(timezone)=MAX(timezone) '
            'AND COUNT(timezone)=COUNT(*) THEN MIN(timezone) END '
            'FROM health_samples WHERE member_id=desktop_member() AND is_deleted=0 '
            'AND local_date BETWEEN ? AND ? GROUP BY local_date', (page_start, page_end),
        ):
            samples_by_date[stamp] = dict(zip(metrics, map(number, values[:-1])))
            offsets_by_date[stamp] = optional_offset(values[-1])
        sleep_by_date = {}
        for row in self._sleep_rows(db, page_start, page_end):
            sleep_by_date.setdefault(row[8], []).append(row)
        workouts = dict(db.execute('SELECT local_date,COUNT(*) FROM health_workouts WHERE member_id=desktop_member() AND is_deleted=0 AND local_date BETWEEN ? AND ? '
                                   'GROUP BY local_date', (page_start, page_end)))
        for row in rows:
            stamp = row['_sort_time']
            values = dict(samples_by_date.get(stamp, {metric: None for metric in metrics}))
            asleep = self._sleep_summary(sleep_by_date.get(stamp, []))['asleep_total_minutes']
            values['sleep_hours'] = asleep / 60 if asleep is not None else None
            values['workout_count'] = workouts.get(stamp)
            values = {key: values[key] for key in fields}
            missing = [key for key, value in values.items() if value is None]
            quality = 'no_data' if len(missing) == len(values) else ('partial_missing' if missing else ('contains_zero' if 0 in values.values() else 'complete'))
            items.append(dict(local_date=stamp, timezone=offsets_by_date.get(stamp), **values,
                              quality=quality, quality_notes=['缺少 ' + key for key in missing], source_window_summary='本地归属日 ' + stamp,
                              generated_at=self.now, version=VERSION))
        return dict(items=items, **paging)

    def overview(self, db, params, repo, preferences):
        stamp = day(params['date']) if 'date' in params else self.latest(db)
        anchor = stamp or member_today(self.warehouse).isoformat()
        ordinal = date.fromisoformat(anchor).toordinal()
        nights, observations = {}, {}
        if ordinal > 30:
            start = max('0001-01-02', days_before(anchor, 119 if ordinal > 119 else 29))
            nights, observations = repo.get_insight_observations(start, anchor)

        # Steps serve the daily KPI, seven-day mean and longevity. Only the
        # anchor needs heart-rate extrema. Resting HR is already in insights.
        keys = self._longevity_metrics(preferences) if ordinal > 119 else ('steps',)
        if stamp:
            keys += ('heart_rate_bpm',)
            if ordinal <= 30:
                keys += ('resting_heart_rate_bpm',)
        aggregates = self._aggregate_metrics(db, keys, days_before(anchor, 119 if ordinal > 119 else 6),
                                             anchor, last_day_only=('heart_rate_bpm', 'resting_heart_rate_bpm'))
        seven_day_avg = None
        heart_min = heart_max = None
        if stamp:
            first = (date.fromisoformat(stamp) - timedelta(days=6)).isoformat()
            steps = aggregates['steps']
            values = [item['value'] for d, item in steps.items() if d >= first and item['value'] is not None]
            if values:
                seven_day_avg = sum(values) / len(values)
            heart = aggregates.pop('heart_rate_bpm').get(stamp, {})
            heart_min, heart_max = heart.get('min_value'), heart.get('max_value')
            rest = (observations.get(stamp, {}).get('resting_heart_rate_bpm') if ordinal > 30
                    else aggregates['resting_heart_rate_bpm'].get(stamp, {}).get('value'))
            metrics, sleep, workouts = self.daily(db, stamp, metrics=dict(
                steps=steps.get(stamp, {}).get('value'), resting_heart_rate_bpm=number(rest)))
        else:
            metrics = dict(steps=None, resting_heart_rate_bpm=None, sleep_hours=None, workout_count=None)
            sleep, workouts = self._sleep_summary([]), (0, None)
        rest = metrics['resting_heart_rate_bpm']
        heart_value = rest if rest is not None else heart_max
        counts, last = self.counts(db)
        recent = {key: counts[key] for key in ('committed_batches', 'a2_receipts_posted', 'a2_receipts_pending', 'jobs_queued_or_leased')}
        recent['last_committed_at'] = last
        stages = {stage + '_min': sleep['stage_minutes'][stage] for stage in ('deep', 'core', 'rem', 'asleep', 'awake', 'in_bed', 'unknown')}
        brief = None
        if stamp:
            description = '步数暂无记录' if metrics['steps'] is None else f"已记录 {metrics['steps']:g} 步"
            brief = dict(local_date=stamp, provenance='local_deterministic', headline='本机健康记录', summary_paragraphs=[description + '。数据仅来自本机已入库记录。'],
                         generated_at=self.now, summary_version=VERSION, cloud_audit_ref=None, model_label=None, non_medical_disclaimer=DISCLAIMER)
        readiness = baseline = teaser = None
        loads = {}
        if ordinal > 30:
            insight_start = days_before(anchor, 29)
            insights = repo._daily_insights(anchor,
                {stamp: night for stamp, night in nights.items() if stamp >= insight_start},
                {stamp: values for stamp, values in observations.items() if stamp >= insight_start}, preferences)
            readiness = insights['readiness']
            baseline = {factor['factor_key']: factor for factor in readiness['factors']}
            baseline.update(status=readiness['status'], coverage=readiness['coverage'],
                            vitals={metric: insights['baseline_summary'][metric] for metric in VITAL_METRICS},
                            vitals_cluster=insights['vitals_cluster'], derived_insights=insights['derived_insights'])
        if ordinal > 119:
            workouts_by_date, loads, aerobic = self.training_history(db, days_before(anchor, 119), anchor, preferences)
            longevity = self.longevity_at(anchor, preferences, workouts_by_date, aerobic,
                                          (nights, observations), aggregates)
            teaser = self.longevity_teaser(longevity)
        return dict(local_date=stamp, brief=brief, kpis=dict(
            steps=dict(state=state(metrics['steps']), value=metrics['steps'], unit='count', seven_day_avg=seven_day_avg),
            sleep_hours=dict(state=state(metrics['sleep_hours']), value=metrics['sleep_hours'], unit='h', stages=stages),
            heart_rate=dict(state=state(heart_value), resting_bpm=rest, min_bpm=heart_min, max_bpm=heart_max, unit='bpm'),
            workouts=dict(state=state(metrics['workout_count']), count=metrics['workout_count'], total_duration_sec=number(workouts[1]))),
            recent_sync=recent, readiness=readiness, baseline_summary=baseline, member_preferences=preferences,
            latest_agent_brief=self.latest_agent_brief(db, stamp), longevity_teaser=teaser,
            acwr_7d_28d=self.acwr(anchor, loads))

    @staticmethod
    def longevity_teaser(longevity):
        dimensions = {item['dimension_key']: item for item in longevity['dimensions']}
        changes = [item['relative_change'] for item in dimensions.values() if item['relative_change'] is not None]
        change = sum(changes) / len(changes) if changes else None
        velocity = (next((tier for tier, lower in VELOCITY_THRESHOLDS.items() if change >= lower), 'declining')
                    if change is not None else None)
        keys = ('dimension_key', 'display_name', 'level_label', 'level_tier', 'velocity', 'velocity_label')
        return dict(status=longevity['status'], coverage=longevity['coverage'], recent_window=longevity['recent_window'],
                    overall_velocity=velocity, overall_velocity_label=VELOCITY_LABELS.get(velocity),
                    elder_mobility_included='mobility' in dimensions,
                    positive_pillars=[{key: dimensions[item][key] for key in keys} for item in longevity['positive_pillars']],
                    improvement_levers=[{key: dimensions[item][key] for key in keys} for item in longevity['improvement_levers']])

    @staticmethod
    def latest_agent_brief(db, stamp):
        if stamp is None:
            return None
        rows = db.execute(
            "SELECT record_id,record_key,title,substr(summary_markdown,1,400),model_label,updated_at "
            "FROM member_agent_records WHERE member_id=desktop_member() AND record_type='daily_brief' AND local_date=? "
            "AND record_key IN ('morning_outlook','evening_review') ORDER BY updated_at DESC,record_id DESC", (stamp,),
        ).fetchall()
        if not rows:
            return None
        result = dict(local_date=stamp, latest=None, morning_outlook=None, evening_review=None)
        for record_id, key, title, summary, model, updated_at in rows:
            preview = dict(record_id=record_id, record_key=key, title=title, summary_markdown=summary,
                           model_label=model, updated_at=updated_at)
            if result['latest'] is None:
                result['latest'] = preview
            result[key] = preview
        return result

    def pipeline(self, db, params, route):
        counts, _ = self.counts(db)
        published = 'EXISTS(SELECT 1 FROM rm3_result_deliveries d WHERE d.commit_id=b.commit_id AND d.published=1)' if self.warehouse.has_historical_results else '0'
        sql = ('SELECT b.committed_at _sort_time,b.commit_id _sort_id,i.sample_count,i.sleep_segment_count,i.workout_count,'
               'EXISTS(SELECT 1 FROM rm3_receipts r WHERE r.commit_id=b.commit_id AND r.posted=1) posted,'
               "COALESCE(j.state,'unknown') job_state," + published + ' published '
               'FROM rm3_batches b LEFT JOIN ingest_batches i '
               'ON i.id=b.ingest_id AND i.member_id=b.member_id AND i.device_id=b.device_id '
               'LEFT JOIN rm3_jobs j ON j.commit_id=b.commit_id WHERE b.member_id=desktop_member()')
        rows, paging = self.page(db, sql, [], route, params, 50, 100)
        items = [dict(short_ref=self.reference('batch', row['_sort_id']), committed_at=iso(row['_sort_time']),
                      sample_count=row['sample_count'] or 0, sleep_segment_count=row['sleep_segment_count'] or 0, workout_count=row['workout_count'] or 0,
                      a2_receipt_posted=bool(row['posted']), job_state=row['job_state'], result_published=bool(row['published'])) for row in rows]
        return dict(counts=counts, a2_disclaimer='A2 仅确认可靠入库，不代表模型简报已生成。',
                    cloud_model=dict(enabled=False, stage_label='家庭仓库' if self.warehouse.config.family else 'PD-S2A 零模型',
                                     planned_policy='由成员授权 Personal Agent。' if self.warehouse.config.family else 'PD-S2B 另行接入受控聚合简报。'), items=items, **paging)

    def audit(self, db, params, route, *, member_filtered=False):
        from .mcp_server import TOOLS

        actions = AUDIT_ACTIONS.copy()
        if self.warehouse.config.family:
            outcomes = {
                200: '请求成功', 201: '记录已创建', 202: '通知已接收', 400: '请求格式无效',
                401: '凭据无效', 403: '请求未获授权', 404: '接口或方法不存在',
                405: '请求方法不受支持', 409: '写入冲突', 422: '文件格式损坏', 503: '处理暂不可用',
            }
            names = {'mcp', 'unknown'} | {name for tool in TOOLS for name in (tool.name, tool.path)}
            actions.update({f'agent.{name}.{code}': ('Personal Agent', 'Agent ' + summary)
                            for name in names for code, summary in outcomes.items()})
            for tool in TOOLS:
                if tool.path.startswith('memory') or tool.path == 'behavior-logs':
                    category = 'Agent 记忆' if tool.path.startswith('memory') else 'Agent 微日志'
                    for name in (tool.path, tool.name):
                        for code, summary in outcomes.items():
                            actions[f'agent.{name}.{code}'] = (category, category + summary)
        sql = ("SELECT created_at _sort_time,id _sort_id,actor,action FROM audit_log a "
               "WHERE actor IN ('mac-owner','agent-token') AND action IN (" + ','.join('?' for _ in actions) + ")")
        association = "CASE WHEN json_valid(a.scope_json) THEN json_extract(a.scope_json,'$.member_id') END"
        sql += (" AND (EXISTS (SELECT 1 FROM rm3_batches b WHERE a.resource_type='relay-commit' "
                "AND b.commit_id=a.resource_id AND b.member_id=desktop_member()) OR "
                "(a.resource_type<>'relay-commit' AND (" + association + "=desktop_member()")
        if not member_filtered:
            sql += " OR (" + association + " IS NULL)"
        sql += ")))"
        rows, paging = self.page(db, sql, tuple(actions), route, params, 50, 100)
        items = [dict(event_ref=self.reference('audit', row['_sort_id']), created_at=iso(row['_sort_time']),
                      actor=row['actor'], action=row['action'], resource_type=actions[row['action']][0],
                      summary=actions[row['action']][1]) for row in rows]
        return dict(items=items, **paging)

    def records(self, db, params, route, *, token_id=None):
        clause,args=self.date_filter(params,'local_date')
        kind=params.get('record_type')
        if kind is not None:
            if kind not in ('daily_brief','monitoring_record'):
                raise DesktopRequestError()
            clause+=' AND record_type=?'
            args.append(kind)
        for name in ('record_key', 'record_key_prefix'):
            if name not in params:
                continue
            value = params[name]
            if not valid_record_key(value):
                raise DesktopRequestError()
            if name == 'record_key':
                clause += ' AND record_key=?'
                args.append(value)
            else:
                clause += ' AND substr(record_key,1,length(?))=?'
                args.extend((value, value))
        sql=('SELECT local_date _sort_time,record_id _sort_id,record_id,record_type,local_date,record_key,title,'
             'summary_markdown,payload_json,model_label,created_at,updated_at FROM member_agent_records '
             'WHERE member_id=desktop_member()'+clause)
        rows,paging=self.page(db,sql,args,route,params,30,100,token_id=token_id)
        for row in rows:
            del row['_sort_time'],row['_sort_id']
            row['payload_json']=json.loads(row['payload_json'])
        return dict(items=rows,**paging)

    def query(self, db, route, params):
        if route.startswith('/local/v2/members/') and route.count('/') == 4:
            if params:
                raise DesktopRequestError()
            return member_details(db, resolve_member(db, route.rsplit('/', 1)[1]))
        member=params.get('member_id')
        audit_route = route == '/local/v2/audit/events'
        if member is not None and route != '/local/v2/members':
            if not audit_route:
                params={k:v for k,v in params.items() if k!='member_id'}
        else:
            member=None
        selected=resolve_member(db,member)
        db.create_function('desktop_member',0,lambda: selected,deterministic=True)
        register_sleep_dates(db, selected)
        if self.warehouse.config.family and route in ('/local/v2/agent-schedules','/local/v2/agent-schedules/preview'):
            from .mac_schedules import assess, settings_view
            if route.endswith('/preview'):
                if set(params)!={'slot'}:
                    raise DesktopRequestError()
                return assess(db,self.warehouse,selected,params['slot'],self.warehouse.clock())
            if params:
                raise DesktopRequestError()
            return settings_view(db,self.warehouse,selected)
        allowed = {
            '/local/v2/status': (), '/local/v2/members': (), '/local/v2/records': ('record_type','record_key','record_key_prefix','from','to','cursor','limit'),
            '/local/v2/overview': ('date',), '/local/v2/days': ('from', 'to', 'cursor', 'limit'),
            '/local/v2/metrics/catalog': ('include_optional',), '/local/v2/sleep/segments': ('date', 'from', 'to', 'include_deleted'),
            '/local/v2/workouts': ('from', 'to', 'workout_type', 'cursor', 'limit', 'include_deleted'),
            '/local/v2/longevity': ('date',), '/local/v2/experiments': ('status',),
            '/local/v2/weekly-review-trends': ('week_id',),
            '/local/v2/sync/pipeline': ('cursor', 'limit'), '/local/v2/audit/events': ('cursor', 'limit', 'member_id'),
        }
        # Bind the reader and preferences to this query's selected member and snapshot.
        repo = self.summary_repository(db, selected)
        parts = route.split('/')
        if len(parts) == 6 and parts[:4] == ['', 'local', 'v2', 'metrics']:
            metric, action = parts[4:]
            if action not in ('trend', 'samples') or (metric not in SAMPLE_METRIC_MAP and (metric, action) != (NIGHT_HRV[0], 'trend')):
                raise DesktopRequestError()
            accepted = ('from', 'to', 'limit', 'include_baseline') if action == 'trend' else ('from', 'to', 'cursor', 'limit', 'include_deleted')
            if set(params) - set(accepted):raise DesktopRequestError()
            result = self.trend(db, metric, params, repo=repo) if action == 'trend' else self.samples(db, metric, params, route)
            return self.project_insights(db, result, repo.get_member_preferences())
        if route not in allowed:return None
        if set(params) - set(allowed[route]):raise DesktopRequestError()
        preferences = None
        if route in ('/local/v2/overview', '/local/v2/longevity', '/local/v2/weekly-review-trends'):
            preferences = preferences_view(repo.get_member_preferences())
        handlers = {'/local/v2/status': lambda: self.status(db),
                    '/local/v2/members': lambda: {'items':members(db)}, '/local/v2/records': lambda: self.records(db,params,route), '/local/v2/overview': lambda: self.overview(db, params, repo, preferences),
                    '/local/v2/days': lambda: self.days(db, params, route), '/local/v2/metrics/catalog': lambda: self.catalog(db, params, repo),
                    '/local/v2/sleep/segments': lambda: self.sleep(db, params), '/local/v2/workouts': lambda: self.workouts(db, params, route),
                    '/local/v2/longevity': lambda: self.longevity(db, params, repo, preferences), '/local/v2/experiments': lambda: self.experiments(db, params),
                    '/local/v2/weekly-review-trends': lambda: self.weekly_review_trends(db, params, repo, preferences),
                    '/local/v2/sync/pipeline': lambda: self.pipeline(db, params, route), '/local/v2/audit/events': lambda: self.audit(db, params, route, member_filtered=member is not None)}
        result = handlers[route]()
        if route in ('/local/v2/overview', '/local/v2/sleep/segments', '/local/v2/workouts',
                     '/local/v2/longevity', '/local/v2/experiments', '/local/v2/records', '/local/v2/metrics/catalog',
                     '/local/v2/weekly-review-trends'):
            if preferences is None:
                preferences = repo.get_member_preferences()
            return self.project_insights(db, result, preferences)
        return result

    def weekly_review_trends(self, db, params, repo, preferences):
        period = resolve_review_period(member_today(self.warehouse), params.get('week_id'))
        start = (period.end - timedelta(days=83)).isoformat()
        _, daily = read_weekly_observations(db, self, start, period.anchor_end.isoformat(),
                                              ('steps', 'exercise_minutes', 'resting_heart_rate_bpm'), {'hrv_ms'})
        return desktop_weekly_trends(period, daily, member_id=repo.member_id, timezone=self.warehouse.config.timezone,
                                     hide_scores_mode=bool(preferences.get('hide_scores_mode')))

    def project_insights(self, db, result, preferences=None):
        if preferences is None:
            preferences = self.summary_repository(db).get_member_preferences()
        hidden = bool(preferences.get('hide_scores_mode'))
        return apply_hide_scores_projection(result, hidden)
