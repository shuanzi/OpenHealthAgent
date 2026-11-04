# Railway 全云部署方案

> 用户最新停点：完成 D0–D2 文档整理后汇报，等待确认再开始 Railway 实施，D3 暂缓。本文的技术步骤是后续执行参考；具体边界见 [决策补充](decisions/0001-railway-post-p6-scope.md)。

日期：2026-11-04。文档用途：已认可方向的目标设计/实现参考。执行状态只在 [STATUS](STATUS.md)维护。

用户已认可由 Railway 完全替代 Mac mini 的方案，并要求补齐技术设计、架构和实现文档。首轮范围为 RW0 → RW1 → RW2，只用合成数据，不调用任何云模型；RW2 完成后汇报。执行进度和当前停点统一见 STATUS，不能将本方案当作部署结果。已经认可的方向和范围保留。

工作包入口：[Railway 工作包与确认事项](../mvp_task_package/post_p6/railway/README.md)。

详细设计：[技术设计与架构](railway_technical_design.md)。实施交接：[实现方案与验收矩阵](railway_implementation_plan.md)。

## 1. 目标和决策边界

长期运行的 API、数据仓库、聚合计算、事件 Outbox 和报告 worker 全部放在 Railway。Mac mini 不再是生产链路、网络入口、密钥存储或定时任务的依赖。开发电脑仍可用于开发与测试，iOS 构建仍需要相应 Apple 工具链；这不等于保留一台常开 Mac 服务端。

这是独立的 post-P6 部署方向变更，不是 P7，不覆盖 v0.7 confirmed 或 P0–P6 的历史验收。部署位置变化与模型调用分开批准：

| 项目 | 已明确的方向 | 尚未授权的执行 |
| --- | --- | --- |
| 后端位置 | Railway 完全替代 Mac mini，方案已认可 | 文档整理后须等待用户确认再实施，不重复询问既定方向 |
| 首轮数据 | 仅仓库中的可追溯合成 fixture | 真实 HealthKit 上传、导入现有个人数据库 |
| 首轮计算 | 聚合、确定性 Today Brief、ack/audit | 云模型调用、本地模型下载、Agent Gateway |
| 后续接入 | API、Webhook、通用 Skill 和 Markdown；OpenClaw 为一个接入端 | RW3 的公共契约和实现 |
| 长期真实数据 | 若进入该阶段，健康仓库存放在 Railway | 数据范围、密钥与删除合同须在 RW4/RW6 明确 |

全云后端意味着未来原始健康记录也会由 Railway 承载，不能继续对用户宣称“健康数据仅保留在本机”。原始数据仍不得交给 Agent 或模型；它们只能获得获准的聚合 context。个人专用部署不扩展为多用户 SaaS、商业化或公开发布。

只读 HealthKit、wellness 定位、最小权限、审计、禁止诊断/治疗/紧急判断/自动通知第三方等既有约束继续适用。

## 2. 首轮拓扑

```mermaid
flowchart LR
    T[合成数据测试客户端] -->|HTTPS + HMAC| E[Railway HTTPS Edge]
    E --> I[ingress]
    I -->|私有网络| S[health-server]
    S --> V[(独占 Volume：SQLite / Outbox / Inbox)]
    W[确定性报告 worker] -->|鉴权 API：拉取 / 报告 / ack| S
```

将来 iPhone 使用同一个受控移动端入口；首轮不配对真实 HealthBridge、不访问 HealthKit。

| 服务 | 部署和持久化 | 暴露与凭据 |
| --- | --- | --- |
| `ingress` | 单实例，无 Volume；精确限制方法、路径、请求大小和速率 | 唯一公开域名；不持有 DB、设备 secret 或 worker token |
| `health-server` | 单实例、单应用进程；独占一个挂载到 `/data` 的 Volume | 只走 Railway 私有网络，无 public domain / TCP proxy；验证合成设备 HMAC 和 worker 凭据 |
| `health-worker` | 单实例，使用现有 Node 确定性 worker 的 `--poll` 模式，无持久卷 | 无公网入口；只有 worker 凭据，无 DB 挂载、device secret、Provider key |

首轮只公开 `GET /healthz`、`POST /api/v1/mobile/ingest-batch` 和 `GET /api/v1/mobile/sync-status`。公网 healthz 由 ingress 映射到新增的私有 readiness，检查数据库就绪并仅返回最小状态；现有应用 healthz 本身不查询数据库。除无敏感内容的健康检查外，移动端请求均执行既有 HMAC 验证。admin、OpenClaw、文件目录、交互式 API 文档及其他路径默认不从 ingress 转发。精确路由匹配、编码路径和代理后的 request target 必须测试，不能使用宽泛前缀放行。

服务使用部署记录中确定的私有 DNS 名和端口。当前 worker 只允许 loopback 与 `health-server` 主机名；RW1 须显式支持选定的 Railway 私有 origin，保留默认本地限制，拒绝任意主机、跨 origin 重定向和事件携带的 URL。不通过关闭 allowlist 获得兼容性。

