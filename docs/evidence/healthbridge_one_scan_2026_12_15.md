---
evidence_id: IOS-DAILY-ONE-SCAN-2026-12-15
work_packages: [IOS-DAILY]
checked_at: "2026-12-15"
code_baseline: ee33fc2868cfbee1f2ccf2a97030a82208c824bd
worktree_state: dirty
change_manifest: docs/evidence/healthbridge_one_scan_2026_12_15.json
environment: isolated-family-relay-macos-swift-ios-simulator-and-in-place-upgrade
data_class: synthetic-and-redacted-installation-metadata
commands:
- command: python -m pytest -q services/health-server/tests/test_combined_pairing.py services/health-server/tests/test_ftue_mailbox_and_bootstrap.py services/health-server/tests/test_fm2_relay_admin.py
  result: PASS
  exit_code: 0
  summary: 111 passed
- command: python -m pytest -q scripts/mac_processor_tests
  result: PASS
  exit_code: 0
  summary: 420 passed
- command: python -m pytest -q scripts/relay_queue_tests scripts/relay_tests/test_daily_crypto.py
  result: PASS
  exit_code: 0
  summary: 80 passed
- command: swift test --package-path apps/macos-openhealth
  result: PASS
  exit_code: 0
  summary: 263 passed with the Python service available
- command: swift test --package-path packages/relay-security
  result: PASS
  exit_code: 0
  summary: RelaySecurity 39 and RelayPhone 58 passed
- command: xcodebuild test -scheme HealthBridge -only-testing:HealthBridgeUITests/HealthBridgeUITests/testDailyAccessHasNoPlaintextInvitationEditor -only-testing:HealthBridgeUITests/HealthBridgeUITests/testFamilyMailboxNetworkFailureRevealsOfflineOptionsAndCanDiscard -only-testing:HealthBridgeUITests/HealthBridgeUITests/testMacCodeRoutesFamilyWithoutDisconnectingActiveDevice -only-testing:HealthBridgeUITests/HealthBridgeUITests/testOneScanReviewsBeforeSendingAndOffersSyncOnly
  result: PASS
  exit_code: 0
  summary: 4 passed
- command: xcodebuild test -scheme HealthBridge -only-testing:HealthBridgeTests/DailyHealthTests/testWrongFamilyInvitesExplainRecoveryWithoutEchoingCredentials -only-testing:HealthBridgeTests/RelayAppTests/testFamilyDraftCancelAndReplacementPreserveHealthCheckpointAndHealMissingKey -only-testing:HealthBridgeTests/RelayAppTests/testFamilyMailboxResumesWithSameEncryptedResponseAndAutoUploadsAfterSignedConfirmation -only-testing:HealthBridgeTests/RelayAppTests/testOneScanAnalysisTransferFailureDoesNotBlockActivationAndRetriesAfterRestart -only-testing:HealthBridgeTests/RelayAppTests/testOneScanCancelAndActiveScanPreserveEstablishedPairing -only-testing:HealthBridgeTests/RelayAppTests/testOneScanDailyReadDuringUploadKeepsLocalStateInsteadOfOffline -only-testing:HealthBridgeTests/RelayAppTests/testOneScanFamilyDraftPersistsAnalysisKeyAndFullResponseAcrossRestart -only-testing:HealthBridgeTests/RelayAppTests/testOneScanInterruptedDisconnectCanReopenRebindAndDiscardCandidate
  result: PASS
  exit_code: 0
  summary: 8 passed
- command: xcodebuild -scheme HealthBridge -configuration Release -destination generic/platform=iOS build
  result: PASS
  exit_code: 0
- command: codesign --verify --deep --strict <app>
  result: PASS
  exit_code: 0
  summary: signed Mac and iPhone applications
- command: launchctl print <owner-job> and local owner status and Relay verification
  result: PASS
  exit_code: 0
- command: xcrun devicectl device install app --device <device> <signed-app>
  result: PASS
  exit_code: 0
- command: xcrun devicectl device process launch --no-activate --device <device> <bundle>
  result: PASS
  exit_code: 0
