# P2 acceptance checklist

- `POST /api/v1/mobile/ingest-batch` requires valid device HMAC and returns `202` with accepted semantics.
- `GET /api/v1/mobile/sync-status` requires valid device HMAC and reports last batch, last success, pending outbox count, and server status.
- Fixture replay for `fixtures/ingest_batch_sample.json` persists samples, workouts, and sleep segments.
- Replaying the same `batch_id` does not duplicate rows or outbox events.
- Reusing the same `batch_id` for a different payload returns `409` without echoing raw payload fields.
- Duplicate samples by `external_uuid` or source/time range upsert the existing row.
- `delete` operations create tombstones and do not physically remove the row.
- Units and timezone fields are normalized before storage.
- `affected_dates` includes all local dates touched by a time range.
- `event_outbox` stores `health.raw.ingested` and `health.daily.updated` light events with retry state.
- Outbox payloads and error responses do not include raw samples or `external_uuid`.
- P2 does not implement summary / baseline builders or OpenClaw agent/package behavior.
