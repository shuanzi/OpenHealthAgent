# OpenHealthAgent

本仓库实现 Apple Health 只读采集、本地健康仓库和受控健康报告，属于 wellness / self-management MVP，不做医疗诊断。

恢复开发先看 [当前状态与停点](docs/STATUS.md)，再按 [文档导航](docs/README.md) 阅读 [架构地图](ARCHITECTURE.md)、适用合同和工作包。P0–P6 的历史验收与发布限制见 [阶段索引](mvp_task_package/checklists/PHASE_ACCEPTANCE.md)及 [P6 release gate](docs/p6_release_gate_checklist.md)。

演进脉络：以 [STATUS](docs/STATUS.md) 为唯一动态进度入口；现主线在 [0005](docs/decisions/0005-railway-ciphertext-relay-mac.md) 密文中转与 [0007](docs/decisions/0007-personal-daily-v1-scope.md) 个人日常路线上，经 [0008](docs/decisions/0008-personal-daily-s2-mac-app-and-briefings.md)（本机只读桌面工作台 `OpenHealthMac`）升级至 [0009](docs/decisions/0009-family-single-db-and-personal-agent-v1.md)（家庭单 SQLCipher 库 `member_id` 隔离 + 常驻 Personal Agent 同源双模接入），再由 [0010](docs/decisions/0010-insights-longevity-and-markdown-memory-v1.md) 扩充洞察、长寿与 Markdown 记忆，[0011](docs/decisions/0011-agent-daily-schedule-wakeup-v1.md) 补充确定性定时唤醒；PR #62 周复盘与安全 Markdown、PR #63 iOS SQLite/异步启动的交付及边界见 [STATUS](docs/STATUS.md)；旧 [0001](docs/decisions/0001-railway-post-p6-scope.md)–[0002](docs/decisions/0002-railway-dual-entry-monolith.md) 全云与 D3 范围保留历史记录。

## 仓库入口

```text
apps/brand/still-chamber/       双端品牌图标与发布脚本
apps/ios-healthbridge/          P5 iOS HealthBridge App
apps/macos-openhealth/          原生 SwiftUI 家庭与桌面工作台 OpenHealthMac
services/health-server/         P1–P4 本地 health-server 与 OpenClaw / Relay / Agent API
packages/openclaw-health/       P4 native OpenClaw plugin、agent、skill 与 worker
packages/relay-security/        跨端密码学、RelayPhone 与 Mac 钥匙串 Broker
packages/openhealth-agent-skill/ Personal Agent CLI、MCP stdio 桥与 Skill
contracts/                      MVP 与后续阶段契约入口
fixtures/                       MVP 验收 fixture 入口
docs/                           文档地图、当前状态、设计与 P0–P6 / FM 验收证据
scripts/p0_acceptance.py        P0 仓库与契约 smoke
scripts/p1_acceptance.py        P1 core store 验收
scripts/p2_acceptance.py        P2 ingest/outbox 验收
scripts/p3_acceptance.py        P3 summary/context 验收
scripts/p4_acceptance.py        P4 package-to-server 组合验收
scripts/p6_e2e.py               P6 实际 HTTP/server/worker 隔离 E2E
scripts/p6_diagnostics.py       P6 本地只读诊断 CLI
scripts/p6_acceptance.py        P6 privacy/release gate 静态验收
```

## 契约与决策

- 产品决策：`source_decisions/product_plan_v0.7_confirmed.md`
- 决策日志：`source_decisions/decision_log_v0.7_confirmed.md`
- MVP 范围冻结：`mvp_task_package/01_mvp_scope_freeze.md`
- 架构契约：`mvp_task_package/02_architecture_contract.md`
- 阶段计划：`mvp_task_package/00_mvp_execution_plan.md`
- P6 验收清单：`docs/p6_acceptance_checklist.md`
- P6 本地运行与删除：`docs/p6_local_runbook.md`
- P6 release gate：`docs/p6_release_gate_checklist.md`
- 密文中转与手机回程决策：[0005](docs/decisions/0005-railway-ciphertext-relay-mac.md)、[0006](docs/decisions/0006-relay-phone-results.md)
- 个人日常与家庭主线决策：[0007](docs/decisions/0007-personal-daily-v1-scope.md)、[0008](docs/decisions/0008-personal-daily-s2-mac-app-and-briefings.md)、[0009](docs/decisions/0009-family-single-db-and-personal-agent-v1.md)
- 桌面与家庭契约：[本机桌面只读契约](contracts/local_desktop_read_v2.md)、[家庭仓库与 Personal Agent 契约](contracts/family_warehouse_and_agent_v1.md)
- 洞察与定时协作：[0010](docs/decisions/0010-insights-longevity-and-markdown-memory-v1.md)、[0011](docs/decisions/0011-agent-daily-schedule-wakeup-v1.md)、[洞察、长寿与记忆契约](contracts/insights_longevity_and_memory_v1.md)、[定时协作契约](contracts/agent_daily_schedule_v1.md)、[本机 Markdown 记忆规范](docs/markdown_memory_spec_v1.md)
- Personal Agent：[通用接入指南](packages/openhealth-agent-skill/README.md)
- 家庭运维与中转评估：[家庭配置与 Agent 运行手册](docs/deployment/family_warehouse_and_agent_runbook.md)、[免费中转备选评估](docs/deployment/free_relay_options_2026.md)
- Railway 全云部署方案（已认可，未实施）：[部署设计](docs/railway_deployment_plan.md)
- Railway 详细技术文档：[技术设计与架构](docs/railway_technical_design.md)、[实现方案与验收矩阵](docs/railway_implementation_plan.md)
- Railway 工作包与首轮确认事项：[RW0–RW6](mvp_task_package/post_p6/railway/README.md)
- Mac mini 历史路线：[部署设计](docs/mac_mini_m1_docker_cloud_model_deployment_plan.md)、[MC0–MC5](mvp_task_package/post_p6/mac_mini_cloud/README.md)

