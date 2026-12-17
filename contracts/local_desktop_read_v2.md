# 本机桌面只读协议 v2

适用范围为 [ADR 0008](/docs/decisions/0008-personal-daily-s2-mac-app-and-briefings.md) 的 PD-S2A。它仅面向可信本机原生桌面 App，不是 OpenClaw tool，不授权模型、中转服务或其他代理读取 raw samples 或直连 DB。[中转协议](/contracts/post_p6_ciphertext_relay.md)与 `/local/v1/tasks/*` 保持原语义。

## 配置、认证与 HTTP 边界

`desktop-token issue --output <path> [--origin http://127.0.0.1:<port>]` 原子排他创建权限 `0600` 的 JSON 文件，新增凭据且不撤销既有活跃凭据；`rotate --output <path>` 撤销本仓库全部旧桌面凭据并原子替换配置，`revoke` 撤销本仓库全部活跃桌面凭据。全局参数 `--config <owner.json>` 同既有 mac_admin。输出内容固定为：

```json
{"protocol":"oha-desktop-read-v2","origin":"http://127.0.0.1:18789","token":"<32字节随机值的无填充base64url>","token_id":"<随机UUID>","issued_at":"2026-11-29T00:00:00Z"}
```

origin 只接受 `http://127.0.0.1:<owner.port>`，无路径、用户信息、query 或 fragment。DB 只存 SHA-256 摘要，`rm3_credentials.purpose='desktop_read'`，token_id 对应 key_id；明文只写配置，不打印到 stdout、日志或 URL。issue 拒绝已存在目标；rotate 失败不返回成功；所有配置更新用同目录临时文件、fsync、原子发布。管理命令仍只在 owner runtime 停止后运行。

签发顺序为：先写入并校验同目录 `0600` 临时配置，fsync 文件与目录；再完成 SQLite 事务与密钥复核，COMMIT 返回后立即记录已提交，再刷新摘要。只有确认提交且刷新成功才继续发布。`issue` 使用 `os.link(staged_path, output_path)` 原子排他硬链接，成功后删除暂存名称；仅 `rotate` 使用 `os.replace` 原子替换。完成发布后 fsync 目录。

| 事务状态 | 暂存与凭据语义 |
| --- | --- |
| 未开始（not_started） | 清理已创建的暂存，不改变目标文件或既有凭据；原有效 token 仍有效。 |
| 明确回滚（rolled_back） | 清理暂存，目标文件保持原字节，既有凭据状态不变；原有效 token 仍有效。 |
| 已提交（committed） | issue 不撤销旧凭据；rotate 的旧凭据已撤销。提交后摘要刷新或发布失败时，保留尚未发布的合法 `0600` 暂存并输出无敏感值的恢复指引。 |
| COMMIT 结果未知（unknown） | 不能将后续 rollback 当作 COMMIT 未生效的证明，不推断旧 token 是否有效；保留尚未发布的 `0600` 暂存，输出固定恢复指引。 |

普通提交后刷新/发布失败，或本仓库原配置的轮换中断，可重新执行 `desktop-token rotate --output <原目标路径>` 恢复。**issue 的并发路径冲突另行处理**：硬链接返回 FileExistsError 时保留现有文件不动，拒绝覆盖；选择新的空闲输出路径重新执行 rotate，或先 revoke 后用新路径 issue，绝不向已占用的胜方路径执行 rotate。issue 的冲突不会撤销既有活跃凭据，且本次新增凭据已经提交；提示不含 token、摘要、目标路径或底层异常原文。进程在提交与发布之间中断时也依事务状态采用相应恢复路径。

监听固定 `127.0.0.1`。只允许 GET；其他方法 405。Host 必须为 `127.0.0.1` 或 `localhost`，可带合法端口（1–65535），拒绝缺失、重复或其他 Host（403）。原生 App 不发送 Origin；若携带 Origin，仅允许唯一精确 `http://127.0.0.1:<owner.port>`，其余包括 `null`、localhost 或重复 Origin 为 403。绝不返回 CORS 头，OPTIONS 也不开放。Bearer token 为 32 字节无填充 base64url，worker 和 desktop 凭据双向隔离。

