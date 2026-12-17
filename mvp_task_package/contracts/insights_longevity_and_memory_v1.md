# 智能洞察、长寿轨迹与本机 Markdown 记忆契约 v1

本契约落实 [ADR 0010](/docs/decisions/0010-insights-longevity-and-markdown-memory-v1.md)，适用于 `relay-mac-family-personal`。P0 和 P1 指本次两期产品增量。家庭单库、A1/A2、Token、Webhook、桌面回环与 HealthKit 只读边界沿用[家庭仓库与 Personal Agent 契约](/contracts/family_warehouse_and_agent_v1.md)和[桌面 v2 契约](/contracts/local_desktop_read_v2.md)。[本机 Markdown 记忆规范](/docs/markdown_memory_spec_v1.md)定义文件格式、管理规则和模板。

## 共用行为

- `health-server` 在机主 Mac 上确定性计算、按成员重建。SQLCipher 存放生理事实、归档及实验日志，`oha-memory-md-v1` 文件独占个人记忆的可写来源。Relay 仅承载密文，家庭 iOS 保持采集与同步状态。
- HTTP 响应使用 `snake_case`、`Cache-Control: no-store`。时间戳使用 UTC RFC 3339，日期为成员时区的 `YYYY-MM-DD`，睡眠查询按[桌面睡眠归属规则](/contracts/local_desktop_read_v2.md)在日期筛选前合并跨日分期。`logged_time_local`、建议入睡窗和 Markdown 自带时区的时间字段按其各自口径解释。
- 派生响应带 `status`（`ready`、`calibrating`、`insufficient_data`）和 `coverage`（有效天数或样本数）。领域子状态可表示 `missing`、`insufficient_samples` 等更具体的结果。实测零计入覆盖，缺测以 `null` 表达。数据不足仅降级相关投影，其他有数据的投影仍可用。
- Agent 的请求成员只由 Bearer Token 确定。HTTP、MCP、CLI 均拒绝 `member_id`、`device_id`、`warehouse_id` 等选择参数。派生值、因子和覆盖继承组成指标的允许列表，禁用项不得由复合输出泄露。L1 仅提供授权的聚合，L2 保护详细睡眠及训练投影，L3 明细仍受显式授权和原窄窗口约束。调用沿用 Host/Origin、TLS 和脱敏审计规则。

## Schema 与迁移

### P0 日摘要、基线、偏好和归档

| 表或配置 | 增量 |
| --- | --- |
| `health_daily_summary` | 主键 `(member_id, local_date)`。`summary_json` 增加 `night_hrv_ms`、`night_hrv_state`、`night_hrv_sample_count`、`night_hrv_confidence`、`sleep_dimensions` 和 `readiness`。版本升为 `p4_insights_v1`，v4 迁移保留既有 `p3_summary_v1` 历史归档行。API 从原始事实实时确定性计算 `p4_insights_v1` 投影。后续入库或显式重建按成员刷新持久化摘要行。既有全天 `hrv_ms` 字段保留。 |
| `health_baseline` | 主键 `(member_id, id)`，成员内唯一键 `(member_id, metric_type, window_start_date, window_end_date)`。`baseline_json` 增加 `p50`、`p25`、`p75`、`iqr`、`robust_sigma`、`sigma_floor`、`observed_days`。 |
| `member_agent_records` | 复用原表、唯一键、响应与重试语义。晨间使用 `daily_brief` / `morning_outlook`，晚间使用 `daily_brief` / `evening_review`，周复盘使用 `monitoring_record` / `weekly_review_YYYY_Www`（ISO 周年与两位周号，如 `weekly_review_2026_W49`）。归档 `local_date` 使用该简报对应的成员本地日期，重试沿用原日期和键。旧 `default` 与其他合法 `record_key` 继续可读写。 |
| 成员偏好 | 单一成员级配置。推荐独立 `member_preferences`，以 `member_id` 主键引用 `family_members`，`sleep_target_min`、`max_hr_override`、`age_years`、`step_target` 为可空整数，`elder_mobility_enabled`、`hide_scores_mode`、`health_age_opt_in` 为默认 0 的非空布尔整型，`updated_at` 为非空时间戳。P0 可设置目标睡眠、隐藏分数与参考健康年龄开关，P1 开放步数目标、最大心率、年龄与长辈机能。 |
| 长寿快照 | 可按需计算或轻缓存。任何快照都可由该成员日摘要、原始样本及训练重建。 |
| `owner.json` | 仅家庭配置接受可选 `memory_root`。省略或 `null` 默认 `~/Library/Application Support/OpenHealthAgent/memory`。记忆由本机 UTF-8 Markdown 管理，SQLCipher 禁止存储正文、副本或索引。 |

P0 不做破坏性迁移。已有数据的三态、设备关联、成员隔离、归档 ID 及日周摘要兼容性继续适用。P0 的 iOS 保留已有 13 项与授权流程。

### P1 Schema v4

在家庭 Schema v3 原库内事务升级，保留历史行、身份和成员归属。新增表、白名单涉及的 schema 调整与 v4 版本标记同事务提交，重启可重复打开 v4，迁移失败可回滚。行为日志和实验与 `health_*` 生理事实独立。

```sql
CREATE TABLE member_experiments (
    experiment_id TEXT PRIMARY KEY NOT NULL,
    member_id TEXT NOT NULL REFERENCES family_members(member_id) ON DELETE CASCADE,
    tag_key TEXT NOT NULL, title TEXT NOT NULL, target_metric TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('active','paused','completed','archived')),
    started_date TEXT NOT NULL, ended_date TEXT,
    created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
    UNIQUE(member_id, tag_key, started_date)
);

CREATE TABLE member_behavior_logs (
    log_id TEXT PRIMARY KEY NOT NULL,
    member_id TEXT NOT NULL REFERENCES family_members(member_id) ON DELETE CASCADE,
    local_date TEXT NOT NULL, tag_key TEXT NOT NULL,
    occurred INTEGER NOT NULL CHECK(occurred IN (0,1)),
    value_text TEXT, logged_time_local TEXT,
    source TEXT NOT NULL CHECK(source IN ('agent_chat','healthkit_auto','mac_correction')),
    created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
    UNIQUE(member_id, local_date, tag_key)
);
```

