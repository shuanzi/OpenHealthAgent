# OpenHealth Personal Agent 接入

此包将单成员 Token 接到 OpenHealthAgent 家庭仓库。CLI、MCP HTTP 和 MCP stdio 共用 `/agent/v1` 的授权与审计。安装 Python 3.9 或更新版本，把本目录的 `bin` 加入 `PATH`，也可使用 [openhealth-cli](bin/openhealth-cli) 的绝对路径。CLI 仅使用 Python 标准库。`openhealth-cli` 已在 PR #61 修复 Python 3.14 `BooleanOptionalAction` 参数构造兼容；不据此推定服务端全栈兼容。

## 连接与凭据

在机主工作台为目标成员签发 Agent Token，按需开放指标及作用域。将凭据安全注入 `OPENHEALTH_AGENT_TOKEN`，或把单行原始 Token 保存为当前用户拥有的普通文件，权限设为 `0600`，通过 `--token-file` 指定。CLI 优先使用指定的文件。避免将凭据放入命令行参数、版本库、日志和模型提示词。

`OPENHEALTH_ORIGIN` 默认为 `http://127.0.0.1:18789`。使用独立端口、容器地址或受控 HTTPS 入口时，设为实际可访问的 Agent origin。CLI 仅对 `127.0.0.1`、`::1` 和 `localhost` 接受 HTTP，其他主机须使用 HTTPS。Host 与浏览器 Origin 由机主在服务端显式配置。

```bash
openhealth-cli --token-file ~/.config/openhealth/agent.token profile
export OPENHEALTH_ORIGIN=http://127.0.0.1:18789
openhealth-cli freshness
```

为 P0/P1 选择三组独立权限。Token 绑定成员，`profile` 可核对生效作用域。

| Scope | 默认与用途 |
| --- | --- |
| `memory:read` | 默认随 L1 授予，读取本成员长期画像和活跃上下文。 |
| `memory:write` | 由机主独立开启，允许增量写入、单条归档、整理和受控处理提议。 |
| `records:write` | 沿用 `can_write_records` 开关，允许归档与 P1 对话微日志。 |

旧 Token 若缺少所需记忆 scope，由机主按既有签发流程调整凭据。P0/P1 工具需客户端和服务端都支持相应能力。以部署端提供的 `profile`、工具发现和 CLI `--help` 核对。

## 命令

| 命令 | 示例 |
| --- | --- |
| `profile` | `openhealth-cli profile` |
| `freshness` | `openhealth-cli freshness` |
| `brief-context` | `openhealth-cli brief-context --date 2026-11-13` |
| `weekly-review-context` | `openhealth-cli weekly-review-context [--week-id YYYY-Www]` |
| `trends` | `openhealth-cli trends steps --from 2026-11-01 --to 2026-11-30 --grain week` |
| `sleep` | `openhealth-cli sleep --date 2026-11-13` |
| `workouts` | `openhealth-cli workouts --workout-type walking --limit 10` |
| `samples` | `openhealth-cli samples steps --start 2026-11-13T00:00:00Z --end 2026-11-14T00:00:00Z` |
| `write-record` | `openhealth-cli write-record --file record.json` 或从 stdin 读一份 JSON |
| `list-records` | `openhealth-cli list-records --record-type daily_brief --limit 10` |

`workouts` 与 `list-records` 支持 `--from`、`--to` 和 `--cursor`。从上一次结果原样复制 `next_cursor` 或 `prev_cursor`，并沿用同一凭据和筛选。命令正常输出为 JSON，错误信息写入 stderr 并返回非零退出码。

`weekly-review-context` 对应 `GET /agent/v1/weekly-review-context` / MCP `get_weekly_review_context`，Scope 为 `read:l1`，可选 `week_id` 为真实 ISO 周（`YYYY-Www`）。默认按仓库时区今日取上个完整周，与最新入库日无关；显式查询进行中周返回 `is_partial`、`elapsed_days` 和截至日期，未来日不计缺测，未来周拒绝。以 MCP 工具发现、CLI `--help` 与 profile 核对已发现且已授权的工具集合，不固定总数。

### P0/P1 增量命令与 MCP 工具

