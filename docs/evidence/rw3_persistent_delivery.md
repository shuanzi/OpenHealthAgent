---
evidence_id: rw3-private-durable-synthetic-2026-11-06
work_packages: [RW3]
checked_at: '2026-11-06T23:18:59+08:00'
code_baseline: 9ed970b66dd12319674c7293f2b5a3021d131ff7
worktree_state: dirty
change_manifest: docs/evidence/rw3_manifest.json
environment: macOS、OrbStack、Docker Engine 29.8.2、本地 Docker 内部网络；server、OpenClaw worker、常驻发送器和普通 HTTP 接收器各一容器
data_class: 仓库合成 fixture、临时数据库与随机凭据、确定性 worker，模型调用为 0
commands:
  - {command: 'make rw3-private-check', result: PASS, exit_code: 0}
  - {command: 'make railway-core-check', result: PASS, exit_code: 0}
  - {command: 'python -m pytest -q services/health-server/tests scripts/test_rw3_private_protocol.py scripts/test_railway_synthetic_check.py', result: PASS, exit_code: 0}
  - {command: 'npm --prefix packages/openclaw-health test', result: PASS, exit_code: 0}
  - {command: 'npm --prefix packages/openclaw-health run check', result: PASS, exit_code: 0}
  - {command: 'make docs-check', result: PASS, exit_code: 0}
result: PASS
limitations:
  - 结论仅覆盖本地隔离私网的合成接入。Railway 远端基线为 RW2，公网额外路由、真实健康数据及模型均未启用。
  - 只验证 OpenClaw 与一个预登记的通用接收端。暂不支持向新接收端补发启用前的历史，也没有自动重放终态失败的操作。
---

# RW3 私网持久投递验收

**本地合成验收通过。** 四次签名上传均经 8080 进入真实 server。常驻发送器只向私网 8787 领取属于接收端的事件，使用新的签名投递；驱动仅注入故障、读取状态。OpenClaw 独立消费原 Outbox，四个批次最后产生 4 份报告，原 Outbox 的 8 个事件均已消费。

| 注入的故障 | 如何判定结果 |
| --- | --- |
| 接收器离线，随后重启 server 和发送器 | 首次尝试留下 `pending / 1 / transport`。OpenClaw 此时已有匹配的 1 条 ack。重启 server 后读回相同记录。恢复接收器后，其首次收件已落盘但响应丢失，第三次尝试收到 200；同一事件仅 1 条收件记录。 |
| 接收器已返回 2xx，发送器在回写前被 SIGKILL | 先停 OpenClaw。故障探针在发送器收到成功回执后留出中断窗口。驱动核对接收器 1 条收件、server 状态 `leased / 1` 后，从容器外终止发送器。重启接收器，替换发送器；新实例在原租约过期后用同一事件 ID 重新投递，得到 200。最终 `delivered / 2`，仍只有 1 条收件。此时 OpenClaw ack 为 0，恢复 worker 后变为 1。 |
| 接收器持续离线，随后处理新事件 | 第三个事件尝试 3 次后保留 `failed / 3 / transport`。接收器恢复后该事件收件数仍为 0。第四个事件正常调度并送达，之前的失败记录保留。 |
| 凭据、数据和网络隔离 | 8080 对持有效凭据的摘要、领取及回写请求均返回 404。普通接收器从 8787 拉取的 JSON 与已保存的 Markdown 上下文一致。worker、发送器、接收器都只有内部网络、无宿主端口和健康卷挂载。原双入口容器回归另验证未知出站请求被拒绝。 |

## 存储与回归

- [附加表](../../contracts/schema_rw3_private_delivery.sql)按接收端和事件 ID 标识送达状态。服务端在同一入库事务登记新日更新事件。测试覆盖从已有 v2 仓库启用、跳过历史、重复批次去重，以及入队失败使批次和事件一起回滚。
- 同时领取同一事件的 4 个请求仅一个成功。过期租约及旧实例的回写被拒；同一事件的终态不被覆盖。最后一次领取过期且没有结果时记录 `lease_expired`，须查接收端收件记录才能判断是否实际送达。
- 228 项 Python 测试和 84 项 OpenClaw 包测试通过。检查包括完整与缺失观测周的 Markdown、凭据过期与撤销、重放、篡改、未知字段、有限重试、错误租约与防越权。原有直接签名客户端与私网 worker 的容器回归通过。
- `make rw3-private-check` 创建专属网络与卷，用毕清除。日常 Compose 运行正常发送器；演练单独加载故障配置。服务端启用条件、签名和队列协议见[私网合同](../../contracts/post_p6_private_integration.md)。实现和用例详见[本轮文件清单](rw3_manifest.json)。先前的一次性发送与摘要协议验证保留在[第一步记录](rw3_private_protocol.md)。

本包止于首个私网接收器的本地合成验证。真实 Railway 环境上的 RW3 验收和后续工作包另行决定。
