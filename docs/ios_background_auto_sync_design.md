# iOS HealthBridge 事件驱动后台自动同步设计方案

> **文档状态：Phase 1 与一次性补传已批准（对应 [ADR 0012](decisions/0012-ios-event-driven-background-sync-v1.md)）**。线上协议（`oha-relay-v1`）、Mac 调度契约与 P5 历史验收边界均保持不变；代码实现与真机验收状态统一以 [STATUS](STATUS.md) 为唯一事实源。

## 1. 背景、目标与非目标

### 1.1 背景与痛点
当前 `HealthBridge`（iOS 17.0+）仅在以下时机同步：用户手动打开 App 进入前台、App 活跃期间网络恢复、或用户手动配置的「快捷指令个人自动化」（[SyncHealthDataIntent.swift](../apps/ios-healthbridge/HealthBridge/Intents/SyncHealthDataIntent.swift)）。

随着 [ADR 0011](decisions/0011-agent-daily-schedule-wakeup-v1.md) 与 [agent_daily_schedule_v1.md](../contracts/agent_daily_schedule_v1.md) 上线，Mac `mac_runtime` 在晨间（默认 `07:00–10:30`，cutoff `11:00`）与晚间（默认 `21:30–22:00`，cutoff `22:15`）按成员数据就绪度唤醒外部 Agent。既有触发方式存在两处明显短板：
1. 现有快捷指令引导（[SettingsView.swift](../apps/ios-healthbridge/HealthBridge/UI/SettingsView.swift#L210-L225)）仅推荐「连接充电器」与「起床闹钟停止」：睡前插充电器常晚于 `22:15` 或插上即锁屏；闹钟停止瞬间若手机未完成 Face ID 解锁，会直接命中锁屏受限提示且不再自动重试。
2. 若用户全天未主动打开 `HealthBridge`，白天与傍晚的步数/训练难以及时落库，容易错过晚间快照或导致晨间简报降级为缺数据。

### 1.2 目标
1. **无感增量上传**：在不手动打开 `HealthBridge`、不付 `$99/年` Apple Developer Program 费用的前提下，依托 iOS `HealthKit Background Delivery` 实现解锁后自动后台增量采集与加密上传，覆盖晨间（睡眠 + HRV/RHR）与晚间（当日活动/训练快照）的数据新鲜度需求。
2. **复用并加固既有后台通路**：将现有快捷指令后台路径与新的 `HKObserverQuery` 唤醒收敛到同一后台执行信封，顺带修复 4 项已查明的存量缺陷。
3. **严守安全与功耗底线**：维持本机存储 Class A（`FileProtectionType.complete` / `WhenUnlocked`）不降级，全天后台活跃时长控制在数十秒量级（续航影响 < 1%），杜绝挂起态 SQLite 句柄风险与 `healthd` 回调泄漏。

### 1.3 明确非目标
- **不做进程后台常驻（Daemon 永驻）**：不使用静音音频、持续 GPS/基站位置变更或 VoIP 等伪保活手段。
- **不绕过 iOS 锁屏硬件加密**：锁屏期间系统 HealthKit 数据库不可读，方案面向“锁屏暂存 + 日常解锁瞬间后台静默补传”，不承诺锁屏态实时上传。
- **不引入付费专属能力**：不接入 APNs 静默推送（`aps-environment`）。
- **不改变既有模式边界**：`synthetic` 合成模式禁止注册任何 HealthKit Observer；冻结的 P5 本地直连模式保持不动；不做 `BGProcessingTask` 夜间全量历史回补；不引入后台 `URLSession`（避免降级待传密文文件保护级别）。

---

## 2. 既有源码基线与已识别存量缺陷

经核查当前基线（`main@7e62ad0`，含 PR #63 受保护 SQLite 迁移与异步启动准备壳），关键发现如下：

1. **现有快捷指令已构成一条真实后台单轮通路**：
   `SyncHealthDataIntent` 声明了 `openAppWhenRun = false`（[SyncHealthDataIntent.swift](../apps/ios-healthbridge/HealthBridge/Intents/SyncHealthDataIntent.swift#L6)），执行路径为 `ProtectedAppHost.shared.syncFromShortcut()` → `AppModel.syncFromShortcut()` → `AppModel.sync(trigger: .manual, allowMultiPassBackfill: false)` → `synchronizeRelay(allowBackfillRounds: false, foregroundDrain: false)`（[AppModel.swift](../apps/ios-healthbridge/HealthBridge/App/AppModel.swift#L897-L904)）。其中 `foregroundDrain == false` 已原生将上传约束在单轮最多 `maxRequests: 8`（[AppModel.swift](../apps/ios-healthbridge/HealthBridge/App/AppModel.swift#L1693)）。
2. **存量缺陷 1 — 后台结束与切后台未关闭 Class A SQLite 连接**：
   [HealthBridgeApp.swift](../apps/ios-healthbridge/HealthBridge/App/HealthBridgeApp.swift#L301-L315) 仅在收到 `protectedDataWillBecomeUnavailableNotification` 时调用 `closeProtectedStores()`。若进程在手机未锁屏态被快捷指令或后台唤醒拉起（或用户从前台切到桌面），结束后进入挂起（Suspended），随后用户锁屏时挂起进程无法接收系统通知，Class A 密钥从内存擦除后残留的 SQLite 句柄会在下次读盘时触发 I/O 错误、`DELETE` 模式热日志残留，或在持有文件锁挂起时触发 `0xdead10cc`。经核查 [HealthStateStore.swift](../apps/ios-healthbridge/HealthBridge/Persistence/HealthStateStore.swift#L530-L532)，`read(...)` 与 `writeTransaction(...)` 均会在 `db == nil` 时自动调用 `prepare()` 重开连接，因此闲置主动关库安全且无副作用。
3. **存量缺陷 2 — 后台运行期间打开 App 会吞掉前台完整同步**：
   [HealthBridgeApp.swift](../apps/ios-healthbridge/HealthBridge/App/HealthBridgeApp.swift#L277-L292) 的 `scheduleForegroundSyncIfNeeded()` 先将 `pendingForegroundSync` 置为 `false` 再调用 `model.syncOnForeground()`；若此时后台快捷指令/Observer 正在运行，`AppModel.sync()` 会在 `guard !isBusy`（[AppModel.swift](../apps/ios-healthbridge/HealthBridge/App/AppModel.swift#L1038)）直接返回 `nil`，导致前台完整同步（含前台匀速排空与历史回补续跑）被静默吞掉。
4. **存量缺陷 3 — 锁屏临界态 `HKError.errorDatabaseInaccessible` 会写入持久红条错误**：
   [HealthKitReader.swift](../apps/ios-healthbridge/HealthBridge/HealthKit/HealthKitReader.swift#L357-L366) 将所有非 `CancellationError` 异常归入 `firstFailure` 并抛出 `RelayTypeCollectionFailure`，随后 [RelayPhoneController.swift](../apps/ios-healthbridge/HealthBridge/Persistence/RelayPhoneController.swift#L753-L764) 将其写入 `personal-sync-metadata.json` 并在 UI 显示 `relayLocalIssue` 红条，进而令 [AppModel.swift](../apps/ios-healthbridge/HealthBridge/App/AppModel.swift#L1039-L1042) 在下次打开前台时跳过自动采集。
5. **存量缺陷 4 — 后台分页未独立限流**：
   [RelayPhoneController.swift](../apps/ios-healthbridge/HealthBridge/Persistence/RelayPhoneController.swift#L748) 硬编码 `maxRelayPagesPerType: mode == .personal ? 10 : 1`。后台通道若允许每类型读 10 页（最多 24 类 × 10 页 × 100 条），在积压或回补期间可能超出 ~25–30 秒后台预算与 Jetsam 内存上限。
6. **存量约束 — 免费签名权限与 `AppModel.syncFromShortcut()` 守卫差异**：
   - 本机 Personal Team `.mobileprovision` 已实证包含 `com.apple.developer.healthkit.background-delivery = true`。
   - `AppModel.syncFromShortcut()` 当前校验 `guard isFamilyRelay, syncState.isPaired`（[AppModel.swift](../apps/ios-healthbridge/HealthBridge/App/AppModel.swift#L900)）；而共用后台信封需面向所有 `personal` 密文中转模式（同时覆盖家庭中转与个人单人中转），快捷指令仅在入口外层保留其家庭提示文案守卫。

---

## 3. 总体架构与执行时序

### 3.1 架构拓扑
不新建第二套后台同步状态机，只增加薄层事件接入（`AppDelegate` + 规划新增 `BackgroundDeliveryCoordinator`）并复用单一 `ProtectedAppHost` 后台信封与既有 `AppModel` / `RelayPhoneController` / `PhoneOutbox` 管线：

```mermaid
flowchart TD
    HKD["iOS healthd (系统常驻监听)"] -->|样本变化且允许唤醒| OBS["HKObserverQuery (哨兵集合)"]
    SC["iOS 快捷指令 AppIntent"] -->|openAppWhenRun = false| ENV
    BG["Phase 2 一次性 BGAppRefreshTask"] -->|仅残留补偿| ENV

    OBS -->|收集 completionHandler + 2s 防抖合并| COORD["BackgroundDeliveryCoordinator (规划新增)"]
    COORD --> ENV["ProtectedAppHost.runBackgroundSync(trigger:)"]

    ENV --> CHK{"受保护数据可用?<br/>personal 中转已配对且未暂停?"}
    CHK -->|锁屏/不可用| FIN["Exact-Once 收尾器"]
    CHK -->|已撤销/暂停/切模式| DEREG["disableAllBackgroundDelivery + 清镜像标记"] --> FIN
    CHK -->|具备资格| PREP["prepareProtectedStoresIfNeeded()"]
    PREP --> RUN["AppModel.runBackgroundRelayPass(maxPagesPerType: 1, maxRequests: 8)"]
    RUN --> HKR["HealthKitReader (增量读取 + 锁屏映射 CancellationError)"]
    HKR --> OBX["PhoneOutbox (HPKE 加密入队 + A1 上传 + 顺带查旧 A2)"]
    OBX --> FIN

    FIN --> FG{"此时用户是否已切回前台 active?"}
    FG -->|是| HANDOFF["保留存储不关闭; 置 pendingForegroundSync = true 并触发前台完整同步"]
    FG -->|否| CLOSE["await model.closeProtectedStores()"]
    CLOSE --> DONE["批量调用所有挂起 HK completionHandler / setTaskCompleted / endBackgroundTask"]
    HANDOFF --> DONE
```

### 3.2 模块职责划分

| 模块 | 状态 | 职责与边界 |
| :--- | :--- | :--- |
| `HealthDataCatalog` | 修改既有 | 唯一事实源：新增按组静态哨兵定义 `backgroundSentinels(for:)` |
| `HealthSelectionStore` | 修改既有 | 新增 `UserDefaults` 派生布尔镜像 `backgroundDeliveryEligible`（仅用于冷启动极早期决定是否挂起 `HKObserverQuery`，不做额外一致性校验） |
| `HealthStoreAdapter` | 修改既有 | 封装只读后台观察接口（`executeObserver` / `stopQuery` / `enableBackgroundDelivery` / `disableBackgroundDelivery(for:)` / `disableAllBackgroundDelivery`），便于纯单测注入 mock |
| `BackgroundDeliveryCoordinator` | **规划新增** | 维护活跃 `HKObserverQuery` 句柄、执行按类型差量启用/撤订与全量反注册（含世代号防在途 `enable` 覆盖后发 `disableAll`）、实现 2 秒防抖合并、管理 `beginBackgroundTask` 与 20 秒软截止兜底，依赖可注入 runner 契约保证 Exact-Once 回调释放 |
| `HealthBridgeApp` / `ProtectedAppHost` | 修改既有 | 独占运行/取消（含 `prepareTask` 路径）/关库/前台交接；通过 `@UIApplicationDelegateAdaptor` 在 `didFinishLaunchingWithOptions` 同步注册观察者；提供共用信封 `runBackgroundSync(trigger:)`；修复前台接管竞态与 `.background` 闲置关库 |
| `AppModel` / `RelayPhoneController` | 修改既有 | `collectWithProgress` 支持可选参数 `maxPagesPerType: Int? = nil`（缺省保留 `mode == .personal ? 10 : 1`，显式保留 `synthetic` 1 页，后台传 `1`）；单一写者维护 `backgroundDeliveryEligible` 派生镜像；旧版升级首次前台解锁初始化注册；配对激活/改组/授权/恢复时刷新订阅，暂停/断开/删数/切模式时显式反注册 |
| `HealthKitReader` | 修改既有 | 在 `queryChanges` 统一将 `HKError.errorDatabaseInaccessible` 转为 `CancellationError` |

---

## 4. 核心模块详细设计

### 4.1 哨兵订阅映射（SSOT）
哨兵只决定**何时由系统唤醒**；一旦唤醒，同步管线仍按用户全部已选组（含 `.optionalEnhanced`）执行增量游标扫描。因此无需在全部 24 类指标上注册监听，避免触发 24 路独立唤醒风暴和 `healthd` 节流惩罚。

在 [HealthDataCatalog.swift](../apps/ios-healthbridge/HealthBridge/HealthKit/HealthDataCatalog.swift) 中新增结构体与静态方法：

```swift
struct BackgroundSentinel: Hashable, Sendable {
    let sampleType: HKSampleType
    let frequency: HKUpdateFrequency
}
```

| `HealthDataGroup` | 注册哨兵 `HKSampleType` | `HKUpdateFrequency` | 设计理由 |
| :--- | :--- | :--- | :--- |
| `.sleep` | `HKCategoryType(.sleepAnalysis)` | `.immediate` | 每日自然触发仅 1～2 次；缩短早晨睡眠出炉到入库的延迟 |
| `.activity` | `HKObjectType.workoutType()` | `.immediate` | 单次训练结束即时入库，几乎零额外功耗 |
| `.activity` | `HKQuantityType(.stepCount)` | `.hourly` | **核心心跳**：锁屏期间被消费的夜间事件，在解锁补传未执行时，可随下一次步数通知补齐；系统底层对步数本身也封顶为 `.hourly` |
| `.heart` | `HKQuantityType(.restingHeartRate)` | `.hourly` | 支撑 ADR 0011 晨间 `has_recovery_today` 资格；不额外订阅高噪声的 `heartRate` 以免全天无谓唤醒 |
| `.heart` | `HKQuantityType(.heartRateVariabilitySDNN)` | `.hourly` | 与静息心率互补支撑晨间恢复资格 |
| `.body` | `HKQuantityType(.bodyMass)` | `.hourly` | 保证即使用户仅勾选身体指标组也能触发自动同步 |
| `.optionalEnhanced` | **无独立哨兵** | — | 随上述核心哨兵唤醒时一并增量扫描，不额外增加系统注册数 |

- 动态推导规则：根据用户 `effectivePersonalReadGroups` ∩ `已请求授权的组` 求哨兵并集（默认全选四核心组时共 **6 个哨兵**）。若用户修改所选组或完成新组授权，立即差量重同步 `HKObserverQuery` 与 `enableBackgroundDelivery`。

### 4.2 冷启动早期注册与 `UserDefaults` 派生镜像
iOS 要求：当 App 因 HealthKit 后台更新从 `Not Running` 状态被冷启动时，必须在 `application(_:didFinishLaunchingWithOptions:)` **返回之前**重新创建并 `execute` 对应的 `HKObserverQuery`，否则触发本次冷启动的投递事件会丢失。

- **为什么不能在 `didFinishLaunching` 读 `.complete` 文件**：冷启动瞬间手机可能处于锁屏临界态，且 PR #63 严禁主线程阻塞磁盘 I/O。
- **派生镜像设计（单一写者与统一资格口径）**：在 [HealthSelectionStore.swift](../apps/ios-healthbridge/HealthBridge/Persistence/HealthSelectionStore.swift) 新增 `backgroundDeliveryEligible: Bool`（`UserDefaults` 存储），由 `AppModel` 单一写者按与后台信封完全一致的资格公式单向派生：
  - 精确公式：`isAvailable && isRelayMode && syncState.relayDataMode == .personal && syncState.isPaired && !syncState.isPaused && !requiresRemovalRetry && hasRequestedAllSelectedGroups`（所有已选核心组均已完成授权请求，避免“改组新增未授权组时镜像为真而信封拒绝”的互相打架）。
  - **旧版已配对用户升级首次解锁初始化**：旧版升级后 `UserDefaults` 镜像默认为 `false` 且 `healthd` 无历史注册；首次打开 App 完成 `prepareProtectedStoresIfNeeded()` 解锁初始化并组装 `AppModel` 时，须立即按上述公式计算镜像并执行首次注册。
  - **改组待授权 → 授权后恢复**：用户新增尚未请求授权的核心组时，镜像置 `false` 并停止/撤订观察者；完成新组授权请求后重新满足公式，自动置 `true` 并恢复注册。
- **过时自愈（不设过度一致性校验）**：`didFinishLaunching` 仅当 `backgroundDeliveryEligible == true` 且 `selectedGroups().intersection(.coreGroups)` 全部已请求授权时同步挂载哨兵 `HKObserverQuery`；若镜像滞后于本机 Class A 真实状态，进入后台信封后会在常规资格检查中拦截，并顺带调用反注册与修正镜像为 `false`。

#### 系统注册确认与解锁补传

- 本地订阅资格只用于冷启动挂载。每轮实际调用系统启用接口后，记录当前目标中已成功的数量、失败数量及固定错误分类。部分失败时保留已成功的订阅，下次前台激活只重试未成功的项目。切换选组或撤销会替换之前的重试目标。
- 观察者遇到锁屏或直接回报 `HKError.errorDatabaseInaccessible` 时，订阅状态切换为 `enabledPendingUnlock`。锁屏快捷指令使用 `enabledPendingShortcut`，与观察者共用一次性系统补传和解锁补传。已知非家庭配对时不为快捷指令申请补传。冷启动无法读配对时先保留家庭限定，解锁后在两种补传入口复核真实配对。非家庭配对只清除此请求，保留观察者订阅。首次锁屏快捷指令若复用了已有系统申请，订阅状态记为 `enabledPendingShortcutWithExistingRefresh`，解锁时拒绝不符合家庭范围的快捷指令，保留独立的系统补传。若先收到快捷指令，随后前台确认是单人模式并产生积压，清除家庭限定，保留此次采集需要的补传。重复触发同一快捷指令不能扩大配对范围。
- 观察者回调合并后，即使在防抖期间超时，也保留该轮数据库受保护信号。成功读取所选类型后，只处理读取开始前收到的锁屏信号，随后到达的信号仍待解锁。两种来源同时等待时按观察者资格补传。仅快捷指令待补时，再次锁屏不会扩大资格。状态不保存时间、健康类型、标识或健康内容。暂停、切换模式或清空选择时随资格一起撤销。正常完成所选类型读取且无余量后清除。
- 进程收到受保护数据可用通知、仍在后台并有待补传标记时，申请短时执行机会，重新检查真实配对及权限，复用后台单轮预算、20 秒软截止和关库屏障。前台由原同步入口接管。系统没有给运行机会时等待后续唤醒，不能保证每次解锁都会启动 App。

### 4.3 2 秒防抖合并器与 Exact-Once `completionHandler` 收尾器
Apple 官方 `HKObserverQueryCompletionHandler` 文档明确规定：若不调用 `completionHandler`，HealthKit 会退避重试，**连续 3 次未响应后将停止向该 App 发送后台更新**。

`BackgroundDeliveryCoordinator`（运行在 `@MainActor` 或独立状态保护 Actor）执行如下协议：

1. **职责边界与回调接入（严禁收尾关库期间提前放行）**：
   - `ProtectedAppHost` 独占同步执行、取消（含仍在 `prepareTask` 中的路径）、`closeProtectedStores()` 与前台交接；`BackgroundDeliveryCoordinator` 独占 `HKObserverQuery` 生命周期、防抖、`beginBackgroundTask`、20 秒软截止与 `completionHandler` 队列，并通过可注入的 `BackgroundSyncRunning` / runner 契约调用 `ProtectedAppHost`。
   - 任一哨兵的 `HKObserverQuery` 更新回调触发时：
     - 若 `error != nil` 且当前既无活跃运行也无进行中的收尾/关库：立即调用该 `completionHandler()`；
     - 其余所有情况（包括当前处于 `idle`、2 秒防抖窗口、信封运行中、**或正在 `await closeProtectedStores()` 收尾期间**），一律先将 `completionHandler` 入队 `pendingCompletions`，**绝不在关库完成前提前调用**，避免系统在 SQLite 尚未关闭时挂起进程。
   - 若当前处于 `idle` 且尚未启动后台信封：立即申请 `UIApplication.shared.beginBackgroundTask(withName: "HealthBridge.BackgroundSync")` 并启动 2 秒防抖定时器（合并同一次解锁瞬间涌入的多个哨兵回调为 1 次信封执行）。
2. **有界超时与唯一收尾器（Exact-Once Finalizer）**：
   - 信封执行受 `beginBackgroundTask` 系统 `expirationHandler` 与 **20 秒软截止定时器**双重保护（两者竞争时仅首次触发有效）。
   - 任意一方触发时，取消当前后台 `Task`（传播取消至 `prepareTask` / 采集 / HTTP）并等待 `ProtectedAppHost` 独占完成关库/前台交接后，由同一个一次性收尾逻辑统一：
     1. 取出并清空 `pendingCompletions`（循环检查确保关库挂起期间新入队的回调也全部释放），逐一调用 `completionHandler()`；
     2. 若为 `BGAppRefreshTask`（Phase 2），调用 `task.setTaskCompleted(success:)`；
     3. 最后调用 `UIApplication.shared.endBackgroundTask(taskID)`。
   - **顺序铁律**：`closeProtectedStores()` **必须严格早于**任何一批挂起 `HKObserverQuery` `completionHandler()` 与 `endBackgroundTask()` 的释放。

### 4.4 共用后台信封 `ProtectedAppHost.runBackgroundSync(trigger:)`
统一入口定义如下：

```swift
enum BackgroundSyncTrigger: Sendable {
    case shortcut
    case healthKitObserver
    case backgroundAppRefresh, unlockRecovery
}

struct BackgroundSyncOutcome: Sendable {
    enum Status: Sendable {
        case completed(hasNewData: Bool)
        case skippedLocked
        case skippedIneligible(shouldDeregister: Bool)
        case skippedBusy
        case interrupted
        case failed
    }
    let status: Status
    let hasResidualWork: Bool // 供 Phase 2 判断是否提交一次性 BGAppRefreshTask
}
```

执行流程：
1. **锁屏快返**：检查 `dataAvailable() && !protectedDataStopSignal.isPaused()`，不满足直接返回 `.skippedLocked`（`hasResidualWork = true`），不尝试打开任何受保护文件。
2. **异步准备受保护存储**：调用既有 `await prepareProtectedStoresIfNeeded()`。若准备期锁屏或失败，返回 `.skippedLocked` 或 `.failed`。
3. **资格与互斥检查**：
   - 检查 `model.isAvailable`、`model.isRelayMode && model.syncState.relayDataMode == .personal`、`model.syncState.isPaired`、`model.hasRequestedAllSelectedGroups`、`!model.syncState.isPaused`、`!model.requiresRemovalRetry`。
   - **失配自愈反注册的严格边界**：仅以**本机 Class A 权威状态**为准（本机无有效 `activePairing()`、非 `personal` 中转、`isPaused`、`pendingRemoval`、或 `!hasRequestedAllSelectedGroups`）才返回 `.skippedIneligible(shouldDeregister: true)` 并触发显式反注册；**普通远端 HTTP 401（含家庭首次登记尚未在 Relay active 的短暂窗口）绝不触发反注册**。
   - 快捷指令入口保持既有路径 `SyncHealthDataIntent.perform` → `ProtectedAppHost.syncFromShortcut` → 共用信封，仅在快捷入口外层保留其 `isFamilyRelay` 家庭提示文案守卫，无需改写 `SyncHealthDataIntent.swift`。
   - 检查 `!model.isBusy`；若已有前台/其他同步在进行，返回 `.skippedBusy`。
4. **受控单轮执行**：
   - 复用既有 `AppModel.synchronizeRelay(...)`，传入显式后台参数：
     - `maxPagesPerType: 1`（每类型最多提交 1 页 = ≤ 100 条、≤ 512KB；若单页 100 条超限则沿用既有同锚点折半缩页 `100 → 50 → … → 1` 最多 7 次有界查询，提交该 1 页并标 `hasMorePages = true`，绝不读取或提交第 2 页；24 类极端上限 2400 条，内存峰值数 MB）；
     - `allowBackfillRounds: false`（严禁后台跑 8 轮历史回补）；
     - `foregroundDrain: false`，后台观察者和快捷指令共享每轮最多 8 个 HTTP 请求。先完成本地已验签回执清理，再从已到期的任务中先上传、后查旧回执，交替执行。某一类用完后，另一类可用满余额。两类内部均保持原排序，退避、全局限速和取消规则不变。前台和网络恢复保持原顺序；
     - 若处于历史回补高水位（`localPendingCount >= 400`），沿用既有水位规则跳过新采集，只执行 8 次上传/A2 轮询以释放队列容量；
     - **绝不等待当轮 A2**：发完本轮新批次（达成 A1）并顺带轮询一轮历史未决批次的 A2 后即刻返回，本轮 A2 留待下次唤醒或前台顺带确认。
5. **收尾与前台交接**：
   - 记下 `hasResidualWork`（若 `collectionInterrupted || collectionPending || historicalBackfillPending || syncState.relayPendingUpload > 0 || syncState.localPendingCount >= 400` 则为 `true`）。
   - **若此时 `self.relayForegroundActive == true`（后台跑一半用户打开了 App）**：
     - **不关闭受保护存储**；
     - 在释放 `syncOperationActive` 后，将 `pendingForegroundSync = true` 并调用 `scheduleForegroundSyncIfNeeded()`，令前台完整同步（10 页/类 + 前台匀速排空）无缝接管。
   - **若此时 `!self.relayForegroundActive`**：
     - 立即 `await model.closeProtectedStores()` 关闭全部三个 `HealthStateStore` SQLite 连接。

### 4.5 前台切后台闲置关库与 `0xdead10cc` 防护
除后台信封结束关库外，在 [HealthBridgeApp.swift](../apps/ios-healthbridge/HealthBridge/App/HealthBridgeApp.swift#L36-L44) 的 `scenePhase` 变化处补齐：
- 当 `newPhase == .background` 时，先调用既有的 `host.setRelayForegroundActive(false)` 取消前台采集/HTTP，待前台任务退出且无活跃后台信封时，借助短时 `beginBackgroundTask` 调用 `await model.closeProtectedStores()`。
- 下次前台激活或后台唤醒访问 `HealthStateStore` 时，其 `read(...)` / `writeTransaction(...)` 会按需自动重开连接，零额外状态维护。

### 4.6 锁屏错误瞬态语义统一
在 [HealthKitReader.swift](../apps/ios-healthbridge/HealthBridge/HealthKit/HealthKitReader.swift#L372-L385) 的 `queryChanges` 中增加一条统一规则（不分前台/后台、覆盖核心与增强类型）：

```swift
} catch let error as HKError where error.code == .errorDatabaseInaccessible {
    throw CancellationError()
}
```

影响核验：
- **Relay 模式**（`HealthKitReader.collectRelayPages` → `RelayPhoneController.collectWithProgress` → `AppModel.synchronizeRelay`）：`CancellationError` 立即中止当前轮次，已提交类型的 checkpoint 保留，受锁类型的 anchor 不前移，**不写入 `collectionFailure` / `personal-sync-metadata.json` / `relayLocalIssue`**。
- **Legacy Direct 模式**（[SyncCoordinator.swift](../apps/ios-healthbridge/HealthBridge/Sync/SyncCoordinator.swift#L184-L186)）：已显式捕获 `CancellationError` 并安全返回，不设置 `errorCategory = .healthData`。

### 4.7 显式反注册矩阵
因为 `enableBackgroundDelivery` 状态会**跨 App 重启持久化保存在系统 `healthd` 中**，必须同时支持**按类型差量撤订**（`disableBackgroundDelivery(for:)`，用于用户取消勾选某组时清理被移除哨兵，不留孤儿注册）与**全量反注册**（`disableAllBackgroundDelivery()`），并通过单调递增世代号 `registrationGeneration` 序列化注册与反注册，保证在途的异步 `enableBackgroundDelivery` 绝不会覆盖后发到达的 `disableAll()` 或暂停操作：

| 触发事件 | 代码入口 | 动作 |
| :--- | :--- | :--- |
| 用户暂停同步 | `AppModel.setPaused(true)` | 立即反注册；恢复 `setPaused(false)` 时若符合条件重新注册 |
| 断开同步 / 删除本机数据 | `AppModel.removeLocalData(.disconnect / .deleteLocal)` | 立即反注册并取消该补传标识的系统请求 |
| 切换至 `synthetic` 或直连模式 | `AppModel.startRelaySetup(mode: .synthetic)` / `startDirectSetup()` | 立即反注册，确保合成模式零 HealthKit 订阅 |
| 后台信封内发现配对失效/撤销/暂停 | `ProtectedAppHost.runBackgroundSync` 返回 `.skippedIneligible(shouldDeregister: true)` | 自愈反注册，终止后续无意义唤醒 |

### 4.8 可观测性与隐私边界
- **不新增 `UserDefaults` 唤醒时间日志**：`UserDefaults` 并非 Class A 加密存储，记录 `sleepAnalysis` 唤醒时间戳会直接暴露用户作息规律。
- **脱敏诊断**：保留 `OSLog`，并按 [ADR 0012](decisions/0012-ios-event-driven-background-sync-v1.md) 使用独立 Class A 文件。记录本轮起点、来源、前后台状态、耗时、结果分类、请求与队列计数。另记录进程启动、后台刷新处理器注册状态、进程是否进过前台、订阅成功与失败计数、固定错误分类、收尾时合并的通知数及能确认的占用来源。转入后台时以 `scene_background` 记录在监听的查询数和本进程确认注册数。启动、退后台及后台事件同时记录当时的受保护数据可用性、低电量模式、后台刷新可用性，仅供排查，不用于拦截同步。系统日志中 `background_observer_received` 表示新一轮通知已到达观察者，`background_sync_finished` 表示已释放该轮回调。进程尚未进入前台不能证明启动来自 HealthKit。上传请求、A1 确认与 A2 核验分列，不以完成回调代替上传。无可靠队列快照时省略余量。锁屏缓存与磁盘各限 100 条，超出淘汰最旧记录；进程在补写前退出会丢失尚未落盘的记录。诊断写入失败仅告警，不阻塞后续同步。禁止健康内容、类型、设备、批次或仓库标识、凭据与错误原文。
- **端到端延迟事实源**：直接利用 Mac 仓库已有的 `batches.received_at` 与样本 `end_time` 差值衡量后台唤醒实效，无需在 iOS 侧造第二份统计存储。

---

## 5. 功耗、性能与保活边界权衡（含反过度校验说明）

1. **为什么 v1 不加硬编码时间窗、本机冷却窗与自建电量/发热门控**（按仓库“反过度校验”四问审计）：
   - **硬编码时间窗**：iOS 端无权读取 Mac `member_agent_schedules`，硬编码 `07:00–10:30` 等时刻会制造第二份配置事实源，用户在 Mac 调整窗后立即失配。
   - **30/45 分钟本机冷却**：`healthd` 底层已将步数/RHR/HRV 限频为 `.hourly`，且 `isBusy` 已阻止并发重入，目前无事实证据表明会出现高频唤醒风暴；反之，冷却跳过必须调用 `completionHandler()`，会导致紧随 RHR 到达的 HRV 被当次消费、晨间就绪推迟 1 小时，门控损失大于收益。**结论：v1 删除冷却，待 Phase 1 真机测得实际日唤醒次数后（如实测 > 30 次/日）再凭数据决定是否补加。**
   - **自建低电量/发热门控**：iOS 系统调度器（`dasd` / `healthd`）已原生接管低电量与热降频，重复设门控无事实依据。
2. **预期功耗与预算**：
   - 全天由 6 个哨兵触发的自然唤醒约 8～16 次；每次增量扫描（1 页/类）+ 1～2 次 HTTPS POST 耗时约 1.5～3 秒，全天后台总活跃时长 < 45 秒，对整机续航影响 **< 1%**。
3. **保活边界与自愈双保险**：
   - **用户上滑强杀（Force Quit）**：iOS 会暂停全部 HealthKit 与 `BGTask` 后台唤醒直到下次拉起。应对策略：在设置页提示“日常切回桌面即可，请勿上滑关闭”，并在快捷指令引导中补充「打开常用 App（如微信）时」触发器——用户打开微信时手机 100% 处于解锁态，既避免锁屏失败，又能在误杀后自动冷启动复活后台订阅。
   - **免费签名 7 天到期**：过期后内核拒绝拉起 App，属于免费签名物理限制；依赖 Mac 端 ADR 0011 的 `missing_data_action = 'remind_once'` 及时暴露断更，提醒机主重新签名安装。

---

## 6. 分阶段实施路线与 Phase 2 准入条件

### Phase 1：纯 HealthKit Background Delivery + 共用信封 + 快捷指令引导优化（优先落地）
- **范围**：
  1. `HealthBridge.entitlements` 新增 `<key>com.apple.developer.healthkit.background-delivery</key><true/>`；
  2. 实现 `HealthDataCatalog` 哨兵、`HealthSelectionStore` 镜像标记、`HealthStoreAdapter` 观察封装、`BackgroundDeliveryCoordinator`（2 秒防抖 + Exact-Once 收尾）、`ProtectedAppHost.runBackgroundSync(trigger:)` 共用信封、前台接管竞态修复、`.background` 闲置关库、`HKError.errorDatabaseInaccessible` 瞬态映射与全路径反注册；
  3. [SettingsView.swift](../apps/ios-healthbridge/HealthBridge/UI/SettingsView.swift) 快捷指令引导补充“打开常用 App 时”触发选项及“请勿上滑关闭 App”简短提示。
- **门禁影响**：**不修改 `Info.plist`、不修改 `scripts/p5_acceptance.py` 框架白名单**，P5 静态门禁零放宽。

### Phase 2 一次性后台补传

2026-12-13 机主批准提前启用，三晚现场验收保留。详见 [ADR 0012](decisions/0012-ios-event-driven-background-sync-v1.md)。

- 仅个人密文中转（含家庭配对）可申请。观察者因锁屏留下待补标记、后台单轮有残留，或前台采集结束时仍有积压，使用同一个系统任务标识。读取在本轮第一批入队前中断也属于待采集。没有积压、仅等当轮 A2、仅遇到占用时不申请。
- `OneShotRefresh` 查询已有请求，有则保留原时间。新请求最早在 15 分钟后执行，实际时间由 iOS 决定。并发申请合并，成功提交或提交失败在“同步记录”中只记一次，均不计作上传。暂停、断开、删数、切换模式及采集排空时撤销。前台轮询完成最后一批上传时，若无待读取或待解锁工作也撤销。以最终队列快照判断是否排空，后续回执请求限流不影响撤销。仅上传不能清除待解锁标记。
- App 启动时注册处理器。系统投递后重查资格，运行 `runBackgroundSync(trigger: .backgroundAppRefresh)`，沿用单轮预算及关库屏障。过期取消同一任务，完成后只回报一次，不由刷新任务自身继续申请。
- 仅新增 `fetch` 和 `local.openhealthagent.HealthBridge.recovery`。P5 仅允许 [OneShotRefresh.swift](../apps/ios-healthbridge/HealthBridge/Sync/OneShotRefresh.swift) 导入 `BackgroundTasks`。

---

## 7. 代码改动清单与契约/门禁影响

| 文件路径 | 阶段 | 改动摘要 |
| :--- | :--- | :--- |
| [HealthBridge.entitlements](../apps/ios-healthbridge/HealthBridge/HealthBridge.entitlements) | Phase 1 | 新增 `com.apple.developer.healthkit.background-delivery = true` |
| [HealthDataCatalog.swift](../apps/ios-healthbridge/HealthBridge/HealthKit/HealthDataCatalog.swift) | Phase 1 | 新增 `BackgroundSentinel` 与按组哨兵映射（SSOT） |
| [HealthSelectionStore.swift](../apps/ios-healthbridge/HealthBridge/Persistence/HealthSelectionStore.swift) | Phase 1 | 新增派生标记 `backgroundDeliveryEligible` 及 `clear()` 清理 |
| [HealthStoreAdapter.swift](../apps/ios-healthbridge/HealthBridge/HealthKit/HealthStoreAdapter.swift) | Phase 1 | 扩展协议支持 `HKObserverQuery` 执行/停止与 `enableBackgroundDelivery` / `disableAllBackgroundDelivery` |
| [HealthKitReader.swift](../apps/ios-healthbridge/HealthBridge/HealthKit/HealthKitReader.swift) | Phase 1 | `queryChanges` 统一将 `HKError.errorDatabaseInaccessible` 转为 `CancellationError` |
| [RelayPhoneController.swift](../apps/ios-healthbridge/HealthBridge/Persistence/RelayPhoneController.swift) | Phase 1 | `collectWithProgress` 增加可配置参数 `maxPagesPerType: Int = 10`（后台传 `1`） |
| `HealthBridge/Sync/BackgroundDeliveryCoordinator.swift`（规划新增） | Phase 1 | 观察者注册/反注册、2 秒防抖合并、`beginBackgroundTask` + 20s 软截止、Exact-Once 收尾器 |
| [HealthBridgeApp.swift](../apps/ios-healthbridge/HealthBridge/App/HealthBridgeApp.swift) | Phase 1 | 新增 `@UIApplicationDelegateAdaptor` 冷启动注册；新增 `runBackgroundSync(trigger:)` 共用信封；修复前台接管竞态与 `.background` 闲置关库 |
| [AppModel.swift](../apps/ios-healthbridge/HealthBridge/App/AppModel.swift) | Phase 1 | 接入共用后台信封；在配对激活/改组/暂停/恢复/断开/删数/切模式时同步订阅或反注册 |
| [SettingsView.swift](../apps/ios-healthbridge/HealthBridge/UI/SettingsView.swift) | Phase 1 | 快捷指令引导补充“打开常用 App 时”触发建议与不强杀提示 |
| `HealthBridgeTests/BackgroundDeliveryTests.swift`（规划新增） | Phase 1 | 覆盖防抖合并、Exact-Once 回调、关库先后顺序、锁屏瞬态错误、前台接管竞态、全路径反注册、合成模式零注册 |
| [Info.plist](../apps/ios-healthbridge/HealthBridge/Info.plist) / [p5_acceptance.py](../scripts/p5_acceptance.py) | 仅 Phase 2 | 仅 Phase 2 触发时新增 `UIBackgroundModes: [fetch]`、`BGTaskSchedulerPermittedIdentifiers` 与 `BackgroundTasks` 白名单 |

---

## 8. 测试与真机验收矩阵

### 8.1 自动化单测与静态门禁（实施阶段必跑）
1. `python3 scripts/p5_acceptance.py` 与 `PYTHONPATH=scripts python3 -m pytest scripts/test_p5_acceptance.py -v`（确保 Phase 1 零放宽通过）。
2. `xcodebuild test`（覆盖新增 `BackgroundDeliveryTests` 与既有全量 `HealthBridgeTests`）：
   - 多哨兵 2 秒内并发到达 → 仅触发 1 次 `runBackgroundSync`，全部 `completionHandler` 均在 `closeProtectedStores()` **之后**恰好调用 1 次；
   - 锁屏唤醒（`isProtectedDataAvailable == false`）及采集中途触发 `HKError.errorDatabaseInaccessible` → 立即收尾回调、不写 `relayLocalIssue` / `personal-sync-metadata.json`、不前移受锁类型 anchor；
   - 后台信封执行期间 `relayForegroundActive` 变为 `true` → 不关闭存储，信封结束后自动置 `pendingForegroundSync = true` 并触发前台完整同步；
   - 20 秒软截止 / `expirationHandler` 触发 → 取消在途任务、关闭存储、释放全部 `completionHandler` 与 `endBackgroundTask`；
   - 暂停 / 断开 / 删除本机数据 / 切换 `synthetic` → 触发 `disableAllBackgroundDelivery` 并停止全部活查询；
   - 后台模式分页严格上限每类最多提交 1 页（超限同锚点折半缩页后立即停止并标 `hasMorePages = true`，绝不提交第 2 页）、上传严格上限 8 请求、不进入 8 轮回补。

### 8.2 真机高区分度实测（Phase 1 和一次性补传验收）
`enableBackgroundDelivery` 在模拟器无效，必须在免费 Personal Team 签名的实体 iPhone 上完成以下 5 项实测：

| 编号 | 实测场景 | 观察手段（事实源） | 通过标准 |
| :--- | :--- | :--- | :--- |
| **L1** | **真机过夜 3 晚 + 晚间活动/训练就绪**（佩戴 Apple Watch，App 退回桌面不打开前台、不强杀；含白天/傍晚步数与至少一次训练） | Mac SQLCipher 仓库查询批次入库时间与样本 `end_time` 差值 | 3 晚均在次日首次解锁后、`morning_end`（`10:30`）前自动满足 `has_sleep_today && has_recovery_today`；当日晚间在 `evening_end`（`22:00`）前存在最新活动/训练快照；日均唤醒次数正常、系统电池面板无异常耗电 |
| **L2** | **锁屏冷启动唤醒 + 强杀后快捷指令自愈**（① 锁屏态产生新样本；② 用户上滑强杀 App 后触发「打开常用 App」快捷自动化） | 设备控制台脱敏 OSLog + UI 状态 + 解锁后 Mac 入库 | ① 锁屏唤醒正常回调 completion 且不产生 `relayLocalIssue` 红条，解锁获得执行机会时补传，否则由后续哨兵补齐，分开记录申请、执行、上传和入库；② 强杀后经快捷自动化可自动冷启动并恢复后续后台订阅 |
| **L3** | **前后台竞态与关库**（后台同步进行中打开 App，结束后再切回桌面并锁屏） | Xcode Organizer 崩溃日志 / 设备日志 + UI 同步进度 | 前台完整同步正常接管不被吞掉；锁屏及复开后零 `0xdead10cc`、零 SQLite I/O 错误 |
| **L4** | **全路径反注册与正对照**（分别测暂停、断开、删除本机数据、切 `synthetic`、切直连；每组前后均设已注册正对照确认唤醒恢复） | 设备 OSLog | 正对照可稳定被 `healthd` 拉起；执行上述 5 类状态切换后写入新样本，App 不再被拉起；取消暂停/重配激活后恢复拉起 |
| **L5** | **升级首启初始化、覆盖重装与 7 天过期感知**（① 旧版已配对升级后首次打开解锁；② 已注册版 Xcode 覆盖重装不打开 App；③ 模拟 7 天过期断更） | 覆盖安装后静默观察 + Mac 端告警 | ① 旧版升级首启自动完成镜像初始化与首次注册；② 已注册版覆盖重装不打开 App 仍可被后台拉起；③ 模拟断更后 Mac 端 `missing_data_reminder` 正常触发 |

---

## 9. 与 Advisor 研讨收敛记录

本方案在定稿前与只读 `Advisor`（`claude-opus-5-5`，`high`）完成单线架构评审，关键收敛与取舍留痕如下：
1. **采纳 — 复用既有快捷指令后台通路为统一信封**：`Advisor` 一手指出 `SyncHealthDataIntent`（`openAppWhenRun = false`）已具备后台单轮上传能力，避免了另起一套独立后台状态机的过度设计，并顺带暴露了现有快捷指令结束未关库与切前台被 `isBusy` 吞同步两处存量缺陷。
2. **采纳 — 删除 v1 硬编码时间窗、本机冷却与自建电量/发热门控**：按“反过度校验”原则审计后，确认冷却门控会因强制调用 `completionHandler` 而丢弃紧随到达的 HRV/RHR 事件，改为先测 Phase 1 真实日唤醒频次再按数据决策。
3. **采纳 — Phase 1 不碰 `Info.plist` 与 `p5_acceptance.py` 白名单，Phase 2 条件启用 `BGAppRefreshTask`**：先以最小门禁改动验证核心价值，避免无实证引入 `BackgroundTasks`。
4. **已联网核实并细化两项细节**：
   - 已核对 Apple 官方文档原文确认 `HKObserverQueryCompletionHandler` 连续 3 次未调用即停发后台更新，以及 `0xdead10cc` 与 Class A 挂起关库机理；
   - 结合 `docs/catalog.yaml` 现有规则（`docs/superpowers/**/*.md` 已归类为 P5 历史文档），将本设计文档落于 `docs/ios_background_auto_sync_design.md`（`kind: design`），避免与 P5 历史目录分类冲突；同时在共用信封外保留 `SyncHealthDataIntent` 的既有 `isFamilyRelay` 提示守卫并补充 `.background` 闲置关库。
