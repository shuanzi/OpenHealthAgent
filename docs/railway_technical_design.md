# Railway 全云技术设计

> 用户最新停点：完成 D0–D2 文档整理后汇报，等待确认再开始 Railway 实施，D3 暂缓。本文的技术步骤是后续执行参考；具体边界见 [决策补充](decisions/0001-railway-post-p6-scope.md)。

日期：2026-11-04。文档用途：已认可方向的目标设计/实现参考。执行状态只在 [STATUS](STATUS.md)维护。

用户已认可 Railway 完全替代 Mac mini 的部署方案，并要求补充技术设计、架构和实现文档。本文维护目标设计；执行状态与停点见 STATUS。首轮范围保持 RW0–RW2：合成数据、确定性计算、模型调用为 0，完成后汇报。

阅读入口：[部署总览](railway_deployment_plan.md) → 本文 → [实现方案与验收矩阵](railway_implementation_plan.md) → [工作包](../mvp_task_package/post_p6/railway/README.md)。

## 1. 设计目标与适用范围

1. 后端长期运行完全由 Railway 承载，Mac mini 不作为服务、定时任务、代理或密钥读取依赖。
2. 保持现有 ingest、聚合、事件、确定性报告和审计行为；先验证部署适配，不同时重做健康业务。
3. 为通用 API、Webhook、Skill 和 Markdown 保留明确的后续接入边界，OpenClaw 不作为基础设施前置。
4. 区分基础设施托管与模型调用：首轮托管合成数据，并不执行 AI 推理。
5. 代码、镜像、配置、schema 和验收证据可关联；能够验证重启恢复和兼容版本回滚。

设计容量是单人合成测试、一个 server 应用进程、一个 worker、一个可写数据库实例。不承诺多用户、多地域高可用、无停机发布或医疗级实时性。原始健康事实不得通过 Agent 接口导出；真实数据阶段仍依赖加密、同意、凭据和删除条件。

本设计属于 post-P6。v0.7 confirmed 和 P0–P6 保留为历史基线；云部署的差异在 RW0 的独立合同中列明，不通过直接改写旧文档消除冲突。

## 2. 现有实现与需要补齐的能力

核对基线：设计 worktree 的 `9fef15d`。下表描述本分支代码，不能代表其他 worktree 的集成状态。

| 领域 | 当前事实 | 本轮设计处理 |
| --- | --- | --- |
| ASGI 入口 | `health_server.app:app`，lifespan 中读取配置并初始化 DB | 容器保留该入口；增加云环境启动检查 |
| Python 依赖 | 根 `requirements-dev.txt` 使用版本下界，尚非精确锁定 | 为部署提取 runtime 依赖并锁定，不伪称已有 lock |
| 数据库 | stdlib SQLite；SQLCipher 配置会拒绝启动 | 首轮显式 test/plaintext；RW4 接通加密 |
| HMAC | method、request target、timestamp、body hash；300 秒窗口 | 代理保留签名材料；不修改移动端协议 |
| 防重放 | ReplayGuard 为进程内字典，重启后丢失 | 首轮记录边界；持久化防重放进入 RW4 |
| 幂等 | batch ID＋payload hash；报告使用稳定 event request ID | 保持并测试重试/重启后的收敛 |
| 聚合 | ingest 事务提交后重建；重建失败不回滚已接受数据 | 202 仅表示接收；用 context/report 验证派生结果 |
| 事件 | 60 秒 visibility lease；状态仍为 pending；单 consumer | 保留现有语义，不新增消息总线 |
| 报告 worker | Node 直接构造并提交固定 Today Brief | 无 Gateway、无模型；保留旧契约标签但明确实际执行方式 |
| 地址限制 | client 只允许本地 host 与 `health-server`，fetch 未显式禁止重定向 | 增加精确 Railway transport profile，禁用自动重定向 |
| 健康检查 | `/healthz` 不查询 DB | 新增私有 readiness，公网健康检查使用脱敏就绪结果 |
| 日志 | 有脱敏辅助函数；worker 部分失败路径输出 event ID/error.message | 部署路径改为固定类别与计数，不能假定所有日志自动脱敏 |
| Markdown | 已生成 daily/weekly/latest-context；不是公网文件服务 | 文件保留 server Volume；通用鉴权读取归 RW3 |

