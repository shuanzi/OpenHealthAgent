# Agent 每日与周复盘定时协作契约 v1

本契约落实 [ADR 0011](/docs/decisions/0011-agent-daily-schedule-wakeup-v1.md)，补充[家庭仓库与 Agent](/contracts/family_warehouse_and_agent_v1.md)及[洞察、长寿与记忆](/contracts/insights_longevity_and_memory_v1.md)。这是本轮后端、Mac UI 和 Agent 的唯一字段及行为事实源；研究稿中的第二期周复盘建议已由机主本次同批实施决定替代。本文定义该能力的唯一契约规范，实际交付与验收状态见 [STATUS](/docs/STATUS.md)。

## 1. 所有权、类型与时间

- `mac_runtime` 唯一拥有确定性就绪判定、槽位名额和纯元数据唤醒；本机 `desktop_admin` 唯一维护配置。外部 Hermes 回查已发现且已授权的 OpenHealth 工具、遵循记忆、生成、归档与触达。同成员同槽位的外部 cron 必须停用。Agent 无调度管理接口，也无 DB 权限。
- 仅适用家庭配置，复用原 SQLCipher 单库、事务、常驻循环与 Webhook deliveries；不新增模型、渠道密钥、健康正文出口或 iOS 同步完成协议。
- UUID 为规范小写 UUID；日期为有效 `YYYY-MM-DD`；时间戳为 UTC RFC 3339（`Z`）；本地时刻为严格 `HH:MM` 24 小时制。JSON 布尔为 `true/false`，DB 为 `0/1`。未知/重复输入字段拒绝，不将 `1` 当作 JSON 布尔。
- 所有成员使用运行时配置的同一 IANA 仓库时区 `timezone`。`D` 是评估时该时区的今日，不是最近入库日或 UTC 日。不改已有事实归属日。配置不另存成员时区，run 保存当次时区快照。
- 晨晚配置必须满足同一自然日严格 `start < end < late_cutoff`，配置须留非空本地时刻窗口；若夏令时跳时导致迟到/兜底窗整体折叠且已到达截止时刻（`now >= cutoff`），按 `missed_window` 安全跳过（普通窗单独折叠但兜底窗仍有效时照常在兜底窗处理）。普通窗为 `[start,end)`，迟到补触窗为 `[end,late_cutoff)`；preview、调度评估和 dispatcher 共用这一判定口径，到达 cutoff 即不可发送。静默为 `[quiet_start,quiet_end)`，跨午夜取环形区间。周一独立窗固定 `[09:00,11:00)`，没有额外迟到窗。夏令时跳过的本地时刻取当天首个更晚存在时刻，重复时刻的起止均取第一次出现；唯一名额仍按本地日。换时区不重新发已存在同本地日槽位，也不回溯其他日。

## 2. 数据库增量

在现有 Schema v4 单库内以幂等事务增量迁移增加下列两表；不重建事实、不改 v4 指标语义、不复制 Webhook `attempts/due_at/body`。下列 DDL 是列、默认值及主约束契约。UTC 时间由现有迁移/事务入口填入。

```sql
CREATE UNIQUE INDEX IF NOT EXISTS member_webhooks_member_id_webhook_id
    ON member_webhooks(member_id, webhook_id);

CREATE TABLE member_agent_schedules (
    member_id TEXT PRIMARY KEY REFERENCES family_members(member_id),
    enabled INTEGER NOT NULL DEFAULT 0 CHECK(enabled IN (0,1)),
    webhook_id TEXT,
    morning_enabled INTEGER NOT NULL DEFAULT 1 CHECK(morning_enabled IN (0,1)),
    morning_start_local TEXT NOT NULL DEFAULT '07:00',
    morning_end_local TEXT NOT NULL DEFAULT '10:30',
    morning_late_cutoff_local TEXT NOT NULL DEFAULT '11:00',
    evening_enabled INTEGER NOT NULL DEFAULT 1 CHECK(evening_enabled IN (0,1)),
    evening_start_local TEXT NOT NULL DEFAULT '21:30',
    evening_end_local TEXT NOT NULL DEFAULT '22:00',
    evening_late_cutoff_local TEXT NOT NULL DEFAULT '22:15',
    weekly_monday_enabled INTEGER NOT NULL DEFAULT 1 CHECK(weekly_monday_enabled IN (0,1)),
    quiet_start_local TEXT NOT NULL DEFAULT '22:30',
    quiet_end_local TEXT NOT NULL DEFAULT '07:00',
    missing_data_action TEXT NOT NULL DEFAULT 'silent'
        CHECK(missing_data_action IN ('silent','remind_once')),
    updated_at TEXT NOT NULL,
    FOREIGN KEY(member_id, webhook_id) REFERENCES member_webhooks(member_id, webhook_id)
);

CREATE TABLE member_agent_schedule_runs (
    member_id TEXT NOT NULL REFERENCES family_members(member_id),
    schedule_slot TEXT NOT NULL CHECK(schedule_slot IN
        ('morning_outlook','evening_review','weekly_review')),
    local_date TEXT NOT NULL,
    timezone TEXT NOT NULL,
    trigger_kind TEXT NOT NULL CHECK(trigger_kind IN
        ('data_ready','window_cutoff_partial','missing_data_reminder','manual_test')),
    eligible_at TEXT NOT NULL,
    valid_until TEXT NOT NULL,
    event_id TEXT NOT NULL,
    event_type TEXT NOT NULL,
    reason TEXT NOT NULL,
    delivery_state TEXT NOT NULL CHECK(delivery_state IN
        ('queued','delivered','archived','failed','expired','missed_window','cancelled')),
    http_status INTEGER,
    record_id TEXT REFERENCES member_agent_records(record_id),
    created_at TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    PRIMARY KEY(member_id, schedule_slot, local_date)
);
CREATE INDEX member_agent_schedule_runs_event
    ON member_agent_schedule_runs(member_id, event_id);
```

