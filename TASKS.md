# iOS 与 Mac 客户端整理

## 顶层目标与验收

在 `refactor/code-clean` 的 `8cf23671af31fd596c2c2e965d7473355f062a91` 上减少每日页重绘和趋势图构建时的重复工作。保留展示、隐私与数据契约，服务端已有改动不在本轮范围内。两端用相同合成输入对照各自基线，检查结果一致性和优化编译下的耗时中位数。无需人工前置项。

本会话原生 Codex 独立审查者 `reviewer` 完成初始计划与 T03 补充计划审查。已采纳历史图刷新与失效场景的验收建议，补充计划未发现问题。

## 任务清单

### T01 [x] iOS 每日日期展示与本机历史图

- 依赖无。范围为 `apps/ios-healthbridge/HealthBridge/{HealthKit/DailyHealthReader,UI/DailyModels,UI/DailyHealthView}.swift` 及 `HealthBridgeTests/DailyHealthTests.swift`。
- 集中日期格式与周历计算，减少重复创建格式化器。分离历史数据读取和图表显示，避免每个柱子重复扫描，当前值更新不重读历史。保留 60 天边界、取消、锁屏清除、读取组和缓存代际隔离。
- 验收用 `make ios-healthbridge-check`、跨时区与跨日测试、周历日期格式化对照。验证当天值变更时不重读历史，锁屏或切换读取组后在途结果不能回填。
- 历史图复用视图时，旧指标或旧授权的读取可能晚于切换完成。沿用已有读取权限、取消和缓存代际检查，并在显示时匹配请求，避免错显。每次图表刷新只比较日期、日历、指标和代际，读取最多六天，不增加网络操作。失效时仅暂时清空该图，新请求完成后恢复。接受短暂空白来保护记录，不改变读取授权或持久化。
- 主控在同一工作树完成。六个时区 330 行日期输出与原版相同。全量模拟器 538 项单测中 532 项通过（含每日模块 33 项），48 项界面测试中 44 项通过。共 10 项需真机或专用构建，零失败。P5 的 182 项测试及静态验收通过。独立 reviewer 模式一第 1 轮 PASS，差异指纹 `a499c12808fd`。审查 1/3，合流失败 0/2，阻断 0/2。

### T02 [x] Mac 本地日历与趋势图投影

- 依赖无。范围为 `apps/macos-openhealth/Sources/OpenHealthMacCore/{ChartSeries,LocalDay,DesktopDisplay}.swift` 与 `Tests/OpenHealthMacTests` 下相关测试。
- 分离本地日历和图表职责，减少日期重复解析、加锁和中间数组。保持 0001 至 9999 年前推公历、非法日期拒绝、排序、缺项断线、零值、坐标与摘要语义。
- 验收用 `swift test --package-path apps/macos-openhealth`（Debug 和 Release）、日期边界与稀疏序列测试、趋势图及时间戳对照。
- 保留输入必须为有效公历日期且格式为 YYYY-MM-DD 的现有校验。时间戳、趋势点和范围查询均用同一规则，每次只按固定宽度解析一次。误判会导致时间显示或断线出错，用首尾年、世纪闰年、1582 年、非法字符和旧版输出对照防止放宽或收窄，不引入新的拒绝策略。
- Debug 复测发现周报筛选异步加载趋势与列表断言存在竞态，复用测试中的请求同步机制，分别核对列表及周趋势请求。修复后连续 20 次通过。
- 主控在同一工作树完成。Debug 与 Release 各 264 项零失败，含临时 SQLCipher 后端。另用 Python 标准库核对 3,652,059 个有效日与 307,545 个无效日，均一致。独立 reviewer 模式一第 1 轮 PASS，差异指纹含新增文件 `55a8e7e70a39`。审查 1/3，合流失败 0/2，阻断 0/2。

### T03 [x] iOS 手机队列的文件属性查询

