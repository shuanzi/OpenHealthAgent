# 家庭仓库与 Personal Agent 协议 v1

本契约适用 `relay-mac-family-personal`，落实 [ADR 0009](/docs/decisions/0009-family-single-db-and-personal-agent-v1.md)。以下条款扩展[本机桌面 v2](/contracts/local_desktop_read_v2.md)与[密文中转 v1](/contracts/post_p6_ciphertext_relay.md)在家庭配置下的行为。A1/A2、信封密码学与传输重试沿用中转协议。家庭手机停用 `0006` 的结果公钥、发布和拉取能力并保留同步状态，历史配置按原合同运行。另行开通的本人只读分析遵循[每日健康协议](/contracts/daily_display_v1.md)，使用独立密钥和路由。

## FM1 单仓库、桌面与运行时

### Schema v3

数据库为机主物理设备内的单个 SQLCipher 文件。成员 ID 与新生成的设备、配对代次、记录等协议 ID 一律使用规范小写 UUID。`member_id` 不可变，每库恰有一个 `role='owner'` 且 `is_primary=1` 的主成员，其他成员固定为 `role='member'`、`is_primary=0`。`slug` 为 1–32 个小写字母、数字或连字符，以字母或数字起止。显示名经首尾去空白后为 1–80 个字符。以下是新增表的列与主约束，布尔整型仅允许 0/1。时间使用 UTC RFC 3339，除非该字段在下文明确采用 Unix 秒。

```sql
CREATE TABLE family_members (
    member_id TEXT PRIMARY KEY, slug TEXT NOT NULL UNIQUE, display_name TEXT NOT NULL,
    role TEXT NOT NULL CHECK(role IN ('owner','member')),
    is_primary INTEGER NOT NULL DEFAULT 0 CHECK(is_primary IN (0,1)),
    created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
    CHECK((role = 'owner' AND is_primary = 1) OR (role = 'member' AND is_primary = 0))
);
CREATE UNIQUE INDEX family_members_primary ON family_members(is_primary) WHERE is_primary = 1;

CREATE TABLE member_devices (
    device_id TEXT PRIMARY KEY, member_id TEXT NOT NULL REFERENCES family_members(member_id),
    display_name TEXT NOT NULL, pairing_epoch TEXT NOT NULL,
    status TEXT NOT NULL CHECK(status IN ('active','revoked')),
    created_at TEXT NOT NULL, revoked_at TEXT
);

CREATE TABLE member_agent_tokens (
    token_id TEXT PRIMARY KEY, member_id TEXT NOT NULL REFERENCES family_members(member_id),
    label TEXT NOT NULL, token_sha256 TEXT NOT NULL UNIQUE, scopes_json TEXT NOT NULL,
    allow_l3_samples INTEGER NOT NULL DEFAULT 0 CHECK(allow_l3_samples IN (0,1)),
    allowed_metrics_json TEXT,
    can_write_records INTEGER NOT NULL DEFAULT 1 CHECK(can_write_records IN (0,1)),
    created_at TEXT NOT NULL, last_used_at TEXT, revoked_at TEXT
);

CREATE TABLE member_webhooks (
    webhook_id TEXT PRIMARY KEY, member_id TEXT NOT NULL REFERENCES family_members(member_id),
    label TEXT NOT NULL, target_url TEXT NOT NULL, secret_hmac_b64 TEXT,
    event_types_json TEXT NOT NULL, debounce_sec INTEGER NOT NULL DEFAULT 60,
    enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1)),
    last_triggered_at TEXT, last_status_code INTEGER, created_at TEXT NOT NULL
);
-- 实现差异：当前 family_schema.py:82 的物理 DDL 中 created_at 为可空 TEXT；
-- 服务端写入始终填充 UTC RFC 3339 时间戳，留待后续 schema 整理对齐。

CREATE TABLE member_agent_records (
    record_id TEXT PRIMARY KEY, member_id TEXT NOT NULL REFERENCES family_members(member_id),
    record_type TEXT NOT NULL, local_date TEXT NOT NULL, record_key TEXT NOT NULL DEFAULT 'default',
    title TEXT NOT NULL, summary_markdown TEXT NOT NULL, payload_json TEXT NOT NULL DEFAULT '{}',
    model_label TEXT, created_by_token_id TEXT, created_at TEXT NOT NULL, updated_at TEXT NOT NULL,
    UNIQUE(member_id, record_type, local_date, record_key)
);
```

- `health_samples`、`health_sleep_segments`、`health_workouts`、`ingest_batches`、`rm3_batches` 增加非空成员外键。`registered_devices`、`rm3_pairings` 及 `health_sources` 增加同一归属。事实的组合唯一键在原有列前增加 `member_id`，本地批次去重键为 `(member_id, device_id, batch_id)`，信封与已签回执的标识字节保持原值。来源、批次及随后的任务、回执和历史结果均经同成员批次或对应成员外键关联。
- 事实索引以成员开头，覆盖 `(member_id, metric_type, local_date)`、各事实的 `(member_id, start_time_utc, id)` 及睡眠和训练的 `(member_id, local_date)`。批次索引覆盖 `(member_id, received_at, id)` 和 `(member_id, committed_at, commit_id)`。成员设备、凭据及 Webhook 的管理读也必须带成员约束。
- `health_daily_summary`、`health_weekly_summary` 分别改为 `PRIMARY KEY (member_id, local_date)` 和 `PRIMARY KEY (member_id, week_id)`。`health_baseline` 的主键为 `(member_id, id)`，成员内另有 `UNIQUE(member_id, metric_type, window_start_date, window_end_date)`。事实匹配、替换、删除、新鲜度、基线、聚合和所有表连接使用同一成员范围。换机保留设备及来源溯源。首版事实幂等延续设备维度，按成员读取各设备的有效事实；跨设备重复采集可能影响聚合，禁止用近似时间或数值自动合并。签名设备由配对确定，不能用上传正文改归属。

### 原地迁移与可靠性

1. 在开始监听、签发查询凭据或领取 Relay 信封前，独占打开原库，检查 SQLCipher、仓库身份和版本，核对[旧事实 schema](/contracts/schema_contract_v1.sql)、[v2 差异](/contracts/schema_contract_v2.sql)和 [RM3 表](/contracts/schema_rm3_mac.sql)的适用状态。密钥不可用时暂停。无库时按 v3 初始化。
2. 同一事务创建默认主成员（`is_primary=1, role='owner', slug='owner', display_name='机主'`），逐表拷贝或补齐归属并更换主键、唯一键和索引。保留旧事实（含墓碑）、来源、批次、ID、配对公钥和密文字节、撤销、回执、历史结果、日/周汇总、基线及审计。历史账本按既有关联归入主成员，缺少关联的历史审计不得补造入库关联。旧设备取 `registered_devices`、`rm3_pairings` 和历史设备引用的并集，保留所有配对代次及撤销记录。取唯一可验证的活动代次作为当前代次。只有历史引用而无合法活动代次的设备标记 revoked，缺少历史代次时生成仅作占位的 UUID，绝不以占位代次授权。一台设备出现多个无法判定的活动代次时中止迁移。
3. 用行数、业务键及内容摘要核对原列值，用 `foreign_key_check` 验证关系并确认一个主成员，最后原子提交 schema v3 标记。任意失败回滚。早期 v3 仓库若仍按 `(member_id,id)` 标识入库批次，在独占事务中改为 `(member_id,device_id,id)` 并更新 RM3 外键，保留既有内部 ID 和关联。后续启动验证 v3，不重建成员或重复入库。旧进程不能读取已迁移仓库。不能识别的旧结构或归属冲突须显式报错。
4. 运行时按本地活动 `(device_id, pairing_epoch)`、签名公钥和仓库身份解析成员，事务中复查权限。新事实、幂等记录、受影响日/周与已有相交基线、A2 所需材料和入库审计在同一个 SQLCipher 事务内由守护进程更新。旧派生 JSON 原样迁移，因后续入库变脏时按成员重建。失败回滚且不签发 A2，提交后崩溃可用原材料恢复。Webhook 候选同事务持久化，网络投递异步执行。`MacSyntheticWorker` 不参与家庭配置的新提交或派生更新。

