# 实现假设

本文件记录实现假设与阶段沿革，不新增产品能力或执行授权。当前进度见 [STATUS](docs/STATUS.md)，适用决定见[决策索引](docs/decision_links.md)，适用差异见 [Railway 决策补充](docs/decisions/0001-railway-post-p6-scope.md)。后文按 P1–P6 记录当时假设；其中的“当前/尚未”以所属阶段为范围。

## 仓库入口与仍有效的默认


- 根 `contracts/` 与 `fixtures/` 是稳定编辑入口；最初来自任务包，任务包同名文件现在作为兼容镜像，由 catalog 和 `make contract-mirrors` 校验。
- P0 smoke 使用 Python 3 标准库执行 JSON、SQLite 和文档文本检查；OpenAPI YAML 解析依赖当前环境已有的 PyYAML。
- 测试环境允许用普通内存 SQLite 执行 schema smoke；生产存储仍遵循 SQLite / SQLCipher 本地加密路线。

## 已被后续阶段替代的历史假设

- P0 时三个实现目录只放 README 占位；P1–P4 时“iOS 仍留待 P5”的状态已由 [P5 历史验收](docs/p5_acceptance_checklist.md)替代。
- P4 时 `make test` 只覆盖到 P4；目前命令集合以 [Makefile](Makefile) 为准。测试命令存在不等于已经运行，历史/本轮结果分别见状态与证据。

## P1 health-server core store

- `sqlcipher` 在 P1 中仅表示配置层面的加密模式抽象；本阶段不声明已启用 SQLCipher driver，初始化会 fail-closed 且不会创建普通 SQLite 明文库。
- device secret 来自配置或环境变量，`registered_devices` 只保存 `secret_ref` 元数据。
- P1 diagnostics 只报告本地状态字段，不暴露 raw health payload。

## P2 ingest API and event_outbox

- P2 只实现 `ingest-batch`、`sync-status`、本地仓库写入和轻事件 outbox；不调用 OpenClaw，不生成 summary / baseline。
- `event_outbox.payload_json` 只保存 batch、counts、affected_dates 和 changed_metrics 等轻事件元数据，不保存 raw samples 或 external_uuid。
- `sqlcipher` fail-closed 状态保持不变；P2 测试仍显式使用 test/plaintext 模式。

## P3 summary / context / 文件输出

- P3 尚未引入独立授权状态表；`data_quality.authorization_status` 暂由核心 summary 维度缺失情况保守推断为 `complete` 或 `partial`，并通过 `low_confidence_reasons` 说明原因。
- P3 的最小 scheduled rebuild 机制采用 ingest 成功后的同步重建与 Inbox 写入；不引入后台 scheduler、队列服务或 OpenClaw agent。
- OpenClaw context API 使用只读 `X-OpenClaw-Token` 本地访问门禁；缺少或空白 `HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN` 时 fail closed。
- 相对 `inbox_dir` 解析到 `db_path.parent` 下，避免 test/dev 默认文件输出污染仓库根目录。

## P4 OpenClaw health package

