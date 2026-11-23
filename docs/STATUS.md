# 当前项目状态

更新于 2026-11-23。**手机查看处理结果的实体 iPhone Railway HTTPS 正常闭环已通过。** 固定 `ff86caf` 完成两批待上传、A1 留存、有效 A2 释放、SQLCipher、独立 worker 和结果回程。真机通过有线 USB 密文导入一次性凭据。首份为 1234 步、睡眠暂无数据，第二份为 1234 步、睡眠 1 小时，在 Mac owner 与 worker 停止后首次取回。实际双入口及控制撤销通过，端侧清理已读回。11 月 17 日读回项目进入删除流程，GitHub App 已卸载。部署在 6 小时内停止，项目删除和 App 卸载均超窗。卷实例删除、物理回收和最终账单仍待核实。全程合成数据、零模型调用。整包保持 `PARTIAL`，异常与恢复继续后置。[远端验收](evidence/phone_results_railway_window.md)。[2026-11-23 只读复核](evidence/phone_results_railway_followup_2026_11_23.md)仅见原 RW2 活动项目与已删项目用量条目，卷实例删除、物理回收和最终账单继续 `NOT_VERIFIED`，待 11 月 24 日周期结束后核对账单。实体零值采用方案 B，随后续真机业务任务合并补验，当前仍为 `NOT_RUN`。

2026-11-14 的[实体局域网验收](evidence/phone_results_lan_normal.md)及此前的[本地准备](evidence/phone_results_railway_preparation.md)保留原范围。执行步骤见 [Railway 远端计划](deployment/relay_phone_results_remote_plan.md)。

此前 [RM5 远端独立合成窗口](evidence/rm5_final_remote_window.md)固定审核 `0a0402e`，**实体 iPhone HTTPS 正常闭环 C01–C06 通过**。真机待上传 2 批、A1 留存 2 批、有效 A2 后归零，三阶段截图与 Outbox 读回一致。Mac SQLCipher 提交 2 批、2 条合成事实，逐条关联入库审计与回执。手机 A2 后，独立 worker 完成 2 个确定性任务。完整原生 XCTest 退出 0，全程零模型调用。该窗口未覆盖手机查看处理结果，RM3/RM4/RM5 整包保持 PARTIAL。

该远端窗口已完成私网后开放 HTTPS 的 G03 时序、同运行实例三组归属及撤销后隔离。23:16:54.923 项目软删除，临时 GitHub 安装、同应用的用户授权和 SSH 公钥均已撤销。该远端项目已记录用量约 $0.001212，卷底层物理回收和最终账单待平台确认。原 RW2 两服务和卷与开窗前相同。该远端窗口已关闭。D01–D10 异常与恢复、iPhone 首次解锁前和 Mac 睡眠继续后置。