macOS 家庭配置默认使用本机长连接原生 Keychain Broker，每事务开始与提交前仍各取一次并核对密钥。旧 Mac profile 默认保留单次 Keychain Bridge，升级配套 helper 后可显式启用 `keychain_broker=true`。Broker 断连或失去权限时现有操作失败关闭，恢复后重新验证 owner/warehouse/credential 绑定。机主物理 Linux 主机可显式启用文件或环境变量提供器，文件须由服务用户独占访问，密钥不得进入日志、argv 或镜像。容器、VM 或独立用户中的 Agent 仅持 Token，无权读取 DB 或 Broker。公有云 VPS 仅运行零明文 Relay。

#### 从既有单人部署切换

1. 停止旧 `mac_runtime`，备份本地 SQLCipher 库及未合并 WAL，并保留原 owner 配置。
2. 执行 `python3 -m health_server.mac_admin --config <旧owner.json> upgrade-family --output <新family_owner.json>`。命令持有 `runtime_lock`，先校验原 warehouse、recipient、receipt 和 consumer 密钥及 SQLCipher 仓库身份，再复用或创建独立管理密钥。Schema v3 与管理密钥绑定在同一仓库事务内提交，原配对沿用原设备、代次、同步公钥和撤销状态，结果回程字段从活动同步绑定移除。历史结果作用域保留。新 owner 配置以 `0600` 原子发布，标准输出仅含 `status="complete"`、`warehouse_id`、`admin_key_id`、`admin_public_key` 与 recipient/receipt 公开绑定。重试沿用原管理密钥和仓库绑定。
3. 用新 owner 配置执行 `desktop-admin-token issue --output <desktop-admin.json>`。
4. 把 `OHA_RELAY_CONFIG` 切换为 `relay-family-personal`，使用步骤 2 的 `admin_key_id`、`admin_public_key` 和仓库公开绑定，保留原 `warehouse_id`、`volume_id`、原 consumer、旧手机 upload 凭据及归一化的设备配对。重启 Relay，或在停机的原卷上执行 `python3 -m health_server.relay_admin --personal --root <原queue_dir> upgrade-family`。Relay 仅在原卷和仓库身份匹配时接受 v1 基础队列或 v3 单人结果队列，在单个 `BEGIN IMMEDIATE` 事务内创建管理表及绑定、归一化配对、升级版本并写脱敏审计。所有密文、租约、A2、凭据、nonce 和旧审计保留。旧 `results` 表可留在原卷，家庭 API 停用结果路由。
5. 启动新版 `mac_runtime`，按原信封 ID 领取旧手机已 A1 的批次，向 Relay 提交原配对可验证的 A2。旧手机收到全部有效 A2 后，在 **HealthBridge → 设置 → 断开同步**，保留 HealthKit 的读取位置与首次采集截止时间，勿清除旧配对或删除本机数据。机主在 Mac 撤销既有设备并选择 **重新配对**，为同一成员和 `device_id` 创建家庭新代次。手机直接扫码或粘贴邀请码，核对六位短码，在 Mac 确认后激活，继续增量同步。
6. 升级事务在提交前遇异常自动回滚。两端均未提交时可恢复旧配置与进程。一端提交后，该端继续使用新版。若另一端未完成，修复后重试。完整命令见[运行手册](/docs/deployment/family_warehouse_and_agent_runbook.md)。

### 桌面查询与本机管控

`GET /local/v2/*` 保留 [桌面 v2 契约](/contracts/local_desktop_read_v2.md)的 `desktop_read` 认证、短时只读快照和原响应结构。既有数据路由及新记录列举接受单一可选 `member_id`，省略使用主成员。格式错误或重复为 400，有效格式但未知为 404。数据、计数、可用日期、错误定位及分页皆仅限选中成员，成员筛选进入游标绑定。家庭配置的结果发布计数仅统计该成员的历史已发布记录，家庭新批次的 `result_published=false`。进程内派生已提交的家庭批次作为 `job_state="done"` 投影，历史行保留原状态。

`GET /local/v2/status` 同样接收单一可选 `member_id`。`has_ingested_data` 与 `last_ingested_at` 取所选成员的入库账本，省略时取主成员。密钥暂停时仍校验可选 UUID 格式。已缓存认证的客户端提供有效 UUID 或省略该参数，均可收到 `paused_key` 诊断，成员存在性留待密钥恢复后校验。`runtime_reachable`、`processor_status`、`database_ready`、`signing_profiles`、`cloud_model_enabled` 均为服务状态。

| 新增 GET | 响应 |
| --- | --- |
| `/local/v2/members` | `{items:[{member_id,slug,display_name,role,is_primary,device_count,last_ingested_at,agent_token_count,webhook_status,deleting}]}`，主成员优先，其余按 slug 升序。设备与 Token 仅计当前活跃项，未入库为 null，Webhook 状态为 `disabled`、`enabled` 或 `delivery_failed`。`deleting` 缺省视为 false。待远端清理的成员保留在目录中，`deleting=true`，计数归零、入库时间为 null、Webhook 显示停用。业务切换器隐藏该成员，详情和数据查询返回 404。管理台保留该成员，并可用目录中的 slug 重试删除。 |
| `/local/v2/members/{member_id}` | 返回成员目录单项并附 `devices`、`agent_tokens`、`webhooks`。成员 ID 取路径，不接受 query 参数。 |
| `/local/v2/records` | 共享记录分页，接收 `member_id,record_type,record_key,record_key_prefix,from,to,cursor,limit`，默认 limit 30、最多 100。可选 `record_key` 精确匹配、`record_key_prefix` 字面前缀匹配；可组合并取 AND，前缀不解释 `_` 等字符为通配符。两者字符范围均与写入同源：1–64 个 ASCII 字母、数字、下划线、点或连字符（`[A-Za-z0-9_.-]{1,64}`）。游标绑定这两个筛选参数及其省略状态；均省略时兼容原分页行为。 |
| `/local/v2/audit/events` | 增加可选 `member_id`，与游标绑定。指定成员时只返回该成员明确关联的事件。省略时返回主成员及未关联成员的事件。返回既有固定中文摘要，新增家庭管理、Agent 调用和 Webhook 投递动作，`actor` 可为 `mac-owner` 或 `agent-token`。 |

