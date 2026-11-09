---
evidence_id: rm4-iphone-lifecycle-review-fix-2026-11-09
work_packages: [RM4]
checked_at: '2026-11-09T23:09:32.125216+08:00'
code_baseline: c3993c547d0d419b739346c0fa7e0e3328b03a72
worktree_state: dirty
change_manifest: docs/evidence/rm4_iphone_lifecycle_review_fix_manifest.json
environment: iPhone XS Max 实体设备；iOS 18.7.7；Xcode 27.2；已核对独立合成签名/Keychain 组/profile
data_class: 合成数据；一次性测试密钥；业务模型调用 0；Railway 操作 0
commands:
  - command: PYTHONPATH=scripts python3 -m pytest -q scripts/test_rm4_iphone_lifecycle.py
    result: PASS
    exit_code: 0
  - command: xcodebuild build-for-testing（当前独立合成构建）
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm4_iphone_lifecycle.py --phase verify（安装前隔离门禁及原生核对）
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm4_iphone_lifecycle.py --phase observe（回前台与重开分别采样）
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS 仅覆盖本次验收工具修复与真实队列调度范围；首次解锁前仍待人工操作，RM4 仍为 PARTIAL。
  - 不可达 HTTPS origin 只验证网络失败时的恢复；A1 是准备夹具，未验证真实远端收件。
  - 本轮合成队列与公开恢复 journal 仍保留供首次解锁补测；Mac 睡眠和 Railway 部署均未执行。
---

# 真机生命周期验收的隔离与观察窗口修复

PR #24 的两条反馈均成立，修复与本轮真机复测通过。机器结果见[JSON](rm4_iphone_lifecycle_review_fix_results.json)。

## 安装前保护原 App

设备运行器现在先解析 `.xctestrun` 的宿主、测试 bundle、UI 目标与依赖产品，拒绝产品目录之外或无法解析的路径。实际 App/runner bundle ID 必须是两个固定的独立合成标识，测试 bundle 也必须属于合成命名空间；普通 HealthBridge 构建在调用任何设备命令之前就被拒绝。

运行前还检查 `codesign --verify --deep --strict`、实际签名的 application identifier、默认 Keychain access group、无共享 App Group、profile 授权/有效期及当前设备登记。profile 中的通配符不被当作实际共享组授权使用；实际签名组只能等于该 App 的独立身份，缺少显式组时按默认应用组核对。

4 项 Python 聚焦测试通过，覆盖普通 App 在设备接触/安装前被拒绝、共享 Keychain/App Group、错误身份/过期 profile，以及重开成功不得掩盖回前台失败。当前实际签名产物的正向门禁和原生内容/身份核对均通过。

## 分别观察回前台与重开

先前观察器只在回前台、终止、重开全部完成后保存恢复快照，因此不能独立证明回前台恢复。原报告的这项组合证据保留，其单独回前台结论由本次结果替代。

本次 UI 测试在回前台后保留独立窗口；观察器必须在进程开始终止前取得快照。后台快照也须在后台窗口结束前完成，否则报失败。重新执行真实生产 App 后获得以下结果（均为 UTC）：

| 阶段 | 队列最新更新时间 | 结论 |
| --- | --- | --- |
| 前台初期 | 15:05:03 | 基线 |
| 前台周期结束/进入后台 | 15:06:07 | 前台周期重试发生 |
| 后台第 5/63 秒 | 都为 15:06:07，全部批次时间列表相同 | 后台未继续周期重试 |
| 回前台，进程尚未终止 | 15:07:23 | 独立证明回前台恢复 |
| 终止并重开后 | 15:07:45 | 独立证明重开恢复 |

运行后再次在 iPhone 内核对原始批次和信封 hash、无 A2 标记与真实 Keychain 签名公钥，均通过。没有为适配测试改变生产轮询周期、失败退避或暂停行为。首次解锁前的检查仍需实际重启与系统状态证据，不能由上述重开 App 代替。
