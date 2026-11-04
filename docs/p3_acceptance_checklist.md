# P3 验收清单

> 阶段历史记录：正文中的“当前/本轮”和结果属于该阶段当时范围。当前汇总见 [阶段历史索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)及 [STATUS](STATUS.md)；本次文档整理不改写历史测试结果。

- daily summary builder 可从固定 fixture 重建确定性日汇总。
- weekly summary builder 使用 ISO week `YYYY-Www` 生成确定性周汇总。
- baseline builder 可按指定窗口重建 metric baseline。
- `GET /api/v1/openclaw/context?days=7` 返回聚合 context，包含 `generated_at`、`period`、`daily_metrics`、`recent_workouts`、`data_quality`、`allowed_scope`。
- context 暴露授权状态、低置信度原因、observed days 和 missing days。
- context API 需要 `X-OpenClaw-Token` 只读访问 token。
- context 和文件输出不包含 raw sample dump、`external_uuid` 或原始 sample id。
- context 查询尝试写入 `audit_log`，包括 token 缺失或错误的拒绝请求。
- 文件 Inbox 可重复输出 `latest-health-context.json`、`daily/YYYY-MM-DD.md`、`weekly/YYYY-Www.md`。
- 查询时会按当前 DB 状态重建 summary，覆盖睡眠和 workout 延迟修正。
- P3 不实现 OpenClaw agent、诊断、用药建议、治疗方案或 raw export。
