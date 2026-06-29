# health-server P1 security notes

P1 keeps the health-server local-first and does not implement ingest business logic.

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
