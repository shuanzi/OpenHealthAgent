# Railway 密文中转＋Mac 本地处理：架构与实现方案

本方案维护目标架构，分包实现和实际验收以 STATUS 为准。决定见 [0005](decisions/0005-railway-ciphertext-relay-mac.md)，协议参数唯一维护在[中转合同](../contracts/post_p6_ciphertext_relay.md)，顺序与验收见 [RM 工作包](../mvp_task_package/post_p6/relay_mac/README.md)。现有源码能力仍见[架构地图](../ARCHITECTURE.md)，动态状态见 [STATUS](STATUS.md)。

## 1. 目标数据流

```mermaid
flowchart LR
    HK[HealthKit 只读] --> IOS[iPhone 受保护 Outbox\n加密与设备签名]
    IOS -->|HTTPS / 独立上传 HMAC / 密文| R[Railway relay API]
    R --> Q[(密文队列＋最小元数据)]
    R -->|A1：已入队，仍须保留| IOS
    M[Mac 可信采集代理\n主动 HTTPS 拉取、验签、解密] -->|独立消费 HMAC / claim| R
    R -->|密文与租约| M
    M --> DB[(Mac SQLCipher\n事实＋幂等＋待处理任务)]
    K[Mac Keychain] --> M
    M -->|A2：本地提交后的签名回执| R
    R -->|手机查询并独立验签 A2| IOS
    W[Mac 独立确定性 worker] -->|本地鉴权 API / 只读聚合 context| S[Mac health-server]
    S --> DB
```

图中的 Mac 采集代理属于可信数据底座，负责原始数据入库；它不是健康分析 worker。health-server 是本地仓库唯一写入所有者，采集代理集成为其受控模块。worker 不取得数据库句柄、解密私钥或原始 samples。保持单一进程管理 SQLCipher 事务，避免新建两个无协调的 DB 写入服务。

