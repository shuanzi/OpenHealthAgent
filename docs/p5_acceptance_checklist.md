# P5 iOS HealthBridge 验收清单

> 阶段历史记录：正文中的“当前/本轮”和结果属于该阶段当时范围。当前汇总见 [阶段历史索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)及 [STATUS](STATUS.md)；本次文档整理不改写历史测试结果。

验收依据仅为 `mvp_task_package/phases/P5_ios_healthbridge_app.md`。自动化证据于 2026-07-13 重新验证；真实设备人工门槛使用脱敏记录单独验证，不由模拟器或 mock server 代替。

## 阶段产物

- [x] iOS HealthBridge App skeleton：`HealthBridge.xcodeproj`、SwiftUI app shell、iOS 17.0 deployment target。
- [x] HealthKit reader：四组核心 allowlist、空 share 集合、anchored/incremental reader、分页与 crash checkpoint。
- [x] Outbox uploader：受保护文件 Outbox、稳定 batch、HMAC client、失败分类、重试与幂等恢复。
- [x] 同步状态 UI：onboarding、配对、授权请求状态、两类 backlog、脱敏错误、手动同步、重试与暂停。
- [x] P5 acceptance checklist：本文件。

## 验收条件与证据

| P5 验收条件 | 状态 | 可执行证据 |
| --- | --- | --- |
| 用户可按组授权核心 HealthKit 数据 | 自动化与真实设备通过 | `HealthAuthorizationManagerTests.testRequestsOnlySelectedCoreReadTypesThroughReadOnlyAPI`、AppModel 与 UI smoke；真机授权页显示四组核心读取类型 |
| App 不请求暂缓敏感数据的默认权限 | 自动化与真实设备通过 | `HealthDataCatalogTests.testReadTypesExcludeAllDeferredHealthDataFamilies`、`scripts/p5_acceptance.py`；真机授权页未出现暂缓类型 |
| App 不写 HealthKit | 自动化与真实设备通过 | production adapter 固定使用 `toShare: []`，静态检查拒绝 mutation 与非空 share；真机授权页没有写入开关 |
| 断网时数据进入 Outbox | 自动化与真实设备通过 | reader 与 Outbox tests；真机 server 不可达时本地待上传从 0 增至 1，server backlog 不变 |
| 网络恢复或手动同步可上传 | 自动化与真实设备通过 | `SyncCoordinatorTests.testForegroundManualAndNetworkRestoredTriggersRunSync` 与 UI smoke；真机恢复重试后本地待上传收敛至 0 |
| 重复上传不会造成 server 重复入库 | 自动化与真实设备通过 | 稳定 batch、checkpoint recovery、mock upload 与 P2 ingest idempotency tests；真机验收的 5 个 server batch ID 与 5 个 payload hash 各自无重复 |
| 同步状态可解释失败原因 | 自动化与真实设备通过 | 错误分类与脱敏 UI tests；真机 server 不可达时仅显示脱敏连接错误，最终状态为 server ok |

## 测试方式

| P5 指定测试 | 状态 | 证据 |
| --- | --- | --- |
| unit: HealthKit type mapping / payload mapping | 通过 | `HealthDataCatalogTests`、`HealthPayloadMapperTests`、`HealthKitReaderTests` |
| unit: Outbox state machine | 通过 | `FileOutboxStoreTests`、`HealthStateStoreTests` |
| integration: mock health-server upload | 通过 | `HealthServerClientTests`、`OutboxUploaderTests`、`SyncCoordinatorTests` |
| UI smoke: onboarding / sync status | 通过 | `HealthBridgeUITests` 覆盖普通 onboarding、已配对待授权、状态页、脱敏错误和 production unavailable |
| static: no HealthKit write / cloud SDK / third-party upload | 通过 | `PYTHONPATH=scripts python3 -m pytest scripts/test_p5_acceptance.py -v` 与 `python3 scripts/p5_acceptance.py` |
| manual: real device small data sync | **通过** | 2026-07-13 已完成 iOS 26.5.2 真机签名安装、只读授权、在线同步、断网 Outbox、恢复重试且未观察到重复入库、暂停与恢复及脱敏状态验证；见下方脱敏人工证据 |

## 脱敏人工证据（2026-07-13）

- 使用 Apple Development Personal Team 在 iOS 26.5.2 真机完成签名安装；不记录 Account/Team ID 或设备标识。
- 系统授权页仅包含活动与运动、心率与体能、身体指标、睡眠四组核心读取类型；没有写入开关，也没有血压、血糖、ECG、药物、临床记录等暂缓类型。
- 本地 server 配对、App 前台同步与手动上传通过。
- server 不可达时，本地待上传从 0 增至 1，server backlog 不变，UI 仅显示脱敏连接错误。
- 恢复连接并重试后，本地待上传收敛至 0，本次流程未观察到重复入库；5 个 server batch ID 与 5 个 payload hash 各自无重复，未记录其值。
- 暂停同步时同步与重试入口禁用且 server 计数不变；恢复后手动同步成功。
- 最终 UI 显示本地待上传为 0、server ok、四组权限均已请求。
- 本记录不包含健康数值、设备标识、地址、Account/Team ID 或 secret。

## 静态合同证据

- [x] `Info.plist` 只有 `NSHealthShareUsageDescription`，没有 `NSHealthUpdateUsageDescription`；ATS 仅设置 `NSAllowsLocalNetworking=true`，不存在 `NSAllowsArbitraryLoads`。
- [x] adapter 调用 HealthKit 授权时使用显式 `toShare: []`；上层协议不暴露 share-capable API。
- [x] scanner 使用冻结核心 identifier 与系统 framework/import allowlist，拒绝 HealthKit store 别名 mutation、非空 share、dynamic/typed shorthand 越界 identifier、cloud/analytics SDK、package/binary/linker dependency 和非本地 literal/interpolation/拼接 origin；并解析 production `PBXSourcesBuildPhase`，若测试目录 Swift 被误加入 App target 即失败。
- [x] `ProtectedFileStore` 在发布文件前设置 `FileProtectionType.complete` 与 `isExcludedFromBackup = true`；unit tests 覆盖 Outbox/state 文件属性和失败原子性。
- [x] client 的 request target 精确为 `/api/v1/mobile/ingest-batch` 与 `/api/v1/mobile/sync-status?device_id=...`，HMAC golden vector 与 Python server 一致。
- [x] 本地 URL validator 接受 loopback、RFC1918、IPv6 local、`.local` 和 HTTPS `.ts.net`；HTTP `.ts.net` fail closed；拒绝公网、畸形地址、credentials、fragment 与 redirects。scanner 与静态验收同时强制 ATS local-only 配置并拒绝任意加载。
- [x] Xcode project 不包含 third-party package reference；App 只使用系统 frameworks。

## 结论

P5 自动化验收与真实设备小数据同步人工门槛均已通过，**本阶段完整验收条件已满足**。本结论仅覆盖 P5，不进入 P6。
