# 01. MVP 范围冻结

## 1. MVP 目标

第一个 MVP 的目标是跑通一个本地优先、可审计、可诊断的健康数据闭环：

```text
Apple Health / HealthKit
  ↓
iOS HealthBridge App
  ↓
Mac / 本地主机 health-server
  ↓
SQLite / SQLCipher 本地健康仓库
  ↓
OpenClaw Context API
  ↓
OpenClaw health-assistant
  ↓
Today Brief / Weekly Review / Insight Inbox
```

## 2. 必须实现

```text
1. iOS 端 HealthKit 授权、只读采集、本地 Outbox、手动同步、同步状态。
2. health-server 的 ingest API、幂等、去重、单位和时区标准化、tombstone、event_outbox。
3. 本地数据库 schema、迁移、审计、诊断接口。
4. daily / weekly summary、baseline、OpenClaw context API。
5. OpenClaw health package：专用 agent、专用 skill、只读 tool、webhook / event pull、Today Brief。
6. 本地文件输出：latest-health-context.json、daily report、weekly report。
7. 端到端 happy path 与发布红线检查。
```

## 3. 明确不做

```text
商业化 / 定价 / 增长
云端 SaaS / 云同步 / 默认外部模型
备份 / 恢复
多用户 / 家庭版 / 组织版
Redis / NATS / MQTT Event Bus
NAS / home server 安装包
临床记录 / 医生协作 / 保险 / 雇主福利
医疗诊断 / 用药建议 / 紧急告警
自动分享 / 自动通知第三方
OpenClaw 直接读 DB / 直接读 HealthKit / 直接接收 raw data
```

## 4. 技术默认假设

这些是为了让 Codex 可执行的工程默认值，不改变产品决策：

```text
health-server: Python 3.12 + FastAPI + SQLAlchemy/Alembic 或等价迁移机制
DB: SQLite + SQLCipher；测试环境允许普通 SQLite，但必须显式 dev/test mode
API: OpenAPI 3.0 合约优先
iOS: SwiftUI + HealthKit + URLSession + 本地 Outbox
OpenClaw package: 自研 local-health-warehouse skill + health-assistant agent + 只读 tools
部署: Docker Compose / 本地服务，Internal Alpha 使用 LAN，Private Beta 支持 LAN / Tailscale
```

## 5. 变更规则

Codex 可以修改：

```text
目录结构
内部类名 / 函数名
数据库非核心索引
测试框架选择
日志格式中的非敏感元数据字段
```

Codex 不得修改：

```text
MVP 范围
隐私默认值
医疗边界
OpenClaw 只读边界
不做备份 / 不做 Event Bus / 不做云端 SaaS / 不做多用户
API 的核心语义
高风险能力禁用清单
```