证据入口：[app](../services/health-server/health_server/app.py)、[security](../services/health-server/health_server/security.py)、[database](../services/health-server/health_server/database.py)、[ingest](../services/health-server/health_server/ingest.py)、[summary](../services/health-server/health_server/summary.py)、[OpenClaw repository](../services/health-server/health_server/openclaw.py)、[client](../packages/openclaw-health/lib/client.mjs)、[worker](../packages/openclaw-health/bin/openclaw-health-worker.mjs)、[依赖清单](../requirements-dev.txt)。

## 3. 部署架构与信任边界

```mermaid
flowchart LR
    C[合成测试客户端<br/>后续为 iPhone] -->|HTTPS / HMAC| E[Railway Edge]
    subgraph R[Railway：专用项目 / synthetic 环境]
        E --> I[ingress<br/>唯一公网入口]
        I -->|固定私有 origin| S[health-server<br/>FastAPI / 单进程]
        W[health-worker<br/>Node / 单副本] -->|token API| S
        S --> V[(独占 /data Volume)]
        O[受控运维命令] -.->|只读状态核验| S
    end
```

Railway 是托管平台；业务请求由 ingress 和 worker 发给 health-server。health-server 本身位于 Railway，同名私网不是家庭局域网，也不需要隧道回连 Mac mini。

| 边界 | 允许 | 不允许 |
| --- | --- | --- |
| 公网 → ingress | 3 个获准方法/路径，移动端 HMAC | 管理、OpenClaw、文件目录、任意代理、交互式文档 |
| ingress → server | 固定服务 origin；转发获准请求 | 根据 Host、URL 参数或 payload 选择目标 |
| worker → server | event/context/report/ack/audit，专用 token | 直接访问 DB、设备 secret 或任意 URL |
| server → Volume | 原始合成记录、派生结果、事件与审计 | 其他服务共享挂载，落盘到未挂载临时目录 |
| 运维人员/平台 | 部署、配置和受控诊断 | 不把其高权限能力误称为对数据不可见 |

Railway TLS 在平台 Edge 终止，内部 HTTP 通过平台 WireGuard 网络传输。此方案没有独立于平台的端到端内容加密。同一环境中的服务可以相互连接，不能用“私网”代替应用鉴权，也不能宣称已阻断互联网出站。

## 4. 服务设计

### 4.1 ingress

选用 NGINX 非特权镜像作为固定反向代理，避免另写一套 HTTP 代理业务。具体版本和 amd64 digest 在 RW0 锁定，不使用浮动 latest。

- 容器监听 8080；Railway 的 PORT 与 domain target port 配置一致。
- 仅绑定一个固定 health-server upstream；DNS 使用平台 resolver，支持运行期重新解析，server 重新部署后不能一直使用旧 IP。
- 配置模板只替换已知变量，不能对整个配置做无差别 env substitution，避免破坏 NGINX 自身变量。
- 不 rewrite 已签名的移动端 URI，不重新序列化 body，不排序/解码后重编码 query。普通请求采用保留原始 request target 的代理配置；健康检查映射作为单独的无签名规则。
- 匹配原始路径白名单后再代理，测试编码斜杠、重复斜杠、点段、尾斜杠、大小写和 method 差异，防止规范化后意外落入允许路由。
- 禁止代理自动重试已发送的 POST。重试由客户端使用稳定 batch、重新签名后发起。
- 禁止缓存健康响应，不记录 request body、认证 header 或原始 query。运行期 NGINX 错误输出同样可能带 request URI，须关闭该类原文输出；启动配置错误只输出固定错误类别，详细检查使用受控环境。
- 公网传来的 `X-OpenClaw-Token` 和不需要的 Authorization header 不向 server 转发；保留移动端签名 header。

首轮参数为可测试的工程默认值，RW1 测量后可在相同范围内调整并记录：

| 参数 | 初始值 | 说明 |
| --- | --- | --- |
| 最大请求 body | 1 MiB | fixture 和合成批次应低于此值；超出返回 413 |
| 请求速率 | 整个 synthetic 入口 5 req/s，burst 10 | 单测试入口的总量限制；不依赖未经核验的 X-Forwarded-For |
| 超限响应 | 429 | 不做后台无限排队 |
| client body/header timeout | 15 秒 | 中断不完整请求 |
| upstream connect timeout | 3 秒 | 连接失败尽快暴露 |
| upstream read/send timeout | 30 秒 | 超时不证明事务未提交，客户端必须幂等重试 |
| 响应缓存 | 关闭，设置 no-store | 平台 CDN 同时关闭 |

