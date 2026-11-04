# 交付摘要

> 初始 ZIP 交付说明，保留为来源历史；不代表当前实现或阶段状态。当前入口见 [文档导航](docs/README.md)和 [STATUS](docs/STATUS.md)。

本 ZIP 包包含两部分：

1. `source_decisions/`：已确认到 v0.7 的产品方案、决策日志，以及确认第 6 阶段并停止进入第 7 阶段的 patch。
2. `mvp_task_package/`：给 Codex 执行第一个 MVP 的阶段计划、任务清单、契约、fixtures、验收清单和总 prompt。

建议实际使用时，只把 `mvp_task_package/prompts/CODEX_MASTER_PROMPT.md` 与当前阶段 `phases/P*.md` 投给 Codex，避免一次性上下文过长导致执行偏移。
