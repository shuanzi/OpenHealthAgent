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

## 家庭单库与 Personal Agent（ADR 0009）

[ADR 0009](../../docs/decisions/0009-family-single-db-and-personal-agent-v1.md) 新增家庭配置 `relay-mac-family-personal`（协议见[家庭仓库与 Personal Agent 契约](../../contracts/family_warehouse_and_agent_v1.md)，操作流程见[家庭配置与 Agent 运行手册](../../docs/deployment/family_warehouse_and_agent_runbook.md)）：

- **Schema v3 与原地迁移**：`health_server/family_schema.py`、`database.py`、`ingest.py` 与 `summary.py` 支持单个 SQLCipher 库按 `member_id` 隔离事实/批次/汇总、将已有单人库事务内原地升级并归入默认 `owner` 主成员，并在入库进程内同步刷新派生摘要（不再依赖 `MacSyntheticWorker`）。
- **家庭管理与 Relay 在线配对**：`health_server/mac_family_admin.py` 与 `mac_admin.py` 新增 `desktop-admin-token` 签发/轮换/吊销与 `/local/v2/*` 成员、设备、Token、Webhook 管理；`relay_queue.py` 与 `relay_api.py` 新增钉住 Mac `admin` Ed25519 公钥的 `/relay/v1/admin/pairings` 与 `/relay/v1/admin/pairings/revoke`（含 `unknown_epoch` 区分）。
- **Personal Agent 同源接口与防抖通知**：`health_server/mac_agent_api.py` 与 `mcp_server.py` 提供单成员 Token 绑定的 `/agent/v1/*` HTTP 与 Streamable HTTP MCP 入口（支持非回环强制 TLS 监听与 Host 白名单）；`mac_webhooks.py` 提供事务内防抖累积与带 DNS 校验的 HMAC-SHA256 仅元数据出站投递。
- **可移植密钥层**：`health_server/mac_keys.py` 支持家庭模式默认长连接 Keychain Broker（`--personal-keychain-broker`）与预留 Linux 主机的受控目录 `FileKeys` 提供器。
- **家庭回归测试入口**：`services/health-server/tests/test_fm1_family_warehouse.py`、`test_fm2_relay_admin.py` 与 `test_fm3_personal_agent.py`。
