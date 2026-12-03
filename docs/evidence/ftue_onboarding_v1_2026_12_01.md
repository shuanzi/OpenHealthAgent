---
evidence_id: ftue-onboarding-v1-2026-12-01
work_packages: [FM-FTUE-V1, FM1, FM2, FM3]
checked_at: '2026-12-02T23:42:27+08:00'
code_baseline: 9410e820c11f9943262748ae10aa1e466c8e0020
worktree_state: dirty
change_manifest: docs/evidence/ftue_onboarding_v1_2026_12_01_manifest.json
environment: macOS 27.2.1 arm64，Swift 6.4.2，Python 3.12.13 隔离环境，SQLCipher 4.20.0 community
data_class: 临时仓库、FileKeys、合成配对凭据、回环 HTTPS Relay
commands:
  - command: PYTHONPATH=services/health-server python -m pytest -q services/health-server/tests scripts/test_rw3_private_protocol.py
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server python -m pytest -q scripts/mac_processor_tests/test_desktop_read.py
    result: PASS
    exit_code: 0
  - command: swift test --package-path packages/relay-security && swift package --package-path packages/relay-security reset
    result: PASS
    exit_code: 0
  - command: >-
      swift test --package-path apps/macos-openhealth --scratch-path /tmp/oha-mac-r2fix
      && swift package --package-path apps/macos-openhealth --scratch-path /tmp/oha-mac-r2fix reset
    result: PASS
    exit_code: 0
  - command: OHA_MAC_SCRATCH_PATH=/tmp/oha-mac-r1fix-bundle-build OHA_MAC_OUTPUT_DIR=/tmp/oha-mac-r1fix-bundle bash apps/macos-openhealth/scripts/build_app_bundle.sh
    result: PASS
    exit_code: 0
  - command: >-
      xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge
      -destination 'platform=iOS Simulator,id=C9886528-1230-4455-A4BD-352A81511FAA' -derivedDataPath /tmp/oha-ios-r1fix-dd
      -clonedSourcePackagesDirPath /tmp/oha-ios-r1fix-packages -resultBundlePath /tmp/oha-ios-r1fix-final.xcresult
      -parallel-testing-enabled NO
      -only-testing:HealthBridgeTests/RelayAppTests/testFamilyMailboxOfflineFallbackManualActivationAndDraftCleanup
      -only-testing:HealthBridgeTests/RelayAppTests/testFamilyMailboxResumesWithSameEncryptedResponseAndAutoUploadsAfterSignedConfirmation
      -only-testing:HealthBridgeUITests/HealthBridgeUITests/testPersonalRelayOnboardingRequestsReadScopeBeforePairing
      CODE_SIGNING_ALLOWED=NO
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server python /tmp/oha-ftue-gate-wire/gate.py /tmp/oha-ftue-gate-wire /tmp/oha-ftue-gate-wire/gate
    result: PASS
    exit_code: 0
  - command: make contract-mirrors && make docs-check
    result: PASS
    exit_code: 0
  - command: git diff --check main
    result: PASS
    exit_code: 0
  - command: swift test --package-path packages/relay-security --scratch-path /tmp/oha-r8fix-relay
    result: PASS
    exit_code: 0
  - command: swift test --package-path apps/macos-openhealth --scratch-path /tmp/oha-r8fix-mac
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server python -m pytest -q scripts/mac_processor_tests/test_desktop_read.py scripts/mac_processor_tests/test_transport.py
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server python -m pytest -q services/health-server/tests/test_ftue_mailbox_and_bootstrap.py
    result: PASS
    exit_code: 0
  - command: >-
      swift test --package-path apps/macos-openhealth --scratch-path /tmp/oha-mac-preview-check
      && swift package --package-path apps/macos-openhealth --scratch-path /tmp/oha-mac-preview-check reset
    result: PASS
    exit_code: 0
  - command: >-
      swift test --package-path apps/macos-openhealth --scratch-path /tmp/oha-pr56-405-test
      && swift package --package-path apps/macos-openhealth --scratch-path /tmp/oha-pr56-405-test reset
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS 覆盖表列的本地联调与门禁。FTUE v1 与相关家庭工作包现场验收保持 PARTIAL。
  - 联调使用 FileKeys 和仅供回环探针信任的临时证书。原生签名 Keychain、登录会话 LaunchAgent、实体相机、签名 iPhone、实际 Relay 部署与真实快捷指令触发待现场验收。
  - R10 修复后复跑 Python 和文档门禁。Relay Swift 结果沿用 R8，Mac Swift 结果以 PR #56 的 405 回归为准。Mac bundle 与 iOS 聚焦回归为 R1 记录，跨语言回环 HTTPS 完整闭环为 R1 修复前的记录。
