"""Atomic family warehouse migrations shared by SQLite and the SQLCipher owner."""

from datetime import datetime, timezone
import hashlib
import json
import re
import uuid

from .config import ConfigError

SCHEMA_V3 = 'schema_contract_v3'
SCHEMA_V4 = 'schema_contract_v4'
P0_CORE_METRIC_TYPES = frozenset({
    'steps', 'walking_running_distance_m', 'active_energy_kcal', 'exercise_minutes',
    'stand_hours', 'heart_rate_bpm', 'resting_heart_rate_bpm', 'hrv_ms',
    'vo2_max_ml_kg_min', 'walking_heart_rate_avg_bpm', 'body_mass_kg', 'bmi',
    'body_fat_percentage',
})
P1_METRIC_UNITS = {
    'respiratory_rate_bpm': 'count/min',
    'wrist_temperature_delta_c': 'degC',
    'oxygen_saturation_pct': '%',
    'walking_steadiness_pct': '%',
    'walking_speed_mps': 'm/s',
    'workout_effort_score': 'score',
    'mindful_minutes': 'min',
    'dietary_caffeine_mg': 'mg',
    'dietary_water_ml': 'mL',
}
P1_EXTENDED_METRIC_TYPES = frozenset(P1_METRIC_UNITS)
ALLOWED_SAMPLE_METRIC_TYPES = P0_CORE_METRIC_TYPES | P1_EXTENDED_METRIC_TYPES
WRIST_TEMPERATURE_RANGE_C = (25.0, 45.0)


def is_allowed_sample_metric(metric_type: str) -> bool:
    return metric_type in ALLOWED_SAMPLE_METRIC_TYPES


