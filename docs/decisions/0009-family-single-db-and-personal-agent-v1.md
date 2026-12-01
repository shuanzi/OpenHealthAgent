# 0009 家庭单库多成员与 Personal Agent v1

2026-12-01，机主确认面向 2～3 人家庭的本地健康仓库及常驻 Personal Agent 架构。新配置为 `relay-mac-family-personal`，协议以[家庭仓库与 Personal Agent v1](/contracts/family_warehouse_and_agent_v1.md)为准，执行进度见 [STATUS](../STATUS.md)。

## 适用范围

本决定更新 [0007](0007-personal-daily-v1-scope.md) 的单人仓库和内置云模型路线，撤销 [0008](0008-personal-daily-s2-mac-app-and-briefings.md) 的 PD-S2B 定时模型调用、费用约定和双端 `daily_briefing_v2` 简报方案。PD-S2A 的原生桌面工作台与回环只读边界继续适用，家庭配置增加按成员查询和独立本地管理权限。外部 Agent 的 L3 例外仅适用于家庭配置下授权的成员窄窗口，其他 `0007`／`0008` 的数据访问边界沿用。PD-S1、RM-PHONE-RESULTS、P0–P6 保留各自历史范围及验收结论。

## 决定

1. **免费签名。** 研发与测试继续使用 Apple Personal Team，暂不开通每年 `$99` 的 Apple Developer Program。构建、签名及主链路禁止强制依赖免费团队无法编译或签名的付费专属 Entitlement。iOS 提供原生 `AppIntents`「同步健康数据」动作，复用受保护 Outbox 与重试逻辑，支持用户自行配置快捷指令自动化。系统调度、锁屏或受保护数据不可用时按实际状态反馈。
2. **单个 SQLCipher 仓库。** 保留本地单文件仓库，以 `member_id` 隔离事实、批次、设备及汇总。升级在原库事务内创建默认主成员（`role='owner'`），将旧单人全部历史事实、配对和汇总归入该成员并保留历史身份。成员可绑定多个 `device_id`，换机后可继续访问历史。业务查询一次只处理一个成员，家庭群聊横向汇总超出本版范围。
3. **常驻 Personal Agent 负责简报。** `health-server` 提供授权数据、入库事件及归档接口。Grok Bot、OpenClaw、Hermes 等外部 Agent 自行处理模型、调度、多轮管理及飞书、微信、iMessage 等触达。健康管理仍限定在 wellness/self-management，HealthKit 严格只读，禁止诊断、用药建议、紧急判断及自动通知第三方。
4. **统一 JSON HTTP、MCP 与 CLI。** `/agent/v1/*` 是共同后端。每把 Token 专属绑定一个 `member_id`，逐次调用进入 `audit_log`，客户端没有切换成员的参数。MCP 支持 `stdio` 与 Streamable HTTP，CLI 由 `openhealth-cli` 和 `SKILL.md` 接入。默认允许 L1 日周聚合及 7/28 天基线、L2 睡眠分期及单次训练摘要和 13 项指标，支持按成员缩小允许列表。L3 由机主显式授权，区间最多 24 小时、最多 200 行。可选本地出站 Webhook 防抖合并事件与日期，仅发元数据。受控 `POST /agent/v1/records` 支持 `daily_brief` 及结构化个人监控归档。
5. **家庭设备与本地运行时。** `OpenHealthMac.app` 支持扫码加人和顶栏单成员切换。Relay 钉住独立 Mac 管理 Ed25519 公钥，设备及独立 upload 凭据可签名登记、撤销，无需重启或重部署。家庭配置在入库进程内更新派生汇总，移除 `MacSyntheticWorker` 依赖。iOS `HealthBridge` 限采集与同步状态，家庭配置下线 [0006](0006-relay-phone-results.md) 加密业务结果回程，继续按 A1/A2 可靠交付及释放 Outbox。
6. **Agent 及密钥隔离。** Agent 可运行在容器、虚拟机或独立系统用户下，仅使用成员凭据访问接口。守护进程的 Agent 监听与 Host 白名单可配置，桌面管理限本机回环。密钥通过提供层访问，macOS 默认使用长连接原生 Keychain Broker，每事务继续复核密钥，无需为两次读取分别拉起子进程。受控文件或环境变量密钥提供器为未来机主物理 Linux 主机预留。公有云 VPS 仅可运行零明文 Relay，健康仓库、正文解密私钥、SQLCipher 密钥及 Mac 签名私钥均留在机主物理设备。
7. **中转平台延后决策。** 当前无存量域名。已核对并归档家宽 IPv6 免费直连与 Cloudflare 低成本托管两条备选的条件和待实测项。既有 Relay 宿主继续服务，`oha-relay-v1` 线缆协议与宿主解耦。切换由机主在真机网络、持久化和费用门禁通过后另行决定。[免费中转备选](../deployment/free_relay_options_2026.md)

FM0 完成决策、协议和文档验收。FM1–FM3 分别验证单库与桌面及运行时、在线配对与手机链路、Personal Agent 的集成和隔离。
