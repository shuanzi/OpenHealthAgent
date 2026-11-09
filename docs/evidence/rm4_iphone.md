---
evidence_id: rm4-physical-iphone-2026-11-09
work_packages: [RM4]
checked_at: '2026-11-09T22:28:29.738900+08:00'
code_baseline: d1d82baa4537024790b3fa40629f2d50a814572b
worktree_state: dirty
change_manifest: docs/evidence/rm4_iphone_manifest.json
environment: iPhone XS Max 实体设备；iOS 18.7.7；USB；Xcode 27.2；Apple Development 签名
data_class: 合成数据；一次性测试密钥；模型调用 0；Railway 操作 0
commands:
  - command: xcodebuild build-for-testing（独立合成标识；当前实体 iPhone）
    result: PASS
    exit_code: 0
  - command: xcodebuild test-without-building -only-testing:HealthBridgeTests（首次真机运行）
    result: FAIL
    exit_code: 65
  - command: XcodeBuildMCP test_sim（两项 Mac 源码检查）
    result: PASS
    exit_code: 0
  - command: xcodebuild test（当前真机单元测试与中转 UI 定向复测）
    result: PASS
    exit_code: 0
  - command: xcodebuild test-without-building（RM4ManualProtection.xctestrun；实体 iPhone 手动锁定/解锁）
    result: PASS
    exit_code: 0
  - command: make docs-check contract-mirrors
    result: PASS
    exit_code: 0
  - command: python3 scripts/p5_acceptance.py
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 四项原生设备检查及当前真机回归/UI 通过；整包条件未全部覆盖。
  - 受控协议响应不建立网络连接，不能当作实体 iPhone 到 Mac 的 HTTPS 端到端证据。
  - 重启首次解锁前和携带真实队列的后台调度仍未验收；已解锁后再次锁定不替代前者。
  - R18 Mac 睡眠继续暂缓；不配置 Railway，不读取真实 HealthKit，不调用模型。
---

# RM4 实体 iPhone 合成验收

已在当前签名的 iPhone XS Max / iOS 18.7.7 上运行原生检查。四项原生专项、真机回归与中转 UI 通过，整个 RM4 仍为 PARTIAL。机器结果见 [JSON](rm4_iphone_results.json)，可复跑方法见 [runbook](../deployment/relay_phone.md#当前签名-iphone-验收)。

## 签名、安装与范围

从已合并 PR #22 的 `main@d1d82ba` 新建 `codex/rm4-iphone-acceptance`，建立时与 `origin/main` ahead 0 / behind 0。没有修改另一个 iOS worktree。

使用独立 `local.openhealthagent.rm4synthetic.HealthBridge` App 容器，保留设备原有应用。复用已授权的本机开发身份，没有创建或撤销证书。Xcode 为本次标识生成开发 profile，包含当前设备，应用标识与签名一致，`codesign --verify --strict` 返回 0；有效期为 2026-11-16 14:13:22 UTC。签名未声明共享 Keychain 组，默认应用组被 profile 授权，并以真实 SecItem 存取成功验证。HealthKit entitlement 保持原配置，但本轮不请求真实健康权限或读取真实样本。

首次启动被 iOS 开发者信任拦截，用户完成手机上的授权后，后续测试成功启动。此启动失败与业务逻辑无关，未通过修改签名检查或设备安全设置绕过。

## 已观察结果

| 检查 | 结果与证据范围 |
| --- | --- |
| 原生 Keychain | PASS：实际创建/读取 32 字节合成 key，属性为 WhenUnlockedThisDeviceOnly、不同步；重复创建、错误用途、key ID、仓库均拒绝；删除后不可读取 |
| 文件保护 | PASS：真实 iOS 容器的根、空 staging、发布前 staging 与最终文件均为 Complete Protection、排除备份；发布前故障保留原字节并移除临时 staging |
| 原生 Outbox | PASS：真实 Keychain 与文件；checkpoint 未提交不发送，A1 保留，伪造 A2 拒绝，同 owner 断开/重开/重连保留，合法 A2 才清理，本机删除移除签名 key |
| 初次全套单元测试 | 174 项：171 通过、1 手动检查跳过、2 失败；失败项读取 Mac 源码路径，在物理 iPhone 上不可达 |
| 源码检查修复 | 两项限定在 Simulator；原断言保留，当前源码在模拟器 2/2 通过。真机跳过不算通过 |
| 修正后真机回归 | PASS：174 项中 171 通过、0 失败、3 跳过（2 源码检查已在模拟器通过；1 手动保护检查另跑）；exit 0 |
| 真机中转 UI | PASS：四种状态、A1 本机删除风险提示及合成配对入口，定向 1/1 通过；使用合成 fixture，不读取真实 HealthKit |
| 实际锁定/解锁 | PASS：独立手动测试 1/1，37.142 秒；用户锁定 iPhone 约 15 秒；观察到 protected data 不可用、文件拒绝与原生 Keychain -25308，解锁后原字节与 key 恢复 |
| 原生清理 | 四项原生检查 teardown 均成功：逐 key 删除并核对 errSecItemNotFound。使用 devicectl 回读本验收目录，条目数为 0。公开 journal 支持中断后继续清理 |

新增测试代码只进入 XCTest bundle。协议 peer 是内存受控响应，不连 `.invalid` origin；原生 key 和文件是真实设备对象。UI 的合成 fixture、Swift/Python 本地端到端、实体设备检查分别记账，不能互相代替。

## 未完成项与结论

重启首次解锁前的行为、携带真实待确认队列的前后台调度，以及 iPhone 经 HTTPS 到 Mac 的全链路尚未形成证据。已完成的 iPhone 再锁定测试与用户暂缓的 Mac 睡眠是不同检查；不能把一个条件的结果扩大到其他条件。

独立合成 App 与 UI runner 保留，供后续继续验收；测试 key 与临时记录已清理。若用户临时修改了自动锁定时间，可恢复原设置。没有移除原应用、撤销开发证书或清除其他 Keychain 条目。

本轮只增加验收测试及运行/结果文档，未修改生产协议或放宽 HTTPS、密钥、队列保留条件。无真实健康数据、模型请求或 Railway 操作。未满足项保留待验，不提前宣称 RM4 整包完成。

## 后续审查修复

PR #23 的初始化 journal 中断恢复问题已修复并在当前实体 iPhone 复测。该补丁的范围、命令与新 manifest 单独见[审查修复记录](rm4_iphone_review_fix.md)，不改写上文首轮运行结果与原 manifest。
