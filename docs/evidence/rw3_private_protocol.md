# RW3 首个私网接收器验证

**第一步的私网协议验证通过，当时 RW3 整包部分通过。** 常驻发送器的后续结果见[持久投递验收](rw3_persistent_delivery.md)。 2026-11-06，在 PR #13 合并提交 `9ed970b` 上的 RW3 工作树运行本次改动。真实 HTTP 请求穿过 Docker 内部网络。server、确定性 OpenClaw worker、普通接收器为三个独立容器，临时签名发送进程只加入同一内部网络。数据来自仓库合成 fixture，接收器卷与健康仓库卷分开。云端部署基线仍是 RW2。

| 场景 | 证据 |
| --- | --- |
| 路由与权限 | 设备签名上传 202。宿主仅通过回环地址访问映射的 8080；即便带有效接收器凭据，查询摘要也是 404。接收器和 worker 均只加入内部网络，无宿主端口映射。私网 8787 的 JSON、Markdown 均返回 200；结果含匹配的上下文标识、7 天范围和缺失说明。 |
| 通知送达与重试 | 从本次上传的 SQLite Outbox 读取实际日更新事件，在 server 容器内仅导出白名单字段。独立发送进程签名并向普通 HTTP 接收器投递。接收器提交后故意丢弃首个响应，发送器共尝试 2 次，接收器只有 1 条收件记录。重启接收器再投同一事件，单次尝试即完成，仍只有 1 条记录。 |
| 兼容 OpenClaw | 原 worker 独立产生 1 份报告，数据库有与该日更新事件匹配的 1 条 ack 审计，两个 Outbox 事件均已 consumed。聚焦测试另外比对旧接口与新接口共享的字段，允许生成时间按各次查询记录。 |
| 拒绝路径 | 聚焦测试覆盖缺证、错证、重复凭据头、过期与轮换、scope 越权、报告/ack 拒绝和查询审计。接收端拒绝签名篡改、过期、重放、未知字段或外部 URL、同事件不同内容；发送端遇 5xx 有界重试，遇重定向立即停止。 |

## 复现

从仓库根目录运行 `make rw3-private-check`。驱动启用随机合成凭据、创建专属卷和网络，读取实际 HTTP 回执与 SQLite 状态后清除本轮资源。检查输出只含结果与计数。协议和调用方式分别见[私网接入合同](../../contracts/post_p6_private_integration.md)与[通用 Skill](../../packages/generic-health/skills/private-health-summary/SKILL.md)。

运行 `python -m pytest -q services/health-server/tests scripts/test_rw3_private_protocol.py scripts/test_railway_synthetic_check.py` 复核服务、接收协议及 RW2 驱动。运行 `npm --prefix packages/openclaw-health test` 复核旧客户端与报告输出，运行 `make docs-check` 检查合同镜像和引用。

上述 Python 回归共 217 项通过，OpenClaw 包测试与语法检查通过。完整 Markdown 形状可对照[合成示例](../../packages/generic-health/examples/seven-day-summary.md)。

## 本次协议验证的边界

本地验证由受控驱动选择事件并触发发送。收件端重启去重已验证；发送端待引入持久投递状态、领取与恢复机制，再验证 OpenClaw 和普通接收端可各自停机、重启后独立续投。没有向实际 Railway 环境部署 RW3，没有调用模型或使用真实健康数据。
