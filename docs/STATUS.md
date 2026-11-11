# 当前项目状态

更新于 2026-11-11。PR #30 已合入 `main@d67c413`，本轮在与远端 main 一致的干净基线上创建 `codex/rm-core-acceptance-priority`。当前按[核心业务优先计划](deployment/relay_core_acceptance.md)先回答正常业务能否使用：实体 iPhone HTTPS 为必测核心项，所有业务异常与恢复统一“用户要求后置”，历史结果保留且不重跑，首次解锁前继续暂缓。**暂不重新创建资源或部署 Railway**。

本轮新增核心专用执行入口与正常 UI 入口，不改产品逻辑。已有本地正常链路 PASS 证据继续有效；本轮模拟器合成源/正常同步三态通过，原生 Mac 两次复跑均在创建合成 key 时返回 -25308、未进入业务链路，清理均 PASS，不覆盖历史结果。实体 iPhone＋Railway HTTPS 未运行，当前完整核心验收为 PARTIAL。App 尚无“查看处理结果”或分析完成回传，明确作为功能缺口，本轮不扩展实现。详见[本轮记录](evidence/rm_core_priority.md)。

Railway 只读工具确认卡已由用户点击并完成查询，插件恢复“允许读取、写入前询问”；写入/部署/删除审批尚未实测，不能宣称全部恢复。本轮独立项目删除见[历史删除续报](evidence/rm5_project_deletion.md)，卷最终回收与最终账单仍待核实。本地旧 scope、GitHub 临时单仓库安装及暂存配置已按历史报告清理；新窗口须重新回读资源余量与权限，不复用旧密钥或授权窗口。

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
| RM3 | ACCEPTED | IN_PROGRESS | PARTIAL | [正常 Mac/worker 历史交付](evidence/rm3_delivery.md)与[原生证据](evidence/rm3_native_resume.md)保留；正常取件/SQLCipher/A2/worker 已交付。本轮复跑在 Keychain -25308 前置停止，见[新记录](evidence/rm_core_priority.md)。所有异常与恢复含 R18 睡眠统一用户要求后置；完整包条件未全部满足 |
| RM4 | ACCEPTED | IN_PROGRESS | PARTIAL | [本地协议](evidence/rm4_phone.md)、[真机保护](evidence/rm4_iphone.md)、[生命周期](evidence/rm4_iphone_lifecycle_review_fix.md)与[重启](evidence/rm4_iphone_reboot.md)历史结果不改写。本轮正常 UI/合成源通过；实体 iPhone 正常 HTTPS 为核心必测、仍 NOT_RUN。首次解锁前暂缓，所有业务恢复后置；无结果查看入口，见[新记录](evidence/rm_core_priority.md) |
| RM5 | ACCEPTED | BLOCKED | PARTIAL | [本地执行包](evidence/rm5_execution_kit.md)、[原生预检](evidence/rm5_native_preflight.md)、[连续批次](evidence/rm5_native_multibatch.md)历史结果保留；[旧部署审批阻断](evidence/rm5_approval_block.md)无 deployment。当前只读确认通道通过、写操作未实测；禁止重建/部署，核心远端 C01–C06 未跑，恢复项用户要求后置；[删除续报](evidence/rm5_project_deletion.md)的卷/账单待回读。新优先级与本地验证见[新记录](evidence/rm_core_priority.md) |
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
| 核心业务功能 | 本地正常协议/Mac/worker 历史 PASS 保留；本轮 2 项模拟器合成源/UI PASS，核心脚本局部检查通过；原生新复跑因 -25308 未完成，完整实体 iPhone＋HTTPS 为 NOT_RUN，故整体核心 PARTIAL。缺口：手机尚不能查看处理结果 |
| 安全门禁 | HMAC、防重放、端侧密钥隔离、SQLCipher、公私网边界和有效 A2 才释放不变。已有证据按范围引用；新环境仍需 G01–G05。Mac 原生密钥访问需恢复，不允许降级；完整安全/压力/长期专项不全部前置 |
| 后置的异常与恢复 | D01–D10 统一用户要求后置；已通过历史不重跑，未执行仍 NOT_RUN，不阻塞正常功能独立结论；iPhone 首次解锁前继续暂缓 |
| 运维与清理 | 本轮两次合成 scope 清理 PASS，无云端变更/模型调用；旧 RM5 卷最终回收及最终费用待新窗口前回读；部署/删除工具确认仍需实际核实，不用旧 RW2 试探 |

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
| 实体 iPhone 正常 HTTPS 核心验收 | 新合成 scope、独立签名 App、固定 origin、真实 enrollment 与双端绑定、有效 A2 后清理及 UI 对账为必测；不能以 CLI/内存 peer 替代。当前先准备，恢复 Railway 需用户确认；真实 HealthKit/RW6 仍未授权 |
| RW3 之后的范围 | RW4 已完成本地实现并记录验证范围。RW3 远端部署、其他接收端、RW5 模型和 RW6 真实数据尚未开始，不把本地验收当作远端部署结果 |
| 模型与云版本发布 | RW5 及后续发布合同分别确认，沿用最小权限与风险输出拒绝 |

状态不是批准记录；适用范围以[范围补充](decisions/0001-railway-post-p6-scope.md)、[双入口决策](decisions/0002-railway-dual-entry-monolith.md)、[密文中转决定](decisions/0005-railway-ciphertext-relay-mac.md)和用户最新指令为准。
