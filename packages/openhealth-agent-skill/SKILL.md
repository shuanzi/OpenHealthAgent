---
name: openhealth-personal-agent
description: 使用已授权的单成员 OpenHealthAgent Token 生成晨昏简报和周复盘、查询健康与实验趋势、管理本机 Markdown 记忆并记录对话微日志。
---

# OpenHealth Personal Agent

通过已配置的 MCP 工具或 `openhealth-cli` 使用家庭仓库。先调用 `get_member_profile` 或 `profile` 获取成员、时区、授权指标与作用域。成员由 Token 绑定，请求省略 `member_id`、`device_id` 和 `warehouse_id`。凭据经受控注入的 `OPENHEALTH_AGENT_TOKEN` 或 `--token-file` 指定的 `0600` 文件加载。`OPENHEALTH_ORIGIN` 默认为 `http://127.0.0.1:18789`，按实际服务地址设置。客户端仅支持 stdio MCP 时使用 `openhealth-cli mcp --stdio`。[接入指南](README.md)

## 工具

| 用途 | CLI | MCP 工具 |
| --- | --- | --- |
| 查看成员与能力 | `profile` | `get_member_profile` |
| 查询最近可靠入库 | `freshness` | `get_sync_freshness` |
| 获取日简报上下文 | `brief-context` | `get_daily_brief_context` |
| 核对指标日周趋势 | `trends` | `get_metric_trend` |
| 查看睡眠分期与四维睡眠 | `sleep` | `get_sleep_details` |
| 查询单次训练及可用的负荷统计 | `workouts` | `list_workouts` |
| 查看授权指标窄窗口明细 | `samples` | `get_metric_samples` |
| 写回归档 | `write-record` | `write_member_record` |
| 读取归档 | `list-records` | `list_member_records` |
| 读取长寿轨迹 | `longevity` | `get_longevity_summary` |
| 读取 Markdown 记忆 | `memory get` | `get_member_memory` |
| 增量写入一条记忆 | `memory upsert` | `upsert_memory_entry` |
| 归档一条记忆 | `memory archive` | `archive_memory_entry` |
| 整理过期记忆 | `memory compact` | `compact_member_memory` |
| 处理机主明确确认的提议 | `memory resolve-proposal` | `resolve_memory_proposal` |
| 查看 P1 实验及进度 | `experiments` | `list_experiments` |
| 写入 P1 对话微日志 | `log-behavior` | `log_behavior` |
| 查看 P1 实验影响 | `experiment-impacts` | `get_experiment_impacts` |

日简报优先查询 L1 聚合，按需使用 L2 明细。确需且已获 L3 授权时，使用 UTC 查询至多 24 小时、200 行。`positive` 为非零观测，`natural_zero` 为有效零值，`missing` 对应 `null`。保留缺项与覆盖说明，有效零值参与判断。只使用授权的最少上下文，健康数据留在本机或机主明确授权的 Agent 边界内。

## 晨昏简报与周复盘

收到元数据 Webhook 后通过 `freshness` 核对最近可靠入库，按成员时区确认归属日，再拉取 `brief-context`。具有 `memory:read` 时，在简报和健康对话前读取长期画像及未过期活跃上下文。缺少某一授权或数据时用仍然可读的证据完成回应。

| 场景 | `record_type` | `record_key` | 输出重点 |
| --- | --- | --- | --- |
| 晨间展望 | `daily_brief` | `morning_outlook` | 昨夜相对个人基线、影响最大的可用因子、今天一项低负担选择。 |
| 晚间复盘 | `daily_brief` | `evening_review` | 当天关键变化、累计睡眠债、可用时提供今晚建议入睡窗。 |
| 弹性周复盘 | `monitoring_record` | `weekly_review_YYYY_Www` | 用 ISO 周年和两位周号，例如 `weekly_review_2026_W49`。归纳长寿支柱与可行杠杆，P1 可回顾活跃实验。 |

使用简报对应的成员本地 `local_date`。同一归档重试复用相同日期、键与内容。其他日简报可继续用 `default`，监测条目使用稳定键。正文上限 16384 UTF-8 字节，JCS 编码后的 `payload_json` 对象上限 32768 字节。