`event_id` 不是唯一键：周一两行共用同一事件。`event_type` 保存外层类型（单事件名称或 `batch`），不存健康数据；成员、日期及槽位足以推导归档目标。未触发却已错过窗口的行也分配 UUID，但不创建 delivery。此时 `trigger_kind=window_cutoff_partial`、`event_type` 为该槽位对应的普通内容 due 单事件（非 batch）、`reason=missed_window`、`eligible_at=valid_until=该日 cutoff`、`http_status=record_id=null`；`trigger_kind` 不表示它曾投递。

缺省成员尚无配置行时 GET 只投影默认配置、`updated_at=null`，不写库。首次保存才建行。Webhook 删除前在同一管理事务将引用配置置 `enabled=0,webhook_id=null` 并取消未发 run，再删除 Webhook；成员删除沿用家庭删除流程清理这两表。更改目标、签名、事件允许集或停用 Webhook 时，沿用队列取消事务并同步关联 run，不能留下可发旧目标的项目。

## 3. 事实资格与固定收敛

只读同成员未删除、归属日为 D 的有效事实/确定性投影。`positive` 与 `natural_zero` 均有效，`missing/null` 无效。无需基线满七天、准备度出分或所有批次上传完成。查到有观测不等于覆盖完整，Agent 必须保留缺项。

| 布尔元信息 | 精确定义 |
| --- | --- |
| `has_sleep_today` | D 的有效睡眠（复用睡眠归属/区间并集定义，有有效睡眠观测；不把旧日 `recent_sleep` 当今日）。 |
| `has_recovery_today` | D 的有效夜间 HRV 或 D 的有效静息心率至少一项。睡眠单独不足以令此项为 true。 |
| `has_activity_today` | D 至少一种活动样本 `steps/active_energy_kcal/exercise_minutes` 或一条有效训练。零活动实测也算快照。 |
| `has_weekly_data` | 上个完整 ISO 周至少一天存在上述睡眠、恢复或活动事实。没有最低完整天数门槛，覆盖不足由 Agent 说明。 |

晨间完整资格为 `has_sleep_today && has_recovery_today`；晨间部分资格为两者任一。晚间常规资格与“窗内变化”仅检查上述**未删除（`is_deleted=0`）且归属日为 D** 的活动/训练事实，要求 `updated_at >= 当日 evening_start` 且 `updated_at <= now`；不得使用成员总 `last_ingested_at`、旧日回补批次时间、汇总重建时间或墓碑的更新时间。

删除/墓碑只影响当前快照的有效观测，不单独构成晚间常规提前触发条件。例如窗内删掉一条训练而仅保留窗前步数时，等 `evening_end` 兜底按最新有效快照发送；删光后 `has_activity_today=false`，不发有数据简报。`ingest.py` 对原样重传也可能刷新活记录 `updated_at`，因此该条件不宣称能区分每次真实内容变化；即使仅原样重传、当日无真实新活动，同槽位唯一键仍保证不超过每日一次上限。

常驻循环在启用窗内至多每 60 秒轻量评估一次，也可在入库后提示评估；不扫描历史日期。首次满足常规资格时，以事务创建 `queued` run，`eligible_at=now+120s`，固定不随新事实延后，`valid_until=该槽位 cutoff`。到期重查资格后才在同事务冻结现有 delivery；这 120 秒期间 run 可见，尚未调用网络。`event_id` 在建 run 时分配并在重启后复用，delivery 按同 event_id 至多创建一次。此路径不再叠加 Webhook 的 `debounce_sec`。若该候选在 end 之前丧失常规资格，保留原固定等待与名额，到 end 按部分/缺项规则重查；不得提前把它发成完整简报。进程重启使用持久 `eligible_at`，不重新等待 120 秒。