Railway 的公网 TLS 终止后进入平台私网；其私有网络使用 WireGuard。这里不能宣称 iPhone 与应用进程之间存在独立的端到端 TLS，Railway 是基础设施信任方。私网可达不等于鉴权通过，同一环境也不能视为 Docker 的多层隔离网络。

## 3. 首轮存储与合成数据隔离

- Volume 仅由 health-server 使用，DB、WAL/SHM、Outbox、审计及 Inbox 放在明确的 `/data` 子路径。worker 通过 API 访问，不共享数据库文件。
- 使用独立的 `synthetic` 环境、全新数据库和专用随机测试凭据。应用设置为显式 `test + plaintext + allow_plaintext_storage=true`；这是合成测试环境，不是 production。
- 首轮不提供真实设备配对信息、不挂载或上传本机 DB/Inbox、不复制生产凭据。测试驱动只加载版本化合成 fixture；诊断明确标记 synthetic。不能声称能凭数值自动辨别真实健康记录。
- 初始化和现有 schema migration 在持久卷挂载后的应用启动阶段执行，失败则不进入 ready。Railway pre-deploy 容器不挂载 Volume，不能在其中迁移 SQLite。
- 不因平台支持 PostgreSQL 就迁移数据层；首轮沿用现有 SQLite 与显式迁移机制，不新增业务 schema。未来若确需多实例或高可用，再单独评估数据库调整。
- 暂不启用应用备份/恢复或平台自动备份。RW0 核对可配置备份开关及平台保留说明；这不代表平台不存在底层保留副本。真实数据阶段须另外确认删除与保留边界。

Volume 服务无法使用 replicas，重新部署可能短暂停机；客户端和 worker 应依靠幂等重试恢复。代码回滚不等于数据库恢复，首轮仅演练 schema 兼容的版本回滚；不得自动 wipe Volume 或回退数据库版本。

## 4. 首轮运行、密钥与验证

保留 Python/FastAPI 和现有 Node worker；当前 Python runtime 依赖只列了版本下界，部署时须提取并锁定 runtime 依赖。使用可追溯 Dockerfile 与 `linux/amd64` 镜像，按服务配置 Railway 构建路径、启动命令、PORT、资源限制和 restart policy。Compose 可用于开发机测试，Railway 部署使用逐服务配置，不直接运行 Compose，也不引入新的部署框架。

建议首轮初始内存上限：ingress 256 MiB、server 512 MiB、worker 256 MiB，各 1 个副本；这是待 RW1/RW2 实测调整的上限，不是实测用量或平台最低规格。worker 持续轮询，首轮关闭服务自动休眠，验证中记录实际消耗。

专用测试 secret 按服务配置；可使用 Railway sealed variables，但它们仍会提供给构建和运行进程，不能宣称对平台或进程不可见。构建脚本不得读取/输出/写入密钥，镜像不得带凭据。此测试凭据方式不自动决定未来 production DB 密钥方案。

优先非 root 运行，实际验证 Volume 的 UID/权限。若平台挂载行为不满足条件，RW0/RW1 形成具体替代方案；不把长期 root 运行作为无说明的默认修复。Docker 的只读 rootfs、capability 和网络限制不能仅凭配置名称判定已在 Railway 生效。

默认关闭自定义 telemetry、可选 tracing/自动 instrumentation、CDN 缓存和健康 API 的 access payload 日志。Railway 会处理平台运维日志/元数据，不能承诺“零平台日志”；检查应用错误、请求 URL、平台日志等是否暴露 secret 或 payload。保留可审计的状态、计数、时间和逻辑请求 ID。

首轮不设置 Provider key，不启动 Ollama、OpenClaw Gateway 或其他模型 runtime。现有 worker 直接生成确定性 Today Brief，legacy `model_profile` 标签不是模型执行证据；首轮验收明确记录“确定性模板，模型调用为 0”，不冒充推理，也不借此修改报告来源契约。

零模型调用需要由运行拓扑、实际配置、可执行调用路径检查和禁止模型请求的测试共同证明，不能仅以“没有 key”或“费用没增加”判断。也不将测试结果表述为 Railway 已实现全局互联网出口封锁。

Railway healthcheck 是部署就绪检查，不是持续业务监控。验收还要检查数据库响应、报告/audit 状态和 backlog 收敛；不能以 deployment active 或 worker 进程存活作为完成证据。

## 5. 发布、成本和停止

建议使用已连接的个人 workspace，新建独立 `openhealthagent` 项目及 `synthetic` 环境，首选新加坡区域，使用平台 HTTPS 域名。2026-11-04 只读查询显示该 workspace 尚无项目；套餐、付款和配额尚未核实，RW0 在实施前刷新。仓库不保存账号 ID、资源 ID、私有端点或凭据。

首轮使用审核通过的固定 commit 或不可变镜像，关闭随分支 push 自动生产部署和自动镜像升级。PR/临时环境不得继承测试凭据或 Volume；服务分开部署时由应用进行连接重试，不能依赖 Compose `depends_on`。

