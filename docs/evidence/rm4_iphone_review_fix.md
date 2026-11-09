---
evidence_id: rm4-iphone-journal-recovery-2026-11-09
work_packages: [RM4]
checked_at: '2026-11-09T22:35:20.990389+08:00'
code_baseline: 4d3c7e4a4013d17ae099584803c2e02fbf2c7884
worktree_state: dirty
change_manifest: docs/evidence/rm4_iphone_review_fix_manifest.json
environment: iPhone XS Max 实体设备；iOS 18.7.7；当前 Apple Development 合成签名
data_class: 合成数据；一次性测试密钥；模型调用 0；Railway 操作 0
commands:
  - command: xcodebuild test -only-testing:HealthBridgeTests/RelayDeviceAcceptanceTests（独立合成 App；当前实体 iPhone）
    result: PASS
    exit_code: 0
  - command: devicectl device info files（独立 App 的 RM4DeviceAcceptance 子目录）
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS 仅指测试初始化中断恢复修复；RM4 整包仍为 PARTIAL。
  - 本轮 4 项执行通过，手动锁定检查跳过；此前已通过的手动检查正文未改变，不重复要求用户锁定。
  - 首轮手动锁定和全套回归证据保留原 manifest，不改写为当前补丁的运行结果。
---

# 真机测试初始化中断恢复修复

PR #23 审查指出：测试目录创建成功但 `cleanup.json` 尚未完成时，初始化中断会留下缺少 journal 的目录，导致下一次 `setUp` 无法恢复。该反馈成立，只影响验收工具。

修复后先在 `.preparing-<随机仓库 UUID>` 暂存目录写完整的公开 journal，再把目录移动到正式位置，之后才创建 Keychain 条目。未发布的暂存目录不会创建 key 或写入队列，恢复时可以清理。正式目录缺少或损坏 journal 则仍报错并保留，避免将可能关联 key 的状态当作无须清理。

新增用例覆盖无 journal、半写入 journal 的暂存目录恢复，以及已发布但缺 journal 的目录保留。当前实体 iPhone 上定向运行 5 项：4 通过、1 手动项跳过、0 失败；包含新恢复用例和原 Keychain、保护文件、A1/A2 三项回归。设备目录再次回读为 0 条目。原锁定/解锁检查正文未变，先前 1/1 的真实操作证据继续见[首轮真机报告](rm4_iphone.md)。

生产 App、协议、HTTPS、密钥保护和队列保留行为均未修改。无 Railway 或模型调用；Mac 睡眠继续暂缓。
