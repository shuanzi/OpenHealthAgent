---
evidence_id: rm4-iphone-reboot-2026-11-09
work_packages: [RM4]
checked_at: '2026-11-09T23:27:21.529900+08:00'
code_baseline: c9629099c34e9b6e77fbedfbcc54417eff326c1b
worktree_state: dirty
change_manifest: docs/evidence/rm4_iphone_reboot_manifest.json
environment: iPhone XS Max 实体设备；iOS 18.7.7；Xcode 27.2；独立合成签名与容器
data_class: 合成数据；一次性测试密钥；业务模型调用 0；Railway 操作 0
commands:
  - command: xcrun devicectl device info lockState（首次解锁前）
    result: FAIL
    exit_code: 1
  - command: xcrun devicectl device process launch / device info files（首次解锁前分别尝试）
    result: FAIL
    exit_code: 1
  - command: python3 scripts/rm4_iphone_lifecycle.py --phase verify（首次解锁后；设备和构建参数留本机）
    result: PASS
    exit_code: 0
  - command: xcrun devicectl device info lockState（首次解锁后新鲜读回）
    result: PASS
    exit_code: 0
  - command: xcrun devicectl device process launch（不带 fixture 参数）及队列元数据前后比较
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm4_iphone_lifecycle.py --phase cleanup
    result: PASS
    exit_code: 0
  - command: xcrun devicectl device info files（清理后目录及父目录读回）
    result: PASS
    exit_code: 0
  - command: make docs-check contract-mirrors
    result: PASS
    exit_code: 0
  - command: git diff --check
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 首次解锁前开发通道不可用，未取得原生 Keychain/文件 API 或新鲜系统锁定状态；不能将连接失败计为保护通过。
  - 重试观察使用不可达 synthetic.invalid，仅证明失败重试恢复，不是实体 iPhone 经 HTTPS 到 relay/Mac 的成功链路。
  - R18 Mac 睡眠按用户要求暂缓；Railway、真实健康数据和模型调用均未执行。
---

# 实体 iPhone 重启恢复与合成数据清理

重启并首次解锁后，原批次、原加密信封和设备签名身份均保留，实际 App 恢复队列重试；本轮合成数据和密钥已清理。首次解锁前的原生保护行为没有直接证据，RM4 整包仍为 **PARTIAL**。脱敏机器结果见[JSON](rm4_iphone_reboot_results.json)。本次仅更新文档，不修改代码或合同。

## 首次解锁前的证据缺口

用户报告已重启且尚未输入密码。此时 `devicectl` 的锁定状态读取、启动 App、读取容器元数据均返回 `com.apple.dt.CoreDeviceError` / `4016`，表示无法满足开发操作需要的设备状态。设备列表显示开发 tunnel 不可用；另用 `xcdevice list` 核实仍为 unavailable（deviceprep -27）。

这些工具没有成功进入 App 或 Keychain/文件 API，也没有读到新鲜的 `unlockedSinceBoot=false`。因此记录为原生行为 **NOT_OBSERVED**，不是业务逻辑失败，也不是保护通过。它不能替代[此前实际锁定/解锁](rm4_iphone.md)期间文件读取被拒绝、Keychain 返回 -25308 的直接证据；两种状态分别记录。保留现有保护要求，不为补证据放宽保护或追加后台能力。

## 首次解锁后的功能核对

用户确认首次解锁后，开发连接恢复；新鲜系统读回为 `unlockedSinceBoot=true`、`passcodeRequired=false`。使用 PR #24 审查修复后的独立签名产物执行原生 `verify`，1 项测试通过，安装前签名、profile、设备及 Keychain 组隔离门禁通过。

设备内比对重启前公开 journal 记录的原批次及信封 hash，确认无 A2 标记、未确认数至少为 1；真实 Keychain 私钥导出的签名公钥与原 owner 一致。未把密钥或批次正文复制到 Mac，也未重新生成身份替代遗失密钥。

随后以不含 `--ui-test-state` 的参数启动实际 App，等待 8 秒后只读队列元数据。全部批次最新更新时间由 `2026-11-09T15:07:45Z` 变为 `15:22:02Z`，证明原有调度在重启后恢复失败重试。目标仍是不可达合成 origin；这不证明公网收件或 Mac 入库成功。

## 清理与读回

原生 `cleanup` 的 1 项测试通过：仅清理公开 journal 绑定的合成归属，删除队列和 checkpoint；签名/upload key 删除后原生读取均返回 `errSecItemNotFound`，才移除 journal。

| 清理后读回 | 结果 |
| --- | --- |
| `RM4DeviceLifecycle` | 0 项，无公开 journal |
| `HealthBridge/relay-outbox` | 0 项，无 batch/owner |
| `RM4DeviceAcceptance` | 0 项，无首轮测试残留 |
| `HealthBridge/relay-checkpoints` | 直接列举失败；随后成功列举父目录，确认无此目录 |

未把 checkpoint 的单次列举失败当成删除证明。独立合成 App 及开发签名仍保留；没有卸载或改动原 HealthBridge、删除 Apple 健康数据或操作其他钥匙串条目。原始日志与 `.xcresult` 留本机，仓库只收脱敏摘要。

## 交付与剩余项

变更为本报告、结果 JSON/manifest，以及 STATUS 和手机 runbook；此前验收报告保留原日期、结果和当时清理状态。本报告补齐当前清理结果，不静默改写历史证据。

文档校验通过：136 份 Markdown、837 个本地链接、18 对镜像、21 个工作包、33 项检查器测试及 P0/P6 检查。变更文档未发现设备标识、个人设备名或合成正文哨兵。

本次重启后的功能和清理验收通过；首次解锁前的原生 API 观测仍未满足。后续若补测，需要能在该状态下留下可信原生证据的独立方案，不能反复依赖同一不可用的开发通道。Mac 睡眠继续暂缓；实体 iPhone 跨 HTTPS 的远端完整链路属于另行授权的 RM5。全程合成数据、一次性测试密钥、零模型调用、零 Railway 操作，未触碰真实数据或部署范围。