query 大小最多 4096 字节，禁止 `token`、`access_token`、`authorization` 参数（不区分大小写），返回 400；未知、重复参数、非法日期/cursor/布尔值/超限 limit 均 400。只有明确 `true`/`false` 为有效布尔值。v2 所有响应（含错误）精确设置单一 `Cache-Control: no-store`、`X-Content-Type-Options: nosniff`。正式 Mac HTTP 协议放行 v2 查询串到 ASGI 校验；`/healthz`、`/local/v1/*` 仍保留原始查询串拒绝行为和响应头，不叠加 v2 头。Relay 协议不变。桌面请求独立限流为每进程每 60 秒 240 次，并发快照最多 4 个；超限 429，不影响 v1 的并发计数。

DB 可读时每次请求实时核验撤销并刷新内存摘要缓存。只有 KeyUnavailable 时才回退缓存；不缓存明文 token 或仓库密钥。已缓存合法 token 的 status 为 200/paused_key，数据端点 503/paused_key；无效 token 始终 401。冷启动无摘要时 fail closed 为 401。其他 DB 错误 503/local_storage_unavailable，不使用缓存绕过撤销。

冷启动时若 KeyUnavailable 导致 owner 绑定未完成，进程保持显式未绑定态。恢复密钥后，首次 v1/v2/消费访问须串行补做完整 pairing、公钥、消费凭据和仓库一致性校验；全部成功后才放行，冲突不因先前暂停被跳过。该启动恢复校验不同于正常桌面只读查询；已绑定后的查询仍使用独立只读快照。

## Wire 类型与共有语义

所有响应字段全部 `snake_case`，下面列出的对象字段均必需，允许 null 仅在明确注明处。`string?`/`number?`/`integer?` 表示该类型或 JSON null；`[]` 是空数组。时间为带偏移 ISO8601，UTC 时间输出 `Z`；日期为严格 `YYYY-MM-DD`。数值有限，不返回 NaN/Infinity。数值状态 `state` 仅为 `positive`（正值）、`natural_zero`（确实有样本的 0/0.0）、`missing`（无有效样本，value=null），绝不用 0 填缺项。

分页共同外层为 `items: array, next_cursor: string?, prev_cursor: string?, limit: integer, has_more: boolean`。按降序 keyset，next 指向更早数据，prev 指向更新数据；has_more 表示存在更早数据。cursor 为有认证加密的无填充 base64url，不含可见整数 ID 或 UUID，绑定路由、筛选条件、方向；重启后失效，客户端从第一页重取。`row_cursor_id`/`short_ref`/`event_ref` 是独立的不可逆不透明 base64url 标识，不可用来获取额外对象。

from/to 为含首尾本地日期；省略表示该方向不按日期截断。days、samples、workouts 省略两个边界时，按全库已入库范围倒序、有界分页，不能默认裁成最近 30 天或 366 天。仅当客户端显式同时传入 from 与 to 时，校验 from<=to 且区间最多 366 天。days 与趋势的显式双边界区间补齐缺失日期（输出上限由 limit 控制）；省略任一边界时，days 采用范围内全库有效事实的已入库日期（包括睡眠归属日），无某指标的日期保留 null；趋势采用全库该指标有效样本的最近 limit 个已入库日后升序返回，避免稀疏指标被其他指标的新日期淹没。完全没有该指标样本时返回空 points。

sleep date 优先于范围；省略 date 与 from/to 时默认最近睡眠归属日，available_dates 提供全库最近最多 365 个可见归属日，更多时在 attribution_rule_note 明确提示并支持 date 显式查询更早日期。单次最多 20000 段，超出返回 503/response_too_large，需缩小日期范围。查询有 5 秒 SQL 预算，超时返回 503/local_storage_unavailable；只读连接用 `query_only=ON`、`temp_store=MEMORY`、`busy_timeout=5000`、`BEGIN DEFERRED`，关闭前重核密钥可用性，不使用 BEGIN IMMEDIATE 或 owner 写锁。

