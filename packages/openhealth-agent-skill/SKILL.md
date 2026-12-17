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
| 一次获取周复盘上下文 | `weekly-review-context [--week-id YYYY-Www]` | `get_weekly_review_context` |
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

以部署端工具发现与成员 profile 核对已授权工具集合，不固定工具总数。日简报优先查询 L1 聚合，按需使用 L2 明细。确需且已获 L3 授权时，使用 UTC 查询至多 24 小时、200 行。`positive` 为非零观测，`natural_zero` 为有效零值，`missing` 对应 `null`。保留缺项与覆盖说明，有效零值参与判断。只使用授权的最少上下文，健康数据留在本机或机主明确授权的 Agent 边界内。

## 晨昏简报与周复盘

Mac 定时唤醒按[每日/周协作契约](/contracts/agent_daily_schedule_v1.md)执行。开启后，同成员同槽位不再配置 Hermes cron。Webhook 是纯元数据唤醒，不能从它推测健康状态、已同步完整或用户已经收到消息。按以下顺序按需使用已发现且已授权的 OpenHealth 工具。

1. **验签与持久去重。** 由 Hermes native `generic` 验证 Standard Webhooks 签名与时间窗，核对七字段协议、事件允许集、Token 绑定成员和唯一 affected_date。按 `event_id` 持久记录执行/触达状态，重复事件续做未完成归档，不重复生成或发消息；不能仅依赖短期内存缓存。`batch` 必须展开 `event_types`，不当作第三种业务任务。
2. **先核对范围。** `get_member_profile` → `get_sync_freshness`，核对 profile 的仓库时区与事件日期。晨昏主查询取 `get_daily_brief_context(date=D)`；周复盘主查询按第4项取一次周上下文，合并任务另取当天晨间上下文。freshness 可能由历史回补更新，recent_sleep 可能来自旧日，不能当今日恢复数据。只查询 Token 授权范围。
3. **读取记忆再解释。** 主查询后，有 `memory:read` 且需要个人语境时调用 `get_member_memory` 读取画像和未过期活跃上下文。无 scope 或 `422 memory_format_corrupted` 时仅说明记忆不可用，用其余已授权数据继续，绝不索要/转发受损原文或整篇修复。记忆写权限不是生成简报的前置条件。
4. **按任务补证据。** 晨间按需 `get_sleep_details(date=D)`、`get_metric_trend`、`list_workouts`；晚间核对 D 的活动/训练快照。周一合并、独立及手动周复盘均优先一次调用 `get_weekly_review_context`（`GET /agent/v1/weekly-review-context`，`read:l1`；CLI `weekly-review-context [--week-id YYYY-Www]`），取回三列对比、12 周序列、慢漂移、坚持事实、长寿与活跃实验，按需再用 `get_member_memory`。禁止为拼周报连续发起 8–10 次零散工具调用。周上下文的活动指标为有效日日均，区别于 `get_metric_trend(grain="week")` 的活动周累计。定时事件和恢复必须显式传事件周，规则见下文；仅非定时事件的日常手动复盘可省略 `week_id`，默认仓库时区处理日之前的上个完整 ISO 周，不随最新入库日漂移。手动指定进行中周时标明 `is_partial` 与 `elapsed_days`，未来日不计缺测。`get_metric_samples` 只在确需且获 L3 时用，不为简报强拉明细。
5. **恢复、归档、一次触达。** 用 `list_member_records` 核对目标键，再调用 `write_member_record`。在 Hermes 的 `openhealth-daily` 定时会话，使用当前会话的 OpenHealth MCP 工具，填写 `payload_json.trigger_event_id="@webhook"`。由 `openhealth-trigger` 自动绑定原事件，不要手抄 UUID、让子会话代写或用终端命令绕过绑定。其他接入方式按原契约从验签元数据直接传入真实事件 ID。同键重试沿用日期与内容。只有相关归档都成功后，向机主已经授权的个人渠道发一条最终消息；渠道不确定是否已送达时不盲目再推。归档成功/HTTP 2xx 都不是渠道送达证明。

`morning_outlook_due` / `evening_review_due` 对应下表晨晚归档。`morning_sync_reminder_due` / `evening_sync_reminder_due` 只做一次简短同步提醒，仍归档对应晨晚键、注明缺项与提醒意图；不编造简报，数据稍晚到达也不另发一条。若数据部分可用，输出短报并明确覆盖；实测零值有效，不能当缺项。校准中、无长寿结论或实验未达 5/5 都可简短说明，不硬等全部数据。

