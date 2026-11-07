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

## 已认可目标与实现差距

Railway 目标是 health-server 单体双入口、独立确定性 worker 和 server 独占 Volume，共两个服务。公共/内部路由分开注册，业务与初始化共享，首轮合成数据、零模型调用。具体拓扑与参数只在[技术设计](docs/railway_technical_design.md)维护，接口修改与验证映射在[实现方案](docs/railway_implementation_plan.md)。

本地 RW1 已有[双监听协调器](services/health-server/health_server/railway_runtime.py)、[两套路由与就绪检查](services/health-server/health_server/cloud_apps.py)、[公共入口准入](services/health-server/health_server/public_admission.py)和[私网 worker 客户端](packages/openclaw-health/lib/client.mjs)。构建与本地验收入口为 `make railway-core-check`。本地回环映射、私网边界及运行证据见 [RW1 记录](docs/deployment/railway_core_validation.md)，远端部署和后续包状态见 [STATUS](docs/STATUS.md)。

合同依赖顺序：适用决策 → 范围/架构合同 → 根 `contracts/` → 代码与行为测试 → 工作包验收证据。新部署例外见[范围补充](docs/decisions/0001-railway-post-p6-scope.md)和[双入口决策](docs/decisions/0002-railway-dual-entry-monolith.md)，不改写 confirmed 原文。
