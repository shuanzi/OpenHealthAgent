---
evidence_id: rm1-native-acceptance-2026-11-08
work_packages: [RM1]
checked_at: '2026-11-08T21:54:00+08:00'
code_baseline: e71d5f69b3001fc8f511abd9bc5e66a2bb5e732d
worktree_state: dirty
change_manifest: docs/evidence/rm1_acceptance_manifest.json
environment: macOS 27.2 arm64；Xcode 27.2 / Swift 6.4.2；Apple Development 签名；Python 3.12.13；SQLCipher 4.20.0 community
data_class: 公开标准向量与一次性合成 key；模型调用 0；Railway 操作 0
commands:
  - command: /tmp/oha-rm1-20261108/bin/python scripts/rm1_local_check.py --signing-identity <local-fingerprint> --entitlements <local-path> --provisioning-profile <local-path> --report docs/evidence/rm1_native_keychain_results.json
    result: PASS
    exit_code: 0
  - command: uv run --isolated --python 3.12 --with-requirements requirements-dev.txt make docs-check contract-mirrors
    result: PASS
    exit_code: 0
result: PASS
limitations:
  - Keychain 不可用/访问拒绝的错误路径使用 OSStatus 注入；不声称实际 keybag 锁定已复现，不将图形锁屏当作权限保证。
  - RM1 仅为密码与基础存储适配器；服务暂停领取、仓库关闭与条件恢复由 RM3 验收。
  - 本机 arm64 原生验证不替代 Intel Mac、签名 iPhone、后台运行或生产分发验收。
  - 开发 profile 于 2026-11-15T13:12:50Z 到期；后续使用前须核对或续签。
  - DB/WAL 哨兵扫描不覆盖 SHM/大小等元数据，不证明完整备份迁移行为或 Secure Enclave 不可导出。
---

# RM1 最终原生合成验收

**R01–R04 通过，RM1 基础工作包完成。** 用户在本机允许开发签名后，当前提交重新构建的探针成功签名并执行，完整 gate 返回 0 / PASS。[机器可读回执](rm1_native_keychain_results.json)

| 验收 | 本轮实际结果 |
| --- | --- |
| R01 | 8 项 Swift、57 项 Python 全部通过；固定标准向量、JCS 边界及 Swift/Python HPKE/Ed25519 双向互操作通过；iOS 17 target 类型检查通过 |
| R02 | 版本、身份、密文及回执字段篡改拒绝，签名密钥复用、弱公钥及伪造 A2 拒绝 |
| R03 | 七项真实签名原生检查全部为 true：存取、重复写入不覆盖、错误 key_id/用途、新仓库隔离、实际属性、删除后缺失；错误注入分别覆盖权限/锁定拒绝、不返回旧 key、恢复后重新读取及删除失败传播 |
| R04 | Darwin SQLCipher 正确 key 跨进程重开，缺 driver/错误 key 拒绝；非空 WAL 与 checkpoint 后主库不含合成明文哨兵 |
| 验收可靠性 | 八个具名 Swift 用例和四个 Python 模块均实际执行；必跑用例缺失、skip、只 collect 或原生检查缺项不会产生 PASS |

签名身份、profile、entitlement 和本机绑定的脱敏核对见[签名检查](rm1_signing_checks.json)。不同步、WhenUnlockedThisDeviceOnly、用途/仓库隔离、非交互认证以及无环境变量/普通文件回退保持不变。代码验收范围为上述基线；本轮只增加新证据和更新状态，未修改已审查实现。

两位只读审查者已分别核对合同与验证机制，发现项已修复并复审关闭。新原生回执补齐之前唯一的复跑缺项。原[签名续报](rm1_native_keychain.md)中的 codesign 超时和图形锁屏实验不改写；其范围和门槛纠偏保持可追溯。图形锁屏实验不是本次 R03 的原生拒绝证据。

临时探针 bundle 和 SQLCipher 测试目录随 gate 清理；原生合成 Keychain 条目删除后验证缺失，没有清理既有用户条目或仓库。开发证书和短期 profile 保留本机供后续已授权开发使用，未导出或提交私钥。全程合成数据、零模型调用；未读取 HealthKit，未配置或部署 Railway。

依用户连续实施授权，PR #19 完成审查和合并后进入 RM2。本报告不替代 RM3 服务接线、RM4 手机验证或 RM5 远端执行批准；原 P6 发布门槛继续保留。
