---
evidence_id: rm1-native-keychain-2026-11-08
work_packages: [RM1]
checked_at: '2026-11-08T21:49:00+08:00'
code_baseline: 8d3093dc61092d243e5bd20de582d00acd5f5fd8
worktree_state: dirty
change_manifest: docs/evidence/rm1_native_keychain_manifest.json
environment: macOS 27.2 arm64；Xcode 27.2 / Swift 6.4.2；Personal Team 开发签名；Python 3.12.13；SQLCipher 4.20.0 community
data_class: 公开标准向量和一次性随机合成 key；模型调用 0；Railway 操作 0
commands:
  - command: scripts/rm1_local_check.py --signing-identity <local-fingerprint> --entitlements <local-path> --provisioning-profile <local-path> --report docs/evidence/rm1_keychain_signed_results.json
    result: PARTIAL
    exit_code: 2
  - command: scripts/rm1_keychain_lifecycle.py --signing-identity <local-fingerprint> --entitlements <local-path> --provisioning-profile <local-path> --report docs/evidence/rm1_keychain_lifecycle_observed_results.json
    result: FAIL
    exit_code: 1
  - command: scripts/rm1_local_check.py --signing-identity <local-fingerprint> --entitlements <local-path> --provisioning-profile <local-path> --report docs/evidence/rm1_native_keychain_results.json
    result: FAIL
    exit_code: 1
  - command: swift test --package-path packages/relay-security --scratch-path /tmp/oha-rm1-postreview-tests
    result: PASS
    exit_code: 0
  - command: /tmp/oha-rm1-20261108/bin/python -m pytest -q -c /dev/null --noconftest -o addopts= -p no:cacheprovider --junitxml /tmp/oha-rm1-postreview-tests/pytest.xml scripts/relay_tests
    result: PASS
    exit_code: 0
  - command: uv run --isolated --python 3.12 --with-requirements requirements-dev.txt make docs-check contract-mirrors
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 屏幕锁定不等于 Keychain 或受保护数据不可用；不承诺图形锁屏立即停止处理。
  - 原生签名存取、隔离、属性和删除与 OSStatus 错误注入分别记录，不宣称实际 keybag 锁定已经复现。
  - Mac 服务的停止领取、关闭仓库及条件恢复仍由 RM3 验收，RM1 只交付基础库。
  - Personal Team 开发 profile 于 2026-11-15T13:12:50Z 到期；不是生产分发/公证或签名 iPhone 验收。
  - 仅本机 arm64；不证明 Intel Mac、iOS 真机、备份不可迁移的完整系统实现或 Secure Enclave 不可导出。
---

# RM1 签名与原生 Keychain 验收续报

**当前结论：PARTIAL。** 早前开发签名及原生 Keychain 检查通过；最新代码回归和审查通过，但完整签名 gate 的新回执尚未取得。两次 codesign 分别在 30 秒、180 秒超时退出，未生成 `rm1_native_keychain_results.json`。有效签名身份仍为 1；系统授权窗口无法由电脑控制工具读取，具体超时原因待本机核对。PR #19 保持草稿，RM2–RM4 不越过当前复跑缺口。

本次在 `codex/rm1-crypto-foundation`、PR #19 工作，未改动另一 worktree 的 iOS 工程。原[基础验收](rm1_foundation.md)保留原日期、签名阻断和回执；本报告补充后续实际结果。

## 签名准备与原生结果

用户授权在既有 Personal Team 创建一张本机 Apple Development 证书；Xcode 的独立 macOS 合成宿主构建成功。旧证书没有撤销，未升级会员，未导出签名私钥。身份/profile/entitlements/设备标识仅留本机，不进 Git。

[脱敏签名核对](rm1_signing_checks.json)确认：严格 codesign 验证通过；profile 包含签名证书和当前 Mac；应用与团队匹配；实际签名只使用本应用的具体 Keychain group，该 group 受 profile 的末段通配授权覆盖；profile 未过期且限定 macOS。有效期截至 2026-11-15 21:12:50（北京时间），后续复跑需重新核对。

[首次签名 gate](rm1_keychain_signed_results.json)实际完成 7 项 Swift、54 项 Python、iOS 17 target 类型检查与签名原生存取/删除。它按当时的额外锁屏门槛退出 2，并非原生存取失败。后续原生探针还通过重复写入不覆盖、错误 key_id、用途隔离、新仓库隔离及 WhenUnlockedThisDeviceOnly/非同步属性检查。

## 图形锁屏实验与门槛纠偏

