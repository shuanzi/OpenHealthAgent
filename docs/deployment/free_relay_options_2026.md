# 2026 公网密文中转备选

2026-12-01，机主确认当前没有存量域名，延后 Relay 宿主切换。本档案将调研整理为两条候选和一条绑卡备选，价格为评估口径。家人运营商的实际可达性、主机防火墙、Cloudflare CPU 余量及账户最终费用须按候选分别实测。[ADR 0009](../decisions/0009-family-single-db-and-personal-agent-v1.md)

## 五条评估底线

1. **真持久化。** A1 前可靠持久化信封，Relay 接收 A2 时可靠保存回执和状态并原子移除待处理密文。支持重启恢复、租约和防重放，临时文件系统不承担队列持久化。保留 `oha-relay-v1` 的上限、状态码、重放与端侧独立验签语义。[密文中转协议](/contracts/post_p6_ciphertext_relay.md)
2. **低冷启动。** iOS 前台和快捷指令请求在配置的超时预算内完成。持续数十秒的唤醒延迟将阻断上线。
3. **大陆可达。** 家人实际使用的大陆 4G/5G 和家庭 Wi-Fi 可用普通 HTTPS 直连，记录高峰期失败与重试。纯 IPv4 Wi-Fi 的覆盖限制按所选路径实测和确认。
4. **零 iOS VPN 槽位冲突。** 手机无需安装或启用额外 VPN、代理或组网客户端。
5. **云端零明文。** Relay 仅接触 HPKE 密文、验证公钥、Relay 自身的作用域凭据与最小协议元数据。健康仓库、健康正文及端侧解密或签名私钥留在机主物理设备。

## 无存量域名的候选

| 路径 | 成本与部署 | 依赖与代价 |
| --- | --- | --- |
| 1．家宽 IPv6 直连 Mac | 新增费用 `¥0`，沿用家宽与 Mac。申请 deSEC 的免费 `*.dedyn.io` 名称，`ddns-go` 更新稳定公网 IPv6 的 AAAA。Caddy 用 deSEC 插件做 DNS-01，在高位端口（如 `18443`）终止 HTTPS，仅反代本机 Relay。 | 需要家中常开 Mac、动态前缀更新、路由器定向放行高位端口和本地持久队列。纯 IPv4 Wi-Fi 或 Mac 休眠期间依赖手机受保护 Outbox，恢复可达后重试。 |
| 2．Workers + SQLite Durable Objects | 注册 `.xyz` 1.111B 类 6–9 位纯数字域名，按约 `$0.67–$0.99/年` 评估并核对首年、续费及税费。将自有域名接入 Cloudflare Zone，绑定 Workers Custom Domain，遵守 Workers/SQLite Durable Objects 免费配额。 | 队列独立于 Mac 在线状态。需移植五条业务路由及两条签名管理路由，单仓库的条件写入和清理放在同一 Durable Object 的 SQLite 事务。免费层 10 ms Worker CPU 预算及家人实际网络是主要门禁。 |
| 绑卡备选．Fly.io Free | 官方价表列为绑卡后每月 `$5` 用量，现有 Python Relay 加真实 Volume 和自有域名。 | 到额度会转 Pay As You Go。部署前确认所选账号及地区适用条件、额度失效时的计费方式和费用告警。 |

