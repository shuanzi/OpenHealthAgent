---
evidence_id: rm5-iphone-native-entry-local-2026-11-12
work_packages: [RM5]
checked_at: 2026-11-12
code_baseline: d7de2e79e8ec20c36b3611bf1dae5442186410e5
worktree_state: dirty
change_manifest: rm5_iphone_native_entry_manifest.json
environment: macOS, Xcode, iOS 26.4 Simulator, isolated signed iPhoneOS products
data_class: synthetic
commands:
  - command: python3 -m unittest discover -s scripts -p test_rm5_iphone_core.py -v
    result: PASS, 13 tests
    exit_code: 0
  - command: python -m pytest -q scripts/test_rm4_iphone_lifecycle.py scripts/test_rm_core_session.py
    result: PASS, 20 signature and reporting checks; no lifecycle device execution
    exit_code: 0
  - command: xcodebuild build-for-testing (isolated simulator and iPhoneOS configurations)
    result: PASS, both builds
    exit_code: 0
  - command: XcodeBuildMCP test_sim(xctestrunPath=native.xctestrun), testRM5NativePreparation
    result: PASS, 1 test, 0 skipped
    exit_code: 0
  - command: rm5_iphone_core.py fetch/report and validate_products/empty_scope readback
    result: PASS
    exit_code: 0
  - command: make docs-check contract-mirrors
    result: PASS, 151 Markdown documents and 18 mirror pairs
    exit_code: 0
result: PARTIAL
limitations:
  - Native entry and offline preparation PASS; physical iPhone HTTPS NOT_RUN
  - Mac SQLCipher and worker not rerun; prior local evidence remains separately cited
  - Physical command transfer and live A1/A2 observation need the approved remote window
  - No Railway management operations or deployments; zero model calls
  - Business exception/recovery and before-first-unlock tests remain deferred
---

# RM5 原生 iPhone 验收入口本地验证

**原生入口的本地准备通过，实体 HTTPS 闭环仍未运行，RM5 整包保持 PARTIAL。** 本轮基于已合并 PR #33 的 `main@d7de2e7`，在 `codex/rm5-iphone-native-entry` 实现；未修改业务产品行为、没有新增“查看处理结果”功能，没有创建或部署 Railway。

## 完成内容与证据

- 固化 `RM5NativeCoreTests.swift` 和 `scripts/rm5_iphone_core.py`。`prepare` 只使用 `.invalid` origin 和公开哨兵；`physical` 仅允许真机，按公开身份 → 激活 → A1 保留 → A2 释放 → 清理的顺序执行。不使用 fixture App、Pinky 或 CLI 手机密钥。
- 命令按 session UUID 隔离，凭据通过私有本地文件和 runner 传递；状态文件只含公开身份及阶段计数。host 核对当前阶段再交付命令，超时/中止不产生业务 PASS。当前 session 的命令在正常读取或 teardown 时删除。
- 签名/profile/独立容器核对先于真机接触；非空 scope 拒绝自动覆盖或删除。复用已有 XCTest 滚动辅助方法，修正键盘遮挡和系统键盘自身 ScrollView 被误选的问题。
- 13 项脚本检查通过，覆盖未完成/顺序错误/错误身份/清理成功但业务未执行不误报 PASS、预演禁止真实域名和网络激活、非空 scope 保留、错误签名先拒绝等验收入口规则。这些是判定与安全边界校验，没有执行后置的业务异常注入。
- 经配置脚本生成的 `.xctestrun` 由 XcodeBuildMCP 在 iOS 26.4 模拟器执行，**1 passed / 0 failed / 0 skipped**，约 56.8 秒；最后收紧剪贴板空值检查后，最终源码再运行 1 项通过，约 59.5 秒。实际 App 核对指纹、使用原生 Keychain 生成手机签名身份、导出公开 enrollment、通过原生粘贴输入公开哨兵，并完成 UI 删除。本次没有点激活，没有产生上传、A1 或 A2。
- 测试后 `fetch/report` 通过，独立只读回查 App 的 `Library/Application Support/HealthBridge` 无文件；runner 无当前 session 的一次性命令文件。UI 清理成功、文件回读与业务结果分别记录。
- 当前源码的 iPhoneOS `build-for-testing` 成功；host 和 UITests runner 的签名校验、默认 Keychain group、无共享容器及两个开发 profile 检查通过。profile 当时有效，分别于 **2026-11-16 14:13:22 / 14:13:26 UTC** 到期；新窗口仍须重查。此结果不是安装/启动或真机网络验收。
- 配置后运行的 XCTest 文本日志未出现公开哨兵 `RM5_PUBLIC_PASTE_SENTINEL...`。这只证明该运行的文本活动日志检查结果，不证明所有系统诊断/附件都不含输入，更不代表平台构建隔离；真实密钥仍只能在受控窗口使用。

