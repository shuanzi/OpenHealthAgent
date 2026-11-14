# 密文中转协议 v1：合成验证合同

适用决定为 [0005](/docs/decisions/0005-railway-ciphertext-relay-mac.md)。本文是已批准的协议基线；各包实现及实测范围见 [STATUS](/docs/STATUS.md)，不能仅据设计文字宣称验收通过。仅单人自用、一个逻辑 Mac 仓库、合成数据和一次性测试密钥，零模型调用。旧 mobile ingest、RW3 Webhook 和 RW4 云仓库 API 不因此改变。

## 1. 身份、数据与确认

| 名称 | 含义与生命周期 |
| --- | --- |
| warehouse_id | Mac 仓库创建时生成的 UUID；重建新仓库必须换 ID，不以相同地址冒充原仓库 |
| device_id | 手机安装身份的随机 UUID，不使用姓名、账号或硬件序列号 |
| pairing_epoch | 经本机人工验证的配对代次 UUID，绑定上述双方和公钥集合 |
| batch_id | 不可变逻辑批次 UUID；网络重试、队列过期重新加密时保持不变 |
| envelope_id | 每次新的加密信封 UUID；同信封网络重试不变，过期后重加密必须换 ID |
| envelope_sha256 | 规范信封字节的 SHA-256；只描述密文，不将明文健康 payload 的摘要外传 |
| A1 | relay 已可靠保存密文的收件确认；不是健康事实入库确认 |
| A2 | Mac 可靠提交后签发的入库回执；手机独立验签成功才可释放批次正文 |

传输为 at-least-once。业务幂等以 warehouse_id、device_id、batch_id 为键，跨 envelope 和配对代次重试仍须核对原批次内容一致；pairing_epoch 另用于授权，不得靠换代次绕开去重。Mac 在 SQLCipher 内保存 batch 字段的 JCS 字节摘要（不含外层代次和信封字段），内容冲突拒绝，不覆盖已入库事实。

队列不是权威健康仓库或备份。分析结果完成状态、健康样本日期、指标、数量和原始 UUID 不进入云端外层元数据。

## 2. 密钥与配对

| 材料 | 持有者与用途 | 存储要求 |
| --- | --- | --- |
| Mac SQLCipher key | 仅 Mac；保护本地事实、任务与审计 | 32 字节安全随机，Keychain；不进 env、argv、配置文件、镜像或云端 |
| Mac HPKE 私钥 | 仅 Mac；解密手机信封 | X25519，Keychain；对应公钥和 key_id 经配对钉住 |
| Mac 回执签名私钥 | 仅 Mac；签发 A2 | Ed25519，独立于加密与 DB key；公钥钉在手机和 relay |
| iPhone 设备签名私钥 | 仅该手机；证明密文来源 | Ed25519，独立 Keychain 项；公钥钉在 Mac 和 relay |
| upload HMAC key | iPhone 与 relay；上传/查本设备回执 | 每设备、每代次独立，手机 Keychain；relay 只接受预登记作用域 |
| consumer HMAC key | Mac 与 relay；领取/提交回执 | 与 upload、worker 凭据不同；Mac Keychain，relay 绑定单一仓库 |
| 本地 worker token | Mac server 与 worker；聚合/任务 API | 独立本机凭据，不授予 relay、原始库或密钥权限 |

