# 决策与合同索引

P0–P6 以 v0.7 confirmed 为本地 MVP 基线；post-P6 只采用明确范围的补充。当前任务和停点见 [STATUS](STATUS.md)。

| 范围 | 权威输入 |
| --- | --- |
| 原始决定 | [产品方案](../source_decisions/product_plan_v0.7_confirmed.md)、[决策日志](../source_decisions/decision_log_v0.7_confirmed.md) |
| MVP 验收条件 | [范围冻结](../mvp_task_package/01_mvp_scope_freeze.md)、[架构合同](../mvp_task_package/02_architecture_contract.md)、[阶段计划](../mvp_task_package/00_mvp_execution_plan.md)、[阶段索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md) |
| 当前密文中转 | [0005](decisions/0005-railway-ciphertext-relay-mac.md)、[架构差异](relay_mac_architecture.md)、[中转合同](../contracts/post_p6_ciphertext_relay.md)、[RM 工作包](../mvp_task_package/post_p6/relay_mac/README.md) |
| 个人自用精简路线 | [0007](decisions/0007-personal-daily-v1-scope.md)；PD-S0–PD-S3 与个人前置减负范围，[RW2 退役及清理记录](evidence/rw2_retirement_2026_11_23.md) |
| 本机桌面与后续简报 | [0008](decisions/0008-personal-daily-s2-mac-app-and-briefings.md)、[桌面只读协议](../contracts/local_desktop_read_v2.md)；PD-S2A 零模型，原 PD-S2B 已由 [0009](decisions/0009-family-single-db-and-personal-agent-v1.md) 替代 |
| 家庭单库与 Personal Agent | [0009](decisions/0009-family-single-db-and-personal-agent-v1.md)、[家庭仓库与 Agent 契约](../contracts/family_warehouse_and_agent_v1.md)、[家庭配置与 Agent 运行手册](deployment/family_warehouse_and_agent_runbook.md)、[免费中转备选](deployment/free_relay_options_2026.md)、[消费 SKILL.md](../packages/openhealth-agent-skill/SKILL.md) |
| 洞察、长寿与 Markdown 记忆 | [0010](decisions/0010-insights-longevity-and-markdown-memory-v1.md)、[计算与接口契约](../contracts/insights_longevity_and_memory_v1.md)、[本机记忆规范](markdown_memory_spec_v1.md)；PR #59 基线与证据边界见[12 月 6 日记录](evidence/pr59_baseline_2026_12_06.md) |
| 晨昏与周一 Agent 定时协作 | [0011](decisions/0011-agent-daily-schedule-wakeup-v1.md)、[定时协作唯一契约](../contracts/agent_daily_schedule_v1.md)；Mac 仅判断就绪与元数据唤醒，外部 Agent 生成、归档、触达，周一单 batch 双归档；[SKILL.md](../packages/openhealth-agent-skill/SKILL.md)、[PR #60–#63 收口核验](evidence/pr60_63_docs_consolidation_2026_12_09.md) |
| iOS 事件驱动后台自动同步 | [0012](decisions/0012-ios-event-driven-background-sync-v1.md)、[详细设计方案](ios_background_auto_sync_design.md)、[Phase 1 本地自动化核验](evidence/ios_bg_sync_p1_automation_2026_12_10.md)；仅作用于 `personal`/家庭中转，免费签名零放宽 P5 门禁，真机 L1–L5 待实测 |
| 手机读取处理结果 | [0006](decisions/0006-relay-phone-results.md)、[回程协议](../contracts/post_p6_ciphertext_relay.md#8-手机处理结果回程) |
| 原 Railway 全云差异 | [范围补充](decisions/0001-railway-post-p6-scope.md)、[双入口决策](decisions/0002-railway-dual-entry-monolith.md)、[目标设计](railway_technical_design.md)、[RW 工作包](../mvp_task_package/post_p6/railway/README.md)；历史运行合同见[合成合同](../contracts/post_p6_railway_synthetic.md)，当前进度以 STATUS 为准 |
| 文档维护 | [维护规则](maintenance.md)、[分类与镜像](catalog.yaml) |
| 原 RW4 云仓库（远端暂停） | [加密合成范围](decisions/0003-railway-encrypted-synthetic-storage.md)、[Trial 私有源码构建例外](decisions/0004-rw4-trial-source-build-exception.md)、[存储合同](../contracts/post_p6_cloud_storage_security.md) |

根合同编辑入口：[OpenAPI](../contracts/openapi_mvp.yaml)、[schema v1](../contracts/schema_contract_v1.sql)、[schema v2](../contracts/schema_contract_v2.sql)、[数据映射](../contracts/data_mapping_mvp.md)、[报告](../contracts/insight_contract.md)、[安全护栏](../contracts/security_guardrails.md)、[fixture 说明](../contracts/test_fixtures_spec.md)。任务包同名文件为兼容镜像。

P0–P6 原始边界按原范围保留；家庭多成员、受控业务写回与记忆操作由 0009/0010 明确扩充，0011 仅补充 Mac 确定性唤醒。HealthKit 只读、无内置模型、不做医疗诊断、无 Event Bus 继续生效。个人日常路线与按需本机加密备份的有限扩充见 [0007](decisions/0007-personal-daily-v1-scope.md)。历史日期、工作包标题或代码当前行为不能自行修改适用约束；部署、模型调用与外部发布按当前任务明确授权执行，不能由文档存在推定。
