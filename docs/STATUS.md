# 当前项目状态

更新于 2026-11-10。PR #26 已合入 main，本轮从 `main@515fef6` 新建 `codex/rm5-execution-kit`，提交 PR #27。用户已确认按 [RM5 计划](deployment/relay_remote_synthetic_plan.md)执行：独立项目、1 relay＋1 新卷＋临时 probe，最多 6 小时、$1 增量预算、结束回收。受控初始化/探针见[执行包记录](evidence/rm5_execution_kit.md)，本机就绪后[原生会话与重开恢复](evidence/rm5_native_preflight.md)已通过；最新审查的[连续批次 worker 修复](evidence/rm5_worker_drain.md)已通过 19 项工具测试；双批次原生补测再次遇到 Keychain -25308，等待实际可用后完成补测与复审，尚未创建或部署 Railway 资源。iPhone 首次解锁前及 R18 Mac 睡眠继续暂缓，RM3/RM4 保留 PARTIAL。真机历史记录见[首轮保护](evidence/rm4_iphone.md)、[前后台与重开](evidence/rm4_iphone_lifecycle_review_fix.md)、[重启恢复及清理](evidence/rm4_iphone_reboot.md)。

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
| RM3 | ACCEPTED | IN_PROGRESS | PARTIAL | [主要功能交付](evidence/rm3_delivery.md)、[原生验收](evidence/rm3_native_resume.md)；真实 Keychain、沙箱隔离、A2 和独立 worker 通过，R18 整机睡眠按 2026-11-09 用户指令放到主要功能之后，[PR #21](https://github.com/shuanzi/OpenHealthAgent/pull/21) 已审查合并，已推进 RM4；[旧 PARTIAL](evidence/rm3_processor.md)保留历史 |
| RM4 | ACCEPTED | IN_PROGRESS | PARTIAL | [手机与本地合成交付](evidence/rm4_phone.md)；主要协议/分页/恢复、Swift→relay→原生 Mac/worker 通过；[当前真机验收](evidence/rm4_iphone.md)：原生 Keychain、Complete Protection 文件、A1/A2、实际 iPhone 锁定/解锁及真机回归/UI 通过；[真实队列前后台与重开](evidence/rm4_iphone_lifecycle_review_fix.md)、[重启后批次/身份保留与重试恢复](evidence/rm4_iphone_reboot.md)已通过，本轮合成数据已清理；首次解锁前原生 API 行为未观测，不把开发连接不可用、属性或内存协议 peer 当作保护/全链路证据 |
| RM5 | ACCEPTED | IN_PROGRESS | PARTIAL | 已授权执行；[本地执行包](evidence/rm5_execution_kit.md)及[原生预检](evidence/rm5_native_preflight.md)通过，[worker 补测](evidence/rm5_worker_drain.md)仍受 Keychain -25308 阻塞，完成后复审并冻结部署基线；[远端计划](deployment/relay_remote_synthetic_plan.md)的 M01–M11 均未远端运行 |
| RW0 | ACCEPTED | DONE | PASS | [基线与合同验收](evidence/rw0_railway_baseline.md) |
| RW1 | ACCEPTED | DONE | PASS | [本地验证记录](deployment/railway_core_validation.md) |
| RW2 | ACCEPTED | DONE | PASS | [远端合成验收记录](deployment/railway_synthetic_acceptance.md)；T25 超时后的名额保留与释放已在远端核实 |
| RW3 | ACCEPTED | DONE | PASS | [私网持久投递验收](evidence/rw3_persistent_delivery.md)；首个普通接收器和 OpenClaw 通过本地合成验证，Railway 远端基线仍为 RW2 |
| RW4 | SUPERSEDED_IN_SCOPE | IN_PROGRESS | PARTIAL | [本地合成验收](evidence/rw4_local_security.md)、[断开后重连修复](evidence/rw4_pairing_reconnect.md)、[测试入口与撤销审计修复](evidence/rw4_test_audit_fixes.md)、[镜像与远端准备](evidence/rw4_remote_preparation.md)、[Trial 例外本地准备](evidence/rw4_trial_preparation.md)；远端 sealed/重部署/平台删除与当前签名 iPhone 未验收，整包尚未完成；部署目标由 [0005](decisions/0005-railway-ciphertext-relay-mac.md)部分替代，原远端工作暂停 |
| IOS-UI | ACCEPTED | DONE | PASS | [Minna Bank 核心页与合成验证](evidence/ios_minna_swiftui.md)；同步、数据、设置及首次设置/异常流程，小屏和最大字体验证通过；不替代签名 iPhone 验收 |
| RW5 | PROPOSED | NOT_STARTED | NOT_RUN | [云模型](../mvp_task_package/post_p6/railway/RW5_cloud_model.md)；用途、Provider、费用和控制待确认 |
| RW6 | PROPOSED | NOT_STARTED | NOT_RUN | [个人数据验收](../mvp_task_package/post_p6/railway/RW6_personal_data_acceptance.md)；需明确数据授权 |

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
| 密文中转后续实现 | RM1、RM2 已通过验收并合并；RM3/RM4 主功能与真机记录已合并，合成数据已清理。首次解锁前与 Mac 睡眠继续暂缓；两包保留 PARTIAL。已确认[新远端计划](deployment/relay_remote_synthetic_plan.md)；此前原生主链路已通过；最新连续双批次补测需恢复 Keychain 后完成，随后复审进入远端 |
| 当前签名 iPhone 与云端接入 | RW6：旧直连保持本地地址策略，新 relay 仅允许合成采集与钉住 HTTPS origin；真实数据、地域、同意和当前构建仍需独立验收 |
| RW3 之后的范围 | RW4 已完成本地实现并记录验证范围。RW3 远端部署、其他接收端、RW5 模型和 RW6 真实数据尚未开始，不把本地验收当作远端部署结果 |
| 模型与云版本发布 | RW5 及后续发布合同分别确认，沿用最小权限与风险输出拒绝 |

状态不是批准记录；适用范围以[范围补充](decisions/0001-railway-post-p6-scope.md)、[双入口决策](decisions/0002-railway-dual-entry-monolith.md)、[密文中转决定](decisions/0005-railway-ciphertext-relay-mac.md)和用户最新指令为准。