路径 1 仅放行到 Mac 的指定 IPv6 高位端口，公网代理只转发 Relay，桌面和 Agent API 留在受控监听边界内。为 DDNS 的 AAAA 更新和 DNS-01 的 TXT 写入使用各自最小权限凭据，核对 IPv6 前缀更换后的可达恢复、证书自动续期及家庭 Wi-Fi 回连。[deSEC 注册](https://desec.io/signup?domainType=dynDNS) · [ddns-go](https://github.com/jeessy2/ddns-go) · [Caddy deSEC 插件](https://github.com/caddy-dns/desec)

路径 2 使用自有域名绕开对默认 `workers.dev` 后缀的依赖。按 `warehouse_id` 路由到同一队列对象，使用 `transactionSync` 提交信封、租约、防重放和回执状态。免费配额、注册商结账与国内可达性分别核对。[.xyz 注册局价格说明](https://gen.xyz/wp-content/uploads/2017/05/1_111_Billion_XYZ_Domain_Names.pdf) · [Workers 自定义域名](https://developers.cloudflare.com/workers/configuration/routing/custom-domains/) · [Workers 限额](https://developers.cloudflare.com/workers/platform/limits/) · [Durable Objects 价格](https://developers.cloudflare.com/durable-objects/platform/pricing/) · [SQLite 事务](https://developers.cloudflare.com/durable-objects/api/sqlite-storage-api/)

### 2026 淘汰与降级项

| 路线 | 淘汰或降级理由 |
| --- | --- |
| Deno Deploy、ClawCloud Run | Deno Deploy 公告于 2027 年 4 月停止服务。ClawCloud Run 免费服务于 2026-05-11 停止。[Deno 公告](https://deno.com/blog/cloudflare) · [ClawCloud Run 下线公告](https://question.run.claw.cloud/questions/10010000000003261) |
| Render Free、Koyeb Free、Hugging Face Spaces 免费资源 | 免费运行环境的持久化盘条件与休眠行为不能满足常驻队列。[Render](https://render.com/docs/free) · [Koyeb](https://www.koyeb.com/docs/run-and-scale/volumes) · [Hugging Face](https://huggingface.co/docs/hub/spaces-overview) |
| Railway Free | 免费用量低，长期轮询和常驻运行存在触顶风险。现有实际宿主继续按 [STATUS](../STATUS.md) 维护。[Railway 套餐](https://docs.railway.com/reference/pricing/plans) |
| Cloud Run、Compute Engine 免费层、Oracle Cloud Always Free | Cloud Run 文件挂载不具备此队列要求的 SQLite WAL 本地块盘语义。Compute Engine 的免费出站与地区限制、OCI 空闲实例回收均需额外运维，排除作本轮常驻免费选型。[Google Cloud 免费层](https://cloud.google.com/free/docs/free-cloud-features) · [OCI 免费资源](https://docs.oracle.com/en-us/iaas/Content/FreeTier/freetier_topic-Always_Free_Resources.htm) |
| Cloudflare D1、Vercel + Turso、Supabase Free | D1 的批处理提高读判写事务移植成本，跨平台数据库增加往返，Supabase 免费项目可能暂停，均降级为非首选。[D1 API](https://developers.cloudflare.com/d1/worker-api/d1-database/) · [Vercel](https://vercel.com/docs/plans/hobby) · [Turso](https://turso.tech/pricing) · [Supabase](https://supabase.com/docs/guides/platform/manage-your-usage/pause-project) |
| Cloudflare Tunnel、Tailscale / ZeroTier、Tailscale Funnel | Tunnel 仍依赖 Mac 在线和跨境链路。组网客户端与家人既有 iOS VPN 存在冲突。Funnel 无需手机组网客户端，但默认域名、稳定性与端口约束缺少实测支持。[Tunnel](https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/) · [Funnel](https://tailscale.com/kb/1223/funnel) |

## 切换前实测门禁

1. **路径 2 的大陆网络。** 部署最小 `/healthz` 合成探针，用家人实际 iPhone 在实际使用的电信、联通或移动 4G/5G 以及家庭 Wi-Fi 测 2～3 天。记录早晚高峰连接成功率、超时、重试与 HTTPS 耗时。
2. **路径 2 的 CPU 与耐久性。** 用 1 MiB 合规合成密文压测完整入队的 JCS、SHA-256、HMAC、Ed25519 和 SQLite 提交，在 Cloudflare Analytics 核对 Worker 与持久对象的开销及失败率。Worker 执行须满足 10 ms 上限，目标 `< 5 ms`。验证重启或重部署后已确认 A1 仍可领取、A2 仍可查，并对比重复上传、租约和撤销行为。
3. **路径 1 的家宽 IPv6。** 确认路由器定向放行，在家庭网络外以 iPhone 蜂窝网验证带高位端口 HTTPS 的 `/healthz` 返回 200。验证前缀变化更新 AAAA、DNS-01 续期、Mac 重启后持久队列恢复，以及纯 IPv4 Wi-Fi 暂存后切回蜂窝网产生有效 A2。
4. **Fly.io 的区域费用。** 用目标亚太区一台 256 MB 实例与 1 GB 卷估价并按测试期间真实用量外推，月度折算目标 `< $3.50`，核对告警和自动转付费条件。费用预估和告警都不构成硬上限。[Fly.io 定价](https://fly.io/pricing/)

## 迁往自用 Linux

优先维持同一 HTTPS 主机名、端口、仓库与钉住公钥。家内物理 Linux 可接管 SQLCipher、受控密钥、Agent 和本地 Relay，沿用家宽 AAAA/Caddy 入口，也可继续消费独立公网 Relay。公有云 Linux VPS 仅运行零明文 Relay 镜像及持久卷，机主物理主机保留仓库和端侧密钥。选国内云时另行核实入口和备案条件。

迁移先暂停新采集入队，让存量手机 Outbox 收敛，再暂停旧端接收新上传，排空旧队列或做兼容的事务一致迁移，保留有效回执、凭据及防重放和撤销状态。验证新端证书、签名、持久化和真机闭环后，切换唯一接收方并更新 AAAA/A 或移除 Custom Domain 绑定。DNS 缓存窗口禁止两个写入端同时接收，保留旧端受控回退窗口。若主机名、端口、仓库或钉住公钥变化，按原配对合同重新确认并建新代次。跨平台继续采用相同 `oha-relay-v1` 格式与状态机。[家庭配对与 Relay 管理契约](/contracts/family_warehouse_and_agent_v1.md)