这些是应用入口限制，不构成针对任意公网攻击的可用性保证。内部 API 当前没有同等公网保护，因此不得公开 server 端口。

### 4.2 health-server

- Python 3.12＋FastAPI/Uvicorn，保留现有 repository 与聚合模块。
- 单实例、单 Uvicorn worker；不设置多 worker，不自动横向扩容。
- 首轮固定私有 endpoint 为 `health-server.railway.internal:8787`，PORT=8787；这是设计名称，实际部署必须 readback 核对。
- 采用现有 ASGI lifespan 初始化，不在镜像构建或 Railway pre-deploy 中访问 Volume。
- 云部署 profile 下关闭 HTTP admin diagnostics、Swagger/ReDoc 和 OpenAPI 下载；本地既有诊断流程保留。运维通过平台权限控制的命令读取脱敏状态，不添加公网管理 API。
- 新增私有 `GET /readyz`：检查初始化完成、预期 schema 和一次轻量数据库查询；成功返回最小状态，失败返回 503 与固定类别，不包含路径、异常原文或数据。
- 保留 `/healthz` 的本地兼容行为。公网 ingress 的 `GET /healthz` 转到 server readiness，并只返回脱敏就绪结果。
- Uvicorn 禁用 access log；不使用宽泛 proxy-header 信任配置。HMAC 依赖原始 path/query 与 body，不依赖客户端提供的 forwarded host/proto。

新环境的 Railway 私有 DNS 支持 IPv4/IPv6；首轮新建环境可先使用 0.0.0.0:8787 和实际 A 记录验证，不能假设 loopback 监听可被其他服务访问。如果实际环境只有 IPv6，则实现并验证适配监听，不能偷偷切换到公网域名。Node 的 IPv4/IPv6 连接行为也在 RW2 验证。

### 4.3 health-worker

- Node 22 作为首轮候选运行主版本，RW0 根据现有兼容性测试锁定具体版本/digest；不因部署需要升级业务包。
- 使用 `bin/openclaw-health-worker.mjs --poll`，直接调用现有 lib，不安装或启动 OpenClaw host、Ollama、模型 SDK。
- 现有报告契约固定 `model_profile=ollama/qwen3.5:9b`，首轮为兼容保留该字段；验收材料明确记录 `execution_kind=deterministic_template`，不能据此宣称执行了本地或云端模型。后者是证据字段，不是已新增的 DB 列。
- 正常轮询间隔沿用 30 秒，每轮最多 10 个事件，串行处理；单次 HTTP timeout 沿用 10 秒。
- 只允许部署配置选定的精确私有 origin。新增 transport profile 不改变本地默认；拒绝 userinfo、base URL 中的 query/fragment、非预期 scheme/host/port，并设置 fetch 的 redirect 为 error。
- transient 网络失败保留事件，进行有界间隔重试；401/配置错误输出固定错误类别，不连续高频请求。轮询不得重入。
- SIGTERM 后停止领取新事件，尝试完成当前事件；达到退出期限时不伪造 ack。重启后使用稳定 `event:{event_id}` 恢复。
- 无入站 HTTP 服务、无 Volume。运行状态由进程状态、脱敏轮询结果和服务端 Outbox/审计共同判断，不添加始终返回 200 的虚假 worker 健康接口。

Railway 配置 30 秒 draining；这是关闭机会，不保证最长事件一定完成。强制中断路径必须依靠数据库与幂等协议恢复。

## 5. 接口与鉴权矩阵

首轮复用 [OpenAPI MVP](../contracts/openapi_mvp.yaml)，不改业务 schema；新增 readiness、部署 profile 和入口限制写入独立 post-P6 runtime 合同。

