# Changelog

## Unreleased

- 建立 P0 monorepo 骨架：`apps/ios-healthbridge/`、`services/health-server/`、`packages/openclaw-health/`、`contracts/`、`fixtures/`、`docs/`。
- 将 MVP 契约与 fixture 从 `mvp_task_package/` 复制到根入口。
- 新增 `make test` 和 `scripts/p0_acceptance.py`，用于 P0 acceptance smoke。
- 新增 P0 决策链接、范围护栏和验收清单文档。
- 新增 P1 health-server core store skeleton、SQLite migration runner、diagnostics endpoint、HMAC verification、audit write path 和 log redaction。
- 扩展 `make test`，覆盖 P0 acceptance、P1 pytest 和 P1 acceptance。
- 校准 P1 storage guard 与 OpenAPI HMAC 契约：未接入加密 store driver 时 `sqlcipher` fail-closed；移动端保护端点声明 `X-Device-Id`、`X-Timestamp` 和 `X-Signature`。
- 新增 P2 ingest API 与 event_outbox：`ingest-batch`、`sync-status`、batch id 幂等、去重、tombstone、单位/时区标准化、轻事件 outbox 和 P2 acceptance。
- 新增 P3 summary/context/file 输出：daily / weekly summary、baseline builder、带只读 token gate 的 OpenClaw context API、文件 Inbox 输出、context audit 和 P3 acceptance。
