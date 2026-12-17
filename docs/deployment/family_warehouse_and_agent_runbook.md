# 家庭单库与 Personal Agent 运行手册

本手册面向机主日常运维与接入外部常驻 Personal Agent（如 Grok Bot、OpenClaw、Hermes 等），对应 [ADR 0009](../decisions/0009-family-single-db-and-personal-agent-v1.md) 与[家庭仓库与 Personal Agent 契约](../../contracts/family_warehouse_and_agent_v1.md)。交付与现场结论统一见 [STATUS](../STATUS.md)：FM1、FM3 已于 2026-12-04 现场收口，FM2、FM-FTUE-V1、FM-AGENT-SCHEDULE 当前保持 `PARTIAL`，各自未测项继续按现场验收补齐。

## 1. 家庭配置 `relay-mac-family-personal` 与原地迁移

### 1.1 Mac Owner 配置结构

`health_server.mac_runtime` 与 `health_server.mac_admin` 使用 `--config <mac_owner.json>` 读取非秘密配置。家庭模式与单人模式的关键差异如下：

- `profile` 固定为 `"relay-mac-family-personal"`，且 `synthetic_only` 必须为 `false`。
- `key_ids` 固定包含 5 个互异的小写 UUID：`warehouse`、`recipient`、`receipt`、`consumer`、`admin`（移除旧单人合成模式的 `worker`，新增用于签署 Relay 管理请求的 `admin` Ed25519 密钥）。
- `relay_origin` 必须为 `https://...` origin（禁止路径、query、fragment、userinfo 或明文 HTTP）。
- `pairings` 允许为空数组 `[]`（新增手机通过 `OpenHealthMac.app` 线上扫码写入数据库）；若从单人库原地升级且保留既有 `pairings`，须与本仓库 UUID、`recipient_key_id`、`receipt_key_id` 一致，且不得携带 `result_signing_key_id`。
- `helper` 为已签名 `MacKeychainBridge` 可执行文件绝对路径；`keychain_broker` 在家庭配置默认为 `true`（长连接 `--personal-keychain-broker`，单次事务开始与提交前仍各自复核密钥）。若部署在机主物理 Linux 主机，可显式设置 `key_provider: "file"` 并提供位于 `root` 目录之外的 `0700` `key_directory`（省略 `helper`）。
- 可选扩展字段：`timezone`（IANA 时区名，默认取 `TZ` 或系统时区，回退 `Asia/Shanghai`）、`signing_profile_paths`（`{"mac": "...", "ios": "..."}`，省略时自动查找配置文件旁 `signing-profiles/mac.mobileprovision` 与 `ios.mobileprovision`）、Agent 独立监听与安全边界参数（`agent_listen_host`、`agent_port`、`agent_allowed_hosts`、`agent_allowed_origin`、`agent_tls_certfile`、`agent_tls_keyfile`、`agent_public_origin`）以及 `webhook_allowed_origins`。

示例（非秘密配置模板，UUID 与路径请替换为实际环境值，切勿提交到仓库）：

```json
{
  "profile": "relay-mac-family-personal",
  "synthetic_only": false,
  "root": "/Users/<user>/Library/Application Support/OpenHealthAgent/family-warehouse",
  "warehouse_id": "<warehouse-uuid>",
  "key_ids": {
    "warehouse": "<warehouse-key-uuid>",
    "recipient": "<recipient-key-uuid>",
    "receipt": "<receipt-key-uuid>",
    "consumer": "<consumer-key-uuid>",
    "admin": "<admin-key-uuid>"
  },
  "consumer_principal_id": "<consumer-principal-uuid>",
  "relay_origin": "https://<your-relay-host>",
  "helper": "/Applications/OpenHealthOwner.app/Contents/MacOS/MacKeychainBridge",
  "port": 18789,
  "pairings": [],
  "timezone": "Asia/Shanghai",
  "keychain_broker": true,
  "agent_listen_host": "127.0.0.1",
  "agent_allowed_hosts": ["127.0.0.1", "localhost", "::1"],
  "webhook_allowed_origins": []
}
```

> **Relay 端配套配置**：Relay 的环境变量 `OHA_RELAY_CONFIG` 须使用 `profile: "relay-family-personal"`、`synthetic_only: false`，并同时钉住 `admin_key_id`、`admin_public_key`（32 字节无填充 base64url）以及仓库公钥（`recipient_key_id`、`recipient_public`、`receipt_key_id`、`receipt_public`；当 `pairings` 为空时直接置于 JSON 顶层），其中 `admin_key_id`、`recipient_key_id`、`receipt_key_id` 三者互异且 `admin_public_key != receipt_public`。空队列初始化命令为：
>
> ```bash
> PYTHONPATH=services/health-server python3 -m health_server.relay_admin --personal [--root <queue_dir>] init
> ```

