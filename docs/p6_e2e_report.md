# P6 E2E 测试报告

> 适用范围：原本地 MVP。历史报告与限制保留，不作为 Railway 部署或云端发布验收。当前停点见 [STATUS](STATUS.md)，托管差异见 [决策补充](decisions/0001-railway-post-p6-scope.md)。

自动化日期：2026-07-14。命令：

```bash
make p6-check
```

E2E harness 将实际 uvicorn server 与 OpenClaw worker 的 stdout/stderr 捕获到临时介质，不把组件原始输出写入报告，并扫描本次运行配置的明文 markers：临时凭据、设备/批次/事件标识、ingest 集合及具有健康语义的字段名、结构化字段值片段，以及注入模拟 payload 的唯一 synthetic health-value canary。任一 marker 命中时 gate fail closed。回归测试让真实子进程分别只输出 synthetic metric、value、unit 或 time（不含 secret、device ID、batch ID），验证这些明文泄漏均被拒绝；另验证仅出现通用 JSON `value`/`unit`/`start_time` 字段但值不匹配时不会误报。

该扫描是本地 E2E 的定向防回归证据，不是通用 DLP：它不承诺发现未配置内容、任意编码、哈希、分片或其他变形后的健康数据。P6 的 telemetry 结论还依赖仓库无 telemetry/analytics 依赖及日志脱敏测试，不能只由 marker 扫描外推。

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
| privacy | 实际 uvicorn/worker stdout/stderr 被捕获；配置的明文 markers 和 synthetic health-value canary 被扫描；harness stdout 仅含状态与计数；真实子进程分别泄漏 synthetic metric/value/unit/time 时 fail closed |

## 真实 iPhone 脱敏 smoke

2026-07-14 在受信任 LAN 使用既有已安装 HealthBridge 完成以下脱敏验证：

- iPhone 访问 health-server `/healthz` 成功；配对验证返回 200。
- 四个 ingest batch 均返回 202。OpenClaw worker 离线时 server `event_outbox` 保留 8 个 pending event；启动实际 `openclaw-health-worker.mjs --poll` 后消费 8 个，backlog 收敛为 0。
- 生成 4 条 insight、47 条 audit；context API 返回 200，合同要求的顶层字段齐全，forbidden raw path 计数为 0。
- P6 diagnostics 显示 server、DB/schema、iOS sync/summary 和 OpenClaw 均正常。

本轮没有重新执行网络断开/切换；相关证据仅限初始本地 Outbox 保留及 worker offline recovery。测试操作期间，iPhone Mirroring 自动焦点错位曾将临时凭据填入明文字段；发现后立即轮换两次使旧凭据失效，最终由用户手动聚焦 SecureField 后注入。本报告与仓库文档不抄录 secret、device ID、IP 或健康值；后续真机操作必须在输入前复核焦点并避免截取配对字段。

当前 P6 commit 因本机缺少 Development Team/签名 identity，未能重新签名安装。本轮只能证明既有已安装 HealthBridge 的真机链路；P6 commit 未修改 iOS source 仅用于说明本阶段改动范围，不能证明已安装二进制对应当前 commit，也不能满足 current signed build gate。Private Beta 与 public release 仍为 **NOT READY**。

`docs/p5_acceptance_checklist.md` 另记录了 2026-07-13 的历史证据。2026-07-14 的本轮真机测试增加了既有安装 App 的链路 smoke 证据，但不能替代本轮 release gate 所要求的 current signed build 验证。
