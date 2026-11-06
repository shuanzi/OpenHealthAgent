# 当前项目状态

更新于 2026-11-06。开发分支 `codex/railway-synthetic-core` 基于已合并 PR #11 的 `4d1cd84`。当前按首轮计划开发，使用合成数据和确定性 worker，D3 暂缓。

RW0 已完成平台只读盘点、运行合同和本地基线回归。RW1 已通过完整本地合成验收，宿主回环签名上传、私网边界、出站拒绝和故障恢复均已复测。RW2 尚未部署。

## 工作包状态

本表是当前执行状态的唯一维护位置。决策/执行/验证分开记录；具体验收定义仍以工作包为准。`PASS` 只覆盖链接报告的范围，不代表产品发布就绪。

| ID | 决策 | 执行 | 验证 | 证据 |
| --- | --- | --- | --- | --- |
| D0 | ACCEPTED | DONE | PASS | [来源核对验收](evidence/d0_d2_acceptance.md#d0) |
| D1 | ACCEPTED | DONE | PASS | [导航与语义整理验收](evidence/d0_d2_acceptance.md#d1) |
| D2 | ACCEPTED | DONE | PASS | [检查与维护机制验收](evidence/d0_d2_acceptance.md#d2) |
| D3 | PROPOSED | NOT_STARTED | NOT_RUN | 用户明确暂缓；不作为 Railway 前置 |
| DOC-RW-DUAL | ACCEPTED | DONE | PASS | [双入口文档更新验收](evidence/railway_dual_entry_design_acceptance.md)；仅文档，运行验收未执行 |
| DOC-RW-STE | SUPERSEDED_IN_SCOPE | DONE | PASS | [原 STE 检查记录](evidence/railway_ste_rewrite_acceptance.md)；用户撤销该写法，由[可读性整理](evidence/railway_readability_acceptance.md)替代 |
| DOC-RW-READABILITY | ACCEPTED | DONE | PASS | [三份方案整理验收](evidence/railway_readability_acceptance.md)；自然段落、分工与分组验收，原技术约束保留 |
| RW0 | ACCEPTED | DONE | PASS | [基线与合同验收](evidence/rw0_railway_baseline.md) |
| RW1 | ACCEPTED | DONE | PASS | [本地验证记录](deployment/railway_core_validation.md) |
| RW2 | ACCEPTED | NOT_STARTED | NOT_RUN | [合成部署工作包](../mvp_task_package/post_p6/railway/RW2_synthetic_deployment.md)；完成后仍须汇报停下 |
| RW3 | PROPOSED | NOT_STARTED | NOT_RUN | [通用接入](../mvp_task_package/post_p6/railway/RW3_generic_integration.md)；具体协议与执行待确认 |
| RW4 | PROPOSED | NOT_STARTED | NOT_RUN | [云仓库安全](../mvp_task_package/post_p6/railway/RW4_cloud_storage_security.md)；真实数据前置 |
| RW5 | PROPOSED | NOT_STARTED | NOT_RUN | [云模型](../mvp_task_package/post_p6/railway/RW5_cloud_model.md)；用途、Provider、费用和控制待确认 |
| RW6 | PROPOSED | NOT_STARTED | NOT_RUN | [个人数据验收](../mvp_task_package/post_p6/railway/RW6_personal_data_acceptance.md)；需明确数据授权 |

## 已有基线与证据限制

- P0、P4、P5、P6 有明确历史结果；P1–P3 有实现、清单及 Git 记录，但独立历史运行证据不足，不能仅据描述回填为完整通过。详见[阶段历史索引](../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)和[D0 核对记录](evidence/d0_inventory.md)。本次文档检查不替代全量业务回归。
- 本地 Private Beta 与 public release 继续引用 [P6 发布门槛的 NOT READY 结论](p6_release_gate_checklist.md)。P5 历史真机通过不代表当前签名构建通过，P6 自动化通过不代表发布通过。
- MC0/MC1 的历史验收见 D0 记录。RW0 重新盘点该 worktree，选择性复用构建输入；本地合成测试使用新构建的镜像。
- Railway 账号和平台只读核对见[平台基线](deployment/railway_baseline.md)。本地容器、远端平台及 iOS 真机的结果分别记录。

## 待处理事项

| 事项 | 下一步与归属 |
| --- | --- |
| RW2 进入条件 | RW1 本地验收已通过；创建可计费资源前仍须核实套餐、付款能力、预算和部署范围 |
| 单体共享资源与 header 控制 | RW1 已完成容器直连验证。RW2 须独立检查真实 Edge 路径上的请求限制与探针行为 |
| P1–P3 历史证据不足 | 保留待核实；需要新的验收结论时运行适用检查并记录新证据，不伪造历史日期 |
| 生产数据保护与删除 | RW4：SQLCipher、Linux 密钥生命周期、凭据撤销、防重放与删除语义 |
| 当前签名 iPhone 与云端接入 | RW6：当前 App 仍为本地地址策略；真实数据、地域、同意和当前构建需独立验收 |
| 通用接入、模型与云版本发布 | RW3/RW5 及后续发布合同分别确认，沿用最小权限与风险输出拒绝 |

状态不是批准记录；适用范围以[范围补充](decisions/0001-railway-post-p6-scope.md)、[双入口决策](decisions/0002-railway-dual-entry-monolith.md)和用户最新指令为准。
