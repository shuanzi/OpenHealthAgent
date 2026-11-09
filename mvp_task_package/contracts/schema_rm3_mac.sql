-- Synthetic Mac owner migration. All tables live in the same SQLCipher warehouse.
CREATE TABLE rm3_identity(singleton INTEGER PRIMARY KEY CHECK(singleton=1),version INTEGER NOT NULL,warehouse_id TEXT NOT NULL,db_key_id TEXT NOT NULL);
CREATE TABLE rm3_pairings(device_id TEXT NOT NULL,epoch TEXT NOT NULL,body BLOB NOT NULL,revoked INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(device_id,epoch));
CREATE TABLE rm3_credentials(purpose TEXT NOT NULL,key_id TEXT NOT NULL,digest TEXT NOT NULL,revoked INTEGER NOT NULL DEFAULT 0,PRIMARY KEY(purpose,key_id));
CREATE TABLE rm3_batches(device_id TEXT NOT NULL,batch_id TEXT NOT NULL,body_hash TEXT NOT NULL,commit_id TEXT NOT NULL UNIQUE,ingest_id TEXT NOT NULL UNIQUE,committed_at INTEGER NOT NULL,PRIMARY KEY(device_id,batch_id));
CREATE TABLE rm3_receipts(envelope_id TEXT PRIMARY KEY,device_id TEXT NOT NULL,epoch TEXT NOT NULL,header BLOB NOT NULL,envelope_hash TEXT NOT NULL,commit_id TEXT NOT NULL,receipt BLOB,posted INTEGER NOT NULL DEFAULT 0,FOREIGN KEY(commit_id) REFERENCES rm3_batches(commit_id));
CREATE TABLE rm3_jobs(id TEXT PRIMARY KEY,commit_id TEXT NOT NULL UNIQUE,dates BLOB NOT NULL,state TEXT NOT NULL DEFAULT 'queued' CHECK(state IN ('queued','leased','done')),attempts INTEGER NOT NULL DEFAULT 0,available_at INTEGER NOT NULL,lease_id TEXT,lease_until INTEGER,context BLOB,result BLOB,FOREIGN KEY(commit_id) REFERENCES rm3_batches(commit_id));
CREATE INDEX rm3_jobs_ready ON rm3_jobs(state,available_at);
