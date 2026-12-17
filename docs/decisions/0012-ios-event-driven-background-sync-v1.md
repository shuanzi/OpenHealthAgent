# 0012 iOS HealthBridge 事件驱动后台自动同步 v1

> **状态：ACCEPTED（机主于 2026-12-10 批准 Phase 1 实施，2026-12-13 批准提前启用一次性补传）**。本决定不改变既有 P5 历史验收记录或线上中转协议，实际执行与真机验收状态统一维护于 [STATUS](../STATUS.md)。详细架构、状态机、代码改动点与真机验收矩阵见 [iOS 事件驱动后台自动同步设计方案](../ios_background_auto_sync_design.md)。

2026-12-10，机主批准针对 iOS `HealthBridge` 在保持免费签名、低功耗与高安全保护边界下实现无感后台自动增量上传的 Phase 1 实施与真机验证路线。

## 适用范围与关系

本决定补充 [ADR 0009](0009-family-single-db-and-personal-agent-v1.md) 第 1 条（免费签名下的 iOS 自动化同步能力）并支撑 [ADR 0011](0011-agent-daily-schedule-wakeup-v1.md) 晨昏与周一复盘的数据就绪率：

- **仅作用于 `personal` 密文中转模式（含家庭模式与个人单人中转）**。
- **不改变既有红线**：`HealthKit` 严格只读（空 share 集合、无写入调用）、`synthetic` 合成模式禁止访问任何 HealthKit 或注册后台观察者、冻结的 P5 本地直连模式保持不变、零明文 Relay 线上协议（`oha-relay-v1` 与 A1/A2 确认语义）不变、本机存储维持 Class A（`FileProtectionType.complete` / `SQLITE_OPEN_FILEPROTECTION_COMPLETE` / `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`）不降级。
- **明确否决的路线**：不采用任何伪常驻保活手段（静音音频、持续定位或基站位置变更），不采用依赖 `$99/年` 付费账号的 APNs 静默推送，不采用 `BGProcessingTask` 夜间历史回补，也不在当前阶段引入后台 `URLSession`（避免降级待传密文文件保护级别）。

## 决定

1. **采用系统事件驱动唤醒，继续使用免费 Apple Personal Team 签名。**
   放弃“应用进程后台常驻”，改为由 iOS 系统 `healthd` 守护进程代为监听 HealthKit 样本变化并按需唤醒 `HealthBridge`。经核验本机当前 Personal Team 描述文件（`iOS Team Provisioning Profile`），Apple 已自动签发 `com.apple.developer.healthkit.background-delivery = true`，无需开通 `$99/年` 付费开发者账号；仍需通过 Phase 1 实体真机过夜实测确认 `healthd` 对免费签名 App 的实际后台唤醒表现。
2. **抽出单一共用后台信封（`ProtectedAppHost.runBackgroundSync(trigger:)`）。**
   现有 `AppIntents` 快捷指令（`openAppWhenRun = false`）已是后台单轮通道，不另起独立后台状态机。由共用信封统一承接快捷指令、`HKObserverQuery`、解锁补传及一次性 `BGAppRefreshTask`，统一管理启动准备、后台分页预算（每类型单次最多 1 页 / 100 条、单轮最多 8 次 HTTP 请求、不跑多轮历史回补、不等待当轮 A2 回执）、受保护存储关闭与前台交接，顺带修复现有快捷指令路径的两处存量缺陷（结束未关闭 SQLite、后台运行期用户打开 App 时前台完整同步被 `isBusy` 吞掉）。
3. **哨兵订阅以 `HealthDataCatalog` 为唯一事实源。**
   不在 24 类指标上全量注册后台投递，而是在 `HealthDataCatalog` 中为各核心组定义静态哨兵映射（`.sleep`：`sleepAnalysis` `.immediate`；`.activity`：`workoutType` `.immediate`、`stepCount` `.hourly`；`.heart`：`restingHeartRate` 与 `heartRateVariabilitySDNN` `.hourly`；`.body`：`bodyMass` `.hourly`；`.optionalEnhanced` 不单独设哨兵）。其中 `stepCount` 等 `.hourly` 哨兵承担解锁后的可靠心跳，`.immediate` 哨兵用于缩短睡眠与训练延迟。唤醒后做 2 秒防抖合并，统一扫描全部已选组增量游标。
