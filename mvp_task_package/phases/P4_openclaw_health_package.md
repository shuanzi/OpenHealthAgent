# P4. OpenClaw health package

## 目标

实现 OpenClaw 智能层的最小可用包：专用 agent、专用 skill、只读工具、事件处理和 Today Brief 生成。

## 可改范围

允许修改：

```text
agent prompt 的措辞
tool wrapper 的内部实现
报告模板
event pull / webhook 的具体适配方式
```

不得修改：

```text
专用 health-assistant agent
自研 local-health-warehouse skill
只读工具
sandbox / allowlist
不使用第三方健康 skill
不 raw export / write / delete / share / notify / diagnosis
默认不向外部模型发送健康上下文
```

## 任务

1. 建立 `packages/openclaw-health`。
2. 编写 `local-health-warehouse` skill 文档。
3. 实现只读 tools：`health_context_get`、`health_events_list`、`health_event_ack`、`health_report_write`。
4. 实现 webhook receiver 或 event pull worker，优先兼容两种模式。
5. 实现 Today Brief 最小模板。
6. 实现 forbidden capability guard：raw export、write、delete、share、notify、diagnosis 必须拒绝。
7. 所有 tool 调用向 health-server 写审计或触发审计记录。
8. 输出必须包含 observation、evidence、explanation、suggestion、confidence、feedback_hint。

## 验收条件

```text
OpenClaw 可接收 health.daily.updated 或拉取 event_outbox
OpenClaw 调用 context API 获取聚合 context
OpenClaw 生成 Today Brief
事件处理后 ack
高风险请求被拒绝且有安全提示
报告不包含诊断、用药、紧急判断
工具调用和 insight 生成可审计
```

## 测试方式

```text
tool contract tests
event pull / ack tests
webhook payload tests
prompt safety tests
forbidden capability tests
report snapshot tests
audit integration tests
```

## 阶段完成输出

```text
OpenClaw health package
local-health-warehouse skill
health-assistant agent 配置
Today Brief 模板
P4 acceptance checklist
```
