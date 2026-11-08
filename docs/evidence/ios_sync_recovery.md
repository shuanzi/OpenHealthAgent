---
evidence_id: ios-sync-recovery-2026-11-08
work_packages: [IOS-UI]
checked_at: '2026-11-08T10:27:28+08:00'
code_baseline: be0ab2bfba484a18645ecc14750a0f7eb1a85ff0
worktree_state: dirty
change_manifest: docs/evidence/ios_sync_recovery_manifest.json
environment: Xcode 27.2 (27B52)、iOS 26.4.1 Simulator、iPhone SE 3 375×667 pt、本地 ad-hoc 签名
data_class: 合成数据；临时文件 Outbox 与 MockURLProtocol；UI 使用显式内存 fixture
commands:
  - {command: 'XcodeBuildMCP test_sim: AppModelTests、FileOutboxStoreTests 与四项 UI 定向回归', result: PASS, exit_code: 0}
  - {command: 'python3 scripts/p5_acceptance.py', result: PASS, exit_code: 0}
  - {command: 'uv run --no-project --with markdown-it-py==3.0.0 --with PyYAML --with pytest make docs-check', result: PASS, exit_code: 0}
result: PASS
limitations:
  - 本次为 PR #17 同步恢复入口的定向回归，不替代全量 iOS 或签名 iPhone 验收。
  - 未连接真实健康数据或服务；服务修复后的接受响应由 MockURLProtocol 模拟。
---

# PR #17 同步恢复入口修复

审查指出合同不兼容或批次冲突只剩说明按钮，持久化失败队列因此无法恢复。同步页现提供“修复后重试”，调用既有 `AppModel.retryFailed()`；原生 info 说明先修复服务版本、配置或冲突。沿用忙碌与清理状态禁用规则，自动重试策略和网络协议没有改变。

## 回归结果

定向 **56 项通过：52 个单元测试、4 个 UI 测试**，无失败、跳过或运行时警告。P5 静态验收和文档检查通过。

- 持久化合同/冲突失败后重新打开 Outbox，前台同步、普通手动同步及网络恢复均不发送该批次；失败状态、尝试次数和待上传数量保持。
- 用户调用 `retryFailed()` 后发送原批次，POST 正文与持久化正文逐字节一致，随后取得状态；同一队列项变为 sent，待上传数归零，无需删除或更换身份。
- UI 中打开并关闭说明不会解除失败；点击恢复按钮才完成同步。合成 fixture 也阻止普通同步绕过显式恢复。
- SE 默认字号及最大辅助功能字号下，恢复按钮与 info 均可点击；另回归离线重试、暂停恢复及忙碌反馈。

| 默认字号 | 最大辅助功能字号 |
| --- | --- |
| ![合同错误恢复](assets/ios-sync-recovery/contract-se.png) | ![最大字体恢复](assets/ios-sync-recovery/largest-type-se.png) |

完整结果保存在本机 `/tmp/healthbridge-pr17-recovery.xcresult`。测试选择器：

```bash
xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj \
  -scheme HealthBridge -destination 'platform=iOS Simulator,name=HealthBridge Small iPhone' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES CODE_SIGN_IDENTITY=- \
  -only-testing:HealthBridgeTests/AppModelTests \
  -only-testing:HealthBridgeTests/FileOutboxStoreTests \
  -only-testing:HealthBridgeUITests/HealthBridgeUITests/testTerminalErrorsKeepQueueUntilExplicitRecovery \
  -only-testing:HealthBridgeUITests/HealthBridgeUITests/testTerminalRecoveryIsReachableAtLargestType \
  -only-testing:HealthBridgeUITests/HealthBridgeUITests/testOfflineKeepsQueueAndRetryRecovers \
  -only-testing:HealthBridgeUITests/HealthBridgeUITests/testPauseResumeAndSyncFeedback
```

## 变更与边界

生产行为只调整 `SyncStatusView.swift` 的恢复入口；`AppModel.swift` 只更新显式合成 fixture，另修改对应单元/UI 测试和 iOS README。原报告追加勘误，历史 manifest 保留。main 的新文档通过合并提交整合，保留 IOS-UI 与密文中转两边的记录；合并没有改变已测试的 iOS 源码。

该审查项已满足验收，无需进一步澄清。未部署、未使用真实健康数据、未调用模型，也未改变当前签名 iPhone 尚待验收的限制。
