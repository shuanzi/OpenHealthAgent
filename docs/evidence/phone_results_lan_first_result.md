---
evidence_id: phone-results-lan-first-result-2026-11-14
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-14"
code_baseline: 63bab082434afb1662cdcbca346e6500ad166265
worktree_state: clean
environment: 有线实体 iPhone、Mac 原生 SQLCipher 与签名 worker、局域网 HTTPS
data_class: synthetic
commands:
  - command: python3 scripts/rm5_iphone_core.py run --session <首次实际 USB 业务会话>
    result: FAIL
    exit_code: 65
result: PARTIAL
limitations:
  - 首份实际结果已打开，时间标签断言对格式标点敏感，未通过完整测试。
  - 第二批和 Mac 停止后首次取件未运行。
---

# 手机局域网验收的首份实际结果

在单独的实际局域网会话 `9beb` 中，真机经[USB 密文导入](phone_results_usb_credential.md)激活，上传第一批合成数据，验过 A1 和 A2，并打开第一份分析结果。XCTest 在核对结果时间标签时因逗号差异失败，退出 65，第二批未开始。完整双批次验收仍为 `PARTIAL`。[脱敏证据](phone_results_lan_first_result.json)

23:06:04（北京时间）在启动 Mac owner 前，真机 Outbox 保留首批，relay SQLite 的同一密文和散列一致。A2 预留字段为 8192 字节全零，尚无实际回执或结果。首次只读取证脚本把占位误认成 `NULL`，依据产品源码校正断言后通过；产品未改动。

Mac owner 在 SQLCipher 写入 1 条合成步数事实，独立签名 worker 完成首个任务。手机先验签 A2、清理本批并显示等待结果，再进入第一份结果详情。Mac 只读记录把同一 A2 锚点、逐条入库审计、`done`、发布审计和密文散列关联到结果 1234 步、睡眠暂无数据。relay 已提交同一 A2 和结果密文，删掉原上传密文；读取 SQLite A2 中间态时结果已发布，该空结果中间态使用真机等待界面和 Mac 阶段证据。

详情时间使用设备同一时区和同一分钟。实际展示与原测试期望的字符串标点不同，因而原业务报告保留 `FAIL` / `PARTIAL`。随后已确定把测试断言约束在本地年月日、小时及分钟。该修订属于另一个候选和另一次实际验收。

真机隔离范围、Mac 本轮六类 Keychain 项、单手机 relay 队列与监听均已清理。本轮证书仍在同一窗口，截止 2026-11-15 02:05:46（北京时间）。全程合成数据、一次性钥匙、零模型调用。Railway 与用户要求后置的异常和恢复未运行。
