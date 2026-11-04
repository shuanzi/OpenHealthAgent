# health-server

当前源码包含 P1–P4 的存储、HMAC ingest、Outbox、聚合/context 和受控 report/ack/audit；P6 增加本地运行与诊断验收。模块入口见 [架构地图](../../ARCHITECTURE.md)，运行见 [本地 runbook](../../docs/p6_local_runbook.md)，状态见 [STATUS](../../docs/STATUS.md)。生产 SQLCipher driver 尚未接通，显式 dev/test 明文不能用于生产。

## 历史阶段沿革

以下 P0–P2 的能力与“不实现”均指各阶段当时范围，不代表后续能力缺失。

P0 仅创建本地 health-server 的目录入口；P0 不包含业务实现。

P1 添加本地 health-server core store skeleton：

- FastAPI app factory with `GET /healthz` and `GET /api/v1/admin/diagnostics`.
- SQLite base schema initialization from frozen `contracts/schema_contract_v1.sql`, followed by the P4 `schema_contract_v2.sql` insight provenance migration.
- Idempotent current schema version write for `schema_contract_v2`.
- Explicit storage guard: production plaintext fails closed; dev/test plaintext requires an explicit allow flag; `sqlcipher` fails closed until an encrypted store driver is wired.
- Device HMAC verification helper with timestamp and replay checks.
- Audit repository with raw payload redaction.

P1 仍不实现 ingest 业务，不写 HealthKit，不实现 OpenClaw package 业务，也不外发健康 payload。

P2 添加 iOS → health-server 的本地 ingest 闭环：

- `POST /api/v1/mobile/ingest-batch` with device HMAC authentication.
- `GET /api/v1/mobile/sync-status` with signed query target.
- Local persistence for samples, workouts, and sleep segments.
- Batch idempotency, duplicate upsert, delete tombstones, unit/timezone normalization, and affected date calculation.
- Light `event_outbox` rows for `health.raw.ingested` and `health.daily.updated` with pending retry state.

P2 不实现 summary / baseline builder，不实现 OpenClaw package、webhook 调用或 event pull worker。

Example local test configuration:

```bash
export HEALTH_SERVER_ENV=test
export HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE=true
export HEALTH_SERVER_DB_PATH=/tmp/openhealthagent-health.db
python3 -m pytest services/health-server/tests
```
