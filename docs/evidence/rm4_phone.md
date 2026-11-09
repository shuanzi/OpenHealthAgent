---
evidence_id: rm4-phone-local-2026-11-09
work_packages: [RM4]
checked_at: '2026-11-09T09:57:19+08:00'
code_baseline: 5969fad
worktree_state: dirty
change_manifest: docs/evidence/rm4_phone_manifest.json
environment: macOS 27.2 arm64；Xcode 27.2；iOS 26.4 iPhone 17 Pro 模拟器；Python 3.12；原生 SQLCipher；已签名 Mac Keychain / App Sandbox
data_class: 合成数据；一次性测试密钥；模型调用 0；Railway 操作 0
commands:
  - command: swift test --package-path packages/relay-security --scratch-path /tmp/oha-rm4-core-build
    result: PASS
    exit_code: 0
  - command: RM1_SWIFT_PROBE=/tmp/oha-rm4-native-scratch/debug/RelayCryptoProbe PYTHONPATH=services/health-server /tmp/oha-rm1-20261108/bin/python -m pytest -q -c /dev/null --noconftest scripts/mac_processor_tests scripts/relay_tests
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=scripts /tmp/oha-rm1-20261108/bin/python -m pytest -q scripts/test_p5_acceptance.py
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server /tmp/oha-rm1-20261108/bin/python scripts/rm4_local_pipeline.py --native-build /tmp/oha-rm4-native-v2-20261109 --phone-binary /tmp/oha-rm4-phone-build/debug/PhoneSyntheticProbe --report /tmp/oha-rm4-local-final-results.json
    result: PASS
    exit_code: 0
  - command: xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.4' -derivedDataPath /tmp/oha-rm4-ios-build -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES CODE_SIGN_IDENTITY=-
    result: FAIL
    exit_code: 65
  - command: xcodebuild test -project apps/ios-healthbridge/HealthBridge.xcodeproj -scheme HealthBridge -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.4' -derivedDataPath /tmp/oha-rm4-ios-build -parallel-testing-enabled NO -only-testing:HealthBridgeUITests/HealthBridgeUITests/testUpdatePairingAndCancelLocalDeletionPreserveCore -only-testing:HealthBridgeUITests/HealthBridgeUITests/testRelayTwoLevelStatesAndSyntheticOnboarding CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES CODE_SIGN_IDENTITY=-
    result: PASS
    exit_code: 0
  - command: PATH=/tmp/oha-rm1-20261108/bin:$PATH make docs-check contract-mirrors
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 主要功能本地验收通过不等于当前签名 iPhone 的硬件 Data Protection、首次解锁前或真实后台行为通过。
  - Swift 手机 CLI 使用内存测试密钥；原生 Mac 使用真实签名 Keychain 与 SQLCipher，两类证据分开。
  - R18 真实整机睡眠按用户 2026-11-09 指令后置；本轮不触发睡眠或锁屏。
  - 无 Railway 配置/部署、真实 HealthKit、云模型或真实数据授权；P6 发布门槛仍独立保留。
---

# RM4 手机主功能与本地合成交付

手机中转主功能已完成本地协议和端到端验收。完整 RM4 保留 PARTIAL，因为当前签名 iPhone 的设备保护和实际后台条件尚未验证；用户后置的 R18 真实睡眠也没有用进程暂停替代。本轮具体验收对象由 [manifest](rm4_phone_manifest.json)和[端到端机器结果](rm4_phone_results.json)固定。

## 实现与行为

[RelayPhone](../../packages/relay-security/Sources/RelayPhone/PhoneOutbox.swift)由 App 和合成 CLI 共用，负责独立 owner、首次信封字节、原始批次/checkpoint、容量、两级确认和可恢复清理。[App 接线](../../apps/ios-healthbridge/HealthBridge/Persistence/RelayPhoneController.swift)使用单独配对、Outbox 和 checkpoint 根，旧直连协议及 UI 保留。