晨晚合法配置始终满足 `start < end < late_cutoff`。正常 60 秒轮询不必恰好命中 end：首次到达或跨过 end 且仍严格早于 late_cutoff 时，即处于 `[end,late_cutoff)`，立即按 end 兜底条件重查并冻结入队，不额外等待 120 秒；已有尚未到期候选也在这次评估按最新快照收敛。silent 全缺时继续等待，在该迟到窗后续评估中首次出现可用部分数据也立即兜底入队。preview 与 dispatcher 均按 `[start,end)` / `[end,late_cutoff)` 划分，不因轮询越过 end 漏掉兜底；实际发送仍必须严格早于 cutoff。所有任务都可能因休眠/暂停错过整个窗口，不承诺精准秒级触达。

### 晨间、晚间、周一

| 槽位 | 窗内及截止规则 |
| --- | --- |
| `morning_outlook` | `[start,end)` 完整资格后固定收敛，事件 `morning_outlook_due`、`trigger_kind=data_ready`、`reason=morning_ready`。到 end 或迟到窗有任一恢复观测（含睡眠）则短报，事件相同、`trigger_kind=window_cutoff_partial`、`reason=morning_partial`；迟到数据已完整时仍可用 `data_ready/morning_ready`。 |
| `evening_review` | `[start,end)` 中存在未删除的 D 日活动/训练事实满足 `evening_start <= updated_at <= now` 后固定收敛，事件 `evening_review_due`、`data_ready/evening_updated`；删除/墓碑不单独触发。到 end 或迟到窗有 D 日有效活动快照即发已知快照，事件相同、`window_cutoff_partial/evening_snapshot`。仅有窗前快照时不提前触发，end 之后才兜底。 |
| `weekly_review`（合并） | 周一 `weekly_monday_enabled=true && morning_enabled=true` 时，跟随晨间触发条件、时间窗及 cutoff；当晨间会发出事件且 `has_weekly_data=true` 时，同一事务取得两个槽位，冻结唯一一条 `batch`。周复盘 run 的 `eligible_at/valid_until/trigger_kind` 与晨间相同、`reason=weekly_merged`。若上周无数据，只发晨间，不造周复盘内容；周槽位到 cutoff 记 missed。 |
| `weekly_review`（独立） | 周一晨间关闭而周复盘开启时，在固定 `09:00–11:00` 窗内，首次 `has_weekly_data=true` 后固定收敛，事件 `weekly_review_due`、`data_ready/weekly_ready`；到 11:00 不再投递。无上周数据不发提醒。其余星期不触发，也不为其生成每日 missed 行。 |

**无对应今日数据：** end 时 `missing_data_action=silent` 不建立新 run、不消费名额，等待到 late cutoff；期间有部分数据补发一次。`remind_once` 在 end 发 `morning_sync_reminder_due` 或 `evening_sync_reminder_due`，`trigger_kind=missing_data_reminder`，reason 分别为 `morning_missing_data/evening_missing_data`，消费对应同一名额，之后数据到达不再推第二条。已有候选至 end 变为全缺时也按该策略处理；silent 候选保留等待但不冻结 delivery。到 cutoff 无已发送 run 时标 `missed_window`。未建候选的 silent 情形到 cutoff 才写 missed 行。

周一若晨间选择同步提醒且上周有数据，同样只发一个 `batch`，`event_types=["morning_sync_reminder_due","weekly_review_due"]`，周 run 使用 `missing_data_reminder/weekly_merged`。它产生一份简短同步提醒和一份上周复盘，只触达一条合并消息。晨间 silent 且始终无今日数据时，不单独绕过晨间再发周报；周槽位随晨间 cutoff 记 missed。需要不依赖今日数据的周报时，关闭晨间、使用独立周一窗。

### 周一唯一事件与归档

正常合并只发一条七字段事件：

```json
{
  "protocol": "oha-agent-webhook-v1",
  "event_id": "11111111-1111-4111-8111-111111111111",
  "member_id": "22222222-2222-4222-8222-222222222222",
  "event_type": "batch",
  "event_types": ["morning_outlook_due", "weekly_review_due"],
  "affected_dates": ["2026-12-07"],
  "created_at": "2026-12-06T23:02:00Z"
}
```

两个 run 的 `local_date` 均为本周一。周范围取其前一天所属完整 ISO 周：例如本周一 `2026-12-07` 对应 `2026-11-30..2026-12-06`，键 `weekly_review_2026_W49`；本周一 `2027-01-04` 对应 `2026-12-28..2027-01-03`，键 `weekly_review_2026_W53`。`affected_dates` 不附上周七天，避免把它误作历史补发列表。

普通合并的周槽位在晨间冻结 delivery 的同一事务内重查上周事实、取得主键并创建；晨间收敛候选先持久化自身，周槽位不另开一个 120 秒计时。冻结前到达的上周数据可纳入本次周复盘，冻结后不追发。事务失败两槽位与 delivery 一起回滚，不留半份合并事件。