| 方法/路径 | 公网 | 调用方与鉴权 | 主要响应 |
| --- | --- | --- | --- |
| GET /healthz | 是 | 无凭据；仅最小 readiness | 200 / 503 |
| POST /api/v1/mobile/ingest-batch | 是 | 合成设备 HMAC；body device_id 须一致 | 202、400、401、409；入口可 413/429/502/504 |
| GET /api/v1/mobile/sync-status?device_id=… | 是 | 合成设备 HMAC，query 纳入签名 | 200、401；参数错误按既有合同 |
| GET /readyz | 否 | 平台/受控私网就绪探针 | 200 / 503 |
| GET /api/v1/openclaw/context | 否 | worker token；days 1–90、scope=summary | 200、400、401 |
| GET /api/v1/openclaw/events | 否 | worker token；固定 consumer | 200、400、401 |
| POST /api/v1/openclaw/reports | 否 | worker token；受控模板及 provenance 验证 | 201、400、401、409 |
| POST /api/v1/openclaw/events/{id}/ack | 否 | worker token；匹配报告存在 | 200、400、401、404 |
| POST /api/v1/openclaw/audit | 否 | worker token；allowlisted 小型元数据 | 202、400、401 |
| admin/docs/redoc/openapi/文件目录/其他路径 | 否 | 云 profile 不提供管理 HTTP；ingress 默认拒绝 | 固定拒绝响应 |

health-server 的 worker token 是现有单一能力集合，不伪称已有细粒度 scopes。首轮只有一个 worker principal；将来接入外部系统时，RW3 单独定义只读凭据和角色，不能把该 token 分发给所有系统。

### HMAC 与重试

```text
canonical = UPPER(method) + "\n"
          + exact_path_and_query + "\n"
          + integer_timestamp + "\n"
          + hex(SHA256(body_bytes))
signature = hex(HMAC-SHA256(device_secret, canonical))
headers   = X-Device-Id, X-Timestamp, X-Signature
```

header/secret 不放在 URL。GET 的 body 为零字节，query 的原始编码和顺序必须进入签名。路径编码由端到端测试核对；当前应用通过 Request URL 取 target，不能仅凭签名函数注释断言所有代理编码均已兼容。

相同签名在同一 server 进程生命周期及窗口内拒绝重放。客户端重试保留 batch ID 与业务 payload，重新生成 timestamp/signature；由于 timestamp 为秒级，不能在同一秒重复生成完全相同的签名后期待它通过。

重启清空 ReplayGuard，窗口内的旧签名可能再次通过认证。数据库幂等可以阻止同一 batch 被重复写入，但它不等于持久化防重放，也不覆盖任意请求。此限制在首轮合成验收中明确记录，RW4 在真实数据前解决。

## 6. 数据模型、事务与文件

### 6.1 持久化布局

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

### 6.2 现有数据分组

| 对象 | 作用 | 真值与访问 |
| --- | --- | --- |
| registered_devices | 设备身份元数据 | 当前认证依据仍来自配置；表中 status 不等于已实现凭据撤销 |
| ingest_batches＋payload_hash | 接收状态、去重与冲突 | 相同 batch 内容返回已有接收结果，内容不同为冲突 |
| health_samples/workouts/sleep_segments | 已规范化事实 | server 专有；Agent 不直接访问 |
| daily/weekly/baseline | 可重建聚合 | 由事实计算，包含数据质量和版本 |
| event_outbox | 轻事件、租约、重试状态 | 与 ingest 在数据库事务中提交 |
| insights | 受控报告及来源 | 派生输出，不反写健康事实 |
| audit_log | 查询、报告、ack 与拒绝元数据 | 不记录完整健康 payload 或模型思考 |

### 6.3 一致性边界

1. ingest 事务包含 batch、事实与轻事件写入；事务失败不得产生“已接受但事实未提交”的响应。
2. summary/Inbox 重建在 ingest 提交后执行。202 不代表报告已经生成；重建失败需要后续重试/重建，不能删除已接受事实。
3. context 构建会重建所需聚合。客户端语义为只读健康事实，内部允许更新派生缓存，不是数据库只读连接。
4. report 写入由 server 重新验证当前 context、模板和 provenance；并发数据变化产生冲突时重新拉取并按既有协议重试，不绕过验证。
5. insight 与必要 audit 先在 DB 提交，再物化报告文件；文件失败后从 DB 重建。daily/weekly 文件的当前写法不具备报告文件同样的原子物化保证，首轮不将其公开为可靠下载接口。

## 7. 事件处理与故障恢复

