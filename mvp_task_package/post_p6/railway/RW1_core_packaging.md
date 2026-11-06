# RW1：Core 打包与本地合成验证

执行状态见 [STATUS](../../../docs/STATUS.md)。首轮使用合成数据和确定性 worker，D3 暂缓。包级依赖与验收如下。

实现依据：[服务、接口与存储设计](../../../docs/railway_technical_design.md)和[修改点及 T01–T26 验收矩阵](../../../docs/railway_implementation_plan.md)。采用精确依赖锁定、公共/内部两个 ASGI 应用与共享 readiness，覆盖原 ingress 控制及单进程生命周期边界。

## 目标与交付

两个服务的 Dockerfile 和逐服务 Railway 配置位于 [deployment/railway](../../../deployment/railway/)。[本地 Compose 配置](../../../deployment/railway/compose.synthetic.yaml)同时给出非敏感参数示例。通过 `make railway-core-check` 构建镜像并运行完整本地验收。

## 执行顺序

1. 先添加相关失败测试：缺凭据、非获准 origin、重定向、公网禁止路由、HMAC 原始路径变形、双监听故障、重复初始化、过大请求、错误存储模式和日志泄漏。随后做最小实现，不重构健康业务。
2. 构建 `linux/amd64` 镜像并记录来源/依赖版本。server 和 worker 构建上下文须包含现有合同/模块，排除本机 DB、Inbox、.env 和凭据；无模型下载或构建期模型请求。
3. 公共应用只注册 3 个方法/路径组合，内部应用仅注册 readiness 与 worker API，不能把完整本地 app 暴露后依赖鉴权遮挡。按技术设计实现流式 body/速率/并发/超时和解析层控制；签名保真、正确 token 无法跨入口、Host/forwarded 伪造均有失败测试。同步业务有界执行，不阻塞双监听事件循环。
   - 模拟同环境直连。从测试网络中的受控容器直接请求 `health-server:8080`，无需 Railway Edge Rules。匿名 `GET /healthz` 就绪时返回 200。用合成设备签名分别调用 ingest 和带 query 的 sync-status，核对 202 和 200。
   - 在同一监听口上测试缺签、篡改、过期及同进程重放，均应返回 401，即使伪造转发头也无新增事实写入。仅用受控合成 worker token 测试公共入口越权，内部 API 应返回 404。
4. 为 worker 增加仅在显式部署配置下可用的精确 Railway 私有 origin；保持原本地默认，拒绝其他 origin、URL 用户信息、跨 origin 跳转及事件内 URL。worker 使用独立于 device 的 token，server API 继续验证 token。
5. server 的 DB/WAL/SHM/Inbox 均在独占 Volume 路径；挂载后由协调器初始化现有 schema 和共享状态一次；两个监听器均成功才 ready，任一失败关闭另一口并整体退出。缺挂载或不可写时不得悄悄落到临时文件系统。
6. 配置公共/内部独立端口与监听地址、平台 probe 和域名映射；实现两口统一 SIGTERM、重启和连接重试；镜像优先非 root。配置字段与 Railway 支持范围一致，无法等价实现的 Compose 防护记录在差异表。
7. 运行真实容器链路：合成 HMAC ingest → 聚合/context → 确定性 Today Brief → DB report/ack/audit。验证重复 batch/event、删除 fixture 重建、partial authorization、worker 离线 backlog、server/worker 重启。
8. 核查运行配置无 Provider key/Gateway/Ollama；测试捕获网络调用并拒绝模型/未知目标请求。保留 legacy schema 兼容，明确模板输出与零模型调用证据。

## 验收

- [ ] 镜像/配置可复现，新增检查入口确实执行行为测试，而非只检查文件存在。
- [ ] 合成业务链路与失败恢复通过；重复处理不会新增重复 insight，ack 仍满足现有报告前置。
- [ ] 私有 host 保持精确 allowlist；T04 两入口路由清单/HTTP 交叉测试通过，不存在鉴权或 header 切换到内部路由的通路。
- [ ] T05、T06 有来自测试容器直连 8080 的签名正反例和写入结果。探针的免凭据访问仅适用于就绪接口。
- [ ] T23–T26 的本地部分通过：一口失败整体退出、初始化一次、有界压力/慢 header/慢 body、双入口关闭与事务恢复均有证据。
- [ ] 持久化挂载、初始化失败、SIGTERM 和日志检查通过；不存在 production 明文回退。
- [ ] `make contract-mirrors`、相关 server/package 回归和 `make p6-check` 通过；变更影响 native plugin 时再跑对应 runtime gate。
- [ ] 无 Railway 资源操作，无真实数据、无模型调用；iOS 未测项单列。

下一步：[RW2](RW2_synthetic_deployment.md)，部署和费用确认未满足时停在已验证的本地产物。