| 场景 | `record_type` | `record_key` | 输出重点 |
| --- | --- | --- | --- |
| 晨间展望 | `daily_brief` | `morning_outlook` | 昨夜相对个人基线、影响最大的可用因子、今天一项低负担选择。 |
| 晚间复盘 | `daily_brief` | `evening_review` | 当天关键变化、累计睡眠债、可用时提供今晚建议入睡窗。 |
| 周一周复盘 | `monitoring_record` | `weekly_review_YYYY_Www` | 复盘上个完整周一至周日，用被复盘周的 ISO 周年和两位周号，例如 `weekly_review_2026_W49`。归纳长寿支柱与可行杠杆，P1 可回顾活跃实验。 |

**定时与恢复的周锚点：** 消费 `weekly_review_due`（含 batch、试运行产生的事件）或跨周补投/恢复时，`D` 固定为已验签事件的唯一 `affected_dates` 日期，不取当前处理日。必须显式把 `D - 1` 对应 ISO 周传给 `get_weekly_review_context(week_id=...)` 或 `weekly-review-context --week-id ...`；例如 `D=2026-12-07` 传 `2026-W49`，`D=2027-01-04` 传 `2026-W53`。延迟到新一周处理也沿用原 `D`、`week_id` 与 `weekly_review_YYYY_Www` 归档键，不能因省略参数而查询处理日上周。仅无定时事件锚点的日常手动复盘可省略参数，取上个完整周；回顾指定历史周或进行中周仍需显式传周。

使用简报对应的成员本地 `local_date`。同一归档重试复用相同日期、键与内容。其他日简报可继续用 `default`，监测条目使用稳定键。正文上限 16384 UTF-8 字节，JCS 编码后的 `payload_json` 对象上限 32768 字节。

**周一合并规则：** 收到唯一 `event_type=batch,event_types=[morning_outlook_due,weekly_review_due]` 时，一次生成晨间展望和上周复盘，以同一 `trigger_event_id` 分别写两份归档，只发一条合并消息。两份 `local_date` 均为事件本周一，周键取前一天所属 ISO 周；例如 `2027-01-04` 的键为 `weekly_review_2026_W53`。`affected_dates` 只有本周一，不代表复盘仅覆盖这一天。若 batch 中晨间项为 `morning_sync_reminder_due`，合并为同步提醒 + 上周复盘，同样两份归档、一条消息。晨间关闭时单独收到 `weekly_review_due`，只归档/触达周复盘。恢复时只补缺的归档，不因双记录重复骚扰。

归档成功后核对返回的 `payload_json.trigger_event_id` 和验签事件一致。遇 `schedule_trigger_unbound`，检查 Hermes 当前会话和插件是否生效。遇 `409 schedule_trigger_mismatch`，核对原事件、成员、日期、槽位与键。两种情况均停止本次写入和正式触达，不用成员 ID、旧错误消息或最新槽位猜事件，不删字段重试。不带该字段的普通对话归档继续沿用原契约。试运行同样是真实名额，不另造测试日期、改键或创建第二份消息。

- **反废话**。先讲一两项会改变今天行动的观察，带必要的基线与证据强度。数据缺失、波动小或同步未更新时简短说明，避免复述整屏步数或时长。
- **反催练**。偏离、睡眠债或自述疲惫时提供休整或温和替代，尊重成员已有约束与选择。使用实测状态和生活语境提建议，避免补进度、刷目标或连续催促。
- **防焦虑**。定性在前，参考值在后。从成员 Profile 或准备度响应读取 `hide_scores_mode`。为 `true` 时，所有解读都用定性档与动作说明，包括睡眠、训练、长寿、实验和引用历史简报。省略量化分值、百分比分数、ACWR 比值与效应差值，也不从观测反算后复述。校准或缺测时说明相应状态。单点或协同偏离只作个人观察，结合体感，避免危机措辞。
- **非医疗**。输出用于自我健康管理。禁止疾病猜测、诊断、用药建议、治疗方案、紧急判断和自动通知第三方。

### 周复盘完整档与双模输出

同一份周上下文生成 Mac 归档详版与微信/窄屏推送简版，两种输出共用事实与 1–2 条建议。周上下文只包含 Token 获权指标；L1 训练可用聚合次数与时长，`by_type` 和恢复记录的 `resumed_date` 仅在持有 `read:l2` 时可见，不自行补出被裁剪的信息。

**Mac 归档详版**按以下结构组织，完整正文严格不超过 `16384` UTF-8 字节；压缩重复解释，保留实际覆盖、必要口径和建议，不把完整上下文、12 周原始响应或记忆正文塞进 `payload_json` 绕过正文预算。

