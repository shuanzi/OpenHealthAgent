# Railway 合成环境运行合同

本合同适用于 RW0–RW2 的独立 synthetic 环境。仅使用版本化 fixture、全新数据库、随机测试凭据和确定性报告。生产明文、个人数据库、真实 HealthKit、模型和 Gateway 均不在此范围内。原本地 MVP 的 API、schema 和启动方式继续按各自合同执行。[范围决策](/docs/decisions/0001-railway-post-p6-scope.md) · [双入口决策](/docs/decisions/0002-railway-dual-entry-monolith.md)

## 服务启动与持久性

health-server 单副本、单进程。云入口要求显式 railway-synthetic profile、test 环境、plaintext 和明文许可。只允许在独占的 /data 挂载上使用约定的 DB 和 Inbox 路径。启动前检查真实挂载、解析后的路径和写权限，拒绝缺卷、同端口、空凭据、符号链接越界和生产配置。两个入口共享一次数据库初始化及一个加锁的 ReplayGuard，各线程独立打开 DB 连接。挂载、凭据、端口和轮询间隔的变量名与格式见[配置清单](/docs/railway_technical_design.md#61-配置清单)。

两个监听、初始化和轻量 schema 查询均成功才就绪。任一监听异常退出须关闭另一口并使进程失败。SIGTERM 先停止准入，再有界等待实际任务收尾。应用回滚限 schema 兼容版本。停环境前说明账单与卷保留影响，验收后保留环境等待复核。

## HTTP 和鉴权

公网域名仅映射 8080，首轮启用 0 条自定义 Edge Rules。8080 只接受匿名 GET /healthz 和两个 mobile 方法/路径组合。业务请求来自公网或同环境私网直连时，均验证设备 HMAC 与重放。签名使用原始 path/query 和原始 body 字节。重启会丢失进程内重放记录，batch 幂等另行验证。8787 无公开映射，仅供匿名最小 GET /readyz 与验证独立 worker token 的内部 API。两个监听分别注册路由，未知路径 404，已注册路径错方法 405，均不重定向。部署探针和公网 /healthz 分开验收。[路由矩阵](/docs/railway_technical_design.md#31-路由和鉴权)

RW2 仅对合成环境分段验收不完整请求头。客户端到 Railway Edge 适用[平台公网限制](https://docs.railway.com/networking/public-networking/specs-and-limits)，记录普通请求和慢请求头的响应，不要求公网连接在第 15 秒断开。慢连接仍可能占用 Edge 资源。真实数据或生产发布前须重新评估这一取舍。

health-server 在公共 8080 接受连接时开始计时。Uvicorn/h11 协议层最多缓冲 16 KiB，头部须在 15 秒内完整到达，持续发送字节不会延长总期限。每个公共连接只处理一个请求。RW1 用真实套接字、RW2 用同环境私网 DNS 直连 8080 验证这项硬限制。移动接口的 body 接收期限 15 秒、业务响应预算 30 秒和最多 4 个在途请求分别验收。

应用在解析 JSON 前限速、限并发并对流式 body 计量与计时。同步工作通过有界通道执行，请求超时后名额要保留到工作实际结束。探针使用独立容量。首次拒绝不产生健康事实，响应超时可能已提交，客户端用同 batch 和新签名重试。[参数与错误行为](/docs/railway_technical_design.md#33-请求限制与共享资源)

## worker、构建与证据

worker 无入站服务及持久卷，只访问精确配置的 Railway 私有 origin，拒绝用户信息、其他主机或端口、重定向及事件内 URL。启动失联应退避重试。单实例轮询执行模板，报告成功后才 ack。worker 不持有设备 secret、数据库路径或模型凭据。

两镜像从同一版本构建，固定 amd64 基础镜像和 Python 传递依赖，构建上下文只含必要源码及 schema。专用测试凭据只在运行时注入，不输出请求 URL、标识、token 或 payload。关闭 CDN、可选 tracing、自动部署和休眠。记录配置和镜像来源、路由边界、拒绝结果、持久化事实及模型调用观测方法。平台 Project Token 仅用于平台管理。

RW1 与 RW2 分别执行[验收矩阵](/docs/railway_implementation_plan.md#4-验收矩阵)。云端放行须具备费用和范围确认、固定部署来源、全域名及代理回读和远端证据；RW2 后停止汇报。真实数据、通用 Webhook 和模型分别由后续包另行确认。