第一次 CGSession 监听没有捕获完整周期，在 600 秒后结束并删除合成条目；[原始结果](rm1_keychain_lifecycle_results.json)及[源码清单](rm1_keychain_attempt1_manifest.json)保留。不能将该超时当作 Keychain 故障，也不能据用户已操作就回填 PASS。

第二次增加 IORegistry、WindowServer 双路观测、运行循环和采样间隔记录。[原始结果](rm1_keychain_lifecycle_observed_results.json)在第 469 次采样发现两路锁定标记为真，实际 SecItem 仍返回合成 key；第 474 次采样两者恢复为假，读取正常。474 次采样的最大间隔为 0.374 秒，未看到长时间采样暂停；两路锁定标记只覆盖约五次采样，不能把用户描述的 15 秒直接当作已观测持续时间。条目最终删除，并确认随后读取返回缺失。[实验源码清单](rm1_keychain_screen_experiment_manifest.json)

该实验否定的是代理额外引入的“图形锁屏必然立即导致 Keychain 拒绝”假设。Apple 官方技术答复指出，受保护数据的可用性取决于 keybag，图形会话锁定与该状态不保证同步；屏幕状态通知也不能当成稳定的 Keychain 授权 API。[Apple 技术答复](https://developer.apple.com/forums/thread/850327)

用户追问锁屏与任务的关系后，复核原合同和 RM1 工作包：原要求是在 **Keychain 不可用时 fail closed**，并未要求图形锁屏一发生服务就立即停止。此前 runbook 将这个额外假设设为阻塞是过度解释，现予纠正。原始 JSON 中 `R03=FAIL` 是当时实验的标签，不是后续规范门槛的运行回执；不改写原文件。新的可选实验使用 `screen_lock_experiment` 标签，与 RM1 gate 分开。

## 基础适配器验收范围

R03 的原生证据要求匹配的开发签名以及七项实际 SecItem 检查：存取、重复写入不覆盖、错误 key_id、错误用途、新仓库隔离、存储属性、删除后缺失。完整 gate 不能仅凭 codesign 成功或一个 roundtrip 返回 PASS。

锁定/权限拒绝使用明确标注的错误注入：-34018、-25308、-25293、-25300 和重复写入都拒绝；先成功读取后收到 -25308 也不能返回旧 key，恢复可用后重新读取。删除被拒绝不能冒充成功。此证据证明适配器对系统拒绝的响应，不冒充实际 keybag 锁定实验。

不同步、WhenUnlockedThisDeviceOnly、按仓库/用途/key_id 隔离、禁止交互解锁、无 env/普通文件回退均保留。运行服务如何停止领取、关闭 SQLCipher、释放租约及恢复仍属 RM3；本报告不把基础库检查当作这些运行行为已实现。

## 审查修复与最新回归

两位只读审查者分别核对原合同语义与验收可靠性，确认额外图形锁屏门槛应撤销。可执行发现已修复并复审：普通 gate 不再吞掉清理失败，无法确认删除时只保留两个随机 UUID 并判失败；Swift gate 要求八个具名必跑用例实际成功；可选长实验在创建条目前输出随机作用域，并逐事件保存，中断不能冒充 PASS。

[最新回归](rm1_postreview_regression_results.json)为 8 Swift、57 Python，通过完整八项 XCTest 成功记录和四个 Python 模块的 JUnit 核验，无 skip。文档检查覆盖 122 份 Markdown、757 个本地链接与 17 对镜像，检查器 33 项及 P0/P6 静态检查通过。仅代码回归不替代本机重签成功；最后重签尚无新 native PASS 回执。原生实验及其生产 Keychain 适配器的旧结果保留，未伪造或回填。

## 变更、清理与后续

本轮修改签名/native gate、原生合成探针、错误传播回归、合同语义说明及 runbook。合同仍以根文件为主并同步任务包镜像。历史实验和最初 PARTIAL 记录保留；当前结论只由新 gate、审查和 STATUS 维护。

两轮原生实验均确认只删除自己创建的随机条目；没有触及用户已有 Keychain 项、个人仓库或既有 Railway 资源。开发证书及短期 profile 留在本机供已授权的后续开发使用。临时构建目录随专项运行删除，独立 Xcode 签名宿主及资料保留本机，不提交凭据文件。

全程合成数据、零模型调用；未读取 HealthKit，未配置或部署 Railway。旧 P6 发布门槛、当前签名 iPhone 和 RM5 远端验收独立保留。
