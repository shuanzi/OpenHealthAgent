# P5 iOS HealthBridge App 设计

> P5 阶段历史设计/计划，保留当时范围；恢复任务先读 [STATUS](../../STATUS.md)，历史结果见 [P5 验收](../../p5_acceptance_checklist.md)。

## 1. 目标与验收依据

本设计只实现 `mvp_task_package/phases/P5_ios_healthbridge_app.md`。目标是在 iOS 17.0 及以上系统提供轻量 HealthBridge App，完成 HealthKit 分组授权、只读增量采集、本地 Outbox、与 Mac / 本地主机配对、HMAC 上传和同步状态展示。

P5 完成时必须满足：

- 用户可按组请求核心 HealthKit 数据读取权限。
- App 不请求暂缓敏感数据权限，也不写 HealthKit。
- 断网时采集结果持久化到本地 Outbox。
- App 运行期间网络恢复、App 打开或用户手动同步时可继续上传。
- 重试复用稳定 batch，使 health-server 的 batch 幂等和 sample 去重能力收敛重复请求。
- 同步状态能够解释本地待上传数量、server 状态、授权请求状态和失败原因。

真实设备小数据同步是最终人工验收门槛；模拟器和 mock server 测试不冒充真实设备验证。

## 2. 不可改变的边界

- 最低系统版本固定为 iOS 17.0。
- 只使用 SwiftUI、HealthKit、Foundation、Network、CryptoKit、Security 和 XCTest，不引入第三方依赖。
- HealthKit 授权的 share 集合始终为空；生产代码不存在保存或写回 HealthKit 的调用。
- 默认权限只覆盖活动与运动、睡眠、心率与体能、身体指标四组核心数据。
- 不请求临床记录、药物、检验、ECG 明细、血糖、血压、月经周期、心理健康问卷、症状或定位数据。
- 只连接用户显式配置的 LAN、loopback、`.local` 或 Tailscale 本地主机，不实现云同步或第三方上传。
- 不增加诊断、治疗、用药、紧急判断、通知第三方、健康结论或复杂洞察 UI。
- 不实现 BGTask 调度、医疗级实时承诺、备份恢复、多用户或公网服务发现。

## 3. 方案选择

采用原生 Xcode App 与文件型 Outbox。每个 batch 作为独立 Codable JSON 文件原子写入 Application Support，文件启用 iOS Data Protection 并排除 iCloud 备份。与 SwiftData 或 Core Data 相比，该方案不需要额外迁移模型，能够以最小代码直接验证断网、崩溃恢复、失败重试和稳定 batch 语义。

非敏感配对配置保存在本地偏好中；device secret 只存 Keychain。HealthKit anchors 与已见样本索引使用受保护的本地文件持久化。

## 4. 组件边界

### 4.1 App 与 UI

- `HealthBridgeApp` 组装生产依赖并创建单一 `AppModel`。
- `OnboardingView` 提供三步引导：本地优先价值说明、四组核心读取授权、配对与同步状态入口。
- `PairingView` 接收 server URL、device ID 和 secret，验证地址属于允许的本地主机范围，并通过签名 `sync-status` 请求验证配置。
- `SyncStatusView` 展示最近成功时间、本地待上传数、server processing backlog、配对状态、授权请求状态、暂停状态和脱敏错误原因；提供手动同步、重试和暂停开关。

HealthKit 不向读取型 App 公开每种类型真实的 granted / denied 状态。UI 因此只使用“未请求”“已请求”“数据可用”“需检查 Health 设置或暂无数据”“读取错误”等可证实状态，不把 `authorizationStatus(for:)` 当作读取授权状态。

### 4.2 HealthKit 授权与类型目录

`HealthDataCatalog` 是唯一 HealthKit 类型 allowlist，按以下四组返回只读类型：

- 活动与运动：step count、walking/running distance、active energy、exercise time、stand time、workout。
- 睡眠：sleep analysis。
- 心率与体能：heart rate、resting heart rate、HRV SDNN、VO2 max、walking heart rate average。
- 身体指标：body mass、BMI、body fat percentage。