OWNED = {
    'registered_devices': 'device_id',
    'ingest_batches': 'device_id,id',
    'health_sources': 'id',
    'health_samples': 'external_uuid, metric_type, device_id',
    'health_sleep_segments': 'external_uuid, device_id',
    'health_workouts': 'external_uuid, device_id',
    'health_daily_summary': 'local_date',
    'health_weekly_summary': 'week_id',
    'health_baseline': 'id',
}
RM3_OWNED = {'rm3_pairings': 'device_id,epoch', 'rm3_batches': 'device_id,batch_id'}
DERIVED = {'health_daily_summary','health_weekly_summary','health_baseline'}
FAMILY_SCHEMA = """
CREATE TABLE family_members (
    member_id TEXT PRIMARY KEY, slug TEXT NOT NULL UNIQUE, display_name TEXT NOT NULL,
    role TEXT NOT NULL CHECK(role IN ('owner','member')),
    is_primary INTEGER NOT NULL DEFAULT 0 CHECK(is_primary IN (0,1)),
    created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
    CHECK((role='owner' AND is_primary=1) OR (role='member' AND is_primary=0))
);
CREATE UNIQUE INDEX family_members_primary ON family_members(is_primary) WHERE is_primary=1;
CREATE TABLE member_devices (
    device_id TEXT PRIMARY KEY, member_id TEXT NOT NULL REFERENCES family_members(member_id),
    display_name TEXT NOT NULL, pairing_epoch TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('active','revoked')),
    created_at TEXT NOT NULL, revoked_at TEXT
);
CREATE INDEX member_devices_member ON member_devices(member_id,status);
CREATE TABLE member_agent_tokens (
    token_id TEXT PRIMARY KEY, member_id TEXT NOT NULL REFERENCES family_members(member_id),
    label TEXT NOT NULL, token_sha256 TEXT NOT NULL UNIQUE, scopes_json TEXT NOT NULL,
    allow_l3_samples INTEGER NOT NULL DEFAULT 0 CHECK(allow_l3_samples IN (0,1)),
    allowed_metrics_json TEXT,
    can_write_records INTEGER NOT NULL DEFAULT 1 CHECK(can_write_records IN (0,1)),
    created_at TEXT NOT NULL, last_used_at TEXT, revoked_at TEXT
);
CREATE INDEX member_agent_tokens_member ON member_agent_tokens(member_id,revoked_at);
CREATE TABLE member_webhooks (
    webhook_id TEXT PRIMARY KEY, member_id TEXT NOT NULL REFERENCES family_members(member_id),
    label TEXT NOT NULL, target_url TEXT NOT NULL, secret_hmac_b64 TEXT,
    event_types_json TEXT NOT NULL, debounce_sec INTEGER NOT NULL DEFAULT 60,
    enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1)),
    last_triggered_at TEXT, last_status_code INTEGER, created_at TEXT
);
CREATE INDEX member_webhooks_member ON member_webhooks(member_id,enabled);
CREATE TABLE member_agent_records (
    record_id TEXT PRIMARY KEY, member_id TEXT NOT NULL REFERENCES family_members(member_id),
    record_type TEXT NOT NULL, local_date TEXT NOT NULL, record_key TEXT NOT NULL DEFAULT 'default',
    title TEXT NOT NULL, summary_markdown TEXT NOT NULL, payload_json TEXT NOT NULL DEFAULT '{}',
    model_label TEXT, created_by_token_id TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
    UNIQUE(member_id,record_type,local_date,record_key)
);
CREATE INDEX member_agent_records_page ON member_agent_records(member_id,local_date,record_id);
CREATE TABLE rm3_pairing_invites (
    invite_id TEXT PRIMARY KEY, member_id TEXT NOT NULL REFERENCES family_members(member_id),
    device_id TEXT NOT NULL, epoch TEXT NOT NULL, expires_at INTEGER NOT NULL,
    body BLOB, response_digest TEXT, request_id TEXT
);
CREATE TABLE rm3_admin_ops (
    request_id TEXT PRIMARY KEY, member_id TEXT NOT NULL,
    device_id TEXT NOT NULL, epoch TEXT NOT NULL,
    action TEXT NOT NULL CHECK(action IN ('enroll','revoke')), command BLOB,
    state TEXT NOT NULL CHECK(state IN ('pending','done','failed')),
    UNIQUE(device_id,epoch,action)
);
CREATE INDEX rm3_admin_ops_pending ON rm3_admin_ops(state,member_id);
CREATE TABLE member_deletions (
    member_id TEXT PRIMARY KEY, slug TEXT NOT NULL
);
CREATE TABLE member_webhook_outbox (
    webhook_id TEXT NOT NULL REFERENCES member_webhooks(webhook_id) ON DELETE CASCADE,
    member_id TEXT NOT NULL REFERENCES family_members(member_id),
    event_id TEXT NOT NULL UNIQUE, event_types_json TEXT NOT NULL, dates_json TEXT NOT NULL,
    created_at TEXT NOT NULL, due_at INTEGER NOT NULL, event_dates_json TEXT, PRIMARY KEY(webhook_id,member_id)
);
"""
# Additive FM3 extension, also applied when opening a warehouse already at v3.
WEBHOOK_DELIVERY_SCHEMA = """
CREATE INDEX IF NOT EXISTS member_webhook_outbox_due ON member_webhook_outbox(due_at);
CREATE TABLE IF NOT EXISTS member_webhook_deliveries (
    event_id TEXT PRIMARY KEY,
    webhook_id TEXT NOT NULL REFERENCES member_webhooks(webhook_id) ON DELETE CASCADE,
    member_id TEXT NOT NULL REFERENCES family_members(member_id),
    body BLOB NOT NULL,
    due_at INTEGER NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0 CHECK(attempts BETWEEN 0 AND 3),
    event_dates_json TEXT
);
CREATE INDEX IF NOT EXISTS member_webhook_deliveries_due ON member_webhook_deliveries(due_at,event_id);
CREATE INDEX IF NOT EXISTS member_webhook_deliveries_hook ON member_webhook_deliveries(webhook_id,member_id);
"""
INSIGHTS_SCHEMA = """
CREATE TABLE IF NOT EXISTS member_preferences (
    member_id TEXT PRIMARY KEY NOT NULL REFERENCES family_members(member_id) ON DELETE CASCADE,
    sleep_target_min INTEGER, max_hr_override INTEGER, age_years INTEGER, step_target INTEGER,
    elder_mobility_enabled INTEGER NOT NULL DEFAULT 0,
    hide_scores_mode INTEGER NOT NULL DEFAULT 0,
    health_age_opt_in INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS member_experiments (
    experiment_id TEXT PRIMARY KEY NOT NULL,
    member_id TEXT NOT NULL REFERENCES family_members(member_id) ON DELETE CASCADE,
    tag_key TEXT NOT NULL, title TEXT NOT NULL, target_metric TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('active','paused','completed','archived')),
    started_date TEXT NOT NULL, ended_date TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
    UNIQUE(member_id,tag_key,started_date)
);
CREATE INDEX IF NOT EXISTS member_experiments_status ON member_experiments(member_id,status,started_date);
CREATE TABLE IF NOT EXISTS member_behavior_logs (
    log_id TEXT PRIMARY KEY NOT NULL,
    member_id TEXT NOT NULL REFERENCES family_members(member_id) ON DELETE CASCADE,
    local_date TEXT NOT NULL, tag_key TEXT NOT NULL,
    occurred INTEGER NOT NULL CHECK(occurred IN (0,1)),
    value_text TEXT, logged_time_local TEXT,
    source TEXT NOT NULL CHECK(source IN ('agent_chat','healthkit_auto','mac_correction')),
    created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
    UNIQUE(member_id,local_date,tag_key)
);
CREATE INDEX IF NOT EXISTS member_behavior_logs_tag ON member_behavior_logs(member_id,tag_key,local_date);
CREATE INDEX IF NOT EXISTS health_sleep_segments_member_end
    ON health_sleep_segments(member_id,end_time_utc) WHERE is_deleted=0;
CREATE INDEX IF NOT EXISTS health_samples_member_metric_start
    ON health_samples(member_id,metric_type,start_time_utc) WHERE is_deleted=0;
"""
SCHEDULE_SCHEMA = """
CREATE UNIQUE INDEX IF NOT EXISTS member_webhooks_member_id_webhook_id
    ON member_webhooks(member_id, webhook_id);
CREATE TABLE IF NOT EXISTS member_agent_schedules (
    member_id TEXT PRIMARY KEY REFERENCES family_members(member_id),
    enabled INTEGER NOT NULL DEFAULT 0 CHECK(enabled IN (0,1)),
    webhook_id TEXT,
    morning_enabled INTEGER NOT NULL DEFAULT 1 CHECK(morning_enabled IN (0,1)),
    morning_start_local TEXT NOT NULL DEFAULT '07:00',
    morning_end_local TEXT NOT NULL DEFAULT '10:30',
    morning_late_cutoff_local TEXT NOT NULL DEFAULT '11:00',
    evening_enabled INTEGER NOT NULL DEFAULT 1 CHECK(evening_enabled IN (0,1)),
    evening_start_local TEXT NOT NULL DEFAULT '21:30',
    evening_end_local TEXT NOT NULL DEFAULT '22:00',
    evening_late_cutoff_local TEXT NOT NULL DEFAULT '22:15',
    weekly_monday_enabled INTEGER NOT NULL DEFAULT 1 CHECK(weekly_monday_enabled IN (0,1)),
    quiet_start_local TEXT NOT NULL DEFAULT '22:30',
    quiet_end_local TEXT NOT NULL DEFAULT '07:00',
    missing_data_action TEXT NOT NULL DEFAULT 'silent' CHECK(missing_data_action IN ('silent','remind_once')),
    updated_at TEXT NOT NULL,
    FOREIGN KEY(member_id, webhook_id) REFERENCES member_webhooks(member_id, webhook_id)
);
CREATE TABLE IF NOT EXISTS member_agent_schedule_runs (
    member_id TEXT NOT NULL REFERENCES family_members(member_id),
    schedule_slot TEXT NOT NULL CHECK(schedule_slot IN ('morning_outlook','evening_review','weekly_review')),
    local_date TEXT NOT NULL,
    timezone TEXT NOT NULL,
    trigger_kind TEXT NOT NULL CHECK(trigger_kind IN ('data_ready','window_cutoff_partial','missing_data_reminder','manual_test')),
    eligible_at TEXT NOT NULL,
    valid_until TEXT NOT NULL,
    event_id TEXT NOT NULL,
    event_type TEXT NOT NULL,
    reason TEXT NOT NULL,
    delivery_state TEXT NOT NULL CHECK(delivery_state IN ('queued','delivered','archived','failed','expired','missed_window','cancelled')),
    http_status INTEGER,
    record_id TEXT REFERENCES member_agent_records(record_id),
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(member_id, schedule_slot, local_date)
);
CREATE INDEX IF NOT EXISTS member_agent_schedule_runs_event
    ON member_agent_schedule_runs(member_id, event_id);
"""
INDEXES = {
    'health_samples': ('metric_type,local_date', 'start_time_utc,id'),
    'health_sleep_segments': ('local_date', 'start_time_utc,id'),
    'health_workouts': ('local_date', 'start_time_utc,id'),
    'ingest_batches': ('received_at,id',),
    'rm3_batches': ('committed_at,commit_id',),
}


