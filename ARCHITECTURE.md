# 架构地图

代码核对基线：PR #10 合并后 `eb35884` 的本地 MVP，2026-11-04。此图描述本工作区已有源码，不证明任何环境已部署；动态状态见 [STATUS](docs/STATUS.md)。

RW3 在本地合成网络启用[私网摘要路由](services/health-server/health_server/integration_reader.py)，普通 HTTP 接收器独立验签、保存收件并拉取摘要。server 将日更新事件与接收端投递记录一起提交。独立[发送器](deployment/railway/rw3-private/sender.py)通过私网领取租约并回报结果，健康数据库仅挂载在 server。[故障演练记录](docs/evidence/rw3_persistent_delivery.md)

RW4 新增独立加密合成 profile：统一加密连接、持久防重放/撤销及受控仓库删除；该模式禁用 Inbox 健康正文，接收器只保存最小元数据。iOS 增加本机断开与清理入口。运行方式见 [RW4 runbook](docs/deployment/rw4_local_security.md)，本地结果和远端/真机限制见 [STATUS](docs/STATUS.md)。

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

[ADR 0009](docs/decisions/0009-family-single-db-and-personal-agent-v1.md) 确立 `relay-mac-family-personal` 家庭单库与外部常驻 Personal Agent 架构，取代原 PD-S2B 内置云模型定时简报路线。本节记录 `FM0–FM3` 已实现源码模块与数据流；Schema v3、授权边界与验收条件见[家庭仓库与 Agent 契约](contracts/family_warehouse_and_agent_v1.md)，操作流程见[家庭配置与 Agent 运行手册](docs/deployment/family_warehouse_and_agent_runbook.md)，实施进度与待现场验收项见 [STATUS](docs/STATUS.md)。

```mermaid
flowchart LR
    IOS["iPhone HealthBridge / SyncHealthDataIntent"] -->|oha-family-pair-v1 双向扫码与短码| MACUI["OpenHealthMac 桌面管控台"]
    MACUI -->|Ed25519 oha-relay-admin-v1| RELAY["零明文 Relay 队列"]
    IOS -->|HPKE 密文上行 / A2 确认释放| RELAY
    RELAY -->|MacPuller 拉取并写回 A2| OWNER["Mac Owner (mac_runtime + Keychain Broker)"]
    OWNER -->|Schema v3 member_id 隔离 + 进程内派生| DB[(单 SQLCipher 仓库)]
    DB -->|/local/v2/* desktop_read + desktop_admin| MACUI
    DB -->|/agent/v1/* + MCP + CLI/Skill| AGENT["外部常驻 Personal Agent"]
    OWNER -->|oha-agent-webhook-v1 防抖元数据通知| AGENT
    AGENT -->|write-record: daily_brief / monitoring_record| DB
```

- **数据流摘要**：家庭成员手机通过 `PhoneFamilyPairing` 与 `OpenHealthMac` 完成 `oha-family-pair-v1` 双向扫码及 6 位短码确认后，Mac 用独立 `admin` Ed25519 私钥向 Relay 签发 `oha-relay-admin-v1` 设备与独立 upload 凭据登记；手机在收到 Mac 签发的 A2 回执前保留受保护 Outbox，且停用 `0006` 加密结果回程，支持通过 `SyncHealthDataIntent` 快捷指令触发同步。Mac `mac_runtime` 通过长连接原生 Keychain Broker（或 Linux 显式文件提供器）按事务复核密钥，在单个 SQLCipher Schema v3 库内按 `member_id` 隔离入库并在同事务内完成派生汇总更新与 Webhook 候选累积（移除 `MacSyntheticWorker` 依赖）；外部 Personal Agent 仅持单成员绑定 Token，经 `/agent/v1/*`、Streamable HTTP MCP、CLI / `stdio` MCP 访问授权数据并写回个人归档，由 `OpenHealthMac` 以纯文本只读呈现。

