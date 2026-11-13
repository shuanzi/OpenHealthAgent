# 当前项目状态

更新于 2026-11-13。[PR #37](https://github.com/shuanzi/OpenHealthAgent/pull/37) 已交付本地待上传和逐条审计取证入口。[PR #38](https://github.com/shuanzi/OpenHealthAgent/pull/38) 已合入 `main@8583614`，包 A 通过聚焦验证。[审查处置计划](relay_mac_review_plan.md)中的包 B 已通过本地租约释放和提交前回滚测试。2026-11-12 的独立 **6 小时／$1** RM5 合成窗口已结束，relay 固定审核 `3ddd6e7`。实体 iPhone 正常 HTTPS 采集、A1 留存、Mac SQLCipher 入库、有效 A2 释放与独立确定性 worker **C01–C05 功能行为已通过**，全程零模型调用。详见[真机 HTTPS 结果与清理](evidence/rm5_iphone_https_normal.md)。原 RW2 未修改。

11 月 12 日远端窗口是 2 个批次、1 条合成事实；手机 A1 后保留 2 批，A2 后归零，之后独立 worker 完成 2 个任务。完整核心仍 PARTIAL：C06 的真实非零“待上传”瞬态未捕获，A1/A2 界面与后台一致性已通过；逐条入库审计行没有单独导出。手机尚无“查看处理结果”，后台完成不等于用户可查看分析。原始 XCTest 因清理后页面跳转的断言退出 65，容器后验为空；测试断言已修复并通过本地 UI 回归，未冒称真机整条入口 PASS。

11 月 12 日远端窗口受控新卷初始化、固定 SHA、非 root、两侧 HMAC/即时防重放及路由门禁检查通过。G03 时序有偏差：私网探针前公网预检监听已存在，但两侧门禁均先于真实手机上传；不能声明完全遵循“私网后公开”的流程。两侧探针尚缺已存在信封的跨归属访问证据。sealed 同时可用于 builds/deployments，完整镜像层及正式构建隔离目标仍待验收。

11 月 12 日远端窗口的手机 scope、Mac 仓库和五项 Keychain 已清除，临时 SSH/GitHub 访问已撤销并回读。Railway 业务部署 REMOVED、项目软删除，物理卷回收与最终账单待平台完成；约 70 分钟的窗口已记录用量约 $0.0005，非最终费用。暂不新建资源或恢复部署。D01–D10 异常与恢复继续“用户要求后置”，首次解锁前继续暂缓；RM3/RM4/RM5 整包保持 PARTIAL。

本次已增加真实 Outbox 采集后刷新、仅 Debug 独立合成 App 的有界上传观察点、只读手机快照，以及 `commit_id` 关联的同事务审计和 SQLCipher 只读快照。48 项 Python/21 子用例、6 项模拟器测试及 Release 编译检查通过。10:22 首次原生复跑返回 `-25308`，原失败记录保留；用户确认登录后，11:13 的[原生正常闭环与逐条审计续报](evidence/rm5_queued_audit_native.md)已 PASS：1 批/1 fact/1 条关联审计，有效 A2 后释放，再由独立 worker 完成，清理通过。入口自动检查见[前次记录](evidence/rm5_queued_audit_local.md)。这些结果不回填上轮缺失的真机截图/审计，不修改原 exit65。

PR #37 独立审查发现并修复了取证测试的导入路径，使既有 RM3 专项入口可独立运行。修复后 71 项可收集、新取证文件 9 项及原聚焦 48 项/21 子项通过，见[专项入口修复记录](evidence/rm5_queued_audit_review.md)。该补丁不改变业务源码或真机验收结论。

历史[本地原生正常闭环](evidence/rm_core_native_pass.md)、[原生入口本地预演](evidence/rm5_iphone_native_entry.md)及[手动输入修复](evidence/rm5_iphone_manual_entry.md)保留原范围。更早的[卷门禁阻断](evidence/rm5_railway_volume_gate.md)、[本地初始化修复](evidence/rm5_bootstrap_local.md)和[旧项目删除续报](evidence/rm5_project_deletion.md)不改写；本轮远端结果另记，不回填历史通过。

用户已确认 RW4 的 sealed variable、健康正文仅存加密仓库、无在线换钥/恢复三个取舍，并授权本地合成实现。合同、加密合成 profile、持久撤销/防重放、派生文件保护、受控删除与 iOS 清理交互已实现，验证结果见[本地验收记录](evidence/rw4_local_security.md)。测试入口与撤销审计的后续修复已合并 [PR #16](https://github.com/shuanzi/OpenHealthAgent/pull/16)，见[修复验收](evidence/rw4_test_audit_fixes.md)。

2026-11-08 已实时核实 PR #18 合并，本地 main 快进至 ec0355b；本任务在 codex/rm1-crypto-foundation 开始 RM1。用户已授权连续完成 RM1–RM4 的本地合成实现、按阶段提交 PR、修复审查问题并在审查通过后合并，再继续下一阶段。该轮仅限本地合成数据、零模型调用；当时暂停 Railway。2026-11-10 的 RM5 授权仅覆盖上述独立合成窗口。其他 worktree 的 iOS 工作保持独立。

RM1 已交付 Swift/Python 密码基础库、固定向量、原生 Darwin SQLCipher 与 Keychain 适配器。用户完成本机签名授权后，当前源码的完整 gate 返回 0 / PASS：8 项 Swift、57 项 Python、七项签名原生 Keychain 检查及 SQLCipher 验证通过，R01–R04 完成。锁定/权限拒绝使用明确标注的 OSStatus 注入；不把图形锁屏当作 Keychain 不可用保证，也不以注入冒充实际 keybag 锁定。两位只读审查者的可执行发现已修复并复审关闭。[最终验收](evidence/rm1_acceptance.md)为本包完成证据；[签名与实验续报](evidence/rm1_native_keychain.md)、[最初 PARTIAL 记录](evidence/rm1_foundation.md)保留历史范围。[PR #19](https://github.com/shuanzi/OpenHealthAgent/pull/19)已合并；当前准备 RM5。实现和验收按 [RM 工作包](../mvp_task_package/post_p6/relay_mac/README.md)，已批准协议见[中转合同](../contracts/post_p6_ciphertext_relay.md)。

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
| RM3 | ACCEPTED | IN_PROGRESS | PARTIAL | [本地原生闭环](evidence/rm_core_native_pass.md)与[本轮真机远端关联](evidence/rm5_iphone_https_normal.md)的取件、SQLCipher、A2 和独立 worker 功能通过；逐条审计及独立只读 CLI 已在[本轮原生正常闭环](evidence/rm5_queued_audit_native.md)通过，远端逐条关联仍待补证。异常与恢复含 R18 睡眠按用户要求后置，完整包条件未全部满足 |
| RM4 | ACCEPTED | IN_PROGRESS | PARTIAL | [本地协议](evidence/rm4_phone.md)、[真机保护](evidence/rm4_iphone.md)、[生命周期](evidence/rm4_iphone_lifecycle_review_fix.md)与[重启](evidence/rm4_iphone_reboot.md)历史保留。[实体 HTTPS](evidence/rm5_iphone_https_normal.md)的 C01–C05 功能通过，A1/A2 UI 通过，C06 真机待上传瞬态仍缺证据，观察入口已[本地验证](evidence/rm5_queued_audit_local.md)；首次解锁前与业务恢复后置，手机无结果查看入口 |
| RM5 | ACCEPTED | IN_PROGRESS | PARTIAL | [实体 iPhone 正常 HTTPS 与清理](evidence/rm5_iphone_https_normal.md)：2 批/1 fact、有效 A2 后释放、独立 worker 完成 2 任务；C06 部分待验，XCTest 原始 exit65 保留，清理断言本地修复通过。窗口已结束、临时授权撤销，项目软删除；最终回收/账单、构建隔离及后置恢复未完成 |
| RM-REVIEW-A | ACCEPTED | DONE | PASS | [领取审计、RM2 验收门禁与脱敏聚焦验证](evidence/relay_mac_review_a.md)，完整容器和恢复验收未重跑 |
| RM-REVIEW-B | ACCEPTED | DONE | PASS | [租约释放及回滚聚焦验证](evidence/relay_mac_review_b.md)，D01–D10 整体恢复验收继续后置 |
| RM-REVIEW-C | ACCEPTED | DONE | PASS | [归属门禁、回执约束与构建归因的本地验证](evidence/relay_mac_review_c.md)，实际私网、HTTPS 和真机证据仍待补 |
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
| 核心业务功能 | 实体 iPhone C01–C05 功能通过，A1/A2 UI 与后台一致；非零待上传真机瞬态和逐条入库审计取证未补齐；[本地入口检查](evidence/rm5_queued_audit_local.md)和[原生闭环/审计 CLI](evidence/rm5_queued_audit_native.md)通过，实体完整核心 PARTIAL。手机尚不能查看处理结果 |
| 安全门禁 | 11 月 12 日远端窗口的签名、Keychain、SQLCipher、固定 SHA/UID、HMAC/即时重放/路由检查通过；私网探针前已公开预检监听，记录 G03 时序偏差。[本地包 C](evidence/relay_mac_review_c.md)已验证三归属探针及构建归因入口，两侧远端归属取证仍待执行。构建隔离与完整镜像层证据未满足，不外推到真实数据 |
| 后置的异常与恢复 | D01–D10 统一用户要求后置；已通过历史不重跑，未执行仍 NOT_RUN，不阻塞正常功能独立结论；iPhone 首次解锁前继续暂缓 |
| 运维与清理 | 11 月 12 日历史回读：端侧合成 scope/五项 Mac key、临时 SSH 与 GitHub 授权已清理；云部署 REMOVED、项目软删除，物理卷回收/最终账单待平台。约 $0.0005 为已记录用量，原 RW2 2/2 在线；不恢复新窗口 |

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
| 密文中转后续实现 | 先推进[核心清单 C01–C07](deployment/relay_core_acceptance.md)，仅在核心/安全/运维类别继续工作；D01–D10 全部用户要求后置，首次解锁前暂缓；RM3/RM4/RM5 完整包保持 PARTIAL |
| 实体 iPhone 正常 HTTPS 核心验收 | 已有正常数据链通过；下一次按固定审核 SHA 补 G03 私网与公网、C06 待上传瞬态、逐条入库审计和 XCTest 正常退出。构建归因入口已通过本地模拟器离线预演。刷新签名、设备、Mac Keychain 及配额预检后，取得新窗口确认再补真实证据；异常与恢复及结果查看功能继续后置 |
| RW3 之后的范围 | RW4 已完成本地实现并记录验证范围。RW3 远端部署、其他接收端、RW5 模型和 RW6 真实数据尚未开始，不把本地验收当作远端部署结果 |
| 模型与云版本发布 | RW5 及后续发布合同分别确认，沿用最小权限与风险输出拒绝 |

状态不是批准记录；适用范围以[范围补充](decisions/0001-railway-post-p6-scope.md)、[双入口决策](decisions/0002-railway-dual-entry-monolith.md)、[密文中转决定](decisions/0005-railway-ciphertext-relay-mac.md)和用户最新指令为准。