---

# FTUE v1 跨模块验收

R10 的凭据提交后文件发布恢复与 PR #56 的旧版后台 405 兼容性均已修复，本地自动化门禁通过。FTUE v1 现场验收为 **PARTIAL**，工作树待独立复核。

## 实现范围

- **本机初始化与升级**。Mac 未配置时显示欢迎向导，可新建家庭 SQLCipher 仓库或从个人配置升级。Stage A 的 CLI 生成独立桌面只读和管理凭据，支持安装 LaunchAgent，并输出云端 Relay 配置或用于合并的公钥绑定。Mac 界面可复制配置并验证 Relay 网络、签名鉴权和信箱能力。
- **首笔数据与 Personal Agent**。Mac 开箱清单显示本机与中转就绪、首台手机、首笔入库和 Agent 配置四项。当前成员已有活跃设备时，工作台可见时每 2 秒检查入库，最长 5 分钟。日常简报与只读问答预设都限定 L1/L2 读取。iOS 家庭欢迎页引导选择 Apple 健康数据分组和扫码，激活后启动首次同步，并展示快捷指令设置引导。
- **一次扫码确认**。Relay 临时配对信箱接收 Swift 密封回码。Mac 显示 6 位数字，机主核对后登记。手机验证签名激活凭证后继续同步。网络受限或无法使用信箱时，可用 Mac 摄像头回扫手机二维码或在 Mac 粘贴回码。

## R1 修复与回归覆盖

- **B1 原生密钥桥**。Admin 签名协议白名单加入 `OHA-FAMILY-ACTIVATE-v1`，校验五个 UUID、与请求绑定的仓库身份及由 64 个小写十六进制字符组成的回码摘要。回归覆盖原有 Relay Admin 域与家庭激活域，以及错误域、错误字段和跨仓库请求的拒绝。签名 Keychain 实机仍待验。
- **M3 后台补投**。设备登记为 active 后，后台对账继续重试未送达、仍有效的信箱激活凭证，每次补投都复核设备和代次状态。故障注入在 Mac 页面停止轮询后只运行后台周期，覆盖暂时投递失败后恢复及撤销后的拒绝。
- **M4 与 m1 暂存恢复**。FileKeys 先写受保护的暂存文件并同步落盘，再排他发布完整密钥。初始化可恢复旧版中断遗留的短密钥文件。iOS 重置本机数据时也清理 `.relay-stage-*` 密文暂存。
- **M1、M2 与 M5 Mac 向导**。老单人工作台与恢复页均提供入口。高级设置可选自定义 `setup-dir`，验证成功后持久化供两套凭据重开读取，环境变量仍优先。后台启动通过新签发的只读凭据验证数据库就绪。向导复核工作台、家庭管理授权和已返回的仓库身份，失败时保留重试状态。
- **m2、m3 与 m4 UI**。工作台可从当前 `setup-dir` 重复制 Relay 完整配置或升级公钥绑定。Mac 关闭扫码弹窗后丢弃晚到回调。iOS 「其他连接方式」切换期间禁用「完成」，回调仅推进发起它的弹窗。

## R2 修复与回归

- **R2-01** 原生密钥桥在签名前检查六种 Relay 管理动作的精确字段集合、UUID、摘要、整数及二进制编码。回归逐动作验证合法正文和缺字段、多字段、字段格式错误的拒绝。
- **R2-02** 后台周期从已登记的回码摘要重建或重试激活投递，每次核对当前成员、设备、代次及撤销状态。故障注入覆盖首次读库、签名和投递中断。恢复后仅运行后台周期，手机轮询取得可验签的激活凭证。撤销后的用例保持未激活。
- **R2-03、R2-04** 受鉴权的 `/local/v2/status` 返回仓库 ID。CLI 启动探针同时确认双凭据、数据库就绪和仓库匹配，Mac 向导对缺失或错误的仓库 ID 保留重试状态。运维手册和桌面只读契约同步更新。真实回环 MacAPI 验证匹配通过、错误仓库和错误管理凭据拒绝。

