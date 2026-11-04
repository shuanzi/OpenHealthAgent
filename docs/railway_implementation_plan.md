# Railway 实现方案与验收矩阵

> 用户最新停点：完成 D0–D2 文档整理后汇报，等待确认再开始 Railway 实施，D3 暂缓。本文的技术步骤是后续执行参考；具体边界见 [决策补充](decisions/0001-railway-post-p6-scope.md)。

日期：2026-11-04。文档用途：已认可方向的目标设计/实现参考。执行状态只在 [STATUS](STATUS.md)维护。

本文基于用户已认可的 [部署方案](railway_deployment_plan.md) 与 [详细技术设计](railway_technical_design.md)，说明将如何实现。本文中的新增目录、字段、命令与测试 ID 都是规划，不代表文件/能力已存在或测试已通过。实现状态和已执行结果统一见 STATUS；本文不维护另一份执行进度。

## 1. 交付边界

首轮 RW0 → RW1 → RW2 使用合成数据，部署 3 服务＋1 Volume，验证真实 HTTPS、存储、报告、审计和故障恢复；没有模型调用。RW2 结束后汇报，后续包另行进入。

本轮不修改业务 API/DB schema、实现通用接入或生产加密、不配置真实设备、不发布 Beta。技术文档记录现有缺口，避免在实施中把“部署适配”扩大成未经讨论的产品变更。

## 2. 建议文件布局

```text
deployment/railway/                   # 规划新增
  README.md
  ingress/
    Dockerfile
    nginx.conf.template
    entrypoint.sh
    railway.json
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
contracts/post_p6_railway_synthetic.md
mvp_task_package/contracts/post_p6_railway_synthetic.md
scripts/railway_core_check.py
scripts/railway_synthetic_check.py
scripts/test_railway_acceptance.py
docs/deployment/railway_baseline.md
docs/deployment/railway_synthetic_acceptance.md
```

目录按服务划分，是为了让 Railway 从同一仓库构建三个不同镜像。构建 context 使用 repo root；不要把 root directory 缩到 Python 包后丢失 contracts。railway.json 只存支持的非敏感字段，不保存 cloud key、资源 ID 或真实域名。

若 MC1 已有可复用文件，RW0 先核实归属、版本和测试结果，再复用；不为了匹配此目录树机械搬动已验证代码。

## 3. 修改点与职责

| 文件/模块 | 首轮修改意图 | 必须保持 |
| --- | --- | --- |
| server config.py | 新增显式 railway-synthetic profile 与路径/配置校验 | 普通本地默认和 production 明文拒绝 |
| server app.py | 私有 readiness、云 profile 的管理/文档路由禁用、必要日志配置 | 既有 HMAC/业务返回与本地诊断用法 |
| server database.py | 仅在确有需要时支持启动检查/脱敏状态读取 | schema v2、已有迁移与 SQLCipher fail closed |
| client.mjs | 精确 Railway origin、禁重定向、静态错误类别 | 本地 host allowlist 默认、token 验证 |
| worker bin/events | SIGTERM、启动/瞬态重试、日志去标识 | 单次轮询不重入、事件幂等与 ack 前置 |
| deployment/railway | Dockerfile、逐服务配置、入口模板与挂载检查 | 无密钥/数据进入镜像，非 root 应用进程 |
| scripts / Makefile | 本地与远端独立 gate、证据汇总 | 不能把文件存在检查或 mock 计为真实部署 |
| contracts 镜像 | 记录部署例外和入口限制 | 不直接改写原 MVP 契约 |

无必要不改 Swift/HealthKit、聚合算法、数据映射、报告模板和 native plugin。若真实部署暴露这些模块的具体缺陷，只修与首轮验收直接相关的问题并补聚焦测试。

## 4. RW0：合同与平台基线

### 输入

当前代码与已有测试、部署/技术方案、已认可首轮范围、已连接的 Railway workspace。账号与配额仍需事实核对，历史“0 项目”不代替实施当日状态。

### 工作顺序

1. 固定本轮基线，核实其他 worktree 可复用产物；保留已有改动。
2. 形成 post-P6 合成部署合同，列出与本地模式不同的托管、入口、secret 和日志边界，维护镜像一致。
3. 核实 Railway 套餐、费用范围、区域、平台 DNS/Volume/UID 行为和 image 来源；锁定 Python runtime 依赖与镜像版本输入。
4. 明确哪些限制可由平台配置实现，哪些靠应用/测试验证；特别记录出站隔离未获证实，首轮不需要模型执行器。
5. 运行适用基线检查，记录命令与结果，不把缺少 iOS 工具链验证计作成功。

### 出口

RW1 所需合同、配置、基础镜像和测试输入明确。遇到需要改变预算作用域、长期 root 运行或其他实质边界的问题时，提交具体选择；普通版本 pin 和测试参数由工程判断，不追加形式审批。

