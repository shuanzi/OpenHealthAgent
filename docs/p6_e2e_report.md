# P6 E2E 测试报告

自动化日期：2026-07-14。命令：

```bash
make p6-check
```

`scripts/p6_e2e.py` 在隔离临时目录启动实际 FastAPI/uvicorn server，通过独立 Python stdlib 客户端模拟 iOS HMAC wire format，并调用实际 `openclaw-health-worker.mjs`：

| 场景 | 自动化证据 |
| --- | --- |
| happy path | HMAC HTTP batch 202；summary/context 生成；worker 生成 Today Brief、ack 事件并写 audit |
| server offline | 首次连接失败时模拟 iOS 队列保持 1；server 恢复后同一 batch 上传成功 |
| OpenClaw offline | worker 未运行时 outbox backlog 大于 0；实际 worker 启动后 backlog 收敛到 0 |
| duplicate batch | 同一 body 以新 HMAC 时间戳重试；持久化 batch 仍为 1 |
| delete | delete batch 形成 tombstone，目标 daily summary 的生成时间更新 |
| partial authorization | 聚合 context 明确返回 partial / partial_authorization |
| safety | 实际 package guard 拒绝 high-risk capability，并由 server 持久化 blocked audit |
| privacy | harness 的 stdout 仅含状态与计数；回归测试扫描敏感 payload 字段名 |

## 真实 iPhone 脱敏 smoke

2026-07-14 在受信任 LAN 使用既有已安装 HealthBridge 完成以下脱敏验证：

- iPhone 访问 health-server `/healthz` 成功；配对验证返回 200。
- 四个 ingest batch 均返回 202。OpenClaw worker 离线时 server `event_outbox` 保留 8 个 pending event；启动实际 `openclaw-health-worker.mjs --poll` 后消费 8 个，backlog 收敛为 0。
- 生成 4 条 insight、47 条 audit；context API 返回 200，合同要求的顶层字段齐全，forbidden raw path 计数为 0。
- P6 diagnostics 显示 server、DB/schema、iOS sync/summary 和 OpenClaw 均正常。

本轮没有重新执行网络断开/切换；相关证据仅限初始本地 Outbox 保留及 worker offline recovery。测试操作期间，iPhone Mirroring 自动焦点错位曾将临时凭据填入明文字段；发现后立即轮换两次使旧凭据失效，最终由用户手动聚焦 SecureField 后注入。本报告与仓库文档不抄录 secret、device ID、IP 或健康值；后续真机操作必须在输入前复核焦点并避免截取配对字段。

当前 P6 commit 因本机缺少 Development Team/签名 identity，未能重新签名安装。本轮只能证明既有已安装 HealthBridge 的真机链路；P6 commit 未修改 iOS source 仅用于说明本阶段改动范围，不能证明已安装二进制对应当前 commit，也不能满足 current signed build gate。Private Beta 与 public release 仍为 **NOT READY**。

`docs/p5_acceptance_checklist.md` 另记录了 2026-07-13 的历史证据。2026-07-14 的本轮真机测试增加了既有安装 App 的链路 smoke 证据，但不能替代本轮 release gate 所要求的 current signed build 验证。