## R1 与 R2 实跑结果

| 验证 | 结果 |
| --- | --- |
| Python health-server 与 RW3 私有协议 | `431 passed`，涵盖使用真实 SQLCipher 的 RW4 Storage、后台信箱补投、密钥发布中断恢复和双凭据启动探测。 |
| Python 桌面只读回归 | `188 passed`，涵盖状态仓库身份和其余桌面端点的字段边界。 |
| RelaySecurity 与 RelayPhone | `58 passed`，覆盖原生桥签名协议白名单、家庭信箱与手机端激活凭证验签。 |
| OpenHealthMac | `103 passed`，含单人升级与中断恢复、自定义配置目录、向导仓库身份校验、公钥绑定复制回归。R1 的 App bundle 构建及 ad-hoc 签名校验通过。 |
| iOS 模拟器 R1 聚焦回归 | iPhone 17 Pro（iOS 26.4.1）2 项单测与 1 项 UI 测试通过，覆盖信箱恢复、离线确认、本机重置，以及个人与合成中转连接方式切换。 |
| Python ↔ Swift 回环 HTTPS 联调 | R1 修复前完整闭环通过 1 条。 |
| 契约镜像、文档门禁及空白检查 | 23 对镜像一致，33 项文档检查器测试通过，P0/P6 文档门槛通过，Git 差异与新增文本空白检查通过。 |

R1 修复前的 iOS 模拟器全量记录为单测 236 项通过、6 项跳过，另有 2 项 UI 测试通过，覆盖家庭引导恢复和信箱网络失败后的离线选项。

## R4 修复与复验

- **R4-02 后台托管**。Mac 向导统一使用 `--install-launchd`。CLI 移除独立会话启动及按 PID 停止的路径。Mac、HealthBridge 与 RelayPhone 的临时预览轮询和文件保护钩子已移除。
- **R4-03 绑定证明与换端口恢复**。运行时持有仓库锁并绑定回环端口后，原子发布带仓库 ID、端口和 PID 的 `0600` 证明文件。探针在连接前后校验证明及锁状态，再向该连接发送桌面凭据。退出清理证明文件。集成测试以模拟 launchctl 启动真实隔离 runtime，占用初始端口的 HTTP 测试服务未收到请求，改用空闲端口后双凭据就绪。仓库及五把密钥一致，两份桌面凭据已轮换。Mac 在首次启动确认前暂缓载入凭据文件。
- **R4-04、R4-05 向导提示**。Mac 与 Python 统一接受 `1024...65535`，Swift 回归覆盖端口 `80` 和 `1023`。离线邀请说明本次在线信箱创建失败，并保留回扫或粘贴回码的指引。

| 验证 | 结果 |
| --- | --- |
| Python health-server 与 RW3 私有协议（含 RW4 Storage） | 434 项通过 |
| Python 桌面只读与传输 | 196 项通过 |
| RelaySecurity 与 RelayPhone | 36 项和 22 项通过 |
| OpenHealthMac | 108 项通过 |
| 契约镜像、文档及空白检查 | 通过 |

2026-12-02 已卸载预览辅助任务、关闭预览 Mac App 和 runtime、关闭专属模拟器设备集并删除 `/tmp/oha-ftue-live-preview`。清理后 `lsof` 确认原 PID `7789` 仍在 `127.0.0.1:18789` 监听。

## R5 修复与复验

- **R5-01、R5-03 证书信任**。Mac 出站 HTTPS 恢复为 `main` 的系统默认信任及主机名校验。已移除预览专用 CA 注入和证书副本，LaunchAgent 只显式设置服务的 Python 模块路径。
- **R5-02 升级待就绪**。使用 `--install-launchd` 时，升级在卸载旧服务前原子写入 `0600` 的待就绪标记，记录恢复向导所需的源配置路径。完成仓库绑定证明和双凭据核验后清除标记。离线升级可继续执行。Python 集成测试用模拟 launchctl 启动真实隔离 runtime，确认端口冲突时无关监听器收到零请求，释放端口后原地重试成功，已有两套凭据仍有效。Swift 回归覆盖默认和自定义设置目录，确认重开或刷新工作台时零请求、保留升级向导及其来源，验证完成后恢复读取和管理鉴权。