PR #60 在原库幂等补充性能索引 `health_samples_member_live_local_date ON health_samples(member_id,local_date) WHERE is_deleted=0` 与 `audit_log_created_id_idx ON audit_log(created_at DESC,id DESC)`，不改变事实或 schema v4 标记。

`health_samples.metric_type` 增加下列白名单，与 `HealthBridge` 的 `HealthDataCatalog`、服务端 ingest 和查询权限一致。均为可选只读增强，单项拒绝授权或设备不可用时维持原 13 项同步。P1 iOS 继续零表单。家庭个人配置接受 22 项，旧非家庭与单人路径继续接收原 13 项。

| 用途 | HealthKit 类型 | `metric_type` | 单位 |
| --- | --- | --- | --- |
| 夜间体征 | `respiratoryRate` | `respiratory_rate_bpm` | `count/min` |
| 夜间体征 | `appleSleepingWristTemperature` | `wrist_temperature_delta_c` | `degC` |
| 夜间体征 | `oxygenSaturation` | `oxygen_saturation_pct` | `%` |
| 长辈选配 | `appleWalkingSteadiness` | `walking_steadiness_pct` | `%` |
| 长辈选配 | `walkingSpeed` | `walking_speed_mps` | `m/s` |
| 运动辅助 | `workoutEffortScore` | `workout_effort_score` | `score` |
| 生活自动同步 | `mindfulSession` | `mindful_minutes` | `min` |
| 生活自动同步 | `dietaryCaffeine` | `dietary_caffeine_mg` | `mg` |
| 生活自动同步 | `dietaryWater` | `dietary_water_ml` | `mL` |

`wrist_temperature_delta_c` 沿用历史字段名。HealthKit 上传绝对摄氏温度，入库接受 `[25.0, 45.0] degC`，派生计算排除历史异常值。引擎使用当夜绝对温度减个人前 28 天的 `P50`，按双侧偏差评级。

## P0 白盒计算

### 夜间 HRV 和 28 天滚动基线

读取同成员、同睡眠归属日未删除的 `asleep`、`core`、`deep`、`rem` 区间并求并集。相隔至多 90 分钟的区间可并为主睡眠集群，出现相距较远的睡眠时以最长主睡眠段或集群为准，主段首尾各加 15 分钟容差。仅取同成员未删除且 `start_time_utc` 落在该闭区间的 `hrv_ms` 样本。样本为零条时状态 `missing`、数值 `null`、置信度 `none`。单样本使用本值和置信度 `low`，2–3 条取中位数且为 `normal`，4 条起为 `high`。实测中位数为零时标 `natural_zero`，其余有效非零值为 `positive`。

对归属日 D 的每项指标使用 `[D−28, D−1]` 的有效观测，至少七天才做定性。缺七天输出 `calibrating`、当日实测值与 `observed_days`。计算 `IQR = P75 − P25` 与 `σ_rob = max(IQR / 1.349, σ_floor)`。

| 阶段 | 指标 | 好转方向 | `σ_floor` |
| --- | --- | --- | --- |
| P0 | `night_hrv_ms` | 正 | `4.0 ms` |
| P0 | `resting_heart_rate_bpm` | 负 | `1.5 bpm` |
| P0 | `sleep_duration_h` | 正 | `0.4 h` |
| P0 | `sleep_efficiency_pct` | 正 | `3.0` 个百分点 |
| P1 | `respiratory_rate_bpm` | 负 | `0.6 次/分` |
| P1 | `wrist_temperature_delta_c` | 双边偏离取负 | `0.15 ℃` |
| P1 | `oxygen_saturation_pct` | 正 | `0.6` 个百分点 |

正向因子用 `z_raw = (x − P50) / σ_rob`，负向用相反数，腕温用 `−abs(x − P50) / σ_rob`。每项钳位 `z = clamp(z_raw, −2.5, +2.0)`。定性映射同时用于合成偏移 `Z` 的 `overall_baseline_tier`。

| 条件 | 状态 | 展示 |
| --- | --- | --- |
| `z > 0.75` | `favorable` | 高于基线 |
| `−1.0 ≤ z ≤ 0.75` | `typical` | 基线内 |
| `−1.75 ≤ z < −1.0` | `slightly_off` | 轻度偏离 |
| `z < −1.75` | `notably_off` | 显著偏离 |

### 准备度

1. 核心因子 `night_hrv` 权重 0.40，单个夜间样本权重 0.20；`resting_hr` 权重 0.30；`sleep` 权重 0.30。睡眠时长和效率均就绪时 `z_sleep = 0.70 × z_duration + 0.30 × z_efficiency`，只有时长就绪时用 `z_duration`。
2. 仅纳入当日有效且各自 28 天基线覆盖至少七天的核心因子 E。`|E| >= 2` 才计算 `Z = Σ(w_i × z_i) / Σw_i`。`debt_buffer = clamp((sleep_debt_7d_h − 3.0) × 0.25, 0, 1)`。P0 的 `cluster_penalty` 为 0，P1 按协同偏离下调。
3. `readiness_raw = clamp(6.5 + 1.8 × Z − debt_buffer − cluster_penalty, 0, 10)`，四舍五入输出 `readiness_score` 整数，0.5 向上。`readiness` 带 `local_date`、`hide_scores_mode`、`status`、`baseline_window_days`、`overall_baseline_tier`、`action_tier`、`action_label`、`coverage`、`adjustments` 和 `factors`。`coverage` 包含 `core_factors_ready`、`core_factors_total`、`min_required_factors`。`adjustments` 包含 `debt_buffer`、`sleep_debt_7d_h`、`cluster_penalty`、`vitals_cluster_status`。因子提供可用的值、单位、样本数、置信度、基线分位数、`robust_sigma`、`baseline_observed_days`、`z_score`、`effective_weight` 与 `baseline_tier`。
4. 未满足核心门控时 `readiness_score`、`readiness_raw`、`action_tier`、`overall_baseline_tier` 为 `null`。覆盖尚在积累用 `calibrating`，当夜缺测用 `insufficient_data`，附真实进度或缺测说明。

