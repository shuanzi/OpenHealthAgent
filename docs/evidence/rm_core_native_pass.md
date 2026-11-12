---
evidence_id: rm-core-native-pass-2026-11-11
work_packages: [RM3, RM4, RM5]
checked_at: '2026-11-11T20:50:17+08:00'
code_baseline: 540f06b5e95ed23c4dd5ab5f6537bd59a6517a2f
worktree_state: clean
environment: macOS 27.2 arm64，Aqua 登录会话，原签名 Keychain helper 与独立 worker，Swift 合成客户端和本地 loopback relay
data_class: 合成数据、一次性测试密钥、业务模型调用 0、Railway 写操作 0
commands:
  - command: /usr/bin/log show（两次失败的窄时间窗口，仅提取 Keychain 错误）
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm5_remote_session.py --self-test --core-only（本地 loopback、新输出目录）
    result: PASS
    exit_code: 0
  - command: xcodebuild build -destination generic/platform=iOS（同基线、独立合成 bundle ID、现有开发签名）
    result: PASS
    exit_code: 0
  - command: codesign --verify --deep --strict、profile/访问组校验和 devicectl list devices（签名构建后的只读预检）
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - PASS 仅覆盖本地正常业务闭环、该会话安全门禁和清理。签名构建后的设备准备另记，当前开发连接断开，安装、启动及实体 iPhone HTTPS 为 NOT_RUN。
  - 两次 -25308 可定位到 Keychain 当时锁定。日志不提供当时的屏幕状态或导致 Keychain 锁定的原因。
  - 异常与恢复及 iPhone 首次解锁前验收继续后置。RM3、RM4、RM5 整包仍为 PARTIAL。
---

# 原生 Mac 正常闭环通过

[PR #31](https://github.com/shuanzi/OpenHealthAgent/pull/31) 合并后的 `main@540f06b` 本地复跑退出 0。Swift 合成客户端经 loopback relay 与原生 Mac owner、独立签名 worker 完成一批数据的正常闭环。[机器结果](rm_core_native_pass_results.json)

## Keychain -25308 排查

[此前两次预检](rm_core_priority.md) 分别在 10:33:05 和 10:38:52（UTC+8）创建测试密钥时退出。对应窗口的 macOS 安全日志都记录了 `keychain is locked` 和 `Interaction is not allowed`。本次在 Aqua 登录会话复用原签名产物，源码、产物哈希及 entitlement 校验通过。原生 Keychain 完成测试密钥的创建、读取和删除，清理后读回条目不存在。没有改动 Keychain 配置或代码。[Apple 错误说明](https://developer.apple.com/documentation/security/errsecinteractionnotallowed)

## 闭环证据

| 观察点 | 结果 |
| --- | --- |
| A1 后，Mac 尚未取件 | Outbox 未确认批次 1，等待 Mac 1，Mac 事实 0 |
| Mac 入库并发布 A2 | SQLCipher 事实 1、批次 1、已发布回执 1，FULL 同步，worker 完成数 0；在线提交 1.264 秒 |
| Swift 客户端验证 A2 | 未确认批次降到 0，验证后的批次文件移除，worker 尚未启动 |
| 独立 worker 完成 | 完成任务 1、完成审计 1，持久化结果与确定性输出一致 |
| 本地安全门禁和清理 | HMAC、即时重放、角色与路由检查通过，SQLCipher 未发现明文哨兵。测试密钥、仓库和临时配置已清理，loopback 监听关闭 |

## 实体 iPhone 准备

随后从同一基线构建 `local.openhealthagent.rm4synthetic.HealthBridge`。严格签名校验通过，应用标识、独立 Keychain 访问组和 profile 授权相符，profile 包含目标 iPhone XS Max，有效至 2026-11-16 22:13:22（UTC+8）。设备已配对，开发连接读回为 disconnected，DDI 服务不可用。本次只做签名构建和只读检查，设备安装、启动及 HTTPS C01–C06 均为 NOT_RUN。剩余条件见[核心验收计划](../deployment/relay_core_acceptance.md#4-运维清理与最小剩余条件)。

本次仓库变更仅记录验收、状态和执行前条件，保留历史证据。正常闭环使用合成数据、一次性密钥和确定性 worker，业务模型调用为零。异常与恢复继续后置，Railway 创建与部署暂停。
