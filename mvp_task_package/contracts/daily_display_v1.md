# 每日健康本人摘要 daily_display_v1

## 一、适用范围

按 [0013](/docs/decisions/0013-healthbridge-daily.md) 补充[家庭协议](/contracts/family_warehouse_and_agent_v1.md)。仅限 relay-mac-family-personal 中本人手机。原家庭配对、上行密钥、A1/A2、旧结果路由开关不变。Mac 负责分析，iPhone 只读本机记录与受保护缓存，历史查询不触发上传与回补。总范围含 D 在内最多 60 天。

睡眠沿用[桌面睡眠归属规则](/contracts/local_desktop_read_v2.md)。iPhone 按设备日历读取所选日及前后各一天的可见分期，按每次醒来日期筛选，时间线分别列出每次入睡与醒来。Mac 按记录的时区偏移计算。同一组记录在相同日界下的时长应一致。跨时区查看时两端的本地日期可能不同。

家庭 Mac 升级后由每日摘要发布任务检查一次历史睡眠。归属变化时，按成员重算原日期、醒来日和依赖它们的日周摘要与基线，更新发布输入版本。重算与 `schema_version` 中的 `sleep_wake_day_v1` 数据更新标记在同一事务提交，失败可重试。仍在授权范围内的变化沿用现有加密发布和历史引用流程。原始记录、已归档的简报及同步回执保持不变。

## 二、授权到一台已配对的手机

### 2.1 兼容现有配对

