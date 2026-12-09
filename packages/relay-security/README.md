# RelaySecurity

RM1 的 Swift 密码与 Keychain 基础库，协议来源为[密文中转合同](../../contracts/post_p6_ciphertext_relay.md)。HPKE、X25519、Ed25519 由 Apple CryptoKit 实现；未手写密码算法。平台声明为 iOS 17 / macOS 14 起，当前运行证据仅覆盖本机 Mac；iOS 目标类型检查不等于真机验收。

CanonicalJSON 用 JavaScriptCore 的 ECMAScript 数字/字符串序列化及 UTF-16 key 排序实现 JCS。外部 wire 必须是规范字节；重复 key、非法 Unicode、非有限数、额外字段、身份/代次/密钥标识冲突均拒绝。wire 解析也使用 JavaScriptCore，避免 Foundation Decimal 二次舍入；嵌套 NSString key 保留不同 Unicode 码点。原生输入有损数值拒绝，不能悄悄改变已签内容。

以下接线限制仅描述 RM1 基础库历史范围。RelayPairing 必须由本地已验证配对构造，不能相信 envelope 自带公钥；RelayEnvelope 的签名回执原语只负责密码操作，入库事务完成条件由未来 Mac 数据底座负责。RM1 当时未接通 iOS 上传、health-server ingest 或任何公网 API；后续 RelayPhone 与家庭接线见下节，当前状态见 STATUS。

RelayKeychain 仅使用 Data Protection Keychain、WhenUnlockedThisDeviceOnly、非同步、禁止交互式认证和按仓库/用途/key_id 隔离的记录。SecItem 返回缺签名权限、Keychain 不可用或记录缺失时抛出脱敏错误；重复写入拒绝，不能自动覆盖旧 key。签名身份与 entitlement 是宿主前置条件，本包不生成 Apple 凭据或降级到文件钥匙串。macOS 图形锁屏不等同于 Keychain 不可用，基础库不以界面状态推断权限；运行服务的暂停和恢复在 RM3 接线。

RelayCryptoProbe 是测试用可执行程序，只接受显式 synthetic 请求；协议私钥输入走 stdin 内存通道，不进入 argv/env 或文件。Keychain 探针仅创建随机独立合成条目，成功后立即删除，不读取既有身份或真实仓库。它不是部署入口，不是通用私钥导出工具。

本地命令和阻断记录见[RM1 运行说明](../../docs/deployment/relay_mac_local.md)；当前进度以 [STATUS](../../docs/STATUS.md) 为准。

## 家庭配对、RelayPhone 与长连接 Keychain Broker

配合 [ADR 0009](../../docs/decisions/0009-family-single-db-and-personal-agent-v1.md) 与[家庭仓库与 Personal Agent 契约](../../contracts/family_warehouse_and_agent_v1.md)，本包新增以下能力：

- **受保护队列（`PhoneOutbox`）**：`Sources/RelayPhone/PhoneOutbox.swift` 管理上传、状态 GET 和历史结果 GET 共用的每设备 60/min 配额、全局 429 Retry-After 退避，以及持久精确 A2 账本；A1 保留原批次，有效 A2 才释放。
- **单次扫码加密信箱（`PhoneFamilyMailbox`）**：`Sources/RelayPhone/PhoneFamilyMailbox.swift` 投递加密设备回码并轮询验证 Mac 激活签名，支持家庭在线邀请。
- **历史单人结果缓存（`PhoneResultStore`）**：`Sources/RelayPhone/PhoneResultStore.swift` 仅持久化最小 A2 关联与密文结果缓存；旧单人结果的实际验签和解密由 `PhoneOutbox` 调用 `RelayResultEnvelope.open` 完成；家庭模式停用结果回程，不把缓存视为当前家庭事实源。
- **家庭双向扫码配对协议（`PhoneFamilyPairing`）**：`Sources/RelayPhone/PhoneFamilyPairing.swift` 实现 `oha-family-pair-v1` 邀请 JCS 解析与有效期校验、`OHA-FAMILY-DEVICE-v1` Ed25519 设备回码签名及 6 位确认短码计算/恢复；对应单测位于 `Tests/RelaySecurityTests/FamilyPairingPhoneTests.swift`。
- **长连接 Keychain Broker 与管理签名（`MacKeychainBridge`）**：`Sources/MacKeychainBridge/main.swift` 新增 `--personal-keychain-broker`（及 `--synthetic-keychain-broker`）长连接行协议模式，并支持 `admin` 用途的 `OHA-RELAY-ADMIN-v1` 签名动作（由 `NativeBridgeProtocol.swift` 逐条校验）；每次请求仍实时访问 Data Protection Keychain，不缓存私钥。
- **Swift 回归测试**：运行 `swift test --package-path packages/relay-security`（覆盖 `RelaySecurityTests` 与 `RelayPhoneTests`）。