下表的 CLI 为 `openhealth-cli` 子命令。已有 `brief-context`、`sleep` 与 `workouts` 在相应阶段扩展原响应。工具的请求字段、作用域和结果定义见[契约](/contracts/insights_longevity_and_memory_v1.md)。

| 阶段 | CLI | MCP 工具 | 输入与用途 |
| --- | --- | --- | --- |
| P0 | `longevity` | `get_longevity_summary` | 读取长寿维度、30 天速度和改进杠杆。 |
| P0 | `memory get` | `get_member_memory` | 读取实时记忆及复合 `etag`，默认过滤过期活跃条目。 |
| P0 | `memory upsert` | `upsert_memory_entry` | 指定 `doc_type`、`section` 与 `fact`，更新时带 `entry_id`，必带 `expected_etag`。 |
| P0 | `memory archive` | `archive_memory_entry` | 指定 `entry_id` 和 `expected_etag`，可附归档原因。 |
| P0 | `memory compact` | `compact_member_memory` | 归档已过期活跃条目，可带 `expected_etag`。 |
| P0 | `memory resolve-proposal` | `resolve_memory_proposal` | 经用户明确同意后提供 `entry_id`、`action`（`accept` 或 `dismiss`）与 `expected_etag`。 |
| P1 | `experiments` | `list_experiments` | 读取实验定义及分组计数。 |
| P1 | `log-behavior` | `log_behavior` | 以明确的成员本地 `local_date`、`tag_key`、布尔 `occurred` 幂等写入 `agent_chat` 日志。 |
| P1 | `experiment-impacts` | `get_experiment_impacts` | 读取服务端统计或尚未达到的 `5/5` 进度。 |

记忆写入一次处理一项。收到冲突时重新读取并按最新内容合并，保留机主自由文本。[Markdown 格式与治理规则](/docs/markdown_memory_spec_v1.md)

## MCP 配置

支持 Streamable HTTP 的客户端使用 `POST <OPENHEALTH_ORIGIN>/agent/v1/mcp`，同时由客户端的安全配置注入 HTTP `Authorization` Bearer 请求头。以下是 stdio 客户端常见的配置结构，字段名按客户端调整。

```json
{
  "mcpServers": {
    "openhealth": {
      "command": "openhealth-cli",
      "args": ["mcp", "--stdio", "--token-file", "/path/to/private/agent.token"],
      "env": {"OPENHEALTH_ORIGIN": "http://127.0.0.1:18789"}
    }
  }
}
```

也可省略 `--token-file`，让子进程从受控环境继承 `OPENHEALTH_AGENT_TOKEN`。stdio 在本地完成握手与发现，通过同源业务端点调用工具。stdout 仅承载 JSON-RPC 消息。

## 归档与输出边界

查询结果的 `positive` 表示有非零观测，`natural_zero` 表示实测零，`missing` 表示缺项且 `value=null`。简报和趋势将缺项留空，基线仅统计已观测日，真实零值参与统计。

