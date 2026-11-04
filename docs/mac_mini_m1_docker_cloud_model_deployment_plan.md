# mac-mini-m1 Docker + 云模型部署方案（尚未实施）

> 2026-11-04 方向更新：用户已认可 Railway 完全替代 Mac mini。当前方案见 [Railway 部署设计](railway_deployment_plan.md) 和 [RW 工作包](../mvp_task_package/post_p6/railway/README.md)，技术文档已补齐、实施未开始。以下保留历史设计，正文中的“批准的执行路径”等表述仅描述原 Mac mini 方案，不能作为新增 Mac mini 部署授权，也不能据此判断并行任务的当前状态。已有代码和证据在集成时另行核实，不自动删除或停止原服务。

## 1. 状态与决策

**状态：方案草案，尚未在目标机实施。** 本文定义受控部署、验证和回滚路径，不是已部署证明、Private Beta、production 或公开发布说明。

2026-10-26 已整理[可执行工作包草案与待确认事项](../mvp_task_package/post_p6/mac_mini_cloud/README.md)。用户要求先审阅计划，确认或调整后再进入实施；工作包创建不代表部署或云模式已经开始。

已评估用户希望直接复用正在运行的 `openclaw-tools-openclaw-1`/`127.0.0.1:18789`。对“云健康调用”这一目标，**不批准复用运行中的共享 Gateway 进程**：

- `--profile` 是 Gateway 进程启动级隔离；单 Gateway 不能同时加载 default 与 `openhealthagent` profile。
- 同一进程没有 per-agent network namespace。现有 `openclaw-tools_default` 具有 unrestricted egress，部署 proxy 不能持续阻断 `health-assistant` 的直连旁路。
- context token、Provider credential、plugin/skill 与 workspace 的共享信任边界尚未闭合；当前 `packages/openclaw-health/README.md` 也禁止把 health package 合并到承载其他 plugin/agent 的 Gateway。

**批准的执行路径**是新建独立 `openclaw-health-gateway` 容器，而不是复用运行进程：

- 保持既有 `openclaw-tools-openclaw-1` 和 `127.0.0.1:18789` 原样；本方案不修改、停止、重建或清理 `openclaw-tools` project。
- 复用已验证的 OpenClaw 2026.6.11、相同已 pin 的 image source/version 和既有运维经验；不继续引用 `openclaw-tools:latest`，也不复用其进程、profile、network、volume、workspace、secret 或 API key。
- 独立 health Gateway 只发布 `127.0.0.1:18790`；它不接入 unrestricted network。不得在既有容器中用 `docker exec`、supervisor 或其他方式启动第二个长期 Gateway。
- 新 OpenHealthAgent Compose project 管理 ARM64 的 `ingress`、`health-server`、`openclaw-health-worker`、`openclaw-health-gateway` 和 `cloud-egress-proxy`。

`shared-Gateway coexistence mode` 可保留为未来 post-P6 研究项，但不是本部署执行路径；本文不包含手工容器网络附着或任何 shared-process credential scope 设计。

云模型仍使用 API key，不在目标机下载或运行本地模型。但当前代码只接受 `ollama/qwen3.5:9b`，要求 Ollama loopback base URL，且 server/OpenAPI 的 `model_profile` 也固定为该值。云模型不是“替换 API key”即可开启：必须先完成独立的 post-P6 explicit cloud-mode 变更。Provider、Model、API base URL 均为 **TBD**，禁止 fallback provider/model。

在 cloud mode、最小上下文合同、TLS、审计、SQLCipher 和 release gates 未闭合前，可以部署 core 做合成数据 smoke；不得把真实健康 context 发送到云端。

## 2. 范围与非目标

### 范围

- mac-mini-m1 上 ARM64 Docker 的独立 OpenHealthAgent 部署。
- iPhone 到 `ingress` 的受信 LAN 数据链路，以及 core 内部的 `health-server:8787` service DNS。
- 独立 health Gateway 与唯一 egress proxy 的分层网络、secret、审计、升级和回滚要求。
- 以已 pin image lineage/version 复用现有 OpenClaw 运行时经验，而不复用现有运行进程。

### 非目标

