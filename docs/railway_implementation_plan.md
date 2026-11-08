# Railway 实现方案与验收矩阵

> 当前后续目标已改为 [Railway 密文中转＋Mac 本地处理](/docs/decisions/0005-railway-ciphertext-relay-mac.md)，见[新架构](/docs/relay_mac_architecture.md)、[中转协议](/contracts/post_p6_ciphertext_relay.md)与 [RM 工作包](/mvp_task_package/post_p6/relay_mac/README.md)。以下保留原全云方案的技术依据和验收定义；与新拓扑、密钥位置及实施顺序冲突处不再作为后续执行指令。旧安全边界按新决定中明确保留的部分继续生效。

本方案把[技术设计](railway_technical_design.md)拆成可执行的代码修改、实施步骤和验收项。恢复实施后依次推进 **RW0 平台与合同 → RW1 本地打包与验证 → RW2 Railway 合成验收**；RW2 完成后停下汇报，后续包另行确认。

首轮目标保持 health-server 单体双入口＋独立 worker，共两个服务和一个 Volume，只用合成数据、模型调用为 0。业务 API、DB schema、聚合算法和报告合同继续使用原基线，不同时实现通用接入、生产加密、真实设备同步或 Beta 发布。

> 本文保留 PR #11 确认时的设计及实施顺序。当前工作包状态和已取得的证据见 [STATUS](STATUS.md)。D3 暂缓。

## 1. 阶段交付与依赖

| 阶段 | 交付结果 | 退出条件 |
| --- | --- | --- |
| RW0 | 平台差异表、合成部署合同、依赖与配置基线 | RW1 所需合同和输入明确；原安全门槛的实现办法明确 |
| RW1 | 两个可追溯镜像、双入口运行协调器、测试驱动和本地证据 | 适用的单元、本地容器和构建检查通过；远端项保持 NOT_RUN |
| RW2 | 独立 synthetic 环境、真实 HTTPS 链路、配置回读和恢复证据 | 所有适用远端项通过，交付成本与停止方式后汇报 |

包级条件以 [RW 工作包](../mvp_task_package/post_p6/railway/README.md)为准。本文维护修改与测试映射，具体端口、超时、请求限制和资源初始值由技术设计统一维护。

## 2. 代码组织与修改范围

### 2.1 建议目录

下面是 RW0–RW2 的建议布局。RW1 的两个 Dockerfile 从同一仓库构建，双监听直接由 Python 协调器启动。非敏感参数示例放在 [Compose 配置](../deployment/railway/compose.synthetic.yaml)，本地复现步骤见 [RW1 验收记录](deployment/railway_core_validation.md)。RW2 的远端驱动与发布清单按对应工作包交付。

```text
deployment/railway/                   # 规划新增
  README.md
  health-server/
    Dockerfile
    entrypoint.sh
    railway.json
    requirements-runtime.lock
  health-worker/
    Dockerfile
    railway.json
  compose.synthetic.yaml
  synthetic.env.example              # 仅非敏感值与秘密字段名
  release-manifest.example.json      # 无账号/资源 ID/secret
services/health-server/health_server/railway_runtime.py  # 协调双监听/生命周期
services/health-server/health_server/cloud_apps.py       # 两应用工厂/路由注册
services/health-server/health_server/public_admission.py # 有界读取/准入
contracts/post_p6_railway_synthetic.md
mvp_task_package/contracts/post_p6_railway_synthetic.md
scripts/railway_core_check.py
scripts/railway_synthetic_check.py
scripts/test_railway_acceptance.py
docs/deployment/railway_baseline.md
docs/deployment/railway_synthetic_acceptance.md
```

构建上下文使用仓库根目录，保留 Python 服务与 contracts 的相对位置。`railway.json` 只保存平台支持的非敏感字段，不写 cloud key、资源 ID 或真实域名。复用 MC1 产物前，RW0 先核对文件归属、版本和测试证据，保留其他 worktree 的未提交改动。

### 2.2 模块职责