合并前任一槽位已有不可重开 run（见 §6），不得发送第二份晨间或周复盘：已有晨间时不再独立补周报，未消费周槽位到 cutoff 记 missed；已有周复盘时晨间单事件照常。普通循环不重开失败或取消 run；显式试运行才可按 §6 重开。合并任务在试运行时同样原子争用两个槽位。

### 历史与发送前保护

普通循环只评估今日 D，历史入库的 `affected_dates` 仅服务既有入库通知，不遍历它补发旧日任务。启用、重启、时区修改及休眠恢复都不追补昨天或漏过的周；今日已过 cutoff 时可记今日 missed。配置关闭或子槽位关闭不产生新的 missed 行。

Dispatcher 在每次真实网络尝试前复检 `now < valid_until`、非静默、总/子开关、当前成员有效且未 deleting、绑定 Webhook 未改变且 enabled/signed/所需事件仍有效。超窗标 `expired`，停用/静默/失效/配置改变标 `cancelled`（reason 见 §6），并取消对应 delivery。合并批任一关联槽位失效时取消整批，不拆成晚到第二条。最迟截止前进入静默也立即取消，离开静默不补发。已在途请求无法撤回，按真实结果记账，不能声称撤销了已收到的请求。

## 4. Webhook 七字段与双签名

仍精确为 `protocol,event_id,member_id,event_type,event_types,affected_dates,created_at` 七字段；禁止健康数值、样本数/计数、姓名、摘要、记忆正文或内容本体。`event_types` 排序去重，单项 `event_type` 等于该项，多项等于 `batch`。**`batch` 仅为外层聚合标记，不是 OHA Webhook 的可订阅原子事件。** 定时事件不与 `sleep_ingested/workout_ingested/daily_sync_updated` 合并，防止原入库防抖延后或改变每日名额。定时合并只发生于同成员同周一晨间与周复盘。

| 新原子事件 | 槽位 | 归档类型 / 键 |
| --- | --- | --- |
| `morning_outlook_due` | morning_outlook | `daily_brief / morning_outlook` |
| `evening_review_due` | evening_review | `daily_brief / evening_review` |
| `weekly_review_due` | weekly_review | `monitoring_record / weekly_review_YYYY_Www`（上周 ISO 周） |
| `morning_sync_reminder_due` | morning_outlook | `daily_brief / morning_outlook`，注明同步提醒、缺项 |
| `evening_sync_reminder_due` | evening_review | `daily_brief / evening_review`，注明同步提醒、缺项 |

Webhook 可选签名保留原行为；**定时唤醒只允许启用 HMAC 的目标**。32 字节随机密钥 K 在数据库仍只存一份 `secret_hmac_b64=base64url_no_pad(K)`。对每次投递的原始 UTF-8 JCS `raw_body` 同时发送：

```text
X-OHA-Webhook-Signature: v1=<base64url_no_pad(HMAC-SHA256(K, raw_body))>
webhook-id: <event_id>
webhook-timestamp: <unix_epoch_seconds_int>
webhook-signature: v1,<standard_base64(HMAC-SHA256(K, UTF8(event_id + "." + ts + ".") || raw_body))>
```

`ts` 是该次尝试当下 UTC Unix 整秒的十进制 ASCII；重试保留 ID 与正文但刷新 timestamp 与 Standard 签名，避免接收方重放窗过期。OHA 原签名不变。Standard Base64 保留 `+/` 和 `=`，不可误用 base64url。接收方恒时验签、核对时间窗，并按 `event_id` 持久去重；Hermes 使用 `--signature generic` 原生 Standard Webhooks 验签。Webhook 5 秒超时，网络/429/5xx 至多 60、300、900 秒重试；非重试 4xx 或耗尽为 `failed`。不得为等重试突破 `valid_until` 或静默。

**2xx 受理判定：** Dispatcher 收到 2xx 后有界读取最多 4096 字节响应体，仅对完整且可解析的 UTF-8 JSON 对象检查 `status`。若 `status == "ignored"`，不得标为 delivered：记 `failed`、`reason=receiver_ignored`、`http_status` 保留真实响应码（Hermes 原生过滤响应为 200），不自动重试；周一 batch 的关联 run 同时如此记账。其余 2xx（含 `202 {"status":"accepted"}`、`200 {"status":"duplicate"}`，以及空、超出读取上限或不可解析的正文）记 delivered，不另加响应格式硬门槛。响应体仅供该固定状态识别，不入日志/审计或健康归档。Hermes 对有效签名但路由未订阅的事件返回 `200 {"status":"ignored",...}`；此时 Agent 尚未受理，修复订阅后可在截止前、非静默时经显式试运行按 failed 重开同一槽位。

创建/首次开启签名，或通过原管理端点 `POST /local/v2/webhooks` 的新增可选 `rotate_secret:true` 轮换时，一次性响应同时返回：

