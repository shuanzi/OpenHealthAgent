# 文档导航

先看[当前状态与停点](STATUS.md)，再按任务阅读。文档日期较新不自动覆盖旧合同，历史报告也不代表当前环境已通过验收。

| 要做什么 | 阅读入口 |
| --- | --- |
| 交接到 Agent Home | [2026-11-21 交接快照与接手提示词](handoffs/2026-11-21-agent-home-repi.md)；持续状态仍看 STATUS |
| 恢复开发 | [状态](STATUS.md) → [0009 家庭单库与 Personal Agent](decisions/0009-family-single-db-and-personal-agent-v1.md) → [架构地图](../ARCHITECTURE.md) → 当前工作包；[RW2 退役与工作树清理归档](evidence/rw2_retirement_2026_11_23.md)、[PD-S0 续查与 PD-S1 真实数据实机验收](evidence/pd_s1_personal_live_acceptance_2026_11_29.md) |
| 理解决策和约束 | [决策索引](decision_links.md)、[范围护栏](scope_guardrails.md)、[Railway 范围补充](decisions/0001-railway-post-p6-scope.md)、[双入口决策](decisions/0002-railway-dual-entry-monolith.md)、[0007 个人自用精简路线](decisions/0007-personal-daily-v1-scope.md)、[RW2 退役归档与限制](evidence/rw2_retirement_2026_11_23.md)、[PD-S1 真实数据实机验收与限制](evidence/pd_s1_personal_live_acceptance_2026_11_29.md) |
| 开发 HealthBridge 每日健康 | [0013 决策](decisions/0013-healthbridge-daily.md)、[本人加密摘要](../contracts/daily_display_v1.md) |
| 开发家庭仓库与 Personal Agent | [0009 家庭配置决定](decisions/0009-family-single-db-and-personal-agent-v1.md)、[FM1–FM3 协议及验收](../contracts/family_warehouse_and_agent_v1.md)、[家庭配置与 Agent 运行手册](deployment/family_warehouse_and_agent_runbook.md)、[免费中转备选](deployment/free_relay_options_2026.md) |
| 开发洞察、长寿与 Markdown 记忆 | [0010 产品决定](decisions/0010-insights-longevity-and-markdown-memory-v1.md)、[正式契约](../contracts/insights_longevity_and_memory_v1.md)（含周复盘共用计算、桌面 12 周趋势与安全 Markdown）、[记忆规范](markdown_memory_spec_v1.md)、[PR #59 合入基线与现场边界](evidence/pr59_baseline_2026_12_06.md) |
| 开发晨昏与周一 Agent 定时协作 | [0011 职责与调度 owner](decisions/0011-agent-daily-schedule-wakeup-v1.md)、[字段、数据库、接口与状态机唯一契约](../contracts/agent_daily_schedule_v1.md)、[消费 Skill](../packages/openhealth-agent-skill/SKILL.md)、[Hermes 原生 Webhook 接入](../packages/openhealth-agent-skill/README.md#mac-host-上的-hermes-原生-webhook-接入) |
| 开发 iOS 事件驱动后台自动同步 | [0012 决策与分期边界](decisions/0012-ios-event-driven-background-sync-v1.md)、[详细设计方案](ios_background_auto_sync_design.md)、[Phase 1 本地自动化核验](evidence/ios_bg_sync_p1_automation_2026_12_10.md)、[iOS 使用说明](../apps/ios-healthbridge/README.md#事件驱动后台自动同步-phase-1adr-0012) |
| 接入外部 Personal Agent | [通用接入指南](../packages/openhealth-agent-skill/README.md)、[消费 Skill](../packages/openhealth-agent-skill/SKILL.md)；CLI、MCP、授权与周复盘双模输出 |
| 核对 PR #60–#63 文档与回归 | [PR #60–#63 收口核验](evidence/pr60_63_docs_consolidation_2026_12_09.md)；仅本轮本地文档与后端聚焦回归，现场限制保留 |
| 修改 API 或数据结构 | 根 [OpenAPI](../contracts/openapi_mvp.yaml)、[schema v1](../contracts/schema_contract_v1.sql) / [v2](../contracts/schema_contract_v2.sql)、[安全护栏](../contracts/security_guardrails.md) |
| 开发本机桌面工作台 | [0008 决策](decisions/0008-personal-daily-s2-mac-app-and-briefings.md)、[桌面只读契约](../contracts/local_desktop_read_v2.md)、[OpenHealthMac 组件说明](../apps/macos-openhealth/README.md)、[后端验收记录](evidence/pd_s2a_backend_m1_m2_2026_11_29.md) |
| 阅读当前中转目标 | [决定与差异](decisions/0005-railway-ciphertext-relay-mac.md) → [架构与实现](relay_mac_architecture.md) → [中转协议](../contracts/post_p6_ciphertext_relay.md) → [RM 工作包](../mvp_task_package/post_p6/relay_mac/README.md) |
| 验证 RM1 密码与本地密钥基础 | [原生运行说明](deployment/relay_mac_local.md)、[Swift 基础库](../packages/relay-security/README.md)；Keychain 正向验收按当前状态处理 |
| 验证 RM3 Mac 入库与 worker | [运行与复跑](deployment/relay_mac_processor.md)、[原生验收进展](evidence/rm3_processor.md) |
| 验证 RM4 手机中转与两级确认 | [手机配对与复跑](deployment/relay_phone.md)；合成采集、独立 owner、A1/A2 与恢复边界 |
| 判断核心业务能否使用 | [实体 iPhone HTTPS 正常闭环结果](evidence/rm5_final_remote_window.md)、[核心流程、安全门禁与后置清单](deployment/relay_core_acceptance.md) |
| 手机查看处理结果 | [技术方案](deployment/relay_phone_results_proposal.md)、[Railway 远端合成计划](deployment/relay_phone_results_remote_plan.md)、[实体 iPhone Railway 结果验收](evidence/phone_results_railway_window.md)、[工作包及验收标准](../mvp_task_package/post_p6/relay_mac/phone_results_plan.md)、[本地原生续验](evidence/phone_results_native_local.md)、[实体 v2 离线续验](evidence/phone_results_iphone_v2_preparation.md)、[局域网双批次真机验收](evidence/phone_results_lan_normal.md)、[USB 密文导入](evidence/phone_results_usb_credential.md)、[PR #42 审查修复](evidence/phone_results_pr42_review.md)、[2026-11-23 只读复核](evidence/phone_results_railway_followup_2026_11_23.md)、[2026-11-29 PD-S1 真实数据实机验收](evidence/pd_s1_personal_live_acceptance_2026_11_29.md) |
| 核对真机待上传与逐条入库审计 | [实际远端证据](evidence/rm5_final_remote_window.md#原始取证索引)、[取证步骤](deployment/relay_iphone_native.md#待上传与逐条审计取证)、[本地入口验证](evidence/rm5_queued_audit_local.md) |
| 准备 RM5 远端合成验收 | [远端计划、资源与费用](deployment/relay_remote_synthetic_plan.md)；Trial 私有源码、relay/卷及临时探针；已授权窗口及当前停点见 STATUS，[执行包证据](evidence/rm5_execution_kit.md) |
| 查询原 Railway 全云设计 | [目标与理由](railway_deployment_plan.md) → [详细设计](railway_technical_design.md) → [实现和 T01–T26](railway_implementation_plan.md) → [RW 工作包](../mvp_task_package/post_p6/railway/README.md) |
| 开发与验证 Railway 合成环境 | [运行合同](../contracts/post_p6_railway_synthetic.md)、[平台核对](deployment/railway_baseline.md)、[RW1 本地验证](deployment/railway_core_validation.md) |
| 验证通用私网接入 | [RW3 工作包](../mvp_task_package/post_p6/railway/RW3_generic_integration.md)、[私网协议](../contracts/post_p6_private_integration.md)、[普通接收器验收](evidence/rw3_private_protocol.md)、[常驻投递验收](evidence/rw3_persistent_delivery.md)、[通用 Skill](../packages/generic-health/skills/private-health-summary/SKILL.md) |
| 查询原 RW4 云仓库准备（暂停远端） | [RW4 工作包](../mvp_task_package/post_p6/railway/RW4_cloud_storage_security.md)、[存储安全方案](railway_storage_security_proposal.md)、[运行合同](../contracts/post_p6_cloud_storage_security.md)、[本地 runbook](deployment/rw4_local_security.md)、[远端准备](deployment/rw4_remote_readiness.md)、[验收记录](evidence/rw4_local_security.md) |
| 核对 iPhone 核心界面 | [SwiftUI 原型映射与验证](evidence/ios_minna_swiftui.md)、[iOS 使用说明](../apps/ios-healthbridge/README.md)（含 PR #63 受保护 SQLite 迁移与异步启动准备壳） |
| 运行本地 MVP | [P6 本地 runbook](p6_local_runbook.md)、[server](../services/health-server/README.md)、[iOS](../apps/ios-healthbridge/README.md)、[health-server P1/P2 安全说明](health_server_security.md) |
| 查询验收与发布限制 | [阶段历史索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)、[P6 E2E](p6_e2e_report.md)、[发布门槛](p6_release_gate_checklist.md)、[隐私草案](p6_privacy_security_app_review_draft.md) |
| 维护文档 | [维护规则](maintenance.md)、[分类与镜像清单](catalog.yaml)、[整理方案历史](documentation_maintenance_plan.md)、[D0 盘点](evidence/d0_inventory.md) |

原三份全云方案保留历史技术依据，密文中转基础由 0005 与 RM 文档维护，个人日常路线见 [0007](decisions/0007-personal-daily-v1-scope.md)，家庭配置与 PD-S2B 的替代范围见 [0009](decisions/0009-family-single-db-and-personal-agent-v1.md)。原方案按自然技术文档组织，整理结果见[本次验收记录](evidence/railway_readability_acceptance.md)。双入口设计与后续文字调整的历史记录由 [STATUS](STATUS.md)串联；这些文档检查都不代表 Railway 运行验收。

历史文档整理结果见 [D0–D2 验收报告](evidence/d0_d2_acceptance.md)，包含校验、变更摘要与停点。

## 原始基线与历史材料

- [变更记录](../CHANGELOG.md)保留早期 P0–P4 阶段变更记录；当前能力与验收状态见 STATUS。

- [v0.7 产品方案](../source_decisions/product_plan_v0.7_confirmed.md)和[决策日志](../source_decisions/decision_log_v0.7_confirmed.md)保留原文；[MVP 任务包](../mvp_task_package/README.md)的 P0–P6 范围、架构和阶段条件继续约束原本地实现。
- [Mac mini 设计](mac_docker_cloud_model_deployment_plan.md)和[MC 工作包](../mvp_task_package/post_p6/mac_mini_cloud/README.md)是历史路线；目录内旧状态不能覆盖其他 worktree 的实际结果。
- [WP1](../mvp_task_package/post_p6/WP1_production_security_hardening.md) / [WP2](../mvp_task_package/post_p6/WP2_private_beta_release_candidate_gate.md)为原本地加固/发布门槛，不能直接替 Railway 背书。
- P5 的 [设计](superpowers/specs/2026-07-12-p5-ios-healthbridge-design.md)与[实现计划](superpowers/plans/2026-07-12-p5-ios-healthbridge-implementation.md)保留为阶段历史。
- [初始交付说明](../DELIVERY_SUMMARY.md)、[任务目录](../mvp_task_package/tasks/codex_task_board.md)、[总 prompt](../mvp_task_package/prompts/CODEX_MASTER_PROMPT.md)分别是来源说明、静态目录与 P0–P6 模板，均不是当前状态表。

目录位置不代表权威级别。`catalog.yaml` 为文档分类，不复制执行状态；组件 Skill 和 workspace Markdown 是运行时产物，保持包内路径和契约。