### 1.2 空库初始化与既有单人环境无损切换

- **新建空库**（在目标 `root` 目录为空且未运行守护进程时执行，若 Keychain 尚未创建 `admin` 密钥会自动生成）：
  ```bash
  PYTHONPATH=services/health-server python3 -m health_server.mac_admin \
    --config <mac_owner.json> init
  ```
既有 `relay-mac-results-personal` Mac 与 `relay-results-personal` Relay 按以下顺序切换。命令从仓库根目录执行，并使用已安装服务依赖的 Python。

1. 停止旧 `mac_runtime`。切换前备份本地 SQLCipher 库以及尚未检查点合并的 WAL，保存原 owner 配置。原仓库、数据卷和手机配对继续沿用。
2. 使用支持 `admin` 密钥的新版签名 helper，执行 Mac 升级。

   ```bash
   PYTHONPATH=services/health-server python3 -m health_server.mac_admin \
     --config <旧owner.json> upgrade-family --output <新family_owner.json>
   ```

   命令独占运行时锁，先验证旧密钥与仓库身份，再复用或补建 `admin` 密钥，完成 Schema v3 迁移并把旧事实、汇总和既有配对归入主成员。当前运行时启动时会自动幂等补齐 Schema v4（ADR 0010）、定时协作增量表及 PR #60 性能索引。新配置以 `0600` 原子发布。标准输出的 `status="complete"` 附带 `warehouse_id`、`admin_key_id`、`admin_public_key` 和 recipient/receipt 公开绑定参数。旧配置需显式指定 `--output`，也可指定原路径做原子替换。对已升级的家庭配置执行 `upgrade-family` 可再次核验。若数据库已提交而配置发布遇到 I/O 错误，使用同一输入重试可复用原 `admin` 密钥。
3. 用家庭 owner 配置执行 `desktop-admin-token issue --output <desktop-admin.json>` 签发桌面管理凭据，完整命令见第 2 节。
4. 用步骤 2 的公开参数更新 Relay 的 `OHA_RELAY_CONFIG`，将 profile 改为 `relay-family-personal`。保留原 `warehouse_id`、`volume_id`、`consumer` 与旧手机 `upload` 凭据，把新 owner 配置里的原代次同步配对复制到 Relay 的 `pairings`。重启 Relay 时在原 `queue.db` 自动提交升级，保留 queued、leased、committed 密文或回执、凭据与审计。在停机时也可以用相同环境变量显式执行升级或核验。

   ```bash
   PYTHONPATH=services/health-server python3 -m health_server.relay_admin \
     --personal --root <原queue_dir> upgrade-family
   ```

5. 以新配置启动 `mac_runtime`。它领取原 Relay 队列中已 A1 的批次并签发 A2，未到期的旧租约按原有超时规则处理。旧手机收到全部 A2、Outbox 排空后，在 **HealthBridge → 设置 → 断开同步** 保留 HealthKit 读取位置和首次采集截止时间，请勿选择「清除旧配对」或「删除本机数据」。在 `OpenHealthMac.app` 撤销原设备，待撤销完成后点击 **重新配对**，为同一 `device_id` 生成家庭邀请码。手机在家庭配对页直接扫码或粘贴邀请，在 Mac 核对六位短码并确认，再点 **Mac 已确认，开始同步** 续接增量。家庭模式停用手机结果回程，旧结果表可随原卷保留。
6. 每端事务在提交前遇到异常会自动回滚。只有两端都还没提交升级时，才可直接恢复旧配置与进程。Mac 库或 Relay 卷一旦提交升级，该端继续使用新版。若另一端失败，修正配置后重试升级。

---

### 1.3 桌面首次初始化与后台运行

首次新建时，使用装有服务依赖的 Python。从仓库根目录执行的等效命令如下。桌面向导可直接传入同一组参数。

```bash
PYTHONPATH=services/health-server python3 -m health_server.mac_admin bootstrap \
  --setup-dir "<setup_dir>" --warehouse-dir "<empty_warehouse_dir>" \
  --relay-origin "https://<your-relay-host>" --owner-name "<owner_name>" \
  --helper "<signed_MacKeychainBridge>" --install-launchd
```

配置目录与仓库目录分开。命令用私有状态保留仓库、Relay 卷和密钥 ID。中断后使用同一配置目录和参数重跑，可复用已成功创建的密钥、加密仓库和仍有效的桌面凭据。默认本机端口为 `18789`，首次执行可用 `--port` 指定 `1024` 至 `65535`。若新建仓库的服务首次启动尚未确认，可在同一配置目录改用空闲端口重试。命令保留仓库、Relay 卷和五把密钥，并为新地址轮换两套桌面凭据。显式文件密钥模式使用 `--key-provider file --key-directory "<private_dir>"`，目录需位于仓库之外。

