# Railway 全云技术设计

> 当前后续目标已改为 [Railway 密文中转＋Mac 本地处理](/docs/decisions/0005-railway-ciphertext-relay-mac.md)，见[新架构](/docs/relay_mac_architecture.md)、[中转协议](/contracts/post_p6_ciphertext_relay.md)与 [RM 工作包](/mvp_task_package/post_p6/relay_mac/README.md)。以下保留原全云方案的技术依据和验收定义；与新拓扑、密钥位置及实施顺序冲突处不再作为后续执行指令。旧安全边界按新决定中明确保留的部分继续生效。

本设计将 health-server 部署为一个 Python 进程，在同一服务中提供公共和内部两个入口；独立 Node worker 通过私网 API 生成确定性报告。两个入口共享业务代码与存储，但分别注册路由，公网域名只映射公共端口。

本文解释系统如何工作，以及实施时必须保留的边界。部署选择和预算见[部署方案](railway_deployment_plan.md)，代码修改与 T01–T26 见[实现方案](railway_implementation_plan.md)。文中已有实现与差距以 PR #11 的设计基线为准。后续实现入口见[架构地图](../ARCHITECTURE.md)，实测范围见[本地验证记录](deployment/railway_core_validation.md)。

设计范围按 [ADR 0001](decisions/0001-railway-post-p6-scope.md) 和 [ADR 0002](decisions/0002-railway-dual-entry-monolith.md)执行，当前状态统一维护在 [STATUS](STATUS.md)。原 confirmed 和 P0–P6 继续作为本地行为基线，RW0 用独立合同记录部署例外，不直接改写历史。

## 1. 系统组成与信任边界

首轮规模是单人合成测试：一个 health-server 进程、一个 worker、一个数据库实例和一个独占 Volume。不承诺多用户、多地域高可用、无停机发布或医疗级实时性。

```mermaid
flowchart LR
    C[合成测试客户端<br/>后续为 iPhone] -->|HTTPS / HMAC| E[Railway Edge]
    subgraph R[Railway：专用项目 / synthetic 环境]
        subgraph S[health-server：一个镜像 / 一个服务 / 单进程]
            P[公共应用 :8080<br/>healthz / mobile]
            I[内部应用 :8787<br/>readyz / worker API]
            B[共享业务与生命周期<br/>repository / 鉴权 / 就绪状态]
            P --> B
            I --> B
        end
        E -->|域名 target port 8080| P
        W[独立 health-worker<br/>Node / 单副本] -->|私有 DNS :8787 / token| I
        B --> V[(health-server 独占 /data Volume)]
    end
```

health-server 的两个入口分别对应独立的 ASGI 应用。它们在进程内调用同一套业务模块，不经过 localhost HTTP 代理，也不各自启动一套数据服务。worker 始终指独立的 `health-worker`，不与 Python 进程混跑。

| 边界 | 允许的访问 | 约束 |
| --- | --- | --- |
| 公网 → 公共入口 8080 | 最小就绪检查和两个移动端业务接口 | 不注册内部 API；正确 worker token 也不能扩大公共路由 |
| worker → 内部入口 8787 | 事件、聚合 context、报告、ack、审计和就绪检查 | 业务 API 验证 token；不注册 mobile、admin 或文件浏览 |
| 同一环境 → 两个监听口 | 平台私网连接 | 8080 不只接受公网来源，8787 也不是只有 worker 能连接；仍按入口规则鉴权 |
| 两个应用 → 共享业务 | 复用配置、鉴权状态和 repository | 数据库初始化一次，不跨线程共享 SQLite connection |
| health-server → Volume | 数据库、事件、审计和派生文件 | 独占 `/data`；worker 无挂载或直接 DB 权限 |
| 平台与运维人员 → 服务 | 部署、配置和受控诊断 | 平台及管理员属于高权限信任方，不能宣称其无法读取数据 |

