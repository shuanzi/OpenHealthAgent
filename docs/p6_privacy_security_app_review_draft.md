# P6 隐私、安全与 App Review 材料草案

> 适用范围：原本地 MVP。历史报告与限制保留，不作为 Railway 部署或云端发布验收。当前停点见 [STATUS](STATUS.md)，托管差异见 [决策补充](decisions/0001-railway-post-p6-scope.md)。

状态：Internal Alpha 草案，需发布负责人和法务复核；不构成 App Store 提交承诺。

## 隐私清单

- [x] wellness / self-management 定位，不宣称医疗诊断、治疗、用药或紧急判断。
- [x] HealthKit 只读；不写 HealthKit，不请求暂缓敏感类型。
- [x] 默认本地优先；健康数据只发往用户显式配对的本地 health-server。
- [x] 默认不启用云同步、外部模型、第三方健康 skill、analytics 或健康 payload telemetry。
- [x] OpenClaw 只接收轻事件，并通过 API 拉聚合 context；不直接读 DB/raw samples。
- [x] App Outbox/state 使用 Data Protection 且排除备份；server 生产明文存储 fail closed。
- [x] 日志与 P6 E2E/诊断输出只含状态、计数和时间，不含健康值、请求体、设备标识或 secret。
- [ ] Private Beta 加密本地库：SQLCipher driver/集成尚未交付，是阻断项。
- [ ] iOS 一键删除并清除 Keychain 的 UX 尚未交付，是发布阻断项；当前删除路径与限制见 runbook。

## 安全清单

- iOS 上传使用 device-scoped HMAC、时间窗和 replay guard；重复 batch 由稳定 batch ID/内容哈希幂等收敛。
- OpenClaw token 与 device secret 分离，只放未提交本地环境；示例 secret 被启动脚本拒绝。
- server/worker 默认 loopback；LAN 监听只能人工显式开启，不能面向公网。
- OpenClaw tools 固定 allowlist；raw export、write/delete/share、通知第三方、诊断和第三方健康 skill fail closed，并写阻断审计。
- Today Brief 由可信聚合 context 和受控模板生成；事件 ack 需要匹配报告。
- 不引入外部 telemetry、Event Bus、Redis/NATS/MQTT、云端 SaaS 或新依赖。

## App Privacy / App Review 草案

App 功能需要读取用户选择的 Health & Fitness 数据，并传到用户自行运行和配对的本地 health-server，用于本地汇总与 wellness 简报。数据不用于 tracking、广告、第三方营销或数据经纪，不自动分享给第三方。App 使用本地网络发现/连接能力和 HealthKit read authorization；review notes 应提供本地 server 的可复现配置与只读演示步骤。

App Privacy 表单初稿应披露 Health & Fitness 数据用于 App Functionality；是否视为“linked to user”需结合最终 device ID/account 设计由发布负责人复核。当前 MVP 没有云账号，但这不能替代正式隐私表单判断。

提交前材料状态仍为 **NOT READY**：

- [ ] `PrivacyInfo.xcprivacy`：当前尚未形成经 archive 验证的最终隐私清单；提交前必须确认 App target 是否需要自有 manifest，并检查归档中所有 framework/SDK 的 manifest 合并结果。
- [ ] Required Reason API：尚未完成最终 archive 与 App Store Connect 警告核对；需盘点 App 及嵌入依赖使用的 required-reason APIs，为每项记录允许原因，不能用空白或推测声明通过。
- [ ] 第三方 SDK 清单：当前 Xcode App target 的工程证据仅见系统 framework、没有已声明第三方 SDK；提交前仍需对最终 lockfile、链接产物、embedded frameworks 和 privacy manifest 再核对并由发布负责人签字。
- [ ] 隐私政策 URL：尚未确定和发布，是 Private Beta/public release 阻断项。
- [ ] App Privacy：上述 Health & Fitness data type、linkage、purpose、tracking 答案仍需在最终数据流和构建确定后提交前确认；本草案不能替代 App Store Connect 表单。

Review notes 必须明确：

1. App 是 wellness/self-management 工具，不提供诊断、用药、治疗或紧急判断。
2. HealthKit authorization 的 share 集合为空，暂缓敏感类型不在请求清单。
3. Mac 本地 server 由用户控制；默认无外部 telemetry 或 cloud mode。
4. 删除路径、保留项与 Keychain 限制必须对 reviewer 和测试者透明。
5. 提交包必须附最终 `PrivacyInfo.xcprivacy` / Required Reason API / 第三方 SDK 核对结果，以及可访问的隐私政策 URL；这些项目当前均未被宣称完成。