成功结果为 JSON，含 `config_path`、`desktop_read_path`、`desktop_admin_path`、`warehouse_id`、本机 `origin`、`relay_config_path`、`relay_public_bindings_path` 和 `service_started`。路径指向本机配置目录中的 `0600` 文件。新建家庭时，在云端的受保护环境变量中使用 `relay-family-config.json` 的完整内容作为 `OHA_RELAY_CONFIG`，并按上节初始化空 Relay 卷。该文件含 consumer 凭据，避免通过日志、聊天或仓库传输。

升级使用 `bootstrap-upgrade --source-config "<old_owner.json>" --setup-dir "<setup_dir>"`。传 `--relay-source-config "<old_relay.json>"` 时保留旧卷 ID、队列绑定及凭据，生成兼容家庭 Relay 的配置。未提供旧配置时仅生成供运维合并的 `relay-family-public-bindings.json`，旧队列仍按 1.2 节升级。升级前先备份现有库和配置。程序可卸载用户 LaunchAgents 中明确指向源配置的旧 owner 任务。安装新任务时停用另有标签的旧任务，防止它在下次登录后重新启动。若仍有未受托管的进程持有仓库锁，先关闭该进程后重跑。

带 `--install-launchd` 升级时，命令在卸载旧任务前发布 `0600` 的 `.upgrade-pending.json`，记录升级来源和目标目录。跨目录升级会检查默认设置目录、源配置附近的设置目录、App 已保存的自定义目录及 `OHA_DESKTOP_CONFIG`。旧目录也可用 `--previous-setup-dir "<old_setup_dir>"` 显式指定。首次升级只记录在源仓库仍有效的只读与管理凭据文件证明，并在已验证归属的旧目录写入待就绪标记。工作台暂停载入凭据，重开后仍可恢复升级。若原端口被占用，释放端口后可重试。

重试时，旧文件内容必须与首次保存的证明匹配。旧 Token 若仍有效，可以保留迁移资格。旧 Token 若已撤销，只有轮换记录确认由本轮升级替换，且目标目录中的对应新 Token 仍有效时，才可保留资格。机主撤销该目标 Token 后，重试可以为目标目录重新签发凭据，旧文件的迁移资格随撤销终止。

若数据库已提交轮换但目标文件发布失败，使用同一条 `bootstrap-upgrade` 命令重试。命令验证本轮保留的私有暂存文件和凭据状态，先恢复仍有效的目标凭据，再判断旧路径的迁移资格。目标凭据在重试前已被撤销时，命令清理对应的暂存文件。

绑定证明与双凭据探针通过后，命令在旧目录写入 `0600` 的 `.setup-redirect.json` 并清除待就绪标记。工作台按文件证明跟随指针。显式指定的 `OHA_DESKTOP_ADMIN_CONFIG` 单独解析，只有它所在目录的指针明确绑定该管理文件且内容仍匹配时才跟随迁移。配置缺失、无效或与只读地址不一致时，工作台保持管理权限不可用。

两种模式都支持 `--install-launchd`，使用 `local.openhealthagent.family.owner` 用户级 LaunchAgent。可通过 `--python-executable` 和 `--server-pythonpath` 指定其 Python 和服务代码目录。就绪探针先核对仓库锁及运行时在绑定端口后发布的私有证明，再使用只读凭据检查 `GET /local/v2/status` 的仓库身份和数据库就绪状态，并用管理凭据完成本机信箱鉴权探测。探针通过后报告 `service_started: true`。新建仓库首次就绪失败时卸载本次启动的任务，并报告 `service_started: false`。云端完成配置后，用桌面管理接口 `POST /local/v2/relay/verify` 的认证和信箱状态核对 Relay 仓库身份。

Mac 到 Relay 的 HTTPS 请求使用系统默认证书信任与主机名校验。

## 2. 签发、轮换与吊销桌面凭据（`desktop-read.json` 与 `desktop-admin.json`）

`OpenHealthMac.app` 通过两个独立回环凭据访问守护进程：只读配置（默认 `~/OpenHealthAgentPersonal/setup/desktop-read.json`，协议 `oha-desktop-read-v2`）与本机家庭管理配置（默认 `~/OpenHealthAgentPersonal/setup/desktop-admin.json`，协议 `oha-desktop-admin-v1`）。可通过环境变量 `OHA_DESKTOP_CONFIG` 与 `OHA_DESKTOP_ADMIN_CONFIG` 覆写路径。

