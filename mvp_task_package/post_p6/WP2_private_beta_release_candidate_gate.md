# WP2. Private Beta Release Candidate Gate

> 原本地部署路线的工作包与门槛，保留安全要求及历史状态；不能直接作为 Railway 通过证据。适用补充见 [ADR 0001](../../docs/decisions/0001-railway-post-p6-scope.md)，当前进度见 [STATUS](../../docs/STATUS.md)。

## 工作包属性

```text
类型：post-P6 follow-up 工作包（不是 P7）
状态：NOT_STARTED
depends_on：WP1_production_security_hardening.md 完成并通过其全部验收条件
当前 Private Beta 决策：NOT READY
```

本工作包不修改 `P0 → P6` 执行计划、task manifest 或任何已确认产品决策。执行本工作包时，本文是 **WP2 唯一验收依据**；上位 source decisions、MVP scope、architecture contract、contracts 与 P6 发布红线仍是不可放宽的约束。

`READY` 在本文中只表示 release candidate 已具备进入受控 Private Beta 分发流程的工程与材料条件，不表示已经上传 TestFlight、已经邀请用户、production ready、public release ready 或对外可用性承诺。

状态机固定为：

```text
NOT_STARTED：进入条件未满足或尚未开始
IN_PROGRESS：正在执行验证，尚不能作出 READY 结论
EXECUTED_NOT_READY：规定验证已执行，但至少一个 gate 未通过；工作包验收未通过
PASSED_READY：全部自动、人工和审批 gate 通过；工作包验收通过且 Private Beta READY
```

“验证执行完毕”不等于“工作包验收通过”。只有 `PASSED_READY` 可以写成 WP2 验收通过。

## 目标

在 WP1 已闭合生产加密、密钥生命周期以及 `disconnect`、`delete iOS local bridge data`、`delete Mac warehouse` 三类删除合同后，锁定一个可追溯的 release candidate，并用同一候选源码完成 current signed archive、真实 iPhone、本地 production-encrypted health-server 与 OpenClaw 的发布级验证；同时完成最终 archive 隐私核对和人工材料批准，给出可审计的 `Private Beta READY` 或 `NOT READY` 决策。

本工作包只验证并修复 Private Beta release candidate 的发布阻断项，不新增产品功能。

WP2 复验 WP1 已批准的三个规范动作：`disconnect`、`delete iOS local bridge data`、`delete Mac warehouse`。本文中的 Keychain、Outbox/state 或 warehouse 删除描述均不得缩小、合并或改变这三个合同语义。

## 进入条件

以下条件全部满足后才可开始 WP2；任一条件缺失时状态保持 `NOT_STARTED`，Private Beta 决策保持 `NOT READY`：

1. `mvp_task_package/post_p6/WP1_production_security_hardening.md` 已明确标记验收通过，并有可复现的 production SQLCipher、密钥生命周期、Keychain 删除与安全回归证据。
2. P6 基线仍通过，且 `docs/p6_release_gate_checklist.md` 中除 WP1 与本工作包负责项之外没有新增 blocker。
3. 对候选范围完成 code review，所有 correctness/security P1/P2 blocker 均已关闭或由负责人明确判定不阻断并留下理由；仅“现有测试通过”不能替代该检查。
4. 已选定候选 source commit；工作区干净，候选 commit 可从仓库重建，不依赖未提交文件。
5. 有可用的 Apple Development / distribution 签名配置和受支持真实 iPhone，但证据中不得记录 Team ID、账号或设备标识。
6. 有受信任的 LAN 或 Tailscale 私有测试网络；不得把 health-server 暴露到公网。
7. 已指定发布负责人、隐私材料审批人和必要的法务复核人；审批结论必须形成脱敏记录。

## 允许修改

仅允许为关闭本文门槛做最小修改：

```text
Makefile 中的 Private Beta RC 验收入口
RC / archive / provenance / 隐私静态检查脚本及其测试
iOS build/archive 配置、entitlements、HealthKit 用途文案和 PrivacyInfo.xcprivacy（仅用于匹配既有实际行为）
本地 production-encrypted E2E 与真实设备验证脚本
release candidate、隐私/App Review 和验收证据文档
由本工作包测试直接发现、且属于既有 MVP 行为的发布阻断修复
```

若发现必须改变 API 核心语义、产品范围、数据用途或权限边界才能通过，不得在本工作包内自行修改；应保持 `NOT READY` 并上报。

## 禁止范围

