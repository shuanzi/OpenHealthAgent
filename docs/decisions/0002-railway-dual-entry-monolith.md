# ADR 0002：health-server 单体双入口与独立 worker

> 后续部署目标在明确范围内由 [0005 密文中转＋Mac 本地处理](0005-railway-ciphertext-relay-mac.md)替代；本决定保留原适用范围和历史依据，不以新路线回填旧方案验收。当前停点见 [STATUS](../STATUS.md)。

记录日期：2026-11-04。决策状态：`ACCEPTED`。来源为用户明确要求：“将技术方案和工作包更新为 health-server 单体双入口＋独立 worker 的部署方式，明确公网与私网边界及验收要求。先更新文档，暂不开始 Railway 实施”。执行状态只在 [STATUS](../STATUS.md)维护。

## 范围与取舍

本决策在 [ADR 0001](0001-railway-post-p6-scope.md)的全云、合成数据、零模型调用范围内，替代原部署方案的“独立 NGINX ingress＋私有 health-server＋worker”拓扑。原本地 confirmed、P0–P6 合同和历史验收保留；D0–D2 已合并，D3 仍暂缓。

目标为两个 Railway 服务和一个 server 独占 Volume：health-server 是一个镜像、一个部署单元、一个 Python 进程，提供公共/内部两个独立注册路由的入口；Node worker 独立部署，通过私网 API 工作，不挂载 DB。两个入口复用业务代码、配置与生命周期，不通过进程内 HTTP 代理转发。

这样减少一个服务及其代理配置、内部转发和发布协调，但公共请求与数据处理共享进程资源和秘密。双入口仅建立暴露边界，不等于独立进程/容器隔离；SQLCipher、真实数据、模型和通用接入仍按后续工作包处理。

## 必须维持的边界

- 公网域名仅映射公共监听；只提供最小 healthz 和既有 mobile ingest/sync-status。内部 API 不能通过正确 token、Host 或 forwarded header 在公网入口被激活。
- 内部监听不配置任何公网域名/TCP proxy；只提供最小 readyz 和 token 保护的 worker API，不提供 mobile。worker 无入站服务，私网可达不免鉴权。
- 云端两应用都不提供 admin、文件浏览和交互式文档。本地既有入口兼容；不直接把当前完整 app 暴露公网。
- DB/共享鉴权状态只初始化一次；两个监听器都启动才 ready，任一个异常退出则整体停止并恢复，SIGTERM 统一关闭。
- 原 ingress 的方法/原始路径、body/速率/并发/超时、日志与缓存控制迁入公共应用、HTTP 解析层及平台配置。缺少实现证据的控制不得视为平台已经提供；header 期限无法满足时须明确替代控制，不能静默降低门槛。
- 独占卷、单副本、合成凭据、显式 test/plaintext、确定性 worker、零模型调用和 RW2 后汇报停点不变。

端口、运行参数及详细取舍仅在[技术设计](../railway_technical_design.md)维护；步骤和 T01–T26 条件见[实现方案](../railway_implementation_plan.md)，包级验收见[工作包](../../mvp_task_package/post_p6/railway/README.md)。

2026-11-06 补充：根据慢头复测和用户对非业务等待的授权，RW2 合成环境分别验收 Railway Edge 和源站接收请求头的行为。适用范围及计时起点见[运行合同](../../contracts/post_p6_railway_synthetic.md#http-和鉴权)，实测值见[远端验收记录](../deployment/railway_synthetic_acceptance.md#公网请求头的计时与归因)。

## 当前授权与下一步

本次只更新文档和运行文档检查，完成后汇报。没有授权开始 RW0–RW2、创建/配置 Railway 资源、付费或部署；也不授权真实数据、模型请求或发布。用户确认恢复后依次执行 RW0 合同/控制实现核实 → RW1 本地两容器行为验证 → RW2 远端合成验证，后续包另行确认。
