---
evidence_id: phone-results-railway-followup-2026-11-23
work_packages: [RM-PHONE-RESULTS]
checked_at: "2026-11-23"
code_baseline: cc3bf7425b788b715f95620f1cb852b9e32b4818
worktree_state: clean
environment: Railway MCP 只读查询与 Orca 内置浏览器 Railway Dashboard 只读回读
data_class: synthetic
commands:
  - command: make docs-check
    result: PASS
    exit_code: 0
  - command: make contract-mirrors
    result: PASS
    exit_code: 0
  - command: python3 scripts/docs_check.py --changed
    result: PASS
    exit_code: 0
observations:
  - source: Railway MCP list_projects
    observed_at_cst: "2026-11-23 21:02 CST"
    result: OBSERVED
  - source: Railway MCP 对原 RW2 执行 get_status
    observed_at_cst: "2026-11-23 21:02 CST"
    result: OBSERVED
  - source: Orca 浏览器 Railway Dashboard、原 RW2 总览、Usage、Audit Logs、Billing 与 General 页面只读回读
    observed_at_cst: "2026-11-23 22:19:55–22:21:32 CST"
    result: OBSERVED
result: PARTIAL
limitations:
  - 卷实例 state、isPendingDeletion、deletedAt 与底层物理擦除仍未证实。
  - 当前 11-04 至 11-24 计费周期尚未出账，最终账单待周期结束后核对。
  - 三个 /private/tmp/oha-* 原始临时目录已缺失，保留原散列索引，不重算或重新证明原始日志。
  - 实体零值显示按方案 B 留待后续真机业务任务合并验收，当前为 NOT_RUN。
  - 运维清理超窗与整包 PARTIAL 维持原结论；只读复核及静态检查不补足业务异常与恢复验收。
---

# Railway 手机结果窗口只读复核与零值补验决策

**2026-11-23 的两次只读复核未取得卷实例删除、物理回收或最终账单的充分证据，运维与整包继续保持 `PARTIAL`。** 实体 iPhone 实际零值显示采用方案 B，随后续真机业务任务合并补验，当前为 `NOT_RUN`。[11 月 15/17 日远端验收](phone_results_railway_window.md) · [当前状态](../STATUS.md)

## 背景与核查边界

本续报归档 2026-11-23 对 2026-11-15 Railway 手机结果窗口的两次严格只读复核；此前最后一次平台回读为 2026-11-17 10:19:09 CST。两次核查均未创建、恢复、修改或删除云资源，未触碰原 RW2 运行配置，未访问凭据文件，未发起模型调用。原 RW2 仅查询状态，没有发送健康请求。

本次归档依据上述两次核查的实测观察；归档工作树另行执行静态文档与镜像检查。`code_baseline` 是含已合并 PR #46 的文档归档基线，`worktree_state: clean` 记录开始归档前的源码工作树状态，不将本次文档改动冒称为已提交。11 月 15 日业务运行仍归于原报告的 `ff86caf`，本续报不改变其版本或验收范围。

同步只读检查以下原始临时目录，三者均不存在：

- `/private/tmp/oha-rm5-results-window.evpmxz7W`
- `/private/tmp/oha-railway-iphone-fixed.SaBL61sl`
- `/private/tmp/oha-rm5-mac-profile.MwZbVaRh`

维持[原散列索引](phone_results_railway_window.json)，不重新宣称已取得原始日志或已重算其散列。

## 2026-11-23 21:02 CST Railway MCP 只读核查

`list_projects` 的活动项目仅列 `openhealthagent`，即原 RW2。对原 RW2 执行 `get_status`，显示 `synthetic` 环境的 `health-server` 与 `health-worker` 最新部署均为 `SUCCESS`，`warehouse` 为挂载 `/data` 的 500 MB 卷，无待提交工作。

该概况与此前历史记录一致，但缺少 11 月 17 日原始 ID 快照，因此不逐 ID 宣称完整一致，也不据部署状态宣称已发出健康请求或完成业务复测。本次确认 MCP 未暴露已删资源回收或计费查询，本机无 `railway` CLI，仓库未存已删项目或卷 UUID；没有通过读取凭据文件补取访问权限。

## 2026-11-23 22:19:55–22:21:32 CST Railway Dashboard 只读核查

在 Orca 内置浏览器的既有登录会话中，只读查看 Dashboard、原 RW2 项目总览、Usage、Audit Logs、Billing 与 General 页面。以下仅保留脱敏读数，不展示项目或卷 UUID。

### 活动项目与原 RW2

Dashboard 活动列表仅显示 1 个项目 `openhealthagent`，说明为 `RW2 synthetic acceptance`；`synthetic` 环境显示 `2/2 services online`。原 RW2 总览可见 `health-server`、`health-worker` 均为 Online，以及 `warehouse` 卷。该读回仅证明页面所示状态。

