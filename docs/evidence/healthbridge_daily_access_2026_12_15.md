---
evidence_id: IOS-DAILY-ACCESS-2026-12-15
work_packages: [IOS-DAILY]
checked_at: "2026-12-15"
code_baseline: ee33fc2868cfbee1f2ccf2a97030a82208c824bd
worktree_state: dirty
change_manifest: docs/evidence/healthbridge_daily_access_2026_12_15.json
environment: signed-iphone-macos-family-desktop-ios-simulator
data_class: synthetic-and-redacted-operational-metadata
commands:
- command: xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination <simulator> -only-testing:HealthBridgeTests/DailyHealthTests
  result: PASS
  exit_code: 0
  summary: 10 tests and 4 targeted daily UI tests in the same run
- command: xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination <simulator> -only-testing:HealthBridgeTests/RelayAppTests/testDisconnectedFamilyModelReopensSameDeviceDraftAndResumesA1Batch
  result: PASS
  exit_code: 0
  summary: 5 targeted pairing and recovery tests including same-device retry
- command: OPENHEALTH_PYTHON=<venv-python> swift test -c release --package-path apps/macos-openhealth --scratch-path <build> --skip-build
  result: PASS
  exit_code: 0
  summary: 253 passed on rerun with SQLCipher fixtures enabled
- command: codesign --verify --deep --strict <app>
  result: PASS
  exit_code: 0
  summary: phone and Mac applications
- command: xcrun devicectl device install app --device <device> <signed-app>
  result: PASS
  exit_code: 0
  summary: installation confirmed against device app inventory
result: PARTIAL
limitations:
- 原设备配对已撤销，尚未观察到同设备新代次激活、每日授权及手机接收。
- Mac 的撤销确认弹窗已构建，未在本人设备上实际执行撤销操作。
---

# 每日健康授权入口与配对恢复

[三端首次更新](healthbridge_daily_field_2026_12_15.md)后，现场发现家庭配对码被导入了每日分析授权页。只读检查时原手机配对已经撤销，家庭服务仍在运行。未根据操作顺序推断撤销原因。未记录邀请内容、健康数据或身份标识。

## 修复和回归

- iPhone 扫描和粘贴共用原授权校验。页面只保存通过校验的邀请，不再显示输入原文。校验失败后，在线信箱和离线两种家庭配对码均提示先检查设备是否已配对。其他无效输入保留通用错误信息。
- Mac 标明家庭配对码用途，在已配对设备行保留「每日健康」，撤销配对前要求核对设备名及影响。未修改原有配对协议、授权条件、后端和 Relay。
- 重新安装后核对了 iPhone 应用路径和 Mac 桌面签名、二进制及进程。切换桌面 App 时仓库常驻进程未重启。
- 模拟器的配对恢复测试确认同一设备断开后保留读取位置及待确认批次，换代后以原批次编号重投。Mac 测试首次缺少 Python 路径，7 项跳过。指定 Python 后一次记录筛选测试观察到两次请求，单独复测与原构建全量复跑均通过，未修改该模块或放宽断言。

## 现场状态

邀请到期后在 Mac 只读复核，确认该邀请已过期、未消费，原设备仍为已撤销。仓库服务正常，Relay 管理鉴权通过。恢复时按[同设备重新配对](../deployment/family_warehouse_and_agent_runbook.md#33-已撤销设备保持原-device_id-重新配对)生成新邀请。恢复后再单独开通每日分析。真机接收与真实离线观察仍待验收。