## 5. RW1：本地可复现实现

按可独立验证的小步实现：

1. **失败测试先行。** 写 profile/凭据/挂载拒绝、私有 origin/redirect、入口方法/路径/HMAC 保真和日志 canary 测试。
2. **server 镜像与启动。** 提取并锁定 runtime 依赖，保留 schema 路径；挂载检查 → 配置检查 → exec Uvicorn → lifespan 初始化 → readiness。
3. **worker 适配。** 精确 origin、默认 redirect 拒绝、脱敏错误、SIGTERM 和有限间隔重试；确认镜像运行路径没有模型 host/SDK。
4. **ingress。** 模板输入限制、运行期 DNS 更新、method/raw-path 白名单、限流/限体积/超时、无缓存与日志泄漏。
5. **真实容器组合。** 合成驱动经 ingress 发签名请求，worker 经内部 API 完成 report/ack；用独占测试卷验证 restart 和持久化。
6. **回归与交付。** 执行 test matrix、相关现有测试，输出 manifest 和本地 gate；不在本包创建云资源。

新增两个检查入口：

- `make railway-core-check`：构建/启动本地隔离测试容器，执行真实 HTTP/worker/DB 验证。只管理本次创建且标记明确的测试资源。
- `make railway-synthetic-check`：针对显式指定的 Railway synthetic 环境验证；不会隐式创建、删除或部署资源。故障演练使用显式操作模式和精确资源范围。

这两个入口在实现前均不存在。远端验证凭据从受控环境读取，不作为命令行参数；失败输出经过 canary 检查，不回显远端敏感响应。

## 6. RW2：Railway 部署与业务验证

1. 按已认可的配置默认值准备独立 synthetic 项目。部署前核实 workspace 预算是否影响其他服务；不因认可方案就忽略实施时新增的外部影响。
2. 创建 server＋Volume 和必要变量，固定 source commit/image；记录部署状态和 readiness，不复制任何个人 DB/Inbox。
3. 创建 worker，验证私有 DNS、server token 和脱敏轮询状态。
4. 创建 ingress 和平台域名，验证 HTTPS 与仅有的公网路由。
5. 从测试客户端发真实合成请求；内部报告和审计通过受控平台命令核验。不要为了验证临时公开 OpenClaw/admin 路由。
6. 在指定 synthetic 环境执行故障矩阵，记录失联开始/恢复、backlog、报告与批次计数，不只截图平台状态。
7. 演练 schema 兼容代码回滚；无法取得旧镜像时必须用明确来源重建并标注差异，不自动把它称为原 digest 回滚。
8. 汇总用量、配置 readback、业务证据和风险；保留环境供用户复核，说明持续成本和停止方法。RW2 完成即停点。

report 已提交但 ack 丢失的远端场景，可先停止正常 worker，通过受控私网命令使用同一包的工具完成 event claim/context/report，故意不发送 ack，再启动正常 worker，等待 lease 到期并验证恢复。这样不需要公开故障注入 API，也不依赖人为抢在两个 HTTP 请求之间终止进程。只操作明确的 synthetic 事件。

服务源连接、staged changes commit、配置引发的重部署都属于实施动作。技术文档阶段不调用这些动作。

## 7. 验收矩阵

“本地”指真实隔离容器；“远端”指指定 Railway synthetic 环境。单元/mock 测试可以辅助失败定位，但不能替代标为远端的验收。

