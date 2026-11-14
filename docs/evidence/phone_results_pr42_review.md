---
evidence_id: phone-results-pr42-review-2026-11-14
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-14"
code_baseline: dfee1eac6af80b4661eb5c59774595e13f6ad1cc
worktree_state: dirty
change_manifest: docs/evidence/phone_results_pr42_review.json
environment: Docker Engine 29.8.2、iOS 26.4 模拟器、Swift 包和 Release 构建
data_class: synthetic
commands:
  - command: docker build --target validation -f deployment/railway/relay/Dockerfile -t <临时验证标签> .
    result: PASS
    exit_code: 0
  - command: docker run --rm --network none <临时验证标签> python -m pytest -q -c /dev/null --noconftest -p no:cacheprovider /validation/tests/test_results.py
    result: PASS
    exit_code: 0
  - command: docker build -f deployment/railway/relay/Dockerfile -t <临时默认标签> .
    result: PASS
    exit_code: 0
  - command: >-
      xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge
      -configuration Debug -destination 'platform=iOS Simulator,id=<本轮隔离设备>'
      -parallel-testing-enabled NO -derivedDataPath <本轮>
      -only-testing:HealthBridgeTests/RelayAppTests
      -only-testing:HealthBridgeTests/AppModelTests/testHealthBridgeAppHasOneForegroundSyncCallSite
      -resultBundlePath <本轮> CODE_SIGNING_ALLOWED=NO
    result: PASS
    exit_code: 0
  - command: >-
      swift test --package-path packages/relay-security --scratch-path <本轮> --filter 'PhoneOutboxTests/testResults'
    result: PASS
    exit_code: 0
  - command: >-
      xcodebuild build -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge
      -configuration Release -destination 'generic/platform=iOS Simulator'
      -derivedDataPath <本轮> CODE_SIGNING_ALLOWED=NO
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS 限于两项审查修复。本轮未重跑实体 iPhone、Railway 或恢复矩阵，手机结果整包仍为 PARTIAL。
  - 模拟器不具备实际设备的文件保护属性，测试用钩子只覆盖到期清理逻辑。
---

# 手机结果 PR #42 审查修复

两个可执行反馈均已修复并通过定向复审，分别涉及中转验证镜像和手机结果缓存。PR 审查基线为 `dfee1ea`，镜像修复提交为 `330bf9b`，iOS 修复提交为 `bcab71c`。验证时的各项输入见[输入与日志散列](phone_results_pr42_review.json)。此前[局域网双批次真机验收](phone_results_lan_normal.md)仍对应其原构建 `ebf3aa1`。

## Relay 验证镜像

旧 validation 镜像内的结果测试为 6 失败、4 通过，退出 1。六个失败均由 `/fixtures/relay_result_v1_vectors.json` 缺失导致。专用构建 context 现在只纳入这一个公开合成向量，并仅复制到 validation 阶段的 `/fixtures`。RM2 验收输入散列包括该向量。

修复后的实际 validation 容器以 `--network none` 执行同一文件，10 项通过、退出 0。默认 runtime 镜像保持 UID 与 GID `10001`、原 `health_server.relay_runtime` 启动命令，实际容器中无 `/validation`、`/fixtures` 或 `pytest`。本次镜像验证只运行测试和只读断言，已删除三个临时标签，临时容器回读为空。

## iPhone 结果缓存到期

用实际签名密文验证旧清理逻辑，结果内容到期后，磁盘缓存仍保留 1240 字节，XCTest 退出 65。修复后，本地清理以实际缓存和 A2 锚点的较早截止为准，与结果页面生命周期解耦。页面打开或关闭均可在到期时移除密文；替换为较新的结果后按新缓存的截止时间清理。返回前台或受保护数据再次可用时重新核对缓存，即使同步暂停也可清理。清理仅处理当前有效配对范围，定向用例的 HTTP 计数变化为 0。

iOS 26.4 模拟器 8 项和 Swift 包 `PhoneOutboxTests/testResults` 2 项通过。模拟器缺少真实设备的文件保护属性，磁盘生命周期测试使用仅在 `DEBUG` 且模拟器环境编译、默认关闭的测试钩子。Release 模拟器实际编译通过，二进制中没有该钩子和 USB 调试标记；Debug 二进制中的钩子用作阳性对照。实体设备和 Release 的文件保护检查保持原要求，本轮没有重新验收实体数据保护。合成测试零模型调用，Railway 未部署。
