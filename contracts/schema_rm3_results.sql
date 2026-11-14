-- Additive schema for the explicitly initialized, single-device results profile.
CREATE TABLE rm3_result_scope(
    singleton INTEGER PRIMARY KEY CHECK(singleton=1),
    pairing BLOB NOT NULL
);
CREATE TABLE rm3_result_completions(
    job_id TEXT PRIMARY KEY REFERENCES rm3_jobs(id),
    completed_at INTEGER NOT NULL
);
CREATE TABLE rm3_result_deliveries(
    commit_id TEXT PRIMARY KEY REFERENCES rm3_batches(commit_id),
    envelope_id TEXT NOT NULL UNIQUE REFERENCES rm3_receipts(envelope_id),
    receipt_expires_at INTEGER NOT NULL,
    expires_at INTEGER,
    ciphertext BLOB CHECK(length(ciphertext)<=8192),
    published INTEGER NOT NULL DEFAULT 0 CHECK(published IN (0,1)),
    CHECK(ciphertext IS NULL OR expires_at IS NOT NULL),
    CHECK(expires_at IS NULL OR expires_at<=receipt_expires_at)
);
