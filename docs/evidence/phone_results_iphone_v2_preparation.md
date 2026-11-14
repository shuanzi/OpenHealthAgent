---
evidence_id: phone-results-iphone-v2-preparation-2026-11-14
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-14"
code_baseline: ea167db88ced230c50ad40f4290cd997c55bcc1a
worktree_state: clean
environment: iPhone XS Max／iOS 18.7.7、Apple Development 签名与原生 XCTest
data_class: synthetic
commands:
  - command: python3 scripts/rm5_iphone_core.py run --session <实体 v2 离线重试会话>
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 实体 v2 离线准备通过。结果获取、解密查看和 HTTPS 正常业务均为 NOT_RUN。
  - 手机未执行网络激活、HealthKit 采集、首次解锁前及业务恢复测试。
---

# 实体 iPhone v2 离线准备续报

**实体 v2 离线准备通过。** 用户确认解锁后，用同一签名产物建立新会话。实体 iPhone XS Max 的 `testRM5NativePreparation` 运行 1 项、零失败，XCTest 退出 0。原生测试核对运行中的构建 ID 和当前会话，完成配对文件指纹、生成新的结果收件身份和公开登记。登记协议为 `oha-relay-device-enrollment-v2`，结果收件公钥为独立的 43 字符无填充 base64url 编码。六个阶段及其清理均实读。 [脱敏结果与散列](phone_results_iphone_v2_preparation.json)

签名产物为审核源码 `ea167db88ced230c50ad40f4290cd997c55bcc1a`，构建 ID `9f04ea3a-2ab4-4e38-8076-b217305f6cc7`。测试工作树当时的 `03263be` 只增加文档和证据，App、Swift 包、验收脚本及向量未变。运行归因以签名产物绑定的审核提交为准。

原生清理后，新结果收件钥匙查询报告 `errSecItemNotFound`，独立 App 合成 scope 递归为空。未执行真实激活请求或访问 HealthKit，使用一次性合成密钥，模型调用零。实体结果取件、解密与 HTTPS 业务仍待验证，本轮没有创建 Railway 资源或部署。业务异常与恢复、Mac 睡眠、iPhone 首次解锁前继续后置，整包保持 PARTIAL。

首次 UI Automation 启动超时退出 65 的记录保留在[本地原生续验](phone_results_native_local.md)。Mac 初次 Keychain `-25308` 保留在[初次本地记录](phone_results_local.md)。本次实体 v2 离线结果独立追加。
