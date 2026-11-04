# P6 Release Gate Checklist

> 适用范围：原本地 MVP。历史报告与限制保留，不作为 Railway 部署或云端发布验收。当前停点见 [STATUS](STATUS.md)，托管差异见 [决策补充](decisions/0001-railway-post-p6-scope.md)。

## Internal Alpha build notes

当前代码具备隔离 dev/plaintext 技术预览入口、模拟 iOS 到实际 server/worker 的 E2E、只读本地诊断和删除 runbook。只能在受控开发机、未提交 secret 和受信任网络中验证。

2026-07-14 已完成既有已安装 HealthBridge 的真实 iPhone 链路 smoke：LAN healthz、配对、四批 ingest、worker offline recovery、context、insight、audit 与脱敏诊断均正常。由于当前 P6 commit 未重新签名安装，且已安装二进制没有对应当前 commit 的可验证 provenance，该证据不等于 current signed build 验证。

结论：**Internal Alpha 技术验证有条件 READY**；条件是接受明文仅限 dev/test、默认 loopback、current signed build 待办和删除 UX 限制。该结论不是 production ready。

## Private Beta readiness

结论：**NOT READY**。

- [ ] SQLCipher driver/生产加密本地库尚未实现；`sqlcipher` 配置当前会 fail closed，不能以 dev/plaintext 替代。
- [ ] current signed build 真机验证尚未完成：本机缺少 Development Team/签名 identity，当前 P6 commit 未重新签名安装。2026-07-14 使用既有已安装 HealthBridge 完成 LAN 配对、四批 ingest 与 worker offline recovery 的链路 smoke，但未重新执行网络断开/切换，不能替代此 gate。
- [ ] iOS 一键删除/Keychain 清理 UX 与删除验证尚未闭合。
- [ ] Privacy/App Review 草案尚未由发布负责人和法务复核。

## Public release gate

结论：**NOT READY — 禁止标记 public release**。

以下逐项映射 `mvp_task_package/checklists/RELEASE_GATE.md`。这里的“已验证”仅表示已有自动化或合同证据，不代表整个 public release gate 已通过；“待人工确认”和“NOT READY”均为公开发布阻断项。

| 公开发布红线 | 状态 | 当前证据或缺口 |
| --- | --- | --- |
| HealthKit 权限文案已确认 | 待人工确认 | P5 自动化和历史真机证据确认只读权限范围；2026-07-14 既有安装 App 的链路 smoke 未使用当前 P6 commit 的重新签名包，最终用户文案、签名包和 App Review 表述尚待发布负责人复核。 |
| 本地删除路径已确认 | **NOT READY** | server DB/WAL/SHM/Inbox 路径已记录，但 iOS 尚无一键 Keychain 清理 UX，删除验证未闭合。 |
| OpenClaw tool allowlist 已确认 | 已验证 | package allowlist、forbidden capability tests 与 P6 blocked audit 均通过。 |
| cloud mode 不在 MVP 内或默认关闭 | 已验证 | confirmed decisions、agent 配置和 P6 启动入口均不启用 cloud mode。 |
| 健康数据不进入外部 telemetry | 已验证 | 无 analytics/telemetry 依赖，日志、诊断和 E2E redaction 回归通过。 |
| insight 不做诊断、用药或紧急判断 | 已验证 | controlled Today Brief 与 forbidden capability tests 覆盖诊断、用药及紧急判断边界。 |
| raw data 不被推给 OpenClaw | 已验证 | OpenClaw 仅接收 allowlisted 轻事件并拉聚合 context；package/server tests 拒绝 raw event 字段。 |
| 日志与报告不泄露过多敏感数据 | 待人工确认 | 自动化已覆盖日志脱敏、受控报告和 P6 输出；本报告与仓库文档未抄录敏感配对值。最终 archive、崩溃日志和人工隐私复核尚未执行。 |
| 备份 / 恢复未被误标为已支持 | 已验证 | runbook 明确 MVP 不提供备份/恢复，删除前不承诺可恢复。 |
| Event Bus / 多用户 / 云端 SaaS 未被误纳入 MVP | 已验证 | 当前部署仅单用户、本地 server、Webhook/Outbox/pull；未引入 Event Bus、多用户或云端 SaaS。 |

此外，以下发布级门槛仍未完成：

- [ ] Private Beta 阻断项全部关闭并重新验证。
- [ ] 正式 App Privacy、隐私政策 URL、App Review notes 与支持流程批准。
- [ ] `PrivacyInfo.xcprivacy`、Required Reason API 和第三方 SDK 清单完成最终 archive 级核对。
- [ ] production 加密、密钥生命周期、删除 UX 与安全复核通过。
- [ ] 本阶段不包含商业化、定价、增长、公开 App Store 发布或可用性承诺。