Mac 仅发起出站连接，不需要公网 IP、路由器端口转发、Tunnel 或加入 Railway 私网。Railway 私网限于其项目环境内；Mac 使用公网 HTTPS 的独立消费路由，不能把旧 8787 内部接口直接开放。[Railway 私网说明](https://docs.railway.com/networking/private-networking)

## 2. 组件职责与信任边界

| 位置 | 持久化与职责 | 不具备的权限 |
| --- | --- | --- |
| iPhone | 受 Data Protection 保护的原始批次、不可变加密信封、队列归属、已钉住的 Mac 公钥；发送和检查 A2 | 不把 A1 当作完成，不因云端清空队列而清空本机 |
| Railway relay | 独立项目，一个非 root API 服务、一个卷；密文 BLOB、随机路由 ID、签名回执、租约、防重放、撤销和脱敏审计 | 不解密、不解析健康事实、不生成报告、不调用模型、不提供健康摘要 |
| Mac health-server | SQLCipher 事实仓库、批次去重、持久任务、签名回执材料；启动后主动拉取 | 不以云端状态替代设备签名，不将明文写到临时文件或 Inbox |
| Mac worker | 独立进程，经 loopback 的鉴权 API 读取聚合 context，提交确定性结果与任务 ack | 无数据库挂载、无 raw samples、无中转消费或密钥管理权限 |

Cloud 可信范围缩小为可用性、流量路由与元数据管理。即使云端队列或 HMAC 凭据泄露，攻击者也不应能解密正文或伪造 A2；但仍可能丢弃、延迟、重放密文，耗尽配额并观察通信模式。协议不能阻止拒绝服务，也不提供通信长度隐藏。Mac 私钥事后泄露可能解密攻击者留存的历史信封，不宣称该模式具备此前向保密能力。[HPKE 安全说明](https://www.rfc-editor.org/rfc/rfc9180.html#section-9)

## 3. 与当前代码的差异

| 当前实现 | 新方案需要的改动 | 可复用与限制 |
| --- | --- | --- |
| iOS 上传成功后将批次标记为 sent | relay 专用状态：等待上传、云端已收件、等待 Mac 回执、已确认、需处理 | HealthKit 只读、文件保护和 checkpoint 原则复用；旧 ingest 202 不可直接映射为 A2 |
| 云端 ingest 解码并写健康事实 | 新 relay API 只校验信封、签名、权限和限额，写密文队列 | 不替换或改变旧 mobile API；采用独立版本路径及 profile |
| RW4 Linux SQLCipher＋环境变量 DB key | Mac 原生运行所需 SQLCipher driver、Keychain 适配与受控入库事务 | 数据保护和 fail-closed 测试思路复用；Linux wheel 通过不代表 Darwin driver 通过，禁止把 DB key 放入环境变量 |
| ingest 后同步生成部分派生数据 | 将可靠事实提交与后续重建任务分离，任务与事实同事务 | A2 后分析失败必须能重试；不能靠内存任务或文件存在判断完成 |
| Railway 上 worker、sender、receiver | 首轮仅 Mac worker；通用接入包保留本地/明确可信边界 | 既有 Skill、Markdown 和摘要协议不等于已经具备公网安全接入；首轮不做云端结果回传或公网读摘要 |
| 四服务两卷与 runtime 镜像准备 | 新 relay 一个服务一个卷，重新准备 runtime 构建和初始化 | 不部署旧 validation 阶段；不沿用旧预算或执行批准自动创建资源 |

这是部署边界、移动同步语义和持久化事务的变更，不能通过“把现有 worker 移回 Mac”完成。原 RW4 云仓库准备保留历史范围；按 RM 包独立实施，不把旧实现冒称 relay 能力。

## 4. 公网和本机入口

Railway Edge 只终止 HTTPS 并转发至 relay 8080。具体允许路径见[路由矩阵](../contracts/post_p6_ciphertext_relay.md#4-接口鉴权与路由)。应用对公网和同环境直连执行完全相同的 HMAC、重放、签名、限额与作用域检查。健康正文绝不作为路由、URL、日志或错误信息。

Edge Rules 沿用暂缓决定，平台项目管理令牌只用于部署控制，不分发给 iPhone/Mac 数据请求；HMAC 是业务接口鉴权，端到端签名防止不可信中转篡改或伪造，三者不能互换。探针匿名返回最小健康状态，不输出设备 ID、队列内容、密钥或平台配置。

Mac 服务初版只监听 loopback；worker 使用独立凭据。relay 上传凭据、消费凭据与 worker 凭据彼此隔离。诊断、配对、钥匙管理、数据库操作均为本机受控入口，无公网管理 API。将来允许局域网或其他系统读取需另定认证和数据范围。

## 5. 本地运行与失败恢复

采用登录用户范围的启动代理运行 Mac health-server/拉取循环及独立 worker；不自动解除锁屏、不绕过 Keychain、不强制机器保持唤醒。用户登录、恢复运行或网络恢复后进行有界重试，断网使用指数退避。密钥不可用时停止领取新消息，未完成租约自然释放。

“几分钟”目标从手机已成功交付 A1 且 Mac 在线、Keychain 可用开始计算；“当天”要求 Mac 当天实际获得运行时间并连通 relay。iOS 后台调度和首次解锁不受本项目保证，从 HealthKit 产生样本到上传之间也可能等待用户打开 App。界面分别显示采集、云端收件、Mac 入库和分析更新时间，不以队列健康冒充结果新鲜。

Mac 崩溃后用本地幂等记录恢复，云端租约丢失可重新领取。Mac 已提交但回执上传失败时重发签名回执；手机长时间未查询导致云端回执过期时，使用同一逻辑批次重新投递，由 Mac 去重并生成新信封对应的回执。正常路径、竞争和故障条件详见合同，不承诺跨手机、云端、Mac 的分布式 exactly-once。

RM3 将可信拉取、事务与 A2 生成集成在 `mac_runtime`，独立原生 worker 使用 App Sandbox 与独立 Keychain 组。启动配置、API、失败恢复与实际隔离复验见 [Mac 处理器 runbook](deployment/relay_mac_processor.md)。实现存在不代表签名原生门禁通过；运行状态统一在 STATUS 维护。

## 6. 构建、存储与验收边界

Mac 的 SQLCipher key、解密和回执签名私钥只在本机生成并存入 Keychain。relay 只配置接口鉴权材料及公钥绑定；不注入任何健康正文解密密钥。Trial 私有 GitHub 固定提交构建与私有镜像拉取不是同一能力，正式目标仍为私有固定 digest、构建环境不持有运行密钥。

源码构建只限合成验收；sealed 变量仍可供 builds 和 deployments 使用。Dockerfile 不声明或使用密钥 ARG/ENV、不复制凭据；扫描合成哨兵时分别记录本地和可观察远端产物，无法取得的层、缓存及平台内部日志标为证据限制。[Railway 变量说明](https://docs.railway.com/variables#sealed-variables)

relay 的受控新卷初始化绑定项目/环境/服务/卷身份，拒绝旧文件、symlink、半初始化及身份冲突；正常启动不自动重建丢失的队列。Mac 仓库亦须显式初始化、错误 key/driver/身份时 fail closed。云端逻辑删除不证明 WAL、平台备份或底层副本物理擦除；正文端到端加密与保留期限制同时需要。

首轮复用普通 SQLite 存密文的例外仅限合成 relay。后续真实数据仍需独立评估元数据保护、密钥丢失与设备恢复、签名真机和发布门槛。验收分为功能链路、数据保护行为、构建与平台证据限制三栏；不得将文档检查或本地测试当成远端验证。
