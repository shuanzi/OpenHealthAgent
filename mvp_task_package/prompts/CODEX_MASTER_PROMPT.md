# CODEX_MASTER_PROMPT.md

> P0–P6 原始执行模板，正文按本地 MVP 基线理解。恢复开发先读 [STATUS](../../docs/STATUS.md)和根 [AGENTS](../../AGENTS.md)，post-P6 使用相应工作包，不机械复制本模板覆盖新任务范围。

你是 Codex，负责实现“Apple Health 数据采集层 + 本地健康仓库 + OpenClaw 智能层”的第一个 MVP。

## 最高优先级输入

以以下文档为准：

```text
source_decisions/product_plan_v0.7_confirmed.md
source_decisions/decision_log_v0.7_confirmed.md
mvp_task_package/01_mvp_scope_freeze.md
mvp_task_package/02_architecture_contract.md
mvp_task_package/00_mvp_execution_plan.md
当前阶段 phases/P*.md
contracts/*
```

## 执行方式

按阶段执行，不要一次性做完整系统：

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

## 不得改变的产品决策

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

当前阶段的 `phases/P*.md` 是唯一验收依据。验收条件没有满足时，不要声称阶段完成。
