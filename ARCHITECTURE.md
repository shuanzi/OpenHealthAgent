# 架构地图

代码核对基线：`main@7e62ad0`（2026-12-09，PR #59–#63 已合入本地主干）。本页描述已有源码，不证明任何环境已部署；旧 MVP、RW1/RW4 与 RM 章节保留历史演进脉络，动态状态统一见 [STATUS](docs/STATUS.md)。

RW3 在本地合成网络启用[私网摘要路由](services/health-server/health_server/integration_reader.py)，普通 HTTP 接收器独立验签、保存收件并拉取摘要。server 将日更新事件与接收端投递记录一起提交。独立[发送器](deployment/railway/rw3-private/sender.py)通过私网领取租约并回报结果，健康数据库仅挂载在 server。[故障演练记录](docs/evidence/rw3_persistent_delivery.md)

RW4 新增独立加密合成 profile：统一加密连接、持久防重放/撤销及受控仓库删除；该模式禁用 Inbox 健康正文，接收器只保存最小元数据。iOS 增加本机断开与清理入口。运行方式见 [RW4 runbook](docs/deployment/rw4_local_security.md)，本地结果和远端/真机限制见 [STATUS](docs/STATUS.md)。

## 家庭模式的每日健康

iOS 在前台按所选日期读取 HealthKit。Mac 从家庭库生成成员分析，按设备授权裁剪并加密，Relay 只保留当前和历史两份密文。iPhone 验签、解密后按本机选组展示。新连接可通过[一次扫码](contracts/family_warehouse_and_agent_v1.md#oha-family-pair-v2-一次扫码连接)一起核对同步和本人分析的选择。Mac 在配对生效后才排队开通分析，后者保持独立授权、接收密钥与重试，不阻塞 A1/A2。已有设备可继续单独授权。见 [ADR 0013](docs/decisions/0013-healthbridge-daily.md) 和[协议](contracts/daily_display_v1.md)。

## 已实现的数据流

```mermaid
flowchart LR
    HK[HealthKit 只读] --> IOS[iOS HealthBridge / 受保护 Outbox]
    IOS -->|HMAC ingest / sync-status| API[本地 FastAPI health-server]
    API --> DB[(SQLite / 事实、Outbox、insight、audit)]
    API --> S[summary / context]
    S --> MD[本地 Inbox JSON / Markdown]
    W[确定性 worker 或受控 OpenClaw tools] -->|token / 拉轻事件和聚合 context| API
    W -->|受控 report 后 ack| API
```

| 模块 | 职责与入口 | 边界 |
| --- | --- | --- |
| [iOS](apps/ios-healthbridge/README.md) | HealthKit reader、checkpoint、Outbox、签名与同步 UI | 只读 HealthKit；当前地址策略限本地/受控 Tailscale，未完成 Railway 真机接入 |
| [API](services/health-server/health_server/app.py) | 配置/生命周期、mobile 与 OpenClaw HTTP 路由 | `/healthz` 是服务状态，不是 DB readiness；管理诊断当前仅按本地场景使用 |
| [存储](services/health-server/health_server/database.py) / [ingest](services/health-server/health_server/ingest.py) | schema v1→v2、事实入库、幂等与 Outbox | 普通 SQLite 仅显式 dev/test；RW4 独立合成 profile 已接 SQLCipher，生产明文拒绝 |
| [聚合](services/health-server/health_server/summary.py) | daily/weekly、baseline、context、Inbox | 聚合可重建；ingest 202 不保证后续派生结果已成功 |
| [事件与报告](services/health-server/health_server/openclaw.py) | 单 consumer、lease、受控 report、ack/audit | at-least-once＋幂等，非 exactly-once；insight/audit 为报告源，文件可重建 |
| [OpenClaw package](packages/openclaw-health/README.md) | 自研工具、plugin、worker、Skill 与输出门禁 | 通过 API 取聚合数据，不直接读 DB/raw；当前 report 为确定性模板，不把 model_profile 标签当作实际模型请求证据 |

工具“只读”指不写 HealthKit/健康事实；ack、受控报告、audit 和查询时派生重建仍有写入。server 是数据底座，Agent 不获得数据库权限。现有 loopback webhook receiver 不等于通用业务 Webhook 出站投递已实现。

## 密文中转与 Mac 处理的分包实现

[0005](docs/decisions/0005-railway-ciphertext-relay-mac.md)将后续目标改为 iPhone 加密 Outbox → Railway 密文队列 → Mac 主动拉取并写 SQLCipher → 独立本地 worker。Railway 不持有正文解密/回执签名/仓库密钥，手机须验证 Mac 的 A2 入库回执才释放批次；A1 云端收件不能释放。RM1 已实现独立密码/Keychain 基础库和原生验证；RM2 新增独立 [relay runtime](services/health-server/health_server/relay_runtime.py) 与 [SQLite 密文队列](services/health-server/health_server/relay_queue.py)，以签名回执控制密文逻辑删除。旧上传模式、云端 ingest 与 worker 保持原入口，RM3 新增 [Mac owner](services/health-server/health_server/mac_runtime.py)、[事务与回执](services/health-server/health_server/mac_store.py)、[持久任务](services/health-server/health_server/mac_jobs.py)及[原生沙箱 worker](packages/relay-security/Sources/MacSyntheticWorker/main.swift)，验收范围见 [RM3 记录](docs/evidence/rm3_processor.md)；RM4 新增共用 [RelayPhone](packages/relay-security/Sources/RelayPhone/PhoneOutbox.swift) 与 [App 中转接线](apps/ios-healthbridge/HealthBridge/Persistence/RelayPhoneController.swift)，支持独立 owner、两级确认、容量和过期恢复，当前硬接合成数据源。手机运行与证据限制见 [RM4 runbook](docs/deployment/relay_phone.md)。当前基础库见 [RelaySecurity](packages/relay-security/README.md)，签名宿主已可进行 Keychain 原生存取；基础库验收与运行阶段暂停/恢复的边界见当前状态。

[0006](docs/decisions/0006-relay-phone-results.md)增加单条密文结果回程。[Mac 结果发布](services/health-server/health_server/mac_results.py)从已完成的独立任务和已发布的 A2 生成已签结果，按上行信封 ID 持久写入同一 [relay](services/health-server/health_server/relay_api.py)。[手机结果存储](packages/relay-security/Sources/RelayPhone/PhoneResultStore.swift)保留最小 A2 关联，并在原生验签和解密后提供步数与睡眠时长快照。Mac 仍只监听回环，relay 不持端侧结果私钥，新旧配对用明确能力区分。交付和待验边界见 [STATUS](docs/STATUS.md)。

完整边界、架构差异与源码修改映射见[新架构方案](docs/relay_mac_architecture.md)，密钥/两级确认/期限见[中转协议](contracts/post_p6_ciphertext_relay.md)，后续按 [RM 工作包](mvp_task_package/post_p6/relay_mac/README.md)另行实施。原四服务两卷准备暂停，以下保留已实现的全云路线背景。

## 家庭单库与常驻 Personal Agent 实现

[ADR 0009](docs/decisions/0009-family-single-db-and-personal-agent-v1.md) 确立 `relay-mac-family-personal`，由 [0010](docs/decisions/0010-insights-longevity-and-markdown-memory-v1.md) 增加洞察、长寿与本机 Markdown 记忆，[0011](docs/decisions/0011-agent-daily-schedule-wakeup-v1.md) 补充确定性定时唤醒。Schema v4 + 调度增量的新家庭库显式业务表为 35 张（基础 14 + RM3 6 + 家庭 10 + v4 3 + 调度 2；不含 SQLite 内部表，旧结果升级可另留历史表），并包含 PR #60 性能索引。表数是源码 DDL 组合计数，不是本轮读取个人数据库结果。`oha-memory-md-v1` 是本机独立目录中的明文 UTF-8 Markdown，正文与索引不进入 SQLCipher。

协议分别见[家庭仓库](contracts/family_warehouse_and_agent_v1.md)、[洞察与记忆](contracts/insights_longevity_and_memory_v1.md)、[定时协作](contracts/agent_daily_schedule_v1.md)及[桌面 v2](contracts/local_desktop_read_v2.md)，操作见[家庭运行手册](docs/deployment/family_warehouse_and_agent_runbook.md)，验收边界见 [STATUS](docs/STATUS.md)。

```mermaid
flowchart LR
    HK["只读 HealthKit"] --> IOS["HealthBridge / 受保护 SQLite + Outbox"]
    IOS -->|PhoneFamilyMailbox 单次扫码 / 双向配对| UI["OpenHealthMac / 9 项导航"]
    UI -->|Ed25519 管理签名| RELAY["零明文 Relay"]
    IOS -->|HPKE 上行 / A2 才释放| RELAY
    RELAY -->|拉取 / A2| OWNER["Mac Owner + 长连接 Keychain Broker"]
    OWNER -->|成员隔离 / 同事务派生| DB[("SQLCipher v4 + 调度增量")]
    DB -->|desktop_read / desktop_admin| UI
    DB --> CORE["insights_engine / weekly_review 共用计算"]
    CORE -->|授权 HTTP / MCP / CLI| AGENT["外部 Personal Agent"]
    OWNER --> SCHEDULE["mac_schedules / 确定性就绪判断"]
    SCHEDULE -->|元数据 / 双签名 Webhook| AGENT
    AGENT -->|记录 + trigger_event_id| DB
    AGENT <-->|独立记忆作用域 / memory_store| MEMORY[("本机 oha-memory-md-v1 Markdown")]
    MEMORY -->|只读投影 / 管理提议| UI
    DB -->|安全 Markdown / 原文 / 12 周趋势| UI
```

手机通过 `PhoneFamilyPairing` 双向扫码及六位短码，或 `PhoneFamilyMailbox` 单次扫码加密信箱完成配对；Mac 用独立 admin 私钥向 Relay 登记与撤销设备。手机保留受保护 Outbox 直到有效 A2，家庭模式停用旧结果回程，`SyncHealthDataIntent` 复用同步与保护边界。Mac 在单个 SQLCipher 事务中按 `member_id` 隔离入库、更新派生汇总并累积 Webhook 候选，不依赖 `MacSyntheticWorker`。

外部 Agent 只持单成员 Token，经同源 API、MCP 或 CLI 读取授权数据并写个人归档及独立 Markdown 记忆。MCP `tools/list` 返回完整注册表而不按 Token 过滤，业务端点按 Token 实时验权。含 `read:l1` 的客户端可通过 `get_member_profile` 核对 capabilities 与 allowed_metrics；不含该 scope 的最小权限 Token（如仅 `memory:write`）直接调用 `GET /agent/v1/profile` 返回 HTTP 403；经 MCP `tools/call` 调用 `get_member_profile` 返回 HTTP 200 且 `result.isError=true`、内容为 `{"error":"forbidden"}`，仍按签发授权及各端点实时校验使用工具。Mac 调度仅判断就绪并发元数据，Agent 负责生成、归档和已授权触达；Dispatcher 对 2xx 响应体最多读取 4096 字节，仅在上限内完整可解析的 JSON 对象 `status="ignored"` 时记 `failed/receiver_ignored` 且不自动重试；其余 2xx（包括超限或非完整 JSON）仅记 `delivered` 受理，run 关联归档后才是 `archived`。

| 模块组 | 已实现入口 | 职责与边界 |
| --- | --- | --- |
| Schema v4、调度增量与性能 | [family_schema](services/health-server/health_server/family_schema.py)、[database](services/health-server/health_server/database.py)、[summary](services/health-server/health_server/summary.py) | 原地升级、35 张业务表、成员隔离；PR #60 `health_samples_member_live_local_date` / `audit_log_created_id_idx` 及批聚合，调度不另升 v5 |
| 家庭管控与持久对账 | [mac_family_admin](services/health-server/health_server/mac_family_admin.py)、[relay_queue](services/health-server/health_server/relay_queue.py) | `rm3_admin_ops` 三态持久操作：`pending`/`done`/`failed`；设备五态 `active`/`pending_enroll`/`pending_revoke`/`sync_failed`/`revoked` 为只读投影；`unknown_epoch` 独立处理 |
| 密钥层 | [mac_keys](services/health-server/health_server/mac_keys.py)、[MacKeychainBridge](packages/relay-security/Sources/MacKeychainBridge/main.swift) | 长连接 Broker，每事务开始与提交前实时复核密钥；Linux 仅显式受控 FileKeys |
| 洞察与周复盘 | [insights_engine](services/health-server/health_server/insights_engine.py)、[weekly_review](services/health-server/health_server/weekly_review.py) | 白盒洞察、长寿、实验；桌面 12 周与 Agent 周上下文共用计算核心，遵守三态、指标权限与 Hide Scores |
| Markdown 记忆 | [memory_store](services/health-server/health_server/memory_store.py) | 独立本机 Markdown 唯一可写来源；etag、增量条目、过期整理和提议处理，不复制入 SQLCipher |
| 调度与 Webhook | [mac_schedules](services/health-server/health_server/mac_schedules.py)、[mac_webhooks](services/health-server/health_server/mac_webhooks.py) | 60 秒轮询；常规候选固定 120 秒收敛，end 兜底与显式试运行立即冻结入队；7 态 run、8 类原子事件、Standard Webhooks/OHA 双签名及上述有界 `receiver_ignored` 判定 |
| Agent 同源接入 | [mac_agent_api](services/health-server/health_server/mac_agent_api.py)、[mcp_server](services/health-server/health_server/mcp_server.py)、[CLI/Skill](packages/openhealth-agent-skill/README.md) | 单成员绑定、L1/L2/L3、records 与独立 memory 作用域、指标白名单；非回环强制 TLS |
| OpenHealthMac | [WorkspaceModel](apps/macos-openhealth/Sources/OpenHealthMacCore/WorkspaceModel.swift)、[AgentDailyScheduleCard](apps/macos-openhealth/Sources/OpenHealthMac/AgentDailyScheduleCard.swift)、[WeeklyReviewTrendCard](apps/macos-openhealth/Sources/OpenHealthMac/WeeklyReviewTrendCard.swift) | `⌘1–⌘9` 九项导航；6 类服务端 keyset + 有界本地分页；调度配置/预览/真实试运行与 12 周小多图 |
| 安全归档排版 | [SafeAgentMarkdownParser](apps/macos-openhealth/Sources/OpenHealthMacCore/SafeAgentMarkdownParser.swift)、[SafeAgentMarkdownView](apps/macos-openhealth/Sources/OpenHealthMac/SafeAgentMarkdownView.swift) | 封闭单行白名单子集、原文切换与 Hide Scores 占位；零可点击外链、远图、HTML/WebView，不支持内容按字面保留 |
| iOS 状态与异步启动 | [HealthStateStore](apps/ios-healthbridge/HealthBridge/Persistence/HealthStateStore.swift)、[RFC3339Timestamp](apps/ios-healthbridge/HealthBridge/Domain/IngestModels.swift)、[ProtectedAppHost](apps/ios-healthbridge/HealthBridge/App/HealthBridgeApp.swift) | `health-state.sqlite`、`SQLITE_OPEN_FILEPROTECTION_COMPLETE`、`DELETE` 日志；一次性保字节流式 RFC 8259 迁移；严格 ASCII 时间戳；异步准备壳与有序 AsyncStream 保护事件消费者 |
| iOS 配对与同步入口 | [PhoneFamilyMailbox](packages/relay-security/Sources/RelayPhone/PhoneFamilyMailbox.swift)、[SyncHealthDataIntent](apps/ios-healthbridge/HealthBridge/Intents/SyncHealthDataIntent.swift)、[BackgroundDeliveryCoordinator](apps/ios-healthbridge/HealthBridge/Sync/BackgroundDeliveryCoordinator.swift) | 单次扫码信箱、原生快捷指令与 [ADR 0012](docs/decisions/0012-ios-event-driven-background-sync-v1.md) Phase 1 哨兵事件驱动后台增量同步（共用 1 页/8 请求信封、关库屏障早于 completion、单键原子撤订、仅限 `personal`/家庭中转）；只读 HealthKit，不绕过锁屏保护 |

## 原全云路线与实现差距

Railway 目标是 health-server 单体双入口、独立确定性 worker 和 server 独占 Volume，共两个服务。公共/内部路由分开注册，业务与初始化共享，首轮合成数据、零模型调用。具体拓扑与参数只在[技术设计](docs/railway_technical_design.md)维护，接口修改与验证映射在[实现方案](docs/railway_implementation_plan.md)。

本地 RW1 已有[双监听协调器](services/health-server/health_server/railway_runtime.py)、[两套路由与就绪检查](services/health-server/health_server/cloud_apps.py)、[公共入口准入](services/health-server/health_server/public_admission.py)和[私网 worker 客户端](packages/openclaw-health/lib/client.mjs)。构建与本地验收入口为 `make railway-core-check`。本地回环映射、私网边界及运行证据见 [RW1 记录](docs/deployment/railway_core_validation.md)，远端部署和后续包状态见 [STATUS](docs/STATUS.md)。

合同依赖顺序：适用决策 → 范围/架构合同 → 根 `contracts/` → 代码与行为测试 → 工作包验收证据。新部署例外见[范围补充](docs/decisions/0001-railway-post-p6-scope.md)和[双入口决策](docs/decisions/0002-railway-dual-entry-monolith.md)，不改写 confirmed 原文。

RW4 合成安全链路另有私网 sender/receiver，共四服务、两卷；独立接入镜像与[一次性初始化](deployment/railway/rw4-secure/init_volume.py)已加入本地准备。源码构建默认最终阶段为 runtime，validation 仅供专项测试。目标及合成例外分别见[加密决定](docs/decisions/0003-railway-encrypted-synthetic-storage.md)、[Trial 源码例外](docs/decisions/0004-rw4-trial-source-build-exception.md)，远端配置与权限边界见[执行准备](docs/deployment/rw4_remote_readiness.md)。这些本地能力不表示 Railway 已部署 RW4。