| 分数 | `action_tier` | 标签 |
| --- | --- | --- |
| 8–10 | `primed` | 状态充沛 |
| 5–7 | `steady` | 状态平稳 |
| 3–4 | `pace_down` | 放缓节奏 |
| 0–2 | `prioritize_rest` | 优先休整 |

给定三个就绪因子的 `z` 都为 0、睡眠债不超过 3 小时且 `cluster_penalty = 0`，计算得到 `Z = 0`、`readiness_raw = 6.5`、`readiness_score = 7`、`overall_baseline_tier = "typical"` 和 `action_tier = "steady"`。例如当两项核心值已观测但一项基线只有四个有效日、第三项缺测时，`coverage.core_factors_ready = 1`，`status = "calibrating"`，分数、动作档和总体基线档均为 `null`。

#### Hide Scores

`hide_scores_mode: true` 时桌面与 Agent 共用定性投影。派生分值、权重、扣减量、标准化统计和比值均置为 `null`，包括准备度分、`z_score`、用于评分的基线分位数与离差、效率百分比、修复占比、睡眠债小时、训练负荷、强度评分、`training_load_method` 中的映射参数、ACWR 比值、长寿变化量、参考健康年龄、实验差值与 p 值等检验量。历史简报及其他归档记录的响应以占位文字替代标题和正文，并清空结构化载荷。存储原文供恢复显示。

周复盘新增隐藏项为 `adherence_ratio`；`baseline_4w` 保留窗口和覆盖但改为 `status="hidden", value=null`，不能将通用 `value` 加入全局隐藏集。`slow_drift.method=null`，各指标的 `early_median`、`late_median`、`delta`、`scale` 均为 `null`，保留 `status`、`valid_weeks`、`early_window`、`late_window` 和纯定性 `summary_note`。Agent 不得从达标周计数或周均反算百分比与差值。`longevity_summary` 保留 `dimension_key` / `factors` 结构以沿用既有隐藏规则；新旧路由共用投影，包含 `weekly-review-context` 与 `/local/v2/weekly-review-trends`。

客观生理事实与时间轴有意保留，包括睡眠分期与卧床时长、训练时长、训练心率区间分钟数、步数与心率原始读数，以及样本覆盖计数。保留现有数据授权范围内的事实，即使调用方可以用这些事实自行计算比率。定性投影也保留状态、作息时刻和建议入睡窗、睡眠效率与睡眠债档位、长寿水位与速度档、支柱与改进杠杆、ACWR 档位，以及实验的 `association_direction`。

### 四维睡眠与建议入睡窗

| 维度 | 计算与字段 |
| --- | --- |
| 时长与睡眠债 | `duration_adequacy` 把有效睡眠并集时长对比个人 `sleep_target_min`，未设置时取近 28 天有效睡眠时长中位数，限制在 6.5–9.0 小时。近七个自然日只从有效睡眠日累计目标与实际的盈亏，累计下限 0，补觉按单日上限抵扣。返回 `sleep_debt_7d_h` 与 `missing_sleep_nights_7d`。 |
| 作息一致性 | 使用近 14 天有效主睡眠入睡、醒来时刻（各用自己的本地偏移），以中午 12:00 为零点展开后，各自相对中位时刻求平均绝对偏差。`consistency_14d_mad_min` 单位分钟。`consistency_tier`：至多 30 分钟为规律，超过 30 且至多 60 为轻度漂移，超过 60 为波动较大。至少五个有效夜才评级。 |
| 效率 | `efficiency_pct` 为有效睡眠并集时长除以当日有效 `in_bed` 区间的并集时长。卧床观测不足以覆盖总睡眠时长时使用当日首次入睡至最终醒来的跨度，`efficiency_basis` 标明实际口径。 |
| 夜间中断与修复占比 | 主睡眠首尾窗口内统计有效 `awake` 次数与累计分钟（`fragmentation_awake_count`、`fragmentation_awake_min`）。`restorative_pct = (deep 与 rem 区间并集时长) / 当日有效睡眠并集时长 × 100`，比较 28 天基线。仅有粗粒度 `asleep` 时分期占比为 `null`。 |

`suggested_bedtime_window` 以近 14 天中位醒来时间或固定起床参考减目标时长，再提前 `min(sleep_debt_7d_h × 0.25, 0.75 h)`，给出 30 分钟宽的成员本地时刻窗。有少于五个有效夜时返回 `null`。

### 长寿轨迹

对比近 30 天与此前 90–180 天慢基线，逐维返回来源、有效覆盖、当前水位与速度。水位为「保持良好」「稳步提升」「有提升空间」「数据积累中」。速度为「加速改善」「稳步向好」「保持平稳」「轻度回落」「明显滑坡」。按可用维度给出至多两项正向支柱与两项改进杠杆。