执行所有 `mac_admin` 命令前必须**先停止** `health_server.mac_runtime`（持有 `.runtime.lock`）：

```bash
# 1. 只读桌面凭据（desktop-token）
PYTHONPATH=services/health-server python3 -m health_server.mac_admin \
  --config <mac_owner.json> desktop-token issue \
  --output ~/OpenHealthAgentPersonal/setup/desktop-read.json

PYTHONPATH=services/health-server python3 -m health_server.mac_admin \
  --config <mac_owner.json> desktop-token rotate \
  --output ~/OpenHealthAgentPersonal/setup/desktop-read.json

PYTHONPATH=services/health-server python3 -m health_server.mac_admin \
  --config <mac_owner.json> desktop-token revoke

# 2. 本机家庭管理凭据（desktop-admin-token，仅家庭配置支持）
PYTHONPATH=services/health-server python3 -m health_server.mac_admin \
  --config <mac_owner.json> desktop-admin-token issue \
  --output ~/OpenHealthAgentPersonal/setup/desktop-admin.json

PYTHONPATH=services/health-server python3 -m health_server.mac_admin \
  --config <mac_owner.json> desktop-admin-token rotate \
  --output ~/OpenHealthAgentPersonal/setup/desktop-admin.json

PYTHONPATH=services/health-server python3 -m health_server.mac_admin \
  --config <mac_owner.json> desktop-admin-token revoke
```

- `issue` / `rotate` 可选附加 `--origin http://127.0.0.1:<port>`（必须与配置中的 `port` 匹配）。
- `issue` 通过同目录 `0600` 临时文件与原子硬链接创建，不会覆盖已有文件或撤销既有活跃凭据；若目标路径已存在并报占用，请保留原文件，改用新空闲路径执行 `rotate` 或先 `revoke` 后在新路径 `issue`。`rotate` 会原子替换目标文件并撤销同用途全部旧凭据。
- 凭据就绪后启动 Mac 守护进程（该进程同时托管回环 `/local/v2/*`、`/agent/v1/*`、Relay 拉取、管理对账与 Webhook 发送器）：
  ```bash
  PYTHONPATH=services/health-server python3 -m health_server.mac_runtime \
    --config <mac_owner.json>
  ```
- 若需在守护进程停止时离线撤销设备或 consumer 凭据，可使用：
  - `python3 -m health_server.mac_admin --config <mac_owner.json> revoke-device <device_id> <pairing_epoch>`
  - `python3 -m health_server.mac_admin --config <mac_owner.json> revoke-credential consumer <key_id>`

---

## 3. 新增成员、双向扫码绑定新手机与同设备重配

构建并运行桌面端参见 [OpenHealthMac 组件说明](../../apps/macos-openhealth/README.md)。确保同时配置好只读凭据与管理凭据后，打开 `OpenHealthMac.app`，切换至侧边栏 **家庭与管控**（`⌘9`）；`⌘7` 为 Agent 协作，`⌘8` 为同步与审计。

### 3.1 新增家庭成员

1. 在 **家庭成员** 卡片点击 **添加成员**。
2. 填写 **显示名称**（去空白后 1–80 字符）与 **成员标识** `slug`（1–32 位小写字母、数字或连字符，以字母或数字起止，不可重复），点击 **保存**。
3. 顶栏下拉选择器可切换当前查看成员；后续概览、趋势、睡眠、训练、审计与简报归档视图均按所选 `member_id` 严格隔离。

### 3.2 一次扫码连接 iPhone 并授权本人分析

1. Mac 打开「家庭与管控」，选中**这部手机的使用者**，在「连接 iPhone」输入设备名称。默认允许查看近 60 天的活动、身体、心率和睡眠分析，简报关闭。可缩小范围，或关闭「同步并允许这部 iPhone 查看本人分析」只开通同步。点击「生成连接二维码」。邀请 10 分钟有效，含凭据，请勿截图或转发。
2. 在 HealthBridge 选择「扫码加入家庭健康仓库」，按引导选择数据组并完成系统只读授权。扫描 Mac 的二维码，确认同步和查看范围。手机可以缩小分析范围或关闭「同时接收本人分析」以仅同步。点「确认连接并发送回码」。简报仅在两端都同意、全部五组可见且未隐藏评分时可用。
3. 手机自动发送加密回码。两屏显示相同六位数字后，在 Mac 核对手机实际选择的范围，点「数字一致，确认绑定」。若数字不符请放弃本次邀请。在线流程无需复制回码或再扫一次。
4. 手机校验 Mac 的激活凭证后即可同步。选择了本人分析的手机会等待 Mac 开通，收到首份有效摘要后即可查看。分析暂时不可用时 Mac 独立重试，日常同步照常进行。已连接且已开通的设备无需重配。