- 直接复用、接入或改造正在运行的 `openclaw-tools-openclaw-1`；不得执行其 `down`、`down -v`、重建、卷清理或 profile 覆盖。
- 在既有容器内启动第二个长期 Gateway，或向其安装/启用 health plugin。
- 在目标机运行 Ollama 或下载本地模型。
- 本文不实现 P6、cloud mode、Compose/Dockerfile 或未来 shared-Gateway coexistence mode。
- 公网暴露、云端 SaaS、多用户、备份/恢复、Redis/NATS/MQTT、第三方健康 skill。
- 诊断、用药建议、治疗方案、紧急判断、自动向第三方分享健康信息。
- 将 raw samples、设备标识、`external_uuid`、完整数据库或 Inbox 文件发送给云模型。

## 3. 目标机实测基线

以下为 **2026-07-19** 的只读盘点快照。地址、端口、镜像和运行时状态会变化；实施前必须重新验证。本文不记录 SSH 用户名、IP、secret 或配置内容。

| 项目 | 实测/状态 |
| --- | --- |
| 主机 | mac-mini-m1；macOS 26.5.2；Apple M1（8 核）；16 GB 内存；约 45 GiB 空闲空间 |
| 主机安全 | FileVault 与 macOS Firewall 已开启 |
| Docker 运行时 | OrbStack 2.2.1；Docker Engine 29.4；Compose 5.1；容器架构为 `linux/arm64` |
| OrbStack 配置 | VM 内存 8 GB；`start_at_login=true`；`docker.expose_ports_to_lan=true`，实际端口暴露仍须从第二台 LAN 设备验证 |
| 已运行容器 | `openclaw-tools-openclaw-1`，运行约 3 天，`restart: unless-stopped` |
| OpenClaw | 2026.6.11 |
| 现有镜像 | 标签 `openclaw-tools:latest`；实际 image ID 为 `sha256:cb1534…ef604`；`latest` 不可复现，实施前必须记录并 pin 实际 registry digest |
| 现有端口 | 仅发布 `127.0.0.1:18789->18789`；`8787`、`8788`、`18790` 当前无 listener |
| 健康监测 | 现有 OpenClaw 容器没有 Docker healthcheck，属于待补监控项 |
| 现有网络 | 仅 `openclaw-tools_default`，bridge、`internal=false`、`attachable=false` |
| 现有 Compose 来源 | project 为 `openclaw-tools`；工作目录为 `/Users/xiquandai/Documents/code/docker_playground/coding_agent_docker`；配置为 `docker-compose.openclaw.yml` |
| 未核查内容 | 未检查 env、secret、日志、mount、profile、plugin 或 agent 配置；不得据此推断其隔离、credential 或 egress 能力 |

`TARGET_LAN_IP` 是部署时复核的非敏感运行参数，不写死到版本库。应设置 DHCP reservation，并在网络变更后重新验证。管理地址不得配置给 iPhone。

## 4. 推荐拓扑与网络边界

```text
受信 Wi-Fi LAN
┌──────────┐  HTTPS / Tailscale HTTPS  ┌───────────────────────────┐
│ iPhone   │ ─────────────────────────> │ ingress                  │
│HealthBridge│                           │ TARGET_LAN_IP:8787 only  │
└──────────┘                            └────────────┬──────────────┘
                                                       │
                         openhealthagent_core (internal bridge)
                         ingress + worker + health-server only
                                                       │
                         ┌─────────────────────────────v─────────────────┐
                         │ health-server:8787                            │
                         │ health-server → Gateway: no request path      │
                         └─────────────────────────────┬─────────────────┘
                                                       │
                 openhealthagent_gateway_link (internal bridge)
                     health-server + openclaw-health-gateway only
                                                       │ Gateway → server /api/v1/openclaw/*
                                                       v
                         ┌───────────────────────────────────────────────┐
                         │ openclaw-health-gateway                       │
                         │ 127.0.0.1:18790 only; no direct public egress │
                         └─────────────────────────────┬─────────────────┘
                                                       │
                  openhealthagent_proxy_link (internal bridge)
                    health gateway + cloud-egress-proxy only
                                                       │ CONNECT/SNI host:443 allowlist
                                                       v
                  openhealthagent_egress (non-internal bridge)
                         cloud-egress-proxy only ───────> Cloud API (TBD)

Existing openclaw-tools-openclaw-1 remains separate on openclaw-tools_default
and keeps 127.0.0.1:18789 unchanged. It has no OpenHealthAgent network membership.
```

