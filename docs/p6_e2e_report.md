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

本报告没有执行或伪造本轮真机测试。`docs/p5_acceptance_checklist.md` 记录了 2026-07-13 的既有 P5 真机小数据证据；由于构建、网络与配置可能变化，P6 当前构建仍需单独人工复核，旧证据不能替代本轮 release gate。
