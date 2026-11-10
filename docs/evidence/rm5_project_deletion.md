---
evidence_id: rm5-project-deletion-2026-11-10
work_packages: [RM5]
checked_at: '2026-11-10T22:55:01+08:00'
code_baseline: e2856848de3bcd2cdec056faf314b203a363da63
worktree_state: dirty
change_manifest: docs/evidence/rm5_project_deletion_manifest.json
environment: Railway Trial；本轮独立项目删除后只读核对；Chrome 控制台与管理 API
data_class: 公开资源状态；未上传健康批次；业务模型调用 0
commands:
  - command: 控制台删除结果、project.deletedAt、项目服务清单与 describe_environment 对照
    result: PASS
    exit_code: 0
  - command: environment.volumeInstances 与 usage projects 只读回读
    result: PASS
    exit_code: 0
  - command: 原 RW2 describe_environment 与执行前基线比较
    result: PASS
    exit_code: 0
  - command: make docs-check；git diff --check
    result: PASS
    exit_code: 0
result: PARTIAL
limitations:
  - 只确认项目删除动作生效，卷最终回收及底层物理擦除未验证。
  - 项目查询仍含删除标记，卷实例仍可读；不能仅凭项目列表仍列出名称判定删除失败。
  - 当前费用是延迟快照，不是最终账单，也不证明卷后续计费已停止。
  - 没有构建、部署或远端业务验证，RM5 M01–M11 仍未远端执行。
---

# RM5 项目删除回读

用户在 **2026-11-10 22:51 左右（Asia/Shanghai）**完成本轮项目的 `Delete Project` 最终操作。删除动作已生效：控制台显示 **1 Project / 1 Deleted**，活动项目只剩原 `openhealthagent`；本轮项目的正常环境查询返回 `Project not found`，项目服务清单为空。详见[脱敏回读](rm5_project_deletion_results.json)。

这份记录接续[审批阻断记录](rm5_approval_block.md)，不覆盖其中当时的 PENDING 结果。清理操作由用户在页面完成；本轮代理只读核对，没有绕过此前工具拒绝、恢复项目或触发部署。

## 实际删除状态与证据限制

| 对象 | 回读结果 | 可以确认的范围 |
| --- | --- | --- |
| 两个临时服务 | 项目 `services.edges=[]` | 服务已删除；此前没有 deployment |
| 独立 RM5 项目 | 控制台归入 Deleted；`deletedAt=2026-11-12T14:51:49.432Z` | 项目删除已生效；该未来时间值不能当成本次点击时间或已物理删除的证据 |
| `relay-queue` 空卷 | 元数据仍在；实例 `serviceId=null`、`deletedAt=null`、`isPendingDeletion=false` | 未挂载；**尚未取得独立卷删除或最终回收通过证据** |
| 本地合成 scope / GitHub 临时安装 | 本轮没有重新创建；先前清理证据见审批阻断记录 | 保留已核实的清理结果 |
| 原 RW2 | 两项原 SUCCESS deployment、500 MB warehouse 卷及零暂存变更与基线一致 | 可观察配置未受影响；没有重跑业务验收 |

项目列表接口仍返回该名称，但不提供 `deletedAt`。因此该列表不能单独用于判断项目是否仍活动；本轮以控制台 Deleted 分类、项目删除字段和正常环境查询相互核对。此前“项目还存在”的判断发生在 `deletedAt=null` 且服务仍待提交删除时，与本次状态不同。

[Railway 项目文档](https://docs.railway.com/projects#deleting-a-project)说明项目删除会删除关联服务、环境和部署；[卷文档](https://docs.railway.com/volumes/reference#deletion-and-restoration)说明单独删除卷有最多 48 小时的恢复期。后者不能用来证明本轮卷已经进入独立删除队列，当前实例标记并不支持该结论。这里不承诺 48 小时后已物理擦除，也不为消除元数据而恢复项目或重复删除。

## 费用、后续与验收结论

22:53 左右本轮项目用量约 **$0.000000714**，CPU、内存及出站计量为零，仅有空卷用量。该值是快照，删除前历史用量仍在，不等于最终账单或后续计费停止证明。

项目删除动作已确认，卷最终回收和最终账单仍为待核实项。后续可在平台返回的时间值之后（2026-11-12 22:51:49，Asia/Shanghai）只读核对项目/卷残留与用量；这是核对时点，不能据此推断平台一定会在该时刻完成物理清除，也未创建自动任务。若仍残留，先核对平台状态与支持的回收机制，不恢复旧测试配置。

RM5 继续为 BLOCKED / PARTIAL：本轮零新增部署、零健康批次上传、零业务模型调用；此前审批通道问题未解决。下轮远端验收仍须新的受限窗口、一次性测试 scope 和配额/余额回读。iPhone 首次解锁前及 Mac 睡眠继续暂缓。

本次仅更新状态、分类及清理证据，不改业务代码或合同。`make docs-check` 通过：144 份 Markdown、871 个本地链接、18 对镜像、21 个工作包，检查器 33 项测试及 P0/P6 文档门槛通过；`git diff --check` 通过。这些检查不代表远端业务验收。