| 维度 | 近 30 天与慢基线比较 | 缺测 |
| --- | --- | --- |
| 睡眠节律 | 有效睡眠时长和 14/30 天作息偏差 | 有效日不足 14 为 `calibrating` |
| 日常活动 | `steps`、`stand_hours` 的有效日统计和达标天数 | 缺测日不参与均值。未配置 `step_target` 时达标天数为 `null` |
| 有氧心肺 | `vo2_max_ml_kg_min` 斜率、每周有氧分钟，P0 用 `exercise_minutes` 估算，P1 用 HR Zone 2–5 | VO₂max 缺测只呈现有氧时长与部分覆盖 |
| 力量维持 | 力量、抗阻、功能训练的周均分钟与慢基线及可解释参考带 | 说明时长口径，负重强度缺省 |
| 静息心血管 | `resting_heart_rate_bpm` 与 `night_hrv_ms` 的两段中位数 | 缺一项时用另一项并标注覆盖 |
| 身体成分 | `body_mass_kg × (1 − body_fat_percentage / 100)` 的两段均值 | 缺体脂时只展示体重趋势，两者均无时该维为 `missing` |
| 行动机能（P1） | `walking_steadiness_pct` 和 `walking_speed_mps` 的 30 天趋势与 90 天基线 | 仅在 `elder_mobility_enabled` 已开启且有数据时展示 |

`health_age_opt_in` 默认关闭。显式开启后，只有慢基线覆盖至少 60 天（推荐至少 90 天）、已配置 `age_years`、六维中至少四维有效时才具备出值条件。参考偏移须能逐项显示因子、权重和计算，并附「白盒生活方式参考偏移，非医学或生物年龄临床检测」。

## P1 白盒计算

### 五维夜间协同偏离

使用同夜就绪的 `resting_heart_rate_bpm`、`night_hrv_ms`、`respiratory_rate_bpm`、`wrist_temperature_delta_c` 和 `oxygen_saturation_pct` 的方向性分档。同时至少两项处于 `slightly_off` 或更低时为 `moderate_cluster`。同时至少两项偏离且其中至少一项为 `notably_off`，或同一核心项（静息心率或夜间 HRV）连续两晚 `notably_off`，为优先级更高的 `notable_cluster`。两档均产生 `physiologic_strain_cluster` 观察，分别下调 1.5 和 2.5 分，扩展时总下调上限 3.0。其余 `normal`，下调为 0，保留实际覆盖。提示仅描述同步偏离、建议放缓并结合体感，禁止疾病推断和自动告警外发。

### 微日志与实验统计

- Agent 把已经明确的行为发生日 D 写入 `local_date`，相对日期按成员本地时区消歧。睡眠和夜间 HRV 因变量严格配对次日晨间归属 D+1。日志允许追补，写入无需先启用实验，也无需以实验开始日限制录入。Mac 仅能修正已有日志、查看进度和更新实验状态。活跃实验的 `mindful_minutes` / `mindful_session`、`caffeine` / `dietary_caffeine_mg`、`water` / `dietary_water_ml` 标签分别按正念、咖啡因和饮水观察的当日合计生成 `healthkit_auto`。合计正值表示发生，实测零值表示未发生，缺测不生成记录。包括暂停、完成和归档在内的实验，其既有 `healthkit_auto` 日志随源样本变化重算，失去最后一个有效源样本时删除。手工修正和 Agent 明示记录优先。
- 用过去 90 个自然日内的有效配对按 `occurred` 分组，目标为 `missing` 或缺少明示是/否时排除该日。实测零有效。建议同时聚焦 3–5 项活跃实验。
- 同时满足 `yes_count >= 5` 与 `no_count >= 5` 才计算对比。未满足设 `status: "insufficient_samples"`，仅返回分组计数和所需进度，省略或置空差值、百分比、p 值与影响结论。
- 达门槛后做双侧 Mann–Whitney U 检验，并以所有是组值减否组值的两两差的中位数估计 Hodges–Lehmann 效应。`p < 0.05` 且方向一致为 `notable_association`，其余为 `no_clear_pattern`。影响卡附「基于个人历史观测的相关性对比，不代表严格因果关系」。

### 训练心率区间、负荷与 ACWR

优先使用成员 `max_hr_override`。仅有 `age_years` 时按 `208 − 0.7 × age_years` 估算，`estimated_hr_max: true`。均缺失时区间不出值。按训练区间内的有效 `heart_rate_bpm` 相邻样本时间差累计，每段最多 120 秒，输出 `hr_zones_minutes`。Zone 1 到 5 分别对应 HRmax 的 50–60%、60–70%、70–80%、80–90%、90–100%。

`training_load` 使用区间加权 TRIMP 后作平滑对数映射，可用 `workout_effort_score` 补充注记。`ACWR = Load_7d / (Load_28d / 4)`。须有过去 28 天的活跃覆盖；覆盖不足为 `calibrating`，分母为零时比值留空。`acwr_7d_28d` 的三档边界为 `< 0.8` 恢复减量期、`0.8–1.3` 稳态适宜带、`> 1.3` 增量偏快注意恢复。

### 参数透明度

终审给定准备度系数、睡眠时间窗、实验门槛与 ACWR 区间。睡眠债单日补觉抵扣上限、作息双时刻合并规则、长寿各维水位与速度阈值及排序、参考健康年龄映射和权重、TRIMP 区间权重与对数映射、ACWR 有效覆盖阈值，以及 Mann–Whitney U 的并列样本处理和方向一致性判定，须由实现明确口径、在适用的因子或方法说明中公开，并以边界样例固定行为。定稿未提供这些参数的固定数值。未形成可解释映射的参考健康年龄保持空值。

## 桌面接口 `/local/v2/*`

查询沿用 `desktop_read` 和单一可选 `member_id`，省略时选主成员。管理 POST 使用独立 `desktop_admin`、回环监听和家庭契约既有的成员解析、鉴权及错误约定。命中未授权范围按对应契约处理。日期筛选与分页在既有端点保持兼容。

