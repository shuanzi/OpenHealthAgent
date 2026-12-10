# 当前项目状态

更新于 2026-12-09。**当前合入基线为 `main@5228e8d`（PR #59–#63 已合入本地主干），包含 [0010 洞察、长寿与 Markdown 记忆](decisions/0010-insights-longevity-and-markdown-memory-v1.md)、Mac 九项导航、动态发现并按授权裁剪的工具集（当前含 `get_weekly_review_context` 等，不固定总数）。** MCP 发现返回完整注册表，实际调用按 Token 权限实时裁剪。下列 12 月 6 日计数与观察保持原历史范围： [合入与现场证据边界](evidence/pr59_baseline_2026_12_06.md)分别记录当时源码、既有自动化报告和 2026-12-06 协调任务提供的后续现场读回：`macmini-m1` 12 月 6 日累计 1,318 批入库、115,687 样本、43 条训练（新补 35 条均有设备来源）；Mac 崩溃缓解 `67bb175` 后连续运行 25h+、0 崩溃报告。统计不是全部历史已读尽证明，稳定性继续观察；不把已入库计数当作完整历史覆盖验收。

`299a9c2` 统一 Decimal 预检/入队校验；`5a896af` 补齐新 `WorkoutPayload` 来源；`0b943d7/fd09cc8/63eef89` 落实 60/min 共享配额、429 退避、精确 A2 进度与前台匀速排空；`66243ea` 提供 iOS 27 历史权限受限检测与安全重扫。旧 8 条不可变训练快照不会自动补来源（H5），新 35 条来源完整不能替代旧记录边界。

机主同时批准 [0011 定时协作补充决定](decisions/0011-agent-daily-schedule-wakeup-v1.md)：Mac `mac_runtime` 仅判断数据就绪并发纯元数据 Webhook；外部 Hermes 回查、生成、归档与触达。**晨间、晚间、周一合并周复盘同批实施，总开关默认关闭。** 接口/表/事件/双签名/UI 的协议以[定时协作契约](../contracts/agent_daily_schedule_v1.md)为唯一事实源；PR #60/#62 已合入调度与周复盘实现，本轮本地自动化复核见[PR #60–#63 收口核验](evidence/pr60_63_docs_consolidation_2026_12_09.md)，完整多槽位部署、Hermes 原生验签与真实个人渠道触达仍待现场闭环。

PR #60（`d292436`）合入服务端性能索引与批聚合、Mac 9-Tab 分页与精准刷新，以及 ADR 0011 定时协作后端、Mac 配置卡与双签名 Webhook；PR #61（`6a163d5`）修复 `openhealth-cli` Python 3.14 `BooleanOptionalAction` 参数构造兼容。PR #62（`02c8164`）提供周复盘单一事实源计算、`get_weekly_review_context`、桌面 `/local/v2/weekly-review-trends` 12 周小多图和 `SafeAgentMarkdownParser` 白名单排版；PR #63（`5228e8d`）完成 iOS `HealthStateStore` 受保护 SQLite 迁移、严格 ASCII `RFC3339Timestamp`、`ProtectedAppHost` 异步启动防 Watchdog 与 P5 `SQLite3` 系统模块例外。源码与本地自动化核验的覆盖及未覆盖范围统一见[本轮报告](evidence/pr60_63_docs_consolidation_2026_12_09.md)；本轮未执行 iOS XCTest/Mac Swift 测试或真机迁移复测。

2026-12-04 [PD-S2A、FM1、FM3 现场验收与 mac_bootstrap 修复](evidence/family_live_acceptance_2026_12_04.md)维持各自 `DONE`/`PASS`；`FM2`、`FM-FTUE-V1` 仍为 `IN_PROGRESS`/`PARTIAL`，待首次实体扫码、撤销重配与快捷指令现场证据。PD-S2A PR #53/#54、家庭 PR #55/#56 及 PR #49/#50 均为此前已合入能力；原 PD-S2B 内置模型简报继续由外部 Personal Agent 方案替代。个人仓库仅本地存储、故障后从 Apple Health 重建，HealthKit 严格只读、无人工样本注入的边界不变。

