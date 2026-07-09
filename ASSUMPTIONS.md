# 实现假设

本文件只记录阶段实现假设，不新增任何产品能力。

- P0 的根 `contracts/` 与 `fixtures/` 是后续阶段的稳定入口，内容来自 `mvp_task_package/contracts/` 和 `mvp_task_package/fixtures/`。
- P0 smoke 使用 Python 3 标准库执行 JSON、SQLite 和文档文本检查；OpenAPI YAML 解析依赖当前环境已有的 PyYAML。
- 测试环境允许用普通内存 SQLite 执行 schema smoke；生产存储仍遵循 SQLite / SQLCipher 本地加密路线。
- P0 时三个实现目录只放 README 占位；P1/P2 只在 `services/health-server` 加入 core store、ingest API 和 event_outbox skeleton。
- `make test` 当前覆盖 P0 acceptance smoke、health-server pytest、P1 acceptance 和 P2 acceptance；仍不代表发布门槛。

## P1 health-server core store

- `sqlcipher` 在 P1 中仅表示配置层面的加密模式抽象；本阶段不声明已启用 SQLCipher driver，初始化会 fail-closed 且不会创建普通 SQLite 明文库。
- device secret 来自配置或环境变量，`registered_devices` 只保存 `secret_ref` 元数据。
- P1 diagnostics 只报告本地状态字段，不暴露 raw health payload。

## P2 ingest API and event_outbox

- P2 只实现 `ingest-batch`、`sync-status`、本地仓库写入和轻事件 outbox；不调用 OpenClaw，不生成 summary / baseline。
- `event_outbox.payload_json` 只保存 batch、counts、affected_dates 和 changed_metrics 等轻事件元数据，不保存 raw samples 或 external_uuid。
- `sqlcipher` fail-closed 状态保持不变；P2 测试仍显式使用 test/plaintext 模式。
