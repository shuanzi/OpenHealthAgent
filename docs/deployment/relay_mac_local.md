# RM1 原生 Mac 合成验证

本文件只描述 RM1 基础验证，不部署 Railway，不启动后台常驻服务，不读取 HealthKit。RM2 队列使用独立的[本地容器入口](relay_queue_local.md)；RM3 入库和 RM4 手机状态另按工作包推进。当前状态见 [STATUS](../STATUS.md)，协议见[中转合同](../../contracts/post_p6_ciphertext_relay.md)。

## 依赖与配置

| 组件 | 固定版本 / 本轮证据 | 限制 |
| --- | --- | --- |
| Swift | Package 声明 Swift tools 5.9、iOS 17 / macOS 14；本机 Xcode 27.2、Swift 6.4.2 | 当前只在 arm64 Mac 上运行，并对 iOS 17 simulator target 类型检查 |
| HPKE / Ed25519 | Swift 系统 CryptoKit；Python PyHPKE 0.6.5、cryptography 50.0.2 | 固定 HPKE base/X25519/HKDF-SHA256/ChaCha20Poly1305，不动态协商降级 |
| JCS | Python rfc8785 0.1.4；Swift JavaScriptCore | 校验规范字节，不能用普通 JSON sortedKeys 替代 |
| SQLCipher | sqlcipher3 0.6.5 的 Darwin CPython 3.12 arm64 wheel；实测 cipher 4.20.0 community | 缺 driver/错误 key 失败；Linux 证据不替代本机验证；未在 Intel Mac 测试 |
| Keychain | 原生 Security.framework 的 Data Protection Keychain | 需要有效签名宿主及相应 entitlement；不能以 mock 通过替代正向存取 |

依赖输入与固定 SHA-256 在 [requirements.in](../../deployment/local/relay-mac/requirements.in) 和 [requirements.lock](../../deployment/local/relay-mac/requirements.lock)。锁文件在 Darwin 解析，只用于本阶段 Mac 环境；普通 requirements-dev.txt / make test 不安装这些可选依赖，也不收集原生专项测试。

使用独立虚拟环境安装固定依赖及项目开发依赖后，运行：

```bash
python3 -m pip install --require-hashes -r deployment/local/relay-mac/requirements.lock
python3 -m pip install -r requirements-dev.txt
make rm1-local-check
```

需要保存新回执时运行以下命令，输出到本次新证据路径，不覆写历史结果：

```bash
python3 scripts/rm1_local_check.py --report /tmp/rm1-new-results.json
```

脚本在独立临时目录构建 Swift、执行双向互操作和原生 SQLCipher 测试、检查 iOS 17 目标兼容，然后执行实际签名 Keychain 的存取、重复写入拒绝、错误 key_id/用途/仓库隔离、存储属性及删除后缺失检查。只有这些检查和全部专项测试通过才返回 0 / PASS；缺 entitlement（-34018）为 BLOCKED_SIGNING / 退出 2；其他 Keychain 错误退出 1 / FAIL。pytest 子进程清除继承的 PYTEST 配置、禁用插件自动加载及仓库 conftest，并核对 JUnit 中所有专项模块确实执行且没有 skip；不会将仅 collect 记为通过。

R03 的锁定/访问拒绝路径通过明确标记的 OSStatus 注入检查错误传播、不返回先前读取的 key、无文件或明文回退，以及后续可用时重新读取。它不冒充真实 keybag 锁定实验。签名原生检查与这些负向测试共同覆盖本包基础适配器；运行服务的停止领取、仓库关闭和重试仍由 RM3 验收。

