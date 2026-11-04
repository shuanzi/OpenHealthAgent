# D0：文档来源与状态核对

核对日期：2026-11-04。本记录为文档和本地 Git 的只读核对，未连接目标机、Railway 或模型。

## 工作区基线

- 整理在 `codex/generic-health-integration-design` 原隔离 worktree 内完成；HEAD 为 `9fef15d11d3be1885d326f0703d6251596c83660`。保留此前未提交的 Railway 设计文档，未覆盖其他 worktree。
- 整理开始时 190 个受版本控制或未忽略的项目文件，其中 75 份 Markdown（此前盘点 74 份，加上维护方案）。不含依赖和构建产物。
- 本地 main 为 `db0b47de2308c68842996b03640b36343476363e`；deployment-recovery 与 infra 分支本地 HEAD 同为 `9fef15d`。本轮不依赖远端基线，未 fetch，不能推断远端同步情况。
- 原有 10 对合同/fixture 镜像逐字节一致，旧 Makefile 直接比较其中 6 对。新清单和检查覆盖全部 10 对，保持内容不变。

## 阶段证据核对

| 阶段 | 核对来源 | 能支持的结论 | 限制 |
| --- | --- | --- | --- |
| P0 | [清单](../p0_acceptance_checklist.md)，Git `8facb48` | 历史清单明确勾选 bootstrap 条件 | 原始独立运行日志未附；Git 日期不是测试日期 |
| P1 | [清单](../p1_acceptance_checklist.md)，Git `f0b8d52` / `3d15c4a` | 实现和条件可定位 | 清单没有独立运行结果；历史完整通过待核实 |
| P2 | [清单](../p2_acceptance_checklist.md)，Git `76c8f27` | 实现和条件可定位 | 同上；不据提交标题推断测试通过 |
| P3 | [清单](../p3_acceptance_checklist.md)，Git `453dcb9` | 实现和条件可定位 | 同上 |
| P4 | [清单](../p4_acceptance_checklist.md)，最后修改 Git `3ef57a9` | 已勾选交付/安全条件，并说明验证路径 | runtime inspection 不是 live Gateway；报告不是部署证明 |
| P5 | [清单](../p5_acceptance_checklist.md)，2026-07-13 | 历史自动化和真机小样本验收通过 | 不代表当前构建；本轮未运行 iOS/HealthKit |
| P6 | [清单](../p6_acceptance_checklist.md)、[E2E 报告](../p6_e2e_report.md)，2026-07-14 | 历史自动化条件满足，有既有安装 App 的 smoke | current signed build、完整断网复核与发布门槛未通过 |

[历史总表](../../mvp_task_package/checklists/PHASE_ACCEPTANCE.md)原“全待执行”已改为带限定的证据索引。旧报告正文保留，统一注明是历史记录；当前文档检查通过不代替上述历史结果。

## 并行 infra 产物归属

2026-11-04 只读核对 `codex/infra-mc0-mc1`，路径为同级 `OpenHealthAgent-infra-mc0-mc1` worktree，HEAD `9fef15d`，有未提交代码和报告。本工作区未 cherry-pick、复制或合并其代码。

- `docs/deployment/mac_mini_baseline.md`：报告日期 2026-10-26，结论 PARTIAL / TARGET_ACCESS_BLOCKED；本地输入可用，目标机 SSH 超时，目标盘点未完成。
- `docs/deployment/mc1_core_acceptance.md`：报告日期 2026-10-26，结论 INTERNAL_STAGE_PASSED / HOST_INGRESS_DEFERRED；容器内部 E2E 通过，但完整宿主入口验收未通过。报告记录用户接受先完成内部阶段，不能扩写为整个 MC1 通过。
- 可复用输入包括容器配置、secret-file 处理和测试；须在恢复 RW0 后逐项审查适配性。其测试数字为历史报告内容，本轮不重复背书。

报告内容的核对 hash（用于定位此次读取的未提交版本，不包含敏感数据）：

| infra worktree 内路径 | SHA-256 |
| --- | --- |
| `docs/deployment/mac_mini_baseline.md` | `a22171d456036ff1b3beb7bb295195bee3977ce1e0ec06aa93dc09c6ec410beb` |
| `docs/deployment/mc1_core_acceptance.md` | `283c22db1fa8c72b3c74d37cd669d9236a4340bf9bc1a07657b7ca456e177022` |

这些是外部 worktree 的来源定位，不是本分支可执行证据链接；worktree 不再存在时应从归档/提交找回，否则保持“未复核”，不补造结果。

## 差异处理与未完成项

- 早期入口、ASSUMPTIONS 和 ZIP 说明按历史适用范围校准；状态从计划正文抽到 STATUS。
- 冻结源决策、MVP 范围/架构/阶段条件、根合同及镜像、fixtures、业务源码保持字节不变。
- D3 物理归档暂缓；所有原路径保留。P1–P3 缺失的历史运行记录仍明确未知。
- 当前本轮完成结论、校验和变更摘要由 [D0–D2 验收报告](d0_d2_acceptance.md)记录，不能把本文的来源核对等同于业务重测。
