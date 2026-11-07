-- Additive, opt-in RW3 extension to the synthetic v2 warehouse.
-- Only newly ingested daily-update events are enrolled, in the ingest transaction.
BEGIN IMMEDIATE;
CREATE TABLE IF NOT EXISTS webhook_delivery (
    recipient TEXT NOT NULL,
    event_id TEXT NOT NULL REFERENCES event_outbox(id),
    state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'leased', 'delivered', 'failed')),
    attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts BETWEEN 0 AND 3),
    due_at REAL NOT NULL DEFAULT (CAST(strftime('%s','now') AS REAL)),
    lease_id TEXT,
    last_result TEXT,
    PRIMARY KEY (recipient, event_id),
    CHECK ((state = 'leased') = (lease_id IS NOT NULL))
);
CREATE INDEX IF NOT EXISTS webhook_delivery_due ON webhook_delivery(recipient, state, due_at);
COMMIT;