| 模块组 | 已实现入口 | 职责与隔离边界 |
| --- | --- | --- |
| 单库 Schema v3 与原地迁移 | [family_schema](services/health-server/health_server/family_schema.py)、[database](services/health-server/health_server/database.py)、[ingest](services/health-server/health_server/ingest.py)、[summary](services/health-server/health_server/summary.py) | `family_members` 等 9+1 张家庭与队列控制表；事务内原地升级 v1/v2 单人库归入 `owner`；`member_id` 隔离事实、`(member_id, device_id, id)` 批次去重及入库进程内日/周/基线刷新 |
| 本机家庭管控与在线配对对账 | [mac_family_admin](services/health-server/health_server/mac_family_admin.py)、[relay_queue](services/health-server/health_server/relay_queue.py)、[PhoneFamilyPairing](packages/relay-security/Sources/RelayPhone/PhoneFamilyPairing.swift) | 成员增删改、`oha-family-pair-v1` 邀请生成与签名验证、`rm3_admin_ops` 五态持久对账与 `unknown_epoch` 区分、Relay 钉住 `admin_public_key` 签名登记/撤销（不接收 `member_id`） |
| 长连接 Keychain Broker 与可移植密钥层 | [mac_keys](services/health-server/health_server/mac_keys.py)、[MacKeychainBridge](packages/relay-security/Sources/MacKeychainBridge/main.swift) | `--personal-keychain-broker` 长连接管道与 `FileKeys` 目录密钥提供器；支持 `admin` 用途 `OHA-RELAY-ADMIN-v1` 签名；每事务开始与提交前仍复核密钥、不缓存秘密 |
| Personal Agent 同源 API、MCP、CLI/Skill 与防抖 Webhook | [mac_agent_api](services/health-server/health_server/mac_agent_api.py)、[mcp_server](services/health-server/health_server/mcp_server.py)、[mac_webhooks](services/health-server/health_server/mac_webhooks.py)、[openhealth-agent-skill](packages/openhealth-agent-skill/README.md) | Token 单成员绑定、L1/L2/L3 与 `records` 作用域及指标白名单、非回环强制 TLS 监听、`POST /agent/v1/mcp` 与 `openhealth-cli mcp --stdio` 通过工具发现使用已授权集合，HTTP/MCP/CLI 共用业务实现、防抖仅元数据 Webhook（含 DNS 绑定校验与 HMAC-SHA256） |
| macOS 桌面管控台与 iOS 快捷指令 | [FamilyControlView](apps/macos-openhealth/Sources/OpenHealthMac/FamilyControlView.swift)、[AgentRecordsView](apps/macos-openhealth/Sources/OpenHealthMac/AgentRecordsView.swift)、[SyncHealthDataIntent](apps/ios-healthbridge/HealthBridge/Intents/SyncHealthDataIntent.swift) | `OpenHealthMac` 顶栏单成员切换、成员/设备扫码/Token/Webhook 管控（`desktop_admin`）及不可信 Markdown 纯文本归档展示；iOS `AppIntents`「同步健康数据」复用受保护 Outbox 与锁屏检查 |

## 原全云路线与实现差距

Railway 目标是 health-server 单体双入口、独立确定性 worker 和 server 独占 Volume，共两个服务。公共/内部路由分开注册，业务与初始化共享，首轮合成数据、零模型调用。具体拓扑与参数只在[技术设计](docs/railway_technical_design.md)维护，接口修改与验证映射在[实现方案](docs/railway_implementation_plan.md)。

本地 RW1 已有[双监听协调器](services/health-server/health_server/railway_runtime.py)、[两套路由与就绪检查](services/health-server/health_server/cloud_apps.py)、[公共入口准入](services/health-server/health_server/public_admission.py)和[私网 worker 客户端](packages/openclaw-health/lib/client.mjs)。构建与本地验收入口为 `make railway-core-check`。本地回环映射、私网边界及运行证据见 [RW1 记录](docs/deployment/railway_core_validation.md)，远端部署和后续包状态见 [STATUS](docs/STATUS.md)。

合同依赖顺序：适用决策 → 范围/架构合同 → 根 `contracts/` → 代码与行为测试 → 工作包验收证据。新部署例外见[范围补充](docs/decisions/0001-railway-post-p6-scope.md)和[双入口决策](docs/decisions/0002-railway-dual-entry-monolith.md)，不改写 confirmed 原文。

RW4 合成安全链路另有私网 sender/receiver，共四服务、两卷；独立接入镜像与[一次性初始化](deployment/railway/rw4-secure/init_volume.py)已加入本地准备。源码构建默认最终阶段为 runtime，validation 仅供专项测试。目标及合成例外分别见[加密决定](docs/decisions/0003-railway-encrypted-synthetic-storage.md)、[Trial 源码例外](docs/decisions/0004-rw4-trial-source-build-exception.md)，远端配置与权限边界见[执行准备](docs/deployment/rw4_remote_readiness.md)。这些本地能力不表示 Railway 已部署 RW4。