**信箱不可用时**，可在邀请有效期内将同一份完整回码经可信本地通道导入 Mac，核对六位短码后提交。Mac 确认设备已激活后，在手机上开始同步。Mac 服务重启后需重新生成在线邀请，已生成的回码仍可在有效期内本地提交。已确认的登记在重启后自动对账。旧版服务或手机可使用只同步邀请，升级后按 3.4 独立开通。

### 3.3 已撤销设备保持原 `device_id` 重新配对

1. 在手机 **HealthBridge → 设置 → 断开同步**，保留原 `device_id`、HealthKit 读取位置与首次采集截止时间，请勿选择「清除旧配对」或「删除本机数据」。旧个人配对切家庭前须收齐有效 A2 并排空未确认批次。已采用家庭配对的设备可保留未确认批次等待新代次重投。
2. 若原设备已显示撤销，直接进入第 3 步。确需更换配对时，在 Mac 的原成员设备列表点 **撤销配对**，核对手机后确认，等待状态变为 `revoked`。该操作也会撤销此手机的每日健康授权。登记待确认或失败时可用 **重试同步** 或 **撤销配对**。撤销待确认或失败时点 **重试撤销**。
3. 点击已撤销设备旁的 **重新配对**，沿用原 `device_id` 并生成新的 `pairing_epoch` 与 `upload_secret`。原设备归属同一成员。
4. 在 iPhone 的家庭配对引导页，或从 **设置 → 更新连接信息** 进入家庭配对，扫码或粘贴新邀请，按 3.2 选择授权范围并核对六位短码。手机从已保存的 HealthKit 位置继续读取，家庭设备先前未确认的批次沿用原批次内容在新代次重投。

---

### 3.4 在已配对的 iPhone 查看本人分析

若已在连接时选择本人分析，等待首份有效摘要即可。仅同步的手机可按 [ADR 0013](../decisions/0013-healthbridge-daily.md) 和[每日协议](../../contracts/daily_display_v1.md)独立开通。需先更新家庭 Relay、Mac Owner、MacKeychainBridge、Mac App 与 HealthBridge，保留原配对、卷和凭据。Mac Owner 在运行环境中用 `uv pip install --require-hashes -r deployment/local/relay-mac/runtime.lock` 安装锁定依赖，包含简报纯文本解析所需的 Markdown 解析器。旧版只支持原同步流程。

1. 在 Mac 家庭设备列表中核对成员和手机，点「每日健康」。选组，设置含今天在内的 1–60 天范围，点「生成本人设备授权码」。授权码有效 10 分钟。
2. 在 iPhone「设置 → 扫描 Mac 连接或授权码」或「每日 → … → Mac 分析授权」扫码或粘贴。核对接收范围，生成设备回码。在 Mac 扫描回码或通过可信本机通道导入完整内容，当面核对六位短码，确认开通。不要把授权码、回码、凭据或健康内容写进日志或工单。
3. 刷新授权状态。Relay 确认与首次发布分开，待处理时由 Mac 重试。手机进入每日页查看，回看旧日期时按需拉取历史。Mac 以仓库时区划分日期。手机上看到的本机记录和 Mac 数据截止时间可能不同。简报默认关闭，需双方同意、全部五组可见并且未隐藏评分。
4. 缩小范围或撤权在 Mac 操作，并确认远端处理完成。扩大范围须撤销后重新授权。手机「关闭本机分析接收」只清掉该机接收密钥和缓存，原上传继续。已离线手机最迟在当前包从签发起满 48 小时时停止展示，历史自身上限 72 小时，随当前包一起失效。

仅停用功能时撤销授权即可。若必须回退至不识别新增表的旧版 Relay，先在 Mac 撤销所有分析授权并等远端确认，停止 Relay，使用**新版**管理工具和原配置执行 `python3 -m health_server.relay_admin --personal --root <原队列目录> rollback-daily`。运行锁被占用或仍有有效授权时必须停止回退。工具保留已撤授权的编号和版本审计，移除下行表。再启动旧版，检查原设备可查询已入库回执、重试不重复入库。不要用旧卷快照覆盖现有队列。再次升级时旧授权保持失效。

## 4. iOS「同步健康数据」快捷指令与系统自动化

`HealthBridge` 提供原生 `AppIntents` 动作 **同步健康数据**（`SyncHealthDataIntent`，`openAppWhenRun = false`），无需开启付费开发者账号的后台推送 Entitlement：

