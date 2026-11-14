---
evidence_id: phone-results-usb-credential-2026-11-14
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-14"
code_baseline: 63bab082434afb1662cdcbca346e6500ad166265
worktree_state: clean
environment: 本机 Python、Swift CryptoKit、iPhone 模拟器与有线实体 iPhone
data_class: synthetic
commands:
  - command: python3 scripts/rm5_iphone_core.py run --session <模拟器 USB 离线预演>
    result: PASS
    exit_code: 0
  - command: python3 scripts/rm5_iphone_core.py run --session <实体 iPhone USB 离线预演>
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 模拟器和实体离线预演只用公开哨兵，静态向量也是公开测试材料。
  - 当前证据覆盖实际有线离线导入，在线业务闭环须单独验收。
---

# 手机结果验收的 USB 密文导入

在[两次局域网业务尝试](phone_results_lan_retry.md)后，新增了免手输长密钥的验收入口。入口限隔离签名 Debug App，由 Mac 验证本轮唯一合成登记并加密；有线传输只将密文复制到 App，XCTest runner 仍只接收公开控制。手机使用每次运行独立的内存 X25519 接收身份，并限定 session、build、登记散列、一次使用和有效期限。普通配对和远端入口仍沿用原操作。[入口说明](../deployment/relay_iphone_native.md#局域网合成验收的-usb-密文导入) [脱敏结果和证据散列](phone_results_usb_credential.json)

| 证据 | 结论 |
| --- | --- |
| Python／Swift | 固定候选的 host 测试 54 项及 72 个子用例通过；独立密封 helper 专项 18 项通过。Swift CryptoKit 读取相同 Python 静态向量，验证一次性使用与错绑定拒绝。独立代码审查无未解决问题。 |
| 模拟器公开哨兵 | 独立 Debug App 完成离线解密，XCTest 退出 0、七阶段齐全，密文文件已移除。未激活网络。检查 37 项运行文件，公开哨兵的原始值、编码与指定前缀均零命中，结果包导出附件为 0。 |
| 构建边界 | iPhoneOS 核对 3 个签名产物、80 项源码输入与 2 份有效 profile。Release 构建检查 6 个验收标记均无命中。 |
| 实际有线 iPhone | 固定签名 build `f0347023-0887-43ad-9bba-ddb1ecbd6bbe` 完成公开哨兵有线复制、解密和清理，七阶段齐全，XCTest 退出 0。保护范围清理，密文文件不存在，未激活网络。检查 36 项运行文件，哨兵原始值、编码与指定前缀均零命中，结果包导出附件为 0。真实业务另行取证。 |

首次真实业务会话在同一签名候选实际导入本轮合成 HMAC，退出前记录 `credential_input` 为 `PASS`、方法 `usb`，随后观察到真机 A1、A2 和结果等待。对 169 项指定文件检查该实际一次性凭据的原始值、编码与前缀，均零命中。该次完整 XCTest 因后段结果时间分隔符断言失败，原驱动报告将 USB 状态随整体记为 `FAIL`，该历史结果保留。[首批实际业务记录](phone_results_lan_first_result.md)

未进行 Railway 操作。异常与恢复、Mac 睡眠、iPhone 首次解锁前继续后置。