网络规则：

1. 运维在首次部署前显式创建固定命名的 `openhealthagent_core` internal Docker bridge。Compose 以 `external: true` 引用它，避免 core 网络被 Compose 生命周期删除或重建。
2. `openhealthagent_core` 只有 `ingress`、`openclaw-health-worker`、`health-server`；`health-server` 仅在该网以 `health-server:8787` 提供 service DNS，不发布 host 端口，也绝不加入 `openclaw-tools_default`。
3. `openhealthagent_gateway_link` 为 internal bridge，只允许 `health-server` 与 `openclaw-health-gateway`。调用方向是 Gateway → `health-server` 的 `/api/v1/openclaw/*`；health-server 不调用 Gateway，也不向 Gateway 注入 token。health-server → Gateway 的未认证请求必须失败。
4. `openhealthagent_proxy_link` 为 internal bridge，只允许 health Gateway 与 proxy；`openhealthagent_egress` 为 non-internal bridge，只允许 proxy。health Gateway 不加入 egress 网络，因而没有 direct public egress。
5. ingress 和 worker 不属于 gateway/proxy 网络，不能解析或访问 Gateway/proxy service。health-server 不属于 proxy/egress 网络，不能直连 Cloud API。
6. proxy 使用**不终止、不开解 TLS** 的 CONNECT/SNI `host:443` allowlist。它不得看到 Authorization、API key 或健康 context；精确 base URL/path 的限制由 Gateway/plugin 应用合同和测试执行。不得声称 proxy 能验证 HTTPS path。若 Provider 不支持该模式，停止 cloud health interaction。

## 5. 目标 Compose 组成（待仓库补齐）

仓库当前没有部署用 Dockerfile 或 Compose 文件。新的 OpenHealthAgent Compose project 管理以下 ARM64 服务，且不包含 `openclaw-tools` service、image 或 volume。

| 服务 | 网络与端口 | 持久化与权限 | 职责 |
| --- | --- | --- | --- |
| `ingress` | 仅 `openhealthagent_core`；仅 `${TARGET_LAN_IP}:8787:8787` | 无健康数据卷；只读 rootfs | 路径白名单、请求大小限制、无敏感 access log |
| `health-server` | `openhealthagent_core` + `openhealthagent_gateway_link`；不发布端口 | data 与 Inbox 可写；必要 server secret 单独只读挂载 | 接收、校验、聚合、Outbox；提供 Gateway 只读 API |
| `openclaw-health-worker` | 仅 `openhealthagent_core`；`http://health-server:8787` | 不挂载 DB、Inbox、device secret、Gateway token 或云 API key | 拉取轻事件、生成受控任务、ack/recovery |
| `openclaw-health-gateway` | `openhealthagent_gateway_link` + `openhealthagent_proxy_link`；仅 `127.0.0.1:18790` | 专用 workspace、Gateway→server context-token、Provider key 分别只读挂载 | 专用 `health-assistant`、allowlisted health tools/skills、output/audit gate；唯一经 proxy 的 cloud 调用方 |
| `cloud-egress-proxy` | `openhealthagent_proxy_link` + `openhealthagent_egress`；不发布 host 端口 | 不挂载健康数据、Gateway token 或 Provider key | 不解密 TLS 的 CONNECT/SNI host:443 allowlist 唯一出口 |

除 `openhealthagent_core` 使用预创建的 `external: true` 网络外，其余网络由该 Compose project 用固定 `name` 管理：`openhealthagent_gateway_link`、`openhealthagent_proxy_link` 必须 `internal: true`，`openhealthagent_egress` 必须为 non-internal。任何服务不得额外附着默认或宽泛 egress 网络。

`ingress` 只放行 `/healthz`、`/api/v1/mobile/ingest-batch`、`/api/v1/mobile/sync-status`，并拒绝未允许路径、HTTP method 与超限 body；`health-server` 负责 HMAC 校验并拒绝失败请求。不得为排障暴露 server 全部路由。

所有新容器的基线为非 root 用户、`read_only: true`、`cap_drop: [ALL]`、`no-new-privileges`、仅必要 tmpfs、日志轮转、资源上限和 `restart: unless-stopped`。数据卷与 secret 例外必须逐项说明。Compose `environment` 只能包含非敏感运行参数。

