# RM5 远端合成验收计划

更新于 2026-11-11。2026-11-10 的独立合成窗口已结束，下面账号/费用读回保留原日期。本轮先按[核心业务优先计划](relay_core_acceptance.md)重排和本地验证，**暂不重新创建资源或部署 Railway**；恢复执行须用户确认新的窗口。本文件是执行计划，不是远端验收结果。当前状态见 [STATUS](../STATUS.md)，协议及期限只以[中转合同](../../contracts/post_p6_ciphertext_relay.md)为准，验收范围见 [RM5](../../mvp_task_package/post_p6/relay_mac/README.md#rm5-railway-远端合成验收)。

实体 iPhone C07 结果回程的新窗口使用[结果回程远端计划](relay_phone_results_remote_plan.md)。本文保留基础资源、初始化和原 C01–C06 的流程。

建议保留 Trial 和私有源码构建：新建一个独立项目，一个常驻 relay、一个新卷；同环境直连验收时增加一个临时探针服务，无公网、无卷，结束即回收。Mac health-server、SQLCipher、解密/回执私钥和独立 worker 继续在本机。全部使用新合成归属、一次性凭据和确定性 worker，模型调用为零。

## 1. 进入条件与明确后置项

本地准备基线为 `main@3c7c4e6feb633c8a3ffd9deb4e5e0150f47af408`，PR #19–#25 已合并；本轮开始时工作区干净，与 origin/main 无差异。已有 RM1/RM2、本地 Mac 主链路、手机协议和真机前后台/重启恢复证据，入口为 [RM3](../evidence/rm3_delivery.md)、[RM4](../evidence/rm4_phone.md)及[真机重启记录](../evidence/rm4_iphone_reboot.md)。

用户于 2026-11-10 明确暂缓 iPhone 首次解锁前验收，R18 Mac 睡眠也继续暂缓。两项保留未验收，不降低保护要求、不把 RM3/RM4 改为 PASS。RM5 的正常核心闭环必须包括实体 iPhone 前台 HTTPS → relay → 原生 Mac → A2 与独立 worker；独立合成客户端是预检路径。设备不可用时真机核心项为 NOT_RUN，不能用 CLI 通过替代完整核心结论。所有业务异常与恢复另列“用户要求后置”，不阻塞已完成的正常功能结论。无真实 HealthKit 授权或读取。

最初准备基线**尚不是完整的 Railway 执行包**：原 `relay_admin init` 不负责平台 root 卷的受控降权，原端到端脚本会自建本地 relay，不能直接给它换成公网 URL 就当作远端工具。第 4 节工作完成、聚焦验证与 PR 审查通过后，才冻结最终部署 SHA；上述 main SHA 是准备基线，不是对未来改动的部署批准。

## 2. 账号与平台核对

2026-11-10 约 09:33–09:37（Asia/Shanghai）只读核对；执行前必须刷新，不能把本表当作持续有效的额度保证。

| 项目 | 实际读回 / 依据 | 对执行的影响 |
| --- | --- | --- |
| 套餐与余额 | Dashboard Plans：Trial，剩余 $4.87 / 25 天；当前用量约 $0.13，账单 $0 | 本轮不升级、不充值；创建前回读余额及是否过期 |
| 账号已有资源 | 连接器列出 1 个项目 `openhealthagent`，`synthetic` 内 2 个服务、1 个 500 MB 卷，无 staged changes；两服务最新 deployment 为 SUCCESS | 这是配置/部署记录，不是新业务验收；原 RW2 不改动、不复用、不清理 |
| 实际内存口径 | Plans：2 vCPU / 0.5 GB RAM 每服务；Usage 与官方套餐文档：1 GB RAM | 本方案按 0.5 GB 上限设计；执行时回读实际可配置限额 |
| 公布数量配额 | Trial：5 项目、每项目 5 服务、3 卷；卷默认 0.5 GB，镜像上限 4 GB | 提案峰值 2 服务、1 卷；公开数量足够，账号实际剩余额度与创建权限仍须执行前核实 |
| 区域 | 旧项目为新加坡 `asia-southeast1-eqsg3a` | 新项目首选新加坡；需回读当前可选区域，不自动跨区替代 |
| 访问与费用控制 | 当前页面未显示可读回的 workspace hard limit；现有连接器不提供该值，当前 PATH 无 Railway CLI | 保留待核实；不得把 $1 操作预算称为已设平台 hard limit |

官方依据：[套餐与计费](https://docs.railway.com/pricing/plans)、[数量配额](https://railway.com/pricing)、[Trial 网络限制](https://docs.railway.com/pricing/free-trial)、[卷限额](https://docs.railway.com/volumes/reference)。执行前另核实 Full/Limited Trial、域名和私网能力、私有仓库读取授权、构建并发/时长限制、卷保留/备份设置及实际资源限额。配额不足不以新建失败试探、不自动升级。

### 本轮执行前复核（2026-11-10 15:21，Asia/Shanghai）

CLI 5.71.0 的只读 GraphQL/usage 回读：`customer.isTrialing=true`，剩余额度约 **$4.863**、24 天；底层 `plan=HOBBY` 不代表已升级付费。实际 `subscriptionPlanLimit.projects=2`、每项目 5 服务、每项目 3 卷、卷最大 500 MB；现有 1 项目，当前仍容得下 1 个新项目。容器上限 2 vCPU / 1 GB、构建并发 3、软/硬时限 10/20 分钟、镜像 4 GB，域名配额 2、Edge Rules 0、卷备份数 0。执行仍采用本方案更低资源限额。

`workspaceUsage.usageLimit=null`；Agent 的 $1.50 限额属于另一个产品，不能作为本轮容器费用保护，也不启用 Agent。当前总资源用量约 $0.137，包含旧 RW2，不能算成本轮增量。API 没有返回 Full/Limited Trial 标签，创建前仍须核实；本轮尚未创建资源。只读根文件系统和出站阻断没有找到受支持的容器配置开关，因此不宣称平台具备本地 Docker 的两项控制；端侧密钥不上传、应用鉴权和非 root 要求不变。

## 3. 拟执行资源与配置

| 资源 | 配置 | 存续时间与权限 |
| --- | --- | --- |
| 项目 / 环境 | 新 `openhealthagent-rm5-synthetic` / `synthetic`；若重名先核对，不覆盖 | 与 RW2 分离；先记录真实 project/environment/service/volume ID allowlist |
| `relay` | 1 副本、1 进程，0.5 vCPU / 0.5 GB RAM 上限；新加坡；`python -m health_server.relay_runtime` | 整轮最多 6 小时；正常 UID/GID 10001；不运行模型或 worker |
| `relay-queue` | 新 0.5 GB（平台可能显示 500 MB）卷挂 `/data`，应用队列独占 `/data/queue` | 只挂 relay；不复制旧卷，不启用备份；队列普通 SQLite 仅保存端到端密文/元数据 |
| `rm5-probe` | 临时单实例，0.25 vCPU / 0.25 GB RAM 上限；无卷、无域名、无 TCP proxy | 累计最多 1 小时；只从私网向 relay:8080 发请求；只持自身一次性合成 HMAC，不能读取完整 relay 配置或端侧私钥 |
| 公网入口 | 1 个 Railway 临时 HTTPS 域名 → relay:8080；`PORT=8080`，探针 `GET /healthz` | Edge Rules 暂缓；仅 healthz 匿名；所有 relay 请求应用侧 HMAC/作用域/防重放不可省略 |
| Mac | 新合成 SQLCipher 仓库、原生 Keychain owner、独立签名 worker，loopback API | Mac 主动向固定 HTTPS origin 拉取；无公网监听，无后台常驻安装，运行后回收本轮进程/数据/密钥 |
| 客户端 | 独立 Swift 合成客户端预检；隔离签名实体 iPhone App 正常 HTTPS 全链路必测 | 新 owner 和 Outbox；不使用真实数据、不使用上一轮已删除的批次 |

relay 禁用自动分支部署、PR 环境、serverless sleep、CDN、tracing/自动 instrumentation；正常 restart 建议 ON_FAILURE / 最多 3 次，healthcheck timeout 60 秒。持卷部署的短暂停机与失败重试测试为“用户要求后置”，不许多副本共写。[卷部署限制](https://docs.railway.com/volumes/reference#caveats)

源码保持私有。使用仓库根作为构建上下文、`deployment/railway/relay/Dockerfile`，最终目标必须为 `runtime`，不能部署 validation/pytest 阶段。私有 GitHub 源码构建与私有 registry 拉取分别核对；后者要求 Pro，本轮不采用。[来源区别](https://docs.railway.com/services#service-source)

先建无源码空服务并暂存配置，确认关闭自动部署后，通过 `serviceInstanceDeployV2(commitSha: ...)` 提交最终审核 SHA；回读实际 deployment 的 repo/SHA 和运行产物的 `RAILWAY_GIT_COMMIT_SHA`，任何不一致即停止。暂存或服务配置中的 `source.commitSha` 不证明实际构建使用该 SHA，控制台 Apply 曾部署了不同提交，见[历史记录](../evidence/rm5_railway_volume_gate.md)。不能使用 Deploy Latest Commit 代替固定版本，也不能默认“连上分支再关闭”期间没有自动部署。[固定提交 API](https://docs.railway.com/integrations/api/manage-services#deploy-a-service)、[关闭自动部署](https://docs.railway.com/deployments/github-autodeploys#disable-automatic-deployments)

`OHA_RELAY_CONFIG` 含合成仓库/卷身份、公钥绑定及独立 upload/consumer HMAC，按 sealed 管理。它仍会提供给 **builds 和 deployments**；不宣称仅运行时可见。Dockerfile 不声明秘密 ARG/ENV、不复制凭据；手机签名私钥、Mac 解密/回执私钥和 DB key 均不进入平台。正式私有 digest 与无密钥构建目标继续单列待验收。[sealed 边界](https://docs.railway.com/variables#sealed-variables)

## 4. 确认后的实施顺序

| 步骤 | 工作内容与产物 | 继续条件 |
| --- | --- | --- |
| P0：本地执行包 | 复用初始化器/探针；补核心专用入口、真机配对登记与四类报告步骤，不给 runtime 增加测试 API | 正常核心预检、G01/G02 适用项和聚焦工具测试；保留既有安全证据，冻结审核 SHA。不重跑已通过恢复矩阵 |
| P1：预检与建资源（当前暂停） | 用户恢复部署后刷新第 2 节事实、旧卷回收与余量；记录用量、ID allowlist、新窗口/预算；创建空服务和新卷 | 余额至少 $1.50（本轮 $1＋旧资源余量 $0.50）；私有源码/固定 SHA 可用；限额已生效；没有未知 apply |
| P2：初始化与平台边界 | 一次性初始化、恢复 UID 10001、正常启动；先私网鉴权，再生成 HTTPS 域名 | 新卷正确身份、非 root、healthz、路径白名单通过；不得自动创建/重置数据库 |
| P3：核心功能 | 实体 iPhone 正常配对/合成 Outbox → HTTPS relay A1（手机保留）→ 原生 Mac SQLCipher → A2 → 手机释放 → 独立 worker；UI 同步核对 | C01–C06；A2 发生时 worker 仍待处理，随后确定性结果与完成审计可查；C07 结果查看缺口明确列出 |
| P4：异常与恢复（用户要求后置） | 重部署、租约竞争/到期、断网/重启、重复/冲突、回执丢失、过期/容量、睡眠及压力专项 | 未跑保持 NOT_RUN；已有历史不重跑。HMAC/即时重放/越权/伪 A2/SQLCipher 等必要门禁移到 G01–G05，仍必须满足 |
| P5：证据与回收 | 导出脱敏报告和用量；停止本轮进程，回收第 7 节资源并读回 | 回收失败单列 pending；保留必要恢复 journal，不把操作成功等同物理擦除 |

恢复部署后 P1–P3/P5 共享拟定最多 6 小时窗口：预检/初始化 1 小时、必要边界 1 小时、实体 iPhone 正常闭环与 UI/worker 核对 2 小时、余量及回收 2 小时。P4 不在本轮执行清单。失败重试计入窗口；不能为了等待 72 小时 TTL 或 30 天保留期自动延长运行。

### 一次性初始化与平台差异

Railway 卷在运行时挂载，pre-deploy 无卷，默认归 root；镜像内对 `/data` 的 chown 不能证明实际卷已可写。[平台卷说明](https://docs.railway.com/volumes#volume-availability)

在同一个 relay 服务上运行受控的一次性初始化部署：无公网/探针、restart=NEVER、暂用 UID 0，校验本轮 ID allowlist、真实 `/data` 挂载、无 symlink/嵌套挂载。挂载根须为 root:root、0700 或 0755，仅允许完全空，或只包含 root:root 所有、不可由组/其他用户写入且为空的真实 `lost+found` 目录。保留该平台目录，不删除、不递归 chown。

独占新建 `/data/queue`，设为 10001:10001、0700；挂载根保持 root 所有，仅为 0700 根目录补充执行权限供 runtime 穿越。清空附属组并降到 10001 后调用现有 `RelayQueue.initialize`，成功退出；不得以 root 启动业务。随后移除初始化命令/临时变量，恢复非 root runtime。未知文件、既存 `queue`（包括空目录）、重复/半初始化、错误身份、缺挂载、只读卷或权限异常均拒绝，不递归删改或自动修复。runtime、admin 默认目录和离线工具统一读取 `/data/queue`；原来直接放在 `/data` 的队列不自动迁移，也不以新建队列掩盖旧数据。

P0 已增加[初始化器](../../deployment/railway/relay/init_volume.py)，正/负向结果见[执行包记录](../evidence/rm5_execution_kit.md)。实际卷布局不同则停在初始化，不回退到普通容器路径。只读根文件系统、平台出站封锁不能由本地 Docker 结果外推：P0 核实平台控制能力与当前合同要求；不支持时单列差异并在执行前报告，不能默认为已启用。至少必须满足非 root、最小镜像、唯一数据卷、无端侧私钥及模型凭据。

本地初始化修复使用 `python3 scripts/rm5_local_check.py --bootstrap-only --report /tmp/rm5-bootstrap.json`，只运行初始化门禁、真实容器正常 A1/A2 及镜像检查；过期、租约恢复和压力验证不在此入口执行。容器夹具重现远端观察到的目录布局，不证明 Railway 已重新部署。合成协议客户端也不替代实体 iPhone、Mac SQLCipher 或 worker 的验收。

## 5. 远端验收矩阵（待执行）

下表保留 M01–M11 和原通过标准，用执行分类拆开正常功能、安全门禁、后置恢复、运维。均非本轮已通过结果，历史结果另保留；完整矩阵未满足时 RM5 仍 PARTIAL。

| 检查 | 操作及证据 | 通过条件 | 当前执行分类 |
| --- | --- | --- | --- |
| M01 来源/镜像 | repo/SHA、实际命令、UID、依赖/文件清单；默认构建及可取得日志/层扫描 | 私有固定审核提交；无 validation、秘密 ARG/ENV 或意外凭据文件；未知层明确未覆盖 | G02；不可见构建层明确限制，非核心全数前置 |
| M02 公网/私网（R05/R21） | HTTPS 与独立 probe → 私网 8080；匿名 healthz、合法/缺失/错误 HMAC、错角色/归属/路径 | healthz 正常；合法签名通过；两条路径都执行鉴权；无旧健康/管理/docs 路由，Edge 不替代 HMAC | G03，业务上传前必需 |
| M03 持久拒绝（R06） | 相同请求 nonce 重放，重启/重部署后在有效窗口内再放；错时间戳、撤销凭据 | 原 nonce 仍拒绝；新 nonce 的合法请求可用；撤销及审计持久，无 token 日志 | 即时重放/时间窗/撤销属 G03；跨重启/重部署用户要求后置 |
| M04 A1/卷（R07/R17） | 未初始化/错卷启动；有/无 A1 的停止恢复；重复信封/冲突；已知合成记录重部署后查询 | 无持久提交不声称 A1；同字节幂等，冲突拒绝；重部署不重建卷、不丢队列 | C02/G02 正常持久提交/正确卷；崩溃/重复冲突/重部署用户要求后置 |
| M05 A1→A2（R10–R14） | 先暂停本轮 Mac owner 留 A1，再启动原生 owner，核对 SQLCipher 事务和回执，最后启动 worker | A1 时客户端保留；Mac 就绪后小规模目标 5 分钟内入库；签名 A2 才释放；同 batch 只产生一份事实/任务；分析独立 | C02–C05，核心先行；手机有效 A2 释放应早于 worker |
| M06 恢复/租约（R08/R11/R18） | Mac 网络失败/进程重启、A2 回包丢失、两 consumer 抢同一条、120 秒租约真实到期、旧 lease | 不重复事实；回执可重发；仅一个活动租约；旧 lease 拒绝；不含 Mac 睡眠或手机首次解锁前测试 | 用户要求后置 |
| M07 数据保护（R01/R02/R04/R15） | 伪/错绑定 A2、坏设备签名、错 owner；本机签名/SQLCipher/沙箱复核，云端文件与日志哨兵 | 伪回执不清 Outbox；端侧秘密不传平台；relay 无合成明文，Mac 无明文仓库回退；worker 不读原始库 | G01/G04/G05；已有同版本负向证据保留，完整专项不全数前置 |
| M08 容量/慢请求（R06/R16/R17） | 有界测试 1 MiB 上限、头/body 期限、并发和满额拒收；隔离离线夹具构造存储余量不足 | 429/507 等按合同且客户端保留；不实际耗尽平台卷；healthz 保持可达。超过 30 秒仍占执行名额需专用受控探针证据，不能用慢上传替代 | 用户要求后置（容量/慢请求/并发压力）；现有输入限额保持启用 |
| M09 TTL/回执窗口（R09/R19） | 仅对本轮停止接收的队列，用隔离维护工具构造已到期/将到期时间，再恢复相同 runtime 查询、重投和竞争；记录注入清单 | 410/404 均不释放客户端；同 batch 新信封经 Mac 去重后获新 A2；重复请求不续 TTL；真实 72 小时/30 天经过仍标 NOT_RUN | 用户要求后置 |
| M10 实体 iPhone 核心必测 | 当前独立签名 App、合成源、指纹配对、正常 HTTPS A1/A2、Outbox/UI 与 Mac/worker 事实核对 | C01–C06；A1 保留，有效 A2 才清对应批次；A2 不冒称分析完成。设备不可用为 NOT_RUN；前台/重开等恢复用户要求后置 | 核心必测，不能以独立 CLI 替代 |
| M11 回收/费用（R20/R21） | 平台资源状态、卷删除请求、密钥读回 missing、进程/目录读回与本轮增量用量 | 仅本轮 allowlist 范围，原 RW2 不变；剩余保留和费用延迟单列 | 运维与清理，正常结束仍执行 |

M08/M09 当前为“用户要求后置”，下述方法仅保留为后续专项，不在本轮执行。测试控制工具不得作为公网 API 或混入常规 runtime。离线夹具写入须先停业务监听/取得唯一写入权，验证本轮身份与合成标识，再修改允许的测试记录；不能在线并发写库、改全局系统时间、改生产 TTL 常量。平台无法提供安全维护路径时保留该项待验收，不改用公开调试路由。6 小时验收无法证明自然经历 72 小时/30 天；短时注入、真实运行和本地已有证据分栏。

验收报告分别给出：①核心业务功能（本地与实体 iPhone 远端分开）；②必要安全门禁及构建/平台限制；③用户要求后置的异常与恢复（历史保留、未跑不通过）；④运维与清理。可见日志、镜像配置与可取得文件层未检出哨兵，不能证明平台构建系统未取得 sealed 值、未保留历史变量或底层副本。拿不到远端镜像层时只能记录相同源码本地镜像检查，不能冒充远端层检查。

## 6. 费用估算与停止阈值

按 2026-11-10 [官方容器计费](https://docs.railway.com/pricing/plans#resource-usage-pricing)：CPU $0.000463/vCPU/分钟，内存 $0.000231/GB/分钟，卷 $0.000003472222/GB/分钟，服务出站 $0.05/GB；服务构建免费。这里估算普通服务，不创建 Railway Agent、sandbox 或 VM，不产生模型账单。

| 情景 | 假设 | 本轮资源费用 |
| --- | --- | --- |
| 小规模预期 | relay 6 小时＋probe 1 小时，平均 0.01–0.05 vCPU / 0.128–0.25 GB；按整个 0.5 GB 卷保守计费，出站 0.1–1 GB | 计算约 $0.02–$0.085；预算估计取 **$0.03–$0.10**，不是实测 |
| 配置满额估算 | relay 0.5 vCPU / 0.5 GB × 360 分钟；probe 0.25 vCPU / 0.25 GB × 60 分钟；卷 0.5 GB × 360 分钟；出站 1 GB | $0.12492＋$0.01041＋$0.000625＋$0.05＝**约 $0.19** |
| 操作预算 | 含失败重试、部署切换、计费延迟与清理余量 | **本轮最多 $1**；接近 $0.80 提前停止新增测试并回收，不升级订阅 |

实际按用量扣 Trial 余额；$0.19 只在上述时长/限额/流量假设下成立，不是账单硬上限。入站上传不等同出站；relay 向 Mac 发送密文、回执、下载日志等计入服务出站。容量压测采用受限合成集，累计出站最多 1 GB，不能无限重试刷流量。

每个阶段及运行中最多间隔 30 分钟记录新项目增量用量、资源状态与流量。窗口到期、预算接近 $0.80、异常流量/重启、数据保护失败即停止新增测试；达到 $1 不继续执行收费任务，进入回收。无法及时读到账单时按运行时长与配置上限计算保守用量，不把空读数视为免费。旧 RW2 同期用量独立列示，保留至少 $0.50 余额余量。

不设置可能停掉原 RW2 的 workspace 全局 hard limit；本方案的 $1 是操作预算。若现有 hard limit 会使两项目合计触线，停止执行并报告，不擅改限制。[费用控制作用域](https://docs.railway.com/pricing/cost-control#hard-limit)

## 7. 清理范围与待确认清单

默认本轮结束即回收，不保留新增常驻收费环境。先导出脱敏结果、记录用量，再移除本轮 HTTPS 域名/探针和部署、删除本轮服务/卷/独立项目；执行动作必须匹配实际 ID allowlist。新建的 HMAC 与登记材料失效；如果为管理/SSH 新增临时凭据，只撤销本轮新增项，不影响既有 workspace 授权。SSH 优先使用已授权路径；需要新 workspace key 时在具体执行前确认权限范围。

Mac 仅清理新合成仓库、Outbox、一次性 Keychain scope、进程和临时配置，删除后读回 missing/目录状态；保留脱敏日志、构建产物及清理失败时的公开恢复 journal。iPhone 核心验收结束后，仅清理此次隔离 App 的合成归属，不卸载原 App、不清 Apple 健康、不删除签名证书/profile。

Railway 卷删除有最长 48 小时恢复窗口；报告删除请求时间及可观察状态，不承诺立即物理擦除，未观察的平台内部日志/缓存/历史变量保留标未知。[卷删除语义](https://docs.railway.com/volumes/reference#deletion-and-restoration)

2026-11-10 历史窗口已确认的是：完成 P0 后允许新项目 **1 relay＋1 卷＋临时 probe**，最多 6 小时、$1 用量预算、结束回收；保留 Trial 私有固定审核源码构建例外、Edge Rules 暂缓、两项设备条件后置。确认不包含升级订阅、真实数据、模型调用、旧 RW2 变更或长期运行。该窗口已经结束，不作为重新创建资源或部署的许可。当前先准备核心流程，恢复远端须用户确认；若保护条件、预算或权限变化，先报告差异。

## 8. 执行包与复跑入口

每次运行的实际范围见[本地证据](../evidence/rm5_execution_kit.md)。以下工具不调用 Railway 管理 API。Python 环境按现有 [Mac 原生说明](relay_mac_processor.md)安装，真实链路不得回退到文件密钥或明文 DB。

当前执行入口见[核心计划](relay_core_acceptance.md#5-可执行的本地入口与报告口径)，使用 `--self-test --core-only`；远端预检去掉 `--self-test`、改为已核对的 HTTPS origin，但必须保持 `--core-only`。正常命令仅 `boundaries → queue → run → snapshot → cleanup`；run 在有效 A2 和手机释放后才启动 worker，分别保存计数。该 CLI 不代表真机，M10 另按实际 App 的配对/登记、合成同步、真实回执与 UI 读回执行。

原不带 `--core-only` 的 self-test 仍包含恢复验证，当前不执行；`recover`、`lease/lease-recover`、`renew`、`store`、跨重启 `replay-start/replay-finish` 等恢复编排均为“用户要求后置”。核心模式拒绝这些命令，避免误跑。既有初始化/镜像/边界及恢复报告保留，不因重排再次全量运行。所有手机轮询使用真实时间，不快进参与 HMAC 签名的时钟。

会话目录权限 0700，relay/probe 配置权限 0600。`relay-config.json` 只含 HMAC、公钥和随机归属；旧 `probe-config.json` 及 `boundaries` 为单凭据 smoke。完整 G03 使用下节独立计划。Mac DB/解密/回执 key 留在原生 Keychain，手机协议探针私钥留在进程内存。该客户端不代表实体 iPhone 文件/Keychain 保护。正常退出发送 `cleanup`，删除后读回 Keychain missing；失败保留公开 `cleanup.json`，不可把未执行主链路的会话记为 PASS。

平台初始化使用已审核 runtime 镜像、`python /opt/rm5/init_volume.py` 和临时 `RAILWAY_RUN_UID=0`。`RM5_INIT_EXPECTED_PROJECT_ID/ENVIRONMENT_ID/SERVICE_ID/VOLUME_ID` 必须来自新资源 ID allowlist；另传 `RM5_INIT_EXPECTED_WAREHOUSE_ID/QUEUE_VOLUME_ID` 匹配合成队列配置。项目/环境/服务名严格匹配本计划，不能使用原 RW2 ID。无监听、无 healthcheck、restart NEVER；成功后撤销临时 root UID/初始化命令和 allowlist 变量，恢复默认 runtime、正常 healthcheck 与重启策略。

临时 probe 使用 `deployment/railway/rm5-probe/Dockerfile`，默认从 sealed `RM5_PROBE_CONFIG` 读取私网 origin 与自己的 HMAC。无公网端口/卷，正常一次性退出。`python /app/rm5_execution_slots.py` 在该独立服务内以 loopback 跑生产 `RelayApp` 的真实 30 秒期限，受控阻塞 dispatch 后观察 4 个名额保留、第五个请求 429、healthz 200，任务结束后释放；它不改 relay 进程，也不证明真实业务写入曾耗时 30 秒或 Railway Edge 的超时行为。

### G03 三组归属取证

获准新窗口后，本地生成同一合成仓库的三组探针配对与独立 upload 凭据。以原归属为参照，第二组改变设备、保留代次，第三组保留设备、改变代次。每组用自己的设备签名 key 生成一个全新的合成密文控制信封，三组均与实际手机归属分开登记。Mac owner 保持停止。配置保存在 `0600` 文件中，私钥留在本机，探针只接收密文与所需的一次性 HMAC。

1. 在已核对的独立 probe 中使用 `mode=g03`、`private=true` 和本轮 `http://<relay>.railway.internal:8080`。`ownership` 的 `owner`、`other_device`、`other_epoch` 分别提供 `upload`、`envelope_id`、`envelope_sha256`、`seed`（合成密文 JSON 对象）。入口从 stdin 读取，probe 容器沿用 sealed 配置转 stdin。三组各自写入 `202`、读回 `200` 并核对 queued、ID 与散列。再以两组不同归属读取原信封，均须固定 `404`，最后再次核对原归属仍读到同一信封。
2. 私网结果为 `status=PASS`、`scope=g03`、`transport=private_http` 后才开放本轮 HTTPS。对已核对的本轮公开域名，通过本机 `PYTHONPATH=services/health-server python3 scripts/rm5_boundary_probe.py < "$RM5_G03_PUBLIC_PLAN"` 执行同样读取检查。公网计划从同一私有计划派生，删除三个 `seed`，改为 HTTPS origin、`private=false`。核对 `status=PASS`、`scope=g03`、`transport=public_https` 及三组 `control_envelopes` ID／散列完全一致。`transport` 只说明请求传输方式，实际公开域名、运行实例、配置与卷同一性另行回读。`scope=smoke` 或 `transport=loopback_http` 不替代任一侧远端结果。
3. 两侧完成后，按本轮独立探针清单使用现有 `relay_admin --synthetic revoke-credential <principal_id> <key_id>` 及 `revoke-device <device_id> <pairing_epoch>`，分别撤销三组凭据和三个配对并回读。清单二元组必须与实际手机配对不重叠。停止 probe 并移除其输入。此时 relay 继续使用已撤销的预检绑定及有效的 consumer 配置，以满足非空配对和角色检查。预检信封由已撤销配对的领取过滤排除，单独记录并随本轮卷回收；手机业务和逐条审计只统计手机批次。
4. 手机生成公开 enrollment 后，以实际手机配对、一次性 upload 凭据和 consumer 配置替换 relay 的预检配置，沿用同一仓库和卷身份。回读新配置与实际手机登记一致，并确认三组预检配对和凭据仍已撤销，再放行手机激活。Mac owner 仍等手机 A1 后启动。无法确认隔离或配置一致时暂停在此步。

上述 sealed 使用仅覆盖本轮合成临时配置。工具不将密钥写入命令行或报告，平台构建环境是否曾取得 sealed 值仍无法由这些结果证明。

[离线夹具](../../scripts/rm5_offline_fixture.py)不进入 relay/probe 镜像、不开放 API。需先把新 relay 暂停为有时限、无监听的维护容器，再通过已授权管理通道传入审核脚本及公开 ID/信封 hash allowlist；必须取得 `.runtime.lock` 独占锁，否则拒绝。`expire` 只调整一条 queued 信封的到期时间；`age-receipt` 只调整一条 committed 记录的保留时间。恢复同 SHA runtime 后用 `renew` 验证 410/404 后同 batch 重加密；先 `store` 可保留手机 Outbox 以验回执遗失后的 Mac 幂等。注入时间与真实 72 小时/30 天经过分别记录。

执行前进一步核实：`me.isVerified=true`，结合 Trial 状态及[官方分类](https://docs.railway.com/pricing/free-trial#full-vs-limited-trial)，符合 Full Trial 条件；公网/私网能力仍由实际验收确认。[官方环境 schema](https://backboard.railway.com/schema/environment.schema.json)支持 `services.<id>.variables.<name>.isSealed`，可用公开 `environmentStageChanges` 写入 sealed 配置，再单独提交；只读回密封状态，不打印值。原生预检恢复结果见[新证据](../evidence/rm5_native_preflight.md)。

实际执行补充：源码构建要求 Railway GitHub App 已取得目标私有仓库访问权，Railway 账号显示 GitHub 已连接不足以证明此权限。2026-11-10 的安装页要求 metadata 读取，以及 actions、administration、checks、code、commit statuses、deployments、pull requests、workflows 的读写权限，另有账号邮箱读取；不能称为只读源码授权。仅选 `shuanzi/OpenHealthAgent`，新增安装须在实际权限确认后进行；本轮新增授权纳入清理，不能扩到所有仓库。权限未定时不触发构建，也不自动换成源码包上传。

`EnvironmentPatch.patch(decryptVariables:false)` 的回读未包含 `isSealed` 字段，不能仅凭暂存成功判定密封已生效。用公开 canary 值、`skipDeploys=true` 提交后，核对服务变量名称仍存在、普通 `variables` 查询不返回该变量；本轮此行为已观察到，且服务无 deployment。仍不能由此证明平台 builds 不会取得 sealed 值。真正 HMAC 仅在原生会话就绪且准备构建时设置；会话失效后移除旧配置，再生成新合成 scope。

以下离线维护/过期注入路径属于用户要求后置的专项，当前不执行。后续优先通过已有管理 API 下发审核脚本和公开 ID allowlist，以一次性、无监听、restart NEVER、非 root 的维护部署执行离线夹具；部署前停止原 runtime，独占锁仍必须成功。该路径不需要新增 SSH 凭据。若改用 SSH，按第 7 节在具体执行前确认临时 key 的 workspace 权限范围。

为在初始化前生成固定 origin 的手机公钥绑定，可先给空服务预留本轮 HTTPS 域名；此时没有任何监听进程或可接收请求的后端。初始化仍无监听，只有恢复已审核的非 root runtime 后才接流量。初始化完成前不得上传合成批次，公网与私网都必须通过鉴权验收后再跑主链路。