- “只读 tools”指 OpenClaw 不写 HealthKit、健康事实或原始仓库；`health_event_ack` 只更新事件消费元数据，`health_report_write` 只保存受控派生 insight/report artifact。
- MVP 只有单一 consumer `health-assistant`；不为 `event_outbox` 增加多消费者状态模型。
- event pull 复用 `next_retry_at` 实现 60 秒 visibility lease，每次原子 claim 增加 `attempts`；消费语义为 at-least-once，可能重复投递，consumer 必须使用稳定 `event:{event_id}` 通过幂等 report/ack 收敛，不宣称 exactly-once。
- OpenClaw events API 只暴露 allowlisted 轻事件并固定返回相对 context URL；package 不使用事件提供的 URL，而使用配置的本地 health-server origin。
- `health_report_write` 以 `request_id` 派生稳定 report id，重复处理同一事件不会重复插入 insight；调用方不能提供任意文件路径。
- health-server 为聚合 context 生成稳定 `context_id`；tool wrapper 从最近一次可信 context 构造固定 Today Brief，忽略模型提交的报告正文与 provenance，server 再按当前 context 逐字段验证。
- Today Brief 个人 baseline 只使用 context 窗口中 latest day 之前的本地日汇总；当前展示指标的 baseline 均至少有 2 个聚合日值时才做对比，否则使用固定非诊断低置信度文案。`days=1` 时 baseline window 为空且不做对比。
- tool factory 按可信 `sessionKey` 隔离状态，同一 session 内再按 `request_id` 绑定 context/report；缺失匹配 context 时 fail closed 并记录 requested/failed audit，成功写 report 后清理该 context。
- webhook receiver 仅监听 `127.0.0.1`，使用独立共享 token；pull 和 webhook 共用同一事件校验与处理管线。
- native OpenClaw package 使用 Node ESM、内建 `fetch` 和 `node:test`，不引入新的 npm runtime 依赖；实际加载仍要求兼容的 OpenClaw host。
- `health-assistant` 固定使用本地 `ollama/qwen3.5:9b` 且 `fallbacks: []`；P4 不实现 cloud mode，也不允许调用方覆盖审计中的本地 model profile。
- OpenClaw 部署固定使用隔离 profile `openhealthagent`，`plugins.allow` 只包含 `openclaw-health`，且 tool factory 要求 Ollama `baseUrl` 为 loopback；不与承载第三方 plugin 的默认 Gateway 合并。
- `scripts/p4_acceptance.py` 的 mock plugin host 负责可重复的 package-to-server 字段与失败语义验证；它会调用真实 registration factory 和 `before_tool_call` hook，但不冒充 live OpenClaw Gateway。
- `npm run test:openclaw-runtime` 固定以 OpenClaw `2026.6.11` 在临时 HOME 执行 link install 与 runtime inspect，证明 native entry、optional tools 和 typed hook 可被该版本加载；它不证明用户机器已安装专用 agent、本地模型或 workspace prompt。
- report 以 DB 中的 insight 与两条 audit 为可重建 source of truth，提交后再原子物化 Inbox artifact；artifact 失败时保留 DB 记录并由重试重建文件，DB commit 失败时不会开始物化。并发写使用唯一临时文件；新/完全相同 `request_id` 返回 `written`。跨 worker 重启的 event-bound mismatched 重试只有在 DB 中同时存在真实 event 与对应 report 时才以 `already_written` 恢复原 artifact并继续 ack；wrapper 不把新 context 正文注册给 output gate，普通冲突仍返回 409。
- worker 进程内 ack-only progress 默认限制为 5 分钟 / 128 条；状态过期或进程重启后，稳定 event request id 由 health-server DB 恢复，不依赖无限增长的内存 Map。
- P4 不修改冻结的 `schema_contract_v1.sql`；insight provenance 字段通过 `schema_contract_v2.sql` 的显式迁移合同加入，当前 schema version 为 `schema_contract_v2`。

## P5 iOS HealthBridge

- 用户已确认 HealthBridge 最低系统版本为 iOS 17.0；可重复自动化固定使用当前已安装的 iOS 17.2 `iPhone 15 Pro` Simulator。
- API contract 没有设备注册或自动配对 endpoint；P5 假设用户先在本地 health-server 注册 device ID/secret，再由 App 验证并保存配对。
- HealthKit 不向读取型 App 披露每个类型真实的 granted/denied 结果；状态 UI 只报告请求事实、可见数据或需检查设置，不推断授权结论。
- HealthKit 空结果无法区分无数据与读取被拒绝或撤销；P5 在返回可见 record 或 deletion 前保留该类型旧 anchor，以重复空查询换取避免遗漏恢复权限后的历史数据。
- 每次同步为每个所选类型读取一个最多 100 对象的 anchored page；后续前台、手动或 App 运行期间网络恢复触发继续推进，不承诺 BGTask 或医疗级实时同步。
- Outbox batch 与 HealthKit checkpoint 的原子边界采用 at-least-once 读取和稳定 batch 恢复；重复 sample 和重复请求由 external UUID 与 batch idempotency 收敛，失败时优先避免漏数据。
- onboarding 完成只依据本地可证实事实：配对完整，且所有当前所选组都已持久化“请求过读取权限”；不推断 HealthKit granted/denied，先配对或新增尚未请求的选中组都不会触发采集。
- device ID 是 Outbox batch 的固定身份边界；存在 pending/failed batch 时 fail closed 拒绝换绑。队列为空时换绑会清理旧 device secret，提交失败则恢复原配对与 secret。
- 生产受保护持久化初始化失败时使用独立不可用状态，所有授权、配对、同步、重试和网络监控入口均 no-op；只有显式 `--ui-test-state` 才能创建测试 fixture。
- 自动化与本地人工联调可以显式使用 health-server dev/test plaintext mode；这不改变生产模式不得默认使用明文数据库的约束。
- 真实设备 Data Protection 最终行为与小数据同步必须由已签名 iPhone 人工验证；模拟器测试只证明代码路径和 exclude-from-backup 属性，不冒充真实设备验收。

