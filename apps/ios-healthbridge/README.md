# iOS HealthBridge

> 本文保留原本地直连与 RM4 合成中转说明。PD-S1 个人只读 HealthKit 中转使用独立存储和配对，已于 2026-11-29 完成主力真机个人最小验收（真实自然零值维持 `NOT_OBSERVED` / `PARTIAL`）。FM2、PR #63 现场状态与项目发布限制统一见 [STATUS](../../docs/STATUS.md)。

HealthBridge 是 iOS 17.0+ 的本地优先采集器。它按组请求四类核心 HealthKit 读取权限，将增量数据写入本机受保护 Outbox，并使用 HMAC 发送到用户明确配置的本地 `health-server`。

它不是医疗诊断产品，不写入 HealthKit，不请求暂缓敏感数据，也不上传 telemetry。旧直连不连接云端；中转模式只访问用户经本地核对并固定的 relay origin，云端仅接收密文与最小元数据。

阶段沿革：P0 时本目录不包含业务实现；当前 P5 才加入下述 iOS App、测试与验收入口。

## 家庭健康仓库首次设置

欢迎页选择「扫码加入家庭健康仓库」。先选择并请求 Apple 健康读取权限，四组默认全选。然后扫描机主 Mac 上的邀请二维码，或粘贴邀请码。确认连接前，可接受或收窄 Mac 提供的本人分析范围，也可选择仅同步；简报默认关闭，只有两端同意、全部五组可见且未隐藏评分时可接收。明确点击「确认连接并发送回码」后，带在线信箱的邀请会加密发送同一份设备回码，在前台等待机主核对一次六位短码。手机验证 Mac 的激活签名后自动开始首次同步。退出配对页或切到后台会暂停轮询，返回后继续使用同一份待配对回码。

在线投递暂不可用时，App 会展开设备回码二维码、系统分享、复制和手动确认。只含离线邀请的二维码也直接使用这条路径。机主在 Mac 核对并确认后，在手机点「Mac 已确认，开始同步」。设备回码可以通过隔空投送等系统分享渠道传给机主。

同步页显示读取、加密发送和 Mac 收妥三步。收到 Mac 入库回执后可根据卡片配置「连接充电器」或「起床闹钟停止」自动化。若首次检查没有可读的新记录，仍可配置自动化。设置中的「自动同步快捷指令指引」可随时打开。快捷指令使用既有同步入口，锁定时如无法读取受保护数据，请解锁后再试。

## 每日健康

进入家庭模式的「每日」页，可切换近 60 天的日期，查看本机已选组的可见记录和时间线。点右上角「…」可修改读取范围、隐藏评分、管理 Mac 分析授权。切日不会发起同步或回补。未开启分析或结果过期时，本机记录仍可查看。

切换底部标签后再回到「每日」，会保留所选日期。首页和七日图按需复用本机内存中的 Apple 健康记录，今天最多复用 60 秒，之前七个自然日最多复用 15 分钟。补录或更正后，可在「每日」首页下拉刷新所选日期。锁屏导致受保护数据不可用、切换读取范围或断开配对时会清空这些记录，退出进程后也不保留。

准备度、建议、健康趋势和本周进度由 Mac 生成。每部手机需[单独授权](../../docs/deployment/family_warehouse_and_agent_runbook.md)，可随新版家庭连接邀请一次确认，也可保留现有配对后独立开通。当前分析从签发起最多离线可用 48 小时。跨日后若新分析尚未发布，请回到原日期查看原结果。简报默认关闭。

