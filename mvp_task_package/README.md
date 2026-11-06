# MVP 任务包说明

> 本目录保留 P0–P6 原始任务包及 post-P6 工作包。当前进度和停点见 [STATUS](../docs/STATUS.md)，任务阅读入口见 [文档导航](../docs/README.md)。下述“冻结边界”是原本地 MVP；Railway 范围与双入口补充见 [ADR 0001](../docs/decisions/0001-railway-post-p6-scope.md)、[ADR 0002](../docs/decisions/0002-railway-dual-entry-monolith.md)。

版本：v0.1  
基于产品方案：v0.7 confirmed  
范围：第一个 MVP 工程实现，不进入第 7 阶段商业化与长期路线图。

## P0–P6 原始任务包使用方式

建议每次只给 Codex 一个阶段文档和总 prompt：

```text
1. 先提供 prompts/CODEX_MASTER_PROMPT.md
2. 再提供当前阶段 phases/P*.md
3. 要求 Codex 按该阶段验收条件实现
4. 阶段完成后运行测试、追加验收证据，在 docs/STATUS.md 更新当前状态
5. checklists/PHASE_ACCEPTANCE.md 维护历史验收入口
6. 满足当前授权和阶段条件后再进入下一阶段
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
    mac_mini_cloud/                # 历史路线
    railway/                       # 当前目标工作包
  contracts/
    openapi_mvp.yaml
    schema_contract_v1.sql
    schema_contract_v2.sql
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

`post_p6/` 收录 P6 follow-up 工作包及用户要求准备的草案，不属于 P7/P8，也不修改 `P0 → P6` 执行顺序。规划与实施授权分开记录。原本地发布路线的依赖顺序为：

```text
WP1 Production Security Hardening
  → WP2 Private Beta Release Candidate Gate
```

每个工作包必须单独明确进入并以自身文档作为验收依据；创建工作包不代表已经开始实现、Private Beta READY、TestFlight 已获授权或 public release 可用。

## Railway 全云部署 follow-up 草案

2026-11-04 用户已认可 Railway 完全替代 Mac mini 的方案，并要求补齐技术文档。见 [部署方案](../docs/railway_deployment_plan.md)、[技术设计](../docs/railway_technical_design.md)、[实现方案](../docs/railway_implementation_plan.md) 和 [RW0–RW6 工作包](post_p6/railway/README.md)。首轮 RW0 → RW1 → RW2 只用合成数据、零模型调用；完成后停止汇报。后续通用接入、云存储安全、模型与真实数据分别进入；执行状态以 STATUS 为准。用户要求文档整理后先汇报，等待确认再开始 Railway 实施。

该路线需要明确补充原本地部署和发布门槛，不修改 confirmed 历史，不将平台能力视为 WP1/WP2 已通过。

## Mac mini 历史路线

[MC0–MC5 工作包](post_p6/mac_mini_cloud/README.md) 保留 2026-10-26 的历史方案与可复用输入，不再作为新增 Mac mini 部署的主线。并行 worktree 的实际实现和测试须独立核实，不能由本文推断，也不因方向变化自动删除其产物。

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
