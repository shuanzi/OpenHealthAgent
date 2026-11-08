# Railway 全云部署方案

> 当前后续目标已改为 [Railway 密文中转＋Mac 本地处理](/docs/decisions/0005-railway-ciphertext-relay-mac.md)，见[新架构](/docs/relay_mac_architecture.md)、[中转协议](/contracts/post_p6_ciphertext_relay.md)与 [RM 工作包](/mvp_task_package/post_p6/relay_mac/README.md)。以下保留原全云方案的技术依据和验收定义；与新拓扑、密钥位置及实施顺序冲突处不再作为后续执行指令。旧安全边界按新决定中明确保留的部分继续生效。

本方案用 Railway 承载长期运行的后端，替代常开 Mac mini。首轮采用 **health-server 单体双入口＋独立 worker**，共两个服务和一个持久卷；先用合成数据验证接收、存储、报告和故障恢复，不调用模型。

本文说明部署选择、首轮范围和推进顺序。实现细节见[技术设计](railway_technical_design.md)，开发步骤与 T01–T26 验收见[实现方案](railway_implementation_plan.md)。这三份文档描述目标，不代表系统已经部署。

> 本文保留 PR #11 确认时的设计及实施顺序。当前工作包状态和已取得的证据见 [STATUS](STATUS.md)。D3 暂缓。

## 1. 部署选择及其影响

Railway 承载 API、健康仓库、聚合计算、事件 Outbox 和报告 worker。生产链路不再依赖 Mac mini 提供网络入口、定时任务或密钥读取服务。开发电脑仍用于开发和测试，iOS 构建仍依赖 Apple 工具链，但无需维持一台常开 Mac 服务端。

入口控制并入 health-server 后，可以减少一个 NGINX 服务以及代理转发、配置和发布协调。公共与内部接口仍通过两个监听端口分开注册，业务代码和数据库初始化则在同一进程内复用。worker 独立部署，继续通过 API 领取事件和提交报告，避免直接共享数据库文件。

这一选择也有代价：公共请求与数据业务共享 CPU、内存、秘密和进程生命周期。双端口区分接口的暴露范围，并不提供独立代理与数据进程之间的故障隔离。原 ingress 的请求限制必须落实到公共应用和 HTTP 服务器，并通过负向测试验收。

全云托管还改变了数据存放位置。未来进入真实数据阶段时，原始健康记录也会存放在 Railway，产品说明必须如实表达这一点。Agent 和模型仍只能读取获准的聚合上下文，不能直接读取原始数据或数据库。

## 2. 首轮架构与访问边界

```mermaid
flowchart LR
    C[合成测试客户端] -->|HTTPS / HMAC| E[Railway Edge]
    E -->|公共入口 8080| S[health-server<br/>单进程 / 两套独立路由]
    W[独立 worker<br/>确定性报告] -->|私网 8787 / token| S
    S --> V[(独占 /data Volume)]
```

| 组成 | 职责 | 访问边界 |
| --- | --- | --- |
| health-server 公共入口 | 接收合成移动端数据、查询同步状态、提供最小就绪检查 | 只有 8080 映射公开 HTTPS 域名；移动端业务接口验证 HMAC |
| health-server 内部入口 | 提供 worker 的事件、聚合上下文、报告、ack 和审计 API | 8787 不配置公开域名或 TCP proxy；内部业务接口仍验证 worker token |
| health-worker | 轮询事件并生成确定性 Today Brief | 无入站 HTTP 服务、无公开入口、无持久卷；仅持有 worker token |
| Volume | 保存数据库及其辅助文件、Outbox、审计和 Inbox | 仅 health-server 挂载，worker 通过 API 访问 |

公共入口首轮只注册三个方法与路径组合：`GET /healthz`、`POST /api/v1/mobile/ingest-batch`、`GET /api/v1/mobile/sync-status`。内部入口不注册 mobile 路由；两个云应用都关闭 admin、文件浏览和交互式 API 文档。即使请求携带正确 worker token，也不能在公共入口访问内部 API。

