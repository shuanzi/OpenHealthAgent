---
evidence_id: phone-results-online-preparation-2026-11-14
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-14"
code_baseline: 8ddf14eeeb729a3db02848b822a72558b2a6716d
worktree_state: clean
environment: 本机 Mac 原生 Keychain／SQLCipher、Swift 协议客户端、iPhoneOS 签名构建与模拟器
data_class: synthetic
commands:
  - command: PYTHONPATH=services/health-server python3 scripts/phone_results_native_check.py --native-build <签名构建> --phone-binary <Swift 手机客户端> --report <本机报告>
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm5_iphone_core.py run --session <v2 模拟器离线准备>
    result: PASS
    exit_code: 0
  - command: PYTHONPATH=services/health-server python3 scripts/phone_results_local_gate.py
    result: PASS
    exit_code: 0
  - command: >-
      PYTHONPATH=services/health-server:scripts python3 -m pytest -q -c /dev/null --noconftest
      scripts/mac_processor_tests/test_results.py::test_mac_offer_bytes_are_accepted_by_the_native_iphone_prepare
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 本机真实原生闭环及错峰取件使用 Swift CLI 内存手机密钥。
  - 实体 iPhone 可信 HTTPS 与 Railway 实际私网和公网尚未运行。
  - 本轮未执行异常恢复、Mac 睡眠和 iPhone 首次解锁前测试。
---

# 手机结果在线验收准备

本轮仅使用合成数据和一次性密钥，模型调用为零。Mac 原生运行和签名产物归于固定候选 `8ddf14eeeb729a3db02848b822a72558b2a6716d`。随后单独修复 Mac 协调器的 canonical offer 输出并运行专项测试。 [脱敏结果与输入散列](phone_results_online_preparation.json)

| 剩余项 | 本轮结果 |
| --- | --- |
| 1. 正常验收入口 | 双批次 v2 在线 XCTest 和 Mac 协调入口已实现。手机验收器 Python 33 项、Swift 30 项、模拟器 11 项通过。iPhoneOS 核验 3 个签名产物及 78 项源码输入。签名模拟器 v2 离线预演实际退出 0，六阶段及清理通过。Release 移除测试观察点，保留结果视图。 |
| 2. 实体 iPhone 结果获取 | NOT_RUN。手机需要可达且受信任的专用 HTTPS origin。已通过的[实体 v2 离线准备](phone_results_iphone_v2_preparation.md)为另一候选的登记取证。 |
| 3. 真机显示和快照对应 | NOT_RUN。模拟器验证结果和入库状态分别呈现，覆盖固定合成指标、未更新提示、缺项及零值。实体显示还需匹配实际 Mac 处理元数据及同一密文。 |
| 4. Mac 停止后首次读取 | 本地通过。第二份密文发布后，Swift CLI 仍只持有第一份结果。Mac owner 与 worker 退出且 owner 回环端口关闭，之后首次成功 GET 第二份并验签解密。两份结果均核对实际完成时间、逐批 A2、SQLCipher 和审计。实体 iPhone 的同一步骤仍为 NOT_RUN。 |
| 5. 结果路由双入口 | 本机通过。8080 首次提交三组独立合成控制的 A1、A2 及结果。本地 HTTPS 同一应用和队列对三份结果的合法 POST/GET、逐条验签解密、角色/HMAC/nonce、跨设备与异代拒绝通过。同字节 POST 返回空 `200`，期限和对象未变。真实 Railway 双入口仍为 NOT_RUN。 |

实际验收入口使用 [v2 在线取证说明](../deployment/relay_iphone_native.md#v2-结果在线取证入口)。Mac 修复将配对 offer 以 RFC 8785 规范字节写入独占 `0600` 文件，并在落盘前调用 iPhone 验收器的同一严格校验。专项测试验证该文件可用，普通 JSON 序列化被拒。该修复仅有本机正反例证据。

本地结果门禁撤销了三组临时 HMAC 和配对，密文归零，临时队列和证书移除。Mac 原生验收回读六项临时 Keychain 条目和合成范围已清理。模拟器 v2 离线清理由本轮 XCTest 核对。所有原始日志和签名配置留在本机受限目录。

**停点。** 同一局域网可承载实体测试，仍须实际核实专用 HTTPS 的可达性和 iPhone 系统信任。用户尚未选择局域网临时证书或既有 Tailscale 私网路径。本轮未启用网络配置、安装信任证书、创建资源或部署 Railway。整包保持 PARTIAL。 [当前状态](../STATUS.md)