| 模块 | 首轮修改 | 必须保持的行为 |
| --- | --- | --- |
| `config.py` | 增加显式 railway-synthetic profile、路径和端口校验 | 本地默认不变，生产明文存储仍拒绝 |
| `app.py` / `cloud_apps.py` | 复用业务 handler，分别注册公共/内部路由和共享就绪检查 | 原业务响应与本地诊断兼容；云端不开放 admin/docs |
| `railway_runtime.py` | 单进程协调双监听，初始化一次，失败联动退出及统一关闭 | 共享 ReplayGuard，不使用多 worker，不重复迁移 |
| `public_admission.py` 与 HTTP 服务器 | 原始路径检查、有界 body 读取、速率/并发/超时控制 | 保留 HMAC 原始字节；无无限缓冲或排队，日志脱敏 |
| 同步业务执行通道 | 以有界线程执行 DB/重建，保留内部执行容量 | 原连接与事务归属、202/幂等语义、原子 ReplayGuard；不改成无持久化后台写入 |
| `database.py` | 仅按启动和就绪检查的实际需要调整 | schema v2、原迁移和 SQLCipher fail closed |
| `client.mjs` | 精确私网 origin、DNS 重连、拒绝跳转及固定错误类别 | 原本地主机白名单和 token 验证 |
| worker bin/events | SIGTERM、有界重试和日志去标识 | 轮询不重入、事件幂等、ack 前置条件 |
| `deployment/railway` | 两个镜像、逐服务配置、端口映射与挂载检查 | 非 root 应用；镜像不含密钥或健康数据 |
| scripts / Makefile | 分开执行本地与远端检查，汇总证据 | 不把 mock 或文件存在检查计为真实部署 |
| 部署合同及镜像 | 记录 post-P6 例外、入口和控制边界 | 保持镜像一致，不改写原 MVP 合同 |

Swift/HealthKit、数据映射、聚合算法、报告模板和 native plugin 默认不改。如果部署验证暴露这些模块中与首轮直接相关的缺陷，只修该缺陷并补聚焦测试，不扩大到产品重构。

## 3. 实施步骤

### 3.1 RW0：明确合同和平台条件

1. **确定基线和复用范围。** 核对当前源码、已有回归和其他 worktree 的产物，固定待实施版本。历史账号快照和旧报告不能替代实施当日事实。
2. **形成独立部署合同。** 记录两个服务、双入口路由、独占卷、共享初始化、凭据和日志边界，同时维护合同镜像。
3. **核对平台与构建输入。** 刷新套餐、费用作用域、区域、DNS、Volume/UID 权限和镜像来源，锁定 Python 运行依赖及基础镜像版本。按 [RW0](../mvp_task_package/post_p6/railway/RW0_platform_and_contract.md) 记录 Edge Rules 的权益、配额及留待 RW2 回读的项目。
4. **确定控制的实现层并验证基线。** 区分 Edge、HTTP 解析层、ASGI 准入与业务执行的职责。明确有界 header 缓冲及 15 秒期限的实现，运行适用基线检查并记录结果。

