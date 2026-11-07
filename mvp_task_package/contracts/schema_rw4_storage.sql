-- RW4 encrypted-only warehouse identity, durable replay and credential revocation.
CREATE TABLE IF NOT EXISTS rw4_identity (singleton INTEGER PRIMARY KEY CHECK(singleton=1), warehouse_id TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS rw4_replay (
 device_id TEXT NOT NULL, stamp INTEGER NOT NULL, digest TEXT NOT NULL,
 PRIMARY KEY(device_id, stamp, digest)
);
CREATE INDEX IF NOT EXISTS rw4_replay_expiry ON rw4_replay(stamp);
CREATE TABLE IF NOT EXISTS rw4_revoked (digest TEXT PRIMARY KEY, revoked_at TEXT NOT NULL);
