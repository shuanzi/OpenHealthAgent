# RM4 手机中转模式与本地合成验收

适用范围为 [RM4](../../mvp_task_package/post_p6/relay_mac/README.md#rm4-手机-outbox-与本地故障验收)和[中转合同](../../contracts/post_p6_ciphertext_relay.md)。当前结论见 [STATUS](../STATUS.md)。本轮实现不配置 Railway、不调用模型；App 的中转入口硬接合成数据源，不读取用户 HealthKit。旧本地直连模式保持原入口。


2026-11-11 执行顺序调整：优先按[核心业务验收计划](relay_core_acceptance.md)运行正常流程；本文保留的前后台/重开、进程中断、断网、租约、过期/容量和睡眠等恢复复跑命令均为“用户要求后置”，本轮不执行。首次解锁前继续暂缓，历史证据不改写。正常核心结果与完整包 PARTIAL 分开，实体 iPhone HTTPS 为核心必测，当前仍不创建或部署 Railway。

## 查看合成处理结果

[0006](../decisions/0006-relay-phone-results.md)在新能力配对的同步页提供「处理结果」入口。A2 后先保留独立受保护的最小关联，再释放上行批次。用户打开结果或主动刷新时读取本机已确认信封对应的密文。显示前用钉住的 Mac 公钥验签、借助原生手机密钥解密，并核对已验签 A2 的归属和期限。界面分别显示入库与结果；更近批次尚无结果时，仍有效的上一份快照标明时间。旧 v1 配对保留同步流程，结果回程的配置与验证见[方案](relay_phone_results_proposal.md)和[工作包](../../mvp_task_package/post_p6/relay_mac/phone_results_plan.md)。

## 配对与恢复

首次设置页选择“配置密文中转（仅合成数据）”，可直接进入配对，不经过系统健康授权。Mac 通过可信本地通道提供 JCS 配对文件，手机先显示 SHA-256 指纹；用户在 Mac 核对后，才创建本机签名身份。

配对文件固定字段为 `protocol=oha-relay-pairing-v1`、`origin`、`warehouse_id`、`pairing_epoch`、`recipient_key_id`、`receipt_key_id`、`recipient_public`、`receipt_public`。UUID 为小写标准格式，公钥为无填充 base64url。生产 App 只接受 HTTPS origin，没有 HTTP 测试开关；原生 CLI 的回环 HTTP 仅供本地合成验证。不能用 relay 下载的公钥替代人工核对。

手机输出 `oha-relay-device-enrollment-v1` 公开登记材料，包括设备/签名 key ID、公钥及 upload principal/key ID。受控管理端把同一设备公钥登记到 Mac 和 relay，另为 relay 登记独立的随机 32 字节 upload key。手机输入该 key 的 base64url 值，明确确认登记后，先以候选 HMAC 查询随机未知信封；只有固定鉴权后 404 成功，才持久激活。此请求不包含健康正文。手机不获得 consumer 或平台管理 token。

上传和签名密钥分别进入 `WhenUnlockedThisDeviceOnly`、不同步的 Keychain 项。草稿只含公开归属/公钥，先记录 key ID 再创建私钥；创建失败留下可重试清理的身份记录，不在锁定或丢 key 时自动生成替代身份。

“断开同步”暂停并删除活动 upload key，保留独立 owner、签名身份、原始批次和信封。同归属重新核对配对文件即可恢复。若 upload ID 已撤销，断开后点“更新上传凭据登记”，登记新的 upload principal/key ID；设备/仓库/代次、公钥和待确认批次不变。新凭据尚未登记时无法激活。跨仓库、代次、设备或公钥不会自动改写旧队列。

## 收件、入库与清理

受保护 Outbox 原子保存原始批次、首次完整信封字节和 checkpoint 后，才推进该类型 HealthKit 读取位置。中转采集路径每类型一页；超大页从同一原 anchor 缩小查询条数，单条仍超限、容量不足或写入失败均保留原位置。测试数据源与真实 adapter 使用同一分页/持久化接线，当前中转入口只接前者。

A1 仅显示“云端已收件，等待 Mac”。手机逐项核对 owner、信封 hash/ID、batch 和钉住公钥，验签 A2 后先持久记录确认，再清理正文。清理失败可在重开存储后完成。A2 不代表分析完成，界面将分析更新时间明确显示为暂不可用，不虚构云端报告状态。

手机取得运行机会时同步；前台每 60 秒查询已排期条目，单次最多八个请求，按到期时间排队以免新上传被旧轮询饿死。退后台取消调度，不注册持续后台任务。单请求资源预算 35 秒、响应上限 16 KiB，拒绝重定向、Cookie/共享凭据和非固定协议响应。隔离状态继续查询，以便受控恢复后的 A2 或 TTL 到期可以收敛。

410 触发重新加密；首次未知 404 记录本机时间，持续至少 15 分钟仍未知才更换信封。同一批次的自动信封总数上限按合同，耗尽后显示需处理，用户明确重试才重开额度。临时网络失败、429/507/5xx 退避并复用原信封字节。完整限额以[合同参数表](../../contracts/post_p6_ciphertext_relay.md#6-保留期限容量与过期)为准。

“删除本机数据”有独立确认，明确包含已获 A1 但无 A2 的本机副本，可能无法补回。操作 journal 在删除前保存；批次、checkpoint、关联凭据/签名身份均完成后才移除身份。删除与断开失败保持暂停。它不删除 Apple 健康、relay 或 Mac 仓库。首次解锁前或受保护文件不可用时拒绝工作；解锁通知/再次前台会重开失败的存储，不能把打不开解释成空队列。

## 复跑入口

```bash
swift test --package-path packages/relay-security --scratch-path /tmp/oha-rm4-core-build
PYTHONPATH=scripts python3 -m pytest -q scripts/test_p5_acceptance.py
python3 scripts/p5_acceptance.py
```

iOS 单元与 UI 使用当前可用模拟器运行 `HealthBridge` scheme；本轮设备/结果记录在验收报告，不改写 P5 历史固定设备要求。UI fixture 的 `relay-queued`、`relay-awaiting`、`relay-committed` 和 `relay-attention` 只用内存合成状态。

端到端先按 [RM3 签名构建](relay_mac_processor.md)使用已有授权身份构建当前源码，再运行：

```bash
swift build --package-path packages/relay-security --scratch-path /tmp/oha-rm4-phone-build
PYTHONPATH=services/health-server python3 scripts/rm4_local_pipeline.py \
  --native-build /path/to/current-signed-build \
  --phone-binary /tmp/oha-rm4-phone-build/debug/PhoneSyntheticProbe \
  --report /tmp/rm4-local-result.json
```

脚本通过匿名管道交付一次性合成输入。实际 Swift 手机库经 HTTP 访问本地 relay，再由原生 Mac owner 与独立签名沙箱 worker 完成链路。TTL/回执保留测试通过隔离工具缩短时钟模拟，不修改 runtime 参数或新增公网测试路由。运行前核对源文件/签名；失败覆盖结果状态，不能复用旧 PASS。清理只涉及本次临时目录、进程与随机 Keychain scope；清理未完成保留公开恢复清单并报失败。

## 证据限制

Swift 核心、模拟器、原生 Mac 和当前签名 iPhone 分别记录。本地 probe 使用内存手机测试密钥，不能证明 iPhone Keychain 或文件 Data Protection。模拟器上的保护属性/读写失败注入也不能证明重启首次解锁前的硬件行为。当前签名 iPhone 的 Complete Protection 与实际锁定/解锁已有[独立证据](../evidence/rm4_iphone.md)；真实队列前后台与重开已有[分段观察证据](../evidence/rm4_iphone_lifecycle_review_fix.md)，实际重启后的批次、身份保留和重试恢复见[重启记录](../evidence/rm4_iphone_reboot.md)。首次解锁前原生 API 行为尚未观测，R18 整机睡眠仍独立待验收。用户要求优先实体 iPhone，Mac 睡眠继续暂缓。无此证据时不将整包写成 PASS，不扩大到真实数据或 Railway 部署。

## 当前签名 iPhone 验收

2026-11-09 用户要求先验实体 iPhone，Mac 睡眠继续暂缓。使用独立 `local.openhealthagent.rm4synthetic.HealthBridge` 标识与容器，保留现有 HealthBridge 安装及数据。开发签名只用于本轮合成验收；本机 team/device 参数不写入仓库。先核对签名、profile 有效期、设备登记、应用标识和默认 Keychain 组授权，再启动测试。

在本机配置 `RM4_DEVICE_UDID` 与 `RM4_DEVELOPMENT_TEAM` 后执行：

```bash
xcodebuild test \
  -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge \
  -destination "platform=iOS,id=$RM4_DEVICE_UDID" \
  -derivedDataPath /tmp/oha-rm4-device-build \
  -parallel-testing-enabled NO \
  -only-testing:HealthBridgeTests \
  -only-testing:HealthBridgeUITests/HealthBridgeUITests/testRelayTwoLevelStatesAndSyntheticOnboarding \
  DEVELOPMENT_TEAM="$RM4_DEVELOPMENT_TEAM" CODE_SIGN_STYLE=Automatic \
  'PRODUCT_BUNDLE_IDENTIFIER=local.openhealthagent.rm4synthetic.$(PRODUCT_NAME:rfc1034identifier)'
```

没有 profile 时可在已授权的开发签名范围内使用 `-allowProvisioningUpdates -allowProvisioningDeviceRegistration`。iOS 开发者信任与设备密码由用户在手机处理；自动化不解锁设备。`RelayDeviceAcceptanceTests` 只在上述独立标识和实体设备上执行，普通模拟器套件明确跳过。两个读取 Mac 工作区源码的旧检查仅在模拟器执行，不把它们的物理设备跳过计为通过。

新增测试使用真实 Keychain 与应用容器，验证保护等级、用途/仓库隔离、原子 staging 属性、失败写入保留、A1/A2 和断开重连。协议对端是测试内受控响应，不建立网络连接；这不等于 iPhone 经 HTTPS 连到 Mac 的端到端验证。公开清理 journal 在暂存目录写完整后才发布正式目录，然后才创建测试 key；未发布的初始化暂存目录可安全恢复清理，正式目录的 journal 不可读则保留并报错。正常结束校验 key 删除，测试中断后下次设备测试只清理本验收目录列出的随机条目。

手动保护检查单独选择 `testManualProtectedDataUnavailableAndRecovery`，并在 XCTest runner 的环境中设置 `RM4_DEVICE_LOCK_PROBE=1`。看到日志 `RM4_DEVICE_LOCK_READY` 后才请用户锁定 **iPhone**，观察真实受保护数据不可用、文件/Keychain 拒绝以及解锁后恢复。不以 Mac 锁屏、属性读回、注入或超时替代这项证据，也不把已解锁后的再锁定等同于重启首次解锁前。原始日志留在本机，只提交脱敏结果；结果与尚未满足项见[真机记录](../evidence/rm4_iphone.md)。

### 真实队列的前后台和重开

使用当前源码按上述独立标识完成 `build-for-testing`，再运行[设备生命周期工具](../../scripts/rm4_iphone_lifecycle.py)。准备/核对宿主明确使用 fixture UI，避免 App 调度与测试读写相互竞争；观察阶段启动不带 fixture 参数的真实 App。测试 origin 固定为不可达的 `https://synthetic.invalid`，不会访问 Railway；A1 仅用于准备状态，不代表远端收件。

```bash
python3 scripts/rm4_iphone_lifecycle.py \
  --device "$RM4_DEVICE_UDID" --derived-data /tmp/oha-rm4-device-build \
  --phase prepare --output /tmp/rm4-device-prepare
python3 scripts/rm4_iphone_lifecycle.py \
  --device "$RM4_DEVICE_UDID" --derived-data /tmp/oha-rm4-device-build \
  --phase observe --output /tmp/rm4-device-observe
python3 scripts/rm4_iphone_lifecycle.py \
  --device "$RM4_DEVICE_UDID" --derived-data /tmp/oha-rm4-device-build \
  --phase verify --output /tmp/rm4-device-verify
python3 scripts/rm4_iphone_lifecycle.py \
  --device "$RM4_DEVICE_UDID" --derived-data /tmp/oha-rm4-device-build \
  --phase cleanup --output /tmp/rm4-device-cleanup
```

每个 `--output` 必须是新目录，失败不会沿用旧 PASS。运行前确认产品来自当前源码；工具在调用设备测试前检查所有宿主/依赖 App 的实际独立 bundle ID、代码签名、默认 Keychain 组和 profile，不以安装后才执行的 Swift guard 保护原 App。保持设备解锁和连接；观察约三分钟，自动前台 68 秒、后台 68 秒、回前台并重开。只读回文件元数据，不复制健康正文。判据覆盖整个队列，避免按到期顺序调度时漏看其他条目；回前台快照必须在进程终止前单独完成，重开另取快照。`verify` 在设备内比对准备时的原批次/信封 hash 与真实签名身份；`cleanup` 只清理本次公开 journal 绑定的合成归属。

`prepare` 遇到已有 journal 或队列会拒绝覆盖；失败/中断后先用 `cleanup` 恢复，不删除原 App 或其他钥匙串条目。观察复跑时如果已有多个合成条目，需要用 `--tracked-entry` 明确指定最初批次的公开文件名，不自动猜测。人工重启/首次解锁补测当前暂缓；只有用户恢复专项后才可在 `verify` 与 `cleanup` 之间执行；必须记录新鲜系统状态与实际门禁结果，不能仅凭用户已重启或开发工具断连宣称保护通过。当前结果见[生命周期验收](../evidence/rm4_iphone_lifecycle.md)。

### 重启与本轮清理结果

本轮实际重启后，首次解锁前的开发通道无法使用，锁定状态、App 启动和容器读取均返回 CoreDevice 4016。它只证明这些开发操作未能完成，不能代替 Keychain 或受保护文件 API 拒绝的证据，也不能代替新鲜的首次解锁状态读回。此项继续待验收，不降低保护要求。

用户首次解锁后，系统明确返回 `unlockedSinceBoot=true`、`passcodeRequired=false`。再次执行 `verify`，原批次与信封 hash、无 A2 标记及真实签名公钥核对通过；不带 fixture 参数启动实际 App 后，队列重试恢复。随后 `cleanup` 通过，签名/upload key 均读回不存在，原生测试目录、relay Outbox 与公开清理 journal 目录为空，父目录列举确认 checkpoint 目录不存在。独立合成 App 保留安装，原 App 不受影响；本轮证据见[重启与清理记录](../evidence/rm4_iphone_reboot.md)。后续复跑须从新的合成准备阶段开始，不能复用已清理批次。
