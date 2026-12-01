---
evidence_id: pr55-family-upgrade-repair-2026-12-01
work_packages: [FM1, FM2, FM3]
checked_at: '2026-12-01T17:03:43+08:00'
code_baseline: 1e4917e7a58c4de41cbea0866f012e7df7a84af3
worktree_state: dirty
change_manifest: docs/evidence/pr55_family_upgrade_repair_2026_12_01_manifest.json
environment: macOS arm64，Python 3.12.13 隔离环境，原生 sqlcipher3
data_class: 合成健康批次、临时 SQLCipher、进程内 Relay、回环 TLS、模拟器内注入的 HealthKit 读取记录
commands:
  - command: make contract-mirrors && make docs-check
    result: PASS
    exit_code: 0
  - command: pytest services/health-server/tests/test_fm2_relay_admin.py services/health-server/tests/test_fm1_family_warehouse.py
    result: PASS
    exit_code: 0
  - command: python3 -m pytest services/health-server/tests scripts/test_rw3_private_protocol.py -q --ignore=services/health-server/tests/test_rw4_storage.py
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server python3 -m pytest services/health-server/tests/test_rw4_storage.py scripts/mac_processor_tests/test_desktop_read.py -q
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server:scripts python3 -m pytest scripts/relay_queue_tests scripts/mac_processor_tests/test_personal_profiles.py -q
    result: PASS
    exit_code: 0
  - command: swift test --package-path packages/relay-security && swift package --package-path packages/relay-security reset
    result: PASS
    exit_code: 0
  - command: swift test --package-path apps/macos-openhealth && swift package --package-path apps/macos-openhealth reset
    result: PASS
    exit_code: 0
  - command: >-
      xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge
      -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.4' -derivedDataPath <临时目录>
      -parallel-testing-enabled NO -only-testing:HealthBridgeTests/RelayAppTests/testLegacyPersonalPhoneDrainsA2AndActivatesFamilyWithPersistentHealthCheckpoint
      -only-testing:HealthBridgeTests/RelayAppTests/testDisconnectedFamilyModelReopensSameDeviceDraftAndResumesA1Batch
      -only-testing:HealthBridgeTests/RelayAppTests/testFamilyDraftCancelAndReplacementPreserveHealthCheckpointAndHealMissingKey
      CODE_SIGNING_ALLOWED=NO
    result: PASS
    exit_code: 0
  - command: git diff --check main
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS 覆盖表列的本地自动化范围。FM1、FM2、FM3 保持 PARTIAL。
  - iOS 范围为 3 项配对回归。整类额外运行 49 项通过、1 项因未签名测试宿主缺少钥匙串权限失败。默认签名尝试未通过模拟器启动预检。
  - 签名 App、系统钥匙串、实际 Relay 部署、iPhone 真机和快捷指令仍需现场验收。
---

# PR #55 家庭升级与配对恢复复验

P1 以旧个人结果模式的实际 Schema v2 SQLCipher 和 Relay v3 队列运行切换。Mac 升级后保留主成员历史事实与日、周汇总。Relay 升级前后的 queued、leased、committed 行及原凭据、nonce 和历史结果逐行一致。旧手机使用原 upload 凭据在原信封 ID 下取得并验证 A2。新签发的桌面管理凭据可新增第二成员并完成在线签名配对。另覆盖 Relay v1 自动升级、身份或半初始化拒绝、Mac 密钥锁定、SQLCipher 提交前回滚及配置发布中断后重试。

P2 以真实 Relay 凭据冲突返回 409、Relay 离线、以及登记成功后响应丢失三种情况启动主成员设备恢复。Mac 终结待登记操作，按远端是否已登记分别接受匹配的 404 `unknown_epoch` 或 200 `revoked`。三条路径都沿用同一设备 ID 创建并激活新代次。OpenHealthMac 测试覆盖按钮可用状态和 409 后撤销、旧邀请仍在时重新配对、新代次激活的请求链。