| 阶段 | 方法与路径 | 增量请求或响应 |
| --- | --- | --- |
| P1 | `GET /local/v2/metrics/catalog` | 可选布尔 `include_optional`，默认 `false` 返回核心 13 项；`true` 返回 13 核心 + 9 可选 + 派生 `night_hrv_ms` 共 23 项。 |
| P1 | `GET /local/v2/metrics/{metric_type}/trend` | 允许上述 23 项；沿用日期、limit、三态及 `include_baseline`，夜间 HRV 为派生趋势。 |
| P1 | `GET /local/v2/metrics/{metric_type}/samples` | 允许 22 项样本指标（13 核心 + 9 可选），不含派生 `night_hrv_ms`；沿用分页与删除筛选。 |
| P0 | `GET /local/v2/overview` | `readiness`、`baseline_summary`、`latest_agent_brief`（概览归属日最新晨或昏简报，当日无两键时为 `null`）和 `longevity_teaser`。P1 加入协同偏离和 ACWR 摘要。`longevity_teaser.elder_mobility_included` 仅在长寿结果包含行动机能维度时为 `true`。 |
| P0 | `GET /local/v2/sleep/segments` | 增 `sleep_dimensions`（含七日睡眠债及今晚建议入睡窗），沿用既有分期与稀疏数据语义。 |
| P0 | `GET /local/v2/longevity` | 分维水位、30 天速度、覆盖、正向支柱与改进杠杆。参考健康年龄拆解受 D4 条件限制，P1 支持选配第七维。 |
| 周复盘 | `GET /local/v2/weekly-review-trends` | `desktop_read` 只读投影；可选 `member_id`、`week_id`，84 天窗口、12 周客观序列与前4周基线，4–5 项指标固定顺序。字段和隐藏规则见[桌面 v2 契约](/contracts/local_desktop_read_v2.md#11-get-localv2weekly-review-trends)。不查询长寿、实验或训练，不调用写库重建。 |
| P0 | `GET /local/v2/memory` | 实时返回成员 `profile`、`active_context`、结构化条目、自由文本块、过期计数及复合 `etag`。活跃文件头损坏时提供只读修复提示。 |
| P0 | `POST /local/v2/memory/proposals/{entry_id}/resolve` | `action`（`accept` 或 `dismiss`）、`expected_etag`，可选 `target_section`。采用同源记忆语义。 |
| P0 | `POST /local/v2/memory/compact` | 整理已过期的活跃条目，支持 `expected_etag`，响应沿用记忆整理结构。 |
| P0/P1 | `POST /local/v2/members/{member_id}/preferences` | 按提供的键更新该成员偏好。P0 可设 `sleep_target_min`、`hide_scores_mode`、`health_age_opt_in`，P1 另有 `step_target`、`max_hr_override`、`age_years`、`elder_mobility_enabled`。 |
| P1 | `GET /local/v2/workouts` | 单次训练增 `hr_zones_minutes`、`training_load`、`estimated_hr_max`、`workout_effort_score`、`training_coverage`、`training_status`、`training_load_method`，分页外层增 `acwr_7d_28d`。 |
| P1 | `GET /local/v2/experiments` | 活跃和已归档实验、`5/5` 样本进度、满足门控的统计对比及近期日志。 |
| P1 | `POST /local/v2/experiments` | 请求 `{tag_key,title,target_metric,member_id?,started_date?}`；`started_date` 默认成员今日且不得为未来日。同成员 `(tag_key,started_date)` 重键返回 `409`。成功 `201` 返回实验对象（初始 `active`、`ended_date=null`）、`active_experiment_count`、`active_experiment_warning`（超过 5 项提示，否则 null）；对 HealthKit 自动标签同步近 90 天至今日行为日志。 |
| P1 | `POST /local/v2/experiments/{experiment_id}` | 可选 `member_id`；`status` 与 `log_correction` 至少一项，可组合或单独传。`status` 支持 `active`（重新激活、清空 `ended_date` 并同步自动日志）、`paused`、`completed`、`archived`。`log_correction={local_date,occurred,value_text?}` 更正前先为支持 HealthKit 自动同步的标签同步当日自动行为日志；符合自动日志生成条件（同标签有活跃实验）且当日存在有效 HealthKit 观测时，即使物理表此前无当日条目，也会先补建再更新为 `mac_correction`。仅在同步后仍无该成员同标签同日日志时返回 `404`。成功 `200` 返回实验对象及活跃计数/提示。 |

Mac 九项导航、子页签、展示优先级见 [ADR 0010](/docs/decisions/0010-insights-longevity-and-markdown-memory-v1.md)。校准态显示覆盖进度或缺测，协同偏离使用非阻塞提示。Markdown 归档正文始终视为不可信输入；允许原生白名单结构化子集（标题、加粗、列表、`SwiftUI.Grid` 表格）安全排版，绝不解析可点击外链、绝不加载远程图片、不自动执行或外发。保留完整原文视图，不支持或解析失败的内容降级为纯文本；不能通过渲染启用 HTML、WebView 或远程资源。此排版不改变 Hide Scores 的历史归档占位契约：隐藏时标题和正文仍整篇占位、载荷清空，原文视图也不得绕过投影。

## Personal Agent HTTP、MCP 与 CLI

扩展端点与工具共用业务实现。Streamable HTTP 使用 `POST /agent/v1/mcp`，stdio 使用 `openhealth-cli mcp --stdio`。查询、写入和错误映射沿用既有端点规则。下表 CLI 列为 `openhealth-cli` 子命令。新签发 Token 未显式传 `scopes` 时默认包含 `memory:read`。记忆读取严格按已存 `scopes_json` 判定。历史 Token 保留原作用域，由机主显式重签才能新增记忆读取权限。`memory:write` 默认关闭且独立于 `records:write`。行为写入沿用 `records:write` 和 `can_write_records`。

| 阶段 | 方法与路径 | MCP 工具 | CLI | Scope | 增量契约 |
| --- | --- | --- | --- | --- | --- |
| 周复盘 | `GET /agent/v1/weekly-review-context` | `get_weekly_review_context` | `weekly-review-context [--week-id YYYY-Www]` | `read:l1` | 可选 `week_id`；一次取三列对比、12 周序列、慢漂移、坚持事实、长寿与活跃实验。单成员、指标授权、L1/L2 裁剪及隐藏规则见下文。 |
| P0 | `GET /agent/v1/brief-context` | `get_daily_brief_context` | `brief-context` | `read:l1` | 增 `night_hrv`、`readiness`（含 `hide_scores_mode`）、`sleep_dimensions`、`derived_insights`、`longevity_teaser`。P1 补 `vitals_cluster_status` 与 `acwr_7d_28d`。`longevity_teaser.elder_mobility_included` 与桌面概览同义，遵从 Token 的指标权限。原 L2 权限继续保护明细。 |
| P0 | `GET /agent/v1/sleep` | `get_sleep_details` | `sleep` | `read:l2` | 增 `sleep_dimensions`，保留既有日期查询和分期。 |
| P0 | `GET /agent/v1/longevity` | `get_longevity_summary` | `longevity` | `read:l1` | 返回授权的聚合维度、覆盖、速度、正向支柱及改进杠杆。 |
| P0 | `GET /agent/v1/memory` | `get_member_memory` | `memory get` | `memory:read` | 可选 `include_expired`，默认 `false`。返回实时内容、复合 `etag`、活跃文件 `revision`、字节数及过期计数。任一活跃文件头无法解析时返回 `422 {"error":"memory_format_corrupted"}`。 |
| P0 | `POST /agent/v1/memory/entries` | `upsert_memory_entry` | `memory upsert` | `memory:write` | `{doc_type, section, entry_id?, fact, valid_from?, expires_at?, status?, expected_etag}`。增量写单行，返回条目、`new_etag`、`revision` 与容量提示。 |
| P0 | `POST /agent/v1/memory/entries/{entry_id}/archive` | `archive_memory_entry` | `memory archive` | `memory:write` | `{reason?, expected_etag}`。移动单条至月归档，追加本机流水。 |
| P0 | `POST /agent/v1/memory/compact` | `compact_member_memory` | `memory compact` | `memory:write` | `{expected_etag?}`。仅整理过期短期条目，返回 `archived_count`、`remaining_active_count`、`pending_proposals_count`、`new_etag`。 |
| P0 | `POST /agent/v1/memory/proposals/{entry_id}/resolve` | `resolve_memory_proposal` | `memory resolve-proposal` | `memory:write` | `{action, target_section?, expected_etag}`。经用户明确同意后，`accept` 转为长期 `confirmed`，`dismiss` 归档。 |
| P1 | `GET /agent/v1/workouts` | `list_workouts` | `workouts` | `read:l2` | 单次训练增 `hr_zones_minutes`、`training_load`、`estimated_hr_max`、`workout_effort_score`、`training_coverage`、`training_status`、`training_load_method`，分页外层增 `acwr_7d_28d`；遵守 Token 指标裁剪与隐藏规则。 |
| P1 | `GET /agent/v1/experiments` | `list_experiments` | `experiments` | `read:l1` | 返回成员实验及样本进度，目标指标遵从允许列表。 |
| P1 | `POST /agent/v1/behavior-logs` | `log_behavior` | `log-behavior` | `records:write` | `{local_date, tag_key, occurred, value_text?, logged_time_local?, source?}`。日期合法且 `occurred` 为 JSON 布尔值，Agent 来源限定 `agent_chat`。同成员同日期同标签幂等写入，返回日志投影。 |
| P1 | `GET /agent/v1/experiments/impacts` | `get_experiment_impacts` | `experiment-impacts` | `read:l1` | 返回实验统计状态及分组计数。通过 `5/5` 门控后才有检验和效应字段，并附相关性说明。 |

### 周复盘上下文、ISO 周与计算口径

`GET /agent/v1/weekly-review-context`、MCP `get_weekly_review_context` 和 CLI `openhealth-cli weekly-review-context [--week-id YYYY-Www]` 共用业务实现。工具集合通过发现与授权判断，不固定数量；CLI `TOOLS` 与服务端工具的名称、描述和 schema 保持同构。MCP `inputSchema` 为：

```json
{"type":"object","properties":{"week_id":{"type":"string","description":"可选 ISO 周（YYYY-Www），默认仓库时区今日之前的上个完整 ISO 周"}},"additionalProperties":false}
```

**ISO 周与三窗口。** `week_id` 严格匹配 `^\d{4}-W(0[1-9]|[1-4]\d|5[0-3])$`，以 `date.fromisocalendar(year, week, 1)` 验证真实 ISO 周（Swift 使用 ISO8601 Calendar 反查）。普通非法 `week_id`（如非法格式、不存在的 W53、周一起始日 `toordinal() <= 119`）固定返回 `400 {"error":"invalid_request","message":"invalid week_id"}`；未来周 `W_start > today` 固定返回 `400 {"error":"invalid_request","message":"future week_id is not allowed"}`，均不回显用户输入。`today` 始终为仓库时区今日；省略参数取 `today - timedelta(days=today.weekday() + 7)` 所在的上个完整 ISO 周，不随最新入库日漂移。

`W_start` / `W_end` 为该周一/周日。完整历史周 `is_partial=false, period_days=7, elapsed_days=7, anchor_end=W_end`；显式当前进行中周在 `W_start <= today < W_end` 时 `is_partial=true, period_days=7, elapsed_days=(today-W_start).days+1, as_of_date=today, anchor_end=today`，未来日不计缺测。`current_week=[W_start,anchor_end]`，`previous_week=[W_start-7,W_start-1]`，`baseline_4w=[W_start-28,W_start-1]`（W-4 至 W-1，包含上周）。

**聚合与覆盖。** 所有活动、生理周均和基线先按自然日聚合，再对有效日/夜加权求均值；活动 `daily_mean` 区别于既有 `get_metric_trend(grain="week")` 的周累计。`None` 不入分母，实测 `0.0` 有效且 `state="natural_zero"`，全缺为 `value=null,state="missing",observed_days=0`；其他非零观测为 `positive`。`sleep_duration_h` 复用 `summarize_sleep_night`，只有 `asleep/rem/core/deep` 真实睡眠段的归属夜才有效，仅 `awake/in_bed` 时 `duration_h=None`，不算 0 小时睡眠夜。睡眠重叠按并集合并，活动与训练沿用本机入库记录口径，不承诺跨来源时间去重。`night_hrv_ms` 复用主睡眠窗口首尾各 15 分钟内 HRV 样本中位数，授权经 `DERIVED_INPUTS` 继承 `hrv_ms`。

前4周基线含 `status,value,observed_days,window_start,window_end,includes_previous_week=true,min_observed_days=7`；有效日/夜至少 7 时 `ready` 并出均值，否则 `insufficient_data,value=null`，仍返回真实覆盖。`baseline_period.weighting="valid_day_weighted"`；隐藏模式为第三态 `hidden`，见 Hide Scores。

**响应核心结构。** 顶层字段为 `review_week_id,timezone,as_of_date,hide_scores_mode,period,previous_period,baseline_period,comparison,weekly_series,consistency_and_persistence,slow_drift,longevity_summary,active_experiments,freshness,data_limitations`。

- `period`：`week_id,start_date,end_date,period_days,elapsed_days,is_partial`；`previous_period`：`week_id,start_date,end_date,period_days=7,elapsed_days=7`；`baseline_period`：`start_date,end_date,window_days=28,includes_previous_week=true,weighting="valid_day_weighted",min_observed_days=7`。
- `comparison` 按获权指标索引，每项含 `label,unit,aggregation,denominator_unit,current_week,previous_week,baseline_4w`。当前/上周对象为 `value,state,observed_days,elapsed_days`；基线结构如上。步数为 `count/day,daily_mean,days`，睡眠为 `h/night,nightly_mean,nights`，夜间 HRV 为 `ms,nightly_mean,nights`。
- `weekly_series` 固定 12 项，W-11 至 W 升序；每项含 `week_id,start_date,end_date,period_days,elapsed_days,is_report_week,is_partial,metrics`；`metrics` 中每个获权指标为 `value,state,observed_days`，缺测周保留，未来日不算缺测。
- `consistency_and_persistence.steps_consistency_12w` 含 `threshold,criterion_source,window_weeks=12,eligible_weeks,unknown_weeks,met_weeks,adherence_ratio`。阈值来自用户 `step_target`，未设置时使用 6000 步参考值并标 `criterion_source="default_reference"`；按周有效日日均判断。未知周不算未达标，`adherence_ratio=met_weeks/eligible_weeks`（无可评估周时为 `null`），不把 `unknown_weeks` 放入分母；未授权 steps 时整个对象为 `null`。
- `training_persistence.definition="non_deleted_health_workouts"`，正式训练指该成员未删除的 Health Workout 记录，不虚构周配额。`current_week` 和 `recent_4w` 含 `workout_count,total_duration_min,by_type`，后者另含 `start_date,end_date`，窗口为 W-3 至 W；`by_type` 每项为 `workout_type,count,duration_min`。`weeks_with_workouts_12w` 含 `active_weeks,window_weeks=12,total_workouts,total_duration_min`。`resumption_observation` 含 `observed,gap_days,resumed_date,observation_only=true`；仅本报告周首次训练与前次训练的记录日期间隔 `>=8` 天（中间至少 7 个完整无训练记录日）才 `observed=true`，当周提示一次，后续周不重播。只描述记录间隔，不推断未运动或断练。
- `slow_drift.method` 为 `name="split_window_median_12w",min_valid_weeks=8,min_block_valid_weeks=3,iqr_multiplier=2.0,min_delta_by_metric`。对比 12 周的前4周和后4周中位数；总有效周至少 8、两块各至少 3。单一变化底线为 `abs(delta) >= max(2.0 * (IQR(all_valid_weeks) / 1.349), min_delta)`，不叠加冗余 floor。`min_delta_by_metric` 为 `resting_heart_rate_bpm:3.0,sleep_duration_h:0.5,night_hrv_ms:6.0,steps:1000.0`。每指标含 `status,valid_weeks,early_window,late_window,early_median,late_median,delta,scale,summary_note`，其中 `scale=IQR(all_valid_weeks)/1.349`；隐藏模式将 `early_median,late_median,delta,scale` 一并置 `null`。`summary_note` 始终纯定性，不拼具体差值，如“后4周水平较前4周阶段性抬升，属个人观察趋势，不代表医学诊断。”
- `longevity_summary` 沿用长寿摘要及 `dimension_key/factors` 结构。`active_experiments` 含 `experiment_status_as_of,impact_end_date=anchor_end,window_days=90,items`：仅当前 `status='active' AND started_date<=anchor_end`，日志窗口 `[anchor_end-90,anchor_end]`，用同一 120 天事实窗调用 `compute_experiment_impacts(anchor_end,...)`，按目标指标授权过滤。目标指标与 `/agent/v1/experiments/impacts` 同源：`night_hrv_ms` 使用主睡眠窗口内 HRV 样本的夜间中位数，其余样本指标沿用全天日聚合，不以夜间体征中位数替代。保留 `difference,median_diff,p_value,mann_whitney_u` 原生统计键名和既有 5/5 语义。
- `freshness` 含 `last_ingested_at,report_week_has_any_data,missing_all_report_week`，后两项仅依据 Token 授权可见的数据域，不读取未授权指标判断缺测。`data_limitations` 明示覆盖、前4周加权及非医疗边界；统一口径句为“缺测日不计为零；睡眠重叠区间按并集合并，活动与训练沿用本机入库记录口径。”

**权限、审计与性能。** Scope 为 `read:l1`，请求任何层级的 `member_id/device_id/warehouse_id` 均拒绝；单成员绑定，只产生一条脱敏业务 `audit_log`，`metadata_json='{}'`。`comparison` 与周序列只含当前 Token 授权指标：`steps,exercise_minutes,resting_heart_rate_bpm,active_energy_kcal` 必须在 `allowed_metrics`，`night_hrv_ms` 需获权 `hrv_ms`；睡眠聚合不受样本白名单阻塞。L1 返回训练聚合次数、时长、12 周活跃周数及恢复观察；`by_type` 与 `resumption_observation.resumed_date` 仅有 `read:l2` 时输出，无该 scope 均为 `null`，不泄露单次训练或分期。

批量读取 `[anchor_end-119,anchor_end]` 120 天事实，获权样本合并为一次 `_aggregate_metrics` 的 `UNION ALL` 索引查询；夜间仅取获权 `hrv_ms`，活跃实验的其余获权样本指标复用全天日聚合。仅在 `heart_rate_bpm` 获权、有最大心率/年龄配置且慢窗与近窗均有训练时查询 `workout_samples`。锁持有目标 `<15ms`，不调用会写库的 `rebuild_*` 拼接周报。周一及手动周复盘优先一次主查询，按需另读记忆，禁止用 8–10 次零散串行查询替代。

### 简报归档与触发

沿用元数据防抖 Webhook。Agent 收到事件后先检查 `freshness`，按成员时区及所涉及归属日选用 `brief-context` 或 `weekly-review-context` 主查询，按需再读已授权记忆。共用 `POST /agent/v1/records`，守护进程维持确定性计算，调度与文本生成由外部 Agent 负责。归档使用本契约定义的晨间、晚间及周复盘 `record_key`，写入边界沿用家庭契约。周复盘详版与推送简版共用事实和 1–2 条建议，不将完整上下文或记忆正文写进 payload；结构及主观自述叠加趋势时的审慎门诊评估提示边界遵守 [Personal Agent Skill](/packages/openhealth-agent-skill/SKILL.md#周复盘完整档与双模输出)。

### `oha-memory-md-v1` 协议

- 文件根按 `family_members.slug` 分目录。`profile.md` 保存长期画像，`active_context.md` 保存强制 TTL 的短期语境与提议，`changelog.md` 只追加操作流水，`archive/YYYY-MM.md` 保存月归档。两个活跃文件通过 Frontmatter 的不可变 `member_id` 绑定成员，归属不匹配时拒绝读取或写入。删除完成后，服务端将受管文件与月归档移入 `.deleted/<slug>-<member_id 前八位>/`，保留机主自建文件。归档的文件系统或记忆存储错误记为脱敏审计事件，保留待删除状态供家庭后台循环重试。历史删除记录禁止重用 slug，重用请求返回 `409 conflict`。服务端实时读取两个活跃文件。默认读取过滤 `expires_at < today` 的短期条目，归档和流水按需在本机回看。
- 写入以 `(doc_type, section, entry_id?)` 为目标，按 [Markdown 规范](/docs/markdown_memory_spec_v1.md)分配或保留 `mem_YYYYMMDD_NN`、Frontmatter 与自由文本。禁止接收整篇内容进行覆盖。任一活跃文件的 Frontmatter 损坏、无法校验归属时，Agent 的同源 HTTP、MCP 与 CLI 读取失败关闭，响应不包含任何记忆正文。仅机主桌面读端返回 `parse_warnings`，受损文档带有 `read_only: true`、`ownership_unverified: true` 标记并提供只读原文。受控写入在活跃文件头损坏时返回 `422 memory_format_corrupted`。
- `etag` 为 `sha256(bytes(profile.md) || b"\0" || bytes(active_context.md))` 的小写十六进制摘要，缺文件以空字节计。增量更新、单条归档和提议处理要求 `expected_etag`。批量整理可省略，由服务端取实时快照。传入值失配返回 HTTP 409 `{error:"memory_etag_conflict",current_etag}`，调用方拉取、合并，再决定重试。
- 解析后文件路径严格限制在授权成员的实际目录内，拒绝 `..`、空字节、越界链接和跨成员访问。写盘前检查 UTF-8 硬预算（画像 16384 字节、活跃上下文 12288 字节），超出返回 `400 memory_budget_exceeded`。单条事实限 160 字符，超长返回 `400 invalid_entry_length`。同目录 `0600` 临时文件经 flush、fsync、原子交换校验和目录 fsync 提交。并发保存时恢复或保留编辑器版本，并返回 409。SQLCipher 审计或提交失败时按写前快照补偿，后续编辑内容优先保留，并返回 503。审计仅存动作、成员、Token ID 和结果等脱敏元数据。
- 机主可在本机直接编辑。外部 Agent 仅凭 scope 使用受控接口，短期自主写入应明示 TTL 与本轮告知，长期记忆以显式指令或采纳提议为依据。治理、模板和异常处理见[本机 Markdown 记忆规范](/docs/markdown_memory_spec_v1.md)。
