# P6 验收清单

> 阶段历史记录：正文中的“当前/本轮”和结果属于该阶段当时范围。当前汇总见 [阶段历史索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)及 [STATUS](STATUS.md)；本次文档整理不改写历史测试结果。

唯一验收依据：`mvp_task_package/phases/P6_e2e_hardening_and_release_gate.md`。

| P6 验收条件 | 状态 | 证据 |
| --- | --- | --- |
| 真实或模拟 iOS 可上传 | 通过 | `scripts/p6_e2e.py` 独立生成真实 HMAC HTTP 请求并由实际 uvicorn 接收；2026-07-14 既有已安装 HealthBridge 的真机链路 smoke 中配对验证 200、四个 ingest batch 均 202 |
| summary 可生成 | 通过 | happy/delete 场景检查 summary 存在及重建时间变化 |
| OpenClaw 拉 context 并生成 Today Brief | 通过 | 实际 `openclaw-health-worker.mjs --pull-once` 自动化；真机 smoke 的 context API 200、合同顶层字段齐全、forbidden raw path 计数为 0，并生成 4 条 insight |
| 事件可 ack | 通过 | 自动化 backlog 收敛；真机 smoke 中 worker 离线时 pending=8，启动 `openclaw-health-worker.mjs --poll` 后 consumed=8、backlog=0 |
| 诊断可见同步/outbox/summary/OpenClaw | 通过 | 本地只读 `scripts/p6_diagnostics.py`；真机 smoke 显示 server、DB/schema、iOS sync/summary、OpenClaw 均正常；HTTP endpoint 未扩权 |
| 健康 payload 不进入外部 telemetry | 通过 | 无 telemetry/analytics 依赖；E2E 捕获实际 uvicorn 与 OpenClaw worker 的 stdout/stderr，并扫描本次配置的明文标识、具有健康语义的字段/结构化值 markers 和 synthetic health-value canary；真实子进程只泄漏 synthetic metric/value/unit/time 时均 fail closed，通用 JSON 字段但值不匹配时不误报；诊断另有输出 redaction tests。此扫描不是通用 DLP，不覆盖未配置或编码变形后的内容 |
| 高风险能力被拒绝 | 通过 | 实际 package guard + blocked audit |
| 删除本地数据路径明确 | 通过（有限制） | `docs/p6_local_runbook.md` 列出 DB/WAL/SHM/Inbox、审计删除影响和 Keychain 限制 |
| 红线未满足前不标记 public release | 通过 | release gate 固定为 **NOT READY**，并逐项映射 10 条公开发布红线；待人工确认项没有写成通过 |

指定 failure paths：server offline、OpenClaw offline recovery、duplicate、delete、partial authorization 均由 E2E harness 覆盖。security/privacy/release 静态门槛由 `scripts/p6_acceptance.py` 覆盖。

2026-07-14 已针对既有已安装 HealthBridge 执行脱敏 manual real-device 链路 smoke，但当前 P6 commit 因本机缺少 Development Team/签名 identity 未重新签名安装。P6 commit 未修改 iOS source 仅用于说明本阶段改动范围，不能证明已安装二进制对应当前 commit；该证据不能满足 current signed build gate。本轮没有重新执行网络断开/切换，只验证了初始本地 Outbox 保留与 worker offline recovery。`PrivacyInfo.xcprivacy`、Required Reason API、第三方 SDK 清单、隐私政策 URL 和最终 App Privacy 表单也仍待提交前确认。P6 自动化验收条件已满足；Private Beta 与 public release gate 未满足。