## 6. 数据路径与 secret/API key 管理

建议在目标机使用下列 OpenHealthAgent 专用目录（均为规划路径，尚未创建）：

```text
~/Library/Application Support/OpenHealthAgent/
├── data/                 # SQLite DB、WAL、SHM
├── inbox/                # 派生 Inbox 文件
├── secrets/              # 仅本方案 secret；目录 0700，文件 0600
├── images/               # 已验证镜像清单与 digest 记录，不存健康数据
└── compose/              # 已审核 Compose 与非敏感配置
```

`data/`、`inbox/` 与 `secrets/` 必须在启动前由部署账户创建并检查属主/权限。device secret、Gateway→server context-token、Provider key、未来 SQLCipher 数据库密钥不得置于 `.env`、Docker build arg、Compose `environment`、`command`、label、镜像层、诊断输出、shell history 或提交记录。

Provider API key 只由独立 `openclaw-health-gateway` 的专用 secret 机制读取；不读取、导出、复制或轮换既有 OpenClaw key，不挂载到 core、worker、ingress 或 proxy，也不进入 Compose `environment`、镜像或日志。若 Gateway runtime 只能从环境变量读取 key，entrypoint 可从只读 secret 文件读取、在容器内部导出后立即 `exec` 主进程；key 会存在于该专用进程环境，因此镜像必须保持最小化、非 root、无调试 shell/工具，且把容器管理员和 Docker socket 持有者纳入信任边界。不得把 key 写进 Compose 配置或启动命令。

Gateway→server context-token 是独立于 Provider key 的最小权限凭据，只提供给 health Gateway 作为入站认证凭据；server 只验证入站请求，不向 Gateway 回传或注入 token，也不调用 Gateway。server、Gateway、proxy 的权限和日志策略都必须拒绝 secret 回显。宿主机管理员和 Docker socket 持有者仍是高权限信任边界；本方案不声称可对其隐藏 secret。

实施前必须验证 `docker inspect`、`docker compose config`、镜像 history、stdout/stderr、日志和持久化证据不包含 key、token 或健康 payload。API key 轮换、吊销和失败恢复必须保持 fail-closed；具体命令须在所选 Provider/Gateway secret 机制确认后编写。

## 7. 镜像、版本与配置追溯

- 所有新镜像必须为 `linux/arm64`，从经审核 commit 构建或拉取。
- `openclaw-tools:latest` 是可变标签，当前 image ID 不等同于可复现来源。实施前必须记录现有运行镜像的 OpenClaw 版本、image ID、Compose 配置 hash 和实际 `RepoDigest`；若本地构建镜像没有 `RepoDigest`，须审计其 Dockerfile/source 后重新构建并发布可 pin 的不可变 digest，不能把本机 image ID 当作跨机器发布引用。
- `openclaw-health-gateway` 必须复用同一已验证、已 pin 的 image source/version lineage；不得以 `latest` 或 image ID 代替 immutable digest。
- 新 core、Gateway 与 proxy 基础镜像都 pin 到不可变 digest；写入 OCI revision/source label，并在 `images/` 保存 release manifest（Git commit、Compose hash、镜像 digest、部署时间、操作者）。manifest 不含 secret。
- 在开发机或 CI 构建并验证新镜像，再传至目标机；目标机不从未审查的工作树临时构建。
- 启动前执行 `docker compose ... config --quiet`；启动后记录 service 网络成员、image digest、应用健康检查和端口监听。既有 OpenClaw 没有 Docker healthcheck，须补充独立、脱敏的存活/就绪监控；容器 `running` 不是健康证明。

## 8. 实施前必须补齐的仓库缺口

以下工作尚未实施，属于执行本方案的前置条件：