| 验证 | 结果 |
| --- | --- |
| Python health-server 与 RW3 私有协议（含 RW4 Storage） | 434 项通过 |
| Python 桌面只读与传输 | 196 项通过 |
| RelaySecurity 与 RelayPhone | 36 项和 22 项通过 |
| OpenHealthMac | 109 项通过 |
| 契约镜像、文档及空白检查 | 通过 |

## R6 CLI 跨目录升级复验

CLI 在退出旧服务前向升级目标和匹配的旧桌面设置目录发布 `0600` 待就绪标记，记录源配置和目标目录。绑定证明及双凭据核验通过后，先写入迁移指针，再清除待就绪标记。

Python 回归使用模拟 launchctl 和真实隔离 runtime。初次端口冲突时，无关监听器收到零请求，目标目录和旧目录的标记都保留。释放端口后重试成功，目标目录保留新签发的凭据，旧目录保留受保护的迁移指针。Swift 回归使用空偏好域验证重开工作台时零请求，并能获取升级目标与源配置。就绪后，读取和管理探针都使用新目录凭据。权限不符合要求的迁移指针会被拒绝。

| 验证 | 结果 |
| --- | --- |
| Python health-server 与 RW3 私有协议（含 RW4 Storage） | 435 项通过 |
| RelaySecurity 与 RelayPhone | 36 项和 22 项通过 |
| OpenHealthMac | 110 项通过 |
| 契约镜像、文档及空白检查 | 通过 |

## R7 旧目录归属与管理凭据复验

- **R7-01 旧目录归属**。CLI 在只读 SQLCipher 快照中验证源仓库身份，按 `rm3_credentials` 对应的凭据用途及解码后的 Token 摘要确认归属。旧目录还可从 App 偏好、`OHA_DESKTOP_CONFIG` 或 `--previous-setup-dir` 发现。已有标记只有同时匹配源配置、仓库 ID 和目标目录时才用于本轮恢复。Python 回归确认，同端口的独立默认目录的文件名、内容、权限和 inode 均保持一致，三个匹配的自定义目录在中断并重试后收到迁移指针。
- **R7-02 独立管理凭据**。显式管理路径只使用自己目录内的待就绪状态及迁移指针。该目录的指针必须明确绑定经源仓库核验的管理凭据文件，且原文件摘要一致，才会迁移该显式配置。Swift 回归覆盖缺失路径、独立管理配置、地址不符及内容变更后的拒绝。

| 验证 | 结果 |
| --- | --- |
| Python health-server 与 RW3 私有协议（含 RW4 Storage） | 436 项通过 |
| Python 桌面只读与传输 | 196 项通过 |
| RelaySecurity 与 RelayPhone | 36 项和 22 项通过 |
| OpenHealthMac | 111 项通过 |
| 契约镜像、文档及空白检查 | 通过 |

## R8 活跃凭据与迁移重试复验

首次升级只从源 SQLCipher 仓库采集未撤销的只读和管理 Token 摘要，在轮换前将匹配文件的证明保存在待就绪状态中。同一升级重试使用该状态。就绪后，仅内容仍匹配的文件证明进入迁移指针。

Python 回归通过仓库接口预先撤销合成凭据，确认旧显式管理文件和仅含已撤销只读凭据的目录都未取得迁移证明。测试在首次升级轮换凭据后中断，确认重试保留未改动的原活跃凭据证明，并排除文件内容发生变化的证明。Swift 回归确认，目录内未登记或内容已变更的只读文件不会跟随迁移指针。

| 验证 | 结果 |
| --- | --- |
| Python health-server 与 RW3 私有协议（含 RW4 Storage） | 437 项通过 |
| Python 桌面只读与传输 | 196 项通过 |
| RelaySecurity 与 RelayPhone | 36 项和 22 项通过 |
| OpenHealthMac | 111 项通过 |
| 契约镜像、文档及空白检查 | 通过 |

## R9 中断重试撤销复验

重试重新读取仓库的活跃摘要。旧文件内容须与首次证明一致，并且旧 Token 仍有效，或本轮确实替换了该旧 Token 且当时签发的目标 Token 仍有效。目标摘要及本轮替换的摘要在 SQLCipher 轮换事务内记录。重试在重新签发前剔除已失效的旧证明。

