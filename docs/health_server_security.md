# health-server P1/P2 security notes

> 适用范围：原本地 MVP。历史报告与限制保留，不作为 Railway 部署或云端发布验收。当前停点见 [STATUS](STATUS.md)，托管差异见 [决策补充](decisions/0001-railway-post-p6-scope.md)。

P1/P2 keep the health-server local-first. P2 implements local ingest and light outbox persistence, but does not call OpenClaw or expose raw samples to OpenClaw.

Storage policy:
- `plaintext` is rejected in production.
- `plaintext` in `dev` or `test` requires `allow_plaintext_storage=true`.
- `sqlcipher` is represented as an encryption-mode abstraction in P1; this stage does not claim a SQLCipher driver is active, so initialization fails closed before creating a plaintext SQLite database.

Device authentication:
- HMAC uses `X-Device-Id`, `X-Timestamp`, and `X-Signature`.
- Canonical string is `METHOD`, full request target (`PATH` plus the raw query string when present), `TIMESTAMP`, `SHA256_HEX_BODY` separated by newlines.
- Timestamp skew defaults to 300 seconds.
- An in-memory replay guard rejects repeated `(device_id, timestamp, signature)` tuples in the same process.

Logging and audit:
- Raw payload-like keys such as `samples`, `workouts`, `sleep_segments`, and `payload` are redacted.
- Obvious sensitive keys such as `authorization`, `token`, `secret`, `signature`, and `external_uuid` are redacted.
- Device secrets are read from config/env and are not stored in `registered_devices`.

P2 outbox:
- `event_outbox` stores light events such as `health.raw.ingested` and `health.daily.updated`.
- Outbox payloads include batch metadata, counts, affected dates, and changed metric names only.
- Outbox payloads must not include raw sample arrays or `external_uuid` values.
