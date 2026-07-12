# OpenHealthAgent

本仓库承载健康助手第一个 MVP 的工程实现。当前完成 P0–P4：仓库与契约、health-server 本地仓库、ingest/outbox、summary/context/文件输出，以及 OpenClaw health package。P5 iOS HealthBridge App 和 P6 端到端发布硬化尚未实现。

版本来源：v0.7 confirmed 产品决策。当前阶段验收依据为 `mvp_task_package/phases/P4_openclaw_health_package.md`。

## 仓库入口

```text
apps/ios-healthbridge/        P5 iOS HealthBridge App 占位目录
services/health-server/       P1–P4 本地 health-server 与 OpenClaw API
packages/openclaw-health/     P4 native OpenClaw plugin、agent、skill 与 worker
contracts/                    MVP 契约入口
fixtures/                     MVP 验收 fixture 入口
docs/                         决策链接、范围护栏和 P0–P4 验收清单
scripts/p0_acceptance.py      P0 仓库与契约 smoke
scripts/p1_acceptance.py      P1 core store 验收
scripts/p2_acceptance.py      P2 ingest/outbox 验收
scripts/p3_acceptance.py      P3 summary/context 验收
scripts/p4_acceptance.py      P4 package-to-server 组合验收
```

## 契约与决策

- 产品决策：`source_decisions/product_plan_v0.7_confirmed.md`
- 决策日志：`source_decisions/decision_log_v0.7_confirmed.md`
- MVP 范围冻结：`mvp_task_package/01_mvp_scope_freeze.md`
- 架构契约：`mvp_task_package/02_architecture_contract.md`
- 阶段计划：`mvp_task_package/00_mvp_execution_plan.md`
- P4 验收清单：`docs/p4_acceptance_checklist.md`

## 本地校验

```bash
python3 -m pip install -r requirements-dev.txt
make test
```

`make test` 会验证根目录与 task package 的 OpenAPI/SQL schema mirrors，执行 P0–P4 acceptance、完整 health-server pytest、OpenClaw package tests/syntax/package dry-run，并在隔离临时 HOME 中用固定版本 OpenClaw 执行 plugin `install --link` 与 `inspect --runtime`。

P4 组合验收包含两条互补证据：

- `npm --prefix packages/openclaw-health run test:openclaw-runtime` 使用 OpenClaw `2026.6.11` 验证 native entry 实际加载、四个 optional tools，以及 typed `before_tool_call`、`reply_payload_sending`、`session_end` 三个 hooks。最终输出无已验证 artifact、output audit 被拒绝/失败/超时均 cancel；成功 artifact 只 one-shot 发布一次。
- `python3 scripts/p4_acceptance.py` 使用可执行 mock plugin host 调用真实 tool factories/hook，再把 package 产出的 report、ack 和 audit payload 送入 FastAPI TestClient，验证 package-to-server 字段合同和故障语义；该脚本不会把 mock host 误称为 live Gateway。

OpenClaw 隔离 profile 安装、专用 agent 配置、本地模型及 workspace prompt 步骤见 `packages/openclaw-health/README.md`。runtime 验证通过不代表用户机器上的 agent 配置、本地模型和 workspace 已安装；部署后仍应执行文档中的 profile-scoped `config validate`、runtime inspect 与 plugin inventory 检查。

## MVP 边界

P0–P4 保持 v0.7 confirmed 决策与 MVP boundaries：本地优先、OpenClaw 只读且不直接读 DB/raw samples、只使用专用 `health-assistant` 与自研 `local-health-warehouse` skill、默认本地模型、不做云端 SaaS、Event Bus、多用户、备份 / 恢复、医疗诊断、用药建议、紧急判断、自动分享或自动通知第三方。