Python 回归分别覆盖只读和管理凭据在轮换前后中断、继续使用或主动撤销的组合。轮换前撤销旧凭据、轮换后撤销目标凭据、撤销后另行签发目标凭据，三种情况均移除旧路径的迁移证明。轮换后没有撤销时继续使用已签发的目标凭据。目标凭据被撤销时，重试仍可为目标重新签发凭据。

| 验证 | 结果 |
| --- | --- |
| Python health-server 与 RW3 私有协议（含 RW4 Storage） | 447 项通过 |
| Python 桌面只读与传输 | 196 项通过 |
| 契约镜像、文档及空白检查 | 通过 |

## R10 提交后文件发布复验

轮换前将私有暂存文件名及摘要写入本轮待就绪状态。重试先按轮换记录核验暂存文件的权限、归属、内容和 Token 当前状态。核验通过且 Token 仍有效时，原子发布到目标路径并复用已提交的凭据；已撤销时清理暂存，再按现有规则排除旧路径的迁移资格。

四个 Python 用例分别对只读和管理凭据注入 SQLCipher 提交后的发布错误，并检查重试前是否主动撤销。未撤销的分支恢复原暂存字节、复用原 Token 并保留旧路径的迁移证明。主动撤销的分支清理暂存，目标可重新签发，旧路径保持失效。

| 验证 | 结果 |
| --- | --- |
| Python health-server 与 RW3 私有协议（含 RW4 Storage） | 451 项通过 |
| Python 桌面只读与传输 | 196 项通过 |
| 契约镜像、文档及空白检查 | 通过。清单覆盖 61 个文件，另计证据和清单 |

## PR #56 旧版后台 405 回归