`HealthAuthorizationManager` 检查 HealthKit 是否可用，并按用户选择的组调用 read-only authorization。调用的 share 集合固定为空，不提供任何写入接口。

### 4.3 读取、映射与增量状态

`HealthKitReader` 为每种 allowlisted sample type 执行 anchored query。首次 anchor 为空时读取可见历史数据，后续读取新增、更新和删除对象。用户打开 App、回到前台或手动同步时执行一次增量采集。

`HealthPayloadMapper` 将 HealthKit 对象映射到 `contracts/openapi_mvp.yaml` 中的 `HealthSample`、`Workout` 和 `SleepSegment`：

- 数值类型映射为 `contracts/data_mapping_mvp.md` 的固定 `metric_type` 与兼容单位。
- workout 保留 UUID、类型、起止时间、duration、energy 和 distance；无法可靠读取的心率摘要使用 contract 允许的空值。
- sleep value 映射为 `asleep`、`awake`、`in_bed`、`rem`、`core`、`deep` 或 `unknown`。
- 所有时间使用带时区的 ISO 8601 字符串，保留 source name 和可用的 source device 元数据。

每个类型的新 anchor 只有在对应 payload 成功落入 Outbox 后才持久化。若进程在两个动作之间终止，下次读取会产生重复 sample，而不会漏数据；server 通过 external UUID 去重。

`HealthObjectIndex` 保存本 App 已见 UUID 对应的最近 envelope。收到 `HKDeletedObject` 时，从索引恢复 contract 要求的类型和时间字段并生成 `operation=delete` tombstone。若 UUID 从未进入本地索引，说明当前本地状态没有证据表明该对象曾上传；App 不构造伪造 tombstone，记录脱敏且可解释的部分同步警告，并继续推进 anchor。

### 4.4 本地 Outbox

`FileOutboxStore` 作为 actor 串行管理独立 batch 文件。每个 item 包含固定 `batch_id`、`device_id`、`sent_at`、`source=healthkit`、payload、状态、attempt count、next retry time 和脱敏错误分类。

状态机为：

```text
pending -> sent
pending -> failed -> pending (retry)
```

上传期间不持久化独立 `sending` 状态；如果 App 在请求中终止，item 仍为 pending，并使用相同 batch 重发。失败采用有上限的指数退避；手动重试立即把 failed item 重新置为 pending。成功 item 先进入 sent，再清除其健康 payload，并将最近成功元数据保存到状态存储。

文件写入使用临时文件加原子替换，启用完整文件保护并设置 exclude-from-backup，避免 Outbox 进入 iCloud 备份。

### 4.5 配对、签名与上传

当前 API contract 没有自动配对或设备注册 endpoint，因此 P5 使用手工配对：health-server 预注册 device ID 与 secret，用户在 App 输入 server URL、device ID 和 secret。

`PairingStore` 保存 server URL 与 device ID；`KeychainSecretStore` 使用 `kSecClassGenericPassword` 保存 secret，且不把 secret 写入日志、UserDefaults 或 UI 状态快照。

`LocalServerURLValidator` 只接受 `http` 或 `https`，且 host 必须属于 loopback、RFC1918、IPv6 unique-local/link-local、`.local` 或 `.ts.net`。不接受用户信息、fragment 或非本地公网 host。

`HMACSigner` 与 health-server 共享以下 canonical contract：

```text
METHOD\n
完整 request target（path + raw query）\n
Unix timestamp seconds\n
SHA256(raw body) hex
```

signature 为使用 device secret 的 HMAC-SHA256 hex。POST 上传签名固定路径 `/api/v1/mobile/ingest-batch`；GET 状态请求把精确的 `?device_id=...` query 纳入签名。

`HealthServerClient` 使用注入的 `URLSession`：

- `202` 且 batch ID 匹配时标记 sent。
- 网络不可达、timeout 和 5xx 为可重试失败。
- 401 显示配对、secret 或设备时钟问题。
- 400 显示 payload contract 错误并停止自动重试该 item。
- 409 显示 batch 冲突并 fail closed，不生成新 batch 掩盖冲突。
- 错误信息只包含状态码和稳定错误分类，不包含健康正文或 secret。

