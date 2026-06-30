-- schema_contract_v1.sql
-- Local-first health warehouse MVP schema.
-- Production storage must use SQLCipher or equivalent encrypted local store.

CREATE TABLE IF NOT EXISTS schema_version (
  version TEXT PRIMARY KEY,
  applied_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS registered_devices (
  device_id TEXT PRIMARY KEY,
  display_name TEXT,
  secret_ref TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'active',
  created_at TEXT NOT NULL,
  last_seen_at TEXT
);

CREATE TABLE IF NOT EXISTS ingest_batches (
  id TEXT PRIMARY KEY,
  device_id TEXT NOT NULL,
  source TEXT NOT NULL,
  received_at TEXT NOT NULL,
  sent_at TEXT,
  sample_count INTEGER DEFAULT 0,
  workout_count INTEGER DEFAULT 0,
  sleep_segment_count INTEGER DEFAULT 0,
  status TEXT NOT NULL,
  affected_dates_json TEXT NOT NULL DEFAULT '[]',
  payload_hash TEXT,
  error_message TEXT,
  FOREIGN KEY(device_id) REFERENCES registered_devices(device_id)
);

CREATE TABLE IF NOT EXISTS health_sources (
  id TEXT PRIMARY KEY,
  source_name TEXT,
  source_device TEXT,
  source_bundle_id TEXT,
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS health_samples (
  id TEXT PRIMARY KEY,
  external_uuid TEXT NOT NULL,
  metric_type TEXT NOT NULL,
  original_type TEXT NOT NULL,
  value REAL,
  unit TEXT,
  start_time_utc TEXT NOT NULL,
  end_time_utc TEXT NOT NULL,
  local_date TEXT NOT NULL,
  timezone TEXT,
  source_id TEXT,
  device_id TEXT NOT NULL,
  operation TEXT NOT NULL DEFAULT 'upsert',
  is_deleted INTEGER NOT NULL DEFAULT 0,
  metadata_json TEXT NOT NULL DEFAULT '{}',
  first_seen_batch_id TEXT,
  last_seen_batch_id TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE(external_uuid, metric_type, device_id),
  FOREIGN KEY(source_id) REFERENCES health_sources(id)
);

CREATE INDEX IF NOT EXISTS idx_health_samples_metric_date ON health_samples(metric_type, local_date);
CREATE INDEX IF NOT EXISTS idx_health_samples_time ON health_samples(start_time_utc, end_time_utc);

CREATE TABLE IF NOT EXISTS health_workouts (
  id TEXT PRIMARY KEY,
  external_uuid TEXT NOT NULL,
  workout_type TEXT NOT NULL,
  start_time_utc TEXT NOT NULL,
  end_time_utc TEXT NOT NULL,
  local_date TEXT NOT NULL,
  duration_sec INTEGER,
  total_energy_kcal REAL,
  distance_m REAL,
  avg_heart_rate REAL,
  max_heart_rate REAL,
  source_id TEXT,
  device_id TEXT NOT NULL,
  operation TEXT NOT NULL DEFAULT 'upsert',
  is_deleted INTEGER NOT NULL DEFAULT 0,
  metadata_json TEXT NOT NULL DEFAULT '{}',
  first_seen_batch_id TEXT,
  last_seen_batch_id TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE(external_uuid, device_id)
);

CREATE TABLE IF NOT EXISTS health_sleep_segments (
  id TEXT PRIMARY KEY,
  external_uuid TEXT NOT NULL,
  stage TEXT NOT NULL,
  start_time_utc TEXT NOT NULL,
  end_time_utc TEXT NOT NULL,
  local_date TEXT NOT NULL,
  source_id TEXT,
  device_id TEXT NOT NULL,
  operation TEXT NOT NULL DEFAULT 'upsert',
  is_deleted INTEGER NOT NULL DEFAULT 0,
  metadata_json TEXT NOT NULL DEFAULT '{}',
  first_seen_batch_id TEXT,
  last_seen_batch_id TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL,
  UNIQUE(external_uuid, device_id)
);

CREATE TABLE IF NOT EXISTS health_daily_summary (
  local_date TEXT PRIMARY KEY,
  summary_json TEXT NOT NULL,
  source_window_json TEXT NOT NULL,
  data_quality_json TEXT NOT NULL DEFAULT '{}',
  generated_at TEXT NOT NULL,
  version TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS health_weekly_summary (
  week_id TEXT PRIMARY KEY,
  summary_json TEXT NOT NULL,
  source_window_json TEXT NOT NULL,
  data_quality_json TEXT NOT NULL DEFAULT '{}',
  generated_at TEXT NOT NULL,
  version TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS health_baseline (
  id TEXT PRIMARY KEY,
  metric_type TEXT NOT NULL,
  window_start_date TEXT NOT NULL,
  window_end_date TEXT NOT NULL,
  baseline_json TEXT NOT NULL,
  data_quality_json TEXT NOT NULL DEFAULT '{}',
  generated_at TEXT NOT NULL,
  version TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS event_outbox (
  id TEXT PRIMARY KEY,
  event_type TEXT NOT NULL,
  payload_json TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  attempts INTEGER NOT NULL DEFAULT 0,
  next_retry_at TEXT,
  created_at TEXT NOT NULL,
  delivered_at TEXT,
  consumed_at TEXT,
  error_message TEXT
);

CREATE INDEX IF NOT EXISTS idx_event_outbox_status_retry ON event_outbox(status, next_retry_at, created_at);

CREATE TABLE IF NOT EXISTS insights (
  id TEXT PRIMARY KEY,
  insight_type TEXT NOT NULL,
  title TEXT NOT NULL,
  observation TEXT NOT NULL,
  evidence_json TEXT NOT NULL,
  explanation TEXT NOT NULL,
  suggestion TEXT NOT NULL,
  confidence TEXT NOT NULL,
  data_range_json TEXT NOT NULL,
  source_context_hash TEXT,
  status TEXT NOT NULL DEFAULT 'active',
  created_by TEXT NOT NULL DEFAULT 'openclaw',
  created_at TEXT NOT NULL
);

CREATE TABLE IF NOT EXISTS feedback (
  id TEXT PRIMARY KEY,
  insight_id TEXT NOT NULL,
  feedback_type TEXT NOT NULL,
  comment TEXT,
  created_at TEXT NOT NULL,
  FOREIGN KEY(insight_id) REFERENCES insights(id)
);

CREATE TABLE IF NOT EXISTS audit_log (
  id TEXT PRIMARY KEY,
  actor TEXT NOT NULL,
  action TEXT NOT NULL,
  resource_type TEXT NOT NULL,
  resource_id TEXT,
  scope_json TEXT NOT NULL DEFAULT '{}',
  metadata_json TEXT NOT NULL DEFAULT '{}',
  created_at TEXT NOT NULL
);