| ID | 场景 | 验证结果 | 层级 |
| --- | --- | --- | --- |
| T01 | 缺少 secret/profile、production 明文 | 启动/请求拒绝，无示例凭据 fallback | 单元＋本地 |
| T02 | 缺 Volume、不可写、路径逃逸 | 不 ready，不在临时层创建健康库 | 本地＋远端 |
| T03 | 私有 DNS、端口、监听 | ingress/worker 可达 server；重部署后重新解析 | 本地＋远端 |
| T04 | 公网路由矩阵 | 只有获准方法/路径；docs/admin/OpenClaw/raw 文件均拒绝 | 本地＋远端 |
| T05 | 编码路径、query 变形、body 变形 | 不绕过路由；签名不匹配拒绝；合法签名经过代理成功 | 单元＋本地＋远端 |
| T06 | 错设备/错 secret/过期签名/同进程重放 | 401，且无未经授权事实写入 | 本地＋远端 |
| T07 | server 重启后的同 batch 重试 | 不重复写事实；不将进程内 ReplayGuard 宣称为持久化防重放 | 本地＋远端 |
| T08 | 同 batch 改 payload | 409，原结果不被覆盖 | 本地＋远端 |
| T09 | 请求 >1 MiB、burst 超限、慢请求 | 413/429/超时，无无限排队 | 本地＋远端 |
| T10 | 正常 ingest → summary → report → ack/audit | 实际 DB/派生结果存在，且 event 最终 consumed | 本地＋远端 |
| T11 | partial authorization、删除 fixture | 聚合/质量更新；不得按数据缺失推断真实授权 | 本地＋远端 |
| T12 | worker 停止后重新启动 | backlog 保留并收敛，事件不会静默丢失 | 本地＋远端 |
| T13 | report 已提交而 ack 失败/进程终止 | stable request ID 恢复，无重复 insight | 单元＋本地；远端需受控故障证据 |
| T14 | 文件物化失败/数据库写入失败 | 不伪造报告成功或 ack；按既有恢复语义处理 | 单元＋本地 |
| T15 | 远端重启/重部署/兼容回滚 | 同卷持久化与业务一致，无 schema 降级 | 远端 |
| T16 | 错 worker token/非允许 origin/redirect | 发请求前或 server 鉴权时拒绝，秘密不随跳转泄漏 | 单元＋本地；远端 token 验证 |
| T17 | SIGTERM/强制中断 | 不再领取新事件；未完成事件可恢复 | 本地＋远端 |
| T18 | 合成 payload/标识/secret canary | 应用日志、可访问平台日志、镜像/config 输出无泄漏 | 本地＋远端 |
| T19 | 禁止模型调用 | 拓扑无模型进程/Provider 配置，调用路径和拦截测试无模型请求 | 本地＋远端配置/运行证据 |
| T20 | server 无 DB 访问能力时探针 | readiness 失败；不能只因 healthz/进程存在判成功 | 本地＋远端 |
| T21 | 相同依赖/源码重新构建 | 版本输入可追溯；无浮动依赖和 secret 进入镜像 | 构建 |
| T22 | 预算、域名、端口、trace/CDN/备份配置 | readback 与批准配置一致，作用域清楚 | 远端 |

合成数据仍使用协议要求的 `source=healthkit`，不能为标记 synthetic 擅自改变契约枚举。合成身份由隔离环境、凭据、fixture 来源和验收标签建立；系统不能从数值内容可靠辨别真假健康数据。

## 8. 回归命令与失败处理

已有入口：

```sh
make contract-mirrors
python3 -m pytest services/health-server/tests
npm --prefix packages/openclaw-health test
npm --prefix packages/openclaw-health run check
python3 scripts/p4_acceptance.py
python3 scripts/p6_e2e.py
make p6-check
```

修改 native plugin 加载行为时运行相应 runtime check；完整 `make test` 涉及 iOS 工具链，缺少或不可用的设备/runtime 单列，不冒充测试通过。server/container 的合成验收不以真机可用为前置。

失败时先定位到入口、鉴权、网络、存储、聚合、worker 或平台配置；不为通过测试取消 host allowlist、关闭签名、放开公网管理 API、允许 production plaintext 或伪造 ack。修复后只复测受影响层及相关回归，避免无变化的无限全量测试。

## 9. 交付证据格式

报告只提交脱敏字段：

```text
source_commit / image_digest / config_hash / schema_version
logical_environment = railway-synthetic
test_id / result = PASS | FAIL | NOT_RUN
started_at / finished_at / relevant_counts
failure_category / limitation / next_action
execution_kind = deterministic_template
model_request_count = 0
evidence_method / observation_limit
```

模型计数必须与 evidence_method 绑定，不能在观测缺失时硬填 0 作为证明。账号、资源 ID、真实私有端点、device ID、payload、secret 不进入 Git；确需操作的标识通过受控本地/平台记录管理。

每个包仍报告：完成内容、变更文件、测试命令、测试结果、未完成项、验收是否满足、是否触碰禁止范围。工作包执行状态与设计完成状态分开。

## 10. 实施前需要核实的事实

| 项目 | 负责处理的阶段 | 是否需要重新询问用户 |
| --- | --- | --- |
| 镜像/依赖精确版本及 amd64 兼容 | RW0/RW1 | 常规 pin 与测试由工程处理 |
| Volume UID/权限和 DNS/listener | RW0/RW2 | 仅实质改变安全合同才裁决 |
| 套餐与已认可预算作用域 | RW0/RW2 | 已认可参数不重复确认；新增外部影响需说明 |
| 其他 worktree 已有实现和测试 | RW0 | 只读核实后选择性复用，保留用户改动 |
| 真实数据 driver/密钥/删除/平台保留 | RW4 | 后续独立合同，首轮不进入 |
| 第二接入端与通用 API | RW3 | 后续确认，首轮不进入 |
| 模型用途/Provider/出口控制 | RW5 | 后续确认，首轮不进入 |

本技术文档完成后可直接用于后续实施交接；不会重新要求用户确认“是否用 Railway”“是否只用合成数据”等已经明确的选择。