def execute_ddl(db, sql):
    for statement in sql.split(';'):
        if statement.strip():
            db.execute(statement)


def ensure_webhook_delivery_schema(db):
    execute_ddl(db, WEBHOOK_DELIVERY_SCHEMA)
    for table in ('member_webhook_outbox', 'member_webhook_deliveries'):
        if not any(column[1] == 'event_dates_json' for column in db.execute(f'PRAGMA table_info({table})')):
            db.execute(f'ALTER TABLE {table} ADD COLUMN event_dates_json TEXT')


def ensure_family_schema(db, *, mac=False):
    """Ensure v3 ownership and the additive v4 schema in the caller's migration transaction."""
    migrate_v3(db, mac=mac)


def _ensure_insights_schema(db):
    # Also run for existing v4 warehouses, without changing their schema version.
    execute_ddl(db, SCHEDULE_SCHEMA)
    db.execute('CREATE INDEX IF NOT EXISTS health_samples_member_live_local_date '
               'ON health_samples(member_id,local_date) WHERE is_deleted=0')
    db.execute('CREATE INDEX IF NOT EXISTS audit_log_created_id_idx ON audit_log(created_at DESC,id DESC)')
    if db.execute('SELECT 1 FROM schema_version WHERE version=?', (SCHEMA_V4,)).fetchone():
        if not any(column[1] == 'step_target' for column in db.execute('PRAGMA table_info(member_preferences)')):
            db.execute('ALTER TABLE member_preferences ADD COLUMN step_target INTEGER')
        return
    execute_ddl(db, INSIGHTS_SCHEMA)
    db.execute('INSERT INTO schema_version VALUES (?,?)', (SCHEMA_V4, datetime.now(timezone.utc).isoformat()))


