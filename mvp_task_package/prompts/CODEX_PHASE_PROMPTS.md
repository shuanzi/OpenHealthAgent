# CODEX_PHASE_PROMPTS.md

> P0–P6 原始执行模板，正文按本地 MVP 基线理解。恢复开发先读 [STATUS](../../docs/STATUS.md)和根 [AGENTS](../../AGENTS.md)，post-P6 使用相应工作包，不机械复制本模板覆盖新任务范围。

## P0 prompt

读取 `CODEX_MASTER_PROMPT.md` 和 `phases/P0_repository_and_contract_bootstrap.md`。只完成 P0。创建仓库结构、契约文件入口、基础测试命令和范围保护文档。不要实现业务逻辑。

## P1 prompt

读取 `CODEX_MASTER_PROMPT.md` 和 `phases/P1_health_server_core_store.md`。只完成 P1。实现 health-server skeleton、本地数据库、迁移、配置、HMAC、审计和诊断接口。不要实现 ingest 业务。

## P2 prompt

读取 `CODEX_MASTER_PROMPT.md` 和 `phases/P2_ingest_api_and_outbox.md`。只完成 P2。实现 ingest-batch、sync-status、幂等、去重、tombstone、event_outbox 和相关测试。不要实现 summary / OpenClaw agent。

## P3 prompt

读取 `CODEX_MASTER_PROMPT.md` 和 `phases/P3_summary_context_and_files.md`。只完成 P3。实现 daily / weekly summary、baseline、OpenClaw context API 和文件 Inbox 输出。不要实现 OpenClaw agent。

## P4 prompt

读取 `CODEX_MASTER_PROMPT.md` 和 `phases/P4_openclaw_health_package.md`。只完成 P4。实现 OpenClaw health package、local-health-warehouse skill、只读 tools、event pull/webhook 和 Today Brief。必须加入 forbidden capability tests。

## P5 prompt

读取 `CODEX_MASTER_PROMPT.md` 和 `phases/P5_ios_healthbridge_app.md`。只完成 P5。实现 iOS HealthBridge App 的 HealthKit 授权、只读采集、本地 Outbox、上传和同步状态。不要请求暂缓敏感数据权限。

## P6 prompt

读取 `CODEX_MASTER_PROMPT.md` 和 `phases/P6_e2e_hardening_and_release_gate.md`。只完成 P6。串联 iOS、health-server、OpenClaw，完成 E2E、诊断面板、隐私安全 checklist 和 release gate。不要进入商业化或公开发布承诺。
