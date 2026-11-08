# RW4 云仓库安全方案

> 当前后续目标已改为 [Railway 密文中转＋Mac 本地处理](/docs/decisions/0005-railway-ciphertext-relay-mac.md)，见[新架构](/docs/relay_mac_architecture.md)、[中转协议](/contracts/post_p6_ciphertext_relay.md)与 [RM 工作包](/mvp_task_package/post_p6/relay_mac/README.md)。以下保留原全云方案的技术依据和验收定义；与新拓扑、密钥位置及实施顺序冲突处不再作为后续执行指令。旧安全边界按新决定中明确保留的部分继续生效。

本文记录 [RW4 工作包](../mvp_task_package/post_p6/railway/RW4_cloud_storage_security.md)的技术方案，基线为 PR #14 合并后的 `94cc0b4`。源码与官方资料核对日期为 2026-11-07。用户随后确认第 1 节三个取舍并授权本地合成实现；[范围决定](decisions/0003-railway-encrypted-synthetic-storage.md)与[云端存储合同](../contracts/post_p6_cloud_storage_security.md)记录已采用行为。本文其余内容描述目标与理由，实际覆盖范围见[本地验收记录](evidence/rw4_local_security.md)和 [STATUS](STATUS.md)。

本地加密、撤销和删除实现已有独立证据。用户现选择 [Trial 私有源码构建例外](decisions/0004-rw4-trial-source-build-exception.md)继续准备合成验收；具体配置、预算、初始化与回收见[执行准备](deployment/rw4_remote_readiness.md)。本轮仅完成文档及本地验证，远端配置/部署待确认。真实数据进入仍属于 RW6。

## 1. 已确认的取舍

| 决策 | 建议 | 影响与边界 |
| --- | --- | --- |
| 密钥托管 | 使用 health-server 专属 Railway sealed variable，部署在外部构建并按 digest 固定的镜像 | 接受 Railway 平台、部署管理员及 health-server 运行进程处于可信边界；密钥会以环境变量进入进程。该信任边界已获用户确认 |
| 派生数据 | 安全模式下，健康内容只持久化在 SQLCipher 仓库中；摘要按请求在内存生成 | health-server 不再落地 Inbox 健康 JSON/Markdown，首个普通接收器只保留去重/投递元数据。离线 Markdown 留存需另定保护措施 |
| 换钥与恢复 | 首版不提供在线 rekey 或产品备份恢复；密钥丢失/疑似泄露时停用旧仓库，受控删除后创建空仓库 | 数据连续性会中断；失去密钥的历史数据不可恢复。不能只改变量值继续打开旧库 |
| 环境隔离 | 新建安全验收环境与卷，以合成数据测试；未来真实数据再使用全新环境、卷和密钥 | 现有 RW2/RW3 synthetic 明文数据不迁移，个人本机库不导入 |

其中密钥托管和数据丢失语义已获本轮用户确认。普通依赖版本锁定、测试工具和文件组织由工程实现决定。

[WP1](../mvp_task_package/post_p6/WP1_production_security_hardening.md) 的本地方案规定“密钥值不进入 env”。若选择上述 Railway 方案，必须在新的云端合同中明确这一**仅适用于云端的差异**，保留禁止把密钥写入代码、命令行、日志、镜像和报告的要求。sealed variable 不能被描述为已满足原本地 Keychain 合同。

## 2. 现有实现与待补能力