```json
{
  "webhook_id": "33333333-3333-4333-8333-333333333333",
  "enabled": true,
  "secret_hmac_b64": "<base64url_no_pad(K)>",
  "signing_secret": "<base64url_no_pad(K)>",
  "standard_webhook_secret": "whsec_<standard_base64(K)>"
}
```

基线代码与家庭契约的原字段名实际为 `secret_hmac_b64`；为兼容接入命名，同时提供 `signing_secret` 等值别名，不能删改原字段。三者由同一 K 派生，零额外存储；常规读取/未换密钥的更新不返回秘密。`rotate_secret` 默认 false，仅 `sign=true` 时可为 true；轮换原子取消旧待发项。禁止将秘密写日志、审计、报告或持久 UI 状态。

## 5. 四个本地桌面接口

沿用 `/local/v2` 回环、Host/Origin、Bearer、`Cache-Control:no-store` 和 SQLCipher 密钥暂停边界。GET 使用 `desktop_read`，POST 使用 `desktop_admin`，不接受 Agent Token。GET `member_id` 可省略并选主成员；提供时只能一个有效 UUID。POST 成员只取路径，不接受 query 参数。以下响应没有省略的可空键。

### 5.1 GET /local/v2/agent-schedules?member_id=<uuid>

200 精确顶层 `{member_id,timezone,schedule,available_webhooks,recent_runs}`。`schedule` 精确字段及无配置时投影如下；有行时 `updated_at` 为 UTC 时间，其余类型一致：

```json
{
  "enabled": false,
  "webhook_id": null,
  "morning_enabled": true,
  "morning_start_local": "07:00",
  "morning_end_local": "10:30",
  "morning_late_cutoff_local": "11:00",
  "evening_enabled": true,
  "evening_start_local": "21:30",
  "evening_end_local": "22:00",
  "evening_late_cutoff_local": "22:15",
  "weekly_monday_enabled": true,
  "quiet_start_local": "22:30",
  "quiet_end_local": "07:00",
  "missing_data_action": "silent",
  "updated_at": null
}
```

`available_webhooks` 仅同成员、已启用且已签名项，按 `label,webhook_id` 升序；每项精确 `{webhook_id,label,target_url,enabled,signed,event_types,required_event_types,missing_event_types,compatible}`。前五项为 UUID/string/string/true/true；三个事件数组为排序去重字符串；`compatible` 等于 missing 数组为空。即使缺事件也列出，便于管理端修复。未签名或停用目标不列入可选项，当前已保存的失效 ID 仍在 `schedule.webhook_id` 中展示不可用提示。

`required_event_types` 根据配置的子开关计算（即使总开关关闭也可预配）：晨间开需 morning due，晚间开需 evening due，周开需 weekly due；`remind_once` 时再加对应已开晨/晚 reminder due。不要求原入库事件或 `batch`。启用配置必须全部包含，服务端不得静默修改目标订阅。

`recent_runs` 按 `updated_at DESC,local_date DESC,schedule_slot ASC` 取最近 14 行，每项精确 `{schedule_slot,local_date,trigger_kind,delivery_state,event_type,reason,http_status,record_id,eligible_at,valid_until,updated_at}`。`http_status` 为 integer/null，`record_id` 为 UUID/null，其余为字符串。`delivered` 表示“接收端已受理（HTTP 2xx），等待归档”，仅适用于按 §4 排除 `status=ignored` 的 2xx，不能标作“内容已生成”或“用户已收到”；Hermes 过滤 200 应展示 `failed/receiver_ignored/http_status=200`，提示修复订阅后显式试运行。

### 5.2 POST /local/v2/members/{member_id}/agent-schedule

Body 为 5.1 `schedule` 去掉 `updated_at` 的**全部 14 个可写字段**，完整替换（不支持 PATCH；服务端不从省略字段猜意图）。成功 200 精确 `{member_id,timezone,schedule}`，返回持久化后的完整配置。保存本身不发任务，下一循环才评估。关闭配置立即事务取消未发项，不等待下一循环。任何可写字段的实际变化也取消当前未发项；不删除已有名额。

先校验通用 JSON 类型/字段，再校验所有 `*_local` 字符串严格为 `HH:MM`、每个晨晚槽位满足同一自然日 `start < end < late_cutoff`、`quiet_start_local != quiet_end_local`；等值 end/cutoff 不合法。时刻字符串格式或顺序错误返回 `schedule_invalid_time_window` 并附 `field`，非字符串/非布尔等协议类型错误返回 `invalid_request`。顺序错误在 `start >= end` 时指向该槽位的 `*_end_local`，在 `end >= late_cutoff` 时指向 `*_late_cutoff_local`，静默起止相等指向 `quiet_end_local`。非跨午夜的业务窗可与静默相交，交集时段只预览/取消、不投递，UI 显示静默优先提示，不增加限制用户作息的门槛。独立周窗同理。总开关打开至少有一个子槽位打开，且非空 `webhook_id` 属同成员、enabled、signed、订阅全部 required 事件。总开关关闭时允许 null 目标；非 null 仍需归属同成员。失败整个事务回滚。

