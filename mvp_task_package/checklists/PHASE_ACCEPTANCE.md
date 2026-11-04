# PHASE_ACCEPTANCE.md

阶段完成时，Codex 必须填写：

```text
阶段 ID：
完成日期：
完成内容：
变更文件：
测试命令：
测试结果：
验收条件：通过 / 未通过
未完成项：
是否触碰禁止范围：否 / 是，说明
下一阶段是否可进入：是 / 否
```

## 历史验收索引

本表是截至 2026-11-04 的证据核对，非当前进度表；当前状态仅在 [STATUS](../../docs/STATUS.md)维护。日期为报告中已知日期，缺失时不从 Git 提交时间猜测；完整核对见 [D0 记录](../../docs/evidence/d0_inventory.md)。原 `phases/P*.md` 仍是各阶段唯一验收依据。

| 阶段 | 历史记录能支持的结论 | 证据与限制 |
| --- | --- | --- |
| P0 | 历史清单已勾选完成 | [清单](../../docs/p0_acceptance_checklist.md)；原始测试日期/运行日志未附 |
| P1 | 实现和条件已记录，历史结果待核实 | [清单](../../docs/p1_acceptance_checklist.md)未附独立运行结果，不回填“通过” |
| P2 | 实现和条件已记录，历史结果待核实 | [清单](../../docs/p2_acceptance_checklist.md)同上 |
| P3 | 实现和条件已记录，历史结果待核实 | [清单](../../docs/p3_acceptance_checklist.md)同上 |
| P4 | 历史清单已勾选，含验证路径 | [清单](../../docs/p4_acceptance_checklist.md)；runtime inspection 非真实 Gateway 部署 |
| P5 | 2026-07-13 自动化及真机门槛通过 | [清单](../../docs/p5_acceptance_checklist.md)；不等于当前签名构建 |
| P6 | 2026-07-14 自动化条件满足 | [清单](../../docs/p6_acceptance_checklist.md)、[报告](../../docs/p6_e2e_report.md)；Private Beta/public release NOT READY |