## P6 E2E hardening and release gate

- P6 的“模拟 iOS”由独立 Python stdlib 客户端实现与 Swift signer 相同的 HMAC wire contract，并经真实 loopback HTTP 调用实际 uvicorn server；它不是 Swift/HealthKit 真机执行证据。
- OpenClaw offline recovery 指 worker 停止期间 server 的 event backlog 被保留，并在实际 package worker 恢复后收敛；不新增消息总线或后台服务。
- P6 扩展诊断只提供本机 SQLite read-only CLI；不扩大未认证 HTTP diagnostics endpoint，也不改变 OpenClaw 禁止直接读 DB 的边界。
- 诊断只统计生产 ingest 路径已接受并持久化的 batch，不包含被拒 HTTP 或未完成 batch；OpenClaw 状态仅表示历史中观察到过活动，不宣称 freshness 或持续连接。
- `scripts/run_p6_local.sh` 只允许显式 dev/plaintext Internal Alpha 技术预览，默认 loopback，并继续依赖 server 的 production plaintext fail-closed guard；SQLCipher 未落地前 Private Beta 为 NOT READY。
- 2026-07-13 的 P5 真机记录是历史证据。2026-07-14 的 P6 验证使用既有已安装 HealthBridge 完成了真机链路 smoke；该 App 没有对应当前 P6 commit 的 current signed build provenance，且本轮未重新执行网络断开/切换，因此不能替代 current signed build 与完整断网恢复 gate。
- 删除路径文档覆盖 server DB/WAL/SHM/Inbox 与审计影响；当前 iOS 没有一键 Keychain 清理 UX，该限制是 Private Beta/public release blocker，不在 P6 允许范围内修改 iOS 核心业务。

## RW3 私网协议验证

首个接收端读取最近七天的聚合摘要，通知中的引用指向读取时的授权视图。日期沿用 OpenClaw 聚合构建器的最近观测日；该步骤无需保存历史上下文快照。首轮只有一个预登记的私网接收端。从启用持久投递后的新事件开始记录；启用前的既有批次不向新接收端补发。耗尽尝试后保留失败记录，由运维核实接收端收件状态。[私网合同](contracts/post_p6_private_integration.md)

## RW4 本地合成安全实现

本轮新增：Trial 私有源码构建已由用户明确确认为仅限合成验收的例外，不视为默认生产方案。初始化按 root 所有的空新卷或受控空 db/inbox 设计；平台实际布局若有 lost+found、嵌套挂载或未知文件则拒绝并核实，不自动删除或放宽。四服务资源配额、余额和固定 SHA 状态在远端执行前回读。详见[范围决定](docs/decisions/0004-rw4-trial-source-build-exception.md)和[执行准备](docs/deployment/rw4_remote_readiness.md)。

用户于 2026-11-07 确认 sealed variable、健康正文仅持久化于加密仓库、无在线换钥/备份恢复的首版取舍。当前仅实现独立 `railway-secure-synthetic` / test profile，本地以随机环境变量模拟 key 注入；未配置 Railway。运行锁由 server 持有，删除命令必须在服务停止后取得同一锁文件；文件删除回执不代表平台物理擦除。iOS 验证使用当前已安装 iOS 26.4 模拟器，本轮不更改历史 P5 固定设备记录，也不替代当前签名 iPhone 验收。[云仓库合同](contracts/post_p6_cloud_storage_security.md)

## iOS 核心界面落地（2026-11-08）

本次按用户明确授权实现 Minna Bank 风格的同步、数据、设置和首次设置/异常流程，核心功能保持既有本地协议。info 使用原生点击浮层，辅助功能大字体时转为可滚动 sheet。模拟器使用当前安装的 iOS 26.4（iPhone 17e 与 SE 3），不改写历史 P5 固定环境；合成数据仅验证界面和模型接线，不能替代当前签名 iPhone 的 HealthKit 与 Data Protection 验收。映射与运行证据见[本轮记录](docs/evidence/ios_minna_swiftui.md)。

## Railway 密文中转＋Mac 本地处理：文档基线

