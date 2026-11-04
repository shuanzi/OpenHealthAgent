# WP1. Production Security Hardening

> 原本地部署路线的工作包与门槛，保留安全要求及历史状态；不能直接作为 Railway 通过证据。适用补充见 [ADR 0001](../../docs/decisions/0001-railway-post-p6-scope.md)，当前进度见 [STATUS](../../docs/STATUS.md)。

状态：`NOT_STARTED / BLOCKED_ON_DECISIONS`；架构决策确认前不得编码

类型：post-P6 follow-up 工作包，**不是 P7**，不修改 P0–P6 的执行计划或验收结论

验收定位：本文件是本工作包未来执行时的唯一验收依据；完成本工作包只允许重新评估 Private Beta 的相关安全阻断项，不代表公开发布就绪

## 1. 定位与依赖

本工作包关闭 P6 已识别的两类缺口：health-server production 加密存储，以及 iOS pairing secret 的用户可执行删除闭环。

执行前必须以这些既有决策为上位约束：

```text
source_decisions/product_plan_v0.7_confirmed.md
source_decisions/decision_log_v0.7_confirmed.md
mvp_task_package/01_mvp_scope_freeze.md
mvp_task_package/02_architecture_contract.md
mvp_task_package/00_mvp_execution_plan.md
contracts/*
docs/p6_release_gate_checklist.md
docs/p6_local_runbook.md
```

依赖 P6 自动验收保持通过。P6 当前的 dev/test plaintext、SQLCipher fail-closed 占位和删除 runbook 是输入事实，不是本工作包已经完成的证据。

## 2. 目标

```text
1. 为 health-server 接通可验证的 SQLCipher production 存储。
2. 定义并实现数据库密钥的生成、安全存储、读取、失效和删除生命周期。
3. 保持普通 SQLite 仅能在显式 dev/test plaintext 模式使用。
4. 提供 iOS 用户可执行的 pairing-secret 删除 UX。
5. 按已确认合同验证 disconnect、iOS 本地 bridge 数据和 Mac warehouse 三种删除语义。
6. 以自动化和真实设备证据证明失败路径 fail closed、日志脱敏且没有隐式备份/恢复。
```

## 3. 进入条件

- 当前分支已同步目标 origin，worktree 的既有改动已确认归属。
- `make p6-check` 和 `make test` 通过。
- 第 6 节的架构决策全部形成已批准合同，不含 `TBD`；未满足时本工作包状态只能是 blocked。
- 可用受控测试 Mac、签名 iOS 构建和真实 iPhone；测试数据只能使用 fixture 或明确授权的小样本。
- 不把 production 密钥、device secret、健康 payload、设备标识或本地地址写入仓库、日志和验收报告。

## 4. 允许修改范围

```text
contracts/ 及其 mvp_task_package/contracts/ 镜像（只新增本工作包需要的存储/删除合同）
services/health-server/ 的配置、数据库连接、迁移与本地密钥适配层
apps/ios-healthbridge/ 的 pairing、受保护本地状态、删除确认 UX
对应的 Python / Swift 单元、集成、UI 和安全回归测试
本地运行脚本、诊断、删除 runbook、Makefile gate 与 ASSUMPTIONS.md
锁文件或依赖清单（仅限经第 6 节批准的 SQLCipher driver）
```

每项修改必须能直接追溯到本工作包。不得借机重构相邻模块。

## 5. 明确禁止范围

```text
不得称为 P7，不得改写 P0–P6 验收结论
不得加入备份、恢复、导入、跨设备恢复或可恢复删除承诺
不得引入 cloud KMS、云同步、云端 SaaS、多用户或家庭版
不得引入商业化、定价、增长或公开发布承诺
不得为 OpenClaw 增加 delete/write/raw export；OpenClaw 不参与删除执行
不得让 OpenClaw 直接读取 DB、密钥或 raw samples
不得增加公网管理 API、远程删除 API或 Event Bus
不得写入 HealthKit，也不得把“断开配对”表述为撤销 HealthKit 系统授权
不得在 production 失败时回退明文 SQLite、环境变量明文密钥或示例密钥
不得在日志、诊断、崩溃报告或 audit_log 中记录密钥、secret 或健康 payload
```

## 6. 编码前必须确认的架构决策

先新增并批准 `contracts/local_storage_security.md`，同时维护 `mvp_task_package/contracts/local_storage_security.md` 镜像。合同至少必须确定以下内容；不能由实现者默选：

