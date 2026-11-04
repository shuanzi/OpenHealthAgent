# Codex Task Board

> 静态 MVP 任务目录，保留原任务 ID 与输出定义；执行状态统一见 [STATUS](../../docs/STATUS.md)，历史结果见 [阶段索引](../checklists/PHASE_ACCEPTANCE.md)。

| ID | 阶段 | 任务 | 验收输出 |
|---|---|---|---|
| MVP-000 | P0 | 创建 monorepo 与契约入口 | 目录、README、测试命令 |
| MVP-001 | P0 | 放入 OpenAPI / schema / fixtures / guardrails | contracts 与 fixtures 校验通过 |
| MVP-010 | P1 | health-server skeleton | `/healthz` 可用 |
| MVP-011 | P1 | DB init / migration / encryption guard | migration idempotent |
| MVP-012 | P1 | HMAC / device registry | 安全测试通过 |
| MVP-013 | P1 | audit_log / diagnostics | 诊断接口无 raw payload |
| MVP-020 | P2 | ingest-batch API | contract 测试通过 |
| MVP-021 | P2 | idempotency / dedup / tombstone | golden tests 通过 |
| MVP-022 | P2 | event_outbox | 轻事件生成 |
| MVP-030 | P3 | daily / weekly summary | aggregation golden tests |
| MVP-031 | P3 | baseline builder | baseline tests |
| MVP-032 | P3 | OpenClaw context API | context redaction tests |
| MVP-033 | P3 | 文件 Inbox 输出 | snapshot tests |
| MVP-040 | P4 | local-health-warehouse skill | skill 文档与 allowlist |
| MVP-041 | P4 | OpenClaw tools | tool contract tests |
| MVP-042 | P4 | Today Brief | report snapshot |
| MVP-043 | P4 | forbidden capability guard | safety tests |
| MVP-050 | P5 | HealthKit grouped authorization | UI smoke |
| MVP-051 | P5 | HealthKit reader / mapper | mapping tests |
| MVP-052 | P5 | iOS Outbox / uploader | mock upload tests |
| MVP-053 | P5 | sync status UI | UI smoke |
| MVP-060 | P6 | E2E happy path | E2E report |
| MVP-061 | P6 | failure path recovery | failure tests |
| MVP-062 | P6 | privacy / release gate | checklist complete |
