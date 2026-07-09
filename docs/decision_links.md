# 决策链接

P0/P1/P2 以 v0.7 confirmed 决策作为边界，不新增产品能力。

## 主要来源

- 产品方案：`source_decisions/product_plan_v0.7_confirmed.md`
- 决策日志：`source_decisions/decision_log_v0.7_confirmed.md`
- MVP 范围冻结：`mvp_task_package/01_mvp_scope_freeze.md`
- 架构契约：`mvp_task_package/02_architecture_contract.md`
- 阶段计划：`mvp_task_package/00_mvp_execution_plan.md`
- P0 任务：`mvp_task_package/phases/P0_repository_and_contract_bootstrap.md`
- P1 任务：`mvp_task_package/phases/P1_health_server_core_store.md`
- P2 任务：`mvp_task_package/phases/P2_ingest_api_and_outbox.md`

## 使用的冻结契约

- `contracts/openapi_mvp.yaml`
- `contracts/schema_contract_v1.sql`
- `contracts/data_mapping_mvp.md`
- `contracts/insight_contract.md`
- `contracts/security_guardrails.md`
- `contracts/test_fixtures_spec.md`

## 阶段边界摘要

P0 只建立仓库入口、契约入口、fixture 入口、测试命令和范围护栏。P1 只实现 health-server core store skeleton、DB 初始化、HMAC、防重放、diagnostics、audit 和日志脱敏。P2 只实现 `ingest-batch`、`sync-status`、幂等、去重、tombstone、event_outbox 和 outbox retry 状态，不实现 summary、baseline、OpenClaw package 或 iOS HealthBridge 业务逻辑。

MVP boundaries 仍以 v0.7 confirmed 决策为准：本地优先、HealthKit 只读、OpenClaw 只读、不做医疗诊断、不做云端 SaaS、不做多用户、不做 Event Bus、不做备份 / 恢复。