```mermaid
sequenceDiagram
    participant C as 合成客户端
    participant I as ingress
    participant S as health-server
    participant D as SQLite
    participant W as worker
    C->>I: HTTPS + 签名 batch
    I->>S: 保留签名材料转发
    S->>D: batch / facts / Outbox 事务提交
    S->>S: 重建聚合与 Inbox
    S-->>C: 202 accepted
    W->>S: events.list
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

lease 期间事件数据库状态仍是 pending，只是 next_retry_at 尚未到期；不能按设计图虚构一个已实现的 processing 状态。ack 只有在匹配 active Today Brief 存在时才成功。

| 故障 | 预期行为 |
| --- | --- |
| 响应丢失、客户端再次发送 batch | 新签名＋相同 batch/payload 收敛；不同 payload 返回 409 |
| worker 在 report 前停止 | lease 到期重新领取，不丢事件 |
| report 成功、ack 失败 | 进程内有界缓存优先只重试 ack；缓存丢失后依靠 DB 与稳定 request ID 恢复 |
| report 文件写失败 | DB 结果保留，重试重建；不能先 ack 后补报告 |
| 无效/含 raw payload 的事件 | 按现有验证隔离为 failed，不递交给工具 |
| server 重启/重部署 | 相同 Volume、schema 和凭据恢复；短时 502/503 不被伪装为成功 |
| Volume 不可写/磁盘满 | readiness 或业务写入失败，不能退回临时库；停止新写入并报告 |
| worker 凭据失效 | API 拒绝，backlog 保留；脱敏日志反映失败 |
| 预算触及上限 | Railway 可能停止 workloads；不能把平台停机说成模型/健康服务已自愈 |

交付语义是 at-least-once。60 秒 lease 不是任务完成时限；处理过慢或部署短时重叠可能重复领取，最终依靠稳定 request ID 和唯一约束收敛，不承诺 exactly-once。

## 8. 配置与秘密

表中的“新增”仅表示设计字段，代码尚未实现。所有秘密值只通过受控配置输入，不进入仓库、命令行参数、构建输出或示例文件。

| 配置 | 服务 | 首轮值/来源 | 状态 |
| --- | --- | --- | --- |
| PORT | ingress/server | 8080 / 8787 | 平台配置 |
| HEALTH_SERVER_ENV | server | test | 已有 |
| HEALTH_SERVER_ENCRYPTION_MODE | server | plaintext | 已有 |
| HEALTH_SERVER_ALLOW_PLAINTEXT_STORAGE | server | true | 已有，限合成 |
| HEALTH_SERVER_DB_PATH | server | /data/db/health.db | 已有 |
| HEALTH_SERVER_INBOX_DIR | server | /data/inbox | 已有 |
| HEALTH_SERVER_ALLOWED_DEVICES | server | 仅合成设备与随机 secret 的配置 | 已有秘密 |
| HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN | server/worker | 独立随机 worker token | 已有秘密 |
| HEALTH_SERVER_BASE_URL | worker | http://health-server.railway.internal:8787 | 已有字段，需适配验证 |
| OPENCLAW_HEALTH_POLL_INTERVAL_MS | worker | 30000 | 已有 |
| HEALTH_SERVER_DEPLOYMENT_PROFILE | server | railway-synthetic | 新增：云启动检查与运维路由配置 |
| HEALTH_SERVER_TRANSPORT_PROFILE | worker | railway-private | 新增：精确 origin 配置 |
| HEALTH_SERVER_UPSTREAM_ORIGIN | ingress | 固定私有 server origin | 新增：仅部署配置使用 |

device secret 与 worker token 使用不同随机值，建议至少 32 字节随机熵。ingress 不持有任何业务 secret。测试驱动只获取合成 device secret；远端内部验证凭据独立交给受控运维步骤，不能为了方便把 worker token 复制到公网客户端。

sealed variables 仅限制 UI/API 回读，构建与运行进程仍能取得它们。构建源码与部署权限属于信任边界；容器构建不引用这些值，不执行会输出完整 env 的命令。production DB 密钥的具体存储/注入方式留在 RW4 形成合同，首轮没有这样的密钥。

撤销首轮 device/worker 凭据采用受控配置变更并重部署；更新前后验证旧值被拒绝。当前 registered_devices.status 不负责撤销，不把数据库字段存在误当成已具备管理能力。

## 9. 构建、启动与发布

- repo root 作为构建上下文，保留 `services/health-server` 与 `contracts` 的相对关系；database.py 根据该层级定位 schema。
- server 的部署 runtime lock 只包含实际运行依赖及其精确 transitive 版本；pytest 等工具放在测试镜像。当前根 requirements-dev.txt 不直接冒充生产 lock。
- worker 运行已有 ESM 脚本，不通过安装 peer dependency 自动拉起 OpenClaw。依赖检查和 native plugin 回归仍可在独立测试阶段执行。
- Dockerfile 与基础镜像 pin；source commit、镜像 digest、非敏感配置 hash、schema version 共同构成 release manifest。
- 启动脚本先校验配置/挂载/权限，再 exec 应用。server 在 lifespan 中初始化、检查 schema 后 ready；worker 等待 server 可用并执行有界重试。
- 私网只在运行期存在，构建时不访问其他服务。SQLite 初始化不放在 pre-deploy。
- server 1 副本、Uvicorn 1 worker；worker 1 副本。ingress/server/worker 初始内存上限分别为 256/512/256 MiB，实际用量由验证确定。
- 配置 30 秒 draining、无刻意延长的 overlap；不能以此保证 worker 绝不短时重叠，仍依赖幂等。
- 首轮关闭自动休眠、随 push 自动部署和自动镜像更新。各服务使用显式审核版本；连接服务源可能立即部署，因此只在部署阶段调用，不把它当成只读设置。

平台创建顺序建议为：环境/预算 → server＋Volume/凭据 → worker → ingress/域名 → 验收。实际采用 staged 操作时，提交 staged changes 同样属于部署动作。

重部署与回滚只使用相同 schema 兼容版本。平台代码回滚不会回退数据库；遇到不兼容迁移禁止盲目回滚。首轮不做业务 schema 变更，任何需要改变该条件的实现必须重新说明影响。

## 10. 观测与验收目标

平台提供部署状态、CPU/内存/流量与日志；应用保留脱敏 audit 和 backlog 状态。首轮不增加第三方 telemetry 或常驻监控服务，可通过验收脚本和受控运维命令查看结果。

日志只允许固定错误类别、状态、计数、耗时和不携带业务数据的逻辑关联号。健康值、raw payload、device ID、认证信息、完整 query 和异常 URL 不进入应用/平台输出。平台固有 HTTP 元数据的字段/保留须实际检查；无法满足日志 gate 时如实记为未通过并提出具体处理，不把限制说明当成已通过测试。真实数据前还须在 RW4 明确平台内部不可观察部分的保留边界。

Railway deployment healthcheck 不提供上线后的持续监控。不能仅靠 /healthz 或“进程 running”得出业务健康结论。

首轮验收目标为功能与恢复能力，不作为生产 SLA：

- 合成请求通过真实 HTTPS 接收，受控报告与 ack/audit 最终一致。
- 在固定小型 fixture 下，单事件通常应在 120 秒内完成；超过阈值检查 poll/lease/DB/错误原因，而非自动判定丢数据。大批 backlog 按数量和吞吐单独记录。
- 模型调用为 0，证据包括拓扑、配置、运行路径及对模型请求的拦截测试；无 key 或账单为 0 不能单独证明。
- 重启、兼容重部署、重复请求、磁盘/凭据错误有真实行为证据。
- 可访问日志不含合成敏感 canary；未能检查的平台内部日志不宣称已验证。

详细测试 ID、对应修改点与交付顺序见 [实现方案](railway_implementation_plan.md)。

## 11. 后续扩展设计

以下为 RW3–RW6 的设计边界，不在首轮实现；需要新合同的部分不能通过本技术文档自动生效。

### 11.1 通用接入（RW3）

新增独立的通用只读接口契约，复用同一聚合服务，避免从现有 Markdown 反向解析健康事实。JSON 与 Markdown 是同一上下文的两种表达，带 context_id、summary_version、生成时间、日期范围与数据质量。

外部接入方使用独立且可撤销的只读凭据。通用 Skill 提供调用方式、指标解释、引用证据与拒绝高风险输出规则；实际工具权限由各适配器执行，Skill 文本不替代权限控制。对外只打开明确的查询路由，不公开原 OpenClaw report/ack/admin API。

Webhook 作为轻通知，至少包含事件身份、类型、影响日期和上下文引用；不携带 raw samples、token 或健康数值。接收方确认接收与生成分析结果分开。若要向多个系统独立投递，才引入按 integration 的 delivery 状态，先明确 schema 和迁移；不能直接复用全局 consumed 位。

首个验证组合为保留 OpenClaw 兼容流程＋一个非 OpenClaw 接收器。报告回写不作为默认能力，用户提出统一保存需求时再定义来源、权限、验证和生命周期。

### 11.2 云仓库安全（RW4）

保持 SQLCipher 目标，明确 driver、密钥保管与加载、错误密钥拒绝、轮换策略，以及 Markdown/日志等 DB 外数据的保护。平台磁盘加密和 sealed variables 不能替代应用层合同。

补齐重启后防重放、设备凭据撤销和三类删除语义。新建真实数据环境/卷，不把 synthetic 明文库原地改标签。模型外发 consent 与 Railway 仓库托管 consent 分离。

旧 WP1 的 Mac Keychain 和本地删除流程不适用 Linux 云端，需要云端补充合同；未解决的存储/删除问题必须在真实数据前关闭。

### 11.3 云模型（RW5）

模型执行器只能得到获准的最小聚合 context，不挂 DB 或 raw API。优先实现用途明确的受控调用组件，再根据实际工具需求选择 OpenClaw 或其他 runtime。

精确 Provider/Model/endpoint、无 fallback、调用预算、输入白名单、审计与输出验证先形成合同。报告来源必须记录实际执行，不复用固定本地 model profile 冒充。

原 MC3 的仅 proxy 出站要求没有 Railway 等价证据。需实际验证或明确批准新的控制合同；只设置代理环境变量不够。解决不了时停止该模型路径，不静默降低验收或重新引入 Mac mini。

### 11.4 真实数据（RW6）

通过当前签名 iPhone 构建验证最小数据范围、HTTPS/HMAC、断网恢复、撤销与删除。iOS 只读 HealthKit 保持不变；App/隐私说明必须准确表达云端托管。

无模型模式只依赖云仓库安全条件；启用模型还必须满足 RW5。真实数据进入、模型外发、Beta 分发是三个不同决定。首轮及本技术文档不授予这些动作。

## 12. 关键设计决策记录

| 决策 | 选择 | 原因与代价 |
| --- | --- | --- |
| 运行位置 | 全部长期后端放 Railway | 降低本地运维；平台成为数据处理信任方 |
| 初始形态 | 3 服务＋1 Volume | 入口与内部 API 分离，worker 不共享 DB |
| 数据层 | 保留 SQLite，单实例 | 避免同时迁移业务；接受短时部署停机 |
| ingress | 非特权 NGINX | 固定代理成熟；必须验证 URI、DNS 与日志行为 |
| 模型 | 首轮没有 | 聚焦托管可靠性，不伪装模板为推理 |
| 通用接入 | 独立后续契约 | 保留旧流程，避免把多个接入方塞进单消费状态 |
| 安全缺口 | 明确现状与后续 gate | 不把平台托管当作 SQLCipher/重放/删除问题已解决 |

RW0 需工程核实：镜像/依赖精确版本、Volume 权限、DNS/listener、平台日志与配额。只有核实结果实质改变已认可范围、预算影响或安全合同，才提交具体变更供用户裁决；不重复询问已经认可的架构方向。

## 13. 参考

核对日期：2026-11-04。平台文档支持事实判断，运行时仍需项目测试。

- [Railway 私网机制与新旧环境 DNS](https://docs.railway.com/networking/private-networking/how-it-works)
- [Railway 监听/客户端配置](https://docs.railway.com/networking/private-networking/library-configuration)
- [Volumes](https://docs.railway.com/volumes/reference)、[Pre-deploy](https://docs.railway.com/deployments/pre-deploy-command)、[Healthchecks](https://docs.railway.com/deployments/healthchecks)
- [Deployment teardown / draining](https://docs.railway.com/deployments/deployment-teardown)、[Variables](https://docs.railway.com/variables)、[Tracing](https://docs.railway.com/observability/tracing)
- [NGINX proxy_pass 与缓冲行为](https://nginx.org/en/docs/http/ngx_http_proxy_module.html#proxy_pass)
- [NGINX 非特权镜像](https://github.com/nginx/docker-nginx-unprivileged)
- [既有实现假设](../ASSUMPTIONS.md)、[既有 schema](../contracts/schema_contract_v1.sql)、[schema v2](../contracts/schema_contract_v2.sql)