密钥全部由系统安全随机源生成，key_id 是随机标识，不由秘密派生。Keychain 禁止同步/迁移，按设备可用的保护等级保存；锁定、首次解锁前或访问控制拒绝时暂停相关操作，不回退文件/明文。X25519/Ed25519 按软件密钥存储评估，不能宣称由 Secure Enclave 提供不可导出保护。具体访问控制、iOS 17 和目标 macOS 兼容性须在 RM1 验证。 这里的锁定指 Keychain／受保护数据不可用；macOS 图形锁屏与该状态不保证同步，不能把屏幕标记当作 SecItem 拒绝的保证。RM1 验证原生存取、隔离、删除和错误传播；Mac 运行服务停止领取、关闭仓库及条件恢复由 RM3 验收。[Apple Keychain 指南](https://developer.apple.com/documentation/cryptokit/storing-cryptokit-keys-in-the-keychain)

配对是双向的本机可信操作：Mac 展示包含协议版本、relay origin、warehouse_id、pairing_epoch、加密公钥和回执公钥的 QR/指纹；手机核对并保存，再向 Mac 以可信本地方式回传 device_id 和签名公钥。relay 的凭据与公钥绑定由受控管理流程登记，不开放公网注册 API。仅从 relay 下载公钥或首次请求自动信任公钥不构成配对。

变更 relay origin、仓库、代次或公钥必须重新验证，拒绝 HTTP 重定向、自动更换接收方和未知算法降级。平台管理 token 不分发给手机/拉取代理，不参与业务鉴权。

首轮不实现在线 DB 换钥、自动端到端换钥或备份恢复。正常计划换钥须停收新批次，核实手机未确认 Outbox 已清空及旧信封收敛，再建立新代次；仅“云端队列为空”不够。旧密钥不得在未确认批次仍依赖它时自动删除。鉴权凭据可以独立撤销/更换，不改变批次归属或正文密钥。

私钥丢失、设备丢失或密钥疑似泄露时先撤销对应授权并暂停，不继续自动 drain。仍持有受保护原始批次的手机可在显式核实目的仓库后重新配对、重新加密；不得自动复活已撤销设备，也不得通过同名新仓库绕过队列归属。Mac DB key 丢失不提供历史恢复承诺；新仓库与待发送手机数据如何处置需明确说明。端到端密钥泄露不因删除云队列而自动恢复安全。

撤销 HMAC 和设备公钥在 relay/Mac 各自持久保存并同事务写脱敏审计，断网期间不能宣称已同步撤销。Mac 本地撤销表在入库前复核，relay 撤销只负责阻止新的 API 操作。完整撤销以两端落实为准；手机丢失时同时在 Mac 撤销设备公钥，不能只操作云端。

## 3. 信封和签名格式

v1 固定采用 HPKE base mode：DHKEM(X25519, HKDF-SHA256)、HKDF-SHA256、ChaCha20Poly1305；KEM/KDF/AEAD 标识分别为 0x0020/0x0001/0x0003。每个新信封创建新 HPKE 上下文，只 seal 一条消息；不手工构造 nonce，不复用封装随机数。实现使用维护中的库和标准向量，RM1 未通过互操作不得自行更换算法。[RFC 9180](https://www.rfc-editor.org/rfc/rfc9180.html)、[Apple HPKE 套件](https://developer.apple.com/documentation/cryptokit/hpke/ciphersuite)

HPKE base 不认证发送设备，因此外层另加 Ed25519 签名。签名和回执采用 [RFC 8032](https://www.rfc-editor.org/rfc/rfc8032.html)，结构化字节采用 [RFC 8785 JCS](https://www.rfc-editor.org/rfc/rfc8785.html)。协议外层只允许下列字段，拒绝重复 JSON key、未知字段、浮点数及不规范编码；UUID 为标准小写连字符形式，key_id 同样使用 UUID。二进制均为不带填充的 base64url。

| 结构 | 固定字段 |
| --- | --- |
| header | protocol = oha-relay-v1；suite = x25519-hkdf-sha256-chacha20poly1305；warehouse_id、device_id、pairing_epoch、batch_id、envelope_id、recipient_key_id、device_signing_key_id |
| unsigned_envelope | header、enc（HPKE 封装公钥，32 字节）、ciphertext（包含 AEAD tag） |
| envelope | unsigned_envelope 的三个字段，加 signature（设备 Ed25519 签名，64 字节） |
| 加密 plaintext | warehouse_id、device_id、pairing_epoch、batch_id、batch；batch 沿用根 [OpenAPI](/contracts/openapi_mvp.yaml) 的 IngestBatch 字段和 schema，含原始稳定批次 ID；plaintext 整体使用 JCS 编码 |

HPKE info = UTF8("OHA-RELAY-HPKE-v1\n") || JCS(header)，AAD = JCS(header)。设备签名消息 = UTF8("OHA-RELAY-ENVELOPE-v1\n") || JCS(unsigned_envelope)。envelope_sha256 为 JCS(envelope) 字节的 SHA-256 小写 hex。实际 HTTP body 必须为相同 JCS 字节；HMAC 签原始 body，不先解析再重写。

Mac 先核验已登记设备/代次、签名、收件 key_id 和长度，再解密、验证内外身份及批次 ID 一致，最后检查健康 schema。健康时间、样本标识、数量和内容只在加密层内；不为方便诊断复制到外层。relay 可验证签名与字段约束，但没有健康 schema 解码职责。

### A2 格式

receipt_body 固定包含 protocol = oha-relay-receipt-v1、status = durably_committed、warehouse_id、device_id、pairing_epoch、batch_id、envelope_id、envelope_sha256、receipt_key_id、commit_id。commit_id 是 Mac 首次提交该逻辑批次时持久生成的 UUID，不包含健康内容。receipt 为 receipt_body 加 signature；签名消息为 UTF8("OHA-RELAY-RECEIPT-v1\n") || JCS(receipt_body)。

CryptoKit 对同一消息的 Ed25519 签名可含随机性；互操作核验签名有效性与签名正文，而不要求两次签名字节相同。手机必须持久保存首次生成的完整信封字节用于同 envelope_id 的重试，不能重新签名改变 envelope_sha256。Mac 回执重发须保留已签回执，或让接收端在验签后按完整绑定字段及 commit_id 判定等价，不以签名字节不同制造重复事实。[Apple 签名说明](https://developer.apple.com/documentation/cryptokit/curve25519/signing/privatekey/signature%28for%3A%29)

手机必须使用配对时钉住的 Mac 回执公钥，逐项比对本地所有权、信封 ID/hash、批次、receipt_key_id 和协议后验签。relay 返回的状态字段、HTTP 200 或附带新公钥不能替代该验证。回执重放到其他批次、信封、设备或仓库一律不通过。

Mac 对已入库且内容相同的新信封不再写第二份事实，使用原 commit_id 签发绑定新 envelope 的回执。幂等记录和所需回执材料保存在 SQLCipher 内，随仓库生命周期保留；不得仅按云端队列 TTL 清理。

## 4. 接口鉴权与路由

业务路径固定前缀 /relay/v1，均无 query，参数为上述 UUID。只接受精确路径，无自动重定向或路径规范化补救；拒绝含编码斜线等歧义请求目标。未知路径 404，已登记路径的错误方法 405；不挂载旧 mobile、summary、context、docs 或管理路由。

| 方法与路径 | 凭据/作用域 | 成功含义 |
| --- | --- | --- |
| GET /healthz | 匿名；独立最小容量 | 进程可服务，无队列、凭据或数据库内容 |
| POST /relay/v1/envelopes | upload；固定 device/warehouse/epoch | 新入队或相同活动信封重试返回 202 A1 |
| GET /relay/v1/envelopes/{envelope_id} | upload；仅本设备本代次 | 200 队列状态；仅 committed 附 A2；过期 410，未知 404 |
| POST /relay/v1/claims | consumer；固定 warehouse | body 为 {"limit":1}；200 一个信封、lease_id、lease_until，空队列 204 |
| POST /relay/v1/envelopes/{envelope_id}/receipt | consumer；当前有效租约 | body 为 lease_id 和完整 receipt；验证 Mac 签名，持久保存 A2 后返回 200 |
| POST /relay/v1/claims/{lease_id}/release | consumer；当前租约 | body 为固定 reason；200 释放或隔离，不生成 A2 |

状态枚举为 queued、leased、quarantined、committed、expired。A1 与状态查询返回 protocol = oha-relay-status-v1、envelope_id、envelope_sha256、status、first_accepted_at、expires_at；时间为 Unix 秒。committed 另附完整 receipt，其他状态禁止包含成功回执。claim 返回上述身份/期限、完整 envelope、lease_id 和 lease_until；租约不得越过 expires_at。客户端验证所请求 ID/hash，未知状态拒绝解释为成功。A1 状态只供调度，不能代替 A2。

在该 ID 的状态记录保留期内，上传重复 envelope_id 的同字节内容不延长 TTL；内容不同返回 409。已 committed 的重复上传返回 200 及原 A2；已过期返回 410，必须新建 envelope。错误签名、撤销凭据或缺鉴权返回统一 401；跨作用域访问已存在 ID 返回 404，不泄露其存在。错误 lease 返回 409，过期信封返回 410；容量/频率为 429 且带 Retry-After，存储不可写/剩余空间不足为 507。返回体只含固定错误码和允许的状态字段，不回显正文。

HMAC-SHA256 v1 请求头为 X-Relay-Principal-Id、X-Relay-Key-Id、X-Relay-Timestamp、X-Relay-Nonce、X-Relay-Signature。principal_id/key_id/nonce 均为 UUID；timestamp 为无前导零的十进制 Unix 秒；signature 为不填充 base64url。签名串按以下顺序以单个 LF 连接，无末尾 LF：

```text
OHA-RELAY-HTTP-v1
METHOD
RAW_PATH
PRINCIPAL_ID
KEY_ID
TIMESTAMP
NONCE
SHA256_HEX(RAW_BODY)
```

空 body 使用空字节摘要；方法固定大写，拒绝重复鉴权头。服务端核验凭据绑定、签名和正负 300 秒时钟窗口，原子登记 principal/key/nonce 后才执行业务。nonce 持久保留至少 600 秒，重放返回 409；重启不清空有效窗口。重试使用同一不可变信封、新 timestamp 和 nonce。云端 HMAC 只约束本次 HTTP 请求，Mac 不用它判断数天前入队的信封是否有效。

上传、消费、管理凭据分离；claim/receipt 的路径即使已知，也不能用 upload 凭据调用。relay 在同环境直接访问 8080 时执行相同校验。Edge Rules 首轮为零条自定义规则，不承担设备认证或 nonce 去重；保持探针和合法签名请求可达。

## 5. 两级确认与事务

1. 手机先持久化受保护批次及其所有权，再推进对应 HealthKit checkpoint；构建信封后保存不可变字节。崩溃只能导致重读/重试，不能先推进 checkpoint 再丢掉批次。
2. relay 将信封、hash、first_accepted_at、expires_at 和状态在一个 SQLite 事务可靠提交后返回 A1。同步持久化级别不得关闭；202 不能在仅进内存时返回。失去回包时按同信封重试。
3. claim 使用数据库事务原子设置租约，单仓库最多一个活动租约。Mac 校验、解密后，在同一 SQLCipher 事务写事实、批次去重、commit_id/回执所需材料、待派生任务及入库审计。失败回滚，不签发 A2。

   入库审计使用 `action=relay.batch.commit`、`actor=mac-owner`、`resource_type=relay-commit`，`resource_id` 关联该事务的随机 `commit_id`；`scope_json` 与 `metadata_json` 保持空对象，不写健康正文或密钥。逐条取证用这一关联核对批次、入库记录、任务和回执材料。旧审计缺少关联时保留“未证实”，不按时间戳猜测，不回填历史。审计关联通过不代表 A2 已签发/发布或分析完成。
4. DB 提交成功后才用 Mac 私钥签 A2。派生重建或 worker 可以随后失败，但待处理任务必须仍在库中。Mac 崩溃在提交后、签名前时，可从库中恢复签发；不依赖只在内存中的成功标记。
5. relay 验证未到期租约、信封绑定及 Mac 签名，在同事务保存 A2、状态改 committed 并逻辑删除密文。提交前断电则保留旧状态供重试，提交后丢回包则重复提交相同 A2 返回 200，不重新要求已经消失的租约。
6. 手机查询并独立验证 A2，先原子记录本地已确认状态，再释放对应原始批次和加密信封。清理失败可重做；无可验证 A2 时继续保留。这里不新增第三级云端确认。

Mac 和 relay 都禁止关闭同步持久化来提前返回确认。SQLite/SQLCipher 采用 FULL 或更强的适用同步配置，并在对应平台验证。查询新连接的 `synchronous` 只核对该连接的配置。进程退出测试覆盖该场景下的事务恢复，底层存储断电耐久性需单独验证。

Mac owner 每次开启仓库事务时读取 key，调用 COMMIT 前重新读取并比较 key。入库事务在最终 key 复查后再次检查租约。复查拒绝或 key 变化时尝试回滚并关闭连接。这些检查以各次读取和租约检查为准，外部 Keychain 状态与 SQLCipher 提交无法原子同步。受支持的 consumer 撤销先停止 owner，再由管理命令持独占锁提交。每次 consumer 请求签名前重新检查当前 key 与本地撤销记录。

租约只覆盖取件、入库和回执，不等待分析。过期租约可重复投递，旧 lease_id 不能完成新租约；同批次本地去重防止重复事实。TTL 清理与提交 A2 争用同一事务：有效提交先赢则 committed，过期先赢则 410；后者 Mac 可能已入库，但手机仍保留并以新信封重投，Mac 去重后回新 A2。

release reason 仅允许 transient_storage、key_unavailable、invalid_envelope、revoked_device、batch_conflict；前两项退避重试，后三项隔离。reason 不包含原始异常、明文或密钥。隔离只停止自动领取，不能确认手机完成；被隔离信封仍按 TTL 清理。超过重试阈值同样隔离，需本机诊断后受控恢复，不自动丢弃手机副本。

Mac owner 在已验证租约仍有效，且确认该信封没有既有回执、此次入库未调用 COMMIT、回滚与连接关闭均成功时，可以按固定原因尝试一次 release。已提交、提交结果不明或无法确认清理时，依靠租约到期及本地去重、回执材料继续处理。release 也要重新鉴权，无法完成时由原到期机制回收。仅在响应绑定与状态吻合时确认远端释放或隔离。

### RM3 本机任务接口

Mac owner 只监听 127.0.0.1，单进程独占 SQLCipher。除匿名最小 `GET /healthz` 外，本机只开放 bearer worker token 鉴权的 `POST /local/v1/tasks/claim`、`POST /local/v1/tasks/{job_id}/complete` 和 `POST /local/v1/tasks/{job_id}/release`。不挂载旧 ingest、raw、docs 或管理路由。token、设备及仓库绑定按持久状态核对，不以“本机地址”代替鉴权。

claim 的 body 为 `{}`，空队列 204；有任务返回 job_id、lease_id、lease_until、context。context 固定为 `protocol=oha-local-context-v1`、`allowed_scope=summary` 和至多最近七个受影响日期的 daily_metrics（date、metrics），不含原始样本标识或 metadata。任务租约采用本合同的 120 秒期限；分析失败/过期可重领，事实和 A2 不回滚。

complete 的 body 为 lease_id 和 result；首轮 result 固定为 `protocol=oha-local-analysis-v1`、context_sha256、processed_days 及确定性非医疗提示。服务端按任务内持久 context 复算、精确校验 JSON 值与类型，拒绝任意报告。release 只带 lease_id；过期租约不能完成新领取。worker token 的撤销在同一写事务检查，并写脱敏操作审计。

私钥和消费凭据使用 owner 独立 Keychain 组；worker 只拥有自己的组并运行在 App Sandbox 内。owner 通过鉴权 API 提供聚合内容，worker 不直接读取 SQLCipher、原始样本或调用密钥管理。具体签名、目录布局及实际正/负验收见 [RM3 runbook](/docs/deployment/relay_mac_processor.md)；路径或权限声明不代替运行证据。

## 6. 保留期限、容量与过期

下列为首轮合成验证的工程默认值，不是可用性承诺。修改集中在本表并更新相应验收向量，不在多个工作包复制常量。

| 项目 | 默认规则 |
| --- | --- |
| 信封明文/HTTP body | plaintext 最多 512 KiB；完整加密 HTTP body 最多 1 MiB；单回执/控制 body 最多 8 KiB，不接受压缩请求 |
| 云端密文 TTL | 从该 envelope 第一次成功接收起 72 小时；重复请求、claim、重试不续期 |
| 过期回收 | 到期立即不再 claim/提交；清理扫描至多每 5 分钟一次，逻辑删除正文并保留最小过期标记 |
| 云端回执与过期标记 | 自 committed/expired 起保留 30 天；查询期间可取回，之后 404 不代表完成 |
| 租约与拉取 | 120 秒；在线每 60 秒尝试拉取，积压可连续单条领取；失败指数退避，上限 5 分钟，无无限并发 |
| 领取失败 | 单 envelope 连续 8 次失败后隔离；成功入库不计为分析失败；TTL 不因此延长 |
| 云端配额 | 活动密文总量最多 100 MiB 或 1000 条；状态/回执记录最多 10000 条；剩余卷空间低于 32 MiB 拒收新件 |
| 收件预留 | 接收时预留该条回执/过期标记容量；满额不挤出已有未过期记录，不以删除旧件给新件腾位 |
| 请求资源 | 复用 RW2 的 1 MiB body、15 秒接收/请求头期限、16 KiB 请求头、30 秒业务响应预算、4 个实际执行名额；探针容量独立 |
| 应用限速 | upload 每设备每分钟 60 次，consumer 每仓库每分钟 120 次；nonce 表按有效窗口清理；受并发和卷余量约束 |
| 手机 Outbox | 未获 A2 的原始批次与信封均不自动按年龄删除；全部文件总量最多 200 MiB 或 1000 个未确认批次，先到先限 |
| 过期后的重投 | 同一 batch 可自动生成最多 3 个不同 envelope（含首次），保持目的仓库与正文不变；其后转需处理，用户恢复后才继续 |

手机在首次生成批次前控制分页/序列化大小，给信封预留容量；不可对已发送批次改变内容以规避大小限制。满额、磁盘失败、未知版本或批次超限时停止该类型新增采集并保持原 checkpoint，显示本机待处理原因。手机 Outbox 不驱逐最老批次，不依赖重新从 HealthKit 读取就能恢复历史。

A1 后手机仍轮询。410 或长期 404 时，先按本地原始批次和已验证的同一目的公钥创建新 envelope，保持 batch_id；未知网络错误先重试原 envelope，避免频繁复制。超过自动重投上限仅暂停该批次，不清理它。系统必须获得运行机会才能重试，不承诺 iOS 后台持续轮询。

云端状态标记清理后不承诺永久识别历史 envelope_id；手机在 404 恢复时生成新 ID。业务去重依赖 Mac 的长期逻辑批次记录，不能只靠 relay 的有限窗口。

Mac 本地幂等记录不随云端 30 天窗口到期。手机超过 30 天未读到 A2 时可重新投递，Mac 为相同事实返回新信封的 A2。若本地仓库已删除或重建，仓库 ID 不符须拒绝并进入人工处理，不能凭旧 relay 状态释放手机数据。

队列清理仅是逻辑删除，不等于 SQLite/WAL、平台卷副本或备份的物理擦除证明；停用平台备份与平台保留能力在 RM5 实测并记录限制。禁止复制健康明文进队列、日志、临时文件、崩溃附件和构建上下文。

## 7. 手机状态、断开与删除

手机原始批次与加密信封均沿用受保护持久化、禁止备份和错误时 fail closed 的要求；加密信封存在不使原始批次可以改用无保护文件。

UI 至少区分“待上传”“云端已收件，等待 Mac”“Mac 已入库”“需处理”；另显示分析更新时间。A1 后不调用旧模式的完成清理逻辑；显示云端收件不表示当前报告已更新。

断开连接暂停同步并移除活动传输授权；独立保存 Outbox owner（device/warehouse/epoch）、原始批次、已钉住公钥及其仍依赖的设备签名身份，不随 active pairing 一并遗失。重新连接须验证相同归属才恢复；有待处理批次时禁止静默换设备、换仓库或换公钥。受控换代次必须完成明确的重新配对和队列处理决定，不能只因 active pairing 为空绕过保护。

“清除本机数据”是单独的明确动作：说明未获 A2 的数据将从本机删除且可能无法补回，清除批次、checkpoint、关联身份/凭据；它不代表云端或 Mac 数据也已删除。relay 队列到期、Mac 仓库删除和本机清理互不替代。Mac 删除仓库须先暂停消费并保留防止旧回执被用于新仓库的身份边界；重建使用新 warehouse_id，不提供自动恢复。

## 8. 验收与证据限制

功能链路必须证明 A1/A2、幂等、离线恢复、崩溃恢复、容量和到期竞争。数据保护必须证明密钥不出端、伪造 A2 不能清手机队列、错设备/旧代次/撤销拒绝、SQLCipher 与保护文件实际生效。构建和平台证据另列可见范围，不把未检出哨兵等同于完整隔离。

协议向量、具体负向测试和工作包依赖见 [RM 验收矩阵](/mvp_task_package/post_p6/relay_mac/README.md#验收矩阵)。当前实施和验收状态见 [STATUS](/docs/STATUS.md)。远端部署、当前签名 iPhone 及真实数据门槛单独核实，不把 HPKE、Keychain 或本地 DB 的设计描述当作实测结果。

## RM1 输入与互操作约束

配对仅接受可信本地登记、分别随机生成的手机签名和 Mac 回执签名公钥，拒绝两种用途共用同一公钥。签名前检查 Ed25519 公钥的规范编码与全部小阶点；实际 HPKE/Ed25519 运算仍交给维护中的库，不自制曲线或签名算法。对任意不受信公钥开放注册不在本轮范围。

JCS 使用 binary64 数字语义。原生精确整数超出安全整数范围或 Decimal 会因转换而舍入时，编码入口拒绝，不静默修改健康事实；调用方必须先按实际 schema 提供明确数值类型。合规 wire 数字经过 JCS 字节核对后按 binary64 解析。两端固定向量和交叉验证是接入前置。

## 8. 手机处理结果回程

本节仅适用于 [0006](/docs/decisions/0006-relay-phone-results.md)批准的合成结果能力。原 A1、A2、上行信封和旧配对不变。真实数据、历史回填和多设备仓库未获本轮授权。

### 配对、用途与能力

- 新可信 Mac offer 使用 `oha-relay-pairing-v2`，保留 v1 字段并新增 `result_signing_key_id`、`result_signing_public`。新手机公开登记使用 `oha-relay-device-enrollment-v2`，保留原登记字段并新增 `result_recipient_key_id`、`result_recipient_public`。双方均要求完整严格字段；新公钥以可信本机交接及 offer 指纹核对钉住，禁止联网取钥后自动信任。新增 key ID 使用标准小写 UUID，公钥使用固定 32 字节无填充 base64url。
- Mac 专用 Ed25519 结果签名私钥为 `result_signing`，手机专用 X25519 结果解密私钥为 `result_recipient`。与既有密钥及其用途分离，各自只存在端侧原生 Keychain，禁同步、迁移和文件回退。worker 仍只持有本机 token。relay 只持公开绑定及原角色的 HMAC 凭据。
- 可信配对配置四个结果公钥字段必须齐备或全部省略。新 relay profile 为 `relay-results-synthetic`，用新卷初始化，允许未启用能力的控制配对，但结果路由限完成能力登记的归属。旧 `relay-synthetic` 保留旧存储和权限。Mac 新 profile 为 `relay-mac-results-synthetic`，独立新 SQLCipher 库，只允许一个 v2 配对，需核查库中业务数据仅来自该合成手机。旧库保留 `relay-mac-synthetic` 和原任务事务，本轮不自动迁移。

### 信封字节与投影

沿用 §3 的 JCS、UUID、编码及 HPKE 算法参数，使用独立结果协议域。固定字段如下。

| 结构 | 固定字段和限制 |
| --- | --- |
| header | `protocol=oha-relay-result-v1`、`suite=x25519-hkdf-sha256-chacha20poly1305`、`warehouse_id`、`device_id`、`pairing_epoch`、`envelope_id`（既有上行信封 ID）、`result_recipient_key_id`、`result_signing_key_id`、`expires_at`（Unix 秒正安全整数） |
| unsigned_envelope | `header`、`enc`（32 字节 HPKE 封装值）、`ciphertext`（含 AEAD tag） |
| envelope | unsigned_envelope 的三项加 `signature`（64 字节 Ed25519） |
| plaintext | `warehouse_id`、`device_id`、`pairing_epoch`、`envelope_id`、`batch_id`、`commit_id`、`envelope_sha256`（原 A2 绑定的上行信封散列）、`completed_at`、`daily_metrics` |

HPKE info = UTF8("OHA-RELAY-RESULT-HPKE-v1\n") || JCS(header)，AAD = JCS(header)。签名输入 = UTF8("OHA-RELAY-RESULT-ENVELOPE-v1\n") || JCS(unsigned_envelope)。完整 HTTP body 最多 8192 字节。拒绝未知或重复字段、非规范编码、非整数期限及篡改。每次新密文使用新的 HPKE 上下文。

`completed_at` 来自 Mac 成功完成任务的 SQLCipher 事务，为不晚于 `expires_at` 的 Unix 秒正安全整数。`daily_metrics` 为 0–7 个按 `date` 严格升序的对象。每行仅 `date`（真实公历 YYYY-MM-DD）、`steps_x100`（步数乘 100）和 `sleep_centi_hours`（睡眠小时乘 100）。两项指标均须有字段，值为 null 或非负安全整数。量化沿用原聚合两位小数，缺项为 null，零值沿用实际结果。owner 核对已完成 job 的原验收结果并投影 worker 领取时固化的上下文。覆盖日期可以不连续。原始样本、完整 context、自定义报告文本和内部散列不外发。

relay 能核对外层签名、已存 A2 对应信封归属和期限。手机验证外层签名、解密、校验 schema，再核对已验 A2 的仓库、设备、代次、信封 ID/散列、批次与 commit。平台可关联既有随机信封 ID、结果对象是否存在、通信时序和密文长度，属于 [0006](/docs/decisions/0006-relay-phone-results.md) 明确的有限例外。业务数据、完成时间和结果内容留在密文内。

### 写入、读取与清理

| 方法与精确路径 | 鉴权与成功含义 |
| --- | --- |
| `POST /relay/v1/envelopes/{envelope_id}/result` | 当前仓库 consumer，目标为具备结果能力的活动配对及已提交 A2。body 是原始 JCS 信封。持久保存或同字节重送成功为 `200` 空 body |
| `GET /relay/v1/envelopes/{envelope_id}/result` | upload 限其仓库、设备和代次，且具备结果能力。成功为 `200`，body 是持久保存的原 JCS 字节 |

结果路由仅新 profile 注册。沿用 §4 原始路径和 HMAC、防重放、额度及公开 HTTPS 和私网直连鉴权。结果响应返回 `Cache-Control: no-store`，GET 请求必须空 body。无有效凭据、撤销或坏签名返回 401；未知、无 A2、无能力、不属于调用端或过期返回统一 404；同信封不同已签字节返回 409；有效对象数量、总字节或请求频率满额为 429，卷余量不足为 507。仅匿名 GET /healthz 可直达。没有列表、健康正文读取或公网 worker 入口。

结果能力归属的 committed A2 状态响应可另带顶层整数 `receipt_expires_at`，等于原 A2 事务落盘时间加 30 天。原状态 `expires_at` 与签名 A2 不变。Mac 缺少此字段仍可记 A2 发布，但暂停发布该批结果。手机仅信签名结果的截止时间。

Mac 只对完成 job 且已可靠发布有效 A2 的逻辑批次准备一个结果，选择首个符合条件的已发布信封并固定，以 `commit_id` 去重。签名绝对截止时间最晚为首次生成密文后 72 小时且不晚于 `receipt_expires_at`。签名、密文、截止时间和投递身份先在 SQLCipher 持久保存，再向 relay 发布。重试使用原字节，期限不变。relay 在同一写事务重验作用域、A2、签名和 `now < expires_at <= min(now + 72h, A2 保留截止)`，持久保存之后才回复。GET 在事务内重验同一边界。结果最多 256 份及总计 2 MiB；共用卷预算时保留已有 A2、WAL 开销和原最小余量。结果到期或对应设备撤销时移除密文。原截止时间与密文 SHA-256 槽标记随 A2 保留及级联清除，防止再次占用；其数量受原信封记录上限约束。结果数和字节额度只计活跃密文。Mac 不重新签发过期结果。逻辑删除不证明平台物理擦除。

手机在原 A2 独立验签后，先在独立受保护的有界结果存储持久记录最小关联，再完成原 Outbox 释放。结果存储不放入 Outbox 严格枚举目录或原 Control，记录不含原信封、健康正文或完整 A2。最多 16 个近期锚点，每个最长七天。最多持久保存一个已验签的加密结果及关联，签名期限内可在受保护数据可用且当前配对有效时打开。保留已显示的最小确认序标记，拒绝旧批次回滚。断开隐藏并移除展示缓存，原归属依赖的钥匙和锚点依照同归属重连规则保留。清除本机数据时一并删除本机对应结果密钥、锚点、缓存和顺序。已知撤销或认证拒绝时隐藏并停止取件。结果缺失不改变 A2 或要求第三次业务确认。

Swift 与 Python 使用 [共用结果向量](/fixtures/relay_result_v1_vectors.json)。包含固定合成公钥绑定、A2、双方可用的测试密钥、期限、投影和规范信封；此向量密钥仅用于离线测试。
