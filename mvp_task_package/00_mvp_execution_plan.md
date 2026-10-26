# 00. 第一个 MVP 阶段执行计划

## 总体执行原则

本执行计划面向 Codex 实现。每个阶段都包含：目标、可改范围、验收条件、测试方式。阶段之间按顺序推进，前一阶段未通过验收，不进入后一阶段。

```text
P0：仓库与契约启动
P1：health-server 核心与本地仓库
P2：ingest API 与 event_outbox
P3：summary / context / 文件输出
P4：OpenClaw health package
P5：iOS HealthBridge App
P6：端到端硬化与发布门槛
```

## P0：仓库与契约启动

目标：建立 monorepo、冻结接口与测试夹具，让后续阶段不在范围上漂移。  
可改范围：目录结构、工具链、测试框架、代码风格。  
不可改：MVP 范围、隐私边界、API 核心语义、高风险禁用能力。  
验收条件：项目可安装 / 可启动测试；OpenAPI、schema、fixture、guardrails 文档齐备；CI 或本地测试命令存在。  
测试方式：文档存在性检查、OpenAPI lint、schema smoke test、fixture JSON 校验。

## P1：health-server 核心与本地仓库

目标：实现 health-server skeleton、本地数据库、迁移、配置、安全基础、审计和诊断接口。  
可改范围：内部模块拆分、ORM 选择、迁移工具、配置文件格式。  
不可改：SQLite / SQLCipher 主路线、默认不上传外部 telemetry、审计必需。  
验收条件：`/healthz`、`/api/v1/admin/diagnostics` 可用；数据库迁移可重复执行；加密数据库或 dev/test 明示开关存在；HMAC 验证模块完成。  
测试方式：配置测试、migration 测试、HMAC 单元测试、审计写入测试、诊断接口 contract 测试。

## P2：ingest API 与 event_outbox

目标：实现 iOS 批量上传、幂等、去重、单位 / 时区标准化、tombstone、event_outbox。  
可改范围：内部入库策略、错误码细节、重试间隔。  
不可改：批量上传语义、OpenClaw 不接收 raw data、日志不保存健康 payload。  
验收条件：重复 batch 不重复入库；重复 sample upsert；删除事件形成 tombstone；affected_dates 正确；event_outbox 生成轻事件；失败可重试。  
测试方式：ingest contract 测试、fixture replay、重复 / 删除 / 更新 golden test、日志脱敏测试。

## P3：summary / context / 文件输出

目标：实现 daily / weekly summary、baseline、OpenClaw Context API、文件 Inbox 输出。  
可改范围：summary 字段的内部计算顺序、baseline 窗口默认值、文件输出目录。  
不可改：context 只给聚合数据；不能提供 raw export；summary 可重建；insight 可追溯。  
验收条件：固定 fixture 生成确定性 summary；context API 带范围、带数据完整性说明；latest-health-context.json 和 daily / weekly report 文件可生成。  
测试方式：aggregation golden tests、baseline tests、context redaction tests、file output snapshot tests。

## P4：OpenClaw health package

目标：实现 health-assistant agent、local-health-warehouse skill、只读工具、webhook / event pull、Today Brief 生成。  
可改范围：agent 内部 prompt、tool wrapper 实现、报告模板。  
不可改：只读、allowlist、sandbox、禁止第三方健康 skill、禁止 raw export/write/delete/share/diagnosis。  
验收条件：OpenClaw 可接收事件或主动拉取事件；能调用 context API；能生成 Today Brief；调用和 insight 进入 audit_log；高风险请求被拒绝。  
测试方式：tool contract tests、event ack tests、prompt safety tests、forbidden capability tests、audit tests。

## P5：iOS HealthBridge App

目标：实现 iOS 授权向导、HealthKit 只读采集、本地 Outbox、配对、上传、同步状态。  
可改范围：UI 布局、Outbox 存储实现、批次大小、后台同步触发策略。  
不可改：只读 HealthKit、分组授权、核心数据范围、敏感数据暂缓、默认不云同步。  
验收条件：可请求核心 HealthKit 权限；可采集 MVP 指标；断网写入 Outbox；网络恢复上传；同步状态显示；可手动重新同步。  
测试方式：HealthKit adapter fixture tests、Outbox persistence tests、mock server API tests、UI smoke tests、no-write HealthKit static check。

## P6：端到端硬化与发布门槛

目标：把 iOS、health-server、OpenClaw 串成 Internal Alpha / Private Beta 可用闭环。  
可改范围：部署脚本、诊断面板文案、安装说明、测试命令。  
不可改：发布红线、隐私默认值、MVP 禁用能力。  
验收条件：端到端 happy path 通过；本地诊断面板可排障；删除本地数据路径明确；隐私 / App Review 材料草案齐备；公开发布红线清单通过。  
测试方式：E2E happy path、failure path、security regression、privacy checklist、release gate checklist。
