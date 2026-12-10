---
evidence_id: IOS-BG-SYNC-P1-AUTOMATION-2026-12-10
work_packages:
- IOS-BG-SYNC-P1
checked_at: "2026-12-10"
code_baseline: a8c194b8e0b2a3976ad76d71e1d7aa846a7b2e9f
worktree_state: clean
environment: local-macos-ios-26-4-1-simulator
data_class: synthetic-and-metadata-only
commands:
- command: git diff --exit-code 7c6911e -- scripts/p5_acceptance.py apps/ios-healthbridge/HealthBridge/Info.plist
  result: PASS
  exit_code: 0
  summary: 0 diff；Phase 1 未放宽 P5 静态门禁或改动 Info.plist
- command: PYTHONDONTWRITEBYTECODE=1 python3 scripts/p5_acceptance.py
  result: PASS
  exit_code: 0
  summary: P5 static acceptance passed
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' PYTHONPATH=scripts $UV_BIN run --with pytest python3 -m pytest scripts/test_p5_acceptance.py -q
  result: PASS
  exit_code: 0
  summary: 181 passed in 2.27s
- command: xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,OS=26.4.1,name=iPhone 17 Pro' -only-testing:HealthBridgeTests
  result: PASS
  exit_code: 0
  summary: Executed 460 tests, with 6 tests skipped (physical-device acceptance tests) and 0 failures; TEST SUCCEEDED
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $UV_BIN run --with pyyaml --with markdown-it-py --with pytest python3 scripts/docs_check.py
  result: PASS
  exit_code: 0
  summary: 文档检查通过: 213 份 Markdown，1580 个本地链接，25 对镜像，39 个工作包
- command: PYTHONDONTWRITEBYTECODE=1 PYTEST_ADDOPTS='-p no:cacheprovider' $UV_BIN run --with pyyaml --with markdown-it-py --with pytest python3 -m pytest scripts/test_docs_check.py -q
  result: PASS
  exit_code: 0
  summary: 192 passed in 0.38s
- command: PYTHONDONTWRITEBYTECODE=1 python3 scripts/p0_acceptance.py && PYTHONDONTWRITEBYTECODE=1 python3 scripts/p6_acceptance.py
  result: PASS
  exit_code: 0
  summary: P0 acceptance smoke passed; P6 acceptance checks passed
result: PARTIAL
limitations:
- 本轮验证仅在 iOS 26.4.1 Simulator（iPhone 17 Pro）执行，6 项需实体设备的既有验收用例按条件跳过，未替代实体 iPhone 真机验收。
- HealthKit enableBackgroundDelivery 在模拟器中不会由系统 healthd 真实投递，设计方案第 8.2 节的 L1–L5（免费 Personal Team 签名真机 3 晚过夜晨昏数据就绪、锁屏冷启动唤醒与强杀后快捷指令自愈、前后台竞态零 0xdead10cc、全路径反注册正对照、旧版升级首启/覆盖重装与 7 天过期感知）仍待实体机现场执行。
- Phase 2（BGAppRefreshTask 残留补偿）尚未立项或启用，待 Phase 1 真机 L1/L2 实测结果裁决。
---

# IOS-BG-SYNC-P1 本地自动化核验记录（2026-12-10）

## 完成内容

在功能分支 `feat/ios-background-auto-sync-v1`（分叉自 `main@bb4e714`）按已批准的 [ADR 0012](../decisions/0012-ios-event-driven-background-sync-v1.md) 与 [详细设计方案](../ios_background_auto_sync_design.md) 完成 Phase 1 全部代码、单测与文档实现（T01–T04 逐条独立审查通过）：

