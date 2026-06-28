# Changelog

## Unreleased

- 建立 P0 monorepo 骨架：`apps/ios-healthbridge/`、`services/health-server/`、`packages/openclaw-health/`、`contracts/`、`fixtures/`、`docs/`。
- 将 MVP 契约与 fixture 从 `mvp_task_package/` 复制到根入口。
- 新增 `make test` 和 `scripts/p0_acceptance.py`，用于 P0 acceptance smoke。
- 新增 P0 决策链接、范围护栏和验收清单文档。
- 新增 P1 health-server core store skeleton、SQLite migration runner、diagnostics endpoint、HMAC verification、audit write path 和 log redaction。
- 扩展 `make test`，覆盖 P0 acceptance、P1 pytest 和 P1 acceptance。
