# 当前确认决策摘要

> 本文是 v0.7 confirmed 决策摘要，文件名中的 current 指该版本；不代表最新执行状态。有效补充见 [决策索引](../../docs/decision_links.md)，当前进度见 [STATUS](../../docs/STATUS.md)。

## 已确认阶段

```text
第 0 阶段：产品边界与架构方向
第 1 阶段：Apple Health 数据采集层
第 2 阶段：本地健康仓库设计
第 3 阶段：OpenClaw 智能层产品与安全设计
第 4 阶段：健康洞察产品体验
第 5 阶段：隐私、安全、合规与审核边界
第 6 阶段：生产工程与发布架构
```

第 7 阶段本轮不进入。

## 核心冻结

```text
产品形态：iOS HealthBridge App + Mac health-server + OpenClaw health package
医疗边界：wellness / self-management，不做诊断
采集边界：HealthKit 只读，核心数据范围，敏感数据暂缓
仓库边界：SQLite / SQLCipher，本地可信数据底座，第一版暂不做备份
OpenClaw 边界：只读，专用 agent / skill / tool，按范围拉取聚合 context
集成边界：Webhook + Outbox + OpenClaw 拉取 context，不引入 Event Bus
隐私边界：local-first，默认不云同步、不外发健康上下文、不上传健康 telemetry
发布边界：Internal Alpha → Private Beta → Limited MVP，公开 App Store 发布后置
```