已配对时，在 Mac「家庭与管控」找到这部手机，点「每日健康 → 生成本人设备授权码」，用手机「每日 → … → Mac 分析授权」扫描。请保留现有配对。「设置 → 扫描 Mac 连接或授权码」共用入口识别家庭连接码与独立分析码。误扫家庭码会提供家庭连接入口，保留已有配对；重配须由用户明确断开。若设备已撤销，按[原设备重新配对流程](../../docs/deployment/family_warehouse_and_agent_runbook.md#33-已撤销设备保持原-device_id-重新配对)恢复同步，新版邀请可同时选择本人分析。配对码含凭据，请勿截图或转发。

## RM4 合成中转模式

首次设置在「其他连接方式」中选择“配置密文中转（仅合成数据）”，无需系统健康授权。它使用 `RelayPhone` 共用库与独立 Outbox/checkpoint，不读取个人 HealthKit。A1 云端收件保留原始批次；只有经验签的 Mac A2 才清理。界面区分待上传、等待 Mac、Mac 已入库与需处理，分析更新时间暂不可用。

本机可信公钥配对、上传凭据更换、断开/删除与本地验证步骤见 [RM4 runbook](../../docs/deployment/relay_phone.md)。旧模式的设备地址规则、202 完成语义不用于中转模式。当前签名 iPhone 保护/后台与真实数据接入仍待验收，不能以本轮自动测试代替。

## PD-S1 个人只读中转模式

首次设置在「其他连接方式」中选择“配置个人密文中转（只读 Apple 健康）”，默认选中活动与运动、睡眠、心率与体能，可另选身体指标。点击“前往系统授权”会执行只读 HealthKit 授权请求，再进入个人 Mac 配对。请求完成状态不代表系统透露了每类读取许可；没有可见数据时不将其当作零值。

个人数据使用 `personal-relay/` 内的独立配对、checkpoint、Outbox、加密结果缓存与 `personal-sync-metadata.json`，并要求具备结果能力的 v2 配对文件。另一中转模式仍有本机身份或未确认批次时，必须先清除本机数据，再使用个人 Mac 的独立 warehouse 配对文件。根目录受保护的 `relay-mode-warehouses.json` 持续记录仓库归属模式；即使清除了原模式，也不能将该模式曾用的 warehouse 改用于另一模式，同模式内可清除后重配。断开会移除当前连接的上传凭据，并隐藏、清除本机展示的结果缓存，同时保留原归属 owner、未确认 Outbox 与 A2 锚点，重连同归属后可继续。“清除本机数据”同时清理两个中转模式、旧直连存储与读取范围记录，并保留上述防串库台账。清理不代表云端或 Mac 数据已删除。

信任边界：PD-S1 保持既有 `oha-relay-pairing-v2` 线协议不变，其中不含模式字段；本机台账拦截同一设备历史见过的仓库跨模式复用，并对空对象或损坏台账拒绝继续配对。全新安装、重装后首次见到的 v2 仓库，以及升级前已清空历史的旧版实例，其模式归属依赖 Mac 侧个人配对流程与配对页的人工指纹核对。

首次准备个人配对时记录固定的近 14 天起始日期，同一配对跨重启复用该日期。每次同步每种类型最多处理 10 页；不足一页时提前停止，取消、容量或批次大小失败不会前移失败页的读取位置。同步由前台、手动操作或网络恢复触发，不承诺首次解锁前的后台同步。

已激活的个人或家庭中转可在设置中选择「补同步历史数据」：近 30 天、90 天或 120 天（推荐，完整覆盖长寿双窗）。仅扩展到更早起点时重置读取游标，保留删除索引与加密队列；选择已覆盖窗口不会重读，进行中的回补从原位置继续。已同步记录会自动跳过或按身份去重，跨时区不重映射已有对象，删除仍使用原快照。仅用户启动的历史回补采用前台手动最多 8 轮预算与 400 批未确认水位；普通增量、前台自动触发和快捷指令保持单轮，快捷指令会说明剩余历史分页。中断或写入失败后的已保存请求可在下次同步恢复，全部分页读完回到增量读取；暂停、重试和等待 Mac 确认分别提示，批次上传/A2 与历史读取进度分别显示。

iOS 27 起且构建满足 `#if compiler(>=6.4)` SDK 编译期门控时，个人数据中转会只读查询系统限制的历史读取起点，并在设置页提示；当前窗口早于受限起点超过 1 小时时，同步页也会提示。检测仅保留在内存，独立异步调度，不等待或阻塞采集、上传、回执与重扫；暂停同步时仍可刷新，锁屏会取消查询并清空摘要，解锁后在前台或设置页重新刷新。旧 SDK/旧系统返回空提示，检测失败也不阻塞同步；权限摘要变化会撤销旧的覆盖提示，保留错误或已保存请求提示。若系统「健康 → 头像 → App → HealthBridge」此前选择「过去 30 天」，请改为「所有已记录的数据」，返回「设置 → 补同步历史数据」点击并确认「重新扫描当前窗口」。重扫保留原窗口起点、配对、不可变快照和本机队列，仅重置读取游标；已有记录自动跳过，中断可继续，沿用手动回补预算、上传限速及 Mac 入库确认规则。

普通分页未读尽时显示「还有数据待读取」，失败按类型显示脱敏诊断。三阶段实时主卡展示实际请求起点、扫描类型计数、上传 A1 和 Mac 入库 A2；读取未结束时只报批数，读尽后才展示本次打开 App 后发起的同步进度，冷重启回到持久队列与三步状态。前台以有界片连续排空，遵循中转合同每设备 upload 角色每分钟最多 60 次请求（POST、状态 GET 与结果 GET 共用）及全局 429 Retry-After 退避；A2 仍依赖 Mac 拉取和 60 秒回执冷却，不承诺固定耗时。快捷指令与网络恢复路径仍为整个操作单轮最多 8 请求，不改变上述采集预算、水位或 A1/A2 保留规则。

状态页显示“密文中转 · 个人健康数据（只读）”，结果页显示“个人日汇总快照（步数与睡眠）”；零步、零睡眠与缺项分别显示为 `0 步`、`0 小时` 和 `暂无数据`。合成入口、原路径和“合成日汇总快照”保持原行为；RM5 合成 USB 与观察工具只在合成模式生效。`relay-personal-ready` 是不访问真实 HealthKit 或网络的内存 UI 场景。

## 受保护 SQLite 状态存储与异步启动（PR #63）

`HealthStateStore` 将 anchor 与快照按需存于 `health-state.sqlite`，使用系统 `SQLite3`、`SQLITE_OPEN_FILEPROTECTION_COMPLETE`、`DELETE` 日志模式、`0600` 权限和排除备份；不开 WAL。旧 `health-state.json` 一次性经过严格流式 RFC 8259 校验，保留每份快照 JSON 原始字节（含未知字段、数值字面及来源），在 staging 库提交后 `fsync` 并原子发布，再清理旧文件；迁移失败保留旧快照，绝不静默丢弃或伪装空库。

生产 `RFC3339Timestamp` 严格接受 ASCII 时间戳；历史删除墓碑只允许无损规范化（如 Unicode 十进数字转 ASCII、去单个尾换行、去超出九位的全零小数尾），不能截掉非零精度。无法规范化时保留原状态和读取位点。

`ProtectedAppHost` 先显示 `StoragePreparingView`，异步准备生产存储后才组装模型，避免冷启动主线程 I/O；有序 `AsyncStream` 单消费者处理保护事件并隔离过期准备结果。临时锁屏/受保护数据不可用保持准备态，真实损坏进入不可用态；不回退测试数据，也不建议把删除本机数据作为常规恢复。升级迁移、冷启动与锁屏恢复的真机长期观察见 [STATUS](../../docs/STATUS.md)。

## 三个核心页

当前界面沿用已选 Minna Bank 配色：同步、数据、设置三个 tab；亮黄只用于选中的导航文字。首次设置依次完成读取范围和连接验证。补充规则通过点击 info 展开，错误与破坏性确认保持可见。设置内保留暂停、更新连接、断开同步和删除本机数据。

数据格式不兼容或批次冲突时，失败队列保留且不自动重试。修复本地服务版本、配置或冲突后，点击“修复后重试”重新提交原批次；无需删除本机数据或更换设备标识。按钮旁的 info 提供恢复说明。回归结果见[PR #17 恢复入口修复](../../docs/evidence/ios_sync_recovery.md)。

十页原型映射、合成状态与本轮小屏/大字体验证见[SwiftUI 落地记录](../../docs/evidence/ios_minna_swiftui.md)。显式 `--ui-test-state` 可用状态包括 `onboarding`、`status`、`error`、`paused`、`processing`、`unavailable`、`slow-sync`、`authorization-error`、`pairing-error`、`removal-error`、`contract`、`conflict`。这些 fixture 只在内存中运行，不访问真实健康数据或网络；正常启动仍进入生产存储和 HealthKit 路径。

## RW4 本机清理

App 增加“断开同步”和“删除本机 bridge 数据”两个确认入口。断开保留待上传队列；删除会清空应用队列、anchor、配对和 Keychain secret，确认框明确未上传数据丢失。失败保持暂停并支持重试，远端凭据撤销与云仓库删除各自独立。具体边界见[本地安全 runbook](../../docs/deployment/rw4_local_security.md)。

本轮使用当前 iOS 26.4 iPhone 17 Pro 模拟器及 ad-hoc 签名运行单元测试，结果见[RW4 记录](../../docs/evidence/rw4_local_security.md)。下列 P5 固定环境命令保留原适用范围，当前签名 iPhone 仍需另行验收。

## 自动化验证

需要 Xcode、iOS 17.2 Simulator runtime 和名为 `iPhone 15 Pro` 的模拟器：

```bash
make ios-healthbridge-check
```

该命令运行 unit/UI tests、P5 scanner regression 和静态验收。`Makefile` 的 `ios-healthbridge-check` 绑定上述历史 iOS 17.2 模拟器；现代 Xcode 请使用下方 `xcodebuild` 入口并将 `-destination` 覆写为实际安装的 runtime/设备，不据此改写历史环境。当前 `p5_acceptance.py` 已对齐并通过真实 App 静态验收：核心量值目录仍严格等于冻结 13 项，另按 ADR 0010 P1 允许 9 项可选只读指标，并核对 `optionalEnhancedQuantityMetrics` 的 8 项量值键集（含条件赋值）。Apple import 白名单包含已批准的 `AppIntents`、`AVFoundation`、`Combine`、`CoreImage`（含 `CoreImage.CIFilterBuiltins`）及 `SQLite3`。仓库内 Relay 包的项目声明与 manifest 均通过核对后，仅 `AppModel.swift`、`RelayPhoneController.swift`、`HealthKitReader.swift` 可导入 `RelayPhone`/`RelaySecurity`，`FamilyPairingView.swift` 仅可导入 `RelayPhone`。scanner 继续拒绝 HealthKit store 别名写入、非空 share、dynamic identifier、未批准指标与框架、第三方 SQLite/GRDB 或其他未经授权的 package/binary/linker dependency、公网 literal/interpolation/拼接 origin，以及把测试目录 Swift 误加入 production Sources；受保护文件和排除备份的要求不变。单独执行方式：

```bash
xcodebuild test \
  -project apps/ios-healthbridge/HealthBridge.xcodeproj \
  -scheme HealthBridge \
  -destination 'platform=iOS Simulator,OS=17.2,name=iPhone 15 Pro'
PYTHONPATH=scripts python3 -m pytest scripts/test_p5_acceptance.py -v
python3 scripts/p5_acceptance.py
```

## 本地配对

P5 没有自动注册 endpoint。先在本地 `health-server` 配置同一组 device ID 和 secret，再在 App 的配对页输入：

- Mac 的 loopback、LAN、`.local` URL，或使用 **HTTPS** 的 `.ts.net` URL；真实 iPhone 必须使用其可访问的 Mac 本地地址。App 仅开启 ATS 的 `NSAllowsLocalNetworking`，不会放开任意明文网络；`.ts.net` 的 HTTP 地址会 fail closed。
- 已在 server 注册的 device ID。
- 对应 secret；App 验证成功后只把 secret 保存到此设备的 Keychain，不会回显。

首次采集必须同时满足“已完成配对”和“所有当前所选组都已请求读取权限”；两步可按任意顺序完成，先配对或新增尚未请求的选中组都不会提前读取 HealthKit。存在 pending/failed Outbox 时不能更换 device ID，避免用新身份上传旧设备 batch；同一 device ID 可安全更新本地地址或 secret。生产受保护存储初始化失败时 App 会进入不可用状态，不会回退到测试数据或继续授权、配对、同步。

仅用于明确的 dev/test 模式时，可按下面方式启动可从受信任 LAN 访问的 server。将示例地址、device ID 和 secret 替换为本地值，不要提交 secret：

```bash
export HEALTH_SERVER_ENV=dev
export HEALTH_SERVER_ENCRYPTION_MODE=plaintext
export HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE=true
export HEALTH_SERVER_DB_PATH=/tmp/openhealthagent-health.db
export HEALTH_SERVER_ALLOWED_DEVICES='{"iphone-main":"replace-with-local-secret"}'
PYTHONPATH=services/health-server python3 -m uvicorn health_server.app:app \
  --host 192.168.1.20 --port 8787
```

生产模式不得使用上述明文配置。只在受信任网络开放本地监听，并遵循 macOS 防火墙策略。

## 真实设备人工验收

需要 Apple Development signing、带 HealthKit capability 的真实 iPhone（iOS 17.0+）以及同一受信任本地网络。建议只使用少量核心数据：

1. 在 Xcode 为 `HealthBridge` 选择本地 Team，安装到真实 iPhone。
2. 启动已预注册 device ID/secret 的本地 `health-server`，完成 App 配对。
3. 按组选择活动与运动、睡眠、心率与体能或身体指标，并请求读取权限；确认系统没有出现 HealthKit 写入或暂缓敏感类型请求。
4. 触发一次手动同步，确认“本地待上传”和“服务待处理”分别显示。
5. 断开网络后再次手动同步，确认采集 batch 保留在本地 Outbox 且错误只显示脱敏分类。
6. 恢复网络，等待网络恢复触发或点击“立即同步/重试失败项”，确认待上传数收敛且同一 batch 不重复入库。
7. 暂停同步后确认不采集、不上传；恢复后再手动同步。

截至 2026-07-13，已在 iOS 26.5.2 真机使用 Apple Development Personal Team 完成签名安装与小数据同步人工验收。系统授权页仅包含四组核心读取类型，没有 HealthKit 写入或暂缓敏感类型；本地 server 配对、前台与手动上传、断网 Outbox 保留、恢复重试后未观察到重复入库、暂停与恢复以及脱敏同步状态均符合预期。验收记录仅保留状态与计数，不记录健康数值、设备标识、地址、Account/Team ID 或 secret。详见 [`../../docs/p5_acceptance_checklist.md`](../../docs/p5_acceptance_checklist.md)。

## 固定边界

- HealthKit share 集合始终为空；不存在 save/delete 等 mutation 调用。
- 默认 allowlist 仅含四组核心数据；临床记录、药物、检验、ECG 细节、血糖、血压、月经周期、心理健康问卷、症状和定位全部暂缓。
- 上传 endpoint 固定为 `POST /api/v1/mobile/ingest-batch`，状态 endpoint 固定为 `GET /api/v1/mobile/sync-status`。
- 配对只接受显式本地主机 URL；loopback、LAN 与 `.local` 可使用本地 HTTP，`.ts.net` 强制 HTTPS，重定向被拒绝。
- Outbox 和 HealthKit anchor/index 使用 complete file protection 并排除备份。
- P5 不注册 BGTask；同步触发仅限 App 前台、手动操作和 App 运行期间的网络恢复。

## 家庭健康仓库与快捷指令（ADR 0009）

[ADR 0009](../../docs/decisions/0009-family-single-db-and-personal-agent-v1.md) 在保持 Apple Personal Team 免费签名与 HealthKit 只读边界下新增家庭成员接入能力（详见[家庭仓库与 Personal Agent 契约](../../contracts/family_warehouse_and_agent_v1.md)与[家庭配置与 Agent 运行手册](../../docs/deployment/family_warehouse_and_agent_runbook.md)）：

- **引导与双向扫码配对**：引导页新增“连接家庭健康仓库”，经只读 HealthKit 授权后进入 `UI/FamilyPairingView.swift`，通过 `oha-family-pair-v1` 扫描或粘贴 Mac 邀请码、在本地 Keychain 生成独立 Ed25519 设备私钥并展示设备回码二维码与 6 位配对短码；支持已撤销设备保留原 `device_id` 重新配对。
- **家庭同步状态边界**：家庭模式继续保留受保护 Outbox、A1 云端收件与 Mac A2 确认释放计数，下线并隐藏 [0006](../../docs/decisions/0006-relay-phone-results.md) 的手机端业务结果回程展示。
- **快捷指令自动化入口**：`Intents/SyncHealthDataIntent.swift` 提供「同步健康数据」`AppIntent` 与 `AppShortcutsProvider`，复用主同步锁、受保护数据可用性检查、Outbox 与退避逻辑，供系统快捷指令自动化（如闹钟停止、充电或打开常用 App 时）调用；锁屏或受保护数据不可用时直接返回真实受限提示，不使用付费专属后台推送或共享 Keychain 组。

## 事件驱动后台自动同步 Phase 1（ADR 0012）

[ADR 0012](../../docs/decisions/0012-ios-event-driven-background-sync-v1.md) 与 [设计方案](../../docs/ios_background_auto_sync_design.md) 在保持 Apple Personal Team 免费签名、HealthKit 严格只读与本机 Class A（`FileProtectionType.complete` / `WhenUnlocked`）保护基线不变的前提下，为 `personal`（含家庭与个人单人）密文中转模式引入事件驱动后台增量同步（`synthetic` 合成模式保持零 HealthKit 读取，`synthetic` 与冻结的 P5 本地直连模式在干净态 `.clean` 下严格保持零后台观察与后台投递调用；直连模式保留原有前台/手动读取，若此前退出 `personal` 时撤订被中断而残留 `.disablePending`，则仅在冷启动或状态同步时补调一次反注册至 `.clean` 后归零）：

- **Entitlement 与零放宽边界**：Phase 1 仅在 `HealthBridge.entitlements` 增加 `com.apple.developer.healthkit.background-delivery = true`，不修改 `Info.plist` 与 `scripts/p5_acceptance.py` 框架白名单（`BGAppRefreshTask` 保留为 Phase 2 条件待定项）。
- **哨兵订阅（SSOT）与冷启动挂载**：`HealthDataCatalog.backgroundSentinels(for:)` 按组静态定义 6 项代表哨兵（`sleepAnalysis` 与 `workoutType` 为 `.immediate`；`stepCount`、`restingHeartRate`、`heartRateVariabilitySDNN`、`bodyMass` 为 `.hourly`；`optionalEnhanced` 不单设哨兵）。`HealthBridgeAppDelegate` 在 `didFinishLaunchingWithOptions` 中按 `HealthSelectionStore` 单键原子状态（`clean` / `enabled` / `disablePending`）仅同步挂载 `HKObserverQuery`（不触碰 `.complete` 文件，也不在 Class A 权威资格复核前排队 `enableBackgroundDelivery`）；旧版已配对用户升级后在首次解锁初始化时自动完成注册。
- **共用后台信封与关库屏障**：`ProtectedAppHost.runBackgroundSync(trigger:)` 统一承接快捷指令（保留外层家庭文案守卫）与 `BackgroundDeliveryCoordinator`（2 秒防抖合并 + 20 秒软截止与系统到期竞争），后台预算锁定每类型最多提交 1 页（≤100 条、超限沿用同锚点有界折半缩页）与单轮最多 8 请求、不等待当轮 A2。`HealthKitReader` 统一将锁屏 `HKError.errorDatabaseInaccessible` 转为瞬态 `CancellationError`（不写入 `relayLocalIssue` 红条）。非前台或锁屏出口、切后台闲置以及防抖/错误回调均经统一关库屏障等待受保护事件、未发布 `prepareTask` 与退场前台任务并关闭全部受保护 SQLite（关库期间阻止全部模式 `.networkRestored` 重入，`personal` 中转在非活动/后台态跳过自动网络恢复而冻结的 P5 本地直连在非关库期间保持原有行为），确认关库后再释放 `HKObserverQuery` `completionHandler` 与 `endBackgroundTask`；后台运行期用户切入解锁前台则不关库并自动触发前台完整同步（10 页 + 前台排空）。
- **请求分配**：后台每轮优先发送一个到期上传，之后交替查旧回执和上传。两类都积压时各处理 4 个，任一类不足时让另一类使用剩余额度。全局限速、重试退避、锁屏或中断都可能让一轮提前结束。
- **显式反注册与删除自愈**：暂停、断开、删除本机数据、改组待授权、切换 `synthetic`/直连模式或本机 Class A 失配（不含普通远端 401）均触发显式 `disableAllBackgroundDelivery` 与活查询停止；`HealthSelectionStore.clear()` 保留 `.disablePending` 直到 `healthd` 撤订真实成功，确保中断撤订跨重启自动补撤。实体真机 3 晚过夜及锁屏/竞态/反注册实测（L1–L5）状态见 [STATUS](../../docs/STATUS.md)。

### 如何核实后台上传

在个人或家庭中转模式中打开「设置 → 同步记录」，下拉可刷新。先看触发来源和开始时的前台状态。打开 App 可能触发新一轮前台同步，检查过夜情况时应查看更早的记录。开发时也可在设备已解锁时直接读 App 容器的 `Library/Application Support/HealthBridge/Diagnostics/sync.json`，无需启动 App。文件采用 Class A 保护并排除备份，最多保留 100 条，删除本机数据时清除。锁屏未写入的记录在解锁后补写，进程在此之前退出会丢失这些记录。

- `source=healthkit_observer` 且 `startedInForeground=false` 表示由 HealthKit 观察者启动且开始时 App 不在前台。快捷指令为 `shortcut`，打开 App 为 `foreground`。
- “锁屏跳过”表示尚未开始读取或处理请求。读取途中或请求发出后锁屏记为“已中断”，并保留已有计数。打开 App 或网络恢复后，若先查回执再重试读取，两段会合并为一条记录。
- `requests` 是本次 HTTP 请求尝试总数，其中 `uploads` 是上传尝试数；两者之差是查询回执数。若两者均为零，结合 `status` 区分锁屏、忙碌、限流等情况。
- `accepted` 统计新收到的中转 A1，`confirmed` 统计本轮确认的 Mac A2（包括历史批次与本地已验签后的清理）。两者不能相加推算本次新入库数。实际入库时间以 Mac 为准。
- `pending`、`awaiting`、`attention` 分别为待传、等待 Mac 回执和需处理的批次数。没有可靠队列快照时省略。日志不含健康数据、标识或错误正文。