1. **元数据头**：报告周（ISO 周与周一至周日日期区间）、仓库时区、数据来源（本机已入库的可穿戴设备记录）。进行中周同时写明截至日期与已过天数。
2. **缺测开场**：仅在部分或全部缺测时说明“数据缺失不意味着运动中断或健康退步”，描述可见覆盖，不责备、不催补。
3. **一、本周健康小结**：使用 `指标 | 本周 | 上周 | 前4周基线` 三列对比表；每个数据格显式写有效天/夜数，如 `6,712（7天）`、`6小时39分（6夜）`。缺测写 `缺测（0天/夜）`，基线不足写 `数据不足（N天/夜）`；隐藏模式基线写 `已隐藏（N天/夜）`。表下固定脚注：“缺测日不计为零；睡眠重叠区间按并集合并，活动与训练沿用本机入库记录口径；前4周基线（W-4 至 W-1）包含上周，按有效日/夜加权平均。”
4. **二、近12周长期趋势**：引用 `weekly_series`、`slow_drift` 的中性观察，如静息心率阶段性抬升，并说明睡眠改善空间。引用 `steps_consistency_12w` 时如实标明 `criterion_source` 为用户目标或 6000 步参考值，`unknown_weeks` 单列为未知，绝不当未达标或纳入达标率分母；无授权或观测不足时说明限制。
5. **三、值得肯定的坚持**：依据 `training_persistence` 具体肯定本周与近 4 周非删除 Health Workout 正式训练的次数、累计时长，以及近 12 周 `active_weeks`。只有 `resumption_observation.observed == true` 时才肯定“训练记录间隔 N 天后重新恢复记录”的能力（N 取 `gap_days`）；这只描述记录，不推断期间没有运动，不虚构每周训练配额或责怪断练。
6. **四、接下来一周的 1–2 条建议**：严格收敛为 1–2 条低负担、可执行的选择，结合可见长寿支柱、改善杠杆和活跃实验；不因缺测或实验样本不足增加补作业。
7. **主观记忆 × 客观趋势**：仅在持有 `memory:read`、记忆中存在用户明确自述的持续困扰（如睡够仍疲惫、晨起头昏、打鼾），且与客观趋势叠加时，清楚区分“用户自述”与“客观观测”，可温和建议考虑预约对应专科门诊（如睡眠医学门诊）评估，纳入上述 1–2 条建议。禁止猜测具体疾病名称、下诊断、给治疗或用药建议；Webhook 自动会话严禁联网搜索，严禁附带外部网站图标或链接。
8. **数据限制与收束**：脚注透明写明本次实际覆盖范围，并注明“可穿戴设备记录的生活方式趋势 ≠ 完整医学评估”。末尾以一句高记忆度的“本周关键词：...”收束，不用评分或排名收尾。

**微信 / 窄屏推送简版**使用精炼短卡片：“核心结论 + 值得肯定的坚持 + 1–2 条低负担建议 + 一句话本周关键词”。不在微信聊天气泡输出宽 Markdown 表格，不另加任务；需要详表与 12 周趋势图时引导回 Mac `⌘7` 查看。周一合并消息仍只有一次触达，晨间与周复盘各自归档。

**`hide_scores_mode` 纪律**：开启时三列对比保留客观本周/上周观测与覆盖，但不输出 4 周基线数值；慢漂移仅用定性 `summary_note`，不输出差值、前后中位数或方法统计；不自行由 `met_weeks/eligible_weeks`、周均或历史事实反算百分比、差值。可保留达标周、未知周、训练次数/时长等事实与定性观察。历史归档在隐藏模式下仍整篇占位，不借详版排版恢复已隐藏内容。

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

**定时任务不扩大记忆授权。** 客观健康趋势、Agent 自行归纳和“周复盘该做了”都不是用户明确确认。自动任务不得将 proposed 转 confirmed，不得自动调用 `resolve_memory_proposal`，不得把完整简报或观测流水抄进画像。只有用户对具体提议作出明确指令才处理；`upsert_memory_entry/archive_memory_entry/compact_member_memory` 也继续遵守 scope、etag、有效期与既有自治边界。`log_behavior` 只写用户确实告知的行为，不把缺回复写成 false。

## P1 对话微日志与 5/5 门控

- 以成员本地时间明确实际行为发生日。已经清楚的相对日期直接转换，遇「昨晚／今早」、跨午夜或旅行时区等会影响归属的歧义，先向用户核对具体日期，再调用 `log_behavior`。行为日 D 对应 D+1 晨间归属的睡眠与夜间 HRV。
- 写入稳定 `tag_key`、`local_date`、布尔 `occurred`，来源用 `agent_chat`。用户未说是否发生时保留未知，显式确认没发生时才写 `false`。补记沿用实际发生日，同一日期与标签的重试复用同一键。建议聚焦 3–5 项活跃实验。
- 通过 `list_experiments` 查询进度，通过 `get_experiment_impacts` 读取服务端统计。过去 90 天至少各有 5 个有效的是与否配对日才形成对比。`insufficient_samples` 只说明进度，避免自行计算差异或显著性。`no_clear_pattern` 说明没有清晰模式，`notable_association` 仅描述关联。所有影响说明附「基于个人历史观测的相关性对比，不代表严格因果关系」。

完整计算及授权见[智能洞察、长寿与记忆契约](/contracts/insights_longevity_and_memory_v1.md)。
