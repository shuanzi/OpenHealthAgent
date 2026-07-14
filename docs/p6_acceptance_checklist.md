# P6 验收清单

唯一验收依据：`mvp_task_package/phases/P6_e2e_hardening_and_release_gate.md`。

| P6 验收条件 | 状态 | 证据 |
| --- | --- | --- |
| 真实或模拟 iOS 可上传 | 通过 | `scripts/p6_e2e.py` 独立生成真实 HMAC HTTP 请求并由实际 uvicorn 接收 |
| summary 可生成 | 通过 | happy/delete 场景检查 summary 存在及重建时间变化 |
| OpenClaw 拉 context 并生成 Today Brief | 通过 | 实际 `openclaw-health-worker.mjs --pull-once` 与 insight/artifact 计数 |
| 事件可 ack | 通过 | backlog 收敛与 `event.ack` audit 计数 |
| 诊断可见同步/outbox/summary/OpenClaw | 通过 | 本地只读 `scripts/p6_diagnostics.py`；HTTP endpoint 未扩权 |
| 健康 payload 不进入外部 telemetry | 通过 | 无 telemetry/analytics 依赖；E2E 和诊断输出 redaction tests |
| 高风险能力被拒绝 | 通过 | 实际 package guard + blocked audit |
| 删除本地数据路径明确 | 通过（有限制） | `docs/p6_local_runbook.md` 列出 DB/WAL/SHM/Inbox、审计删除影响和 Keychain 限制 |
| 红线未满足前不标记 public release | 通过 | release gate 固定为 **NOT READY**，并逐项映射 10 条公开发布红线；待人工确认项没有写成通过 |

指定 failure paths：server offline、OpenClaw offline recovery、duplicate、delete、partial authorization 均由 E2E harness 覆盖。security/privacy/release 静态门槛由 `scripts/p6_acceptance.py` 覆盖。

本轮未执行 manual real-device smoke test。2026-07-13 的 P5 脱敏真机证据存在，但 P6 当前构建仍需人工复核。`PrivacyInfo.xcprivacy`、Required Reason API、第三方 SDK 清单、隐私政策 URL 和最终 App Privacy 表单也仍待提交前确认。P6 自动化验收条件已满足；Private Beta 与 public release gate 未满足。
