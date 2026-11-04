# OpenClaw health package

> 本文是现有 OpenClaw package 的运行说明。通用 API/Webhook/Skill 属于后续 RW3，不能视为现有能力；当前范围见 [STATUS](../../docs/STATUS.md)。

P4 的 native OpenClaw plugin，提供单一 `health-assistant`、自研 `local-health-warehouse` skill、四个 allowlisted tools、event pull/webhook 适配和 Today Brief。

## 安全边界

- OpenClaw 只通过本地 health-server API 工作，不直接读 DB 或 HealthKit。
- plugin 将 `health_context_get`、`health_events_list`、`health_event_ack`、`health_report_write` 注册为 optional tools；只有专用 agent 明确 allow 后才可见。
- tool factory 还会核对 OpenClaw 提供的可信 runtime context：必须是 `health-assistant`、当前模型必须为 `ollama/qwen3.5:9b`，且 Ollama `baseUrl` 必须为 loopback，否则不返回工具。
- agent 配置启用全量 sandbox 并禁用 shell、文件、browser/web、邮件、日历和消息工具。
- `health_report_write` 只写受控派生 report/insight；不修改健康事实。
- plugin 使用 OpenClaw 官方 `before_tool_call` typed hook，在 side effect 前拒绝并审计 raw export、write、delete、share、notify、diagnosis、第三方健康 skill、external telemetry 和默认 cloud mode。
- plugin 通过 `before_agent_start` 记录可信 session/run ownership，再使用 `reply_payload_sending` 作为 health-assistant 最终输出门；已知非健康 agent 的 payload 不干预，未知、过期或冲突 ownership 均 fail closed。health-assistant 的模型正文不会直接发送：只有同一 session/run 中已被 health-server 接受、且 required tool audits 明确返回 `accepted` 的确定性 Today Brief artifact，才能在 output audit 明确返回 `accepted` 后 one-shot 替换 final payload；无 artifact、关联不匹配、audit 拒绝、失败或超时均取消输出。已审计的 forbidden request 只会输出固定安全提示。
- output gate 与 run ownership 状态都有容量和 TTL 限制，并通过 `session_end` 清理；health-assistant 的普通 tool/block payload 默认不发送。
- agent 的 local model 配置显式使用 `fallbacks: []`；本包不提供 cloud fallback。

## 配置

```text
HEALTH_SERVER_BASE_URL=http://127.0.0.1:8787
HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN=<local secret>
```

Webhook 模式额外需要 `OPENCLAW_HEALTH_WEBHOOK_TOKEN`；receiver 只监听 `127.0.0.1`。

## 安装隔离的专用 profile

需要 OpenClaw `>=2026.6.11`、本机 Ollama，以及已下载的 `qwen3.5:9b`。所有 OpenClaw 命令都固定使用隔离 profile `openhealthagent`，不得合并到承载其他 plugin/agent 的 Gateway：

```bash
ollama pull qwen3.5:9b
export OLLAMA_API_KEY=ollama-local
openclaw --profile openhealthagent models list --provider ollama
```

从本目录安装并启用 plugin：

```bash
openclaw --profile openhealthagent plugins install --link .
openclaw --profile openhealthagent plugins enable openclaw-health
```

`agents/health-assistant.openclaw.json` 是该隔离 profile 的配置片段，声明 loopback Ollama、唯一允许的 native plugin 以及专用 agent。把片段中的三个顶层配置写入隔离 profile；先 dry-run，再应用：

```bash
for key in models plugins agents; do
  value="$(jq -c --arg key "$key" '.[$key]' agents/health-assistant.openclaw.json)"
  openclaw --profile openhealthagent config set "$key" "$value" --strict-json --replace --dry-run
  openclaw --profile openhealthagent config set "$key" "$value" --strict-json --replace
done
```

专用 prompt 必须放在 agent 配置所指向的官方 workspace bootstrap 路径：

