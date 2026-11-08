# Railway 全云部署工作包

> 本目录保留原全云路线及 RW0–RW4 证据关联。当前目标和下一步改为 [RM 工作包](../relay_mac/README.md)，范围差异见 [0005](/docs/decisions/0005-railway-ciphertext-relay-mac.md)。以下顺序不再自动驱动后续执行。

日期：2026-11-04。本文维护包级依赖和进入/退出条件；当前执行状态唯一来源为 [STATUS](../../../docs/STATUS.md)。

用户已认可 Railway 全云方向及“health-server 单体双入口＋独立 worker”，以下约定工作包的依赖与停点，D3 暂缓。首轮仍为 RW0–RW2、合成数据、零模型调用，RW2 后停下汇报。部署边界见 [ADR 0002](../../../docs/decisions/0002-railway-dual-entry-monolith.md)，文档完成不能自动进入 RW0。

上位方案：[Railway 全云部署方案](../../../docs/railway_deployment_plan.md)。

技术设计：[架构、接口、存储与运行设计](../../../docs/railway_technical_design.md)。实施方案：[修改点、步骤与 T01–T26 验收矩阵](../../../docs/railway_implementation_plan.md)。

## 首轮交付

已认可的首轮顺序为 RW0 → RW1 → RW2：得到独立 Railway 合成测试环境，完成 HTTPS/HMAC ingest → summary/context → 确定性 Today Brief → ack/audit，并验证重启、重复请求、backlog 恢复与兼容版本回滚。

首轮不需要真实 iPhone、真实健康数据、模型 Provider 或 API key，也不需要常开 Mac mini。开发机上运行的测试客户端可以在验收后退出，worker 和仓库继续由 Railway 承载。

| 包 | 交付物 | 进入条件与停点 |
| --- | --- | --- |
| [RW0 平台基线与合成部署合同](RW0_platform_and_contract.md) | 平台差异表、部署合同、配置和费用核对 | 首轮范围已认可；实施开始时核实事实，实质冲突先解决 |
| [RW1 Core 打包与本地合成验证](RW1_core_packaging.md) | amd64 镜像、逐服务配置、合成测试驱动和回归证据 | RW0 必需合同明确；本包不创建云资源 |
| [RW2 Railway 合成部署验收](RW2_synthetic_deployment.md) | 双入口 server＋独立 worker，共 2 服务＋1 Volume、真实 HTTPS E2E、重启/回滚报告 | RW1 通过，账号/区域/费用/部署已获确认；完成后停下汇报 |
| [RW3 通用接入](RW3_generic_integration.md) | 通用 API、Skill、Markdown、业务 Webhook 与第二接入端 | 首轮后另行确认，仅合成数据 |
| [RW4 云仓库安全](RW4_cloud_storage_security.md) | SQLCipher、云端密钥/设备凭据/删除合同及测试 | 首轮后另行确认；先用合成数据验证 |
| [RW5 云模型受控接入](RW5_cloud_model.md) | 模型合同、出口控制、可审计最小请求与输出 | 另行确认用途、Provider、费用和控制方案 |
| [RW6 个人数据验收](RW6_personal_data_acceptance.md) | 当前签名 iPhone、小样本同步与撤回/删除证据 | RW4 通过且真实数据获准；启用模型时还须 RW5 通过 |

依赖：RW0 → RW1 → RW2 → 停止汇报。后续 RW3、RW4 可分别准备；RW5 若依赖新接口则先完成 RW3 对应契约。RW6 无模型模式依赖 RW4，有模型模式同时依赖 RW5。任何后续包不会因首轮通过而自动获准执行。

## 已认可方案与执行核对

已经认可的方向不再询问：全云替代 Mac mini、单体双入口＋独立 worker、首轮 RW0–RW2、合成数据、模型调用为 0、首轮后停下汇报。当前停点以 STATUS 和用户最新指令为准。

规划默认值（R1–R3）及平台核对责任统一见 [部署方案](../../../docs/railway_deployment_plan.md)的发布、成本和停止章节。工作包不再复制预算/区域表，实施时按同一来源核实变化。

以下决定延后，不阻塞首轮：首个非 OpenClaw 接入端、真实数据范围和地域接受条件、production DB 密钥方案、模型 Provider/用途/预算、云版本发布门槛。

## 实施约束与基线

- P0–P6 confirmed 和合同继续作为既有行为依据；在独立 post-P6 合同中明确 Railway 托管例外，不改写历史。
- 首轮只有合成设备凭据，应用显式 test/plaintext；不得称 production 或连接真实 HealthKit。真实数据之前必须关闭 SQLCipher、凭据和删除阻断项。
- 不增加 Redis/NATS/MQTT、PostgreSQL 迁移、多用户、备份/恢复或公开发布。确定性 worker 不要求 OpenClaw Gateway 或 Ollama。
- 原 [MC 工作包](../mac_mini_cloud/README.md) 保留为历史路线，不再作为新增 Mac mini 部署的执行入口。是否有可复用代码以其他分支当前证据为准。
- [WP1](../WP1_production_security_hardening.md) 的 Mac Keychain/本地删除条件和 [WP2](../WP2_private_beta_release_candidate_gate.md) 的无 cloud 条件不能直接为 Railway 背书；RW4/RW6 给出明确补充，而非把旧 gate 标成通过。

## 验证入口和证据

已有命令：`make contract-mirrors`、`make p6-check`、health-server pytest、package test/check、`python3 scripts/p6_e2e.py`。实际执行时先核实命令所需参数与环境，不把列表当作已跑结果。

规划中的新入口：`make railway-core-check`（RW1）、`make railway-synthetic-check`（RW2）。各入口的实际覆盖范围见 STATUS 链接的证据。远端入口不得在测试时隐式创建、删除或重新部署资源；破坏性故障演练只能操作首轮明确授权的独立 synthetic 环境。

每包交付：完成内容、变更文件、测试命令、测试结果、未完成项、是否满足本包验收、是否触碰禁止范围。代码测试、平台部署成功、业务 E2E、真机验收和 Provider 请求分别记录。环境不可用不得 skip 后计作通过。

运行证据随工作包提交，本地或远端合成验收仅适用于对应环境。