### 4.6 同步协调

`SyncCoordinator` 先确认配对配置与 Keychain secret 可用，再串行执行“读取 HealthKit → 写入 Outbox → 上传到 health-server → 刷新 server sync status”。未配对时不读取 HealthKit，也不创建缺少固定 device identity 的 batch。同步触发点为：

- App 首次进入前台。
- App 从后台回到前台。
- 用户点击手动同步或重试。
- App 运行期间 `NWPathMonitor` 从不可用变为可用。

暂停同步时不读取 HealthKit、不上传 Outbox，但保留本地队列和配对信息。恢复后由用户动作、前台事件或网络恢复触发下一轮。P5 不注册 BGTask；未来后台策略不改变当前组件接口。

## 5. 数据流与故障语义

```text
用户分组授权
  -> anchored HealthKit read
  -> contract payload mapping
  -> atomic local Outbox write
  -> persist new anchor/index
  -> HMAC-signed URLSession upload
  -> mark sent and minimize local payload
  -> signed sync-status refresh
  -> explainable SyncStatusView
```

- 无网络：数据停留 pending，状态页显示本地待上传数量。
- App 中止：未确认成功的 batch 保持 pending，重启后以同一 batch ID 重发。
- server 已接收但客户端未收到响应：稳定 batch 重试由 server 幂等返回，不重复入库。
- 权限变化或无数据：读取返回的事实状态进入授权组展示，不推断用户明确拒绝。
- Keychain 或 pairing 缺失：同步在读取 HealthKit 前 fail closed，并提示完成或修复配对；既有 Outbox 保持不变。
- 未知 HealthKit 删除：不伪造 contract 字段；记录部分同步警告，并继续处理其他变化。

## 6. 测试与验收证据

单元测试：

- HealthKit allowlist 只包含四组核心类型，敏感类型不存在。
- 所有核心 quantity、workout 和 sleep 映射满足 ingest contract。
- delete tombstone 使用本地索引，未知 delete 不生成伪造 payload。
- Outbox 覆盖 pending、sent、failed、retry、持久化恢复、稳定 batch 和 payload 清除。
- HMAC 使用与 Python `sign_request` 一致的固定 golden vector，并覆盖 GET raw query。
- 本地主机 URL validator 接受 LAN / `.local` / Tailscale，拒绝公网和畸形 URL。

集成测试：

- 自定义 `URLProtocol` mock health-server，覆盖 202、400、401、409、5xx、断网和 timeout。
- 模拟 server 已接收但响应丢失，确认重试复用同一 batch。
- 模拟网络恢复和手动同步，确认 pending item 可上传。

UI smoke：

- onboarding 可从价值说明进入分组授权和配对。
- sync status 能显示本地 pending、server backlog、授权请求状态、暂停和脱敏错误。
- 暂停、恢复和手动同步控件可访问。

静态检查：

- 不存在 `HKHealthStore.save`、`HKHealthStore.delete` 等 mutation 调用或非空 share authorization。
- 不存在暂缓敏感 HealthKit identifier。
- 不存在 HealthKit update usage description、cloud SDK、第三方 package 或第三方上传 host。
- Outbox 文件设置文件保护与 exclude-from-backup。

验收命令将以 Xcode simulator unit/UI tests、P5 静态 acceptance script、仓库 `make test` 和 `git diff --check` 为基础。真实设备使用少量核心数据执行一次授权、采集、断网入队和恢复上传，结果单独记录，不由自动化测试替代。

## 7. P5 范围外事项

- BGTask、HealthKit background delivery 和医疗级实时同步。
- 自动发现、二维码或 server-side pairing API。
- 云端 backend、公网 URL、第三方 telemetry 或 crash payload 上传。
- HealthKit 写入、敏感数据组、临床或医疗能力。
- P6 端到端发布硬化、App Store 材料、隐私政策成稿和部署自动化。