2026-11-29 完成 PD-S0 只读续查：旧 RW2 项目已过 48 小时软删窗口且移出活动列表，当前实时用量周期为 Nov 04–Nov 30（当前 Usage $0.76，旧项目本期 Usage $0.70020456，抵扣后 Current Bill $0.00，Trial 剩 5 天），待 2026-11-30 周期结束后核对最终出账，[退役记录](evidence/rw2_retirement_2026_11_23.md)与[2026-11-29 续查](evidence/pd_s1_personal_live_acceptance_2026_11_29.md#pd-s0-2026-11-29-check)保持 PARTIAL。同日完成 PD-S1 主力真机五项个人最小验收实测：跑通四类真实数据闭环、离线断网杀 App 保批次、Mac 退出/重启自动追平云端积压且幂等不翻倍、前台/网络恢复自动触发同步（4 项 PASS）；但已发布结果快照覆盖天数（T0 2 天、T2/T3 1 天）中未自然出现 0 步或 0 睡眠，坚守不写入假数据红线，方案 B 真实自然零值渲染仍为 NOT_OBSERVED，[2026-11-29 个人真实数据实机验收](evidence/pd_s1_personal_live_acceptance_2026_11_29.md)总评记为 PARTIAL。旧全云 RW5/RW6、重型混沌矩阵、临时窗口循环、企业构建合规、P6 公开发布与历史证据回填已按 0007 移出个人日常前置；安全底线保留，旧包未测项不补记通过。

手机结果的[实体 iPhone Railway HTTPS 正常闭环](evidence/phone_results_railway_window.md)固定 ff86caf，通过两批待上传、A1 留存、有效 A2 释放、SQLCipher、独立 worker 与结果回程。Mac 处理进程停止后的首次取回、双入口及控制撤销通过；全程合成数据、零模型。历史运维清理超窗，整包 PARTIAL 不变。[2026-11-23 只读复核](evidence/phone_results_railway_followup_2026_11_23.md)未证实该旧窗口的卷实例删除、物理回收与最终账单，仍为 NOT_VERIFIED。实体零值／缺项按方案 B 后置随 PD-S1 真机业务补验（2026-11-23 时记为 NOT_RUN；2026-11-29 PD-S1 实测已核对正值非空展示，但已发布快照未自然出现零值，真实零值维持 NOT_OBSERVED）；[局域网验收](evidence/phone_results_lan_normal.md)及[本地准备](evidence/phone_results_railway_preparation.md)保留原范围。

此前 [RM5 独立远端窗口](evidence/rm5_final_remote_window.md)固定 0a0402e，实体 iPhone C01–C06 正常闭环、逐条入库审计、完整 XCTest 及两侧门禁通过；RM3/RM4/RM5 整包仍为 PARTIAL。更早的[正常闭环](evidence/rm_core_native_pass.md)、[原生续验](evidence/rm5_queued_audit_native.md)、[审查修复](relay_mac_review_plan.md)、[RM1 最终验收](evidence/rm1_acceptance.md)和[RW4 本地合成验收](evidence/rw4_local_security.md)各自保留历史范围；新路线成功不替代旧包验收。

## 工作包状态

本表是当前执行状态的唯一维护位置。决策/执行/验证分开记录；具体验收定义仍以工作包为准。`PASS` 只覆盖链接报告的范围，不代表产品发布就绪。

| ID | 决策 | 执行 | 验证 | 证据 |
| --- | --- | --- | --- | --- |
| D0 | ACCEPTED | DONE | PASS | [来源核对验收](evidence/d0_d2_acceptance.md#d0) |
| D1 | ACCEPTED | DONE | PASS | [导航与语义整理验收](evidence/d0_d2_acceptance.md#d1) |
| D2 | ACCEPTED | DONE | PASS | [检查与维护机制验收](evidence/d0_d2_acceptance.md#d2) |
| D3 | PROPOSED | NOT_STARTED | NOT_RUN | 用户明确暂缓；不作为 Railway 前置 |
| DOC-RW-DUAL | ACCEPTED | DONE | PASS | [双入口文档更新验收](evidence/railway_dual_entry_design_acceptance.md)；仅文档，运行验收未执行 |
| DOC-RW-STE | SUPERSEDED_IN_SCOPE | DONE | PASS | [原 STE 检查记录](evidence/railway_ste_rewrite_acceptance.md)；用户撤销该写法，由[可读性整理](evidence/railway_readability_acceptance.md)替代 |
| DOC-RW-READABILITY | ACCEPTED | DONE | PASS | [三份方案整理验收](evidence/railway_readability_acceptance.md)；自然段落、分工与分组验收，原技术约束保留 |
| DOC-RM | ACCEPTED | DONE | PASS | [中转方案文档检查](evidence/relay_mac_design.md)；只覆盖文档，静态校验通过；当时 RM 实现和远端运行未开始，后续状态见 RM 行 |
| RM1 | ACCEPTED | DONE | PASS | [最终原生验收](evidence/rm1_acceptance.md)；8 Swift/57 Python、实际签名 Keychain 七项、Darwin SQLCipher 通过；运行恢复属于 RM3 |
| RM2 | ACCEPTED | DONE | PASS | [本地密文队列验收](evidence/rm2_queue.md)；44 项专项、226 项普通回归、真实 runtime 重启/边界与清理通过，[PR #20](https://github.com/shuanzi/OpenHealthAgent/pull/20) 已通过审查并合并 |
| RM3 | ACCEPTED | IN_PROGRESS | PARTIAL | [本地原生闭环](evidence/rm_core_native_pass.md)与[远端真机关联](evidence/rm5_final_remote_window.md)的取件、SQLCipher、A2、逐条审计和独立 worker 通过。异常与恢复含 R18 睡眠按用户要求后置，完整包条件未全部满足 |
| RM4 | ACCEPTED | IN_PROGRESS | PARTIAL | [本地协议](evidence/rm4_phone.md)、[真机保护](evidence/rm4_iphone.md)、[生命周期](evidence/rm4_iphone_lifecycle_review_fix.md)与[重启](evidence/rm4_iphone_reboot.md)历史保留。[实体 HTTPS](evidence/rm5_final_remote_window.md)的 C01–C06、三阶段 UI 和完整 XCTest 通过。首次解锁前与业务恢复后置，手机实体结果查看按独立工作包验收 |
| RM5 | ACCEPTED | IN_PROGRESS | PARTIAL | [实体 iPhone 正常 HTTPS 与清理](evidence/rm5_final_remote_window.md)的 C01–C06 通过，私网后公开及三组跨归属证据补齐。项目软删除、临时授权撤销，物理回收、最终账单、构建隔离及后置恢复待验收 |
| RM-PHONE-RESULTS | ACCEPTED | IN_PROGRESS | PARTIAL | [实体 iPhone 局域网正常业务](evidence/phone_results_lan_normal.md)通过，含两个实际结果、Mac 停止后的首次取回、局域网双入口和清理。[USB 密文导入](evidence/phone_results_usb_credential.md)通过离线、真机有线及实际合成凭据取证。[PR #42 本地审查续验](evidence/phone_results_pr42_review.md)保留独立修复证据。[Railway 实体 C07 正常闭环与双入口](evidence/phone_results_railway_window.md)通过，异常与恢复、实际零值显示等未测项保留。[2026-11-23 只读复核](evidence/phone_results_railway_followup_2026_11_23.md)维持卷回收与账单 NOT_VERIFIED、运维清理超窗及整包 PARTIAL；实体零值按方案 B 后置，随后续真机业务任务合并补验（NOT_RUN） |
| RM-REVIEW-A | ACCEPTED | DONE | PASS | [领取审计、RM2 验收门禁与脱敏聚焦验证](evidence/relay_mac_review_a.md)，完整容器和恢复验收未重跑 |
| RM-REVIEW-B | ACCEPTED | DONE | PASS | [租约释放及回滚聚焦验证](evidence/relay_mac_review_b.md)，D01–D10 整体恢复验收继续后置 |
| RM-REVIEW-C | ACCEPTED | DONE | PASS | [归属门禁、回执约束与构建归因的本地验证](evidence/relay_mac_review_c.md)。[本轮远端续验](evidence/rm5_final_remote_window.md)补齐同实例两侧归属和真机证据 |
| RW0 | ACCEPTED | DONE | PASS | [基线与合同验收](evidence/rw0_railway_baseline.md) |
| RW1 | ACCEPTED | DONE | PASS | [本地验证记录](deployment/railway_core_validation.md) |
| RW2 | ACCEPTED | DONE | PASS | [远端合成验收记录](deployment/railway_synthetic_acceptance.md)；T25 超时后的名额保留与释放已在远端核实；已于 2026-11-23 软删退役，详见[RW2 退役记录](evidence/rw2_retirement_2026_11_23.md)与[0007](decisions/0007-personal-daily-v1-scope.md) |
| RW3 | ACCEPTED | DONE | PASS | [私网持久投递验收](evidence/rw3_persistent_delivery.md)；首个普通接收器和 OpenClaw 通过本地合成验证，当时 Railway 远端基线为 RW2；RW2 已于 2026-11-23 软删退役，RW3 远端已按 [0007](decisions/0007-personal-daily-v1-scope.md)移出个人前置 |
| RW4 | SUPERSEDED_IN_SCOPE | IN_PROGRESS | PARTIAL | [本地合成验收](evidence/rw4_local_security.md)、[断开后重连修复](evidence/rw4_pairing_reconnect.md)、[测试入口与撤销审计修复](evidence/rw4_test_audit_fixes.md)、[镜像与远端准备](evidence/rw4_remote_preparation.md)、[Trial 例外本地准备](evidence/rw4_trial_preparation.md)；远端 sealed/重部署/平台删除与当前签名 iPhone 未验收，整包尚未完成；部署目标由 [0005](decisions/0005-railway-ciphertext-relay-mac.md)部分替代，原远端工作暂停 |
| IOS-UI | ACCEPTED | DONE | PASS | [Minna Bank 核心页与合成验证](evidence/ios_minna_swiftui.md)；同步、数据、设置及首次设置/异常流程，小屏和最大字体验证通过；不替代签名 iPhone 验收 |
| RW5 | SUPERSEDED_IN_SCOPE | NOT_STARTED | NOT_RUN | [0007 个人自用精简路线](decisions/0007-personal-daily-v1-scope.md#四阶段路线图)；旧[云模型工作包](../mvp_task_package/post_p6/railway/RW5_cloud_model.md)保留历史参考，全云执行器与 Egress Proxy 移出个人前置；后续 Personal Agent 按 [0009](decisions/0009-family-single-db-and-personal-agent-v1.md) |
| RW6 | SUPERSEDED_IN_SCOPE | NOT_STARTED | NOT_RUN | [0007 个人自用精简路线](decisions/0007-personal-daily-v1-scope.md#四阶段路线图)；旧[个人数据验收工作包](../mvp_task_package/post_p6/railway/RW6_personal_data_acceptance.md)保留历史参考，全云仓库路线移出个人前置；真实数据按 PD-S1 另行授权与验收 |
| PD-S0 | ACCEPTED | IN_PROGRESS | PARTIAL | [0007 减负收口](decisions/0007-personal-daily-v1-scope.md#四阶段路线图)、[RW2 退役及清理记录](evidence/rw2_retirement_2026_11_23.md)与[2026-11-29 只读续查](evidence/pd_s1_personal_live_acceptance_2026_11_29.md#pd-s0-2026-11-29-check)；RW2 已过 48 小时软删窗口且移出活动列表，待 2026-11-30 周期结束后复核最终账单出账与停止计费 |
| PD-S1 | ACCEPTED | IN_PROGRESS | PARTIAL | [2026-11-29 个人真实数据实机验收](evidence/pd_s1_personal_live_acceptance_2026_11_29.md)；四项通过 + #2 真实自然零值未观测，已确认从 Apple Health 重建且零模型调用 |
| PD-S2A | ACCEPTED | DONE | PASS | [2026-12-04 现场验收与 launchd 修复](evidence/family_live_acceptance_2026_12_04.md)、[0008](decisions/0008-personal-daily-s2-mac-app-and-briefings.md)、[桌面契约](../contracts/local_desktop_read_v2.md)、[后端里程碑 1–2 证据](evidence/pd_s2a_backend_m1_m2_2026_11_29.md)。原生桌面 PR #53/#54 已合入，完成 release `OpenHealthMac.app` 实机启动、全部 12 项回环只读端点、实时签名 profile 读回及真实系统钥匙串缺失 `paused_key` 故障关闭实测。 |
| PD-S2B | SUPERSEDED_IN_SCOPE | NOT_STARTED | NOT_RUN | [0009](decisions/0009-family-single-db-and-personal-agent-v1.md) 撤销内置 Responses 定时简报与 `daily_briefing_v2`；由外部 Personal Agent 负责。 |
| PD-S2 | SUPERSEDED_IN_SCOPE | IN_PROGRESS | PARTIAL | [0009](decisions/0009-family-single-db-and-personal-agent-v1.md) 仅替代阶段 2 的内置云模型与手机简报路线，PD-S2A 单独保留。 |
| FM0 | ACCEPTED | DONE | PASS | [FM0 文档验收](evidence/fm0_family_contract_2026_12_01.md)、[0009](decisions/0009-family-single-db-and-personal-agent-v1.md)、[家庭仓库与 Agent 契约](../contracts/family_warehouse_and_agent_v1.md)。 |
| FM1 | ACCEPTED | DONE | PASS | [2026-12-04 现场验收与 launchd 修复](evidence/family_live_acceptance_2026_12_04.md)、[单仓库、桌面与运行时](../contracts/family_warehouse_and_agent_v1.md#fm1-单仓库桌面与运行时)的[本地自动化证据](evidence/fm1_fm3_family_agent_automation_2026_12_01.md)。Personal Team 签名 `MacKeychainBridge` 长连接系统钥匙串 Broker（含断连自愈与缺失 `paused_key` 故障关闭）、SQLCipher 密文头、双凭据多成员隔离及实机 `OpenHealthMac.app` 现场验收通过。 |
| FM2 | ACCEPTED | IN_PROGRESS | PARTIAL | [Relay 在线签名配对与 iOS](../contracts/family_warehouse_and_agent_v1.md#fm2-relay-在线签名配对与-ios)的[本地自动化证据](evidence/fm1_fm3_family_agent_automation_2026_12_01.md)与[2026-12-04 现场阶段记录](evidence/family_live_acceptance_2026_12_04.md)。线上家庭 Relay 鉴权与信箱探测通过，测试真机已刷新 7 天签名并安装家庭版 `HealthBridge`；实体相机配对、撤销重配与快捷指令三态留待真机操作验收。 |
| FM3 | ACCEPTED | DONE | PASS | [2026-12-04 现场验收与 launchd 修复](evidence/family_live_acceptance_2026_12_04.md)、[Personal Agent 接口](../contracts/family_warehouse_and_agent_v1.md#fm3-personal-agent-接口)的[本地自动化证据](evidence/fm1_fm3_family_agent_automation_2026_12_01.md)。实机常驻宿主已接入外部 Hermes Agent（`stdio` MCP、Streamable HTTP MCP、`openhealth-cli` 与脱敏审计通过），隔离端口完成幂等写回、跨成员隔离、L3 窄窗口、撤销与重启后 HMAC 防抖 Webhook 实测。 |
| FM-FTUE-V1 | ACCEPTED | IN_PROGRESS | PARTIAL | Mac 初始化与升级向导、首笔数据和 Agent 开箱清单、iPhone 单次扫码配对的[本地联调证据](evidence/ftue_onboarding_v1_2026_12_01.md)与[2026-12-04 现场阶段记录](evidence/family_live_acceptance_2026_12_04.md)。已修复 `mac_bootstrap` 真实 `launchctl` 节流超时与异步卸载竞态并实测签名 Keychain + 用户级 LaunchAgent 首次安装与幂等重跑通过，线上 Relay 探测通过；实体相机单次扫码与真机首次入库待现场操作验证。 |
| FM-RELAY-FREE | PROPOSED | NOT_STARTED | NOT_RUN | [免费中转备选与实测门禁](deployment/free_relay_options_2026.md)。机主延后中转平台切换决策。 |
| P0P1-INSIGHTS-MEMORY | ACCEPTED | IN_PROGRESS | PARTIAL | [PR #60–#63 收口核验](evidence/pr60_63_docs_consolidation_2026_12_09.md)、[0010](decisions/0010-insights-longevity-and-markdown-memory-v1.md)、[正式契约](../contracts/insights_longevity_and_memory_v1.md)、[PR #59 合入与现场记录](evidence/pr59_baseline_2026_12_06.md)。PR #60 性能分页、PR #62 周复盘完整档及 PR #63 iOS SQLite 启动修复已合入；本轮文档检查与后端聚焦自动化回归通过，不等于 iOS/Mac Swift 或现场复测。日常使用、Mac 稳定观察与既列 iOS 现场项继续保留。 |
| FM-AGENT-SCHEDULE | ACCEPTED | IN_PROGRESS | PARTIAL | [PR #60–#63 收口核验](evidence/pr60_63_docs_consolidation_2026_12_09.md)、[0011](decisions/0011-agent-daily-schedule-wakeup-v1.md)、[定时协作唯一契约](../contracts/agent_daily_schedule_v1.md)。后端定时引擎、两张表、四接口、双签名 Webhook、Mac `AgentDailyScheduleCard` 与周复盘完整档已在 PR #60/#62 合入，本轮后端聚焦自动化回归通过；Mac UI 未在本轮跑 Swift 测试。完整多槽位 `macmini-m1` + Hermes 原生验签与真实个人渠道触达仍待现场闭环验收，总开关默认关。 |
| IOS-BG-SYNC-P1 | ACCEPTED | IN_PROGRESS | PARTIAL | [Phase 1 本地自动化核验](evidence/ios_bg_sync_p1_automation_2026_12_10.md)、[0012](decisions/0012-ios-event-driven-background-sync-v1.md)、[详细设计方案](ios_background_auto_sync_design.md)。分支 `feat/ios-background-auto-sync-v1` 已实现纯 HealthKit Background Delivery 哨兵订阅、共用后台单轮信封、关库先于回调屏障、单键原子反注册与快捷指令引导补充，通过 P5 零放宽门禁（`Info.plist` 与 `p5_acceptance.py` 0 diff）与全量 460 项模拟器 `HealthBridgeTests`（6 项实机跳过，0 失败）；实体 iPhone 3 晚过夜及锁屏/竞态/反注册/升级重装现场实测（L1–L5）待执行，Phase 2 `BGAppRefreshTask` 维持条件待定。 |

[PR #55 复验](evidence/pr55_family_upgrade_repair_2026_12_01.md)覆盖旧单人密库和非空 Relay 无损切换、主成员失败配对撤销及 CLI 的解释器继承。

## 当前四类验收结论

| 类别 | 当前结论与下一步 |
| --- | --- |
| 核心业务功能 | [实体 iPhone C01–C06 PASS](evidence/rm5_final_remote_window.md#核心业务功能)。同两批待上传/A1/A2 界面及 Outbox 一致，Mac 逐条入库审计、独立 worker 和完整 XCTest 均通过。C07 的[真机局域网结果查看](evidence/phone_results_lan_normal.md#核心业务功能)通过，两批实际结果与 Mac 记录一致，第二份在 Mac 处理进程停止后首次取回。[Railway 真机 C07](evidence/phone_results_railway_window.md#核心业务功能)通过，两批 UI、Outbox、持久 A2 与结果对应。按[2026-11-23 方案 B 决策](evidence/phone_results_railway_followup_2026_11_23.md)，2026-11-23 时实体零值记为 NOT_RUN，随后续真机业务任务合并补验；保留既有分层证据，模拟器 UI 的零睡眠与步数缺失尚未实测，零睡眠当前格式为 `0 小时`。2026-11-29 [PD-S1 个人真实数据实机验收](evidence/pd_s1_personal_live_acceptance_2026_11_29.md)在实体主力 iPhone（iPhone Air）完成，四类有效事实表行数均 > 0，端到端 134 批闭环对应通过（PASS）；但已发布结果快照覆盖天数（T0 2 天、T2/T3 1 天）中未自然出现 0 步或 0 睡眠，方案 B 真实自然零值真机渲染仍为 NOT_OBSERVED，保持 PARTIAL |
| 安全门禁 | [此前远端 G01–G05](evidence/rm5_final_remote_window.md#安全门禁)覆盖原生身份、SQLCipher、固定 SHA 和 UID、私网先于公开、两侧归属/HMAC/即时防重放、A2 和可见日志。[Railway 结果双入口](evidence/phone_results_railway_window.md#安全门禁)的私网先验、公网、三控制撤销与单手机切换通过。旧正式私有镜像、完整镜像层与无密钥构建证据仍未取得；按 [0007](decisions/0007-personal-daily-v1-scope.md)移出个人前置，保留无密钥进 Dockerfile、非 root 与日志脱敏等门禁。2026-11-29 [PD-S1 部署与实测](evidence/pd_s1_personal_live_acceptance_2026_11_29.md) 基于已合入 PR #49/#50 的 main@64afd03，实测三张事实表按 external_uuid 分组全程 0 重复、已签名个人 bridge 钥匙串精确删除（-25300 缺失）、非 root 中转运行时（/proc/1/status UID/GID 全 10001）、SQLCipher 非明文头与零模型调用，剪贴板清空至 0 字节且密钥全量泄露扫描 0 命中（PR #50 等时替换 6 排列探针属于合入前离线回归，非本轮真机实测项） |
| 后置的异常与恢复 | PD-S1 要求的最小恢复验收（断网重试与杀 App 重开保批次、Mac 退出／重启追平与幂等、前台／网络恢复触发）已于 2026-11-29 在 [PD-S1 实机恢复实测](evidence/pd_s1_personal_live_acceptance_2026_11_29.md) 通过（相关项 PASS）；历史 D01–D10 仍 NOT_RUN，重型混沌矩阵与 BFU 静默拉取按 [0007](decisions/0007-personal-daily-v1-scope.md) 移出个人前置 |
| 运维与清理 | [本轮 Railway 结果窗口](evidence/phone_results_railway_window.md#运维与清理)已回读手机清空、Mac 六项 Keychain、临时数据与控制凭据清理，云部署在 6 小时内停止，临时 SSH 与 GitHub 用户授权已撤销。11 月 17 日读回项目进入删除流程，项目删除和 App 卸载均超窗，App 卸载晚于截止 29 小时 18 分钟。原 RW2 当时复核一致，卷实例当时仍为 READY，删除、物理回收和最终账单待核实。[2026-11-23 只读复核](evidence/phone_results_railway_followup_2026_11_23.md)见已删项目条目标注 11 月 19 日、费用 $0.0010，仅能推定关联；未取得当前卷实例状态与擦除证明，卷实例删除、物理回收和最终账单继续 NOT_VERIFIED，待 11 月 24 日周期结束后核对账单，超窗与运维 PARTIAL 不变。此前[局域网清理](evidence/phone_results_lan_normal.md#运维与清理)与[旧 RM5 窗口清理](evidence/rm5_final_remote_window.md#运维费用与清理)保留原范围。2026-11-29 [PD-S0 只读续查](evidence/pd_s1_personal_live_acceptance_2026_11_29.md#pd-s0-2026-11-29-check)确认旧 RW2 deletedAt 已过 48 小时软删窗口且移出活动列表，实时账单周期为 Nov 04–Nov 30（用量 $0.76，旧项目 $0.70020456，Current Bill $0.00，Trial 剩 5 天），待 2026-11-30 周期结束后核对最终账单。上述 Personal Team profile 日期为历史快照；12 月 4 日及 6 日已有重签安装，当前到期日须按实际安装 profile 另读回 |

## 已有基线与证据限制

- P0、P4、P5、P6 有明确历史结果；P1–P3 有实现、清单及 Git 记录，但独立历史运行证据不足，不能仅据描述回填为完整通过。详见[阶段历史索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)和[D0 核对记录](evidence/d0_inventory.md)。本次文档检查不替代全量业务回归。
- 原本地 Private Beta 与 public release 仍引用 [P6 发布门槛的 NOT READY 结论](p6_release_gate_checklist.md)。P5 历史真机通过不代表当前签名构建通过，P6 自动化通过不代表发布通过；公开发布门槛按 [0007](decisions/0007-personal-daily-v1-scope.md)移出个人日常前置。
- MC0/MC1 的历史验收见 D0 记录。RW0 重新盘点该 worktree，选择性复用构建输入；本地合成测试使用新构建的镜像。
- Railway 账号和平台只读核对见[平台基线](deployment/railway_baseline.md)。本地容器、远端平台及 iOS 真机的结果分别记录。

## 待处理事项

| 事项 | 下一步与归属 |
| --- | --- |
| PD-S0 RW2 最终删除与账单 | [退役记录](evidence/rw2_retirement_2026_11_23.md)与[2026-11-29 只读续查](evidence/pd_s1_personal_live_acceptance_2026_11_29.md#pd-s0-2026-11-29-check)确认旧 RW2 已过 48 小时软删窗口并移出活动列表；待 2026-11-30 账单周期结束后复核最终账单出账与停止计费 |
| PD-S1 资源与真实数据前置 | 机主已确认「仅本地存储、磁盘故障后从 Apple Health 重建」，PR #49 与 PR #50 已合入，单一长期 Railway Relay 与 Mac 运行时已部署上线并完成[实机验收](evidence/pd_s1_personal_live_acceptance_2026_11_29.md)；零模型调用，后续升级 Hobby 按需确认 |
| PD-S1 五项个人最小验收 | [2026-11-29 实机验收](evidence/pd_s1_personal_live_acceptance_2026_11_29.md)四项通过；真实自然零值仍 NOT_OBSERVED、维持 PARTIAL。旧签名到期日是历史快照，12 月 4 日与 6 日已有重签安装记录；后续按实际安装 profile 读回续期，不能继续把旧日期当当前到期日。 |
| 历史窗口清理结论 | [手机结果窗口只读续报](evidence/phone_results_railway_followup_2026_11_23.md)的旧卷实例删除、物理回收及最终账单仍 NOT_VERIFIED，原超窗与整包 PARTIAL 保留；[旧 RM5 窗口](evidence/rm5_final_remote_window.md)亦未证实物理回收与最终账单。后续核实可观察的停机／删除与停止计费，不再向 PaaS 追证物理擦除 |
| 已移出个人前置的旧路线 | RW3 远端、RW4 云仓库、RW5 全云执行器／Egress Proxy、RW6 全云路线与 MC0/MC1 按 [0007](decisions/0007-personal-daily-v1-scope.md)归档范围处理；不重启旧部署或 6 小时／$1 临时窗口循环，原未验收项不改成通过 |
| 已移出个人前置的历史与合规项 | P1–P3 历史证据回填、D3、P6 公开发布、企业 Digest Registry／构建零变量隔离／全镜像层审计、重型混沌与 BFU 静默拉取均按 0007 移出个人前置；历史 PARTIAL／NOT READY 与缺证保留 |
| 家庭路线与 PD-S3 | 家庭实现按 [0009](decisions/0009-family-single-db-and-personal-agent-v1.md) 与 FM1–FM3 验收推进，本机备份和按需运维继续参考 [0007](decisions/0007-personal-daily-v1-scope.md#四阶段路线图)。 |
| 首次开箱与 iOS 现场 | FM2/FTUE 首次扫码/短码/首次入库、同 device_id 撤销重配仍待实测；iOS 27 权限“30 天 ↔ 全量”双向提示、锁屏恢复与快捷指令单轮抽检另留现场，不以既有配对覆盖安装/重扫替代。 |
| PR #59 残余观察 | Mac `67bb175` 后 25h+ 零崩溃仅覆盖已观察时段；继续日常页面与同步观察。H5 旧 8 条来源保留不可变快照边界，不反复重扫或擅自改写；高频历史覆盖按实际读取/入库分别核对。 |
| Agent 日常闭环 | PR #60/#62 已合入后端、Mac 配置卡与周复盘完整档，本轮后端自动化回归见[收口报告](evidence/pr60_63_docs_consolidation_2026_12_09.md)。按 [0011](decisions/0011-agent-daily-schedule-wakeup-v1.md) 与[正式契约](../contracts/agent_daily_schedule_v1.md)继续完成真实多槽位部署和渠道闭环：核对宿主运行版本、停用同槽位 Hermes cron、原生验证双签名，再读回两份归档与一条周一合并触达；UI 开关、订阅成功或 HTTP 2xx 均不能替代完成证据。 |
| 后续工程 PR：物理 DDL 与契约差异 | `member_webhooks.created_at` 物理 DDL 仍为可空 `TEXT`，另由工程 PR 修订 schema。本轮已按 ADR 0009/0010 对齐 P5 静态白名单与可选量值目录核对，并补齐 `family.agent_schedule.write` / `agent.schedule.queued` / `agent.schedule.archived` 的成员隔离、固定低敏桌面投影；相关本地自动化回归通过，不改变既有现场验收边界。 |
| PR #63 真机启动与迁移观察 | 持续观察 `health-state.json → health-state.sqlite` 升级、冷启动、防 Watchdog 与锁屏恢复；本轮未连接实体 iPhone 复测，不能把源码修复与后端通过记作真机长期稳定。 |
| IOS-BG-SYNC-P1 真机现场验收 | 按 [0012](decisions/0012-ios-event-driven-background-sync-v1.md) 与 [设计方案 L1–L5](ios_background_auto_sync_design.md#82-真机高区分度实测phase-1-验收与-phase-2-决策依据)，使用 Personal Team 签名实体 iPhone 执行 3 晚过夜（晨间恢复与晚间活动/训练就绪）、锁屏唤醒与强杀后快捷自动化复活、前后台竞态零 `0xdead10cc`、全路径反注册正对照、以及旧版升级首启/覆盖重装实测；本地模拟器 460 项自动化回归见[核验记录](evidence/ios_bg_sync_p1_automation_2026_12_10.md)，不替代真机验收，亦据此实测裁决是否启动 Phase 2 `BGAppRefreshTask`。 |

状态不是批准记录；适用范围以[范围补充](decisions/0001-railway-post-p6-scope.md)、[双入口决策](decisions/0002-railway-dual-entry-monolith.md)、[密文中转决定](decisions/0005-railway-ciphertext-relay-mac.md)、[个人自用精简路线](decisions/0007-personal-daily-v1-scope.md)、[家庭单库与 Personal Agent](decisions/0009-family-single-db-and-personal-agent-v1.md)、[iOS 事件驱动后台自动同步](decisions/0012-ios-event-driven-background-sync-v1.md)和用户最新指令为准。
