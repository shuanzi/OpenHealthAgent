# OpenHealthAgent

本仓库承载健康助手第一个 MVP 的工程实现。P0 阶段只建立 monorepo 骨架、契约入口、fixture 入口、范围护栏和最小验收命令，不包含任何业务逻辑实现。

版本来源：v0.7 confirmed 产品决策。
阶段范围：`mvp_task_package/phases/P0_repository_and_contract_bootstrap.md`。

## 仓库入口

```text
apps/ios-healthbridge/        iOS HealthBridge App 占位目录
services/health-server/       本地 health-server 占位目录
packages/openclaw-health/     OpenClaw health package 占位目录
contracts/                    P0 冻结契约入口
fixtures/                     P0 验收 fixture 入口
docs/                         决策链接、范围护栏和验收清单
scripts/p0_acceptance.py      P0 smoke 校验脚本
```

## 契约与决策

- 产品决策：`source_decisions/product_plan_v0.7_confirmed.md`
- 决策日志：`source_decisions/decision_log_v0.7_confirmed.md`
- MVP 范围冻结：`mvp_task_package/01_mvp_scope_freeze.md`
- 架构契约：`mvp_task_package/02_architecture_contract.md`
- P0 阶段验收：`docs/p0_acceptance_checklist.md`

## 本地校验

```bash
python3 -m pip install -r requirements-dev.txt
make test
```

`make test` 只执行 P0 smoke：解析 fixture JSON、解析 OpenAPI、用内存 SQLite 执行 schema、检查关键文档和范围护栏文本。

OpenAPI YAML 解析使用 `requirements-dev.txt` 中的 PyYAML。

## MVP 边界

P0 保持 v0.7 confirmed 决策与 MVP boundaries：本地优先、OpenClaw 只读、HealthKit 第一版只读、不做云端 SaaS、不做 Event Bus、不做多用户、不做备份 / 恢复、不做医疗诊断、用药建议、紧急判断、自动分享或自动通知第三方。