- 依赖无。全量模拟器测试中，395 条合成积压测试耗时 72.281 秒，采样显示大量时间用于逐条构造完整文件属性字典。范围为 `packages/relay-security/Sources/RelayPhone/PhoneFiles.swift` 和同包 `Tests/RelayPhoneTests/PhoneOutboxTests.swift`。复测另核对 `apps/ios-healthbridge/HealthBridgeTests/RelayAppTests.swift` 中挂载后重开队列用例。
- 只取文件类型和长度时复用现有 Darwin 接口，不再构造全部属性。每次读、枚举和容量核算都保留实时检查，不缓存文件状态。继续拒绝符号链接、非普通文件、越界尺寸和读取长度变化，区分不存在与不可读。误拒会使同步暂时不可用，误放可能读到错误文件，保持原有失败语义。文件保护验证、持久化、加密与同步顺序均不动。
- 验收用 `swift test --package-path packages/relay-security`、文件边界用例、相同 iOS 模拟器的积压测试和 `make ios-healthbridge-check`。对照合成队列入队耗时。
- 主控已实现。新增文件边界测试先在原版通过。改动后 Swift 包 Debug 和 Release 各 98 项通过。模拟器复测中三条积压测试加快，两项队列界面用例通过，前台唤醒测试曾超时。追踪确认旧批次已全部上传，随后前台采集从测试数据源新增第 62 批，因当轮请求配额已耗尽而未能上传。改用无新样本的既有数据源，等视图挂载后再重开，保留清空断言和 30 秒时限，新增核对 61 批均待回执。修复后连续 10 次通过。
- 重新编译后的 `python3 scripts/m4_local_build.py ios-test -only-testing:HealthBridgeTests` 最终复测 538 项，532 项通过，6 项真机专用跳过，零失败。队列相关的离线重试与历史补传界面测试均通过。独立 reviewer 模式一第 1 轮 PASS，差异指纹 `67e9a5ea6df6`。审查 1/3，合流失败 0/2，阻断 0/2。

## 性能验证

同一台 Apple Silicon Mac 使用 `swiftc -O` 编译基线和当前源文件中的对应实现。合成输入交替执行 7 轮，表中为每轮单次均值的中位数，单位为毫秒。核对返回内容、日期及校验和。只测列出的计算或读操作，未测真机帧率。

| 操作 | 基线 | 当前 |
| --- | ---: | ---: |
| 每日页周历一个日期键、一个标题及七组日号与辅助标签 | 1.912 | 0.010 |
| 倒序 365 个趋势点，每 17 个有一个缺项，含图表索引和摘要 | 41.420 | 0.395 |
| 解析 100 个含小数秒和时区的时间戳 | 16.466 | 0.427 |
| 400 个 1 KiB 队列文件逐个查询大小并读取 | 46.756 | 7.744 |

另在同一 iPhone 模拟器上对照 Debug 测试的单次耗时。两轮都使用本次每日页代码，前者在优化文件读取前编译，后者使用最终版本。以下用例代码未变，时间包含合成记录准备、模拟同步和断言，不代表真实网络或设备速度。

| RelayAppTests 用例 | 优化前（秒） | 优化后（秒） |
| --- | ---: | ---: |
| `testHistoricalBackfillModelStopsAtQueueWatermarkAndShortcutReportsUploadFailure` | 72.281 | 14.576 |
| `testQueueWatermarkOnlyBlocksExplicitBackfillForManualAndShortcut` | 95.265 | 18.514 |
| `testRescanModelUsesEightRoundsAndWatermarkWhileShortcutKeepsOneRoundAndBusyGuard` | 81.942 | 17.972 |

## 集成

三个客户端条目均已完成，独立 reviewer 的整体架构静态审查未发现跨条目问题。已将本计划登记到 `docs/catalog.yaml`，`make docs-check` 和 `git diff --check` 通过。服务端清理单独提交于 `f64d25c`，客户端验证期间服务端差异指纹保持为 `2007d28bd9de`。
