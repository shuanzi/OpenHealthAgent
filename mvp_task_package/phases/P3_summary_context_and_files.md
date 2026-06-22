# P3. summary / context / 文件输出

## 目标

在健康事实基础上生成可复算的 summary、baseline、OpenClaw context 和文件 Inbox 输出。

## 可改范围

允许修改：

```text
聚合任务的内部调度方式
baseline 默认窗口
报告文件模板
文件输出目录
```

不得修改：

```text
context 只提供聚合 / 范围化数据
不提供 raw export
summary 可重建
insight 可追溯
OpenClaw 不直接读 DB
```

## 任务

1. 实现 daily summary builder。
2. 实现 weekly summary builder。
3. 实现 baseline builder。
4. 实现 `GET /api/v1/openclaw/context?days=7`。
5. context 输出包含数据完整性、授权状态、时间范围和低置信度原因。
6. 实现文件输出：`latest-health-context.json`、`daily/YYYY-MM-DD.md`、`weekly/YYYY-Www.md`。
7. 实现 debounce / scheduled rebuild 的最小机制，睡眠和 workout 可被延迟修正。
8. 所有 context 查询进入 audit_log。

## 验收条件

```text
固定 fixture 生成确定性 daily / weekly summary
baseline 可根据指定窗口重建
context 不包含 raw sample dump
context 包含 generated_at、period、daily_metrics、recent_workouts、data_quality、allowed_scope
文件输出可重复生成且不会包含超范围敏感字段
每次 OpenClaw context 查询写 audit_log
```

## 测试方式

```text
aggregation golden tests
baseline window tests
context redaction tests
file output snapshot tests
audit tests
partial authorization tests
```

## 阶段完成输出

```text
summary builder
baseline builder
OpenClaw Context API
文件 Inbox 输出
P3 acceptance checklist
```