```text
不得进入 P7、商业化、定价、增长或长期路线图
不得承诺或执行公开发布、公开 App Store 上架或 public release
未经用户单独明确授权，不得上传 TestFlight、提交 App Review、邀请测试用户或对外发送材料
不得新增用户功能、云端 SaaS、cloud mode、外部模型、第三方健康 skill 或外部 telemetry
不得引入 Redis / NATS / MQTT Event Bus、多用户、家庭版、NAS 包或备份 / 恢复
不得写 HealthKit，不得扩大 HealthKit 读取范围，不得加入暂缓健康类型
不得让 OpenClaw 直接读 DB、接收 raw samples 或获得写入 / 删除 / 分享 / 通知能力
不得使用 dev/test plaintext 证据替代 production-encrypted server 验证
不得把健康值、raw payload、secret、token、IP、device ID、Team ID、账号或本地绝对路径写入证据
```

## 任务

### 1. 锁定 release candidate 与 provenance

1. 选择一个干净的 source commit，记录 commit SHA、branch/ref、构建时间、Xcode/SDK/Swift 版本、scheme、configuration、版本号与 build number。
2. 生成只含非敏感构建元数据与校验值的 provenance 记录；记录验证前后的 `git status`，禁止用未提交改动构建候选包。原始产物使用受控目录中的逻辑 artifact ID、相对引用和 SHA-256 关联，仓库证据不得写本机绝对路径。
3. current signed archive 和真实设备安装包必须可追溯到同一 locked source commit 与明确的 build configuration。若二者因签名流程无法逐字节相同，必须记录可验证的源码、配置、版本与产物映射，不得声称二进制完全相同。
4. 后续任何代码、配置、entitlement、用途文案或 privacy manifest 变化都会使候选失效，必须生成新 RC 并重跑本工作包全部 gate。

### 2. 生成并核对 current signed archive

1. 从 locked source commit 生成 current signed archive，保存脱敏构建结果和产物校验值。
2. 验证 archive 可解析、签名有效、bundle/version/build 与 provenance 一致；构建不得依赖未提交 secret。
3. 从同一候选源码和配置生成可安装的 current signed build，在受支持真实 iPhone 上全新安装或明确记录升级路径；不得复用无法证明 provenance 的历史安装包作为证据。
4. 将 archive、日志和报告保存在不进入 Git 的本地受控目录；仓库只提交脱敏摘要。

### 3. production-encrypted 全链路 E2E

使用 WP1 已验收的 production SQLCipher 路径启动 health-server，不允许设置 plaintext dev/test 豁免，并验证：

```text
current signed iOS build 完成本地配对和只读 HealthKit 授权
iOS 采集与上传进入 health-server
ingest 幂等、summary 生成、event_outbox 轻事件与 context 聚合边界正常
OpenClaw 只读拉取 context、生成受控 insight、ack 事件
所有 OpenClaw health tool 调用、insight 和 blocked capability 进入 audit_log
诊断只输出状态、计数和时间，不输出健康值或标识
数据库确为 production-encrypted，缺失/错误密钥和 plaintext 配置均 fail closed
```

自动化 fixture 可以作为回归证据，但不得替代 current signed build、真实 iPhone 与 production-encrypted server 的人工 E2E。

### 4. 真实 iPhone 网络断开与 Outbox 恢复

1. 在同步前人为断开 iPhone 到 health-server 的可达性，确认新数据留在本地 Outbox，UI 仅显示脱敏、可解释的连接错误。
2. 恢复同一受信任 LAN / Tailscale 私网连接，通过自动重试或手动同步使 Outbox 收敛。
3. 验证重试使用稳定 batch，server 不产生重复 batch/sample；不得在报告中记录 batch ID、payload hash、设备标识或健康值。
4. 验证暂停/恢复同步仍保持只读和本地优先边界。

### 5. OpenClaw offline recovery

1. health-server 与 iOS 运行、OpenClaw worker 停止时，确认 `event_outbox` pending backlog 保留且没有 raw payload 推送。
2. 启动 allowlisted OpenClaw worker 后确认事件被消费/ack、backlog 收敛、context 为聚合数据、insight 与 tool audit 完整。
3. worker 使用的 server token 与 iOS device secret 必须分离；报告只记录状态和计数。

### 6. 最终 archive 级隐私与审核核对

必须针对最终 RC archive，而不是只扫描源码：

1. 检查 App 自有与嵌入 framework/SDK 的 `PrivacyInfo.xcprivacy` 合并结果。若最终结论是不需要 App 自有 manifest，必须给出基于 archive 的明确理由；不得用“未发现文件”代替通过。
2. 盘点最终二进制使用的 Required Reason API，并为每项核对 Apple 允许的 reason declaration；无使用也必须形成可复核的零项结论。
3. 从 lockfile、linked binaries、embedded frameworks 与 archive manifest 交叉核对第三方 SDK 清单；实际为零时记录“最终 archive 未发现第三方 SDK”及检查方法。
4. 核对签名 entitlements 仅包含预期能力：HealthKit 只读产品行为、本地网络所需配置；不得意外包含 iCloud、push、HealthKit write 或其他未批准能力。
5. 核对最终 `NSHealthShareUsageDescription`、App 内 onboarding/权限文案、隐私政策、App Privacy 和 App Review notes 对数据类型、用途、本地 server、只读、无广告、无 tracking、无 cloud mode 的描述完全一致。
6. 扫描 archive、符号、配置、日志样例和提交证据，确认没有 secret、token、health payload、外部 telemetry endpoint 或未披露 SDK。