| 已核对的位置 | 当前行为 | RW4 所需变更 |
| --- | --- | --- |
| [database.py](../services/health-server/health_server/database.py) | 标准 SQLite 连接；SQLCipher 配置触发拒绝启动 | 加密连接、首次建库、重启打开与迁移都使用已验证 driver |
| [cloud_apps.py](../services/health-server/health_server/cloud_apps.py)、[diagnostics.py](../services/health-server/health_server/diagnostics.py) | readiness/诊断另有直接 SQLite 只读连接 | 统一进入受控连接入口，覆盖只读 URI、异常类型和关闭连接语义 |
| [summary.py](../services/health-server/health_server/summary.py)、[openclaw.py](../services/health-server/health_server/openclaw.py) | 上传后构建摘要及报告路径可写 Inbox 文件 | 安全模式禁用这些健康内容落盘路径，接口内容从受保护数据生成 |
| [普通接收器](../deployment/railway/rw3-private/receiver.py) | `receipts.db` 的 `markdown` 列存储完整摘要 | 保留协议去重能力，持久状态仅含事件标识、摘要散列和处理状态；健康正文只在内存使用 |
| [security.py](../services/health-server/health_server/security.py)、[app.py](../services/health-server/health_server/app.py) | 设备 HMAC 凭据来自配置；防重放集合在内存中 | 设备撤销与防重放状态持久化，重启后继续生效 |
| [设备初始化](../services/health-server/health_server/database.py) | 已存在设备在启动注册时被设置为 `active` | 撤销状态不得由旧配置在重启时重新激活 |
| [iOS AppModel](../apps/ios-healthbridge/HealthBridge/App/AppModel.swift)、[KeychainSecretStore](../apps/ios-healthbridge/HealthBridge/Persistence/KeychainSecretStore.swift) | 已有配对及 Keychain 删除底层能力；尚无本包定义的完整删除交互验收 | 明确取消同步、清本地数据和云端删除的独立入口与失败提示 |

现有 RW3 读摘要接口已使用 `write_files=False`；这不能覆盖 ingest、报告写入和接收器自己的存储。当前缺口属于真实数据前的加固范围，保留既有 synthetic 验收结论。

## 3. 存储与运行架构

继续采用 health-server 单体双入口和独立 worker。公网 `8080` 保留现有路由白名单、设备 HMAC、防重放及资源上限；私网 `8787` 维持独立服务凭据。worker、投递器和普通接收器不挂载仓库卷、不取得 DB 密钥。接收器继续留在私网，公网通用读取路由不在本包中开放。

health-server 的两个入口共享进程内存、DB 密钥和资源。同环境服务可直接访问 `8080`，应用仍须逐请求验签。Railway 管理令牌只用于控制平面操作，Edge Rules 只提供公网边缘过滤；二者均不能替代应用鉴权。沿用已确认的 Edge Rules 配置与取舍，不因 RW4 默认新增规则或浏览器挑战。

### SQLCipher 与构建

