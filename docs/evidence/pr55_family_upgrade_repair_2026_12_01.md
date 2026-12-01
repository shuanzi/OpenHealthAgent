---
evidence_id: pr55-family-upgrade-repair-2026-12-01
work_packages: [FM1, FM2, FM3]
checked_at: '2026-12-01T15:41:00+08:00'
code_baseline: 1e4917e7a58c4de41cbea0866f012e7df7a84af3
worktree_state: dirty
change_manifest: docs/evidence/pr55_family_upgrade_repair_2026_12_01_manifest.json
environment: macOS arm64，Python 3.12.13 隔离环境，原生 sqlcipher3
data_class: 合成健康批次、临时 SQLCipher、进程内 Relay、回环 TLS、模拟器内注入的 HealthKit 读取记录
commands:
  - command: make contract-mirrors && make docs-check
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

| 验证 | 结果 |
| --- | --- |
| 契约镜像与文档门禁 | 23 对镜像、33 项检查器测试、P0/P6 检查通过 |
| health-server 与 RW3 私有协议 | 前轮 382 项通过，含 3 个乱序与兼容用例 |
| RW4 Storage 与桌面只读 | 前轮 204 项通过 |
| Relay 队列与个人 profile | 前轮 130 项通过 |
| RelaySecurity 与 RelayPhone | 52 项通过 |
| OpenHealthMac | 90 项通过 |
| iOS 26.4 模拟器 RelayAppTests 配对专项 | 3 项通过，包含旧个人配对保位点切换 |
| 相对 `main` 的差异空白检查 | 通过，零输出 |

前轮 Python 通过隔离环境解释器执行，Agent CLI 子进程显式沿用测试解释器和对应的 PATH，TLS 回归通过。两组 Python 输出各有一条 Starlette TestClient 弃用提示。本轮复跑 Swift、iOS 配对专项、文档与差异空白门禁，两个 Swift 包均已 reset，临时 DerivedData 已清理。

[本轮文件清单](pr55_family_upgrade_repair_2026_12_01_manifest.json)记录相对 PR 提交的修复路径与 SHA-256。原自动化验收报告与清单作为历史证据保留。现场工作包状态见 [STATUS](../STATUS.md)。
