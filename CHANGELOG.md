# Changelog

> 本文件保留可追溯的变更沿革，尚不是完整发布日志；遗漏阶段不代表未实现。当前状态见 [STATUS](docs/STATUS.md)，历史结果见 [阶段索引](mvp_task_package/checklists/PHASE_ACCEPTANCE.md)。本次 D0–D2 变更见 [验收报告](docs/evidence/d0_d2_acceptance.md)。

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
- 新增 P4 native OpenClaw health package：专用 health-assistant、local-health-warehouse skill、四个受控 tools、event pull/loopback webhook、Today Brief、forbidden capability guard、server 端 event/report/audit API 与 P4 acceptance。
- 收紧 P4 runtime 边界：tools 改为 optional 且只对专用本地模型 agent 可用，接入 `before_tool_call` fail-closed 拒绝与审计，固定 agent skill/workspace/sandbox，并加入隔离 HOME 的 OpenClaw runtime inspect。
- 强化 P4 server 一致性：受控报告与 provenance 验证、ack request id 边界、poison event 隔离、context 成败审计、report 幂等、DB source-of-truth artifact 重建、并发唯一临时文件，以及 insight 追溯字段。
- 重写 P4 package-to-server acceptance：由可执行 mock plugin host 产出 report/ack/audit payload，不再手工伪造 blocked audit；补齐 recursive safety、失败审计、DB-first artifact 重建、并发、幂等重试和 Today Brief 单日 evidence period 回归。
- 终审收紧 P4 信任边界：加入稳定 `context_id` 与受控 Today Brief 双端验证，拒绝模型伪造正文/provenance；限制 audit scope 与 agent id；ack 与 audit 同事务；artifact 改为 DB source of truth 可重建；新增 `schema_contract_v2`；OpenClaw 改用隔离 profile、loopback Ollama 与唯一 plugin allowlist。
- 补齐 OpenClaw 并发隔离：按可信 `sessionKey` 和 `request_id` 绑定 context/report，成功后清理 bounded state；缺失 context 的 report 前置失败也写 requested/failed audit。
- 最终审查修复 P4 crash consistency 与重投恢复：SQLite commit 后才物化 artifact，commit 失败不发布文件；event-bound report 可基于真实 DB event/report 跨 worker 重启恢复，普通冲突与 unsafe retry 继续 fail closed；补齐 OpenAPI success schema、fixture stable hash、event progress TTL/capacity 与 mirror/runtime 文档证据。
- 收紧跨重启输出一致性：server 以 `already_written` 区分 event recovery，wrapper 仅对 `written` 注册 output artifact，并对缺失/未知 report status fail closed，避免恢复 DB/Inbox A 时向用户发布新 context 构造的 B。
