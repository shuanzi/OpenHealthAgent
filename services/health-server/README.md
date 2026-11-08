# health-server

当前源码包含 P1–P4 的存储、HMAC ingest、Outbox、聚合/context 和受控 report/ack/audit；P6 增加本地运行与诊断验收。模块入口见 [架构地图](../../ARCHITECTURE.md)，运行见 [本地 runbook](../../docs/p6_local_runbook.md)，状态见 [STATUS](../../docs/STATUS.md)。RW4 已为独立加密合成 profile 接入实际 SQLCipher，生产数据仍未开放；显式 dev/test 明文不能用于生产。

RW4 的密钥注入、持久撤销/防重放和受控删除见[云仓库合同](../../contracts/post_p6_cloud_storage_security.md)与[本地安全 runbook](../../docs/deployment/rw4_local_security.md)。本轮只验证合成数据，Railway 远端和当前签名 iPhone 仍有独立验收条件。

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


RM3 的独立合成 Mac owner、SQLCipher 原子入库和本机任务 API 见 [运行说明](../../docs/deployment/relay_mac_processor.md)。该入口不复用旧云端 mobile API；当前原生门禁状态见 [验收记录](../../docs/evidence/rm3_processor.md)。