### 7. 隐私与 App Review 材料人工批准

发布负责人、隐私审批人和必要的法务复核人必须人工确认：

```text
可访问且与实际数据流一致的隐私政策 URL
App Privacy 中 Health & Fitness 数据、purpose、linkage 与 tracking 答案
HealthKit 每类读取数据的用途说明与只读边界
App Review notes 的本地 server 复现步骤、无诊断/治疗/紧急判断说明
删除本地仓库、iOS Outbox/state 与 Keychain secret 的用户路径和限制
第三方 SDK、Privacy Manifest、Required Reason API 与 entitlements 核对结果
支持与问题反馈路径（不承诺医疗或紧急响应）
```

审批记录只保存角色、日期、结论和材料版本，不保存账号、签名身份或个人敏感信息。任一材料未批准即保持 `NOT READY`。

### 8. Private Beta gate 决策

逐项汇总自动化、archive、真实设备、production-encrypted E2E 和人工批准证据，由发布负责人给出以下唯一一种结论：

- `Private Beta READY`：本文全部验收条件通过，可以在另行获得用户授权后进入受控 TestFlight 上传/邀请流程。
- `Private Beta NOT READY`：列出 blocker、负责人和重新验证范围，不执行上传、邀请或对外承诺。

本结论不评估 public release；公开发布始终保持独立且未授权。

## 验收条件

以下条件必须全部满足，WP2 才能标记完成并给出 `Private Beta READY`：

- [ ] WP1 已通过且其 production SQLCipher、密钥生命周期以及三类删除合同和安全证据在 RC 上复验通过。
- [ ] locked source commit、clean tree、工具链、版本、build number、签名 archive 与真实设备 build 的 provenance 完整且彼此一致。
- [ ] current signed archive 生成、签名和产物核对通过；真实 iPhone 安装的是可追溯到同一候选源码/配置的 current build。
- [ ] `make test`、`make p6-check`、WP1 新增的 `make production-security-check` 与本工作包新增的 `make private-beta-rc-check` 全部通过，且 iOS/签名/archive 检查不得因环境缺失而 skip 后仍被算作通过。
- [ ] current signed iOS → production-encrypted health-server → OpenClaw 的真实 E2E 通过，summary、轻事件、聚合 context、insight、ack、audit 和诊断均符合合同。
- [ ] 真实 iPhone 网络断开时 Outbox 保留，恢复后收敛，重试不产生重复入库，UI/证据保持脱敏。
- [ ] OpenClaw 离线时 event backlog 保留，恢复后消费/ack 并收敛；OpenClaw 未接收 raw samples。
- [ ] production 数据库加密与错误密钥/缺失密钥/plaintext production fail-closed 证据通过；dev/test plaintext 未被用作替代证据。
- [ ] final archive 的 PrivacyInfo、Required Reason API、第三方 SDK、签名 entitlements、HealthKit 用途文案和敏感信息扫描均完成且无未解释差异。
- [ ] 隐私政策 URL、App Privacy、App Review notes、HealthKit 用途说明与删除路径已经规定角色人工批准。
- [ ] forbidden capabilities、只读 HealthKit、OpenClaw allowlist、本地优先、无外部 telemetry/health payload 与无 cloud mode 回归通过。
- [ ] 所有提交的验收证据均不含健康值、raw payload、凭据、IP、device ID、Team ID、账号或本地绝对路径。
- [ ] gate 报告明确 `READY` 或 `NOT READY`；未经单独授权未执行 TestFlight 上传、用户邀请、App Review 提交或公开发布动作。

任一项失败时，状态只能是 `EXECUTED_NOT_READY`：可以交付“验证执行完毕但 Private Beta NOT READY”的报告，但工作包验收仍为未通过，也不得声称 Private Beta ready。

## 自动化命令

以下仓库命令当前已存在，执行 WP2 时必须通过：

```bash
make test
make p6-check
```

WP1 必须新增且 WP2 必须重新执行：

```bash
make production-security-check
```

该命令在创建本工作包时尚不存在；WP2 不得用历史 WP1 报告替代当前 RC 上的复验。

本工作包必须新增统一入口：

```bash
make private-beta-rc-check
```