1. **后台基础设施（T01，`cdf1e94`..`c20ab97`）**：`HealthBridge.entitlements` 增 `com.apple.developer.healthkit.background-delivery = true`；`HealthDataCatalog.backgroundSentinels(for:)` 单一事实源 6 项哨兵；`HealthStoreAdapter` 只读后台观察与按类型/全量撤订；`HealthKitReader` 锁屏 `HKError.errorDatabaseInaccessible` 统一转瞬态 `CancellationError`；`RelayPhoneController.collectWithProgress` 支持 `maxPagesPerType`（前台 10 页、后台 1 页、超限同锚点有界折半缩页只提交 1 批、`synthetic` 恒 1 页）。
2. **后台投递协调器（T02，`f9d8b82`..`6fc0102`）**：新增 `BackgroundDeliveryCoordinator`（2 秒防抖合并、20 秒软截止与系统到期竞争、同步 `NSLock` 回调收件箱、世代号防在途 `enable` 覆盖后发撤订、跨重启清理与进程内防重复撤订、脱敏 `OSLog`）及 34 项 `BackgroundDeliveryTests`。
3. **共用后台信封与关库交接（T03，`5f75322`..`58ac376`）**：`ProtectedAppHost.runBackgroundSync(trigger:)` 统一承接快捷指令（保留外层家庭文案守卫）与 `HKObserverQuery`；统一后台 1 页/8 请求/单轮/不等本轮 A2 预算；收窄非取消关库屏障为 `isProtectedStoreBusy`（不因独立 HealthKit 系统授权弹窗卡死 UIKit 时限）；修复后台运行期切前台被 `isBusy` 吞同步与切 `.background` 闲置关库；更新 `SettingsView` 快捷指令引导增加「打开常用 App 时」选项与请勿上滑关闭提示。
4. **冷启动挂载、全生命周期接线与单键原子持久化（T04，`5011681`..`a8c194b`）**：`HealthSelectionStore` 合并为单键原子状态（`clean` / `enabled` / `disablePending`，`clear()` 在非干净态保留 `.disablePending` 直至 `disableAllBackgroundDelivery()` 真实成功）；`HealthBridgeAppDelegate` 冷启动仅同步挂载 `HKObserverQuery` 不提前排队 `enableBackgroundDelivery`；权威解锁后自动完成旧版升级初始化与配对/改组/授权/暂停/断开/删数/切模式全生命周期同步或反注册；防抖到期与首个错误回调均接入含未发布 `prepareTask` 的统一关库屏障；`synthetic` 与直连模式保持 0 次 HealthKit 调用。

## 变更文件

- 生产代码与工程配置：`apps/ios-healthbridge/HealthBridge/HealthBridge.entitlements`、`apps/ios-healthbridge/HealthBridge.xcodeproj/project.pbxproj`、`apps/ios-healthbridge/HealthBridge/HealthKit/HealthDataCatalog.swift`、`apps/ios-healthbridge/HealthBridge/HealthKit/HealthStoreAdapter.swift`、`apps/ios-healthbridge/HealthBridge/HealthKit/HealthKitReader.swift`、`apps/ios-healthbridge/HealthBridge/Persistence/HealthSelectionStore.swift`、`apps/ios-healthbridge/HealthBridge/Persistence/RelayPhoneController.swift`、`apps/ios-healthbridge/HealthBridge/Sync/BackgroundDeliveryCoordinator.swift`、`apps/ios-healthbridge/HealthBridge/App/HealthBridgeApp.swift`、`apps/ios-healthbridge/HealthBridge/App/AppModel.swift`、`apps/ios-healthbridge/HealthBridge/UI/SettingsView.swift`
- 自动化测试：`apps/ios-healthbridge/HealthBridgeTests/HealthDataCatalogTests.swift`、`apps/ios-healthbridge/HealthBridgeTests/HealthKitReaderTests.swift`、`apps/ios-healthbridge/HealthBridgeTests/BackgroundDeliveryTests.swift`、`apps/ios-healthbridge/HealthBridgeTests/AppModelTests.swift`、`apps/ios-healthbridge/HealthBridgeTests/RelayAppTests.swift`
- 决策、设计与状态文档：`docs/decisions/0012-ios-event-driven-background-sync-v1.md`、`docs/ios_background_auto_sync_design.md`、`apps/ios-healthbridge/README.md`、`docs/decision_links.md`、`docs/README.md`、`ARCHITECTURE.md`、`docs/STATUS.md`、`docs/catalog.yaml`、`docs/evidence/ios_bg_sync_p1_automation_2026_12_10.md`

## 未完成项与验收结论

- **未完成项**：实体 iPhone（Personal Team 签名）L1–L5 现场实测尚未执行（详见 front matter `limitations`）。
- **验收结论**：本地源码实现、P5 静态门禁、460 项模拟器单元测试与仓库文档门禁全部通过；因实体真机 L1–L5 尚未执行，工作包 `IOS-BG-SYNC-P1` 记为 `ACCEPTED / IN_PROGRESS / PARTIAL`，不冒称 `DONE` 或 `PASS`。
- **禁止范围核对**：未触碰 HealthKit 写入/share 权限、未引入付费 APNs 或第三方依赖、未修改 `Info.plist` 与 `scripts/p5_acceptance.py`、未降级 Class A 文件或钥匙串保护、未更改线上中转协议 `oha-relay-v1` 与 Mac 调度契约。