PD-S2A 基础为以下 13 项；家庭 P1（Schema v4）扩展以[洞察、长寿与记忆契约](/contracts/insights_longevity_and_memory_v1.md#桌面接口-localv2)为准：catalog 的可选布尔参数 `include_optional` 默认 `false` 返回核心 13 项，`true` 返回 13 核心 + 9 项 P1 可选 + 派生 `night_hrv_ms` 共 23 项；trend 允许这 23 项，samples 允许 22 项样本指标（不含派生 `night_hrv_ms`）。

13 项基础指标顺序与单位：activity 为 steps/count、walking_running_distance_m/m、active_energy_kcal/kcal、exercise_minutes/min、stand_hours/h；heart 为 heart_rate_bpm/bpm、resting_heart_rate_bpm/bpm、hrv_ms/ms、vo2_max_ml_kg_min/ml/kg/min、walking_heart_rate_avg_bpm/bpm；body 为 body_mass_kg/kg、bmi/count、body_fat_percentage/%。activity 累加，其余取日均；heart_rate_bpm 图形为 range，其他 activity 为 bar，其他为 line。距离的明细和趋势均为 m。`stand_hours` 原始 `min` 行按 `/ 60.0` 展示为 h；现有 ingest 已归一化入库 `unit=h` 的行保持，绝不二次除 60。catalog.raw_unit 标示原输入 `min`，raw_unit_note 明确这两种行的口径。

**睡眠归属日。** 按成员对未删除且时长为正的 deep/core/rem/asleep 区间求并集。HealthBridge 本地计算沿用上传时间戳的秒精度。相邻间隔不超过 90 分钟的区间组成一次睡眠，按最后一段实际睡眠结束时的本地日期归属，再应用查询日期范围。恰好在午夜结束归入新的一天。Mac 优先采用记录的结束偏移，旧记录缺少可用偏移时沿用该段 affected_dates 的最大日期，再缺失时用存储的 local_date。清醒、卧床记录跟随最后一次与其重叠的睡眠，无重叠时沿用自身的结束日。它们不连接两次睡眠。

当天总时长汇总所有归属该日的睡眠，包括独立午睡。间隔不计时，多来源重叠只计一次。清醒本身不计入实际睡眠，也不抵扣其他来源的有效睡眠。七个 stage 均保留，单独分期也合并区间；未观察到的分期分钟数为 null（例如只记录 asleep 时，不能伪造 deep/rem 为 0）。只有 awake/in_bed 等有效段时，asleep_total_minutes 为自然零；没有段时为 missing/null。删除段可显示但不参与有效汇总。无 Workout 行表示 missing/count=null，不推断为自然零。

## 1. GET /local/v2/status

无 query。返回对象：

```text
warehouse_id: string (小写 UUID)
runtime_reachable: boolean
processor_status: "idle"|"ready"|"busy"|"paused_key"|"stopped"|"unknown"
database_ready: boolean
has_ingested_data: boolean
last_ingested_at: string?
signing_profiles: [{id: string, display_name: string, expires_at: string?, days_remaining: integer?, severity: "healthy"|"warning"|"expired"|"unknown", observed_at: string?}]
cloud_model_enabled: false
checked_at: string
```

warehouse_id 为当前本机仓库身份，在数据库因密钥不可用而暂停时也会返回。signing_profiles 固定按 mac、ios 顺序。owner.json 可选 `signing_profile_paths: {mac: absolute_path, ios: absolute_path}`，未配置时只读 `owner.json` 旁 `signing-profiles/mac.mobileprovision`、`ios.mobileprovision`；支持 plist 或 CMS mobileprovision。实时读取 ExpirationDate，剩余整天 ≤3 为 warning，负数为 expired；不可读或解析失败时三个日期字段均 null、severity=unknown，不造日期。暂停时 has_ingested_data=false、last_ingested_at=null 表示无法确认，须结合 database_ready=false 解读。

## 2. GET /local/v2/overview

可选 date。默认最近有效事实日期，无事实为 null。返回：

```text
local_date: string?
brief: {local_date: string, provenance: "local_deterministic", headline: string, summary_paragraphs: [string], generated_at: string, summary_version: string, cloud_audit_ref: null, model_label: null, non_medical_disclaimer: string}?
kpis: {
  steps: {state, value: number?, unit: "count", seven_day_avg: number?},
  sleep_hours: {state, value: number?, unit: "h", stages: {deep_min: number?, core_min: number?, rem_min: number?, asleep_min: number?, awake_min: number?, in_bed_min: number?, unknown_min: number?}},
  heart_rate: {state, resting_bpm: number?, min_bpm: number?, max_bpm: number?, unit: "bpm"},
  workouts: {state, count: integer?, total_duration_sec: number?}
}
recent_sync: {committed_batches: integer, last_committed_at: string?, a2_receipts_posted: integer, a2_receipts_pending: integer, jobs_queued_or_leased: integer}
```

七日均值仅平均实际有步数样本的日期；缺项不当作零。brief 是当前短快照的确定性描述，无模型或医疗推断。

## 3. GET /local/v2/days

可选 from/to/cursor/limit，limit 默认 30，上限 90。省略日期边界时对全库已入库日 Keyset 翻页，历史跨度不受 366 天限制；显式同时传入 from/to 时返回区间日历日。返回共有分页外层，每个 item：

```text
local_date: string, timezone: string?, steps: number?, sleep_hours: number?, resting_heart_rate_bpm: number?, active_energy_kcal: number?, exercise_minutes: number?, workout_count: integer?, quality: "complete"|"partial_missing"|"contains_zero"|"no_data", quality_notes: [string], source_window_summary: string, generated_at: string, version: string
```

timezone 为样本时区偏移；不明或同日多偏移为 null。quality 以所列六个值判断：全缺 no_data，其余有缺 partial_missing，无缺有零 contains_zero，其余 complete。quality_notes 仅固定低敏缺项名；不输出任意元数据。

## 4. GET /local/v2/metrics/catalog

PD-S2A 基础返回 `{items: [...]}` 的 13 项。家庭 P1（Schema v4）支持可选布尔参数 `include_optional`（默认 `false`）；为 `true` 时返回 13 核心 + 9 项可选 + 派生 `night_hrv_ms` 共 23 项，详见[洞察、长寿与记忆契约](/contracts/insights_longevity_and_memory_v1.md#桌面接口-localv2)。以下为基础项字段：

```text
metric_type: string, domain: "activity"|"heart"|"body", display_name: string, normalized_unit: string, raw_unit: string, raw_unit_note: string, aggregation_label: string, latest_state: state, latest_value: number?, latest_local_date: string?, has_any_samples: boolean
```

latest 指最近有有效非删除样本的日期，latest_value 为当日聚合；完全无有效样本时 missing/null，has_any_samples=false。

## 5. GET /local/v2/metrics/{metric_type}/trend

metric_type 在 PD-S2A 为上述基础 13 项；家庭 P1（Schema v4）允许 13 核心 + 9 可选 + 派生 `night_hrv_ms` 共 23 项（非法 400），见[洞察、长寿与记忆契约](/contracts/insights_longevity_and_memory_v1.md#桌面接口-localv2)。可选 from/to/limit/include_baseline，`include_baseline` 为布尔值、默认 `false`；limit 默认 30，上限 365；未指定完整双边界时，返回全库相应方向内最近 limit 个已入库日（不按最近 30 个日历日截断），“全部已入库”客户端可传 limit=365。返回：

```text
metric_type: string, display_name: string, normalized_unit: string, raw_unit_note: string, aggregation_label: string, chart_kind: "bar"|"line"|"range", points: [{local_date: string, state, value: number?, min_value: number?, max_value: number?, sample_count: integer}]
```

points 按日期升序，显式双边界时取区间内最新 limit 个日历日；其他情况取最近 limit 个已入库日。缺失日 sample_count=0、其余数值 null。

`include_baseline=true` 时另带 `baseline_band`：以最后一个返回点为锚点（无点时用 `to`，再缺省用仓库时区今日），查询锚点前 28 天的鲁棒基线。有对应基线规则且锚点支持完整 28 天窗口时，覆盖不足 7 天仍返回 `status="calibrating"` 的对象及真实 `observed_days`，无覆盖时为 `observed_days=0`，分位数与离差为 `null`；覆盖至少 7 天时为 `ready`。仅无对应基线规则或锚点不支持该窗口时 `baseline_band=null`，隐藏模式沿用共用定性投影。该参数是单锚点日趋势基线，不表示支持 `grain=week`；周复盘使用下述专用端点。

## 6. GET /local/v2/metrics/{metric_type}/samples

PD-S2A 按基础 13 项白名单校验 metric_type；家庭 P1（Schema v4）允许 22 项样本指标，不含派生 `night_hrv_ms`，见[洞察、长寿与记忆契约](/contracts/insights_longevity_and_memory_v1.md#桌面接口-localv2)。可选 from/to/cursor/limit/include_deleted，limit 默认 50，上限 200。省略日期边界时覆盖该指标全库历史，通过 cursor 完整翻页。排序 `(start_time_utc DESC, id DESC)`。返回共有分页字段，加 `metric_type: string, raw_unit_note: string, total_visible_hint: integer`；items：

```text
row_cursor_id: string, local_start_time: string, local_date: string, timezone_offset: string?, value: number?, normalized_unit: string, source_name: string, is_deleted: boolean
```

total_visible_hint 是当前筛选和快照下可见行总数，不承诺跨请求固定。source_name 只来自 health_sources.source_name，缺失用“未标注来源”。

## 7. GET /local/v2/sleep/segments

可选 date/from/to/include_deleted。返回：

```text
attributed_local_date: string?
available_dates: [string]
attribution_rule_note: string
summary: {state, asleep_total_minutes: number?, in_bed_minutes: number?, awake_minutes: number?, stage_minutes: {awake: number?, rem: number?, core: number?, deep: number?, asleep: number?, in_bed: number?, unknown: number?}}
segments: [{row_cursor_id: string, stage: "awake"|"rem"|"core"|"deep"|"asleep"|"in_bed"|"unknown", start_time_local: string, end_time_local: string, start_time_utc: string, end_time_utc: string, duration_minutes: number, attributed_local_date: string, source_name: string, is_deleted: boolean}]
```

available_dates 为全库最近最多 365 个可见归属日，降序；date 模式仍返回全库日期供切换，截断时 attribution_rule_note 说明可显式查询更早日期。多日范围 attributed_local_date=null。开始/结束本地时间按入库内部 metadata._mvp_timezone（兼容既有 _timezone；历史缺失时以 UTC 显示，Workout 的 timezone_offset 为 null，不伪造原偏移），不返回 metadata。

## 8. GET /local/v2/workouts

可选 from/to/workout_type/cursor/limit/include_deleted，limit 默认 50，上限 200。省略日期边界时覆盖全库历史，通过 cursor 完整翻页。workout_type 为有界普通字符串（最长 80），精确匹配，参数化查询。按 start_time_utc/id 降序。返回共有分页字段，加 `available_types: [string]`（范围内最多 100 个排序去重类型）；items：

```text
row_cursor_id: string, workout_type: string, display_name: string, local_date: string, start_time_local: string, end_time_local: string, timezone_offset: string?, duration_sec: number?, total_energy_kcal: number?, distance_m: number?, avg_heart_rate_bpm: number?, max_heart_rate_bpm: number?, source_name: string, is_deleted: boolean
```

`duration_sec` 写入继续按整数秒校验并入库；读协议允许 JSON number 或 null，以兼容原生客户端数值解码与历史缺项。样本偏移列与睡眠/训练可选时区元数据若不可识别或格式异常，时间按 UTC 格式化，样本/训练 `timezone_offset=null`，不阻断其他有效行；不返回异常元数据原文。

## 9. GET /local/v2/sync/pipeline

可选 cursor/limit，默认 50，上限 100。返回共有分页字段，加：

```text
counts: {committed_batches: integer, a2_receipts_posted: integer, a2_receipts_pending: integer, jobs_done: integer, jobs_queued_or_leased: integer, encrypted_results_published: integer}
a2_disclaimer: string
cloud_model: {enabled: false, stage_label: string, planned_policy: string}
items: [{short_ref: string, committed_at: string, sample_count: integer, sleep_segment_count: integer, workout_count: integer, a2_receipt_posted: boolean, job_state: "queued"|"leased"|"done"|"unknown", result_published: boolean}]
```

按 committed_at/commit_id 降序。A2 仅指可靠入库回执，不代表模型简报已生成；不把 worker context 或 result 内容暴露出来。

## 10. GET /local/v2/audit/events

可选 cursor/limit，默认 50，上限 100。返回共有分页字段，按 created_at/id 降序；items：

```text
event_ref: string, created_at: string, actor: "mac-owner", action: string, resource_type: string, summary: string
```

PD-S2A 基础仅允许 relay.batch.commit、relay.device.revoke、relay.credential.revoke、worker.task.claim、worker.task.complete、worker.task.release、relay.result.prepare、relay.result.publish、desktop.token.issue、desktop.token.rotate、desktop.token.revoke 的 mac-owner 事件。resource_type 固定映射为本机入库/凭据/任务/结果类别，summary 固定低敏中文，绝不透传任意正文。

家庭扩展动作见[家庭仓库契约](/contracts/family_warehouse_and_agent_v1.md#桌面查询与本机管控)。当前 `AUDIT_ACTIONS` 已包含家庭、偏好、记忆、实验、Webhook 及全部三项调度审计动作；调度记录按 `member_id` 隔离，`resource_type` 与 `summary` 固定投影如下，不透传归档正文、业务日期或目标 URL：

| action | resource_type | summary |
| --- | --- | --- |
| `family.agent_schedule.write` | 家庭管理 | Agent 定时协作配置已保存 |
| `agent.schedule.queued` | Agent 通知 | Agent 定时协作唤醒已入队 |
| `agent.schedule.archived` | Agent 通知 | Agent 定时协作归档已关联 |

## 11. GET /local/v2/weekly-review-trends

仅使用 `desktop_read`，可选 `member_id`（省略为主成员）和 `week_id`，不接受 Agent Token。真实 ISO 周校验、默认上个完整周、进行中周与未来周规则沿用[周复盘共用口径](/contracts/insights_longevity_and_memory_v1.md#周复盘上下文iso-周与计算口径)：默认由仓库时区今日推导，不取最新入库日；普通非法 `week_id`（如非法格式、不存在的 W53、周一起始日 `toordinal() <= 119`）固定返回 `400 {"error":"invalid_request","message":"invalid week_id"}`；未来周固定返回 `400 {"error":"invalid_request","message":"future week_id is not allowed"}`。两种 `message` 均为固定脱敏文案，绝不回显用户输入。

读取 `warehouse.read_snapshot()`（`query_only=ON`，不持 `warehouse.lock`）；只读 `[W_end-83,anchor_end]` 的 84 天窗口，`W_end` 为报告周周日，完整周 `anchor_end=W_end`，进行中周为今日。仅查 `steps,exercise_minutes,resting_heart_rate_bpm` 三项样本、睡眠与 `hrv_ms`。不查询长寿、实验、训练，不调用写库 `rebuild_*`。必须登记桌面路由 `allowed` 白名单和共用 Hide Scores 投影路径。

响应字段均必需，结构如下；`state` 沿用三态，数值均为有限 JSON number 或 `null`：

```text
member_id: string
review_week_id: string
timezone: string
as_of_date: string
hide_scores_mode: boolean
period: {week_id: string, start_date: string, end_date: string, period_days: 7, elapsed_days: integer, is_partial: boolean}
weeks: [{week_id: string, start_date: string, end_date: string, period_days: 7, elapsed_days: integer, is_report_week: boolean, is_partial: boolean}]
metrics: [{
  metric_type: string, label: string, unit: string,
  aggregation: "daily_mean"|"nightly_mean", denominator_unit: "days"|"nights",
  baseline_4w: {status: "ready"|"insufficient_data"|"hidden", value: number?, observed_days: integer, window_start: string, window_end: string, includes_previous_week: true, min_observed_days: 7},
  points: [{week_id: string, start_date: string, end_date: string, value: number?, state: "positive"|"natural_zero"|"missing", observed_days: integer, elapsed_days: integer, is_report_week: boolean, is_partial: boolean}]
}]
data_note: string
```

`weeks` 与每项 `points` 均固定 12 项，按 W-11 至 W 升序；完整周 `elapsed_days=7`，进行中报告周为 `1..7`，每个点都必须带该字段。报告周由 `is_report_week` 标识，进行中周带 `is_partial=true`，未来日不计为缺测。每指标分别统计 `observed_days`，夜间指标用有效夜计数，不能复用“当天任一指标存在”的全局覆盖。

指标数组固定顺序为 `steps,exercise_minutes,sleep_duration_h,resting_heart_rate_bpm`，当且仅当 12 周内至少有一晚有效 `night_hrv_ms` 观测时，在末尾追加该第5项：

| metric_type | label | unit | aggregation | denominator_unit |
| --- | --- | --- | --- | --- |
| `steps` | 步数 | `count/day` | `daily_mean` | `days` |
| `exercise_minutes` | 锻炼时长 | `min/day` | `daily_mean` | `days` |
| `sleep_duration_h` | 睡眠时长 | `h/night` | `nightly_mean` | `nights` |
| `resting_heart_rate_bpm` | 静息心率 | `bpm` | `daily_mean` | `days` |
| `night_hrv_ms` | 夜间 HRV | `ms` | `nightly_mean` | `nights` |

活动与生理先按自然日聚合，再按有效日/夜求均值；缺测不计零，实测零计为有效观测。睡眠复用 `summarize_sleep_night` 的真实睡眠并集，仅 `awake/in_bed` 时 `duration_h=None`，不算有效睡眠夜；这与既有 `/sleep/segments` 的零睡眠展示口径分开。夜间 HRV 为主睡眠窗口首尾各 15 分钟内样本中位数。

`baseline_4w` 窗口为 W-4 至 W-1（含上周），有效日/夜加权；`observed_days>=7` 为 `ready` 并返回均值，不足为 `insufficient_data,value=null`。`hide_scores_mode=true` 时所有基线改为 `status="hidden",value=null`，保留 `observed_days,window_start,window_end,includes_previous_week=true,min_observed_days=7`；所有客观 `points` 及覆盖完整保留，不全局隐藏通用 `value`。`data_note` 固定为：“缺测日不计为零；睡眠重叠区间按并集合并，活动与训练沿用本机入库记录口径。”

## 严格禁止字段与错误

任何端点不得返回 `external_uuid`、DB 原始 `id`（status profile.id 例外）、`metadata_json`、`source_device`、`source_bundle_id`、`device_id`、`pairing_epoch`、`receipt`、`hash`、`context`、`ciphertext`、`error_message`、凭据摘要、明文 token、数据库路径或密钥标识。`warehouse_id` 只作为 `GET /local/v2/status` 的顶层字段返回。只通过白名单 SELECT 与显式对象构造投影；不将原始表行直接转为响应对象，不透传审计 scope/metadata。

错误正文固定 `{error: string}`（周复盘普通非法 `week_id` 与未来周分别附上述固定 `message`），状态：400 invalid_request、401 unauthorized、403 forbidden、404 not_found、405 method_not_allowed、429 busy/rate_limited、503 paused_key/local_storage_unavailable/response_too_large。错误不包含输入、SQL 或异常原文。
