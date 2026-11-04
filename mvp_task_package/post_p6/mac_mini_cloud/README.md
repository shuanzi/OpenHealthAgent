# Mac mini＋云模型工作包草案

> 2026-11-04 方向更新：用户已认可 Railway 完全替代 Mac mini。当前部署路线为 [Railway 工作包](../railway/README.md)，技术文档已补齐、实施未开始。以下日期、状态和待决事项保留为 2026-10-26 的历史快照，不代表其他 worktree/thread 的最新进展，也不构成继续部署 Mac mini 或调用模型的授权。可复用实现和验证在 RW0 核实。

日期：2026-10-26。计划状态：`DRAFT / AWAITING_USER_CONFIRMATION`。所有 MC 工作包均为 `NOT_STARTED`。

本轮只拆分计划，不实现 Docker/cloud mode，不连接目标机、不调用 Provider、不发送真实健康数据。用户要求先审阅计划，确认或调整后再继续。

## 基线与适用范围

- P0–P6 基线已通过 [PR #9](https://github.com/shuanzi/OpenHealthAgent/pull/9) 合并到 `main`，merge commit 为 `db0b47de2308c68842996b03640b36343476363e`。
- 本计划在基于该提交创建的 `codex/mac-mini-cloud-development` 分支准备。
- 上位部署设计：[Mac mini Docker＋云模型部署方案](../../../docs/mac_mini_m1_docker_cloud_model_deployment_plan.md)。其中 2026-07-19 目标机盘点是历史快照，MC0 必须刷新。
- 这是独立的 post-P6 工作，不改写 v0.7 confirmed、P0–P6 验收结论，不称为 P7。显式 cloud mode 的合同变更由 MC2 单独记录。
- 保持现有 `openclaw-tools` 容器、进程、端口、profile、network、volume、workspace 和 secret；新建独立 health Gateway。
- 不在 Mac mini 下载或运行本地模型；合成数据阶段保留确定性 worker，不需要 Ollama。真实 cloud mode 始终显式开启且没有 fallback。

## 当前代码需要补齐的实际差距

1. 没有 Dockerfile、Compose、secret-file 入口或容器验收命令。
2. `lib/events.mjs` 的 worker 直接调用 context/report/ack 工具，`lib/tools.mjs` 生成确定性 Today Brief；这条链路没有执行模型推理。不能将它的成功计作云模型成功。
3. plugin runtime、agent、report wrapper、server 和 OpenAPI 都限制 `ollama/qwen3.5:9b`。需要同时维护运行时检查、精确模型 allowlist 和 provenance，不能只替换配置或伪造 model_profile。
4. worker 与 Gateway 当前通过同一 `HEALTH_SERVER_OPENCLAW_CONTEXT_TOKEN` 认证；原方案要求 worker 不持有 Gateway token。MC1/MC2 必须形成独立凭据与权限合同，不得以改文件名但复用同值冒充隔离。
5. SQLCipher 尚未接通，iOS 删除 UX 与当前签名构建验证仍未闭合。它们不阻塞合成数据 smoke，但阻塞 MC5 的真实数据验证。
6. 本轮服务端 193、OpenClaw 82、P5 scanner 62、P6 54 项测试通过；完整 `make test` 在 iOS Simulator 步骤失败：CoreSimulator 1171.7.0 与 Xcode 需要的 1174.9.2 不匹配，指定 iOS 17.2 destination 不可用。MC0 记录并确定修复路径；本轮未修复主机工具链。

## 工作包和实施顺序

| 顺序 | 工作包 | 交付物 | 完成判据 |
| --- | --- | --- | --- |
| 1 | [MC0 基线与实施条件](MC0_baseline_and_prerequisites.md) | 目标机新盘点、工具链和镜像来源记录、阻断项清单 | 信息有日期与证据；已区分可执行项和待决项 |
| 2 | [MC1 Core 容器化与合成数据](MC1_core_containerization.md) | ARM64 core、ingress、worker、secret 入口、容器 E2E | 本地合成数据可入库、生成受控报告、ack、重启恢复；云调用为零 |
| 3 | [MC2 云模式合同与决策](MC2_cloud_contracts.md) | Provider/Model/endpoint、最小 context、同意和审计合同 | 本包所需用户决定已确认；合同、fixture 和失败测试可执行 |
| 4 | [MC3 独立 Gateway 与出口](MC3_gateway_and_egress.md) | Gateway、proxy、隔离网络、secret、部署检查 | 假 Provider 验证可用；直连、越界域名、凭据复用等负向探针失败 |
| 5 | [MC4 目标机合成数据联调](MC4_target_synthetic_acceptance.md) | 已 pin 镜像部署、真实 Provider 合成请求、证据与回滚记录 | 真实云请求可追溯，合成全链路可恢复，既有 OpenClaw 保持正常 |
| 6 | [MC5 真实数据受控验收](MC5_personal_data_acceptance.md) | 当前签名 iOS＋加密仓库＋最小云 context 的小样本报告 | WP1、TLS、同意、删除和真实断网恢复前置均满足；仍只评估 Internal Alpha |

建议先确认并执行 MC0 → MC1，先得到不依赖 Provider 的可运行 core；MC2 的产品决定可以在这期间补齐，然后依序执行 MC2 → MC3 → MC4。

[WP1 Production Security Hardening](../WP1_production_security_hardening.md) 可以在 MC1 后准备，其合同和真实设备验收必须在 MC5 前完成。MC0–MC4 仅使用合成数据，不把 SQLCipher 未完成当作全部开发都无法推进的理由。

[WP2 Private Beta Gate](../WP2_private_beta_release_candidate_gate.md) 包含默认本地模型、无 cloud mode 的旧验收条件，不能直接替云版本背书。若后续目标扩大到云版本 Beta，应先形成明确的 RC gate 补充决策；本计划不改写 WP2，也不包含 TestFlight、邀请、App Review 提交或公开发布。

## 需要用户确认的事项

以下均待确认；已有的“Mac mini＋云模型方向”授权不等于以下具体选项已确定。确认覆盖整段计划时，在该范围内连续执行，不逐个文件或常规实现选择重复请求批准。

| ID | 决定 | 建议草案或待填内容 | 最晚影响工作包 |
| --- | --- | --- | --- |
| D1 | 计划与首轮范围 | 先执行 MC0＋MC1，仅合成数据；其余保持待进入。也可指定确认整条顺序或调整拆分 | 全部实施之前 |
| D2 | 云模型首版用途 | 先验证专用 agent 的受控调用与聚合解释，保留确定性 Today Brief；若要让模型直接撰写可持久化报告，须在 MC2 明确输出校验和报告合同 | MC2 |
| D3 | 唯一 Provider、Model、精确 HTTPS API base URL | 用户指定；同时明确合成请求的调用预算与 Provider 数据处理政策。不在聊天或仓库填写 API key | MC2；真实调用最晚 MC4 |
| D4 | iPhone 接入方式 | 可信 LAN TLS 或 Tailscale HTTPS；MC0 先核实两者实施条件，再由用户选择 | MC5 前；MC4 如验证该入口也需先确定 |
| D5 | 真实数据范围与存储/删除语义 | 是否进入个人真实健康数据、允许外发的指标/时间范围；复用 WP1 的 driver、密钥、旧明文库和三类删除合同确认流程 | WP1 / MC5 |

镜像 digest、ARM64 支持、容器资源限制、secret-file 技术能力、proxy 兼容性和测试结果由工程侧核查，不要求用户凭空确认；遇到会改变合同的差异才报告具体选择。

## 通用验收和交接

- 每包交付修改文件、执行命令、实际结果、未完成项和下一包是否满足进入条件。命令成功、容器 running、发出云请求分别记录，不互相替代。
- 仅保存脱敏状态、计数、版本、commit/digest 和时间；不提交凭据、健康值、raw payload、设备/账号标识或目标机地址。
- 下文规划的 Docker/cloud 检查命令当前均不存在，不得将工作包文档当作已实现的命令或已通过证据。
- 首个部署不自动接管、迁移或删除既有数据库。若发现必须改变 schema，按原方案另行明确迁移/恢复方案；不在部署脚本中默默处理。
- 当前停点是提交此草案供用户确认。确认前不启动 MC0–MC5 的执行。