独立复审发现 `RelayApp` 返回 503 后仍可能执行原登记，导致 Mac 已确认撤销的代次随后被激活。修复前，超时写任务和直接延迟投递的签名登记都返回 201。修复后，未知代次撤销在返回 404 前提交 `admin_revoked_epochs` 墓碑，两条迟到路径都返回 409。Mac 和 Relay 重启后确认旧代次已撤销，旧凭据上传返回 401，同一设备的新代次成功登记为 `200 active`。既有家庭卷添表后通过历史 404 审计恢复仍无配对记录的墓碑。新建家庭卷与 v1、v3 升级路径均验证了新增表。

旧个人结果配对手机收齐 A2 后可断开并直接使用家庭邀请码。Swift 包回归验证了旧、新两代次各自的 A1/A2、A2 已验签但未删条目的恢复、旧结果记录和密钥清理，以及活动配对、未收齐 A2 或身份及传输公钥不匹配时拒绝切换。iOS 模拟器走旧个人配对、A2 排空、断开与原凭据撤销、同设备家庭导入及重启激活。测试读取原 checkpoint、样本快照与首次采集截止时间，确认新代次首次读取沿用这些状态，并上传一条断开期间的增量删除记录，再收到新代次 A2。

行内评论 `discussion_r4750869422` 涉及旧单人库的已撤销代次。首次升级和既有 v3 启动事务为缺失的合法历史代次补建待对账撤销。仍在等待登记或登记失败的家庭代次保留原登记操作。当前撤销与成员删除也覆盖缺失的历史撤销操作。

以旧个人结果模式 SQLCipher 复验，仅有历史已撤销代次的设备在首次重配时即时对账。Relay 分别返回 200 `revoked` 或 404 `unknown_epoch`，两条路径均沿用原设备 ID 取得 201 邀请并激活为 200 `active`。Relay 离线期间重配返回 409，设备详情显示 `pending_revoke`，恢复后重试返回 200 `revoked`。兼有活跃与历史代次的设备在撤销当前代次前显示 `active`。当前代次撤销完成后，仍有历史失败时显示 `sync_failed`，以当前代次重试会为失败的历史撤销换发请求 ID，并保留待确认操作的原请求 ID。成员删除等待历史撤销确认后才完成。

复审补充了历史配对的标识校验。旧库升级预检和 Mac 仓库启动均核对 `rm3_pairings` 的 `device_id`、`epoch` 与配对正文，发现不一致时以 `MacConflict` 拒绝。历史撤销补建遇到非法标识时抛出 `ConfigError`。新增一项参数化回归，分别覆盖设备 ID 不一致、代次不一致和代次为非 UUID。三个用例在修复前均复现升级放行，修复后均验证 v2 升级预检拒绝且未创建管理密钥，以及 v3 重开拒绝且未写入撤销操作。

| 验证 | 结果 |
| --- | --- |
| 契约镜像与文档门禁 | 23 对镜像、33 项检查器测试、P0/P6 检查通过 |
| FM1 家庭仓库与 FM2 Relay 管理 | 本轮 45 项通过，含 3 个历史配对标识损坏变体 |
| health-server 与 RW3 私有协议 | 前轮 390 项通过，含 8 项历史撤销回归 |
| RW4 Storage 与桌面只读 | 前轮 204 项通过 |
| Relay 队列与个人 profile | 前轮 130 项通过 |
| RelaySecurity 与 RelayPhone | 前轮 52 项通过 |
| OpenHealthMac | 前轮 90 项通过，已 reset |
| iOS 26.4 模拟器 RelayAppTests 配对专项 | 前轮 3 项通过，包含旧个人配对保位点切换 |
| 相对 `main` 的差异空白检查 | 通过，零输出 |

本轮 Python 使用包含原生 SQLCipher 的 Python 3.12.13 隔离环境，FM1/FM2 测试输出一条 Starlette TestClient 弃用提示。RelaySecurity Swift 包清理和 iOS 临时 DerivedData 清理见前轮复验记录。

[本轮文件清单](pr55_family_upgrade_repair_2026_12_01_manifest.json)记录相对 `1e4917e7a58c4de41cbea0866f012e7df7a84af3` 的修复路径与 SHA-256，涵盖本次迁移、管理接口与回归测试。原自动化验收报告与清单作为历史证据保留。现场工作包状态见 [STATUS](../STATUS.md)。