缺事件返回 `400 {"error":"schedule_webhook_events_missing","missing_event_types":[...]}`。UI 展示缺项并链接现有 Webhook 编辑页，由用户勾选/保存后重试启用；本接口不自动扩订阅。目标删除/停用等在发送前再次复查。

### 5.3 GET /local/v2/agent-schedules/preview?member_id=<uuid>&slot=<slot>

`slot` 必填且为三个槽位之一。200 精确如下，仅投影当前时刻判断；不占名额、不落 run、不创建 delivery、不触发网络，也不按“试运行”绕过时间窗：

```json
{
  "local_date": "2026-12-07",
  "timezone": "Asia/Shanghai",
  "slot": "morning_outlook",
  "would_trigger": false,
  "planned_event_types": ["morning_outlook_due", "weekly_review_due"],
  "reason": "settling",
  "data_readiness": {
    "has_sleep_today": true,
    "has_recovery_today": true,
    "has_activity_today": false,
    "has_weekly_data": true,
    "in_window": true,
    "in_quiet_hours": false,
    "already_ran_today": false
  }
}
```

七个 readiness 键均必返 bool，不返回健康数值或计数。`in_window` 包括有效迟到窗。`already_ran_today` 表示已有不可重开 run；处在 120 秒等待、尚未冻结的 queued 候选为 false，但仍受同一主键保护。`planned_event_types` 为若当前资格可继续评估时应使用的排序事件数组（包括合并）；全缺且 silent、非周一等没有计划时 `[]`。`would_trigger=true` 仅当当前可立即冻结/投递（已过固定等待或已达兜底），否则 false；尚无候选的常规资格显示 `settling`，预览不创建候选。

reason 按优先级为：`schedule_disabled` → `slot_disabled` → `not_monday`（仅周槽）→ `webhook_unavailable` → `webhook_events_missing` → `quiet_hours` → `already_ran_today` → `missed_window` → `outside_window` → `waiting_for_data` → `settling` → 对应 §3 可触发 reason。已建但未冻结候选的剩余等待使用其 `eligible_at`。周槽开启合并模式时，预览等同晨间合并资格；晨间已有 run 时为 `already_ran_today`，不会提示可单独补周报。

### 5.4 POST /local/v2/members/{member_id}/agent-schedule/run

Body 精确 `{"slot":"morning_outlook"}`（或另两个槽位）。显式试运行是一次真实投递，UI 先明确“将占用今日名额并可能触达”。沿用保存配置、总/子开关、有效签名目标、仓库日期、周一/合并规则、静默与截止；允许在非静默、当日 cutoff 前提前于 start 或缺数据时执行，不等待 120 秒，不伪称数据齐备。仅这两项时间/资格用于明确手动测试的放宽。`trigger_kind=manual_test,reason=manual_test`，使用普通内容 due 事件，Agent 按缺项短报，不使用 reminder 事件。不支持 force、历史 date 或绕过去重参数。

成功 202 精确 `{member_id,local_date,timezone,event_id,event_type,event_types,runs}`；`runs` 为 5.1 recent 单项结构的数组（新状态 queued），合并为两项，其余一项。网络由 dispatcher 异步尝试，202 不代表到达 Hermes。周一显式 morning run 与显式 weekly run 都按合并模式争用两槽位；手动不依赖 `has_weekly_data`，上周缺项也明确归档不足。

已存在任何非 `failed/cancelled` 行（包括 queued、delivered、archived、expired、missed_window）返回 409：`{"error":"schedule_slot_already_used","schedule_slot":"morning_outlook","local_date":"2026-12-07","record_id":null,"delivery_state":"queued"}`。合并冲突返回第一个冲突槽（晨间优先），不得部分入队。failed/cancelled 可由本接口在原行中重开，替换 event_id、重置时间/HTTP/记录关联、重新审计；它们若已有非 null record_id 则同样 409，不得重开已归档内容。普通循环不重开它们。失效旧 event_id 的迟到写回必须 409，不能错误挂到新试运行。

### 错误码

沿用固定 `error` 字符串；仅本节列出的详情键可增加，不暴露健康值、URL 秘密或他人成员存在性。