此前将“图形锁屏必须立即导致 SecItem 拒绝”额外列为 RM1 门槛，属于对原合同的过度解释。本轮已撤销该额外门槛，保留不同步、WhenUnlockedThisDeviceOnly、禁止交互解锁和无降级要求。Apple 明确区分图形会话锁定与受保护数据的可用性；因此屏幕标记不能单独证明 Keychain 已锁定。[Apple 技术说明](https://developer.apple.com/forums/thread/850327)

## 新 profile 的密钥边界

后续 relay-mac-synthetic profile 只接受显式合成模式；配置只保存 warehouse_id、key_id、用途、公钥绑定和 relay origin 等非秘密标识。DB key、HPKE/签名私钥以及传输凭据均经受信的本机 Keychain 适配器取得，不走 env、argv、普通文件或 Railway 变量。用户登录运行，不自动解锁钥匙串或绕过锁屏。该运行 profile 和 Python 宿主/签名 helper 的接线属于 RM3，目前不能用现有 Railway env-key profile 代替它。

Swift adapter 的 service 绑定仓库 UUID，account 绑定独立用途与 key_id。新增只允许写入新条目；已有 key 不被覆盖。删除前的队列 drain/明确清理决定由上层生命周期实现负责；RM1 探针只删除本次创建的随机合成条目。

## 已发现的平台约束

2026-11-08 首轮验收时，有效 codesigning identity 数量为 0，原生 Data Protection Keychain 返回 errSecMissingEntitlement（-34018）。用户选择保留原保护并授权创建本机开发证书后，已通过匹配的签名宿主进行原生存取/删除；旧 -34018 记录保留为历史结果。基础适配器的完整原生/负向检查以 [STATUS](../STATUS.md) 链接的新证据为准，不能仅凭证书或一个 roundtrip 判定。文件钥匙串例外不采用。

保留当前保护，需要先具备有效 Mac 开发签名身份与允许目标 Keychain access group 的 entitlement/必要 provisioning，再对签名宿主进行原生验证。仅增加自签/adhoc entitlement 不等于系统授予权限。安装 identity 本身也不会让默认 SwiftPM 产物自动取得权限。文件钥匙串不证明 WhenUnlockedThisDeviceOnly 或相同的迁移保护，不能替代 R03 的原生适配器检查。[Apple TN3137](https://developer.apple.com/documentation/Technotes/tn3137-on-mac-keychains)

### 补齐签名条件

1. 在本机 Xcode 的 Settings → Apple Accounts（旧版为 Accounts）登录拟用于开发的 Apple 账户，选择可用开发团队。账户登录和双重认证由用户完成，不把账号凭据交给探针。
2. 在该团队的 Manage Certificates 中准备 `Apple Development` 身份。必须在本机钥匙串中同时有有效证书及对应私钥，只有下载的 `.cer` 或 profile 不够。已有身份可复用；不为本轮删除或撤销其他证书。Xcode 自动签名也可按需创建开发身份。[Apple 证书管理](https://help.apple.com/xcode/mac/current/en.lproj/dev154b28f09.html)
3. 为独立的 RM1 macOS 测试应用准备匹配的 app identifier、开发 profile 与 Keychain access group entitlement，登记本机并用该团队进行签名。可用独立临时 macOS App 的 Signing & Capabilities / 自动签名生成这些资料；不要改动另一 worktree 的 iOS 工程。以实际授权后的产物为准，不能只手写 entitlement 来推定系统授权。[Apple 签名流程](https://help.apple.com/xcode/mac/current/en.lproj/dev60b6fbbc7.html)
4. 用户完成账户登录/团队选择后，代理核对本机签名身份及该测试应用的 profile/entitlements，再执行下方命令。检查 profile 包含当前应用、签名证书、当前 Mac 和未到期的授权；具体 entitlement 以 profile 为准。仅有 Personal Team 或账号权限不足时，先记录 Xcode 的实际限制，不自动购买或升级会员。
5. 运行完整 RM1 gate，取得实际签名原生检查及明确标注的错误注入证据，再复核 R03、进入 PR 审查/合并；不能仅凭 `codesign --verify` 或一个 roundtrip 宣告 RM1 完成。下方图形锁屏实验为可选平台诊断，不再作为门槛。

签名私钥留在本机钥匙串，不需要导出或发送 `.p12`、私钥或账户密码。代理只需在本机读取证书指纹及 profile/entitlements 路径；这些资料不提交 Git。

### 已有签名资料后的复跑入口

默认命令会如实报告当前 ad hoc 探针的权限状态。具备与本机/应用匹配的有效开发证书、私钥和 Apple 允许的 profile 后，将其与实际 entitlements 交给同一脚本：

```bash
python3 scripts/rm1_local_check.py \
  --signing-identity "$RM1_SIGNING_SHA1" \
  --entitlements /absolute/path/to/authorized.entitlements \
  --provisioning-profile /absolute/path/to/authorized.provisionprofile \
  --report /tmp/rm1-signed-results.json
```

`RM1_SIGNING_SHA1` 仅为证书指纹。entitlements 必须含具体 `com.apple.application-identifier`、`com.apple.developer.team-identifier` 和 `keychain-access-groups`，并受该 profile 授权。文件内容与团队/设备标识不提交仓库。脚本将**本次刚构建的探针**复制进临时 `.app`、嵌入 profile、用指定身份签名并验证，再运行原生存取；不运行一个来源不明的外部 probe，也不自行注册证书/新增系统 profile。结束后删除临时 bundle。

这条签名路径已实际完成开发签名及原生 SecItem 存取/删除。codesign 验证成功本身仍不等于 Keychain 已授权，必须保留实际调用证据。Personal Team 开发 profile 有期限，复跑前重新核对有效期、证书、当前 Mac 与权限；不要把开发签名当成生产分发验收。

### 可选的图形锁屏实验（不作为 RM1 门槛）

```bash
python3 scripts/rm1_keychain_lifecycle.py \
  --signing-identity "$RM1_SIGNING_SHA1" \
  --entitlements /absolute/path/to/authorized.entitlements \
  --provisioning-profile /absolute/path/to/authorized.provisionprofile \
  --report /tmp/rm1-lifecycle-new-results.json
```

该入口重新构建当前源码、签名本次探针，仅创建一个随机的合成 Keychain 条目。等输出 `ready_for_manual_lock` 后，操作者在运行探针的 Mac 上通过苹果菜单锁屏，保持至少 15 秒，再手动解锁。期间不使用可能自动解锁的电脑控制工具；探针不操纵锁屏，也不解锁 Keychain。

探针先检查存取、重复写入不覆盖、错误 key_id/用途/仓库拒绝以及实际存储属性。随后同时观测 IORegistry `IOConsoleLocked` 和 WindowServer 会话锁定标记，只有两者在读取前后均为锁定、至少三次返回 -25308、解锁后同一 key 恢复可读，并且最终删除后返回 -25300，才记 `screen_lock_experiment=PASS`，只说明本次观测。这些系统标记只用于本轮人工验收，不是生产访问控制，也不替代实际 SecItem 结果。保留状态变化与最大采样间隔，以识别进程暂停或没有覆盖锁屏窗口的情形。

监听上限为 600 秒。未观察到完整周期且清理成功记 NOT_OBSERVED / 退出 2；屏幕标记为锁定时读到 key、错误返回或清理失败退出 1；前者表示“屏幕锁定必然等于 Keychain 不可用”的实验假设不成立，不能直接诊断为 Keychain 实现缺陷。不能将用户回复、超时或缺少观察事件当成 PASS。探针只清理自己创建的随机条目；探针创建条目前先输出随机 warehouse_id/key_id，runner 每个事件均更新本轮报告；中断或清理失败时据此定点清理，不含 key 内容。历史结果路径不能覆盖。

## 测试向量与回执

[固定向量](../../fixtures/relay_rm1_vectors.json)取自固定上游提交的 RFC 9180 HPKE 向量子集，以及 RFC 8032 第 7.1 节。其中私钥是公开标准测试材料，不能作为配对/运行密钥；动态互操作使用新生成的内存合成 key。Swift、Python 均验证标准密文；双方分别加密、解密、签发与验证回执。

CryptoKit 对同一正文可能产生不同的有效 Ed25519 签名，验收比较签名正文并交叉验签；不把字节不相等误判为密码不兼容。手机同 envelope_id 重试必须复用持久化信封；回执重试须验证绑定与 commit_id，不因签名字节变化重复写事实。[Apple 签名说明](https://developer.apple.com/documentation/cryptokit/curve25519/signing/privatekey/signature%28for%3A%29)

SQLCipher 用一次性内存 key 和合成哨兵检查主库/WAL，并在新 Python 进程重新打开；key 只通过匿名 stdin pipe 传给测试子进程。SHM/文件大小等元数据不宣称加密。Keychain 的 mock 状态注入和实际缺 entitlement 拒绝分别记录，不能充当完整原生正向证据。

配对拒绝手机签名公钥与 Mac 回执公钥复用，并按 RFC 8032 的规范 y 编码和 RFC 9381 的完整小阶点表提前拒绝弱公钥。该输入检查不替代 CryptoKit/cryptography 验签，也不宣称为任意不受信注册提供完整主子群验证；本协议仍只接受本机可信配对、独立随机生成的密钥。[RFC 8032](https://www.rfc-editor.org/rfc/rfc8032.html#section-5.1.3)、[RFC 9381](https://www.rfc-editor.org/rfc/rfc9381.html#section-5.4.5)

Swift 原生对象中的超出安全整数范围的 Int，以及会舍入的 Decimal，在签名前拒绝；合法 JCS wire 数字按 binary64 解读。SQLCipher 先扫描有样本的 WAL，再成功 checkpoint 后扫描含样本页的主库；避免只检查尚未包含样本的空主库。