1. **前置条件**：手机已完成家庭配对、已授权全部所选 HealthKit 数据组，且未在 **设置** 中开启 **暂停同步**。
2. **配置系统自动化**：打开 iPhone 系统 **快捷指令** App → **自动化** → **+**（创建个人自动化）：
   - 选择触发器（例如 **闹钟 → 当起床闹钟停止时**、**充电器 → 已连接** 或 **特定时间**），建议选 **立即运行**（可选关闭运行前确认）。
   - 添加操作：搜索 **HealthBridge** → 选择 **同步健康数据**。
3. **运行表现与边界**：
   - 手机已解锁且数据可访问时，快捷指令复用主同步锁增量读取 HealthKit 并加密上传至 Relay，全部确认后返回“已完成同步，Mac 已确认入库。”（无新数据时提示“已完成同步检查，暂无可见新数据……”；待 Mac 确认时提示“还有待同步或等待 Mac 入库确认的批次……”）。
   - 若手机处于锁屏或重启首次解锁前，系统受保护存储不可用时直接返回“受保护数据暂不可用，请解锁手机后重试同步。”，不会绕过保护。
   - **免费签名提醒**：使用 Apple Personal Team 签名时，Mac 与 iOS profile 有效期通常约 7 天；`OpenHealthMac.app` 顶栏会展示剩余天数，请在到期前于 Xcode 重新签名安装。

---

## 5. 对接外部常驻 Personal Agent（MCP / CLI / Webhook / 归档）

### 5.1 签发单成员专属 Agent Token

在 `OpenHealthMac.app` → **家庭与管控** 选中目标成员，在 **Personal Agent 凭证** 卡片：

1. 输入 **凭证名称**（如 `openclaw-main`）。
2. Mac 签发卡片中，偏好可用时客户端发送显式 `scopes`，基础为 `read:l1`、`read:l2`、`records:read`；「允许读取本机 Markdown 记忆（`memory:read`）」默认关闭，需显式勾选才授予。「允许写入本机 Markdown 记忆（`memory:write`）」同样独立默认关闭，勾选后才将其加入列表并传 `can_write_memory=true`。如需 Agent 写回 `daily_brief` 与 `monitoring_record`，勾选默认关闭的「允许写入简报与监控记录」（`can_write_records`）；仅在确需原始样本排查时勾选「允许 L3 窄窗口样本读取」（强制单次 `<= 24` 小时、`<= 200` 行）。
3. 点击 **签发成员凭证**。32 字节无填充 base64url 明文 Token 仅显示一次，可点 **复制 Token**、**复制 MCP 配置** 或 **复制 CLI 环境变量** 保存到 `0600` 凭据文件或受控环境注入 `OPENHEALTH_AGENT_TOKEN`。每把 Token 永久绑定单一 `member_id`（客户端传 `member_id` / `device_id` / `warehouse_id` 一律被拒 400）；若需收紧权限，撤销旧凭证后重新签发。

只有偏好不可用、客户端省略显式 `scopes`，或直接调用服务端 API 省略 `scopes` 时，服务端才采用默认集合：`read:l1`、`read:l2`、`records:read`、`records:write`、`memory:read`，并按请求开关调整。`can_write_records=false` 会移除 `records:write`（Mac 卡片默认即传 false），`allow_l3_samples=true` / `can_write_memory=true` 分别加入 `read:l3` / `memory:write`。显式列表只按允许集合和开关校验，不会自动补入未声明的记忆读写权限；历史 Token 不自动扩权。