1. **SQLCipher driver 与构建来源**：支持版本、Python 接口、macOS/CI 安装方式、许可证与可复现锁定；必须能执行 `PRAGMA cipher_version`，不得静默落到 stdlib `sqlite3`。
2. **Mac 数据库密钥生命周期**：随机生成强度、Keychain/本机安全存储的 service/account 标识、读取时机、访问失败、锁定、删除和可选 rekey 行为。不得使用 cloud KMS；若不支持 rotation，合同必须明确，而不是提供伪实现。
3. **既有明文库处理**：明确是拒绝启动并要求显式删除，还是提供一次性本地迁移。未经单独确认不得自动迁移、覆盖或把迁移称为备份/恢复。
4. **三类用户动作的语义与边界**：
   - `disconnect`：清理哪些 pairing 引用和 secret，是否保留 iOS Outbox/anchor，是否只表示本机断开而非 server credential 已撤销。
   - `delete iOS local bridge data`：是否清理 pairing、Keychain secret、Outbox、anchors、同步/授权显示状态；执行顺序、中途失败和重试语义。
   - `delete Mac warehouse`：数据库、WAL/SHM、Inbox/派生文件、数据库密钥引用和 server 端 event_outbox 的精确路径与删除顺序。
5. **pending Outbox 与审计影响**：有 pending/failed iOS Outbox 时是阻止、二次确认后丢弃，还是采用其他明确行为；Mac warehouse 删除会同时删除其中的 `audit_log`，不得声称删除后仍能在本地追溯。合同还须明确哪些 OpenClaw 派生文件不属于 warehouse，避免越界删除。

三种动作必须使用不同名称和确认文案，不得用一个模糊的“删除全部”代替合同。

执行前必须指定产品、工程和安全审批角色：产品角色批准三类用户动作及确认文案，工程角色批准 driver、迁移和失败语义，安全角色批准密钥生命周期、删除边界与验证方法。批准记录只保存角色、日期、合同 commit 和结论；不得记录个人账号、Team ID 或凭据。任一角色未批准时状态保持 `BLOCKED_ON_DECISIONS`。

## 7. 任务拆分

### WP1.1 合同与失败测试先行

- 完成第 6 节合同和镜像一致性检查。
- 先添加 production 明文拒绝、SQLCipher driver 缺失/错密钥/密钥不可用、删除中途失败、pending Outbox 和审计影响测试。
- 测试错误信息只允许稳定错误类别，不回显路径、密钥、secret 或 payload。

### WP1.2 SQLCipher production 存储

- production 初始化必须先取得本机安全存储中的密钥，再建立 SQLCipher 连接并验证 cipher 能力，之后才允许建表/迁移。
- 正确密钥可重复打开并执行现有 schema/migration；缺密钥、错密钥、driver 缺失或安全存储不可用时均 fail closed，且不得创建/改写明文库。
- 验证主库及 WAL/SHM 不可被普通 SQLite 读取；不得只用配置名或文件扩展名冒充加密。
- 既有明文库严格执行已批准合同，不做隐式升级、恢复或覆盖。

### WP1.3 密钥生命周期与显式 plaintext 边界

- 实现合同规定的生成、安全存储、引用、加载、失效/删除以及已批准的 rekey 行为。
- 密钥值不进入 env、命令行、DB、audit、日志、诊断、报告或测试快照；测试使用隔离的 fake/临时 key store。
- `prod/production + plaintext` 在任何 allow flag 下都拒绝；`dev/test + plaintext` 只有显式双开关才允许，并在诊断中标记为非 production。
- `sqlcipher` 不允许因环境名为 dev/test 而自动回退 plaintext。

### WP1.4 iOS 删除 UX 与本地删除验证

- 按合同分别提供 disconnect 和 iOS local bridge data 删除入口、破坏性确认、执行中状态及可重试失败提示。
- 删除 pairing secret 必须调用 Keychain 删除并验证 `errSecItemNotFound` 幂等；不得仅清 UserDefaults 或 UI 状态。
- 按合同处理 Outbox、anchor、同步状态和旧 device ID；pending/failed Outbox 的选择必须有自动化与真机测试。
- Mac warehouse 删除仅通过本机、显式用户动作执行；停止 server 后删除合同列出的 DB/WAL/SHM/Inbox/密钥引用，并验证错误路径不会越界删除。
- 删除完成后旧 pairing 不能继续同步；重新使用必须显式重新配对。不得声称 SSD 文件删除等于可证明的物理安全擦除。

### WP1.5 Gate、文档与回归

