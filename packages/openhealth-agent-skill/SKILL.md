---
name: openhealth-personal-agent
description: 使用已授权的单成员 OpenHealthAgent Token 查询同步状态、简报上下文、趋势、睡眠、训练和窄窗口样本，并按请求写回个人健康归档。
---

# OpenHealth Personal Agent

通过已配置的 MCP 工具或 `openhealth-cli` 调用家庭仓库。先查 `profile` 或调用 `get_member_profile` 获取已授权成员、时区与能力。目标成员由 Token 绑定，请求中省略 `member_id`、`device_id` 与 `warehouse_id`。凭据通过受控注入的 `OPENHEALTH_AGENT_TOKEN` 或 `--token-file` 的 0600 文件加载。使用实际服务地址设置 `OPENHEALTH_ORIGIN`，默认 `http://127.0.0.1:18789`。完整参数和 MCP 配置见 [接入指南](README.md)。

| 用途 | CLI | MCP 工具 |
| --- | --- | --- |
| 查看成员与能力 | `profile` | `get_member_profile` |
| 查询最近可靠入库 | `freshness` | `get_sync_freshness` |
| 生成日简报上下文 | `brief-context` | `get_daily_brief_context` |
| 核对指标日周趋势 | `trends` | `get_metric_trend` |
| 查看睡眠区间 | `sleep` | `get_sleep_details` |
| 查询单次训练 | `workouts` | `list_workouts` |
| 查看授权指标窄窗口明细 | `samples` | `get_metric_samples` |
| 写回归档 | `write-record` | `write_member_record` |
| 读取归档 | `list-records` | `list_member_records` |

对于仅支持 MCP stdio 的客户端，使用 `openhealth-cli mcp --stdio`。日简报优先使用 L1 聚合，L2 睡眠和训练明细按需使用。确需 L3 且凭据已授权时，查询窗口使用 UTC，最多 24 小时、200 行。

- `positive` 为非零观测，`natural_zero` 为有效零值，`missing` 对应 `null`。描述缺项时保留缺项。零值参与覆盖和均值。
- 以用户请求的本地日期写回 `daily_brief` 或 `monitoring_record`。日简报默认使用 `default`，不同监测条目使用稳定 `record_key`。重试使用相同内容与键。归档写入仅影响 Agent 记录。正文上限 16384 UTF-8 字节，JCS 编码后的 `payload_json` 对象上限 32768 字节。
- 输出用于健康记录和自我管理。限事实、趋势及数据覆盖说明。诊断、用药建议、治疗方案、紧急判断和自动通知第三方超出范围。未经用户授权时将健康数据留在本机。