成员详情中的资源按同一成员查询。设备含 `device_id,display_name,pairing_epoch,status,pending_action,created_at,revoked_at`，包含现有撤销设备。设备 `status` 取本地设备及当前配对代次的持久对账状态。

| `status` | 含义 | `pending_action` |
| --- | --- | --- |
| `active` | 两端激活已完成 | `null` |
| `pending_enroll` | 激活待对账 | `"enroll"` |
| `pending_revoke` | 本地已停用，撤销待对账 | `"revoke"` |
| `sync_failed` | 最新未收敛操作已失败 | `"enroll"` 或 `"revoke"` |
| `revoked` | 两端撤销已落实，无未决操作 | `null` |

凭据仅列活跃项，含 `token_id,label,scopes,allow_l3_samples,allowed_metrics,can_write_records,created_at,last_used_at`。Webhook 含 `webhook_id,label,target_url,event_types,debounce_sec,enabled,signed,last_triggered_at,last_status_code,created_at`，其中 `signed` 为布尔值。响应禁止返回 Token、Token 摘要、签名秘密及审计的原始 scope 或 metadata。

以下 POST 使用独立 `desktop_admin` 本机凭据，由机主在本机初始化，查询与 Agent 凭据均不能调用。仅接受回环连接，沿用桌面 v2 单值 Host 和严格 Origin 校验，禁止 CORS、代理头扩权、query 参数及 URL token。Body 为 JSON 对象，拒绝未知或重复字段。密钥不可用返回 503。仅允许该凭据管理成员绑定及其资源，操作进入脱敏审计。