| HTTP | error | 额外键 / UI 处理 |
| --- | --- | --- |
| 400 | `invalid_request` | 无；JSON 语法、未知/重复键、非布尔/非字符串等类型错误、非法 slot/UUID 等通用协议错误。时刻字段的字符串格式/顺序错误使用下一行。 |
| 400 | `schedule_invalid_time_window` | `field` 为不合法的 `*_local` 字段；字符串不满足严格 `HH:MM`、`!(start < end < late_cutoff)` 或 `quiet_start == quiet_end`，关系错误字段见 5.2；保留表单。 |
| 400 | `schedule_no_slots_enabled` | 无；启用至少一个槽位。 |
| 400 | `schedule_webhook_required` | 无；选择目标。 |
| 400 | `schedule_webhook_unavailable` | 无；未知、跨成员、停用或未签名目标统一处理。 |
| 400 | `schedule_webhook_events_missing` | `missing_event_types`；打开 Webhook 编辑。 |
| 401 / 403 | `unauthorized` / `forbidden` | 沿用本地认证与 Host/Origin 失败，不显示为“无数据”。 |
| 404 | `not_found` | 成员未知或 deleting；清除该成员界面。 |
| 409 | `schedule_slot_already_used` | 见 5.4；刷新 runs，存在 record_id 时可导航归档。 |
| 409 | `schedule_disabled` / `schedule_slot_disabled` / `schedule_not_monday` / `schedule_quiet_hours` / `schedule_window_expired` | 无；拒绝真实试运行，预览仍可读。 |
| 409 | `schedule_trigger_mismatch` | 归档 UUID 未找到/旧 ID、跨成员、目标键/日期不匹配；无额外键。 |
| 429 | `busy` / `rate_limited` | 沿用共享桌面并发/频率限制，保留表单，稍后再试。 |
| 503 | `paused_key` | SQLCipher 密钥暂停；沿用桌面客户端密钥暂停识别，保留表单供恢复。 |
| 503 | `local_storage_unavailable` | 存储故障、查询超时或运行时不可用；保留表单供恢复，不冒充密钥暂停。 |

## 6. run 状态与 UI 状态机

```text
无 run → queued（固定收敛/等待兜底/已冻结待投递）
queued → delivered（Webhook 2xx 且非 ignored）→ archived（匹配的业务归档）
queued → failed（Hermes 200/status=ignored，reason=receiver_ignored，不自动重试）
queued → archived（Agent 回写早于 HTTP 完成记账）
queued → failed / expired / cancelled
无 run 或未冻结候选 → missed_window（cutoff 时仍无可发内容）
failed/cancelled → queued（仅显式试运行，换 event_id，且无 record_id）
```

`delivered` 以后不会因配置停用或跨 cutoff 改成 expired；已接收任务可以稍后完成归档。网络回调不得将 `archived` 回退到 delivered/failed/cancelled。HTTP 错误/在途取消但接收方实际已处理时，可凭仍匹配的旧 event_id 完成 `failed/expired/cancelled → archived`；如果已被显式重开换 ID 则拒绝。`missed_window` 从未发送，禁止关联归档。

`reason` 只用本文枚举：业务原因见 §3，手动 `manual_test`，失败 `delivery_failed` 或接收端忽略 `receiver_ignored`，过期 `window_expired`，错窗 `missed_window`，取消 `schedule_disabled/slot_disabled/quiet_hours/webhook_unavailable/webhook_changed/configuration_changed/member_unavailable`。成功 delivered/archived 保留原业务原因；HTTP 回调可更新 `http_status/updated_at`，网络失败 http_status=null。`receiver_ignored` 保留 HTTP 200 且不自动重试，修复订阅后可按 5.4 在截止前、非静默时显式试运行；状态而非 reason 决定是否完成。

UI 的请求态 `loading/loaded/saving/running/error` 为本地视图状态，不入数据库。切成员取消旧请求/忽略旧结果；表单有改动时 preview/run 只作用已保存配置，先保存再执行。关闭总开关仍保留子开关、时间与目标；保存失败保留输入与旧服务端状态，不显示已启用。没有兼容 Webhook 时显示配置入口及缺事件。预览是元数据诊断，无“已发送”成功提示。

| delivery_state | UI 文案与可操作性 |
| --- | --- |
| queued | 等待收敛或等待投递；不得重复试运行。 |
| delivered | 接收端已受理（HTTP 2xx），等待归档；已排除 ignored，不宣称用户已收到。 |
| archived | 已归档；record_id 导航对应记录。双槽位分别显示各自归档状态。 |
| failed | 投递失败；receiver_ignored 提示修复 Hermes 订阅。截止前且非静默时允许显式重试（受 5.4 限制）。 |
| expired | 已过发送截止；今日名额保留，不补发。 |
| missed_window | 窗口内未满足条件或运行时未在线；今日不补发。 |
| cancelled | 已取消，展示固定 reason；配置修复后可显式试运行。 |

本契约没有渠道送达回执、模型执行成功状态或自动超时再催促。两个槽位中一个 archived 不能将整条周一合并任务显示为全部完成；Hermes 恢复时只补未归档部分，不发第二条消息。

## 7. 归档关联与 Agent 执行

