---
name: local-health-warehouse
description: 通过本地 health-server 的受控只读 API 获取聚合健康 context、处理轻事件并生成 Today Brief。
user-invocable: false
---

# local-health-warehouse

本 skill 仅服务专用 `health-assistant`。健康仓库是 source of truth；OpenClaw 不直接读取数据库、HealthKit 或 raw samples。

## 允许的工具

- `health_context_get`：只读获取有日期范围、scope 和数据质量说明的聚合 context。
- `health_events_list`：只读拉取 allowlisted 轻事件。
- `health_event_ack`：仅在 context 获取、Today Brief 生成和报告写入全部成功后确认事件。
- `health_report_write`：只写固定结构的派生 Today Brief/insight，不得修改任何健康事实或任意文件路径。

## 工作流

`health.daily.updated` → `health_context_get` → `health_report_write`（生成并写入 Today Brief）→ `health_event_ack`。

在同一会话中，向 `health_report_write` 只传本次 `health_context_get` 使用的非空 `request_id` 和 `report_type="today_brief"`。工具根据绑定的聚合 context 生成正文及其来源信息，包括 `context_id`、固定本地 `model_profile`、实际 `query_scope`、`used_summary_version` 和 `data_quality`。单日数值的 evidence period 只覆盖当天。

如果 report 已写入而 ack 失败，worker 会在有界进程内状态尚存时只重试 ack。状态过期或进程重启后仍必须复用稳定 `event:{event_id}`；health-server 只在 DB 中确有该 event 与既存 report 时恢复原 artifact，并以 `already_written` 允许继续 ack。该 recovery 不是新的用户输出：wrapper 不得把重启后基于新 context 构造的正文注册给 output gate，不得重复发布或覆盖原 insight/audit。

忽略事件携带的任意 `context_url`，始终使用配置的本地 health-server。输入必须是聚合 context；发现 raw payload、`external_uuid` 或未知事件时立即拒绝。

## 安全边界

保持只读、最小范围、可审计。不得诊断、给出用药或治疗方案、进行紧急判断、导出 raw data、写入或删除健康事实、分享或通知第三方。不得调用第三方健康 skill、shell、文件、浏览器、web、邮件、日历或消息能力绕过边界。

Today Brief 包含 observation、evidence、explanation、suggestion、confidence、feedback_hint。数据不足的报告使用 low confidence 并说明原因。高风险请求按专用 workspace 的固定文案答复。