归档字段详见[家庭仓库契约](/contracts/family_warehouse_and_agent_v1.md#业务写回)。P0 晨间和晚间均用 `daily_brief`，`record_key` 分别为 `morning_outlook` 和 `evening_review`。弹性周复盘用 `monitoring_record` / `weekly_review_YYYY_Www`（ISO 周年与两位周号）。旧日简报继续可用 `default`，其他监测主题沿用稳定键。同一键以相同规范内容重试会保留原 ID 和时间。正文上限 16384 UTF-8 字节，`payload_json` 对象按 JCS 编码后上限 32768 字节。

定时任务在 `payload_json` 内增加 `trigger_event_id`，不新增顶层字段。周一单 batch 的两条记录使用同一事件 ID、同一本周一日期，周复盘键取上周 ISO 周。服务端分别关联对应 run，不把 Webhook 2xx 当作归档完成。[完整日期、状态与四接口定义](/contracts/agent_daily_schedule_v1.md)

消费定时 `weekly_review_due`（含 batch、试运行产生的事件）或跨周补投/恢复时，必须以已验签事件唯一 `affected_dates` 中的事件日 `D` 为锚点，显式传入 `D - 1` 对应 ISO 周的 `week_id`：`D=2026-12-07` 使用 `openhealth-cli weekly-review-context --week-id 2026-W49`，`D=2027-01-04` 使用 `--week-id 2026-W53`；MCP 同样显式传 `week_id`。即使处理已跨周，查询周与 `weekly_review_YYYY_Www` 归档键、原事件日期也必须一致，不可改用处理日上周。仅无定时事件锚点的日常手动复盘可省略 `week_id`，默认仓库时区处理日的上个完整 ISO 周；指定历史周或进行中周仍需显式传参。

### 周复盘完整档与双模输出

周一合并、独立或手动周复盘优先一次调用 `get_weekly_review_context`，按需再用有 `memory:read` 授权的 `get_member_memory`；禁止为拼周报连续发起 8–10 次零散查询。聚合一次返回本周/上周/前4周、12 周序列、慢漂移、坚持事实、长寿与活跃实验。活动指标按有效日日均计算，区别于 `get_metric_trend(grain="week")` 的周累计。缺测不计零，实测零有效；睡眠仅真实睡眠段形成有效夜，前4周基线包含上周并按有效日/夜加权，至少 7 个有效日/夜才就绪。L1 可读训练次数与累计时长；`by_type` 与恢复记录的 `resumed_date` 需 `read:l2`。

Mac 归档详版遵循 [Skill 完整规范](SKILL.md#周复盘完整档与双模输出)，结构如下：

1. 元数据头写报告 ISO 周、日期区间、时区与数据来源；仅在部分/全部缺测时以“数据缺失不意味着运动中断或健康退步”开场，不责备、不催补。
2. **一、本周健康小结**：`指标 | 本周 | 上周 | 前4周基线` 对比表，每格显式标有效天/夜数，如 `6,712（7天）`、`6小时39分（6夜）`。表下附：“缺测日不计为零；睡眠重叠区间按并集合并，活动与训练沿用本机入库记录口径；前4周基线（W-4 至 W-1）包含上周，按有效日/夜加权平均。”
3. **二、近12周长期趋势**：中性引用 `slow_drift`、`steps_consistency_12w` 和睡眠改善空间；步数阈值明确来自用户目标或 6000 参考值，未知周不计未达标、不进入达标率分母。
4. **三、值得肯定的坚持**：用 `training_persistence` 的本周/近4周正式训练次数、累计时长与 12 周活跃周数正向强化。仅当 `resumption_observation.observed == true` 才肯定“训练记录间隔 N 天后重新恢复记录”（N 为 `gap_days`）；不推断无记录期间没运动，不虚构周配额或责怪断练。
5. **四、接下来一周的 1–2 条建议**：仅给 1–2 条低负担、可执行建议。仅在有 `memory:read`、用户明确自述持续困扰并与客观趋势叠加时，区分主观自述与客观观测，温和建议考虑预约对应专科门诊（如睡眠医学门诊）评估；不猜测疾病、不诊断、不提供治疗/用药建议。Webhook 自动会话严禁联网搜索或附外部网站图标/链接。
6. **数据限制**脚注写实际覆盖及“可穿戴设备记录的生活方式趋势 ≠ 完整医学评估”，末尾以“本周关键词：...”收束。

完整详版严格控制在 `16384` UTF-8 字节内；不把完整上下文、12 周原始响应或记忆正文塞进 `payload_json` 绕过预算。微信/窄屏推送与详版共用事实和 1–2 条建议，采用“核心结论 + 值得肯定的坚持 + 1–2 条低负担建议 + 一句话本周关键词”短卡片，不在聊天气泡输出宽 Markdown 表格，不另加任务；详表与 12 周趋势图引导回 Mac `⌘7` 查看。

`hide_scores_mode` 开启时保留本周/上周客观观测和覆盖，隐藏前4周基线数值、`adherence_ratio`、慢漂移差值/中位数/方法统计，只作定性观察；不从 `met_weeks/eligible_weeks`、周均或历史事实反算百分比与差值。历史归档标题/正文占位及空载荷规则保持不变。

仅用于个人健康记录与自我管理。输出可描述事实、趋势和缺项，医疗诊断、用药建议、治疗方案与紧急判断超出范围。使用最少的已授权数据，未经授权时将健康结果留在本机。

## mac-host 上的 Hermes 原生 Webhook 接入

本节是 ADR 0011 的实施指南。`main` 自 PR #60（`35d6164`）及 PR #62（`47ca7fa`）起已合入调度接口、Standard Webhooks 双签名与 `weekly-review-context`。部署前须核对 `mac-host` 实际运行版本已升级至包含 PR #60+（周复盘完整档还需 PR #62）的构建；代码合入、订阅成功、监听端口存在、开关打开或 HTTP 2xx 都不能替代归档/真实个人渠道触达验收。此处是操作指南，现场结果见 [STATUS](../../docs/STATUS.md)。

### 本机监听与 Skill

在 `mac-host` 上 Hermes 实际使用的 profile 配置（通常 `~/.hermes/config.yaml`）中合并以下片段，保留其他平台配置。显式绑定 IPv4 回环，不能依赖默认监听地址：

```yaml
platforms:
  webhook:
    enabled: true
    extra:
      host: "127.0.0.1"
      port: 8644
```

将本包 [SKILL.md](SKILL.md) 及所需包资源安装到该 profile 的 `skills/openhealth-personal-agent/`，订阅统一传 `--skills openhealth-personal-agent`。Hermes 按 front matter 的 `name: openhealth-personal-agent` 注册 slash key，不能凭目录名假设已加载；部署验收必须核对 `/openhealth-personal-agent` 实际可发现且本次 Webhook 提示确实注入了该 Skill。按前文配置同成员 MCP/CLI 凭据，至少保留所需 L1、L2、records 读写；记忆读写按独立 scope，不为定时任务强开 memory:write 或 L3。由 Hermes 管理的服务重载其配置，或在用户维护的终端运行 `hermes gateway run`；已有 gateway 不再重复启动第二份。

原生监听位置与 `generic` 对 Standard Webhooks 的支持已按 [Hermes adapter 源码](https://github.com/NousResearch/hermes-agent/blob/main/gateway/platforms/webhook.py)核对。行号随版本移动，旧调研的 `webhook.py:174-201` 不是固定 API。部署时先读该安装的 `hermes webhook subscribe --help`，确认具备相同能力。

### Hermes 定时归档的事件绑定

为定时任务使用单独的 `openhealth-daily` 路由，按下文启用 Standard Webhooks 验签。使用本包的新版 CLI、Skill 与 [openhealth-trigger 插件](hermes/openhealth-trigger/__init__.py)。把 `hermes/openhealth-trigger/` 目录（含 [plugin.yaml](hermes/openhealth-trigger/plugin.yaml)）放入相应 Hermes profile 的 `plugins/`，在现有 `plugins.enabled` 列表中追加 `openhealth-trigger`，保留其他插件。MCP 服务名使用 `openhealth`。重载该 profile 的网关，并在隔离环境确认插件与 MCP 一起生效。其他路由和普通对话沿用原有逻辑。

- Hermes 在本次投递的 `webhook:v2:` 会话标识中编码 profile、路由和已验签的 `webhook-id`。OpenHealth 发出的这个头与正文的 `event_id` 一致。插件只从当前任务的 `bound_session_env` 读取，不从进程环境、对话文本或最近一条任务推断。需使用支持这些接口及 `pre_tool_call` 参数替换的同进程 Hermes 版本。
- 在该路由的 `mcp__openhealth__write_member_record` 调用中，`@webhook` 是插件在本地解析的占位符。插件会填入原 ID，即使模型漏填或抄错也使用本次投递值。周一合并时两个调用绑定同一 ID。服务端仍按 Token、日期、槽位和键核对。不要在该路由混入与定时归档无关的任务。
- 占位符未被解析时，stdio MCP 在发出请求前返回 `schedule_trigger_unbound`。若服务端拒绝关联，CLI 与 stdio MCP 只保留已知的 `schedule_trigger_mismatch` 错误码，其他未知冲突仍为 `conflict`。这些情况均不应删除关联或重新派发。显式恢复时从原始验签事件取值，并先核对原记录是否已存在。

### 一次性签名秘密与原生订阅

在 OpenHealthMac 的目标成员管理中创建/轮换一个已启用、HMAC 签名开启的 Webhook，记录一次性 `standard_webhook_secret="whsec_" + standard_base64(K)`。它与原 `secret_hmac_b64` / 新别名 `signing_secret` 是同一 32 字节密钥的不同编码，不重新生成 Hermes 自己的随机秘密，不把 base64url 文本直接拼到 whsec_ 后。

以下均为占位符，不包含真实密钥或渠道；在受控本机配置会话中替换。`--deliver` 选择已经授权、已经配置的个人平台，`--deliver-chat-id` 独立指定该平台的个人目标 ID，不能传群聊/第三方。先做仅归档验收可用 `--deliver log` 并省略 chat ID，但不能将它报告为用户触达成功。

```bash
hermes webhook subscribe openhealth-daily \
  --signature generic \
  --secret "whsec_<一次性响应中的标准Base64密钥>" \
  --skills openhealth-personal-agent \
  --events morning_outlook_due,evening_review_due,weekly_review_due,morning_sync_reminder_due,evening_sync_reminder_due,batch \
  --prompt '按 openhealth-personal-agent Skill 验签后任务规范消费此元数据，回查、分别归档并只触达一次：{__raw__}' \
  --deliver <已授权平台> \
  --deliver-chat-id <个人目标ID>
```

不要将真实命令和秘密复制到仓库、报告、模型提示词或日志；一次性管理响应与订阅存储均按凭据管理。订阅命令的事件用逗号分隔，`--deliver` 是平台名，目标 ID 单独传；依据 [Hermes webhook CLI](https://github.com/NousResearch/hermes-agent/blob/main/hermes_cli/webhook.py)。订阅更新会替换路由配置，修改时完整保留 secret、skills、events、prompt 和目标。

Hermes 先按外层 `event_type` 过滤，故必须订阅 `batch`；Skill 再按 `event_types` 展开两项业务。OpenHealthMac 自身的 Webhook 原子事件勾选五项 due（或所启用槽位所需子集），**不勾选 batch**，它不是 OHA 原子事件。启用自动绑定时，请将原入库通知放在其他路由。未使用自动绑定的混合路由仍需显式加入原三项事件，并遵守 Skill 的每日去重，不让它们另外生成同日简报。

### OpenHealthMac 出站白名单与调度配置

在 **Mac owner 运行时实际 `--config` 指向的配置文件**中合并精确 origin（本机 Hermes 和 owner 同在 mac-host；不是在另一台 Mac 上配置 127.0.0.1）：

```json
{
  "webhook_allowed_origins": ["http://127.0.0.1:8644"]
}
```

这是局部配置片段，不能用它覆盖整个 owner 配置，也不应丢掉已有显式允许项。按既有运行手册受控重载 owner 后，在 OpenHealthMac Webhook 管理中设置目标 `http://127.0.0.1:8644/webhooks/openhealth-daily`；使用其他 Hermes profile 路由时，以订阅返回的真实 URL 为准。origin 只含 scheme/host/port，不含路径、尾斜杠、通配符或用户名密码。`localhost`/`::1` 是不同 origin，不随此项自动放行。`agent_allowed_hosts/agent_allowed_origin` 控制入站 Agent API，不可代替这里的出站允许项。

回环 HTTP 只因精确允许而可用；不关闭 HMAC、不用 `INSECURE_NO_AUTH`、不放宽 TLS/重定向/DNS/元数据地址/自身入口防护。8644 必须不同于 owner 桌面/Agent 端口，Hermes 不需要公网暴露。Mac 不保存 Hermes 渠道密钥，Webhook 正文始终只有七个元数据字段。跨机器 Agent 另走受控 HTTPS 和授权边界，不照抄回环例子。

在成员“Agent 协作”配置选定同成员签名 Webhook，缺事件先打开 Webhook 编辑补齐，再启用调度；不静默扩订阅。先停用相同成员/槽位的 Hermes cron。默认总开关关闭，晨间 `07:00–10:30` 最迟 `11:00`，晚间 `21:30–22:00` 最迟 `22:15`，静默 `22:30–07:00`。周一默认随晨间单 batch；晨间关闭则周一 `09:00–11:00` 独立周复盘。无今日数据默认 silent，可选提醒一次共用槽位名额。

### 验收与恢复

先用只读 preview 核对时区、槽位、静默/名额和布尔 readiness；预览不落库、不触达。明确的“试运行”会真实投递并占今日名额，不能反复换 record_key 绕过 409。核对同 event_id 的原 OHA 与 Standard 签名均有效、Hermes 受理且持久去重、`openhealth-personal-agent` 规范实际注入，再读回对应归档的 `payload_json.trigger_event_id` 与 run.record_id。

周一应只收到一条 batch、形成 morning_outlook 和 weekly_review 两份归档、只发一条合并个人消息；独立周一只写周复盘。恢复只补缺失归档，重复事件不重复触达。Hide Scores 开启时整段内容保持定性；缺项/自然零值遵守三态；memory 422 仅降级记忆，不读取受损原文；定时触发不授权将 proposed 自动确认。具体调用顺序及记忆审批红线见 [Skill](SKILL.md#晨昏简报与周复盘)。

Hermes 对路由过滤返回 `HTTP 200 {"status":"ignored",...}`（例如漏订阅 batch），真正受理通常为 `202 {"status":"accepted",...}`，重复 ID 可为 `200 {"status":"duplicate",...}`。Dispatcher 对 2xx 有界读取最多 4096 字节响应体；完整可解析 JSON 对象的 `status=ignored` 必须记 `failed/http_status=200/reason=receiver_ignored`，不自动重试，也不能显示为已受理。修复 Hermes 订阅后，可在截止前、非静默时经显式试运行按 failed 重开同槽位。其余 2xx 按契约记 delivered，UI 文案为“接收端已受理（HTTP 2xx），等待归档”；run 为 archived 才能记“已归档”，渠道没有回执时不声称已送达。

签名不兼容时先核对运行版本是否包含 PR #60 双签名与调度实现（周复盘上下文需 PR #62）、whsec_ 编码与机器时钟，不退回无验签。过 cutoff、进入静默或停用后不再重试骚扰；换密钥/目标需同步 Hermes 路由并重新做原生验签验收。

### 本人运动后复盘

独立订阅 `openhealth-workout`，只接收 `workout_ingested`。仅在本人明确要求后启用。微信接收人沿用同一成员已核准的个人渠道。保留 `openhealth-daily` 的事件列表、签名和定时绑定。

1. 在 Mac 为该成员新增独立的签名 Webhook，初始停用，防抖 60 秒。Hermes 使用这条 Webhook 独有的 Standard Webhooks 秘密和 `generic` 验签。不要沿用简报密钥。
2. 将[筛选脚本](hermes/openhealth_workout.py)部署到当前用户的 Hermes `scripts` 目录，路由 `script` 为 `openhealth_workout.py`，`prompt` 使用[运动复盘指令](hermes/openhealth_workout_prompt.md)全文。脚本适用于默认 profile、标准 Skill 目录、同一成员的本机 Agent 凭据和默认回环端口。启用前用该环境验证 profile、训练查询和授权目标。
3. 首次启用时用 Hermes 的 Python 运行脚本并传入 `--initialize`，然后开启 Mac 通知。同目录私有 SQLite 文件保存首次启用时刻与按成员和训练开始时刻计算的去重摘要。更新时保留该文件。若需停用，先关闭 Mac 上这条运动通知，再停用对应 Hermes 订阅。

只处理启用后结束且入库通知到达时距结束不超过 24 小时的有效训练。同一开始时刻的训练归为一次，同批多场合成一条。历史、删除及重复事件由脚本静默筛除，Hermes 返回 `ignored` 时 Mac 可记为接收端忽略。筛选器在唤醒模型前去重，模型或渠道失败时不自动重发。排查时分别核对筛选记录、Hermes 会话、成员 `monitoring_record` 归档及微信渠道结果。开关与归档不能证明微信已送达。
