# MVP 任务包说明

版本：v0.1  
基于产品方案：v0.7 confirmed  
范围：第一个 MVP 工程实现，不进入第 7 阶段商业化与长期路线图。

## 任务包使用方式

建议每次只给 Codex 一个阶段文档和总 prompt：

```text
1. 先提供 prompts/CODEX_MASTER_PROMPT.md
2. 再提供当前阶段 phases/P*.md
3. 要求 Codex 按该阶段验收条件实现
4. 阶段完成后运行测试并更新 checklists/PHASE_ACCEPTANCE.md
5. 通过后再进入下一阶段
```

不要一次性要求 Codex 完成所有阶段。该 MVP 涉及 HealthKit、本地仓库、OpenClaw 和隐私边界，必须逐阶段收敛。

## 包内结构

```text
source_decisions/
  product_plan_v0.7_confirmed.md
  decision_log_v0.7_confirmed.md
  0011_confirm_stage_6_no_stage_7.patch

mvp_task_package/
  README.md
  00_mvp_execution_plan.md
  01_mvp_scope_freeze.md
  02_architecture_contract.md
  phases/
    P0_repository_and_contract_bootstrap.md
    P1_health_server_core_store.md
    P2_ingest_api_and_outbox.md
    P3_summary_context_and_files.md
    P4_openclaw_health_package.md
    P5_ios_healthbridge_app.md
    P6_e2e_hardening_and_release_gate.md
  post_p6/
    WP1_production_security_hardening.md
    WP2_private_beta_release_candidate_gate.md
  contracts/
    openapi_mvp.yaml
    schema_contract_v1.sql
    data_mapping_mvp.md
    insight_contract.md
    security_guardrails.md
    test_fixtures_spec.md
  prompts/
    CODEX_MASTER_PROMPT.md
    CODEX_PHASE_PROMPTS.md
  tasks/
    task_manifest.yaml
    codex_task_board.md
  fixtures/
    ingest_batch_sample.json
    openclaw_event_sample.json
    context_sample.json
  checklists/
    PHASE_ACCEPTANCE.md
    RELEASE_GATE.md
```

## Post-P6 工作包

`post_p6/` 只收录用户明确授权的 P6 follow-up 工作包，不属于 P7/P8，也不修改 `P0 → P6` 执行顺序。当前依赖顺序为：

```text
WP1 Production Security Hardening
  → WP2 Private Beta Release Candidate Gate
```

每个工作包必须单独明确进入并以自身文档作为验收依据；创建工作包不代表已经开始实现、Private Beta READY、TestFlight 已获授权或 public release 可用。

## Mac mini＋云模型 follow-up 草案

用户已选择继续规划 Mac mini＋云模型方向，并要求先汇报计划、确认后再实施。具体顺序、验收和待决事项见 [MC0–MC5 工作包](post_p6/mac_mini_cloud/README.md)。这些工作包尚未开始，不修改 WP1/WP2 或 P0–P6 的既有验收结论。

## 当前冻结边界

MVP 只做：

```text
iOS HealthBridge App
Mac / 本地主机 health-server
SQLite / SQLCipher 本地健康仓库
Webhook + Outbox + OpenClaw 拉取 context
OpenClaw health-assistant agent / local-health-warehouse skill
Today Brief / Weekly Review / Workout Review / Sleep Review / Trend Q&A / Insight Inbox 的最小闭环
本地诊断面板与审计日志
```

MVP 不做：

```text
商业化
云端 SaaS
多用户 / 家庭版
备份 / 恢复
Redis / NATS / MQTT Event Bus
NAS / home server 安装包
临床记录 / 药物 / 检验 / 血糖 / 血压 / ECG 深度分析
医疗诊断 / 用药建议 / 紧急判断
自动分享 / 自动通知第三方
默认外部模型或外部 telemetry
```