- command: xcrun devicectl device copy from --device <device> --domain-type appDataContainer --domain-identifier <bundle> --source <daily-cache> --destination <private-temporary-file>
  result: PASS
  exit_code: 0
  summary: compared device, grant, public key identities, scope, policy version and presence of both encrypted slots
result: PASS
limitations:
- 三种新配对路径使用合成身份和临时仓库。Vision 识别程序生成的二维码，未用摄像头重新绑定日常使用的 iPhone。
- 隔离 Relay 使用实际 ASGI 路由和队列。公网传输、真实用户重新配对与连续 48 小时离线不在本次合成验收范围。
---

# 一次扫码连接 iPhone

[家庭协议](../../contracts/family_warehouse_and_agent_v1.md#oha-family-pair-v2-一次扫码连接)允许手机在同一回码中选择本人分析或仅同步。在线只核对一次完整回码的六位短码。未修改 Relay 路由、信箱容量、原始数据同步协议和 A2。

## 跨端验证

隔离 Mac Owner 生成邀请，Mac Swift 渲染二维码，Vision 读回完整 1,412 字节。手机 Swift 构造回码并加密，真实 Relay 信箱收取，Mac Owner 解密、验签，桌面 Swift 复核范围、短码，再向 Owner 提交登记。手机 Swift 校验激活签名。三轮分别使用独立的临时数据目录和测试密钥。

| 手机选择 | 信箱密文字节 | 结果 |
| --- | ---: | --- |
| 五组、60 天、关闭简报 | 1,494 | 手机成功验证并解密今日与历史摘要 |
| 收窄到心率与睡眠、7 天、隐藏评分 | 1,442 | Mac 按收窄范围授权，手机成功验证并解密两份摘要 |
| 只同步 | 576 | 已配对，未创建分析授权和开通请求 |

[服务端集成测试](../../services/health-server/tests/test_combined_pairing.py)覆盖不匹配证明、错设备、越权、降级、过期、离线确认、激活前撤销、同设备再次配对和开通响应丢失。模拟分析登记返回 503 时，同步仍取得并验证 A2，恢复后可读取本次授权对应的摘要。

[桌面测试](../../apps/macos-openhealth/Tests/OpenHealthMacTests/CombinedPairingTests.swift)使用 Python 生成的固定向量，验证二维码读回、独立签名、短码和范围。[手机测试](../../packages/relay-security/Tests/RelayPhoneTests/FamilyOneScanTests.swift)覆盖草稿密钥、重启恢复和撤销。模拟器核验确认前不发回码、仅同步、误扫时保留已有配对、信箱不可用时显示离线导入方式。

首次运行时，两个 Python 测试目录的同名模块冲突，已按目录分进程执行。Mac 首次全量中两个既有性能与刷新用例失败，单独重测及最终全量通过，未调整阈值。iOS 界面用例首次未进入目标标签页，修正测试数据后重跑通过。


## 授权恢复

测试先模拟分析草稿转存失败，确认家庭身份已持久化后仍能开始同步，重启并再次打开每日页可重试分析。再模拟断开过程中终止，确认旧候选不会阻止为同一设备生成新代次或取消草稿。最后在上传等待 Relay 时切日，确认旧版配对及新版待开通设备均保留原本的本地状态，不误报离线。


## 已配对设备原位升级

- 已备份 Mac 加密库、启动配置和原桌面程序，以新目录启动服务。第一次请求桌面退出未生效，服务和数据库仍在原版本。确认进程路径、窗口不在前台且没有待登记操作后，停止该进程再切换。更新后校验安装文件、签名、运行进程与服务目录，原设备、配对代次、授权版本和范围一致。线上 Relay 的管理认证与信箱探测均通过，未变更线上部署或持久卷。
- 已在 iPhone Air 原位安装签名发行包并以后台方式启动。安装回执和设备清单指向同一份新应用，进程可见。更新前后以及启动后读取授权元数据，确认身份、授权、验签公钥、接收密钥标识、策略版本及范围一致，今日与历史密文均存在。临时副本随检查删除。签名描述文件到期时间为北京时间 2026-12-17 23:13。
- 现场核验覆盖已有配对的升级和兼容性。没有撤销本人授权、重配手机或用真实身份创建测试邀请。上次现场数据接收验证见[今日与历史回读](healthbridge_daily_history_2026_12_15.md)。
