# 当前项目状态

核对日期：2026-11-04。代码基线：`9fef15d11d3be1885d326f0703d6251596c83660`。
范围：`codex/generic-health-integration-design` 分支。D0–D2 验收基于当时未提交的工作区，快照见验收报告；提交和 PR 状态以 Git/GitHub 为准，本页不代表 main 或远端部署状态。

**D0–D2 文档整理已完成，当前停点为向用户汇报并等待确认；先不要开始 Railway 实施。D3 暂缓。** Railway 全云方向、首轮合成数据与零模型调用已经认可，恢复实施需用户明确确认；不会因文档完成自动进入 RW0。

## 工作包状态

本表是当前执行状态的唯一维护位置。决策/执行/验证分开记录；具体验收定义仍以工作包为准。`PASS` 只覆盖链接报告的范围，不代表产品发布就绪。

| ID | 决策 | 执行 | 验证 | 证据 |
| --- | --- | --- | --- | --- |
| D0 | ACCEPTED | DONE | PASS | [来源核对验收](evidence/d0_d2_acceptance.md#d0) |
| D1 | ACCEPTED | DONE | PASS | [导航与语义整理验收](evidence/d0_d2_acceptance.md#d1) |
| D2 | ACCEPTED | DONE | PASS | [检查与维护机制验收](evidence/d0_d2_acceptance.md#d2) |
| D3 | PROPOSED | NOT_STARTED | NOT_RUN | 用户明确暂缓；不作为 Railway 前置 |
| RW0 | ACCEPTED | NOT_STARTED | NOT_RUN | [平台与合同工作包](../mvp_task_package/post_p6/railway/RW0_platform_and_contract.md)；等待恢复实施确认 |
| RW1 | ACCEPTED | NOT_STARTED | NOT_RUN | [Core 打包工作包](../mvp_task_package/post_p6/railway/RW1_core_packaging.md) |
| RW2 | ACCEPTED | NOT_STARTED | NOT_RUN | [合成部署工作包](../mvp_task_package/post_p6/railway/RW2_synthetic_deployment.md)；完成后仍须汇报停下 |
| RW3 | PROPOSED | NOT_STARTED | NOT_RUN | [通用接入](../mvp_task_package/post_p6/railway/RW3_generic_integration.md)；具体协议与执行待确认 |
| RW4 | PROPOSED | NOT_STARTED | NOT_RUN | [云仓库安全](../mvp_task_package/post_p6/railway/RW4_cloud_storage_security.md)；真实数据前置 |
| RW5 | PROPOSED | NOT_STARTED | NOT_RUN | [云模型](../mvp_task_package/post_p6/railway/RW5_cloud_model.md)；用途、Provider、费用和控制待确认 |
| RW6 | PROPOSED | NOT_STARTED | NOT_RUN | [个人数据验收](../mvp_task_package/post_p6/railway/RW6_personal_data_acceptance.md)；需明确数据授权 |

## 已有基线与证据限制

- P0、P4、P5、P6 有明确历史结果；P1–P3 有实现、清单及 Git 记录，但独立历史运行证据不足，不能仅据描述回填为完整通过。详见[阶段历史索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)和[D0 核对记录](evidence/d0_inventory.md)。本次文档检查不替代全量业务回归。
- 本地 Private Beta 与 public release 继续引用 [P6 发布门槛的 NOT READY 结论](p6_release_gate_checklist.md)。P5 历史真机通过不代表当前签名构建通过，P6 自动化通过不代表发布通过。
- infra worktree 的未提交 MC0/MC1 产物尚未集成。其报告记载 MC0 目标机盘点未完成、MC1 容器内部阶段通过但完整宿主入口未通过；本轮只读核对文件，未重跑其测试或刷新目标机。归属、报告摘要与 hash 见 D0 记录。
- Railway 现有文件是目标设计。此工作区没有部署实现；本轮不查询或修改云资源，不由旧账号快照推断云端实时状态。

## 待处理事项

| 事项 | 下一步与归属 |
| --- | --- |
| 文档整理交付后的停点 | 向用户汇报；明确确认后才恢复 RW0，D3 保持暂缓 |
| P1–P3 历史证据不足 | 保留待核实；需要新的验收结论时运行适用检查并记录新证据，不伪造历史日期 |
| MC0/MC1 可复用实现 | RW0 恢复后按实际分支和未提交差异选择性集成，不能直接当作 Railway 验收 |
| 生产数据保护与删除 | RW4：SQLCipher、Linux 密钥生命周期、凭据撤销、防重放与删除语义 |
| 当前签名 iPhone 与云端接入 | RW6：当前 App 仍为本地地址策略；真实数据、地域、同意和当前构建需独立验收 |
| 通用接入、模型与云版本发布 | RW3/RW5 及后续发布合同分别确认，沿用最小权限与风险输出拒绝 |

状态不是批准记录；适用范围以[决策补充](decisions/0001-railway-post-p6-scope.md)和用户最新指令为准。
