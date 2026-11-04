---
evidence_id: docs-d0-d2-2026-11-04
work_packages:
- D0
- D1
- D2
checked_at: '2026-11-04T16:36:24+08:00'
code_baseline: 9fef15d11d3be1885d326f0703d6251596c83660
worktree_state: dirty
environment: macOS；隔离 /tmp/openhealthagent-docs-venv；Python 3.12.13；pytest 9.2.0；PyYAML
  6.0.3；markdown-it-py 3.0.0
data_class: 仓库文档元数据、合成测试 fixture；不访问真实健康数据
commands:
- command: make docs-check
  result: PASS
  exit_code: 0
- command: make contract-mirrors
  result: PASS
  exit_code: 0
- command: python3 -m pytest scripts/test_p6_acceptance.py -q
  result: PASS
  exit_code: 0
- command: python3 scripts/p5_acceptance.py
  result: PASS
  exit_code: 0
- command: git diff --check
  result: PASS
  exit_code: 0
result: PASS
limitations:
- 未运行完整 make test、业务 E2E、iOS Simulator 或真机；本轮变更限文档及文档检查。
- P1–P3 独立历史运行证据仍待核实；不冒充本轮测试结果。
- infra MC0/MC1 仅核对本地文件和报告，未重跑或集成。
- 未查询或操作 Railway，未实施 RW0–RW6；D3 暂缓。
change_manifest: docs/evidence/d0_d2_change_manifest.json
---
# D0–D2 文档整理验收报告

结论：D0、D1、D2 的本轮验收条件均已满足。验收时改动保留在 `codex/generic-health-integration-design` worktree，尚未提交或合并；先前的 Railway 文档草案保留。本报告及 manifest 固定验收时快照，后续提交和 PR 状态以 Git/GitHub 为准。完成内容与当前停点见 [STATUS](../STATUS.md)。

## D0

完成文档分类、来源、阶段记录与并行产物核对。开工时为 75 份 Markdown；历史总表不再全部显示“待执行”，有来源的结论与缺证据项分开记录。[核对明细](d0_inventory.md)记录各阶段来源、Git 基线和 infra 报告的 hash。

MC0/MC1 的未提交产物在独立 infra worktree；历史报告只支持“MC0 目标盘点未完成、MC1 容器内部阶段通过/完整宿主入口未通过”，未当作 Railway 通过证据。P1–P3 历史运行结果不足已明确保留；这是证据限制，已满足 D0 的如实核对要求。

## D1

建立 [文档地图](../README.md)、[架构地图](../../ARCHITECTURE.md)、[当前状态](../STATUS.md)和 [ADR 0001](../decisions/0001-railway-post-p6-scope.md)。整理根入口、ASSUMPTIONS、决策/范围索引、阶段历史、旧计划和模板的适用范围；运行时 Skill 保持原路径和内容。

Railway 设计与工作包将执行进度指向唯一状态页。技术设计负责参数，实现方案负责修改和 T01–T22，工作包保留依赖/验收。用户新的“文档整理后等待确认”停点已写入入口和决策补充，没有把认可方向当作立即开始实施的授权。

## D2

建立 [维护规则](../maintenance.md)、[catalog](../catalog.yaml)、[检查器](../../scripts/docs_check.py)和 [33 个正反例](../../scripts/test_docs_check.py)。新增 `make docs-check` 并接入 `make test`；`contract-mirrors` 按登记关系校验全部 10 对镜像。保留 Makefile 原默认镜像目标及原 P0/P6 检查，没有删除验收规则。

检查器验证：链接与标题/显式锚点、分类覆盖、来源循环、入口存在、镜像完整性/字节一致、状态值与 DONE 的证据字段。反例覆盖引用式链接、代码块隔离、中文/重复标题、断链、漏登记、镜像漂移、缺报告和伪完成。`--changed` 只提示受影响文档，不改写文件。

新增开发依赖 markdown-it-py 3.0.0；使用隔离临时 venv 验证，没有更改业务运行时依赖合同。`.gitignore` 补充检查产生的 Python 缓存；未设置部署 CI、定时任务或自动合并。

## 测试命令与结果

命令在上述隔离环境执行（`PATH=/tmp/openhealthagent-docs-venv/bin:$PATH`）；复现时安装 `requirements-dev.txt` 后使用自己的虚拟环境即可。

| 命令/检查 | 本轮结果 |
| --- | --- |
| `make docs-check` | 82 份 Markdown、333 个本地链接、10 对镜像、11 个工作包检查通过；33 个检查器测试通过；P0 smoke 和 P6 文档门槛通过 |
| `make contract-mirrors` | 全部 10 对通过，包含原 Makefile 未直接比较的 4 对 |
| `python3 -m pytest scripts/test_p6_acceptance.py -q` | 28 passed，原 Private Beta/public release 否定结论回归保留 |
| `python3 scripts/p5_acceptance.py` | P5 static acceptance passed；不是 Simulator 或真机测试 |
| `git diff --check` | 通过；新文件另做格式核对 |
| 冻结/源码 hash 对比 | 132 个受保护文件字节不变；190 个原文件路径全部保留 |
| 历史报告正文核对 | P0–P6 原验收正文及 P6 E2E/发布正文保留，仅增加适用范围说明 |

## 变更文件与可追溯性

完整本轮变更路径及 SHA-256 见 [变更 manifest](d0_d2_change_manifest.json)，包含变更前 hash（已存在文件）和最终 hash。manifest 同时记录 132 个受保护文件的核对值；验收报告自身及 manifest 不自哈希。旧 Railway 草案原本已未提交，不能用 HEAD 单独描述验收对象。

主要变更分为：导航/状态/ADR，历史范围与假设整理，catalog/检查器/测试，Makefile/开发依赖/缓存忽略，以及 D0 来源和本报告。未移动或删除原有文件，没有修改 frozen 决策、API/schema、fixture、业务代码或运行时 Skill。

## 未完成项、验收与禁止范围

- **D0–D2：满足验收。** 未发现阻碍本轮交付的问题；缺失历史证据已标明，机械检查不能代替行为验收或人的语义判断。
- D3 按用户指令暂缓，不是遗漏。P1–P3 的旧运行日志不补造，后续需要新结论时再按适用工作包验证。
- 完整业务测试、当前签名 iPhone、SQLCipher 和云版本发布门槛未在本轮关闭；本地 Private Beta/public release 保持 NOT READY。
- 未触碰真实健康数据、云模型、Railway 账号或资源；没有开始 RW0–RW6、没有执行部署、付费、PR 合并或第三方通知。
- **下一步停点：向用户汇报并等待确认，再决定何时恢复 Railway 实施。** 原方向和首轮合成数据/零模型调用范围保留。