8080 的请求头总期限由 HTTP 解析层执行。RW2 的公网段按[合成运行合同](../contracts/post_p6_railway_synthetic.md#http-和鉴权)取证。首轮模型调用为零，验收时单独核对运行拓扑与调用路径。

RW0 完成时，合同、配置、基础镜像和测试输入应足以支撑 RW1。普通版本锁定和原范围内的测试参数由实施人员决定；预算作用域扩大、长期 root 运行或安全合同变化，才需要用户裁决具体差异。缺少 iOS 工具链的检查单列，不能记作通过。

### 3.2 RW1：在本地验证两个服务

1. **建立失败用例，再补运行入口。** 先覆盖缺凭据/挂载、跨入口请求、伪造头、签名变形和日志泄漏，再实现共享初始化与双监听协调器。注入端口相同/占用、DB 失败和单监听退出，验证整体退出与单次初始化。
2. **落实公共入口和同步执行限制。** 在完整读取或 JSON 解析前限制请求，保持原始签名材料。同步业务使用有界通道，超时任务实际结束前仍占用名额，同时验证内部探针和 worker 的执行容量。
3. **适配并打包 worker。** 增加精确私网 origin、DNS 重连、redirect 拒绝、固定错误日志、SIGTERM 和有界重试，保留本地默认与原业务接口。镜像中不引入模型 host/SDK。
4. **运行真实两容器链路。** 合成客户端直接请求公共入口，worker 经内部 API 完成 context/report/ack。验证持久化、两个入口关闭、并发和压力恢复，执行适用 T01–T26 与相关原有回归。

本地 Compose 仅将公共端口发布到本机 loopback，内部端口留在测试网络。内部调用由受控测试容器执行，worker 不挂卷、不发布端口；不能为了测试临时公开 8787 或增加常驻代理。本包不创建 Railway 资源，远端测试保持 `NOT_RUN`。

工作包通过以下入口复现，实际执行记录见 [STATUS](STATUS.md)。

| 命令 | 职责 | 资源边界 |
| --- | --- | --- |
| `make railway-core-check` | 构建本地隔离容器，执行真实 HTTP、worker 和 DB 验证 | 只管理本次创建且标记明确的测试资源 |
| `make railway-synthetic-check` | 按所选路径验证 synthetic 公共监听的探针、HMAC 及重放；[前提与记录](deployment/railway_synthetic_acceptance.md) | 不隐式创建、删除或部署资源；故障演练单独指定模式和范围 |

远端凭据从受控环境读取，不放在命令行参数中。测试失败输出需要经过泄漏标记检查，不回显敏感响应。

### 3.3 RW2：部署并验证 Railway 合成环境

1. **准备独立环境与发布输入。** 刷新账号和预算作用域，确认其他服务的影响，准备 synthetic 项目、Volume、合成凭据和固定 commit/镜像。凭据在应用首次启动前就绪，不复制个人 DB/Inbox。
2. **启动双入口服务和 worker。** 按设计配置端口与公共 `/healthz` 探针，确认初始化和双监听都完成。启动 worker 后验证私网 DNS、token 与脱敏轮询结果。
3. **连接公共域名并核对边界。** 域名只映射 8080，回读全部附加域名、TCP proxy 和生效规则数，确认 8787 和 worker 无公开映射。分别从公网域名和同环境私网直连 8080 执行签名与拒绝用例。
4. **验证业务、恢复与回滚。** 用受控私网或平台命令核对 report/audit，执行故障矩阵并记录失联、恢复、积压和批次数量。演练 schema 兼容回滚；重建旧镜像时记录来源差异，不冒充原 digest。
5. **交付结果并停下汇报。** 汇总配置回读、业务证据、资源用量、持续成本和停止方式，环境保留供用户复核。RW2 通过不自动授权 RW3–RW6。

不临时公开 OpenClaw、admin 或故障注入接口。对于“report 成功但 ack 丢失”，可以停止正常 worker，在受控私网命令中领取事件、读取 context 并提交 report，故意不发送 ack；随后恢复 worker，等待租约到期，验证稳定 request ID 的恢复结果。这一演练仅操作明确的 synthetic 事件，不依赖人工抢在两个请求之间终止进程。

连接服务源、提交 staged changes、修改引发重部署的配置都属于实施动作，不在当前文档整理中执行。

## 4. 验收矩阵

下表是**预期结果**，不是本轮测试报告。“本地”指真实隔离容器，“远端”指指定 Railway synthetic 环境；单元/mock 测试可辅助定位，但不能替代远端证据。保留原 T01–T22 编号，T23–T26 检查双监听和共享资源。

### 4.1 启动、入口与请求安全（T01–T09）

| ID | 场景 | 通过条件 | 验证层级 |
| --- | --- | --- | --- |
| T01 | 缺少 secret/profile、production 明文 | 启动/请求拒绝，无示例凭据 fallback | 单元＋本地 |
| T02 | 缺 Volume、不可写、路径逃逸 | 不 ready，不在临时层创建健康库 | 本地＋远端 |
| T03 | 双端口、私有 DNS、监听 | 公共 8080 可用；worker 只连内部 8787，重部署后重新解析；不依赖 loopback | 本地＋远端 |
| T04 | 两入口路由与权限交叉访问 | 按技术设计的路由矩阵检查，包含正确 token 和伪造头的越界请求；补充要求见下文 | 单元路由清单＋本地＋远端 |
| T05 | 原始路径、query 与 body 的签名保真 | 新签名的合成 ingest 返回 202，带原始 query 的 sync-status 返回 200，无跳转。变形路径不能绕过路由，篡改已签 query 或 body 后验签失败 | 单元＋本地＋远端 |
| T06 | 缺签、错设备、错 secret、过期签名、同进程重放 | 两个 mobile 接口均返回 401，拒绝的请求无新增事实写入 | 本地＋远端 |
| T07 | health-server 重启后的同 batch 重试 | 不重复写事实；不将进程内 ReplayGuard 宣称为持久化防重放 | 本地＋远端 |
| T08 | 同 batch 改 payload | 409，原结果不被覆盖 | 本地＋远端 |
| T09 | >1 MiB、缺/假长度、chunked、burst、慢 body | 有界读取后 413/429/408 或解析层拒绝；无无限缓冲/排队，拒绝请求无事实写入 | 单元＋本地＋远端；客户端形态受 Edge 限制时另附直连证据 |

T04 按[技术设计的路由矩阵](railway_technical_design.md#31-路由和鉴权)逐项检查：公共入口仅三个获准接口，正确 token 也不能访问内部 API；伪造 Host 或转发头不改变入口。内部拒绝 mobile，两侧拒绝 admin/docs/raw，内部业务 API 的错误 token 返回 401。

RW1 从受控容器直连两个监听口完成 T04，并在 8080 执行 T05、T06。RW2 分别经公网 HTTPS 和同环境私有 DNS 直连 8080 重跑公共入口用例，各自记录结果。两条路径的正例各用新签名，重放用例才原样重发，以免第二条路径因复用签名返回 401。

### 4.2 业务一致性与故障恢复（T10–T17）

| ID | 场景 | 通过条件 | 验证层级 |
| --- | --- | --- | --- |
| T10 | 正常 ingest → summary → report → ack/audit | 实际 DB/派生结果存在，且 event 最终 consumed | 本地＋远端 |
| T11 | partial authorization、删除 fixture | 聚合/质量更新；不得按数据缺失推断真实授权 | 本地＋远端 |
| T12 | worker 停止后重新启动 | backlog 保留并收敛，事件不静默丢失 | 本地＋远端 |
| T13 | report 已提交而 ack 失败/进程终止 | stable request ID 恢复，无重复 insight | 单元＋本地；远端需受控故障证据 |
| T14 | 文件物化失败/数据库写入失败 | 不伪造报告成功或 ack；按既有恢复语义处理 | 单元＋本地 |
| T15 | 远端重启/重部署/兼容回滚 | 同卷持久化与业务一致，无 schema 降级 | 远端 |
| T16 | 错 worker token/非允许 origin/redirect | 发请求前或 health-server 鉴权时拒绝，秘密不随跳转泄漏 | 单元＋本地；远端 token 验证 |
| T17 | SIGTERM/强制中断 | 不再领取新事件；未完成事件可恢复 | 本地＋远端 |

### 4.3 运行配置与可追溯性（T18–T22）

| ID | 场景 | 通过条件 | 验证层级 |
| --- | --- | --- | --- |
| T18 | 合成 payload、标识和 secret 泄漏标记 | 应用日志、可访问平台日志、镜像/config 输出无泄漏 | 本地＋远端 |
| T19 | 禁止模型调用 | 拓扑无模型进程/Provider 配置，调用路径和拦截测试无模型请求 | 本地＋远端配置/运行证据 |
| T20 | DB 不可查询、初始化未完成、监听未就绪 | 公共 healthz 和内部 readyz 都不成功，恢复后仅返回最小状态。远端分别验证实际部署探针访问 8080、公网匿名 GET /healthz 就绪时返回 200；未就绪时不能由缓存代答成功 | 本地＋远端 |
| T21 | 相同依赖/源码重新构建 | 版本输入可追溯；无浮动依赖和 secret 进入镜像 | 构建 |
| T22 | 预算、全部域名/TCP proxy、端口、Edge Rules、trace/CDN/备份 | 所有公网映射仅指向 health-server 8080，8787/worker 无公网映射。回读目标环境和服务的有效配置，首轮须证实 0 条启用规则。外部拒绝测试与配置一致，预算作用域清楚 | 远端 |

### 4.4 双入口生命周期与资源隔离边界（T23–T26）

| ID | 场景 | 通过条件 | 验证层级 |
| --- | --- | --- | --- |
| T23 | 两端口相同/占用、任一监听异常退出 | 启动拒绝或全进程非零退出，另一口关闭；无半运行部署；重启恢复 | 单元＋本地；远端受控重启/恢复 |
| T24 | 双应用初始化、并发重复签名 | 每次启动仅一次迁移/共享状态初始化；并发重放不放行；DB 连接/事务不跨线程共享；并发 ingest/context 后事实与派生文件可一致收敛 | 单元＋本地 |
| T25 | 慢 header、并发超限及同步业务持续占用 | 解析层限制与共享资源上限均有行为证据；具体观察要求见下文 | 本地直连＋远端 Edge 和受控压力 |
| T26 | health-server 双入口 SIGTERM、在途写入与响应超时 | 两口停止准入、统一关闭一次；不因客户端超时伪造回滚；重启后 batch/report/ack 幂等收敛 | 本地＋远端 |

T25 在私网直连 8080 验证 16 KiB 缓冲上限、15 秒请求头总期限。在公网域名上用匿名就绪请求作对照，记录慢头补全前后的耗时及结果；仅 RW2 合成环境允许补全时间超过 15 秒。服务端的内存、在途请求和队列上限分别取证。业务响应超时后仍执行的任务必须保留名额直至结束；约定负载下内部探针应可用，worker 应能恢复。缺少相应证据的子项逐项列出。

RW1 覆盖适用的单元、本地与构建项，RW2 覆盖表中的远端部分；每项分别记录层级和证据，不能用本地 `PASS` 覆盖远端 `NOT_RUN`。T04/T09/T22/T23/T25 的边界未满足时，不得把公网部署验收记为通过；header 控制若需改变合同，先解决具体差异。

合成数据仍使用协议规定的 `source=healthkit`，不为 synthetic 标签改变枚举。合成身份通过隔离环境、凭据、fixture 来源和验收标签证明，不能按健康数值判别真假数据。

### 4.5 启用 Edge Rules 后的附加验收

首轮执行上表的 T04–T06、T20、T22 等必测项。只有后续确认启用具体规则，RW2 才在同一合成环境追加下表的测试。首轮报告将这些附加项标注为“未启用，不适用”，不计作运行通过。

| 现有编号 | 启用规则后需要取得的证据 |
| --- | --- |
| T04、T22 · 规则生效 | 回读服务的全部公网域名、启用状态、匹配条件、优先级和动作。待规则传播后，对每个域名发送预期命中和未命中的合成请求。用响应与源站脱敏计数对照，证实命中的禁止路径在边缘返回约定的 404，未命中的对照请求抵达应用。单凭 404 无法定位拦截层。 |
| T20 · 部署探针 | 分别保留实际部署探针和公网匿名 `GET /healthz` 的证据。确认就绪时均成功，受控就绪失败时无旧 200，排除 Host 过滤、挑战、重定向与缓存的干扰。 |
| T05、T06 · 移动请求 | 对每个绑定域名重跑签名 ingest 和 sync-status，核对 202、200 和服务端结果，排除挑战页、跳转或缓存代答。从同环境直连 8080 重跑正反用例，确认缺签、篡改、过期、同进程重放均由应用拒绝。 |
| T04–T06、T20、T22 · 撤销规则 | 在受控演练中停用新增规则，回读配置，重跑探针、签名请求及拒绝用例。确认 8080 自行拒绝内部路由，持正确 worker token 仍返回 404，8787 与 worker 仍无公网映射。 |

## 5. 回归检查与证据交付

### 5.1 已有回归入口

```sh
make contract-mirrors
python3 -m pytest services/health-server/tests
npm --prefix packages/openclaw-health test
npm --prefix packages/openclaw-health run check
python3 scripts/p4_acceptance.py
python3 scripts/p6_e2e.py
make p6-check
```

修改 native plugin 加载行为时，运行对应 runtime check。完整 `make test` 涉及 iOS 工具链，缺少设备/runtime 的检查单列，不冒充通过；合成容器验收本身不以真机可用为前置。

失败时定位到入口、鉴权、网络、存储、聚合、worker 或平台配置，再修复并运行受影响回归。不能为了通过测试取消主机白名单、关闭签名、公开管理 API、放行生产明文或伪造 ack；没有新变化或未解决问题时，不重复全量测试。

### 5.2 证据格式与完成判定

报告只保留脱敏字段，将发布来源、配置与测试结果关联起来：

```text
source_commit / image_digest / config_hash / schema_version
logical_environment = railway-synthetic
server_topology = single_process_dual_listener
public_target_port / internal_port / registered_routes_hash
initialization_count / listener_failure_result / admission_peak / observation_window
test_id / result = PASS | FAIL | NOT_RUN
started_at / finished_at / relevant_counts
failure_category / limitation / next_action
execution_kind = deterministic_template
model_request_count = 0
evidence_method / observation_limit
```

模型计数必须关联 `evidence_method`，观测缺失时不能硬填 0。账号/资源 ID、真实私有端点、device ID、payload 和 secret 不进入 Git；操作所需标识通过受控本地或平台记录管理。

每个工作包报告完成内容、变更文件、测试命令与结果、未完成项、验收结论及是否触碰禁止范围。设计完成、代码测试、部署就绪和业务验收分别记录，具体状态以 STATUS 和证据报告为准。

## 6. 实施前需要核实或裁决的事项

| 事项 | 阶段 | 处理方式 |
| --- | --- | --- |
| 镜像/依赖版本及 amd64 兼容 | RW0/RW1 | 工程核实并锁定，不重复请求形式批准 |
| Volume UID/权限、DNS、双监听和域名映射 | RW0/RW2 | 常规配置由实施人员决定；实质合同变化再裁决 |
| 请求头期限与单进程资源上限 | RW1/RW2 | 依 T25 分段验收请求头，单独验证同步任务超时后的名额占用 |
| 套餐、配额与预算作用域 | RW0/RW2 | 刷新事实，说明新增外部影响；原参数不重复确认 |
| 其他 worktree 的实现与测试 | RW0 | 只读核实后选择性复用，保留原改动 |
| 通用 API 与第二接入端 | RW3 | 后续独立确认，不阻塞首轮托管验证 |
| 真实数据 driver、密钥、删除与平台保留 | RW4 | 已确认[存储安全方案](railway_storage_security_proposal.md)，按 RW4-A 至 RW4-E 实施与合成验收；真实数据进入仍属 RW6 |
| 模型用途、Provider 与出口控制 | RW5 | 后续独立确认，首轮模型调用为 0 |

RW4 本轮的 [Trial 源码例外](decisions/0004-rw4-trial-source-build-exception.md)落实为：默认 runtime 构建、严格文件白名单、合成哨兵逐层扫描和受控新卷初始化；对应 make rw4-build-isolation-check、make rw4-init-check、make rw4-storage-tests 与 make rw4-local-check。远端固定审核 SHA、自动部署关闭、资源配置/预算/回收和验收分组见[执行准备](deployment/rw4_remote_readiness.md)。当前只做本地验证，正式无密钥构建目标不能由本例外替代。

工作包的执行结果及尚需确认的外部部署条件统一见 [STATUS](STATUS.md)。