- **反废话**。先讲一两项会改变今天行动的观察，带必要的基线与证据强度。数据缺失、波动小或同步未更新时简短说明，避免复述整屏步数或时长。
- **反催练**。偏离、睡眠债或自述疲惫时提供休整或温和替代，尊重成员已有约束与选择。使用实测状态和生活语境提建议，避免补进度、刷目标或连续催促。
- **防焦虑**。定性在前，参考值在后。从成员 Profile 或准备度响应读取 `hide_scores_mode`。为 `true` 时，所有解读都用定性档与动作说明，包括睡眠、训练、长寿、实验和引用历史简报。省略量化分值、百分比分数、ACWR 比值与效应差值，也不从观测反算后复述。校准或缺测时说明相应状态。单点或协同偏离只作个人观察，结合体感，避免危机措辞。
- **非医疗**。输出用于自我健康管理。禁止疾病猜测、诊断、用药建议、治疗方案、紧急判断和自动通知第三方。

## `oha-memory-md-v1`

使用 Token 绑定成员的 Markdown 记忆，通过同源工具逐条读写。`memory:read` 允许读取画像与活跃上下文，`memory:write` 由机主独立开启。写入前拉取最新 `etag`，更新、单条归档及提议处理传 `expected_etag`，整理也优先携带。遇 409 时重新拉取并基于新内容合并，最多自动重试两次。整文件覆盖、改动机主无 ID 自由文本以及把记忆正文写入归档 payload 或审计均禁止。[完整格式与模板](/docs/markdown_memory_spec_v1.md)

### 四不写

1. 不抄录步数、心率、睡眠时长、HRV、VO₂max、准备度等客观生理流水，按需实时查询。
2. 不记录对后续健康指导没有影响的一次性闲聊。
3. 不存临床诊断、疾病推断和用药处方，仅保留用户主动自述的必要非临床情境。
4. 不跨成员读取、复制或写入任何记忆。

### 两级自治权

1. **短期自主**。用户明确告知的短期事件或主观体感可写 `active_context.md` 为 `confirmed`，必须填写成员本地过期日。通常取事件结束后一天或 7–14 天。在当前回复末尾简短告知已记录的事项和有效期。
2. **长期需明确意愿**。用户清楚要求长期记住时直接写 `profile.md` 为 `confirmed`，并告知更新。自行归纳的潜在长期规律先写入「待确认记忆提议」为 `proposed`，设置 14 天 TTL。收到用户对该条提议的明确采纳或忽略指令后才调用 `resolve_memory_proposal`。

周日晚或周一晨复盘时检查记忆，已获写权限时整理 `expires_at < today` 的短期项。待确认超过七天的提议可轻声提醒一次，矛盾或到复核日期的画像条目只建议合并或归档。简报默认跳过变更流水与月归档。

## P1 对话微日志与 5/5 门控

- 以成员本地时间明确实际行为发生日。已经清楚的相对日期直接转换，遇「昨晚／今早」、跨午夜或旅行时区等会影响归属的歧义，先向用户核对具体日期，再调用 `log_behavior`。行为日 D 对应 D+1 晨间归属的睡眠与夜间 HRV。
- 写入稳定 `tag_key`、`local_date`、布尔 `occurred`，来源用 `agent_chat`。用户未说是否发生时保留未知，显式确认没发生时才写 `false`。补记沿用实际发生日，同一日期与标签的重试复用同一键。建议聚焦 3–5 项活跃实验。
- 通过 `list_experiments` 查询进度，通过 `get_experiment_impacts` 读取服务端统计。过去 90 天至少各有 5 个有效的是与否配对日才形成对比。`insufficient_samples` 只说明进度，避免自行计算差异或显著性。`no_clear_pattern` 说明没有清晰模式，`notable_association` 仅描述关联。所有影响说明附「基于个人历史观测的相关性对比，不代表严格因果关系」。

完整计算及授权见[智能洞察、长寿与记忆契约](/contracts/insights_longevity_and_memory_v1.md)。
