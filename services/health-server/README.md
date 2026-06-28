# health-server

P0 仅创建本地 health-server 的目录入口；P0 不包含业务实现。

P1 添加本地 health-server core store skeleton：

- FastAPI app factory with `GET /healthz` and `GET /api/v1/admin/diagnostics`.
- SQLite schema initialization from `contracts/schema_contract_v1.sql`.
- Idempotent schema version write for `schema_contract_v1`.
- Explicit storage guard: production plaintext fails closed; dev/test plaintext requires an explicit allow flag; `sqlcipher` fails closed until an encrypted store driver is wired.
- Device HMAC verification helper with timestamp and replay checks.
- Audit repository with raw payload redaction.

P1 仍不实现 ingest 业务，不写 HealthKit，不实现 OpenClaw package 业务，也不外发健康 payload。

Example local test configuration:

```bash
export HEALTH_SERVER_ENV=test
export HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE=true
export HEALTH_SERVER_DB_PATH=/tmp/openhealthagent-health.db
python3 -m pytest services/health-server/tests
```
