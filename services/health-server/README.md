# health-server

当前源码包含 P1–P4 存储、HMAC ingest、Outbox、聚合/context 和受控 report/ack/audit，P6 本地运行与诊断，以及 ADR 0009–0011 的家庭单库、洞察/记忆、定时协作和 PR #60/#62 性能与周复盘。模块入口见 [架构地图](../../ARCHITECTURE.md)，运行见 [本地 runbook](../../docs/p6_local_runbook.md)，状态见 [STATUS](../../docs/STATUS.md)。RW4 独立加密合成 profile 已接实际 SQLCipher；该历史范围与家庭个人数据路径分别验收，显式 dev/test 明文不能用于生产。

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

## 家庭单库、洞察记忆与定时协作（ADR 0009–0011）

家庭配置 `relay-mac-family-personal` 按 [ADR 0009](../../docs/decisions/0009-family-single-db-and-personal-agent-v1.md)、[0010](../../docs/decisions/0010-insights-longevity-and-markdown-memory-v1.md) 与 [0011](../../docs/decisions/0011-agent-daily-schedule-wakeup-v1.md) 推进。协议见[家庭契约](../../contracts/family_warehouse_and_agent_v1.md)、[洞察契约](../../contracts/insights_longevity_and_memory_v1.md)、[定时协作契约](../../contracts/agent_daily_schedule_v1.md)，操作见[运行手册](../../docs/deployment/family_warehouse_and_agent_runbook.md)，验收仍以 STATUS 为准。

- **Schema v4 + 调度增量**：`family_schema.py`、`database.py`、`ingest.py` 与 `summary.py` 负责原地升级、成员隔离及同事务派生。新家庭库显式业务表 35 张（基础 14 + RM3 6 + 家庭 10 + v4 3 + 调度 2），PR #60 增加有效样本日期和审计索引、批聚合等性能优化；不另升 v5。
- **家庭管理与 Relay 配对**：`mac_family_admin.py`、`mac_admin.py` 管理双凭据、成员、设备、Token、Webhook 与实验；`relay_queue.py`、`relay_api.py` 提供钉住 Mac admin 公钥的在线登记/撤销与单次扫码信箱，`mac_keys.py` 默认使用长连接 Keychain Broker。
- **洞察、记忆与周复盘**：`insights_engine.py` 负责确定性洞察、长寿和实验统计；`memory_store.py` 管理独立本机 Markdown 唯一记忆来源；`weekly_review.py` 为 Agent 周上下文与桌面 12 周趋势共享计算核心，保持指标授权、三态与 Hide Scores。
- **同源 Agent 与定时通知**：`mac_agent_api.py`、`mcp_server.py` 提供单成员 HTTP/MCP；`mac_schedules.py` 实现两表四接口、60 秒轮询、120 秒收敛和七态运行记录。`mac_webhooks.py` 提供 8 类原子事件、OHA 与 Standard Webhooks 双签名及 `receiver_ignored` 不自动重试语义；受理不等于归档或渠道触达。

家庭与增量回归入口均位于 `services/health-server/tests/`：`test_fm1_family_warehouse.py`、`test_fm2_relay_admin.py`、`test_fm3_personal_agent.py`、`test_ftue_mailbox_and_bootstrap.py`、`test_p0_p1_desktop_routes.py`、`test_insights_engine.py`、`test_markdown_memory_store.py`、`test_p0_p1_agent_mcp_cli.py`、`test_backend_performance.py`、`test_agent_daily_schedule.py`、`test_weekly_review_context.py`。请用已安装 SQLCipher、cryptography、pyhpke 等依赖的 Python 执行，不能将依赖缺失导致的跳过当作通过。
