# Agent Rules

## 任务入口与适用范围

先读 [当前状态](docs/STATUS.md)、[文档导航](docs/README.md)和 [架构地图](ARCHITECTURE.md)，再读当前任务所需合同。文档维护遵循 [维护规则](docs/maintenance.md)。

以下规则保留 P0–P6 本地 MVP 基线。post-P6 的已认可差异只在 [Railway 范围补充](docs/decisions/0001-railway-post-p6-scope.md)、[双入口决策](docs/decisions/0002-railway-dual-entry-monolith.md)、[RW4 加密合成范围](docs/decisions/0003-railway-encrypted-synthetic-storage.md)、[Trial 源码构建合成例外](docs/decisions/0004-rw4-trial-source-build-exception.md)、[密文中转与 Mac 本地处理](docs/decisions/0005-railway-ciphertext-relay-mac.md)及[手机读取处理结果](docs/decisions/0006-relay-phone-results.md)、[个人自用精简路线](docs/decisions/0007-personal-daily-v1-scope.md)、[S2 桌面工作台](docs/decisions/0008-personal-daily-s2-mac-app-and-briefings.md)与[家庭单库与常驻 Personal Agent](docs/decisions/0009-family-single-db-and-personal-agent-v1.md)列明；其余隐私、安全和发布边界继续生效。post-P6 使用对应工作包验收，不冒称 P7 或以新方案通过替代旧发布门槛。

当前执行范围和停点见 [STATUS](docs/STATUS.md)。按 [0007](docs/decisions/0007-personal-daily-v1-scope.md) 个人日常四阶段路线（PD-S0–PD-S3）及 [0009](docs/decisions/0009-family-single-db-and-personal-agent-v1.md) 家庭单库与常驻 Personal Agent（`FM0–FM3`）推进：2026-11-29 已完成 [PD-S0 只读续查与 PD-S1 个人真实数据实机验收](docs/evidence/pd_s1_personal_live_acceptance_2026_11_29.md)，旧 RW2 已过 48 小时软删待 2026-11-30 周期后出账复核，PD-S1 主力真机跑通四类真实数据闭环等四项最小验收（因真实自然零值未观测，总评保持 PARTIAL，零模型调用、零 HealthKit 写入）；PD-S2A 原生桌面工作台 PR #53/#54 已合入，原 PD-S2B 内置云模型简报已由 [0009](docs/decisions/0009-family-single-db-and-personal-agent-v1.md) 外部 Personal Agent 方案替代；`FM0` 文档验收已 `DONE`/`PASS`（[FM0 文档验收](docs/evidence/fm0_family_contract_2026_12_01.md)），`FM1–FM3` 已完成本地自动化回归（[FM1–FM3 本地自动化验收](docs/evidence/fm1_fm3_family_agent_automation_2026_12_01.md)），目前保持 `IN_PROGRESS`/`PARTIAL`，待签名 App、真机快捷指令与实际部署现场验收。此前 2026-11-08 至 2026-11-14 的[中转合同](contracts/post_p6_ciphertext_relay.md)、[RM 工作包](mvp_task_package/post_p6/relay_mac/README.md)、[核心验收计划](docs/deployment/relay_core_acceptance.md)、[手机结果本地合成计划](mvp_task_package/post_p6/relay_mac/phone_results_plan.md)以及 RW0–RW4、D3 保留各自历史范围与未完成验收；安全底线与既有 PARTIAL 结论不改写。

你是 Codex，负责实现“Apple Health 数据采集层 + 本地健康仓库 + OpenClaw 智能层”的第一个 MVP。

## 最高优先级输入

以以下文档为准：

```text
source_decisions/product_plan_v0.7_confirmed.md
source_decisions/decision_log_v0.7_confirmed.md
mvp_task_package/01_mvp_scope_freeze.md
mvp_task_package/02_architecture_contract.md
mvp_task_package/00_mvp_execution_plan.md
当前阶段 mvp_task_package/phases/P*.md
contracts/*
```

## 执行方式

P0–P6 按阶段执行，不要一次性做完整系统：

```text
P0 → P1 → P2 → P3 → P4 → P5 → P6
```

每个阶段结束必须输出：

```text
完成内容
变更文件
测试命令
测试结果
未完成项
是否满足本阶段验收条件
是否触碰禁止范围
```

## P0–P6 产品决策与持续生效边界

```text
MVP 是 wellness / self-management，不是医疗诊断产品
本地优先，默认不云同步、不外发健康上下文
iOS HealthBridge App 第一版只读 HealthKit，不写 HealthKit
OpenClaw 第一版只读，不直接读 DB，不接收 raw samples
health-server 是本地可信数据底座
MVP 使用 Webhook + Outbox + OpenClaw 拉取 context
不在 MVP 引入 Redis / NATS / MQTT Event Bus
第一版暂不做备份 / 恢复
不做多用户 / 家庭版 / NAS 安装包 / 云端 SaaS
不做临床记录、药物、检验、血糖、血压、ECG 深度分析
不做诊断、用药建议、治疗方案、紧急判断、自动通知第三方
不使用第三方健康 skill
默认不上传 telemetry 或健康 payload
```

## 实现默认技术栈

在现有仓库没有明确相反约束时，使用：

```text
health-server: Python 3.12 + FastAPI + SQLAlchemy/Alembic 或等价迁移机制
iOS: SwiftUI + HealthKit + URLSession
OpenClaw package: 自研 skill + 只读 tool wrapper
DB: SQLite + SQLCipher；测试可用普通 SQLite，但必须显式 dev/test mode
API: 以 contracts/openapi_mvp.yaml 为准
```

## 编码原则

```text
先契约，后实现
先测试，后扩展
日志默认脱敏
健康 payload 不进日志
高风险能力 fail closed
生产模式不得默认明文数据库
所有 OpenClaw health tool 调用和 insight 生成进入 audit_log
```

## 碰到不明确问题时

不要扩大范围。采用以下默认：

```text
选择本地优先
选择只读
选择聚合 context
选择最小权限
选择可审计
选择可重建
选择拒绝高风险输出
```

把实现假设记录到 `ASSUMPTIONS.md`，但不要新增产品功能。

## 阶段验收门槛

P0–P6 当前阶段的 `mvp_task_package/phases/P*.md` 是唯一验收依据。验收条件没有满足时，不要声称阶段完成。
