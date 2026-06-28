# 范围护栏

本文档用于在 P0 后续阶段开始前提醒 Codex 保持 v0.7 confirmed 决策和 MVP boundaries，不扩大实现范围。

## P0 允许

- 创建 monorepo 目录结构。
- 复制并暴露 `contracts/` 和 `fixtures/` 入口。
- 新增 `make test` 与 P0 acceptance smoke。
- 新增仓库入口文档、实现假设、决策链接、范围护栏和 P0 验收清单。

## P0 不允许

- 不实现 FastAPI service、API handler、HMAC validation、ingest logic、database repository、migration、summary builder 或 baseline builder。
- 不实现 SwiftUI、HealthKit 采集、iOS Outbox、sync flow 或 UI。
- 不实现 OpenClaw agent、skill、tool wrapper、webhook、event pull worker 或 report generation。
- 不改变 MVP 范围、隐私默认值、OpenClaw 只读策略或 API 核心语义。

## MVP 禁止范围

- 不做云端 SaaS、默认外部模型、外部 telemetry 或健康 payload 上传。
- 不做 Redis / NATS / MQTT Event Bus。
- 不做多用户、家庭版、组织版、NAS / home server 安装包。
- 不做备份 / 恢复。
- 不做临床记录、药物、检验、血糖、血压、ECG 深度分析。
- 不做医疗诊断、用药建议、治疗方案、紧急判断。
- 不自动分享，不自动通知第三方。
- OpenClaw 不直接读 DB、不接收 raw samples、不写 HealthKit、不写健康仓库。