候选 driver 为维护者发布的 `sqlcipher3==0.6.5`，目标 Python 3.12、Linux amd64。2026-11-07 查询 [PyPI 发布清单](https://pypi.org/project/sqlcipher3/0.6.5/#files)，存在 `sqlcipher3-0.6.5-cp312-cp312-manylinux_2_28_x86_64.whl`，SHA-256 为 `fc60aa16b9fe676797cdfcb9988f0b7cc0fda1fe1b2d7fc31a8648c7c786ebf1`。正式锁定时重新核对原始散列，并使用支持该 wheel 的 glibc 基础镜像。

维护者说明该 driver 提供自包含 SQLCipher wheel，来源见 [sqlcipher3 仓库](https://github.com/coleifer/sqlcipher3)。元数据核对之后已使用实际二进制进行本地验证，具体版本见验收记录；Python 包版本与内含 SQLCipher、SQLite 和 OpenSSL 版本分别记录。

实施时先在隔离 Linux amd64 容器验证 `cipher_version`、SQLite 版本、crypto provider、编译选项、事务及异常行为，记录依赖与镜像 digest、许可证和构建来源。若实际版本或来源不满足要求，重新选择明确版本并记录差异；禁止静默替换成标准 SQLite。

所有业务、迁移、readiness 和诊断连接使用同一存储入口。先验证密钥格式并设置 key，再读取 schema 验证解密，最后执行迁移；只执行 `PRAGMA key` 无法证明正确密钥。[SQLCipher API](https://www.zetetic.net/sqlcipher/sqlcipher-api/)说明，错误 key 通常到首次读库才暴露。

首次建库通过受控初始化动作完成。常规启动要求已有仓库身份与预期挂载相符，空卷、错误挂载、错误/缺失 key、driver 缺失、只读卷及损坏均 fail closed；不得自动生成新 key、覆盖旧库或用空库宣称恢复成功。`production + plaintext` 在任何 allow flag 下都拒绝。

### 文件保护范围

| 内容 | 保护与保留方式 | 验证方法 |
| --- | --- | --- |
| DB、含数据页的 WAL/rollback journal | 由 SQLCipher 加密 | 正确 key 可读；错误 key/标准 SQLite 不可读；在事务仍打开时检查 WAL/journal，不能只检查关闭后已清理的文件 |
| SHM、其他临时文件 | 不将其笼统宣称为已加密；限制卷权限，数据库临时存储配置为内存 | 检查实际编译与运行配置、崩溃残留及临时目录；用合成标记检查内容泄漏 |
| Inbox 与接收器健康正文 | 安全模式不持久化；报告规范数据与审计留在加密仓库中 | 执行 ingest、report、summary 和接收重试后扫描所有应用可写位置 |
| 接收器去重信息、投递状态 | 最小元数据，限制访问与保留时间；仍列入删除范围 | 不含健康数值、正文或凭据；独立标识也按敏感元数据管理 |
| stdout、平台日志、异常信息 | 仅稳定错误类别、脱敏计数和运行状态 | 正向与失败测试均检查，禁用 SQL trace、环境变量 dump 和请求正文日志 |

[SQLCipher 设计说明](https://www.zetetic.net/sqlcipher/design/)明确区分主库/日志数据页和其他临时文件。明文标记扫描只是补充证据，须同时验证实际 driver、正确/错误 key 及文件保护配置。Python 内存中的密钥和已解密上下文不属于静态文件加密的保护范围。

## 4. 密钥生命周期与平台信任

### 两种托管方式

| 方式 | 能提供什么 | 成本与限制 |
| --- | --- | --- |
| Railway sealed variable（建议） | UI/API 无法读回值，部署时给 health-server 注入独立 key；不增加外部密钥服务 | 平台仍可向工作负载提供明文；部署管理员可通过修改程序读取 key；运行进程可读取 key |
| 外部密钥服务 / KMS envelope | 独立权限、解密审计和撤销入口，可把持久保存的 DB key 包裹后存放 | 需选供应商、费用、引导身份与出站策略；获准运行的程序仍取得解密材料，服务失联会阻止启动 |

Railway 官方说明 sealed variable **同时提供给 builds 和 deployments**，仅其 UI/API 读回受到限制；复制服务/环境、PR 环境不会自动复制 sealed 值。[变量文档](https://docs.railway.com/variables#sealed-variables)

正式目标使用私有、预先构建的固定 digest 镜像，构建流水线不拥有运行服务的 key，也不使用带 key 的 Railway 源码构建。仅本轮合成验收采用已确认的 Trial 例外：私有 GitHub 固定审核 SHA、关闭自动部署、一次性 key；sealed 仍向 builds 和 deployments 提供值。哨兵检查覆盖可见日志、配置/历史及可取得文件层，不证明平台从未取得 key；无法导出的远端层和平台内部保留继续记证据缺口。只在部署后“设置为 sealed”不能证明之前没有泄漏，正式目标也不因例外通过而满足。

平台自行管理的磁盘/变量加密仍属于 Railway 的信任边界。[平台安全说明](https://docs.railway.com/enterprise/security)将基础设施保护与应用责任分开。选择 sealed 方案须接受这个边界；若要求 Railway 或部署管理员无法获得明文，本架构和上述两种普通 key 注入方式均不能给出该保证。

### 建议的生命周期

1. **生成**：每个仓库使用操作系统安全随机数生成独立 256-bit key；与设备 HMAC、worker、reader、投递凭据完全分开。生成/注入工具不得把值放入命令行、文件、终端或验收附件。
2. **保存与注入**：key 仅配置为 health-server 服务级 sealed variable，不使用 workspace/environment 共享变量。worker 与接收器不持有变量引用；镜像和源码不含 key。
3. **启动与运行**：启动读入内存，连接前检查格式与实际解密结果。关闭 core dump 与调试 dump；移除环境变量副本不应被描述为已可靠擦除全部进程内存。
4. **变更**：首版不做在线 rekey。管理员不得仅更新变量后重启；key 丢失或疑似泄露时先停止数据读写，按受控删除流程结束旧仓库，再以新 key 初始化空仓库。
5. **删除**：删除当前平台变量、受控工具中的临时副本及仓库。历史部署配置和平台副本的保留应单独核实；仅删除当前变量不足以证明密钥的所有副本消失。

不新增产品备份/恢复功能，也不凭上述方案宣称“加密擦除完成”。用户已接受第 1 节无换钥迁移、无历史恢复的首版限制。

## 5. 撤销、防重放与删除语义

设备 HMAC 验签保留原 canonical request 规则。新增持久撤销检查和重放记录，使用加密仓库事务确保并发相同请求最多一次获准，且在有效时间窗内重启仍不能重放；仓库不可用时拒绝请求。批次幂等与防重放分别验证。

撤销与上传的竞态也需要合同定义：建议撤销事务完成后拒绝新的请求；与撤销并发的写事务按提交顺序处理，在删除仓库前排空已开始的写任务。不得只更新 `registered_devices.status` 而让 HMACVerifier 继续信任配置，也不得让旧配置在启动时复活已撤销设备。重新配对必须显式登记新凭据。

| 用户/运维动作 | 范围 | 建议的失败与恢复行为 |
| --- | --- | --- |
| 断开同步 | 停止 iOS 调度、取消/等待同步任务并移除本机配对凭据；保留本地未上传队列及已有云数据 | 明确展示保留队列；远端撤销未完成时标记“仅本机断开”，不能声称泄露凭据已失效 |
| 删除 iOS bridge 本地数据 | 清理本地配对、Keychain secret、anchor、Outbox 和应用缓存；不写/删 HealthKit | pending/failed Outbox 非空时说明未上传数据会丢失，用户确认后删除；中途失败保持同步关闭并可重试 |
| 撤销服务端凭据 | 禁用指定设备或服务凭据；保留健康仓库 | 经受控管理工具执行，拒绝旧凭据并验证重启后仍拒绝；不新增公网任意配对/管理 API |
| 删除云仓库 | DB/WAL/SHM、Inbox 遗留、审计、投递状态、接收器相关缓存、key 及已登记平台副本 | 分步记录完成/失败，保持服务关闭；重试只作用于明确的环境与资源清单 |

云仓库删除建议顺序：关闭公网业务接收及私网业务读取 → 停止 worker/投递与后台任务并排空写入 → 撤销设备及服务凭据 → 清理接收器和应用控制的派生内容 → 停止所有挂载进程 → 删除 key 配置及登记的卷/备份 → 核实平台删除状态。过程中保留无健康内容的操作回执。任何一步失败均不恢复读写、不跳过未完成项。

仓库内 `audit_log` 随删除消失。应用的删除操作回执只记录操作状态与时间，不能恢复历史审计内容。操作限制在预先核对的资源 allowlist，错误环境、错误资源和路径越界必须拒绝；当前轮次不执行任何真实删除。

### 平台删除的实际边界

Railway 的卷删除有最长 **48 小时的可恢复窗口**，官方说明窗口后永久删除；不能在发出删除请求时展示“已立即物理擦除”。[Volume 删除说明](https://docs.railway.com/volumes/reference#deletion-and-restoration)

平台还支持独立的卷备份和定期保留。[备份说明](https://docs.railway.com/volumes/backups) 首版建议关闭自动备份，并核对实际是否存在手工备份、恢复遗留卷和独立接收器卷。平台功能存在不意味着本产品提供恢复承诺。

应用日志保留期、历史部署变量、备份删除后的底层副本保留及平台物理擦除方式，仍需在真实数据进入前取得明确说明并写入用户告知；本轮查阅资料不足以证明所有副本立即清除。平台不可直接验证的部分保留为限制，不用本地删除测试替代。

## 6. 实施顺序与验收

以下顺序用于实施与验收；本轮授权止于本地合成实现，远端部分保留待办。正式合同及兼容镜像已建立，具体执行状态由 STATUS 维护。

| 步骤 | 交付 | 通过要求 |
| --- | --- | --- |
| RW4-A 合同 | 记录已选密钥托管、派生数据、换钥限制、撤销/删除、平台信任和错误语义 | 用户确认关键取舍；合同与原本地/合成合同的适用范围明确 |
| RW4-B 加密存储 | 锁定 driver/镜像、统一连接入口、独立安全配置、受控初始化 | 正确 key 建库/迁移/重启成功；错误/缺失 key、driver、卷均拒绝；原文件不被改坏 |
| RW4-C 数据与凭据 | 禁用明文健康派生文件、接收器最小状态、持久撤销与防重放 | 重启后旧签名拒绝；撤销后旧凭据拒绝；普通摘要、报告和持久投递继续通过 |
| RW4-D 删除与说明 | iOS 独立动作、受控云删除工具、失败恢复 runbook 与云托管说明 | pending Outbox、删除中断、错误资源等负向用例通过；真实数据前补当前签名 iPhone 的删除交互证据 |
| RW4-E 合成验收 | 本地完整证据后，核实并安排新环境/卷的远端合成验证 | 密钥注入、重部署、卷权限、删除边界、日志与费用条件均有实际证据；未完成项仍限制真实数据进入 |

本地和远端分别记录结果，远端开始前重新核对套餐、卷数量/容量、区域、预算、平台日志/备份策略及固定审核提交流程。正式固定 digest 镜像目标保持独立；本轮 Trial 源码例外须按[执行准备](deployment/rw4_remote_readiness.md)分别记录功能、数据保护和构建隔离限制。未超出现有范围的工程细节自主处理；新增费用或安全合同变化先提交具体差异。

核心验收用例：

- **加密及失败**：实际 driver/version；正确 key 重启；错误/缺失 key 与标准 SQLite 读取失败；拒绝明文旧库；生产模式全部 allow flag 组合；空卷/坏卷/只读卷不得静默重建；崩溃后的 WAL 恢复。
- **敏感内容**：构建、镜像层、stdout、异常、临时目录、Inbox、接收器卷无测试 key 或合成健康正文；报告只在加密仓库及获准运行内存中；验证平台日志保留配置。
- **鉴权及并发**：公网和同环境直连 `8080` 都必须验签；重启、并发、时间窗边界下防重放；撤销与在途请求竞态；reader/worker/投递凭据分别撤销；`/healthz` 保持无敏感信息，存储故障时 readiness 明确失败。
- **已有行为**：合法移动端签名请求成功；私网摘要、report/ack、持久投递不回归；T25 超时后后台任务仍占名额直至结束；公网禁用路由继续拒绝。
- **删除**：只操作 allowlist；每步注入故障并重试；撤销后重启不复活；iOS 不触及 HealthKit；平台回执区分提交、保留窗口和最终完成；新建空仓库使用新 key。

RW4 完成条件沿用[工作包验收](../mvp_task_package/post_p6/railway/RW4_cloud_storage_security.md#实施与验收)。文档检查通过只证明结构、链接与记录规则符合要求；SQLCipher、远端运行、iPhone 和真实数据门槛都需要各自证据。
