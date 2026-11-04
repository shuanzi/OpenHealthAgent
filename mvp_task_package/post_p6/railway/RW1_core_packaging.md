# RW1：Core 打包与本地合成验证

执行状态见 [STATUS](../../../docs/STATUS.md)。当前先完成 D0–D2 文档整理并汇报，等待用户确认后才恢复 Railway 实施；包级依赖与验收如下。

实现依据：[服务、接口与存储设计](../../../docs/railway_technical_design.md)和[修改点及 T01–T22 验收矩阵](../../../docs/railway_implementation_plan.md)。采用精确依赖锁定、NGINX 入口和私有 readiness，覆盖已识别的 DNS/URI/日志/重启边界。

## 目标与交付

建议新增 `deployment/railway/`：ingress、health-server、health-worker 的 Dockerfile、逐服务 Railway 配置、非敏感参数示例，以及可选的本地 Compose 验证配置。新增合成驱动、聚焦测试和未来入口 `make railway-core-check`。

## 执行顺序

1. 先添加相关失败测试：缺凭据、非获准 origin、重定向、公网禁止路由、HMAC 代理路径变形、过大请求、错误存储模式和日志泄漏。随后做最小实现，不重构健康业务。
2. 构建 `linux/amd64` 镜像并记录来源/依赖版本。server 和 worker 构建上下文须包含现有合同/模块，排除本机 DB、Inbox、.env 和凭据；无模型下载或构建期模型请求。
3. ingress 只允许方案中的 3 个方法/路径组合，保留签名依赖的 raw request target、查询串和请求体；拒绝 admin、OpenClaw、任意静态文件和交互文档。实现有界请求和连接速率/超时限制，并验证具体阈值。
4. 为 worker 增加仅在显式部署配置下可用的精确 Railway 私有 origin；保持原本地默认，拒绝其他 origin、URL 用户信息、跨 origin 跳转及事件内 URL。worker 使用独立于 device 的 token，server API 继续验证 token。
5. server 的 DB/WAL/SHM/Inbox 均在独占 Volume 路径；挂载后单进程初始化现有 schema，初始化失败时 readiness 拒绝。缺挂载或不可写时不得悄悄落到临时文件系统。
6. 适配监听地址与 PORT、SIGTERM、重启和连接重试；镜像优先非 root。配置字段与 Railway 支持范围一致，无法等价实现的 Compose 防护记录在差异表。
7. 运行真实容器链路：合成 HMAC ingest → 聚合/context → 确定性 Today Brief → DB report/ack/audit。验证重复 batch/event、删除 fixture 重建、partial authorization、worker 离线 backlog、server/worker 重启。
8. 核查运行配置无 Provider key/Gateway/Ollama；测试捕获网络调用并拒绝模型/未知目标请求。保留 legacy schema 兼容，明确模板输出与零模型调用证据。

## 验收

- [ ] 镜像/配置可复现，新增检查入口确实执行行为测试，而非只检查文件存在。
- [ ] 合成业务链路与失败恢复通过；重复处理不会新增重复 insight，ack 仍满足现有报告前置。
- [ ] 私有 host 支持没有放宽为任意远程主机；公网过滤与鉴权负向测试通过。
- [ ] 持久化挂载、初始化失败、SIGTERM 和日志检查通过；不存在 production 明文回退。
- [ ] `make contract-mirrors`、相关 server/package 回归和 `make p6-check` 通过；变更影响 native plugin 时再跑对应 runtime gate。
- [ ] 无 Railway 资源操作，无真实数据、无模型调用；iOS 未测项单列。

下一步：[RW2](RW2_synthetic_deployment.md)，部署和费用确认未满足时停在已验证的本地产物。