- 用户接受几分钟至当天的处理延迟；当天完成仍依赖手机取得上传运行机会、Mac 当天在线且 Keychain 可用，不能据此承诺后台实时同步。
- 采用[0005](docs/decisions/0005-railway-ciphertext-relay-mac.md)所述端到端密文中转，正文只在手机和 Mac 处理。队列普通 SQLite 的例外仅限合成密文与最小元数据，Mac SQLCipher 规则不放宽。
- 算法组合、保留期限、限额和重试上限是本轮提出的工程默认值，唯一维护在[协议参数表](contracts/post_p6_ciphertext_relay.md#6-保留期限容量与过期)；需通过后续合成验证，不冒称用户逐项确认。
- 原 Linux SQLCipher、旧 iOS sent 状态和 Railway worker 无法直接证明新方案已支持。互操作、Darwin driver、Keychain、两级确认和真实设备保护分别待验收。
- 本轮只有文档授权；原四服务两卷远端计划暂停。未来新项目的一服务一卷配置、费用和清理范围在 RM5 前重新核实。

## RM1 原生合成验证与连续实施授权

- 2026-11-08 用户授权 RM1–RM4 连续本地实现、阶段 PR 审查/修复/合并；RM5 远端部署仍暂停，合成数据、零模型调用不变。
- Python 使用 PyHPKE/cryptography/rfc8785，Swift 使用系统 CryptoKit/JavaScriptCore；最低 iOS 17 不变，Swift package 的 Mac 最低平台为 HPKE 所需的 macOS 14。
- CryptoKit 的 Ed25519 随机化签名可互验但字节不必一致；同信封重试保存原签名字节，回执幂等使用经验签的绑定及 commit_id。
- 首轮无有效 Mac 签名身份时，Data Protection Keychain 返回 -34018；随后已获用户授权并完成本机开发签名及原生存取。图形锁屏不等同 Keychain 不可用，不将前者另设为验收门槛；原生检查与 OSStatus 注入分别记录，不改用文件钥匙串。当前完整 gate 的复跑状态见 STATUS。详情见[原生运行说明](docs/deployment/relay_mac_local.md)。

- 2026-11-08 用户已选择保留原 Keychain 保护，补齐 Mac 开发签名后再完成 R03；不采用文件钥匙串合成例外。当前签名准备和停点见[运行说明](docs/deployment/relay_mac_local.md#补齐签名条件)与 STATUS；此前验收回执不因该选择改写为 PASS。

## RM4 本地合成实现

- 当前中转 App 入口硬接合成 reader，不因用户可以配对 HTTPS relay 就允许读取个人 HealthKit；旧本地直连保持原行为。
- 合同的“长期 404”首轮按首次未知起持续 15 分钟实现；前台有运行机会时每 60 秒排期，单次最多八个请求。临时故障不换信封，隔离仍查状态，超过自动换信封上限需显式恢复。
- App 只链接仓库内 RelayPhone/RelaySecurity 两个 library；Mac helper/验证 probe 不进入 iOS target，P5 扫描保留第三方/二进制依赖禁令并记录精确本地库例外。
- 当前签名 iPhone 证据缺项、用户后置的真实睡眠和 RM5 远端均独立保留；不把主功能自动化通过记为整包或发布通过。

## PR #60–#63 架构与兼容假设（2026-12-09）

- iOS `HealthStateStore` 使用 `health-state.sqlite`、`DELETE` 日志模式和 `SQLITE_OPEN_FILEPROTECTION_COMPLETE`。旧 JSON 经流式 RFC 8259 校验保留快照原始字节，以 staging、fsync 和原子发布迁移；失败不静默丢弃旧快照。生产 `RFC3339Timestamp` 严格要求 ASCII，历史删除墓碑仅作无损规范化。P5 允许系统模块 `SQLite3`，继续禁止第三方 SQLite/GRDB 包；真机迁移与长期启动观察见 STATUS。
- Mac `SafeAgentMarkdownParser` 采用封闭单行安全子集（标题、加粗、扁平列表与 pipe 表格），不支持内容保留字面原文；HTML、WebView、外链点击、远程图片、实体解码及完整 CommonMark 均非目标。原文切换仍受 Hide Scores 占位约束。
- PR #61 的 `openhealth-cli` Python 3.14 `BooleanOptionalAction` 修复仅保证 CLI 参数构造兼容，不推导出服务端全栈或 Python 3.14 实机验收结论。
- `scripts/p5_acceptance.py` 已按批准的 ADR 0009/0010 范围收口 Apple 框架、文件级 Relay 导入与可选只读指标白名单，并核对 `optionalEnhancedQuantityMetrics` 的完整量值键集，恢复静态验收和 scanner 回归全绿；冻结 13 核心目录及全部只读、依赖、文件保护与排除备份底线不变。[PR #60–#63 收口核验](docs/evidence/pr60_63_docs_consolidation_2026_12_09.md)保留原历史结果与覆盖范围。
