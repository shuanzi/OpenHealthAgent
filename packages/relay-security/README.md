# RelaySecurity

RM1 的 Swift 密码与 Keychain 基础库，协议来源为[密文中转合同](../../contracts/post_p6_ciphertext_relay.md)。HPKE、X25519、Ed25519 由 Apple CryptoKit 实现；未手写密码算法。平台声明为 iOS 17 / macOS 14 起，当前运行证据仅覆盖本机 Mac；iOS 目标类型检查不等于真机验收。

CanonicalJSON 用 JavaScriptCore 的 ECMAScript 数字/字符串序列化及 UTF-16 key 排序实现 JCS。外部 wire 必须是规范字节；重复 key、非法 Unicode、非有限数、额外字段、身份/代次/密钥标识冲突均拒绝。wire 解析也使用 JavaScriptCore，避免 Foundation Decimal 二次舍入；嵌套 NSString key 保留不同 Unicode 码点。原生输入有损数值拒绝，不能悄悄改变已签内容。

RelayPairing 必须由本地已验证配对构造，不能相信 envelope 自带公钥；RelayEnvelope 的签名回执原语只负责密码操作，入库事务完成条件由未来 Mac 数据底座负责。当前未接通 iOS 上传、health-server ingest 或任何公网 API。

RelayKeychain 仅使用 Data Protection Keychain、WhenUnlockedThisDeviceOnly、非同步、禁止交互式认证和按仓库/用途/key_id 隔离的记录。SecItem 返回缺签名权限、Keychain 不可用或记录缺失时抛出脱敏错误；重复写入拒绝，不能自动覆盖旧 key。签名身份与 entitlement 是宿主前置条件，本包不生成 Apple 凭据或降级到文件钥匙串。macOS 图形锁屏不等同于 Keychain 不可用，基础库不以界面状态推断权限；运行服务的暂停和恢复在 RM3 接线。

RelayCryptoProbe 是测试用可执行程序，只接受显式 synthetic 请求；协议私钥输入走 stdin 内存通道，不进入 argv/env 或文件。Keychain 探针仅创建随机独立合成条目，成功后立即删除，不读取既有身份或真实仓库。它不是部署入口，不是通用私钥导出工具。

本地命令和阻断记录见[RM1 运行说明](../../docs/deployment/relay_mac_local.md)；当前进度以 [STATUS](../../docs/STATUS.md) 为准。
