---
evidence_id: phone-results-lan-retry-2026-11-14
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-14"
code_baseline: c04ff378f43d7081d472b83b08a2452c3f9deba4
worktree_state: clean
environment: Mac 原生 Keychain、实体 iPhone、同局域网临时 HTTPS
data_class: synthetic
commands:
  - command: python3 scripts/rm5_iphone_core.py run --session <首次权限尝试>
    result: FAIL
    exit_code: 65
  - command: python3 scripts/rm5_iphone_core.py run --session <确认权限后的独立尝试>
    result: FAIL
    exit_code: 65
result: PARTIAL
limitations:
  - 结果业务 2–4 未运行。两次尝试均未收到有效合成上传或生成 A1。
  - 本续报记录两次业务范围清理。临时证书及对应 iPhone 描述文件仍处于同一验收窗口。
---

# 手机结果局域网续验的两次尝试

本轮签发新的临时公根 `OpenHealthAgent LAN Test EAE87663`。Mac 原生 Keychain 预检和真实 iPhone Safari 默认 HTTPS 探针通过。两个独立的签名 App 会话先后停在本地网络权限提示和凭据提交，结果业务 2–4 仍为 `NOT_RUN`。两次均使用合成数据和一次性密钥，模型调用为零。[脱敏结果与证据散列](phone_results_lan_retry.json) [此前一次局域网续验](phone_results_lan_device.md)

| 阶段 | 实际范围 |
| --- | --- |
| 新窗口前置 | 22:05:11（北京时间）当前 Mac 原生 Keychain 预检通过。新的 CA 只签发一张叶证书，CA 私钥未写盘。22:06:34 单次 `200` 交付 1854 字节的公根描述文件，分发 listener 自停、退出 0。设备证书字段与预期匹配，确认对应信任开关开启。22:13:22 服务端匹配另一个独立随机标记的 HTTPS `200`，真机 Safari 默认信任显示相同标记。未重跑既有双入口三控制对象专项。 |
| 第一次 App 尝试 `a8ce` | 使用 `c04ff378` 签名 App，进入 `credential_input` 与 `https_started`。首次保存并尝试联网时出现 iOS 本地网络权限弹窗，界面等待在 20 秒后失败，最终退出 65。`https_started` 记录开始尝试，未证明 relay 已接受请求。手机隔离范围清理通过且 Outbox 为空。relay 只读检查鉴权 nonce、各业务行和审计计数为零。 |
| 权限读回 | 之后读取 Settings 时验收 App 的本地网络权限为开启，前后均为 `1`，原生辅助测试未切换。用户报告提示消失。当前证据不能确定窗口开始时的权限值，或谁实际处理了初次提示。 |
| 第二次 App 尝试 `d592` | 沿用本窗口新证书，另建手机身份、Mac 仓库和 relay 队列。双入口同实例 `/healthz` 均 `200`。XCTest 只消费 `activate`，未收到 `submit`。22:39:41 记录等待超时，随后退出 65，手机隔离范围读回为空。未观察到 `https_started`。终态 relay 只读检查鉴权 nonce、envelope、上传密文、A2、结果和审计均为 0。 |

两次本地 relay 都正常退出 0，各自撤销配对和两项鉴权凭据并清理持久队列。Mac 两轮 owner 和 worker 均未启动，六类一次性密钥逐项清理，输入配置和临时仓库范围已移除。两入口及辅助监听读回为空。访问日志默认关闭，零计数只覆盖服务持久状态。

记录时，当前窗口的临时 TLS 文件及 iPhone 唯一公根描述文件仍保留，证书有效至 2026-11-15 02:05:46（北京时间）。另有续验时分别核对证书清理终态。本轮未执行实体取件、结果展示或 Mac 停止后首次取回。业务异常与恢复、Mac 睡眠和 iPhone 首次解锁前继续后置。Railway 未配置或部署。