`make private-beta-rc-check` 在本工作包创建时 **尚不存在，不能声称已执行或已通过**。实现后它至少要：

```text
验证 locked commit / clean tree / build metadata 的 provenance 合同
直接调用或等价 fail-closed 执行 `make production-security-check` 与 P6 基线
验证 RC archive 存在且与 provenance 的 bundle/version/build/configuration 一致
检查 archive privacy manifests、Required Reason API、第三方 SDK 与签名 entitlements
检查 HealthKit 只读权限/用途文案与无 cloud/telemetry/第三方健康 SDK 边界
检查所有机器生成证据的敏感信息红线
在缺失 archive、签名、WP1 证据或任何检查被 skip 时 fail closed
```

该入口只做本地构建/验证和脱敏报告，不上传 TestFlight、不提交 App Review、不邀请用户。真实 iPhone 网络切换、最终 UI/授权页和人工材料批准必须按下节另行执行，自动化不得伪造其通过状态。

## 人工门槛

以下项目不能由 simulator、fixture、mock server 或源码静态检查替代：

- [ ] 受支持真实 iPhone 上安装 current signed RC build，并核对 app version/build 与 provenance。
- [ ] 系统 HealthKit 授权页只出现 MVP 核心读取类型，没有写入开关或暂缓敏感类型。
- [ ] 真实断网/恢复、iOS Outbox 收敛、稳定重试与脱敏状态 UI。
- [ ] production-encrypted health-server 与真实 iPhone/OpenClaw 全链路 smoke。
- [ ] OpenClaw 实际离线/恢复、backlog 收敛、context/insight/audit 边界。
- [ ] final archive 的签名、entitlements、PrivacyInfo/Required Reason API/SDK 盘点人工复核。
- [ ] 隐私政策 URL、App Privacy、App Review notes、HealthKit 文案和删除说明按角色批准。
- [ ] 发布负责人签署 `Private Beta READY` 或 `NOT READY`；该签署本身不触发任何上传或邀请。

人工记录必须使用脱敏状态、计数、版本和时间；不得截取或抄录健康值、配对字段、网络地址、设备标识、Team ID 或账号。

仓库中的脱敏 evidence 条目至少包含：逻辑 artifact ID、source commit、version/build、SHA-256、验证项、状态、计数、时间、审批角色和结论。原始 archive、设备日志和扫描输出只保存在受控目录，并通过逻辑 ID 关联；不得在仓库记录绝对路径或敏感原文。

## 交付物

执行 WP2 后至少交付：

```text
Makefile 的 private-beta-rc-check 入口及其聚焦测试
脱敏 build provenance 与 RC artifact manifest
current signed archive 自动化核对报告
真实 iPhone + production-encrypted server + OpenClaw E2E 报告
真实网络断开 / Outbox 恢复与 OpenClaw offline recovery 报告
archive 级 PrivacyInfo / Required Reason API / SDK / entitlements 审查表
经人工批准的隐私政策、App Privacy、HealthKit 用途与 App Review notes 版本记录
Private Beta READY / NOT READY gate 报告
```

archive、`.ipa`、签名文件、原始设备日志、数据库和包含本机路径的原始扫描结果不得提交到 Git；只提交脱敏、可复核摘要。

## 未决事项

本工作包创建时以下事项尚未解决，因此当前状态保持 `NOT_STARTED`，Private Beta 决策保持 `NOT READY`：

1. WP1 尚需先完成并提供 production security 验收证据。
2. 最终 RC commit、version/build number 和可用签名环境尚未锁定。
3. `make private-beta-rc-check` 尚未实现。
4. current signed archive 与同源真实设备 build 尚未生成和验证。
5. 最终 archive 的 PrivacyInfo、Required Reason API、第三方 SDK 与 entitlements 结论尚未知。
6. 隐私政策 URL、App Privacy、App Review notes 与审批记录尚未完成。
7. 尚未决定本次受控验证使用 LAN 还是 Tailscale；两者都必须保持私网且不得公网暴露。

这些事项只能在执行本工作包时基于实际候选构建关闭；不得预先写成通过。

## 完成输出

工作包执行结束必须输出：

```text
完成内容
变更文件
候选 commit / version / build（只含非敏感 provenance）
测试命令
测试结果
人工验证结果
隐私 / App Review 审批结果
未完成项与 blocker
是否满足本工作包验收条件
Private Beta 决策：READY / NOT READY
是否执行 TestFlight 上传或邀请（默认必须为“否”）
是否满足 public release（固定不在本工作包评估范围）
是否触碰禁止范围
```

没有全部满足本文验收条件时，状态必须为 `NOT_STARTED`、`IN_PROGRESS` 或 `EXECUTED_NOT_READY`，不得声称 WP2 验收通过、Private Beta ready、production ready 或 public release ready。
