# P2 acceptance checklist

> 阶段历史记录：正文中的“当前/本轮”和结果属于该阶段当时范围。当前汇总见 [阶段历史索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)及 [STATUS](STATUS.md)；本次文档整理不改写历史测试结果。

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
