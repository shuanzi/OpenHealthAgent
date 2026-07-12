# P5 iOS HealthBridge 验收清单

验收依据仅为 `mvp_task_package/phases/P5_ios_healthbridge_app.md`。自动化证据记录于 2026-07-12；真实设备人工门槛单独记录，不由模拟器或 mock server 代替。

## 阶段产物

- [x] iOS HealthBridge App skeleton：`HealthBridge.xcodeproj`、SwiftUI app shell、iOS 17.0 deployment target。
- [x] HealthKit reader：四组核心 allowlist、空 share 集合、anchored/incremental reader、分页与 crash checkpoint。
- [x] Outbox uploader：受保护文件 Outbox、稳定 batch、HMAC client、失败分类、重试与幂等恢复。
- [x] 同步状态 UI：onboarding、配对、授权请求状态、两类 backlog、脱敏错误、手动同步、重试与暂停。
- [x] P5 acceptance checklist：本文件。

## 验收条件与证据

| P5 验收条件 | 状态 | 可执行证据 |
| --- | --- | --- |
| 用户可按组授权核心 HealthKit 数据 | 自动化通过 | `HealthAuthorizationManagerTests.testRequestsOnlySelectedCoreReadTypesThroughReadOnlyAPI`、`AppModelTests.testAuthorizationPersistsAndRequestsExactlyTheSameSelectedGroups`、UI smoke `testOnboardingExplainsLocalOnlyAuthorizationAndPairing` |
| App 不请求暂缓敏感数据的默认权限 | 自动化通过 | `HealthDataCatalogTests.testReadTypesExcludeAllDeferredHealthDataFamilies`；`scripts/p5_acceptance.py` 拒绝 deferred declarations |
| App 不写 HealthKit | 自动化通过 | production adapter 的 HealthKit call 固定使用 `toShare: []`；`scripts/p5_acceptance.py` 拒绝 update usage、直接/别名 mutation 和任何非空 share call |
| 断网时数据进入 Outbox | 自动化通过；真实设备待验 | reader 测试证明先 enqueue 后提交 anchor；`OutboxUploaderTests.testRetryableFailuresUseCappedExponentialScheduleAndCategories` 证明网络失败保留可重试 item |
| 网络恢复或手动同步可上传 | 自动化通过；真实设备待验 | `SyncCoordinatorTests.testForegroundManualAndNetworkRestoredTriggersRunSync`；UI smoke 覆盖手动同步与重试控件 |
| 重复上传不会造成 server 重复入库 | 自动化通过 | `FileOutboxStoreTests.testRetryKeepsStableBatchAndBody`、checkpoint recovery tests、mock upload tests，以及 P2 `make test` ingest batch idempotency |
| 同步状态可解释失败原因 | 自动化通过 | `SyncCoordinatorTests.testRawHealthKitCollectionFailureMapsToHealthDataWithoutRemoteCall`、`testProductionLikeCollectionMappingFailureMapsToHealthData`、`testClientFailureIsMappedToBoundedSanitizedCategory`、UI smoke `testErrorStateShowsOnlySanitizedCategory` |

## 测试方式

| P5 指定测试 | 状态 | 证据 |
| --- | --- | --- |
| unit: HealthKit type mapping / payload mapping | 通过 | `HealthDataCatalogTests`、`HealthPayloadMapperTests`、`HealthKitReaderTests` |
| unit: Outbox state machine | 通过 | `FileOutboxStoreTests`、`HealthStateStoreTests` |
| integration: mock health-server upload | 通过 | `HealthServerClientTests`、`OutboxUploaderTests`、`SyncCoordinatorTests` |
| UI smoke: onboarding / sync status | 通过 | `HealthBridgeUITests` 四项 smoke tests |
| static: no HealthKit write / cloud SDK / third-party upload | 通过 | `PYTHONPATH=scripts python3 -m pytest scripts/test_p5_acceptance.py -v` 与 `python3 scripts/p5_acceptance.py` |
| manual: real device small data sync | **待执行** | `xcrun devicectl list devices` 于 2026-07-12 仅返回 unavailable 物理设备；需 available 且已签名 iPhone 按 README 清单执行 |

## 静态合同证据

- [x] `Info.plist` 只有 `NSHealthShareUsageDescription`，没有 `NSHealthUpdateUsageDescription`；ATS 仅设置 `NSAllowsLocalNetworking=true`，不存在 `NSAllowsArbitraryLoads`。
- [x] adapter 调用 HealthKit 授权时使用显式 `toShare: []`；上层协议不暴露 share-capable API。
- [x] scanner 使用冻结核心 identifier 与系统 framework/import allowlist，拒绝 HealthKit store 别名 mutation、非空 share、dynamic/typed shorthand 越界 identifier、cloud/analytics SDK、package/binary/linker dependency 和非本地 literal/interpolation/拼接 origin；只排除明确 test target root 或 fixture `Tests`/`UITests` component，并通过 comments/docs 误报回归。
- [x] `ProtectedFileStore` 在发布文件前设置 `FileProtectionType.complete` 与 `isExcludedFromBackup = true`；unit tests 覆盖 Outbox/state 文件属性和失败原子性。
- [x] client 的 request target 精确为 `/api/v1/mobile/ingest-batch` 与 `/api/v1/mobile/sync-status?device_id=...`，HMAC golden vector 与 Python server 一致。
- [x] 本地 URL validator 接受 loopback、RFC1918、IPv6 local、`.local` 和 HTTPS `.ts.net`；HTTP `.ts.net` fail closed；拒绝公网、畸形地址、credentials、fragment 与 redirects。scanner 与静态验收同时强制 ATS local-only 配置并拒绝任意加载。
- [x] Xcode project 不包含 third-party package reference；App 只使用系统 frameworks。

## 结论

P5 自动化验收条件已覆盖。由于真实设备小数据同步尚未执行，**本阶段完整验收仍未满足**；完成 README 的真实设备步骤并记录结果后，才能把 P5 标记为完成。
