# P0 验收清单

本清单对应 `mvp_task_package/phases/P0_repository_and_contract_bootstrap.md`，只验证 P0 仓库与契约启动，不验证业务逻辑。

## 文件与目录

- [x] 创建 `apps/ios-healthbridge/`，并放置 README 占位。
- [x] 创建 `services/health-server/`，并放置 README 占位。
- [x] 创建 `packages/openclaw-health/`，并放置 README 占位。
- [x] 创建根 `contracts/`，包含 6 个冻结契约文件。
- [x] 创建根 `fixtures/`，包含 3 个 fixture JSON。
- [x] 创建 `docs/`，包含决策链接、范围护栏和 P0 验收清单。

## Smoke 校验

- [x] `make test` 可运行 P0 acceptance smoke。
- [x] 所有 `fixtures/*.json` 可被 JSON parser 解析。
- [x] `contracts/openapi_mvp.yaml` 可被 OpenAPI YAML parser 解析，并包含 `openapi`、`paths`、`components.schemas`。
- [x] `contracts/schema_contract_v1.sql` 可在内存 SQLite 执行，并包含 `schema_version`、`health_samples`、`event_outbox`、`audit_log`。
- [x] 文档与 guardrails 文本引用 v0.7 confirmed 决策和 MVP boundaries。

## 范围确认

- [x] P0 不包含业务实现。
- [x] P0 不改变隐私默认值。
- [x] P0 不改变 OpenClaw 只读策略。
- [x] P0 不改变 API 核心语义。
- [x] P0 不新增 cloud mode、Event Bus、多用户、备份 / 恢复、医疗诊断、用药建议、紧急判断、自动分享或第三方通知。