def ensure_legacy_revoked_ops(db, *, member=None, device=None):
    # Relay dependencies are optional for the plain SQLite warehouse.
    from .relay_crypto import ProtocolError, canonical, valid_uuid

    query = (
        'SELECT p.member_id,p.device_id,p.epoch FROM rm3_pairings p WHERE p.revoked=1 AND NOT EXISTS ('
        'SELECT 1 FROM rm3_admin_ops o WHERE o.member_id=p.member_id AND o.device_id=p.device_id AND o.epoch=p.epoch '
        # A new family enrollment also starts with revoked=1 until Relay confirms it.
        "AND (o.action='revoke' OR (o.action='enroll' AND o.state<>'done')))"
    )
    params = ()
    if member is not None:
        query += ' AND p.member_id=?'
        params += (member,)
    if device is not None:
        query += ' AND p.device_id=?'
        params += (device,)
    for member_id, device_id, epoch in db.execute(query, params).fetchall():
        try:
            valid_uuid(device_id)
            valid_uuid(epoch)
        except ProtocolError:
            raise ConfigError('invalid revoked pairing identifiers') from None
        request = str(uuid.uuid4())
        command = dict(action='revoke', request_id=request, device_id=device_id, pairing_epoch=epoch)
        db.execute("INSERT INTO rm3_admin_ops VALUES (?,?,?,?,'revoke',?,'pending')",
                   (request, member_id, device_id, epoch, canonical(command)))


def has_table(db, table):
    return db.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone() is not None


def primary_member(db):
    rows=db.execute('SELECT member_id FROM family_members WHERE is_primary=1').fetchall()
    if len(rows)!=1:
        raise ConfigError('warehouse requires one primary member')
    return rows[0][0]


def _row_digest(rows):
    digest=hashlib.sha256()
    for row in rows:
        encoded=repr(tuple(row)).encode('utf-8')
        digest.update(len(encoded).to_bytes(8,'big'))
        digest.update(encoded)
    return digest.digest()


