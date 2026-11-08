# ADR 0001：Railway post-P6 适用范围

> 后续部署目标在明确范围内由 [0005 密文中转＋Mac 本地处理](0005-railway-ciphertext-relay-mac.md)替代；本决定保留原适用范围和历史依据，不以新路线回填旧方案验收。当前停点见 [STATUS](../STATUS.md)。

记录日期：2026-11-04。决策状态：`ACCEPTED`，仅限下述用户已认可范围。实施状态由 [STATUS](../STATUS.md)维护。

## 来源

来源为本项目会话中的用户明确指令：Railway 完全替代 Mac mini；首轮只用合成数据、暂不调用云模型；认可部署方案并要求完整技术文档。对应[部署方案](../railway_deployment_plan.md)和[RW 工作包](../../mvp_task_package/post_p6/railway/README.md)。这是确认范围的仓库记录，不是对全部技术细节的额外批准。

当时顺序约束：用户已认可[文档维护方案](../documentation_maintenance_plan.md)，要求先完成 D0–D2，D3 暂缓，整理后汇报；**先不要开始 Railway 实施，等用户确认后再继续**。该停点覆盖先前计划中的立即进入路径。

后续补充：D0–D2 已通过 PR #10 合并。用户现已认可单体双入口＋独立 worker，并要求先更新文档后汇报；本次拓扑及停点由 [ADR 0002](0002-railway-dual-entry-monolith.md)维护，其余范围仍按本 ADR。

## 决策与仍生效的边界

| 项目 | 原始 MVP 基线 | post-P6 补充 |
| --- | --- | --- |
| 托管 | Mac/本地 health-server | Railway 完全承载长期后端，常开 Mac mini 不作为依赖 |
| 首轮数据 | 原本地仓库 | RW0–RW2 只用合成 fixture 与独立测试凭据，不导入个人 DB/HealthKit |
| 计算 | 本地 Agent/模型约束 | 首轮确定性 worker，不调用模型、不安装 Gateway/Ollama 作为前置 |
| 存储 | SQLCipher 生产保护，测试允许显式明文 | 首轮仅 test/plaintext；真实数据仍需 RW4，不以平台磁盘加密替代 SQLCipher gate |
| 接入 | OpenClaw 专用聚合接口 | 通用 Webhook/API/Skill/Markdown 为 RW3 后续方向，完整协议尚待确定 |
| 发布 | 本地 P6/WP1/WP2 门槛 | 合成部署不代表 Beta；云发布需要适用合同与独立证据 |

继续生效：wellness/self-management、HealthKit 只读、Agent 不直接读 DB/raw samples、最小权限和审计、高风险输出拒绝；无 Event Bus、多用户、备份/恢复、诊断/用药/紧急判断、自动第三方通知或默认健康 telemetry。

补充只覆盖上述范围。原 [confirmed](../../source_decisions/decision_log_v0.7_confirmed.md)、[MVP 范围](../../mvp_task_package/01_mvp_scope_freeze.md)、[架构合同](../../mvp_task_package/02_architecture_contract.md)继续作为本地实现基线，不能按文档日期整体淘汰。

## 实施与后续决定

恢复实施后先 RW0 明确部署合同，再 RW1 本地验证、RW2 合成部署；RW2 后仍需汇报停下。方向与已有范围无须重复确认，当前用户要求的恢复实施确认必须保留。

真实数据范围与地域接受、Linux 密钥/删除、模型用途/Provider/预算、第二接入端与云版本发布分别进入后续包。预算和平台设置实施前刷新事实；本 ADR 不触发付费、创建资源、部署或数据上传。
