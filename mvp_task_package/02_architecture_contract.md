# 02. 架构契约

## 1. 三个发布单元

```text
iOS HealthBridge App
  - HealthKit 授权
  - HealthKit 只读采集
  - iPhone 本地 Outbox
  - Mac / 本地主机配对
  - 上传同步
  - 同步状态与用户控制

health-server
  - Ingestion API
  - 校验、幂等、去重、规范化
  - SQLite / SQLCipher 本地仓库
  - daily / weekly summary builder
  - baseline builder
  - event_outbox
  - OpenClaw Context API
  - 本地诊断与审计接口

OpenClaw health package
  - health-assistant agent
  - local-health-warehouse skill
  - 只读 health tools
  - webhook receiver 或 event pull worker
  - Today Brief / Weekly Review / Insight 生成
```

## 2. 两条链路

```text
数据链路：iOS HealthBridge App → health-server → 本地健康仓库
事件链路：health-server → event_outbox → OpenClaw health package
```

OpenClaw 只接收轻事件，不接收 raw samples。OpenClaw 需要上下文时，通过只读 Context API 按范围拉取聚合 context。

## 3. MVP 集成模式

```text
MVP：Webhook + Outbox + OpenClaw 拉取 context
辅助：文件 Inbox 输出 latest-health-context.json / daily report / weekly report
暂缓：Redis / NATS / MQTT Event Bus
```

## 4. 数据进入 insight 的前置门槛

```text
batch id 幂等检查
HealthKit sample 唯一键去重
单位标准化
时区标准化
source / device 保留
删除事件 tombstone 处理
日汇总可重建
baseline 生成窗口可追溯
授权状态和数据完整性可见
```

## 5. 安全默认值

```text
默认本地优先
默认不联网、不云同步、不外发健康上下文
默认不上传 telemetry 或健康 payload
OpenClaw 只读
OpenClaw 不直接读 DB
OpenClaw 不写 HealthKit / 不写健康仓库
不自动分享、不自动通知第三方
cloud mode 不在 MVP 内
```