def _rebuild(db, table, keys, owner):
    raw=db.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone()
    if raw is None:
        raise ConfigError('missing legacy table '+table)
    columns=[r[1] for r in db.execute(f'PRAGMA table_info({table})')]
    if 'member_id' in columns or not set(keys.replace(' ','').split(','))<=set(columns):
        raise ConfigError('unrecognized legacy table '+table)
    new='_v3_'+table
    body=raw[0].split('(',1)[1].rsplit(')',1)[0].strip()
    if table in DERIVED:
        body=re.sub(rf'\b{keys} TEXT PRIMARY KEY\b',f'{keys} TEXT NOT NULL',body)
        body+=f', PRIMARY KEY(member_id,{keys})'
        if table=='health_baseline':
            body+=', UNIQUE(member_id,metric_type,window_start_date,window_end_date)'
    elif table in ('health_samples','health_workouts','health_sleep_segments'):
        body=re.sub(r'UNIQUE\([^)]*\)',f'UNIQUE(member_id,{keys})',body,count=1)
        if table=='health_samples':
            body=body.replace('FOREIGN KEY(source_id) REFERENCES health_sources(id)',
                              'FOREIGN KEY(member_id,source_id) REFERENCES health_sources(member_id,id)')
    elif table in RM3_OWNED:
        body=body.replace(f'PRIMARY KEY({keys})',f'PRIMARY KEY(member_id,{keys})')
        if table=='rm3_batches':
            body=body.replace('ingest_id TEXT NOT NULL UNIQUE','ingest_id TEXT NOT NULL')
            body+=', FOREIGN KEY(member_id,device_id,ingest_id) REFERENCES ingest_batches(member_id,device_id,id)'
    else:
        body+=f', UNIQUE(member_id,{keys})'
        if table in ('registered_devices','health_sources'):
            body=body.replace(f'{keys} TEXT PRIMARY KEY',f'{keys} TEXT NOT NULL')
            body=body.removesuffix(f', UNIQUE(member_id,{keys})')+f', PRIMARY KEY(member_id,{keys})'
        if table=='ingest_batches':
            body=body.replace('FOREIGN KEY(device_id) REFERENCES registered_devices(device_id)',
                              'FOREIGN KEY(member_id,device_id) REFERENCES registered_devices(member_id,device_id)')
            body=body.replace('id TEXT PRIMARY KEY','id TEXT NOT NULL')
            body=body.removesuffix(f', UNIQUE(member_id,{keys})')+f', PRIMARY KEY(member_id,{keys})'
    # Declare the column before table constraints. The default supports legacy SQL
    # inserts by owner-only clients, while new requests always bind explicitly.
    definition=f"member_id TEXT NOT NULL DEFAULT '{owner}' REFERENCES family_members(member_id)"
    db.execute(f'CREATE TABLE {new} ({definition},{body})')
    old_cols=','.join(columns)
    db.execute(f'INSERT INTO {new} ({old_cols}) SELECT {old_cols} FROM {table}')
    old_count=db.execute(f'SELECT count(*) FROM {table}').fetchone()[0]
    count=db.execute(f'SELECT count(*) FROM {new} WHERE member_id=?',(owner,)).fetchone()[0]
    old_rows=db.execute(f'SELECT {old_cols} FROM {table} ORDER BY {keys}')
    new_rows=db.execute(f'SELECT {old_cols} FROM {new} WHERE member_id=? ORDER BY {keys}',(owner,))
    if old_count!=count or _row_digest(old_rows)!=_row_digest(new_rows):
        raise ConfigError('schema migration validation failed for '+table)
    db.execute(f'DROP TABLE {table}')
    db.execute(f'ALTER TABLE {new} RENAME TO {table}')
    for index, fields in enumerate(INDEXES.get(table,())):
        db.execute(f'CREATE INDEX {table}_member_{index} ON {table}(member_id,{fields})')


def bind_owner_devices(db, owner, now):
    devices={}
    for table in ('registered_devices','ingest_batches','health_samples','health_sleep_segments','health_workouts'):
        for (device,) in db.execute(f'SELECT DISTINCT device_id FROM {table} WHERE member_id=?',(owner,)):
            devices.setdefault(device,[])
    if has_table(db,'rm3_pairings'):
        for (device,) in db.execute(
            'SELECT device_id FROM rm3_batches WHERE member_id=? '
            'UNION SELECT r.device_id FROM rm3_receipts r JOIN rm3_batches b USING(commit_id) WHERE b.member_id=?',
            (owner,owner),
        ):
            devices.setdefault(device,[])
        for device,epoch,raw,revoked in db.execute('SELECT device_id,epoch,body,revoked FROM rm3_pairings WHERE member_id=?',(owner,)):
            parsed=json.loads(raw)
            try:
                valid=str(uuid.UUID(epoch))==epoch and parsed['device_id']==device and parsed['pairing_epoch']==epoch
            except (ValueError,TypeError,KeyError):
                valid=False
            devices.setdefault(device,[]).append((epoch,valid and not revoked))
    for device, epochs in devices.items():
        active=[epoch for epoch,valid in epochs if valid]
        if len(active)>1:
            raise ConfigError('ambiguous active legacy pairing')
        epoch=active[0] if active else (epochs[0][0] if epochs else str(uuid.uuid4()))
        metadata=db.execute('SELECT display_name,created_at FROM registered_devices WHERE member_id=? AND device_id=?',
                            (owner,device)).fetchone()
        name, created=metadata if metadata else (None,now)
        db.execute('INSERT OR IGNORE INTO member_devices VALUES (?,?,?,?,?,?,?)',
                   (device,owner,name or '历史设备',epoch,'active' if active else 'revoked',created,None if active else now))