公开域名必须显式映射到 8080，8787 不配置任何 public domain 或 TCP proxy。实施时核对全部域名与代理，不能依赖多端口自动探测。应用无法阻止管理员将内部口误映射公网，因此配置回读和外部负向测试都是验收的一部分。[Railway target ports](https://docs.railway.com/networking/domains/working-with-domains#target-ports)

TLS 在 Railway Edge 终止，服务间 HTTP 经平台 WireGuard 网络传输。这里没有独立于平台的端到端内容加密，私网也不证明互联网出站封锁。[Railway 私网说明](https://docs.railway.com/networking/private-networking)

合并入口后，公共请求和数据业务共享进程、CPU、内存与秘密。双端口提供路由暴露边界，不提供独立容器的隔离能力；共享资源风险通过入口限制和恢复测试控制，真实数据阶段由 RW4 重新评估。

## 2. 从数据接收到报告的业务流程

合成客户端通过公共入口提交签名批次。health-server 在事务内保存批次、健康事实和轻事件，提交后重建聚合与 Inbox 文件。独立 worker 从内部入口领取事件，拉取聚合 context，生成确定性 Today Brief，再提交报告并确认事件完成。

```mermaid
sequenceDiagram
    participant C as 合成客户端
    participant S as health-server 双入口
    participant D as SQLite
    participant W as worker
    C->>S: Edge → 公共 8080：有界读取 + HMAC batch
    S->>D: batch / facts / Outbox 事务提交
    S->>S: 重建聚合与 Inbox
    S-->>C: 202 accepted
    W->>S: 私网 8787 + token：events.list
    S->>D: 原子 claim，设置 60 秒租约
    S-->>W: 轻事件
    W->>S: context.get + audit
    W->>W: 确定性 Today Brief
    W->>S: report.write
    S->>D: insight + audit
    S-->>W: written / already_written
    W->>S: event.ack
    S->>D: consumed + audit
```

`202 accepted` 只表示批次已接收，不表示聚合或报告已经生成。验收必须继续核对数据库、报告、ack 和 audit 的最终状态。Agent 读取的是聚合上下文，不获得 raw samples 或数据库权限。

首轮保持现有业务合同，不引入 Redis/NATS/MQTT 或其他消息总线。报告仍使用确定性模板，不启动 OpenClaw host、Gateway、Ollama 或模型 SDK；是否需要通用接入和模型执行器，分别由 RW3、RW5 决定。

## 3. HTTP 接口与公共入口控制

公网域名的调用者先经过 Railway Edge。同一项目、同一环境的服务还有另一条路径，可通过私有 DNS 直连 health-server 的 `8080`，绕过公网边缘。两条路径最终都进入同一个公共应用。[Railway 私有网络](https://docs.railway.com/networking/private-networking)

| 控制 | 在哪里生效 | 负责什么 |
| --- | --- | --- |
| Railway 项目管理令牌（Project Token） | CI 或运维工具调用 Railway 管理 API | 授权指定项目环境的部署或自动化操作。令牌只交给部署侧，手机、探针和业务接口均无需持有。[Railway Public API](https://docs.railway.com/integrations/api) |
| Railway Edge Rules | 所选环境中该服务绑定的全部公网域名 | 首轮启用 0 条自定义规则，Edge 终止 HTTPS 并转发到 8080。以后可按来源 IPv4/CIDR、Host、规范化路径或请求头过滤。路径匹配不含 query，头字段匹配只能比较其值。[规则匹配说明](https://docs.railway.com/networking/edge-rules#match-requests) |
| 设备 HMAC | `8080` 公共应用的两个 mobile 接口 | 公网转发与私网直连都按设备密钥校验请求方法、原始路径和 query、时间戳及 body 摘要，并检查同进程重放。伪造转发头或仅提供签名头不能通过验签。 |

后续若启用规则，匹配已知禁止的路径时应沿用下表的固定 404。探针和 mobile 请求都要能到达应用，规则须避免浏览器挑战、重定向和缓存代答。移动设备会切换网络，不能依赖固定来源 IP 识别设备。

### 3.1 路由和鉴权

首轮复用 [OpenAPI MVP](../contracts/openapi_mvp.yaml)，不改业务 schema。两个应用分别注册下表中的接口，新增就绪检查、部署 profile 和入口限制由 RW0 的独立运行合同记录。

| 方法/路径 | 公共 8080 | 内部 8787 | 调用方与鉴权 |
| --- | --- | --- | --- |
| `GET /healthz` | 200 / 503，最小就绪结果 | 不注册 | 平台/客户端，无凭据 |
| `POST /api/v1/mobile/ingest-batch` | 202、400、401、409；入口可 408/413/429/503 | 不注册 | 合成设备 HMAC，body device_id 一致 |
| `GET /api/v1/mobile/sync-status?device_id=…` | 200、401；参数错误按既有合同 | 不注册 | 合成设备 HMAC，原始 query 纳入签名 |
| `GET /readyz` | 不注册 | 200 / 503，最小就绪结果 | 受控私网探针，无凭据 |
| `GET /api/v1/openclaw/context` | 不注册 | 200、400、401 | worker token；days 1–90、scope=summary |
| `GET /api/v1/openclaw/events` | 不注册 | 200、400、401 | worker token；固定 consumer |
| `POST /api/v1/openclaw/reports` | 不注册 | 201、400、401、409 | worker token；模板/provenance 验证 |
| `POST /api/v1/openclaw/events/{id}/ack` | 不注册 | 200、400、401、404 | worker token；匹配报告存在 |
| `POST /api/v1/openclaw/audit` | 不注册 | 202、400、401 | worker token；allowlisted 小型元数据 |
| admin/docs/redoc/openapi/文件目录/其他路径 | 不注册 | 不注册 | 固定 404，无鉴权提权路径 |

公共入口请求内部 API 时，即使 worker token 正确也返回 404；内部业务 API 缺少或使用错误 token 时返回 401。Host、`X-Forwarded-*`、Authorization 不得改变入口身份。内部应用不注册 mobile，从而避免另一条绕过公共限制的写入路径。

云端两个应用均关闭自动尾斜杠跳转、Swagger、ReDoc 和 OpenAPI 下载，首轮不开放 HEAD、OPTIONS、CORS 或 WebSocket。本地原诊断入口保持兼容，云端运维通过平台权限控制的命令读取脱敏状态。

首轮只有一个 worker 身份，token 对应现有单一能力集合，没有细粒度 scopes。RW3 接入其他系统时，需要独立、可撤销的只读凭据，不能直接分发 worker token。

### 3.2 HMAC、原始请求与重试

公共应用在读取 body 和进入业务前检查精确 method/raw-path，随后检查认证字段格式、有界读取请求体并验证完整签名。当前 ingest 使用 `request.body()` 完整读取后再认证，云适配不能原样暴露这一读取方式。

签名保留现有规则：

```text
canonical = UPPER(method) + "\n"
          + exact_path_and_query + "\n"
          + integer_timestamp + "\n"
          + hex(SHA256(body_bytes))
signature = hex(HMAC-SHA256(device_secret, canonical))
headers   = X-Device-Id, X-Timestamp, X-Signature
```

请求路径、query 的原始编码与顺序、body 原始字节都属于签名材料。入口不得改写、排序、解码后重新编码或重新序列化它们；编码斜杠、重复斜杠、点段、尾斜杠和大小写变化直接拒绝。GET 必须使用空 body，认证 header/secret 不放进 URL。当前代码从 Request URL 读取 target，实际路径编码兼容性仍需端到端验证。

未注册路径返回固定 404，已注册路径使用错误方法时返回 405，两者都不跳转、不透露内部路由。错误 HTTP framing 可以由解析层或 Edge 拒绝、断开连接，不要求一定由应用产生响应。客户端直接请求 HTTPS，不跟随跳转，也不根据事件或请求中的 URL 切换目标。

客户端重试保留 batch ID 与业务 payload，重新生成 timestamp/signature。timestamp 为秒级，同一秒内完全相同的签名仍会被视为重放。原 ingress 移除后，不再存在应用间 upstream 自动重试或 connect timeout。

ReplayGuard 仅保留当前进程内的记录，签名窗口为 300 秒；重启会清空记录，窗口内旧签名可能再次通过认证。数据库幂等阻止同一 batch 重复入库，但不等于持久化防重放，也不覆盖所有请求。首轮记录这一限制，RW4 在真实数据前补齐。

### 3.3 请求限制与共享资源

公共应用在 receive 层累计实际字节数，超限即拒绝，不能完整缓冲或 JSON 解析后才判断。`Content-Length` 仅用于提前拒绝，缺失长度、虚假长度、chunked 和中断上传都纳入测试。

以下为首轮工程默认值。RW1 可以依据实测在原合同范围内调整，并记录证据；其他文档引用本表，不维护另一套参数。

| 控制 | 初始值与执行位置 | 验收重点 |
| --- | --- | --- |
| 最大 body | 公共应用 receive 层 1 MiB | 超限 413；无完整超大缓冲；中断不写事实 |
| 移动端总请求速率 | 单进程入口令牌桶 5 req/s，burst 10 | 超限立即 429；不信任 X-Forwarded-For 分桶，不引入 Redis |
| 并发准入 | mobile 最多 4 个在途请求；满额立即 429，不排无限队列 | 计数覆盖 body 接收和业务实际执行；超时但仍执行的任务不提前释放名额 |
| body 接收期限 | 15 秒总期限，不随每个 chunk 重置 | 超时 408/断开；slow body 不占用无限时间 |
| 业务响应预算 | 30 秒 | 超时 503 固定类别；超时不证明 DB 未提交，仍须幂等重试 |
| 健康检查 | 独立于 mobile 令牌桶；最多 1 个并发检查，满额 503 | 不读取 payload；不能因 mobile 限流把平台探针直接判为 429 |
| 同步业务执行 | 有界线程执行通道；保留内部查询/就绪探针的执行容量 | 不在主事件循环直接运行同步 DB/重建；不将健康事实写入改成无持久化保证的后台任务 |
| header 与连接控制 | health-server 接受 8080 连接起计 15 秒，最多缓冲 16 KiB 请求头 | 直连验证超长和慢头被拒绝；公网侧单独记录普通请求与延迟补全请求头的结果 |

业务响应超时不证明事务没有提交。仍在执行的同步任务必须占用并发名额，直到实际完成；客户端依靠幂等重试恢复。DB 和重建通过有界线程执行通道运行，保留内部查询与就绪检查的容量，不能将健康事实写入改为无持久化保证的后台任务。

Railway 文档给出的合计 header 上限为 32 KB，请求与上传期限为分钟级。这些控制不等价于原 NGINX 的 15 秒 header timeout，也不提供本项目的 body 上限和请求速率限制。ASGI 中间件无法控制尚未完成的 header，Uvicorn keep-alive timeout 也不能替代该期限。[平台限制](https://docs.railway.com/networking/public-networking/specs-and-limits)

**仅 RW2 合成环境接受两段连接有不同期限。** 平台公布的是请求和连接限制，没有给出未完成请求头的独立秒数。公网记录慢头持续时间及补全后耗时，应用侧通过私网直连验证 15 秒硬期限。公网慢连接仍可能占用 Edge 资源；真实数据或生产发布前重新评估。[运行合同](../contracts/post_p6_railway_synthetic.md#http-和鉴权)

资源验收还需观察内存、队列、在途请求数及内部入口/worker 的响应与恢复，不能只检查 413/429。上述限制不保证任意公网攻击下的可用性，整个单体仍可能受到公共负载影响。

## 4. 进程运行与生命周期

### 4.1 health-server 的启动和关闭

health-server 保留 Python 3.12、FastAPI 和现有 repository。本地继续使用 `health_server.app:app`，云镜像使用独立协调启动入口，在一个 Python 进程中管理两个监听器。首轮为单副本，公共 `PORT=8080`，内部 `HEALTH_SERVER_INTERNAL_PORT=8787`；两个端口必须不同且有效。

协调器的启动顺序为：读取共享配置 → 校验挂载、权限和端口 → 初始化/迁移数据库一次 → 建立 HMAC、ReplayGuard 与就绪状态 → 启动两个监听器。两个应用工厂只注册各自路由并接收共享状态，不重复执行数据库 lifespan。进程信号只由协调器注册，子监听器不各自接管信号。

这里不能用两个独立 `uvicorn` 命令实现，也不启用多 worker 或 reload；单个普通 `uvicorn --port` 命令同样不构成双监听。协调器和两个应用工厂都属于待实现内容。

两个入口共享 repository 实现和 DB 路径，不共享单个 SQLite connection。同步业务移到线程执行时，连接在该线程内创建和关闭，事务边界保持原行为；ReplayGuard 的 check-and-record 必须保持原子性，防止并发重放穿透。

| 生命周期事件 | 整体行为 |
| --- | --- |
| 初始化或端口绑定失败 | 取消就绪，关闭已启动监听，进程非零退出 |
| 运行期任一监听任务异常退出 | 关闭另一入口并整体退出，由平台重启策略恢复 |
| 两个监听器均启动 | 通过共享就绪检查后才对外报告就绪 |
| 收到 SIGTERM | 两入口退出就绪、停止新准入，在期限内等待业务，再关闭共享资源一次 |
| 退出期限耗尽 | 依靠进程结束、数据库事务和幂等恢复；不伪造成功响应或 ack |

不得保留“仅一个入口继续工作”的半运行状态。同步线程取消或响应超时不等于事务回滚，关闭流程也必须遵守实际任务结束后才释放名额的规则。

### 4.2 就绪检查与私网连接

公共 `/healthz` 和内部 `/readyz` 调用同一就绪函数，检查共享初始化、两个监听任务、预期 schema 和轻量数据库查询。成功只返回 `status=ok`，失败返回 503 和固定类别，不输出数据、配置、路径、版本或异常原文。内部探针不使用 worker token，但也不包含诊断详情。

Railway 部署探针匿名访问 `PORT=8080` 的 `GET /healthz`。若限制 Host，要允许平台探针使用的 `healthcheck.railway.app`。RW2 分别记录这次部署的真实探针结果和公网域名匿名请求的结果，检查就绪时返回 200、就绪失败时不会从缓存取得旧的 200。业务写入与文件生成另行验证。[Railway Healthchecks](https://docs.railway.com/deployments/healthchecks)

worker 的设计 origin 为 `http://health-server.railway.internal:8787`；origin 指 scheme、host、port 的完整组合。实施时回读实际服务名和端口，验证目标 DNS 的 IPv4/IPv6 行为。8787 不能只绑定 loopback，公共监听同样需绑定实际可达地址。DNS 更新后重试应重新解析，私网失败时不能改走公网 URL。

### 4.3 独立 worker

worker 使用现有 `bin/openclaw-health-worker.mjs --poll`，直接调用包内 lib。Node 22 是首轮候选主版本，RW0 根据兼容性锁定具体版本和 digest，不借部署适配升级业务包。

正常轮询间隔为 30 秒，每轮最多 10 个事件并串行执行，单次 HTTP timeout 为 10 秒，轮询不得重入。瞬态网络错误保留事件并按有界间隔重试；401 或配置错误使用固定日志类别，不能连续高频请求。

新 transport profile 只允许指定的精确私网 origin，并保留原本地默认。userinfo、base URL 中的 query/fragment、非预期 scheme/host/port 均拒绝，fetch 设置 `redirect=error`，不使用事件携带的地址。

报告合同中的 `model_profile=ollama/qwen3.5:9b` 为兼容保留，不证明模型执行。验收明确记录 `execution_kind=deterministic_template`；它是证据字段，不是新增 DB 列，也不因此改写报告来源合同。

收到 SIGTERM 后，worker 停止领取新事件并尝试完成当前事件。Railway draining 配置为 30 秒，但不保证任务一定完成；超时不得伪造 ack，重启后通过稳定的 `event:{event_id}` 恢复。worker 无入站 HTTP 服务和 Volume，运行状态结合进程、脱敏轮询结果、Outbox 和审计判断，不添加始终返回 200 的虚假探针。

## 5. 存储与数据一致性

### 5.1 持久化布局

```text
/data/
  db/
    health.db
    health.db-journal        # SQLite 实际启用时的 rollback journal
    health.db-wal           # 仅在以后确实启用 WAL 时
    health.db-shm
  inbox/
    latest-health-context.json
    daily/YYYY-MM-DD.md
    weekly/YYYY-Www.md
    openclaw/today-brief.json
```

当前代码没有显式启用 WAL，文档不将其表述为已具备。首轮不借部署调整 journal mode；删除/持久化检查覆盖实际出现的 sidecar。DB 与派生文件默认仅应用 UID 可读写，优先目录 0700、文件 0600/umask 0077；未来数据库加密不会自动加密 Markdown。

启动检查须验证 /data 是预期挂载且可写，路径不是指向外部目录的 symlink；未挂载时不得 mkdir 后在镜像临时层继续运行。镜像不预置数据库、测试数据或会掩盖缺挂载的持久化 sentinel。

Volume 初始权限在 RW0 实测。若默认不能由应用 UID 写入，先确定平台支持的最小初始化/降权方案并记录；应用长驻进程保持非 root。不默认对整个已有卷递归 chown，更不自动迁移未知数据库。

### 5.2 现有数据分组

| 对象 | 作用 | 真值与访问 |
| --- | --- | --- |
| registered_devices | 设备身份元数据 | 当前认证依据仍来自配置；表中 status 不等于已实现凭据撤销 |
| ingest_batches＋payload_hash | 接收状态、去重与冲突 | 相同 batch 内容返回已有接收结果，内容不同为冲突 |
| health_samples/workouts/sleep_segments | 已规范化事实 | health-server 专有；Agent 不直接访问 |
| daily/weekly/baseline | 可重建聚合 | 由事实计算，包含数据质量和版本 |
| event_outbox | 轻事件、租约、重试状态 | 与 ingest 在数据库事务中提交 |
| insights | 受控报告及来源 | 派生输出，不反写健康事实 |
| audit_log | 查询、报告、ack 与拒绝元数据 | 不记录完整健康 payload 或模型思考 |

### 5.3 一致性边界

1. ingest 事务包含 batch、事实与轻事件写入；事务失败不得产生“已接受但事实未提交”的响应。
2. summary/Inbox 重建在 ingest 提交后执行。202 不代表报告已经生成；重建失败需要后续重试/重建，不能删除已接受事实。
3. context 构建会重建所需聚合。客户端语义为只读健康事实，内部允许更新派生缓存，不是数据库只读连接。
4. report 写入由 server 重新验证当前 context、模板和 provenance；并发数据变化产生冲突时重新拉取并按既有协议重试，不绕过验证。
5. insight 与必要 audit 先在 DB 提交，再物化报告文件；文件失败后从 DB 重建。daily/weekly 文件的当前写法不具备报告文件同样的原子物化保证，首轮不将其公开为可靠下载接口。

### 5.4 事件与故障恢复

lease 期间事件数据库状态仍是 pending，只是 next_retry_at 尚未到期；不能按设计图虚构一个已实现的 processing 状态。ack 只有在匹配 active Today Brief 存在时才成功。

| 故障 | 预期行为 |
| --- | --- |
| 响应丢失、客户端再次发送 batch | 新签名＋相同 batch/payload 收敛；不同 payload 返回 409 |
| worker 在 report 前停止 | lease 到期重新领取，不丢事件 |
| report 成功、ack 失败 | 进程内有界缓存优先只重试 ack；缓存丢失后依靠 DB 与稳定 request ID 恢复 |
| report 文件写失败 | DB 结果保留，重试重建；不能先 ack 后补报告 |
| 无效/含 raw payload 的事件 | 按现有验证隔离为 failed，不递交给工具 |
| server 重启/重部署 | 相同 Volume、schema 和凭据恢复；短时 502/503 不被伪装为成功 |
| Volume 不可写/磁盘满 | 就绪检查或业务写入失败，不能退回临时库；停止新写入并报告 |
| worker 凭据失效 | API 拒绝，backlog 保留；脱敏日志反映失败 |
| 预算触及上限 | Railway 可能停止 workloads；不能把平台停机说成模型/健康服务已自愈 |

交付语义是 at-least-once。60 秒 lease 不是任务完成时限；处理过慢或部署短时重叠可能重复领取，最终依靠稳定 request ID 和唯一约束收敛，不承诺 exactly-once。

## 6. 配置、密钥与发布

### 6.1 配置清单

表中的新增字段均为规划，不能当作当前实现。秘密值只从受控配置读取，不进入仓库、命令行参数、构建输出或示例文件。

| 配置 | 服务 | 首轮值或来源 | 字段来源 |
| --- | --- | --- | --- |
| `PORT` | health-server 公共监听/平台 healthcheck | `8080` | 显式平台配置，域名 target port 同值 |
| `HEALTH_SERVER_INTERNAL_PORT` | health-server 内部监听 | `8787` | 新增；不得与 PORT 相同 |
| `HEALTH_SERVER_ENV` | health-server | `test` | 现有字段 |
| `HEALTH_SERVER_ENCRYPTION_MODE` | health-server | `plaintext` | 现有字段 |
| `HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE` | health-server | `true` | 现有字段，限合成 |
| `HEALTH_SERVER_DB_PATH` | health-server | `/data/db/health.db` | 现有字段 |
| `HEALTH_SERVER_INBOX_DIR` | health-server | `/data/inbox` | 现有字段 |
| `HEALTH_SERVER_ALLOWED_DEVICES` | health-server | 仅合成设备与随机 secret 的配置 | 现有秘密字段 |
| `HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN` | health-server/worker | 独立随机 worker token | 现有秘密字段 |
| `HEALTH_SERVER_BASE_URL` | worker | `http://health-server.railway.internal:8787` | 现有字段。适配未验证。 |
| `OPENCLAW_HEALTH_POLL_INTERVAL_MS` | worker | `30000` | 现有字段 |
| `HEALTH_SERVER_DEPLOYMENT_PROFILE` | health-server | `railway-synthetic` | 新增：云启动检查与运维路由配置 |
| `HEALTH_SERVER_TRANSPORT_PROFILE` | worker | `railway-private` | 新增：精确 origin 配置 |

device secret 与 worker token 使用不同随机值，建议至少 32 字节随机熵。两个 ASGI 应用处于同一 server 进程，不能声称公共应用与 DB/secret 有进程级隔离。测试驱动只获取合成 device secret；远端内部验证凭据独立交给受控运维步骤，不将 worker token 分发给普通公网客户端。T04 的正确 token 越界验证由受控运维测试进程读取 synthetic token 并请求公共域名，仅检查固定拒绝结果，测试输出不得含 token。

sealed variables 仅限制 UI/API 回读，构建与运行进程仍能取得它们。构建源码与部署权限属于信任边界；容器构建不引用这些值，不执行会输出完整 env 的命令。production DB 密钥的具体存储/注入方式留在 RW4 形成合同，首轮没有这样的密钥。

撤销首轮 device/worker 凭据采用受控配置变更并重部署；更新前后验证旧值被拒绝。当前 registered_devices.status 不负责撤销，不把数据库字段存在误当成已具备管理能力。

### 6.2 构建与运行配置

构建上下文使用仓库根目录，保留 `services/health-server` 与 `contracts` 的相对位置，`database.py` 依此定位 schema。运行依赖需要精确锁定直接和间接版本，pytest 只进入测试镜像；根 `requirements-dev.txt` 的版本下界不能当作生产依赖锁。

worker 运行现有 ESM 脚本，不因安装 peer dependency 自动拉起 OpenClaw。依赖检查和 native plugin 回归可以在独立测试阶段执行。Dockerfile 输入和基础镜像需要固定，发布记录关联 source commit、image digest、非敏感配置 hash 和 schema version。

| 项目 | 首轮配置与约束 |
| --- | --- |
| health-server | 1 副本、1 Python 进程、2 监听器；内存上限初始为 512 MiB |
| worker | 1 副本；内存上限初始为 256 MiB |
| 关闭等待 | draining 为 30 秒，不刻意延长部署 overlap；短时 worker 重叠仍依靠幂等 |
| 自动动作 | 关闭休眠、随 push 自动部署和自动镜像更新 |
| 初始化 | Volume 挂载后的启动阶段执行；不放在构建或 pre-deploy |
| 构建网络 | 私网只在运行期存在，构建时不访问其他服务 |

这些内存值是待 RW1/RW2 验证的初始上限，不是实测用量。启动脚本校验配置、挂载与权限后 exec 应用；worker 等待 health-server 可用并执行有界重试。

### 6.3 发布、重部署和回滚

部署按“环境与预算 → health-server/Volume 配置及凭据 → health-server → worker 与私网验证 → 公网映射 → 验收”推进，凭据在应用首次启动前就绪。连接服务源、提交 staged changes 或修改触发重部署的配置都属于实施动作，本次不执行。

首轮不改业务 schema。重部署和回滚仅使用 schema 兼容版本，代码回滚不会恢复数据库；遇到不兼容迁移必须停止盲目回滚。任何需要突破此条件的修改，都要重新说明影响。

## 7. 日志、观测与验收目标

两个入口禁用 Uvicorn access log，响应设置 `no-store`，平台 CDN 关闭。日志只保留固定错误类别、状态、计数、耗时和不含业务数据的逻辑关联号；健康值、raw payload、device ID、认证信息、完整 query、原始 URL 和异常原文不得进入输出。

平台提供部署状态和资源用量，应用保留脱敏审计与积压状态。首轮不增加第三方 telemetry 或常驻监控服务，通过验收脚本和受控运维命令核验。平台 HTTP 元数据的字段和保留行为需要实际检查；无法满足日志门槛时记录失败并处理，不能用“观测有限”代替通过结论。RW4 另行明确不可观察的平台内部日志边界。

首轮验收关注功能和恢复能力，不承诺生产 SLA。小型固定 fixture 的单事件目标为 120 秒；超出时检查 poll、lease、DB 和错误原因，不直接判为数据丢失。大批积压按数量和吞吐单独记录，重启、兼容重部署、重复请求及存储/凭据错误均需实际行为证据。

零模型调用需要拓扑、实际配置、可执行路径和模型请求拦截测试共同支持，不能仅看 key 或费用。合成泄漏标记应覆盖应用及可访问平台日志，未能检查的内部日志不宣称通过。Railway healthcheck 和进程存活也不能替代完整业务链路验收。逐项要求见[实现方案的 T01–T26](railway_implementation_plan.md)。

## 8. 现有实现与部署适配差距

以下事实来自 PR #10 合并后的 `eb35884` 源码核对。本次仅整理设计，源码阅读不代表运行验证，也不代表其他 worktree 的产物已经集成。

| 领域 | 源码现状 | 部署适配 |
| --- | --- | --- |
| ASGI 入口 | `health_server.app:app`，lifespan 中读取配置并初始化 DB | 本地入口保留；新增云专用协调启动入口及两套路由应用 |
| Python 依赖 | 根 `requirements-dev.txt` 使用版本下界，尚非精确锁定 | 为部署提取 runtime 依赖并锁定，不伪称已有 lock |
| 数据库 | stdlib SQLite；SQLCipher 配置会拒绝启动 | 首轮显式 test/plaintext；RW4 接通加密 |
| HMAC | method、request target、timestamp、body hash；300 秒窗口 | 公共入口保留签名材料；不修改移动端协议 |
| 防重放 | ReplayGuard 为进程内字典，重启后丢失 | 首轮记录边界；持久化防重放进入 RW4 |
| 幂等 | batch ID＋payload hash；报告使用稳定 event request ID | 保持并测试重试/重启后的收敛 |
| 聚合 | ingest 事务提交后重建；重建失败不回滚已接受数据 | 202 仅表示接收；用 context/report 验证派生结果 |
| 事件 | 60 秒 visibility lease；状态仍为 pending；单 consumer | 保留现有语义，不新增消息总线 |
| 报告 worker | Node 直接构造并提交固定 Today Brief | 无 Gateway、无模型；保留旧契约标签但明确实际执行方式 |
| 地址限制 | client 只允许本地 host 与 `health-server`，fetch 未显式禁止重定向 | 增加精确 Railway transport profile，禁用自动重定向 |
| 健康检查 | `/healthz` 不查询 DB | 云入口新增共享就绪检查：初始化、双监听、schema 和 DB；本地兼容行为保留 |
| 入站资源 | ingest 先完整读取 body，再认证；同步 DB/重建在异步 handler 中执行 | 云公共入口先有界读取再验证；同步业务通过有界执行通道运行，避免阻塞双入口事件循环 |
| 日志 | 有脱敏辅助函数；worker 部分失败路径输出 event ID/error.message | 部署路径改为固定类别与计数，不能假定所有日志自动脱敏 |
| Markdown | 已生成 daily/weekly/latest-context；不是公网文件服务 | 文件保留 server Volume；通用鉴权读取归 RW3 |

源码入口：[app](../services/health-server/health_server/app.py)、[security](../services/health-server/health_server/security.py)、[database](../services/health-server/health_server/database.py)、[ingest](../services/health-server/health_server/ingest.py)、[summary](../services/health-server/health_server/summary.py)、[内部 API 数据访问](../services/health-server/health_server/openclaw.py)、[client](../packages/openclaw-health/lib/client.mjs)、[worker](../packages/openclaw-health/bin/openclaw-health-worker.mjs) 和[依赖清单](../requirements-dev.txt)。

RW0 负责核实镜像/依赖、Volume 权限、DNS/listener、平台日志与配额。普通版本锁定和原范围内的测试参数由实施人员决定；只有范围、预算影响或安全合同发生实质变化，才提交具体差异供用户裁决。

## 9. 后续能力的设计边界

以下为 RW3–RW6 的设计边界，不在首轮实现；需要新合同的部分不能通过本技术文档自动生效。

### 9.1 通用接入（RW3）

新增独立的通用只读接口契约，复用同一聚合服务，避免从现有 Markdown 反向解析健康事实。JSON 与 Markdown 是同一上下文的两种表达，带 context_id、summary_version、生成时间、日期范围与数据质量。

外部接入方使用独立且可撤销的只读凭据。通用 Skill 提供调用方式、指标解释、引用证据与拒绝高风险输出规则；实际工具权限由各适配器执行，Skill 文本不替代权限控制。后续若开放外部查询，仅向公共应用增加获准的只读路由并复验入口矩阵；首轮三路由白名单不提前扩大。内部 report/ack 和云禁用的 admin 不随通用接入开放。

Webhook 作为轻通知，至少包含事件身份、类型、影响日期和上下文引用；不携带 raw samples、token 或健康数值。接收方确认接收与生成分析结果分开。若要向多个系统独立投递，才引入按 integration 的 delivery 状态，先明确 schema 和迁移；不能直接复用全局 consumed 位。

首个验证组合为保留 OpenClaw 兼容流程＋一个非 OpenClaw 接收器。报告回写不作为默认能力，用户提出统一保存需求时再定义来源、权限、验证和生命周期。

### 9.2 云仓库安全（RW4）

具体方案与已确认取舍见 [RW4 云仓库安全方案](railway_storage_security_proposal.md)，本地实现遵循[云仓库合同](../contracts/post_p6_cloud_storage_security.md)。远端与真实数据仍按下列设计边界分别验收。

RW4 本轮允许 [Trial 私有源码构建例外](decisions/0004-rw4-trial-source-build-exception.md)，固定审核提交、关闭自动部署；sealed 对构建和部署都可用，不能宣称运行时独享。正式私有固定 digest 镜像与构建环境无 DB key 的目标不变。四服务/两卷、默认 runtime、降权初始化及三类证据边界统一见[执行准备](deployment/rw4_remote_readiness.md)，只用于合成验收。

保持 SQLCipher 目标，明确 driver、密钥保管与加载、错误密钥拒绝、轮换策略，以及 Markdown/日志等 DB 外数据的保护。平台磁盘加密和 sealed variables 不能替代应用层合同。

补齐重启后防重放、设备凭据撤销和三类删除语义。新建真实数据环境/卷，不把 synthetic 明文库原地改标签。模型外发 consent 与 Railway 仓库托管 consent 分离。

旧 WP1 的 Mac Keychain 和本地删除流程不适用 Linux 云端，需要云端补充合同；未解决的存储/删除问题必须在真实数据前关闭。

### 9.3 云模型（RW5）

模型执行器只能得到获准的最小聚合 context，不挂 DB 或 raw API。优先实现用途明确的受控调用组件，再根据实际工具需求选择 OpenClaw 或其他 runtime。

精确 Provider/Model/endpoint、无 fallback、调用预算、输入白名单、审计与输出验证先形成合同。报告来源必须记录实际执行，不复用固定本地 model profile 冒充。

原 MC3 的仅 proxy 出站要求没有 Railway 等价证据。需实际验证或明确批准新的控制合同；只设置代理环境变量不够。解决不了时停止该模型路径，不静默降低验收或重新引入 Mac mini。

### 9.4 真实数据（RW6）

通过当前签名 iPhone 构建验证最小数据范围、HTTPS/HMAC、断网恢复、撤销与删除。iOS 只读 HealthKit 保持不变；App/隐私说明必须准确表达云端托管。

无模型模式只依赖云仓库安全条件；启用模型还必须满足 RW5。真实数据进入、模型外发、Beta 分发是三个不同决定。首轮及本技术文档不授予这些动作。

## 参考

平台资料的历史核对日期为 2026-11-04，本次没有刷新平台资料或账号状态。官方文档支持能力判断，不能替代项目运行验证。

- [Railway 私网机制与新旧环境 DNS](https://docs.railway.com/networking/private-networking/how-it-works)
- [Railway 监听/客户端配置](https://docs.railway.com/networking/private-networking/library-configuration)
- [Volumes](https://docs.railway.com/volumes/reference)、[Pre-deploy](https://docs.railway.com/deployments/pre-deploy-command)、[Healthchecks](https://docs.railway.com/deployments/healthchecks)
- [Deployment teardown / draining](https://docs.railway.com/deployments/deployment-teardown)、[Variables](https://docs.railway.com/variables)、[Tracing](https://docs.railway.com/observability/tracing)
- [域名 target port](https://docs.railway.com/networking/domains/working-with-domains#target-ports)、[公网限制](https://docs.railway.com/networking/public-networking/specs-and-limits)
- [本次双入口决策](decisions/0002-railway-dual-entry-monolith.md)
- [既有实现假设](../ASSUMPTIONS.md)、[既有 schema](../contracts/schema_contract_v1.sql)、[schema v2](../contracts/schema_contract_v2.sql)