1. 新增并审核 ingress、health-server、worker、独立 health Gateway 与 CONNECT/SNI proxy 的 ARM64 Dockerfile、`.dockerignore`、Compose 和启动入口。
2. 为移动端入口实现 ingress 路径白名单、请求限制、TLS/Tailscale HTTPS 前置与无敏感日志策略。
3. 为四层网络、持久化目录、secret 文件、容器 hardening、应用健康检查和资源限额提供可验证配置。
4. 为 Docker 环境补充 core E2E、容器重启 recovery、LAN/loopback、network isolation、directionality、secret-leak、proxy bypass 和 TLS non-interception 负向测试。
5. 完成独立 post-P6 cloud-mode 设计与实现：显式开关、单一 Provider/Model/Base URL allowlist、固定无 fallback、更新 `model_profile` 合同、cloud 调用审计、错误脱敏和用户可见数据范围说明。不得放宽任意 `model_profile`。
6. 新增版本化最小云上下文合同（建议 `contracts/cloud_context_minimized_v1.schema.json`）：逐字段限定允许字段、时间范围、粒度、最大条数/字节数、脱敏规则和禁止字段，并配套正向 fixture、越界字段与超限负向测试。合同完成前不得向 Provider 发送健康 context。
7. 验证 Provider 可通过不解密 TLS 的 CONNECT/SNI `host:443` proxy 使用；Gateway/plugin 合同必须限制精确 base URL/path。Provider 不支持时停止，不以 TLS interception 替代。
8. 完成 Provider 的数据保留、训练使用、地域/跨境、子处理者、API 安全、请求删除/撤回能力和删除政策复核，并同步隐私材料。
9. 本部署版本必须声明“不包含数据库 schema migration”。若后续实现需要迁移，因 MVP 不提供备份/恢复，必须停止部署并另行批准迁移与恢复方案。
10. shared-Gateway coexistence mode 如继续研究，必须独立处理 README 当前隔离约束、进程级 profile、per-agent network/credential 与既有 agent/plugin 回归；它不阻塞本独立 Gateway 方案，也不得替代本方案的网络控制。

第 5 至 9 项不属于普通部署配置；未完成前，本文只可用于合成数据 core smoke，不可发送真实健康数据或启用云模型调用。

## 9. 分阶段部署步骤

### 阶段 A：实施前确认

1. 只读复核目标机基线、`TARGET_LAN_IP`、DHCP reservation、Firewall、Docker/ARM64、既有 `127.0.0.1:18789`、计划使用的 `127.0.0.1:18790`、端口监听和既有 `openclaw-tools` 容器状态；不读取 secret 值。
2. 记录现有 OpenClaw 的版本、image ID 和 `RepoDigest`；若无 `RepoDigest`，从经审核 source 重建并发布不可变 digest。`latest` 和本机 image ID 都不可直接作为 Gateway lineage 部署依据。
3. 若只执行阶段 B 合成数据 core smoke，Provider、Model 与 API base URL 可保持 **TBD**；若计划进入阶段 C/D，必须先确认这些配置、数据处理政策与 LAN TLS/Tailscale HTTPS。
4. post-P6 cloud mode、最小上下文合同与审计是阶段 C/D 前置。SQLCipher 与其余 release gate 未闭合时，不得将 smoke 扩大为真实数据或 Private Beta。
5. 不得执行 `openclaw-tools` 的 `down`、`down -v`，不得覆盖其 default profile、既有 plugin、agent、workspace、secret 或网络。

### 阶段 B：core 部署（合成 smoke）

1. 创建规划目录与最小权限，安全写入仅供 core 的 device/context 等 secret；不迁入 fixture、示例 secret 或测试健康数据。
2. 由运维显式创建固定 core internal bridge：`docker network create --driver bridge --internal openhealthagent_core`。确认 Compose 以 `external: true` 引用它，并校验其余三层网络配置。
3. 部署已审核的 Compose，先启动 `ingress`、`health-server`、worker；Gateway/proxy 在 cloud gate 未通过时不配置 Provider key，也不执行云健康调用。
4. 确认 host 仅新增 `${TARGET_LAN_IP}:8787`；`health-server` 没有 published port，不属于 `openclaw-tools_default`。
5. 用 `/healthz`、合成数据、service DNS 和网络拒绝探针验证 core。真实 HealthKit 数据必须等待可信 TLS 或 Tailscale HTTPS；HTTP 只可用于不含健康数据的网络探针。

### 阶段 C：独立 health Gateway 与 proxy 部署（条件变更）