配对邀请接口返回 HTTP 405 时，Mac 客户端回退到 `POST /local/v2/pairings/enroll`，从仅含 `invite` 的 HTTP 201 响应生成离线二维码。回归覆盖首次配对和已撤销设备重配，逐字段核对回退请求正文，确认重配带原 `device_id`。Relay 验证接口返回 HTTP 405 时，Mac 显示升级并重启本机服务的提示。[PR #56 审查评论](https://github.com/shuanzi/OpenHealthAgent/pull/56#discussion_r4771524747)

两项新增用例在修复前均复现错误。修复后 OpenHealthMac 全量 113 项通过，编译日志无警告，临时构建目录已删除。从基线提交提取的 Python 路由边界和字段校验在隔离测试中确认两个新端点返回 405，旧邀请端点接受上述两种请求并拒绝额外的 `mailbox_id` 和 `qr_payload`。契约镜像、文档门禁及相对 `main` 的空白检查通过。

## R1 修复前的协议联调与启动输出

联调通过 `python -m health_server.mac_admin bootstrap` 使用 FileKeys 初始化临时 SQLCipher 仓库，启动真实 `mac_runtime.serve` 与进程内 `RelayApp`，Relay 绑定独立回环 HTTPS 端口。探针直接链接本轮构建的 `OpenHealthMacCore`、`RelayPhone` 和 `RelaySecurity`。Mac 到 Relay 的测试传输和手机探针的 HTTPS 均以临时证书做验证，无系统信任库改动。

1. Swift 解码 CLI 标准输出的 8 个字段并从实际输出路径读取双凭据，确认两份凭据和 CLI 的 `origin` 一致。CLI 的 `warehouse_id` 与 `POST /local/v2/relay/verify` 签名探测返回的仓库一致。
2. Mac 通过 `POST /local/v2/pairings/invitations` 生成带 `mailbox_id` 和原始 `qr_payload` 的邀请。Swift 手机侧读取 HTTPS 邀请与信箱，签署设备回码、派生提交凭据，并生成密文。向 Relay 提交后，Mac 通过 `GET /local/v2/pairings/mailboxes/{mailbox_id}` 取得已验签的回码和六位字符串，和 Swift 手机侧计算的短码一致。
3. Mac 调用 `POST /local/v2/pairings/enroll`，状态为 `active`。Swift 手机侧用原邀请公钥、原回码摘要和本地草稿验证 Relay 的 `completed` 激活凭证。Mac 随后也读到 `completed`。联调输出只包含阶段结果。
4. Python 回归和 Swift 包测试补充验证老响应缺少 `qr_payload` 的兼容路径、离线 `mailbox_id: null`、信箱过期和错误状态、`pending` 重试、Relay 鉴权失败时 `warehouse_id: null`，以及升级可空的两个 Relay 文件路径。新建和升级的 CLI 共用输出结构。本轮未发现需要修正的字段名或类型偏差。

## R4 修复前的独立预览沙盒实跑

2026-12-01 在隔离的 macOS 预览环境运行本地 HTTPS Relay、SQLCipher 仓库和独立 iOS 26.4 模拟器。模拟器中的 HealthKit 辅助 App 写入并读回 31 条样本，包括步数 5 条、心率 5 条、静息心率 5 条、睡眠分期 15 条及步行训练 1 条。卸载辅助 App 并重装 HealthBridge 后，新建仓库仍同步得到同一批样本。

- 空仓库时 `https://127.0.0.1:18890/healthz` 返回 200。创建仓库后自动挂载真实 Relay 队列，Mac 管理接口返回 `reachable=true`、`authenticated=true`、`mailbox_supported=true`。iPhone 从剪贴板读取带信箱的在线邀请，屏幕显示已送达和与 Mac 解密结果一致的分组短码。
- 从 iPhone 粘贴到 Mac 管理接口读出同一短码用时 1.61 秒。Mac 管理接口确认后，iPhone 持久化激活状态用时 1.79 秒，Mac 管理接口观察到首笔入库用时 2.73 秒，iPhone 验证完 5 个 A2 回执用时 3.49 秒。iPhone 页面显示「家人 Mac 已收妥」和快捷指令引导。Mac 概览接口返回 4,500 步、7 小时睡眠、58 bpm 静息心率和 1 次步行训练。
- 使用日常简报助手 Token，经 `openhealth-cli` 读取含本次同步数据的 `brief-context`、写入并读回一条 `daily_brief`。关闭并重开预览 Mac App 时，独立启动的 runtime PID 保持一致。结束该 runtime 后，预览监督进程启动了新 PID，回环健康检查恢复。
- 本轮 Python 聚焦测试 54 项、Mac Swift 测试 106 项、Relay Swift 测试 58 项通过，双端 App 构建完成。实跑环境包括独立模拟器和 Mac 的真实管理、概览及 Agent 接口。宿主 Mac 锁屏，后续按批准口径使用链接 `OpenHealthMacCore` 的真实进程验证欢迎向导与工作台模型。

### Swift 工作台模型复测

- 使用 `LocalBootstrapController` 新建仓库，`WorkspaceModel.finishSetup` 读回匹配的仓库与桌面管理权限，`verifyRelayConnection` 返回三项通过。用 `DesktopAdminClient` 创建在线邀请与生成二维码，邀请通过真实系统剪贴板进入 iPhone。模拟器实际完成健康授权和粘贴。Mac 通过 `FamilyPairingSession` 验证回码，与屏幕一致的短码在 1.65 秒内读出。
- Mac 发起确认后，iPhone 1.51 秒完成验签激活，2.48 秒观察到首笔入库。工作台继续运行实际的首笔数据轮询，在首笔入库后 1.73 秒自动点亮清单第 3 步并加载概览。iPhone 在确认后 3.20 秒验证完 5 个 A2 回执，页面显示「家人 Mac 已收妥」和快捷指令引导。
- Swift 模型解码了 4,500 步、7 小时睡眠和 58 bpm 静息心率、3 类睡眠分期，以及一次 30 分钟步行训练。日常简报预设签发 Token 后清单四项均完成，`openhealth-cli` 读取有数据的 `brief-context`，写入并读回一条 `daily_brief`。本次 Mac 验收范围为业务与界面模型层。

- 当时执行 `reset-preview.sh --keep-healthkit`，将活动仓库和旧 Relay 队列移出。31 条 HealthKit 样本仍存在，iPhone 回到欢迎页。两端重启后的 HTTPS Relay 健康检查和双向剪贴板逐字节校验通过。该沙盒随后在 R4 清理中删除。

## 现场边界与审阅快照

待现场核验 signed Keychain bridge、用户 LaunchAgent 安装后首次启动、实体 Mac 与 iPhone 摄像头扫码、实际线上 Relay 与真机首次入库，以及快捷指令触发。测试使用临时目录和合成数据。对实际个人服务仅复核监听端口和进程，工作树保留未提交变更。

[变更清单](ftue_onboarding_v1_2026_12_01_manifest.json)记录相对基线的全部修改与新增文件 SHA-256，证据文档与清单自身不参与哈希。状态见 [STATUS](../STATUS.md)。