### 已删项目与 Audit Logs

Usage 的已删条目可见 `openhealthagent-rm5-synthetic`，标注 `Deleted on 2026-11-19`、`Current Cost $0.0010`。该日期与 11 月 17 日回读时仍为未来值的项目 `deletedAt: 2026-11-19T02:06:26.951Z` 一致。页面无 UUID，因此这里只能推定关联到原窗口，不能逐 ID 确认，也不能由项目条目的删除日期推定卷已物理回收。

Audit Logs 在 `All time` 下显示 `No results found`，未见 purge 或卷删除事件。所查页面也没有独立的 `Recently Deleted` 列表；空审计结果不构成删除完成的证明。

### Usage、Billing 与 Invoices

| 页面读数 | 2026-11-23 实测观察 |
| --- | --- |
| 计费周期 | 11 月 4 日 – 11 月 24 日 |
| Current Usage | $0.70 |
| 原 RW2 项目用量 | $0.6941 |
| 全工作区 Volume 用量 | $0.0246 |
| 已删项目条目 Current Cost | $0.0010 |
| Current Bill | $0.00 |
| Trial 顶部剩余 | `11 days or $4.30 left` |
| Billing History | `No billing history found` |

这些是当前页面的用量、账单与历史展示，不是已结算发票。`Current Bill $0.00` 不表示本周期最终费用已确定。

## 未证实项与边界维持

- 原窗口独立 500 MB 卷当前的 `state`、`isPendingDeletion`、`deletedAt`、单卷独立费用，以及 11 月 17/19 日后是否完全停止计费，均未展示。MCP 可见的原 RW2 `warehouse` 属于另一资源，不能替代原窗口卷的证据。全工作区 Volume 费用 $0.0246 含其他资源，不能归因于原窗口独立卷。
- 11 月 17 日对原项目的累计用量读数为约 $0.000575；11 月 23 日 Usage 页同名已删条目 openhealthagent-rm5-synthetic 的 Current Cost 为 $0.0010。因页面不展示项目 UUID，且此前 RM5 窗口亦曾使用同名项目（参见 [旧项目删除续报](rm5_project_deletion.md)），二者只能并列记录，不能确认为同一项目的增量，也无法判断差额发生时点或分解其中卷费用；当前所见读数低于 $1 上限且未见持续大额计费，但这不证明费用完全停止。
- 页面没有底层物理存储擦除证明，当前 11 月 4 日 – 11 月 24 日计费周期尚未出账。**卷实例删除、物理回收与最终账单继续维持 `NOT_VERIFIED`**，待 11 月 24 日周期结束后核对最终账单。

11 月 15 日业务部署在 6 小时内停止、项目删除及 GitHub App 卸载超窗的历史事实不变。运维清理超窗维持原结论，运维验收与整包继续为 `PARTIAL`。只读查询成功、页面可见和静态文档检查均不替代剩余验收。

## 实体 iPhone 实际零值显示决策（2026-11-23）

按用户确认采用方案 B：暂不单独重开局域网真机环境，实体零值显示留待后续真机业务任务合并补验，当前仍为 `NOT_RUN`。

保留 [Python、Swift 与模拟器既有分层证据](phone_results_local.md)及 [Mac 本地原生续验](phone_results_native_local.md)的原范围。模拟器 UI 尚未实测零睡眠与步数缺失；UI 当前将零睡眠格式化为 `0 小时`。既有层级证据不能补记为实体 iPhone 已通过。该决策不改变 D01–D10 异常与恢复、Mac 睡眠和 iPhone 首次解锁前的后置安排。

## 归档变更与静态验证

本次仅新增本续报，并更新 `docs/STATUS.md`、`docs/catalog.yaml` 与 `docs/README.md` 的状态引用及导航。原 11 月 15/17 日 Markdown 和 JSON 证据、代码与合同均未修改。

在 `/tmp` 隔离 uv 虚拟环境使用 CPython 3.12.16，设置 `PYTHONDONTWRITEBYTECODE=1`、`PYTEST_ADDOPTS=-p no:cacheprovider`，实际运行结果如下：

| 检查 | 结果 |
| --- | --- |
| `make docs-check` | 退出 0；181 份 Markdown、1162 个本地链接、21 对镜像、25 个工作包通过，检查器自身 33 项测试及 P0/P6 文档门禁通过 |
| `make contract-mirrors` | 退出 0；21 对合同/fixture 镜像通过 |
| `python3 scripts/docs_check.py --changed` | 退出 0；文档检查通过 |

静态校验只证明归档文档、引用与镜像符合检查规则，不改变实体零值 `NOT_RUN`、平台回收与最终账单 `NOT_VERIFIED`、运维及整包 `PARTIAL` 的结论。