## 本地校验

```bash
python3 -m pip install -r requirements-dev.txt
make docs-check
make test
make p6-check
```

`make test` 编排文档检查、全部合同/fixture mirrors、P0–P6 acceptance、`make health-server-check` 服务端/RW3 回归、OpenClaw package tests/syntax/package dry-run、iOS 检查及 P6；OpenClaw 在隔离临时 HOME 中以固定版本执行 plugin `install --link` 与 `inspect --runtime`。`make p6-check` 单独运行 P6 E2E、诊断、安全回归、隐私和 release gate 检查。这是命令覆盖说明，不是本轮全量执行结果。

当前 `ios-healthbridge-check` 绑定历史 iOS 17.2 / iPhone 15 Pro 模拟器，现代 Xcode 需按 [iOS README](apps/ios-healthbridge/README.md#自动化验证) 覆写 `-destination`；`scripts/p5_acceptance.py` 已按 ADR 0009/0010 批准范围对齐并通过静态验收，保留冻结 13 核心量值目录与全部只读、安全和依赖底线，另核对可选增强目录及文件级 Relay 导入例外。家庭 Python 套件需安装加密依赖；Mac 与 Relay Swift 套件未纳入 `make test`，须按 [Mac README](apps/macos-openhealth/README.md#构建与测试) 与 [Relay README](packages/relay-security/README.md) 分别执行 `swift test --package-path apps/macos-openhealth`、`swift test --package-path packages/relay-security`，Mac 真实后端用例还需指定装有加密依赖的 Python 环境。

普通开发依赖不安装 SQLCipher；`health-server-check` 显式排除仅依赖真实加密驱动的 `test_rw4_storage.py`，不依赖驱动的配置拒绝测试仍在普通套件内。RW4 的必需加密验收由 `make rw4-storage-tests` 在固定 Linux 验证镜像中执行，包含全部 server/RW3 测试；缺少驱动会失败，不会自动跳过。入口与限制见 [RW4 runbook](docs/deployment/rw4_local_security.md)。

P4 组合验收包含两条互补证据：

- `npm --prefix packages/openclaw-health run test:openclaw-runtime` 使用 OpenClaw `2026.6.11` 验证 native entry 实际加载、四个 optional tools，以及 typed `before_agent_start`、`before_tool_call`、`reply_payload_sending`、`session_end` 四个 hooks。最终输出无已验证 artifact、output audit 被拒绝/失败/超时均 cancel；成功 artifact 只 one-shot 发布一次。
- `python3 scripts/p4_acceptance.py` 使用可执行 mock plugin host 调用真实 tool factories/hook，再把 package 产出的 report、ack 和 audit payload 送入 FastAPI TestClient，验证 package-to-server 字段合同和故障语义；该脚本不会把 mock host 误称为 live Gateway。

OpenClaw 隔离 profile 安装、专用 agent 配置、本地模型及 workspace prompt 步骤见 `packages/openclaw-health/README.md`。runtime 验证通过不代表用户机器上的 agent 配置、本地模型和 workspace 已安装；部署后仍应执行文档中的 profile-scoped `config validate`、runtime inspect 与 plugin inventory 检查。

P6 的 `scripts/p6_e2e.py` 使用模拟 iOS 的真实 HMAC HTTP wire format、实际 uvicorn health-server 和实际 OpenClaw worker，覆盖 offline recovery、重复 batch、delete/summary rebuild、partial authorization、Today Brief、ack/audit 与高风险拒绝。它不冒充本轮真机测试；2026-07-13 的 P5 真机证据只作历史参考，当前构建仍需人工复核。

## MVP 边界

P0–P6 保持 v0.7 confirmed 决策与 MVP boundaries：本地优先、OpenClaw 只读且不直接读 DB/raw samples、只使用专用 `health-assistant` 与自研 `local-health-warehouse` skill、默认本地模型、不做云端 SaaS、Event Bus、多用户、备份 / 恢复、医疗诊断、用药建议、紧急判断、自动分享或自动通知第三方，也不作商业化或公开发布承诺。