1. 只有第 8 节第 1 至 7 项、Gateway image lineage pin 和专用 secret 机制均通过后，才构建/启动 `openclaw-health-gateway` 与 proxy。
2. 以已 pin 的同源 OpenClaw image/version 创建独立 Gateway，绑定专用 profile/workspace/secret；只发布 `127.0.0.1:18790`，不附着现有容器的 network、volume 或 secret。
3. 验证网络成员严格符合第 4 节：Gateway 仅可到 server/proxy，proxy 是唯一 egress 成员；不得手工连接任何服务到 `openclaw-tools_default` 或既有容器。
4. 验证 Gateway → `health-server` 的 authenticated `/api/v1/openclaw/*` 路径，且 health-server → Gateway 的未认证请求、worker/ingress 解析或访问 Gateway、Gateway 直连公网均失败。
5. 不得在既有容器中 `docker exec` 启动第二长期 Gateway；既有 `127.0.0.1:18789` 必须保持原样。

### 阶段 D：云模型健康交互（条件启用）

1. 再次确认 cloud mode、Provider/Model/Base URL、最小上下文合同、隐私审批和 API key secret mechanism 都已从 **TBD** 变为已批准、可验证配置。
2. 验证 Provider key 仅在独立 health Gateway 的 secret scope 内，core、proxy、既有 OpenClaw 和非健康 agent 均不可读取；不得读取或复制既有 key。
3. 使用 CONNECT/SNI host:443、DNS、IP、第二域名、非 TLS、直连与 proxy bypass 负向探针证明 Gateway 只能经 proxy 出站；不得以 proxy 看见或校验 HTTPS path 为前提。
4. 仅在全部探针通过的单次受控会话中，按固定最小上下文合同执行 context → Today Brief → audit 验证；任一失败立即阻断发送与输出，不降级到未批准 provider/model。

### 阶段 E：记录与交接

1. 保存脱敏 deployment manifest、网络成员、端口、应用健康检查、E2E、directionality、回归与负向探针证据。
2. 运行状态最多标记为 **Internal Alpha**；通过 core smoke、image lineage reuse 或云 API 连通性均不等同于 Private Beta/production ready。

## 10. 验收与负向探针

### 正向验收

- Compose config、ARM64 digest、固定网络成员、应用健康检查、重启 recovery 和 host 端口符合第 5 节；`health-server` 可由 worker 通过 `health-server:8787` 访问，且不属于 `openclaw-tools_default`。
- iPhone → ingress → server 的签名 ingest、重复 batch、删除样本、部分授权和同步状态符合既有 E2E 合同。
- worker 能生成受控任务、写审计并 ack；重启后 Outbox recovery 正常；日志不含健康 payload。
- 独立 health Gateway 保持专用 health-assistant、tool/skill allowlist、无 fallback、专用 workspace 与 output/audit gate。Gateway → server 的授权只读调用成功，server 不存在到 Gateway 的业务调用。
- 仅在 cloud gate 通过后：唯一已批准 Provider/Model/Base URL 的请求符合最小上下文合同，且只能经不解密 TLS 的 proxy 出站；health tool、cloud 调用状态和 insight 均进入 audit。
- 既有 `openclaw-tools-openclaw-1` 保持 `127.0.0.1:18789`、原 image/process/network 和既有 agent/plugin 行为，不参与健康数据处理。

### 必做负向探针

- 从同一 Wi-Fi 第二台设备访问 admin、诊断、OpenClaw 或 ingress 未放行路径必须失败；从非预期地址访问 core 服务必须失败。
- `health-server` 的 direct host/LAN 访问及它加入 `openclaw-tools_default` 必须失败或被部署检查阻止；只有 ingress 发布 `${TARGET_LAN_IP}:8787`。
- ingress/worker 无法解析或访问 Gateway/proxy；health-server 无法访问 proxy/egress；Gateway 无法加入 egress、直连 provider 或其他公网地址。
- Gateway → `health-server` 缺失/失效 context-token 必须失败；health-server → Gateway 的未认证请求必须失败。不得以反向回调或 server 注入 token 绕过此方向约束。
- 缺失/失效 API key、未确认 Provider/Model/Base URL、未显式开启 cloud mode、无最小上下文合同、fallback 配置或非 allowlist endpoint 均必须 fail closed，且不发送健康 context。
- proxy 仅允许 CONNECT/SNI 的 approved `host:443`；第二域名、IP、非 443、非 TLS、DNS 漂移和直连/bypass 均失败。proxy 日志不得含 Authorization、API key 或健康 context，且验收不得声称其校验 HTTPS path。
- 在 raw samples、device ID、`external_uuid`、数据库路径或 Inbox 内容尝试进入 prompt/context 时，必须在离开主机前被合同或测试拒绝并写入无 payload 的 blocked audit。
- `docker inspect`、`docker compose config`、镜像 history、stdout/stderr、日志收集物和非 Gateway 容器中均不得发现 API key、device secret、context-token 或健康 payload。
- 停止 proxy、云 API 不可用、worker/server/Gateway 重启时，本地数据写入、Outbox、既有 OpenClaw 和诊断保持正确；不得转发到第二 provider 或产生未经审计的用户输出。
- 既有 OpenClaw 无 Docker healthcheck 时，监控必须报告该缺口并以独立、脱敏存活/就绪探针检测；不得把容器 `running` 当作通过依据。