`POST /agent/v1/records` / `write_member_record` 的原对象不新增顶层字段；在已有 `payload_json` 对象中可选携带 `trigger_event_id`。不带字段的既有写入 100% 沿用原逻辑。带字段则必须为有效 UUID，格式错误 400 `invalid_request`；在同一 SQLCipher 事务内按 Token 绑定成员 + event_id + 对应槽位/日期/键核对，然后原子 upsert 记录、更新匹配 run 为 archived、写该行 record_id 与审计。

| run 槽位 | 必须匹配的归档 |
| --- | --- |
| morning_outlook | `record_type=daily_brief,record_key=morning_outlook,local_date=run.local_date`（提醒也使用此键）。 |
| evening_review | `daily_brief,evening_review,run.local_date`。 |
| weekly_review | `monitoring_record,weekly_review_YYYY_Www,run.local_date`，YYYY/Www 从该周一前一天的 ISO 周推导。 |

合并事件共享 ID，但每次写回只更新与本次 record_type/key/date 匹配的一行，不将另一行误标 archived。已有相同关联的幂等写回返回原记录，不变 ID/时间；同 ID 不同成员、错日期/键、已重开旧 ID、missed 行一律 409 `schedule_trigger_mismatch`，整体回滚。所有允许写入仍受 `records:write` 与 can_write_records 限制。关联不授予新读写权限，不触发新 Webhook。

Hermes：验签/时效/成员一致性 → 持久 event_id 去重 → profile → freshness → 按任务主查询 → memory（有 scope 且按需）→ list-records 确认恢复范围 → write-record（payload 带 trigger_event_id）→ 仅向已授权个人渠道触达一次。晨昏主查询为 brief-context(D)，明细按需补充；周一合并、独立与手动周复盘优先一次 `get_weekly_review_context` / `weekly-review-context [--week-id YYYY-Www]`（`GET /agent/v1/weekly-review-context`，`read:l1`），按需再读 `get_member_memory`，禁止用 8–10 次零散串行调用拼周报。合并任务另取当天晨间上下文。工具以已发现且已授权的 OpenHealth 集合为准，不固定总数；L3 samples 与记忆/日志写操作只能按既有授权与需求调用。正常周一一次生成两段并写两条记录，缺一条可只补归档；采用接收侧持久执行/触达幂等，不能仅依赖 1 小时内存缓存或 DB upsert 防双发。不承诺跨消息渠道 exactly-once；不确定是否已触达时保留待核对，不盲目再次推送。

消费定时 `weekly_review_due`（含 batch、`manual_test` 产生的事件）或跨周补投/恢复时，`D` 固定为已验签事件唯一的 `affected_dates` 日期，必须显式传入 `D - 1` 所属 ISO 周的 `week_id`，与 `weekly_review_YYYY_Www` 归档键保持同一锚点：`D=2026-12-07` 传 `week_id=2026-W49`，`D=2027-01-04` 传 `week_id=2026-W53`。延迟到新一周也沿用原事件日和周，不得省略参数改查处理日上周。仅无定时事件锚点的日常手动复盘可省略 `week_id`，默认仓库时区处理日的上个完整周；指定历史周或进行中周仍须显式传参。

Hide Scores、缺项/自然零值、memory 422 降级与长期记忆人工确认见 [Skill](/packages/openhealth-agent-skill/SKILL.md)。调度及 `manual_test` 从不授权自动记住推断、解决 proposed 提议、写 HealthKit、诊断或通知第三方。

## 8. 必要验证范围

用合成数据和可控时钟验证：默认关闭与同成员签名目标/事件校验；四端点精确类型/默认值/共享错误；严格非空迟到窗及轮询跨 end 兜底；120 秒固定收敛、sleep/HRV 顺序、部分/全缺两策略、自然零值；end/cutoff/静默精确边界与夏令时；仅历史回补或单独墓碑不提前触发今日晚间、原样重传不突破每日名额；并发 cycle/run 唯一名额；重启后收敛/冻结幂等；周一单 batch、跨年 ISO 周、晨关周开与双归档；有界读取 4096 字节、Hermes 200 ignored 失败不重试且可显式重开、其余 2xx 与 archived 分离；429/5xx 刷新 Standard timestamp、过期不重试；停用/删除/换密钥/在途竞态；手动不绕过名额；旧归档无 trigger 字段兼容及错关联事务回滚；新旧两签名与 Hermes generic 原生验签及 openhealth-personal-agent 实际注入；七字段隐私与 UI 切成员旧响应隔离。

门控的实际风险与代价：启用/成员/签名/事件校验发生于低频本机保存及发送前，防跨成员或无效目标投递；失败只拒绝配置/该次任务，不阻断健康入库。日期/名额/截止/静默检查每分钟轻量运行及发送前复检，防历史补发、重复或深夜骚扰；失败降级为缺项、静默或取消，不阻断 A1/A2。归档关联仅在显式携带 UUID 的写入事务执行，防误记其他成员/槽位完成；旧写入不受影响。不给基线覆盖、固定工具数量或全量同步另加硬门槛。