- 合成中转入口不经过真实 HealthKit 授权，实际 collector 硬接合成样本。Mac 指纹核对后才生成手机身份；候选 upload HMAC 先通过无正文鉴权查询，再存为 active。密钥分别存 Keychain，不进 UserDefaults、文件或日志。
- A1 保留原批次。手机验证钉住的回执公钥与完整绑定，先原子记录 A2 再清理；仍未提交 checkpoint 的条目不会被上传或提前清理。清理/断开失败写 journal，可在重启后继续。
- 同 owner 断开重连保留签名身份。跨设备/仓库/代次/公钥拒绝。显式断开后可只更新 upload principal/key ID；半激活/半删除状态不能覆盖原登记材料。
- 按类型分页，超限从原 anchor 缩页；写入失败或满额不推进该页 checkpoint、不驱逐历史批次。全部文件预算包含序列化/原子替换与回执预留。
- 临时错误复用完整信封，410/持续 404 重新加密但保留 batch ID，超过自动重投上限暂停。隔离仍查询，以便管理端恢复或到期后收敛。前台有运行机会时轮询，后台不作持续运行保证。
- 界面区分待上传、等待 Mac、Mac 已入库、需处理；容量与单条超限原因保留。分析时间未接入时明确不可用。删除提示包含已获 A1 但无 A2 的手机副本，不能把本机删除当作云端或 Mac 已删除。

## 验证结果

Swift 24 项通过：原密码库 8 项、手机核心 16 项。覆盖伪造/错信封 A2、确认后清理中断、断开与半激活恢复、容量/受保护写入失败、Keychain 拒绝、持久 404、410、三信封限额、隔离后回执收敛、暂停/并发清理。实际回环 URLSession 还验证 307 不转发、超限响应拒绝及头成功后正文挂起的整体期限。

iOS 单元测试 170 项通过，包括原直连回归、逐类型 checkpoint、缩页、单条超限/满额、草稿清理、凭据换代与解锁重开。完整 UI 首轮覆盖 19 个场景，其中 18 项通过；直连删除提示被统一替换后，原断言失败。随后按模式分别显示风险提示：直连保持原未上传丢失语义，中转明确包含 A1 副本，并针对两条删除/取消路径复测。针对复测 2/2 通过，19 个 UI 场景均有通过证据，没有遗留的界面回归失败。完整命令首轮 exit 65 与修复后定向 exit 0 分开记录；命令中的 destination 用同一模拟器名称/版本表达，实际运行按其 UUID 选择。

Python 跨 RM1–RM3 专项/互操作回归 119 项通过。首次直接运行缺少 `RM1_SWIFT_PROBE` 导致 8 项入口失败；配置本轮编译的探针路径后全部通过，没有修改业务逻辑或放宽断言。P5 扫描器 64 项通过，生产静态扫描无发现。扫描只为仓库内 RelayPhone/RelaySecurity 两个 library 设精确例外，继续拒绝外部、二进制和构建插件依赖。

实际 Swift 手机实现经本机 HTTP relay、原生 Mac SQLCipher 和独立签名沙箱 worker 跑通以下链路：

| 检查 | 可观察结果 |
| --- | --- |
| A1 后、Mac 取件前 | 手机未确认 1 条，Mac 事实/批次/任务为空 |
| 合成缩短 TTL 后 410 | 同 batch 产生第二个 envelope，手机原始批次仍在 |
| Mac 提交与 worker | 事实 1、幂等批次 1、完成任务 1、worker 审计 1；同步持久化为 FULL |
| 回执保留窗口模拟清理后 404 | 持续未知阈值后产生第三信封，Mac 仍只有一份事实 |
| Swift 重开 Outbox 并取得新 A2 | 验签成功才清除本机原始批次；未确认数量归零 |
| 脱敏和清理 | relay 与 SQLCipher 文件未出现合成明文哨兵；本轮 Keychain 项已全部删除，cleanup_pending=false |

TTL/保留期使用验证工具隔离模拟，未修改实际服务默认值。库重开不冒称手机重启；进程退出/原子文件测试不冒称底层断电耐久。文件属性与先保护后写的测试不冒称真机锁定行为。两路只读审查的可执行发现均修复并复审关闭。

## 剩余与范围

签名 iPhone 的实际 Data Protection、首次解锁前访问与后台条件仍待验。RM3 真实睡眠按用户要求放到主要功能最后补验。Railway、模型和个人数据未开始。本次只完成本地合成主功能及验收，不改变 P6 NOT READY 或原云端构建隔离证据限制。[操作与复跑](../deployment/relay_phone.md)
