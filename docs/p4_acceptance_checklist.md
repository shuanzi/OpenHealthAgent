# P4 验收清单

> 阶段历史记录：正文中的“当前/本轮”和结果属于该阶段当时范围。当前汇总见 [阶段历史索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)及 [STATUS](STATUS.md)；本次文档整理不改写历史测试结果。

验收依据：`mvp_task_package/phases/P4_openclaw_health_package.md`。本清单只覆盖 P4，不声明 P5、P6 或用户机器部署完成。

## 交付物与边界

- [x] `packages/openclaw-health` 包含 native entry、manifest、worker、event pull/loopback webhook 和 Today Brief。
- [x] 仅提供一个 `health-assistant` 配置片段；隔离 profile 固定使用 loopback `ollama/qwen3.5:9b`、无 fallback，`plugins.allow` 只含本 plugin，sandbox 为 `all`，tool allowlist 精确为四个 P4 tools。
- [x] 自研 `local-health-warehouse` skill 和 workspace `AGENTS.md` 明确只读、聚合 context、六字段报告与医疗/外发边界；不加载第三方健康 skill。
- [x] `health_context_get`、`health_events_list`、`health_event_ack`、`health_report_write` 注册为 optional tools；factory 只对专用 agent + 固定本地 model 返回工具。
- [x] event pull 与 loopback webhook 共用轻事件校验和处理管线，不信任事件内的 `context_url`；pull 以事务原子 claim、设置 60 秒 visibility lease，按 at-least-once 语义允许重复投递，consumer 固定用 `event:{event_id}` 幂等处理；顺序为 context → report → ack，前序失败不 ack。
- [x] Today Brief 固定包含 observation、evidence、explanation、suggestion、confidence、feedback_hint；当前值与个人 baseline evidence 分别使用各自日期范围。
- [x] 聚合 context 携带稳定 `context_id` 与排除 latest day 的个人聚合 baseline；trusted wrapper 构造固定 report 与 provenance，server 按当前 context 逐字段验证并写入 insight 和脱敏审计。baseline 样本不足时输出固定非诊断低置信度说明。

## Forbidden capability 与可靠性

- [x] `before_tool_call` 在副作用前拒绝 raw export/sample dump、write、delete、share、notify、diagnosis、第三方 health skill、external telemetry、默认 cloud mode 和未知工具，并产生安全提示与 bounded blocked audit；audit transport 失败时仍拒绝。
- [x] 模型只能调用最小 report schema，不能提交可见正文或 provenance；wrapper 忽略越权字段，server 只接受由当前聚合 context 推导出的固定 Today Brief，语言变体不能绕过。
- [x] audit API 只接受固定 `health-assistant` 与扁平、allowlisted query/date scope，不允许嵌套 raw-like 健康记录进入 `audit_log`。
- [x] ack 拒绝空白、非字符串和超长 `request_id`，并强制 `event:{event_id}` 与已写入的 active Today Brief 一一绑定；错误绑定或缺报告时事件保持 pending，且不把恶意对象写入审计。
- [x] 无效 outbox payload 被标记 failed 并审计，不能占据 limit 窗口饿死后续合法事件。
- [x] P2 `health.raw.ingested` 只作为 server-side bookkeeping 在 event pull 时以 ID-only 路径原子标记 consumed 并写脱敏审计；它不进入 OpenClaw 返回值或 ack API，合法轻事件 ack 后 sync-status 与 diagnostics backlog 可归零。
- [x] context 只有构建成功后才记录 success；失败记录 failed，不产生 false-success。
- [x] insight 与两条 audit 先同事务提交为 source of truth，再原子物化 artifact；artifact 失败保留 DB 记录并可由完全相同重试重建，DB commit 失败不调用 materialize；并发写使用唯一临时文件。
- [x] ack 消费状态与 `event.ack` audit 同事务提交；audit 失败时 event 保持 pending。
- [x] 冻结的 `schema_contract_v1.sql` 未被改写，P4 provenance columns 由镜像的 `schema_contract_v2.sql` 显式迁移，当前版本为 v2。
- [x] 同一 `request_id` 的完全相同 report 重试返回 `written`；event-bound mismatched 重试仅在 DB 中存在真实 event/对应 report 时以 `already_written` 跨 worker 重启恢复原 artifact，wrapper 不为 recovery 注册 output artifact，只继续 ack；unsafe/forged retry 仍 400、普通合法冲突仍 409。进程内 ack-only 状态有 5 分钟 / 128 条上限，同批单事件失败不阻塞其他事件。
- [x] trusted context 按 `sessionKey` 与 `request_id` 双层隔离并有容量上限；交错 session/request 不串扰，缺少匹配 context 的 report 失败也产生 requested/failed audit。

## 可执行证据

```bash
make contract-mirrors
python3 -m pytest services/health-server/tests
npm --prefix packages/openclaw-health test
npm --prefix packages/openclaw-health run check
npm --prefix packages/openclaw-health run test:openclaw-runtime
npm pack ./packages/openclaw-health --dry-run
python3 scripts/p4_acceptance.py
make test
git diff --check
```

- `test:openclaw-runtime` 在临时 HOME 中用固定 OpenClaw `2026.6.11` 执行 `plugins install --link` 和 `plugins inspect --runtime --json`，断言 native plugin loaded、四个 optional tools、typed `before_agent_start` / `before_tool_call` / `reply_payload_sending` / `session_end` 四个 hooks 和空 diagnostics。这是 native entry 的 module-load/runtime inspection 证据，不等同于 live Gateway 会话。
- `scripts/p4_acceptance.py` 启动可执行 Node mock plugin host，实际调用 production registration factories、optional tool execute、`before_agent_start` 与 `before_tool_call` hooks；随后把 package 产出的 report、ack、audit payload 交给 FastAPI TestClient。它验证 package-to-server 字段合同、审计与故障语义，但不会冒充 live Gateway。
- health-server pytest 覆盖受控 report/provenance、audit metadata 边界、claim/redelivery concurrency、ack 原子性、poison event、context failed audit、DB-first artifact/commit failure、跨重启 event recovery 与 `already_written`、schema v2、并发与幂等；Node tests 覆盖 loopback local model/隔离配置、forbidden/output hooks、session/request 交错、precondition audit、模型字段伪造、bounded ack-only retry、report status fail-closed、批次隔离和 Today Brief snapshot/period。context success audit 拒绝/失败后不可复用，旧慢请求也不能覆盖较新的同 request attempt；output gate 只放行已知非健康 agent，未知、冲突、过期 ownership 以及 health-assistant 无 artifact、recovery `already_written`、audit 拒绝/失败/超时均 cancel，只有新/完全相同 `written` artifact 可 one-shot 发布。

## 部署时仍需执行

runtime load 测试不会修改用户 HOME，也不会安装 agent 配置、本地模型或 workspace prompt。实际部署必须按 `packages/openclaw-health/README.md` 使用隔离 profile 安装 fragment/workspace、验证 Ollama 模型，再运行 profile-scoped `config validate`、`plugins inspect --runtime` 与 plugin inventory 检查。