## 11. 运行与运维

- 每次启动前检查磁盘空间、Docker 内存压力、端口监听、四层网络成员、容器状态、应用健康检查和镜像 digest。容量必须结合既有 OpenClaw 负载实测，不预先承诺。
- `openclaw-tools` 保持独立：不得以本项目命令执行其 `down`、`down -v`、重建、卷清理、profile 覆盖或网络变更；不得将 `127.0.0.1:18789` 改为 LAN/public bind。
- 仅从受控 SSH 管理入口操作。不得因排障暴露 server/Gateway 或改变 ingress/Gateway bind；管理参数和 secret 不进入版本库、命令历史或证据包。
- 保留滚动、脱敏应用日志与审计；禁止把 Docker 原始日志、数据库、Inbox、prompt 或 Authorization header 上传到外部工单/telemetry。
- 定期复核 image digest、service 网络成员、`TARGET_LAN_IP`、CONNECT/SNI host allowlist、cloud mode 开关、Gateway bypass 证据以及既有 OpenClaw 无 healthcheck 的监测状态。
- FileVault、Docker Engine 和用户会话状态会影响 `restart: unless-stopped` 的恢复时机；不得承诺无人值守恢复。

## 12. 升级、回滚与删除

### 升级

1. 先在非目标机验证已 pin digest 的新 core、Gateway/proxy 版本、E2E、负向探针和回滚前提。
2. 首个 Docker/cloud 部署版本不得包含数据库 schema migration；发现迁移即停止，转入单独迁移/恢复评审。
3. 记录当前 release manifest，保留当前与上一版的 OpenHealthAgent 镜像及 Compose 配置。
4. 仅更新 OpenHealthAgent core、独立 Gateway 和 proxy；既有 OpenClaw 的升级、镜像更换或 Compose 变更不属于本文部署动作。
5. Gateway image lineage/version 更换时，重新执行网络、secret、directionality、TLS proxy 和 cloud gate 验收。

### 回滚

- 只在上一版本明确兼容当前 schema 时回退 OpenHealthAgent 镜像/Compose；否则停止并升级处置，不承诺数据库降级。
- 禁止使用 `docker compose down -v` 作为 OpenHealthAgent 或既有 OpenClaw 的回滚手段。
- 回滚仅操作 OpenHealthAgent services/networks；不得修改、断开、重建或清理 `openclaw-tools` 容器、network、volume、workspace、profile 或 secret。
- 回滚后必须验证 ingress 边界、worker recovery、Gateway directionality、proxy-only egress、审计与 cloud mode fail-closed，不能仅以容器“running”作为成功标准。

### 删除本地数据

MVP 不提供备份/恢复。删除前先停止 OpenHealthAgent 相关容器并保存仅含状态/计数/时间的确认记录。确认明确路径后，只删除 OpenHealthAgent 的 SQLite DB、WAL、SHM、Inbox 与相关 OpenHealthAgent secret；不得删除 `openclaw-tools` 的容器、volume、workspace、profile、network 或 secret。`audit_log` 与数据库同存，删除数据库会同时删除审计记录，不能再声称可追溯。

删除操作应使用经人工核对的明确路径，禁止对工作区、主目录或宽泛目录递归删除。iOS Keychain 目前没有一键清理 UX；需轮换 server secret，并将该缺口保持为 release blocker。文件删除不等同于可证明的物理安全擦除。

