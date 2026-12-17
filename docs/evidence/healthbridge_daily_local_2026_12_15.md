---
evidence_id: IOS-DAILY-LOCAL-2026-12-15
work_packages:
- IOS-DAILY
checked_at: "2026-12-15"
code_baseline: ee33fc2868cfbee1f2ccf2a97030a82208c824bd
worktree_state: dirty
change_manifest: docs/evidence/healthbridge_daily_local_2026_12_15.json
environment: local-macos-ios-26-4-1-simulator-python-3-12
data_class: synthetic-and-metadata-only
commands:
- command: make health-server-check
  result: PASS
  exit_code: 0
  summary: 847 passed
- command: PYTHONPATH=services/health-server python3 -m pytest -q scripts/relay_queue_tests scripts/relay_tests/test_daily_crypto.py --durations=6
  result: PASS
  exit_code: 0
  summary: 80 passed
- command: PYTHONPATH=services/health-server python3 -m pytest -q scripts/mac_processor_tests --durations=5
  result: PASS
  exit_code: 0
  summary: 420 passed
- command: PYTHONPATH=services/health-server python3 -m pytest -q scripts/mac_processor_tests/test_daily_integration.py
  result: PASS
  exit_code: 0
  summary: 2 passed including late brief publication and isolation across three devices
- command: swift test --package-path packages/relay-security
  result: PASS
  exit_code: 0
  summary: 39 security and 52 phone tests passed
- command: swift test --package-path apps/macos-openhealth
  result: PASS
  exit_code: 0
  summary: 253 tests passed
- command: python3 scripts/p5_acceptance.py
  result: PASS
  exit_code: 0
  summary: P5 static acceptance passed
- command: PYTHONPATH=scripts python3 -m pytest scripts/test_p5_acceptance.py -q
  result: PASS
  exit_code: 0
  summary: 181 passed
- command: >-
    xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge
    -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" -parallel-testing-enabled NO
    -only-testing:HealthBridgeTests
    -only-testing:HealthBridgeUITests/HealthBridgeUITests/testDailyHealthDateDetailsAndHideScores
    -only-testing:HealthBridgeUITests/HealthBridgeUITests/testDailyWaitingKeepsLocalRecordsAvailable
    -only-testing:HealthBridgeUITests/HealthBridgeUITests/testDailyKeepsReadingScopeShortcut
    -only-testing:HealthBridgeUITests/HealthBridgeUITests/testCoreNavigationDataAndNativeInfo
  result: PASS
  exit_code: 0
  summary: 483 unit tests with 6 physical-device skips and zero failures, 4 UI tests passed before final UI fixes
- command: >-
    xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge
    -destination "platform=iOS Simulator,id=$SIMULATOR_UDID" -parallel-testing-enabled NO
    -only-testing:HealthBridgeTests/DailyHealthTests -only-testing:HealthBridgeTests/AppShellTests
    -only-testing:HealthBridgeUITests/HealthBridgeUITests/testDailyHealthDateDetailsAndHideScores
    -only-testing:HealthBridgeUITests/HealthBridgeUITests/testDailyWaitingKeepsLocalRecordsAvailable
    -only-testing:HealthBridgeUITests/HealthBridgeUITests/testDailyKeepsReadingScopeShortcut
    -only-testing:HealthBridgeUITests/HealthBridgeUITests/testCoreNavigationDataAndNativeInfo
  result: PASS
  exit_code: 0
  summary: 11 unit tests and 4 UI tests passed
result: PASS
limitations:
- 通过范围限本地自动化。合成客户端、进程内传输、独立 Swift 验证和模拟器 UI 分层运行。
- 未部署，未使用个人数据或真实设备。实际锁屏、离线、扫码、迁移和现场性能尚待确认。
---

# 每日健康本地验证

仅对应[每日协议](../../contracts/daily_display_v1.md)在[本次工作树](healthbridge_daily_local_2026_12_15.json)中的本地检查。整体状态见 [STATUS](../STATUS.md)。

## 已验证

- [合成链路](../../scripts/mac_processor_tests/test_daily_integration.py)使用临时 SQLCipher 仓库、真实 Mac 和 Relay 请求处理器、临时密钥与进程内传输。模拟手机完成 A1、Mac 入库、A2 验签、当前与历史解密。历史未送达回执不阻塞新分析，在途回执优先。晚报单独归档后只更新当前包。缩权后旧密文不可再取，撤权后原 A2 仍可查询。另以两成员三台合成设备验证内容归属和错钥拒绝。
- [Mac 投影](../../scripts/mac_processor_tests/test_daily_projection.py)以 179 天合成输入覆盖近 60 天，检查参考基线、六维趋势、训练关联、删除、授权和默认关闭简报。额外交叉检查把这组输入及两份简报经 Python 加密，再用 Swift 验签、解密并解码。当前包 5801 字节，历史包 178978 字节，两端引用匹配，首页选中晚报。该次 Mac 单次解码约 12 和 96 毫秒，不能推算真机延迟。
- [Relay 测试](../../scripts/relay_queue_tests/test_daily_relay.py)和[手机测试](../../packages/relay-security/Tests/RelayPhoneTests/DailyPhoneTests.swift)检查待核对回码、已接收范围、授权不可用三种状态，以及密文持久化、回看按需取历史、日期和周明细裁剪、隐藏评分和撤权。模拟时钟验证当前包签发后 172799 秒可读，172800 秒整失效。历史包独立上限 72 小时，当前包失效时一并停用。手机不为下载续时。
- 回退演练在隔离合成卷上先撤权，再由新版工具回退下行表，用基线 `ee33fc2` 的队列实现重开。既有 A2 可读，原 A1 重试幂等。再次升级后已撤授权保持失效。步骤见[家庭运行手册](../deployment/family_warehouse_and_agent_runbook.md)。
- iOS 模拟器验证合成模式、选组、等待 Mac、日期与详情、隐藏评分、读取范围入口、跨日选择、迟到响应以及建议顺序。模拟器测试需使用默认签名，关闭签名会使已有钥匙串用例报 `-34018`。未调整静态检查或生产权限。
- 模拟器全量单测在收尾调整前执行，483 项中 477 项通过，6 项依赖实体 iPhone 的用例跳过，另有 4 项 UI 通过。后续修正晨晚报与训练建议顺序、跨日跟随、周行和授权页状态后，最终构建重跑 11 项聚焦单测与相同 4 项 UI，均通过。两次结果有重叠。

## 尚待现场核验

用已授权的测试设备和家庭测试环境复验原配对升级、面对面授权及撤销、锁屏和回前台、跨时区、历史读取权限和多来源合并。记录实际 120 天回补期间的 A2 延迟、页面首屏与历史解析耗时、内存峰值，以及设备断网跨越 48 小时后的行为。本轮未接触现有家庭服务、真实 Keychain 凭据、个人健康记录或外部 Agent。
