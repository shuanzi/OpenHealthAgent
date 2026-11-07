---
evidence_id: rw4-pairing-reconnect-2026-11-07
work_packages: [RW4]
checked_at: '2026-11-07T13:45:55+08:00'
code_baseline: 4e8270306ea3a0fac2d0ab5f83b22739a1d28d2e
worktree_state: dirty
change_manifest: docs/evidence/rw4_pairing_reconnect_manifest.json
environment: macOS、Xcode；iOS 26.4 iPhone 17 Pro Simulator，ad-hoc 签名
data_class: 临时合成 Outbox、隔离 UserDefaults、测试凭据；模型调用 0
commands:
  - command: "xcodebuild -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,id=99D9E505-530C-4B09-9AA6-475C8B6BC383' -derivedDataPath /tmp/oha-rw4-ios-build -only-testing:HealthBridgeTests CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=- test"
    result: PASS
    exit_code: 0
  - command: "uv run --no-project --with 'pytest>=8.0' python -m pytest -q scripts/test_p5_acceptance.py"
    result: PASS
    exit_code: 0
  - command: python3 scripts/p5_acceptance.py
    result: PASS
    exit_code: 0
  - command: "uv run --no-project --with 'markdown-it-py==3.0.0' --with 'PyYAML>=6.0' --with 'pytest>=8.0' make docs-check"
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - 仅覆盖本地合成 iOS 配对与队列保护；不是当前签名 iPhone、真实 HealthKit 或 Railway 远端验收。
  - 初次针对旧实现运行两个新增重连测试，均按预期失败，xcodebuild 退出码 65；修复后全量单元测试通过。
---

# RW4 断开后重连修复验收

[PR #15](https://github.com/shuanzi/OpenHealthAgent/pull/15) 的队列归属意见成立，已修复。编辑前已核实仓库为 shuanzi/OpenHealthAgent，工作树为 OpenHealthAgent-rw4-storage，分支 codex/rw4-storage-design；本地 HEAD 与 PR head 均为上列基线，工作树干净。

## 原因与修改

断开同步会清除活动配对与 Keychain secret，但保留 Outbox。旧配对提交器将“无活动配对”视为更换设备，只要队列未空就拒绝，导致原设备也无法恢复配对。新增的待上传、失败队列测试都在断开并重载存储后复现 pendingOutboxForPreviousDevice。

FileOutboxStore 从所有非 sent 批次读取 device ID 集合，SecurePairingCommitter 要求每个未完成批次都属于候选设备。归属已经随批次持久化，无需新建存储字段或迁移；不依赖被清除的活动配对，也不改写保留批次。AppModel 仍先验证候选 Server 与凭据，再提交配对；重连保持暂停，后续恢复同步由用户操作。

主要变更为 [Outbox 归属查询](../../apps/ios-healthbridge/HealthBridge/Persistence/FileOutboxStore.swift)、[提交保护](../../apps/ios-healthbridge/HealthBridge/Persistence/PairingStore.swift)、[生产接线](../../apps/ios-healthbridge/HealthBridge/App/AppModel.swift)及[回归测试](../../apps/ios-healthbridge/HealthBridgeTests/PairingSecurityTests.swift)。[合同](../../contracts/post_p6_cloud_storage_security.md)及镜像补充恢复语义；文件摘要见[本次 manifest](rw4_pairing_reconnect_manifest.json)。

## 验证结果

| 场景 | 结果 |
| --- | --- |
| 待上传 / 失败队列断开后重连 | 分别重建 PairingStore 与 FileOutboxStore；其他设备被拒绝且未写入凭据，原设备恢复配对，原批次正文及状态保留 |
| 混合设备队列 | 即使候选设备等于活动配对，也不能接管其他设备的批次；没有重试时间的终止失败同样参与归属检查 |
| 已发送队列 | 重载后不阻止断开状态下配对新设备 |
| 配对与同步回归 | 159 项 iOS 单元测试通过，含新增 4 项及既有候选凭据验证失败、写入回滚、Keychain、Outbox 与同步用例 |
| 安全扫描 | P5 扫描器 62 项测试及静态验收通过 |
| 文档与镜像 | 105 份 Markdown、534 个本地链接、15 对镜像、33 项检查器测试及 P0/P6 静态门槛通过 |

## 范围与结论

本条意见已处理，无需额外产品裁决。原有[RW4 本地验收记录](rw4_local_security.md)和 manifest 保留为历史快照。本次未部署 Railway、未访问真实健康数据、未调用模型；RW4 整包仍为 PARTIAL，当前签名 iPhone 和远端条件仍待后续验收。