def _upgrade_batch_keys(db, *, mac):
    info=db.execute('PRAGMA table_info(ingest_batches)').fetchall()
    keys=[row[1] for row in sorted(info,key=lambda row:row[5]) if row[5]]
    if keys==['member_id','device_id','id']:
        return
    if keys!=['member_id','id'] or db.execute('PRAGMA foreign_keys').fetchone()[0]:
        raise ConfigError('unrecognized or nonexclusive batch key migration')
    replacements={'ingest_batches': [('PRIMARY KEY(member_id,id)','PRIMARY KEY(member_id,device_id,id)')]}
    if mac:
        replacements['rm3_batches']=[
            ('ingest_id TEXT NOT NULL UNIQUE','ingest_id TEXT NOT NULL'),
            ('FOREIGN KEY(member_id,ingest_id) REFERENCES ingest_batches(member_id,id)',
             'FOREIGN KEY(member_id,device_id,ingest_id) REFERENCES ingest_batches(member_id,device_id,id)'),
        ]
    for table, changes in replacements.items():
        sql=db.execute("SELECT sql FROM sqlite_master WHERE type='table' AND name=?",(table,)).fetchone()[0]
        indexes=db.execute("SELECT sql FROM sqlite_master WHERE type='index' AND tbl_name=? AND sql IS NOT NULL",(table,)).fetchall()
        for old,new in changes:
            if old not in sql:
                raise ConfigError('unrecognized legacy batch definition: '+table)
            sql=sql.replace(old,new)
        temporary='_batch_key_'+table
        db.execute(f'CREATE TABLE {temporary} ('+sql.split('(',1)[1])
        db.execute(f'INSERT INTO {temporary} SELECT * FROM {table}')
        db.execute(f'DROP TABLE {table}')
        db.execute(f'ALTER TABLE {temporary} RENAME TO {table}')
        for (index,) in indexes:
            db.execute(index)


def migrate_v3(db, *, mac=False):
    if db.execute('SELECT 1 FROM schema_version WHERE version=?',(SCHEMA_V3,)).fetchone():
        primary_member(db)
        for table in OWNED | (RM3_OWNED if mac else {}):
            columns={row[1]:row[3] for row in db.execute(f'PRAGMA table_info({table})')}
            if columns.get('member_id')!=1:
                raise ConfigError('invalid schema v3: '+table)
        _upgrade_batch_keys(db,mac=mac)
        if mac:
            ensure_webhook_delivery_schema(db)
            ensure_legacy_revoked_ops(db)
        _ensure_insights_schema(db)
        if db.execute('PRAGMA foreign_key_check').fetchone():
            raise ConfigError('schema v3 foreign-key validation failed')
        return
    stored_versions={row[0] for row in db.execute('SELECT version FROM schema_version')}
    if stored_versions-{'schema_contract_v1','schema_contract_v2'}:
        raise ConfigError('unknown legacy schema version')
    if db.execute('PRAGMA foreign_keys').fetchone()[0]:
        raise ConfigError('schema migration requires exclusive foreign-key validation')
    now=datetime.now(timezone.utc).isoformat()
    owner=str(uuid.uuid4())
    execute_ddl(db,FAMILY_SCHEMA)
    if mac:
        ensure_webhook_delivery_schema(db)
    db.execute("INSERT INTO family_members VALUES (?,'owner','机主','owner',1,?,?)",(owner,now,now))
    for table,keys in (OWNED|(RM3_OWNED if mac else {})).items():
        _rebuild(db,table,keys,owner)
    bind_owner_devices(db,owner,now)
    if mac:
        ensure_legacy_revoked_ops(db)
    if primary_member(db)!=owner or db.execute('PRAGMA foreign_key_check').fetchone():
        raise ConfigError('schema v3 foreign-key validation failed')
    db.execute('INSERT INTO schema_version VALUES (?,?)',(SCHEMA_V3,now))
    _ensure_insights_schema(db)