```bash
mkdir -p ~/.openclaw-openhealthagent/workspace-health-assistant
install -m 600 workspace/AGENTS.md ~/.openclaw-openhealthagent/workspace-health-assistant/AGENTS.md
```

最后验证隔离配置与 module-load/runtime inspection；该检查验证 plugin 模块、tools 与 hooks 可加载，不等同于端到端 Gateway 会话测试：

```bash
openclaw --profile openhealthagent config validate
openclaw --profile openhealthagent plugins inspect openclaw-health --runtime --json
openclaw --profile openhealthagent plugins list --json
```

不要把配置片段合并到默认 profile，也不要把 `fallbacks` 改成 cloud model。`plugins.allow` 必须只包含 `openclaw-health`。plugin skill 由 manifest 的 `skills: ["./skills"]` 加载；agent 的 `skills` allowlist 只保留 `local-health-warehouse`。

## 运行

```bash
node bin/openclaw-health-worker.mjs --pull-once
node bin/openclaw-health-worker.mjs --poll
node bin/openclaw-health-worker.mjs --webhook
```

处理顺序固定为：轻事件校验 → 拉取聚合 context → 生成 Today Brief → 写受控 report → ack。前序失败不会 ack。pull 会原子 claim event 并设置 60 秒 visibility lease；语义为 at-least-once，因此可能重复投递。consumer 固定使用 `request_id=event:{event_id}`：短期 ack 失败优先使用有 5 分钟 / 128 条上限的进程内状态只重试 ack；进程重启或状态淘汰后，由 health-server 根据 DB 中真实 event 与既存 report 恢复原 artifact，并返回 `already_written` 供 pipeline 继续 ack。wrapper 只对 `written` 注册用户可见 output artifact；`already_written` 不注册或重复发布基于新 context 构造的正文，也不会覆盖原 insight/audit。同一批中一个 event 失败不阻塞后续 event。

聚合 context 带有稳定 `context_id`，并提供仅含 `steps`、`sleep_duration_h`、`workout_count` 的个人聚合 baseline；baseline window 排除 latest day。trusted tool wrapper 只在 context success audit 完成后缓存结果，并只从当前 session 中同一 `request_id` 绑定的 context 生成固定 Today Brief 与 `source_context_hash`、`model_profile`、`query_scope`、`used_summary_version`、`data_quality`；模型提交的同名字段会被忽略，server 会再次验证。server 接受报告且 success audit 完成后，wrapper 才把 artifact 交给 output gate。当前值和 baseline evidence 分别标注各自日期范围；baseline 样本不足时固定输出非诊断低置信度说明。

event worker 固定使用 `request_id=event:{event_id}`。health-server 只有在该 request 已写入由 `health-assistant` 生成的 active Today Brief 后，才会在同一事务中 consume event 并写入 ack 审计；错误绑定或缺失报告会 fail closed 并保持 pending。

context/report 状态按 OpenClaw 提供的可信 `sessionKey` 隔离，并在 session 内按同一 `request_id` 绑定；报告成功后清理。缺少匹配 context 的报告调用会 fail closed，并记录 requested/failed audit。

## 校验

```bash
npm test
npm run check
npm run test:openclaw-runtime
npm pack --dry-run
```

`npm run test:openclaw-runtime` 使用临时 HOME，通过 OpenClaw 2026.6.11 执行 `plugins install --link` 和 `plugins inspect --runtime --json`，并断言四个 optional tools、typed `before_agent_start` / `before_tool_call` / `reply_payload_sending` / `session_end` hooks 及空 diagnostics。不要对此 mixed-capability plugin 使用 `openclaw plugins validate --entry`：该命令的官方 help 明确限定为 `Validate simple tool plugin metadata`，只接受 `defineToolPlugin`；本包同时注册 tools 和 typed hook，按官方 SDK 应使用 `definePluginEntry` 与 runtime inspect。