Railway 域名需要显式映射到公共端口，并回读所有附加域名和 TCP proxy。worker 使用精确的私网 origin，不经公共域名访问 health-server；客户端适配保留原本地默认限制，拒绝任意地址、跳转和事件携带的 URL。完整接口矩阵和配置由[技术设计](railway_technical_design.md)统一维护。

Railway Edge 终止 TLS，服务间流量由平台 WireGuard 私网承载。因此，Railway 属于基础设施信任方。同一环境的服务可以连接两个监听口，私网可达不等于通过应用鉴权，也不证明互联网出站已经封锁。平台能力依据见 [target ports](https://docs.railway.com/networking/domains/working-with-domains#target-ports) 和[私网说明](https://docs.railway.com/networking/private-networking)。

**首轮暂缓启用 Edge Rules。** `synthetic` 环境中的 health-server 使用 Railway Edge 提供的 HTTPS 转发，目标配置为 **0 条启用的自定义规则**。边缘过滤可以让公网扫描流量在抵达应用前被丢弃，但同环境服务仍可从私网直连 8080。首轮只有一个探针和两个签名接口，再维护一份边缘白名单容易误拦部署探针或移动客户端。若后续观察到特定路径的扫描给服务造成压力，再评估针对该流量的规则，并用合成请求验证效果。[Railway Edge Rules](https://docs.railway.com/networking/edge-rules)

## 3. 首轮交付范围

首轮的业务结果是一条可恢复的合成链路：**HTTPS/HMAC 接收 → 聚合与 context → 确定性 Today Brief → report/ack/audit**。验收不仅检查部署状态，还要验证实际数据库结果、事件积压收敛、重复请求、重启和兼容版本回滚。

| 范围 | 首轮安排 |
| --- | --- |
| 数据 | 独立 `synthetic` 环境、全新数据库、专用随机凭据，只加载版本化合成 fixture |
| 存储 | 保留 SQLite 和现有迁移机制；显式 test/plaintext，不增加业务 schema |
| 计算 | 保留聚合和确定性报告；无 Provider key、模型下载、模型 runtime 或 Gateway |
| iOS | 不配对真实 HealthBridge，不访问 HealthKit，不导入个人 DB 或 Inbox |
| 运维 | 单实例部署，接受短暂停机；不增加应用备份/恢复或平台自动备份 |
| 发布 | 用于合成验收，不构成生产就绪、Private Beta 或公开发布 |

合成环境通过凭据、fixture 来源和环境标签建立边界；系统不能按数值自动识别真假健康记录。真实数据之前，SQLCipher、凭据撤销、持久化防重放和删除语义仍需在 RW4/RW6 解决。平台磁盘加密不替代这些条件。

这是独立的 post-P6 部署调整，不是 P7，也不覆盖 v0.7 confirmed 或 P0–P6 的历史验收。HealthKit 只读、wellness/self-management、最小权限、审计及高风险输出拒绝继续适用；不扩展到多用户 SaaS、商业化、诊断、治疗、紧急判断或自动通知第三方。

## 4. 运行与运维原则

部署保留 Python/FastAPI 和现有 Node worker，使用可追溯的 `linux/amd64` 镜像。运行依赖需要精确锁定；每个服务分别配置构建路径、启动命令、端口、资源上限和重启策略。Compose 仅用于本地验证，Railway 使用逐服务配置，不另引入部署框架。

数据库在 Volume 挂载后的应用启动阶段初始化。缺挂载、无权限或初始化失败时，服务不能退回临时库继续运行；Railway pre-deploy 不挂载 Volume，因此不在其中迁移 SQLite。health-server 的两个监听器由一个协调器管理，全部启动并通过数据库检查后才就绪，任一监听异常退出时整体停止。

首轮采用非 root 应用进程，并实际核对 Volume 的 UID 和权限。平台挂载行为不满足时，由 RW0/RW1 明确最小初始化方案；不能无说明地改为长期 root 运行。Docker 的 rootfs、capability 和网络配置是否在 Railway 生效，同样需要实际证据。

测试凭据按服务提供，构建脚本和镜像不得包含密钥或健康数据。Railway sealed variables 可以用于测试配置，但构建和运行进程仍能取得其值；它不等同于 Mac Keychain、外部 KMS 或未来生产数据库密钥方案。

RW4 本轮选择 [Trial＋私有 GitHub 固定提交构建](decisions/0004-rw4-trial-source-build-exception.md)，不升级 Pro、不公开源码或镜像；私有仓库构建与私有 registry 拉取分开判断。此例外仅限合成验收，正式私有固定 digest 镜像与无密钥构建目标保留。具体预算、四服务/两卷及清理范围见[执行准备](deployment/rw4_remote_readiness.md)。

首轮关闭自动休眠、随 push 自动部署、自动镜像升级，以及自定义 telemetry、可选 tracing/自动 instrumentation 和 CDN 缓存。日志保留脱敏状态和计数，检查 secret、payload 和请求 URL 泄漏；平台仍会生成运维日志与元数据，不能承诺零平台日志。具体资源、日志和请求限制统一见技术设计。

Railway healthcheck 只反映部署就绪，不能代替持续业务监控。零模型调用也需要拓扑、配置、可执行路径和拦截测试共同证明，不能仅凭“没有 key”或“账单为 0”判断。现有报告的旧 `model_profile` 标签为兼容保留，不代表实际模型执行。

重部署允许短暂停机，客户端和 worker 依靠幂等恢复。回滚只针对 schema 兼容的代码版本，不等于数据库恢复；不得自动清空 Volume 或降低数据库版本。关闭自动备份也不证明平台没有底层保留副本，RW0 需核对开关与保留说明，真实数据阶段再明确删除边界。

## 5. 实施顺序与后续工作

恢复实施后，按以下顺序推进。当前文档整理不自动启动任何工作包。

| 阶段 | 主要结果 | 进入下一阶段的条件 |
| --- | --- | --- |
| [RW0：平台与合同](../mvp_task_package/post_p6/railway/RW0_platform_and_contract.md) | 明确合成部署合同、平台差异、依赖版本和控制实现 | 必需合同与输入明确；实质差异有处理结论 |
| [RW1：本地打包与验证](../mvp_task_package/post_p6/railway/RW1_core_packaging.md) | 两个镜像、双入口协调器、合成驱动及本地行为证据 | 适用的本地验收通过；不创建云资源 |
| [RW2：远端合成验收](../mvp_task_package/post_p6/railway/RW2_synthetic_deployment.md) | 独立 Railway 环境、真实 HTTPS 链路和故障恢复证据 | 完成后停下汇报，环境保留供复核 |

RW2 合成环境分别验证两段连接：公网侧记录 Railway Edge 对慢请求头的实际行为；应用侧从 8080 接受连接起执行 15 秒硬期限。接受公网慢连接占用 Edge 资源的范围仅限本轮合成验证。[运行合同](../contracts/post_p6_railway_synthetic.md#http-和鉴权)

首轮之后的工作分开确认，避免把云托管、模型调用和真实数据混为同一决定：

| 工作包 | 后续目标与边界 |
| --- | --- |
| RW3 通用接入 | 定义只读 API、Skill、Markdown 与业务 Webhook，保留 OpenClaw 兼容并验证第二接入端。首轮公共路由不提前扩大 |
| RW4 云仓库安全 | 形成 SQLCipher、Linux 密钥、凭据撤销、防重放、删除和平台保留合同；先用合成数据验证 |
| RW5 云模型 | 明确用途、唯一 Provider/Model/endpoint、最小 context、预算、审计和出口控制。原 proxy-only egress 在 Railway 上仍未验证 |
| RW6 真实数据 | 在 RW4 条件满足后验证当前签名 iPhone 和获准小样本。启用模型时还需通过 RW5；托管同意与模型外发同意分开 |

Railway 的部署事件 webhook 不替代健康业务通知，现有接收器也不证明发送链路完成。模型出口控制不能只靠 `HTTP_PROXY` 或私网来证明；不满足原门槛时，先裁决具体替代合同，不自动恢复常开 Mac mini。云版本最多评估受控 Internal Alpha，不能沿用旧 WP2 的本地结论宣称 Beta 就绪。

## 6. 环境、预算与需要确认的变化

以下是原方案的规划默认值，本次仅整理文档，没有刷新账号或价格。实施前由 RW0/RW2 核实实际可用性及外部影响。

| 项目 | 规划默认值或历史快照 |
| --- | --- |
| workspace / 项目 | 当前连接的个人 workspace，新建独立 `openhealthagent` 项目 |
| 环境 / 区域 | `synthetic`，首选新加坡，使用 Railway HTTPS 域名 |
| 套餐价格快照 | 2026-11-04：Hobby 为 $5/月，含 $5 用量，超额按量计费 |
| 用量提醒 | $10 |
| Compute hard limit | $20/月，作用域为 workspace |
| 模型费用 | 首轮为 0 |

RW0 单独核实 Edge Rules 的套餐权益和规则额度。首轮按零条启用规则验收，无需为此升级套餐。服务尚未创建时，将需要从规则编辑器回读的数值留到 RW2。[RW0 平台基线与合同](../mvp_task_package/post_p6/railway/RW0_platform_and_contract.md)

2026-11-04 的账号快照显示当时为 0 个项目；当前套餐、付款能力和配额仍待实施时核实。Compute hard limit 不是项目独立预算，达到上限会影响该 workspace 的 workloads。若出现其他项目或预算影响扩大，应报告具体差异后裁决，不重复询问已认可的 Railway 方向。

部署使用审核过的固定 commit 或不可变镜像。PR 和临时环境不得继承测试凭据或 Volume，服务之间的启动等待由应用重试完成，不依赖 Compose `depends_on`。账号、资源 ID、真实私有端点和凭据不进入仓库。

RW2 交付时说明实际用量、持续成本、停止方式及存储保留影响。验收后保留环境供用户复核，不自动暂停、删除、取消套餐或销毁 Volume。

## 7. 既有路线与资料来源

旧 MC 文档保留为历史输入。MC0 的目标机盘点改由 RW0 平台核实承接；MC1 的容器化产物可以在核实来源和测试后选择性复用；MC2/MC3 的模型与 Gateway 控制归 RW5；MC4 的合成联调归 RW2；MC5、WP1 的真实数据条件由 RW4/RW6 补齐。WP2 仍是本地发布门槛，云版本需另行定义适用条件。

本轮不集成、删除或停止其他 worktree/thread 的工作，也不重新部署或清理 Mac mini。其他分支的完成状态必须按其实际文件和证据核对。

平台资料的历史核对日期为 2026-11-04；这些资料说明能力，不替代项目验收：

- [Compose 与服务映射](https://railway.com/guides/docker-compose)、[镜像与 amd64](https://railway.com/guides/private-container-registry)。
- [公网](https://docs.railway.com/networking/public-networking)、[私网](https://docs.railway.com/networking/private-networking)、[出站网络](https://docs.railway.com/networking/outbound-networking)。
- [Volume](https://docs.railway.com/volumes/reference)、[pre-deploy](https://docs.railway.com/deployments/pre-deploy-command)、[healthcheck](https://docs.railway.com/deployments/healthchecks)。
- [Variables](https://docs.railway.com/variables)、[Tracing](https://docs.railway.com/observability/tracing)、[区域](https://docs.railway.com/deployments/regions)、[价格](https://docs.railway.com/pricing/plans)、[预算](https://docs.railway.com/pricing/cost-control)。

源码核对基线为 `eb35884`：[client](../packages/openclaw-health/lib/client.mjs)、[worker](../packages/openclaw-health/bin/openclaw-health-worker.mjs)、[database](../services/health-server/health_server/database.py) 和 [API 合同](../contracts/openapi_mvp.yaml)。双入口仍是待实现目标。
