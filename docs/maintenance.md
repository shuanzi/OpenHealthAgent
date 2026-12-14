# 文档维护规则

本规则落实已认可的 [D0–D2 方案](documentation_maintenance_plan.md)。状态入口为 [STATUS](STATUS.md)，阅读入口为 [文档导航](README.md)。用户最新指令优先；本规则不新增审批或执行授权。

## 职责与来源

| 内容 | 主要维护位置 |
| --- | --- |
| 当前任务、进度、阻断、停点 | STATUS 的工作包表；其他入口链接引用 |
| 产品决定和适用范围 | confirmed 原文及 `docs/decisions/` 的有范围补充 |
| API、schema、安全与 fixture | 根 `contracts/` / `fixtures/`；任务包目录为兼容镜像 |
| 已实现架构 | 根 ARCHITECTURE，链接源码和有效合同 |
| 当前中转目标与参数 | 0005 维护范围差异；relay_mac_architecture 维护架构/复用；根 post_p6_ciphertext_relay 合同维护协议与参数；RM 工作包维护顺序/验收。原三份 Railway 全云方案保留历史范围 |
| 包级依赖和验收条件 | 对应工作包，不复制技术参数表或动态进度 |
| 当时实际运行结果 | 原阶段报告或新 `docs/evidence/`；不覆写历史日期和范围 |
| 文档分类、来源关系、镜像与影响提示 | `catalog.yaml`；不复制进度和技术正文 |

同一事实只设一个维护位置；摘要指向它。阶段规范是验收依据，报告是结果，计划是目标，三者不能互换。后续决策只覆盖明确范围；代码与合同不符应报告缺陷或待裁决事项。

## 随变更维护

1. 开始任务：读取状态、适用决策/合同和对应工作包；只复核相关事实。价格、配额或平台行为在将用于操作时刷新，不能仅改日期。
2. 修改行为：同一变更核对合同、设计、测试及相关 runbook。无关文档不用为满足形式而改动。
3. 完成工作包：写验收证据，再更新 STATUS；`DONE` 必须链接符合格式的报告。`PASS` 不替代人工对验收充分性的判断。
4. 审阅：检查新旧适用范围、禁止范围、证据限制，以及缺测项是否被误当通过。小文案修正不要求长计划。

并行 worktree 各自写专属工作包与证据，根导航/状态/共享合同由集成任务核实后统一更新。不把另一工作区的未提交结果当成本分支能力，不自动覆盖共享文件。

## 状态格式

STATUS 保留一张固定表头 `ID / 决策 / 执行 / 验证 / 证据` 的 Markdown 表：

- 决策：`PROPOSED`、`ACCEPTED`、`SUPERSEDED_IN_SCOPE`；被替代项必须链接后继决策。
- 执行：`NOT_STARTED`、`IN_PROGRESS`、`BLOCKED`、`DONE`；阻断原因写入证据列或对应问题记录。
- 验证：`NOT_RUN`、`PASS`、`FAIL`、`PARTIAL`；只有完整满足包级条件的 `PASS` 才能将执行标为 `DONE`。

历史基线没有足够元数据时留在历史索引，不为满足格式伪造测试日期、commit 或日志。已接受方向与等待用户恢复实施的停点可以同时存在。

新完成报告以 YAML front matter 记录：`evidence_id`、`work_packages`、`checked_at`、`code_baseline`、`worktree_state`、`environment`、`data_class`、`commands`（命令、结果、退出码）、`result`、`limitations`；dirty 工作区另有 `change_manifest`。正文说明完成内容、变更文件、未完成项、验收结论和禁止范围。

变更 manifest 保存本次未提交变更的路径和 SHA-256，帮助识别验收对象。报告自身和 manifest 不自哈希；后续有意修改同一文件后，旧 hash 保持历史值，并产生新证据，不使历史报告被静默改写。

## 检查与镜像

```bash
python3 -m pip install -r requirements-dev.txt
make docs-check
make contract-mirrors
python3 scripts/docs_check.py --changed
```

`docs-check` 校验受 Git 管理及未忽略的 Markdown：分类、入口/来源、全部登记镜像、本地文件链接、标题锚点、状态与完成证据；随后运行检查器自身的正反例和既有 P0/P6 文档门槛。`make test` 同样包含这个入口。

对 catalog 分类为 `evidence` 且 `checked_at >= 2026-12-09` 的证据，`docs-check` 还逐行检查全文（含 front matter）及其引用且本地存在的 `change_manifest`，自动拦截 `/Users/`、`/home/`、`/tmp/`、`/private/tmp/`、`/private/var/folders/`、`.gemini/`、`scratch/` 等个人或易失本机路径。缺少 front matter、缺少或无法解析 `checked_at` 时同样检查；合法 `checked_at` 的日历日期早于 2026-12-09 的冻结历史证据及其 manifest 按原样豁免。新证据使用 `$VENV_PY`、`<worktree>` 等脱敏占位符和仓库相对路径。

Markdown 由 [markdown-it-py](https://markdown-it-py.readthedocs.io/en/latest/using.html) 解析，覆盖表格、引用式链接、图片、行内代码和 fenced code。标题使用小写、移除标点/符号（保留连字符/下划线）、空格转连字符；重复标题追加序号，支持 HTML 显式 id/name。复杂标题建议使用显式锚点。代码块/行内代码中的计划路径不作为实际链接检查，尚不存在的产物应写为代码并标明规划。

检查不访问网络、不执行文档里的命令，也不证明业务正确。非 Markdown 目标只检查存在性；外部链接按使用需要人工复核，避免网络波动阻断本地校验。`--changed` 只根据当前 Git 差异打印相关文档提醒，不自动改写或扩大检查范围。

修改镜像时先改根文件，再按 catalog 对应关系同步；新增合同/fixture 时登记镜像对。检查会拒绝漏登记、重复关系、循环来源和不一致字节；不自动拷贝，避免覆盖尚未核实的修改。

没有建立部署 CI、自动合并或定时维护任务。后续若接 CI，仅运行无云凭据的文档检查。本地 P6 的 NOT READY 与安全回归检查保持原门槛。

## 历史、运行时资料与隐私

confirmed、P0–P6 条件、已有证据路径保留；历史说明可加范围标记，不抹去当时结论。勘误追加依据。D3 未获实施授权，暂不迁移目录。

Skill 和 workspace Markdown 属于运行时接入资料，受包契约/测试约束，不能按普通文档归档。真实健康 payload、密钥、配对信息、个人标识和敏感云资源信息不进文档或附件；只保存脱敏摘要及合成示例。

## 公开历史与验收记录

开源整理时已移除个人身份、设备及云资源标识，并将个人实测明细缩减为验收摘要。历史记录中的提交号按可识别的映射更新，供定位公开源码。签名、构建产物、部署和清单中的校验值仍描述当时的验收对象，不能用作公开版本重新构建或部署的证明。已脱敏的字段不能作为配置输入。测试目录中的固定密码学向量仅供协议回归使用。

持有整理前副本的贡献者请从公开仓库重新克隆，只移植已检查的业务改动。不要将旧分支直接合入或推回。提交前请核对作者邮箱及暂存内容，确保不带入个人配置、运行数据或未脱敏的验收附件。