[机器可读结果](rm5_iphone_native_entry_results.json)保留执行范围和四类结论；[manifest](rm5_iphone_native_entry_manifest.json)绑定本轮源码及文档。原始本机证据位于 `/tmp/oha-rm5-native-configured/tests.xcresult`、同目录 `status.json` 和 `result.json`，最终源码的 `/tmp/oha-rm5-native-entry-final.xcresult`，以及 `/tmp/oha-rm5-native-entry-device-build.log`；不把包含公开测试身份和设备信息的完整原始产物提交仓库。

调试期间先后修正了选择错误 ScrollView、公开身份元素查询方式、删除成功后仍停留在配对页导致的误判。未签名模拟器构建未能完成原生密钥准备/清理；改为签名构建后完整预演通过。未取得具体 OSStatus，因此不把早期失败归类为已确认的 `-25308`。早期本轮创建的失败模拟器 App 已移除，最终运行使用签名独立 App 并通过 UI 清理；没有操作实体手机的既有数据。

## 四类结论

| 类别 | 本轮结果 |
| --- | --- |
| 核心业务功能 | 原生入口与离线准备 PASS；实体 HTTPS C02–C06 NOT_RUN。既有[本地正常闭环 PASS](rm_core_native_pass.md)保留，不冒称本轮重新运行。手机查看分析结果仍为功能缺口 |
| 安全门禁 | 本地签名、独立产品/容器限制、入口判定 PASS；远端实际 SHA、卷初始化、非 root 与公网 HMAC 门禁待新窗口。保留有效 A2 才释放数据的产品实现，不改合同 |
| 后置的异常与恢复 | D01–D10 用户要求后置；Mac 睡眠和 iPhone 首次解锁前暂缓，未执行项不记为通过 |
| 运维与清理 | 新增 Railway 资源/部署/授权/费用均为 0，模型调用 0；本轮模拟器 scope 已清理。旧远端卷回收及最终账单本轮未回读 |

## 最小剩余条件与停点

1. 本轮入口变更审查并冻结待执行 SHA；初始化修复 PR #33 已合并。正式部署不能继续使用不含修复的旧 `7f92ccb`，也不能把已配置 SHA 当作实际构建 SHA。
2. 开窗前回读 Trial 套餐、余额、服务/卷配额、旧 RM5 卷回收与费用；确认写操作与清理的工具确认通道。上述均可先只读核实，不需创建资源。
3. 刷新目标 iPhone 解锁/开发连接、当前 profile 及独立 App 空 scope；Mac 登录 Aqua 会话的 Keychain 可用。实体手机的剪贴板/系统授权提示可能需要用户在本机处理，不能以模拟器通过保证真机无需协助。
4. 用户确认恢复独立 **6 小时／$1** 合成窗口、临时单仓库 GitHub 授权及仅本轮清理范围后，才创建资源和部署。先过平台门禁，再生成实际 origin/offer、登记真实手机公钥并运行正常链路；实际 origin 不在本地预演中伪造。

具体命令见[原生入口 runbook](../deployment/relay_iphone_native.md)。当前继续停在部署前；RM3/RM4/RM5 原包未满足项不因本地入口通过而改为完成。
