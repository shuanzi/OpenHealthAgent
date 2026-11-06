# 范围护栏

本文档记录阶段范围护栏，提醒 Codex 保持 v0.7 confirmed 决策和 MVP boundaries，不扩大实现范围。

当前任务范围见 [STATUS](STATUS.md)。D0–D2 已合并；本次仅授权更新单体双入口＋独立 worker 文档，完成后汇报，等待确认才开始 Railway 实施，D3 暂缓。原本地与 Railway 差异见 [范围补充](decisions/0001-railway-post-p6-scope.md)及[双入口决策](decisions/0002-railway-dual-entry-monolith.md)，不扩大到真实数据、模型或发布。

以下 P0–P2 列表保留为当时阶段边界，不约束已批准的后续阶段按其合同实现。P3–P6 的条件见 [阶段索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)。

## P0 当时允许

- 创建 monorepo 目录结构。
- 复制并暴露 `contracts/` 和 `fixtures/` 入口。
- 新增 `make test` 与 P0 acceptance smoke。
- 新增仓库入口文档、实现假设、决策链接、范围护栏和 P0 验收清单。

## P0 当时不允许

- 不实现 FastAPI service、API handler、HMAC validation、ingest logic、database repository、migration、summary builder 或 baseline builder。
- 不实现 SwiftUI、HealthKit 采集、iOS Outbox、sync flow 或 UI。
- 不实现 OpenClaw agent、skill、tool wrapper、webhook、event pull worker 或 report generation。
- 不改变 MVP 范围、隐私默认值、OpenClaw 只读策略或 API 核心语义。

## P1 当时允许

- 在 `services/health-server` 内实现 `GET /healthz`、`GET /api/v1/admin/diagnostics`、配置、DB 初始化、迁移入口、device registry、HMAC / timestamp 防重放、audit repository 和日志脱敏。
- 实现 SQLCipher / 加密存储抽象的 fail-closed guard；未接入真正加密 store driver 前不得创建 production 明文数据库。
- 不实现 summary builder、OpenClaw package、iOS HealthBridge 采集或 P3+ 业务流。

## P2 当时允许

- 在 `services/health-server` 内实现 `POST /api/v1/mobile/ingest-batch`、`GET /api/v1/mobile/sync-status`、samples/workouts/sleep_segments 入库、batch id 幂等、external_uuid/source/time range 去重、delete tombstone、单位和时区标准化、affected_dates 计算、轻事件 `event_outbox` 和 retry 状态字段。
- 不实现 summary builder、baseline builder、OpenClaw Context API、OpenClaw agent/package、webhook 调用、event pull worker、iOS HealthBridge 采集或 UI。

## MVP 禁止范围

- 不做云端 SaaS、默认外部模型、外部 telemetry 或健康 payload 上传。
- 不做 Redis / NATS / MQTT Event Bus。
- 不做多用户、家庭版、组织版、NAS / home server 安装包。
- 不做备份 / 恢复。
- 不做临床记录、药物、检验、血糖、血压、ECG 深度分析。
- 不做医疗诊断、用药建议、治疗方案、紧急判断。
- 不自动分享，不自动通知第三方。
- OpenClaw 不直接读 DB、不接收 raw samples、不写 HealthKit、不写健康仓库。
