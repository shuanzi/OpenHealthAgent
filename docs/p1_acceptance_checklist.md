# P1 acceptance checklist

> 阶段历史记录：正文中的“当前/本轮”和结果属于该阶段当时范围。当前汇总见 [阶段历史索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)及 [STATUS](STATUS.md)；本次文档整理不改写历史测试结果。

- `GET /healthz` returns local service status.
- `GET /api/v1/admin/diagnostics` returns contract fields without raw health payload.
- Database initialization creates the contract schema and is idempotent.
- Plaintext storage fails closed in production and requires an explicit dev/test allow flag.
- `sqlcipher` mode fails closed until an encrypted store driver is wired and must not create plaintext SQLite files.
- Device HMAC accepts valid signatures and rejects invalid, stale, replayed, and unknown-device requests.
- Audit writes metadata to `audit_log` after redacting raw payload-like fields.
- Log redaction removes raw health payload and obvious sensitive values.
- `make test` runs P0 acceptance, health-server pytest checks, P1 acceptance, and P2 acceptance.