- 新增未来 gate 命令 `make production-security-check`。**该命令在本工作包开始前并不存在，本文件不声称已经可用。**
- gate 至少执行：合同镜像、SQLCipher/密钥/删除聚焦测试、iOS 安全静态检查、日志脱敏、forbidden capability 回归及本工作包 acceptance script。
- 更新本地运行和删除手册，清楚区分 dev/test、production、disconnect、iOS local delete 与 Mac warehouse delete。
- 保持 P6 和全量测试通过；不得因加密 driver 缺失而让普通开发测试隐式跳过安全断言。

## 8. 可执行验收条件

以下全部满足才可声明本工作包完成：

- [ ] 第 6 节合同已批准、镜像一致且无 `TBD`。
- [ ] production 使用实际 SQLCipher；`PRAGMA cipher_version` 有效，普通 SQLite 无法读取主库及 WAL 内容。
- [ ] 正确密钥可重启后打开现有库；缺失、错误、锁定密钥或 driver 缺失均 fail closed，原文件不被破坏。
- [ ] production 明文始终拒绝；dev/test 明文必须显式启用并明确标记非 production。
- [ ] 密钥只存在于批准的本机安全存储；日志、诊断、audit、报告和仓库扫描无密钥或 health payload 泄漏。
- [ ] disconnect、iOS local delete、Mac warehouse delete 严格符合合同，三种 UI/CLI 表述不混淆。
- [ ] iOS Keychain secret 可由用户 UX 删除且重复删除幂等；旧 pairing 后续同步失败关闭，重新配对可恢复。
- [ ] pending/failed iOS Outbox 的合同分支，以及 event_outbox/audit_log 随 warehouse 删除的影响均有自动和人工证据。
- [ ] Mac 删除只影响合同 allowlist 路径，DB/WAL/SHM/Inbox/密钥引用均被验证；不承诺备份、恢复或物理擦除。
- [ ] OpenClaw 仍只读，forbidden delete/write/raw export 测试通过；无新 OpenClaw 删除入口。
- [ ] `make production-security-check`、`make p6-check`、`make test` 和 `git diff --check` 全部通过。
- [ ] reviewer 无 correctness、security、privacy 或缺失测试 blocker。

任一项不满足时，本工作包和相关 Private Beta security gate 均为 **NOT READY**。

## 9. 测试要求

### 自动化

未来实现完成后执行：

```bash
make production-security-check
make p6-check
make test
git diff --check
```

`make production-security-check` 必须包含至少这些场景：

```text
production plaintext 拒绝，即使 allow flag=true
dev/test plaintext 未显式双开关时拒绝
SQLCipher 正常启动、重启、migration 和普通 SQLite 读取失败
driver 缺失、错密钥、Keychain 不可用、密钥删除后的 fail-closed
日志/audit/诊断不含 key、secret、payload 或 raw sample
disconnect、iOS local delete、Mac warehouse delete 的合同分支
pending/failed iOS Outbox 保留或丢弃的已批准行为
warehouse 删除对 event_outbox、audit_log、WAL/SHM、Inbox 和 key reference 的影响
OpenClaw forbidden delete/write/raw export 继续被拒绝
HealthKit 仍无 write/delete mutation
```

### 人工与真实设备

1. 使用当前 commit 的签名构建在真实 iPhone 上配对并产生受控 pending Outbox。
2. 分别执行合同定义的 disconnect 和 iOS local delete；核对确认文案、pending Outbox 行为、Keychain secret 不再可用、旧 pairing 无法同步及重新配对恢复。
3. 在测试 Mac 上用 production SQLCipher 创建并重启仓库；验证错/缺密钥拒绝，普通 SQLite 不能读取，诊断仅显示脱敏状态。
4. 停止 server 后执行 Mac warehouse delete；核对 allowlist 路径、key reference、event_outbox 和 audit_log 的合同结果，确认不会触碰合同外文件。
5. 证据只记录 commit、构建标识、状态、计数和时间；不记录健康值、地址、device ID、Team ID、secret 或数据库密钥。

## 10. 完成输出

工作包交付必须按以下格式报告：

```text
完成内容
变更文件
测试命令
测试结果
未完成项
是否满足本工作包验收条件
Private Beta security gate 是否可重新评估
是否触碰禁止范围
```

还必须交付：已批准的本地存储/删除合同、自动化 gate 结果、SQLCipher 与密钥失败证据、真实 iPhone 删除 smoke、Mac warehouse 删除 smoke、隐私/安全 reviewer 结论。不得把这些交付物解释为商业化、公开 App Store 发布或 public release 承诺。
