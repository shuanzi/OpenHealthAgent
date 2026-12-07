# 0011 Agent 晨昏与周复盘定时唤醒 v1

2026-12-06，机主确认晨间展望、晚间复盘与周一晨间周复盘同批实施。本决定补充 [ADR 0009](0009-family-single-db-and-personal-agent-v1.md) 和 [ADR 0010](0010-insights-longevity-and-markdown-memory-v1.md)，字段、数据库、接口、状态机和验收以[定时协作契约](/contracts/agent_daily_schedule_v1.md)为唯一事实源。实施状态见 [STATUS](../STATUS.md)。

## 决定

1. **Mac 判断何时唤醒。** 现有常驻 `mac_runtime` 在仓库时区内按成员判断当日数据就绪、120 秒固定收敛、时间窗、静默与每日槽位名额。配置与运行关联存入原 SQLCipher 单库的两张小表，复用现有持久 Webhook 发送器。不开第二套 cron、Event Bus 或每日 LaunchAgent。
2. **外部 Agent 完成内容与触达。** 首选运行于机主 `macmini-m1` 的 Hermes。它验签去重后经已发现且已授权的 OpenHealth 工具回查数据与记忆，生成内容、写回归档并按已授权的个人渠道触达。周复盘优先一次 `get_weekly_review_context`，按需另读记忆；工具集合不固定总数。Mac 不内置大模型、不存渠道密钥、不外发健康正文。Webhook 仍精确为 `oha-agent-webhook-v1` 七个纯元数据字段。
3. **调度只有一个 owner。** 本地管理 API 是成员 schedule 的唯一写入入口。启用 Mac 定时唤醒前，关闭同成员同槽位的 Hermes cron；Hermes 只消费唤醒，不另行按钟表发同一简报。外部 Agent 的执行重试和渠道幂等不构成第二个调度 owner。
4. **默认关，缺数据默认不打扰。** 总开关默认关闭；晨间 `07:00–10:30`、最迟 `11:00`；晚间 `21:30–22:00`、最迟 `22:15`；静默 `22:30–07:00`。周复盘开关默认开，随周一晨间合并；晨间关闭时周一独立 `09:00–11:00`。完全无对应数据默认静默，可选截止提醒一次，并消费同一槽位名额。
5. **周一一次触达、两份归档。** 晨间与周复盘同时到期时，只冻结一个 `event_type="batch"` Webhook，`event_types=["morning_outlook_due","weekly_review_due"]`，两个 run 共用 `event_id`。Hermes 一次生成并分别归档晨间与上周复盘，只发送一条合并消息。`affected_dates` 仅为本周一，上周范围由日历推导。
6. **保留安全和事实边界。** 同一密钥同时生成原有 OHA HMAC 头和 Hermes 原生支持的 Standard Webhooks 头；秘密仅在生成/轮换时交付。历史回补不补发历史简报；发送前重查截止、静默与启用状态。2xx 须先排除接收端 `status=ignored` 的过滤响应，其余仅表示受理；归档关联另行记录，也不冒称渠道送达。

## 与既有决定的关系

ADR 0009 撤销的内置 Responses 模型、渠道集成及 `daily_briefing_v2` 不恢复。ADR 0010 中外部 Agent 的调度职责仅将“确定性数据就绪与任务唤醒”交给 Mac；内容规划、模型执行、记忆遵循、归档及触达仍属于外部 Agent。单成员 Token、Hide Scores、记忆写入审批、HealthKit 只读、零明文 Relay 和非医疗边界继续生效。

新增能力不证明已部署或已按时触达。Wave 2 须验证时间边界、进程重启、历史回补抑制、周一双归档、重试过期、试运行去重与原生 Hermes 验签；既有 `PARTIAL` 和发布门槛保持各自范围。