## 13. 风险与 release gate

本方案最高发布状态仅为 **Internal Alpha**。以下 gate 未闭合前，不得标记 Private Beta、production ready 或 public release：

- current signed iOS build 真机验证未完成；LAN 真实健康传输的 TLS/Tailscale HTTPS 也未闭合。
- SQLCipher driver/生产加密数据库未实现；当前 `sqlcipher` 配置会 fail closed，不能以 dev/plaintext 替代。
- iOS 一键删除与 Keychain 清理 UX/验证未完成。
- post-P6 cloud mode 的显式同意、最小化上下文、合同、审计、错误脱敏、endpoint allowlist、无 fallback 和 `model_profile` 改造未完成。
- Provider 隐私、数据保留、训练使用、地域/跨境、子处理者、删除和支持流程尚未复核。
- 独立 Gateway 的专用 secret、Gateway→server directionality、四层网络、proxy-only egress、CONNECT/SNI TLS non-interception 和 bypass 负向探针未验证。
- 现有 `openclaw-tools:latest` 未 pin 到实际 digest，不能作为可复现 Gateway lineage 基础；既有 OpenClaw 无 Docker healthcheck 仍是运维监控缺口。
- App Privacy、隐私政策、App Review 材料和发布负责人复核未闭合。

直接复用运行中的 Gateway 已因 profile、network namespace、credential/context-token/plugin 共享与 unrestricted egress 风险被拒绝。未来 shared-Gateway coexistence mode 即使研究成功，也须另行审批；不得改变本方案的独立 Gateway 与 fail-closed 网络边界。

## 14. 待用户确定项

| 项目 | 当前值 | 需要的决定/证据 |
| --- | --- | --- |
| 云模型 Provider | **TBD** | 指定唯一供应商及数据处理政策版本 |
| 云模型 Model | **TBD** | 指定唯一模型 ID；不配置 fallback |
| API base URL | **TBD** | 指定精确 HTTPS base URL/host；path 由 Gateway/plugin 合同限制，不让 proxy 解密验证 |
| 云端数据处理审批 | **TBD** | 确认保留、训练、地域、子处理者和删除政策已复核 |
| LAN 传输保护 | **TBD** | 真实健康同步前确定可信 TLS 或 Tailscale HTTPS |
| 现有 OpenClaw 实际 digest | 未记录 | 记录 `RepoDigest`；若不存在则从经审核 source 重建并发布不可变 digest，不以 `latest` 或 image ID 代替 |
| 独立 Gateway secret 机制 | 未验证 | 确认支持 secret 文件/provider；如主进程只能读 env，则只能在专用容器 entrypoint 内导出并完成泄漏探针 |
| CONNECT/SNI proxy 兼容性 | 未验证 | Provider 必须可用 approved `host:443` 且不需要 TLS interception；否则不启用 |
| shared-Gateway coexistence mode | 研究项，不批准部署 | 另行证明进程、network、credential 与既有 agent/plugin 隔离；不作为本方案替代 |

这些决定、post-P6 变更和 release gates 未闭合前，本文只能作为部署准备与评审依据；不得据此启动云模型调用或对外宣称已完成部署。

## 15. 相关现有依据

- [P6 端到端硬化与发布门槛](../mvp_task_package/phases/P6_e2e_hardening_and_release_gate.md)
- [P6 本地运行与数据删除手册](p6_local_runbook.md)
- [P6 Release Gate Checklist](p6_release_gate_checklist.md)
- [已确认决策：模型隐私、审计与部署边界](../source_decisions/decision_log_v0.7_confirmed.md)
- [当前 API 合同：Today Brief `model_profile`](../contracts/openapi_mvp.yaml)
- [产品计划：显式 cloud mode 的数据最小化与用户控制](../source_decisions/product_plan_v0.7_confirmed.md)
- [OpenClaw health package 当前本地模型与隔离边界](../packages/openclaw-health/README.md)
- [安全护栏合同](../contracts/security_guardrails.md)
- [post-P6 生产安全硬化工作包](../mvp_task_package/post_p6/WP1_production_security_hardening.md)
- [post-P6 Private Beta gate](../mvp_task_package/post_p6/WP2_private_beta_release_candidate_gate.md)
