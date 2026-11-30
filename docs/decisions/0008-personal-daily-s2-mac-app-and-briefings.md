# 0008：Personal Daily S2 桌面工作台与智能简报

2026-11-29，机主明确确认下列六项决定。本 ADR 在所列范围内补充 [0007](0007-personal-daily-v1-scope.md)，执行状态统一见 [STATUS](../STATUS.md)。本轮实现 PD-S2A 的本地能力，零模型调用；不改写 PD-S1 自然零值未观测及历史工作包的 PARTIAL 结论。

## 六项决定

1. 个人长期宿主维持单人 Railway Hobby（机主选定预算 `$5/月`），不迁移 Cloudflare。此处记录选定方案，不承诺实时套餐或最终账单；不新建云资源。
2. PD-S2 拆成 PD-S2A 与 PD-S2B。PD-S2A 为原生 SwiftUI 独立主窗口只读工作台 **OpenHealth Mac**、Mac 本机 `/local/v2/` 短快照只读 API 和独立 `desktop-read` 凭据，完全不接模型。SwiftUI 通过 HTTP 访问，不直连 DB。
3. 新增的可信桌面数据明细范围严格限 `127.0.0.1` 上的独立 `desktop_read` 凭据。该用途与 worker 凭据双向隔离。原 MVP 禁止 OpenClaw、云模型、中转服务接触 raw samples 或直连 DB 的安全底线继续生效；桌面 API 不成为 Agent tool 或公网接口。
4. PD-S2B 在 Mac 侧接单一受控第三方兼容 OpenAI Responses API 的模型，计划每日 **09:00 AM（Mac 本地时区）** 生成简报。须保留显式同意开关、最小脱敏聚合白名单 JSON、来源标注和非医疗输出后审；问答、诊断、用药、紧急判断与通知第三方不在范围内。
5. 机主有限调整 ADR 0007 的每日费用金额硬上限：PD-S2B 暂不启用每日金额硬上限，但单次 `max_output_tokens`、超时、防死循环频次上限和 `audit_log` 完整 token 用量记录仍必需。此调整不授权无界循环或 raw 数据外发，也不改动其他阶段的预算控制。
6. 智能简报采用独立版本化、双端加密协议 `daily_briefing_v2`，后续单独定义并验收；不把确定性本地快照冒充模型简报，不覆盖已有手机结果协议。PD-S2A 的 `brief.provenance` 固定为 `local_deterministic`，`cloud_audit_ref` 与 `model_label` 为 `null`，`cloud_model_enabled` 为 `false`。

## 本轮实现与边界

桌面查询的认证、十个路由、三态数值、单位和黑名单以[本机桌面只读契约](../../contracts/local_desktop_read_v2.md)为准。读取使用 SQLCipher 短时 `BEGIN DEFERRED` 快照与 `query_only`，不占用入库写事务锁；不导出原始 UUID、凭据、密文或完整审计元数据。

仓库钥匙串不可用时，运行中的进程仅用内存摘要缓存认证状态页：合法桌面凭据得到 `200` 和 `paused_key`，数据页得到 `503`。冷启动没有可用摘要时拒绝认证；不持久化密钥、不退回明文。DB 可读时实时查询撤销状态。

[中转合同](../../contracts/post_p6_ciphertext_relay.md)的上行、A1/A2、worker 和加密结果语义保持不变，因此本轮不修改该根合同或其镜像。模型接入、每日调度和双端简报协议属于 PD-S2B，本轮不实施；签名真机及桌面实际运行集成仍需独立验收。

## 同日 2A 运维决定及独立执行范围

2026-11-29，机主同时拍板采用 **2A 运维方案**：继续使用免费的 Apple Personal Team，在 profile 到期前续签；不把付费开发者计划作为 PD-S2A 的前置。续签需核对实际 profile 与签名结果，桌面状态页只展示实时读取的到期信息，本文不把历史日期当作当前签名证据。

**PD-S0 账单收口**独立安排于 2026-12-01：复核 `Nov 04–Nov 30` 周期的最终账单与停止计费，依据回读结果收口。它不属于桌面后端验收，也不因代码或文档检查通过而提前记为完成。

**iOS 同步页提示**另开独立分支，先只读排查“受保护存储暂不可用”提示滞留，再按实际原因作最小修复并复测；本次桌面后端不修改 iOS 源码、手机数据或同步状态。上述三项分别保留运维、账单和 iOS 的执行证据，不扩展为 PD-S2B 模型启用授权。