[PR #37](https://github.com/shuanzi/OpenHealthAgent/pull/37) 交付本地待上传和逐条审计取证入口。[审查处置计划](relay_mac_review_plan.md)中的包 A、B、C 已分别通过本地聚焦验证并合并。2026-11-12 的独立 **6 小时／$1** RM5 合成窗口固定审核 `3ddd6e7`，原 C01–C05 结果和取证限制见[真机 HTTPS 结果与清理](evidence/rm5_iphone_https_normal.md)。

11 月 12 日远端窗口是 2 个批次、1 条合成事实。原报告的完整核心为 PARTIAL：A1/A2 界面与后台一致性通过，C06 的非零待上传瞬态和逐条入库审计未取证，XCTest 因清理后的页面跳转断言退出 65。上述历史结论保留。后续独立远端窗口从新会话取得缺失证据。

11 月 12 日远端窗口受控新卷初始化、固定 SHA、非 root、两侧 HMAC/即时防重放及路由门禁检查通过。G03 时序有偏差：私网探针前公网预检监听已存在，但两侧门禁均先于真实手机上传；不能声明完全遵循“私网后公开”的流程。两侧探针尚缺已存在信封的跨归属访问证据。sealed 同时可用于 builds/deployments，完整镜像层及正式构建隔离目标仍待验收。

11 月 12 日远端窗口的手机 scope、Mac 仓库和五项 Keychain 已清除，临时 SSH/GitHub 访问已撤销并回读。Railway 业务部署 REMOVED、项目软删除，物理卷回收与最终账单待平台完成。约 70 分钟的窗口已记录用量约 $0.0005。

本地取证入口提供采集后 Outbox 刷新、仅 Debug 独立合成 App 的有界上传观察点、只读手机快照，以及 `commit_id` 关联的同事务审计和 SQLCipher 只读快照。48 项 Python/21 子用例、6 项模拟器测试及 Release 编译检查通过。10:22 首次原生复跑返回 `-25308`。用户确认登录后，11:13 的[原生正常闭环与逐条审计续报](evidence/rm5_queued_audit_native.md)通过。入口自动检查见[本地记录](evidence/rm5_queued_audit_local.md)。

PR #37 独立审查发现并修复了取证测试的导入路径，使既有 RM3 专项入口可独立运行。修复后 71 项可收集、新取证文件 9 项及原聚焦 48 项/21 子项通过，见[专项入口修复记录](evidence/rm5_queued_audit_review.md)。该补丁不改变业务源码或真机验收结论。

历史[本地原生正常闭环](evidence/rm_core_native_pass.md)、[原生入口本地预演](evidence/rm5_iphone_native_entry.md)及[手动输入修复](evidence/rm5_iphone_manual_entry.md)保留原范围。更早的[卷门禁阻断](evidence/rm5_railway_volume_gate.md)、[本地初始化修复](evidence/rm5_bootstrap_local.md)和[旧项目删除续报](evidence/rm5_project_deletion.md)不改写；本轮远端结果另记，不回填历史通过。

用户已确认 RW4 的 sealed variable、健康正文仅存加密仓库、无在线换钥/恢复三个取舍，并授权本地合成实现。合同、加密合成 profile、持久撤销/防重放、派生文件保护、受控删除与 iOS 清理交互已实现，验证结果见[本地验收记录](evidence/rw4_local_security.md)。测试入口与撤销审计的后续修复已合并 [PR #16](https://github.com/shuanzi/OpenHealthAgent/pull/16)，见[修复验收](evidence/rw4_test_audit_fixes.md)。

2026-11-08 已实时核实 PR #18 合并，本地 main 快进至 ec0355b；本任务在 codex/rm1-crypto-foundation 开始 RM1。用户已授权连续完成 RM1–RM4 的本地合成实现、按阶段提交 PR、修复审查问题并在审查通过后合并，再继续下一阶段。该轮仅限本地合成数据、零模型调用；当时暂停 Railway。2026-11-10 的 RM5 授权仅覆盖上述独立合成窗口。其他 worktree 的 iOS 工作保持独立。

RM1 已交付 Swift/Python 密码基础库、固定向量、原生 Darwin SQLCipher 与 Keychain 适配器。用户完成本机签名授权后，当前源码的完整 gate 返回 0 / PASS：8 项 Swift、57 项 Python、七项签名原生 Keychain 检查及 SQLCipher 验证通过，R01–R04 完成。锁定/权限拒绝使用明确标注的 OSStatus 注入；不把图形锁屏当作 Keychain 不可用保证，也不以注入冒充实际 keybag 锁定。两位只读审查者的可执行发现已修复并复审关闭。[最终验收](evidence/rm1_acceptance.md)为本包完成证据；[签名与实验续报](evidence/rm1_native_keychain.md)、[最初 PARTIAL 记录](evidence/rm1_foundation.md)保留历史范围。[PR #19](https://github.com/shuanzi/OpenHealthAgent/pull/19)已合并。实现和验收按 [RM 工作包](../mvp_task_package/post_p6/relay_mac/README.md)，已批准协议见[中转合同](../contracts/post_p6_ciphertext_relay.md)。

前轮 Trial 私有源码构建例外、默认 runtime、哨兵扫描和受控新卷初始化的本地结果见[原验收](evidence/rw4_trial_preparation.md)。[旧四服务两卷执行准备](deployment/rw4_remote_readiness.md)暂停执行，不能直接套用到新路线；其配额和预算是历史快照。正式私有固定 digest 与无密钥构建目标不变，旧 RW4 远端、真机及构建隔离未满足项不因改用中转而标为通过。

RW0 已完成平台核实。RW1 已通过本地合成验收。RW2 已跑通签名上传、确定性报告和 ack。T25 已通过公网慢请求头与业务超时两项检查。4 个后台任务跨过 30 秒响应期限后继续占用名额，结束后释放。远端已恢复常规运行，全程零模型调用。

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
| RW2 | ACCEPTED | DONE | PASS | [远端合成验收记录](deployment/railway_synthetic_acceptance.md)；T25 超时后的名额保留与释放已在远端核实 |
| RW3 | ACCEPTED | DONE | PASS | [私网持久投递验收](evidence/rw3_persistent_delivery.md)；首个普通接收器和 OpenClaw 通过本地合成验证，Railway 远端基线仍为 RW2 |
| RW4 | SUPERSEDED_IN_SCOPE | IN_PROGRESS | PARTIAL | [本地合成验收](evidence/rw4_local_security.md)、[断开后重连修复](evidence/rw4_pairing_reconnect.md)、[测试入口与撤销审计修复](evidence/rw4_test_audit_fixes.md)、[镜像与远端准备](evidence/rw4_remote_preparation.md)、[Trial 例外本地准备](evidence/rw4_trial_preparation.md)；远端 sealed/重部署/平台删除与当前签名 iPhone 未验收，整包尚未完成；部署目标由 [0005](decisions/0005-railway-ciphertext-relay-mac.md)部分替代，原远端工作暂停 |
| IOS-UI | ACCEPTED | DONE | PASS | [Minna Bank 核心页与合成验证](evidence/ios_minna_swiftui.md)；同步、数据、设置及首次设置/异常流程，小屏和最大字体验证通过；不替代签名 iPhone 验收 |
| RW5 | PROPOSED | NOT_STARTED | NOT_RUN | [云模型](../mvp_task_package/post_p6/railway/RW5_cloud_model.md)；用途、Provider、费用和控制待确认 |
| RW6 | PROPOSED | NOT_STARTED | NOT_RUN | [个人数据验收](../mvp_task_package/post_p6/railway/RW6_personal_data_acceptance.md)；需明确数据授权 |

## 当前四类验收结论

| 类别 | 当前结论与下一步 |
| --- | --- |
| 核心业务功能 | [实体 iPhone C01–C06 PASS](evidence/rm5_final_remote_window.md#核心业务功能)。同两批待上传/A1/A2 界面及 Outbox 一致，Mac 逐条入库审计、独立 worker 和完整 XCTest 均通过。C07 的[真机局域网结果查看](evidence/phone_results_lan_normal.md#核心业务功能)通过，两批实际结果与 Mac 记录一致，第二份在 Mac 处理进程停止后首次取回。[Railway 真机 C07](evidence/phone_results_railway_window.md#核心业务功能)通过，两批 UI、Outbox、持久 A2 与结果对应。按[2026-11-23 方案 B 决策](evidence/phone_results_railway_followup_2026_11_23.md)，实体零值仍为 NOT_RUN，随后续真机业务任务合并补验；保留既有分层证据，模拟器 UI 的零睡眠与步数缺失尚未实测，零睡眠当前格式为 `0 小时` |
| 安全门禁 | [此前远端 G01–G05](evidence/rm5_final_remote_window.md#安全门禁)覆盖原生身份、SQLCipher、固定 SHA 和 UID、私网先于公开、两侧归属/HMAC/即时防重放、A2 和可见日志。[Railway 结果双入口](evidence/phone_results_railway_window.md#安全门禁)的私网先验、公网、三控制撤销与单手机切换通过。正式私有镜像、完整镜像层与无密钥构建证据仍待验收 |
| 后置的异常与恢复 | D01–D10 统一用户要求后置；已通过历史不重跑，未执行仍 NOT_RUN，不阻塞正常功能独立结论；iPhone 首次解锁前继续暂缓 |
| 运维与清理 | [本轮 Railway 结果窗口](evidence/phone_results_railway_window.md#运维与清理)已回读手机清空、Mac 六项 Keychain、临时数据与控制凭据清理，云部署在 6 小时内停止，临时 SSH 与 GitHub 用户授权已撤销。11 月 17 日读回项目进入删除流程，项目删除和 App 卸载均超窗，App 卸载晚于截止 29 小时 18 分钟。原 RW2 当时复核一致，卷实例当时仍为 READY，删除、物理回收和最终账单待核实。[2026-11-23 只读复核](evidence/phone_results_railway_followup_2026_11_23.md)见已删项目条目标注 11 月 19 日、费用 $0.0010，仅能推定关联；未取得当前卷实例状态与擦除证明，卷实例删除、物理回收和最终账单继续 NOT_VERIFIED，待 11 月 24 日周期结束后核对账单，超窗与运维 PARTIAL 不变。此前[局域网清理](evidence/phone_results_lan_normal.md#运维与清理)与[旧 RM5 窗口清理](evidence/rm5_final_remote_window.md#运维费用与清理)保留原范围。 |

## 已有基线与证据限制

- P0、P4、P5、P6 有明确历史结果；P1–P3 有实现、清单及 Git 记录，但独立历史运行证据不足，不能仅据描述回填为完整通过。详见[阶段历史索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)和[D0 核对记录](evidence/d0_inventory.md)。本次文档检查不替代全量业务回归。
- 本地 Private Beta 与 public release 继续引用 [P6 发布门槛的 NOT READY 结论](p6_release_gate_checklist.md)。P5 历史真机通过不代表当前签名构建通过，P6 自动化通过不代表发布通过。
- MC0/MC1 的历史验收见 D0 记录。RW0 重新盘点该 worktree，选择性复用构建输入；本地合成测试使用新构建的镜像。
- Railway 账号和平台只读核对见[平台基线](deployment/railway_baseline.md)。本地容器、远端平台及 iOS 真机的结果分别记录。

## 待处理事项

| 事项 | 下一步与归属 |
| --- | --- |
| P1–P3 历史证据不足 | 保留待核实；需要新的验收结论时运行适用检查并记录新证据，不伪造历史日期 |
| 生产数据保护与删除 | RW4：本地实现与合成证据见[验收记录](evidence/rw4_local_security.md)；后续远端和真实设备条件独立核实 |
| 原 RW4 远端准备 | 保留本地实现与历史验收，不继续四服务两卷执行；旧包未完成项仍待验收，新路线按 [RM 工作包](../mvp_task_package/post_p6/relay_mac/README.md)另行推进 |
| 密文中转剩余验收 | D01–D10 继续按用户要求后置，首次解锁前暂缓。RM3/RM4/RM5 完整包保持 PARTIAL，C07 局域网和 Railway 正常业务均通过；实体实际零值显示按[2026-11-23 方案 B 决策](evidence/phone_results_railway_followup_2026_11_23.md)随后续真机业务任务合并补验，当前 NOT_RUN，后置专项仍待验收 |
| 手机结果窗口平台回收与账单 | [2026-11-23 只读复核](evidence/phone_results_railway_followup_2026_11_23.md)未证实卷实例删除、底层物理回收与最终账单，均保持 NOT_VERIFIED；待 11 月 24 日计费周期结束后核对最终账单，不以已删项目条目或 Current Bill $0.00 认定完成，运维清理超窗及 PARTIAL 不变 |
| RM5 平台回收与后续窗口 | 卷底层物理回收与最终账单待平台确认。已通过的[实体核心与安全门禁](evidence/rm5_final_remote_window.md)保留。若后续需要新窗口，按[当前预检步骤](deployment/relay_core_acceptance.md)先验证签名、真实设备 XCTest 启动、Mac Keychain 和实时配额，再按相应授权创建资源 |
| RW3 之后的范围 | RW4 已完成本地实现并记录验证范围。RW3 远端部署、其他接收端、RW5 模型和 RW6 真实数据尚未开始，不把本地验收当作远端部署结果 |
| 模型与云版本发布 | RW5 及后续发布合同分别确认，沿用最小权限与风险输出拒绝 |

状态不是批准记录；适用范围以[范围补充](decisions/0001-railway-post-p6-scope.md)、[双入口决策](decisions/0002-railway-dual-entry-monolith.md)、[密文中转决定](decisions/0005-railway-ciphertext-relay-mac.md)和用户最新指令为准。