`allowed_metrics=null` 仍默认核心 13 项，`[]` 全禁；P1 支持显式选择 22 项样本指标白名单，详见[洞察契约](../../contracts/insights_longevity_and_memory_v1.md#p1-schema-v4)。

### 5.2 三种同源接入方式

三种方式背后共用 `/agent/v1/*` 鉴权、成员隔离与逐次 `audit_log` 审计，完整工具对照见 [Personal Agent 接入指南](../../packages/openhealth-agent-skill/README.md) 与 [SKILL.md](../../packages/openhealth-agent-skill/SKILL.md)。

1. **Streamable HTTP MCP（`POST /agent/v1/mcp`）**
   - 端点 URL：`<agent_origin>/agent/v1/mcp`（例如默认本机 `http://127.0.0.1:18789/agent/v1/mcp`，跨主机/容器时须为 `https://...`）。
   - 请求头：`Authorization: Bearer ${OPENHEALTH_AGENT_TOKEN}`、`Content-Type: application/json`。支持 `2025-11-25`（及 `2025-03-26`、`2024-11-05`）单次 JSON 响应模式，不开启 SSE GET 流（`GET /agent/v1/mcp` 返回 405）。
2. **`stdio` MCP（`openhealth-cli mcp --stdio`）**
   - 将 [openhealth-cli](../../packages/openhealth-agent-skill/bin/openhealth-cli)（仅依赖 Python 3.9+ 标准库）加入客户端环境：
     ```json
     {
       "mcpServers": {
         "openhealth": {
           "command": "/path/to/OpenHealthAgent/packages/openhealth-agent-skill/bin/openhealth-cli",
           "args": ["mcp", "--stdio", "--token-file", "/path/to/private/agent.token"],
           "env": {
             "OPENHEALTH_ORIGIN": "http://127.0.0.1:18789"
           }
         }
       }
     }
     ```
     （也可省略 `--token-file`，由受控运行环境直接注入 `OPENHEALTH_AGENT_TOKEN`。）
3. **CLI + `SKILL.md`**
   - 将 `packages/openhealth-agent-skill/SKILL.md` 加载为 Agent Skill，确保凭据文件权限为 `0600`（严禁把明文 Token 写入命令行参数、仓库或模型上下文）：
     ```bash
     export OPENHEALTH_ORIGIN="http://127.0.0.1:18789"
     openhealth-cli --token-file ~/.config/openhealth/agent.token profile
     openhealth-cli --token-file ~/.config/openhealth/agent.token freshness
     openhealth-cli --token-file ~/.config/openhealth/agent.token brief-context --date 2026-11-13
     # 周复盘默认上一个完整 ISO 周，也可显式指定
     openhealth-cli --token-file ~/.config/openhealth/agent.token weekly-review-context --week-id 2026-W49
     openhealth-cli --token-file ~/.config/openhealth/agent.token trends steps --from 2026-11-01 --to 2026-11-30 --grain week
     openhealth-cli --token-file ~/.config/openhealth/agent.token sleep --date 2026-11-13
     openhealth-cli --token-file ~/.config/openhealth/agent.token workouts --workout-type walking --limit 10
     # L3 样本（需 Token 已开启 allow_l3_samples，窗口严格 0 < end-start <= 24h，limit <= 200）
     openhealth-cli --token-file ~/.config/openhealth/agent.token samples steps \
       --start 2026-11-13T00:00:00Z --end 2026-11-14T00:00:00Z --limit 50
     ```

### 5.3 容器、独立用户与跨主机强制 HTTPS TLS 门禁

- **同机回环（默认）**：`agent_listen_host: "127.0.0.1"`、`agent_port: null` 时，Agent 与桌面共用主回环端口；若需与桌面分端口，可设置 `agent_port`（如 `18790`），此时独立监听仅暴露 `/healthz` 与 `/agent/v1/*`，不包含 `/local/v2/*`。
- **容器 / 独立系统用户 / 跨主机访问**：
  - 当 `agent_listen_host` 超出 `127.0.0.1` / `::1`（例如绑定内网地址、Tailscale IP 或 `0.0.0.0` 以供 Docker 容器经 `host.docker.internal` 访问）时，`MacConfig` **强制要求**提供可加载的 `agent_tls_certfile` 与 `agent_tls_keyfile` 绝对路径，否则拒绝启动。
  - 须在 `agent_allowed_hosts` 显式列出客户端访问使用的单值 Host（如 `host.docker.internal`、Mac 局域网 IP 或内网域名），禁止通配符、禁止通过反向代理头扩权。若浏览器类客户端携带 `Origin`，还须配置精确匹配的 `agent_allowed_origin`。
  - 若由受控 HTTPS 反向代理或加密隧道转发到本机回环独立 `agent_port`，应设置 `agent_public_origin: "https://<external-host>"`，签发 Token 生成的配置片段会自动采用该入口。`openhealth-cli` 对非回环（非 `127.0.0.1`、`::1`、`localhost`）地址一律强制要求 `https://`，拒绝明文 HTTP。
  - Agent 运行容器或独立系统用户绝不挂载 `warehouse.db`、密钥目录、`MacKeychainBridge` 或 `desktop-admin.json`。

### 5.4 配置防抖出站 Webhook

在 `OpenHealthMac.app` → **家庭与管控** → **本地防抖 Webhook** 为成员添加通知目标：

- **事件与防抖**：支持 `daily_sync_updated`（有健康事实变化）、`sleep_ingested`、`workout_ingested` 三项入库事件，及 `morning_outlook_due`、`evening_review_due`、`weekly_review_due`、`morning_sync_reminder_due`、`evening_sync_reminder_due` 五项定时原子事件，共 8 项。`batch` 仅为合并外层标记。普通入库防抖时间 `debounce_sec` 默认 `60` 秒（允许 `1–3600`），同窗口内按事件类型合并影响日期并持久化队列，不随 Agent 归档写回触发。定时事件不叠普通防抖、不与入库事件混批：常规窗口内就绪候选使用固定 120 秒收敛；到达或跨过窗口结束时刻 `end` 后、仍早于 cutoff 的兜底路径，以及显式「试运行」（`manual_test`），立即冻结入队，不等待 120 秒。
- **目标 URL 与白名单**：公网/受信任 HTTPS 入口须校验系统证书；若接收端位于本机其他端口或容器内网 `http://...`（不得指向守护进程自身端口或链接本地/云元数据地址），必须先在 `mac_owner.json` 的 `webhook_allowed_origins` 显式加入精确 `scheme://host[:port]`。
- **签名与重试**：勾选 **HMAC 签名** 会生成一次性 32 字节密钥，投递时附带 `X-OHA-Webhook-Signature: v1=<base64url>`（对原始 JSON body 做 HMAC-SHA256）；同一密钥同时提供 Standard Webhooks 的 `webhook-id`、`webhook-timestamp`、`webhook-signature` 头。生成或 `rotate_secret` 轮换时一次性显示 `whsec_` 标准 base64 密钥，请同步到接收端，不公开保存。发送超时 5 秒，遇网络错误、429 或 5xx 至多按 `60`、`300`、`900` 秒重试；投递正文 `oha-agent-webhook-v1` 仅包含 `protocol`、`event_id`、`member_id`、`event_type`、`event_types`、`affected_dates`、`created_at` 元数据，绝不含健康数值或姓名。

Dispatcher 对 2xx 响应体有界读取最多 4096 字节；仅在该上限内收到完整且可解析的 UTF-8 JSON 对象、且 `status="ignored"` 时，即使 HTTP 200 也记为 `failed/reason=receiver_ignored`，不自动重试。其余 2xx（包括超出 4096 字节、非完整 JSON 或不可解析正文）均按接收端已受理记为 `delivered`；关联归档后才是 archived，渠道触达仍需独立回执。定时配置与归档关联见[唯一契约](../../contracts/agent_daily_schedule_v1.md)；Hermes 原生步骤统一见[接入指南](../../packages/openhealth-agent-skill/README.md#mac-host-上的-hermes-原生-webhook-接入)，不以代码合入替代宿主部署核验。

### 5.5 写回 `daily_brief` 与 `monitoring_record` 示例

Agent 须已获 `records:write` 权限。支持 `record_type` 为 `"daily_brief"`（每日简报，默认 `record_key: "default"`）或 `"monitoring_record"`（可用稳定 `record_key` 在同日写入多条专项记录）：

```bash
cat <<'EOF' > /tmp/daily_brief.json
{
  "record_type": "daily_brief",
  "local_date": "2026-11-13",
  "record_key": "default",
  "title": "2026-11-13 每日健康简报",
  "summary_markdown": "今日步数高于 7 日均值，夜间睡眠结构稳定；体脂率今日暂无观测，保留缺项。",
  "payload_json": {
    "steps": 8420,
    "steps_7d_mean": 7150,
    "missing_metrics": ["body_fat_percentage"]
  },
  "model_label": "external-personal-agent"
}
EOF

openhealth-cli --token-file ~/.config/openhealth/agent.token write-record --file /tmp/daily_brief.json

# 写回专项监控记录（同日不同 record_key 独立保存）
cat <<'EOF' > /tmp/monitoring_record.json
{
  "record_type": "monitoring_record",
  "local_date": "2026-11-13",
  "record_key": "sleep-regularity",
  "title": "近 7 日睡眠节律观察",
  "summary_markdown": "过去 7 天入睡时间波动在 35 分钟以内，无连续缺失。",
  "payload_json": {"window_days": 7, "observed_nights": 7},
  "model_label": "external-personal-agent"
}
EOF

openhealth-cli --token-file ~/.config/openhealth/agent.token write-record --file /tmp/monitoring_record.json
openhealth-cli --token-file ~/.config/openhealth/agent.token list-records --limit 10
```

写回内容以 `(member_id, record_type, local_date, record_key)` 幂等 upsert，在 `OpenHealthMac.app` → **Agent 协作**（`⌘7`）以安全白名单结构化排版与原文视图切换只读展示，周复盘另附 12 周基线趋势小多图（遵循 Hide Scores 占位边界）；Agent 建议和简报须严格保持非医疗自我管理边界，不作临床诊断、用药或紧急判断。

定时触发的归档须在 `payload_json.trigger_event_id` 携带对应事件 ID，服务端同事务核对成员、日期、槽位与记录键，关联 run 的 `archived/record_id`；周一合并事件分别关联晨间与周复盘两份归档。既有无此字段写入保持原样。详见[定时协作契约](../../contracts/agent_daily_schedule_v1.md#7-归档关联与-agent-执行)。
