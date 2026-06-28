# 实现假设

本文件只记录 P0 仓库启动所需的实现假设，不新增任何产品能力。

- P0 的根 `contracts/` 与 `fixtures/` 是后续阶段的稳定入口，内容来自 `mvp_task_package/contracts/` 和 `mvp_task_package/fixtures/`。
- P0 smoke 使用 Python 3 标准库执行 JSON、SQLite 和文档文本检查；OpenAPI YAML 解析依赖当前环境已有的 PyYAML。
- 测试环境允许用普通内存 SQLite 执行 schema smoke；生产存储仍遵循 SQLite / SQLCipher 本地加密路线。
- 三个实现目录在 P0 只放 README 占位，后续阶段再加入业务代码。
- `make test` 当前只代表 P0 acceptance smoke，不代表完整单元测试、集成测试或发布门槛。