Hobby 当前为 $5/月，含 $5 资源用量；超出按量结算。已认可方案按 $10 用量提醒、$20/月 Compute hard limit 作为规划默认值，模型费用为 0。此限额是 workspace 范围，触及会停掉该范围的 workloads；执行时须刷新套餐、配额和是否出现其他项目。若影响超出原认可范围，报告具体差异再裁决，不能称为项目独立预算；本段为方案编写时的平台核对，文档整理没有刷新或操作套餐/预算。

部署完成后先保留环境供复核，持续计费事实须在交付中说明。暂停/删除、取消套餐、销毁 Volume 不作为验收后的自动动作。报告提供停止方式和存储保留影响，等待用户决定后续运行或清理。

## 6. 后续能力与真实数据前置

RW3 在合成数据上定义通用只读 Context API、Markdown 和自研 Skill，补齐业务 Webhook 的签名、投递和重试；OpenClaw 保留为一个兼容接入端。Railway 的部署事件 webhook 不替代健康业务事件，已有接收器也不代表 server 发送链路已经实现。

RW4 形成独立的云端存储安全合同：SQLCipher driver、Linux 密钥生命周期、设备凭据撤销、服务端删除、WAL/Inbox/日志与平台副本的保留语义。平台磁盘加密不能代替现有 SQLCipher 验收，sealed variable 也不等同于 Mac Keychain 或外部 KMS。

RW5 再确定模型用途、唯一 Provider/Model/endpoint、最小 context、费用限制、审计、输出验证和出口控制。原 MC3 的“Gateway 只能经 proxy 出站”尚无 Railway 等价证据；设置 HTTP_PROXY 或使用私网不能证明直连被阻断。不能通过删掉旧测试降低门槛。若平台不满足，应在契约实施前明确选择可验证替代控制或调整方案；本计划不自动重新引入常开 Mac mini。

RW6 才涉及当前签名 iPhone 构建和经授权的真实小样本。云仓库 consent 与模型外发 consent 必须分开；即使 RW5 暂不执行，也只有 RW4/RW6 的数据条件满足后才能接收真实数据。若启用模型，还必须先通过 RW5。对外最多评估受控 Internal Alpha，不沿用旧 WP2 的本地模式结论宣称云版本 Beta ready。

## 7. 与既有工作包的对应

| 原工作 | Railway 方向的处理 |
| --- | --- |
| MC0 Mac mini 盘点、LAN/Tailscale | 改为 RW0 平台条件与云部署合同；不再把 Mac mini 可达作为前置 |
| MC1 Core 容器化 | 可复用已验证的源码、镜像和测试思路；RW1 需验证 amd64、平台存储及凭据，不假定其他分支已完成 |
| MC2 云模型合同 | 延后到 RW5，与托管本身分开 |
| MC3 独立 OpenClaw Gateway/四层网络 | 首轮不部署；RW5 先解决等价控制和运行时选择 |
| MC4 合成联调 | RW2 在 Railway 验证，首轮不包含真实 Provider 请求 |
| MC5 个人数据、WP1 | RW4/RW6 补齐云存储与真实设备条件 |
| WP2 Private Beta | 保留历史文档；云版本需要另行形成发布门槛，不在首轮范围 |

旧 MC 文档作为历史设计与可复用工程输入保留，不自动删除或停止其他 worktree/thread 的工作，也不以本分支文件状态推断并行任务的进展。未来集成时核实并选择性复用；不重新部署或清理原 Mac mini 服务。

## 8. 核对依据

以下官方能力于 2026-11-04 查询；RW0 实施时复核会变化的配额、价格、网络和密钥行为。文档支持平台事实，不替代本项目部署验收。

- [Compose 到 Railway 服务的映射](https://railway.com/guides/docker-compose)
- [Docker 镜像与 amd64](https://railway.com/guides/private-container-registry)
- [公网 HTTPS](https://docs.railway.com/networking/public-networking)、[私有网络](https://docs.railway.com/networking/private-networking)、[出站网络](https://docs.railway.com/networking/outbound-networking)
- [Volume 限制](https://docs.railway.com/volumes/reference)、[pre-deploy 无 Volume](https://docs.railway.com/deployments/pre-deploy-command)、[部署健康检查](https://docs.railway.com/deployments/healthchecks)
- [Variables / sealed variables](https://docs.railway.com/variables)、[Tracing](https://docs.railway.com/observability/tracing)
- [区域](https://docs.railway.com/deployments/regions)、[价格](https://docs.railway.com/pricing/plans)、[预算限制](https://docs.railway.com/pricing/cost-control)

代码依据：[当前 client 主机约束](../packages/openclaw-health/lib/client.mjs)、[确定性 worker](../packages/openclaw-health/bin/openclaw-health-worker.mjs)、[数据库初始化及 SQLCipher 占位](../services/health-server/health_server/database.py)、[当前 API](../contracts/openapi_mvp.yaml)。这些依据来自设计分支基线 `9fef15d`，实施前应核对待集成分支的实际状态。