新连接和同设备重配采用[家庭协议的单次扫码流程](/contracts/family_warehouse_and_agent_v1.md#oha-family-pair-v2-一次扫码连接)。Mac 默认提出 60 天的活动、身体、心脏与睡眠数据，简报默认关闭。手机可以收窄范围或仅同步。Mac 当面核对一次完整回码，配对生效后独立登记授权。授权在手机收到首份有效摘要后才显示为可用。离线缓存仍为 48 小时。

已有活动配对继续使用下面的独立流程，保留原上行密钥和代次。

1. **Mac 发起。** 在已登记的本人设备旁打开“每日健康”，生成本人设备授权码。Mac 展示一次性二维码，包含 `protocol=oha-daily-offer-v1`、10 分钟到期时间、随机 `grant_id`、原 Relay origin、仓库、成员、设备、配对代次、独立 Mac 验签公钥与 ID、拟授权的范围。只在双方本地传递。Mac 记下待确认邀请。手机逐项与自己已保存的真实身份比对，展示接收范围，用户确认。
2. **手机回码。** 在独立 Keychain 项生成 X25519 摘要接收密钥。回码包括 `protocol=oha-daily-response-v1`、`grant_id`、完整邀请 JCS 摘要、原设备和代次、原设备签名密钥 ID、新接收公钥及 ID、同意范围和持有证明。沿用原设备 Ed25519 身份证明机制，仅签专用的 `OHA-DAILY-DEVICE-v1\n` 前缀加不含证明字段的规范回码。Mac 从现有活动配对取验签公钥，不信任回码自报的设备公钥。同意范围只可缩小。
3. **核对与开通。** Mac 从同场二维码或可信本机导入读取完整回码，按家庭协议对完整回码计算六位短码，双方当面核对。Mac 验签、核对未过期且未消费的邀请、配对归属和授权范围，持久记录待登记操作，向 Relay 发管理签名请求。相同回码重试复用原记录。手机在首份与本次授权吻合且验签解密通过的 `current` 到达前显示“等待 Mac 开通”。失败可取消重试。
4. **升级与轮换。** 原手机已离线、身份不匹配或密钥缺失时不启用此能力。换接收密钥、签名密钥、扩大权限或重新开通时发起新授权，撤销旧授权后再启用，旧授权 ID 永不复活。完整配对换代继续遵循原家庭协议。非本机可信通道不接受新密钥。首版不改现有在线配对信箱。

这一步会增加一次双向确认。若 Mac 无摄像头，可在可信本地通道导入完整回码。相比将结果字段塞进旧邀请，它可以独立回退。首次解密成功才表明手机持有接收私钥。真机扫码与 Keychain 联调状态见[验收记录](/docs/STATUS.md)。

### 2.2 授权与撤权

- Mac 的本机管理入口沿用 `desktop_admin`，凭活动配对解析成员并维护每设备的允许组、历史天数、是否允许简报及更严格的强制隐藏策略。手机无权用 URL 或请求体选择成员。授权默认关闭。推送给 Relay 的授权不含成员、指标、偏好或简报开关。
- Relay 以 `(warehouse_id, device_id, pairing_epoch, grant_id)` 为边界，同一配对代次只有一个活动授权。绑定 Mac 摘要验签公钥和密钥 ID、手机摘要接收密钥 ID，以及单调递增的 `policy_version`。成员与实际策略留在端侧。旧 upload 凭据只能在活动授权匹配时读取该设备的摘要密文。操作者无法借此获得其他设备的密文。
- **收窄权限。** Mac 先持久停发旧任务，递增策略版本，发签名管理命令。Relay 原子更新版本、清空两份旧密文、记录防重放状态，确认后 Mac 只重发裁剪版。无需扩大授权的变更可在原范围内完成。未确认显示“远端处理待确认”，禁止报告撤权完成。迟到的旧发布必须失败。
- **关闭功能。** 单独撤销摘要时上传继续。完整配对撤销、成员删除或换代时，派生授权也随之终止。Relay 在原撤权事务中拒绝读取、逻辑删除两份密文、保留撤销标记。手机本地断开、清除数据、确认撤权或换绑即清除密文、内存和相应下行密钥。完全离线的设备无法当场得知远程撤销，原签名期限是残余窗口。未送达的撤销命令由 Mac 持久重试。
- **仅在手机修改显示。** 关闭某一读取组或切换隐藏评分立即生效。去掉可反推禁用指标的因子、复合分析、图和文字，无法安全拆分时隐藏整块。手机本地选组不会自动改写 Mac 的发布授权。希望停止对应数据离开 Mac 时，须在 Mac 管理入口收窄授权。本机显示开关不得覆盖 Mac 的强制隐藏策略。

## 三、接口、签名和缓存规则

### 3.1 最小接口

仅在支持该能力的家庭配置注册下列路径，复用 [Relay](/services/health-server/health_server/relay_api.py) 既有 HTTPS、严格原始路径、无 query、无重定向、无压缩、拒绝重复字段和请求头、固定错误体与 `Cache-Control: no-store`。GET 为空体。

| 方法与路径 | 身份与输入 | 成功结果 |
| --- | --- | --- |
| `POST /relay/v1/admin/daily` | Mac 管理密钥签名，命令 `enable`、`restrict`、`revoke` | 200，回显请求绑定和实际授权状态。仅控制权限 |
| `POST /relay/v1/daily/publish` | Mac 的仓库 consumer 请求鉴权，另验每个摘要的专用签名。请求为 `{current, history}`，后者允许 null | 200，返回 `{grant_id, policy_version, revision, current_sha256}`，Mac 必须与原请求比对 |
| `GET /relay/v1/daily/current` | 由 upload 凭据和活动代次确定唯一授权，手机不传目标 ID | 200 原始规范信封，已授权而暂无有效发布返回 204 |
| `GET /relay/v1/daily/history` | 同上，且当前有效的 `current` 必须引用对应 `history` | 200 原始规范信封。无可用历史返回 204 |

管理命令沿用[家庭管理协议](/contracts/family_warehouse_and_agent_v1.md)的管理员签名头、时间窗、nonce 和幂等请求 ID，签名前缀独立为 `OHA-DAILY-ADMIN-v1\n`。固定字段为 `protocol=oha-daily-admin-v1, action, request_id, nonce, issued_at, warehouse_id, device_id, pairing_epoch, grant_id, policy_version`。仅 `enable` 再带 `daily_signing_key_id, daily_signing_public, daily_recipient_key_id`。从 1 启用，收窄必须比已有版本高，撤销必须能终结尚未送达的启用并留下墓碑。重试沿用请求 ID，刷新 nonce 和时间，核对去掉两者的规范命令摘要。不得通过重放原启用命令重新激活。

对 `enable`、`restrict` 和 `revoke`，管理响应至少回显 `request_id, warehouse_id, device_id, pairing_epoch, grant_id, policy_version, status`。Mac 逐项校验，超时或不匹配保持待对账。授权已撤销或版本较新时重复旧操作只返回现状，不降级。

发布和读取按[现有 HTTP HMAC 鉴权](/contracts/post_p6_ciphertext_relay.md)绑定凭据、方法、精确路径、时间、nonce 和原始请求体摘要。鉴权后在读写事务内复查配对和授权。HTTP 成功回包不能代替手机对 Mac 签名的校验。

| 状态 | 客户端处理 |
| --- | --- |
| 200 同版本同字节 | 无变化，不重置有效期。每次仍检查签名期限、授权版本和日期 |
| 204 | 当前无可用结果。清除对应旧展示，当前包失效时连同历史一起停止展示。无未发布原因的证明时不猜测是过期还是尚未生成 |
| 400、413、415 | 请求格式、体积或编码错误。停止原样重试，保留可定位的错误类别 |
| 401、403 | 凭据校验失败或本人授权不可用。暂停展示并清缓存。仅明确撤权才移除绑定，临时时钟偏差不能误删上行配对 |
| 404、405 | 旧 Relay 不支持或路径不匹配。回到本机记录，保留上行，禁止尝试旧 `/result`。不能凭普通 404 确认撤权 |
| 409 | 重放、版本冲突、引用不匹配。区分请求 nonce 重试与业务版本冲突，后者由 Mac 对账，不能盲目覆盖 |
| 429、507、5xx 或断网 | 让位于上传和回执，遵守退避。只保留仍然有效且未被新策略撤下的缓存。Mac 保留未发送的最新工作 |

### 3.2 两份信封

格式复用项目 [relay_crypto.py](/services/health-server/health_server/relay_crypto.py) 和 [Swift CanonicalJSON](/packages/relay-security/Sources/RelaySecurity/CanonicalJSON.swift) 的基础能力。使用 [RFC 8785 JCS](https://www.rfc-editor.org/rfc/rfc8785.html)、[RFC 9180 HPKE](https://www.rfc-editor.org/rfc/rfc9180.html) 的 X25519 / HKDF-SHA256 / ChaCha20-Poly1305 套件及 [Ed25519](https://www.rfc-editor.org/rfc/rfc8032.html)。私钥分别留在端侧 Keychain，和 A2、管理、上行加密密钥隔离。密钥 ID 使用小写 UUID，二进制值为无填充 base64url。时间使用 Unix 秒，版本为正安全整数。

```text
header = {protocol, suite, warehouse_id, device_id, pairing_epoch, grant_id,
          daily_signing_key_id, daily_recipient_key_id, policy_version,
          slot, revision, issued_at, expires_at, history_ref}
unsigned = {header, enc, ciphertext}
envelope = {header, enc, ciphertext, signature}
AAD = JCS(header)
info = UTF8("OHA-DAILY-HPKE-v1\n") || AAD
signature = Ed25519.Sign(daily_signing, UTF8("OHA-DAILY-ENVELOPE-v1\n") || JCS(unsigned))
```

- `protocol=oha-daily-v1`，`suite=x25519-hkdf-sha256-chacha20poly1305`。前缀内的 `\n` 为单个 LF。每份新信封使用新 HPKE 上下文，明文为规范 JSON。先生成历史信封，再对其完整 JCS 字节计算 SHA-256。当前信封的 `history_ref` 为 `{revision, sha256}` 或 null，哈希采用小写十六进制。历史信封自身的 `history_ref` 必须为 null。签名覆盖完整的密文和引用。
- 设备、槽位、授权、版本、发布与到期时间属于投递元数据。Relay 可以观察请求时序、长度、设备关联和历史是否变化。具体健康日期、成员、指标、源数据截止、分析生成时间和文字仅在密文内。平台可能从元数据推断使用规律，不承诺匿名。HPKE 本身不负责[防重放和隐藏长度](https://www.rfc-editor.org/rfc/rfc9180.html#section-9.7)，因此单独校验签名、代次、授权版本与持久版本记录。
- 每个授权下两个槽位独立递增，换策略也不往回计数。Mac 先持久化待发原字节和版本，网络重试复用原字节。相同版本不同字节返回 409。Relay 和 iPhone 在清理过期密文后仍保留最高策略版本及每个槽位的最高版本和密文摘要，防止恢复旧值。收到经认证的更高策略版本时，先撤下全部旧策略的缓存。版本状态丢失时停止展示并重新开通，禁止自动把旧数据当第一版。

### 3.3 发布必须原子完成

| Mac 发布的内容 | Relay 在一个事务中执行 |
| --- | --- |
| `current` 引用已有历史，`history=null` | 校验版本、授权、旧历史摘要和有效期，只替换当前包。典型情况为晚报归档 |
| 同时提供两份且引用一致 | 两份都通过验签与授权检查后一起替换。中途失败全部回滚。典型情况为跨日、删除或历史回补 |
| `current.history_ref=null` 且 `history=null` | 清掉历史并发布当前包。正文须区分无授权、无数据、待补齐、更新失败。旧历史不得继续混用 |
| 引用不匹配、跨设备或代次、旧版本、缺少必需信封 | 拒绝整次发布，不得改动上一份有效结果。授权收窄后已失效内容不得恢复 |

`current` 永远是入口。历史无需单独版本查询。若在两次 GET 之间恰好换版，手机丢弃不符的历史结果，合并为一次新的当前包检查，仍不一致就显示“历史更新中”。不并发拉取几十天，也不在切换日期时触发回补。

### 3.4 明文投影与终端处理

| 数据 | 仅允许的展示内容 |
| --- | --- |
| 根对象 | `schema=daily_projection_v1, member_id, as_of_date, timezone, algorithm_version, hide_scores_mode, days, week_rows`。当前包另需给出历史可用状态。成员仅用于解密后的本地复核，不能用于指定查询对象 |
| 日行 | `local_date, generated_at, input_as_of` 及各卡片的结构化结果。当前包仅一行 D，历史包在 D−59 至 D−1 内严格递增且唯一。没有事实可保留空状态，不把缺测变成零 |
| 准备度和睡眠 | 状态、基线档、动作档、可选分数、7 日小图、可见因子及覆盖、睡眠维度、建议入睡窗。不附原始生理序列 |
| 趋势与训练 | 六维的水位、方向、比较值、覆盖、支柱和改进项。训练仅给可关联本机的训练标识、区间分钟、负荷及其覆盖状态。无法可靠匹配的训练不下发明细 |
| 周进度 | Mac 计算的本周截至 D 与上周累计、使用的目标标准。重复使用的日明细放入 `week_rows`，每个允许的日期最多一次。手机只按日期选取已授权行，不重算达标或趋势。窗口可用更早输入，超出允许回看的逐日明细不传 |
| 简报 | 授权后按日期和时段各最多一条，标题最多 96 UTF-8 字节，纯文本短摘 512 字节，保留归档时间。按完整字符和句子生成明确标注的摘要。无合规短摘时留空，不传整份 Markdown、记忆或模型上下文 |

Mac 在打包前按允许指标投影，隐藏模式调用现有 `apply_hide_scores_projection` 后再按移动端白名单组装，检查新增图表和摘要文字。禁传原始样本、来源清单、家庭成员列表、调试信息、原始基线输入、数据库或 Agent 凭据。被收窄的指标不得通过综合分数、周明细、关联训练和旧文本再次暴露。纯文本无法逐指标可靠裁剪，范围不匹配时整条收起。

手机按响应体上限流式收取，检查固定结构、绑定和签名后解密，核对成员、版本、时区、日期、历史引用、当前组和隐藏策略。`current` 与 `history` 的仓库、设备、授权、策略版本、数据归属日界、时区及算法版本必须相符。签名失败的输入不展示、不覆盖有效缓存。缓存按授权隔离，仅持久化密文和必要的防回退信息。原子替换前复查设备仍有效。退后台遮挡界面，受保护数据不可用时停止查询、释放内存明文。遵守 [ADR 0012](/docs/decisions/0012-ios-event-driven-background-sync-v1.md) 的 Class A 保护，不进入备份、系统快照及日志。

## 四、更新、超限与离线

### 4.1 谁触发更新

1. Mac 在原业务事务内登记需要重算的成员、影响日期和输入版本。事实入库、历史更正与删除、授权或成员偏好变化、被许可的简报归档、仓库时区跨日都可触发。计算和网络发送在提交后异步执行。生产者可在 A2 之前或之后发布，手机也可能先看到分析后看到 A2，均不改变 Outbox。
2. 同一成员的变更合并，短事务读共同输入，事务外调用既有分析代码。今天加 59 天的完整 30/90 天双窗最多需要 179 天输入，仍按实际覆盖降级。遵守 [Mac 只读快照](/services/health-server/health_server/mac_store.py) 的查询期限，不在一次事务里逐日重复读 120 天。发布前核对输入版本和授权版本，发生变化则取消过时工作。入库回执、撤权与上传优先。
3. 依据每份结果实际依赖的日期决定更新范围。历史简报归档需要更新历史。今天的晚报只更新当前包。补录、跨日和训练更正可能同时影响两包。发布与更新分别标注 `issued_at` 和 `generated_at/input_as_of`，续签不能让旧数据看起来更新了。
4. iPhone 进入每日页、回前台、用户刷新、可见时新 A2 到达，合并为单次检查。每日页持续可见时可随现有前台检查机会刷新，相距至少 60 秒，手动刷新合并在途请求。历史只在选中旧日期且引用变化或未缓存时下载。暂停同步就停止新下载，关闭页面后停止周期性检查，不增加后台轮次。

### 4.2 硬期限和保留

| 对象 | 期限或上限 | 处置 |
| --- | --- | --- |
| `current` | 自 Mac 签发起 48 小时（172800 秒） | 当 `now >= expires_at` 时两包均不可展示。活跃授权且仍在运行的 Mac 在跨日或到期前按需重发，健康数据截止时间保持真实 |
| `history` | 自该份历史签发起 72 小时（259200 秒） | 必须同时满足自身有效、当前包有效且引用一致，实际可用期限取二者更早者。到期前随跨日或一次合并刷新替换。当前包过期后不得单独拉取 |
| Relay 保留 | 每设备最多一份当前、一份历史 | 过期请求现场拒读，周期清理。新版本提交即替换旧密文，撤权直接清空。最长 72 小时只针对单份历史密文，持续授权时新版本仍可包含同一历史日 |
| 手机缓存 | 上限由签名期限和授权决定 | 收窄、换绑、撤权、超期时失效。设备处于飞行模式也在显示前、跨日和到期时重检。时钟异常回退时暂停展示直至重新确认。不能由下载时间自动续期 |

**时效校验。** 按 Unix 秒计算 `ttl = expires_at - issued_at`，要求 `0 < ttl <= 对应上限`，与自然日和时区无关。Mac 签发新版本时写入新期限。Relay 和手机拒绝签发时间超前 300 秒以上或 `now >= expires_at` 的信封，时钟容差不延长到期时间。历史实际截止为 `min(current.expires_at, history.expires_at)`，不能单独凭 72 小时的历史包延长访问。续签必须是 Mac 签发的新版本，仍保留原始分析截止时间。

**撤权。** 手机收到撤权或本机断开即停止展示。设备始终离线、尚未知晓远程撤权时，最多可继续访问到原签名截止，不能从撤权时再算 48 小时。完全离线且系统时钟不可信时无法证明绝对撤权时刻。一次撤权不能追回已读或另存的内容，逻辑删除也不等于卷快照、WAL 或平台备份物理擦除。

**离线举例。** 12 月 15 日 08:00 签发的完整 48 小时授权，12 月 16 日 08:00 首次下载，12 月 17 日 08:00 整失效。若历史包先到期，只收起历史。当前包到期则两包都停止展示，本机 HealthKit 记录不受此期限影响。

**跨日举例。** 手机从 12 月 15 日跨到 16 日，Mac 仍离线。先显示 16 日本机记录，16 日分析提示等待更新。15 日的有效旧包只可作为 15 日结果。16 日新包一旦接收，就按它的历史引用重建可访问日期集合。用户旅行时按摘要归属日匹配，必要时标明仓库时区。

### 4.3 容量预算

| 路径 | 解密后明文上限 | 含 base64url 和签名的 HTTP 正文上限 |
| --- | ---: | ---: |
| 当前包 | 32 KiB | 48 KiB |
| 历史包 | 512 KiB | 704 KiB |
| 两包联合发布 | 各自检查 | 768 KiB |
| 新管理命令与发布回执 | 无健康正文 | 8 KiB |

仅给新路径配置限额。当前 [Relay 路由](/services/health-server/health_server/relay_api.py)的普通控制体限 8 KiB，[手机 HTTP](/packages/relay-security/Sources/RelayPhone/PhoneRelayHTTP.swift) 的默认响应限 16 KiB。沿用旧值会挡住历史。不要全局放宽控制路由和旧结果通道。[Swift JCS](/packages/relay-security/Sources/RelaySecurity/CanonicalJSON.swift) 当前有 1 MiB 的输入限制，单包和联合体均低于该值。

- 手机先按实际收到的字节计数，再按密文解析和明文长度分别限额。禁止仅信 `Content-Length`。签名、解密、解析在主线程外完成，使用按需加载。手机一次只处理一份历史，结果回到页面前再次核对请求日期、权限和当前版本。
- Mac 在网络发送前做体积检查。历史包超限时可继续发布今天，并标明“历史更新失败”。若原历史仍属同一日界、同一权限且没有删除或更正待生效，可继续引用有效旧包并显示旧截止。否则清掉旧引用。**不静默截断日期或训练**。当前包自身超限则拒绝发布并提示，先前遭撤销的内容不可恢复。若真实机型测量显示经常超限，再评估按周分块。
- 按三台设备估算，两个槽位的正文上限合计约 2.20 MiB，不含 SQLite 写放大和 WAL。全卷单列 4 MiB 活跃下行密文预算。发布前检查替换后的净占用与临时写开销，保留原上行与回执所需空间。压力下先停历史并退避，不驱逐有效上传。现有每设备 upload 和每仓库 consumer 限流保持不变，沿用 429 退避。服务端对下行业务单独限制并发，避免占满现有四个请求位置。新增路由不占 iOS 后台同步的单轮预算。


## 五、端侧字段

所有标识为规范小写 UUID，时间戳均为整数 Unix 秒，日期为 YYYY-MM-DD。授权范围 `scope` 包含 `groups`（activity、body、heart、sleep、optionalEnhanced 的非空升序子集）、`days`（1–60）、`briefs`（默认 false）和 `hide_scores`（布尔）。有效范围取双方交集，强制隐藏取并集。以下为固定字段，省略号仅表示嵌套对象的内容。

- 邀请 `protocol, grant_id, expires_at, relay_origin, warehouse_id, member_id, device_id, pairing_epoch, daily_signing_key_id, daily_signing_public, scope`。
- 回码 `protocol, grant_id, offer_sha256, device_id, pairing_epoch, device_signing_key_id, daily_recipient_key_id, daily_recipient_public, scope, proof`。新接收公钥由原签名绑定，首次成功解密确认接收能力。短码取回码 JCS 的 SHA-256 前 8 字节大端整数模一百万，补零到六位。设备签名不证明已收到密文。
- 管理响应 status 为 active 或 revoked。授权版本单调增加。Relay 缺少活动授权时返回 403，无匹配设备凭据返回 401。手机不以 403 单独认定永久撤权。
- 两个根对象均含 `scope` 和 `history_status`（available、disabled、empty、pending、failed）。前者为 Mac 当前许可。日行字段为 `local_date, generated_at, input_as_of, readiness, sleep, trends, workouts, week, briefs`。前两项分析和 week 可空，后三类列表缺测为空数组，input_as_of 可空。禁止用签发时刻冒充数据截止。
- readiness 包含 status、action_label、action_tier、overall_baseline_tier、score、factors 和 series。factor 仅含 key、label、value、unit、days、baseline、band。key 为稳定指标标识，days 是有效基线天数，baseline 为 Mac 计算的平时参考数值，band 是 Mac 给出的偏离档位文字。观测或基线不足时对应数值、偏离档位置 null，手机不得补算。series 只含 date、score。sleep 仅含 efficiency、debt_hours、regularity、interruptions、bedtime。trends 每项仅含 key、label、level、direction、recent、previous、unit、recent_days、previous_days。workouts 每项仅含 external_uuid、zones（五项分钟数）、load、acwr。数值或描述缺失可为 null。briefs 每项只含 slot、title、summary、archived_at。
- week 含 current、previous 两组累计和 sleep_target_minutes、steps_target。每组累计包含 sleep_nights、step_days、zone_minutes、strength_count。week_rows 每行加 local_date。各项未覆盖或目标未设置可空。更早的输入只可用于聚合，禁止以图点或逐日明细越过授权日期。
- 睡眠维度需 sleep，训练分析和有氧区间需 activity 与 heart。准备度至少需 heart 与 sleep，六维趋势需全部四个核心组。分析用到的增强指标在本机被关闭时，依赖它们的综合结论整体隐藏。简报内容无法可靠分组裁剪，须双方单独开启、全部五组可见且未隐藏评分。隐藏评分时 score 为 null，series、factors 和 briefs 为空数组，不输出可反推分数的数值和图，睡眠效率和睡眠债也置空。更严格的许可立即生效。

## 六、家庭 Mac 本机管理

[本机管理](/services/health-server/health_server/mac_daily.py)沿用家庭桌面 `desktop_admin` 权限，仅接受 POST。下表中的路径以 `/local/v2/daily/` 为前缀。原手机与 Mac 的配对负责确定设备和成员，客户端不能另选成员。

| 路径 | 请求字段 | 结果 |
| --- | --- | --- |
| `offers` | `device_id, pairing_epoch, scope` | 201，返回 `offer` |
| `confirm` | `grant_id, response, confirmation_code` | 校验回码和六位短码，202 待登记，已生效的相同确认返回 200 |
| `restrict` | `grant_id, scope` | 仅可收窄，202 等待 Relay 确认，未改变范围可返回 200 |
| `revoke` | `grant_id` | 202 等待撤权，已撤权返回 200 |
| `status` | `device_id, pairing_epoch` | 200，返回 `status, grant_id, policy_version, scope, offer`，已有记录时另含 `publication` |

本机状态为 `disabled, offered, pending, active, revoking, revoked`。发布状态 `waiting, ready, failed` 与管理回执分开。Mac 在家庭库中维护 `mac_daily_grants`、`mac_daily_ops` 与 `mac_daily_dirty`。Relay 首次登记时创建 `daily_grants`。停用和旧版回退步骤见[运行手册](/docs/deployment/family_warehouse_and_agent_runbook.md)。
