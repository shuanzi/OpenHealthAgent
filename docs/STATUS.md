# 当前项目状态

更新于 2026-11-12。[PR #34](https://github.com/shuanzi/OpenHealthAgent/pull/34) 已审查合入 `main@3ddd6e7`。按[核心业务优先计划](deployment/relay_core_acceptance.md)先验正常业务，实体 iPhone HTTPS 为必测核心项。业务异常与恢复统一“用户要求后置”，首次解锁前继续暂缓。上一轮 Railway 窗口因卷门禁阻断已结束。用户已确认恢复独立 **6 小时／$1** 合成窗口：先提交审查当前入口，审查通过后合并固定 SHA；再完成平台与设备预检，创建资源时才开始计时。仅正常合成闭环、零模型调用，结束或无法继续时清理本轮资源并撤销临时单仓库授权。原 RW2 不动。

本地原生正常闭环已通过，包括 A1 保留、SQLCipher 入库、有效 A2 释放及独立 worker 处理，见[本地验收](evidence/rm_core_native_pass.md)。独立合成 App 已在实体 iPhone 上运行，Xcode 原生测试完成配对指纹核对和公开身份生成；上传未激活，实体 HTTPS 闭环仍未运行。完整核心验收保持 PARTIAL，手机“查看处理结果”仍是功能缺口。

上一轮 Railway 连接器拒绝提交暂存部署；控制台提交后实际构建了不同 SHA，已取消。显式指定审核 SHA 的只读探针确认新卷有 ext4 预置目录，触发现有空卷检查。测试未放行。已清理端侧 scope、撤销 GitHub 临时安装，独立项目已进入删除流程；卷最终回收与最终账单待核实。详见[本轮门禁记录](evidence/rm5_railway_volume_gate.md)。旧项目[删除续报](evidence/rm5_project_deletion.md)保留。

本轮将应用队列移至 `/data/queue`，保留平台 `lost+found`。本地 Docker 初始化 21 种布局/条件、正常 HTTP A1/A2 与持久状态检查通过；只覆盖 relay 容器，不替代实体 iPhone、Mac SQLCipher 或 worker 的新一轮验收。详见[初始化修复验证](evidence/rm5_bootstrap_local.md)。初始化修复已随 PR #33 合并，本轮远端初始化已通过，业务全链路仍待完成，RM5 整包保持 PARTIAL。

本轮远端窗口已启动：固定 `3ddd6e7` 的初始化成功，正常业务进程 UID 10001，公网 HTTPS 与私网 8080 的 HMAC/即时重放/作用域门禁通过。真机原生配对已运行，但后台 runner 剪贴板不可用阻断了上传；现已改为用户直接输入 SecureField，公开无密命令控制提交。真机离线准备与 39 项相关规则校验通过，见[输入修复记录](evidence/rm5_iphone_manual_entry.md)。手机业务 A1/A2 尚未运行，不能报告完整核心通过；本轮资源与临时授权尚待窗口结束清理。

本轮已固化[原生 iPhone 验收入口](deployment/relay_iphone_native.md)。离线真实 App 配对预演、独立 iPhoneOS 签名产物检查及脚本判定校验通过，见[本地记录](evidence/rm5_iphone_native_entry.md)。手机 HTTPS、远端 A1/A2 与对应 Mac/worker 本轮均 NOT_RUN；远端执行和最终清理结果另记。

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
| RM3 | ACCEPTED | IN_PROGRESS | PARTIAL | [原生正常闭环复跑](evidence/rm_core_native_pass.md)通过，覆盖取件、SQLCipher、A2 与独立 worker。所有异常与恢复含 R18 睡眠按用户要求后置，完整包条件未全部满足 |
| RM4 | ACCEPTED | IN_PROGRESS | PARTIAL | [本地协议](evidence/rm4_phone.md)、[真机保护](evidence/rm4_iphone.md)、[生命周期](evidence/rm4_iphone_lifecycle_review_fix.md)与[重启](evidence/rm4_iphone_reboot.md)历史证据保留。[真机配对准备](evidence/rm5_railway_volume_gate.md)通过，实体 iPhone HTTPS 仍 NOT_RUN。首次解锁前和业务恢复后置，手机无结果查看入口 |
| RM5 | ACCEPTED | IN_PROGRESS | PARTIAL | [本地核心复跑](evidence/rm_core_native_pass.md)通过。[历史远端门禁](evidence/rm5_railway_volume_gate.md)阻断后，[初始化修复及容器正常链路](evidence/rm5_bootstrap_local.md)已通过本地验证。实体 C01 准备通过、C02–C06 NOT_RUN；已获准按审查与预检门禁恢复独立窗口；初始化及公网/私网门禁已通过，真机入口已修复并通过离线准备；业务和窗口清理待完成，恢复项按用户要求后置 |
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
| 核心业务功能 | 本地原生正常闭环 PASS，原生验收入口本地预演 PASS，真机历史配对准备保留。实体 iPhone＋HTTPS 未运行，整体核心 PARTIAL。手机尚不能查看处理结果 |
| 安全门禁 | 本地签名、Keychain、SQLCipher、HMAC 和即时重放的已有证据保留。G02 初始化修复已在本地通过；固定 SHA 的远端初始化、业务 UID 与公网/私网 HMAC 门禁已通过；真实手机业务仍待运行 |
| 后置的异常与恢复 | D01–D10 统一用户要求后置；已通过历史不重跑，未执行仍 NOT_RUN，不阻塞正常功能独立结论；iPhone 首次解锁前继续暂缓 |
| 运维与清理 | 上轮手机/Mac scope 已清除，GitHub 临时安装已撤销，项目进入删除流程；本轮公开输入真机预演 scope 已清理；已授权的新项目、卷及临时 GitHub/SSH 访问仍在验收窗口中，结束后仅清理本轮范围。旧卷回收及最终账单仍待核实，零模型调用，原 RW2 保持 |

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
| 实体 iPhone 正常 HTTPS 核心验收 | 原生入口及本地预演已通过；初始化修复 PR #33 已合并。待本轮入口变更审查并冻结 SHA，再刷新设备/签名、平台余量与权限并确认受限窗口。实际 origin 与双端登记在获准的新窗口生成，见[最小剩余条件](deployment/relay_core_acceptance.md#4-运维清理与最小剩余条件) |
| RW3 之后的范围 | RW4 已完成本地实现并记录验证范围。RW3 远端部署、其他接收端、RW5 模型和 RW6 真实数据尚未开始，不把本地验收当作远端部署结果 |
| 模型与云版本发布 | RW5 及后续发布合同分别确认，沿用最小权限与风险输出拒绝 |

状态不是批准记录；适用范围以[范围补充](decisions/0001-railway-post-p6-scope.md)、[双入口决策](decisions/0002-railway-dual-entry-monolith.md)、[密文中转决定](decisions/0005-railway-ciphertext-relay-mac.md)和用户最新指令为准。
