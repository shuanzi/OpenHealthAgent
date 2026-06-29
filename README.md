# OpenHealthAgent

本仓库承载健康助手第一个 MVP 的工程实现。当前已完成 P0 仓库与契约启动，以及 P1 health-server core store skeleton。

版本来源：v0.7 confirmed 产品决策。
阶段范围：
- `mvp_task_package/phases/P0_repository_and_contract_bootstrap.md`
- `mvp_task_package/phases/P1_health_server_core_store.md`

## 仓库入口

```text
apps/ios-healthbridge/        iOS HealthBridge App 占位目录
services/health-server/       本地 health-server P1 skeleton
packages/openclaw-health/     OpenClaw health package 占位目录
contracts/                    MVP 契约入口
fixtures/                     MVP 验收 fixture 入口
docs/                         决策链接、范围护栏和验收清单
scripts/p0_acceptance.py      P0 smoke 校验脚本
scripts/p1_acceptance.py      P1 health-server 验收脚本
```

## 契约与决策

- 产品决策：`source_decisions/product_plan_v0.7_confirmed.md`
- 决策日志：`source_decisions/decision_log_v0.7_confirmed.md`
- MVP 范围冻结：`mvp_task_package/01_mvp_scope_freeze.md`
- 架构契约：`mvp_task_package/02_architecture_contract.md`
- P0 阶段验收：`docs/p0_acceptance_checklist.md`
- P1 阶段验收：`docs/p1_acceptance_checklist.md`

## 本地校验

```bash
python3 -m pip install -r requirements-dev.txt
make test
```

`make test` 执行 P0 smoke、P1 pytest 和 P1 acceptance：解析 fixture JSON、解析 OpenAPI、用内存 SQLite 执行 schema、检查关键文档和范围护栏文本，并验证 health-server P1 的配置、DB 初始化、HMAC、防重放、diagnostics 和日志脱敏。

OpenAPI YAML 解析使用 `requirements-dev.txt` 中的 PyYAML。

## MVP 边界

P0/P1 保持 v0.7 confirmed 决策与 MVP boundaries：本地优先、OpenClaw 只读、HealthKit 第一版只读、不做云端 SaaS、不做 Event Bus、不做多用户、不做备份 / 恢复、不做医疗诊断、用药建议、紧急判断、自动分享或自动通知第三方。