| 新增 POST | 请求与成功返回 |
| --- | --- |
| `/local/v2/members` | 新建 `{slug,display_name}` 返回 201；重命名 `{member_id,display_name}` 返回 200；响应沿用成员目录单项。 |
| `/local/v2/members/{member_id}/delete` | `{confirm_slug}` 确认删除非主成员，主成员或确认冲突为 409。首步停止本地入库、撤销 Token 并禁用 Webhook，待两端设备撤销落实后事务逻辑删除成员数据与授权，保留不含健康内容的撤销防重放记录和必要审计。待远端时返回 202，完成返回 204，重试请求可收敛。 |
| `/local/v2/pairings/enroll` | `{member_id,device_display_name,device_id?}` 创建邀请（仅同成员撤销后的重配允许传原 `device_id`）返回 201 和 `{invite}`；`{member_id,device_response,confirmation_code}` 核对扫码回码并提交，返回 `{device_id,pairing_epoch,status}`，两端完成为 200/active，待对账为 202/pending。 |
| `/local/v2/pairings/{device_id}/revoke` | `{pairing_epoch}`，沿用下文两端撤销，返回 202/pending 或 200/revoked。 |
| `/local/v2/pairings/{device_id}/retry` | `{pairing_epoch}` 指定配对代次，重试持久的待处理或失败操作。返回 `{device_id,pairing_epoch,status}`，收敛为 200/active 或 200/revoked，待确认或仍失败为 202/pending 或 202/sync_failed，未知操作为 404。 |
| `/local/v2/agent-tokens` | `{member_id,label,scopes?,allow_l3_samples?,allowed_metrics?,can_write_records?,can_write_memory?}`，返回 201 和 `{token_id,token,mcp_config,cli_config}`。完整秘密仅此响应一次。 |
| `/local/v2/agent-tokens/{token_id}/revoke` | `{}`，实时撤销，返回 204。 |
| `/local/v2/webhooks` | `{member_id,webhook_id?,label,target_url,event_types,debounce_sec?,enabled?,sign?,rotate_secret?}` 新增或更新。返回 201 或 200；签名生成/轮换时一次性提供 `{webhook_id,enabled,secret_hmac_b64,signing_secret,standard_webhook_secret}`，普通更新只返回前两项。三个秘密字段的派生与轮换语义见[定时协作契约](/contracts/agent_daily_schedule_v1.md#4-webhook-七字段与双签名)。 |
| `/local/v2/webhooks/{webhook_id}/delete` | `{}`，停止投递并清理待发送事件，返回 204。 |

删除需要在 Mac App 显示成员、受影响数据与待同步设备并获得明确确认。重复请求不影响其他成员或改变既有成员归属。更新 Webhook 不允许改绑成员。管理响应限工作台使用，含配对二维码和凭据的响应禁止缓存和记录正文。

## FM2 Relay 在线签名配对与 iOS

### Relay 管理 API

Relay 启动时可选钉住同一仓库的 `admin_key_id`（UUID）和 `admin_public_key`（Ed25519 公钥，32 字节无填充 base64url）。必须同时设置，缺少时管理路由返回 404。Mac 持有独立管理私钥，手机及 Relay 均无此私钥。两个路由均接受 HTTPS JSON POST，沿用中转合同精确路径限制。`X-OHA-Admin-Key-Id` 指明钉住公钥，`X-OHA-Admin-Signature` 为 64 字节无填充 base64url。签名字节为 `UTF8("OHA-RELAY-ADMIN-v1\n") || JCS(body)`，其中 `\n` 是单个 LF，JCS 采用 RFC 8785。

共有字段为 `protocol="oha-relay-admin-v1", action, request_id, nonce, issued_at, warehouse_id, device_id, pairing_epoch`。`issued_at` 为 Unix 秒整数，允许 ±300 秒。`request_id` 与 `nonce` 为 UUID，每次重试分配新 nonce 并更新签发时间。两个动作精确绑定路径。

| 路由与 action | 额外字段 |
| --- | --- |
| `POST /relay/v1/admin/pairings`，`action="enroll"` | `device_signing_key_id,device_signing_public,upload_principal_id,upload_key_id,upload_secret`。key/principal ID 为 UUID，设备公钥和 upload secret 各为 32 字节无填充 base64url。绑定当前仓库的 Mac recipient/receipt 公钥配置，作用域固定为 upload。 |
| `POST /relay/v1/admin/pairings/revoke`，`action="revoke"` | 无额外字段。按该仓库、设备及代次禁用配对和对应 upload 凭据。 |

严格解析后验证签名、时间、仓库及 action。单个持久事务登记 nonce（至少 600 秒）、核对请求去重并写入 `pairings`、`credentials` 与脱敏审计，然后返回 `{request_id,device_id,pairing_epoch,status}`，`status` 为 `active` 或 `revoked`。新登记 201，重试与撤销 200。持久去重以 `request_id` 和去除 nonce、issued_at 的 JCS 命令摘要匹配，相同请求 ID 内容不符或新请求试图重新登记已撤销代次均返回 409。原 enroll 请求的幂等重试若遇后续撤销，返回实际 revoked。重放 nonce 409，格式错误 400，签名或仓库不符 401，存储失败 507。Relay 在每次业务操作复查生效授权，无需改环境变量或重启。不得接收 `member_id`、成员名及任何健康明文，认证秘密不得出现在回包或日志。

已验签的撤销请求确认目标代次当前不存在时，Relay 在同一事务中将 `(device_id, pairing_epoch)` 和撤销时间写入 `admin_revoked_epochs`，再返回 HTTP 404。正文仅包含 `protocol="oha-relay-admin-v1"`、`error="unknown_epoch"` 和原请求的 `request_id`、`device_id`、`pairing_epoch`。同代次的晚到登记返回 409，且不写入活动配对或上传凭据。不同代次可按正常流程登记。既有家庭卷在添表时，从已验签撤销的历史 404 审计恢复仍无配对记录的代次墓碑。旧版已落库的配对若仍存在，先前缓存的 404 返回通用错误正文，该代次可另发撤销请求。未命中路由时返回通用 `{"error":"not_found"}`。

### oha-family-pair-v1 双向扫码

1. 在 `OpenHealthMac.app` 选择成员并创建邀请。Mac 生成单次 `invite_id`、新的 `pairing_epoch`、`upload_principal_id`、`upload_key_id` 与独立的 32 字节 `upload_secret`。新设备生成 `device_id`，重配沿用已在两端撤销且属于该成员的 `device_id`。二维码 A 为以下严格字段的 JCS 对象，`expires_at` 为签发后 10 分钟的 Unix 秒。公钥各 32 字节无填充 base64url。`relay_origin` 为 HTTPS origin，可含显式端口，拒绝路径、重定向或替换钉住公钥。二维码在同场设备屏幕间传输，禁止转发、留档或打印日志。

   ```text
   protocol="oha-family-pair-v1", kind="invite", invite_id, expires_at,
   relay_origin, warehouse_id, member_id, pairing_epoch, device_id,
   upload_principal_id, upload_key_id, upload_secret,
   recipient_key_id, recipient_public, receipt_key_id, receipt_public
   ```

2. 手机扫码 A 后在本机 Keychain 生成 Ed25519 设备私钥及 `device_signing_key_id`，保存待配对身份和钉住公钥。手机展示二维码 B，由 Mac 摄像头扫码，或将完整设备回码从可信本地通道导入。二维码 B 包含以下字段。`invite_sha256` 为二维码 A 的 JCS 字节 SHA-256 小写十六进制。`proof` 为 Ed25519 对 `UTF8("OHA-FAMILY-DEVICE-v1\n") || JCS(response_without_proof)` 的签名。

   ```text
   protocol="oha-family-pair-v1", kind="device_response", invite_id, invite_sha256,
   device_id, pairing_epoch, device_signing_key_id, device_signing_public, proof
   ```

3. 双端将前导零保留到六位，显示 `UInt64BE(SHA256(JCS(response))[0:8]) mod 1000000`；机主比较两屏短码，确认后 Mac 校验邀请成员、期限、匹配指纹和设备私钥持有证明。短码用于当面查错和核对，完整回码与签名用于验证身份。邀请过期或用过即拒绝新绑定。手机无公网自注册接口，Relay 只从 Mac 已验签的管理请求接受该设备公钥。
4. Mac 在本地持久记录已消费邀请、待激活配对及可恢复管理操作，再签名登记 Relay。Relay 确认活动登记后 Mac 原子激活本地绑定。若网络确认丢失，授权操作按同一 request_id 对账，Mac App 以 pending 明示，重启继续。Mac App 显示 active 后，手机在待配对页点「开始同步」，走首次正常 HTTPS 同步。收件前保持受保护的待配对状态。重复提交同一确认回读已有状态，其他回码不能消费该邀请。明确的远端冲突须在本机显示失败并停止自动登记。提前到达的活动代次在 Mac 待对账期间只允许退避重试，禁止将待激活状态按未知或撤销方式隔离。新手机在首批有效 A2 后确认完成，A1 仍只代表云端收件。
5. 撤销先在 Mac 停止该设备入库，同事务终结当前代次未确认或失败的登记、清除待登记命令并持久记录撤销操作，再签名同步到 Relay。远端返回 200 `revoked` 或请求绑定完整的 404 `unknown_epoch` 时，结清撤销并显示 `revoked`。其他撤销 404 保持 pending，成员删除继续返回 202 并保留本地成员与事实。待对账命令保存在加密仓库，保持 request_id 并重新签名。机主重试明确失败的撤销时生成新 request_id。主成员和其他成员都可在撤销结清后为同一 `device_id` 创建新 UUID 代次，重配保持原成员归属。已有 Outbox 仅凭有效 A2 释放，未确认批次的改代或重投按[中转协议](/contracts/post_p6_ciphertext_relay.md)处理。

手机须先断开本地活动配对，再接收同设备的新代次邀请。旧个人配对切家庭时，仓库 ID、设备 ID 以及 recipient 和 receipt 的密钥 ID 与公钥必须和旧配对一致，原未确认批次须全部收到有效 A2。已验签且待收尾的 A2 条目可在激活时完成清理。激活使用新代次、新设备签名密钥及新上传凭据，清理旧结果缓存、拒绝记录和结果解密私钥，原 HealthKit 读取位置与首次采集截止时间继续沿用。现有家庭设备重配保持原成员归属，未确认批次可按前述中转协议换代重投。

iOS 家庭配置只显示采集、待上传、A1/A2 和同步错误，移除结果回程入口及查询。`AppIntents`「同步健康数据」走相同同步锁、保护数据检查、Outbox 和退避逻辑，返回已完成、待同步或暂不可用等状态。不得要求后台推送或共享 Keychain 组等免费签名无法使用的能力。真机验收记录快捷指令触发、拒绝授权及受保护数据不可用时的真实结果。

### oha-family-pair-v2 一次扫码连接

- 新设备或已撤销后重新配对时，Mac 本地邀请请求可携带 `daily_scope`。省略时生成上述 v1，保留只同步和旧版入口。提供时生成 v2，值必须是[每日健康协议](/contracts/daily_display_v1.md)的有效范围。仅当全部五组可见且不隐藏评分时才可开启简报。此约束也适用于手机收窄后的范围。
- 邀请和回码的 `protocol` 均为 `oha-family-pair-v2`，禁止混用版本。邀请沿用 v1 的其他字段，增加 `daily_offer` 对象，精确包含 `grant_id,daily_signing_key_id,daily_signing_public,scope`。加上 `protocol="oha-daily-offer-v1"` 及外部邀请中相同的 `expires_at,relay_origin,warehouse_id,member_id,device_id,pairing_epoch` 重建完整分析邀请。
- 手机先展示范围供本人选择。回码沿用 v1 的其他字段，增加必填字符串 `daily_response`。明确选择仅同步时为空串，同意时为完整 `oha-daily-response-v1` 的 JCS 字节经无填充 base64url 编码。分析证明绑定重建的完整分析邀请。家庭 `invite_sha256` 覆盖含 `daily_offer` 的完整内层邀请。家庭证明签名输入为 `UTF8("OHA-FAMILY-DEVICE-v2\n") || JCS(response_without_proof)`。一次六位短码核对、信箱摘要、激活签名均覆盖完整已签回码，沿用 v1 算法。
- Mac 先验证家庭回码，再用该设备公钥验证嵌套证明、受限范围与独立接收密钥。机主确认后，与消费邀请同事务保存同意记录。仅当同一成员、设备和代次的配对激活时才持久排队开通分析，确认后重试沿用原授权，不再按邀请期限拒绝。提前撤销使待开通作废。仅同步不建授权。分析登记与发布失败独立重试，不阻塞家庭激活、同步和 A2。已配对设备仍可独立授权、收窄或撤销。
- 在线使用下一节的信箱，Relay 无需解读新字段。不可用时可在受信任的本地通道导入同一份完整回码。旧客户端遇到未知版本须拒绝，机主可另选只同步邀请。

### oha-family-pair-mailbox-v1 在线配对信箱

在线邀请的 JCS 外层精确包含 `protocol="oha-family-pair-mailbox-v1"`、`invite` 与 `mailbox`。内层 `invite` 和回码按对应的 v1 或 v2 定义，邀请摘要、设备签名及六位短码采用相应版本的完整内容。信箱对象精确包含 `mailbox_id`、`mailbox_secret`、`admin_key_id`、`admin_public_key`。ID 采用小写 UUID，secret 和公钥为 32 字节无填充 base64url。手机也接受裸邀请。

- 以解码的 `mailbox_secret` 为 IKM、`UTF8(mailbox_id)` 为 salt，通过 HKDF-SHA256 派生两把 32 字节密钥。info 分别为 `OHA-MAILBOX-SUBMIT-v1`（submit token）与 `OHA-MAILBOX-AEAD-v1`（AEAD 密钥）。
- ChaCha20-Poly1305 使用 12 字节随机 nonce 加密 `JCS(device_response)`。AAD 为精确字段 `{expires_at,invite_id,mailbox_id,pairing_epoch,protocol,warehouse_id}` 的 JCS。protocol 为外层协议。线上 `sealed_response` 是 `nonce || ciphertext || 16-byte tag` 的无填充 base64url，总解码长度为 29–2048 字节。重复投递复用同一密文。
- 机主核对六位短码并确认，Mac 确认 Relay 与本地登记均达到 active 后签署激活凭证。原文为 `UTF8("OHA-FAMILY-ACTIVATE-v1\n") || JCS({device_id,invite_id,mailbox_id,pairing_epoch,response_sha256,warehouse_id})`，其中 `response_sha256` 是回码 JCS 的 SHA-256 小写十六进制。手机只用该邀请钉住的 `admin_key_id` 和 Ed25519 公钥验签，签名中的身份与摘要取自本地受保护的草稿。签名为 64 字节无填充 base64url。

下列端点仅家庭 Relay 启用，接受 HTTPS JSON POST，请求上限 4096 字节，所有响应设置 `Cache-Control: no-store`。管理端沿用 Relay 管理签名及头部。共有字段为 `protocol="oha-relay-admin-v1",action,request_id,nonce,issued_at,warehouse_id`。下表仅列其余字段。创建和完成按 `request_id` 幂等，读取和探测不写请求历史。

| 路径 | action 或手机授权 | 请求字段 | HTTP 200 |
| --- | --- | --- | --- |
| `/relay/v1/admin/status` | `status` | 无 | `{status:"ok",warehouse_id,profile:"relay-family-personal",mailbox_supported:true}` |
| `/relay/v1/admin/pairing-mailboxes` | `create_mailbox` | `mailbox_id,submit_token_sha256,expires_at` | `{status:"waiting_device",mailbox_id,expires_at}` |
| `/relay/v1/pairing-mailboxes/respond` | `X-OHA-Mailbox-Token` | `mailbox_id,response_sha256,sealed_response` | `{status:"responded"}` |
| `/relay/v1/admin/pairing-mailboxes/read` | `read_mailbox` | `mailbox_id` | `{status,mailbox_id,expires_at,response_sha256,sealed_response}` |
| `/relay/v1/admin/pairing-mailboxes/complete` | `complete_mailbox` | `mailbox_id,device_id,pairing_epoch,response_sha256,admin_key_id,activation_signature` | `{status:"completed"}` |
| `/relay/v1/pairing-mailboxes/poll` | `X-OHA-Mailbox-Token` | `mailbox_id` | `{status,mailbox_id,expires_at,activation}` |

手机头部为无填充 base64url 编码的 32 字节 submit token。Relay 只持久化其 SHA-256 摘要，使用常量时间比较。respond 和 poll 分别限制每卷每分钟 30 和 60 次。信箱最多 16 个，创建时要求 `now < expires_at <= now + 660`。正常邀请期限为 600 秒，信箱和邀请共用截止时间。创建和清扫时删除过期行。

信箱按 `waiting_device → responded → completed` 转换。responded 状态下重复回码必须匹配摘要与密文。completed 状态下重复回码只比较摘要。完成操作要求已有相同摘要的回码，重复完成必须匹配已有激活凭证。完成事务将 `sealed_response` 置 NULL。poll 的 `activation` 在完成前为 null，完成后精确包含 `device_id,pairing_epoch,response_sha256,admin_key_id,activation_signature`。缺失或过期为 404，授权不符为 401，状态或幂等参数冲突为 409，限流或容量上限为 429。

桌面管理使用现有 `desktop_admin` 凭据和回环边界。原 `POST /local/v2/pairings/enroll` 的邀请请求仍返回 `{invite}`。新 `POST /local/v2/pairings/invitations` 接受相同的邀请参数，返回 HTTP 201 `{invite,mailbox_id,qr_payload}`。在线创建失败时，`mailbox_id` 为 null，`qr_payload` 为裸邀请 JCS 字符串。Mac 内存中保留未过期的在线会话，至多 16 个。Mac 运行时重启后应重新生成在线邀请，原邀请仍可按既有流程提交离线回码。

- `GET /local/v2/pairings/mailboxes/{mailbox_id}` 返回 `{status,mailbox_id,expires_at}`。responded 时增加经解密、摘要和签名校验的 `device_response,confirmation_code`。失效密文或绑定返回 409，缺失或过期返回 404。
- `POST /local/v2/pairings/enroll` 的回码请求可加 `mailbox_id`。关联显式信箱或当前邀请的在线会话，设备 active 后尽力发出签名。补投由本地轮询或登记重试触发，网络失败保留已登记设备。初次返回 pending 时，后续登记对账达到 active 且信箱有效时发出签名。完成之前手机仍可展示裸回码供机主手工导入。
- `POST /local/v2/relay/verify` 接受空 JSON 对象，返回 `{reachable,authenticated,mailbox_supported,warehouse_id,detail}`。签名探测 404 后检查 `GET /healthz`，旧版 Relay 响应健康时标记可达且缺少签名探测能力。

## FM3 Personal Agent 接口

### 监听、授权与审计

`/agent/v1/*` 为同源业务接口。仅允许 `Authorization: Bearer <token>`，Token 为 32 个安全随机字节的无填充 base64url，仓库仅存原始随机字节的 SHA-256 小写十六进制摘要。每个凭据从签发起永久绑定一个成员，支持为同一成员签发多把独立凭据以单独撤销。鉴权和授权均以 Token 实时查库结果为准，仓库或审计不可用时失败关闭。禁止在 URL、日志或环境示例中写入明文 Token。

`agent_listen_host` 默认 `127.0.0.1`，`agent_port` 默认省略。默认 Agent 和桌面在主回环监听提供各自路由。配置独立端口、其他地址或 TLS 后，单独启动只承载 `/healthz` 与 `/agent/v1/*` 的 Agent 监听。独立监听地址若覆盖桌面回环地址，必须使用不同端口。监听地址超出 `127.0.0.1` 或 `::1` 时，必填可加载的 `agent_tls_certfile` 和 `agent_tls_keyfile` 绝对路径，启动时为 Agent 启用 TLS。受控 HTTPS 反向代理或加密隧道可转发到回环 Agent，使用 `agent_public_origin` 显式配置客户端入口，非回环入口须为 HTTPS。签发的 MCP 和 CLI 片段共用该入口，省略时从监听地址、端口及 TLS 状态生成。CLI 仅接受主机名为 `127.0.0.1`、`::1` 或 `localhost` 的明文 HTTP origin。

`agent_allowed_hosts` 默认含 `127.0.0.1`、`localhost` 和 `::1`。只接受单值 Host（可含合法端口），禁止通配、受信代理头和 CORS。非浏览器请求可省略 Origin，携带时必须唯一、非 null 且精确匹配机主配置的 `agent_allowed_origin`。启用容器网桥 `host.docker.internal`、受控 LAN、Tailscale 或 VM/Linux 地址时，显式配置监听与 Host，并使用客户端信任的证书。桌面路由只注册在主回环监听，公网 Relay 不转发 Agent 路由。

Agent 只能通过凭据绑定确定成员。JSON、query、MCP 或 CLI 一律拒绝 `member_id`、`device_id`、仓库选择或空范围访问。数据库读取、写入、游标及审计只使用已授权成员。每次请求记录脱敏 `audit_log`，包括固定路由或工具名、结果和时间。已认证调用可记内部 `token_id`、`member_id`，成功时更新 `last_used_at`。无效凭据不推测归属。请求体、指标值、Token、模型输出、底层异常及健康查询日期禁止进入审计。无仓库密钥时只留无身份无正文的本地失败计数，拒绝提供数据，恢复后可写汇总审计。

| 作用域 | 服务端省略 scopes 时的默认 | 使用条件 |
| --- | --- | --- |
| `read:l1` | 开 | 成员资料、同步新鲜度、日周趋势、日简报聚合上下文 |
| `read:l2` | 开 | 睡眠分期时间段及单次体能训练摘要，简报的相应字段仅在有权限时填充 |
| `read:l3` | 关 | 同时需要 `allow_l3_samples=1`、该指标在允许列表内及强制窄窗口 |
| `records:read` | 开 | 列举本成员 Agent 归档 |
| `records:write` | 开 | 同时需要 `can_write_records=1`，仅写 Agent 归档 |
| `memory:read` | 开 | 读取本成员 Markdown 记忆；显式 scopes 必须声明，历史 Token 不自动升级 |
| `memory:write` | 关 | `can_write_memory=true` 是前置开关；显式 scopes 还须声明 `memory:write`，不随 records 写权限开启 |

仅当签发请求省略 `scopes` 时，服务端采用表中默认集合（含 `memory:read`），并按开关调整：`allow_l3_samples=true` 加入 `read:l3`，`can_write_records=false` 移除 `records:write`，`can_write_memory=true` 加入 `memory:write`。显式传入 `scopes` 列表时，仅校验其为允许集合内的无重复子集，允许集合受 `allow_l3_samples`、`can_write_records`、`can_write_memory` 约束；不合法项返回 400，不会自动补入未声明的 `memory:read` 或 `memory:write`。`can_write_memory=true` 只是显式声明 `memory:write` 的前置开关。既有 Token 需重签才能扩权。缺省 `allowed_metrics=null` 仍表示允许[桌面 v2 指标定义](/contracts/local_desktop_read_v2.md)的核心 13 项，`[]` 表示全部禁止；ADR 0010 P1（Schema v4）允许显式列表在 22 项样本指标白名单内选择无重复子集，见[洞察契约](/contracts/insights_longevity_and_memory_v1.md#p1-schema-v4)。机主按成员签发对应权限，收缩已有凭据的权限通过撤销和重发完成。禁用指标从 L1 投影与覆盖计数中移除，L2 训练心率、消耗、距离等有相应指标定义的附带字段按同一白名单置 null。L2 睡眠和训练本身由其 L2 作用域保护。按指标访问未授权指标返回 403，未知指标返回 400。

JSON 共有规则沿用桌面 v2 的 `snake_case`、UTC 时间、明确可空字段、日期格式和 `no-store` 约束。拒绝未知和重复输入；错误固定为 `{error}`，状态 400/401/403/404/405/409/429/503。周复盘普通非法 `week_id` 固定返回 `400 {"error":"invalid_request","message":"invalid week_id"}`，未来周固定返回 `400 {"error":"invalid_request","message":"future week_id is not allowed"}`；均为脱敏文案，绝不回显用户输入。成员本地时区取守护进程明确配置的 IANA 时区（迁移默认现有仓库本地时区），事实查询尊重已存本地归属日。分页沿用桌面 v2 的不透明 keyset 语义，绑定成员、Token、路由、筛选与方向。租约、原始 HealthKit ID、健康来源设备 ID、凭据及数据库路径不会返回给 Agent。

### HTTP 业务端点

| 端点 | 输入 | 响应及条件 |
| --- | --- | --- |
| `GET /agent/v1/profile` | 无 | L1。`{member_id,slug,display_name,timezone,allowed_metrics,capabilities}`；capabilities 含 `scopes,allow_l3_samples,can_write_records`。 |
| `GET /agent/v1/freshness` | 无 | L1。`{state,last_ingested_at,latest_local_date,as_of}`，state 为 `empty` 或 `has_data`，无提交时 `last_ingested_at` 为 null，无有效事实时 `latest_local_date` 为 null。`last_ingested_at` 为最近可靠提交，`latest_local_date` 为最新有效事实归属日。 |
| `GET /agent/v1/brief-context` | 可选 `date`，默认仓库时区今日 | L1。`{date,timezone,today,yesterday,baselines,recent_sleep,recent_workouts}`；最近睡眠与训练仅使用 L2 权限。 |
| `GET /agent/v1/weekly-review-context` | 可选 `week_id`（真实 ISO 周 `YYYY-Www`），默认仓库时区今日之前的上个完整周 | `read:l1`。一次返回三列对比、12 周序列、慢漂移、坚持事实、长寿和活跃实验；活动按有效日日均，与旧周趋势累计不同。按指标白名单裁剪；训练 `by_type` 和恢复记录 `resumed_date` 需 `read:l2`。完整字段、隐藏与日期口径见[洞察契约](/contracts/insights_longevity_and_memory_v1.md#周复盘上下文iso-周与计算口径)。 |
| `GET /agent/v1/trends/{metric_type}` | 可选 `from,to,limit,grain`（`day` 默认，或 `week`） | L1。日趋势沿用桌面趋势结构；周趋势另带 `grain="week"`，point 日期为 ISO 周一并含 `week_id`，限最新 limit 桶后升序返回。限 365 天的显式查询范围，limit 默认 30、最多 365。 |
| `GET /agent/v1/sleep` | 可选 `date`，默认最近睡眠归属日 | L2。桌面睡眠契约的 `attributed_local_date,summary,segments`，segment 只返回 `stage,start_time_local,end_time_local,duration_minutes,attributed_local_date`，仅有效区间。 |
| `GET /agent/v1/workouts` | 可选 `from,to,workout_type,cursor,limit` | L2。沿用桌面训练分页，去除 `row_cursor_id,source_name,is_deleted`；只投影有效训练。默认 30、最多 100。 |
| `GET /agent/v1/samples/{metric_type}` | 必填 `start,end`（UTC RFC 3339），可选 `limit` 默认 50 | L3。强制 `0 < end-start <= 24h`、`1 <= limit <= 200`，按样本开始时间落在 `[start,end)` 筛选，以开始时间及内部 ID 倒序取前 limit 行。`{metric_type,items:[{start_time_utc,end_time_utc,local_date,value,normalized_unit}],truncated}`。仅有效样本，禁止链接下一页或包含墓碑、硬件、来源和元数据。 |
| `POST /agent/v1/records` | 记录对象，详见下文 | 具写入权限。新记录 201，更新或幂等重放 200，返回记录投影。 |
| `GET /agent/v1/records` | 可选 `record_type,from,to,cursor,limit` | `records:read`。共享记录分页，默认 30、最多 100。 |

简报中的 `today` 对应所请求的 `date`，`yesterday` 对应前一日。每项均为 `{local_date,coverage:{observed_metric_count,allowed_metric_count},metrics:[{metric_type,unit,state,value}]}`，按已授权指标白名单顺序保留（基础 13 项见桌面 v2，P1 扩展见洞察契约），三态沿用桌面协议且真实零值计入覆盖。`baselines` 为 `[{metric_type,window_days,from,to,observed_days,mean,delta}]`，7/28 个自然日的窗口截至 `date` 前一天。从成员有效日聚合求均值，真实零值参与，缺项不补零。`delta` 为 `today.value - mean`，任一缺失则 null。周趋势的活动指标按窗口内有效日累加，其余按窗口内有效日取均值，范围截断周按实际覆盖日算，保留正值、自然零值、缺失及样本数。`recent_sleep` 是截至 `date` 的最近睡眠摘要或 null，`recent_workouts` 是同一范围最近最多三次训练摘要。缺少 L2 时分别为 null 和 []。

### 业务写回

写入 JSON 为 `{record_type,local_date,record_key?,title,summary_markdown,payload_json?,model_label?}`。首版 `record_type` 为 `daily_brief` 或 `monitoring_record`，新增类型需由契约明确。`local_date` 为有效日历日期，`record_key` 默认 `default`，由 1–64 个 ASCII 字母、数字、下划线、点或连字符组成。`title` 经去空白为 1–160 字符，`summary_markdown` 最多 16384 UTF-8 字节，`payload_json` 默认 `{}`，必须是 JSON 对象，按 JCS 编码后最多 32768 字节。`model_label` 可为空，非空最多 120 字符，仅为外部声明。拒绝成员、凭据及服务端管理字段。写入响应与列举均为 `{record_id,record_type,local_date,record_key,title,summary_markdown,payload_json,model_label,created_at,updated_at}`。

以 `(member_id,record_type,local_date,record_key)` 原子 upsert；相同规范内容重试不改变 ID 或时间。不同内容更新允许写入的字段和 `updated_at`，保留最初创建时间与内部创建 Token 引用。同一事务持久化写回与审计。读列表按 `(local_date DESC, record_id DESC)` 排序，`from/to` 含首尾。`daily_brief` 可用默认 key 存当日一条，监控业务用稳定 key 区分同日多项。Mac 渲染 Markdown 视为不受信任内容，允许原生白名单结构化子集（标题、加粗、列表、`SwiftUI.Grid` 表格）排版；绝不解析可点击外链、绝不加载远程图片、不自动执行或外发，不启用 HTML/WebView。保留完整原文视图及不支持/解析失败时的纯文本降级。Hide Scores 开启时历史归档仍整篇占位、载荷清空，原文视图不得绕过。归档不修改事实、配对或 HealthKit，也不触发同步 Webhook。

周复盘 Mac 归档详版与微信/窄屏简版共用事实和 1–2 条低负担建议，详版正文仍限 16384 UTF-8 字节；不能把完整周上下文或记忆正文塞进 `payload_json`。推送不输出宽表，详表和 12 周趋势图引导回 Mac `⌘7`，结构与非医疗边界见 [Skill](/packages/openhealth-agent-skill/SKILL.md#周复盘完整档与双模输出)。

`payload_json.trigger_event_id` 可选携带有效 UUID，按[定时协作契约](/contracts/agent_daily_schedule_v1.md#7-归档关联与-agent-执行)在同一事务核对成员、槽位、日期和 record_key，并关联对应 run 的 `archived/record_id`。周一合并事件分别关联两行；不带此字段的既有写入保持原样。

### MCP 和 CLI 同源

两种 MCP 传输实现 JSON-RPC 2.0 的工具能力。Streamable HTTP 在 `POST /agent/v1/mcp` 接受同一 Bearer 并支持 2025-11-25 版本握手、工具发现和调用，单次 JSON 响应模式无需开 SSE GET 流，GET 返回 405。不分配会话 ID，每次 POST 独立鉴权，并按规范处理通知与版本头。`stdio` 在客户端处理握手、初始化通知、ping 和工具发现，支持 2025-11-25、2025-03-26 和 2024-11-05。帧须使用 UTF-8，各层 JSON 对象禁止重复键，违反时返回 `-32700`。每次可发送的工具调用仅请求一次表中对应的同源 JSON HTTP 业务端点，生成一次服务端业务审计。工具参数沿用 HTTP 定义。权限、业务拒绝和服务不可用按 `isError: true` 返回固定错误码。标准输出只承载 JSON-RPC，诊断脱敏后写 stderr。[MCP 传输规范](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports)

| Tool | 同源 HTTP |
| --- | --- |
| `get_member_profile` | `GET /agent/v1/profile` |
| `get_sync_freshness` | `GET /agent/v1/freshness` |
| `get_daily_brief_context` | `GET /agent/v1/brief-context` |
| `get_weekly_review_context` | `GET /agent/v1/weekly-review-context` |
| `get_metric_trend` | `GET /agent/v1/trends/{metric_type}` |
| `get_sleep_details` | `GET /agent/v1/sleep` |
| `list_workouts` | `GET /agent/v1/workouts` |
| `get_metric_samples` | `GET /agent/v1/samples/{metric_type}` |
| `write_member_record` | `POST /agent/v1/records` |
| `list_member_records` | `GET /agent/v1/records` |

`openhealth-cli` 提供对应的 `profile`、`freshness`、`brief-context`、`weekly-review-context [--week-id YYYY-Www]`、`trends`、`sleep`、`workouts`、`samples`、`write-record`、`list-records`，以及 `mcp --stdio` 桥接入口。P0/P1 增量工具见[洞察契约](/contracts/insights_longevity_and_memory_v1.md#personal-agent-httpmcp-与-cli)；MCP `tools/list` 返回服务端完整工具注册表，不按当前 Token 裁剪。实际可调用权限由各业务端点按 Token 作用域实时校验；含 `read:l1` 的客户端可通过 `get_member_profile` 核对 `capabilities` 与 `allowed_metrics`。不含 `read:l1` 的最小权限 Token（例如仅授 `memory:write`）调用 `GET /agent/v1/profile` 返回 HTTP 403 `{"error":"forbidden"}`；经 MCP `tools/call`（Streamable HTTP）调用 `get_member_profile` 返回 HTTP 200 JSON-RPC 结果且 `result.isError=true`、内容为 `{"error":"forbidden"}`（业务层 403 用于服务端内部判定与脱敏审计）。其可调用集合仍以签发授权和各端点实时作用域校验为准；工具总数不固定。签发响应提供 MCP HTTP/stdio 与 CLI 配置片段，配置使用受保护凭据文件（权限 0600）或受控注入的 `OPENHEALTH_AGENT_TOKEN`；禁止命令行明文 Token。CLI 数据和错误码分别写 stdout 与脱敏 stderr，失败返回非零。`SKILL.md` 说明成员授权、三态数值、最小外发、归档和非医疗输出范围。

### 本地防抖 Webhook

默认禁用。机主为单一成员配置随机 `webhook_id`、目标与事件允许列表，`debounce_sec` 默认 60 秒，允许 1–3600。有效事实或墓碑变化命中睡眠、训练时分别产生 `sleep_ingested`、`workout_ingested`，有健康事实变化的可靠入库另产生 `daily_sync_updated`。回滚、重复批次及 Agent 归档不触发。睡眠分期新增、更正或删除时，`sleep_ingested` 与 `daily_sync_updated` 的日期还包含按[睡眠归属规则](/contracts/local_desktop_read_v2.md)受影响的原、新醒来日。训练事件和原始批次的日期不随睡眠归属改变。

[ADR 0011](/docs/decisions/0011-agent-daily-schedule-wakeup-v1.md)补充确定性任务唤醒，原子事件允许集新增 `morning_outlook_due`、`evening_review_due`、`weekly_review_due`、`morning_sync_reminder_due`、`evening_sync_reminder_due` 五项。总计八项原子事件；`batch` 仍仅是多类型外层标记。定时唤醒只使用签名目标、固定 120 秒收敛及每日槽位，不与普通入库事件混批、不再叠加下述普通事件防抖。配置、时间窗、双签名和四个桌面接口以[定时协作契约](/contracts/agent_daily_schedule_v1.md)为准。

在入库 SQLCipher 事务内按 `(webhook_id,member_id)` 持久累积允许的事件类型，为每种类型单独保存受影响仓库本地日期。首个变化开启固定防抖窗口，之后按类型并集去重且不得无限延长。到期事务将待合并事件冻结为持久投递项，保存分类型日期、JCS 正文、下次到期时间与重试次数。进程重启继续处理待发项。一次发送只 POST 下面的 JCS JSON 元数据。

```text
protocol="oha-agent-webhook-v1", event_id, member_id, event_type, event_types,
affected_dates, created_at
```

`event_id` 为随机 UUID。`event_types` 为排序去重的事件数组，单类型时 `event_type` 为该类型，多类型时为 `batch`。`affected_dates` 为升序去重日期。禁止指标值、数目、样本、姓名、凭据、健康正文或简报内容。启用签名时生成专属 32 字节密钥，`secret_hmac_b64` 为其无填充 base64url。`X-OHA-Webhook-Signature: v1=<base64url>` 包含对原始 JSON body 字节的 HMAC-SHA256。接收方恒时验签，可按 `event_id` 去重；类型、成员及日期都在签名覆盖内。

所有已签名 Webhook（包括原入库通知）同时附加 Standard Webhooks 三头 `webhook-id`、`webhook-timestamp`、`webhook-signature`，同一 32 字节密钥对 `UTF8(event_id + "." + ts + ".") || raw_body` 做 HMAC-SHA256，签名格式为 `v1,<standard_base64>`。原 OHA 签名头完全保留。每次重试刷新 timestamp 与 Standard 签名但保留 event_id、正文和原 OHA 签名，原生兼容 Hermes generic 验签；一次性管理响应可提供 `whsec_` 加标准 Base64 的同密钥表示。完整字节定义及字段兼容见[双签名契约](/contracts/agent_daily_schedule_v1.md#4-webhook-七字段与双签名)。

由本地发送器异步投递，请求超时为 5 秒，2xx 按[定时协作契约的受理判定](/contracts/agent_daily_schedule_v1.md#4-webhook-七字段与双签名)有界读取响应；`status=ignored` 是接收端过滤、失败且不自动重试，其余 2xx 代表受理。关联的定时 run 对 Hermes 过滤 200 记 `failed/receiver_ignored/http_status=200`。网络错误、429 或 5xx 至多按 60、300、900 秒重试。配置未变更时，重试沿用原事件 ID 和正文。更换目标、切换签名、停用或删除时，在同一事务取消待合并及待重试项。缩小事件列表时，两张队列表均按新允许集合过滤类型，并重算剩余类型的日期并集。交集为空或缺少分类型日期的旧待发项取消。已在途请求按实际状态记录。每次更新最近投递时间和 HTTP 状态，网络错误的状态码留 null，审计仅记录脱敏结果。目标默认 HTTPS 并做标准证书校验。受控本地 Agent 的私网或回环目标的 `scheme://host[:port]` 须由机主在 `webhook_allowed_origins` 中显式精确允许，拒绝重定向、凭据式 URL、链路本地/云元数据及守护进程自身入口。每次连接重新核对解析结果并连接已检查的地址。

## 分阶段验收

| 工作包 | 验收重点 |
| --- | --- |
| FM1 | 合成旧版非空密库原地迁移和中断重试；历史主成员数据逐项相等，第二成员相同日期与事实键隔离。旧桌面默认主成员，切换后所有查询和游标局限于所选成员。Broker 失联/恢复与提交中断验证不误发 A2。 |
| FM2 | 双向扫码、短码不符、错误管理签名/重放/撤销、双端部分失败恢复以及多设备各自 A1/A2。既有单人非空 Relay 升级后，旧手机凭据查询原信封 ID 成功验收 A2。主成员登记冲突或待确认时可撤销并沿用设备 ID 重配。未知代次撤销确认后，Relay 拒绝超时或迟到的原代次登记，重启后旧凭据也无法上传。免费 Personal Team 构建及真机 Intent 行为，家庭手机不调用加密结果路由。 |
| FM3 | HTTP、两种 MCP、CLI 的同源授权；跨成员、错误 Host、撤销及 L3 边界探针；幂等写回、进程重启后的防抖与重试，Webhook 正文仅元数据。 |