4. **v1 严守反过度设计与反过度校验：不加硬编码时间窗、本地冷却与自建电量/发热门控。**
   - iOS 端不持有 Mac `member_agent_schedules` 配置，禁止硬编码晨昏时间窗（防违背单一事实源与反僵化）。
   - v1 不加 30/45 分钟本机冷却窗与自建低电量/发热拦截：`healthd` 已对连续指标限频为 `.hourly` 且系统自带电量/热调度；过早引入冷却会在调用 `completionHandler` 后消费掉紧随其后到达的 HRV/RHR 事件，推迟晨间就绪。仅当 Phase 1 真机实测出现异常高频唤醒（例如 > 30 次/日）时，再凭实测数据增补节流。
5. **强约束收尾顺序、瞬态锁屏处理与显式反注册。**
   - 每个 `HKObserverQuery` 回调的所有出口（正常、锁屏、暂停、配对失效、超时取消）必须**恰好调用一次 `completionHandler()`**，且严格在非前台态 `closeProtectedStores()` **之后**执行（规避 Apple 文档规定的“连续 3 次未回调即永久停发后台更新”，并防止挂起态持有 Class A SQLite 句柄引发 I/O 错误、`0xdead10cc` 或热日志残留）。
   - `HealthKitReader` 统一将 `HKError.errorDatabaseInaccessible` 映射为瞬态 `CancellationError`，不再持久化写入 `collectionFailure` / `relayLocalIssue` 红条错误。
   - 暂停同步、断开连接、删除本机数据、切换至 `synthetic`/直连模式，或后台信封内发现配对已失效时，必须显式调用 `disableAllBackgroundDelivery` 并停止活 `HKObserverQuery`，避免 `healthd` 持久注册持续空拉进程。
   - 2026-12-12 机主要求排查后台额度和持久记录触发结果，补充原仅记脱敏 `OSLog` 的决定。允许在本机 Class A、排除备份的文件中保留最近 100 条脱敏同步记录。锁屏时仅在内存中暂存，解锁后补写，绝不以 `UserDefaults` 保存唤醒时间。删除本机数据时一并清除。实际入库仍以 Mac 账本为准。
   - 2026-12-12 补充注册结果和锁屏补传。系统注册结果、进程启动状态、通知合并次数与同步占用来源仅进上述受保护日志。订阅资格的单键状态可表示待解锁补传，随撤订清除。解锁获得执行机会时复用后台预算，活跃前台仍由前台同步接管。
   - 2026-12-13 锁屏快捷指令沿用同一补传机制，保留家庭配对限制。观察者直接报告数据库受保护也记待补传。退后台时记录本进程正在监听和已确认注册的数量。低电量模式、后台刷新可用性与受保护数据可用性只进受保护日志，不控制执行。系统日志只增加不含样本信息的观察者到达标记。
6. **两阶段落地与门禁变更边界。**
   - **Phase 1（优先实施与真机验证）**：仅在 `HealthBridge.entitlements` 新增 `com.apple.developer.healthkit.background-delivery = true`，**不修改 `Info.plist` 的 `UIBackgroundModes`，也不修改 `scripts/p5_acceptance.py` 的框架导入白名单**；同时保留并完善现有快捷指令引导（补充“打开常用 App 时”触发选项，作为用户上滑强杀 App 后的自动复活手段）。
   - **Phase 2（一次性补传）**。仅在后台单轮或前台采集后仍有待传、待采集或锁屏待补工作时，申请一次系统刷新。仅查回执、任务占用和刷新自身不触发续排。清空积压或撤销资格时取消请求。`Info.plist` 只增加 `fetch` 与唯一的补传标识。P5 对 `BackgroundTasks` 的导入许可只覆盖 `HealthBridge/Sync/OneShotRefresh.swift`。

## 审批与验收边界

- 2026-12-10 机主已批准按本决定推进 **Phase 1** 实施；Phase 1 源码、单元测试与 P5 静态门禁通过后，仍须通过实体 iPhone 过夜 3 晚及锁屏/竞态/反注册真机实测，方可将整包验收记为 `PASS`。
- 2026-12-13 机主根据真机长时间无上传、后台单轮后仍有待传以及前台中断积压，批准提前启用一次性补传，替代原先等三晚实测后才能启用的条件。三晚与 L1–L5 仍是现场验收要求。系统接收申请、实际执行、成功上传与 Mac 入库分开判定。
